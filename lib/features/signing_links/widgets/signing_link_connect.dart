import 'dart:async';

import 'package:flutter/widgets.dart';

import '../../../core/models/account.dart' show WalletInfo;
import '../../browser/models/dapp_request.dart';
import '../../browser/widgets/dapp_connect_sheet.dart';
import '../services/signing_link_service.dart';

/// Asks the user to connect another app, on the browser's own connect sheet
/// (`dappConnectRoute` with `fromApp`), starting with the first candidate:
/// the wallet in use. Returns the wallet to connect, or null for "Not now",
/// a dismissal, or a request cancelled by the app lock.
///
/// The sheet's Switch closes it, asks [pickWallet] for another wallet, and
/// shows the sheet again for whichever wallet that leaves: the sheet names
/// the wallet it connects, so a different one gets a sheet of its own.
/// Unlike the browser's Switch, the pick binds only this connection; the
/// app's active wallet stays put. Each pick is reported to
/// `connection.switched`, so a sheet the lock takes down comes back on it.
Future<WalletInfo?> approveSigningLinkConnection(
  BuildContext context,
  SigningLinkConnection connection, {
  required Future<WalletInfo?> Function(
    BuildContext context,
    WalletInfo current,
  )
  pickWallet,
}) async {
  final navigator = Navigator.of(context, rootNavigator: true);
  var wallet = connection.candidates.first;
  var cancelled = false;
  unawaited(connection.cancelled.then((_) => cancelled = true));
  while (true) {
    if (cancelled || !navigator.mounted || !context.mounted) return null;
    var switching = false;
    late final Route<bool> route;
    route = dappConnectRoute(
      context: context,
      fromApp: true,
      request: DappConnectionRequest(
        context: DappFrameContext(
          tabId: 'signing-link:connect',
          generation: 0,
          origin: connection.origin,
          isMainFrame: true,
          isActive: true,
          reportedByApp: true,
        ),
        wallet: DappWallet(
          id: wallet.id,
          address: wallet.address,
          canSign: wallet.canSign,
          canSignMessages:
              wallet.canSign &&
              solanaSignsDappMessagesVerbatim(wallet.walletType),
          chains: [connection.chain],
          type: wallet.walletType,
        ),
        cancelled: connection.cancelled,
        ensureActive: () {},
      ),
      onSwitch: () {
        if (!route.isCurrent) return;
        switching = true;
        navigator.pop();
      },
    );
    // Remove this exact route: the lock must never pop a newer one.
    unawaited(
      connection.cancelled.then((_) {
        if (route.isActive && navigator.mounted) navigator.removeRoute(route);
      }),
    );
    final approved = await navigator.push(route) ?? false;
    if (cancelled) return null;
    if (!switching) return approved ? wallet : null;
    if (!context.mounted) return null;
    final picked = await pickWallet(context, wallet);
    if (picked != null) {
      wallet = picked;
      // Before the check at the top of the loop: a pick made in a picker the
      // lock left open is still the user's, and the next sheet starts on it.
      connection.switched?.call(picked);
    }
  }
}
