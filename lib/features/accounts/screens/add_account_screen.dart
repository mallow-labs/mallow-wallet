import 'package:flutter/material.dart';
import 'package:go_router/go_router.dart';

import '../../../core/models/account.dart';
import '../../../core/router/app_router.dart';
import '../../../core/services/wallet_repository.dart';
import '../../../core/services/social_auth_service.dart';
import '../../../di.dart';
import '../../../shared/theme/mallow_theme.dart';
import '../../../shared/widgets/mallow_header.dart';
import '../../../shared/widgets/menu_row.dart';
import '../../onboarding/widgets/create_wallet_menu.dart';
import '../../seed_vault/widgets/seed_vault_entry.dart';
import 'hardware_wallet_chooser_screen.dart';

/// Full-screen menu for adding a new account.
///
/// Options:
/// - Create new account (new seed or social sign-in)
/// - Add from recovery phrase (only when existing phrases exist)
/// - Import recovery phrase
/// - Import private key
/// - Connect hardware wallet (the Ledger / Keystone chooser)
/// - Import from Seed Vault (only on a device that has one)
/// - Watch address
/// - Import mallow profile (a watch wallet per address the profile links)
///
/// With [isOnboarding] it is the welcome screen's "More options": the same
/// list for a device that holds no wallet yet. The two rows that make a new
/// wallet or need an existing phrase are left out, and every row opens a route
/// the no-wallet guard lets through.
class AddAccountScreen extends StatefulWidget {
  const AddAccountScreen({this.isOnboarding = false, super.key});

  /// True when opened from the welcome screen, before the first wallet exists.
  final bool isOnboarding;

  @override
  State<AddAccountScreen> createState() => _AddAccountScreenState();
}

class _AddAccountScreenState extends State<AddAccountScreen> {
  List<Account> _phraseAccounts = [];

  @override
  void initState() {
    super.initState();
    // A device with no wallet has no phrase to add from.
    if (!widget.isOnboarding) _loadPhraseAccounts();
  }

  Future<void> _loadPhraseAccounts() async {
    final all = await sl<WalletRepository>().getAccountViews();
    final withPhrase = all.where((a) => a.hasSeedPhrase).toList();
    if (!mounted) return;
    setState(() => _phraseAccounts = withPhrase);
  }

  void _onAddFromPhraseTap() {
    context.push(AppRoutes.selectPhraseForImport);
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: context.mallowColors.bgPrimary,
      body: SafeArea(
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 20),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              const SizedBox(height: 8),
              MallowHeader(
                title: widget.isOnboarding ? 'Import wallet' : 'Add account',
              ),
              const SizedBox(height: 32),
              // Menu rows
              if (!widget.isOnboarding) ...[
                MenuRow(
                  icon: 'assets/icons/plus_padded.svg',
                  label: 'Create new account',
                  onTap: () => _showCreateAccountMenu(context),
                ),
                if (_phraseAccounts.isNotEmpty) ...[
                  const SizedBox(height: 8),
                  MenuRow(
                    icon: 'assets/icons/notes.svg',
                    label: 'Import wallets from recovery phrase',
                    onTap: _onAddFromPhraseTap,
                  ),
                ],
                const SizedBox(height: 8),
              ],
              MenuRow(
                icon: 'assets/icons/notes.svg',
                label: 'Import recovery phrase',
                onTap: () {
                  // The first phrase goes through the onboarding import, which
                  // stores it and continues into the app-lock setup.
                  context.push(
                    widget.isOnboarding
                        ? AppRoutes.importWallet
                        : AppRoutes.importAccountSeed,
                  );
                },
              ),
              const SizedBox(height: 8),
              MenuRow(
                icon: 'assets/icons/key.svg',
                label: 'Import private key',
                onTap: () {
                  context.push(
                    widget.isOnboarding
                        ? AppRoutes.importPrivateKeyGlobal
                        : AppRoutes.importPrivateKeyPath('new'),
                  );
                },
              ),
              const SizedBox(height: 8),
              MenuRow(
                icon: 'assets/icons/hardware_wallet.svg',
                label: 'Connect hardware wallet',
                onTap: () => openHardwareWalletImport(context),
              ),
              // Renders nothing unless this device actually has Seed Vault, so
              // a plain Android phone and iOS show no Seed Vault surface at all.
              SeedVaultEntry(
                builder: (context) => Padding(
                  padding: const EdgeInsets.only(top: 8),
                  child: MenuRow(
                    icon: 'assets/icons/shield_half.svg',
                    label: 'Import from Seed Vault',
                    onTap: () {
                      context.push(AppRoutes.seedVaultImport);
                    },
                  ),
                ),
              ),
              const SizedBox(height: 8),
              MenuRow(
                icon: 'assets/icons/watch.svg',
                label: 'Watch address',
                onTap: () {
                  context.push(
                    widget.isOnboarding
                        ? AppRoutes.watchAddressGlobal
                        : AppRoutes.watchAddressPath('new'),
                  );
                },
              ),
              const SizedBox(height: 8),
              MenuRow(
                icon: 'assets/icons/mallow_icon.svg',
                label: 'Import mallow profile',
                onTap: () {
                  context.push(AppRoutes.importProfileGlobal);
                },
              ),
            ],
          ),
        ),
      ),
    );
  }

  Future<void> _showCreateAccountMenu(BuildContext context) async {
    // The sheet shows a spinner while the social sign-in is in flight. The
    // result itself is handled by the top-level listener in `app.dart`, which
    // persists the wallet and navigates — so account creation survives the
    // OAuth round-trip even when this sheet/screen is torn down on resume.
    await CreateWalletMenu.show(
      context,
      onGoogleSignIn: () => sl<SocialAuthService>().signInWithGoogle(),
      onAppleSignIn: () => sl<SocialAuthService>().signInWithApple(),
      onRecoveryPhraseTap: () {
        Navigator.pop(context); // close bottom sheet
        context.push(AppRoutes.createAccountSeed);
      },
    );
  }
}
