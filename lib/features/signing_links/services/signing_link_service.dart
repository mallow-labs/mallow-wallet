import 'dart:async';
import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:flutter/widgets.dart';

import '../../../core/models/account.dart' show WalletInfo;
import '../../../core/observability/app_logger.dart';
import '../../../shared/utils/chain.dart';
import '../../browser/models/dapp_request.dart';
import '../../browser/services/dapp_permission_service.dart';
import '../../browser/services/dapp_request_coordinator.dart';
import '../../wallets/services/profile_lookup_service.dart'
    show isViewOnlyPlaceholder;
import '../models/signing_link.dart';
import 'signing_link_codec.dart';
import 'signing_link_crypto.dart';
import 'signing_link_session_store.dart';

/// An app asking to connect, as the approval sheet shows it.
class SigningLinkConnection {
  const SigningLinkConnection({
    required this.origin,
    required this.chain,
    required this.candidates,
    required this.cancelled,
    this.switched,
  });

  /// The HTTPS origin the app reported as its own. Nothing verifies it.
  final Uri origin;

  /// The coordinator's chain id the connection is for.
  final String chain;

  /// The wallets the user may pick, best first. Never empty.
  final List<WalletInfo> candidates;

  /// Completes when the request must leave the screen: the app locked.
  final Future<void> cancelled;

  /// Told each wallet the user switches the sheet to. A sheet the lock takes
  /// down comes back on that wallet, not on the first candidate again.
  final void Function(WalletInfo wallet)? switched;
}

/// A connected app, as the settings list shows it.
class SigningLinkSessionView {
  const SigningLinkSessionView({
    required this.id,
    required this.origin,
    required this.address,
    required this.chain,
    required this.lastUsedAt,
  });
  final String id;
  final Uri origin;
  final String address;
  final String chain;
  final DateTime lastUsedAt;
}

/// What the service needs from the screen it shows on.
abstract class SigningLinkPresenter {
  /// A context under the root navigator, for the review sheets.
  BuildContext? get context;

  /// Asks the user to connect. Returns the wallet chosen, or null to reject.
  Future<WalletInfo?> approveConnection(SigningLinkConnection connection);
  void showMessage(String message, {bool error = false});
}

/// Signing requests from other apps on the device, sent as links: connect,
/// sign a message, sign or send a transaction (see [SigningLink] for the
/// wire format).
///
/// Every signature goes through the browser's [DappRequestCoordinator], one
/// per connection, so it gets the same validation, serial approval, timeout
/// and review sheets as a request from a page in the in-app browser. A
/// connection is bound to the wallet the user approved it with, never to
/// whichever wallet is active later.
///
/// **The sender is unknown.** Any app, and any page in another browser, can
/// send a link, and the address it reports as its own is not proven by
/// anything. So:
///
/// - a connection's grant lives only inside that connection, never in the
///   browser's store;
/// - a request is read only with the key of a connection the user approved,
///   which authenticates it as coming from whoever holds that app's key;
/// - an answer is a link the wallet opens, so it is opened only after the
///   user decided on a connect sheet, or for an authenticated request, and
///   then only under the redirect the connection was approved with. A link
///   that fails before that is reported on this screen and opens nothing,
///   so the wallet cannot be made to launch a link of the sender's choosing.
///
/// Nothing is shown while the app is locked or in the background. Links that
/// arrive then wait behind the lock screen, and are taken up in order once
/// the user has unlocked. The lock never answers for the user: a request it
/// takes off the screen goes back to the head of the line and is shown again
/// after the unlock, and an answer that was ready is sent then.
class SigningLinkService with WidgetsBindingObserver {
  SigningLinkService({
    required this.presenter,
    required SigningLinkSessionStore store,
    required Future<List<WalletInfo>> Function() deviceWallets,
    required List<WalletInfo> Function() sessionWallets,
    required bool Function() attended,
    required bool Function() enabled,
    required Future<Map<String, Object?>> Function(
      BuildContext,
      DappSigningRequest,
    )
    sign,
    required Future<bool> Function(Uri) open,
    bool Function()? canContinue,
    this.allowDevnet = false,
    this.requestLifetime = const Duration(minutes: 5),
    DateTime Function()? now,
    Random? random,
  }) : _store = store,
       _deviceWallets = deviceWallets,
       _sessionWallets = sessionWallets,
       _enabled = enabled,
       _sign = sign,
       _open = open,
       _attended = attended,
       _canContinue = canContinue ?? attended,
       _now = now ?? DateTime.now,
       _random = random ?? Random.secure();

  /// Set once at startup by `registerSigningLinksModule`.
  static SigningLinkService? instance;

  final SigningLinkPresenter presenter;
  final bool allowDevnet;

  /// How long a link may wait to be shown. The app that sent it has no way
  /// to withdraw it, and its transaction would have expired long before.
  final Duration requestLifetime;

  final SigningLinkSessionStore _store;
  final Future<List<WalletInfo>> Function() _deviceWallets;
  final List<WalletInfo> Function() _sessionWallets;
  final bool Function() _attended;

  /// Whether a request already in review may go on. Looser than [_attended]:
  /// an external signer answers while the app is briefly in the background.
  final bool Function() _canContinue;
  final bool Function() _enabled;
  final Future<Map<String, Object?>> Function(BuildContext, DappSigningRequest)
  _sign;

  /// Opens an answer link in whatever app handles it. False when none did.
  final Future<bool> Function(Uri) _open;
  final DateTime Function() _now;
  final Random _random;

  /// The connected apps, most recently used first.
  final sessions = ValueNotifier<List<SigningLinkSessionView>>(const []);

  static const _maxQueued = 8;
  static const _maxSeenNonces = 512;

  final List<({SigningLink link, DateTime receivedAt})> _queue = [];

  /// Answers that were ready while the app was locked, oldest first. Nothing
  /// leaves a locked wallet, so they are sent once it is unlocked.
  final List<
    ({Uri redirect, Uri origin, Map<String, String> parameters, DateTime at})
  >
  _held = [];

  /// How often the lock took the screen, and how often the app was reset. A
  /// request compares them with what it started under to learn that it was
  /// interrupted, and by which.
  int _locks = 0;
  int _resets = 0;

  /// The wallet the user switched a connect sheet to, and the link it was
  /// for. Kept while that link may be shown again; see [_connect].
  ({SigningLink link, String walletId})? _switched;
  final Map<String, Future<_Live>> _coordinators = {};

  /// The ids of the stored connections, as of the last [_refresh].
  Set<String> _connected = const {};

  /// Nonces of the requests already taken up, per connection. A link the OS
  /// delivers twice, or one replayed by whoever saw it, is shown once.
  final Set<String> _seenNonces = <String>{};
  List<WalletInfo> _wallets = const [];
  bool _draining = false;
  Timer? _poll;
  Completer<void>? _connecting;
  int _requestId = 0;
  bool _disposed = false;

  Future<void> start() async {
    WidgetsBinding.instance.addObserver(this);
    await _refresh();
  }

  void dispose() {
    _disposed = true;
    WidgetsBinding.instance.removeObserver(this);
    _poll?.cancel();
    _poll = null;
    _queue.clear();
    _held.clear();
    _switched = null;
    for (final live in _coordinators.values) {
      unawaited(live.then((l) => l.dispose(), onError: (_) {}));
    }
    _coordinators.clear();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) attendedChanged();
  }

  /// Takes a link in the signing-link namespace. It waits its turn, and for
  /// the user: nothing is shown over a locked or backgrounded app.
  void handle(Uri uri) {
    if (_disposed) return;
    final link = SigningLink.tryParse(uri);
    if (link == null) {
      presenter.showMessage(
        'Another app sent a request that mallow could not read',
        error: true,
      );
      return;
    }
    if (_queue.length >= _maxQueued) {
      presenter.showMessage(
        'Too many requests from other apps are waiting. Try again from the '
        'app.',
        error: true,
      );
      return;
    }
    _queue.add((link: link, receivedAt: _now()));
    unawaited(_drain());
  }

  /// Takes up queued work: the lock was lifted, or the app came back.
  void attendedChanged() {
    // A store read can fail before the first unlock; the list catches up.
    if (sessions.value.isEmpty) unawaited(_refresh());
    unawaited(_drain());
  }

  /// Takes whatever is in review off the screen, for the app lock. The lock
  /// is not the user's answer, so nothing is rejected: the request goes back
  /// to the head of the queue, and is shown again once the user unlocks.
  void cancelActive() {
    _locks++;
    _takeDown();
  }

  void _takeDown() {
    final connecting = _connecting;
    if (connecting != null && !connecting.isCompleted) connecting.complete();
    for (final live in _coordinators.values) {
      unawaited(live.then((l) => l.coordinator.invalidate(), onError: (_) {}));
    }
  }

  /// Ends the connection [id]. The app is not told: it finds out when its
  /// next request is refused.
  Future<void> disconnect(String id) => _end(id);

  /// Ends every connection whose wallet is no longer on this device.
  Future<void> walletsChanged() async {
    final List<WalletInfo> wallets;
    final List<SigningLinkSession> stored;
    try {
      wallets = await _deviceWallets();
      stored = await _store.list();
    } catch (_) {
      return;
    }
    // An empty list is a wallet store not loaded yet, or one being reset,
    // which [reset] handles; it is never a reason to end every connection.
    if (wallets.isEmpty) return;
    _wallets = wallets;
    for (final session in stored) {
      if (_walletFor(session.address) == null) {
        try {
          await _end(session.id);
        } catch (_) {
          // Tried again the next time the wallets change.
        }
      }
    }
  }

  /// Ends every connection and erases their keys, for an app reset. Returns
  /// the names of the steps that failed.
  Future<List<String>> reset() async {
    _resets++;
    _queue.clear();
    _held.clear();
    _switched = null;
    _seenNonces.clear();
    _takeDown();
    for (final live in _coordinators.values) {
      unawaited(live.then((l) => l.dispose(), onError: (_) {}));
    }
    _coordinators.clear();
    _connected = const {};
    sessions.value = const [];
    try {
      await _store.clear();
    } catch (_) {
      return ['sessions'];
    }
    return const [];
  }

  Future<void> _drain() async {
    if (_draining || _disposed) return;
    _draining = true;
    try {
      await _flush();
      while (_queue.isNotEmpty && _present() && !_disposed) {
        final item = _queue.removeAt(0);
        final resets = _resets;
        if (_now().difference(item.receivedAt) > requestLifetime) {
          presenter.showMessage(
            'A request from another app expired before mallow could show '
            'it. Try again from the app.',
            error: true,
          );
          continue;
        }
        var again = false;
        try {
          final interrupted = item.link.method == SigningLinkMethod.connect
              ? await _connect(item.link)
              : await _request(item.link);
          // The lock took it off the screen before the user answered. It
          // waits at the head of the line for the unlock, still counting
          // its lifetime from when it arrived. A reset drops it instead.
          again = interrupted && resets == _resets && !_disposed;
          if (again) _queue.insert(0, item);
        } catch (error, stackTrace) {
          // One failed link must not stall the ones behind it. The type
          // only: an error's text can quote a decrypted payload.
          AppLogger.error(
            'SigningLinks',
            'Request failed (${error.runtimeType})',
            null,
            stackTrace,
          );
          presenter.showMessage(
            "mallow couldn't handle a request from another app",
            error: true,
          );
        }
        // The wallet picked on a connect sheet matters only while that
        // sheet may come back.
        if (!again && identical(_switched?.link, item.link)) _switched = null;
      }
    } finally {
      _draining = false;
      _watch();
    }
  }

  /// Whether the user is here to be shown something: unlocked, and on a
  /// screen in the foreground.
  bool _present() => _attended() && _canContinue();

  /// Sends the answers the lock held back, now that the user is here.
  Future<void> _flush() async {
    while (_held.isNotEmpty && _present() && !_disposed) {
      final answer = _held.removeAt(0);
      if (_now().difference(answer.at) > requestLifetime) continue;
      await _deliver(answer.redirect, answer.origin, answer.parameters);
    }
  }

  /// A link that arrives before there is a screen, or while the app is
  /// locked, waits in the queue, and so does an answer the lock held back.
  /// The unlock and the app's return both drain them; this covers a screen
  /// that mounts without either, and drops what waited past its lifetime.
  void _watch() {
    if ((_queue.isEmpty && _held.isEmpty) || _disposed) {
      _poll?.cancel();
      _poll = null;
      return;
    }
    _poll ??= Timer.periodic(const Duration(milliseconds: 500), (_) {
      _queue.removeWhere(
        (item) => _now().difference(item.receivedAt) > requestLifetime,
      );
      _held.removeWhere(
        (answer) => _now().difference(answer.at) > requestLifetime,
      );
      if (_queue.isEmpty && _held.isEmpty) {
        _poll?.cancel();
        _poll = null;
      } else {
        unawaited(_drain());
      }
    });
  }

  /// Shows a connect request and answers it. Returns true when the lock
  /// took it off the screen before the user decided, so that it is shown
  /// again after the unlock.
  Future<bool> _connect(SigningLink link) async {
    final locks = _locks;
    if (!_enabled()) {
      presenter.showMessage(
        'Connecting to other apps is unavailable right now',
        error: true,
      );
      return false;
    }
    final origin = _origin(link.appUrl!);
    if (origin == null) {
      presenter.showMessage(
        'An app asked to connect without a secure address of its own, so '
        "mallow can't connect to it",
        error: true,
      );
      return false;
    }
    final chain = _chain(link.cluster);
    if (chain == null) {
      presenter.showMessage(
        '${origin.host} asked for a Solana network mallow does not support',
        error: true,
      );
      return false;
    }
    await _loadWallets();
    // A link that brought the app back from the background is taken up a
    // moment before the lock engages; no sheet goes up under the lock.
    if (_interrupted(locks)) return true;
    final candidates = _candidates();
    if (candidates.isEmpty) {
      presenter.showMessage(
        'Add a Solana wallet to connect to ${origin.host}',
        error: true,
      );
      return false;
    }
    // A sheet the lock took down comes back on the wallet the user had
    // switched it to, if that wallet is still one to offer.
    if (_switched case (
      link: final shown,
      :final walletId,
    ) when identical(shown, link)) {
      final at = candidates.indexWhere((w) => w.id == walletId);
      if (at > 0) candidates.insert(0, candidates.removeAt(at));
    }
    final cancelled = _connecting = Completer<void>();
    final WalletInfo? wallet;
    try {
      wallet = await presenter.approveConnection(
        SigningLinkConnection(
          origin: origin,
          chain: chain,
          candidates: candidates,
          cancelled: cancelled.future,
          switched: (wallet) => _switched = (link: link, walletId: wallet.id),
        ),
      );
    } finally {
      _connecting = null;
    }
    // Locked while the sheet was up: the user decided nothing.
    if (cancelled.isCompleted) return true;
    if (wallet == null) {
      await _sendError(
        link.redirect,
        origin,
        4001,
        'User rejected the request.',
      );
      return false;
    }
    final now = _now();
    final session = SigningLinkSession(
      id: base58Encode(_randomBytes(32)),
      dappKey: base58Encode(link.dappKey),
      secretKey: SigningLinkBox.newSecretKey(),
      origin: origin,
      redirectBase: signingLinkRedirectBase(link.redirect),
      address: wallet.address,
      chain: chain,
      createdAt: now,
      lastUsedAt: now,
    );
    try {
      await _store.put(session);
    } catch (_) {
      // The key has nowhere safe to go, so there is no connection.
      presenter.showMessage(
        "mallow couldn't save the connection to ${origin.host}",
        error: true,
      );
      await _sendError(link.redirect, origin, -32603, 'Wallet request failed');
      return false;
    }
    await _refresh();
    await _sendResult(
      session,
      link.redirect,
      {'public_key': session.address, 'session': session.id},
      // The app needs the wallet's key to read anything, so it travels
      // beside the encrypted answer, in the clear.
      clear: {
        'mallow_encryption_public_key': base58Encode(
          SigningLinkBox.publicKeyOf(session.secretKey),
        ),
      },
    );
    return false;
  }

  /// Reads a request from a connected app, shows it and answers it. Returns
  /// true when the lock took it off the screen before the user decided, so
  /// that it is shown again after the unlock.
  Future<bool> _request(SigningLink link) async {
    final locks = _locks;
    final dappKey = base58Encode(link.dappKey);
    final SigningLinkSession? session;
    try {
      session = await _store.byDappKey(dappKey);
    } catch (_) {
      presenter.showMessage(
        "mallow couldn't read its connections to other apps",
        error: true,
      );
      return false;
    }
    if (session == null) {
      presenter.showMessage(
        'An app that is not connected to mallow asked for a signature. '
        'Connect from the app first.',
        error: true,
      );
      return false;
    }
    final host = session.origin.host;
    final plain = SigningLinkBox.open(
      secretKey: session.secretKey,
      theirPublicKey: link.dappKey,
      nonce: link.nonce!,
      cipher: link.payload!,
    );
    final payload = plain == null ? null : _json(plain);
    if (payload == null) {
      presenter.showMessage(
        "A request in $host's name was not from the app you connected, so "
        'mallow ignored it',
        error: true,
      );
      return false;
    }
    // The link's redirect is outside the encryption, so whoever relays a
    // genuine request could point its answer elsewhere.
    if (signingLinkRedirectBase(link.redirect) != session.redirectBase) {
      presenter.showMessage(
        'A request from $host asked for its answer to go to a different '
        'app, so mallow ignored it',
        error: true,
      );
      return false;
    }
    // From here the request is the connected app's, and it gets an answer.
    final nonce = '$dappKey:${base58Encode(link.nonce!)}';
    if (!_seenNonces.add(nonce)) return false;
    while (_seenNonces.length > _maxSeenNonces) {
      _seenNonces.remove(_seenNonces.first);
    }
    final origin = session.origin;
    if (!_sameText(payload['session'], session.id)) {
      await _sendError(link.redirect, origin, 4100, 'Unauthorized');
      return false;
    }
    if (link.method == SigningLinkMethod.disconnect) {
      await _end(session.id);
      await _send(link.redirect, origin, const {});
      return false;
    }
    if (!_enabled()) {
      await _sendError(
        link.redirect,
        origin,
        4100,
        'Requests from other apps are unavailable right now',
      );
      return false;
    }
    await _loadWallets();
    if (_wallets.isEmpty) {
      await _sendError(link.redirect, origin, -32603, 'Wallet request failed');
      return false;
    }
    if (_walletFor(session.address) == null) {
      await _end(session.id);
      await _sendError(
        link.redirect,
        origin,
        4100,
        'The connected wallet is no longer available',
      );
      return false;
    }
    final used = session.used(_now());
    try {
      await _store.put(used);
      await _refresh();
    } catch (_) {
      // Only the list's order depends on it.
    }
    // A link that brought the app back from the background is taken up a
    // moment before the lock engages; no review goes up under the lock.
    if (_interrupted(locks)) return _again(nonce);
    final Map<String, Object?> result;
    // Whether the coordinator finished the request. From then on it is
    // never shown again, whatever happens to the answer.
    var finished = false;
    try {
      final call = decodeSigningLinkRequest(
        method: link.method,
        payload: payload,
        address: session.address,
        chain: session.chain,
      );
      final live = await _liveFor(session);
      final response = await live.coordinator.handle({
        'id': '${++_requestId}',
        'method': call.method,
        'params': call.params,
      }, live.frame);
      final error = response['error'];
      if (error is Map) {
        throw DappException(
          error['code'] as int? ?? -32603,
          error['message'] as String? ?? 'Wallet request failed',
        );
      }
      finished = true;
      result = call.result(response['result']! as Map);
    } on DappException catch (error) {
      if (!finished && _interrupted(locks)) return _again(nonce);
      // The coordinator's messages are already safe to show a website.
      await _sendError(link.redirect, origin, error.code, error.message);
      return false;
    } catch (_) {
      if (!finished && _interrupted(locks)) return _again(nonce);
      await _sendError(link.redirect, origin, -32603, 'Wallet request failed');
      return false;
    }
    await _sendResult(used, link.redirect, result);
    return false;
  }

  /// Whether the lock came down since a request started under [locks]. The
  /// lock state is asked as well: it changes a moment before
  /// [cancelActive] is called.
  bool _interrupted(int locks) => locks != _locks || !_canContinue();

  /// Lets a request the lock interrupted be taken up a second time: it was
  /// cancelled by the lock, not answered by the user.
  bool _again(String nonce) {
    _seenNonces.remove(nonce);
    return true;
  }

  Future<void> _sendResult(
    SigningLinkSession session,
    Uri redirect,
    Map<String, Object?> data, {
    Map<String, String> clear = const {},
  }) {
    final sealed = SigningLinkBox.seal(
      secretKey: session.secretKey,
      theirPublicKey: base58Decode(session.dappKey),
      plain: Uint8List.fromList(utf8.encode(jsonEncode(data))),
      random: _random,
    );
    return _send(redirect, session.origin, {
      ...clear,
      'nonce': base58Encode(sealed.nonce),
      'data': base58Encode(sealed.cipher),
    });
  }

  Future<void> _sendError(Uri redirect, Uri origin, int code, String message) =>
      _send(redirect, origin, {'errorCode': '$code', 'errorMessage': message});

  /// Opens [redirect] with the answer, which hands the screen back to the
  /// app that asked. Never while the app is locked: nothing leaves a locked
  /// wallet, so the answer is kept and sent once the user has unlocked.
  Future<void> _send(
    Uri redirect,
    Uri origin,
    Map<String, String> parameters,
  ) async {
    if (_disposed) return;
    if (!_canContinue()) {
      if (_held.length >= _maxQueued) _held.removeAt(0);
      _held.add((
        redirect: redirect,
        origin: origin,
        parameters: parameters,
        at: _now(),
      ));
      return;
    }
    await _deliver(redirect, origin, parameters);
  }

  Future<void> _deliver(
    Uri redirect,
    Uri origin,
    Map<String, String> parameters,
  ) async {
    var opened = false;
    try {
      opened = await _open(signingLinkAnswer(redirect, parameters));
    } catch (_) {
      // Reported just below.
    }
    if (!opened) {
      presenter.showMessage(
        "mallow couldn't open ${origin.host}'s app to give it the answer",
        error: true,
      );
    }
  }

  Future<_Live> _liveFor(SigningLinkSession session) {
    final existing = _coordinators[session.id];
    if (existing != null) return existing;
    final created = _createLive(session);
    _coordinators[session.id] = created;
    // A connection that could not be set up is tried afresh next time.
    created.then<void>(
      (_) {},
      onError: (Object _) {
        if (identical(_coordinators[session.id], created)) {
          _coordinators.remove(session.id);
        }
      },
    );
    return created;
  }

  Future<_Live> _createLive(SigningLinkSession session) async {
    // The connection's own grant: approved with it, gone with it, and never
    // shared with the browser's connected sites.
    String? stored;
    final permissions = DappPermissionService(
      read: () async => stored,
      write: (value) async => stored = value,
    );
    await permissions.grant(
      session.origin.origin,
      session.address,
      scopes: const ['sign'],
    );
    // The app's public key names the connection here, not its token: a
    // frame's ids are compared and may be recorded, and the token is the
    // one thing the app must keep to itself.
    final frame = DappFrameContext(
      tabId: 'signing-link:${session.dappKey}',
      generation: 0,
      origin: session.origin,
      isMainFrame: true,
      isActive: true,
      // The origin is the app's word for itself: every review says so.
      reportedByApp: true,
      documentToken: session.dappKey,
    );
    bool live() => _enabled() && _connected.contains(session.id);
    final state = _Live(permissions, frame);
    state.coordinator = DappRequestCoordinator(
      permissions: permissions,
      currentWallet: () {
        final info = _walletFor(session.address);
        if (info == null) return null;
        return DappWallet(
          id: info.id,
          address: info.address,
          canSign: info.canSign,
          canSignMessages:
              info.canSign && solanaSignsDappMessagesVerbatim(info.walletType),
          chains: [session.chain],
          type: info.walletType,
        );
      },
      // Approval happened when the connection was; nothing connects again.
      approveConnection: (_) async => false,
      execute: (request) {
        final context = presenter.context;
        if (context == null || !context.mounted) {
          throw const DappException(4001, 'Request cancelled');
        }
        return _sign(context, request);
      },
      isContextCurrent: (_) => live() && _attended(),
      // An external signer answers before the app is foregrounded again,
      // but nothing signs past the lock.
      isRequestCurrent: (_) => live() && _canContinue(),
    );
    return state;
  }

  Future<void> _end(String id) async {
    final live = _coordinators.remove(id);
    if (live != null) unawaited(live.then((l) => l.dispose(), onError: (_) {}));
    // Refused from this moment, whether or not the erase below succeeds.
    _connected = {..._connected}..remove(id);
    try {
      await _store.remove(id);
    } finally {
      await _refresh();
    }
  }

  Future<void> _refresh() async {
    final List<SigningLinkSession> stored;
    try {
      stored = await _store.list();
    } catch (_) {
      // Nothing is connected until the store can be read again.
      _connected = const {};
      return;
    }
    _connected = {for (final session in stored) session.id};
    sessions.value = List.unmodifiable([
      for (final session in stored)
        SigningLinkSessionView(
          id: session.id,
          origin: session.origin,
          address: session.address,
          chain: session.chain,
          lastUsedAt: session.lastUsedAt,
        ),
    ]);
    for (final id in _coordinators.keys.toList()) {
      if (!_connected.contains(id)) {
        final live = _coordinators.remove(id);
        unawaited(live?.then((l) => l.dispose(), onError: (_) {}));
      }
    }
  }

  Future<void> _loadWallets() async {
    try {
      final wallets = await _deviceWallets();
      if (wallets.isNotEmpty) _wallets = wallets;
    } catch (_) {
      // The wallets already known still answer.
    }
  }

  /// The Solana wallets offered at connect: the current session's first, so
  /// the default is the one the user is using, then the device's others,
  /// signable first within each. A profile's address that is not on this
  /// device is left out: the connection's signer could never be found.
  List<WalletInfo> _candidates() {
    bool usable(WalletInfo w) =>
        w.chainEnum == Chain.solana &&
        w.address.isNotEmpty &&
        !isViewOnlyPlaceholder(w);
    final session = _sessionWallets().where(usable).toList();
    final ids = {for (final w in session) w.id};
    final others = _wallets
        .where((w) => usable(w) && !ids.contains(w.id))
        .toList();
    return [
      for (final group in [session, others]) ...[
        ...group.where((w) => w.canSign),
        ...group.where((w) => !w.canSign),
      ],
    ];
  }

  WalletInfo? _walletFor(String address) {
    final matches = _wallets.where(
      (w) => w.chainEnum == Chain.solana && w.address == address,
    );
    return matches.where((w) => w.canSign).firstOrNull ?? matches.firstOrNull;
  }

  /// The coordinator's chain for a link's `cluster`, or null when the wallet
  /// does not serve it. Devnet is for development builds, as in the browser.
  String? _chain(String? cluster) => switch (cluster) {
    null || '' || 'mainnet-beta' => 'solana:mainnet',
    'devnet' when allowDevnet => 'solana:devnet',
    _ => null,
  };

  Uint8List _randomBytes(int length) => Uint8List.fromList([
    for (var i = 0; i < length; i++) _random.nextInt(256),
  ]);

  /// The HTTPS origin of the address an app reported, or null without one.
  static Uri? _origin(String url) {
    final uri = Uri.tryParse(url.trim());
    if (uri == null ||
        uri.scheme != 'https' ||
        uri.host.isEmpty ||
        uri.userInfo.isNotEmpty) {
      return null;
    }
    return Uri.parse(uri.origin);
  }

  static Map<String, Object?>? _json(Uint8List bytes) {
    try {
      final decoded = jsonDecode(utf8.decode(bytes));
      return decoded is Map ? decoded.cast<String, Object?>() : null;
    } on FormatException {
      return null;
    }
  }

  /// Whether [value] is the string [expected], compared in constant time.
  static bool _sameText(Object? value, String expected) {
    if (value is! String || value.length != expected.length) return false;
    var difference = 0;
    for (var i = 0; i < expected.length; i++) {
      difference |= value.codeUnitAt(i) ^ expected.codeUnitAt(i);
    }
    return difference == 0;
  }
}

class _Live {
  _Live(this.permissions, this.frame);
  late final DappRequestCoordinator coordinator;
  final DappPermissionService permissions;
  final DappFrameContext frame;

  void dispose() {
    coordinator.dispose();
    unawaited(permissions.dispose());
  }
}
