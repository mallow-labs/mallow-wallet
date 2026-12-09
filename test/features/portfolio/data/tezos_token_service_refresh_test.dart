import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mallow_wallet/core/config/environment.dart';
import 'package:mallow_wallet/core/database/database.dart';
import 'package:mallow_wallet/features/portfolio/data/tezos_token_service.dart';

/// Answers each balances request, in order, with the matching entry of
/// [balances] (mutez of native XTZ) once the matching entry of [release]
/// completes.
class _ScriptedTezosAdapter implements HttpClientAdapter {
  _ScriptedTezosAdapter(this.balances)
    : release = [for (final _ in balances) Completer<void>()];

  final List<String> balances;
  final List<Completer<void>> release;
  int requests = 0;

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    final index = requests++;
    await release[index].future;
    return ResponseBody.fromString(
      jsonEncode({
        'result': [
          {
            'contractAddress': '',
            'symbol': 'XTZ',
            'decimals': 6,
            'rawBalance': balances[index],
          },
        ],
      }),
      200,
      headers: {
        Headers.contentTypeHeader: [Headers.jsonContentType],
      },
    );
  }

  @override
  void close({bool force = false}) {}
}

void main() {
  const address = 'tz1VSUr8wwNhLAzempoch5d6hLRiTh8Cjcjb';
  late MallowDatabase db;

  setUp(() {
    Config.debugOverrides['API_V2_BASE_URL'] = 'http://test.local:8090/v2';
    db = MallowDatabase.forTesting(NativeDatabase.memory());
  });
  tearDown(() {
    Config.debugOverrides.clear();
    return db.close();
  });

  // A refresh after a confirmed transaction starts while an older fetch is
  // still in flight. The older request read the balance from before the
  // transaction; if its answer lands last it must not replace the newer one
  // in the cache, nor be stamped fresh.
  test('an older fetch that answers after a forced refresh does not '
      'overwrite the cache', () async {
    final scripted = _ScriptedTezosAdapter(['5000000', '1']);
    final service = TezosTokenService(db, Dio()..httpClientAdapter = scripted);

    final older = service.getTokenBalances(address);
    final refresh = service.refreshTokenBalances(address);
    await pumpEventQueue();
    expect(scripted.requests, 2);

    scripted.release[1].complete();
    expect((await refresh).single.rawBalance, 1);
    scripted.release[0].complete();
    await older;

    expect((await service.getCachedBalances(address)).single.rawBalance, 1);
  });

  test('a fetch that is still the latest writes the cache', () async {
    final scripted = _ScriptedTezosAdapter(['7']);
    final service = TezosTokenService(db, Dio()..httpClientAdapter = scripted);

    final fetch = service.getTokenBalances(address);
    scripted.release[0].complete();
    await fetch;

    expect((await service.getCachedBalances(address)).single.rawBalance, 7);
    expect(await service.isCacheStale(address), isFalse);

    // Wallet removal deletes the rows straight from the database. Added back
    // within the TTL, the wallet must not read as freshly fetched and empty.
    await db.deleteBalances(address);
    expect(await service.isCacheStale(address), isTrue);
  });
}
