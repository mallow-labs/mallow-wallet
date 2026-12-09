import 'package:flutter_test/flutter_test.dart';
import 'package:mallow_api/mallow_api.dart';
import 'package:mallow_wallet/core/models/account.dart';
import 'package:mallow_wallet/core/services/wallet_repository.dart';
import 'package:mallow_wallet/core/session/session_manager.dart';
import 'package:mallow_wallet/features/accounts/services/profile_import_service.dart';
import 'package:mallow_wallet/features/wallets/services/profile_lookup_service.dart';
import 'package:mocktail/mocktail.dart';

class _MockApi extends Mock implements MallowApiClient {}

class _MockRepo extends Mock implements WalletRepository {}

class _MockSession extends Mock implements SessionManager {}

const _sol1 = 'HN7cABqLq46Es1jh92dQQisAq662SmxELLLsHHe4YWrH';
const _sol2 = '9WzDXwBbmkg8ZTbNMqUxvQRAyrZzDsGYdLVL9zYtAWWM';
const _ethChecksummed = '0x5aAeb6053F3E94C9b9A09f33669435E7Ef1BeAed';
final _ethLower = _ethChecksummed.toLowerCase();
const _tez = 'tz1VSUr8wwNhLAzempoch5d6hLRiTh8Cjcjb';

ApiResponse<UserSearchResponse> _users(List<Map<String, dynamic>> users) =>
    ApiResponse<UserSearchResponse>(
      result: UserSearchResponse.fromJson({
        'usersWithDetails': [
          for (final u in users) {'user': u},
        ],
      }),
    );

WalletInfo _wallet(
  String address, {
  WalletType type = WalletType.viewOnly,
  String chain = 'solana',
}) => WalletInfo(
  id: 'id-$address',
  address: address,
  name: 'wallet',
  walletType: type,
  chain: chain,
  accountId: 'acct-$address',
);

void main() {
  late _MockApi api;
  late _MockRepo repo;
  late _MockSession session;
  late ProfileImportService service;

  setUpAll(() {
    registerFallbackValue(const BulkUserLookupRequest(addresses: []));
    registerFallbackValue(const ProfileGroup(wallets: [], isAnon: false));
  });

  setUp(() {
    api = _MockApi();
    repo = _MockRepo();
    session = _MockSession();
    service = ProfileImportService(
      api,
      repo,
      session,
      ProfileLookupService(api),
    );
  });

  void stubSearch(List<Map<String, dynamic>> users) {
    when(() => api.searchUsers(any())).thenAnswer((_) async => _users(users));
  }

  /// Makes `addViewOnlyWallet` succeed and records the rows it creates, so a
  /// later `getAllWallets` sees them.
  List<WalletInfo> stubAdds({List<WalletInfo> existing = const []}) {
    final rows = [...existing];
    when(repo.getAllWallets).thenAnswer((_) async => [...rows]);
    when(() => repo.addViewOnlyWallet(any(), any())).thenAnswer((inv) async {
      final address = inv.positionalArguments[0] as String;
      final wallet = WalletInfo(
        id: 'id-$address',
        address: address,
        name: inv.positionalArguments[1] as String,
        walletType: WalletType.viewOnly,
        chain: address.startsWith('0x')
            ? 'ethereum'
            : address.startsWith('tz')
            ? 'tezos'
            : 'solana',
        accountId: 'acct-$address',
      );
      rows.add(wallet);
      return wallet;
    });
    return rows;
  }

  group('search', () {
    test('strips the @ and keeps only profiles that have a username', () async {
      stubSearch([
        {
          'username': 'alice',
          'addresses': [_sol1],
          'imageUrl': 'https://img/alice.png',
        },
        // Matched on its display name. A display name is free text, so it is
        // not something this flow can import by.
        {
          'displayName': 'alice',
          'addresses': [_sol2],
        },
      ]);

      final found = await service.search(' @alice ');

      final body =
          verify(() => api.searchUsers(captureAny())).captured.single
              as Map<String, dynamic>;
      expect(body['query'], 'alice');
      expect(found.map((p) => p.username), ['alice']);
      expect(found.single.imageUrl, 'https://img/alice.png');
    });

    test('keeps only watchable addresses, each once, with Ethereum '
        'checksummed', () async {
      stubSearch([
        {
          'username': 'alice',
          'addresses': [
            _sol1,
            _ethLower,
            _tez,
            // The same wallet in another letter case, and junk.
            _ethChecksummed,
            '0x1234',
            'not an address',
          ],
        },
      ]);

      final found = await service.search('alice');

      // The backend stores Ethereum lower-cased; the device stores every
      // other Ethereum wallet checksummed, so the import must too.
      expect(found.single.addresses, [_sol1, _ethChecksummed, _tez]);
    });

    test('leaves out a profile with no watchable address', () async {
      stubSearch([
        {'username': 'empty', 'addresses': <String>[]},
      ]);

      expect(await service.search('empty'), isEmpty);
    });

    test('answers no suggestions when the request fails', () async {
      when(() => api.searchUsers(any())).thenThrow(Exception('offline'));

      expect(await service.search('alice'), isEmpty);
    });
  });

  group('findByUsername', () {
    test('returns the exact username, whatever the letter case, and not a '
        'partial match', () async {
      stubSearch([
        {
          'username': 'alice_art',
          'addresses': [_sol2],
        },
        {
          'username': 'Alice',
          'addresses': [_sol1],
        },
      ]);

      final profile = await service.findByUsername('@alice');

      expect(profile?.username, 'Alice');
      expect(profile?.addresses, [_sol1]);
    });

    test('returns null when only partial matches exist', () async {
      stubSearch([
        {
          'username': 'alice_art',
          'addresses': [_sol2],
        },
      ]);

      expect(await service.findByUsername('alice'), isNull);
    });

    test('throws when the lookup fails, so "no such profile" is never '
        'reported for an outage', () async {
      when(() => api.searchUsers(any())).thenThrow(Exception('offline'));

      expect(() => service.findByUsername('alice'), throwsException);
    });
  });

  group('importProfile', () {
    const profile = ImportableProfile(
      username: 'alice',
      addresses: [_sol1, _ethChecksummed, _tez],
    );

    test('adds one watch wallet per address, numbered after the existing '
        'ones', () async {
      stubAdds(existing: [_wallet(_sol2)]);

      final result = await service.importProfile(profile);

      expect(result.added.map((w) => w.address), [
        _sol1,
        _ethChecksummed,
        _tez,
      ]);
      expect(result.alreadyOnDevice, 0);
      expect(result.backupFailed, isFalse);
      verifyInOrder([
        () => repo.addViewOnlyWallet(_sol1, 'Watch wallet 2'),
        () => repo.addViewOnlyWallet(_ethChecksummed, 'Watch wallet 3'),
        () => repo.addViewOnlyWallet(_tez, 'Watch wallet 4'),
      ]);
    });

    test('skips an address the device already holds, in any letter case and '
        'of any wallet type', () async {
      stubAdds(
        existing: [
          // Held with a key: a watch wallet must not be added beside it.
          _wallet(_sol1, type: WalletType.importedKey),
          // Held in the backend's lower-case form.
          _wallet(_ethLower, chain: 'ethereum'),
        ],
      );

      final result = await service.importProfile(profile);

      expect(result.added.map((w) => w.address), [_tez]);
      expect(result.alreadyOnDevice, 2);
      verifyNever(() => repo.addViewOnlyWallet(_sol1, any()));
      verifyNever(() => repo.addViewOnlyWallet(_ethChecksummed, any()));
    });

    test('adds nothing when every address is already on the device', () async {
      stubAdds(
        existing: [
          _wallet(_sol1),
          _wallet(_ethChecksummed, chain: 'ethereum'),
          _wallet(_tez, chain: 'tezos'),
        ],
      );

      final result = await service.importProfile(profile);

      expect(result.added, isEmpty);
      expect(result.alreadyOnDevice, 3);
      verifyNever(() => repo.addViewOnlyWallet(any(), any()));
    });

    test('counts a wallet whose recovery data could not be written as added, '
        'and says so', () async {
      stubAdds();
      when(
        () => repo.addViewOnlyWallet(_ethChecksummed, any()),
      ).thenThrow(GraphSyncException('keystore'));
      when(
        () => repo.getWalletByAddress(_ethChecksummed),
      ).thenAnswer((_) async => _wallet(_ethChecksummed, chain: 'ethereum'));

      final result = await service.importProfile(profile);

      expect(result.added.map((w) => w.address), [
        _sol1,
        _ethChecksummed,
        _tez,
      ]);
      expect(result.backupFailed, isTrue);
      // The row was written, so it takes its number like any other.
      verify(() => repo.addViewOnlyWallet(_tez, 'Watch wallet 3')).called(1);
    });

    test('rethrows when the row behind a recovery-data failure cannot be '
        'read back', () async {
      stubAdds();
      when(
        () => repo.addViewOnlyWallet(_sol1, any()),
      ).thenThrow(GraphSyncException('keystore'));
      when(() => repo.getWalletByAddress(_sol1)).thenAnswer((_) async => null);

      expect(
        () => service.importProfile(profile),
        throwsA(isA<GraphSyncException>()),
      );
    });
  });

  group('activate', () {
    const profile = ImportableProfile(
      username: 'alice',
      addresses: [_ethChecksummed, _sol1],
    );
    final added = [_wallet(_ethChecksummed, chain: 'ethereum'), _wallet(_sol1)];

    setUp(() {
      when(repo.getAllWallets).thenAnswer((_) async => added);
      when(() => session.switchToProfile(any())).thenAnswer((_) async {});
      when(() => session.switchToWallet(any())).thenAnswer((_) async {});
      when(session.refreshActiveProfile).thenAnswer((_) async {});
      when(
        () => session.activeProfileContainsAnyAddress(any()),
      ).thenReturn(false);
    });

    test('switches the session to the imported profile', () async {
      when(() => api.bulkLookupUsers(any())).thenAnswer(
        (_) async => BulkUserLookupResponse(
          result: BulkLookupResult(
            users: [
              BulkUserEntry(
                user: UserPreview(
                  username: 'Alice',
                  addresses: [_ethLower, _sol1],
                ),
                linkedAddresses: [_ethLower, _sol1],
              ),
            ],
          ),
        ),
      );

      await service.activate(profile, added);

      final group =
          verify(() => session.switchToProfile(captureAny())).captured.single
              as ProfileGroup;
      expect(group.username, 'Alice');
      expect(group.wallets.map((w) => w.address), [_ethChecksummed, _sol1]);
      verifyNever(() => session.switchToWallet(any()));
    });

    test('stays on the active profile when it is the one imported, and '
        're-reads its wallets', () async {
      when(
        () => session.activeProfileContainsAnyAddress(any()),
      ).thenReturn(true);

      await service.activate(profile, added);

      verify(session.refreshActiveProfile).called(1);
      verifyNever(() => session.switchToProfile(any()));
      verifyNever(() => session.switchToWallet(any()));
      verifyNever(() => api.bulkLookupUsers(any()));
    });

    test('falls back to the Solana wallet just added when the profile cannot '
        'be resolved', () async {
      when(() => api.bulkLookupUsers(any())).thenThrow(Exception('offline'));

      await service.activate(profile, added);

      verify(() => session.switchToWallet('id-$_sol1')).called(1);
      verifyNever(() => session.switchToProfile(any()));
    });
  });
}
