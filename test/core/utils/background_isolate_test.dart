import 'package:drift/drift.dart';
import 'package:drift/native.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mallow_wallet/core/crypto/derivation.dart';
import 'package:mallow_wallet/core/crypto/eip712.dart';
import 'package:mallow_wallet/core/crypto/wallet_manager.dart';
import 'package:mallow_wallet/core/database/database.dart';
import 'package:mallow_wallet/core/security/mnemonic_vault.dart';
import 'package:mallow_wallet/core/security/secure_storage.dart';
import 'package:mallow_wallet/core/services/keystone_sign_service.dart';
import 'package:mallow_wallet/core/services/ledger_service.dart';
import 'package:mallow_wallet/core/services/preferences_service.dart';
import 'package:mallow_wallet/core/services/seed_vault_service.dart';
import 'package:mallow_wallet/core/services/wallet_repository.dart';
import 'package:mallow_wallet/core/social_vault/social_vault_crypto.dart';
import 'package:mallow_wallet/core/social_vault/social_wallet_keys.dart';
import 'package:mallow_wallet/core/utils/background_isolate.dart';
import 'package:mallow_wallet/features/browser/services/browser_domain_policy.dart';
import 'package:mocktail/mocktail.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:wallet/wallet.dart' show EtherAmount;
import 'package:web3dart/web3dart.dart' show Transaction;

class _MockLedgerService extends Mock implements LedgerService {}

class _MockSeedVaultService extends Mock implements SeedVaultService {}

class _MockKeystoneSignService extends Mock implements KeystoneSignService {}

class _FakeVault extends Fake implements MnemonicVault {
  final Map<String, String> _store = {};

  @override
  Future<void> write(String key, String value) async => _store[key] = value;

  @override
  Future<String?> read(
    String key, {
    String prompt = 'Authenticate to access your wallet',
  }) async => _store[key];

  @override
  Future<void> delete(String key) async => _store.remove(key);

  @override
  Future<List<String>> listKeys() async => _store.keys.toList();
}

/// Verifies every production `runInBackgroundIsolate` entry point across a
/// REAL OS `Isolate.run` boundary.
///
/// Under normal `flutter test`, `runInBackgroundIsolate` runs inline so widget
/// tests (`FakeAsync`) don't hang — which means an accidental closure capture
/// of `this` or an unsendable local variable would only throw
/// `ArgumentError: Illegal argument in isolate message` on a real device.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const mnemonic =
      'abandon abandon abandon abandon abandon abandon abandon abandon '
      'abandon abandon abandon about';

  late MallowDatabase db;
  late SecureWalletStorage storage;
  late WalletRepository repo;
  late WalletManager walletManager;

  setUp(() async {
    debugForceIsolateInTests = true;
    FlutterSecureStorage.setMockInitialValues({});
    SharedPreferences.setMockInitialValues({});
    final prefs = await PreferencesService.create();
    db = MallowDatabase.forTesting(NativeDatabase.memory());
    storage = SecureWalletStorage(const FlutterSecureStorage(), _FakeVault());
    repo = WalletRepository(db, storage, prefs);
    walletManager = WalletManager(
      storage,
      db,
      repo,
      _MockLedgerService(),
      _MockSeedVaultService(),
      _MockKeystoneSignService(),
    );
  });

  tearDown(() async {
    debugForceIsolateInTests = false;
    await db.close();
  });

  test(
    'WalletManager HD signing paths send cleanly across a real Isolate.run',
    () async {
      await storage.storeMnemonicForSeedPhrase('seed-1', mnemonic);
      final solKeypair = await MultiChainDerivation.deriveSolanaWithAccount(
        mnemonic,
        account: 0,
      );
      final ethAddr = await MultiChainDerivation.getEthereumAddressAtIndex(
        mnemonic,
        0,
      );

      final now = DateTime.now().millisecondsSinceEpoch;
      await db
          .into(db.wallets)
          .insert(
            WalletsCompanion.insert(
              id: 'w-sol',
              name: 'Solana',
              address: solKeypair.address,
              chain: const Value('solana'),
              walletType: 'hd',
              seedPhraseId: const Value('seed-1'),
              derivationIndex: const Value(0),
              createdAt: now,
            ),
          );
      await db
          .into(db.wallets)
          .insert(
            WalletsCompanion.insert(
              id: 'w-eth',
              name: 'Ethereum',
              address: ethAddr,
              chain: const Value('ethereum'),
              walletType: 'hd',
              seedPhraseId: const Value('seed-1'),
              derivationIndex: const Value(0),
              createdAt: now,
            ),
          );

      final sigBase58 = await walletManager.signMessageBase58ForWallet(
        'w-sol',
        const [1, 2, 3, 4],
      );
      expect(sigBase58, isNotEmpty);

      final sig = await walletManager.signMessageForWallet('w-sol', const [
        1,
        2,
        3,
        4,
      ], expectedAddress: solKeypair.address);
      expect(sig.bytes, hasLength(64));

      final typedData = Eip712TypedData.parse(
        '{"types":{"EIP712Domain":[{"name":"name","type":"string"}],'
        '"Mail":[{"name":"contents","type":"string"}]},'
        '"primaryType":"Mail","domain":{"name":"Test"},'
        '"message":{"contents":"hello"}}',
      );
      final ethSig = await walletManager.signEthereumTypedDataForWallet(
        'w-eth',
        typedData,
        expectedAddress: ethAddr,
      );
      expect(ethSig, hasLength(65));
    },
  );

  test(
    'MultiChainDerivation and SocialWalletKeys send cleanly across a real Isolate.run',
    () async {
      final ethAddr = await MultiChainDerivation.getEthereumAddressAtIndex(
        mnemonic,
        0,
      );
      expect(ethAddr, startsWith('0x'));

      final ethMsgSig = await MultiChainDerivation.signEthereumPersonalMessage(
        mnemonic,
        0,
        const [1, 2, 3],
      );
      expect(ethMsgSig, startsWith('0x'));

      final ethTxSig = await MultiChainDerivation.signEthereumTransaction(
        mnemonic,
        0,
        Transaction(
          nonce: 0,
          maxGas: 21000,
          gasPrice: EtherAmount.inWei(BigInt.from(1000000000)),
          value: EtherAmount.inWei(BigInt.zero),
        ),
        1,
      );
      expect(ethTxSig, isNotEmpty);

      final xtzPub = await MultiChainDerivation.getTezosPublicKeyAtIndex(
        mnemonic,
        0,
      );
      expect(xtzPub, startsWith('edpk'));

      final xtzPayloadSig = await MultiChainDerivation.signTezosPayload(
        mnemonic,
        0,
        MultiChainDerivation.packTezosMicheline('hello'),
      );
      expect(xtzPayloadSig, startsWith('edsig'));

      final xtzMicheline = await MultiChainDerivation.signTezosMicheline(
        mnemonic,
        0,
        MultiChainDerivation.formatTezosSignedMessage(
          'hello',
          '2026-01-01T00:00:00Z',
        ),
      );
      expect(xtzMicheline.signature, startsWith('edsig'));

      final xtzOp = await MultiChainDerivation.signTezosOperation(
        mnemonic,
        0,
        '00010203',
      );
      expect(xtzOp.signature, startsWith('edsig'));

      final socialKeys = await SocialWalletKeys.fromPayload(
        const SocialVaultPayload(mnemonic),
      );
      expect(socialKeys.solanaAddress, isNotEmpty);
      expect(socialKeys.ethereumAddress, startsWith('0x'));
      expect(socialKeys.tezosAddress, startsWith('tz1'));

      BrowserDomainPolicy.resetForTesting();
      await BrowserDomainPolicy.initialize();
      expect(
        BrowserDomainPolicy.registrableDomain('sub.example.co.uk'),
        'example.co.uk',
      );
    },
  );
}
