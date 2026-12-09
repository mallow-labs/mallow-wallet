import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mallow_api/mallow_api.dart' show MallowApiClient;
import 'package:mallow_wallet/core/config/store_build.dart';
import 'package:mallow_wallet/core/network/das_api_service.dart';
import 'package:mallow_wallet/core/services/preferences_service.dart';
import 'package:mallow_wallet/core/services/token_metadata_service.dart';
import 'package:mallow_wallet/core/services/token_price_service.dart';
import 'package:mallow_wallet/di.dart';
import 'package:mallow_wallet/features/artwork/services/artwork_bloc.dart';
import 'package:mallow_wallet/features/artwork/widgets/sheets/artwork_collector_crypt_owner_sheet.dart';
import 'package:mocktail/mocktail.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../../../support/no_verified_list_database.dart';

// Cancelling is how the owner of a card listed on Collector Crypt gets full
// use of it back, so it is offered in every build, store builds included.
// The link out to the marketplace is the paid side and follows the commerce
// flag.

class _FakeMallowApiClient extends Fake implements MallowApiClient {}

const _artwork = ArtworkDetails(
  mintAccount: 'mint1',
  title: 'Graded card',
  imageUrl: '',
  description: null,
  artistName: 'A',
  artistAddress: 'artist1',
  price: 15000000,
  currency: 'EPjFWdd5AufqSSqeM2qN1xzybapC8G4wEGGkZwyTDt1v',
  listingType: ListingType.buyNow,
  lastSource: MarketSource.collectorCrypt,
);

void main() {
  setUpAll(() async {
    SharedPreferences.setMockInitialValues({});
    if (!sl.isRegistered<TokenMetadataService>()) {
      final prefs = await PreferencesService.create();
      sl.registerLazySingleton<TokenMetadataService>(
        () => TokenMetadataService(
          DasApiService(),
          prefs,
          NoVerifiedListDatabase(),
        ),
      );
    }
    if (!sl.isRegistered<TokenPriceService>()) {
      sl.registerLazySingleton<TokenPriceService>(
        () => TokenPriceService(_FakeMallowApiClient()),
      );
    }
  });
  tearDown(() => debugShowNftCommerceOverride = null);

  Future<void> pump(
    WidgetTester tester, {
    VoidCallback? onCancelListing,
    bool isLoading = false,
  }) async {
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: ArtworkCollectorCryptOwnerSheet(
            artwork: _artwork,
            onCancelListing: onCancelListing ?? () {},
            isLoading: isLoading,
          ),
        ),
      ),
    );
    await tester.pump();
  }

  testWidgets('offers the cancel, names the venue and links out', (
    tester,
  ) async {
    debugShowNftCommerceOverride = true;
    var cancelled = 0;
    await pump(tester, onCancelListing: () => cancelled++);
    expect(find.text('Listed on Collector Crypt'), findsOneWidget);
    expect(find.text('View on Collector Crypt'), findsOneWidget);
    // No Mallow listing management for a listing Mallow does not hold.
    expect(find.text('Update listing'), findsNothing);
    expect(find.text('Accept highest offer'), findsNothing);

    await tester.tap(find.text('Cancel listing'));
    await tester.pump();
    expect(cancelled, 1);
    expect(tester.takeException(), isNull);
  });

  testWidgets('with commerce hidden the cancel stays and the link goes', (
    tester,
  ) async {
    debugShowNftCommerceOverride = false;
    var cancelled = 0;
    await pump(tester, onCancelListing: () => cancelled++);
    expect(find.text('View on Collector Crypt'), findsNothing);
    await tester.tap(find.text('Cancel listing'));
    await tester.pump();
    expect(cancelled, 1);
  });

  testWidgets('the loading state disables the cancel', (tester) async {
    var cancelled = 0;
    await pump(tester, onCancelListing: () => cancelled++, isLoading: true);
    await tester.tap(find.text('Cancel listing'), warnIfMissed: false);
    await tester.pump();
    expect(cancelled, 0);
  });
}
