import 'dart:async';

import 'package:collection/collection.dart';
import 'package:injectable/injectable.dart';
import 'package:mallow_api/mallow_api.dart';

import '../../../core/analytics/analytics_events.dart';
import '../../../core/analytics/analytics_service.dart';
import '../../../core/crypto/derivation.dart';
import '../../../core/models/account.dart';
import '../../../core/observability/app_logger.dart';
import '../../../core/services/wallet_repository.dart';
import '../../../core/session/session_manager.dart';
import '../../../di.dart';
import '../../../shared/utils/chain.dart';
import '../../wallets/services/profile_lookup_service.dart';
import 'watchable_address.dart';

/// A mallow profile as the profile import offers it: its username and the
/// linked addresses a watch wallet can be made for.
class ImportableProfile {
  const ImportableProfile({
    required this.username,
    required this.addresses,
    this.imageUrl,
  });

  /// The profile's unique handle, without the `@`.
  final String username;

  /// The linked addresses, each well-formed on a supported chain and listed
  /// once. Ethereum addresses are EIP-55 checksummed, the form the device
  /// stores every other Ethereum wallet in.
  final List<String> addresses;

  final String? imageUrl;
}

/// What [ProfileImportService.importProfile] did.
class ProfileImportResult {
  const ProfileImportResult({
    required this.added,
    required this.alreadyOnDevice,
    required this.backupFailed,
  });

  /// The watch wallets this import created, in the profile's address order.
  final List<WalletInfo> added;

  /// How many of the profile's addresses a wallet on the device already held.
  final int alreadyOnDevice;

  /// True when a wallet was added but the recovery data could not be written
  /// for it. The row exists; the next wallet change writes the data again.
  final bool backupFailed;
}

/// Imports a mallow profile as watch wallets: one view-only wallet per address
/// the profile links.
///
/// Nothing here can sign. A profile is public — its username and its linked
/// addresses — so importing one only tells the app which addresses to read.
@lazySingleton
class ProfileImportService {
  ProfileImportService(
    this._api,
    this._walletRepo,
    this._session,
    this._profileLookup,
  );

  final MallowApiClient _api;
  final WalletRepository _walletRepo;
  final SessionManager _session;
  final ProfileLookupService _profileLookup;

  static const _tag = 'ProfileImportService';

  /// How many profiles a suggestion search asks for.
  static const _pageSize = 10;

  /// Profiles matching [query], for the suggestions under the username field.
  ///
  /// Returns `[]` on **any** failure: suggestions are an aid, and Continue
  /// still looks the typed username up by itself (see [findByUsername]).
  Future<List<ImportableProfile>> search(String query) async {
    final normalized = normalizeUsername(query);
    if (normalized.isEmpty) return const [];
    try {
      return await _search(normalized);
    } on Object catch (e) {
      AppLogger.warn(_tag, 'search failed: ${e.runtimeType}');
      return const [];
    }
  }

  /// The profile whose username is exactly [username] (letter case aside), or
  /// null when there is none. Throws when the lookup itself fails, so the
  /// caller can tell "no such profile" from "could not ask".
  Future<ImportableProfile?> findByUsername(String username) async {
    final normalized = normalizeUsername(username);
    if (normalized.isEmpty) return null;
    final wanted = normalized.toLowerCase();
    final profiles = await _search(normalized);
    return profiles.firstWhereOrNull((p) => p.username.toLowerCase() == wanted);
  }

  /// [input] as a username to search for: trimmed, without a leading `@`.
  static String normalizeUsername(String input) {
    final trimmed = input.trim();
    return trimmed.startsWith('@') ? trimmed.substring(1).trim() : trimmed;
  }

  Future<List<ImportableProfile>> _search(String query) async {
    final response = await _api.searchUsers({
      'query': query,
      'pageSize': _pageSize,
    });
    final profiles = <ImportableProfile>[];
    final seen = <String>{};
    for (final user in response.result.users) {
      // The search also matches display names and returns profiles that have
      // no username. This flow imports by username, and a display name is free
      // text anyone can set to someone else's handle, so those are left out.
      final username = user.username;
      if (username == null || username.isEmpty) continue;
      // The response is merged from several queries; list each profile once.
      if (!seen.add(username)) continue;
      final addresses = _watchableAddresses(user.addresses);
      if (addresses.isEmpty) continue;
      profiles.add(
        ImportableProfile(
          username: username,
          addresses: addresses,
          imageUrl: user.imageUrl,
        ),
      );
    }
    return profiles;
  }

  /// [raw] narrowed to the addresses a watch wallet can be made for.
  static List<String> _watchableAddresses(List<String> raw) {
    final addresses = <String>[];
    final seen = <String>{};
    for (final entry in raw) {
      // The backend stores Ethereum addresses lower-cased; the device stores
      // them checksummed.
      final address = isEthereumAddress(entry)
          ? MultiChainDerivation.checksumEthereumAddress(entry)
          : entry;
      if (!isWatchableAddress(address)) continue;
      if (!seen.add(apiOwnerAddress(address))) continue;
      addresses.add(address);
    }
    return addresses;
  }

  /// Adds a watch wallet for every address of [profile] the device does not
  /// already hold.
  ///
  /// An address the device holds — as a watch wallet or as one that can sign —
  /// is left as it is and counted in [ProfileImportResult.alreadyOnDevice].
  /// Wallets are added one at a time, so a failure part-way leaves the ones
  /// before it in place; running the import again adds the rest.
  Future<ProfileImportResult> importProfile(ImportableProfile profile) async {
    final existing = await _walletRepo.getAllWallets();
    // Compared in the backend's form: an Ethereum address held checksummed and
    // the same address in another letter case are one wallet.
    final held = {for (final w in existing) apiOwnerAddress(w.address)};
    var watchCount = existing
        .where((w) => w.walletType == WalletType.viewOnly)
        .length;

    final added = <WalletInfo>[];
    var alreadyOnDevice = 0;
    var backupFailed = false;

    for (final address in profile.addresses) {
      if (!held.add(apiOwnerAddress(address))) {
        alreadyOnDevice++;
        continue;
      }
      final name = 'Watch wallet ${watchCount + 1}';
      try {
        added.add(await _walletRepo.addViewOnlyWallet(address, name));
      } on DuplicateWalletException {
        // Added by something else since the list above was read.
        alreadyOnDevice++;
        continue;
      } on GraphSyncException {
        // A view-only add throws this only after its row is written, and a
        // watch wallet holds no key, so it is added: carry on, and report
        // that the recovery data lags. A later wallet change writes it again
        // from the rows.
        final row = await _walletRepo.getWalletByAddress(address);
        if (row == null || row.walletType != WalletType.viewOnly) rethrow;
        added.add(row);
        backupFailed = true;
      }
      watchCount++;
    }

    for (final wallet in added) {
      _trackImported(wallet.chainEnum);
    }
    return ProfileImportResult(
      added: added,
      alreadyOnDevice: alreadyOnDevice,
      backupFailed: backupFailed,
    );
  }

  /// One event per wallet added, as every other import reports. Guarded on
  /// registration so unit tests need no analytics service.
  void _trackImported(Chain chain) {
    if (!sl.isRegistered<AnalyticsService>()) return;
    unawaited(
      sl<AnalyticsService>().track(
        AnalyticsEvent.walletImported,
        properties: {
          AnalyticsProp.chain: AnalyticsChain.fromChain(chain).wire,
          AnalyticsProp.method: 'mallow_profile',
        },
      ),
    );
  }

  /// Moves the session onto [profile] after [added] were imported, so the
  /// user lands on the profile they asked for with all its wallets in view.
  ///
  /// When the active Profile already links one of the addresses it is this
  /// profile, and the session stays where it is: only its wallet list is
  /// re-read, so the addresses just added stop showing as placeholders. If the
  /// profile cannot be resolved (offline, lookup failure) the session moves to
  /// the first added wallet's account instead, as a single watch address does.
  Future<void> activate(
    ImportableProfile profile,
    List<WalletInfo> added,
  ) async {
    if (_session.activeProfileContainsAnyAddress(profile.addresses)) {
      await _session.refreshActiveProfile();
      return;
    }

    try {
      final wallets = await _walletRepo.getAllWallets();
      await _profileLookup.bulkLookup(wallets.map((w) => w.address).toList());
      final response = _profileLookup.lastResponse;
      if (response != null) {
        final (groups, _) = _profileLookup.buildProfileGroups(
          wallets,
          response,
        );
        final wanted = profile.username.toLowerCase();
        final group = groups.firstWhereOrNull(
          (g) => g.username?.toLowerCase() == wanted,
        );
        if (group != null) {
          await _session.switchToProfile(group);
          return;
        }
      }
    } on Object catch (e) {
      AppLogger.warn(_tag, 'profile switch failed: ${e.runtimeType}');
    }

    // Solana first: it is the chain most of the app reads by default.
    final fallback =
        added.firstWhereOrNull((w) => w.chainEnum == Chain.solana) ??
        added.firstOrNull;
    if (fallback != null) await _session.switchToWallet(fallback.id);
  }
}
