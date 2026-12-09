import 'dart:async';

import 'package:flutter/widgets.dart';
import 'package:url_launcher/url_launcher.dart';

import '../../core/config/environment.dart';
import '../../core/config/remote_config_service.dart';
import '../../core/models/account.dart' show WalletInfo;
import '../../core/observability/app_logger.dart';
import '../../core/router/app_router.dart';
import '../../core/security/app_lock_bloc.dart';
import '../../core/services/wallet_repository.dart';
import '../../core/session/session_manager.dart';
import '../../di.dart';
import '../../shared/utils/chain.dart';
import '../../shared/widgets/app_snack_bar.dart';
import '../browser/services/browser_signing_service.dart';
import '../browser/widgets/browser_wallet_picker.dart';
import 'models/signing_link.dart';
import 'services/signing_link_service.dart';
import 'services/signing_link_session_store.dart';
import 'widgets/signing_link_connect.dart';

/// Plugs signing links into the app: the service, and its lock and wallet
/// listeners.
///
/// Called once from the app bootstrap, after `configureDependencies()` and
/// before the app starts, so a link that launched the app finds the service.
/// Never throws: a throw here would replace the app with the startup error
/// screen.
///
/// [open] opens an answer link, and returns false when nothing took it. The
/// default hands it to the operating system; an on-device test passes its
/// own, since no app on a test device claims the redirect.
void registerSigningLinksModule({Future<bool> Function(Uri answer)? open}) {
  if (SigningLinkService.instance != null) return;
  try {
    final appLock = sl<AppLockBloc>();
    final sessionManager = sl<SessionManager>();
    final remote = sl<RemoteConfigService>();
    bool unlocked() =>
        appLock.state is AppLockStateUnlocked ||
        appLock.state is AppLockStateNoPinSet;
    final service = SigningLinkService(
      presenter: _RootPresenter(sessionManager),
      store: SigningLinkSessionStore(),
      deviceWallets: () => sl<WalletRepository>().getAllWallets(),
      sessionWallets: () => sessionManager.sessionWallets,
      attended: () =>
          unlocked() &&
          WidgetsBinding.instance.lifecycleState == AppLifecycleState.resumed &&
          AppRoutes.rootNavigatorKey.currentContext != null,
      // A request already in review survives the brief background of an
      // external signer, but not the lock: that takes it off the screen
      // until the unlock, when it is shown again.
      canContinue: unlocked,
      // The same remote switch as the browser and WalletConnect: all three
      // are other parties asking this wallet to sign.
      enabled: () => remote.config.value.browserEnabled,
      sign: (context, request) => BrowserSigningService(
        openExternal: (url) =>
            launchUrl(url, mode: LaunchMode.externalApplication),
      ).execute(context, request),
      open:
          open ??
          (answer) => launchUrl(answer, mode: LaunchMode.externalApplication),
      allowDevnet: !Config.isProduction,
    );
    SigningLinkService.instance = service;
    appLock.stream.listen((state) {
      // Not a rejection: what was in review is shown again after the unlock.
      if (state is AppLockStateLocked) service.cancelActive();
      service.attendedChanged();
    });
    sessionManager.addListener(() => unawaited(service.walletsChanged()));
    unawaited(service.start());
  } catch (e, st) {
    AppLogger.error('SigningLinksModule', 'Registration failed', e, st);
  }
}

/// Whether [uri] is a signing link, valid or not, which must go to
/// [handleSigningLink] or nowhere.
bool isSigningLink(Uri uri) => SigningLink.matches(uri);

/// Takes a signing link from the deep-link service. Returns whether [uri]
/// was one at all, so the caller drops it either way: it is never logged,
/// routed or offered to another handler.
bool handleSigningLink(Uri uri) {
  if (!isSigningLink(uri)) return false;
  SigningLinkService.instance?.handle(uri);
  return true;
}

class _RootPresenter implements SigningLinkPresenter {
  _RootPresenter(this._session);
  final SessionManager _session;

  @override
  BuildContext? get context => AppRoutes.rootNavigatorKey.currentContext;

  /// The browser's connect sheet; its Switch opens the browser's own picker,
  /// in its connect mode: every Solana wallet on the device, grouped by
  /// Account or Profile.
  @override
  Future<WalletInfo?> approveConnection(SigningLinkConnection connection) {
    final context = this.context;
    // Thrown, not null: null is the user's "Not now", and this is no answer.
    if (context == null || !context.mounted) throw StateError('no screen');
    return approveSigningLinkConnection(
      context,
      connection,
      pickWallet: (context, current) async {
        final picked = await showBrowserWalletPicker(
          context: context,
          selected: current,
          profileMode: _session.isProfileMode,
          activeAccountId: _session.activeAccount?.id,
          activeProfileId: _session.activeProfile?.userId,
          host: connection.origin.host,
          connectMode: true,
          onlyChain: Chain.solana,
        );
        return picked is BrowserWalletPicked ? picked.wallet : null;
      },
    );
  }

  @override
  void showMessage(String message, {bool error = false}) {
    final context = this.context;
    if (context == null || !context.mounted) return;
    AppSnackBar.show(
      context,
      message,
      type: error ? AppSnackBarType.error : AppSnackBarType.info,
    );
  }
}
