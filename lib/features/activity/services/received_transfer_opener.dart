import 'dart:async';

import 'package:collection/collection.dart';
import 'package:flutter/widgets.dart';
import 'package:go_router/go_router.dart';

import '../../../core/network/auth_service.dart';
import '../../../core/observability/app_logger.dart';
import '../../../core/router/app_router.dart';
import '../../../core/services/wallet_repository.dart';
import '../../../core/session/session_manager.dart';
import '../../../di.dart';
import '../../../shared/utils/chain.dart' show apiOwnerAddress;
import '../../../shared/utils/notification_link.dart';
import '../screens/activity_screen.dart';

const _tag = 'ReceivedTransfer';

/// Open the app on the transfer a notification announced, as the wallet that
/// received it: the session moves to that wallet, then the artwork opens when
/// the transfer was one artwork, and otherwise the activity sheet opens on the
/// transaction's detail.
///
/// [overHome] is what a tapped push wants, since it can arrive anywhere in the
/// app: the artwork replaces what is on screen, as every other artwork push
/// does, and the sheet goes over the wallet's home screen. A row in the
/// notifications list leaves it false and keeps the list beneath. Home is
/// beneath either way once the session had to move, because the screen that
/// was there would still show the session that was left.
///
/// Nothing here can fail the tap. A wallet that is no longer on the device, or
/// a session that will not move, still gets the artwork, or the activity sheet
/// for the session in use, and a transaction the feed does not hold leaves
/// that sheet on its list.
Future<void> openReceivedTransfer(
  BuildContext context,
  ReceivedTransferTarget target, {
  bool overHome = false,
}) async {
  // Before the first await: the session move below can rebuild the caller.
  final router = GoRouter.of(context);

  var moved = false;
  try {
    moved = await _moveSessionTo(target.recipient);
  } catch (e) {
    AppLogger.warn(_tag, 'session did not move: ${e.runtimeType}');
  }

  final artwork = target.artworkRoute;
  if (artwork != null && overHome) {
    router.go(artwork);
    return;
  }

  if (overHome || moved) {
    router.go(AppRoutes.home);
    // What opens next goes on top of the page that is current, so it has to
    // wait for the pages this replaces to be gone, or it would be removed
    // with them.
    await WidgetsBinding.instance.endOfFrame;
  }

  if (artwork != null) {
    unawaited(router.push(artwork));
    return;
  }

  // The root navigator's context: the caller's may be gone by now, and the
  // sheet belongs above every tab.
  final host =
      AppRoutes.rootNavigatorKey.currentContext ??
      (context.mounted ? context : null);
  if (host == null || !host.mounted) return;
  await showActivitySheet(
    host,
    focus: switch (target.txId) {
      final txId? => ActivityFocus(signature: txId, since: target.receivedAt),
      null => null,
    },
  );
}

/// Make the session one that holds [recipient], and report whether it changed.
///
/// A session that already spans the address stays as it is: its activity feed
/// covers every wallet in it. Otherwise the wallet's Account becomes the
/// session, with the login settled before this returns, so nothing built next
/// reads the identity that was left.
Future<bool> _moveSessionTo(String recipient) async {
  final session = sl<SessionManager>();
  final key = apiOwnerAddress(recipient);
  if (session.apiOwnerAddresses.contains(key)) return false;
  // A Profile session whose profile could not be rebuilt (a cold start with
  // no connection) spans nothing yet. The wallet may well be in it, and
  // leaving the Profile for an Account is not undone when the lookup recovers.
  if (session.isProfileMode && session.activeProfile == null) return false;

  final wallets = sl<WalletRepository>();
  final wallet = (await wallets.getAllWallets()).firstWhereOrNull(
    (w) => apiOwnerAddress(w.address) == key,
  );
  if (wallet == null) return false;

  await session.switchToWallet(wallet.id);

  // The switch starts its login without waiting for it. This call joins that
  // login when it is for the same address, which it is.
  final active = await wallets.getActiveWallet();
  if (active != null) {
    try {
      await sl<AuthService>().switchWallet(active.address);
    } catch (e) {
      // The wallet is selected and the feed needs no login.
      AppLogger.warn(_tag, 'login after the move failed: ${e.runtimeType}');
    }
  }
  return true;
}
