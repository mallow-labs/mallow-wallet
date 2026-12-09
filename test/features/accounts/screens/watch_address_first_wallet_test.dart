import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:mallow_wallet/core/models/account.dart';
import 'package:mallow_wallet/core/router/app_router.dart';
import 'package:mallow_wallet/core/router/auth_state_notifier.dart';
import 'package:mallow_wallet/core/services/wallet_repository.dart';
import 'package:mallow_wallet/core/session/session_manager.dart';
import 'package:mallow_wallet/di.dart';
import 'package:mallow_wallet/features/accounts/screens/watch_address_screen.dart';
import 'package:mallow_wallet/shared/theme/mallow_theme.dart';
import 'package:mallow_wallet/shared/widgets/mallow_button.dart';
import 'package:mocktail/mocktail.dart';

class _MockRepo extends Mock implements WalletRepository {}

class _MockSession extends Mock implements SessionManager {}

class _MockAuth extends Mock implements AuthStateNotifier {}

const _sol = 'HN7cABqLq46Es1jh92dQQisAq662SmxELLLsHHe4YWrH';

/// The watch screen is reachable from the welcome screen's "More options", so
/// a watch address can be the first wallet on the device. It then has to do
/// what every other first import does: tell the router a wallet exists and
/// continue into the app-lock setup. Going to home instead would be bounced
/// back to the welcome screen, with the wallet already stored.
void main() {
  late _MockRepo repo;
  late _MockSession session;
  late _MockAuth auth;

  setUp(() {
    repo = _MockRepo();
    session = _MockSession();
    auth = _MockAuth();
    sl.registerSingleton<WalletRepository>(repo);
    sl.registerSingleton<SessionManager>(session);
    sl.registerSingleton<AuthStateNotifier>(auth);
    when(repo.getAllWallets).thenAnswer((_) async => const []);
    when(() => repo.addViewOnlyWallet(any(), any())).thenAnswer(
      (_) async => const WalletInfo(
        id: 'watch-1',
        address: _sol,
        name: 'Watch wallet 1',
        walletType: WalletType.viewOnly,
        chain: 'solana',
        accountId: 'acct-1',
      ),
    );
    when(
      () => session.activeProfileContainsAnyAddress(any()),
    ).thenReturn(false);
    when(() => session.switchToWallet(any())).thenAnswer((_) async {});
    when(() => session.adoptImportedProfile()).thenAnswer((_) async => false);
  });

  tearDown(() {
    sl.unregister<WalletRepository>();
    sl.unregister<SessionManager>();
    sl.unregister<AuthStateNotifier>();
  });

  Future<void> addWatchAddress(WidgetTester tester) async {
    tester.view.physicalSize = const Size(500, 1400);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final router = GoRouter(
      initialLocation: AppRoutes.watchAddressGlobal,
      routes: [
        GoRoute(
          path: AppRoutes.watchAddressGlobal,
          builder: (_, _) => const WatchAddressScreen(accountId: ''),
        ),
        for (final route in [AppRoutes.home, AppRoutes.biometricSetup])
          GoRoute(path: route, builder: (_, _) => Text('route:$route')),
      ],
    );
    addTearDown(router.dispose);
    await tester.pumpWidget(
      MaterialApp.router(theme: MallowTheme.lightTheme, routerConfig: router),
    );
    await tester.pumpAndSettle();

    await tester.enterText(find.byType(TextField), _sol);
    await tester.pump();
    await tester.tap(find.byType(MallowButton));
    await tester.pumpAndSettle(const Duration(seconds: 5));
  }

  testWidgets('as the first wallet it continues into the app-lock setup', (
    tester,
  ) async {
    when(() => auth.hasCompletedOnboarding).thenReturn(false);

    await addWatchAddress(tester);

    verify(() => repo.addViewOnlyWallet(_sol, 'Watch wallet 1')).called(1);
    verify(auth.onWalletCreated).called(1);
    // A watched address that belongs to a mallow profile opens on the
    // profile; the session decides, the screen only asks.
    verify(() => session.adoptImportedProfile()).called(1);
    expect(find.text('route:${AppRoutes.biometricSetup}'), findsOneWidget);
  });

  testWidgets('on an onboarded device it returns home as before', (
    tester,
  ) async {
    when(() => auth.hasCompletedOnboarding).thenReturn(true);

    await addWatchAddress(tester);

    verifyNever(auth.onWalletCreated);
    // After onboarding an import adds to a session the user already chose.
    verifyNever(() => session.adoptImportedProfile());
    expect(find.text('route:${AppRoutes.home}'), findsOneWidget);
  });
}
