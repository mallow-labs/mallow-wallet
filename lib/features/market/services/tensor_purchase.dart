import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart';
import 'package:injectable/injectable.dart';
import 'package:mallow_api/mallow_api.dart';

import '../../../core/data/mallow_tokens.dart';
import '../../../core/observability/app_logger.dart';
import '../../../core/result/app_failure.dart';
import 'quoted_purchase.dart';

const _tag = 'TensorPurchase';

/// User-facing copy for why a Tensor listing cannot be bought: the `reason` of
/// an unavailable quote, or the message of a refused build. The backend sends
/// a short code or a fixed sentence for the expected cases and
/// developer-facing text (simulation errors) for the rest, so only the known
/// ones are mapped and anything else gets the generic message. The raw reason
/// goes to the debug log only.
String tensorUnavailableMessage(String? reason) {
  const generic = 'This listing is not available for in-app purchase.';
  final code = reason?.trim() ?? '';
  return switch (code) {
    'disabled' =>
      'Tensor purchases are temporarily unavailable in the app. Try again later.',
    'no-active-order' ||
    'Listing is no longer available' ||
    'Listing has expired' =>
      'This artwork is no longer listed on Tensor. Refresh the listing.',
    'Listing is not available for public purchase' =>
      'This listing is reserved for another buyer.',
    'Listing price changed' =>
      'The price of this listing changed. Refresh the quote.',
    'You cannot buy your own listing' => 'You cannot buy your own listing.',
    'Not enough USDC to buy this listing' =>
      'Not enough USDC to buy this listing.',
    _ => generic,
  };
}

/// The quote's currency must be USDC with six decimals: the app buys only the
/// USDC listings the backend indexes. Amounts are shown in these decimals, so
/// anything else would misstate the price.
void validateTensorQuote(TensorBuyQuote quote) {
  if (quote.currencyMint != usdcMint || quote.currencyDecimals != 6) {
    throw const AppFailure.validation(
      'This payment currency is not supported.',
    );
  }
  for (final raw in [
    quote.sellerPrice,
    quote.creatorRoyalty,
    quote.tensorFee,
    quote.totalPaymentAmount,
    quote.mallowFeeLamports,
    quote.networkFeeLamports,
    quote.rentLamports,
    quote.totalSolDebitLamports,
    quote.buyerPaymentBalance,
    quote.buyerSolBalanceLamports,
  ]) {
    purchaseAmount(raw);
  }
  // The total is what the buyer approves. A total that is not the sum of the
  // rows shown above it would let the breakdown and the debit disagree.
  if (purchaseAmount(quote.totalPaymentAmount) !=
      purchaseAmount(quote.sellerPrice) +
          purchaseAmount(quote.creatorRoyalty) +
          purchaseAmount(quote.tensorFee)) {
    throw const AppFailure.validation(
      'The Tensor quote does not add up. Refresh the quote.',
    );
  }
}

/// On Tensor the buyer pays the seller's price, the creator royalty and
/// Tensor's fee, all in USDC (`totalPaymentAmount`), and SOL for mallow's fee,
/// the network fee and rent (`totalSolDebitLamports`).
String? tensorShortfall(TensorBuyQuote quote) {
  validateTensorQuote(quote);
  if (purchaseAmount(quote.buyerPaymentBalance) <
      purchaseAmount(quote.totalPaymentAmount)) {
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
void assertTensorQuoteUnchanged(TensorBuyQuote reviewed, TensorBuyQuote built) {
  final before = reviewed.toJson()
    ..remove('buyerPaymentBalance')
    ..remove('buyerSolBalanceLamports');
  final after = built.toJson()
    ..remove('buyerPaymentBalance')
    ..remove('buyerSolBalanceLamports');
  if (!mapEquals(before, after)) {
    throw const AppFailure.validation(
      'The Tensor listing or its cost changed. Review the new total before buying.',
    );
  }
}

typedef TensorReview = QuotedPurchaseReview<TensorBuyQuote>;

/// Tensor's marketplace in the shared purchase flow: its quote and build
/// calls, and its checks on a quote.
class _TensorVenue implements QuotedPurchaseVenue<TensorBuyQuote> {
  const _TensorVenue(this._api);
  final MallowApiV2Client _api;

  @override
  String get name => 'Tensor';

  @override
  String mintAccount(TensorBuyQuote quote) => quote.mintAccount;

  @override
  String unavailableMessage(String? reason) => tensorUnavailableMessage(reason);

  @override
  void validate(TensorBuyQuote quote) => validateTensorQuote(quote);

  @override
  String? shortfall(TensorBuyQuote quote) => tensorShortfall(quote);

  /// The quote has no expiry: the build re-reads the listing and refuses a
  /// changed price or total, and the marketplace program refuses to take more
  /// than the transaction's maximum.
  @override
  bool isLive(TensorBuyQuote quote, DateTime now) => true;

  @override
  void assertUnchanged(TensorBuyQuote reviewed, TensorBuyQuote built) =>
      assertTensorQuoteUnchanged(reviewed, built);

  @override
  Future<PurchaseQuoteAnswer<TensorBuyQuote>> quote(
    String mintAccount,
    String buyer,
  ) async {
    final result = (await _api.quoteTensorBuy(mintAccount, buyer)).result;
    return (
      available: result.available,
      reason: result.reason,
      quote: result.quote,
    );
  }

  @override
  Future<BuiltPurchase<TensorBuyQuote>> build(
    TensorBuyQuote quote,
    String buyer,
  ) async {
    try {
      final built = (await _api.buyTensorTx(
        TensorBuyTxRequest(
          buyer: buyer,
          orderId: quote.orderId,
          // The reviewed terms: the build refuses a listing whose price or
          // total changed since the quote.
          sellerPrice: quote.sellerPrice,
          totalPaymentAmount: quote.totalPaymentAmount,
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
      // above knows, or in simulation errors it does not. Any other failure
      // (offline, a trade restriction's 403, the purchase switch's 503) keeps
      // its own message.
      final status = error.response?.statusCode;
      if (status != 400 && status != 409) rethrow;
      final reason = AppFailure.from(error).message;
      AppLogger.info(_tag, 'build refused ($status): $reason');
      throw AppFailure.validation(tensorUnavailableMessage(reason));
    }
  }
}

/// Buys a USDC listing on Tensor's marketplace through the shared purchase
/// flow. The submission lock and the journal of unresolved signatures are
/// [QuotedPurchaseCore]'s, shared with the other quoted venues.
@lazySingleton
class TensorPurchaseService {
  TensorPurchaseService(MallowApiV2Client api, this._core)
    : _venue = _TensorVenue(api);

  final QuotedPurchaseCore _core;
  final _TensorVenue _venue;

  Future<PendingPurchase?> pending() => _core.pending();

  Future<TensorReview> review(String mintAccount) =>
      _core.review(_venue, mintAccount);

  Future<String> buy(TensorReview review, {VoidCallback? onSigned}) =>
      _core.buy(_venue, review, onSigned: onSigned);

  Future<PurchaseResolution> resolve(PendingPurchase entry) =>
      _core.resolve(entry);
}
