import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mallow_wallet/core/security/attestation/attestation_key_store.dart';
import 'package:mallow_wallet/core/security/mnemonic_vault.dart';
import 'package:mallow_wallet/core/security/secure_storage.dart';
import 'package:mocktail/mocktail.dart';

class _MockFss extends Mock implements FlutterSecureStorage {}

class _MockVault extends Mock implements MnemonicVault {}

void main() {
  late _MockFss fss;
  late _MockVault vault;
  late SecureWalletStorage storage;
  final plugin = <String, String>{};

  setUp(() {
    fss = _MockFss();
    vault = _MockVault();
    plugin.clear();
    when(
      () => fss.read(
        key: any(named: 'key'),
        iOptions: any(named: 'iOptions'),
        aOptions: any(named: 'aOptions'),
      ),
    ).thenAnswer((inv) async => plugin[inv.namedArguments[#key] as String]);
    when(
      () => fss.write(
        key: any(named: 'key'),
        value: any(named: 'value'),
        iOptions: any(named: 'iOptions'),
        aOptions: any(named: 'aOptions'),
      ),
    ).thenAnswer((inv) async {
      plugin[inv.namedArguments[#key] as String] =
          inv.namedArguments[#value] as String;
    });
    when(
      () => fss.delete(
        key: any(named: 'key'),
        iOptions: any(named: 'iOptions'),
        aOptions: any(named: 'aOptions'),
      ),
    ).thenAnswer((inv) async {
      plugin.remove(inv.namedArguments[#key] as String);
    });
    when(
      () => fss.readAll(
        iOptions: any(named: 'iOptions'),
        aOptions: any(named: 'aOptions'),
      ),
    ).thenAnswer((_) async => Map.of(plugin));
    when(() => vault.delete(any())).thenAnswer((_) async {});
    storage = SecureWalletStorage(fss, vault);
  });

  test(
    'the record is one JSON value in the plugin store, never the vault',
    () async {
      final store = SecureAttestationKeyStore(storage);

      await store.save(
        const AttestationKeyRecord(keyId: 'a2V5+/=', registered: true),
      );

      expect(plugin.keys, ['mallow_attestation_key_v1']);
      expect(
        await store.load(),
        const AttestationKeyRecord(keyId: 'a2V5+/=', registered: true),
      );
      verifyNever(() => vault.write(any(), any()));

      await store.delete();
      expect(await store.load(), isNull);
    },
  );

  test('a reset deletes it, so a new identity gets a new key', () async {
    await SecureAttestationKeyStore(
      storage,
    ).save(const AttestationKeyRecord(keyId: 'k', registered: true));

    await storage.clearAll();

    expect(plugin.containsKey('mallow_attestation_key_v1'), isFalse);
  });
}
