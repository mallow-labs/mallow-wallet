import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mallow_api/mallow_api.dart';
import 'package:mallow_wallet/core/data/mallow_tokens.dart';
import 'package:mallow_wallet/core/result/app_failure.dart';
import 'package:mallow_wallet/features/artwork/services/artwork_bloc.dart';
import 'package:mallow_wallet/features/market/services/quoted_purchase.dart';
import 'package:mallow_wallet/features/market/services/tensor_purchase.dart';
import 'package:mallow_wallet/features/market/widgets/tensor_purchase_sheet.dart';
import 'package:mallow_wallet/shared/widgets/mallow_button.dart';
import 'package:mocktail/mocktail.dart';

class _Service extends Mock implements TensorPurchaseService {}

const _artwork = ArtworkDetails(
  mintAccount: 'mint',
  title: 'Graded card',
  imageUrl: '',
  description: null,
  artistName: 'Phygitals',
  artistAddress: 'artist',
);
TensorReview _review({
  String royalty = '750000',
  String total = '16050000',
  String rent = '2545080',
}) => TensorReview(
  TensorBuyQuote(
    orderId: 'listing',
    mintAccount: 'mint',
    seller: 'seller',
    currencyMint: usdcMint,
    currencySymbol: 'USDC',
    currencyDecimals: 6,
    sellerPrice: '15000000',
    creatorRoyalty: royalty,
    tensorFee: '300000',
    totalPaymentAmount: total,
    mallowFeeLamports: '5000000',
    networkFeeLamports: '9000',
    rentLamports: rent,
    totalSolDebitLamports: '7554080',
    buyerPaymentBalance: '20000000',
    buyerSolBalanceLamports: '1000000000',
  ),
  'buyer',
  'wallet',
);

void main() {
  late _Service service;
  late TensorReview review;
  setUpAll(() {
    registerFallbackValue(_review());
    registerFallbackValue(
      const PendingPurchase(
        signature: 'sig',
        mintAccount: 'mint',
        buyer: 'buyer',
        lastValidBlockHeight: 100,
      ),
    );
  });
  setUp(() {
    service = _Service();
    review = _review();
    when(() => service.pending()).thenAnswer((_) async => null);
    when(() => service.review('mint')).thenAnswer((_) async => review);
  });
  Future<void> pump(WidgetTester tester) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: TensorPurchaseSheet(artwork: _artwork, service: service),
        ),
      ),
    );
    await tester.pumpAndSettle();
  }

  Finder button(String label) => find.widgetWithText(MallowButton, label);

  testWidgets(
    'review shows every USDC and SOL row, and a total that is their sum',
    (tester) async {
      await pump(tester);
      for (final label in [
        'Seller price',
        'Creator royalty',
        'Tensor fee',
        'mallow fee',
        'Estimated network fee',
        'Account rent',
        'Total cost',
      ]) {
        expect(find.text(label), findsOneWidget);
      }
      expect(find.text('15 USDC'), findsOneWidget);
      expect(find.text('0.75 USDC'), findsOneWidget);
      expect(find.text('0.3 USDC'), findsOneWidget);
      expect(find.text('0.005 SOL'), findsOneWidget);
      expect(find.text('16.05 USDC + 0.00755408 SOL'), findsOneWidget);
      expect(tester.takeException(), isNull);
      expect(tester.widget<MallowButton>(button('Buy')).onPressed, isNotNull);
    },
  );
  testWidgets('a listing with no royalty shows no royalty row', (tester) async {
    review = _review(royalty: '0', total: '15300000');
    await pump(tester);
    expect(find.text('Creator royalty'), findsNothing);
    expect(find.text('15.3 USDC + 0.00755408 SOL'), findsOneWidget);
  });
  testWidgets('a purchase that creates no account shows no rent row', (
    tester,
  ) async {
    review = _review(rent: '0');
    await pump(tester);
    expect(find.text('Account rent'), findsNothing);
    expect(find.text('Estimated network fee'), findsOneWidget);
  });
  testWidgets('shortfall disables buy while leaving quote refresh available', (
    tester,
  ) async {
    review = TensorReview(
      // Enough for the seller's price, not for the price with its fees.
      review.quote.copyWith(buyerPaymentBalance: '16049999'),
      'buyer',
      'wallet',
    );
    await pump(tester);
    expect(
      tester
          .widget<MallowButton>(button('Insufficient USDC balance'))
          .onPressed,
      isNull,
    );
    expect(
      tester.widget<MallowButton>(button('Refresh quote')).onPressed,
      isNotNull,
    );
  });
  testWidgets('unavailable quote shows reason and permits a fresh quote', (
    tester,
  ) async {
    when(
      () => service.review('mint'),
    ).thenThrow(AppFailure.validation(tensorUnavailableMessage('disabled')));
    await pump(tester);
    expect(find.text(tensorUnavailableMessage('disabled')), findsOneWidget);
    expect(button('Buy'), findsNothing);
    expect(button('Refresh quote'), findsOneWidget);
  });
  testWidgets(
    'pending purchase checks exact signature and blocks another buy',
    (tester) async {
      const entry = PendingPurchase(
        signature: 'pending-sig',
        mintAccount: 'mint',
        buyer: 'buyer',
        lastValidBlockHeight: 100,
      );
      when(() => service.pending()).thenAnswer((_) async => entry);
      when(
        () => service.resolve(entry),
      ).thenAnswer((_) async => PurchaseResolution.pending);
      await pump(tester);
      expect(find.text('Signature: pending-sig'), findsOneWidget);
      expect(button('Buy'), findsNothing);
      await tester.tap(button('Check transaction status'));
      await tester.pumpAndSettle();
      verify(() => service.resolve(entry)).called(2);
      verifyNever(() => service.review(any()));
    },
  );
  testWidgets('a pending purchase of another artwork resolves, then quotes', (
    tester,
  ) async {
    const entry = PendingPurchase(
      signature: 'other-sig',
      mintAccount: 'another-mint',
      buyer: 'buyer',
      lastValidBlockHeight: 100,
    );
    when(() => service.pending()).thenAnswer((_) async => entry);
    when(
      () => service.resolve(entry),
    ).thenAnswer((_) async => PurchaseResolution.confirmed);
    await pump(tester);
    // Its confirmation is not this card's purchase.
    expect(find.text('Artwork collected'), findsNothing);
    expect(button('Buy'), findsOneWidget);
  });
  testWidgets('approval disables taps then shows the collected result', (
    tester,
  ) async {
    final submitted = Completer<String>();
    when(
      () => service.buy(any(), onSigned: any(named: 'onSigned')),
    ).thenAnswer((_) => submitted.future);
    await pump(tester);
    await tester.tap(button('Buy'));
    await tester.pump();
    expect(tester.widget<MallowButton>(button('Buy')).isLoading, isTrue);
    expect(button('Close'), findsNothing);
    submitted.complete('signature');
    await tester.pumpAndSettle();
    expect(find.text('Artwork collected'), findsOneWidget);
    expect(button('Done'), findsOneWidget);
    verify(
      () => service.buy(review, onSigned: any(named: 'onSigned')),
    ).called(1);
  });
}
