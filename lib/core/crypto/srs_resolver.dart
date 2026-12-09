import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:solana/dto.dart';
import 'package:solana/solana.dart';

import '../config/environment.dart';
import '../observability/app_logger.dart';
import 'ed25519_curve.dart';

/// What a `.sol` record says about where to send.
sealed class SrsResolution {
  const SrsResolution();
}

/// The record names [address] directly.
class SrsResolvedAddress extends SrsResolution {
  const SrsResolvedAddress(this.address);

  final String address;
}

/// The record is tokenized: whoever holds the one token of [mint] owns it.
class SrsTokenizedRecord extends SrsResolution {
  const SrsTokenizedRecord(this.mint);

  final String mint;
}

/// The record is missing, malformed or expired, or names an address that
/// cannot sign. Fails closed.
class SrsUnresolvable extends SrsResolution {
  const SrsUnresolvable();
}

/// Resolves `.sol` names to Solana addresses through the Solana Record Service
/// (SRS), which took the `.sol` suffix over from SNS in 2026. SNS's own names
/// are now `.sns` (`SnsResolver`); the two registries are independent, so
/// `alice.sol` and `alice.sns` can belong to different wallets.
///
/// Mirrors `resolveSol` in the reference `@bonfida/spl-name-service` 4.1, read
/// straight off mainnet. A name has exactly one record account, a PDA of the
/// `.sol` class. It resolves only when:
///
/// 1. the account is owned by the SRS program, is a record, and belongs to the
///    `.sol` class — another class's record says nothing about `.sol`;
/// 2. it has not expired (0 means it never does);
/// 3. its owner can sign. A direct owner must be on the curve. A tokenized
///    record (owner type `token`) is owned by whoever holds the one token of
///    its canonical Token-2022 mint, and that holder must be unique and on the
///    curve too.
class SrsResolver {
  const SrsResolver._();

  /// Solana Record Service — owns every record account.
  static const _srsProgramId = 'srsWjm76StJucL7atFyPSdXFaVLNPFqEt1uFEDPrZsn';

  /// The SRS class of every `.sol` name.
  static const _solClass = 'Dqc9TrYg1AZLEa6UkZUqCDrr9zsHQveo1szGTE1BTW5';

  static const _token2022ProgramId =
      'TokenzQdBNbLqP5VEhdkAS6EPFLC1PHnBqCXEpPxuEb';

  static const _hashPrefix = 'name';

  static const _suffix = '.sol';

  /// `discriminator(1) | class(32) | ownerType(1) | owner(32) | frozen(1) |
  /// expiry(i64)`, then the seed and the record's metadata.
  static const _classOffset = 1;
  static const _ownerTypeOffset = 33;
  static const _ownerOffset = 34;
  static const _expiryOffset = 67;
  static const _headerLen = 75;

  static const _recordDiscriminator = 2;
  static const _ownerTypePubkey = 0;
  static const _ownerTypeToken = 1;

  /// SPL mint: `mintAuthority(36) | supply(u64) | decimals(u8) |
  /// isInitialized(u8) | freezeAuthority(36)`.
  static const _mintLen = 82;
  static const _mintSupplyOffset = 36;
  static const _mintDecimalsOffset = 44;
  static const _mintInitializedOffset = 45;

  /// SPL token account: `mint(32) | owner(32) | amount(u64) | delegate(36) |
  /// state(u8) | ...`.
  static const _tokenAccountLen = 165;
  static const _tokenOwnerOffset = 32;
  static const _tokenAmountOffset = 64;
  static const _tokenStateOffset = 108;

  /// Token-2022 writes the account type after the base layout once an account
  /// carries extensions.
  static const _accountTypeOffset = 165;
  static const _accountTypeMint = 1;
  static const _accountTypeAccount = 2;

  /// `.sol` names exist only on mainnet — see `SnsResolver._rpcUrl`.
  static final String _rpcUrl = Config.solanaMainnetRpcUrl;

  /// Raw `RpcClient`, so the client-id header is host-gated here rather than
  /// by the shared Dio's interceptor — see `SnsResolver._client`.
  static final RpcClient _client = RpcClient(
    _rpcUrl,
    customHeaders: Config.clientIdHeadersFor(Uri.parse(_rpcUrl)),
  );

  static const _cacheTtl = Duration(minutes: 5);
  static const _maxCacheEntries = 64;
  static final Map<String, ({String address, DateTime fetchedAt})> _cache = {};

  /// Check if an input looks like a `.sol` name.
  static bool isSolDomain(String input) {
    final trimmed = input.trim().toLowerCase();
    return trimmed.endsWith(_suffix) && trimmed.length > _suffix.length;
  }

  /// Resolve a `.sol` name to a Solana address.
  ///
  /// Returns the address, or null if the name does not exist, has expired, or
  /// cannot be resolved safely.
  ///
  /// [fresh] skips the cache: the read a send makes just before it signs.
  static Future<String?> resolve(String domain, {bool fresh = false}) async {
    final key = domain.trim().toLowerCase();
    final cached = _cache[key];
    if (!fresh &&
        cached != null &&
        DateTime.now().difference(cached.fetchedAt) < _cacheTtl) {
      return cached.address;
    }
    try {
      final record = await deriveRecordKey(domain);
      if (record == null) return null;

      final account = await _client.getAccountInfo(
        record.toBase58(),
        encoding: Encoding.base64,
        commitment: Commitment.confirmed,
      );
      final resolution = resolveFromRecord(
        accountOwner: account.value?.owner,
        data: _binaryData(account.value),
        nowSeconds: DateTime.now().millisecondsSinceEpoch ~/ 1000,
      );

      final resolved = switch (resolution) {
        SrsResolvedAddress(:final address) => address,
        SrsTokenizedRecord(:final mint) => await _tokenHolder(record, mint),
        SrsUnresolvable() => null,
      };
      // Only a direct record is cached. A miss may be a name registered a
      // moment later, and a tokenized name follows whoever holds its token,
      // which can change between two reads: both are read fresh every time.
      if (resolved != null && resolution is SrsResolvedAddress) {
        if (_cache.length >= _maxCacheEntries) {
          _cache.remove(_cache.keys.first);
        }
        _cache[key] = (address: resolved, fetchedAt: DateTime.now());
      }
      return resolved;
    } catch (e) {
      AppLogger.warn('SrsResolver', 'Failed to resolve $domain: $e');
      return null;
    }
  }

  /// The record account of [domain]. Returns null when there is no label.
  ///
  /// The seed is `sha256("name" + label)`. Labels are used as given after
  /// lowercasing: SRS `.sol` has no subdomains, so a dotted label derives an
  /// account that does not exist and resolves to nothing.
  @visibleForTesting
  static Future<Ed25519HDPublicKey?> deriveRecordKey(String domain) async {
    final trimmed = domain.trim().toLowerCase();
    if (!trimmed.endsWith(_suffix)) return null;
    final label = trimmed.substring(0, trimmed.length - _suffix.length);
    if (label.isEmpty) return null;

    return Ed25519HDPublicKey.findProgramAddress(
      seeds: [
        utf8.encode('record'),
        Ed25519HDPublicKey.fromBase58(_solClass).bytes,
        sha256.convert(utf8.encode('$_hashPrefix$label')).bytes,
      ],
      programId: Ed25519HDPublicKey.fromBase58(_srsProgramId),
    );
  }

  /// The only mint a tokenized [record] may name.
  @visibleForTesting
  static Future<Ed25519HDPublicKey> canonicalMint(Ed25519HDPublicKey record) =>
      Ed25519HDPublicKey.findProgramAddress(
        seeds: [utf8.encode('mint'), record.bytes],
        programId: Ed25519HDPublicKey.fromBase58(_srsProgramId),
      );

  /// What a record account says as of [nowSeconds]. [accountOwner] is the
  /// program that owns the account.
  @visibleForTesting
  static SrsResolution resolveFromRecord({
    required String? accountOwner,
    required List<int>? data,
    required int nowSeconds,
  }) {
    if (data == null ||
        accountOwner != _srsProgramId ||
        data.length < _headerLen ||
        data[0] != _recordDiscriminator) {
      return const SrsUnresolvable();
    }

    final recordClass = data.sublist(_classOffset, _classOffset + 32);
    if (Ed25519HDPublicKey(recordClass).toBase58() != _solClass) {
      return const SrsUnresolvable();
    }

    final ownerType = data[_ownerTypeOffset];
    if (ownerType != _ownerTypePubkey && ownerType != _ownerTypeToken) {
      return const SrsUnresolvable();
    }

    // 0 means the record never expires.
    final expiry = ByteData.sublistView(
      Uint8List.fromList(data),
      _expiryOffset,
      _expiryOffset + 8,
    ).getInt64(0, Endian.little);
    if (expiry != 0 && expiry <= nowSeconds) return const SrsUnresolvable();

    final owner = data.sublist(_ownerOffset, _ownerOffset + 32);
    if (ownerType == _ownerTypeToken) {
      return SrsTokenizedRecord(Ed25519HDPublicKey(owner).toBase58());
    }
    // A program address cannot sign: whatever is sent to it is lost.
    if (!isOnEd25519Curve(owner)) return const SrsUnresolvable();
    return SrsResolvedAddress(Ed25519HDPublicKey(owner).toBase58());
  }

  /// Whether a mint account can stand for a record: an initialized Token-2022
  /// mint with no decimals and a supply of exactly one.
  @visibleForTesting
  static bool isRecordMint({
    required String? accountOwner,
    required List<int>? data,
  }) {
    if (data == null ||
        accountOwner != _token2022ProgramId ||
        !_hasAccountType(data, _mintLen, _accountTypeMint)) {
      return false;
    }
    final supply = ByteData.sublistView(
      Uint8List.fromList(data),
      _mintSupplyOffset,
      _mintSupplyOffset + 8,
    ).getUint64(0, Endian.little);
    return supply == 1 &&
        data[_mintDecimalsOffset] == 0 &&
        data[_mintInitializedOffset] == 1;
  }

  /// The wallet that holds [mint]'s one token through [data], or null unless
  /// it is an initialized Token-2022 account of that mint holding exactly one,
  /// owned by an address that can sign.
  @visibleForTesting
  static String? holderFromTokenAccount({
    required String mint,
    required String? accountOwner,
    required List<int>? data,
  }) {
    if (data == null ||
        accountOwner != _token2022ProgramId ||
        !_hasAccountType(data, _tokenAccountLen, _accountTypeAccount)) {
      return null;
    }
    if (Ed25519HDPublicKey(data.sublist(0, 32)).toBase58() != mint) {
      return null;
    }
    final amount = ByteData.sublistView(
      Uint8List.fromList(data),
      _tokenAmountOffset,
      _tokenAmountOffset + 8,
    ).getUint64(0, Endian.little);
    // State 0 is uninitialized; 1 (initialized) and 2 (frozen) both hold.
    if (amount != 1 || data[_tokenStateOffset] == 0) return null;

    final owner = data.sublist(_tokenOwnerOffset, _tokenOwnerOffset + 32);
    if (!isOnEd25519Curve(owner)) return null;
    return Ed25519HDPublicKey(owner).toBase58();
  }

  /// The current holder of a tokenized [record]'s token.
  static Future<String?> _tokenHolder(
    Ed25519HDPublicKey record,
    String mint,
  ) async {
    // A record could name any mint; only the one SRS derives for it counts.
    if ((await canonicalMint(record)).toBase58() != mint) return null;

    final mintAccount = await _client.getAccountInfo(
      mint,
      encoding: Encoding.base64,
      commitment: Commitment.confirmed,
    );
    if (!isRecordMint(
      accountOwner: mintAccount.value?.owner,
      data: _binaryData(mintAccount.value),
    )) {
      return null;
    }

    final largest = await _client.getTokenLargestAccounts(
      mint,
      commitment: Commitment.confirmed,
    );
    final holders = largest.value.where((a) => a.amount == '1').toList();
    if (holders.length != 1) return null;

    final holderAccount = await _client.getAccountInfo(
      holders.single.address,
      encoding: Encoding.base64,
      commitment: Commitment.confirmed,
    );
    return holderFromTokenAccount(
      mint: mint,
      accountOwner: holderAccount.value?.owner,
      data: _binaryData(holderAccount.value),
    );
  }

  /// A Token-2022 account is either exactly its base layout, or longer with
  /// its account type written after the base account layout.
  static bool _hasAccountType(List<int> data, int baseLen, int accountType) {
    if (data.length == baseLen) return true;
    return data.length > _accountTypeOffset &&
        data[_accountTypeOffset] == accountType;
  }

  static List<int>? _binaryData(Account? account) {
    final data = account?.data;
    return data is BinaryAccountData ? data.data : null;
  }
}
