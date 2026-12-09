import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mallow_wallet/core/models/account.dart';
import 'package:mallow_wallet/features/signing_links/services/signing_link_service.dart';
import 'package:mallow_wallet/features/signing_links/widgets/signing_link_connect.dart';
import 'package:mallow_wallet/shared/theme/mallow_theme.dart';

WalletInfo _wallet(String id, String address, {bool viewOnly = false}) =>
    WalletInfo(
      id: id,
      address: address,
      name: id,
      walletType: viewOnly ? WalletType.viewOnly : WalletType.hd,
      chain: 'solana',
    );

final _first = _wallet('first', '7EcDhSYGxXyscszYEp35KHN8vvw3svAuLKTzXwCFLtV');
final _second = _wallet(
  'second',
  '4Nd1mBQtrMJVYVfKf2PJy9NZUZdTAsp7D4xWLs4gDB4T',
);

void main() {
  late Completer<void> cancelled;
  late List<WalletInfo> pickedFrom;
  WalletInfo? pick;

  /// Opens the connect sheet over a plain page, as the service would.
  Future<Future<WalletInfo?>> open(WidgetTester tester) async {
    late BuildContext host;
    await tester.pumpWidget(
      MaterialApp(
        theme: MallowTheme.lightTheme,
        home: Builder(
          builder: (context) {
            host = context;
            return const Scaffold(body: Text('page beneath'));
          },
        ),
      ),
    );
    cancelled = Completer<void>();
    pickedFrom = [];
    final result = approveSigningLinkConnection(
      host,
      SigningLinkConnection(
        origin: Uri.parse('https://app.example.org'),
        chain: 'solana:mainnet',
        candidates: [_first, _second],
        cancelled: cancelled.future,
      ),
      pickWallet: (context, current) async {
        pickedFrom.add(current);
        return pick;
      },
    );
    await tester.pumpAndSettle();
    // Sheets swallow taps until a short settle timer after the entrance.
    await tester.pump(const Duration(milliseconds: 200));
    return result;
  }

  Future<void> tap(WidgetTester tester, String key) async {
    await tester.tap(find.byKey(Key(key)));
    await tester.pumpAndSettle();
    await tester.pump(const Duration(milliseconds: 200));
  }

  testWidgets('shows the browser sheet for the wallet in use, marked as a '
      'request from another app, and Connect returns that wallet', (
    tester,
  ) async {
    final result = await open(tester);
    expect(find.text('Connect to app.example.org?'), findsOneWidget);
    expect(find.byKey(const Key('connect-app-notice')), findsOneWidget);
    expect(find.text('7EcD…FLtV · Solana Mainnet'), findsOneWidget);

    await tap(tester, 'approve-connect');
    expect(await result, _first);
    expect(find.text('Connect to app.example.org?'), findsNothing);
  });

  testWidgets('Not now returns no wallet', (tester) async {
    final result = await open(tester);
    await tap(tester, 'reject-connect');
    expect(await result, isNull);
  });

  testWidgets('dismissing the sheet returns no wallet', (tester) async {
    final result = await open(tester);
    Navigator.of(tester.element(find.text('page beneath'))).pop();
    await tester.pumpAndSettle();
    expect(await result, isNull);
  });

  testWidgets('Switch shows the sheet again for the wallet picked, and '
      'Connect returns it', (tester) async {
    pick = _second;
    final result = await open(tester);
    await tap(tester, 'connect-switch-wallet');

    expect(pickedFrom, [_first]);
    expect(find.text('Connect to app.example.org?'), findsOneWidget);
    expect(find.text('4Nd1…DB4T · Solana Mainnet'), findsOneWidget);
    expect(find.text('7EcD…FLtV · Solana Mainnet'), findsNothing);

    await tap(tester, 'approve-connect');
    expect(await result, _second);
  });

  testWidgets('a Switch that picks nothing comes back to the same wallet, '
      'and connects nothing by itself', (tester) async {
    pick = null;
    final result = await open(tester);
    var done = false;
    unawaited(result.then((_) => done = true));
    await tap(tester, 'connect-switch-wallet');

    expect(pickedFrom, [_first]);
    expect(done, false);
    expect(find.text('7EcD…FLtV · Solana Mainnet'), findsOneWidget);

    await tap(tester, 'reject-connect');
    expect(await result, isNull);
  });

  testWidgets('a lock removes the sheet and returns no wallet', (tester) async {
    final result = await open(tester);
    cancelled.complete();
    await tester.pumpAndSettle();

    expect(await result, isNull);
    expect(find.text('Connect to app.example.org?'), findsNothing);
    expect(find.text('page beneath'), findsOneWidget);
  });

  testWidgets('a lock while the picker is up shows no further sheet', (
    tester,
  ) async {
    final picking = Completer<WalletInfo?>();
    late BuildContext host;
    await tester.pumpWidget(
      MaterialApp(
        theme: MallowTheme.lightTheme,
        home: Builder(
          builder: (context) {
            host = context;
            return const Scaffold(body: Text('page beneath'));
          },
        ),
      ),
    );
    cancelled = Completer<void>();
    final switched = <WalletInfo>[];
    final result = approveSigningLinkConnection(
      host,
      SigningLinkConnection(
        origin: Uri.parse('https://app.example.org'),
        chain: 'solana:mainnet',
        candidates: [_first, _second],
        cancelled: cancelled.future,
        switched: switched.add,
      ),
      pickWallet: (_, _) => picking.future,
    );
    await tester.pumpAndSettle();
    await tester.pump(const Duration(milliseconds: 200));
    await tap(tester, 'connect-switch-wallet');

    cancelled.complete();
    picking.complete(_second);
    await tester.pumpAndSettle();
    expect(await result, isNull);
    expect(find.text('Connect to app.example.org?'), findsNothing);
    // The pick is still the user's: the sheet that comes back starts on it.
    expect(switched, [_second]);
  });
}
