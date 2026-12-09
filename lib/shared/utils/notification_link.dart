import 'package:url_launcher/url_launcher.dart';

import '../../core/router/app_router.dart';
import 'profile_handle_link.dart';

/// Canonical web host every notification link belongs to.
const String _mallowHost = 'https://mallow.art';

const String _appScheme = 'mallowwallet';

/// Resolve a notification's link into something this app can actually open.
///
/// Both link vocabularies feed through here so an in-app row and a tapped push
/// land in the same place:
/// - in-app rows carry the relative path `getNotificationContents` builds
///   (`/artwork/{mint}`, `/gumball/{pk}`, …);
/// - push payloads carry the same link already absolutised by the notification
///   sender (`https://mallow.art/artwork/{mint}`), and comment/like rows carry
///   an absolute `contentInfo.url` for the same reason.
///
/// Returns either an in-app route path (leading `/`) or an absolute
/// `https://mallow.art/...` URL for a destination mobile has no screen for —
/// Gumball, Jellybean, store products, Talk posts and staking. Never returns a
/// path go_router can't match, which is what produced "Page not found".
///
/// A link in the app's own scheme (`mallowwallet://…`) comes back unchanged:
/// it names something a feature opens, not a page ([isNotificationAppLink]).
///
/// Returns null only when there is nothing to open at all.
String? resolveNotificationLink(String? link) {
  if (link == null || link.isEmpty) return null;

  final uri = Uri.tryParse(link);
  if (uri == null) return null;
  if (uri.scheme == _appScheme) {
    return uri.host.isEmpty ? null : uri.toString();
  }

  final segments = uri.pathSegments;
  if (segments.isEmpty) return null;

  final handle = usernameFromHandleLink(uri);
  if (handle != null) return AppRoutes.profileByUsernamePath(handle);

  switch (segments.first) {
    case 'artwork' when segments.length >= 2:
      return AppRoutes.artworkDetailPath(segments[1]);
    case 'a' when segments.length >= 2:
      return AppRoutes.profilePath(segments[1]);
    case 'u' when segments.length >= 2:
      return AppRoutes.profileByUsernamePath(segments[1]);
    case 'collection' when segments.length >= 2:
      return AppRoutes.collectionPath(segments[1]);
    default:
      // A destination with no mobile screen. Open mallow.art rather than
      // pushing a route that doesn't exist. Query is preserved because
      // comment links carry `?commentId=` that anchors the web page.
      final path = uri.path.startsWith('/') ? uri.path : '/${uri.path}';
      final query = uri.query.isEmpty ? '' : '?${uri.query}';
      return '$_mallowHost$path$query';
  }
}

/// What a received-transfer notification opens, as the wallet that received
/// it: the artwork, when the transfer was one artwork, and otherwise the
/// transaction in that wallet's activity.
///
/// A row's `data` and a push's `data` name the wallet and the transaction; the
/// artwork comes from the link the notification already carries.
class ReceivedTransferTarget {
  const ReceivedTransferTarget({
    required this.recipient,
    this.txId,
    this.artworkRoute,
    this.receivedAt,
  }) : assert(txId != null || artworkRoute != null);

  /// The address that received, as the backend stores it (EVM lowercased).
  final String recipient;

  /// The transaction: a Solana signature, an EVM hash or a Tezos operation
  /// hash, which is what an activity row carries as its `signature`. Null on a
  /// notification from before the backend stored it.
  final String? txId;

  /// The route of the artwork that arrived, when the transfer was one artwork
  /// with a page of its own. It is what opens, in place of the activity.
  final String? artworkRoute;

  /// When the notification was raised, if known. The transfer is no newer, so
  /// it bounds how far back the activity feed is searched for it.
  final DateTime? receivedAt;

  /// The `type` entry of a received-transfer push: the notification type's wire
  /// value, as a string because FCM data holds nothing else.
  static const _pushType = '53';

  static const _recipientParam = 'recipient';
  static const _txParam = 'tx';
  static const _artworkParam = 'artwork';
  static const _atParam = 'at';

  /// The target a notification names, or null when it names none: no wallet
  /// (a push to a device that has not proven it carries no content at all),
  /// or a wallet with nothing to open, which is a token row from before the
  /// backend stored the transaction.
  ///
  /// [link] is the notification's own link, relative or absolute. Only an
  /// artwork link counts: it is the one page a transfer can have.
  static ReceivedTransferTarget? fromData(
    Map<String, dynamic> data, {
    String? link,
    DateTime? receivedAt,
  }) {
    final recipient = data['recipient'];
    if (recipient is! String || recipient.isEmpty) return null;
    final txId = data['txId'];
    final tx = txId is String && txId.isNotEmpty ? txId : null;
    final artworkRoute = _artworkRoute(link);
    if (tx == null && artworkRoute == null) return null;
    return ReceivedTransferTarget(
      recipient: recipient,
      txId: tx,
      artworkRoute: artworkRoute,
      receivedAt: receivedAt,
    );
  }

  /// [fromData] for a push, whose `data` says which type it is and holds the
  /// link. Null for every other type, whatever else its data holds.
  static ReceivedTransferTarget? fromPushData(
    Map<String, dynamic> data, {
    DateTime? sentAt,
  }) {
    if (data['type'] != _pushType) return null;
    final link = data['link'];
    return fromData(
      data,
      link: link is String ? link : null,
      receivedAt: sentAt,
    );
  }

  static String? _artworkRoute(String? link) {
    if (link == null || link.isEmpty) return null;
    final segments = Uri.tryParse(link)?.pathSegments ?? const <String>[];
    if (segments.length < 2 || segments.first != 'artwork') return null;
    return AppRoutes.artworkDetailPath(segments[1]);
  }

  /// The target as a destination string, for the channel a tapped push travels
  /// on beside route paths and web links. Read back by [fromDestination].
  String toDestination() => Uri(
    path: AppRoutes.activity,
    queryParameters: {
      _recipientParam: recipient,
      _txParam: ?txId,
      _artworkParam: ?artworkRoute,
      if (receivedAt case final at?)
        _atParam: at.millisecondsSinceEpoch.toString(),
    },
  ).toString();

  /// The target [destination] encodes, or null when it is a plain route path
  /// or a web link.
  static ReceivedTransferTarget? fromDestination(String destination) {
    final uri = Uri.tryParse(destination);
    if (uri == null || uri.hasScheme || uri.path != AppRoutes.activity) {
      return null;
    }
    String? param(String name) {
      final value = uri.queryParameters[name];
      return value == null || value.isEmpty ? null : value;
    }

    final recipient = param(_recipientParam);
    final txId = param(_txParam);
    final artworkRoute = param(_artworkParam);
    if (recipient == null) return null;
    if (txId == null && artworkRoute == null) return null;
    final at = int.tryParse(param(_atParam) ?? '');
    return ReceivedTransferTarget(
      recipient: recipient,
      txId: txId,
      artworkRoute: artworkRoute,
      receivedAt: at == null ? null : DateTime.fromMillisecondsSinceEpoch(at),
    );
  }
}

/// Whether [resolved] (the output of [resolveNotificationLink]) is a web URL
/// rather than an in-app route path.
bool isNotificationWebLink(String resolved) => resolved.startsWith('http');

/// Whether [resolved] is a link in the app's own scheme. Only a feature that
/// claims it can open it; it is never a route.
bool isNotificationAppLink(String resolved) =>
    resolved.startsWith('$_appScheme://');

/// Open a resolved web notification link.
///
/// `inAppBrowserView` matches `openArtworkOnWeb`: mallow.art is a verified app
/// link on both platforms, so the external browser would bounce straight back
/// into the app and land on nothing.
Future<void> openNotificationWebLink(String url) async {
  final uri = Uri.parse(url);
  if (await canLaunchUrl(uri)) {
    await launchUrl(uri, mode: LaunchMode.inAppBrowserView);
  }
}
