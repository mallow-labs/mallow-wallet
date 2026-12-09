import 'dart:async';

import 'package:dio/dio.dart';
import 'package:drift/drift.dart';
import 'package:injectable/injectable.dart';
import 'package:mallow_api/mallow_api.dart' show EvmHolding;

import '../../../core/config/environment.dart';
import '../../../core/data/cache_freshness.dart';
import '../../../core/database/database.dart';
import '../models/token_balance.dart';

import '../../../shared/utils/chain.dart';

/// Fetches a Tezos address's native XTZ + FA1.2/FA2 balances via the mallow
/// **v2** backend proxy (`GET {apiV2BaseUrl}/tezos/balances`) and write-through
/// caches them into [CachedBalances] (chain = `tezos`).
///
/// The Tezos balances route mirrors `/evm/balances` down to the wire shape —
/// it returns the same holding objects with a `"native"` sentinel for the chain
/// coin, so [TokenBalance.fromEvmHolding] parses both chains identically. The
/// backend (TzKT-sourced) already drops spam/dust and NFT rows, so unlike
/// [EthereumTokenService] there is no Uniswap-style verified-list classification
/// here: every returned fungible is trusted.
///
/// Mirrors `EthereumTokenService` in shape — per-address in-flight coalescing
/// and stale-cache fallback — but is a separate provider because the data
/// source and chain semantics differ. Tezos is mainnet-only on the backend; the
/// `chain` query param is accepted but ignored there.
@lazySingleton
class TezosTokenService {
  TezosTokenService(this._database, this._dio);

  final MallowDatabase _database;
  final Dio _dio;

  static const _chain = Chain.tezos;

  /// Cache staleness threshold matching Solana [TokenRepository.staleTtl].
  static const staleTtl = Duration(seconds: 30);

  /// In-memory last-fetch timestamps keyed by address so empty wallets
  /// (zero rows in `cached_balances`) still honor [staleTtl]. Held only for a
  /// fetch that found nothing: a wallet with balances takes the time from its
  /// rows, which are deleted with the wallet, and a stamp here would outlive
  /// them.
  final Map<String, DateTime> _lastFetchedAt = {};

  /// Per-address in-flight fetches, keyed by address. Many consumers (tokens
  /// tab, drawer, header aggregate) hit the same address at once; they share one
  /// network round instead of stampeding the proxy. Tezos addresses are
  /// case-sensitive base58, so the key is the address verbatim.
  final Map<String, Future<List<TokenBalance>>> _inFlight = {};

  /// The number of the fetch started last for each address.
  final Map<String, int> _latestFetch = {};

  /// Cache writes run one after another: each is a delete followed by an
  /// upsert, and two of them interleaved would leave the rows of both.
  Future<void> _cacheWrites = Future.value();

  /// Native XTZ + FA balances for [address]. Network-first with a cache
  /// fallback: on any failure the last cached rows are returned so the portfolio
  /// degrades gracefully instead of dropping the chain.
  Future<List<TokenBalance>> getTokenBalances(String address) =>
      _loadTokenBalances(address, forceRefresh: false);

  /// Starts a fresh balance fetch for [address] even when another request is
  /// already in flight (used after a confirmed transaction).
  Future<List<TokenBalance>> refreshTokenBalances(String address) =>
      _loadTokenBalances(address, forceRefresh: true);

  Future<List<TokenBalance>> _loadTokenBalances(
    String address, {
    required bool forceRefresh,
  }) {
    if (!forceRefresh) {
      final existing = _inFlight[address];
      if (existing != null) return existing;
    }

    // NB: a block body, not an arrow. `remove` returns the very future this
    // callback is attached to, and whenComplete awaits a returned future — an
    // arrow body would make it wait on itself and deadlock. (Mirrors the guard
    // in EthereumTokenService.getTokenBalances.)
    // The fetch started last for an address is the only one that may write
    // its cache. A forced refresh starts while an older fetch is still in
    // flight, and the older answer can arrive after the newer one.
    final sequence = (_latestFetch[address] ?? 0) + 1;
    _latestFetch[address] = sequence;
    late final Future<List<TokenBalance>> future;
    future = _fetch(address, isLatest: () => _latestFetch[address] == sequence)
        .whenComplete(() {
          if (identical(_inFlight[address], future)) {
            _inFlight.remove(address);
          }
        });
    _inFlight[address] = future;
    return future;
  }

  /// Timestamp of the last cache update for [address], checking both DB rows
  /// and in-memory timestamps (which cover empty wallets with zero DB rows).
  Future<DateTime?> getCacheTimestamp(String address) async {
    final dbTime = await _database.getBalancesCacheTime(address);
    final memTime = _lastFetchedAt[address];
    if (dbTime == null) return memTime;
    if (memTime == null) return dbTime;
    return memTime.isAfter(dbTime) ? memTime : dbTime;
  }

  /// Whether [address]'s cached Tezos balances are stale or absent.
  Future<bool> isCacheStale(String address) async {
    return CacheFreshness.isStale(await getCacheTimestamp(address), staleTtl);
  }

  Future<List<TokenBalance>> _fetch(
    String address, {
    required bool Function() isLatest,
  }) async {
    try {
      final holdings = await _fetchFromApi(address);
      final tokens = holdings
          .map((h) => TokenBalance.fromEvmHolding(h, chain: _chain))
          .where((t) => t.rawBalance > 0)
          // The backend already filtered spam/NFTs; every returned fungible is
          // trusted, so native XTZ and FA tokens alike are marked verified.
          .map((t) => t.copyWith(isVerified: true))
          .toList();
      final sorted = _sorted(tokens);
      await _cacheIfLatest(address, sorted, isLatest);
      return sorted;
    } catch (_) {
      return _readCache(address);
    }
  }

  Future<List<EvmHolding>> _fetchFromApi(String address) async {
    final response = await _dio.get<Map<String, dynamic>>(
      '${Config.apiV2BaseUrl}/tezos/balances',
      queryParameters: {'address': address},
    );
    // The Rust route reuses the EVM holdings shape, wrapped in the standard
    // `{ "result": [...] }` envelope (`ApiResponse<Vec<EvmHolding>>`). Parse via
    // the generated [EvmHolding] model — same contract as `/evm/balances`.
    final list = (response.data?['result'] as List?) ?? const [];
    return list
        .whereType<Map<String, dynamic>>()
        .map(EvmHolding.fromJson)
        .toList();
  }

  List<TokenBalance> _sorted(List<TokenBalance> tokens) {
    return [...tokens]..sort((a, b) {
      if (a.isNative != b.isNative) return a.isNative ? -1 : 1;
      return (b.totalUsdValue ?? 0).compareTo(a.totalUsdValue ?? 0);
    });
  }

  /// Writes [tokens] as the cached balances of [address], unless a newer
  /// fetch for it has started: that one's answer is the one to keep, and an
  /// older answer landing after it must not replace it or be stamped fresh.
  Future<void> _cacheIfLatest(
    String address,
    List<TokenBalance> tokens,
    bool Function() isLatest,
  ) {
    final write = _cacheWrites.then((_) async {
      if (isLatest()) await _cache(address, tokens);
    });
    _cacheWrites = write.then((_) {}, onError: (_) {});
    return write;
  }

  Future<void> _cache(String address, List<TokenBalance> tokens) async {
    final now = CacheFreshness.nowEpochSeconds();
    final companions = tokens
        .map(
          (t) => CachedBalancesCompanion(
            walletAddress: Value(address),
            mint: Value(t.mint),
            symbol: Value(t.symbol),
            name: Value(t.name),
            decimals: Value(t.decimals),
            rawBalance: Value(t.rawBalance),
            uiBalance: Value(t.uiBalance),
            pricePerToken: Value(t.pricePerToken),
            totalUsdValue: Value(t.totalUsdValue),
            logoUrl: Value(t.logoUrl),
            isNative: Value(t.isNative),
            chain: Value(_chain.toDbString()),
            cachedAt: Value(now),
          ),
        )
        .toList();
    await _database.deleteBalances(address);
    await _database.upsertBalances(companions);
    if (companions.isEmpty) {
      _lastFetchedAt[address] = DateTime.now();
    } else {
      _lastFetchedAt.remove(address);
    }
  }

  /// Cached Tezos balances for [address] without a network call — used for the
  /// instant cache-first portfolio paint while the live fetch is in flight.
  Future<List<TokenBalance>> getCachedBalances(String address) =>
      _readCache(address);

  Future<List<TokenBalance>> _readCache(String address) async {
    final rows = await _database.getBalances(address);
    final tokens = rows
        .where((db) => Chain.fromDbString(db.chain) == _chain)
        .map(
          (db) => TokenBalance(
            mint: db.mint,
            symbol: db.symbol,
            name: db.name,
            decimals: db.decimals,
            rawBalance: db.rawBalance,
            uiBalance: db.uiBalance,
            logoUrl: db.logoUrl,
            pricePerToken: db.pricePerToken,
            totalUsdValue: db.totalUsdValue,
            isNative: db.isNative,
            isVerified: true,
            chain: _chain,
          ),
        )
        .toList();
    return _sorted(tokens);
  }
}
