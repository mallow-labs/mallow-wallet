import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:injectable/injectable.dart';
import 'package:solana/encoder.dart';

import '../../../core/analytics/analytics_events.dart';
import '../../../core/analytics/transaction_ledger.dart';
import '../../../core/config/remote_config.dart';
import '../../../core/crypto/ed25519_verify.dart';
import '../../../core/crypto/wallet_manager.dart';
import '../../../core/network/auth_service.dart';
import '../../../core/network/solana_rpc_service.dart';
import '../../../core/observability/app_logger.dart';
import '../../../core/result/app_failure.dart';
import '../../../core/security/secure_storage.dart';
import '../../../core/security/transaction_auth_gate.dart';
import '../../../core/services/transaction_pipeline.dart';
import '../../../shared/utils/chain.dart';
import '../../artwork/services/artwork_edited_signal.dart';
import '../../portfolio/services/portfolio_refresh_signal.dart';

const _tag = 'QuotedPurchase';

/// The `lastValidBlockHeight` of a journal entry that no longer decodes as a
/// whole. That height alone decides whether its transaction can still land.
int? salvagePurchaseLastValidBlockHeight(String raw) {
  try {
    final json = jsonDecode(raw);
    final height = json is Map ? json['lastValidBlockHeight'] : null;
    return height is int && height >= 0 ? height : null;
  } on Object {
    return null;
  }
}

/// A transaction built from a blockhash fetched now has a
/// `lastValidBlockHeight` of at most the current block height plus 150, and
/// the blockhash may come from a commitment a few dozen blocks ahead of
/// finalized. This margin covers both with room to spare.
const _unreadableReleaseMarginBlocks = 300;

/// Amounts stay as decimal strings on the wire and BigInt in arithmetic.
BigInt purchaseAmount(String raw) {
  if (!RegExp(r'^\d+$').hasMatch(raw)) {
    throw const FormatException('Invalid purchase amount.');
  }
  return BigInt.parse(raw);
}

String formatPurchaseAmount(String raw, int decimals) {
  final amount = purchaseAmount(raw);
  final unit = BigInt.from(10).pow(decimals);
  final fraction = (amount % unit)
      .toString()
      .padLeft(decimals, '0')
      .replaceFirst(RegExp(r'0+$'), '');
  return fraction.isEmpty ? '${amount ~/ unit}' : '${amount ~/ unit}.$fraction';
}

/// A quote the buyer is looking at, with the wallet it was made for.
class QuotedPurchaseReview<Q> {
  const QuotedPurchaseReview(this.quote, this.buyer, this.walletId);
  final Q quote;
  final String buyer;
  final String? walletId;
}

/// The journal entry of a purchase whose transaction was signed. One exists at
/// a time, whichever marketplace the purchase is from.
class PendingPurchase {
  const PendingPurchase({
    required this.signature,
    required this.mintAccount,
    required this.buyer,
    required this.lastValidBlockHeight,
  });
  factory PendingPurchase.decode(String raw) {
    final json = jsonDecode(raw) as Map<String, dynamic>;
    final height = json['lastValidBlockHeight'];
    if (height is! int ||
        height < 0 ||
        [
          json['signature'],
          json['mintAccount'],
          json['buyer'],
        ].any((v) => v is! String || v.isEmpty)) {
      throw const FormatException('Stored pending purchase is invalid.');
    }
    return PendingPurchase(
      signature: json['signature'] as String,
      mintAccount: json['mintAccount'] as String,
      buyer: json['buyer'] as String,
      lastValidBlockHeight: height,
    );
  }

  final String signature;
  final String mintAccount;
  final String buyer;
  final int lastValidBlockHeight;

  String encode() => jsonEncode({
    'signature': signature,
    'mintAccount': mintAccount,
    'buyer': buyer,
    'lastValidBlockHeight': lastValidBlockHeight,
  });
}

/// [unknown]: the transaction can no longer land (finalized height passed its
/// `lastValidBlockHeight`), but its status could not be read. The journal is
/// released; the user has to check the outcome.
enum PurchaseResolution { pending, confirmed, failed, expired, unknown }

const purchaseUnknownMessage =
    'The purchase can no longer land, but its result could not be checked. '
    'Check your activity before buying again.';

/// A built purchase: the unsigned transaction, the quote it was built from and
/// the height after which it can no longer land.
typedef BuiltPurchase<Q> = ({String tx, Q quote, int lastValidBlockHeight});

/// The answer to a quote request: the quote, or why there is none.
typedef PurchaseQuoteAnswer<Q> = ({bool available, String? reason, Q? quote});

/// What a marketplace supplies to the shared purchase flow
/// ([QuotedPurchaseCore]): its quote, its checks on that quote, and how the
/// purchase transaction is built. Everything about signing, journaling and
/// resolving the transaction is the core's, and the same for every venue.
abstract interface class QuotedPurchaseVenue<Q> {
  /// The marketplace's name, for messages: "Magic Eden".
  String get name;

  String mintAccount(Q quote);

  /// User-facing copy for the `reason` of an unavailable quote.
  String unavailableMessage(String? reason);

  /// Throws when the quote cannot be shown or bought as it stands.
  void validate(Q quote);

  /// Null when the quoted balances cover the purchase, else the button label
  /// that says which balance falls short.
  String? shortfall(Q quote);

  /// Whether [quote] can still be bought from at [now]. A venue whose quotes
  /// never expire answers true.
  bool isLive(Q quote, DateTime now);

  /// Throws when [built] is not, term for term, the quote the buyer reviewed.
  void assertUnchanged(Q reviewed, Q built);

  Future<PurchaseQuoteAnswer<Q>> quote(String mintAccount, String buyer);

  Future<BuiltPurchase<Q>> build(Q quote, String buyer);
}

/// The purchase flow every quote-based marketplace shares: one submission lock
/// and one journal across all of them, so a second purchase cannot start while
/// the outcome of the first is unknown, whichever venue either is from.
///
/// It keeps unresolved signatures across process restarts. A transport error
/// is never permission to buy again.
@lazySingleton
class QuotedPurchaseCore {
  QuotedPurchaseCore(
    this._wallet,
    this._auth,
    this._gate,
    this._rpc,
    this._storage,
    this._pipeline,
  ) : _now = DateTime.now;

  /// With a clock the caller controls: quote expiry is the only use of time
  /// here, and tests of it need to move the clock.
  QuotedPurchaseCore.withClock(
    this._wallet,
    this._auth,
    this._gate,
    this._rpc,
    this._storage,
    this._pipeline,
    this._now,
  );

  final DateTime Function() _now;
  final WalletManager _wallet;
  final AuthService _auth;
  final TransactionAuthGate _gate;
  final SolanaRpcService _rpc;
  final SecureWalletStorage _storage;
  final TransactionPipeline _pipeline;
  bool _submitting = false;

  // The journal slot predates the second venue and keeps its storage key, so
  // an entry written by an earlier app version is still found after an update.

  /// The journal entry that blocks another purchase, or null when there is
  /// none. An entry that no longer decodes is released once its transaction
  /// can no longer land (see [_releaseUnreadable]) and blocks until then.
  Future<PendingPurchase?> pending() async {
    final raw = await _storage.loadPendingMagicEdenPurchase();
    if (raw == null) return null;
    try {
      return PendingPurchase.decode(raw);
    } on Object catch (e) {
      await _releaseUnreadable(raw, e);
      return null;
    }
  }

  /// Delete an undecodable journal entry once the transaction it recorded can
  /// no longer land, and throw while it still might.
  ///
  /// The release signal is the chain, never the clock: a blockhash stays valid
  /// for a block-height window, and a cluster halt stops block height, so a
  /// wall-clock timeout could release a transaction that still lands after
  /// the restart. When the entry's `lastValidBlockHeight` survives, that is
  /// the bound. When it does not, the entry is rewritten as a tombstone whose
  /// bound is the current finalized height plus [_unreadableReleaseMarginBlocks],
  /// which no transaction signed before now can outlive.
  Future<void> _releaseUnreadable(String raw, Object error) async {
    AppLogger.warn(
      _tag,
      'stored purchase record is unreadable (${error.runtimeType})',
    );
    const blocked = AppFailure.validation(
      'A stored purchase could not be read. Buying unlocks in a few '
      'minutes, once its transaction can no longer land.',
    );
    final finalized = await _rpc.finalizedBlockHeight();
    final bound = salvagePurchaseLastValidBlockHeight(raw);
    if (bound == null) {
      await _storage.storePendingMagicEdenPurchase(
        jsonEncode({
          'unreadable': true,
          'lastValidBlockHeight': finalized + _unreadableReleaseMarginBlocks,
        }),
      );
      throw blocked;
    }
    if (finalized <= bound) throw blocked;
    if (await _storage.loadPendingMagicEdenPurchase() == raw) {
      await _storage.deletePendingMagicEdenPurchase();
    }
    AppLogger.warn(_tag, 'released an unreadable purchase record');
  }

  /// The decoded entry, or null when the slot is empty or unreadable.
  Future<PendingPurchase?> _readPending() async {
    final raw = await _storage.loadPendingMagicEdenPurchase();
    if (raw == null) return null;
    try {
      return PendingPurchase.decode(raw);
    } on Object {
      return null;
    }
  }

  Future<QuotedPurchaseReview<Q>> review<Q>(
    QuotedPurchaseVenue<Q> venue,
    String mintAccount,
  ) async {
    if (_submitting || await pending() != null) {
      throw AppFailure.validation(
        'Resolve the pending ${venue.name} purchase before buying again.',
      );
    }
    final buyer = _auth.currentAddress;
    if (buyer == null) {
      throw const AppFailure.validation('Connect a Solana wallet to buy.');
    }
    final walletId = await _storage.loadSelectedWalletId();
    final result = await venue.quote(mintAccount, buyer);
    final quote = result.quote;
    if (!result.available || quote == null) {
      AppLogger.info(_tag, 'quote unavailable: ${result.reason}');
      throw AppFailure.validation(venue.unavailableMessage(result.reason));
    }
    if (venue.mintAccount(quote) != mintAccount) {
      throw const AppFailure.validation(
        'The quote belongs to another artwork.',
      );
    }
    venue.validate(quote);
    final review = QuotedPurchaseReview<Q>(quote, buyer, walletId);
    await _assertBuyer(review);
    _assertLive(venue, quote);
    return review;
  }

  void _assertLive<Q>(QuotedPurchaseVenue<Q> venue, Q quote) {
    if (!venue.isLive(quote, _now())) {
      throw const AppFailure.validation(
        'The purchase quote expired. Refresh the quote.',
      );
    }
  }

  void _ensureActive(QuotedPurchaseReview<Object?> review) {
    if (_auth.currentAddress != review.buyer) {
      throw const AppFailure.validation(
        'The connected wallet changed. Refresh the quote.',
      );
    }
  }

  Future<void> _assertBuyer(QuotedPurchaseReview<Object?> review) async {
    _ensureActive(review);
    if (await _storage.loadSelectedWalletId() != review.walletId ||
        await _wallet.getAddress() != review.buyer) {
      throw const AppFailure.validation(
        'The connected wallet changed. Refresh the quote.',
      );
    }
    _ensureActive(review);
  }

  Future<String> buy<Q>(
    QuotedPurchaseVenue<Q> venue,
    QuotedPurchaseReview<Q> review, {
    VoidCallback? onSigned,
  }) async {
    if (_submitting) {
      throw const AppFailure.validation('A purchase is already in progress.');
    }
    _submitting = true;
    try {
      if (await pending() != null) {
        throw const AppFailure.validation(
          'Resolve the pending purchase before buying again.',
        );
      }
      await _assertBuyer(review);
      _assertLive(venue, review.quote);
      final shortfall = venue.shortfall(review.quote);
      if (shortfall != null) throw AppFailure.validation(shortfall);
      final built = await venue.build(review.quote, review.buyer);
      venue.assertUnchanged(review.quote, built.quote);
      _assertLive(venue, built.quote);
      if (built.lastValidBlockHeight < 0) {
        throw const AppFailure.validation(
          'Invalid transaction confirmation window.',
        );
      }
      final unsigned = SignedTx.fromBytes(base64Decode(built.tx));
      final message = unsigned.compiledMessage;
      if (message.requiredSignatureCount != 1 ||
          unsigned.signatures.length != 1 ||
          message.accountKeys.first.toBase58() != review.buyer) {
        throw const AppFailure.validation(
          'The purchase transaction has unexpected signers or fee payer.',
        );
      }
      final outcome = await _gate.authorize(
        usdValue: null,
        flow: const FlowKey.solana(AppFlow.fixedPriceBuy),
      );
      if (outcome != TransactionAuthOutcome.allowed) {
        throw TransactionAuthCancelledException(outcome);
      }
      await _assertBuyer(review);
      _assertLive(venue, review.quote);
      _assertLive(venue, built.quote);
      final signed = await _wallet.signCompiledTx(
        unsignedTx: unsigned,
        walletId: review.walletId,
        expectedAddress: review.buyer,
        ensureActive: () => _ensureActive(review),
      );
      await _assertBuyer(review);
      final bytes = message.toByteArray().toList();
      if (!listEquals(bytes, signed.compiledMessage.toByteArray().toList()) ||
          signed.signatures.length != 1 ||
          !await isValidEd25519Signature(
            bytes,
            signed.signatures.first.bytes,
            review.buyer,
          )) {
        throw const AppFailure.validation(
          'The wallet changed or did not sign the purchase transaction.',
        );
      }
      _assertLive(venue, review.quote);
      _assertLive(venue, built.quote);
      if (await _rpc.finalizedBlockHeight() > built.lastValidBlockHeight) {
        throw const AppFailure.validation(
          'The purchase transaction expired. Refresh the quote.',
        );
      }
      await _assertBuyer(review);
      final entry = PendingPurchase(
        signature: signed.signatures.first.toBase58(),
        mintAccount: venue.mintAccount(review.quote),
        buyer: review.buyer,
        lastValidBlockHeight: built.lastValidBlockHeight,
      );
      // Persist before the RPC sees any bytes. Storage failure means no send.
      await _storage.storePendingMagicEdenPurchase(entry.encode());
      try {
        await _assertBuyer(review);
        _assertLive(venue, review.quote);
        _assertLive(venue, built.quote);
        onSigned?.call();
        final sent = await _rpc.sendTransaction(signed);
        if (sent != entry.signature) {
          throw const AppFailure.validation(
            'RPC returned a different transaction signature.',
          );
        }
        await _rpc.awaitConfirmationOrThrow(
          entry.signature,
          rebroadcast: signed,
        );
        await _clear(entry);
        _confirmed(entry);
        _record(review.buyer, entry, TxConfirmation.confirmed);
        return entry.signature;
      } catch (_) {
        final resolution = await _resolve(entry);
        if (resolution == PurchaseResolution.confirmed) {
          _record(review.buyer, entry, TxConfirmation.confirmed);
          return entry.signature;
        }
        if (resolution == PurchaseResolution.failed) {
          throw AppFailure.validation(
            'The ${venue.name} purchase failed on chain.',
          );
        }
        if (resolution == PurchaseResolution.expired) {
          throw const AppFailure.validation(
            'The purchase expired without landing. Refresh the listing.',
          );
        }
        if (resolution == PurchaseResolution.unknown) {
          _record(review.buyer, entry, TxConfirmation.pending);
          throw const AppFailure.validation(purchaseUnknownMessage);
        }
        _record(review.buyer, entry, TxConfirmation.pending);
        throw const AppFailure.validation(
          'The purchase may have been submitted. Check its status before buying again.',
        );
      }
    } finally {
      _submitting = false;
    }
  }

  /// Report the purchase to the analytics transaction ledger. It signs and
  /// sends outside the shared Solana pipeline, so it reports itself.
  void _record(
    String buyer,
    PendingPurchase entry,
    TxConfirmation confirmation,
  ) => recordSubmittedTransaction(
    chain: Chain.solana,
    flow: AppFlow.fixedPriceBuy,
    signature: entry.signature,
    walletAddress: () => buyer,
    confirmation: confirmation,
  );

  Future<PurchaseResolution> resolve(PendingPurchase entry) async {
    if (_submitting) {
      throw const AppFailure.validation('A purchase is already in progress.');
    }
    _submitting = true;
    try {
      return await _resolve(entry);
    } finally {
      _submitting = false;
    }
  }

  Future<PurchaseResolution> _resolve(PendingPurchase entry) async {
    SolanaTxStatus? status;
    Object? lookupError;
    StackTrace? lookupTrace;
    Future<void> lookUp() async {
      try {
        status = await _rpc.transactionStatusWithHistory(entry.signature);
        lookupError = null;
      } on Object catch (e, st) {
        lookupError = e;
        lookupTrace = st;
      }
    }

    await lookUp();
    if (status == null &&
        await _rpc.finalizedBlockHeight() > entry.lastValidBlockHeight) {
      // Re-read: the transaction may have landed just before the window shut.
      await lookUp();
      if (status == null) {
        await _clear(entry);
        if (lookupError != null) {
          // Past its window the transaction cannot land, so the journal has
          // done its job even though the outcome stays unread.
          AppLogger.warn(
            _tag,
            'status unreadable after the purchase window closed '
            '(${lookupError.runtimeType})',
          );
          return PurchaseResolution.unknown;
        }
        return PurchaseResolution.expired;
      }
    }
    // Inside the window an unread status is no proof of anything.
    if (lookupError case final error?) {
      Error.throwWithStackTrace(error, lookupTrace!);
    }
    final seen = status;
    if (seen?.err != null) {
      await _clear(entry);
      return PurchaseResolution.failed;
    }
    if (seen?.landed ?? false) {
      await _clear(entry);
      _confirmed(entry);
      return PurchaseResolution.confirmed;
    }
    return PurchaseResolution.pending;
  }

  Future<void> _clear(PendingPurchase entry) async {
    if ((await _readPending())?.signature == entry.signature) {
      await _storage.deletePendingMagicEdenPurchase();
    }
  }

  void _confirmed(PendingPurchase entry) {
    notifyPortfolioRefresh();
    notifyArtworkEdited(entry.mintAccount);
    _pipeline.runIndexerCheck(
      signature: entry.signature,
      isClosed: () => false,
      onAck: (_, ok) {
        if (ok) {
          notifyPortfolioRefresh();
          notifyArtworkEdited(entry.mintAccount);
        }
      },
    );
  }
}
