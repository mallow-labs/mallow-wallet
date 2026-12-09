import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../../../core/utils/reduce_motion.dart';
import '../../../shared/theme/mallow_theme.dart';
import '../../../shared/widgets/loading_indicator.dart';
import '../../../shared/widgets/mallow_artwork_media.dart';
import '../services/portfolio_bloc.dart';
import 'hidden_artwork_badge.dart';
import 'mosaic_grid_delegate.dart';

/// A 3-column masonry grid for the "All art" tab.
///
/// Each item displays the artwork image at its native aspect ratio.
/// [onTap] is called with the artwork when tapped.
/// [onLongPress] is called with the artwork on long-press (for context menu).
///
/// While [isLoading], loading tiles follow the [artworks] (or fill the screen
/// when there are none yet). When the artworks arrive, every loading tile grows
/// or shrinks into the shape of the artwork that takes its place. That only
/// works within one widget, so keep the same [AllArtMasonry] in the tree from
/// the loading state to the loaded one instead of swapping a placeholder for it.
class AllArtMasonry extends StatefulWidget {
  const AllArtMasonry({
    required this.artworks,
    this.isLoading = false,
    this.onTap,
    this.onLongPress,
    this.heroSource,
    super.key,
  });

  final List<PortfolioArtwork> artworks;

  /// Whether more artworks are on their way: the first page when [artworks] is
  /// empty, the next one otherwise.
  final bool isLoading;

  final ValueChanged<PortfolioArtwork>? onTap;
  final ValueChanged<PortfolioArtwork>? onLongPress;

  /// When set, each tile's image opts into a shared-element flight to the
  /// artwork detail image; the string keeps the tag unique per surface. The
  /// caller must open the detail route with the matching [artworkHeroTag] as
  /// its `extra`.
  final String? heroSource;

  @override
  State<AllArtMasonry> createState() => _AllArtMasonryState();
}

/// Cycled shapes of the loading tiles. Seven of them, so that they do not line
/// up into rows across three columns.
const _loadingAspectRatios = [1.0, 0.75, 1.3, 0.9, 1.15, 0.8, 1.05];

double _loadingAspectRatio(int index) =>
    _loadingAspectRatios[index % _loadingAspectRatios.length];

/// Loading tiles below a list that already has artworks: about four rows.
const _nextPageLoadingTiles = 12;

class _AllArtMasonryState extends State<AllArtMasonry>
    with SingleTickerProviderStateMixin {
  late final AnimationController _morph =
      AnimationController(
        vsync: this,
        duration: const Duration(milliseconds: 400),
        value: 1,
      )..addStatusListener((status) {
        if (status.isCompleted) setState(_settle);
      });
  late final CurvedAnimation _morphCurve = CurvedAnimation(
    parent: _morph,
    curve: Curves.easeInOutCubic,
  );
  late final CurvedAnimation _leftoverFade = CurvedAnimation(
    parent: _morph,
    curve: const Interval(0, 0.6, curve: Curves.easeOut),
  );
  late final Animation<double> _leftoverOpacity = ReverseAnimation(
    _leftoverFade,
  );

  /// The arrangement being moved away from, null at rest.
  MosaicGridDelegate? _from;

  /// The arrangement at rest, or the one being moved to.
  MosaicGridDelegate _target = MosaicGridDelegate(aspectRatios: const []);

  double _crossAxisExtent = 0;
  int _loadingCount = 0;

  /// The arrangement on screen at this moment.
  MosaicGridDelegate get _current => _from == null
      ? _target
      : MosaicGridDelegate(
          aspectRatios: _target.aspectRatios,
          from: _from,
          progress: _morphCurve.value,
        );

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _arrange();
  }

  @override
  void didUpdateWidget(AllArtMasonry oldWidget) {
    super.didUpdateWidget(oldWidget);
    final loadingEnded =
        oldWidget.isLoading &&
        (!widget.isLoading ||
            widget.artworks.length > oldWidget.artworks.length);
    if (loadingEnded && !context.reduceMotion) {
      _from = _current;
      _morph.forward(from: 0);
    }
    _arrange();
  }

  @override
  void dispose() {
    _leftoverFade.dispose();
    _morphCurve.dispose();
    _morph.dispose();
    super.dispose();
  }

  void _settle() {
    _from = null;
    _arrange();
  }

  /// Works out the tiles to show and where they belong.
  void _arrange() {
    final screen = MediaQuery.sizeOf(context);
    _crossAxisExtent = math.max(0, screen.width - 2 * MallowTheme.spacing20);

    final artworks = widget.artworks;
    _loadingCount = !widget.isLoading
        ? 0
        : artworks.isEmpty
        ? _tilesToFill(screen.height)
        : _nextPageLoadingTiles;

    final aspectRatios = [
      for (final artwork in artworks) artwork.aspectRatio,
      for (var i = 0; i < _loadingCount; i++)
        _loadingAspectRatio(artworks.length + i),
    ];
    final from = _from;
    if (from != null) _addLeftovers(aspectRatios, from);
    _target = MosaicGridDelegate(aspectRatios: aspectRatios);
  }

  /// How many loading tiles it takes to leave no column short of [height].
  int _tilesToFill(double height) {
    var count = 0;
    double filled;
    do {
      count += MosaicGridDelegate.columnCount;
      filled = MosaicGridDelegate(
        aspectRatios: [for (var i = 0; i < count; i++) _loadingAspectRatio(i)],
      ).layoutFor(_crossAxisExtent).shortestColumn;
      // A screen too narrow for tiles of any height can never be filled.
    } while (filled < height && _crossAxisExtent > 100);
    return count;
  }

  /// A short page leaves loading tiles that no artwork takes the place of. They
  /// stay on below the artworks until they have faded out: enough of them that
  /// no column is missing a tile it had in [from].
  void _addLeftovers(List<double> aspectRatios, MosaicGridDelegate from) {
    final before = from.layoutFor(_crossAxisExtent).columnLengths;
    // One very tall artwork would otherwise have the columns beside it filled
    // all the way down before its own gets another tile.
    final limit = aspectRatios.length + from.aspectRatios.length;
    while (aspectRatios.length < limit) {
      final after = MosaicGridDelegate(
        aspectRatios: aspectRatios,
      ).layoutFor(_crossAxisExtent).columnLengths;
      final missing = [
        for (var i = 0; i < after.length; i++)
          math.max(0, before[i] - after[i]),
      ].reduce((a, b) => a + b);
      if (missing == 0) return;
      for (var i = 0; i < missing; i++) {
        aspectRatios.add(_loadingAspectRatio(aspectRatios.length));
      }
    }
  }

  Widget _buildTile(BuildContext context, int index) {
    final artworks = widget.artworks;
    if (index >= artworks.length + _loadingCount) {
      return FadeTransition(
        opacity: _leftoverOpacity,
        child: const ImageShimmerGrid(),
      );
    }
    if (index >= artworks.length) return const ImageShimmerGrid();

    final artwork = artworks[index];
    final width = MosaicGridDelegate.columnWidth(_crossAxisExtent);
    return _MasonryItem(
      artwork: artwork,
      logicalSize: math.max(width, width / artwork.aspectRatio),
      heroSource: widget.heroSource,
      onTap: widget.onTap != null ? () => widget.onTap!(artwork) : null,
      onLongPress: widget.onLongPress != null
          ? () => widget.onLongPress!(artwork)
          : null,
    );
  }

  @override
  Widget build(BuildContext context) {
    // Created here and not in the AnimatedBuilder: the same delegate on every
    // frame of the morph means the tiles are laid out again but not rebuilt.
    final tiles = SliverChildBuilderDelegate(
      _buildTile,
      childCount: _target.aspectRatios.length,
      // Off-screen tiles must dispose to keep the image cache from holding
      // onto every NFT the user has scrolled past.
      addAutomaticKeepAlives: false,
      addRepaintBoundaries: false,
    );
    return SliverPadding(
      padding: const EdgeInsets.symmetric(horizontal: MallowTheme.spacing20),
      sliver: AnimatedBuilder(
        animation: _morph,
        builder: (context, _) =>
            SliverGrid(gridDelegate: _current, delegate: tiles),
      ),
    );
  }
}

class _MasonryItem extends StatelessWidget {
  const _MasonryItem({
    required this.artwork,
    required this.logicalSize,
    this.heroSource,
    this.onTap,
    this.onLongPress,
  });

  final PortfolioArtwork artwork;

  /// Longest side of the tile at rest. Not measured from the constraints: those
  /// change on every frame while the tile takes its shape, and each new size
  /// would fetch and decode the image again.
  final double logicalSize;

  final String? heroSource;
  final VoidCallback? onTap;
  final VoidCallback? onLongPress;

  @override
  Widget build(BuildContext context) {
    return GestureDetector(
      onTap: onTap,
      onLongPress: onLongPress,
      child: Stack(
        children: [
          Positioned.fill(
            child: MallowArtworkMedia(
              imageUrl: artwork.imageUrl,
              playbackId: artwork.playbackId,
              clipPlaybackId: artwork.clipPlaybackId,
              nsfw: artwork.nsfw,
              logicalSize: logicalSize,
              cdnFit: 'inside',
              errorIconSize: 20,
              heroTag: heroSource == null
                  ? null
                  : artworkHeroTag(heroSource!, artwork.mintAccount),
            ),
          ),
          if (artwork.isHidden)
            const Positioned(top: 8, right: 8, child: HiddenArtworkBadge()),
        ],
      ),
    );
  }
}
