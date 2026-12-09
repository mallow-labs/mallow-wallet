import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart';
import 'package:injectable/injectable.dart';
import 'package:mallow_api/mallow_api.dart';

import '../../../core/data/mallow_tokens.dart';
import '../../../core/observability/app_logger.dart';
import '../../../core/result/app_failure.dart';
import 'quoted_purchase.dart';

const _tag = 'CollectorCryptPurchase';

/// The card's page on Collector Crypt, by its mint (or Core asset) address.
Uri collectorCryptCardUrl(String mintAccount) =>
    Uri.https('collectorcrypt.com', '/assets/solana/$mintAccount');

/// User-facing copy for why a Collector Crypt listing cannot be bought: the
/// `reason` of an unavailable quote, or the message of a refused build. The
/// backend sends a short code or a fixed sentence for the expected cases and
/// developer-facing text (simulation logs) for the rest, so only the known
/// ones are mapped and anything else gets the generic message. The raw reason
/// goes to the debug log only.
String collectorCryptUnavailableMessage(String? reason) {
  const generic = 'This listing is not available for in-app purchase.';
  final code = reason?.trim() ?? '';
  return switch (code) {
    'disabled' =>
      'Collector Crypt purchases are temporarily unavailable in the app. Try again later.',
    'no-active-order' || 'Listing is no longer available' =>
      'This card is no longer listed on Collector Crypt. Refresh the listing.',
    'Listing price changed' =>
      'The price of this listing changed. Refresh the quote.',
    'You cannot buy your own listing' => 'You cannot buy your own listing.',
    'Not enough USDC to buy this listing' =>
      'Not enough USDC to buy this listing.',
    _ => generic,
  };
}

/// A Collector Crypt quote is always USDC with six decimals: the only
/// currency the marketplace takes. Amounts are shown in these decimals, so
/// anything else would misstate the price.
void validateCollectorCryptQuote(CollectorCryptBuyQuote quote) {
  if (quote.currencyMint != usdcMint || quote.currencyDecimals != 6) {
    throw const AppFailure.validation(
      'This payment currency is not supported.',
    );
  }
  for (final raw in [
    quote.price,
    quote.marketplaceFee,
    quote.mallowFeeLamports,
    quote.networkFeeLamports,
    quote.rentLamports,
    quote.totalSolDebitLamports,
    quote.buyerPaymentBalance,
    quote.buyerSolBalanceLamports,
  ]) {
    purchaseAmount(raw);
  }
}

/// The buyer needs USDC for the price, and SOL for mallow's fee, the network
/// fee and rent (`totalSolDebitLamports` is their sum). The marketplace's own
/// fee comes out of the seller's proceeds, so it is not added to what the
/// buyer needs.
String? collectorCryptShortfall(CollectorCryptBuyQuote quote) {
  validateCollectorCryptQuote(quote);
  if (purchaseAmount(quote.buyerPaymentBalance) < purchaseAmount(quote.price)) {
    return 'Insufficient USDC balance';
  }
  if (purchaseAmount(quote.buyerSolBalanceLamports) <
      purchaseAmount(quote.totalSolDebitLamports)) {
    return 'Insufficient SOL balance';
  }
  return null;
}

/// Every term of the reviewed quote is pinned. The two balances are not
/// terms: they are a snapshot, and may differ on the next read.
void assertCollectorCryptQuoteUnchanged(
  CollectorCryptBuyQuote reviewed,
  CollectorCryptBuyQuote built,
) {
  final before = reviewed.toJson()
    ..remove('buyerPaymentBalance')
    ..remove('buyerSolBalanceLamports');
  final after = built.toJson()
    ..remove('buyerPaymentBalance')
    ..remove('buyerSolBalanceLamports');
  if (!mapEquals(before, after)) {
    throw const AppFailure.validation(
      'The Collector Crypt listing or its cost changed. Review the new total before buying.',
    );
  }
}

typedef CollectorCryptReview = QuotedPurchaseReview<CollectorCryptBuyQuote>;

/// Collector Crypt's marketplace in the shared purchase flow: its quote and
/// build calls, and its checks on a quote.
class _CollectorCryptVenue
    implements QuotedPurchaseVenue<CollectorCryptBuyQuote> {
  const _CollectorCryptVenue(this._api);
  final MallowApiV2Client _api;

  @override
  String get name => 'Collector Crypt';

  @override
  String mintAccount(CollectorCryptBuyQuote quote) => quote.mintAccount;

  @override
  String unavailableMessage(String? reason) =>
      collectorCryptUnavailableMessage(reason);

  @override
  void validate(CollectorCryptBuyQuote quote) =>
      validateCollectorCryptQuote(quote);

  @override
  String? shortfall(CollectorCryptBuyQuote quote) =>
      collectorCryptShortfall(quote);

  /// The quote has no expiry: the transaction names the exact price, and the
  /// marketplace program refuses it when the listing's price is no longer that.
  @override
  bool isLive(CollectorCryptBuyQuote quote, DateTime now) => true;

  @override
  void assertUnchanged(
    CollectorCryptBuyQuote reviewed,
    CollectorCryptBuyQuote built,
  ) => assertCollectorCryptQuoteUnchanged(reviewed, built);

  @override
  Future<PurchaseQuoteAnswer<CollectorCryptBuyQuote>> quote(
    String mintAccount,
    String buyer,
  ) async {
    final result = (await _api.quoteCollectorCryptBuy(
      mintAccount,
      buyer,
    )).result;
    return (
      available: result.available,
      reason: result.reason,
      quote: result.quote,
    );
  }

  @override
  Future<BuiltPurchase<CollectorCryptBuyQuote>> build(
    CollectorCryptBuyQuote quote,
    String buyer,
  ) async {
    try {
      final built = (await _api.buyCollectorCryptTx(
        CollectorCryptBuyTxRequest(
          buyer: buyer,
          orderId: quote.orderId,
          // The exact reviewed price: the build and the program both refuse
          // any other.
          price: quote.price,
          maxSolDebitLamports: quote.totalSolDebitLamports,
        ),
      )).result;
      return (
        tx: built.tx,
        quote: built.quote,
        lastValidBlockHeight: built.lastValidBlockHeight,
      );
    } on DioException catch (error) {
      // A refused build (400, 409) explains itself in a sentence the copy
      // above knows, or in simulation logs it does not. Any other failure
      // (offline, a trade restriction's 403) keeps its own message.
      final status = error.response?.statusCode;
      if (status != 400 && status != 409) rethrow;
      final reason = AppFailure.from(error).message;
      AppLogger.info(_tag, 'build refused ($status): $reason');
      throw AppFailure.validation(collectorCryptUnavailableMessage(reason));
    }
  }
}

/// Buys a listing on Collector Crypt's marketplace through the shared purchase
/// flow. The submission lock and the journal of unresolved signatures are
/// [QuotedPurchaseCore]'s, shared with the Magic Eden purchase.
@lazySingleton
class CollectorCryptPurchaseService {
  CollectorCryptPurchaseService(MallowApiV2Client api, this._core)
    : _venue = _CollectorCryptVenue(api);

  final QuotedPurchaseCore _core;
  final _CollectorCryptVenue _venue;

  Future<PendingPurchase?> pending() => _core.pending();

  Future<CollectorCryptReview> review(String mintAccount) =>
      _core.review(_venue, mintAccount);

  Future<String> buy(CollectorCryptReview review, {VoidCallback? onSigned}) =>
      _core.buy(_venue, review, onSigned: onSigned);

  Future<PurchaseResolution> resolve(PendingPurchase entry) =>
      _core.resolve(entry);
}
