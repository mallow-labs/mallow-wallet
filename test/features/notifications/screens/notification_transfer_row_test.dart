import 'package:bloc_test/bloc_test.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:mallow_api/mallow_api.dart' as api;
import 'package:mallow_wallet/core/services/pending_evm_tx_tracker.dart';
import 'package:mallow_wallet/core/services/preferences_service.dart';
import 'package:mallow_wallet/core/services/push_notification_service.dart';
import 'package:mallow_wallet/core/services/wallet_repository.dart';
import 'package:mallow_wallet/core/session/session_manager.dart';
import 'package:mallow_wallet/di.dart';
import 'package:mallow_wallet/features/activity/data/activity_repository.dart';
import 'package:mallow_wallet/features/notifications/screens/notifications_screen.dart';
import 'package:mallow_wallet/features/notifications/services/notifications_bloc.dart';
import 'package:mallow_wallet/shared/theme/mallow_theme.dart';
import 'package:mallow_wallet/shared/widgets/mallow_network_image.dart';
import 'package:mallow_wallet/shared/widgets/mallow_svg_icon.dart';
import 'package:mocktail/mocktail.dart';

class _MockBloc extends MockBloc<NotificationsEvent, NotificationsState>
    implements NotificationsBloc {}

class _MockPrefs extends Mock implements PreferencesService {}

class _MockPush extends Mock implements PushNotificationService {}

class _MockSession extends Mock implements SessionManager {}

class _MockWallets extends Mock implements WalletRepository {}

class _MockFeed extends Mock implements ActivityRepository {}

class _MockTracker extends Mock implements PendingEvmTxTracker {}

api.NotificationItem _transfer(int id, Map<String, dynamic> data) =>
    api.NotificationItem(
      id: id,
      type: api.NotificationType.assetReceived,
      data: data,
      createdAt: DateTime.utc(2026),
    );

/// Runs the route and sheet transitions out. Not `pumpAndSettle`: the artwork
/// thumbnail never loads in a test, and its placeholder animates for as long
/// as it waits.
Future<void> _settle(WidgetTester tester) async {
  for (var i = 0; i < 6; i++) {
    await tester.pump(const Duration(milliseconds: 200));
  }
}

/// A received transfer opens as the wallet that received it. An artwork has
/// a screen, so its row opens the piece. A token or a batch of assets has
/// none: a row that names its transaction opens that wallet's activity on it,
/// and one from before the backend stored the transaction must do nothing on
/// a tap, and in particular must not fall through to the website the way a
/// link with no mobile screen does.
void main() {
  late List<MethodCall> launches;
  late _MockBloc bloc;

  setUp(() async {
    await sl.reset();
    bloc = _MockBloc();
    whenListen(
      bloc,
      const Stream<NotificationsState>.empty(),
      initialState: NotificationsState.loaded(
        notifications: [
          _transfer(1, {
            'kind': 'token',
            'amountText': '25 USDC',
            'sender': 'SENDERaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaZZZZZ',
          }),
          _transfer(2, {
            'kind': 'nft',
            'nft': {
              'name': 'Sunset',
              'mintAccount': 'MINT1',
              'imageUrl': 'https://img.test/sunset.png',
              'editionNumber': 4,
            },
            'senderUser': {'username': 'sender'},
          }),
          _transfer(3, {'kind': 'multiple', 'count': 3}),
        ],
      ),
    );

    // The first visit explains notifications in a sheet; the tests dismiss it.
    final prefs = _MockPrefs();
    when(() => prefs.hasPromptedForPushPermission).thenReturn(false);
    when(
      () => prefs.setHasPromptedForPushPermission(any()),
    ).thenAnswer((_) async {});

    sl
      ..registerFactory<NotificationsBloc>(() => bloc)
      ..registerSingleton<PreferencesService>(prefs)
      ..registerSingleton<PushNotificationService>(_MockPush());

    launches = [];
    const channel = MethodChannel('plugins.flutter.io/url_launcher');
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (call) async {
          launches.add(call);
          return true;
        });
    addTearDown(
      () => TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, null),
    );
  });

  tearDown(() async {
    await sl.reset();
  });

  Future<void> pumpFeed(WidgetTester tester) async {
    final router = GoRouter(
      initialLocation: '/',
      routes: [
        GoRoute(
          path: '/',
          builder: (_, _) => const NotificationsScreen(),
          routes: [
            GoRoute(
              path: 'artwork/:mint',
              builder: (_, state) =>
                  Text('artwork ${state.pathParameters['mint']}'),
            ),
          ],
        ),
      ],
    );
    addTearDown(router.dispose);
    await tester.pumpWidget(
      MaterialApp.router(theme: MallowTheme.lightTheme, routerConfig: router),
    );
    await _settle(tester);
    await tester.tap(find.text('Not now'));
    await _settle(tester);
  }

  testWidgets('each kind renders its sentence under the transfer icon', (
    tester,
  ) async {
    await pumpFeed(tester);

    expect(find.text('Transfer received'), findsNWidgets(2));
    expect(find.text('Artwork received'), findsOneWidget);
    expect(find.text('You received 25 USDC from SENDE…ZZZZZ'), findsOneWidget);
    expect(find.text('You received "Sunset #4" from @sender'), findsOneWidget);
    expect(find.text('You received 3 assets'), findsOneWidget);
    expect(
      find.byWidgetPredicate(
        (w) =>
            w is MallowSvgIcon && w.assetPath == 'assets/icons/notif_coin.svg',
      ),
      findsNWidgets(3),
    );
  });

  testWidgets('only the artwork row carries an image, from the raw url', (
    tester,
  ) async {
    await pumpFeed(tester);

    final image = tester.widget<MallowNetworkImage>(
      find.byKey(const Key('notification-artwork-image')),
    );
    expect(image.imageUrl, 'https://img.test/sunset.png');
    expect(find.byType(MallowNetworkImage), findsOneWidget);
  });

  testWidgets('tapping the artwork row opens the artwork', (tester) async {
    await pumpFeed(tester);

    await tester.tap(find.text('Artwork received'));
    await _settle(tester);

    expect(find.text('artwork MINT1'), findsOneWidget);
    expect(launches, isEmpty);
  });

  testWidgets('a row that names its transaction opens the activity sheet', (
    tester,
  ) async {
    const wallet = '9WzDXwBbmkg8ZTbNMqUxvQRAyrZzDsGYdLVL9zYtAWWM';
    whenListen(
      bloc,
      const Stream<NotificationsState>.empty(),
      initialState: NotificationsState.loaded(
        notifications: [
          _transfer(1, {
            'kind': 'token',
            'amountText': '25 USDC',
            'recipient': wallet,
            'txId': 'TX1',
          }),
          _transfer(2, {
            'kind': 'nft',
            'nft': {'name': 'Sunset', 'mintAccount': 'MINT1'},
            'recipient': wallet,
            'txId': 'TX2',
          }),
        ],
      ),
    );

    // What the opener and the sheet read. The wallet is in the session, so
    // nothing switches and the sheet opens over the list.
    final session = _MockSession();
    when(() => session.apiOwnerAddresses).thenReturn([wallet]);
    when(() => session.signableSessionAddresses).thenReturn({wallet});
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
      ..registerSingleton<WalletRepository>(wallets)
      ..registerSingleton<ActivityRepository>(feed)
      ..registerSingleton<PendingEvmTxTracker>(tracker);

    await pumpFeed(tester);
    expect(find.text('View transfer'), findsOneWidget);
    expect(find.text('View artwork'), findsOneWidget);

    await tester.tap(find.text('Transfer received'));
    await _settle(tester);

    expect(find.text('Recent activity'), findsOneWidget);
    expect(find.textContaining('artwork MINT'), findsNothing);
    expect(launches, isEmpty);

    // A sheet that was never touched trips a framework assertion on teardown.
    await tester.tap(find.text('Recent activity'));
    await tester.pump();
    Navigator.of(tester.element(find.text('Recent activity'))).pop();
    await _settle(tester);

    // The artwork row: the artwork's page, not the transfer.
    await tester.tap(find.text('Artwork received'));
    await _settle(tester);

    expect(find.text('artwork MINT1'), findsOneWidget);
    expect(find.text('Recent activity'), findsNothing);
    verifyNever(() => session.switchToWallet(any()));
    expect(launches, isEmpty);
  });

  testWidgets('tapping a token or several-assets row opens nothing', (
    tester,
  ) async {
    await pumpFeed(tester);

    await tester.tap(find.text('You received 25 USDC from SENDE…ZZZZZ'));
    await tester.tap(find.text('You received 3 assets'));
    await _settle(tester);

    expect(find.text('Transfer received'), findsNWidgets(2));
    expect(find.textContaining('artwork MINT'), findsNothing);
    // Not the website either: nothing was handed to the browser.
    expect(launches, isEmpty);
  });
}
