import 'package:flutter/material.dart';

import '../../../shared/theme/mallow_theme.dart';
import '../../../shared/widgets/mallow_svg_icon.dart';

/// What both view-only imports say about signing, after their own first
/// sentence. One constant so the two screens cannot drift apart.
const String kViewOnlyNotice =
    'Watched wallets are view-only: to sign transactions, import the '
    "wallet's recovery phrase or private key.";

/// The icon and the explanation above the input on the view-only import
/// screens (watch address, import mallow profile).
///
/// One widget so the two screens keep the same rhythm: the icon centred, a
/// clear gap under it, then the explanation left-aligned and close to the
/// field it describes. Ends with the gap above that field.
class WatchImportIntro extends StatelessWidget {
  const WatchImportIntro({
    required this.icon,
    required this.text,
    this.iconColor,
    super.key,
  });

  /// Asset path of the SVG shown above the explanation.
  final String icon;

  /// What to enter, and what the import does.
  final String text;

  /// Defaults to the secondary text colour.
  final Color? iconColor;

  /// Largest side of the icon.
  static const double iconSize = 72;

  @override
  Widget build(BuildContext context) {
    final colors = context.mallowColors;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Center(
          child: MallowSvgIcon(
            icon,
            width: iconSize,
            height: iconSize,
            color: iconColor ?? colors.textSecondary,
          ),
        ),
        const SizedBox(height: MallowTheme.spacingLg),
        Text(
          text,
          textAlign: TextAlign.start,
          style: MallowTheme.uiMeta.copyWith(color: colors.textSecondary),
        ),
        const SizedBox(height: MallowTheme.spacing12),
      ],
    );
  }
}
