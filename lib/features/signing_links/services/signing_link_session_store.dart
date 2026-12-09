import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';

import 'signing_link_crypto.dart';

/// A connection the user approved for another app: who it said it was, where
/// its answers go, the wallet it may ask to sign, and the key that reads its
/// requests.
class SigningLinkSession {
  SigningLinkSession({
    required this.id,
    required this.dappKey,
    required this.secretKey,
    required this.origin,
    required this.redirectBase,
    required this.address,
    required this.chain,
    required this.createdAt,
    required this.lastUsedAt,
  });

  /// The token the app must repeat inside every encrypted request.
  final String id;

  /// The app's X25519 public key, in base58. One connection per key.
  final String dappKey;

  /// The wallet's X25519 secret key for this connection alone.
  final Uint8List secretKey;

  /// The HTTPS origin the app reported as its own. Unverified.
  final Uri origin;

  /// See `signingLinkRedirectBase`: answers go under this and nowhere else.
  final String redirectBase;

  /// The Solana address approved with the connection.
  final String address;

  /// The coordinator's chain id, `solana:mainnet` or `solana:devnet`.
  final String chain;
  final DateTime createdAt;
  final DateTime lastUsedAt;

  SigningLinkSession used(DateTime at) => SigningLinkSession(
    id: id,
    dappKey: dappKey,
    secretKey: secretKey,
    origin: origin,
    redirectBase: redirectBase,
    address: address,
    chain: chain,
    createdAt: createdAt,
    lastUsedAt: at,
  );

  Map<String, Object?> _toJson() => {
    'id': id,
    'dappKey': dappKey,
    'secretKey': base64Encode(secretKey),
    'origin': origin.toString(),
    'redirectBase': redirectBase,
    'address': address,
    'chain': chain,
    'createdAt': createdAt.toUtc().toIso8601String(),
    'lastUsedAt': lastUsedAt.toUtc().toIso8601String(),
  };

  static SigningLinkSession? _fromJson(Object? json) {
    if (json is! Map) return null;
    try {
      final secretKey = base64Decode(json['secretKey'] as String);
      final origin = Uri.parse(json['origin'] as String);
      if (secretKey.length != SigningLinkBox.keyLength ||
          origin.scheme != 'https' ||
          origin.host.isEmpty) {
        return null;
      }
      return SigningLinkSession(
        id: json['id'] as String,
        dappKey: json['dappKey'] as String,
        secretKey: secretKey,
        origin: origin,
        redirectBase: json['redirectBase'] as String,
        address: json['address'] as String,
        chain: json['chain'] as String,
        createdAt: DateTime.parse(json['createdAt'] as String),
        lastUsedAt: DateTime.parse(json['lastUsedAt'] as String),
      );
    } on FormatException {
      return null;
    } on TypeError {
      return null;
    }
  }

  /// No key, token or address: this ends up in error reports.
  @override
  String toString() => 'SigningLinkSession(<redacted>)';
}

/// The one secure-store entry that holds every signing-link connection.
const signingLinkSessionsKey = 'signing_links.sessions.v1';

/// Where the connections are kept: the OS secure store, readable only while
/// the device is unlocked and never restored onto another device. On Android
/// it is a store of its own, and a read it cannot decrypt fails rather than
/// wipe it, as the plugin's default would — and with the shared default
/// store, every other entry of the app's too.
const signingLinkSecureStorage = FlutterSecureStorage(
  iOptions: IOSOptions(
    accessibility: KeychainAccessibility.unlocked_this_device,
    accountName: 'mallow_wallet',
  ),
  aOptions: AndroidOptions(
    resetOnError: false,
    storageNamespace: 'signing_links',
  ),
);

/// The signing-link connections, in the OS secure store and nowhere else.
/// Each holds an encryption key, so a read or write that fails throws: a
/// connection is refused rather than kept somewhere weaker.
class SigningLinkSessionStore {
  SigningLinkSessionStore({
    Future<String?> Function()? read,
    Future<void> Function(String?)? write,
    this.capacity = 32,
  }) : _read =
           read ??
           (() => signingLinkSecureStorage.read(key: signingLinkSessionsKey)),
       _write =
           write ??
           ((value) => value == null
               ? signingLinkSecureStorage.delete(key: signingLinkSessionsKey)
               : signingLinkSecureStorage.write(
                   key: signingLinkSessionsKey,
                   value: value,
                 ));

  final Future<String?> Function() _read;
  final Future<void> Function(String?) _write;

  /// The most connections kept. Past it, the one unused for longest goes:
  /// an app has no way to say it was uninstalled.
  final int capacity;

  List<SigningLinkSession>? _sessions;
  Future<void> _tail = Future.value();

  /// Runs [action] after every earlier one, on the loaded list.
  Future<T> _serial<T>(
    Future<T> Function(List<SigningLinkSession> sessions) action,
  ) {
    final result = _tail.then((_) async => action(await _load()));
    _tail = result.then<void>((_) {}, onError: (Object _) {});
    return result;
  }

  Future<List<SigningLinkSession>> _load() async {
    final loaded = _sessions;
    if (loaded != null) return loaded;
    final stored = await _read();
    final sessions = <SigningLinkSession>[];
    if (stored != null) {
      try {
        final decoded = jsonDecode(stored);
        if (decoded is List) {
          for (final entry in decoded) {
            final session = SigningLinkSession._fromJson(entry);
            if (session != null) sessions.add(session);
          }
        }
      } on FormatException {
        // An unreadable entry connects no one, which is the safe side.
      }
    }
    return _sessions = sessions;
  }

  Future<void> _save(List<SigningLinkSession> sessions) async {
    await _write(
      sessions.isEmpty
          ? null
          : jsonEncode([for (final session in sessions) session._toJson()]),
    );
    _sessions = sessions;
  }

  /// Every connection, most recently used first.
  Future<List<SigningLinkSession>> list() => _serial(
    (sessions) async =>
        [...sessions]..sort((a, b) => b.lastUsedAt.compareTo(a.lastUsedAt)),
  );

  Future<SigningLinkSession?> byDappKey(String dappKey) => _serial(
    (sessions) async =>
        sessions.where((session) => session.dappKey == dappKey).firstOrNull,
  );

  /// Stores [session] in place of any other for the same app key.
  Future<void> put(SigningLinkSession session) => _serial((sessions) async {
    final next = [
      for (final other in sessions)
        if (other.dappKey != session.dappKey && other.id != session.id) other,
      session,
    ]..sort((a, b) => b.lastUsedAt.compareTo(a.lastUsedAt));
    await _save(next.take(capacity).toList());
  });

  /// Removes the connection [id]. Returns whether there was one.
  Future<bool> remove(String id) => _serial((sessions) async {
    if (!sessions.any((session) => session.id == id)) return false;
    await _save([
      for (final session in sessions)
        if (session.id != id) session,
    ]);
    return true;
  });

  /// Erases every connection, for an app reset.
  ///
  /// Unlike the others it reads nothing first: an entry that cannot be read
  /// is one more reason to erase it.
  Future<void> clear() {
    final result = _tail.then((_) async {
      _sessions = const [];
      await _write(null);
    });
    _tail = result.then<void>((_) {}, onError: (Object _) {});
    return result;
  }
}
