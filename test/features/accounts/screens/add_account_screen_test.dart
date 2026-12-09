import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:mallow_wallet/core/models/account.dart';
import 'package:mallow_wallet/core/router/app_router.dart';
import 'package:mallow_wallet/core/services/seed_vault_service.dart';
import 'package:mallow_wallet/core/services/wallet_repository.dart';
import 'package:mallow_wallet/di.dart';
import 'package:mallow_wallet/features/accounts/screens/add_account_screen.dart';
import 'package:mallow_wallet/features/accounts/screens/import_profile_screen.dart';
import 'package:mallow_wallet/features/accounts/screens/watch_address_screen.dart';
import 'package:mallow_wallet/features/accounts/widgets/watch_import_intro.dart';
import 'package:mallow_wallet/features/onboarding/widgets/import_wallet_menu.dart';
import 'package:mallow_wallet/shared/theme/mallow_theme.dart';
import 'package:mallow_wallet/shared/widgets/mallow_button.dart';
import 'package:mallow_wallet/shared/widgets/mallow_pill_field.dart';
import 'package:mocktail/mocktail.dart';

class _MockSeedVault extends Mock implements SeedVaultService {}

class _MockRepo extends Mock implements WalletRepository {}

void main() {
  late _MockRepo repo;

  setUp(() {
    final seedVault = _MockSeedVault();
    repo = _MockRepo();
    sl.registerSingleton<SeedVaultService>(seedVault);
    sl.registerSingleton<WalletRepository>(repo);
    when(seedVault.isAvailable).thenAnswer((_) async => false);
    when(repo.getAccountViews).thenAnswer((_) async => const <Account>[]);
  });

  tearDown(() {
    sl.unregister<SeedVaultService>();
    sl.unregister<WalletRepository>();
  });

  /// Pumps [home] under a router whose destinations are stubs, so a tap can be
  /// asserted by the route it lands on.
  Future<void> pump(WidgetTester tester, Widget home) async {
    tester.view.physicalSize = const Size(500, 1400);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final router = GoRouter(
      initialLocation: '/start',
      routes: [
        GoRoute(path: '/start', builder: (_, _) => home),
        for (final route in [
          AppRoutes.importWallet,
          AppRoutes.importAccountSeed,
          AppRoutes.importPrivateKeyGlobal,
          AppRoutes.importPrivateKey,
          AppRoutes.watchAddressGlobal,
          AppRoutes.watchAddress,
          AppRoutes.importProfileGlobal,
        ])
          GoRoute(path: route, builder: (_, _) => Text('route:$route')),
      ],
    );
    addTearDown(router.dispose);
    await tester.pumpWidget(
      MaterialApp.router(theme: MallowTheme.lightTheme, routerConfig: router),
    );
    await tester.pumpAndSettle();
  }

  Future<void> tapRow(WidgetTester tester, String label) async {
    await tester.tap(find.text(label));
    await tester.pumpAndSettle();
  }

  group('Add account (Menu > Add wallet)', () {
    testWidgets('lists "Import mallow profile", which opens the profile '
        'import', (tester) async {
      await pump(tester, const AddAccountScreen());

      expect(find.text('Add account'), findsOneWidget);
      expect(find.text('Create new account'), findsOneWidget);
      await tapRow(tester, 'Import mallow profile');

      expect(
        find.text('route:${AppRoutes.importProfileGlobal}'),
        findsOneWidget,
      );
    });
  });

  group('Welcome > "I already have a wallet"', () {
    testWidgets('the sheet offers the recovery phrase and "More options", and '
        'nothing else below the social buttons', (tester) async {
      final taps = <String>[];
      await pump(
        tester,
        Scaffold(
          body: ImportWalletMenu(
            onGoogleSignIn: () async => null,
            onAppleSignIn: () async => null,
            onRecoveryPhraseTap: () => taps.add('phrase'),
            onMoreOptionsTap: () => taps.add('more'),
          ),
        ),
      );

      final phrase = find.widgetWithText(MallowButton, 'Use a recovery phrase');
      final more = find.widgetWithText(MallowButton, 'More options');
      expect(
        tester.widget<MallowButton>(phrase).variant,
        MallowButtonVariant.primary,
      );
      expect(
        tester.widget<MallowButton>(more).variant,
        MallowButtonVariant.secondary,
      );
      // The primary action sits above the secondary one.
      expect(
        tester.getTopLeft(phrase).dy,
        lessThan(tester.getTopLeft(more).dy),
      );
      for (final gone in [
        'Use a private key',
        'Use a hardware wallet',
        'Use Seed Vault',
      ]) {
        expect(find.text(gone), findsNothing);
      }

      await tester.tap(phrase);
      await tester.tap(more);
      expect(taps, ['phrase', 'more']);
    });

    testWidgets('"More options" lists every import, without the rows that '
        'need a wallet already on the device', (tester) async {
      await pump(tester, const AddAccountScreen(isOnboarding: true));

      expect(find.text('Import wallet'), findsOneWidget);
      for (final row in [
        'Import recovery phrase',
        'Import private key',
        'Connect hardware wallet',
        'Watch address',
        'Import mallow profile',
      ]) {
        expect(find.text(row), findsOneWidget);
      }
      expect(find.text('Create new account'), findsNothing);
      expect(find.text('Import wallets from recovery phrase'), findsNothing);
      // No wallet yet, so there is no phrase list to read.
      verifyNever(repo.getAccountViews);
    });

    // During onboarding the device holds no wallet, and the router sends any
    // route outside its allowlist back to the welcome screen: a row that
    // pushed an `/accounts/...` path would appear to do nothing.
    for (final (row, route) in [
      ('Import recovery phrase', AppRoutes.importWallet),
      ('Import private key', AppRoutes.importPrivateKeyGlobal),
      ('Watch address', AppRoutes.watchAddressGlobal),
      ('Import mallow profile', AppRoutes.importProfileGlobal),
    ]) {
      testWidgets('"$row" opens a route the no-wallet guard lets through', (
        tester,
      ) async {
        await pump(tester, const AddAccountScreen(isOnboarding: true));

        await tapRow(tester, row);

        expect(find.text('route:$route'), findsOneWidget);
        expect(
          isWalletImportLocation(route) || route.startsWith('/onboarding/'),
          isTrue,
        );
      });
    }
  });

  group('Watch address', () {
    testWidgets('the subtitle is left-aligned, with more room under the icon '
        'than above the field', (tester) async {
      await pump(tester, const WatchAddressScreen(accountId: ''));

      const subtitle = kWatchAddressIntro;
      // The same closing sentence as the profile import.
      expect(subtitle, endsWith(kViewOnlyNotice));
      expect(kImportProfileIntro, endsWith(kViewOnlyNotice));
      expect(
        tester.widget<Text>(find.text(subtitle)).textAlign,
        TextAlign.start,
      );
      final intro = find.byType(WatchImportIntro);
      final field = find.byType(MallowPillField);
      // Left edge of the subtitle is the left edge of the field.
      expect(
        tester.getTopLeft(find.text(subtitle)).dx,
        tester.getTopLeft(field).dx,
      );
      final iconBottom =
          tester.getTopLeft(intro).dy + WatchImportIntro.iconSize;
      final gapUnderIcon =
          tester.getTopLeft(find.text(subtitle)).dy - iconBottom;
      final gapAboveField =
          tester.getTopLeft(field).dy -
          tester.getBottomLeft(find.text(subtitle)).dy;
      expect(gapUnderIcon, MallowTheme.spacingLg);
      expect(gapAboveField, MallowTheme.spacing12);
    });
  });
}
