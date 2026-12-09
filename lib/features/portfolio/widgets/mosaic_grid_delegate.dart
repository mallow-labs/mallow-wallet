import 'dart:math' as math;
import 'dart:ui' show lerpDouble;

import 'package:flutter/foundation.dart';
import 'package:flutter/rendering.dart';

/// Places tiles of known aspect ratio in equal columns, each tile going to the
/// column that is shortest so far.
///
/// The whole arrangement follows from [aspectRatios], so it can be blended with
/// another one: with a [from], each tile sits [progress] of the way between the
/// two. A tile only ever moves within its column. It starts from the tile that
/// held the same place in that column, whatever its index, because tiles that
/// cross columns pass over each other.
///
/// A delegate is immutable, so an interrupted transition can be handed on as
/// the next one's [from].
class MosaicGridDelegate extends SliverGridDelegate {
  MosaicGridDelegate({
    required this.aspectRatios,
    this.from,
    this.progress = 1,
  });

  static const int columnCount = 3;
  static const double spacing = 4;

  /// Width / height of every tile, in order.
  final List<double> aspectRatios;

  /// The arrangement the tiles are moving from, or null when they are at rest.
  final MosaicGridDelegate? from;

  /// How far the tiles have moved away from [from], 0 to 1.
  final double progress;

  static double columnWidth(double crossAxisExtent) => math.max(
    0,
    (crossAxisExtent - spacing * (columnCount - 1)) / columnCount,
  );

  MosaicGridLayout? _layout;

  @override
  MosaicGridLayout getLayout(SliverConstraints constraints) =>
      layoutFor(constraints.crossAxisExtent);

  /// The arrangement at [crossAxisExtent]. Kept for as long as the width is the
  /// same, because the grid asks for it on every scrolled frame.
  MosaicGridLayout layoutFor(double crossAxisExtent) {
    final cached = _layout;
    if (cached != null && cached.crossAxisExtent == crossAxisExtent) {
      return cached;
    }
    final packed = _pack(columnWidth(crossAxisExtent));
    final from = this.from;
    return _layout = MosaicGridLayout._(
      crossAxisExtent,
      from == null || progress >= 1
          ? packed
          : _blend(from.layoutFor(crossAxisExtent).tiles, packed),
    );
  }

  List<MosaicTile> _pack(double width) {
    final ends = List.filled(columnCount, 0.0);
    final tiles = <MosaicTile>[];
    for (final aspectRatio in aspectRatios) {
      var column = 0;
      for (var i = 1; i < columnCount; i++) {
        // The tolerance keeps columns of equal height in left-to-right order
        // when their sums differ only by rounding.
        if (ends[i] < ends[column] - precisionErrorTolerance) column = i;
      }
      final tile = MosaicTile(column, ends[column], width / aspectRatio);
      ends[column] = tile.bottom + spacing;
      tiles.add(tile);
    }
    return tiles;
  }

  List<MosaicTile> _blend(List<MosaicTile> before, List<MosaicTile> after) {
    final columns = List.generate(columnCount, (_) => <MosaicTile>[]);
    for (final tile in before) {
      columns[tile.column].add(tile);
    }
    final rows = List.filled(columnCount, 0);
    final ends = List.filled(columnCount, 0.0);
    final tiles = <MosaicTile>[];
    for (final tile in after) {
      final column = columns[tile.column];
      final row = rows[tile.column]++;
      // Past the end of the old column there is nothing to grow out of, so the
      // tile slides in below it at its own size.
      final start = row < column.length
          ? column[row]
          : MosaicTile(tile.column, ends[tile.column], tile.height);
      ends[tile.column] = start.bottom + spacing;
      tiles.add(
        MosaicTile(
          tile.column,
          lerpDouble(start.top, tile.top, progress)!,
          lerpDouble(start.height, tile.height, progress)!,
        ),
      );
    }
    return tiles;
  }

  @override
  bool shouldRelayout(MosaicGridDelegate oldDelegate) =>
      !identical(oldDelegate, this);
}

/// One tile's place in a mosaic.
class MosaicTile {
  const MosaicTile(this.column, this.top, this.height);

  final int column;
  final double top;
  final double height;

  double get bottom => top + height;
}

/// [MosaicGridDelegate]'s arrangement at one width.
class MosaicGridLayout extends SliverGridLayout {
  MosaicGridLayout._(this.crossAxisExtent, this.tiles)
    : _columnWidth = MosaicGridDelegate.columnWidth(crossAxisExtent),
      _maxBottomUpTo = List.filled(tiles.length, 0),
      _minTopFrom = List.filled(tiles.length, 0) {
    var bottom = 0.0;
    for (var i = 0; i < tiles.length; i++) {
      bottom = math.max(bottom, tiles[i].bottom);
      _maxBottomUpTo[i] = bottom;
    }
    var top = double.infinity;
    for (var i = tiles.length - 1; i >= 0; i--) {
      top = math.min(top, tiles[i].top);
      _minTopFrom[i] = top;
    }
  }

  final double crossAxisExtent;
  final List<MosaicTile> tiles;
  final double _columnWidth;

  // Neither edge of a tile is ordered by index (a tall tile outlasts the ones
  // after it, and a blend can put a later tile higher up), so the searches for
  // the visible range run on these running extremes, which are.
  final List<double> _maxBottomUpTo;
  final List<double> _minTopFrom;

  /// Where the shortest column ends.
  double get shortestColumn {
    final ends = List.filled(MosaicGridDelegate.columnCount, 0.0);
    for (final tile in tiles) {
      ends[tile.column] = math.max(ends[tile.column], tile.bottom);
    }
    return ends.reduce(math.min);
  }

  /// How many tiles each column holds.
  List<int> get columnLengths {
    final lengths = List.filled(MosaicGridDelegate.columnCount, 0);
    for (final tile in tiles) {
      lengths[tile.column]++;
    }
    return lengths;
  }

  /// First index in [0, length) that satisfies [test], which must hold for
  /// every index after it too; `tiles.length` when none does.
  int _firstWhere(bool Function(int index) test) {
    var low = 0;
    var high = tiles.length;
    while (low < high) {
      final middle = (low + high) >> 1;
      if (test(middle)) {
        high = middle;
      } else {
        low = middle + 1;
      }
    }
    return low;
  }

  @override
  int getMinChildIndexForScrollOffset(double scrollOffset) {
    // The gap below a tile counts as part of it, so that an offset inside a gap
    // still has a first tile at or before its last one.
    final index = _firstWhere(
      (i) => _maxBottomUpTo[i] + MosaicGridDelegate.spacing > scrollOffset,
    );
    return index.clamp(0, math.max(0, tiles.length - 1));
  }

  @override
  int getMaxChildIndexForScrollOffset(double scrollOffset) =>
      math.max(0, _firstWhere((i) => _minTopFrom[i] > scrollOffset) - 1);

  @override
  SliverGridGeometry getGeometryForChildIndex(int index) {
    // The grid asks for the index after the last tile before it finds out that
    // there is no such child.
    if (index >= tiles.length) {
      return SliverGridGeometry(
        scrollOffset: computeMaxScrollOffset(tiles.length),
        crossAxisOffset: 0,
        mainAxisExtent: 0,
        crossAxisExtent: _columnWidth,
      );
    }
    final tile = tiles[index];
    return SliverGridGeometry(
      scrollOffset: tile.top,
      crossAxisOffset:
          tile.column * (_columnWidth + MosaicGridDelegate.spacing),
      mainAxisExtent: tile.height,
      crossAxisExtent: _columnWidth,
    );
  }

  @override
  double computeMaxScrollOffset(int childCount) =>
      tiles.isEmpty ? 0 : _maxBottomUpTo.last;
}
