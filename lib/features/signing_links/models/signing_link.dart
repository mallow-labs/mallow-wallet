import 'dart:typed_data';

import '../services/signing_link_crypto.dart';

/// What a signing link asks for. The names are the ones on the wire.
enum SigningLinkMethod {
  connect,
  disconnect,
  signTransaction,
  signAllTransactions,
  signAndSendTransaction,
  signMessage,
}

/// A request from another app on this device, or from a page in another
/// browser, sent as a link: `mallowwallet://v1/<method>?…`, or the same
/// path under `/ul/` on the wallet's website.
///
/// The wire format is the one Solana wallets already share for this, so an
/// app that speaks it to another wallet needs a different base link and
/// nothing else:
///
/// - `connect` carries `app_url`, `dapp_encryption_public_key`,
///   `redirect_link` and an optional `cluster`, all in the clear.
/// - Every other method carries `dapp_encryption_public_key`, `nonce`,
///   `redirect_link` and `payload`: JSON encrypted to the key the wallet
///   answered the connect with (X25519 + XSalsa20-Poly1305), in base58.
///
/// Nothing here proves who sent the link: any app can send one. Parsing only
/// checks its shape. Treat the link as private all the same, since the
/// parameters name an app the user uses: [toString] is redacted.
class SigningLink {
  const SigningLink._({
    required this.method,
    required this.dappKey,
    required this.redirect,
    this.appUrl,
    this.cluster,
    this.nonce,
    this.payload,
  });

  final SigningLinkMethod method;

  /// The sender's X25519 public key, 32 bytes.
  final Uint8List dappKey;

  /// Where the answer goes; see [parseSigningLinkRedirect].
  final Uri redirect;

  /// `connect` only: the address the sender reports as its own.
  final String? appUrl;

  /// `connect` only: the cluster asked for, or null for the default.
  final String? cluster;

  /// The encrypted payload's nonce, 24 bytes. Null for `connect`.
  final Uint8List? nonce;

  /// The encrypted payload. Null for `connect`.
  final Uint8List? payload;

  /// The site whose `/ul/` links the OS verifies for this app.
  static const _siteHost = 'mallow.art';
  static const _version = 'v1';

  /// The longest encrypted payload, in base58 characters: about 47 kB, room
  /// for a few dozen full-size transactions. Decoding base58 costs time that
  /// grows with the square of its length, and the sender is anyone.
  static const maxPayloadLength = 64000;
  static const _maxAppUrlLength = 2048;

  /// Whether [uri] is in the signing-link namespace at all, valid or not.
  /// Such a link goes to the signing-link handler or nowhere: it must not be
  /// logged, routed or offered to another handler.
  static bool matches(Uri uri) => _methodName(uri) != null;

  static String? _methodName(Uri uri) {
    final segments = uri.pathSegments;
    if (uri.scheme == 'mallowwallet') {
      return uri.host == _version && segments.length == 1
          ? segments.single
          : null;
    }
    if (uri.scheme == 'https' && uri.host.toLowerCase() == _siteHost) {
      return segments.length == 3 &&
              segments[0] == 'ul' &&
              segments[1] == _version
          ? segments[2]
          : null;
    }
    return null;
  }

  /// Parses [uri], or returns null when it is not a well-formed signing
  /// link: an unknown method, a missing or repeated parameter, a key or
  /// nonce of the wrong size, or a redirect the wallet will not open.
  static SigningLink? tryParse(Uri uri) {
    final name = _methodName(uri);
    final method = SigningLinkMethod.values
        .where((m) => m.name == name)
        .firstOrNull;
    if (method == null || uri.hasFragment) return null;
    final Map<String, List<String>> all;
    try {
      all = uri.queryParametersAll;
    } on FormatException {
      return null;
    } on ArgumentError {
      return null;
    }
    String? one(String key) {
      final values = all[key];
      return values == null || values.length != 1 ? null : values.single;
    }

    final key = _decode(one('dapp_encryption_public_key'), 32, 64);
    final redirect = parseSigningLinkRedirect(one('redirect_link'));
    if (key == null || redirect == null) return null;
    if (method == SigningLinkMethod.connect) {
      final appUrl = one('app_url');
      final clusters = all['cluster'];
      if (appUrl == null ||
          appUrl.length > _maxAppUrlLength ||
          (clusters != null && clusters.length != 1)) {
        return null;
      }
      return SigningLink._(
        method: method,
        dappKey: key,
        redirect: redirect,
        appUrl: appUrl,
        cluster: clusters?.single,
      );
    }
    final nonce = _decode(one('nonce'), 24, 48);
    final payload = _decode(one('payload'), null, maxPayloadLength);
    // The cipher text carries a 16-byte authenticator before any content.
    if (nonce == null || payload == null || payload.length < 16) return null;
    return SigningLink._(
      method: method,
      dappKey: key,
      redirect: redirect,
      nonce: nonce,
      payload: payload,
    );
  }

  static Uint8List? _decode(String? text, int? length, int maxCharacters) {
    if (text == null || text.isEmpty || text.length > maxCharacters) {
      return null;
    }
    try {
      final bytes = base58Decode(text);
      return length == null || bytes.length == length ? bytes : null;
    } on FormatException {
      return null;
    }
  }

  @override
  String toString() => 'SigningLink(${method.name}, <redacted>)';
}

/// Schemes an answer is never sent to. A redirect names another app's own
/// scheme, which cannot be listed in advance, so the list is of the ones
/// that are not an app waiting for an answer: schemes that run script, read
/// files, dial or write messages, open a store or a settings page, and this
/// wallet's own.
const _refusedRedirectSchemes = {
  'http',
  'ftp',
  'ws',
  'wss',
  'javascript',
  'vbscript',
  'data',
  'blob',
  'file',
  'content',
  'about',
  'view-source',
  'intent',
  'android-app',
  'chrome',
  'tel',
  'telprompt',
  'sms',
  'smsto',
  'mms',
  'mmsto',
  'mailto',
  'facetime',
  'facetime-audio',
  'geo',
  'maps',
  'market',
  'itms',
  'itms-apps',
  'itms-appss',
  'itms-services',
  'app-settings',
  'prefs',
  'mallowwallet',
  'wc',
};

final _schemePattern = RegExp(r'^[a-z][a-z0-9+.-]*$');

/// The link an answer is sent back on, or null when [text] is not one the
/// wallet will open: an HTTPS address with a host and no credentials, or
/// another app's own scheme. See [_refusedRedirectSchemes].
Uri? parseSigningLinkRedirect(String? text) {
  if (text == null || text.isEmpty || text.length > 2048) return null;
  if (text.contains(RegExp(r'[\s\x00-\x1f\x7f]'))) return null;
  final uri = Uri.tryParse(text);
  if (uri == null || !_schemePattern.hasMatch(uri.scheme)) return null;
  if (uri.userInfo.isNotEmpty) return null;
  if (uri.scheme == 'https') return uri.host.isEmpty ? null : uri;
  return _refusedRedirectSchemes.contains(uri.scheme) ? null : uri;
}

/// What a session's answers are tied to: the origin of an HTTPS redirect, or
/// the scheme of an app's own. A later request may name another path under
/// it, never another app.
String signingLinkRedirectBase(Uri redirect) =>
    redirect.scheme == 'https' ? redirect.origin : '${redirect.scheme}:';

/// [redirect] with [parameters] added to its query. Values are
/// percent-encoded, with a space as `%20`: not every app's URL parser reads
/// `+` as one.
Uri signingLinkAnswer(Uri redirect, Map<String, String> parameters) {
  final added = [
    for (final entry in parameters.entries)
      '${Uri.encodeComponent(entry.key)}=${Uri.encodeComponent(entry.value)}',
  ].join('&');
  if (added.isEmpty) return redirect;
  return redirect.replace(
    query: redirect.hasQuery && redirect.query.isNotEmpty
        ? '${redirect.query}&$added'
        : added,
  );
}
