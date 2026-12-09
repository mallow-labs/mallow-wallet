import 'dart:async';
import 'package:flutter/foundation.dart';

enum BrowserTransactionStatus { pending, confirmed, failed, uncertain }

class BrowserTransactionRecord {
  const BrowserTransactionRecord({
    required this.signature,
    required this.chain,
    required this.status,
    required this.createdAt,
    this.slot,
  });
  final String signature;
  final String chain;
  final BrowserTransactionStatus status;
  final DateTime createdAt;
  final int? slot;
}

typedef BrowserStatusLookup =
    Future<Object?> Function(String chain, String signature);

typedef BrowserBatchStatusLookup =
    Future<Object?> Function(String chain, List<String> signatures);

class _BatchEntry {
  _BatchEntry({
    required this.key,
    required this.signature,
    required this.chain,
    required this.token,
    required this.pollLimit,
    required this.startedAt,
  });

  final String key;
  final String signature;
  final String chain;
  final Object token;
  final int pollLimit;
  final DateTime startedAt;
  int attempts = 0;
}

/// Bounded, memory-only broadcast receipts outlive browser screens. Polling is
/// read-only: an ambiguous submission is never retried by the wallet.
class BrowserTransactionTracker extends ChangeNotifier {
  BrowserTransactionTracker({
    this.interval = const Duration(seconds: 3),
    this.maxPolls = 40,
    DateTime Function()? now,
  }) : _now = now ?? DateTime.now;
  static final instance = BrowserTransactionTracker();

  /// How old a watch is before its polls use the history lookup.
  ///
  /// A plain status lookup reads the node's recent-status cache, which holds
  /// about a minute of slots. The budget is counted in polls, and timers do
  /// not run while the app is suspended, so a watch can come back minutes
  /// later with polls to spare: by then a transaction that confirmed in the
  /// meantime has left that cache, and every remaining poll would answer
  /// "unknown".
  static const historyAfter = Duration(seconds: 60);
  final DateTime Function() _now;
  static const _ethereumInterval = Duration(seconds: 12);
  static const _ethereumMaxPolls = 300;
  static const _maxBatchSize = 256;
  static const _maxUnlistedWatches = 100;
  final Duration interval;
  final int maxPolls;
  final _records = <String, BrowserTransactionRecord>{};
  final _timers = <String, Timer>{};
  final _tokens = <String, Object>{};
  final _presented = <String>{};
  final _batchEntries = <String, Map<String, _BatchEntry>>{};
  final _batchLookups = <String, BrowserBatchStatusLookup>{};
  final _batchHistoryLookups = <String, BrowserBatchStatusLookup>{};
  final _batchTimers = <String, Timer>{};
  final _unlistedWatchKeys = <String>[];
  List<BrowserTransactionRecord> get records =>
      List.unmodifiable(_records.values.toList().reversed);
  String _key(String chain, String signature) => '$chain:$signature';

  BrowserTransactionRecord? recordFor(String chain, String signature) =>
      _records[_key(chain, signature)];

  /// Whether a foreground sheet is showing this transaction's progress, so the
  /// status toast stays out of its way.
  bool isPresented(BrowserTransactionRecord record) =>
      _presented.contains(_key(record.chain, record.signature));

  /// Claims the transaction for a foreground sheet. Called before the
  /// broadcast, so the toast never sees it pending unclaimed.
  void present(String chain, String signature) {
    if (_presented.add(_key(chain, signature))) notifyListeners();
  }

  /// Hands the transaction back to the toast, which picks it up only while it
  /// is still pending: an outcome the sheet already showed is not repeated.
  void release(String chain, String signature) {
    if (_presented.remove(_key(chain, signature))) notifyListeners();
  }

  /// A transaction the wallet broadcast itself: listed at once as pending.
  ///
  /// When [batchLookup] is provided, concurrent watches on the same [chain]
  /// share one periodic timer and query statuses together (up to 256 per RPC).
  ///
  /// [historyLookup] is the same query against the node's full history. When
  /// given, it replaces the plain lookup on a watch's last poll and on every
  /// poll once the watch is [historyAfter] old, so a transaction is not
  /// reported uncertain only because it confirmed while nothing was polling.
  void start({
    required String signature,
    required String chain,
    required BrowserStatusLookup lookup,
    BrowserBatchStatusLookup? batchLookup,
    BrowserBatchStatusLookup? historyLookup,
  }) => _track(
    signature,
    chain,
    lookup,
    listed: true,
    batchLookup: batchLookup,
    historyLookup: historyLookup,
  );

  /// A transaction the wallet only signed; the website may broadcast it, or
  /// never. It is listed only once the network reports it, and a signature
  /// never seen within [maxPolls] is dropped without a trace: a sign-only
  /// request that was never sent is not a transaction the user made.
  void watchSigned({
    required String signature,
    required String chain,
    required BrowserStatusLookup lookup,
    BrowserBatchStatusLookup? batchLookup,
    BrowserBatchStatusLookup? historyLookup,
  }) {
    final key = _key(chain, signature);
    if (_records.containsKey(key) || _tokens.containsKey(key)) return;
    _track(
      signature,
      chain,
      lookup,
      listed: false,
      batchLookup: batchLookup,
      historyLookup: historyLookup,
    );
  }

  /// Whether this poll should search the node's history: the watch's last
  /// poll, or any poll once the watch is [historyAfter] old.
  bool _wantsHistory({
    required DateTime startedAt,
    required int attempt,
    required int pollLimit,
  }) => attempt >= pollLimit || _now().difference(startedAt) >= historyAfter;

  void _track(
    String signature,
    String chain,
    BrowserStatusLookup lookup, {
    required bool listed,
    BrowserBatchStatusLookup? batchLookup,
    BrowserBatchStatusLookup? historyLookup,
  }) {
    // Low-fee Ethereum broadcasts can remain pending beyond a Solana blockhash
    // lifetime. Allow an hour of receipt polling, then stop to bound RPC work.
    final ethereumBroadcast = listed && chain == 'eip155:1';
    final pollInterval = ethereumBroadcast ? _ethereumInterval : interval;
    final pollLimit = ethereumBroadcast ? _ethereumMaxPolls : maxPolls;
    final key = _key(chain, signature);
    _cancelEntry(chain, key);
    if (!listed) {
      _unlistedWatchKeys.remove(key);
      _unlistedWatchKeys.add(key);
      while (_unlistedWatchKeys.length > _maxUnlistedWatches) {
        final evicted = _unlistedWatchKeys.removeAt(0);
        final sep = evicted.lastIndexOf(':');
        if (sep > 0) {
          _cancelEntry(evicted.substring(0, sep), evicted);
        }
      }
    }
    final token = Object();
    _tokens[key] = token;
    if (listed) _list(key, signature, chain);
    final startedAt = _now();

    if (batchLookup != null && !ethereumBroadcast) {
      _batchLookups[chain] = batchLookup;
      if (historyLookup != null) {
        _batchHistoryLookups[chain] = historyLookup;
      } else {
        _batchHistoryLookups.remove(chain);
      }
      final bucket = _batchEntries.putIfAbsent(chain, () => {});
      bucket[key] = _BatchEntry(
        key: key,
        signature: signature,
        chain: chain,
        token: token,
        pollLimit: pollLimit,
        startedAt: startedAt,
      );
      _scheduleBatch(chain);
      return;
    }

    var attempts = 0;
    Future<void> poll() async {
      if (_tokens[key] != token) return;
      attempts++;
      try {
        final result =
            historyLookup != null &&
                _wantsHistory(
                  startedAt: startedAt,
                  attempt: attempts,
                  pollLimit: pollLimit,
                )
            ? await historyLookup(chain, [signature])
            : await lookup(chain, signature);
        if (_tokens[key] != token) return;
        final value = result is Map ? result['value'] : null;
        final status = value is List && value.isNotEmpty && value.first is Map
            ? value.first as Map
            : null;
        if (_applyStatus(key, signature, chain, status)) {
          _tokens.remove(key);
          _timers.remove(key);
          _unlistedWatchKeys.remove(key);
          return;
        }
      } catch (_) {
        // An unavailable status endpoint is not evidence of transaction failure.
      }
      if (_tokens[key] != token) return;
      if (attempts >= pollLimit) {
        // Only a listed record becomes uncertain; an unseen watch just ends.
        _update(key, BrowserTransactionStatus.uncertain, null);
        _tokens.remove(key);
        _timers.remove(key);
        _unlistedWatchKeys.remove(key);
        return;
      }
      _timers[key] = Timer(pollInterval, () => unawaited(poll()));
    }

    _timers[key] = Timer(pollInterval, () => unawaited(poll()));
  }

  bool _applyStatus(
    String key,
    String signature,
    String chain,
    Map<dynamic, dynamic>? status,
  ) {
    if (status != null && !_records.containsKey(key)) {
      _list(key, signature, chain);
      _unlistedWatchKeys.remove(key);
    }
    if (status != null && status['err'] != null) {
      _update(key, BrowserTransactionStatus.failed, status['slot'] as int?);
      return true;
    }
    if (status != null &&
        const [
          'confirmed',
          'finalized',
        ].contains(status['confirmationStatus'])) {
      _update(key, BrowserTransactionStatus.confirmed, status['slot'] as int?);
      return true;
    }
    return false;
  }

  void _scheduleBatch(String chain) {
    if (_batchTimers.containsKey(chain)) return;
    _batchTimers[chain] = Timer(interval, () => unawaited(_pollBatch(chain)));
  }

  Future<void> _pollBatch(String chain) async {
    _batchTimers.remove(chain);
    final bucket = _batchEntries[chain];
    final lookup = _batchLookups[chain];
    if (bucket == null || bucket.isEmpty || lookup == null) {
      _batchEntries.remove(chain);
      _batchLookups.remove(chain);
      _batchHistoryLookups.remove(chain);
      return;
    }
    final historyLookup = _batchHistoryLookups[chain];

    // Watches due a history search are queried apart from the rest, so the
    // young ones keep to the cheap recent-status lookup.
    final recent = <_BatchEntry>[];
    final aged = <_BatchEntry>[];
    for (final entry in bucket.values) {
      final wantsHistory =
          historyLookup != null &&
          _wantsHistory(
            startedAt: entry.startedAt,
            attempt: entry.attempts + 1,
            pollLimit: entry.pollLimit,
          );
      (wantsHistory ? aged : recent).add(entry);
    }
    await _pollEntries(chain, bucket, recent, lookup);
    if (historyLookup != null) {
      await _pollEntries(chain, bucket, aged, historyLookup);
    }

    // A watch cancelled during the lookups above can have emptied this bucket,
    // which unregisters it, and a watch started after that owns a new bucket
    // with its own timer. Only the registered bucket may be rescheduled or
    // removed from here: removing by chain alone would drop the newer one and
    // leave its watch pending for good.
    if (!identical(_batchEntries[chain], bucket)) return;
    if (bucket.isNotEmpty) {
      _scheduleBatch(chain);
    } else {
      _batchEntries.remove(chain);
      _batchLookups.remove(chain);
      _batchHistoryLookups.remove(chain);
    }
  }

  Future<void> _pollEntries(
    String chain,
    Map<String, _BatchEntry> bucket,
    List<_BatchEntry> entries,
    BrowserBatchStatusLookup lookup,
  ) async {
    for (var offset = 0; offset < entries.length; offset += _maxBatchSize) {
      final chunk = entries.skip(offset).take(_maxBatchSize).toList();
      final signatures = [for (final e in chunk) e.signature];
      List<dynamic>? values;
      try {
        final result = await lookup(chain, signatures);
        final rawValue = result is Map ? result['value'] : null;
        if (rawValue is List) values = rawValue;
      } catch (_) {
        // An unavailable status endpoint is not evidence of transaction failure.
      }
      for (var i = 0; i < chunk.length; i++) {
        final entry = chunk[i];
        if (_tokens[entry.key] != entry.token) {
          bucket.remove(entry.key);
          continue;
        }
        entry.attempts++;
        final item = values != null && i < values.length ? values[i] : null;
        final status = item is Map ? item : null;
        if (_applyStatus(entry.key, entry.signature, entry.chain, status)) {
          bucket.remove(entry.key);
          _tokens.remove(entry.key);
          _unlistedWatchKeys.remove(entry.key);
          continue;
        }
        if (entry.attempts >= entry.pollLimit) {
          _update(entry.key, BrowserTransactionStatus.uncertain, null);
          bucket.remove(entry.key);
          _tokens.remove(entry.key);
          _unlistedWatchKeys.remove(entry.key);
        }
      }
    }
  }

  void _cancelEntry(String chain, String key) {
    _timers.remove(key)?.cancel();
    _tokens.remove(key);
    _unlistedWatchKeys.remove(key);
    final bucket = _batchEntries[chain];
    if (bucket != null) {
      bucket.remove(key);
      if (bucket.isEmpty) {
        _batchTimers.remove(chain)?.cancel();
        _batchEntries.remove(chain);
        _batchLookups.remove(chain);
        _batchHistoryLookups.remove(chain);
      }
    }
  }

  void _list(String key, String signature, String chain) {
    if (_records.length >= 50 && !_records.containsKey(key)) {
      final oldest = _records.keys.first;
      final removed = _records.remove(oldest);
      if (removed != null) {
        _cancelEntry(removed.chain, oldest);
      } else {
        _timers.remove(oldest)?.cancel();
        _tokens.remove(oldest);
      }
      _presented.remove(oldest);
    }
    _records[key] = BrowserTransactionRecord(
      signature: signature,
      chain: chain,
      status: BrowserTransactionStatus.pending,
      createdAt: DateTime.now().toUtc(),
    );
    notifyListeners();
  }

  /// The RPC explicitly rejected this submission before enqueueing it.
  void markRejected(String chain, String signature) {
    final key = _key(chain, signature);
    _cancelEntry(chain, key);
    _update(key, BrowserTransactionStatus.failed, null);
  }

  void markUncertain(String chain, String signature) {
    final key = _key(chain, signature);
    final status = _records[key]?.status;
    if (status == BrowserTransactionStatus.pending)
      _update(key, BrowserTransactionStatus.uncertain, null);
  }

  void _update(String key, BrowserTransactionStatus status, int? slot) {
    final old = _records[key];
    if (old == null) return;
    _records[key] = BrowserTransactionRecord(
      signature: old.signature,
      chain: old.chain,
      status: status,
      createdAt: old.createdAt,
      slot: slot,
    );
    notifyListeners();
  }

  void clear() {
    for (final timer in _timers.values) {
      timer.cancel();
    }
    for (final timer in _batchTimers.values) {
      timer.cancel();
    }
    _timers.clear();
    _batchTimers.clear();
    _batchEntries.clear();
    _batchLookups.clear();
    _batchHistoryLookups.clear();
    _unlistedWatchKeys.clear();
    _tokens.clear();
    _presented.clear();
    _records.clear();
    notifyListeners();
  }

  @override
  void dispose() {
    clear();
    super.dispose();
  }
}
