import 'dart:async';

import 'package:dio/dio.dart';
import 'package:firebase_messaging/firebase_messaging.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';
import 'package:injectable/injectable.dart';

import '../../di.dart';
import '../../shared/utils/chain.dart' show apiOwnerAddress;
import '../../shared/utils/notification_link.dart';
import '../../shared/widgets/in_app_push_banner.dart';
import '../../shared/widgets/permission_settings_sheet.dart';
import '../config/environment.dart';
import '../models/account.dart';
import '../network/auth_service.dart';
import '../router/app_router.dart';
import 'preferences_service.dart';
import 'wallet_repository.dart';

/// Service for managing push notifications via Firebase Cloud Messaging.
///
/// Handles FCM token lifecycle, permission requests, and token registration
/// with the mallow backend. Uses raw Dio calls with cookie auth (same pattern
/// as AuthService).
///
/// Deep-link routing is handled via [pendingDeepLink]: the widget layer
/// observes this notifier and calls context.go() when a value is set.
/// This avoids a circular DI dependency between the service and GoRouter.
@lazySingleton
class PushNotificationService {
  PushNotificationService(this._dio, this._wallets, this._prefs) {
    // Every wallet mutation bumps this, so an import, a removal, an account
    // delete and a full reset all re-sync without their own wiring.
    _wallets.walletsRevision.addListener(_scheduleSync);
  }

  final Dio _dio;
  final WalletRepository _wallets;
  final PreferencesService _prefs;

  /// Resolved per call, never in a field initializer.
  ///
  /// `FirebaseMessaging.instance` throws `[core/no-app]` when no Firebase app
  /// exists — a hermetic E2E run that skips `Firebase.initializeApp()`, or a
  /// device where that call failed. As a field initializer that throw escapes
  /// the *constructor*, which DI resolves from `SessionInitializer.initState`,
  /// so it takes the entire main shell down with an ErrorWidget. Deferring it
  /// moves the throw into the individual methods, whose call sites already
  /// guard (session init catches, the settings/notifications screens only run
  /// on a real device).
  FirebaseMessaging get _messaging => FirebaseMessaging.instance;

  String? _currentToken;
  bool _initialized = false;

  /// Fingerprint of the last `token + addresses + Transfers switch` set
  /// successfully synced with every address proven, so a revision bump that did
  /// not change the wallet set (a rename, a reorder, a wallet switch) costs
  /// nothing. Null once a post gets no answer: the backend may have stored it.
  String? _syncedFingerprint;

  /// When the backend last accepted a sync that left this device's wallets
  /// registered, and null once it accepts an empty set, which leaves nothing
  /// to keep fresh. In memory only: a cold start syncs, so a new process has
  /// nothing to remember.
  DateTime? _lastSyncedAt;

  /// Whether the last post got no answer to act on (no connection, a 5xx, a
  /// rate limit), so the backend's copy may be behind this device's. The next
  /// resume then posts again instead of waiting out the day. A Transfers switch
  /// the backend never heard about is the case that matters.
  bool _lastPostFailed = false;

  /// When the backend refused the last post outright (any other 4xx). The same
  /// request would be refused again, so a resume repeats it once a day, not
  /// every time.
  DateTime? _lastRefusedAt;

  /// The last post asked for, which the next one waits for ([_inTurn]).
  Future<void> _posts = Future.value();

  /// The [syncAddresses] waiting for its turn, shared by every caller that asks
  /// meanwhile, and whether one of them asked for it forced.
  Future<void>? _queuedSync;
  bool _queuedSyncForced = false;

  /// The [syncIfStale] in flight, shared by concurrent callers: every mounted
  /// session reports the same resume.
  Future<void>? _staleSync;

  /// How old the last sync may be before a resume repeats it.
  ///
  /// The backend reads a device's last sync as the last time the app was
  /// opened, and stops sending to a device that has not synced for 90 days. An
  /// app that stays in memory never cold-starts, and an unchanged wallet set is
  /// never re-posted, so without this it would age out while in daily use.
  static const _resyncAfter = Duration(hours: 24);

  /// The clock [syncIfStale] reads. Replaced in tests.
  @visibleForTesting
  DateTime Function() clock = DateTime.now;

  /// How many wallets one sync may sign for, and how many failures it tolerates:
  /// each attempt takes up to two calls to the rate-limited challenge routes,
  /// and a sync must not spend the budget the user's own sign-ins need.
  static const _maxWalletsSignedPerSync = 4;

  /// How many proofs one sync carries. About 300 bytes each, which keeps the
  /// request's `Cookie` header small on top of the session's own
  /// (themselves capped, by `AuthService.maxSharedWalletProofs`).
  static const _maxProofsPerSync = 8;

  Timer? _syncDebounce;

  /// Notifier for deep-link navigation triggered by notification taps.
  ///
  /// Set when:
  /// - App is launched from a terminated-state notification tap
  ///   ([getInitialMessage] in [initialize]).
  /// - A notification is tapped while the app is in the background
  ///   ([onMessageOpenedApp] listener).
  ///
  /// The widget layer (SessionInitializer) observes this and calls
  /// context.go() when a non-null value appears, then clears it.
  final ValueNotifier<String?> pendingDeepLink = ValueNotifier(null);

  /// Initialize push notifications.
  ///
  /// Sets up listeners for token refresh and incoming messages, handles
  /// terminated-state deep links, and — if the user has already granted
  /// permission in a prior session — fetches the FCM token and registers
  /// it with the backend.
  ///
  /// Does NOT request OS permission. The dialog is triggered from the
  /// onboarding push step, the Settings toggle, or the Notifications screen on
  /// first visit (see [requestPermission]).
  ///
  /// Note: [FirebaseMessaging.onBackgroundMessage] is registered in main()
  /// before runApp() to guarantee the handler is in place before any
  /// background isolate is spawned.
  Future<void> initialize() async {
    if (_initialized) return;
    _initialized = true;

    // Check current authorization without prompting.
    final settings = await _messaging.getNotificationSettings();
    final authorized =
        settings.authorizationStatus == AuthorizationStatus.authorized ||
        settings.authorizationStatus == AuthorizationStatus.provisional;
    debugPrint(
      '[PushNotification] Permission: ${settings.authorizationStatus}',
    );

    // Only fetch + register the token when we already have permission.
    // Calling getToken() before the user grants on iOS can return null and
    // emit warnings.
    //
    // Fire-and-forget: backend token sync and optional proof signing must not
    // block cold-start rendering or listener registration. Nothing is lost on
    // failure — the next wallet mutation or stale resume re-syncs.
    if (authorized) {
      unawaited(
        syncAddresses().catchError((Object e) {
          debugPrint('[PushNotification] Initial address sync failed: $e');
        }),
      );
    }

    // Listeners are registered unconditionally — they're no-ops without
    // permission, and getInitialMessage() must run on every cold start to
    // catch terminated-state notification taps from prior granted sessions.
    _messaging.onTokenRefresh.listen(_onTokenRefresh);

    // Handle a terminated-state notification tap while configuring iOS
    // foreground presentation in parallel.
    final initialMessageFuture = _messaging.getInitialMessage();
    final presentationFuture = FirebaseMessaging.instance
        .setForegroundNotificationPresentationOptions(
          alert: true,
          badge: true,
          sound: true,
        );
    final initialMessage = await initialMessageFuture;
    await presentationFuture;
    if (initialMessage != null) {
      debugPrint(
        '[PushNotification] Launched from terminated-state notification: '
        '${initialMessage.messageId}',
      );
      final route = _routeFromNotification(initialMessage);
      pendingDeepLink.value = route;
    }

    // Foreground message handler (notification received while app is open)
    FirebaseMessaging.onMessage.listen(_onForegroundMessage);

    // Background-tap handler: app was in background and user tapped notification
    FirebaseMessaging.onMessageOpenedApp.listen((message) {
      debugPrint(
        '[PushNotification] Opened from background notification: '
        '${message.messageId}',
      );
      final route = _routeFromNotification(message);
      pendingDeepLink.value = route;
    });
  }

  /// Show an in-app banner for a notification that arrives while the app is
  /// open, and route the same way a notification tap does when it's tapped.
  ///
  /// Android only: iOS re-presents the notification itself via
  /// [FirebaseMessaging.setForegroundNotificationPresentationOptions] above, so
  /// a banner there would double up. Android has no foreground presentation at
  /// all, which is why the platform showed nothing before this.
  ///
  /// The service has no [BuildContext], so it passes the root navigator's —
  /// the same key the action menu and other global overlays already use. The
  /// `InAppPushBannerHost` wraps the router, so it is found from there.
  void _onForegroundMessage(RemoteMessage message) {
    debugPrint('[PushNotification] Foreground message: ${message.messageId}');
    if (defaultTargetPlatform != TargetPlatform.android) return;

    // Data-only messages carry nothing to display.
    final notification = message.notification;
    if (notification == null) return;

    final context = AppRoutes.rootNavigatorKey.currentContext;
    if (context == null) return;

    InAppPushBanner.show(
      context,
      title: notification.title,
      body: notification.body,
      // Reuse pendingDeepLink so a foreground tap and a background tap go
      // through the exact same resolution + navigation path.
      onTap: () => pendingDeepLink.value = _routeFromNotification(message),
    );
  }

  /// Whether the OS will currently deliver notifications to this app.
  ///
  /// Never prompts — use [requestPermission] for that.
  Future<bool> isAuthorized() async {
    final settings = await _messaging.getNotificationSettings();
    return _isGranted(settings.authorizationStatus);
  }

  /// Prompt the OS push-permission dialog and, on grant, register the
  /// device token with the backend.
  ///
  /// Idempotent at the OS level: iOS only shows the dialog once per install;
  /// subsequent calls return the current authorization status without
  /// prompting. Returns the resulting [AuthorizationStatus] so callers can
  /// drive UI follow-up (e.g. show an in-app banner on denial).
  Future<AuthorizationStatus> requestPermission() async {
    final settings = await _messaging.requestPermission();
    debugPrint(
      '[PushNotification] requestPermission result: ${settings.authorizationStatus}',
    );
    // Record that the OS dialog has had its one shot, whichever entry point
    // asked — otherwise the Notifications screen re-runs its "first visit"
    // prompt after the Settings toggle already burned it.
    await _prefs.setHasPromptedForPushPermission(true);
    final granted = _isGranted(settings.authorizationStatus);
    if (granted) {
      await syncAddresses();
    }
    return settings.authorizationStatus;
  }

  /// Push the device's current wallet set to the backend.
  ///
  /// The stored mapping is `token -> addresses on this device`. It has no
  /// account, profile or session in it: a device holding wallets with nobody
  /// signed in still needs push for them, and a wallet the user removed must
  /// stop receiving push whether or not anyone is logged in. A wallet's proof,
  /// once a sync has carried one, is what lets its pushes carry their content
  /// ([_proofCookies]).
  ///
  /// Sends the whole set every time and lets the server replace what it had.
  /// A delta protocol drifts permanently the moment one call is lost, and the
  /// device is the only party that knows the truth.
  ///
  /// View-only wallets are excluded: those are addresses the user is watching,
  /// not holding, and their notifications belong to whoever owns the key.
  ///
  /// [force] posts even when nothing changed since the last confirmed sync.
  /// Only [syncIfStale] sets it, for the post whose point is its timestamp.
  ///
  /// A sync asked for while another is posting runs once that one has finished,
  /// and reads everything then. So calls made meanwhile share one run, and the
  /// last post states what the device held and the switches said at the last
  /// call. Skipped or sent beside the one in flight, a Transfers switch tapped
  /// twice could leave the backend on the value the user just changed.
  Future<void> syncAddresses({bool force = false}) {
    if (force) _queuedSyncForced = true;
    return _queuedSync ??= _inTurn(() {
      _queuedSync = null;
      final forced = _queuedSyncForced;
      _queuedSyncForced = false;
      return _syncAddresses(force: forced);
    });
  }

  /// Run [post] once every post asked for before it has finished, whether or
  /// not those succeeded.
  ///
  /// The backend keeps whatever arrives last, so two posts in flight together
  /// could land in either order. [post] must not wait for another turn.
  Future<T> _inTurn<T>(Future<T> Function() post) {
    final result = _posts.then((_) => post());
    _posts = result.then<void>((_) {}, onError: (Object _) {});
    return result;
  }

  Future<void> _syncAddresses({required bool force}) async {
    final unproven = await _syncCurrentWallets(force: force);
    if (unproven.isEmpty) return;

    // After the sync above, so nothing here can hold up a wallet's removal.
    final proofs = await _proofCookies(unproven);
    if (proofs.isEmpty) return;

    // Everything is read again: the proofs may have taken several round trips,
    // and posting what was read before them could undo a newer sync.
    final stillUnproven = await _syncCurrentWallets(
      proofCookie: proofs.values.join('; '),
    );
    await _discardRefusedProofs({
      for (final address in stillUnproven) address: ?proofs[address],
    });
  }

  /// A proof the backend was sent and still reports unproven was refused. Left
  /// stored it would be resent until it expires, so the next sync signs afresh.
  Future<void> _discardRefusedProofs(Map<String, String> refused) async {
    try {
      for (final MapEntry(key: address, value: cookie) in refused.entries) {
        await sl<AuthService>().discardWalletProof(address, cookie);
      }
    } catch (e) {
      debugPrint('[PushNotification] Discarding a wallet proof failed: $e');
    }
  }

  /// Post the current preference, token and wallets. Returns what the backend
  /// says is still unproven.
  Future<List<String>> _syncCurrentWallets({
    String? proofCookie,
    bool force = false,
  }) async {
    if (!_prefs.pushNotificationsEnabled) return const [];

    final token = _currentToken ?? await _messaging.getToken();
    if (token == null) return const [];
    _currentToken = token;

    final addresses =
        (await _signableWallets()).map((w) => w.address).toSet().toList()
          ..sort();

    return _syncToBackend(
      token,
      addresses,
      proofCookie: proofCookie,
      force: force,
    );
  }

  /// Repeat the sync when the last one is more than a day old.
  ///
  /// Called when the app returns to the foreground, once its session is up (a
  /// cold start runs [initialize], which syncs). Does nothing while push is
  /// switched off or the OS would not deliver, and never prompts.
  ///
  /// A sync that old is forced past the unchanged-set skip: its wallets are
  /// the same, and the post is what tells the backend the app is still in use.
  /// So is the one after a post that got no answer, whatever its age. A post
  /// the backend refused is repeated once a day and no sooner, like an
  /// accepted one. With no sync on record in this process it runs as an
  /// ordinary one, which still skips a set the backend already confirmed (a
  /// device with no wallets has nothing to refresh).
  Future<void> syncIfStale() {
    final pending = _staleSync;
    if (pending != null) return pending;
    late final Future<void> sync;
    sync = _syncIfStale().whenComplete(() {
      if (identical(_staleSync, sync)) _staleSync = null;
    });
    return _staleSync = sync;
  }

  Future<void> _syncIfStale() async {
    try {
      if (!_prefs.pushNotificationsEnabled) return;
      final now = clock();
      final refusedAt = _lastRefusedAt;
      if (refusedAt != null && now.difference(refusedAt) <= _resyncAfter) {
        return;
      }
      final last = _lastSyncedAt;
      final stale = last != null && now.difference(last) > _resyncAfter;
      final retry = _lastPostFailed || refusedAt != null;
      if (last != null && !stale && !retry) return;
      // Before the token is read: asking for one ahead of the grant returns
      // null on iOS and logs warnings.
      if (!await isAuthorized()) return;
      await syncAddresses(force: stale || retry);
    } catch (e) {
      debugPrint('[PushNotification] Resume sync failed: $e');
    }
  }

  Future<Iterable<WalletInfo>> _signableWallets() async =>
      (await _wallets.getAllWallets()).where(
        (w) => w.canSign && w.address.isNotEmpty,
      );

  /// `Cookie` header fragments with proofs for some of [unproven], for one sync,
  /// keyed by the address as the backend writes it.
  ///
  /// An address is public, so the backend only lets a device's pushes say what
  /// they are about once a sync has carried that wallet's proof. Without one a
  /// push only says there is a notification. A proof already on disk is used;
  /// otherwise a wallet whose key this app holds signs for one, unprompted.
  /// Hardware wallets never sign here, since their proof needs an approval on the
  /// device.
  ///
  /// These go on this request alone and the backend keeps what it has seen, so a
  /// device with many wallets delivers a few per sync and finishes over several.
  Future<Map<String, String>> _proofCookies(List<String> unproven) async {
    if (!sl.isRegistered<AuthService>()) return const {};
    final auth = sl<AuthService>();
    final remaining = unproven.toSet();
    final cookies = <String, String>{};
    var signed = 0;
    var failed = 0;
    try {
      for (final wallet in await _signableWallets()) {
        if (cookies.length == _maxProofsPerSync) break;
        final ownerAddress = apiOwnerAddress(wallet.address);
        if (!remaining.remove(ownerAddress)) continue;
        try {
          var cookie = await auth.storedWalletProofCookie(wallet.address);
          if (cookie == null &&
              !wallet.walletType.isHardware &&
              signed < _maxWalletsSignedPerSync &&
              failed < _maxWalletsSignedPerSync) {
            cookie = await auth.signWalletProofCookie(wallet.address);
            if (cookie != null) signed++;
          }
          if (cookie != null) cookies[ownerAddress] = cookie;
        } catch (e) {
          failed++;
          debugPrint('[PushNotification] Wallet proof failed: $e');
        }
      }
    } catch (e) {
      debugPrint('[PushNotification] Wallet proofs failed: $e');
    }
    return cookies;
  }

  /// Stop this device receiving push, without touching the wallets on it.
  ///
  /// Used by the Settings toggle. Syncing an empty set clears every row for
  /// this token server-side, so it needs no session — unlike the older
  /// `/unregister`, which deletes only the row for the address you happen to be
  /// logged in as and therefore cannot clear a multi-wallet device.
  ///
  /// Waits for a sync in flight, so the empty set is what arrives last.
  Future<void> unregister() => _inTurn(() async {
    final token = _currentToken;
    if (token == null) return;
    await _syncToBackend(token, const []);
    _currentToken = null;
  });

  /// Seed the FCM token so a test can drive [syncAddresses] without Firebase.
  ///
  /// `FirebaseMessaging.instance` throws `[core/no-app]` in a hermetic run, and
  /// the token is the only thing [syncAddresses] needs it for.
  @visibleForTesting
  Future<void> debugSyncWithToken(String token) {
    _currentToken = token;
    return syncAddresses();
  }

  /// Coalesce a burst of wallet mutations into one sync.
  ///
  /// Importing a seed phrase runs many mutations back to back; without this
  /// each one would POST.
  void _scheduleSync() {
    _syncDebounce?.cancel();
    _syncDebounce = Timer(const Duration(milliseconds: 1500), () {
      syncAddresses().catchError((Object e) {
        debugPrint('[PushNotification] Wallet-change sync failed: $e');
      });
    });
  }

  /// Resolve a [RemoteMessage] to a notification destination.
  ///
  /// Parses the `link` field from [RemoteMessage.data] — the same link the
  /// in-app notification row carries, absolutised by the sender — and runs it
  /// through [resolveNotificationLink] so a tapped push and a tapped row land
  /// in the same place. The result is either an in-app route path or a
  /// mallow.art URL for a destination mobile has no screen for; the observer
  /// (SessionInitializer) branches on which.
  ///
  /// A received transfer is the exception: its push names the wallet and the
  /// transaction ([ReceivedTransferTarget]), so it opens as that wallet. An
  /// artwork transfer carries its artwork link too, which the target keeps as
  /// what to open, and which a build from before the target follows.
  ///
  /// Falls back to [AppRoutes.home] for a missing or unparseable link.
  String _routeFromNotification(RemoteMessage message) {
    final transfer = ReceivedTransferTarget.fromPushData(
      message.data,
      sentAt: message.sentTime,
    );
    if (transfer != null) return transfer.toDestination();

    final link = message.data['link'] as String?;
    final destination = resolveNotificationLink(link);
    if (destination == null) {
      debugPrint('[PushNotification] Unhandled link: $link');
      return AppRoutes.home;
    }
    return destination;
  }

  /// Handle FCM token refresh.
  Future<void> _onTokenRefresh(String newToken) async {
    debugPrint('[PushNotification] Token refreshed');

    // Clear the superseded token's rows FIRST, and do it whether or not the
    // preference is on. FCM has already invalidated the old token but the
    // backend has not heard that, so leaving those rows makes every
    // notification pay for a send that can only fail. Skipping this while push
    // is switched off would strand them for good: the toggle-off path clears
    // `_currentToken`, which by then is the NEW token.
    final previousToken = _currentToken;
    if (previousToken != null && previousToken != newToken) {
      await _inTurn(() => _syncToBackend(previousToken, const []));
    }

    _currentToken = newToken;
    // The fingerprint is keyed on the token, so a new one always re-syncs.
    await syncAddresses();
  }

  /// Replace this token's address set on the backend, and state the device's
  /// Transfers switch.
  ///
  /// Skips the call when nothing changed since the last confirmed sync (unless
  /// [force]), and records the fingerprint only on success with no address left
  /// unproven, so a failure or a missing proof is retried by the next trigger
  /// rather than being treated as done. The switch is part of the fingerprint:
  /// toggling it changes nothing else, and that post must not be skipped.
  ///
  /// Only ever called in turn ([_inTurn]): the fingerprint it compares against
  /// is the last post's, which has to have been answered by then.
  ///
  /// Returns the addresses the backend holds no proof for. Empty when the call
  /// was skipped or failed, so a failure sends no proofs after it.
  Future<List<String>> _syncToBackend(
    String token,
    List<String> addresses, {
    String? proofCookie,
    bool force = false,
  }) async {
    final transfers = _prefs.pushTransfersEnabled;
    final fingerprint = '$token|${addresses.join(',')}|transfers=$transfers';
    if (!force && fingerprint == _syncedFingerprint) return const [];

    try {
      final response = await _dio.post<Map<String, dynamic>>(
        '${Config.apiBaseUrl}/v1/deviceToken/sync',
        data: {
          'token': token,
          'platform': defaultTargetPlatform == TargetPlatform.iOS
              ? 'ios'
              : 'android',
          'addresses': addresses,
          // Sent on every sync. The backend keeps its stored value for a
          // request without the field, which is how a build from before the
          // switch never changes it.
          'transfers': transfers,
        },
        options: proofCookie == null
            ? null
            : Options(headers: {'Cookie': proofCookie}),
      );
      final result = response.data?['result'] as Map<String, dynamic>?;
      final unproven = (result?['unproven'] as List<dynamic>? ?? const [])
          .whereType<String>()
          .toList();
      _syncedFingerprint = unproven.isEmpty ? fingerprint : null;
      _lastPostFailed = false;
      _lastRefusedAt = null;
      // An empty set leaves no row behind, so there is nothing whose age the
      // next resume would need to refresh. An earlier sync's time is dropped
      // with it, or it would go stale and every resume would post the empty
      // set again.
      _lastSyncedAt = addresses.isEmpty ? null : clock();
      debugPrint(
        '[PushNotification] Synced ${addresses.length} addresses, '
        '${unproven.length} unproven',
      );
      return unproven;
    } on DioException catch (e) {
      debugPrint('[PushNotification] Address sync failed: ${e.message}');
      final status = e.response?.statusCode;
      final refused =
          status != null &&
          status >= 400 &&
          status < 500 &&
          status != 408 &&
          status != 429;
      _lastPostFailed = !refused;
      _lastRefusedAt = refused ? clock() : null;
      // Refused, the backend still holds what it last confirmed. Anything else
      // may have been stored before the answer was lost.
      if (!refused) _syncedFingerprint = null;
      return const [];
    }
  }
}

/// Whether [status] means the OS will deliver notifications.
bool _isGranted(AuthorizationStatus status) =>
    status == AuthorizationStatus.authorized ||
    status == AuthorizationStatus.provisional;

/// Result of [enablePushFromUserAction].
enum PushEnableOutcome {
  /// The OS will deliver notifications; the preference is persisted and the
  /// device token is registered.
  granted,

  /// The OS refused and the user stayed in the app. Nothing was persisted.
  denied,

  /// The OS refused and the user was sent to the device settings app. The
  /// caller should re-check on resume (see `PushNotificationService.isAuthorized`).
  sentToSettings,
}

/// Turn push notifications on in response to an explicit user action (the
/// Settings toggle, the Notifications-screen banner).
///
/// The OS permission comes first: [PushNotificationService.register] alone only
/// fetches a token, so persisting an "enabled" preference without a granted
/// permission leaves a toggle that is on while nothing can ever arrive. On a
/// denial — including a permanent one, where iOS and Android 13+ return denied
/// without showing a dialog at all — the user gets the shared recovery sheet
/// rather than silence. [offerSettingsOnDenial] turns that sheet off for the
/// one caller that does not want it: the onboarding step, where the dialog is
/// shown for the very first time, so a refusal there answers the question the
/// screen just asked rather than reporting a permission stuck off.
///
/// Lives here rather than in a widget file so the Settings screen and the
/// Notifications banner share one path (cf. `core/security/reauth_gate.dart`,
/// which likewise pairs a core-level gate with a shared sheet).
Future<PushEnableOutcome> enablePushFromUserAction(
  BuildContext context, {
  bool offerSettingsOnDenial = true,
}) async {
  final service = sl<PushNotificationService>();
  final prefs = sl<PreferencesService>();

  final status = await service.requestPermission();
  if (_isGranted(status)) {
    // requestPermission() already registered the token when the preference was
    // on; flip it on and register only when it wasn't.
    if (!prefs.pushNotificationsEnabled) {
      await prefs.setPushNotificationsEnabled(true);
      await service.syncAddresses();
    }
    return PushEnableOutcome.granted;
  }

  if (!offerSettingsOnDenial || !context.mounted) {
    return PushEnableOutcome.denied;
  }
  final openedSettings = await showPermissionSettingsSheet(
    context,
    AppPermission.notifications,
  );
  return openedSettings
      ? PushEnableOutcome.sentToSettings
      : PushEnableOutcome.denied;
}
