import 'dart:async';

import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart';
import 'package:get_it/get_it.dart';
import 'package:injectable/injectable.dart';
import 'package:mallow_api/mallow_api.dart' as api;

import '../../../core/models/account.dart';
import '../../../core/network/auth_service.dart';
import '../../../core/observability/app_logger.dart';
import '../../../core/services/wallet_repository.dart';
import '../../../core/session/session_manager.dart';
import '../../../shared/utils/chain.dart' show apiOwnerAddress;
import 'portfolio_refresh_signal.dart';

/// Asks the backend to import the art of every wallet on this device.
///
/// The backend imports a wallet's holdings when a session starts for it, and
/// a session starts for the signing wallet only: the active Solana wallet,
/// usually. The Ethereum and Tezos wallets beside it, and every wallet of the
/// accounts not in use, were never imported, so art that reached them from
/// outside the app (a transfer from another wallet, a purchase elsewhere)
/// never showed in My Art. The backend has no listener that would catch it:
/// on Ethereum it follows only collections someone on mallow already holds.
///
/// So after the session starts, and again whenever the session or the set of
/// wallets changes, this sends the device's own (not view-only) addresses on
/// every chain, at most
/// [maxAddresses], the most recently used first ([WalletRepository
/// .getWalletsByRecentUse]), so the wallets that matter survive the cap. The
/// session's wallets are stamped as used first, which is what keeps that
/// order current.
///
/// Ethereum wallets are the exception: indexing them costs money, so the backend
/// takes one only when it signed in itself or when the request's own login is
/// signed. The proof can arrive after the first report, and the same set is
/// then sent once more. Whether a request counted as signed is the backend's
/// to say: one that still left wallets out is sent again, after
/// [leftOutBackoff].
///
/// The backend queues the same imports a session would, each behind its own
/// cooldown, so a repeat costs it little; this still skips a set it already
/// sent within [resendAfter]. When the answer says an import was queued, the
/// portfolio is refetched on [refreshSchedule]. Nothing here throws: a failed
/// request leaves the wallets to the next trigger.
@lazySingleton
class DeviceWalletImportReporter {
  DeviceWalletImportReporter(
    api.MallowApiV2Client api,
    WalletRepository wallets,
    SessionManager session,
  ) : this.test(
        api,
        sessionChanges: session,
        walletsChanges: wallets.walletsRevision,
        sessionWalletIds: () => _idsInSession(session),
        markUsed: wallets.markWalletsUsed,
        walletsByRecentUse: wallets.getWalletsByRecentUse,
        signatureChanges: GetIt.instance<AuthService>().walletSigChanges,
        isSigned: GetIt.instance<AuthService>().canSendBackgroundSignedRead,
      );

  /// Test seam. Every argument after [api] stands in for what the default
  /// constructor reads from the wallet repository and the session.
  DeviceWalletImportReporter.test(
    this._api, {
    required Listenable sessionChanges,
    required Listenable walletsChanges,
    required Iterable<String> Function() sessionWalletIds,
    required Future<void> Function(Iterable<String> ids) markUsed,
    required Future<List<WalletInfo>> Function() walletsByRecentUse,
    Listenable? signatureChanges,
    Future<bool> Function()? isSigned,
    DateTime Function()? clock,
    Duration debounce = const Duration(seconds: 2),
    Future<void> Function(Duration)? delay,
    void Function()? refresh,
  }) : _sessionChanges = sessionChanges,
       _walletsChanges = walletsChanges,
       _sessionWalletIds = sessionWalletIds,
       _markUsed = markUsed,
       _walletsByRecentUse = walletsByRecentUse,
       _signatureChanges = signatureChanges,
       _isSigned = isSigned,
       _clock = clock ?? DateTime.now,
       _debounce = debounce,
       _delay = delay ?? Future<void>.delayed,
       _refresh = refresh ?? notifyPortfolioRefresh;

  final api.MallowApiV2Client _api;
  final Listenable _sessionChanges;
  final Listenable _walletsChanges;
  final Iterable<String> Function() _sessionWalletIds;
  final Future<void> Function(Iterable<String> ids) _markUsed;
  final Future<List<WalletInfo>> Function() _walletsByRecentUse;
  final Listenable? _signatureChanges;
  final Future<bool> Function()? _isSigned;
  final DateTime Function() _clock;
  final Duration _debounce;
  final Future<void> Function(Duration) _delay;
  final void Function() _refresh;

  /// The most addresses one request may carry; the backend takes no more.
  static const maxAddresses = 20;

  /// How long an unchanged set is not sent again. Matches the backend's
  /// cooldown on a wallet's imports: a repeat sooner queues nothing.
  static const resendAfter = Duration(hours: 6);

  /// How long to wait after a rate limit, a refusal, or a backend that does
  /// not have the route yet, before asking again.
  static const rateLimitBackoff = Duration(minutes: 10);
  static const refusedBackoff = Duration(hours: 6);

  /// How long to wait before a request that went out signed, and was answered
  /// with wallets left out all the same, is sent again.
  static const leftOutBackoff = Duration(minutes: 10);

  /// When to refetch the portfolio after an import was queued, each wait
  /// measured from the previous refetch. An import of a wallet with a few
  /// tokens lands in seconds; a large one takes a minute or more.
  static const refreshSchedule = [Duration(seconds: 15), Duration(seconds: 45)];

  static const _tag = 'DeviceWalletImport';

  bool _started = false;
  Timer? _timer;
  Future<void> _pendingMark = Future.value();
  Future<void>? _inFlight;
  bool _runAgain = false;

  /// The sorted, joined set last accepted, and when.
  String? _sentFingerprint;
  DateTime? _sentAt;

  /// Whether that request carried a signed login and the backend took every
  /// wallet in it. This app's own belief that the login was signed is not
  /// enough: a backend that read the request as unsigned leaves the Ethereum
  /// wallets out, and says so in `notIndexed`.
  bool _sentSigned = false;

  /// Whether that request went out as signed and wallets were left out anyway.
  bool _sentLeftOut = false;
  DateTime? _backoffUntil;

  /// Starts listening and schedules the first report. Call once the session
  /// has started; repeat calls do nothing.
  void start() {
    if (_started) return;
    _started = true;
    _sessionChanges.addListener(_onSessionChanged);
    _walletsChanges.addListener(_schedule);
    _signatureChanges?.addListener(_schedule);
    _onSessionChanged();
  }

  /// Stops listening; [start] may follow. A reset needs no call: with the
  /// wallets gone, the next report finds nothing to send.
  @visibleForTesting
  void stop() {
    if (!_started) return;
    _started = false;
    _sessionChanges.removeListener(_onSessionChanged);
    _walletsChanges.removeListener(_schedule);
    _signatureChanges?.removeListener(_schedule);
    _timer?.cancel();
    _timer = null;
  }

  void _onSessionChanged() {
    final previous = _pendingMark;
    _pendingMark = previous.then((_) => _markSessionUsed());
    _schedule();
  }

  Future<void> _markSessionUsed() async {
    try {
      await _markUsed(_sessionWalletIds());
    } catch (error) {
      AppLogger.warn(_tag, 'usage stamp failed: $error');
    }
  }

  void _schedule() {
    _timer?.cancel();
    _timer = Timer(_debounce, () => unawaited(reportNow()));
  }

  /// Sends the device's addresses now, unless the same set went out within
  /// [resendAfter], with a signed login if there is one now. A call while one
  /// is in flight runs once more after it.
  Future<void> reportNow() {
    final running = _inFlight;
    if (running != null) {
      _runAgain = true;
      return running;
    }
    late final Future<void> run;
    run = _reportLoop().whenComplete(() {
      if (identical(_inFlight, run)) _inFlight = null;
    });
    return _inFlight = run;
  }

  Future<void> _reportLoop() async {
    do {
      _runAgain = false;
      await _report();
    } while (_runAgain);
  }

  Future<void> _report() async {
    try {
      await _pendingMark;
      final now = _clock();
      final backoff = _backoffUntil;
      if (backoff != null && now.isBefore(backoff)) return;

      final addresses = deviceAddresses(await _walletsByRecentUse());
      if (addresses.isEmpty) return;
      final fingerprint = (List.of(addresses)..sort()).join(',');
      final signed = await _isSigned?.call() ?? false;
      final sentAt = _sentAt;
      if (fingerprint == _sentFingerprint && sentAt != null) {
        final age = now.difference(sentAt);
        if ((_sentSigned || !signed) && age < resendAfter) return;
        // Signed then and now, and wallets were still left out: the backend
        // did not see the proof, or would not take them. Worth another try,
        // but not at every change.
        if (_sentLeftOut && age < leftOutBackoff) return;
      }

      final result = (await _api.postPortfolioImport(
        api.PortfolioImportRequest(addresses: addresses),
      )).result;
      final leftOut = result.notIndexed?.isNotEmpty ?? false;
      _sentFingerprint = fingerprint;
      _sentAt = now;
      _sentSigned = signed && !leftOut;
      _sentLeftOut = signed && leftOut;
      _backoffUntil = null;
      if (result.queued.isEmpty) return;
      for (final wait in refreshSchedule) {
        await _delay(wait);
        _refresh();
      }
    } on DioException catch (error) {
      final status = error.response?.statusCode;
      if (status == 429) {
        _backoffUntil = _clock().add(rateLimitBackoff);
      } else if (status != null && status >= 400 && status < 500) {
        // A 404 is a backend without the route yet; any other 4xx would be
        // refused the same way again.
        _backoffUntil = _clock().add(refusedBackoff);
      }
      AppLogger.warn(_tag, 'import request failed: ${status ?? error.type}');
    } catch (error) {
      AppLogger.warn(_tag, 'import request failed: $error');
    }
  }

  /// The addresses of [wallets], in their order, as the backend keys owners
  /// (Ethereum lowercase), without repeats or empty addresses, capped at
  /// [maxAddresses]. A wallet held on two accounts counts once, at its most
  /// recent use.
  ///
  /// View-only wallets are left out: an address the user only watches is not
  /// theirs, and sending it would tie someone else's wallet to this device.
  @visibleForTesting
  static List<String> deviceAddresses(Iterable<WalletInfo> wallets) {
    final addresses = <String>[];
    final seen = <String>{};
    for (final wallet in wallets) {
      if (wallet.address.isEmpty || !wallet.canSign) continue;
      final address = apiOwnerAddress(wallet.address);
      if (!seen.add(address)) continue;
      addresses.add(address);
      if (addresses.length == maxAddresses) break;
    }
    return addresses;
  }

  /// The wallets of the active session, on every chain: the profile's linked
  /// wallets in a Profile session, plus the account it signs with. A
  /// profile's view-only placeholders have no row and are skipped by the
  /// stamp.
  static Iterable<String> _idsInSession(SessionManager session) => {
    for (final wallet in session.sessionWallets) wallet.id,
    for (final wallet in session.activeAccount?.wallets ?? const <WalletInfo>[])
      wallet.id,
  };
}
