import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:mallow_wallet/core/crypto/srs_resolver.dart';
import 'package:solana/solana.dart';

/// The record fixtures are real mainnet accounts of the Solana Record Service
/// `.sol` class, so the decode and selection rules run without a network round
/// trip. The expected answers match the reference SDK's `resolve` on mainnet.
///
/// - `bonfida.sol` — owned directly by a wallet.
/// - `sns-ip-5-wallet-9.sol` — tokenized: owned by whoever holds its mint.
/// - `sns-ip-5-wallet-6.sol` — tokenized, and expired (expiry 1).
/// - `sns-ip-5-wallet-5.sol` — tokenized, held by a program address.
const _srsProgram = 'srsWjm76StJucL7atFyPSdXFaVLNPFqEt1uFEDPrZsn';
const _token2022 = 'TokenzQdBNbLqP5VEhdkAS6EPFLC1PHnBqCXEpPxuEb';

const _bonfidaRecordKey = 'FwR6vZhotymXWhicqQwmRDwhZskJCy1USyZ39p9p2aMU';
const _bonfidaRecord =
    'AgNJ7bvaGtlPBj7gcHQ7tbEoqJG5clQLU8Z0fJ9tvMfuAN3ZPjcLKFFiDhXDw+nnmwpssKfZ'
    'j4oNVhK7fe8/eEglAAAAAAAAAAAAIEkRvfvsmTHMb84NNiTV7K9C0vCmo10dlpQ6L78zCnAt'
    'BwAAAGJvbmZpZGEEAAAALnNvbAAAAAAAAAAA';
const _bonfidaOwner = 'Fw1ETanDZafof7xEULsnq9UY6o71Tpds89tNwPkWLb1v';

const _tokenizedRecordKey = '7TyT4CkHiLbzNBJzU1Aod8u2t5TS8UtquQmhz6SfcUBA';
const _tokenizedRecord =
    'AgNJ7bvaGtlPBj7gcHQ7tbEoqJG5clQLU8Z0fJ9tvMfuAbDva9sf16ORHXWF38KSZIO6KZGs'
    'PvcULwqqwwV1UNWEAAAAAAAAAAAAIO4GQ4Wncc9hDOydp0I2vQwNpbyi6qh1ynjnbWybmvhc'
    'EQAAAHNucy1pcC01LXdhbGxldC05BAAAAC5zb2wAAAAAAAAAAA==';
const _tokenizedMint = 'CugW1mYjSDx83kJ7a3GwrfTHJkmXYRai9KTBSe5p8MZm';

/// The one token account of [_tokenizedMint] that holds its token.
const _tokenizedHolderAccount =
    'sO9r2x/Xo5EddYXfwpJkg7opkaw+9xQvCqrDBXVQ1YQ8EUXfkLt9WvGiKKrccq0MSSK7xS/2'
    'aD+qxqQcyg/PfgEAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA'
    'AQAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA'
    'AAAAAgcAAAA=';
const _tokenizedHolder = '53Ujp7go6CETvC7LTyxBuyopp5ivjKt6VSfixLm1pQrH';

const _expiredRecord =
    'AgNJ7bvaGtlPBj7gcHQ7tbEoqJG5clQLU8Z0fJ9tvMfuAeuPlXSDohZQn3ezE0WYHuQ19cnS'
    'sAPrCC9d9o7wrI5rAAEAAAAAAAAAIJAXEsI7iQrtn6/7sohyUAZLVTl4zDjHDdiS3MDTlo6s'
    'EQAAAHNucy1pcC01LXdhbGxldC02BAAAAC5zb2wAAAAAAAAAAA==';

/// The token account holding `sns-ip-5-wallet-5.sol`'s token. Its owner is a
/// program address.
const _pdaHeldMint = '7JJKGNDuFMaEK94vxWu45SMCbQf9YQY11R6FMZ7btpXv';
const _pdaHolderAccount =
    'XZSSxtVQ16Srwv50g7VDDDWllaRMEW+iFZEHfmD0znV4NreEUIZx3lmoaDbWGJQj6RSDIgyb'
    'qKZ1Duk4+gEZtQEAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA'
    'AQAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA'
    'AAAAAgcAAAA=';

const _now = 1795000000;

/// A Token-2022 mint account with extensions: the 82-byte base layout, then
/// the account type at byte 165.
Uint8List _mint({
  int supply = 1,
  int decimals = 0,
  bool initialized = true,
  int accountType = 1,
}) {
  final data = Uint8List(200);
  ByteData.sublistView(data).setUint64(36, supply, Endian.little);
  data[44] = decimals;
  data[45] = initialized ? 1 : 0;
  data[165] = accountType;
  return data;
}

Uint8List _withByte(String base64Data, int offset, int value) {
  final data = Uint8List.fromList(base64Decode(base64Data));
  data[offset] = value;
  return data;
}

void main() {
  group('SrsResolver.isSolDomain', () {
    test('accepts a .sol name in any case', () {
      expect(SrsResolver.isSolDomain('bonfida.sol'), isTrue);
      expect(SrsResolver.isSolDomain('  Bonfida.SOL '), isTrue);
    });

    test('rejects other suffixes and a bare suffix', () {
      expect(SrsResolver.isSolDomain('bonfida.sns'), isFalse);
      expect(SrsResolver.isSolDomain('bonfida.skr'), isFalse);
      expect(SrsResolver.isSolDomain('bonfida'), isFalse);
      expect(SrsResolver.isSolDomain('.sol'), isFalse);
    });
  });

  group('SrsResolver.deriveRecordKey', () {
    // A wrong derivation reads someone else's record, so these are pinned to
    // the reference SDK's `getSolDomainKeySync` on mainnet.
    test('derives the record account of a name', () async {
      expect(
        (await SrsResolver.deriveRecordKey('bonfida.sol'))!.toBase58(),
        _bonfidaRecordKey,
      );
      expect(
        (await SrsResolver.deriveRecordKey('mallow.sol'))!.toBase58(),
        '4xAXTq8q9w7rTPkrbWQh9VMmxiZXBne3dq2Mpsq1f1v4',
      );
    });

    test('is case- and whitespace-insensitive', () async {
      expect(
        (await SrsResolver.deriveRecordKey('  BONFIDA.Sol '))!.toBase58(),
        _bonfidaRecordKey,
      );
    });

    test('derives nothing without a .sol label', () async {
      expect(await SrsResolver.deriveRecordKey('.sol'), isNull);
      expect(await SrsResolver.deriveRecordKey('bonfida.sns'), isNull);
      expect(await SrsResolver.deriveRecordKey('bonfida'), isNull);
    });

    test("derives a tokenized record's canonical mint", () async {
      final mint = await SrsResolver.canonicalMint(
        Ed25519HDPublicKey.fromBase58(_tokenizedRecordKey),
      );
      expect(mint.toBase58(), _tokenizedMint);
    });
  });

  group('SrsResolver.resolveFromRecord', () {
    SrsResolution resolve(List<int>? data, {String owner = _srsProgram}) =>
        SrsResolver.resolveFromRecord(
          accountOwner: owner,
          data: data,
          nowSeconds: _now,
        );

    test('a directly owned record resolves to its owner', () {
      final result = resolve(base64Decode(_bonfidaRecord));
      expect(result, isA<SrsResolvedAddress>());
      expect((result as SrsResolvedAddress).address, _bonfidaOwner);
    });

    test('a tokenized record hands back its mint', () {
      final result = resolve(base64Decode(_tokenizedRecord));
      expect(result, isA<SrsTokenizedRecord>());
      expect((result as SrsTokenizedRecord).mint, _tokenizedMint);
    });

    test('an expired record does not resolve', () {
      expect(resolve(base64Decode(_expiredRecord)), isA<SrsUnresolvable>());
    });

    test('a missing record does not resolve', () {
      expect(resolve(null), isA<SrsUnresolvable>());
    });

    test('an account another program owns does not resolve', () {
      expect(
        resolve(base64Decode(_bonfidaRecord), owner: _token2022),
        isA<SrsUnresolvable>(),
      );
    });

    test('a record of another class does not resolve', () {
      // Byte 1 starts the class: a record of any other namespace says nothing
      // about `.sol`.
      expect(resolve(_withByte(_bonfidaRecord, 1, 0)), isA<SrsUnresolvable>());
    });

    test('an account that is not a record does not resolve', () {
      expect(resolve(_withByte(_bonfidaRecord, 0, 1)), isA<SrsUnresolvable>());
    });

    test('an unknown owner type does not resolve', () {
      expect(resolve(_withByte(_bonfidaRecord, 33, 2)), isA<SrsUnresolvable>());
    });

    test('a record owned by a program address does not resolve', () {
      // The PDA here is the tokenized record's own mint, which cannot sign.
      final data = Uint8List.fromList(base64Decode(_tokenizedRecord));
      data[33] = 0;
      expect(resolve(data), isA<SrsUnresolvable>());
    });

    test('a truncated record does not resolve', () {
      expect(
        resolve(base64Decode(_bonfidaRecord).sublist(0, 70)),
        isA<SrsUnresolvable>(),
      );
    });
  });

  group('SrsResolver.isRecordMint', () {
    test('accepts an initialized one-token mint with no decimals', () {
      expect(
        SrsResolver.isRecordMint(accountOwner: _token2022, data: _mint()),
        isTrue,
      );
    });

    test('rejects a mint of the legacy token program', () {
      expect(
        SrsResolver.isRecordMint(
          accountOwner: 'TokenkegQfeZyiNwAJbNbGKPFXCWuBvf9Ss623VQ5DA',
          data: _mint(),
        ),
        isFalse,
      );
    });

    test('rejects any supply but one, decimals, or an uninitialized mint', () {
      for (final data in [
        _mint(supply: 0),
        _mint(supply: 2),
        _mint(decimals: 6),
        _mint(initialized: false),
        _mint(accountType: 2),
      ]) {
        expect(
          SrsResolver.isRecordMint(accountOwner: _token2022, data: data),
          isFalse,
        );
      }
    });
  });

  group('SrsResolver.holderFromTokenAccount', () {
    test('a holder that can sign resolves', () {
      expect(
        SrsResolver.holderFromTokenAccount(
          mint: _tokenizedMint,
          accountOwner: _token2022,
          data: base64Decode(_tokenizedHolderAccount),
        ),
        _tokenizedHolder,
      );
    });

    test('a holder that is a program address does not resolve', () {
      expect(
        SrsResolver.holderFromTokenAccount(
          mint: _pdaHeldMint,
          accountOwner: _token2022,
          data: base64Decode(_pdaHolderAccount),
        ),
        isNull,
      );
    });

    test('an account of another mint does not resolve', () {
      expect(
        SrsResolver.holderFromTokenAccount(
          mint: _pdaHeldMint,
          accountOwner: _token2022,
          data: base64Decode(_tokenizedHolderAccount),
        ),
        isNull,
      );
    });

    test('an account that no longer holds the token does not resolve', () {
      // Byte 64 starts the amount.
      expect(
        SrsResolver.holderFromTokenAccount(
          mint: _tokenizedMint,
          accountOwner: _token2022,
          data: _withByte(_tokenizedHolderAccount, 64, 0),
        ),
        isNull,
      );
    });

    test('an uninitialized account does not resolve', () {
      expect(
        SrsResolver.holderFromTokenAccount(
          mint: _tokenizedMint,
          accountOwner: _token2022,
          data: _withByte(_tokenizedHolderAccount, 108, 0),
        ),
        isNull,
      );
    });

    test('an account of another program does not resolve', () {
      expect(
        SrsResolver.holderFromTokenAccount(
          mint: _tokenizedMint,
          accountOwner: _srsProgram,
          data: base64Decode(_tokenizedHolderAccount),
        ),
        isNull,
      );
    });
  });
}
