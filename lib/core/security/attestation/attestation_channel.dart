import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:injectable/injectable.dart';

/// Why a call on [AttestationChannel] failed.
enum AttestationChannelErrorCode {
  /// This device or build can never attest. A missing native side counts.
  unsupported,

  /// A transient failure: try again later.
  unavailable,

  /// iOS: the key the call named is unusable. Discard its identifier and
  /// create a new key.
  invalidKey,

  /// Any other failure.
  failed,

  /// The native side refused the arguments.
  invalidArgs,
}

/// A failed [AttestationChannel] call. Carries the code only: the native
/// message can quote the input.
class AttestationChannelError implements Exception {
  const AttestationChannelError(this.code);

  final AttestationChannelErrorCode code;

  @override
  String toString() => 'AttestationChannelError(${code.name})';
}

/// The platform's app-attestation API over `mallow_wallet/attestation`: App
/// Attest on iOS, the Play Integrity standard request on Android.
///
/// A thin wrapper: every failure is an [AttestationChannelError], and nothing
/// here retries, caches or decides. That is [AttestationService]'s job, which
/// takes this class by constructor so tests can replace it.
@lazySingleton
class AttestationChannel {
  const AttestationChannel();

  static const _channel = MethodChannel('mallow_wallet/attestation');

  /// Whether this device and build can attest at all.
  Future<bool> isSupported() async =>
      await _call<bool>('isSupported', null) ?? false;

  /// iOS: creates a new App Attest key and returns its identifier, as iOS
  /// returns it (base64).
  Future<String> generateKey() async =>
      _nonEmpty(await _call<String>('generateKey', null));

  /// iOS: Apple's attestation of [keyId] over [clientDataHash] (32 bytes).
  Future<Uint8List> attestKey(String keyId, Uint8List clientDataHash) async =>
      _bytes(
        await _call<Uint8List>('attestKey', {
          'keyId': keyId,
          'clientDataHash': clientDataHash,
        }),
      );

  /// iOS: an assertion by [keyId] over [clientDataHash] (32 bytes).
  Future<Uint8List> generateAssertion(
    String keyId,
    Uint8List clientDataHash,
  ) async => _bytes(
    await _call<Uint8List>('generateAssertion', {
      'keyId': keyId,
      'clientDataHash': clientDataHash,
    }),
  );

  /// Android: prepares the integrity token provider for [cloudProjectNumber].
  /// Idempotent; the first call can take seconds, occasionally a minute.
  Future<void> warmUp(String cloudProjectNumber) async {
    await _call<void>('warmUp', {'cloudProjectNumber': cloudProjectNumber});
  }

  /// Android: an integrity token bound to [requestHash].
  Future<String> requestToken(String requestHash) async => _nonEmpty(
    await _call<String>('requestToken', {'requestHash': requestHash}),
  );

  static Future<T?> _call<T>(String method, Object? arguments) async {
    try {
      return await _channel.invokeMethod<T>(method, arguments);
    } on MissingPluginException {
      throw const AttestationChannelError(
        AttestationChannelErrorCode.unsupported,
      );
    } on PlatformException catch (e) {
      throw AttestationChannelError(codeFor(e.code));
    } on AttestationChannelError {
      rethrow;
    } catch (_) {
      // A result of the wrong type, or anything else the codec raised.
      throw const AttestationChannelError(AttestationChannelErrorCode.failed);
    }
  }

  /// The [AttestationChannelErrorCode] for a `PlatformException.code`. An
  /// unknown code is [AttestationChannelErrorCode.failed].
  @visibleForTesting
  static AttestationChannelErrorCode codeFor(String code) => switch (code) {
    'unsupported' => AttestationChannelErrorCode.unsupported,
    'unavailable' => AttestationChannelErrorCode.unavailable,
    'invalid_key' => AttestationChannelErrorCode.invalidKey,
    'invalid_args' => AttestationChannelErrorCode.invalidArgs,
    _ => AttestationChannelErrorCode.failed,
  };

  static String _nonEmpty(String? value) {
    if (value == null || value.isEmpty) {
      throw const AttestationChannelError(AttestationChannelErrorCode.failed);
    }
    return value;
  }

  static Uint8List _bytes(Uint8List? value) {
    if (value == null || value.isEmpty) {
      throw const AttestationChannelError(AttestationChannelErrorCode.failed);
    }
    return value;
  }
}
