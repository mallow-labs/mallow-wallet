import 'dart:convert';

import 'package:flutter/foundation.dart';

import '../secure_storage.dart';

/// The iOS App Attest key this install uses, as far as the app knows.
@immutable
class AttestationKeyRecord {
  const AttestationKeyRecord({required this.keyId, required this.registered});

  /// The key identifier, base64 as iOS returned it.
  final String keyId;

  /// True once a backend has accepted the key's attestation. False for a key
  /// that was generated and not yet attested, which may be attested later.
  final bool registered;

  Map<String, Object?> toJson() => {
    'v': 1,
    'keyId': keyId,
    'registered': registered,
  };

  /// Reads a stored record, or null for anything this build cannot read.
  static AttestationKeyRecord? tryParse(String? raw) {
    if (raw == null || raw.isEmpty) return null;
    try {
      final json = jsonDecode(raw);
      if (json is! Map || json['v'] != 1) return null;
      final keyId = json['keyId'];
      if (keyId is! String || keyId.isEmpty) return null;
      return AttestationKeyRecord(
        keyId: keyId,
        registered: json['registered'] == true,
      );
    } catch (_) {
      return null;
    }
  }

  @override
  bool operator ==(Object other) =>
      other is AttestationKeyRecord &&
      other.keyId == keyId &&
      other.registered == registered;

  @override
  int get hashCode => Object.hash(keyId, registered);
}

/// Where [AttestationKeyRecord] persists. Secure storage in the app; memory in
/// tests.
abstract interface class AttestationKeyStore {
  /// The stored record, or null when there is none. May throw on a storage
  /// fault.
  Future<AttestationKeyRecord?> load();

  Future<void> save(AttestationKeyRecord record);

  Future<void> delete();
}

/// [AttestationKeyStore] over [SecureWalletStorage]'s plugin store.
///
/// Not the mnemonic vault: the record is re-creatable device state. Losing it
/// costs a new key and a new registration, never access to a wallet.
class SecureAttestationKeyStore implements AttestationKeyStore {
  const SecureAttestationKeyStore(this._storage);

  final SecureWalletStorage _storage;

  @override
  Future<AttestationKeyRecord?> load() async =>
      AttestationKeyRecord.tryParse(await _storage.loadAttestationKey());

  @override
  Future<void> save(AttestationKeyRecord record) =>
      _storage.storeAttestationKey(jsonEncode(record.toJson()));

  @override
  Future<void> delete() => _storage.deleteAttestationKey();
}
