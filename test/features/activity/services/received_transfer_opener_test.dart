import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:mallow_api/mallow_api.dart' as api;
import 'package:mallow_wallet/core/models/account.dart';
import 'package:mallow_wallet/core/network/auth_service.dart';
import 'package:mallow_wallet/core/router/app_router.dart';
import 'package:mallow_wallet/core/services/pending_evm_tx_tracker.dart';
import 'package:mallow_wallet/core/services/preferences_service.dart';
import 'package:mallow_wallet/core/services/wallet_repository.dart';
import 'package:mallow_wallet/core/session/session_manager.dart';
import 'package:mallow_wallet/di.dart';
import 'package:mallow_wallet/features/activity/data/activity_repository.dart';
import 'package:mallow_wallet/features/activity/screens/activity_detail_screen.dart';
import 'package:mallow_wallet/features/activity/services/received_transfer_opener.dart';
import 'package:mallow_wallet/shared/utils/notification_link.dart';
import 'package:mocktail/mocktail.dart';
import 'package:shared_preferences/shared_preferences.dart';

// A tapped transfer notification has to put the user in front of the wallet
// that received it. The activity feed spans the session's wallets only, so a
// transfer to a wallet outside the session would open a feed that cannot hold
// it unless the session moves first. And whatever goes wrong on the way (the
// wallet was removed, the login fails) the tap must still open the sheet. One
// artwork opens its own page instead, as that same wallet.

const _inSession = '9WzDXwBbmkg8ZTbNMqUxvQRAyrZzDsGYdLVL9zYtAWWM';
const _otherAccount = '4Nd1mBQtrMJVYVfKf2PJy9NZUZdTAsp7D4xWLs4gDB4T';

/// As a device stores an EVM address, and as the backend names it.
const _evmChecksummed = '0xAbCdEf0123456789aBcDeF0123456789ABCDEF01';
const _evmLowercase = '0xabcdef0123456789abcdef0123456789abcdef01';

class _MockSessionManager extends Mock implements SessionManager {}

class _MockWalletRepository extends Mock implements WalletRepository {}

class _MockAuthService extends Mock implements AuthService {}

class _MockActivityRepository extends Mock implements ActivityRepository {}

class _MockPendingEvmTxTracker extends Mock implements PendingEvmTxTracker {}

class _MockWallet extends Mock implements WalletInfo {}

const _loginResult = api.LoginResult(user: api.User());

WalletInfo _wallet(String id, String address) {
  final wallet = _MockWallet();
  when(() => wallet.id).thenReturn(id);
  when(() => wallet.address).thenReturn(address);
  return wallet;
}

Future<void> _pumpFrames(WidgetTester tester) async {
  for (var i = 0; i < 20; i++) {
    await tester.pump(const Duration(milliseconds: 50));
  }
}

void main() {
  late _MockSessionManager session;
  late _MockWalletRepository wallets;
  late _MockAuthService auth;
  late _MockActivityRepository feed;
  late GoRouter router;

  setUpAll(() => registerFallbackValue(<String>[]));

  setUp(() async {
    await sl.reset();

    session = _MockSessionManager();
    when(() => session.apiOwnerAddresses).thenReturn([_inSession]);
    when(() => session.signableSessionAddresses).thenReturn({_inSession});
    when(() => session.isProfileMode).thenReturn(false);
    when(() => session.switchToWallet(any())).thenAnswer((_) async {});

    wallets = _MockWalletRepository();
    final held = [
      _wallet('w-session', _inSession),
      _wallet('w-other', _otherAccount),
      _wallet('w-evm', _evmChecksummed),
    ];
    when(() => wallets.getAllWallets()).thenAnswer((_) async => held);
    when(() => wallets.getActiveWallet()).thenAnswer((_) async => held[1]);
    when(() => wallets.getActiveSelection()).thenAnswer((_) async => null);

    auth = _MockAuthService();
    when(() => auth.currentAddress).thenReturn(_inSession);
    when(() => auth.switchWallet(any())).thenAnswer((_) async => _loginResult);

    feed = _MockActivityRepository();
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

    final tracker = _MockPendingEvmTxTracker();
    when(() => tracker.watch()).thenAnswer((_) => Stream.value(const []));
    when(() => tracker.refreshNow()).thenAnswer((_) async {});

    sl
      ..registerSingleton<SessionManager>(session)
      ..registerSingleton<WalletRepository>(wallets)
      ..registerSingleton<AuthService>(auth)
      ..registerSingleton<ActivityRepository>(feed)
      ..registerSingleton<PendingEvmTxTracker>(tracker);
  });

  tearDown(() async {
    router.dispose();
    await sl.reset();
  });

  /// The app on a screen pushed above home, with a button that opens [target]
  /// from there.
  Future<void> pumpAndOpen(
    WidgetTester tester,
    ReceivedTransferTarget target, {
    bool overHome = false,
    bool sheet = true,
  }) async {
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
              builder: (context, _) => Scaffold(
                body: TextButton(
                  onPressed: () =>
                      openReceivedTransfer(context, target, overHome: overHome),
                  child: const Text('elsewhere'),
                ),
              ),
            ),
          ],
        ),
        // Beside home, as in the app: a full-screen route with no parent.
        GoRoute(
          path: AppRoutes.artworkDetail,
          builder: (_, state) =>
              Scaffold(body: Text('artwork ${state.pathParameters['mint']}')),
        ),
      ],
    );
    await tester.pumpWidget(MaterialApp.router(routerConfig: router));
    await tester.tap(find.text('elsewhere'));
    await _pumpFrames(tester);

    if (!sheet) return;
    // See `activity_sheet_test.dart`: a sheet that was never touched trips a
    // framework assertion when the tree is torn down.
    await tester.tap(find.text('Recent activity'), warnIfMissed: false);
    await tester.pump();
  }

  String location() => router.routerDelegate.currentConfiguration.uri.path;

  /// The pages on the stack, bottom first.
  List<String> pages() => [
    for (final match in router.routerDelegate.currentConfiguration.matches)
      match.matchedLocation,
  ];

  testWidgets('a wallet already in the session keeps the session', (
    tester,
  ) async {
    await pumpAndOpen(
      tester,
      const ReceivedTransferTarget(recipient: _inSession, txId: 'tx'),
    );

    verifyNever(() => session.switchToWallet(any()));
    verifyNever(() => auth.switchWallet(any()));
    expect(find.text('Recent activity'), findsOneWidget);
    // A row tap: the sheet opens over the screen it was tapped on.
    expect(location(), '/elsewhere');
  });

  testWidgets('the sheet opens on the transfer the notification named', (
    tester,
  ) async {
    // The detail's explorer button reads the preferred explorer on build.
    SharedPreferences.setMockInitialValues({});
    sl.registerSingleton<PreferencesService>(await PreferencesService.create());
    when(
      () => feed.getActivities(
        addresses: any(named: 'addresses'),
        page: any(named: 'page'),
        limit: any(named: 'limit'),
        types: any(named: 'types'),
        before: any(named: 'before'),
      ),
    ).thenAnswer(
      (_) async => api.ActivityListResponse(
        result: [
          for (final signature in ['newer', 'the-transfer'])
            api.Activity(
              id: signature,
              type: api.ActivityType.receive,
              timestamp: DateTime.now().millisecondsSinceEpoch ~/ 1000,
              signature: signature,
              status: api.ActivityStatus.confirmed,
              data: const {
                'token': {
                  'mint': 'So11111111111111111111111111111111111111112',
                  'symbol': 'SOL',
                  'amount': 1.5,
                  'decimals': 9,
                },
                'counterparty': {'address': _otherAccount},
                'isNft': false,
              },
            ),
        ],
        pagination: const api.ActivityPagination(
          page: 0,
          limit: 50,
          hasMore: false,
        ),
      ),
    );

    await pumpAndOpen(
      tester,
      ReceivedTransferTarget(
        recipient: _inSession,
        txId: 'the-transfer',
        receivedAt: DateTime.now(),
      ),
    );

    final detail = tester.widget<ActivityDetailScreen>(
      find.byType(ActivityDetailScreen),
    );
    expect(detail.activity.signature, 'the-transfer');
  });

  testWidgets('a tapped push opens the sheet over home', (tester) async {
    await pumpAndOpen(
      tester,
      const ReceivedTransferTarget(recipient: _inSession, txId: 'tx'),
      overHome: true,
    );

    expect(location(), AppRoutes.home);
    expect(find.text('home'), findsOneWidget);
    expect(find.text('Recent activity'), findsOneWidget);
  });

  testWidgets('a wallet outside the session becomes the session first', (
    tester,
  ) async {
    await pumpAndOpen(
      tester,
      const ReceivedTransferTarget(recipient: _otherAccount, txId: 'tx'),
    );

    verifyInOrder([
      () => session.switchToWallet('w-other'),
      // The login the switch started is waited for, on the wallet it made
      // active.
      () => auth.switchWallet(_otherAccount),
    ]);
    // The screen it was tapped on belonged to the session that was left.
    expect(location(), AppRoutes.home);
    expect(find.text('Recent activity'), findsOneWidget);
  });

  testWidgets('a Profile session that has no profile yet is not left', (
    tester,
  ) async {
    // Offline at launch: the session is a Profile whose wallets are unknown
    // until the lookup succeeds. Moving to the wallet's Account would drop
    // the Profile for good over a transfer it may well span.
    when(() => session.isProfileMode).thenReturn(true);
    when(() => session.activeProfile).thenReturn(null);
    when(() => session.apiOwnerAddresses).thenReturn(const []);

    await pumpAndOpen(
      tester,
      const ReceivedTransferTarget(recipient: _otherAccount, txId: 'tx'),
    );

    verifyNever(() => session.switchToWallet(any()));
    expect(find.text('Recent activity'), findsOneWidget);
  });

  testWidgets('an EVM recipient matches the wallet whatever its casing', (
    tester,
  ) async {
    await pumpAndOpen(
      tester,
      const ReceivedTransferTarget(recipient: _evmLowercase, txId: '0xtx'),
    );

    verify(() => session.switchToWallet('w-evm')).called(1);
  });

  testWidgets('a wallet no longer on the device still opens the sheet', (
    tester,
  ) async {
    await pumpAndOpen(
      tester,
      const ReceivedTransferTarget(
        recipient: 'So11111111111111111111111111111111111111112',
        txId: 'tx',
      ),
    );

    verifyNever(() => session.switchToWallet(any()));
    expect(find.text('Recent activity'), findsOneWidget);
    expect(location(), '/elsewhere');
  });

  testWidgets('a session that will not move still opens the sheet', (
    tester,
  ) async {
    when(() => session.switchToWallet(any())).thenThrow(StateError('locked'));

    await pumpAndOpen(
      tester,
      const ReceivedTransferTarget(recipient: _otherAccount, txId: 'tx'),
    );

    expect(find.text('Recent activity'), findsOneWidget);
  });

  testWidgets('a login that fails after the move still opens the sheet', (
    tester,
  ) async {
    when(() => auth.switchWallet(any())).thenThrow(StateError('offline'));

    await pumpAndOpen(
      tester,
      const ReceivedTransferTarget(recipient: _otherAccount, txId: 'tx'),
    );

    verify(() => session.switchToWallet('w-other')).called(1);
    expect(location(), AppRoutes.home);
    expect(find.text('Recent activity'), findsOneWidget);
  });

  group('one artwork', () {
    const artwork = '/artwork/MINT1';

    testWidgets('a row opens the artwork over the screen it was tapped on', (
      tester,
    ) async {
      await pumpAndOpen(
        tester,
        const ReceivedTransferTarget(
          recipient: _inSession,
          txId: 'tx',
          artworkRoute: artwork,
        ),
        sheet: false,
      );

      verifyNever(() => session.switchToWallet(any()));
      expect(find.text('artwork MINT1'), findsOneWidget);
      expect(find.text('Recent activity'), findsNothing);
      expect(pages(), [AppRoutes.home, '/elsewhere', artwork]);
    });

    testWidgets('it opens as the wallet that received it', (tester) async {
      await pumpAndOpen(
        tester,
        // A row from before the transaction was stored: the wallet is enough.
        const ReceivedTransferTarget(
          recipient: _otherAccount,
          artworkRoute: artwork,
        ),
        sheet: false,
      );

      verifyInOrder([
        () => session.switchToWallet('w-other'),
        () => auth.switchWallet(_otherAccount),
      ]);
      expect(find.text('artwork MINT1'), findsOneWidget);
      // Back from the artwork lands on the new session's home, not on a
      // screen of the session that was left.
      expect(pages(), [AppRoutes.home, artwork]);
    });

    testWidgets('a tapped push switches first, then goes to the artwork', (
      tester,
    ) async {
      await pumpAndOpen(
        tester,
        const ReceivedTransferTarget(
          recipient: _otherAccount,
          txId: 'tx',
          artworkRoute: artwork,
        ),
        overHome: true,
        sheet: false,
      );

      verify(() => session.switchToWallet('w-other')).called(1);
      expect(location(), artwork);
      expect(find.text('artwork MINT1'), findsOneWidget);
      expect(find.text('Recent activity'), findsNothing);
    });

    testWidgets('a session that will not move still opens the artwork', (
      tester,
    ) async {
      when(() => session.switchToWallet(any())).thenThrow(StateError('locked'));

      await pumpAndOpen(
        tester,
        const ReceivedTransferTarget(
          recipient: _otherAccount,
          txId: 'tx',
          artworkRoute: artwork,
        ),
        sheet: false,
      );

      expect(find.text('artwork MINT1'), findsOneWidget);
    });
  });
}
