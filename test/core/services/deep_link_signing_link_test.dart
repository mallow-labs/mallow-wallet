import 'dart:async';

import 'package:app_links/app_links.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:mallow_wallet/core/models/account.dart';
import 'package:mallow_wallet/core/router/app_router.dart';
import 'package:mallow_wallet/core/services/deep_link_handler_registry.dart';
import 'package:mallow_wallet/core/services/deep_link_service.dart';
import 'package:mallow_wallet/core/services/twitter_connect_notifier.dart';
import 'package:mallow_wallet/features/signing_links/services/signing_link_service.dart';
import 'package:mallow_wallet/features/signing_links/services/signing_link_session_store.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _FakeAppLinks extends Fake implements AppLinks {
  final _controller = StreamController<Uri>.broadcast();
  Uri? initial;

  @override
  Future<Uri?> getInitialLink() async => initial;

  @override
  Stream<Uri> get uriLinkStream => _controller.stream;

  void emit(Uri uri) => _controller.add(uri);
}

class _Presenter implements SigningLinkPresenter {
  final asked = <SigningLinkConnection>[];
  final messages = <String>[];

  @override
  BuildContext? get context => null;
  @override
  Future<WalletInfo?> approveConnection(
    SigningLinkConnection connection,
  ) async {
    asked.add(connection);
    return null;
  }

  @override
  void showMessage(String message, {bool error = false}) =>
      messages.add(message);
}

const _query =
    'app_url=https%3A%2F%2Fapp.example.org'
    '&dapp_encryption_public_key=WpSggvhoqoVW4XJvfjsB52dvVunYSQWrz6XiuMQVsCf'
    '&redirect_link=exampleapp%3A%2F%2Fconnected';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late GoRouter router;
  late _FakeAppLinks links;
  late DeepLinkService service;
  late _Presenter presenter;
  late SigningLinkService signingLinks;
  late List<Uri> offeredToHandlers;
  late List<String> twitterTokens;
  late List<String?> printed;
  late List<Uri> opened;

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    router = GoRouter(
      initialLocation: AppRoutes.home,
      routes: [
        GoRoute(
          path: AppRoutes.home,
          builder: (_, _) => const Scaffold(body: Text('home')),
        ),
      ],
    );
    links = _FakeAppLinks();
    twitterTokens = [];
    final twitterNotifier = TwitterConnectNotifier.withCompleter(
      (token) async => twitterTokens.add(token),
    );
    // A connect in progress, so a `twitter=confirm` link that got through
    // WOULD be acted on.
    await twitterNotifier.markConnectStarted();
    offeredToHandlers = [];
    printed = [];
    final original = debugPrint;
    debugPrint = (String? message, {int? wrapWidth}) => printed.add(message);
    addTearDown(() => debugPrint = original);

    presenter = _Presenter();
    opened = [];
    String? stored;
    signingLinks = SigningLinkService(
      presenter: presenter,
      store: SigningLinkSessionStore(
        read: () async => stored,
        write: (value) async => stored = value,
      ),
      deviceWallets: () async => const [
        WalletInfo(
          id: 'sol',
          address: '7EcDhSYGxXyscszYEp35KHN8vvw3svAuLKTzXwCFLtV',
          name: 'sol',
          walletType: WalletType.hd,
          chain: 'solana',
        ),
      ],
      sessionWallets: () => const [],
      attended: () => true,
      enabled: () => true,
      sign: (_, _) async => const {},
      open: (answer) async {
        opened.add(answer);
        return true;
      },
    );
    SigningLinkService.instance = signingLinks;

    service = DeepLinkService(
      router: router,
      twitterConnectNotifier: twitterNotifier,
      appLinks: links,
      handlerRegistry: DeepLinkHandlerRegistry()
        ..register((uri, {required replay}) {
          offeredToHandlers.add(uri);
          return false;
        }),
    );
  });

  tearDown(() {
    service.dispose();
    signingLinks.dispose();
    SigningLinkService.instance = null;
    router.dispose();
  });

  void expectUntouched(Object? configurationBefore) {
    expect(printed, isEmpty, reason: 'the link must never be logged');
    expect(offeredToHandlers, isEmpty);
    expect(twitterTokens, isEmpty);
    expect(
      router.routerDelegate.currentConfiguration,
      same(configurationBefore),
    );
  }

  for (final base in ['mallowwallet://v1/', 'https://mallow.art/ul/v1/']) {
    test('a signing link on $base goes to the signing-link service and '
        'nowhere else', () async {
      await service.start();
      final before = router.routerDelegate.currentConfiguration;

      // Even dressed as an X connect callback, which the same origins carry.
      links.emit(Uri.parse('${base}connect?$_query&twitter=confirm&token=t'));
      await pumpEventQueue();

      expect(
        presenter.asked.single.origin,
        Uri.parse('https://app.example.org'),
      );
      expectUntouched(before);
    });

    test('a malformed link on $base is still consumed', () async {
      await service.start();
      final before = router.routerDelegate.currentConfiguration;

      links.emit(Uri.parse('${base}connect?twitter=confirm&token=t'));
      links.emit(Uri.parse('${base}artwork?twitter=confirm&token=t'));
      await pumpEventQueue();

      expect(presenter.asked, isEmpty);
      expect(presenter.messages, hasLength(2));
      expect(opened, isEmpty);
      expectUntouched(before);
    });
  }

  test(
    'the OS replay of a link that launched the app asks only once',
    () async {
      links.initial = Uri.parse('mallowwallet://v1/connect?$_query');
      await service.start();
      // app_links replays the cold-start link on its stream.
      links.emit(links.initial!);
      await pumpEventQueue();

      expect(presenter.asked, hasLength(1));
    },
  );

  test('a later link with the same text is a new request', () async {
    await service.start();
    final link = Uri.parse('mallowwallet://v1/connect?$_query');
    links.emit(link);
    await pumpEventQueue();
    links.emit(link);
    await pumpEventQueue();

    expect(presenter.asked, hasLength(2));
  });

  test('without the service the link is consumed and does nothing', () async {
    SigningLinkService.instance = null;
    await service.start();
    final before = router.routerDelegate.currentConfiguration;

    links.emit(
      Uri.parse('mallowwallet://v1/connect?$_query&twitter=confirm&token=t'),
    );
    await pumpEventQueue();

    expect(presenter.asked, isEmpty);
    expectUntouched(before);
  });

  test('other links on the custom scheme and the site are not taken', () async {
    await service.start();

    links.emit(Uri.parse('mallowwallet://v2/connect?$_query'));
    links.emit(Uri.parse('https://mallow.art/ul/v2/connect?$_query'));
    await pumpEventQueue();

    expect(presenter.asked, isEmpty);
    expect(presenter.messages, isEmpty);
    expect(offeredToHandlers, hasLength(2));
  });
}
