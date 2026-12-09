import 'dart:async';
import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mallow_wallet/core/models/account.dart';
import 'package:mallow_wallet/features/browser/models/dapp_request.dart';
import 'package:mallow_wallet/features/signing_links/services/signing_link_crypto.dart';
import 'package:mallow_wallet/features/signing_links/services/signing_link_service.dart';
import 'package:mallow_wallet/features/signing_links/services/signing_link_session_store.dart';

const _address = '7EcDhSYGxXyscszYEp35KHN8vvw3svAuLKTzXwCFLtV';
const _second = '4Nd1mBQtrMJVYVfKf2PJy9NZUZdTAsp7D4xWLs4gDB4T';
const _viewOnly = 'CuieVDEDtLo7FypA9SbLM9saXFdb1dsshEkyErMqkRQq';

WalletInfo _wallet(
  String id,
  String address, {
  String chain = 'solana',
  WalletType type = WalletType.hd,
}) => WalletInfo(
  id: id,
  address: address,
  name: id,
  walletType: type,
  chain: chain,
);

Uint8List _bytes(int start, int length) =>
    Uint8List.fromList([for (var i = 0; i < length; i++) (start + i) & 0xff]);

class _Presenter implements SigningLinkPresenter {
  _Presenter(this.key);
  final GlobalKey key;
  FutureOr<WalletInfo?> Function(SigningLinkConnection)? answer;
  final asked = <SigningLinkConnection>[];
  final messages = <String>[];

  @override
  BuildContext? get context => key.currentContext;
  @override
  Future<WalletInfo?> approveConnection(
    SigningLinkConnection connection,
  ) async {
    asked.add(connection);
    return answer?.call(connection);
  }

  @override
  void showMessage(String message, {bool error = false}) =>
      messages.add(message);
}

/// The other side of the wire: an app with its own key pair, which builds
/// links and reads the wallet's answers.
class _App {
  _App({
    this.redirect = 'exampleapp://wallet',
    this.appUrl = 'https://app.example.org/swap',
    int seed = 1,
  }) : secretKey = _bytes(seed, 32);

  final String redirect;
  final String appUrl;
  final Uint8List secretKey;
  Uint8List? walletKey;
  String? session;
  String? address;

  String get publicKey => base58Encode(SigningLinkBox.publicKeyOf(secretKey));

  Uri connect({String? cluster, String? appUrl, String? redirect}) =>
      Uri.parse('mallowwallet://v1/connect').replace(
        queryParameters: {
          'app_url': appUrl ?? this.appUrl,
          'dapp_encryption_public_key': publicKey,
          'redirect_link': redirect ?? this.redirect,
          'cluster': ?cluster,
        },
      );

  /// Reads the answer to a connect, keeping the wallet's key and the token.
  void connected(Uri answer) {
    final parameters = answer.queryParameters;
    walletKey = base58Decode(parameters['mallow_encryption_public_key']!);
    final data = read(answer);
    session = data['session'] as String;
    address = data['public_key'] as String;
  }

  Uri request(
    String method,
    Map<String, Object?> payload, {
    String? redirect,
    String? session,
    Uint8List? nonce,
    Uint8List? secretKey,
  }) {
    final plain = Uint8List.fromList(
      utf8.encode(jsonEncode({'session': session ?? this.session, ...payload})),
    );
    final sealed = SigningLinkBox.seal(
      secretKey: secretKey ?? this.secretKey,
      theirPublicKey: walletKey!,
      plain: plain,
      random: nonce == null ? null : _Fixed(nonce),
    );
    return Uri.parse('mallowwallet://v1/$method').replace(
      queryParameters: {
        'dapp_encryption_public_key': publicKey,
        'nonce': base58Encode(sealed.nonce),
        'redirect_link': redirect ?? this.redirect,
        'payload': base58Encode(sealed.cipher),
      },
    );
  }

  Map<String, Object?> read(Uri answer) {
    final parameters = answer.queryParameters;
    final plain = SigningLinkBox.open(
      secretKey: secretKey,
      theirPublicKey: walletKey!,
      nonce: base58Decode(parameters['nonce']!),
      cipher: base58Decode(parameters['data']!),
    );
    return (jsonDecode(utf8.decode(plain!)) as Map).cast<String, Object?>();
  }
}

class _Fixed implements Random {
  _Fixed(this._bytes);
  final Uint8List _bytes;
  int _next = 0;
  @override
  int nextInt(int max) => _bytes[_next++ % _bytes.length];
  @override
  bool nextBool() => throw UnimplementedError();
  @override
  double nextDouble() => throw UnimplementedError();
}

void main() {
  late _Presenter presenter;
  late SigningLinkService service;
  late SigningLinkSessionStore store;
  late List<WalletInfo> device;
  late List<WalletInfo> session;
  late bool unlocked;
  late bool resumed;
  late bool enabled;
  late bool allowDevnet;
  late bool opens;
  late bool failWrites;
  late DateTime now;
  String? stored;
  late List<Uri> opened;
  late List<DappSigningRequest> signed;
  late Future<Map<String, Object?>> Function(DappSigningRequest) onSign;
  void Function()? onLoadWallets;

  Future<void> settle(WidgetTester tester) async {
    for (var i = 0; i < 12; i++) {
      await tester.pump();
    }
  }

  SigningLinkService build() => SigningLinkService(
    presenter: presenter,
    store: store,
    deviceWallets: () async {
      onLoadWallets?.call();
      return device;
    },
    sessionWallets: () => session,
    attended: () => unlocked && resumed,
    canContinue: () => unlocked,
    enabled: () => enabled,
    sign: (context, request) {
      signed.add(request);
      return onSign(request);
    },
    open: (answer) async {
      opened.add(answer);
      return opens;
    },
    allowDevnet: allowDevnet,
    now: () => now,
  );

  Future<void> setUpService(WidgetTester tester) async {
    final key = GlobalKey();
    await tester.pumpWidget(SizedBox(key: key));
    presenter = _Presenter(key);
    device = [
      _wallet('sol', _address),
      _wallet('second', _second),
      _wallet('watch', _viewOnly, type: WalletType.viewOnly),
      _wallet(
        'eth',
        '0xd8dA6BF26964aF9D7eEd9e03E53415D37aA96045',
        chain: 'ethereum',
      ),
    ];
    session = [device[3], device[0]];
    unlocked = true;
    resumed = true;
    enabled = true;
    allowDevnet = false;
    opens = true;
    failWrites = false;
    now = DateTime.utc(2026, 11, 16, 12);
    stored = null;
    opened = [];
    signed = [];
    onLoadWallets = null;
    onSign = (request) async => switch (request.method) {
      'signMessage' => {'signature': base64Encode(_bytes(9, 64))},
      'signTransaction' => {
        'transaction': base64Encode([1, ...request.payloads.single]),
      },
      'signAllTransactions' => {
        'transactions': [
          for (final payload in request.payloads) base64Encode([1, ...payload]),
        ],
      },
      _ => {'signature': base58Encode(_bytes(3, 64))},
    };
    store = SigningLinkSessionStore(
      read: () async => stored,
      write: (value) async {
        if (failWrites) throw StateError('full');
        stored = value;
      },
    );
    service = build();
    addTearDown(() => service.dispose());
    await service.start();
    await tester.pump();
  }

  /// Connects [app] to the first Solana wallet offered.
  Future<void> connect(WidgetTester tester, _App app, {String? cluster}) async {
    presenter.answer = (connection) => connection.candidates.first;
    service.handle(app.connect(cluster: cluster));
    await settle(tester);
    app.connected(opened.removeLast());
  }

  group('connect', () {
    testWidgets('answers an approval with the wallet key and a session', (
      tester,
    ) async {
      await setUpService(tester);
      final app = _App();
      presenter.answer = (connection) => connection.candidates.first;
      service.handle(app.connect());
      await settle(tester);

      final asked = presenter.asked.single;
      // The address the app reported, reduced to its origin.
      expect(asked.origin, Uri.parse('https://app.example.org'));
      expect(asked.chain, 'solana:mainnet');

      final answer = opened.single;
      expect(answer.scheme, 'exampleapp');
      expect(answer.host, 'wallet');
      expect(answer.queryParameters.keys, {
        'mallow_encryption_public_key',
        'nonce',
        'data',
      });
      app.connected(answer);
      expect(app.address, _address);
      expect(base58Decode(app.session!), hasLength(32));

      final view = service.sessions.value.single;
      expect(view.origin, Uri.parse('https://app.example.org'));
      expect(view.address, _address);
      expect(view.chain, 'solana:mainnet');
      // The wallet keeps a key of its own for this app, and no other.
      final kept = (await store.list()).single;
      expect(
        base58Encode(SigningLinkBox.publicKeyOf(kept.secretKey)),
        base58Encode(app.walletKey!),
      );
      expect(kept.redirectBase, 'exampleapp:');
      expect(presenter.messages, isEmpty);
    });

    testWidgets('answers Not now with the standard rejection, and connects '
        'nothing', (tester) async {
      await setUpService(tester);
      presenter.answer = (_) => null;
      service.handle(_App().connect());
      await settle(tester);

      final answer = opened.single;
      expect(answer.queryParameters, {
        'errorCode': '4001',
        'errorMessage': 'User rejected the request.',
      });
      expect(service.sessions.value, isEmpty);
      expect(stored, isNull);
    });

    testWidgets('offers the wallets in use first, signable before view-only', (
      tester,
    ) async {
      await setUpService(tester);
      session = [device[2], device[1]];
      presenter.answer = (_) => null;
      service.handle(_App().connect());
      await settle(tester);

      expect(presenter.asked.single.candidates.map((w) => w.id), [
        'second',
        'watch',
        'sol',
      ]);
    });

    testWidgets('binds the wallet the user picked, whatever is active', (
      tester,
    ) async {
      await setUpService(tester);
      final app = _App();
      presenter.answer = (connection) =>
          connection.candidates.firstWhere((w) => w.id == 'second');
      service.handle(app.connect());
      await settle(tester);
      app.connected(opened.removeLast());
      expect(app.address, _second);

      service.handle(
        app.request('signMessage', {
          'message': base58Encode(utf8.encode('hi')),
        }),
      );
      await settle(tester);
      expect(signed.single.wallet.id, 'second');
      expect(signed.single.wallet.address, _second);
    });

    testWidgets('opens nothing for a link that fails before the sheet', (
      tester,
    ) async {
      await setUpService(tester);
      final app = _App();
      presenter.answer = (connection) => connection.candidates.first;

      // The app must name an HTTPS address of its own.
      service.handle(app.connect(appUrl: 'http://app.example.org'));
      // Devnet is for development builds.
      service.handle(app.connect(cluster: 'devnet'));
      service.handle(app.connect(cluster: 'testnet'));
      // A link that does not parse.
      service.handle(Uri.parse('mallowwallet://v1/connect?app_url=x'));
      service.handle(Uri.parse('mallowwallet://v1/signIn'));
      await settle(tester);
      device = [device[3]];
      session = [device[0]];
      service.handle(app.connect());
      await settle(tester);

      // The wallet never opens a link of the sender's choosing unasked.
      expect(opened, isEmpty);
      expect(presenter.asked, isEmpty);
      expect(presenter.messages, hasLength(6));
      expect(presenter.messages.last, contains('Add a Solana wallet'));
      expect(service.sessions.value, isEmpty);
    });

    testWidgets('serves devnet in a development build', (tester) async {
      await setUpService(tester);
      allowDevnet = true;
      service.dispose();
      service = build();
      await service.start();
      final app = _App();
      await connect(tester, app, cluster: 'devnet');
      expect(service.sessions.value.single.chain, 'solana:devnet');

      service.handle(
        app.request('signTransaction', {
          'transaction': base58Encode([5, 6]),
        }),
      );
      await settle(tester);
      expect(signed.single.chain, 'solana:devnet');
    });

    testWidgets('a second connect with the same app key replaces the first', (
      tester,
    ) async {
      await setUpService(tester);
      final app = _App();
      await connect(tester, app);
      final first = app.session;
      await connect(tester, app);
      expect(app.session, isNot(first));
      expect(service.sessions.value, hasLength(1));

      // The first token is no longer the app's.
      service.handle(
        app.request('signMessage', {
          'message': base58Encode(utf8.encode('hi')),
        }, session: first),
      );
      await settle(tester);
      expect(signed, isEmpty);
      expect(opened.single.queryParameters['errorCode'], '4100');
    });

    testWidgets('refuses the connection when its key cannot be stored', (
      tester,
    ) async {
      await setUpService(tester);
      failWrites = true;
      presenter.answer = (connection) => connection.candidates.first;
      service.handle(_App().connect());
      await settle(tester);

      expect(opened.single.queryParameters['errorCode'], '-32603');
      expect(opened.single.queryParameters.containsKey('data'), false);
      expect(service.sessions.value, isEmpty);
      expect(presenter.messages.single, contains("couldn't save"));
    });

    testWidgets('says so when the remote switch is off', (tester) async {
      await setUpService(tester);
      enabled = false;
      service.handle(_App().connect());
      await settle(tester);
      expect(presenter.asked, isEmpty);
      expect(opened, isEmpty);
      expect(presenter.messages.single, contains('unavailable'));
    });

    testWidgets('a lock while the sheet is up is not an answer: the sheet '
        'comes back after the unlock', (tester) async {
      await setUpService(tester);
      final app = _App();
      presenter.answer = (connection) async {
        await connection.cancelled;
        return null;
      };
      service.handle(app.connect());
      await settle(tester);
      expect(presenter.asked, hasLength(1));

      unlocked = false;
      service.cancelActive();
      await settle(tester);
      // Nothing leaves a locked wallet, and nothing new is shown under it.
      expect(opened, isEmpty);
      expect(presenter.asked, hasLength(1));
      expect(service.sessions.value, isEmpty);

      presenter.answer = (connection) => connection.candidates.first;
      unlocked = true;
      service.attendedChanged();
      await settle(tester);
      expect(presenter.asked, hasLength(2));
      app.connected(opened.single);
      expect(app.address, _address);
      expect(presenter.messages, isEmpty);
    });

    testWidgets('a sheet the lock took down comes back on the wallet the '
        'user had switched to', (tester) async {
      await setUpService(tester);
      final app = _App();
      presenter.answer = (connection) async {
        // The user switches the sheet to another wallet, then the app locks.
        connection.switched!(
          connection.candidates.firstWhere((w) => w.id == 'second'),
        );
        await connection.cancelled;
        return null;
      };
      service.handle(app.connect());
      await settle(tester);
      expect(presenter.asked.single.candidates.first.id, 'sol');

      unlocked = false;
      service.cancelActive();
      await settle(tester);

      presenter.answer = (connection) => connection.candidates.first;
      unlocked = true;
      service.attendedChanged();
      await settle(tester);
      expect(presenter.asked, hasLength(2));
      expect(presenter.asked.last.candidates.first.id, 'second');
      app.connected(opened.single);
      expect(app.address, _second);

      // The pick was that sheet's alone: the next connect starts afresh.
      presenter.answer = (_) => null;
      service.handle(_App(redirect: 'otherapp://wallet', seed: 2).connect());
      await settle(tester);
      expect(presenter.asked.last.candidates.first.id, 'sol');
    });

    testWidgets('a link that brings the app back just before it locks shows '
        'no sheet until the unlock', (tester) async {
      await setUpService(tester);
      final app = _App();
      presenter.answer = (connection) => connection.candidates.first;
      // The lock engages while the link is already being taken up.
      onLoadWallets = () {
        onLoadWallets = null;
        unlocked = false;
        service.cancelActive();
      };
      service.handle(app.connect());
      await settle(tester);
      expect(presenter.asked, isEmpty);
      expect(opened, isEmpty);

      unlocked = true;
      service.attendedChanged();
      await settle(tester);
      expect(presenter.asked, hasLength(1));
      app.connected(opened.single);
    });

    testWidgets('an answer that was ready as the app locked is sent after '
        'the unlock', (tester) async {
      await setUpService(tester);
      final app = _App();
      presenter.answer = (connection) {
        unlocked = false;
        return connection.candidates.first;
      };
      service.handle(app.connect());
      await settle(tester);
      expect(presenter.asked, hasLength(1));
      expect(opened, isEmpty);

      unlocked = true;
      service.attendedChanged();
      await settle(tester);
      // Sent once, and not asked a second time.
      expect(presenter.asked, hasLength(1));
      app.connected(opened.single);
      expect(app.address, _address);
    });

    testWidgets('a held answer is dropped when the unlock comes too late', (
      tester,
    ) async {
      await setUpService(tester);
      presenter.answer = (connection) {
        unlocked = false;
        return connection.candidates.first;
      };
      service.handle(_App().connect());
      await settle(tester);

      now = now.add(const Duration(minutes: 6));
      unlocked = true;
      service.attendedChanged();
      await settle(tester);
      expect(opened, isEmpty);
    });

    testWidgets('a reset while the sheet is up drops the request for good', (
      tester,
    ) async {
      await setUpService(tester);
      presenter.answer = (connection) async {
        await connection.cancelled;
        return null;
      };
      service.handle(_App().connect());
      await settle(tester);
      expect(presenter.asked, hasLength(1));

      expect(await service.reset(), isEmpty);
      await settle(tester);
      service.attendedChanged();
      await settle(tester);
      expect(presenter.asked, hasLength(1));
      expect(opened, isEmpty);
    });
  });

  group('requests', () {
    testWidgets('signs a message through the coordinator and answers the '
        'signature', (tester) async {
      await setUpService(tester);
      final app = _App();
      await connect(tester, app);
      final message = utf8.encode('Sign in to Example');
      service.handle(
        app.request('signMessage', {
          'message': base58Encode(message),
          'display': 'utf8',
        }),
      );
      await settle(tester);

      final request = signed.single;
      expect(request.method, 'signMessage');
      expect(request.payloads.single, message);
      expect(request.wallet.id, 'sol');
      expect(request.wallet.address, _address);
      expect(request.chain, 'solana:mainnet');
      expect(request.context.canonicalOrigin, 'https://app.example.org');
      // The origin is the app's word for itself, and the review is told so.
      expect(request.context.reportedByApp, isTrue);
      // The frame names the connection by the app's public key, never by
      // its token.
      expect(request.context.tabId, isNot(contains(app.session!)));
      expect(request.context.documentToken, app.publicKey);

      final answer = opened.single;
      expect(answer.queryParameters.keys, {'nonce', 'data'});
      expect(app.read(answer), {'signature': base58Encode(_bytes(9, 64))});
      expect(presenter.messages, isEmpty);
    });

    testWidgets('signs one transaction and a batch, in base58 both ways', (
      tester,
    ) async {
      await setUpService(tester);
      final app = _App();
      await connect(tester, app);
      service.handle(
        app.request('signTransaction', {
          'transaction': base58Encode([5, 6, 7]),
        }),
      );
      await settle(tester);
      expect(signed.single.method, 'signTransaction');
      expect(signed.single.payloads.single, [5, 6, 7]);
      expect(app.read(opened.removeLast()), {
        'transaction': base58Encode([1, 5, 6, 7]),
      });

      service.handle(
        app.request('signAllTransactions', {
          'transactions': [
            base58Encode([5, 6]),
            base58Encode([0, 8]),
          ],
        }),
      );
      await settle(tester);
      expect(signed.last.method, 'signAllTransactions');
      expect(signed.last.payloads, [
        [5, 6],
        [0, 8],
      ]);
      expect(app.read(opened.removeLast()), {
        'transactions': [
          base58Encode([1, 5, 6]),
          base58Encode([1, 0, 8]),
        ],
      });
    });

    testWidgets('sends a transaction with its options and answers the '
        'signature', (tester) async {
      await setUpService(tester);
      final app = _App();
      await connect(tester, app);
      service.handle(
        app.request('signAndSendTransaction', {
          'transaction': base58Encode([5, 6, 7]),
          'sendOptions': {'skipPreflight': true, 'unknown': 1},
        }),
      );
      await settle(tester);
      expect(signed.single.method, 'signAndSendTransaction');
      expect(signed.single.options, {'skipPreflight': true});
      expect(app.read(opened.single), {
        'signature': base58Encode(_bytes(3, 64)),
      });
    });

    testWidgets("answers the coordinator's refusal as an error", (
      tester,
    ) async {
      await setUpService(tester);
      final app = _App();
      await connect(tester, app);
      onSign = (_) async =>
          throw const DappException(4001, 'User rejected the request');
      service.handle(
        app.request('signMessage', {
          'message': base58Encode(utf8.encode('hi')),
        }),
      );
      await settle(tester);
      expect(opened.removeLast().queryParameters, {
        'errorCode': '4001',
        'errorMessage': 'User rejected the request',
      });

      // Never the text of an unexpected error: it can quote a payload.
      onSign = (_) async => throw StateError('secret detail');
      service.handle(
        app.request('signMessage', {
          'message': base58Encode(utf8.encode('yo')),
        }),
      );
      await settle(tester);
      expect(opened.removeLast().queryParameters, {
        'errorCode': '-32603',
        'errorMessage': 'Wallet request failed',
      });

      // A malformed payload never reaches a review.
      signed.clear();
      service.handle(app.request('signTransaction', {'transaction': 'O0Il'}));
      service.handle(app.request('signTransaction', {'transaction': 7}));
      service.handle(app.request('signAllTransactions', {'transactions': []}));
      service.handle(app.request('signMessage', const {}));
      await settle(tester);
      expect(signed, isEmpty);
      expect(opened.map((answer) => answer.queryParameters['errorCode']), [
        '-32602',
        '-32602',
        '-32602',
        '-32602',
      ]);
    });

    testWidgets('a view-only wallet cannot sign a message', (tester) async {
      await setUpService(tester);
      final app = _App();
      presenter.answer = (connection) =>
          connection.candidates.firstWhere((w) => w.id == 'watch');
      service.handle(app.connect());
      await settle(tester);
      app.connected(opened.removeLast());

      service.handle(
        app.request('signMessage', {
          'message': base58Encode(utf8.encode('hi')),
        }),
      );
      await settle(tester);
      expect(signed, isEmpty);
      expect(opened.single.queryParameters['errorCode'], '4200');
    });

    testWidgets('ignores an app that never connected, and opens nothing', (
      tester,
    ) async {
      await setUpService(tester);
      final app = _App();
      await connect(tester, app);
      final stranger = _App(seed: 50, redirect: 'evilapp://x')
        ..walletKey = app.walletKey
        ..session = app.session;
      service.handle(
        stranger.request('signMessage', {
          'message': base58Encode(utf8.encode('hi')),
        }),
      );
      await settle(tester);
      expect(signed, isEmpty);
      expect(opened, isEmpty);
      expect(presenter.messages.single, contains('not connected'));
    });

    testWidgets("ignores a payload the connected app's key did not seal", (
      tester,
    ) async {
      await setUpService(tester);
      final app = _App();
      await connect(tester, app);
      // The app's public key is no secret; whoever copies it into a link
      // still cannot seal a payload.
      final forged = app.request('signMessage', {
        'message': base58Encode(utf8.encode('hi')),
      }, secretKey: _bytes(77, 32));
      service.handle(forged);
      await settle(tester);
      expect(signed, isEmpty);
      expect(opened, isEmpty);
      expect(presenter.messages.single, contains('was not from the app'));
    });

    testWidgets('ignores a genuine request whose answer was pointed at '
        'another app', (tester) async {
      await setUpService(tester);
      final app = _App();
      await connect(tester, app);
      final genuine = app.request('signMessage', {
        'message': base58Encode(utf8.encode('hi')),
      });
      final redirected = genuine.replace(
        queryParameters: {
          ...genuine.queryParameters,
          'redirect_link': 'evilapp://steal',
        },
      );
      service.handle(redirected);
      await settle(tester);
      expect(signed, isEmpty);
      expect(opened, isEmpty);
      expect(presenter.messages.single, contains('different app'));

      // Another path under the app's own scheme is the app's own business.
      service.handle(
        app.request('signMessage', {
          'message': base58Encode(utf8.encode('hi')),
        }, redirect: 'exampleapp://signed?step=2'),
      );
      await settle(tester);
      expect(signed, hasLength(1));
      expect(opened.single.host, 'signed');
      expect(opened.single.queryParameters['step'], '2');
    });

    testWidgets('refuses a request without the session token', (tester) async {
      await setUpService(tester);
      final app = _App();
      await connect(tester, app);
      service.handle(
        app.request('signMessage', {
          'message': base58Encode(utf8.encode('hi')),
        }, session: 'not-the-token'),
      );
      await settle(tester);
      expect(signed, isEmpty);
      expect(opened.single.queryParameters['errorCode'], '4100');
    });

    testWidgets('shows a link delivered twice only once', (tester) async {
      await setUpService(tester);
      final app = _App();
      await connect(tester, app);
      final link = app.request('signMessage', {
        'message': base58Encode(utf8.encode('hi')),
      });
      service.handle(link);
      service.handle(link);
      await settle(tester);
      service.handle(link);
      await settle(tester);
      expect(signed, hasLength(1));
      expect(opened, hasLength(1));
    });

    testWidgets('the app can disconnect, and is refused afterwards', (
      tester,
    ) async {
      await setUpService(tester);
      final app = _App();
      await connect(tester, app);
      service.handle(app.request('disconnect', const {}));
      await settle(tester);
      expect(opened.removeLast(), Uri.parse('exampleapp://wallet'));
      expect(service.sessions.value, isEmpty);
      expect(stored, isNull);

      service.handle(
        app.request('signMessage', {
          'message': base58Encode(utf8.encode('hi')),
        }),
      );
      await settle(tester);
      expect(signed, isEmpty);
      expect(opened, isEmpty);
      expect(presenter.messages.single, contains('not connected'));
    });

    testWidgets('the user can disconnect an app', (tester) async {
      await setUpService(tester);
      final app = _App();
      final other = _App(seed: 60, redirect: 'otherapp://x');
      await connect(tester, app);
      await connect(tester, other);
      expect(service.sessions.value, hasLength(2));

      await service.disconnect(
        service.sessions.value.firstWhere((view) => view.id == app.session).id,
      );
      expect(service.sessions.value.single.id, other.session);

      service.handle(
        app.request('signMessage', {
          'message': base58Encode(utf8.encode('hi')),
        }),
      );
      service.handle(
        other.request('signMessage', {
          'message': base58Encode(utf8.encode('hi')),
        }),
      );
      await settle(tester);
      expect(signed.single.context.documentToken, other.publicKey);
      expect(opened.single.scheme, 'otherapp');
    });

    testWidgets('a connection survives a restart of the app', (tester) async {
      await setUpService(tester);
      final app = _App();
      await connect(tester, app);

      service.dispose();
      store = SigningLinkSessionStore(
        read: () async => stored,
        write: (value) async => stored = value,
      );
      service = build();
      await service.start();
      expect(service.sessions.value.single.id, app.session);

      service.handle(
        app.request('signMessage', {
          'message': base58Encode(utf8.encode('hi')),
        }),
      );
      await settle(tester);
      expect(signed, hasLength(1));
      expect(app.read(opened.single), contains('signature'));
    });

    testWidgets('ends a connection whose wallet left the device', (
      tester,
    ) async {
      await setUpService(tester);
      final app = _App();
      final other = _App(seed: 60, redirect: 'otherapp://x');
      await connect(tester, app);
      presenter.answer = (connection) =>
          connection.candidates.firstWhere((w) => w.id == 'second');
      service.handle(other.connect());
      await settle(tester);
      other.connected(opened.removeLast());

      // A wallet store that is not loaded yet ends nothing.
      final all = device;
      device = [];
      await service.walletsChanged();
      expect(service.sessions.value, hasLength(2));

      device = [all[0], all[3]];
      await service.walletsChanged();
      expect(service.sessions.value.single.id, app.session);

      // Removed since the last look: found out at the request.
      device = [all[3]];
      service.handle(
        app.request('signMessage', {
          'message': base58Encode(utf8.encode('hi')),
        }),
      );
      await settle(tester);
      expect(signed, isEmpty);
      expect(opened.single.queryParameters['errorCode'], '4100');
      expect(service.sessions.value, isEmpty);
    });

    testWidgets('refuses a request while the remote switch is off', (
      tester,
    ) async {
      await setUpService(tester);
      final app = _App();
      await connect(tester, app);
      enabled = false;
      service.handle(
        app.request('signMessage', {
          'message': base58Encode(utf8.encode('hi')),
        }),
      );
      await settle(tester);
      expect(signed, isEmpty);
      expect(opened.single.queryParameters['errorCode'], '4100');
    });

    testWidgets("says so when the app's link cannot be opened", (tester) async {
      await setUpService(tester);
      final app = _App();
      await connect(tester, app);
      opens = false;
      service.handle(
        app.request('signMessage', {
          'message': base58Encode(utf8.encode('hi')),
        }),
      );
      await settle(tester);
      expect(signed, hasLength(1));
      expect(presenter.messages.single, contains("couldn't open"));
    });
  });

  group('attendance', () {
    testWidgets('a link waits for the unlock, then is taken up', (
      tester,
    ) async {
      await setUpService(tester);
      final app = _App();
      await connect(tester, app);
      unlocked = false;
      service.handle(
        app.request('signMessage', {
          'message': base58Encode(utf8.encode('hi')),
        }),
      );
      await settle(tester);
      expect(signed, isEmpty);

      unlocked = true;
      service.attendedChanged();
      await settle(tester);
      expect(signed, hasLength(1));
      expect(opened, hasLength(1));
    });

    testWidgets('a waiting link is taken up without any event, too', (
      tester,
    ) async {
      await setUpService(tester);
      final app = _App();
      await connect(tester, app);
      resumed = false;
      service.handle(
        app.request('signMessage', {
          'message': base58Encode(utf8.encode('hi')),
        }),
      );
      await settle(tester);
      expect(signed, isEmpty);

      resumed = true;
      await tester.pump(const Duration(seconds: 1));
      await settle(tester);
      expect(signed, hasLength(1));
    });

    testWidgets('a link that waited too long is dropped, and said so', (
      tester,
    ) async {
      await setUpService(tester);
      final app = _App();
      await connect(tester, app);
      unlocked = false;
      service.handle(
        app.request('signMessage', {
          'message': base58Encode(utf8.encode('hi')),
        }),
      );
      await settle(tester);

      now = now.add(const Duration(minutes: 6));
      unlocked = true;
      service.attendedChanged();
      await settle(tester);
      expect(signed, isEmpty);
      expect(opened, isEmpty);
      expect(presenter.messages.single, contains('expired'));
    });

    /// A review that stays up until the coordinator cancels it.
    Completer<Map<String, Object?>> pendingReview() {
      final signing = Completer<Map<String, Object?>>();
      onSign = (request) {
        unawaited(
          request.cancelled.then((_) {
            if (!signing.isCompleted) {
              signing.completeError(
                const DappException(4001, 'Request cancelled'),
              );
            }
          }),
        );
        return signing.future;
      };
      return signing;
    }

    testWidgets('a lock during a review is not a rejection: the review comes '
        'back after the unlock', (tester) async {
      await setUpService(tester);
      final app = _App();
      await connect(tester, app);
      pendingReview();
      service.handle(
        app.request('signMessage', {
          'message': base58Encode(utf8.encode('hi')),
        }),
      );
      await settle(tester);
      expect(signed, hasLength(1));

      unlocked = false;
      service.cancelActive();
      await settle(tester);
      // Nothing leaves a locked wallet, not even a rejection, and nothing
      // is shown under the lock screen.
      expect(opened, isEmpty);
      expect(signed, hasLength(1));

      onSign = (_) async => {'signature': base64Encode(_bytes(9, 64))};
      unlocked = true;
      service.attendedChanged();
      await settle(tester);
      // The same request, shown a second time and answered once.
      expect(signed, hasLength(2));
      expect(signed.last.payloads.single, utf8.encode('hi'));
      expect(app.read(opened.single), contains('signature'));
      expect(presenter.messages, isEmpty);
    });

    testWidgets('a request taken up just before the app locks is reviewed '
        'after the unlock', (tester) async {
      await setUpService(tester);
      final app = _App();
      await connect(tester, app);
      onLoadWallets = () {
        onLoadWallets = null;
        unlocked = false;
        service.cancelActive();
      };
      service.handle(
        app.request('signMessage', {
          'message': base58Encode(utf8.encode('hi')),
        }),
      );
      await settle(tester);
      expect(signed, isEmpty);
      expect(opened, isEmpty);

      unlocked = true;
      service.attendedChanged();
      await settle(tester);
      expect(signed, hasLength(1));
      expect(app.read(opened.single), contains('signature'));
    });

    testWidgets('a review the lock interrupted expires like any waiting '
        'link', (tester) async {
      await setUpService(tester);
      final app = _App();
      await connect(tester, app);
      pendingReview();
      service.handle(
        app.request('signMessage', {
          'message': base58Encode(utf8.encode('hi')),
        }),
      );
      await settle(tester);
      unlocked = false;
      service.cancelActive();
      await settle(tester);

      now = now.add(const Duration(minutes: 6));
      unlocked = true;
      service.attendedChanged();
      await settle(tester);
      expect(signed, hasLength(1));
      expect(opened, isEmpty);
      expect(presenter.messages.single, contains('expired'));
    });

    testWidgets('a rejection the user gave is still a rejection', (
      tester,
    ) async {
      await setUpService(tester);
      final app = _App();
      await connect(tester, app);
      onSign = (_) async =>
          throw const DappException(4001, 'User rejected the request.');
      service.handle(
        app.request('signMessage', {
          'message': base58Encode(utf8.encode('hi')),
        }),
      );
      await settle(tester);
      expect(signed, hasLength(1));
      expect(opened.single.queryParameters['errorCode'], '4001');
    });

    testWidgets('holds only so many waiting links', (tester) async {
      await setUpService(tester);
      final app = _App();
      await connect(tester, app);
      unlocked = false;
      for (var i = 0; i < 10; i++) {
        service.handle(
          app.request('signMessage', {
            'message': base58Encode(utf8.encode('message $i')),
          }),
        );
      }
      await settle(tester);
      expect(presenter.messages, hasLength(2));
      expect(presenter.messages.first, contains('Too many'));
      // The links still waiting keep a timer; the test ends before them.
      service.dispose();
    });
  });

  testWidgets('reset ends every connection and erases the keys', (
    tester,
  ) async {
    await setUpService(tester);
    final app = _App();
    await connect(tester, app);
    expect(stored, isNotNull);

    expect(await service.reset(), isEmpty);
    expect(stored, isNull);
    expect(service.sessions.value, isEmpty);

    service.handle(
      app.request('signMessage', {'message': base58Encode(utf8.encode('hi'))}),
    );
    await settle(tester);
    expect(signed, isEmpty);
    expect(opened, isEmpty);

    failWrites = true;
    expect(await service.reset(), ['sessions']);
  });
}
