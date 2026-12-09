import 'dart:async';
import 'dart:convert';
import 'dart:io' show Platform;

import 'package:crypto/crypto.dart' show sha256;
import 'package:flutter/foundation.dart';
import 'package:injectable/injectable.dart';

import '../../config/environment.dart';
import '../../observability/app_logger.dart';
import '../secure_storage.dart';
import 'attestation_channel.dart';
import 'attestation_key_store.dart';

const _tag = 'Attestation';

/// Which platform vendor vouches for a proof.
enum AttestationPlatform {
  /// Apple's App Attest.
  ios,

  /// Google's Play Integrity.
  android,
}

/// The platform this process runs on, or null where neither vendor attests.
AttestationPlatform? currentAttestationPlatform() {
  if (kIsWeb) return null;
  if (Platform.isIOS) return AttestationPlatform.ios;
  if (Platform.isAndroid) return AttestationPlatform.android;
  return null;
}

/// A proof, from the platform vendor, that a request comes from an unmodified
/// build of this app on a real device, bound to the request's digest.
///
/// Only a backend can check it: the app cannot verify its own proof.
@immutable
class AttestationProof {
  const AttestationProof({
    required this.platform,
    required this.token,
    this.keyId,
  });

  final AttestationPlatform platform;

  /// iOS: standard base64 of the App Attest assertion. Android: the Play
  /// Integrity token.
  final String token;

  /// iOS: the key identifier the assertion was made with, base64 as iOS
  /// returned it. Null on Android.
  final String? keyId;

  /// The platform only: a proof is a bearer credential for one request.
  @override
  String toString() => 'AttestationProof(${platform.name})';
}

/// How an iOS key is registered with a backend.
///
/// The caller supplies it, so this library names no route: which backend
/// verifies the attestation, and where, is the caller's business.
abstract interface class AttestationKeyRegistrar {
  /// A fresh single-use challenge from the backend, or null when none could be
  /// had. Must not throw; a throw counts as null.
  Future<String?> fetchChallenge();

  /// Sends [attestation] of [keyId], made over the SHA-256 of [challenge]'s
  /// UTF-8 bytes, to the backend. True only when the backend registered the
  /// key. Must not throw; a throw counts as false.
  Future<bool> registerKey({
    required String keyId,
    required Uint8List attestation,
    required String challenge,
  });
}

/// What [AttestationService.prove] produced.
sealed class AttestationResult {
  const AttestationResult();
}

/// A proof over the digest.
final class AttestationProven extends AttestationResult {
  const AttestationProven(this.proof);

  final AttestationProof proof;
}

/// This device or build can never attest: no vendor API, a build without the
/// configuration, or a native side that is missing.
final class AttestationUnsupported extends AttestationResult {
  const AttestationUnsupported();
}

/// No proof this time: a transient failure, a timeout, or a key that is not
/// registered yet. A later call may succeed.
final class AttestationUnavailable extends AttestationResult {
  const AttestationUnavailable();
}

/// How long [AttestationService.prove] waits by default.
const defaultAttestationProveTimeout = Duration(seconds: 15);

/// The Play Integrity request hash for [digest]: 64 lowercase hex characters
/// for a 32-byte digest.
String attestationRequestHash(Uint8List digest) {
  final out = StringBuffer();
  for (final byte in digest) {
    out.write(byte.toRadixString(16).padLeft(2, '0'));
  }
  return out.toString();
}

/// SHA-256 of [challenge]'s UTF-8 bytes: the client data hash an iOS key is
/// attested over.
Uint8List attestationChallengeHash(String challenge) =>
    Uint8List.fromList(sha256.convert(utf8.encode(challenge)).bytes);

/// Why one registration pass ended.
enum _Registration { done, retryLater, invalidKey }

/// Produces platform attestation proofs for requests a backend chooses to
/// protect.
///
/// On iOS it keeps one App Attest key per install, registered with the
/// backend through the caller's [AttestationKeyRegistrar]; a proof is an
/// assertion by that key over the request's digest. On Android a proof is a
/// Play Integrity standard-request token bound to the digest's hex.
///
/// Nothing here throws to a caller, and nothing is sent anywhere unless a
/// caller asks: [prepare] and [prove] are the only entry points.
@lazySingleton
class AttestationService {
  /// [platform] is null where no vendor attests; [cloudProjectNumber] defaults
  /// to [Config.playIntegrityCloudProjectNumber] and is read on each call.
  AttestationService({
    required AttestationChannel channel,
    required AttestationKeyStore keyStore,
    required AttestationPlatform? platform,
    String Function()? cloudProjectNumber,
  }) : _channel = channel,
       _keyStore = keyStore,
       _platform = platform,
       _cloudProjectNumber =
           cloudProjectNumber ?? (() => Config.playIntegrityCloudProjectNumber);

  @factoryMethod
  AttestationService.live(
    AttestationChannel channel,
    SecureWalletStorage storage,
  ) : this(
        channel: channel,
        keyStore: SecureAttestationKeyStore(storage),
        platform: currentAttestationPlatform(),
      );

  final AttestationChannel _channel;
  final AttestationKeyStore _keyStore;
  final AttestationPlatform? _platform;
  final String Function() _cloudProjectNumber;

  /// Set once the device or build has said it can never attest. For this
  /// process only: an update can change the answer.
  bool _unsupported = false;

  /// Set once `isSupported` has answered true.
  bool _supported = false;

  /// Android: the token provider is ready.
  bool _warmedUp = false;

  Future<void>? _preparing;

  /// Gets this device ready to prove: on iOS a key the backend has registered,
  /// on Android a warmed-up token provider.
  ///
  /// Best effort and never throws. Safe to call repeatedly and concurrently:
  /// a call while one is running joins it, and a call once ready does nothing
  /// but read the stored key. A transient failure leaves things so that the
  /// next call tries again.
  Future<void> prepare(AttestationKeyRegistrar registrar) {
    final running = _preparing;
    if (running != null) return running;
    final run = _prepareSafely(registrar);
    _preparing = run;
    unawaited(
      run.whenComplete(() {
        if (identical(_preparing, run)) _preparing = null;
      }),
    );
    return run;
  }

  /// A proof over [digest], which must be 32 bytes.
  ///
  /// Runs [prepare] first, joining one in flight, and gives up after
  /// [timeout] in all. Never throws.
  Future<AttestationResult> prove(
    Uint8List digest,
    AttestationKeyRegistrar registrar, {
    Duration timeout = defaultAttestationProveTimeout,
  }) async {
    if (digest.length != 32) {
      AppLogger.error(_tag, 'prove: the digest is not 32 bytes');
      return const AttestationUnavailable();
    }
    try {
      return await _prove(digest, registrar).timeout(
        timeout,
        onTimeout: () {
          AppLogger.warn(_tag, 'prove: timed out');
          return const AttestationUnavailable();
        },
      );
    } catch (e) {
      AppLogger.warn(_tag, 'prove failed: ${e.runtimeType}');
      return const AttestationUnavailable();
    }
  }

  /// Forgets the iOS key, so the next [prepare] creates and registers a new
  /// one. Waits for a [prepare] in flight first, so that one cannot store its
  /// key after this. Never throws.
  Future<void> reset() async {
    final running = _preparing;
    if (running != null) await running;
    await _forgetKey();
  }

  bool get _configured =>
      _platform == AttestationPlatform.ios ||
      (_platform == AttestationPlatform.android &&
          _cloudProjectNumber().isNotEmpty);

  Future<void> _prepareSafely(AttestationKeyRegistrar registrar) async {
    try {
      await _prepareOnce(registrar);
    } catch (e) {
      AppLogger.warn(_tag, 'prepare failed: ${e.runtimeType}');
    }
  }

  Future<void> _prepareOnce(AttestationKeyRegistrar registrar) async {
    if (!_configured || _unsupported) return;
    if (!await _checkSupported()) return;
    switch (_platform!) {
      case AttestationPlatform.ios:
        // An unusable key is replaced once within the same call.
        for (var attempt = 1; attempt <= 2; attempt++) {
          final outcome = await _registerIosKey(registrar);
          if (outcome != _Registration.invalidKey) return;
          AppLogger.info(_tag, 'prepare: key invalid, replacing it');
          await _forgetKey();
        }
      case AttestationPlatform.android:
        await _warmUp();
    }
  }

  Future<bool> _checkSupported() async {
    if (_supported) return true;
    try {
      if (await _channel.isSupported()) {
        _supported = true;
        return true;
      }
      _markUnsupported('not supported');
    } on AttestationChannelError catch (e) {
      if (e.code == AttestationChannelErrorCode.unsupported) {
        _markUnsupported('not supported');
      } else {
        AppLogger.warn(_tag, 'isSupported: ${e.code.name}');
      }
    }
    return false;
  }

  void _markUnsupported(String why) {
    if (!_unsupported) AppLogger.info(_tag, 'unsupported: $why');
    _unsupported = true;
  }

  /// One pass of the iOS registration: the stored key if it is registered,
  /// else attest a key (the stored unattested one, or a new one) and register
  /// it.
  Future<_Registration> _registerIosKey(
    AttestationKeyRegistrar registrar,
  ) async {
    final AttestationKeyRecord? stored;
    try {
      stored = await _keyStore.load();
    } catch (e) {
      // A key this install could not remember is a key nobody can use: no new
      // one is made while the store cannot be read.
      AppLogger.warn(_tag, 'prepare: key store unreadable: ${e.runtimeType}');
      return _Registration.retryLater;
    }
    if (stored != null && stored.registered) return _Registration.done;

    var keyId = stored?.keyId;
    if (keyId == null) {
      try {
        keyId = await _channel.generateKey();
      } on AttestationChannelError catch (e) {
        return _onChannelError('generateKey', e);
      }
      // Stored before attesting, so a key Apple could not attest for now is
      // the one attested next time, across a restart too.
      await _save(AttestationKeyRecord(keyId: keyId, registered: false));
    }

    String? challenge;
    try {
      challenge = await registrar.fetchChallenge();
    } catch (_) {
      challenge = null;
    }
    if (challenge == null || challenge.isEmpty) {
      // Nothing was attested: the key stays for the next try.
      AppLogger.info(_tag, 'prepare: no challenge');
      return _Registration.retryLater;
    }

    final Uint8List attestation;
    try {
      attestation = await _channel.attestKey(
        keyId,
        attestationChallengeHash(challenge),
      );
    } on AttestationChannelError catch (e) {
      if (e.code == AttestationChannelErrorCode.unavailable) {
        // Apple's service was out of reach: attest the same key later.
        AppLogger.info(_tag, 'prepare: attestKey unavailable');
        return _Registration.retryLater;
      }
      if (e.code != AttestationChannelErrorCode.invalidKey) await _forgetKey();
      return _onChannelError('attestKey', e);
    }

    bool registered;
    try {
      registered = await registrar.registerKey(
        keyId: keyId,
        attestation: attestation,
        challenge: challenge,
      );
    } catch (_) {
      registered = false;
    }
    if (!registered) {
      // A key is attested once: this one can never be registered now.
      AppLogger.info(_tag, 'prepare: registration refused');
      await _forgetKey();
      return _Registration.retryLater;
    }
    await _save(AttestationKeyRecord(keyId: keyId, registered: true));
    AppLogger.info(_tag, 'prepare: key registered');
    return _Registration.done;
  }

  _Registration _onChannelError(String call, AttestationChannelError e) {
    switch (e.code) {
      case AttestationChannelErrorCode.invalidKey:
        return _Registration.invalidKey;
      case AttestationChannelErrorCode.unsupported:
        _markUnsupported(call);
        return _Registration.retryLater;
      case AttestationChannelErrorCode.unavailable ||
          AttestationChannelErrorCode.failed ||
          AttestationChannelErrorCode.invalidArgs:
        AppLogger.warn(_tag, '$call: ${e.code.name}');
        return _Registration.retryLater;
    }
  }

  Future<void> _warmUp() async {
    if (_warmedUp) return;
    try {
      await _channel.warmUp(_cloudProjectNumber());
      _warmedUp = true;
      AppLogger.info(_tag, 'prepare: token provider ready');
    } on AttestationChannelError catch (e) {
      if (e.code == AttestationChannelErrorCode.unsupported) {
        _markUnsupported('warmUp');
      } else {
        AppLogger.warn(_tag, 'warmUp: ${e.code.name}');
      }
    }
  }

  Future<AttestationResult> _prove(
    Uint8List digest,
    AttestationKeyRegistrar registrar,
  ) async {
    if (!_configured || _unsupported) return const AttestationUnsupported();
    await prepare(registrar);
    if (_unsupported) return const AttestationUnsupported();
    if (!_supported) return const AttestationUnavailable();
    switch (_platform!) {
      case AttestationPlatform.ios:
        return _assert(digest);
      case AttestationPlatform.android:
        return _requestToken(digest);
    }
  }

  Future<AttestationResult> _assert(Uint8List digest) async {
    final AttestationKeyRecord? stored;
    try {
      stored = await _keyStore.load();
    } catch (e) {
      AppLogger.warn(_tag, 'prove: key store unreadable: ${e.runtimeType}');
      return const AttestationUnavailable();
    }
    if (stored == null || !stored.registered) {
      return const AttestationUnavailable();
    }
    try {
      final assertion = await _channel.generateAssertion(stored.keyId, digest);
      return AttestationProven(
        AttestationProof(
          platform: AttestationPlatform.ios,
          token: base64Encode(assertion),
          keyId: stored.keyId,
        ),
      );
    } on AttestationChannelError catch (e) {
      switch (e.code) {
        case AttestationChannelErrorCode.invalidKey:
          // The caller's retry prepares again, with a new key.
          AppLogger.info(_tag, 'prove: key invalid, forgetting it');
          await reset();
          return const AttestationUnavailable();
        case AttestationChannelErrorCode.unsupported:
          _markUnsupported('generateAssertion');
          return const AttestationUnsupported();
        case _:
          AppLogger.warn(_tag, 'generateAssertion: ${e.code.name}');
          return const AttestationUnavailable();
      }
    }
  }

  Future<AttestationResult> _requestToken(Uint8List digest) async {
    if (!_warmedUp) return const AttestationUnavailable();
    try {
      final token = await _channel.requestToken(attestationRequestHash(digest));
      return AttestationProven(
        AttestationProof(platform: AttestationPlatform.android, token: token),
      );
    } on AttestationChannelError catch (e) {
      switch (e.code) {
        case AttestationChannelErrorCode.unsupported:
          _markUnsupported('requestToken');
          return const AttestationUnsupported();
        case _:
          // The provider may have to be prepared again: the next call warms
          // it up before asking.
          _warmedUp = false;
          AppLogger.warn(_tag, 'requestToken: ${e.code.name}');
          return const AttestationUnavailable();
      }
    }
  }

  Future<void> _save(AttestationKeyRecord record) async {
    try {
      await _keyStore.save(record);
    } catch (e) {
      AppLogger.warn(_tag, 'key store write failed: ${e.runtimeType}');
    }
  }

  Future<void> _forgetKey() async {
    try {
      await _keyStore.delete();
    } catch (e) {
      AppLogger.warn(_tag, 'key store delete failed: ${e.runtimeType}');
    }
  }
}
