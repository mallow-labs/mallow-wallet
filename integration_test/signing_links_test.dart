import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:mallow_wallet/core/crypto/ed25519_verify.dart';
import 'package:mallow_wallet/features/signing_links/services/signing_link_crypto.dart';
import 'package:mallow_wallet/features/signing_links/services/signing_link_service.dart';
import 'package:mallow_wallet/features/signing_links/signing_links_module.dart';
import 'package:mallow_wallet/shared/widgets/lock_screen.dart';

import 'support/e2e.dart';

/// Another app, as far as the wallet can tell: a key pair of its own, the
/// links it sends, and the answers its redirect receives.
class _OtherApp {
  final Uint8List secretKey = SigningLinkBox.newSecretKey();
  late final String publicKey = base58Encode(
    SigningLinkBox.publicKeyOf(secretKey),
  );
  Uint8List? walletKey;
  String? session;

  Uri connect() => Uri.parse('mallowwallet://v1/connect').replace(
    queryParameters: {
      'app_url': 'https://app.example.org/trade',
      'dapp_encryption_public_key': publicKey,
      'redirect_link': 'exampleapp://wallet/connected',
    },
  );

  Uri request(String method, Map<String, Object?> payload) {
    final sealed = SigningLinkBox.seal(
      secretKey: secretKey,
      theirPublicKey: walletKey!,
      plain: Uint8List.fromList(
        utf8.encode(jsonEncode({'session': session, ...payload})),
      ),
    );
    return Uri.parse('mallowwallet://v1/$method').replace(
      queryParameters: {
        'dapp_encryption_public_key': publicKey,
        'nonce': base58Encode(sealed.nonce),
        'redirect_link': 'exampleapp://wallet/signed',
        'payload': base58Encode(sealed.cipher),
      },
    );
  }

  Map<String, Object?> read(Uri answer) {
    final plain = SigningLinkBox.open(
      secretKey: secretKey,
      theirPublicKey: walletKey!,
      nonce: base58Decode(answer.queryParameters['nonce']!),
      cipher: base58Decode(answer.queryParameters['data']!),
    );
    expect(plain, isNotNull, reason: 'the answer must be sealed to the app');
    return (jsonDecode(utf8.decode(plain!)) as Map).cast<String, Object?>();
  }
}

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  late List<Uri> answers;

  /// Registers the feature on the graph the case just booted, with the
  /// answer links captured: no app on the emulator claims the redirect.
  void registerSigningLinks() {
    SigningLinkService.instance?.dispose();
    SigningLinkService.instance = null;
    answers = [];
    registerSigningLinksModule(
      open: (answer) async {
        answers.add(answer);
        return true;
      },
    );
    addTearDown(() {
      SigningLinkService.instance?.dispose();
      SigningLinkService.instance = null;
    });
  }

  /// The service shows nothing unless the app is in the foreground, which it
  /// reads from the binding. The test binding forgets the lifecycle state
  /// between cases, so every case after the first starts with none; a real
  /// process always has one by the time a link can arrive.
  Future<void> foreground(WidgetTester tester) async {
    if (WidgetsBinding.instance.lifecycleState != AppLifecycleState.resumed) {
      await foregroundApp(tester);
    }
  }

  /// Taps a button of a review sheet once the sheet takes taps. A sheet
  /// swallows them until its entrance has settled, and Approve stays
  /// unarmed for half a second after that, so a tap on the first frame the
  /// button exists does nothing.
  Future<void> decide(WidgetTester tester, String key) async {
    final button = find.byKey(Key(key));
    await pumpUntil(tester, button, label: key);
    await settleAt(tester, button);
    await tester.pump(const Duration(milliseconds: 1200));
    await tapAndSettle(tester, button);
  }

  Future<Uri> nextAnswer(WidgetTester tester, {required String label}) async {
    for (var i = 0; i < 150 && answers.isEmpty; i++) {
      await tester.pump(const Duration(milliseconds: 100));
    }
    expect(
      answers,
      hasLength(1),
      reason:
          'no answer for $label. On screen: '
          '${tester.widgetList<Text>(find.byType(Text)).map((t) => t.data ?? '').where((s) => s.isNotEmpty).join(' | ')}',
    );
    return answers.removeLast();
  }

  testWidgets('another app connects by link, and gets a signature that '
      "verifies for the wallet's address", (tester) async {
    await completeOnboardingWithTestWallet(tester);
    await foreground(tester);
    registerSigningLinks();
    final app = _OtherApp();

    // Connect: the browser's sheet, marked as a request from another app.
    expect(handleSigningLink(app.connect()), isTrue);
    await pumpUntil(
      tester,
      find.byKey(const Key('connect-app-notice')),
      label: 'the connect sheet',
    );
    expect(find.text('Connect to app.example.org?'), findsOneWidget);
    await decide(tester, 'approve-connect');

    final connected = await nextAnswer(tester, label: 'connect');
    expect(connected.scheme, 'exampleapp');
    expect(connected.path, '/connected');
    app.walletKey = base58Decode(
      connected.queryParameters['mallow_encryption_public_key']!,
    );
    final connection = app.read(connected);
    expect(connection['public_key'], kTestWalletSolana);
    app.session = connection['session']! as String;
    expect(SigningLinkService.instance!.sessions.value, hasLength(1));

    // Sign a message: the browser's message review, then a real signature.
    final message = utf8.encode('Sign in to Example\nNonce: 8f2c');
    handleSigningLink(
      app.request('signMessage', {'message': base58Encode(message)}),
    );
    await pumpUntil(
      tester,
      find.byKey(const Key('approve-signing')),
      label: 'the message review',
    );
    expect(find.textContaining('Sign in to Example'), findsWidgets);
    await decide(tester, 'approve-signing');

    final signed = await nextAnswer(tester, label: 'signMessage');
    expect(signed.path, '/signed');
    final signature = base58Decode(app.read(signed)['signature']! as String);
    expect(
      await isValidEd25519Signature(message, signature, kTestWalletSolana),
      isTrue,
      reason:
          'the signature must be the connected wallet\'s, over the '
          'bytes the app sent',
    );

    // Rejecting a review answers the app with the standard rejection.
    handleSigningLink(
      app.request('signMessage', {
        'message': base58Encode(utf8.encode('Another message')),
      }),
    );
    await pumpUntil(
      tester,
      find.byKey(const Key('reject-signing')),
      label: 'the second review',
    );
    await decide(tester, 'reject-signing');
    final rejected = await nextAnswer(tester, label: 'the rejection');
    expect(rejected.queryParameters['errorCode'], '4001');
    expect(rejected.queryParameters.containsKey('data'), isFalse);
  });

  testWidgets('a link that arrives while the app is locked waits for the '
      'unlock, a review the lock interrupts comes back, and a stranger gets '
      'no answer', (tester) async {
    await completeOnboardingWithTestWallet(tester);
    await foreground(tester);
    registerSigningLinks();
    final app = _OtherApp();

    handleSigningLink(app.connect());
    await pumpUntil(
      tester,
      find.byKey(const Key('connect-app-notice')),
      label: 'the connect sheet',
    );
    await decide(tester, 'approve-connect');
    final connected = await nextAnswer(tester, label: 'connect');
    app.walletKey = base58Decode(
      connected.queryParameters['mallow_encryption_public_key']!,
    );
    app.session = app.read(connected)['session']! as String;

    // Locked: nothing is shown over the lock screen, and nothing answered.
    await lockApp(tester);
    final message = utf8.encode('Signed after the unlock');
    handleSigningLink(
      app.request('signMessage', {'message': base58Encode(message)}),
    );
    for (var i = 0; i < 15; i++) {
      await tester.pump(const Duration(milliseconds: 100));
    }
    expect(find.byType(LockScreen), findsOneWidget);
    expect(find.byKey(const Key('approve-signing')), findsNothing);
    expect(answers, isEmpty);

    await unlockApp(tester);
    await pumpUntil(
      tester,
      find.byKey(const Key('approve-signing')),
      label: 'the review after the unlock',
    );
    await decide(tester, 'approve-signing');
    final signed = await nextAnswer(tester, label: 'signMessage');
    expect(
      await isValidEd25519Signature(
        message,
        base58Decode(app.read(signed)['signature']! as String),
        kTestWalletSolana,
      ),
      isTrue,
    );

    // Locked with a review on screen: the lock is not the user's answer.
    // The review leaves the screen, nothing is answered, and the same
    // request is back after the unlock.
    final interrupted = utf8.encode('Reviewed twice, signed once');
    handleSigningLink(
      app.request('signMessage', {'message': base58Encode(interrupted)}),
    );
    await pumpUntil(
      tester,
      find.byKey(const Key('approve-signing')),
      label: 'the review before the lock',
    );
    await lockApp(tester);
    for (var i = 0; i < 15; i++) {
      await tester.pump(const Duration(milliseconds: 100));
    }
    expect(find.byType(LockScreen), findsOneWidget);
    expect(find.byKey(const Key('approve-signing')), findsNothing);
    expect(answers, isEmpty);

    await unlockApp(tester);
    await pumpUntil(
      tester,
      find.byKey(const Key('approve-signing')),
      label: 'the interrupted review after the unlock',
    );
    await decide(tester, 'approve-signing');
    final resumedAnswer = await nextAnswer(tester, label: 'the second review');
    expect(
      await isValidEd25519Signature(
        interrupted,
        base58Decode(app.read(resumedAnswer)['signature']! as String),
        kTestWalletSolana,
      ),
      isTrue,
    );
    expect(answers, isEmpty);

    // An app that never connected, borrowing the wallet's public key: no
    // review, and the wallet opens no link for it.
    final stranger = _OtherApp()
      ..walletKey = app.walletKey
      ..session = app.session;
    handleSigningLink(
      stranger.request('signMessage', {'message': base58Encode(message)}),
    );
    for (var i = 0; i < 15; i++) {
      await tester.pump(const Duration(milliseconds: 100));
    }
    expect(find.byKey(const Key('approve-signing')), findsNothing);
    expect(answers, isEmpty);
  });
}
