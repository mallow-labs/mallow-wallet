import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:mallow_wallet/core/models/account.dart';
import 'package:mallow_wallet/core/router/app_router.dart';
import 'package:mallow_wallet/core/router/auth_state_notifier.dart';
import 'package:mallow_wallet/core/services/avatar_service.dart';
import 'package:mallow_wallet/di.dart';
import 'package:mallow_wallet/features/accounts/screens/import_profile_screen.dart';
import 'package:mallow_wallet/features/accounts/services/profile_import_service.dart';
import 'package:mallow_wallet/features/accounts/widgets/watch_import_intro.dart';
import 'package:mallow_wallet/shared/theme/mallow_theme.dart';
import 'package:mallow_wallet/shared/widgets/mallow_button.dart';
import 'package:mocktail/mocktail.dart';

class _MockService extends Mock implements ProfileImportService {}

class _MockAuth extends Mock implements AuthStateNotifier {}

const _sol = 'HN7cABqLq46Es1jh92dQQisAq662SmxELLLsHHe4YWrH';
const _eth = '0x5aAeb6053F3E94C9b9A09f33669435E7Ef1BeAed';

const _alice = ImportableProfile(username: 'alice', addresses: [_sol, _eth]);
const _alicia = ImportableProfile(username: 'alicia', addresses: [_sol]);

WalletInfo _watch(String address) => WalletInfo(
  id: 'id-$address',
  address: address,
  name: 'Watch wallet',
  walletType: WalletType.viewOnly,
  chain: address.startsWith('0x') ? 'ethereum' : 'solana',
);

void main() {
  late _MockService service;
  late _MockAuth auth;

  setUpAll(() {
    registerFallbackValue(_alice);
  });

  setUp(() {
    service = _MockService();
    auth = _MockAuth();
    sl.registerSingleton<AuthStateNotifier>(auth);
    sl.registerSingleton<AvatarService>(AvatarService.forTest(Dio()));
    when(() => auth.hasCompletedOnboarding).thenReturn(true);
    when(() => service.search(any())).thenAnswer((_) async => const []);
    when(() => service.activate(any(), any())).thenAnswer((_) async {});
  });

  tearDown(() {
    sl.unregister<AuthStateNotifier>();
    sl.unregister<AvatarService>();
  });

  Future<void> pump(WidgetTester tester) async {
    tester.view.physicalSize = const Size(500, 1400);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final router = GoRouter(
      initialLocation: '/import',
      routes: [
        GoRoute(
          path: '/import',
          builder: (_, _) => ImportProfileScreen(service: service),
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
  }

  Future<void> type(WidgetTester tester, String text) async {
    await tester.enterText(find.byType(TextField), text);
    await tester.pump();
  }

  Future<void> tapContinue(WidgetTester tester) async {
    await tester.tap(find.byType(MallowButton));
    await tester.pump();
    await tester.pump();
  }

  testWidgets('explains the import with the subtitle left-aligned under the '
      'icon', (tester) async {
    await pump(tester);

    expect(find.text('Import mallow profile'), findsOneWidget);
    final subtitle = tester.widget<Text>(find.text(kImportProfileIntro));
    expect(subtitle.textAlign, TextAlign.start);
    // Starts at the field's left edge rather than being centred over it.
    expect(
      tester.getTopLeft(find.text(kImportProfileIntro)).dx,
      tester.getTopLeft(find.byType(WatchImportIntro)).dx,
    );
  });

  testWidgets('suggests profiles as the user types, after the debounce', (
    tester,
  ) async {
    when(
      () => service.search('ali'),
    ).thenAnswer((_) async => const [_alice, _alicia]);
    await pump(tester);

    await type(tester, '@ali');
    // Nothing is sent until the user stops typing.
    verifyNever(() => service.search(any()));

    await tester.pump(kProfileSearchDebounce);
    await tester.pump();

    expect(find.byKey(profileSuggestionKey('alice')), findsOneWidget);
    expect(find.byKey(profileSuggestionKey('alicia')), findsOneWidget);
    expect(find.text('2 wallets'), findsOneWidget);
    expect(find.text('1 wallet'), findsOneWidget);
  });

  testWidgets('does not search below the minimum length', (tester) async {
    await pump(tester);

    await type(tester, 'al');
    await tester.pump(kProfileSearchDebounce);

    verifyNever(() => service.search(any()));
  });

  testWidgets('says so when nothing matches', (tester) async {
    await pump(tester);

    await type(tester, 'nobody');
    await tester.pump(kProfileSearchDebounce);
    await tester.pump();

    expect(find.text('No profiles found'), findsOneWidget);
  });

  testWidgets('drops a slow response for text the user has since changed', (
    tester,
  ) async {
    when(() => service.search('ali')).thenAnswer((_) async {
      await Future<void>.delayed(const Duration(seconds: 2));
      return const [_alicia];
    });
    when(() => service.search('alice')).thenAnswer((_) async => const [_alice]);
    await pump(tester);

    await type(tester, 'ali');
    await tester.pump(kProfileSearchDebounce);
    await type(tester, 'alice');
    await tester.pump(kProfileSearchDebounce);
    await tester.pump(const Duration(seconds: 2));

    expect(find.byKey(profileSuggestionKey('alice')), findsOneWidget);
    expect(find.byKey(profileSuggestionKey('alicia')), findsNothing);
  });

  testWidgets('picking a suggestion fills the field, lists the wallets and '
      'imports that profile', (tester) async {
    when(() => service.search('ali')).thenAnswer((_) async => const [_alice]);
    when(() => service.importProfile(_alice)).thenAnswer(
      (_) async => ProfileImportResult(
        added: [_watch(_sol), _watch(_eth)],
        alreadyOnDevice: 0,
        backupFailed: false,
      ),
    );
    await pump(tester);

    await type(tester, 'ali');
    await tester.pump(kProfileSearchDebounce);
    await tester.pump();
    await tester.tap(find.byKey(profileSuggestionKey('alice')));
    await tester.pump();

    expect(
      tester.widget<TextField>(find.byType(TextField)).controller?.text,
      '@alice',
    );
    expect(find.text('Wallets to watch'), findsOneWidget);
    expect(find.text('Solana'), findsOneWidget);
    expect(find.text('Ethereum'), findsOneWidget);

    await tapContinue(tester);
    await tester.pumpAndSettle(const Duration(seconds: 5));

    // The picked profile is imported as it was offered: no second lookup.
    verifyNever(() => service.findByUsername(any()));
    verify(() => service.importProfile(_alice)).called(1);
    verify(() => service.activate(_alice, any())).called(1);
    expect(find.text('route:${AppRoutes.home}'), findsOneWidget);
  });

  testWidgets('a typed username is looked up exactly before importing', (
    tester,
  ) async {
    when(() => service.findByUsername('alice')).thenAnswer((_) async => _alice);
    when(() => service.importProfile(_alice)).thenAnswer(
      (_) async => ProfileImportResult(
        added: [_watch(_sol)],
        alreadyOnDevice: 1,
        backupFailed: false,
      ),
    );
    await pump(tester);

    await type(tester, '@alice');
    await tapContinue(tester);
    await tester.pumpAndSettle(const Duration(seconds: 5));

    verify(() => service.findByUsername('alice')).called(1);
    expect(find.text('route:${AppRoutes.home}'), findsOneWidget);
  });

  testWidgets('an edit after a pick discards the pick', (tester) async {
    when(() => service.search(any())).thenAnswer((_) async => const [_alice]);
    when(() => service.findByUsername('alicia')).thenAnswer((_) async => null);
    await pump(tester);

    await type(tester, 'ali');
    await tester.pump(kProfileSearchDebounce);
    await tester.pump();
    await tester.tap(find.byKey(profileSuggestionKey('alice')));
    await tester.pump();
    await type(tester, '@alicia');
    await tapContinue(tester);

    // Continue must import the profile named in the field, never the earlier
    // pick.
    verifyNever(() => service.importProfile(any()));
    expect(find.text('No mallow profile found for @alicia'), findsOneWidget);
  });

  testWidgets('tells an unknown username apart from a failed lookup', (
    tester,
  ) async {
    when(() => service.findByUsername('ghost')).thenAnswer((_) async => null);
    when(() => service.findByUsername('alice')).thenThrow(Exception('offline'));
    await pump(tester);

    await type(tester, 'ghost');
    await tapContinue(tester);
    expect(find.text('No mallow profile found for @ghost'), findsOneWidget);

    await type(tester, 'alice');
    await tapContinue(tester);
    expect(
      find.text('Could not look up that username. Please try again.'),
      findsOneWidget,
    );
    verifyNever(() => service.importProfile(any()));
  });

  testWidgets('stays on the screen when every wallet is already on the '
      'device', (tester) async {
    when(() => service.findByUsername('alice')).thenAnswer((_) async => _alice);
    when(() => service.importProfile(_alice)).thenAnswer(
      (_) async => const ProfileImportResult(
        added: [],
        alreadyOnDevice: 2,
        backupFailed: false,
      ),
    );
    await pump(tester);

    await type(tester, 'alice');
    await tapContinue(tester);

    expect(
      find.text('Every wallet linked to @alice is already on this device.'),
      findsOneWidget,
    );
    verifyNever(() => service.activate(any(), any()));
    expect(find.byType(ImportProfileScreen), findsOneWidget);
  });

  testWidgets('never shows the raw error when the import fails', (
    tester,
  ) async {
    when(() => service.findByUsername('alice')).thenAnswer((_) async => _alice);
    when(
      () => service.importProfile(_alice),
    ).thenThrow(Exception('keystore: secret detail'));
    await pump(tester);

    await type(tester, 'alice');
    await tapContinue(tester);

    expect(
      find.text('Could not import this profile. Please try again.'),
      findsOneWidget,
    );
    expect(find.textContaining('secret detail'), findsNothing);
  });

  testWidgets('as the first import on the device it continues into the '
      'app-lock setup', (tester) async {
    when(() => auth.hasCompletedOnboarding).thenReturn(false);
    when(() => service.findByUsername('alice')).thenAnswer((_) async => _alice);
    when(() => service.importProfile(_alice)).thenAnswer(
      (_) async => ProfileImportResult(
        added: [_watch(_sol)],
        alreadyOnDevice: 0,
        backupFailed: false,
      ),
    );
    await pump(tester);

    await type(tester, 'alice');
    await tapContinue(tester);
    await tester.pumpAndSettle();

    verify(auth.onWalletCreated).called(1);
    expect(find.text('route:${AppRoutes.biometricSetup}'), findsOneWidget);
  });
}
