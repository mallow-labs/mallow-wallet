import 'package:flutter/material.dart';

import '../../../core/utils/address_format.dart';
import '../../../shared/theme/mallow_theme.dart';
import '../../../shared/utils/chain.dart';
import '../../../shared/widgets/confirm_sheet.dart';
import '../../../shared/widgets/mallow_svg_icon.dart';
import '../../../shared/widgets/tappable.dart';
import '../../browser/widgets/browser_settings_rows.dart';
import '../../browser/widgets/browser_site_tile.dart';
import '../../settings/widgets/settings_page_scaffold.dart';
import '../services/signing_link_service.dart';

/// Browser settings' Connected apps screen: the other apps on this device
/// that connected by link, and a way to end each connection.
class ConnectedAppsScreen extends StatelessWidget {
  const ConnectedAppsScreen({required this.service, super.key});
  final SigningLinkService service;

  Future<void> _disconnect(
    BuildContext context,
    SigningLinkSessionView session,
  ) async {
    final confirmed = await showConfirmSheet(
      context,
      title: 'Disconnect ${session.origin.host}?',
      message:
          'The app can no longer ask this wallet for signatures and must '
          'ask to connect again.',
      confirmLabel: 'Disconnect',
      destructive: true,
    );
    if (confirmed != true) return;
    try {
      await service.disconnect(session.id);
    } catch (_) {
      // The connection is refused on this device regardless.
    }
  }

  @override
  Widget build(BuildContext context) {
    return SettingsPageScaffold(
      title: 'Connected apps',
      onBack: () => Navigator.of(context).maybePop(),
      child: ListView(
        padding: const EdgeInsets.fromLTRB(20, 20, 20, 40),
        children: [
          const BrowserSettingsCaption(
            'Other apps on this device, and websites in other browsers, can '
            'ask mallow by link to connect and to sign. Each names itself, '
            'and mallow cannot verify the name. Every signature still '
            'requires approval.',
          ),
          const SizedBox(height: MallowTheme.spacingLg),
          ValueListenableBuilder<List<SigningLinkSessionView>>(
            valueListenable: service.sessions,
            builder: (context, sessions, _) => sessions.isEmpty
                ? const BrowserSettingsPlaceholder('No connected apps')
                : Column(
                    children: [
                      for (final session in sessions)
                        _SessionRow(
                          session: session,
                          onDisconnect: () => _disconnect(context, session),
                        ),
                    ],
                  ),
          ),
        ],
      ),
    );
  }
}

class _SessionRow extends StatelessWidget {
  const _SessionRow({required this.session, required this.onDisconnect});
  final SigningLinkSessionView session;
  final VoidCallback onDisconnect;

  @override
  Widget build(BuildContext context) {
    final colors = context.mallowColors;
    final host = session.origin.host;
    return ConstrainedBox(
      constraints: const BoxConstraints(minHeight: 56),
      child: Row(
        children: [
          BrowserSiteTile(host: host, size: 36),
          const SizedBox(width: MallowTheme.spacingMd),
          Expanded(
            child: MergeSemantics(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    host,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: MallowTheme.uiBody.copyWith(
                      color: colors.textPrimary,
                    ),
                  ),
                  const SizedBox(height: 2),
                  Text(
                    '${truncateAddress(session.address, lead: 4, trail: 4)}'
                    ' · ${caip2NetworkLabel(session.chain)}',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: MallowTheme.uiMeta.copyWith(
                      color: colors.textSecondary,
                    ),
                  ),
                ],
              ),
            ),
          ),
          Tappable(
            onTap: onDisconnect,
            semanticLabel: 'Disconnect $host',
            child: SizedBox.square(
              dimension: 44,
              child: Center(
                child: MallowSvgIcon(
                  'assets/icons/close.svg',
                  width: 20,
                  height: 20,
                  color: colors.textSecondary,
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }
}
