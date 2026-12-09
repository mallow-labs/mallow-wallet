import 'package:flutter/foundation.dart';
import 'package:injectable/injectable.dart';
import 'package:mallow_api/mallow_api.dart';

import '../../../core/crypto/wallet_manager.dart';
import '../../../core/data/mallow_tokens.dart';
import '../../../core/network/auth_service.dart';
import '../../../core/network/solana_rpc_service.dart';
import '../../../core/result/app_failure.dart';
import '../../../core/security/secure_storage.dart';
import '../../../core/security/transaction_auth_gate.dart';
import '../../../core/services/transaction_pipeline.dart';
import 'quoted_purchase.dart';

/// User-facing copy for the `reason` of an unavailable quote. The backend sends
/// a short code for the expected cases and developer-facing text (simulation
/// logs, raw balances) for the rest, so only the codes are mapped and anything
/// else gets the generic message. The raw reason goes to the debug log only.
String magicEdenUnavailableMessage(String? reason) {
  const generic = 'This listing is not available for in-app purchase.';
  final code = reason?.trim() ?? '';
  if (code == 'disabled') {
    return 'Magic Eden purchases are temporarily unavailable in the app. Try again later.';
  }
  if (code == 'no-active-order') {
    return 'This artwork is no longer listed on Magic Eden. Refresh the listing.';
  }
  if (code.startsWith('STALE_ORDER')) {
    return 'This listing changed or sold. Refresh the listing.';
  }
  if (code == 'Seller cannot buy own order') {
    return 'You cannot buy your own listing.';
  }
  if (code.startsWith('Unsupported Magic Eden')) {
    return 'This listing cannot be bought in the app yet. You can view it on Magic Eden.';
  }
  return generic;
}

void validateMagicEdenQuote(MagicEdenBuyQuote quote) {
  final known = tokenByMint(quote.currencyMint);
  if (quote.currencyDecimals < 0 ||
      quote.currencyDecimals > 18 ||
      quote.currencySymbol.isEmpty ||
      (quote.currencyMint == solMint && quote.currencyDecimals != 9) ||
      (known != null && known.decimals != quote.currencyDecimals)) {
    throw const AppFailure.validation(
      'This payment currency is not supported.',
    );
  }
  for (final raw in [
    quote.sellerPrice,
    quote.creatorRoyalty,
    quote.magicEdenFee,
    quote.mallowFeeLamports,
    quote.networkFeeLamports,
    quote.rentLamports,
    quote.totalPaymentAmount,
    quote.totalSolDebitLamports,
    quote.buyerPaymentBalance,
    quote.buyerSolBalanceLamports,
  ]) {
    magicEdenAmount(raw);
  }
}

String? magicEdenShortfall(MagicEdenBuyQuote quote) {
  validateMagicEdenQuote(quote);
  if (quote.currencyMint != solMint &&
      magicEdenAmount(quote.buyerPaymentBalance) <
          magicEdenAmount(quote.totalPaymentAmount)) {
    return 'Insufficient ${quote.currencySymbol} balance';
  }
  if (magicEdenAmount(quote.buyerSolBalanceLamports) <
      magicEdenAmount(quote.totalSolDebitLamports)) {
    return 'Insufficient SOL balance';
  }
  return null;
}

void assertMagicEdenQuoteUnchanged(
  MagicEdenBuyQuote reviewed,
  MagicEdenBuyQuote built,
) {
  final before = reviewed.toJson()
    ..remove('expiresAt')
    ..remove('buyerPaymentBalance')
    ..remove('buyerSolBalanceLamports');
  final after = built.toJson()
    ..remove('expiresAt')
    ..remove('buyerPaymentBalance')
    ..remove('buyerSolBalanceLamports');
  if (!mapEquals(before, after)) {
    throw const AppFailure.validation(
      'The Magic Eden listing or fee quote changed. Review the new total before buying.',
    );
  }
}

/// The Magic Eden names of the shared purchase types ([QuotedPurchaseCore]).
typedef MagicEdenReview = QuotedPurchaseReview<MagicEdenBuyQuote>;
typedef PendingMagicEdenPurchase = PendingPurchase;
typedef MagicEdenResolution = PurchaseResolution;

const magicEdenUnknownMessage = purchaseUnknownMessage;

int? salvageMagicEdenLastValidBlockHeight(String raw) =>
    salvagePurchaseLastValidBlockHeight(raw);

/// Amounts stay as decimal strings on the wire and BigInt in arithmetic.
BigInt magicEdenAmount(String raw) => purchaseAmount(raw);

String formatMagicEdenAmount(String raw, int decimals) =>
    formatPurchaseAmount(raw, decimals);

/// Magic Eden in the shared purchase flow: its quote and build calls, and its
/// checks on a quote.
class _MagicEdenVenue implements QuotedPurchaseVenue<MagicEdenBuyQuote> {
  const _MagicEdenVenue(this._api);
  final MallowApiV2Client _api;

  @override
  String get name => 'Magic Eden';

  @override
  String mintAccount(MagicEdenBuyQuote quote) => quote.mintAccount;

  @override
  String unavailableMessage(String? reason) =>
      magicEdenUnavailableMessage(reason);

  @override
  void validate(MagicEdenBuyQuote quote) => validateMagicEdenQuote(quote);

  @override
  String? shortfall(MagicEdenBuyQuote quote) => magicEdenShortfall(quote);

  @override
  bool isLive(MagicEdenBuyQuote quote, DateTime now) =>
      quote.expiresAt?.isAfter(now) ?? false;

  @override
  void assertUnchanged(MagicEdenBuyQuote reviewed, MagicEdenBuyQuote built) =>
      assertMagicEdenQuoteUnchanged(reviewed, built);

  @override
  Future<PurchaseQuoteAnswer<MagicEdenBuyQuote>> quote(
    String mintAccount,
    String buyer,
  ) async {
    final result = (await _api.quoteMagicEdenBuy(mintAccount, buyer)).result;
    return (
      available: result.available,
      reason: result.reason,
      quote: result.quote,
    );
  }

  @override
  Future<BuiltPurchase<MagicEdenBuyQuote>> build(
    MagicEdenBuyQuote quote,
    String buyer,
  ) async {
    final built = (await _api.buyMagicEdenTx(
      MagicEdenBuyTxRequest(
        buyer: buyer,
        orderId: quote.orderId,
        revision: quote.revision,
        paymentMint: quote.currencyMint,
        maxPaymentAmount: quote.totalPaymentAmount,
        maxSolDebitLamports: quote.totalSolDebitLamports,
      ),
    )).result;
    return (
      tx: built.tx,
      quote: built.quote,
      lastValidBlockHeight: built.lastValidBlockHeight,
    );
  }
}

/// Buys a Magic Eden listing through the shared purchase flow. The submission
/// lock and the journal of unresolved signatures are [QuotedPurchaseCore]'s,
/// shared with every other quote-based marketplace.
@lazySingleton
class MagicEdenPurchaseService {
  /// With its own core: for tests and callers outside the service locator.
  MagicEdenPurchaseService(
    MallowApiV2Client api,
    WalletManager wallet,
    AuthService auth,
    TransactionAuthGate gate,
    SolanaRpcService rpc,
    SecureWalletStorage storage,
    TransactionPipeline pipeline,
  ) : this.shared(
        api,
        QuotedPurchaseCore(wallet, auth, gate, rpc, storage, pipeline),
      );

  @visibleForTesting
  MagicEdenPurchaseService.withClock(
    MallowApiV2Client api,
    WalletManager wallet,
    AuthService auth,
    TransactionAuthGate gate,
    SolanaRpcService rpc,
    SecureWalletStorage storage,
    TransactionPipeline pipeline,
    DateTime Function() now,
  ) : this.shared(
        api,
        QuotedPurchaseCore.withClock(
          wallet,
          auth,
          gate,
          rpc,
          storage,
          pipeline,
          now,
        ),
      );

  /// The app's instance: the core is the one every venue's service shares.
  @factoryMethod
  MagicEdenPurchaseService.shared(MallowApiV2Client api, this._core)
    : _venue = _MagicEdenVenue(api);

  final QuotedPurchaseCore _core;
  final _MagicEdenVenue _venue;

  Future<PendingMagicEdenPurchase?> pending() => _core.pending();

  Future<MagicEdenReview> review(String mintAccount) =>
      _core.review(_venue, mintAccount);

  Future<String> buy(MagicEdenReview review, {VoidCallback? onSigned}) =>
      _core.buy(_venue, review, onSigned: onSigned);

  Future<MagicEdenResolution> resolve(PendingMagicEdenPurchase entry) =>
      _core.resolve(entry);
}
