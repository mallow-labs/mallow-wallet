import 'dart:async';

import 'package:flutter/material.dart';
import 'package:go_router/go_router.dart';

import '../../core/network/auth_service.dart';
import '../../core/services/deep_link_handler_registry.dart';
import '../../core/services/post_session_action_registry.dart';
import '../../core/services/push_notification_service.dart';
import '../../core/session/session_manager.dart';
import '../../di.dart';
import '../../features/activity/services/received_transfer_opener.dart';
import '../../features/home/widgets/home_screen_skeleton.dart';
import '../../features/portfolio/services/device_wallet_import_reporter.dart';
import '../theme/mallow_theme.dart';
import '../utils/chain.dart';
import '../utils/notification_link.dart';
import 'mallow_button.dart';
import 'mallow_svg_icon.dart';

/// Wraps main app content and ensures session is initialized.
///
/// Shows loading screen during login, error screen with retry on failure.
/// Only shows child content after successful session initialization.
///
/// This widget should wrap the main app shell to ensure
/// the user is authenticated before accessing any main content.
///
/// Also handles push notification deep-link routing:
/// - **Terminated state**: after [initialize] completes, a pending route from
///   [PushNotificationService.pendingDeepLink] is consumed via
///   [WidgetsBinding.addPostFrameCallback].
/// - **Background tap**: a [ValueNotifier] listener fires [_onDeepLink]
///   whenever [PushNotificationService.pendingDeepLink] changes while the
///   app is running.
///
/// On a resume it also tells [PushNotificationService.syncIfStale], which
/// repeats the device's push registration when the last one is over a day old.
///
/// It also fires the [PostSessionTrigger]s that [PostSessionActionRegistry]
/// actions run on: the session becoming ready, an app resume, and a signing
/// Solana wallet entering the session. It is mounted once per tab page and can
/// re-mount, so an action must be safe to run more than once.
class SessionInitializer extends StatefulWidget {
  const SessionInitializer({required this.child, super.key});

  final Widget child;

  @override
  State<SessionInitializer> createState() => _SessionInitializerState();
}

class _SessionInitializerState extends State<SessionInitializer>
    with WidgetsBindingObserver
    implements PostSessionRunner {
  late Future<void> _initFuture;
  late final PushNotificationService _pushService;
  late final PostSessionActionRegistry _postSession;
  late final SessionManager _sessionManager;
  bool _sessionReady = false;

  /// Addresses of the signing Solana wallets the session held when it last
  /// settled, so a wallet joining it can be told from a repeat notification.
  Set<String> _signingSolana = const {};

  @override
  BuildContext get runnerContext => context;

  @override
  bool get runnerReady => mounted && _sessionReady;

  @override
  void initState() {
    super.initState();
    _pushService = sl<PushNotificationService>();
    _postSession = sl<PostSessionActionRegistry>();
    _sessionManager = sl<SessionManager>();
    _postSession.attach(this);
    _postSession.runRequests.addListener(_onRunRequested);
    WidgetsBinding.instance.addObserver(this);
    _sessionManager.addListener(_onSessionChanged);

    // Listen for background notification taps (app was backgrounded, user taps
    // a notification, onMessageOpenedApp fires and sets pendingDeepLink).
    _pushService.pendingDeepLink.addListener(_onDeepLink);

    _initFuture = _initializeSession();
  }

  @override
  void dispose() {
    _pushService.pendingDeepLink.removeListener(_onDeepLink);
    _postSession.runRequests.removeListener(_onRunRequested);
    _postSession.detach(this);
    WidgetsBinding.instance.removeObserver(this);
    _sessionManager.removeListener(_onSessionChanged);
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state != AppLifecycleState.resumed || !_sessionReady) return;
    // An app kept in memory never cold-starts, so this is the only place its
    // push registration is refreshed. The service decides whether one is due,
    // and shares the call between the initializers mounted at once.
    unawaited(_pushService.syncIfStale());
    _postSession.dispatch(context, PostSessionTrigger.resumed);
  }

  void _onRunRequested() {
    if (!_sessionReady || !mounted) return;
    _postSession.dispatch(context, PostSessionTrigger.requested);
  }

  /// The signing Solana wallets in the session's scope, by address.
  Set<String> _currentSigningSolana() => {
    for (final wallet in _sessionManager.sessionWallets)
      if (wallet.chainEnum == Chain.solana &&
          wallet.canSign &&
          wallet.address.isNotEmpty)
        wallet.address,
  };

  void _onSessionChanged() {
    if (!_sessionReady || !mounted) return;
    final now = _currentSigningSolana();
    final joined = now.difference(_signingSolana).isNotEmpty;
    _signingSolana = now;
    if (joined) {
      _postSession.dispatch(
        context,
        PostSessionTrigger.signingSolanaWalletAdded,
      );
    }
  }

  Future<void> _initializeSession() async {
    // Rebuild the persisted Account/Profile session first so the login below
    // is scoped to the held wallets (multi-address) rather than a single one.
    try {
      await sl<SessionManager>().restore();
    } catch (e) {
      debugPrint('[SessionInitializer] Session restore failed: $e');
    }

    final authService = sl<AuthService>();
    await authService.initializeSession();

    // A restored Profile session persists only the profile id; rebuild the full
    // ProfileGroup now that we're authenticated so session-scoped surfaces (the
    // receive sheet, drawer header) span all linked wallets, not just the active
    // signing wallet. Best-effort — failure leaves the account-scoped session.
    try {
      await sl<SessionManager>().restoreActiveProfile();
    } catch (e) {
      debugPrint('[SessionInitializer] Profile restore failed: $e');
    }

    // Warm the profile bulk-lookup cache for every local wallet (no-op if the
    // profile restore above already did). Lets owned/created gates resolve
    // profile-linked wallets in Account sessions too, without waiting for the
    // drawer to open. Best-effort — offline just leaves the cache cold, so do
    // not block mounting the main shell on it.
    unawaited(
      sl<SessionManager>().warmProfileLookup().catchError((Object e) {
        debugPrint('[SessionInitializer] Profile lookup warm failed: $e');
      }),
    );

    // Ask the backend to import the art of every wallet on the device, not
    // only the one the session started for. After the profile restore, so the
    // session's wallets are complete when they are stamped as used. It keeps
    // listening for session and wallet changes; repeat calls are no-ops.
    try {
      sl<DeviceWalletImportReporter>().start();
    } catch (e) {
      debugPrint('[SessionInitializer] Device wallet import failed: $e');
    }

    // Register for push notifications after successful auth
    try {
      await _pushService.initialize();
    } catch (e) {
      debugPrint('[SessionInitializer] Push notification init failed: $e');
    }

    _sessionReady = true;
    _signingSolana = _currentSigningSolana();
    if (mounted) {
      _postSession.sessionReady(this);
      _postSession.dispatch(context, PostSessionTrigger.ready);
    }
  }

  /// Called when [PushNotificationService.pendingDeepLink] changes value.
  ///
  /// Handles background-tap routing: fires while the app is running and a
  /// notification tap triggers [onMessageOpenedApp] in [PushNotificationService].
  void _onDeepLink() {
    if (!_sessionReady) return; // Don't navigate during init
    final route = _pushService.pendingDeepLink.value;
    if (route != null && mounted) {
      _pushService.pendingDeepLink.value = null;
      _navigateToDeepLink(route);
    }
  }

  /// A pending deep link is an in-app route path, a mallow.art URL for a
  /// notification whose destination has no mobile screen (Gumball, Jellybean,
  /// store, Talk post, staking), a link in the app's own scheme for a feature
  /// to claim, or a received transfer. Handing a URL to
  /// `context.go` would land on "Page not found", and a transfer is not a
  /// route: it moves the session to the wallet that received it and opens the
  /// activity sheet on the transaction.
  void _navigateToDeepLink(String destination) {
    final transfer = ReceivedTransferTarget.fromDestination(destination);
    if (transfer != null) {
      unawaited(openReceivedTransfer(context, transfer, overHome: true));
      return;
    }
    if (isNotificationAppLink(destination)) {
      // With no feature to claim it there is nothing to open: the tap has
      // already brought the app to the front.
      sl<DeepLinkHandlerRegistry>().handle(
        Uri.parse(destination),
        replay: false,
      );
      return;
    }
    if (isNotificationWebLink(destination)) {
      // A feature that claims this link (the same claim an inbound universal
      // link gets) opens its own screen; anything unclaimed opens the web.
      final uri = Uri.tryParse(destination);
      if (uri != null &&
          sl<DeepLinkHandlerRegistry>().handle(uri, replay: false)) {
        return;
      }
      openNotificationWebLink(destination);
      return;
    }
    context.go(destination);
  }

  void _retry() {
    setState(() {
      _initFuture = _initializeSession();
    });
  }

  @override
  Widget build(BuildContext context) {
    return FutureBuilder<void>(
      future: _initFuture,
      builder: (context, snapshot) {
        if (snapshot.connectionState != ConnectionState.done) {
          return const _SessionLoadingView();
        }

        if (snapshot.hasError) {
          return _SessionErrorView(onRetry: _retry);
        }

        // Terminated-state deep-link: getInitialMessage() may have set a
        // pending route during initialize(). Navigate after the first frame
        // so the router is fully mounted.
        final pendingRoute = _pushService.pendingDeepLink.value;
        if (pendingRoute != null) {
          WidgetsBinding.instance.addPostFrameCallback((_) {
            if (mounted && _pushService.pendingDeepLink.value != null) {
              final route = _pushService.pendingDeepLink.value!;
              _pushService.pendingDeepLink.value = null;
              _navigateToDeepLink(route);
            }
          });
        }

        return widget.child;
      },
    );
  }
}

/// Loading view shown while initializing session.
///
/// Renders the home screen's shimmer skeleton directly so the user lands on
/// a structured layout rather than a centered spinner — keeping the loading
/// frame visually consistent with the content that's about to appear.
class _SessionLoadingView extends StatelessWidget {
  const _SessionLoadingView();

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: context.mallowColors.bgSurface,
      body: const SafeArea(child: HomeScreenSkeleton()),
    );
  }
}

/// Error view shown when session initialization fails.
class _SessionErrorView extends StatelessWidget {
  const _SessionErrorView({required this.onRetry});

  final VoidCallback onRetry;

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: context.mallowColors.bgPrimary,
      body: Center(
        child: Padding(
          padding: const EdgeInsets.all(MallowTheme.spacingLg),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              MallowSvgIcon(
                'assets/icons/no_wifi.svg',
                width: 64,
                height: 64,
                color: context.mallowColors.textTertiary,
              ),
              const SizedBox(height: MallowTheme.spacingMd),
              Text('Connection Error', style: MallowTheme.editorialSubhead),
              const SizedBox(height: MallowTheme.spacingSm),
              Text(
                'Unable to connect to mallow. Please check your internet connection and try again.',
                style: MallowTheme.uiMeta.copyWith(
                  color: context.mallowColors.textSecondary,
                ),
                textAlign: TextAlign.center,
              ),
              const SizedBox(height: MallowTheme.spacingLg),
              MallowButton(label: 'Retry', onPressed: onRetry),
            ],
          ),
        ),
      ),
    );
  }
}
