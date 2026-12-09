import 'package:dio/dio.dart';
import 'package:injectable/injectable.dart';

import '../config/environment.dart';
import '../../features/artwork/models/on_chain_asset.dart';

/// Service for querying the DAS (Digital Asset Standard) API.
///
/// Uses a dedicated Dio instance that talks to the RPC proxy (separate from
/// the main API client). The proxy fronts the DAS provider and identifies the
/// caller with [Config.clientIdHeadersFor] — this Dio has no interceptor
/// chain, so the header is host-gated once here against the endpoint every
/// method below posts to. It is withheld unless that host is configured
/// first-party, because the same setting can point at a public DAS provider.
@lazySingleton
class DasApiService {
  DasApiService()
    : _dio = Dio(
        BaseOptions(
          connectTimeout: const Duration(seconds: 15),
          receiveTimeout: const Duration(seconds: 15),
          headers: {
            'Content-Type': 'application/json',
            ...Config.clientIdHeadersFor(Uri.parse(Config.solanaRpcUrl)),
          },
        ),
      );

  final Dio _dio;

  /// Short-TTL in-memory LRU cache for DAS asset payloads. Transitions like
  /// Artwork Detail → Transfer / List / Update Listing / Edit / Split toggle
  /// otherwise re-fetch the same mint seconds apart.
  ///
  /// The cache is for display. A check made right before a transaction is
  /// built (owner, frozen, delegate) passes `forceRefresh: true`, and a flow
  /// whose transaction changed an asset calls [evict] when it succeeds.
  static const _cacheTtl = Duration(seconds: 30);
  static const _maxCacheEntries = 256;
  final Map<String, ({Map<String, dynamic> data, DateTime expiresAt})>
  _rawCache = {};
  final Map<String, Future<Map<String, dynamic>>> _rawInFlight = {};

  /// Bumped by every [evict]. A batch request that was in flight across one
  /// does not write its answers to the cache: it may have been served before
  /// the transaction the eviction was for.
  int _evictions = 0;

  /// Forget what is cached for [mintAccount], and keep a request for it that
  /// is still in flight from caching its answer.
  ///
  /// Called when a transaction that changes the asset succeeds (a sale, a
  /// cancel, a transfer, a burn): its owner, delegate or frozen state from
  /// before is now wrong, and the next read must come from the network.
  void evict(String mintAccount) {
    _evictions++;
    _rawCache.remove(mintAccount);
    _rawInFlight.remove(mintAccount);
  }

  /// Fetch on-chain asset data for [mintAccount] via the DAS getAsset method.
  ///
  /// Throws on network error or if the RPC response contains an error field.
  Future<DigitalAsset> getAsset(
    String mintAccount, {
    bool forceRefresh = false,
  }) async => DigitalAsset.fromJson(
    await getAssetRaw(mintAccount, forceRefresh: forceRefresh),
  );

  /// The unparsed DAS `getAsset` result object.
  ///
  /// [DigitalAsset] models the NFT-shaped fields only; fungible mints carry
  /// their symbol/decimals under `token_info`, which no model covers. Rather
  /// than widen [DigitalAsset] with fields every NFT caller would ignore, the
  /// token-metadata lookup reads the raw map through here so the JSON-RPC
  /// envelope, proxy headers and error handling stay in one place.
  ///
  /// Concurrent calls for the same mint coalesce, and successful responses are
  /// cached in memory for [_cacheTtl] unless [forceRefresh] is true.
  ///
  /// Throws on network error or if the RPC response contains an error field.
  Future<Map<String, dynamic>> getAssetRaw(
    String mintAccount, {
    bool forceRefresh = false,
  }) async {
    if (!forceRefresh) {
      final cached = _readCache(mintAccount);
      if (cached != null) return cached;
      final inFlight = _rawInFlight[mintAccount];
      if (inFlight != null) return inFlight;
    }

    // Only the request that is still the registered one for the mint may
    // cache its answer. A forced refresh replaces the registration and an
    // eviction removes it, so an older request that answers late cannot put
    // back what it read before either.
    late final Future<Map<String, dynamic>> future;
    future =
        _fetchAssetRaw(
          mintAccount,
          mayCache: () => identical(_rawInFlight[mintAccount], future),
        ).whenComplete(() {
          if (identical(_rawInFlight[mintAccount], future)) {
            _rawInFlight.remove(mintAccount);
          }
        });
    _rawInFlight[mintAccount] = future;
    return future;
  }

  Future<Map<String, dynamic>> _fetchAssetRaw(
    String mintAccount, {
    required bool Function() mayCache,
  }) async {
    final response = await _dio.post<Map<String, dynamic>>(
      Config.solanaRpcUrl,
      data: {
        'jsonrpc': '2.0',
        'id': 1,
        'method': 'getAsset',
        'params': {'id': mintAccount},
      },
    );

    final body = response.data!;
    if (body.containsKey('error')) {
      throw Exception('DAS getAsset error: ${body['error']}');
    }

    final result = body['result'] as Map<String, dynamic>;
    if (mayCache()) _writeCache(mintAccount, result);
    return result;
  }

  /// Fetch raw on-chain data for up to 1000 mints in one DAS `getAssetBatch`
  /// call, reusing fresh entries from [_rawCache] and populating it with newly
  /// returned items. Returns a map keyed by asset id.
  Future<Map<String, Map<String, dynamic>>> getAssetBatchRaw(
    List<String> mintAccounts, {
    bool forceRefresh = false,
  }) async {
    if (mintAccounts.isEmpty) return const {};
    final results = <String, Map<String, dynamic>>{};
    final missing = <String>[];
    for (final id in mintAccounts.toSet()) {
      final cached = forceRefresh ? null : _readCache(id);
      if (cached != null) {
        results[id] = cached;
      } else {
        missing.add(id);
      }
    }
    if (missing.isEmpty) return results;

    final evictions = _evictions;
    final response = await _dio.post<Map<String, dynamic>>(
      Config.solanaRpcUrl,
      data: {
        'jsonrpc': '2.0',
        'id': 1,
        'method': 'getAssetBatch',
        'params': {'ids': missing},
      },
    );

    final body = response.data!;
    if (body.containsKey('error')) {
      throw Exception('DAS getAssetBatch error: ${body['error']}');
    }

    final rawList = (body['result'] as List<dynamic>?) ?? const [];
    for (final item in rawList) {
      if (item is! Map<String, dynamic>) continue;
      final id = item['id'];
      if (id is String && id.isNotEmpty) {
        if (evictions == _evictions) _writeCache(id, item);
        results[id] = item;
      }
    }
    return results;
  }

  /// Fetch on-chain data for up to 1000 mints in one DAS getAssetBatch call.
  /// Unknown mints come back as null from the RPC and are dropped; assets
  /// that fail to parse are dropped too (bulk callers tolerate gaps).
  ///
  /// Throws on network error or if the RPC response contains an error field.
  Future<List<DigitalAsset>> getAssetBatch(List<String> mintAccounts) async {
    if (mintAccounts.isEmpty) return const [];
    final rawById = await getAssetBatchRaw(mintAccounts);
    final assets = <DigitalAsset>[];
    for (final id in mintAccounts) {
      final item = rawById[id];
      if (item == null) continue;
      try {
        assets.add(DigitalAsset.fromJson(item));
      } catch (_) {
        // Skip malformed entries — one bad asset never fails the batch.
      }
    }
    return assets;
  }

  Map<String, dynamic>? _readCache(String id) {
    final entry = _rawCache[id];
    if (entry == null) return null;
    if (DateTime.now().isAfter(entry.expiresAt)) {
      _rawCache.remove(id);
      return null;
    }
    return entry.data;
  }

  void _writeCache(String id, Map<String, dynamic> data) {
    _rawCache.remove(id);
    _rawCache[id] = (data: data, expiresAt: DateTime.now().add(_cacheTtl));
    while (_rawCache.length > _maxCacheEntries) {
      _rawCache.remove(_rawCache.keys.first);
    }
  }
}
