import 'package:flutter/material.dart';

import '../../../shared/theme/mallow_theme.dart';
import '../../../shared/widgets/loading_indicator.dart';
import 'all_art_skeleton.dart';

/// Skeleton placeholder for list view art group tiles.
class ArtGroupTileSkeleton extends StatelessWidget {
  const ArtGroupTileSkeleton({super.key});

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: MallowTheme.spacing20),
      child: Row(
        children: [
          // Mosaic thumbnail skeleton
          ImageShimmerGrid(
            width: 60,
            height: 60,
            borderRadius: BorderRadius.circular(MallowTheme.radiusPrimary),
          ),
          const SizedBox(width: MallowTheme.spacingMd),
          // Text content skeleton
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                // Name placeholder
                ShimmerBox(
                  width: 120,
                  height: 18,
                  borderRadius: BorderRadius.circular(4),
                ),
                const SizedBox(height: MallowTheme.spacingXs),
                // Subtitle placeholder
                ShimmerBox(
                  width: 80,
                  height: 14,
                  borderRadius: BorderRadius.circular(4),
                ),
              ],
            ),
          ),
          // Count badge skeleton
          ShimmerBox(
            width: 32,
            height: 24,
            borderRadius: BorderRadius.circular(MallowTheme.radiusPrimary),
          ),
        ],
      ),
    );
  }
}

/// Skeleton placeholder for grid view art group tiles.
class ArtGroupGridTileSkeleton extends StatelessWidget {
  const ArtGroupGridTileSkeleton({super.key});

  @override
  Widget build(BuildContext context) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        // Square thumbnail skeleton
        AspectRatio(
          aspectRatio: 1,
          child: ImageShimmerGrid(
            borderRadius: BorderRadius.circular(MallowTheme.radiusPrimary),
          ),
        ),
        const SizedBox(height: MallowTheme.spacingMd),
        // Name placeholder
        ShimmerBox(
          width: 100,
          height: 18,
          borderRadius: BorderRadius.circular(4),
        ),
        const SizedBox(height: MallowTheme.spacingXs),
        // Subtitle placeholder
        ShimmerBox(
          width: 60,
          height: 14,
          borderRadius: BorderRadius.circular(4),
        ),
      ],
    );
  }
}

/// A screenful of list-view group placeholders, as a sliver.
class PortfolioSkeletonList extends StatelessWidget {
  const PortfolioSkeletonList({super.key});

  @override
  Widget build(BuildContext context) {
    // A 60 px tile plus the divider and its padding.
    const rowHeight = 60 + 2 * MallowTheme.spacingMd + 1;
    final itemCount = (MediaQuery.sizeOf(context).height / rowHeight).ceil();

    return SliverList(
      delegate: SliverChildBuilderDelegate((context, index) {
        // Alternating items and dividers
        final itemIndex = index ~/ 2;
        final isDivider = index.isOdd;

        if (isDivider) {
          return Padding(
            padding: const EdgeInsets.symmetric(
              horizontal: MallowTheme.spacing20,
              vertical: MallowTheme.spacingMd,
            ),
            child: Divider(height: 1, color: context.mallowColors.dividerLight),
          );
        }

        if (itemIndex >= itemCount) return null;
        return const ArtGroupTileSkeleton();
      }, childCount: itemCount * 2 - 1),
    );
  }
}

/// A screenful of grid-view group placeholders, as a sliver.
class PortfolioSkeletonGrid extends StatelessWidget {
  const PortfolioSkeletonGrid({super.key});

  @override
  Widget build(BuildContext context) {
    return SliverPadding(
      padding: const EdgeInsets.symmetric(horizontal: MallowTheme.spacing20),
      sliver: SliverGrid(
        gridDelegate: const SliverGridDelegateWithFixedCrossAxisCount(
          crossAxisCount: 2,
          mainAxisSpacing: 40,
          crossAxisSpacing: 12,
          childAspectRatio: 170.5 / 223.5,
        ),
        delegate: SliverChildBuilderDelegate(
          (context, index) => const ArtGroupGridTileSkeleton(),
          childCount: loadingGridTileCount(context, loaded: 0),
        ),
      ),
    );
  }
}
