import 'dart:async';
import 'dart:math';

import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';
import 'package:injectable/injectable.dart';
import 'package:mallow_api/mallow_api.dart';

import '../data/mallow_tokens.dart';

/// In-memory cache of mint → USD price, refreshed on a 5-minute timer.
///
/// Mirrors the webapp's `useReferenceData` query (`/v0/getTokenPrices`,
/// 5-minute `refetchInterval`) so listing prices can render a live USD
/// equivalent without each call site fetching its own copy.
///
/// [prices] is a [ValueListenable] so widgets can rebuild reactively when
/// the first fetch lands or a refresh comes in. Use [usdValueOfRaw] to
/// convert an on-chain (atomic) amount in a given mint to USD.
@lazySingleton
class TokenPriceService with WidgetsBindingObserver {
  TokenPriceService(this._api);

  final MallowApiClient _api;

  static const _refreshInterval = Duration(minutes: 5);

  final ValueNotifier<Map<String, double>> _prices = ValueNotifier(const {});

  Timer? _refreshTimer;
  Future<void>? _inFlight;
  DateTime? _lastFetchAt;
  bool _started = false;
  bool _observing = false;

  ValueListenable<Map<String, double>> get prices => _prices;

  /// USD price for [mint], or null if unknown/not yet fetched.
  double? priceOf(String? mint) => mint == null ? null : _prices.value[mint];

  /// Convert a raw on-chain amount in [mint]'s smallest unit to USD.
  /// Returns null when the price isn't cached yet or the mint is unknown.
  double? usdValueOfRaw(num? rawAmount, String? mint) {
    if (rawAmount == null) return null;
    final price = priceOf(mint);
    if (price == null) return null;
    final token = tokenByMint(mint);
    final decimals = token?.decimals ?? 9;
    return rawAmount.toDouble() / pow(10, decimals) * price;
  }

  /// Kick off the initial fetch + schedule periodic refreshes. Safe to call
  /// multiple times — subsequent calls are no-ops.
  void start() {
    if (_started) return;
    _started = true;
    try {
      WidgetsBinding.instance.addObserver(this);
      _observing = true;
    } catch (_) {
      // Pure Dart unit tests without a WidgetsBinding still work.
    }
    _refresh();
    _scheduleTimer();
  }

  void _scheduleTimer() {
    _refreshTimer?.cancel();
    _refreshTimer = Timer.periodic(_refreshInterval, (_) => _refresh());
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (!_started) return;
    if (state == AppLifecycleState.paused ||
        state == AppLifecycleState.hidden) {
      _refreshTimer?.cancel();
      _refreshTimer = null;
    } else if (state == AppLifecycleState.resumed) {
      final last = _lastFetchAt;
      if (last == null || DateTime.now().difference(last) >= _refreshInterval) {
        unawaited(_refresh());
      }
      if (_refreshTimer == null) _scheduleTimer();
    }
  }

  Future<void> _refresh() {
    final existing = _inFlight;
    if (existing != null) return existing;
    final future = _fetch().whenComplete(() => _inFlight = null);
    _inFlight = future;
    return future;
  }

  Future<void> _fetch() async {
    try {
      final response = await _api.getTokenPrices();
      _prices.value = Map.unmodifiable(response.result.usdByMint);
      _lastFetchAt = DateTime.now();
    } catch (e) {
      // Price data is best-effort — failures shouldn't disrupt the UI. Keep
      // any previous cache value so an intermittent network hiccup doesn't
      // wipe a working USD display.
      debugPrint('[TokenPriceService] price fetch failed: $e');
    }
  }

  @disposeMethod
  void dispose() {
    if (_observing) {
      WidgetsBinding.instance.removeObserver(this);
      _observing = false;
    }
    _started = false;
    _refreshTimer?.cancel();
    _refreshTimer = null;
    _prices.dispose();
  }
}
