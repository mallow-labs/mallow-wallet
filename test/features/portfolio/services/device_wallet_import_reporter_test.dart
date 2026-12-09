import 'dart:async';

import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mallow_api/mallow_api.dart' as api;
import 'package:mallow_wallet/core/models/account.dart';
import 'package:mallow_wallet/features/portfolio/services/device_wallet_import_reporter.dart';
import 'package:mocktail/mocktail.dart';

class _Api extends Mock implements api.MallowApiV2Client {}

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

const _sol = 'jXNEv57o5g1mrpcqpbjsKQFknXd2d4BRR3NCGEdg7tR';
const _tez = 'tz1UW3b11KtZvYWLEWRg5eyxMQogE9K2tPcE';
const _ethChecksummed = '0x6EB59357615Cf4E51EF2Dd56Be6BC1DD0b4718D5';
const _eth = '0x6eb59357615cf4e51ef2dd56be6bc1dd0b4718d5';

api.ApiResponse<api.PortfolioImportResult> _answer(
  List<String> addresses, {
  List<String> queued = const [],
  List<String> notIndexed = const [],
}) => api.ApiResponse(
  // As the backend writes it: the wallets it left out are a list of its own.
  result: api.PortfolioImportResult.fromJson({
    'addresses': addresses,
    'ignored': const <String>[],
    'queued': queued,
    'notIndexed': [
      for (final address in notIndexed)
        {'address': address, 'reason': 'ethereum-not-indexable'},
    ],
  }),
);

DioException _status(int code) => DioException(
  requestOptions: RequestOptions(path: '/v2/portfolio/import'),
  response: Response(
    requestOptions: RequestOptions(path: '/v2/portfolio/import'),
    statusCode: code,
  ),
);

void main() {
  late _Api client;
  late ChangeNotifier session;
  late ChangeNotifier walletsRevision;
  late List<WalletInfo> wallets;
  late List<String> sessionIds;
  late List<List<String>> stamped;
  late DateTime now;
  late List<Duration> waits;
  late int refreshes;
  late ChangeNotifier signatures;
  late bool signed;
  late DeviceWalletImportReporter reporter;

  setUpAll(() {
    registerFallbackValue(
      const api.PortfolioImportRequest(addresses: <String>[]),
    );
  });

  setUp(() {
    client = _Api();
    session = ChangeNotifier();
    walletsRevision = ChangeNotifier();
    wallets = [
      _wallet('sol', _sol),
      _wallet('eth', _ethChecksummed, chain: 'ethereum'),
      _wallet('tez', _tez, chain: 'tezos'),
    ];
    sessionIds = ['sol', 'eth', 'tez'];
    stamped = [];
    now = DateTime.utc(2026, 11, 29, 3);
    waits = [];
    refreshes = 0;
    signatures = ChangeNotifier();
    signed = false;
    reporter = DeviceWalletImportReporter.test(
      client,
      sessionChanges: session,
      walletsChanges: walletsRevision,
      sessionWalletIds: () => sessionIds,
      markUsed: (ids) async => stamped.add(ids.toList()),
      walletsByRecentUse: () async => wallets,
      signatureChanges: signatures,
      isSigned: () async => signed,
      clock: () => now,
      debounce: Duration.zero,
      delay: (wait) async => waits.add(wait),
      refresh: () => refreshes++,
    );
    when(
      () => client.postPortfolioImport(any()),
    ).thenAnswer((_) async => _answer([_sol, _eth, _tez]));
  });

  tearDown(() => reporter.stop());

  List<String> sentAddresses() =>
      (verify(() => client.postPortfolioImport(captureAny())).captured.single
              as api.PortfolioImportRequest)
          .addresses;

  group('deviceAddresses', () {
    test('keeps the order, lowercases Ethereum and drops repeats and empty '
        'addresses', () {
      final addresses = DeviceWalletImportReporter.deviceAddresses([
        _wallet('a', _ethChecksummed, chain: 'ethereum'),
        _wallet('b', ''),
        _wallet('c', _sol),
        _wallet('d', _eth, chain: 'ethereum'),
        _wallet('e', _tez, chain: 'tezos'),
      ]);
      expect(addresses, [_eth, _sol, _tez]);
    });

    test('stops at the cap, keeping the most recently used', () {
      final many = [
        for (var i = 0; i < 150; i++)
          _wallet('w$i', '0x${i.toRadixString(16).padLeft(40, '0')}'),
      ];
      final addresses = DeviceWalletImportReporter.deviceAddresses(many);
      expect(addresses, hasLength(DeviceWalletImportReporter.maxAddresses));
      expect(addresses.first, '0x${'0' * 40}');
      expect(
        addresses.last,
        '0x${(DeviceWalletImportReporter.maxAddresses - 1).toRadixString(16).padLeft(40, '0')}',
      );
    });

    test('caps at 20, the most the backend takes', () {
      expect(DeviceWalletImportReporter.maxAddresses, 20);
    });

    test('leaves out view-only wallets', () {
      final addresses = DeviceWalletImportReporter.deviceAddresses([
        _wallet('a', _sol, type: WalletType.viewOnly),
        _wallet('b', _tez, chain: 'tezos'),
        _wallet('c', _eth, chain: 'ethereum', type: WalletType.viewOnly),
      ]);
      expect(addresses, [_tez]);
    });

    test('keeps an address held both view-only and signing', () {
      final addresses = DeviceWalletImportReporter.deviceAddresses([
        _wallet('a', _sol, type: WalletType.viewOnly),
        _wallet('b', _sol),
      ]);
      expect(addresses, [_sol]);
    });
  });

  test('start stamps the session\'s wallets, then sends every chain\'s '
      'addresses', () async {
    reporter.start();
    await pumpEventQueue();

    expect(stamped, [
      ['sol', 'eth', 'tez'],
    ]);
    expect(sentAddresses(), [_sol, _eth, _tez]);
  });

  test('an unchanged set is not sent again within the resend window, and is '
      'after it', () async {
    await reporter.reportNow();
    await reporter.reportNow();
    verify(() => client.postPortfolioImport(any())).called(1);

    now = now.add(DeviceWalletImportReporter.resendAfter);
    await reporter.reportNow();
    verify(() => client.postPortfolioImport(any())).called(1);
  });

  test('a new wallet is sent at once, whatever the window', () async {
    await reporter.reportNow();
    wallets = [
      _wallet('new', 'So11111111111111111111111111111111111111112'),
      ...wallets,
    ];
    await reporter.reportNow();

    final calls = verify(
      () => client.postPortfolioImport(captureAny()),
    ).captured.cast<api.PortfolioImportRequest>();
    expect(calls, hasLength(2));
    expect(
      calls.last.addresses.first,
      'So11111111111111111111111111111111111111112',
    );
  });

  test('a reorder alone is not a new set', () async {
    await reporter.reportNow();
    wallets = wallets.reversed.toList();
    await reporter.reportNow();
    verify(() => client.postPortfolioImport(any())).called(1);
  });

  test('the same set is sent once more when the login gets its signature, '
      'and not for any other change of proofs', () async {
    reporter.start();
    await pumpEventQueue();
    signatures.notifyListeners();
    await pumpEventQueue();
    verify(() => client.postPortfolioImport(any())).called(1);

    signed = true;
    signatures.notifyListeners();
    await pumpEventQueue();
    verify(() => client.postPortfolioImport(any())).called(1);

    signatures.notifyListeners();
    await pumpEventQueue();
    signed = false;
    signatures.notifyListeners();
    await pumpEventQueue();
    verifyNever(() => client.postPortfolioImport(any()));
  });

  test('a request the backend answered as unsigned is not recorded as '
      'signed: it goes again, but not at every change', () async {
    signed = true;
    when(
      () => client.postPortfolioImport(any()),
    ).thenAnswer((_) async => _answer([_sol, _eth, _tez], notIndexed: [_eth]));
    await reporter.reportNow();
    verify(() => client.postPortfolioImport(any())).called(1);

    now = now.add(const Duration(minutes: 5));
    await reporter.reportNow();
    verifyNever(() => client.postPortfolioImport(any()));

    // Past the short wait and far inside the six hours: sent again, and this
    // time every wallet is taken.
    when(
      () => client.postPortfolioImport(any()),
    ).thenAnswer((_) async => _answer([_sol, _eth, _tez]));
    now = now.add(DeviceWalletImportReporter.leftOutBackoff);
    await reporter.reportNow();
    verify(() => client.postPortfolioImport(any())).called(1);

    now = now.add(const Duration(hours: 1));
    await reporter.reportNow();
    verifyNever(() => client.postPortfolioImport(any()));
  });

  test('wallets left out of an unsigned request go again as soon as the '
      'login is signed', () async {
    when(
      () => client.postPortfolioImport(any()),
    ).thenAnswer((_) async => _answer([_sol, _eth, _tez], notIndexed: [_eth]));
    await reporter.reportNow();
    signed = true;
    await reporter.reportNow();
    verify(() => client.postPortfolioImport(any())).called(2);
  });

  test('a wallet change triggers a report', () async {
    reporter.start();
    await pumpEventQueue();
    clearInteractions(client);
    wallets = [
      ...wallets,
      _wallet('more', 'tz1VSUr8wwNhLAzempoch5d6hLRiTh8Cjcjb'),
    ];

    walletsRevision.notifyListeners();
    await pumpEventQueue();

    verify(() => client.postPortfolioImport(any())).called(1);
  });

  test('refreshes the portfolio only when an import was queued', () async {
    await reporter.reportNow();
    expect(refreshes, 0);

    when(
      () => client.postPortfolioImport(any()),
    ).thenAnswer((_) async => _answer([_sol, _eth, _tez], queued: [_eth]));
    wallets = [
      ...wallets,
      _wallet('more', 'tz1VSUr8wwNhLAzempoch5d6hLRiTh8Cjcjb'),
    ];
    await reporter.reportNow();

    expect(waits, DeviceWalletImportReporter.refreshSchedule);
    expect(refreshes, DeviceWalletImportReporter.refreshSchedule.length);
  });

  test('a rate limit backs off, then the same set is sent again', () async {
    when(() => client.postPortfolioImport(any())).thenThrow(_status(429));
    await reporter.reportNow();
    await reporter.reportNow();
    verify(() => client.postPortfolioImport(any())).called(1);

    when(
      () => client.postPortfolioImport(any()),
    ).thenAnswer((_) async => _answer([_sol, _eth, _tez]));
    now = now.add(DeviceWalletImportReporter.rateLimitBackoff);
    await reporter.reportNow();
    verify(() => client.postPortfolioImport(any())).called(1);
  });

  test('a backend without the route is asked again only after the refusal '
      'backoff', () async {
    when(() => client.postPortfolioImport(any())).thenThrow(_status(404));
    await reporter.reportNow();
    now = now.add(const Duration(hours: 1));
    await reporter.reportNow();
    verify(() => client.postPortfolioImport(any())).called(1);

    now = now.add(DeviceWalletImportReporter.refusedBackoff);
    await reporter.reportNow();
    verify(() => client.postPortfolioImport(any())).called(1);
  });

  test('a failure with no answer is retried on the next trigger', () async {
    when(() => client.postPortfolioImport(any())).thenThrow(
      DioException(
        requestOptions: RequestOptions(path: '/v2/portfolio/import'),
        type: DioExceptionType.connectionError,
      ),
    );
    await reporter.reportNow();
    await reporter.reportNow();
    verify(() => client.postPortfolioImport(any())).called(2);
  });

  test('a device with no wallets sends nothing', () async {
    wallets = [];
    await reporter.reportNow();
    verifyNever(() => client.postPortfolioImport(any()));
  });

  test('a failed stamp does not stop the report', () async {
    reporter = DeviceWalletImportReporter.test(
      client,
      sessionChanges: session,
      walletsChanges: walletsRevision,
      sessionWalletIds: () => sessionIds,
      markUsed: (_) async => throw StateError('db closed'),
      walletsByRecentUse: () async => wallets,
      clock: () => now,
      debounce: Duration.zero,
      delay: (wait) async {},
      refresh: () {},
    );
    reporter.start();
    await pumpEventQueue();
    verify(() => client.postPortfolioImport(any())).called(1);
  });

  test('a trigger during a request runs one more after it', () async {
    final answer = Completer<api.ApiResponse<api.PortfolioImportResult>>();
    when(
      () => client.postPortfolioImport(any()),
    ).thenAnswer((_) => answer.future);
    final first = reporter.reportNow();
    await pumpEventQueue();
    verify(() => client.postPortfolioImport(any())).called(1);

    wallets = [
      ...wallets,
      _wallet('more', 'tz1VSUr8wwNhLAzempoch5d6hLRiTh8Cjcjb'),
    ];
    final second = reporter.reportNow();
    expect(identical(first, second), isTrue);
    when(
      () => client.postPortfolioImport(any()),
    ).thenAnswer((_) async => _answer([_sol, _eth, _tez]));
    answer.complete(_answer([_sol, _eth, _tez]));
    await second;

    verify(() => client.postPortfolioImport(any())).called(1);
  });
}
