import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:jupiter_aggregator/jupiter_aggregator.dart';
import 'package:mallow_wallet/core/config/environment.dart';
import 'package:mallow_wallet/core/crypto/wallet_manager.dart';
import 'package:mallow_wallet/core/database/database.dart';
import 'package:mallow_wallet/core/network/das_api_service.dart';
import 'package:mallow_wallet/core/network/ethereum_rpc_service.dart';
import 'package:mallow_wallet/core/network/solana_rpc_service.dart';
import 'package:mallow_wallet/core/services/tx_landed_slots.dart';
import 'package:mallow_wallet/features/browser/models/dapp_request.dart';
import 'package:mallow_wallet/features/browser/services/browser_transaction_tracker.dart';
import 'package:mallow_wallet/features/browser/services/dapp_permission_service.dart';
import 'package:mallow_wallet/features/browser/services/dapp_request_coordinator.dart';
import 'package:mallow_wallet/features/browser/services/dapp_rpc_warmer.dart';
import 'package:mallow_wallet/features/browser/services/ethereum_dapp_adapter.dart';
import 'package:mallow_wallet/features/portfolio/data/jupiter_token_service.dart';
import 'package:mallow_wallet/features/portfolio/data/token_repository.dart';
import 'package:mallow_wallet/features/portfolio/models/token_balance.dart';
import 'package:mocktail/mocktail.dart';
import 'package:solana/solana.dart';

class _PassThroughHttpOverrides extends HttpOverrides {}

class _MockPriceClient extends Mock implements JupiterPriceClient {}

class _MockJupiterTokenService extends Mock implements JupiterTokenService {}

class _MockWalletManager extends Mock implements WalletManager {}

void main() {
  setUpAll(() => registerFallbackValue(<String>[]));

  tearDown(() => Config.debugOverrides.clear());

  group('TokenRepository empty-wallet TTL cache', () {
    test(
      'empty wallet caches a fetch timestamp so isCacheStale returns false',
      () async {
        final db = MallowDatabase.forTesting(NativeDatabase.memory());
        addTearDown(db.close);
        final repo = TokenRepository(
          _MockPriceClient(),
          db,
          _MockJupiterTokenService(),
        );
        const wallet = 'EmptyWallet11111111111111111111111111111111';

        expect(await repo.isCacheStale(wallet), isTrue);

        await repo.cacheBalances(wallet, const []);
        expect(await repo.getCacheTimestamp(wallet), isNotNull);
        expect(await repo.isCacheStale(wallet), isFalse);

        await repo.clearCache(wallet);
        expect(await repo.getCacheTimestamp(wallet), isNull);
        expect(await repo.isCacheStale(wallet), isTrue);
      },
    );

    // Removing a wallet deletes its balance rows straight from the database.
    // If the wallet is added back within the TTL, nothing may still call it
    // freshly fetched: it would show an empty portfolio with no fetch queued.
    test(
      'a wallet whose rows were deleted behind the repository reads as stale',
      () async {
        final db = MallowDatabase.forTesting(NativeDatabase.memory());
        addTearDown(db.close);
        final repo = TokenRepository(
          _MockPriceClient(),
          db,
          _MockJupiterTokenService(),
        );
        const wallet = 'FundedWallet1111111111111111111111111111111';

        await repo.cacheBalances(wallet, const [
          TokenBalance(
            mint: 'So11111111111111111111111111111111111111112',
            symbol: 'SOL',
            name: 'Solana',
            decimals: 9,
            rawBalance: 1000000000,
            uiBalance: 1,
          ),
        ]);
        expect(await repo.isCacheStale(wallet), isFalse);

        // What wallet removal does.
        await db.deleteBalances(wallet);

        expect(await repo.getCacheTimestamp(wallet), isNull);
        expect(await repo.isCacheStale(wallet), isTrue);
      },
    );
  });

  group('BrowserTransactionTracker batched Solana polling', () {
    testWidgets('coalesces multiple watchSigned entries into one batch RPC', (
      tester,
    ) async {
      final tracker = BrowserTransactionTracker(
        interval: const Duration(seconds: 1),
        maxPolls: 3,
      );
      addTearDown(tracker.dispose);

      final batchCalls = <List<String>>[];
      for (var i = 0; i < 10; i++) {
        tracker.watchSigned(
          signature: 'sig-$i',
          chain: 'solana:mainnet',
          lookup: (_, _) => throw StateError('single lookup must not run'),
          batchLookup: (chain, sigs) async {
            batchCalls.add(List.of(sigs));
            return {
              'value': [
                for (final s in sigs)
                  if (s == 'sig-0')
                    {'err': null, 'confirmationStatus': 'confirmed', 'slot': 42}
                  else
                    null,
              ],
            };
          },
        );
      }

      await tester.pump(const Duration(seconds: 1));
      expect(batchCalls, hasLength(1));
      expect(batchCalls.single, hasLength(10));
      expect(
        tracker.recordFor('solana:mainnet', 'sig-0')?.status,
        BrowserTransactionStatus.confirmed,
      );

      // Next tick queries only the remaining 9 unconfirmed watches in 1 call.
      await tester.pump(const Duration(seconds: 1));
      expect(batchCalls, hasLength(2));
      expect(batchCalls.last, hasLength(9));

      // Dispose before widget test invariant check so the remaining 1s poll
      // timer is cancelled.
      tracker.clear();
    });
  });

  group('EthereumDappAdapter read cache & deduplication', () {
    test('caches identical reads and coalesces concurrent requests', () async {
      var rpcCalls = 0;
      final gate = Completer<void>();
      final adapter = EthereumDappAdapter(
        walletManager: _MockWalletManager(),
        rpc: (method, params) async {
          rpcCalls++;
          await gate.future;
          return '0x1234';
        },
      );

      final pending = [
        adapter.read('eth_blockNumber', const []),
        adapter.read('eth_blockNumber', const []),
        adapter.read('eth_blockNumber', const []),
      ];
      gate.complete();
      final results = await Future.wait(pending);
      expect(results, ['0x1234', '0x1234', '0x1234']);
      expect(rpcCalls, 1);

      // Immediate follow-up hits cache with zero extra RPC calls.
      expect(await adapter.read('eth_blockNumber', const []), '0x1234');
      expect(rpcCalls, 1);
    });
  });

  group('DappRequestCoordinator read guards', () {
    late DappPermissionService permissions;
    late DappRequestCoordinator coordinator;
    final frame = DappFrameContext(
      tabId: 't1',
      generation: 1,
      origin: Uri.parse('https://dapp.example'),
      isMainFrame: true,
      isActive: true,
    );

    setUp(() {
      permissions = DappPermissionService(
        read: () async => null,
        write: (_) async {},
      );
      coordinator = DappRequestCoordinator(
        permissions: permissions,
        currentWallet: () => null,
        currentEthereumWallet: () => const DappWallet(
          id: 'eth',
          address: '0x1111111111111111111111111111111111111111',
          canSign: true,
          chains: ['eip155:1'],
        ),
        ethereumRead: (_, _) async => const <Object?>[],
        approveConnection: (_) async => false,
        execute: (_) async => const {},
        isContextCurrent: (_) => true,
      );
    });

    tearDown(() async {
      coordinator.dispose();
      await permissions.dispose();
    });

    test('rejects unbounded eth_getLogs ranges', () async {
      final earliestToLatest = await coordinator.handle({
        'id': '1',
        'namespace': 'eip155',
        'method': 'read',
        'params': {
          'method': 'eth_getLogs',
          'params': [
            {'fromBlock': 'earliest', 'toBlock': 'latest'},
          ],
        },
      }, frame);
      expect((earliestToLatest['error'] as Map?)?['code'], -32602);

      final tooWide = await coordinator.handle({
        'id': '2',
        'namespace': 'eip155',
        'method': 'read',
        'params': {
          'method': 'eth_getLogs',
          'params': [
            {'fromBlock': '0x0', 'toBlock': '0x10000'},
          ],
        },
      }, frame);
      expect((tooWide['error'] as Map?)?['code'], -32602);

      final bounded = await coordinator.handle({
        'id': '3',
        'namespace': 'eip155',
        'method': 'read',
        'params': {
          'method': 'eth_getLogs',
          'params': [
            {'fromBlock': '0x100', 'toBlock': '0x200'},
          ],
        },
      }, frame);
      expect(bounded['error'], isNull);
    });

    group('eth_getLogs with an open end', () {
      late List<String> reads;
      late Object? head;
      late DappRequestCoordinator open;

      setUp(() {
        reads = [];
        head = '0x1500000';
        open = DappRequestCoordinator(
          permissions: permissions,
          currentWallet: () => null,
          currentEthereumWallet: () => const DappWallet(
            id: 'eth',
            address: '0x1111111111111111111111111111111111111111',
            canSign: true,
            chains: ['eip155:1'],
          ),
          ethereumRead: (method, _) async {
            reads.add(method);
            if (method == 'eth_blockNumber') {
              final value = head;
              if (value is Exception) throw value;
              return value;
            }
            return const <Object?>[];
          },
          approveConnection: (_) async => false,
          execute: (_) async => const {},
          isContextCurrent: (_) => true,
        );
      });

      tearDown(() => open.dispose());

      Future<Map<String, Object?>> logs(Map<String, Object?> filter) =>
          open.handle({
            'id': 'logs',
            'namespace': 'eip155',
            'method': 'read',
            'params': {
              'method': 'eth_getLogs',
              'params': [filter],
            },
          }, frame);

      for (final (name, filter) in <(String, Map<String, Object?>)>[
        ('toBlock omitted', {'fromBlock': '0x0'}),
        ('toBlock latest', {'fromBlock': '0x0', 'toBlock': 'latest'}),
        ('toBlock finalized', {'fromBlock': '0x0', 'toBlock': 'finalized'}),
        (
          'just over the span',
          // head 0x1500000 - 0x14fd8ef = 10001 blocks.
          {'fromBlock': '0x14fd8ef', 'toBlock': 'latest'},
        ),
      ]) {
        test(
          'refuses a numbered fromBlock far behind the head: $name',
          () async {
            final response = await logs(filter);

            expect((response['error'] as Map?)?['code'], -32602);
            expect(reads, ['eth_blockNumber'], reason: 'the logs never ran');
          },
        );
      }

      test('allows a numbered fromBlock within the span of the head', () async {
        // head 0x1500000 - 0x14fd8f0 = 10000 blocks.
        final response = await logs({'fromBlock': '0x14fd8f0'});

        expect(response['error'], isNull);
        expect(reads, ['eth_blockNumber', 'eth_getLogs']);
      });

      test('refuses when the head cannot be read', () async {
        head = Exception('node down');

        final response = await logs({'fromBlock': '0x0'});

        expect(response['error'], isNotNull);
        expect(reads, ['eth_blockNumber']);
      });

      test('refuses when the head is not a block number', () async {
        head = null;

        final response = await logs({'fromBlock': '0x0'});

        expect((response['error'] as Map?)?['code'], -32603);
        expect(reads, ['eth_blockNumber']);
      });

      test('does not read the head for a closed range, a block hash or a '
          'tag-only filter', () async {
        expect(
          (await logs({'fromBlock': '0x100', 'toBlock': '0x200'}))['error'],
          isNull,
        );
        expect((await logs({'blockHash': '0x${'11' * 32}'}))['error'], isNull);
        expect((await logs({'fromBlock': 'latest'}))['error'], isNull);
        expect((await logs({}))['error'], isNull);

        expect(reads, everyElement('eth_getLogs'));
      });
    });

    test('rate-limits excessive unconnected page reads', () async {
      for (var i = 0; i < 60; i++) {
        final res = await coordinator.handle({
          'id': 'r-$i',
          'namespace': 'eip155',
          'method': 'read',
          'params': {'method': 'eth_blockNumber', 'params': const <Object?>[]},
        }, frame);
        expect(res['error'], isNull);
      }
      final throttled = await coordinator.handle({
        'id': 'r-over',
        'namespace': 'eip155',
        'method': 'read',
        'params': {'method': 'eth_blockNumber', 'params': const <Object?>[]},
      }, frame);
      expect((throttled['error'] as Map?)?['code'], -32005);
    });
  });

  group('DappRpcWarmer.clearActivity', () {
    test('cancels periodic warming when the browser closes', () async {
      var warmed = 0;
      final warmer = DappRpcWarmer(
        warmers: {'solana': () async => warmed++},
        interval: const Duration(milliseconds: 20),
        window: const Duration(seconds: 5),
      );
      addTearDown(warmer.dispose);

      warmer.touch('solana');
      expect(warmed, 1);

      warmer.clearActivity();
      await Future<void>.delayed(const Duration(milliseconds: 60));
      expect(warmed, 1);
    });
  });

  group('DasApiService caching & deduplication', () {
    test(
      'caches getAssetRaw and serves getAssetBatchRaw from cache',
      () => HttpOverrides.runWithHttpOverrides(() async {
        final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        addTearDown(() => server.close(force: true));
        final methods = <String>[];
        server.listen((req) async {
          final body =
              jsonDecode(await utf8.decoder.bind(req).join())
                  as Map<String, dynamic>;
          final method = body['method'] as String;
          methods.add(method);
          req.response.headers.contentType = ContentType.json;
          if (method == 'getAsset') {
            final id = (body['params'] as Map)['id'] as String;
            req.response.write(
              jsonEncode({
                'jsonrpc': '2.0',
                'id': 1,
                'result': {'id': id, 'interface': 'FungibleToken'},
              }),
            );
          } else {
            final ids = (body['params'] as Map)['ids'] as List<dynamic>;
            req.response.write(
              jsonEncode({
                'jsonrpc': '2.0',
                'id': 1,
                'result': [
                  for (final id in ids)
                    {'id': id, 'interface': 'FungibleToken'},
                ],
              }),
            );
          }
          await req.response.close();
        });

        Config.debugOverrides['RPC_PROXY_BASE_URL'] =
            'http://127.0.0.1:${server.port}';
        final das = DasApiService();

        // Concurrent getAssetRaw coalesces into 1 call.
        await Future.wait([das.getAssetRaw('mintA'), das.getAssetRaw('mintA')]);
        expect(methods, ['getAsset']);

        // Subsequent getAssetRaw hits cache.
        await das.getAssetRaw('mintA');
        expect(methods, ['getAsset']);

        // getAssetBatchRaw fetches only uncached mintB and populates cache for it.
        final batch = await das.getAssetBatchRaw(['mintA', 'mintB']);
        expect(batch.keys, containsAll(['mintA', 'mintB']));
        expect(methods, ['getAsset', 'getAssetBatch']);

        // mintB is now cached too.
        await das.getAssetRaw('mintB');
        expect(methods, ['getAsset', 'getAssetBatch']);
      }, _PassThroughHttpOverrides()),
    );

    /// A DAS endpoint whose `getAsset` reports the owner in [owner] at the
    /// time the request is answered. A request for an id in [held] is
    /// answered only when its completer is completed.
    Future<({DasApiService das, List<String> requests})> dasWith({
      required String Function() owner,
      Map<String, Completer<void>> held = const {},
    }) async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      final requests = <String>[];
      final served = <String>{};
      server.listen((req) async {
        final body =
            jsonDecode(await utf8.decoder.bind(req).join())
                as Map<String, dynamic>;
        final params = body['params'] as Map;
        final ids = body['method'] == 'getAsset'
            ? [params['id'] as String]
            : (params['ids'] as List).cast<String>();
        requests.add('${body['method']}:${ids.join(',')}');
        // What the node read is fixed when the request arrives.
        final ownerNow = owner();
        for (final id in ids) {
          // Only the first request for a held id waits.
          if (served.add(id)) await held[id]?.future;
        }
        Map<String, Object?> asset(String id) => {
          'id': id,
          'interface': 'V1_NFT',
          'ownership': {'owner': ownerNow},
        };
        req.response.headers.contentType = ContentType.json;
        req.response.write(
          jsonEncode({
            'jsonrpc': '2.0',
            'id': 1,
            'result': body['method'] == 'getAsset'
                ? asset(ids.single)
                : [for (final id in ids) asset(id)],
          }),
        );
        await req.response.close();
      });
      Config.debugOverrides['RPC_PROXY_BASE_URL'] =
          'http://127.0.0.1:${server.port}';
      return (das: DasApiService(), requests: requests);
    }

    String ownerOf(Map<String, dynamic> raw) =>
        (raw['ownership'] as Map)['owner'] as String;

    test(
      'a forced refresh reads the network and replaces the cached asset',
      () => HttpOverrides.runWithHttpOverrides(() async {
        var owner = 'escrow';
        final (:das, :requests) = await dasWith(owner: () => owner);

        expect(ownerOf(await das.getAssetRaw('mint')), 'escrow');
        owner = 'seller';
        expect(ownerOf(await das.getAssetRaw('mint')), 'escrow');
        expect(
          ownerOf(await das.getAssetRaw('mint', forceRefresh: true)),
          'seller',
        );
        expect(ownerOf(await das.getAssetRaw('mint')), 'seller');

        expect(requests, ['getAsset:mint', 'getAsset:mint']);
      }, _PassThroughHttpOverrides()),
    );

    test(
      'evict makes the next read come from the network',
      () => HttpOverrides.runWithHttpOverrides(() async {
        var owner = 'escrow';
        final (:das, :requests) = await dasWith(owner: () => owner);

        await das.getAssetRaw('mint');
        await das.getAssetRaw('other');
        owner = 'seller';
        das.evict('mint');

        expect(ownerOf(await das.getAssetRaw('mint')), 'seller');
        expect(ownerOf(await das.getAssetRaw('other')), 'escrow');
        expect(requests, ['getAsset:mint', 'getAsset:other', 'getAsset:mint']);
      }, _PassThroughHttpOverrides()),
    );

    test(
      'a request in flight across an eviction does not cache what it read',
      () => HttpOverrides.runWithHttpOverrides(() async {
        var owner = 'escrow';
        final release = Completer<void>();
        final (:das, :requests) = await dasWith(
          owner: () => owner,
          held: {'mint': release},
        );

        // Read before the transaction, answered after it.
        final before = das.getAssetRaw('mint');
        await Future<void>.delayed(const Duration(milliseconds: 50));
        owner = 'seller';
        das.evict('mint');
        release.complete();
        expect(ownerOf(await before), 'escrow');

        expect(ownerOf(await das.getAssetRaw('mint')), 'seller');
        expect(requests, ['getAsset:mint', 'getAsset:mint']);
      }, _PassThroughHttpOverrides()),
    );

    test(
      'a request a forced refresh overtook does not cache what it read',
      () => HttpOverrides.runWithHttpOverrides(() async {
        var owner = 'escrow';
        final release = Completer<void>();
        final (:das, :requests) = await dasWith(
          owner: () => owner,
          held: {'mint': release},
        );

        final slow = das.getAssetRaw('mint');
        await Future<void>.delayed(const Duration(milliseconds: 50));
        owner = 'seller';
        expect(
          ownerOf(await das.getAssetRaw('mint', forceRefresh: true)),
          'seller',
        );
        release.complete();
        expect(ownerOf(await slow), 'escrow');

        expect(ownerOf(await das.getAssetRaw('mint')), 'seller');
        expect(requests, ['getAsset:mint', 'getAsset:mint']);
      }, _PassThroughHttpOverrides()),
    );

    test(
      'a batch in flight across an eviction does not cache what it read',
      () => HttpOverrides.runWithHttpOverrides(() async {
        var owner = 'escrow';
        final release = Completer<void>();
        final (:das, :requests) = await dasWith(
          owner: () => owner,
          held: {'mint': release},
        );

        final before = das.getAssetBatchRaw(['mint']);
        await Future<void>.delayed(const Duration(milliseconds: 50));
        owner = 'seller';
        das.evict('mint');
        release.complete();
        expect(ownerOf((await before)['mint']!), 'escrow');

        expect(ownerOf(await das.getAssetRaw('mint')), 'seller');
        expect(requests, ['getAssetBatch:mint', 'getAsset:mint']);
      }, _PassThroughHttpOverrides()),
    );
  });

  group('SolanaRpcService caches & transfer optimizations', () {
    test(
      'caches mint program, rent, epoch, and skips blockhash/sim on plain SOL',
      () => HttpOverrides.runWithHttpOverrides(() async {
        final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        addTearDown(() => server.close(force: true));
        final methods = <String>[];
        server.listen((req) async {
          final body =
              jsonDecode(await utf8.decoder.bind(req).join())
                  as Map<String, dynamic>;
          final method = body['method'] as String;
          methods.add(method);
          req.response.headers.contentType = ContentType.json;
          final Object result = switch (method) {
            'getAccountInfo' => {
              'context': {'slot': 1},
              'value': {
                'lamports': 1000000,
                'owner': Token2022Program.programId,
                'data': ['', 'base64'],
                'executable': false,
                'rentEpoch': 0,
              },
            },
            'getMinimumBalanceForRentExemption' => 2039280,
            'getEpochInfo' => {
              'epoch': 700,
              'slotIndex': 1000,
              'slotsInEpoch': 432000,
              'absoluteSlot': 300000000,
              'blockHeight': 280000000,
            },
            'getPriorityFeeEstimate' => {'priorityFeeEstimate': 25000},
            _ => throw StateError('Unexpected RPC method: $method'),
          };
          req.response.write(
            jsonEncode({'jsonrpc': '2.0', 'id': body['id'], 'result': result}),
          );
          await req.response.close();
        });

        Config.debugOverrides['RPC_PROXY_BASE_URL'] =
            'http://127.0.0.1:${server.port}';
        final wallet = _MockWalletManager();
        const addr = 'HN7cABqLq46Es1jh92dQQisAq662SmxELLLsHHe4YWrH';
        when(() => wallet.getAddress()).thenAnswer((_) async => addr);
        final rpc = SolanaRpcService(wallet, TxLandedSlots());

        // Mint program type cached permanently.
        expect(
          await rpc.getTokenProgramTypeForMint('Mint111'),
          TokenProgramType.token2022Program,
        );
        expect(
          await rpc.getTokenProgramTypeForMint('Mint111'),
          TokenProgramType.token2022Program,
        );

        // Rent exemption cached per size.
        expect(await rpc.getMinimumBalanceForRentExemption(165), 2039280);
        expect(await rpc.getMinimumBalanceForRentExemption(165), 2039280);

        // Epoch info cached for 60s.
        expect((await rpc.getEpochProgress()).epoch, 700);
        expect(await rpc.getCurrentEpoch(), 700);

        // Plain SOL transfer skips both simulateTransaction AND
        // getLatestBlockhash (only calls getPriorityFeeEstimate).
        await rpc.buildSolTransferTx(destination: addr, lamports: 1000);

        expect(methods, [
          'getAccountInfo',
          'getMinimumBalanceForRentExemption',
          'getEpochInfo',
          'getPriorityFeeEstimate',
        ]);
      }, _PassThroughHttpOverrides()),
    );
  });

  group('EthereumRpcService suggestedGasFees cache', () {
    test(
      'deduplicates and caches GET /suggestedGasFees for 10s',
      () => HttpOverrides.runWithHttpOverrides(() async {
        final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        addTearDown(() => server.close(force: true));
        var requests = 0;
        server.listen((req) async {
          requests++;
          req.response.headers.contentType = ContentType.json;
          req.response.write(
            jsonEncode({
              'estimatedBaseFee': '10',
              'networkCongestion': 0.2,
              'latestPriorityFeeRange': ['1', '2'],
              'historicalBaseFeeRange': ['8', '12'],
              'historicalPriorityFeeRange': ['1', '3'],
              'low': {
                'suggestedMaxPriorityFeePerGas': '1',
                'suggestedMaxFeePerGas': '20',
                'minWaitTimeEstimate': 15000,
                'maxWaitTimeEstimate': 30000,
              },
              'medium': {
                'suggestedMaxPriorityFeePerGas': '2',
                'suggestedMaxFeePerGas': '30',
                'minWaitTimeEstimate': 15000,
                'maxWaitTimeEstimate': 30000,
              },
            }),
          );
          await req.response.close();
        });

        Config.debugOverrides['EVM_GAS_API_URL'] =
            'http://127.0.0.1:${server.port}';
        final rpc = EthereumRpcService();

        await Future.wait([
          rpc.getSuggestedGasFees(),
          rpc.getSuggestedGasFees(),
        ]);
        expect(requests, 1);

        await rpc.getSuggestedGasFees();
        expect(requests, 1);
      }, _PassThroughHttpOverrides()),
    );
  });
}
