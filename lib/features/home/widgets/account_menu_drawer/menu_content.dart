part of '../account_menu_drawer.dart';

class _MenuContent extends StatelessWidget {
  const _MenuContent({this.currentAddress, this.onClose});

  final String? currentAddress;
  final VoidCallback? onClose;

  @override
  Widget build(BuildContext context) {
    return BlocBuilder<WalletDrawerBloc, WalletDrawerState>(
      builder: (context, drawerState) {
        final isViewOnly = _isActiveWalletViewOnly(drawerState);

        const padding = EdgeInsets.only(
          left: 12,
          right: 12,
          top: 20,
          bottom: 32,
        );
        // The footer sits at the bottom while everything fits. On a short
        // screen, or with the keyboard still up, the menu scrolls instead.
        return LayoutBuilder(
          builder: (context, constraints) => SingleChildScrollView(
            padding: padding,
            child: ConstrainedBox(
              constraints: BoxConstraints(
                minHeight: math.max(
                  0,
                  constraints.maxHeight - padding.vertical,
                ),
              ),
              child: Column(
                mainAxisAlignment: MainAxisAlignment.spaceBetween,
                children: [
                  // Top menu items
                  Column(
                    children: [
                      MenuRow(
                        icon: 'assets/icons/plus.svg',
                        label: 'Add wallet',
                        iconSize: 20,
                        onTap: () => context.push(AppRoutes.addWalletGlobal),
                      ),
                      const SizedBox(height: 8),
                      _NotificationMenuRow(
                        // Notifications is a Profile-only feature: in Account mode
                        // this surfaces the "profile required" sheet.
                        onTap: () async {
                          if (!await requireProfile(context)) return;
                          if (!context.mounted) return;
                          await context.push(AppRoutes.notifications);
                          // The screen acknowledges the feed on open; re-read so
                          // the dot is gone when the drawer comes back.
                          await sl<NotificationsRepository>()
                              .refreshUnreadCount();
                        },
                        disabled: isViewOnly,
                      ),
                      const SizedBox(height: 8),
                      MenuRow(
                        icon: 'assets/icons/dollar_chat.svg',
                        label: 'Offers',
                        // Offers is available to Accounts and Profiles alike (not
                        // gated).
                        onTap: () => context.push(AppRoutes.offers),
                      ),
                      const SizedBox(height: 8),
                      MenuRow(
                        icon: 'assets/icons/profile.svg',
                        label: 'Profile',
                        onTap: () async {
                          // Viewing a profile needs a Profile session; an Account
                          // gets the "profile required" sheet instead.
                          if (!await requireProfile(context)) return;
                          if (!context.mounted) return;
                          onClose?.call();
                          if (currentAddress != null) {
                            await context.push(
                              AppRoutes.profilePath(currentAddress!),
                            );
                          }
                        },
                      ),
                      const SizedBox(height: 8),
                      MenuRow(
                        icon: 'assets/icons/followers.svg',
                        label: 'Followers',
                        // Followers is a Profile-only feature: in Account mode this
                        // surfaces the "profile required" sheet instead of a dead
                        // tap.
                        onTap: () async {
                          if (!await requireProfile(context)) return;
                          if (!context.mounted) return;
                          final address = currentAddress;
                          if (address == null) return;
                          onClose?.call();
                          // SessionManager already holds the active profile's full
                          // linked address set in memory, so we can navigate
                          // immediately instead of blocking on a network lookup.
                          final sessionAddresses = sl<SessionManager>()
                              .sessionAddresses
                              .toList();
                          final addresses = sessionAddresses.isNotEmpty
                              ? sessionAddresses
                              : [address];
                          context.goToFollowers(address, addresses: addresses);
                        },
                      ),
                      const SizedBox(height: 8),
                      MenuRow(
                        icon: 'assets/icons/qr.svg',
                        label: 'Scan QR Code',
                        iconSize: 20,
                        onTap: () => scanQrCode(context),
                      ),
                      const SizedBox(height: 8),
                      MenuRow(
                        icon: 'assets/icons/settings.svg',
                        label: 'Settings',
                        onTap: () => context.push(AppRoutes.settings),
                      ),
                      // An optional feature's row, when one is registered. It
                      // brings its own top spacing, so an empty slot adds none.
                      FeatureSlotView(
                        slot: sl<FeatureSlots>().accountMenuRow,
                        onClose: onClose,
                      ),
                    ],
                  ),
                  // Bottom section
                  _BottomSection(),
                ],
              ),
            ),
          ),
        );
      },
    );
  }

  bool _isActiveWalletViewOnly(WalletDrawerState state) {
    return state.maybeWhen(
      loaded: (profileGroups, anonGroup, activeWalletId, _, _, _) {
        if (activeWalletId == null) return false;
        for (final group in [...profileGroups, anonGroup]) {
          for (final w in group.wallets) {
            if (w.id == activeWalletId) {
              return w.walletType == WalletType.viewOnly;
            }
          }
        }
        return false;
      },
      offline: (wallets, activeWalletId, _) {
        if (activeWalletId == null) return false;
        for (final w in wallets) {
          if (w.id == activeWalletId) {
            return w.walletType == WalletType.viewOnly;
          }
        }
        return false;
      },
      orElse: () => false,
    );
  }
}
