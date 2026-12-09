import 'dart:async';

import 'package:flutter/material.dart';
import 'package:go_router/go_router.dart';

import '../../../core/analytics/analytics_events.dart';
import '../../../core/analytics/analytics_service.dart';
import '../../../core/crypto/ens_resolver.dart';
import '../../../core/crypto/solana_name_resolver.dart';
import '../../../core/models/account.dart';
import '../../../core/router/app_router.dart';
import '../../../core/router/auth_state_notifier.dart';
import '../../../core/session/session_manager.dart';
import '../../../core/services/wallet_repository.dart';
import '../../../di.dart';
import '../../home/widgets/drawer_signal.dart';
import '../../../shared/theme/mallow_theme.dart';
import '../../../shared/utils/chain.dart' show Chain;
import '../../../shared/widgets/app_snack_bar.dart';
import '../../../shared/widgets/loading_indicator.dart';
import '../../../shared/widgets/mallow_button.dart';
import '../../../shared/widgets/mallow_header.dart';
import '../../../shared/widgets/mallow_pill_field.dart';
import '../services/watchable_address.dart';
import '../widgets/watch_import_intro.dart';

export '../services/watchable_address.dart' show isWatchableAddress;

/// The explanation above the address field.
const String kWatchAddressIntro =
    'Enter the wallet you want to watch. $kViewOnlyNotice';

/// Screen for adding a view-only (watch) wallet.
///
/// Supports entering a Solana or Ethereum address, or a `.sns`/`.sol`/`.skr`/
/// `.eth` domain.
class WatchAddressScreen extends StatefulWidget {
  const WatchAddressScreen({required this.accountId, super.key});

  final String accountId;

  @override
  State<WatchAddressScreen> createState() => _WatchAddressScreenState();
}

class _WatchAddressScreenState extends State<WatchAddressScreen> {
  final _controller = TextEditingController();
  Timer? _debounce;
  bool _isLoading = false;
  bool _isResolving = false;
  String? _resolvedAddress;
  String? _error;

  @override
  void dispose() {
    _debounce?.cancel();
    _controller.dispose();
    super.dispose();
  }

  void _onInputChanged(String value) {
    _debounce?.cancel();
    setState(() {
      _error = null;
      _resolvedAddress = null;
      _isResolving = false;
    });

    final trimmed = value.trim();
    if (!_isDomain(trimmed)) return;

    setState(() => _isResolving = true);
    _debounce = Timer(const Duration(milliseconds: 500), () async {
      // Re-check in case text changed during the delay
      if (_controller.text.trim() != trimmed) return;

      final resolved = await _resolveDomain(trimmed);
      if (!mounted || _controller.text.trim() != trimmed) return;

      setState(() {
        _isResolving = false;
        if (resolved != null) {
          _resolvedAddress = resolved;
        } else {
          _error = 'Could not resolve domain';
        }
      });
    });
  }

  /// True when the input is a resolvable name (Solana or `.eth`) rather than a
  /// raw address.
  bool _isDomain(String input) =>
      SolanaNameResolver.isDomain(input) || EnsResolver.isEthDomain(input);

  /// Resolve a Solana or `.eth` domain to its address, or null if unresolvable.
  Future<String?> _resolveDomain(String input) async {
    if (SolanaNameResolver.isDomain(input)) {
      return SolanaNameResolver.resolve(input);
    }
    if (EnsResolver.isEthDomain(input)) return EnsResolver.resolve(input);
    return null;
  }

  bool get _canContinue => _controller.text.trim().isNotEmpty && !_isLoading;

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: context.mallowColors.bgPrimary,
      body: SafeArea(
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 20),
          child: Column(
            children: [
              const SizedBox(height: 8),
              const MallowHeader(title: 'Watch address'),
              const SizedBox(height: 32),
              const WatchImportIntro(
                icon: 'assets/icons/watch.svg',
                text: kWatchAddressIntro,
              ),
              MallowPillField(
                controller: _controller,
                hintText: 'Address or .sns/.skr/.eth domain',
                errorText: _error,
                autocorrect: false,
                enableSuggestions: false,
                onChanged: _onInputChanged,
              ),
              if (_isResolving) ...[
                const SizedBox(height: MallowTheme.spacingSm),
                Row(
                  children: [
                    MallowLoader(
                      size: 12,
                      color: context.mallowColors.textSecondary,
                    ),
                    const SizedBox(width: 8),
                    Text(
                      'Resolving...',
                      style: MallowTheme.uiCaption.copyWith(
                        color: context.mallowColors.textSecondary,
                      ),
                    ),
                  ],
                ),
              ] else if (_resolvedAddress != null) ...[
                const SizedBox(height: MallowTheme.spacingSm),
                Align(
                  alignment: Alignment.centerLeft,
                  child: Text(
                    _resolvedAddress!,
                    style: MallowTheme.uiCaption.copyWith(
                      color: context.mallowColors.textSecondary,
                    ),
                  ),
                ),
              ],
              const Spacer(),
              MallowButton(
                label: _isLoading ? 'Resolving...' : 'Continue',
                onPressed: _canContinue ? _onContinue : null,
                isFullWidth: true,
                enabled: _canContinue,
                isLoading: _isLoading,
              ),
              const SizedBox(height: 32),
            ],
          ),
        ),
      ),
    );
  }

  /// Records the import, so a first run that starts with a watch address
  /// still shows in the onboarding funnel. Guarded on registration so widget
  /// tests need no analytics service.
  void _trackImported(Chain chain) {
    if (!sl.isRegistered<AnalyticsService>()) return;
    unawaited(
      sl<AnalyticsService>().track(
        AnalyticsEvent.walletImported,
        properties: {
          AnalyticsProp.chain: AnalyticsChain.fromChain(chain).wire,
          AnalyticsProp.method: 'watch_address',
        },
      ),
    );
  }

  Future<void> _onContinue() async {
    final input = _controller.text.trim();
    if (input.isEmpty) return;

    setState(() {
      _isLoading = true;
      _error = null;
    });

    try {
      String address;

      if (_isDomain(input)) {
        // Use already-resolved address if available, otherwise resolve now
        final resolved = _resolvedAddress ?? await _resolveDomain(input);
        if (resolved == null) {
          setState(() {
            _error = 'Could not resolve domain';
            _isLoading = false;
          });
          return;
        }
        address = resolved;
      } else {
        if (!isWatchableAddress(input)) {
          setState(() {
            _error = 'Invalid address';
            _isLoading = false;
          });
          return;
        }
        address = input;
      }

      final repo = sl<WalletRepository>();

      final wallets = await repo.getAllWallets();
      final watchCount = wallets
          .where((w) => w.walletType == WalletType.viewOnly)
          .length;
      final name = 'Watch wallet ${watchCount + 1}';
      WalletInfo wallet;
      var backupFailed = false;
      try {
        wallet = await repo.addViewOnlyWallet(address, name);
      } on GraphSyncException {
        // A view-only add throws this only after its row is written (a
        // duplicate is refused as a duplicate), and a watch wallet holds no
        // key, so it is added: carry on as added and say the backup lags. The
        // switch below (when it runs) syncs the graph again, and any later
        // sync rebuilds it from the rows.
        final added = await repo.getWalletByAddress(address);
        if (added == null || added.walletType != WalletType.viewOnly) {
          rethrow;
        }
        wallet = added;
        backupFailed = true;
      }

      // Take the new account along — not just the wallet — so the drawer/home
      // header shows "Account NN" + dicebear avatar (matching mnemonic/ledger
      // import) instead of falling back to the "Watch wallet 1" local label.
      // Skip the switch when the active Profile already links this address, so
      // the user stays on their Profile rather than jumping to the new account.
      final session = sl<SessionManager>();
      if (!session.activeProfileContainsAnyAddress([wallet.address])) {
        await session.switchToWallet(wallet.id);
      }

      _trackImported(wallet.chainEnum);

      // As the first wallet on the device (reached from the welcome screen's
      // "More options"), a watch wallet continues into the app-lock setup like
      // every other first import. When the address belongs to a mallow
      // profile, the session starts on that profile rather than on the
      // watch wallet's own account.
      final authNotifier = sl<AuthStateNotifier>();
      final isFirstImport = !authNotifier.hasCompletedOnboarding;
      if (isFirstImport) await session.adoptImportedProfile();

      if (!mounted) return;
      if (isFirstImport) {
        authNotifier.onWalletCreated();
        context.go(AppRoutes.biometricSetup);
        return;
      }
      if (backupFailed) {
        AppSnackBar.show(
          context,
          'Watch wallet added. Its recovery data will be updated the next '
          'time your wallets change.',
        );
      } else {
        AppSnackBar.show(context, 'Watch wallet added');
      }
      DrawerSignal.showAccountsOnNextOpen = true;
      context.go(AppRoutes.home);
    } on GraphSyncException {
      // Reached only when the row the add wrote cannot be read back. The
      // exception's own text carries the raw platform error, so it gets
      // fixed copy rather than the catch-all's `$e`.
      if (mounted) {
        setState(() {
          _error = 'Could not update recovery data. Please try again.';
          _isLoading = false;
        });
      }
    } catch (e) {
      if (mounted) {
        setState(() {
          _error = 'Failed to add wallet: $e';
          _isLoading = false;
        });
      }
    }
  }
}
