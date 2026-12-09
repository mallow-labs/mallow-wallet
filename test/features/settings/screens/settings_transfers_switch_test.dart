import 'dart:async';
import 'dart:io';

import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:google_fonts/google_fonts.dart';
import 'package:mallow_wallet/core/crypto/wallet_manager.dart';
import 'package:mallow_wallet/core/network/auth_service.dart';
import 'package:mallow_wallet/core/security/secure_storage.dart';
import 'package:mallow_wallet/core/services/avatar_service.dart';
import 'package:mallow_wallet/core/services/preferences_service.dart';
import 'package:mallow_wallet/core/services/push_notification_service.dart';
import 'package:mallow_wallet/core/services/wallet_repository.dart';
import 'package:mallow_wallet/core/session/session_manager.dart';
import 'package:mallow_wallet/di.dart';
import 'package:mallow_wallet/features/settings/screens/settings_screen.dart';
import 'package:mallow_wallet/shared/theme/mallow_theme.dart';
import 'package:mallow_wallet/shared/utils/chain.dart';
import 'package:mallow_wallet/shared/widgets/mallow_toggle.dart';
import 'package:mocktail/mocktail.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _MockWallets extends Mock implements WalletRepository {}

class _MockStorage extends Mock implements SecureWalletStorage {}

class _MockSession extends Mock implements SessionManager {}

class _MockAuth extends Mock implements AuthService {}

class _MockWalletManager extends Mock implements WalletManager {}

class _MockPush extends Mock implements PushNotificationService {}

class _MockDio extends Mock implements Dio {}

/// The Transfers switch is the user's way to keep push on and stop hearing
/// about every transfer. It sits under the push toggle, starts on, and is only
/// there while push is on: with push off the device is not registered, so the
/// switch would change nothing. Its value travels in the device sync, so a
/// toggle has to be stored first and synced after.
void main() {
  late _MockPush push;
  late PreferencesService prefs;
  late bool authorized;

  setUpAll(() => registerFallbackValue(Chain.solana));

  setUp(() async {
    final originalFonts = GoogleFonts.config.allowRuntimeFetching;
    GoogleFonts.config.allowRuntimeFetching = false;
    addTearDown(() => GoogleFonts.config.allowRuntimeFetching = originalFonts);

    await sl.reset();
    SharedPreferences.setMockInitialValues({});
    prefs = await PreferencesService.create();
    push = _MockPush();
    authorized = true;

    final wallets = _MockWallets();
    final storage = _MockStorage();
    final session = _MockSession();
    final auth = _MockAuth();
    final walletManager = _MockWalletManager();

    when(wallets.getActiveSelection).thenAnswer((_) async => null);
    when(
      () => storage.loadNetworkEnabled(any(), scope: any(named: 'scope')),
    ).thenAnswer((_) async => true);
    when(session.settingsScopeId).thenAnswer((_) async => null);
    when(() => session.isProfileMode).thenReturn(false);
    when(() => session.activeProfile).thenReturn(null);
    when(() => auth.currentUser).thenReturn(null);
    when(
      () => walletManager.onWalletChanged,
    ).thenAnswer((_) => const Stream<String>.empty());
    when(push.isAuthorized).thenAnswer((_) async => authorized);
    when(() => push.syncAddresses()).thenAnswer((_) async {});

    sl
      ..registerSingleton<WalletRepository>(wallets)
      ..registerSingleton<SecureWalletStorage>(storage)
      ..registerSingleton<SessionManager>(session)
      ..registerSingleton<AuthService>(auth)
      ..registerSingleton<WalletManager>(walletManager)
      ..registerSingleton<PreferencesService>(prefs)
      ..registerSingleton<PushNotificationService>(push)
      ..registerSingleton<AvatarService>(
        AvatarService.forTest(_MockDio(), cacheDir: Directory.systemTemp),
      );
  });

  tearDown(() async {
    await sl.reset();
  });

  Future<void> pumpScreen(WidgetTester tester) async {
    await tester.pumpWidget(
      MaterialApp(theme: MallowTheme.lightTheme, home: const SettingsScreen()),
    );
    await tester.pumpAndSettle();
  }

  final row = find.byKey(const Key('settings-transfers-row'));

  bool switchValue(WidgetTester tester) => tester
      .widget<MallowToggle>(
        find.descendant(of: row, matching: find.byType(MallowToggle)),
      )
      .value;

  testWidgets('sits under the push toggle, on by default', (tester) async {
    await pumpScreen(tester);

    expect(row, findsOneWidget);
    expect(find.text('Transfers'), findsOneWidget);
    expect(
      find.text('When a wallet on this device receives tokens or artwork'),
      findsOneWidget,
    );
    expect(switchValue(tester), isTrue);

    final pushRow = tester.getRect(find.text('Push Notifications'));
    final preferencesRow = tester.getRect(find.text('Preferences'));
    final transfers = tester.getRect(row);
    expect(transfers.top, greaterThanOrEqualTo(pushRow.bottom));
    expect(transfers.bottom, lessThanOrEqualTo(preferencesRow.top));
    // A sub-setting: its label starts where the push row's does.
    expect(tester.getRect(find.text('Transfers')).left, pushRow.left);
  });

  testWidgets('is not there while the push preference is off', (tester) async {
    await prefs.setPushNotificationsEnabled(false);

    await pumpScreen(tester);

    expect(row, findsNothing);
  });

  testWidgets('is not there while the OS will not deliver', (tester) async {
    authorized = false;

    await pumpScreen(tester);

    expect(row, findsNothing);
  });

  testWidgets('shows the stored choice', (tester) async {
    await prefs.setPushTransfersEnabled(false);

    await pumpScreen(tester);

    expect(switchValue(tester), isFalse);
  });

  testWidgets('a toggle is stored, then synced', (tester) async {
    // The sync reads the preference, so it has to be written by then.
    final storedAtSync = <bool>[];
    when(() => push.syncAddresses()).thenAnswer((_) async {
      storedAtSync.add(prefs.pushTransfersEnabled);
    });
    await pumpScreen(tester);

    await tester.tap(row);
    await tester.pumpAndSettle();
    expect(switchValue(tester), isFalse);
    expect(prefs.pushTransfersEnabled, isFalse);

    await tester.tap(row);
    await tester.pumpAndSettle();
    expect(switchValue(tester), isTrue);
    expect(prefs.pushTransfersEnabled, isTrue);

    expect(storedAtSync, [false, true]);
  });

  testWidgets('keeps the choice when the sync fails', (tester) async {
    // The next sync carries it; the switch must not flip back on its own.
    when(
      () => push.syncAddresses(),
    ).thenAnswer((_) => Future.error(StateError('no token')));
    await pumpScreen(tester);

    await tester.tap(row);
    await tester.pumpAndSettle();

    expect(switchValue(tester), isFalse);
    expect(prefs.pushTransfersEnabled, isFalse);
  });

  testWidgets('goes away when push is turned off, keeping its choice', (
    tester,
  ) async {
    when(push.unregister).thenAnswer((_) async {});
    await prefs.setPushTransfersEnabled(false);
    await pumpScreen(tester);

    await tester.tap(find.text('Push Notifications'));
    await tester.pumpAndSettle();
    expect(row, findsNothing);
    expect(prefs.pushTransfersEnabled, isFalse);
  });
}
