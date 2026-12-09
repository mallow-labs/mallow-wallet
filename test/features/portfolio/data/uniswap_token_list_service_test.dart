import 'dart:async';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mallow_wallet/core/database/database.dart';
import 'package:mallow_wallet/features/portfolio/data/uniswap_token_list_service.dart';

/// Every request fails, as it does with no network.
class _OfflineAdapter implements HttpClientAdapter {
  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    throw DioException.connectionError(
      requestOptions: options,
      reason: 'offline',
    );
  }

  @override
  void close({bool force = false}) {}
}

void main() {
  late MallowDatabase db;
  late UniswapTokenListService service;

  // A closed database fails every statement, which is what a refresh still in
  // flight finds when the app tears its database down.
  setUp(() async {
    db = MallowDatabase.forTesting(NativeDatabase.memory());
    await db.getEvmTokenList('ethereum');
    await db.close();
    service = UniswapTokenListService(
      db,
      Dio()..httpClientAdapter = _OfflineAdapter(),
    );
  });

  group('a failing database', () {
    test('verifiedContracts degrades to an empty set', () async {
      expect(await service.verifiedContracts(), isEmpty);
      // The failure is not memoised: a second call tries again and still
      // degrades rather than throwing.
      expect(await service.verifiedContracts(), isEmpty);
    });

    test('cachedVerifiedContracts degrades to an empty set, and the refresh it '
        'starts without awaiting raises no uncaught error', () async {
      final uncaught = <Object>[];
      await runZonedGuarded(() async {
        expect(await service.cachedVerifiedContracts(), isEmpty);
        // Let the unawaited refresh run to completion.
        for (var i = 0; i < 20; i++) {
          await Future<void>.delayed(Duration.zero);
        }
      }, (error, _) => uncaught.add(error));
      expect(uncaught, isEmpty);
    });

    test('a refresh held across another await raises no uncaught error, '
        'the way EthereumTokenService holds it', () async {
      final uncaught = <Object>[];
      await runZonedGuarded(() async {
        final verified = service.verifiedContracts();
        for (var i = 0; i < 20; i++) {
          await Future<void>.delayed(Duration.zero);
        }
        expect(await verified, isEmpty);
      }, (error, _) => uncaught.add(error));
      expect(uncaught, isEmpty);
    });
  });
}
