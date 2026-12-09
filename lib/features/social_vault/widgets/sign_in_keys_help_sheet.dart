import 'package:flutter/material.dart';

import '../../../shared/theme/mallow_theme.dart';
import '../../../shared/utils/social_wallet_copy.dart';
import '../../../shared/widgets/mallow_button.dart';
import '../../../shared/widgets/mallow_sheet.dart';
import '../../../shared/widgets/mallow_svg_icon.dart';
import '../../../shared/widgets/sheet_drag_handle.dart';

/// The first sentence of the sheet, and what the Sign-in keys screen says
/// beside the link that opens it.
const signInKeysHelpTitle = 'How sign-in keys work';

/// What a passkey does that a device backup cannot: open the wallet on the
/// web.
const passkeyHelp =
    'Opens your wallet on the web and wherever the passkey is saved.';

/// What a device backup key can and cannot do, said plainly: it is not a
/// general-purpose backup.
///
/// [paused] (Android): the phone has no screen lock, so its key is out of
/// the backup — and the text says that instead of describing a backup the
/// key is not in.
String deviceBackupHelp({required bool ios, bool paused = false}) => ios
    ? 'Kept in iCloud Keychain. Reopens your wallet after a reinstall, and '
          'on your other Apple devices while iCloud Keychain is on. Never '
          'on the web.'
    : paused
    ? backupPausedMessage
    : 'Kept in Google’s backup of this phone. Google restores it only '
          'while setting up a new Android phone from that backup. Never on '
          'the web.';

/// Removing a key does not take a lost device's access away, and what does.
///
/// On iOS the entries live in iCloud Keychain, which every device signed in
/// to the Apple ID reads — so they are not one key per device, whatever
/// their labels say. Removing the device from the Apple ID is what stops it.
String lostDeviceHelp({required bool ios}) => ios
    ? 'Removing a key here does not lock it out: every device on the same '
          'Apple ID can read these keys. Remove the device from your Apple '
          'ID, or move your funds to a new wallet.'
    : 'Removing a key here does not lock it out: a device that already '
          'opened this wallet keeps its keys. Move your funds to a new '
          'wallet.';

/// The one loss no sign-in key covers.
const lostAccountHelp =
    'Only the recovery phrase brings the wallet back. Save it from Show '
    'secrets.';

/// "How sign-in keys work": everything the Sign-in keys screen does not say
/// in its rows, as four short points. Opened from the link under the keys.
Future<void> showSignInKeysHelpSheet(
  BuildContext context, {
  required bool ios,
  bool paused = false,
}) => showMallowSheet<void>(
  context: context,
  isScrollControlled: true,
  builder: (_) => _SignInKeysHelpSheet(ios: ios, paused: paused),
);

class _SignInKeysHelpSheet extends StatelessWidget {
  const _SignInKeysHelpSheet({required this.ios, required this.paused});

  final bool ios;
  final bool paused;

  @override
  Widget build(BuildContext context) {
    final colors = context.mallowColors;
    return Container(
      decoration: BoxDecoration(
        color: colors.bgSurface,
        borderRadius: const BorderRadius.vertical(
          top: Radius.circular(MallowTheme.popupRadius),
        ),
      ),
      child: Padding(
        padding: EdgeInsets.only(bottom: sheetBottomInset(context)),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            const SheetDragHandle(),
            Flexible(
              child: SingleChildScrollView(
                padding: const EdgeInsets.fromLTRB(
                  MallowTheme.spacing20,
                  MallowTheme.spacingSm,
                  MallowTheme.spacing20,
                  MallowTheme.spacingLg,
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text(
                      signInKeysHelpTitle,
                      style: MallowTheme.editorialSection.copyWith(
                        color: colors.textPrimary,
                      ),
                    ),
                    const SizedBox(height: MallowTheme.spacingSm),
                    Text(
                      'Your wallet opens with your Google or Apple sign-in '
                      'plus one key. mallow keeps only an encrypted copy it '
                      'cannot open.',
                      style: MallowTheme.uiMeta.copyWith(
                        color: colors.textSecondary,
                        height: 1.45,
                      ),
                    ),
                    const SizedBox(height: MallowTheme.spacingLg),
                    const _Point(
                      icon: 'assets/icons/key.svg',
                      title: 'Passkey',
                      body: passkeyHelp,
                    ),
                    _Point(
                      icon: 'assets/icons/shield.svg',
                      title: 'Device backup',
                      body: deviceBackupHelp(ios: ios, paused: paused),
                    ),
                    _Point(
                      icon: 'assets/icons/shield_alert.svg',
                      iconColor: colors.warning,
                      title: 'Lost a device?',
                      body: lostDeviceHelp(ios: ios),
                    ),
                    const _Point(
                      icon: 'assets/icons/notes.svg',
                      title: 'Lost your Google or Apple account?',
                      body: lostAccountHelp,
                      last: true,
                    ),
                  ],
                ),
              ),
            ),
            Padding(
              padding: const EdgeInsets.symmetric(
                horizontal: MallowTheme.spacing20,
              ),
              child: MallowButton(
                label: 'Got it',
                isFullWidth: true,
                onPressed: () => Navigator.of(context).pop(),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _Point extends StatelessWidget {
  const _Point({
    required this.icon,
    required this.title,
    required this.body,
    this.iconColor,
    this.last = false,
  });

  final String icon;
  final String title;
  final String body;
  final Color? iconColor;
  final bool last;

  @override
  Widget build(BuildContext context) {
    final colors = context.mallowColors;
    return Padding(
      padding: EdgeInsets.only(bottom: last ? 0 : MallowTheme.spacing20),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          MallowSvgIcon(
            icon,
            width: 22,
            height: 22,
            color: iconColor ?? colors.textPrimary,
          ),
          const SizedBox(width: 14),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  title,
                  style: MallowTheme.uiBody.copyWith(color: colors.textPrimary),
                ),
                const SizedBox(height: 3),
                Text(
                  body,
                  style: MallowTheme.uiMeta.copyWith(
                    color: colors.textSecondary,
                    height: 1.45,
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}
