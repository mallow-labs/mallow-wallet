import 'dart:async';
import 'dart:io';

import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:mallow_api/mallow_api.dart' as api;
import 'package:mallow_wallet/core/network/auth_service.dart';
import 'package:mallow_wallet/core/services/avatar_service.dart';
import 'package:mallow_wallet/core/services/twitter_connect_notifier.dart';
import 'package:mallow_wallet/core/services/wallet_repository.dart';
import 'package:mallow_wallet/core/session/session_manager.dart';
import 'package:mallow_wallet/di.dart';
import 'package:mallow_wallet/features/portfolio/data/ethereum_token_service.dart';
import 'package:mallow_wallet/features/portfolio/data/portfolio_repository.dart';
import 'package:mallow_wallet/features/portfolio/data/tezos_token_service.dart';
import 'package:mallow_wallet/features/portfolio/data/token_repository.dart';
import 'package:mallow_wallet/features/profile/data/user_profile_repository.dart';
import 'package:mallow_wallet/features/profile/screens/edit_profile_screen.dart';
import 'package:mallow_wallet/features/wallets/services/profile_lookup_service.dart';
import 'package:mallow_wallet/features/wallets/services/wallet_link_service.dart';
import 'package:mocktail/mocktail.dart';

class _MockDio extends Mock implements Dio {}

class _MockRepo extends Mock implements UserProfileRepository {}

class _MockAuth extends Mock implements AuthService {}

class _MockSession extends Mock implements SessionManager {}

class _MockWalletRepo extends Mock implements WalletRepository {}

class _MockLookup extends Mock implements ProfileLookupService {}

class _MockWalletLink extends Mock implements WalletLinkService {}

class _MockTokenRepo extends Mock implements TokenRepository {}

class _MockEthTokens extends Mock implements EthereumTokenService {}

class _MockTezosTokens extends Mock implements TezosTokenService {}

class _MockPortfolio extends Mock implements PortfolioRepository {}

class _MockTwitter extends Mock implements TwitterConnectNotifier {}

/// The "Include my profile in the mallow API" toggle on the last step of the
/// profile editor. Its value lives on `updateSettings`, not `updateProfile`.
/// A flip sends `apiDistribution` alone: the route leaves an absent
/// `disabledChains` as it is, and a list the screen read earlier could undo a
/// chain change made since elsewhere. An untouched screen must not write the
/// setting at all.
void main() {
  const apiLabel = 'Include my profile in the mallow API';

  late _MockRepo repo;
  late _MockAuth auth;
  late _MockSession session;
  late _MockWalletRepo walletRepo;
  late _MockTwitter twitter;
  late StreamController<TwitterConnectStatus> twitterResults;

  // What the profile write returns: the backend's current settings, which
  // include a chain the user switched off elsewhere.
  const savedUser = api.User(
    addresses: ['ADDR'],
    username: 'ada',
    imageUrl: 'https://cdn.example/ada.png',
    disabledChains: ['tezos'],
  );

  setUpAll(() {
    registerFallbackValue(<String>[]);
    registerFallbackValue(const api.User());
    if (!sl.isRegistered<AvatarService>()) {
      sl.registerLazySingleton<AvatarService>(
        () => AvatarService.forTest(_MockDio(), cacheDir: Directory.systemTemp),
      );
    }
  });

  void register<T extends Object>(T instance) {
    if (sl.isRegistered<T>()) sl.unregister<T>();
    sl.registerSingleton<T>(instance);
  }

  setUp(() {
    repo = _MockRepo();
    auth = _MockAuth();
    session = _MockSession();
    walletRepo = _MockWalletRepo();
    twitter = _MockTwitter();
    twitterResults = StreamController<TwitterConnectStatus>.broadcast();

    register<UserProfileRepository>(repo);
    register<AuthService>(auth);
    register<SessionManager>(session);
    register<WalletRepository>(walletRepo);
    register<ProfileLookupService>(_MockLookup());
    register<WalletLinkService>(_MockWalletLink());
    register<TokenRepository>(_MockTokenRepo());
    register<EthereumTokenService>(_MockEthTokens());
    register<TezosTokenService>(_MockTezosTokens());
    register<PortfolioRepository>(_MockPortfolio());
    register<TwitterConnectNotifier>(twitter);

    when(() => auth.currentUser).thenReturn(savedUser);
    when(() => auth.currentUserDetails).thenReturn(const api.UserDetails());
    when(() => auth.currentAddress).thenReturn('ADDR');
    when(() => twitter.results).thenAnswer((_) => twitterResults.stream);
    when(() => twitter.completing).thenReturn(ValueNotifier(false));
    // An offline wallet lookup still lets an edit through to the last step,
    // with no wallet changes to apply.
    when(() => walletRepo.getAccountViews()).thenThrow(Exception('offline'));
    when(() => session.activeProfile).thenReturn(null);
    when(
      () => session.applyProfileEdit(
        username: any(named: 'username'),
        displayName: any(named: 'displayName'),
        imageUrl: any(named: 'imageUrl'),
      ),
    ).thenAnswer((_) async {});
    when(
      () => repo.updateProfile(
        username: any(named: 'username'),
        displayName: any(named: 'displayName'),
        bio: any(named: 'bio'),
        website: any(named: 'website'),
        marketingUpdates: any(named: 'marketingUpdates'),
        disableEmailNotifications: any(named: 'disableEmailNotifications'),
        clearEmail: any(named: 'clearEmail'),
        pfp: any(named: 'pfp'),
        banner: any(named: 'banner'),
      ),
    ).thenAnswer(
      (_) async => const api.UserWithDetailsResult(
        user: savedUser,
        userDetails: api.UserDetails(),
      ),
    );
    when(
      () => repo.updateSettings(
        any(),
        apiDistribution: any(named: 'apiDistribution'),
      ),
    ).thenAnswer(
      (call) async => api.UserWithDetailsResult(
        user: savedUser.copyWith(
          apiDistribution: call.namedArguments[#apiDistribution] as bool,
        ),
        userDetails: const api.UserDetails(),
      ),
    );
  });

  tearDown(() async {
    await twitterResults.close();
    for (final unregister in [
      sl.unregister<UserProfileRepository>,
      sl.unregister<AuthService>,
      sl.unregister<SessionManager>,
      sl.unregister<WalletRepository>,
      sl.unregister<ProfileLookupService>,
      sl.unregister<WalletLinkService>,
      sl.unregister<TokenRepository>,
      sl.unregister<EthereumTokenService>,
      sl.unregister<TezosTokenService>,
      sl.unregister<PortfolioRepository>,
      sl.unregister<TwitterConnectNotifier>,
    ]) {
      unregister();
    }
  });

  /// The image placeholders shimmer for as long as a load is pending, so
  /// `pumpAndSettle` never returns: pump through the step transitions instead.
  Future<void> settle(WidgetTester tester) async {
    for (var i = 0; i < 10; i++) {
      await tester.pump(const Duration(milliseconds: 100));
    }
  }

  /// Opens the editor and walks to its last step.
  Future<void> openLastStep(WidgetTester tester) async {
    final router = GoRouter(
      routes: [
        GoRoute(path: '/', builder: (_, _) => const SizedBox.shrink()),
        GoRoute(path: '/edit', builder: (_, _) => const EditProfileScreen()),
      ],
    );
    addTearDown(router.dispose);
    // Tall enough that the last step's lazy list builds every row, the API
    // toggle and its help text included.
    tester.view.physicalSize = const Size(1200, 4000);
    tester.view.devicePixelRatio = 2;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(MaterialApp.router(routerConfig: router));
    unawaited(router.push('/edit'));
    await settle(tester);
    for (var i = 0; i < 3; i++) {
      await tester.tap(find.text('Next'));
      await settle(tester);
    }
    expect(find.text('Save Profile'), findsOneWidget);
  }

  Future<void> save(WidgetTester tester) async {
    await tester.tap(find.text('Save Profile'));
    await settle(tester);
  }

  testWidgets('turning it off sends apiDistribution: false and no chains', (
    tester,
  ) async {
    await openLastStep(tester);
    expect(
      find.textContaining('you earn half of what they pay'),
      findsOneWidget,
    );

    await tester.tap(find.text(apiLabel));
    await settle(tester);
    expect(
      find.textContaining('Paid API calls leave your profile out'),
      findsOneWidget,
    );

    await save(tester);

    verify(() => repo.updateSettings(null, apiDistribution: false)).called(1);
    verify(
      () => auth.applyProfileUpdate(
        any(
          that: isA<api.User>().having(
            (u) => u.apiDistribution,
            'apiDistribution',
            false,
          ),
        ),
        any(),
      ),
    ).called(1);
  });

  testWidgets('an untouched screen never sends apiDistribution', (
    tester,
  ) async {
    await openLastStep(tester);

    await save(tester);

    verify(
      () => repo.updateProfile(
        username: any(named: 'username'),
        displayName: any(named: 'displayName'),
        bio: any(named: 'bio'),
        website: any(named: 'website'),
        marketingUpdates: any(named: 'marketingUpdates'),
        disableEmailNotifications: any(named: 'disableEmailNotifications'),
        clearEmail: any(named: 'clearEmail'),
        pfp: any(named: 'pfp'),
        banner: any(named: 'banner'),
      ),
    ).called(1);
    verifyNever(
      () => repo.updateSettings(
        any(),
        apiDistribution: any(named: 'apiDistribution'),
      ),
    );
  });

  testWidgets('the toggle starts from the stored value', (tester) async {
    when(
      () => auth.currentUser,
    ).thenReturn(savedUser.copyWith(apiDistribution: false));

    await openLastStep(tester);

    expect(
      find.textContaining('Paid API calls leave your profile out'),
      findsOneWidget,
    );
    await save(tester);
    verifyNever(
      () => repo.updateSettings(
        any(),
        apiDistribution: any(named: 'apiDistribution'),
      ),
    );
  });
}
