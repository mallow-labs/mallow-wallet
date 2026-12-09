import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../theme/mallow_theme.dart';
import 'mallow_svg_icon.dart';

/// What an image tile shows when its image could not be loaded: the mallow
/// mark, faded into the tile, the same stand-in the webapp uses.
///
/// The mark is a quarter of the tile's [logicalSize], never smaller than
/// [minLogoSize] and never larger than 80 dp, and it never takes more than
/// 60% of the tile's shorter side. The size comes from the numbers the caller
/// already knows rather than a `LayoutBuilder`, because some image tiles sit
/// inside an `IntrinsicHeight`, which a `LayoutBuilder` cannot answer.
class ImageFallbackLogo extends StatelessWidget {
  const ImageFallbackLogo({
    required this.logicalSize,
    super.key,
    this.width,
    this.height,
    this.minLogoSize = 24,
    this.borderRadius,
    this.backgroundColor,
    this.logoColor,
  });

  /// The largest rendered dimension of the tile, in dp.
  final double logicalSize;

  final double? width;
  final double? height;

  /// The smallest width the mark may have, so a small thumbnail still shows
  /// a recognisable mark.
  final double minLogoSize;

  final BorderRadius? borderRadius;

  /// Optional override for the tile fill. Defaults to [MallowColors.divider].
  final Color? backgroundColor;

  /// Optional override for the faded mallow mark tint. Defaults to
  /// [MallowColors.textPrimary] at 15% (dark) / 20% (light).
  final Color? logoColor;

  /// The webapp's cap on the mark's width.
  static const double maxLogoSize = 80;

  static const String asset = 'assets/icons/mallow_icon.svg';

  double get _logoSize {
    final sides = [
      logicalSize,
      ?width,
      ?height,
    ].where((s) => s.isFinite && s > 0);
    final shortest = sides.isEmpty ? logicalSize : sides.reduce(math.min);
    final preferred = math.max(logicalSize * 0.25, minLogoSize);
    return math.min(math.min(preferred, maxLogoSize), shortest * 0.6);
  }

  @override
  Widget build(BuildContext context) {
    final bg = backgroundColor ?? context.mallowColors.divider;
    final markColor =
        logoColor ??
        context.mallowColors.textPrimary.withValues(
          alpha: Theme.of(context).brightness == Brightness.dark ? 0.15 : 0.2,
        );
    final size = _logoSize;
    return Container(
      width: width,
      height: height,
      decoration: BoxDecoration(color: bg, borderRadius: borderRadius),
      alignment: Alignment.center,
      child: MallowSvgIcon(asset, width: size, height: size, color: markColor),
    );
  }
}
