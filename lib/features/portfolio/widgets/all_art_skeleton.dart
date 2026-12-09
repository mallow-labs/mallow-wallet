import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../../../shared/theme/mallow_theme.dart';
import '../../../shared/widgets/loading_indicator.dart';

/// Loading tiles for the artwork layouts. Each one puts the image shimmer
/// exactly where the loaded tile puts its own while the image downloads, so
/// nothing on screen moves when the artworks arrive. The masonry layout has no
/// text and needs no tile of its own: see `AllArtMasonry`.

/// Loading tiles for a 2-column grid of square thumbnails with captions: enough
/// to fill the screen when nothing is [loaded] yet, otherwise two rows on top of
/// whatever completes the last one.
int loadingGridTileCount(BuildContext context, {required int loaded}) {
  if (loaded > 0) return 4 + loaded % 2;
  final screen = MediaQuery.sizeOf(context);
  final tileWidth = (screen.width - 2 * MallowTheme.spacing20 - 12) / 2;
  final rowHeight = math.max(0, tileWidth) / (170.5 / 224) + 40;
  return (screen.height / rowHeight).ceil() * 2;
}

/// Loading cards for the detail layout: enough to fill the screen when nothing
/// is [loaded] yet, otherwise two.
int loadingDetailCardCount(BuildContext context, {required int loaded}) {
  if (loaded > 0) return 2;
  final screen = MediaQuery.sizeOf(context);
  // The square alone, without the text under it: rounds the count up.
  final cardHeight = math.max(
    100,
    screen.width - 2 * MallowTheme.spacing20 + MallowTheme.spacingLg,
  );
  return (screen.height / cardHeight).ceil();
}

/// Square thumbnail, title and artist, matching an `AllArtGrid` tile.
class ArtworkGridTileSkeleton extends StatelessWidget {
  const ArtworkGridTileSkeleton({super.key, this.showArtist = true});

  final bool showArtist;

  @override
  Widget build(BuildContext context) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        AspectRatio(
          aspectRatio: 1,
          child: ImageShimmerGrid(
            borderRadius: BorderRadius.circular(MallowTheme.radiusPrimary),
          ),
        ),
        const SizedBox(height: MallowTheme.spacingMd),
        ShimmerBox(
          width: 120,
          height: 18,
          borderRadius: BorderRadius.circular(4),
        ),
        if (showArtist) ...[
          const SizedBox(height: MallowTheme.spacingXs),
          ShimmerBox(
            width: 80,
            height: 14,
            borderRadius: BorderRadius.circular(4),
          ),
        ],
      ],
    );
  }
}

/// Framed square image, then edition, title, creator and price, matching an
/// `AllArtDetail` card.
class ArtworkDetailCardSkeleton extends StatelessWidget {
  const ArtworkDetailCardSkeleton({super.key});

  @override
  Widget build(BuildContext context) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        AspectRatio(
          aspectRatio: 1,
          child: Container(
            padding: const EdgeInsets.all(MallowTheme.spacing20),
            decoration: BoxDecoration(
              color: context.mallowColors.bgSurface,
              borderRadius: BorderRadius.circular(MallowTheme.radiusPrimary),
            ),
            child: const ImageShimmerGrid(),
          ),
        ),
        const SizedBox(height: MallowTheme.spacing12),
        // Edition / listing status line
        ShimmerBox(
          width: 100,
          height: 14,
          borderRadius: BorderRadius.circular(4),
        ),
        const SizedBox(height: 6),
        // Title
        ShimmerBox(
          width: 180,
          height: 20,
          borderRadius: BorderRadius.circular(4),
        ),
        const SizedBox(height: 6),
        // Creator
        ShimmerBox(
          width: 110,
          height: 14,
          borderRadius: BorderRadius.circular(4),
        ),
        const SizedBox(height: MallowTheme.spacing12),
        // Price
        ShimmerBox(
          width: 70,
          height: 16,
          borderRadius: BorderRadius.circular(4),
        ),
      ],
    );
  }
}
