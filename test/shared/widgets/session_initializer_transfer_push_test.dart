import 'package:bloc_test/bloc_test.dart';
import 'package:flutter/material.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:mallow_api/mallow_api.dart' as api;
import 'package:mallow_wallet/core/network/auth_service.dart';
import 'package:mallow_wallet/core/router/app_router.dart';
import 'package:mallow_wallet/core/security/app_lock_bloc.dart';
import 'package:mallow_wallet/core/services/deep_link_handler_registry.dart';
import 'package:mallow_wallet/core/services/pending_evm_tx_tracker.dart';
import 'package:mallow_wallet/core/services/post_session_action_registry.dart';
import 'package:mallow_wallet/core/services/push_notification_service.dart';
import 'package:mallow_wallet/core/services/wallet_repository.dart';
import 'package:mallow_wallet/core/session/session_manager.dart';
import 'package:mallow_wallet/di.dart';
import 'package:mallow_wallet/features/activity/data/activity_repository.dart';
import 'package:mallow_wallet/features/cast/services/cast_bloc.dart';
import 'package:mallow_wallet/shared/theme/mallow_theme.dart';
import 'package:mallow_wallet/shared/utils/notification_link.dart';
import 'package:mallow_wallet/shared/widgets/session_initializer.dart';
import 'package:mocktail/mocktail.dart';

// A tapped push reaches the widget layer as a destination string. Most are
// routes, handed to the router. A received transfer is not a route: handed to
// the router it would land on a bare activity page with nothing drilled into,
// in whatever session happened to be active. It has to open the activity
// sheet over home instead, both when the app was running and when the tap
// started it. One artwork goes to its page, as every other artwork push does.

const _wallet = '9WzDXwBbmkg8ZTbNMqUxvQRAyrZzDsGYdLVL9zYtAWWM';

class _MockSession extends Mock implements SessionManager {}

class _MockAuth extends Mock implements AuthService {}

class _MockPush extends Mock implements PushNotificationService {}

class _MockWallets extends Mock implements WalletRepository {}

class _MockFeed extends Mock implements ActivityRepository {}

class _MockTracker extends Mock implements PendingEvmTxTracker {}

class _MockCast extends MockBloc<CastEvent, CastState> implements CastBloc {}

class _MockLock extends MockBloc<AppLockEvent, AppLockState>
    implements AppLockBloc {}

void main() {
  late ValueNotifier<String?> pending;
  late _MockPush push;
  late _MockLock lock;
  late GoRouter router;

  final destination = const ReceivedTransferTarget(
    recipient: _wallet,
    txId: 'TX1',
  ).toDestination();

  setUpAll(() => registerFallbackValue(<String>[]));

  setUp(() async {
    await sl.reset();

    final session = _MockSession();
    when(() => session.restore()).thenAnswer((_) async {});
    when(() => session.restoreActiveProfile()).thenAnswer((_) async {});
    when(() => session.warmProfileLookup()).thenAnswer((_) async {});
    when(() => session.sessionWallets).thenReturn(const []);
    when(() => session.apiOwnerAddresses).thenReturn([_wallet]);
    when(() => session.signableSessionAddresses).thenReturn({_wallet});

    final auth = _MockAuth();
    when(
      () => auth.initializeSession(),
    ).thenAnswer((_) async => const api.LoginResult(user: api.User()));
    when(() => auth.currentAddress).thenReturn(_wallet);

    pending = ValueNotifier<String?>(null);
    push = _MockPush();
    when(() => push.pendingDeepLink).thenReturn(pending);
    when(() => push.initialize()).thenAnswer((_) async {});
    when(() => push.syncIfStale()).thenAnswer((_) async {});

    lock = _MockLock();
    when(() => lock.state).thenReturn(const AppLockState.unlocked());
    when(() => lock.stream).thenAnswer((_) => const Stream.empty());
    final cast = _MockCast();
    when(() => cast.state).thenReturn(const CastState.idle());
    when(() => cast.stream).thenAnswer((_) => const Stream.empty());

    final wallets = _MockWallets();
    when(() => wallets.getActiveSelection()).thenAnswer((_) async => null);
    final feed = _MockFeed();
    when(
      () => feed.getCachedActivities(any(), limit: any(named: 'limit')),
    ).thenAnswer((_) async => <api.Activity>[]);
    when(() => feed.cacheActivities(any(), any())).thenAnswer((_) async {});
    when(
      () => feed.getActivities(
        addresses: any(named: 'addresses'),
        page: any(named: 'page'),
        limit: any(named: 'limit'),
        types: any(named: 'types'),
        before: any(named: 'before'),
      ),
    ).thenAnswer(
      (_) async => const api.ActivityListResponse(
        result: [],
        pagination: api.ActivityPagination(page: 0, limit: 50, hasMore: false),
      ),
    );
    final tracker = _MockTracker();
    when(() => tracker.watch()).thenAnswer((_) => Stream.value(const []));
    when(() => tracker.refreshNow()).thenAnswer((_) async {});

    sl
      ..registerSingleton<SessionManager>(session)
      ..registerSingleton<AuthService>(auth)
      ..registerSingleton<PushNotificationService>(push)
      ..registerSingleton<PostSessionActionRegistry>(
        PostSessionActionRegistry(),
      )
      ..registerSingleton<CastBloc>(cast)
      ..registerSingleton<WalletRepository>(wallets)
      ..registerSingleton<ActivityRepository>(feed)
      ..registerSingleton<PendingEvmTxTracker>(tracker);
  });

  tearDown(() async {
    router.dispose();
    await sl.reset();
  });

  /// The app with its session wrapper on a screen above home, as a tab page
  /// the user navigated away from home on would be.
  Future<void> pumpApp(WidgetTester tester) async {
    router = GoRouter(
      navigatorKey: AppRoutes.rootNavigatorKey,
      initialLocation: '/elsewhere',
      routes: [
        GoRoute(
          path: AppRoutes.home,
          builder: (_, _) => const Scaffold(body: Text('home')),
          routes: [
            GoRoute(
              path: 'elsewhere',
              builder: (_, _) => const Scaffold(
                body: SessionInitializer(child: Text('elsewhere')),
              ),
            ),
          ],
        ),
        GoRoute(
          path: AppRoutes.artworkDetail,
          builder: (_, state) =>
              Scaffold(body: Text('artwork ${state.pathParameters['mint']}')),
        ),
      ],
    );
    await tester.pumpWidget(
      BlocProvider<AppLockBloc>.value(
        value: lock,
        child: MaterialApp.router(
          theme: MallowTheme.lightTheme,
          routerConfig: router,
        ),
      ),
    );
    await tester.pump();
    await tester.pump();
  }

  Future<void> expectActivityOverHome(WidgetTester tester) async {
    for (var i = 0; i < 20; i++) {
      await tester.pump(const Duration(milliseconds: 50));
    }
    expect(router.routerDelegate.currentConfiguration.uri.path, AppRoutes.home);
    expect(find.text('home'), findsOneWidget);
    expect(find.text('Recent activity'), findsOneWidget);
    expect(pending.value, isNull, reason: 'the tap is handled once');

    // A sheet that was never touched trips a framework assertion on teardown.
    await tester.tap(find.text('Recent activity'));
    await tester.pump();
  }

  testWidgets('a transfer push tapped while the app runs opens the sheet', (
    tester,
  ) async {
    await pumpApp(tester);
    expect(find.text('elsewhere'), findsOneWidget);

    pending.value = destination;

    await expectActivityOverHome(tester);
  });

  testWidgets('a transfer push that started the app opens the sheet', (
    tester,
  ) async {
    // What `initialize` does with the message that launched the app.
    when(() => push.initialize()).thenAnswer((_) async {
      pending.value = destination;
    });

    await pumpApp(tester);

    await expectActivityOverHome(tester);
  });

  testWidgets('a push in the app\'s own scheme goes to the feature that claims '
      'it', (tester) async {
    final claimed = <Uri>[];
    sl.registerSingleton<DeepLinkHandlerRegistry>(
      DeepLinkHandlerRegistry()..register((uri, {required replay}) {
        claimed.add(uri);
        return uri.host == 'mine';
      }),
    );
    await pumpApp(tester);

    pending.value = 'mallowwallet://mine';
    await tester.pump();
    expect(claimed, [Uri.parse('mallowwallet://mine')]);

    // With nothing to claim it, it must not reach the router either.
    pending.value = 'mallowwallet://nobodys';
    await tester.pump();
    expect(find.text('elsewhere'), findsOneWidget);
    expect(pending.value, isNull);
  });

  testWidgets('an artwork transfer push opens the artwork, not the sheet', (
    tester,
  ) async {
    await pumpApp(tester);

    pending.value = const ReceivedTransferTarget(
      recipient: _wallet,
      txId: 'TX1',
      artworkRoute: '/artwork/MINT1',
    ).toDestination();
    for (var i = 0; i < 20; i++) {
      await tester.pump(const Duration(milliseconds: 50));
    }

    expect(
      router.routerDelegate.currentConfiguration.uri.path,
      '/artwork/MINT1',
    );
    expect(find.text('artwork MINT1'), findsOneWidget);
    expect(find.text('Recent activity'), findsNothing);
    expect(pending.value, isNull, reason: 'the tap is handled once');
  });
}
