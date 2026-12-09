import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mallow_wallet/features/portfolio/services/portfolio_bloc.dart';
import 'package:mallow_wallet/features/portfolio/widgets/all_art_masonry.dart';
import 'package:mallow_wallet/features/portfolio/widgets/mosaic_grid_delegate.dart';
import 'package:mallow_wallet/shared/theme/mallow_theme.dart';
import 'package:mallow_wallet/shared/widgets/loading_indicator.dart';
import 'package:mallow_wallet/shared/widgets/mallow_artwork_media.dart';

const _screen = Size(400, 800);

/// Artworks without an image URL: the tile paints its fallback, so nothing is
/// fetched and every shimmer on screen is a loading tile.
List<PortfolioArtwork> _artworks(int count, {double aspectRatio = 0.5}) => [
  for (var i = 0; i < count; i++)
    PortfolioArtwork(
      mintAccount: 'mint$i',
      title: 'Art $i',
      imageUrl: '',
      artistName: 'Artist',
      aspectRatio: aspectRatio,
    ),
];

Future<void> _pump(
  WidgetTester tester, {
  List<PortfolioArtwork> artworks = const [],
  bool isLoading = false,
  bool reduceMotion = false,
}) {
  tester.view.physicalSize = _screen;
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  return tester.pumpWidget(
    MaterialApp(
      theme: MallowTheme.lightTheme,
      home: Builder(
        builder: (context) => MediaQuery(
          data: MediaQuery.of(
            context,
          ).copyWith(disableAnimations: reduceMotion),
          child: Scaffold(
            body: CustomScrollView(
              slivers: [
                AllArtMasonry(artworks: artworks, isLoading: isLoading),
              ],
            ),
          ),
        ),
      ),
    ),
  );
}

List<Rect> _rects(WidgetTester tester, Finder finder) => [
  for (var i = 0; i < finder.evaluate().length; i++)
    tester.getRect(finder.at(i)),
];

/// The tiles on screen, loading or not, by column and then downwards.
Map<double, List<Rect>> _columns(WidgetTester tester) {
  final columns = <double, List<Rect>>{};
  for (final rect in [
    ..._rects(tester, find.byType(MallowArtworkMedia)),
    ..._rects(tester, find.byType(ImageShimmerGrid)),
  ]) {
    columns.putIfAbsent(rect.left, () => []).add(rect);
  }
  for (final column in columns.values) {
    column.sort((a, b) => a.top.compareTo(b.top));
  }
  return columns;
}

void main() {
  testWidgets('square-cornered loading tiles fill the whole page', (
    tester,
  ) async {
    await _pump(tester, isLoading: true);

    final columns = _columns(tester);
    expect(columns, hasLength(3));
    for (final column in columns.values) {
      expect(column.first.top, 0);
      expect(column.last.bottom, greaterThanOrEqualTo(_screen.height));
    }
    for (final tile in tester.widgetList<ImageShimmerGrid>(
      find.byType(ImageShimmerGrid),
    )) {
      expect(tile.borderRadius, isNull);
      expect(tile.singleRow, isFalse);
    }
  });

  testWidgets('artworks grow out of the loading tiles they replace', (
    tester,
  ) async {
    await _pump(tester, isLoading: true);
    final loading = _columns(tester);

    await _pump(tester, artworks: _artworks(30));
    // WHY: the first frame with artworks must look like the last one without.
    final first = _columns(tester);
    for (final left in loading.keys) {
      final rows = loading[left]!.length;
      expect(first[left]!.take(rows), loading[left]);
    }

    await tester.pump(const Duration(milliseconds: 200));
    final middle = _columns(tester);
    for (final column in middle.values) {
      for (var i = 1; i < column.length; i++) {
        expect(
          column[i].top - column[i - 1].bottom,
          moreOrLessEquals(MosaicGridDelegate.spacing),
        );
      }
    }

    await tester.pump(const Duration(milliseconds: 250));
    await tester.pump();
    final last = _columns(tester);
    for (final left in loading.keys) {
      final from = loading[left]!.first.height;
      final to = last[left]!.first.height;
      expect(to, moreOrLessEquals(last[left]!.first.width * 2));
      expect(middle[left]!.first.height, inExclusiveRange(from, to));
    }
  });

  testWidgets('the image size asked for does not change on the way', (
    tester,
  ) async {
    double logicalSize() => tester
        .widget<MallowArtworkMedia>(find.byType(MallowArtworkMedia).first)
        .logicalSize;

    await _pump(tester, isLoading: true);
    await _pump(tester, artworks: _artworks(30));
    final atStart = logicalSize();
    await tester.pump(const Duration(milliseconds: 200));
    expect(logicalSize(), atStart);
    await tester.pump(const Duration(milliseconds: 250));
    await tester.pump();

    expect(logicalSize(), atStart);
    expect(
      tester.getSize(find.byType(MallowArtworkMedia).first).longestSide,
      moreOrLessEquals(atStart),
    );
  });

  testWidgets('loading tiles a short page leaves over fade out', (
    tester,
  ) async {
    await _pump(tester, isLoading: true);
    await _pump(tester, artworks: _artworks(2, aspectRatio: 1));

    final leftover = find.ancestor(
      of: find.byType(ImageShimmerGrid).first,
      matching: find.byType(FadeTransition),
    );
    double opacity() =>
        tester.widget<FadeTransition>(leftover.first).opacity.value;
    expect(opacity(), 1);
    await tester.pump(const Duration(milliseconds: 120));
    expect(opacity(), inExclusiveRange(0, 1));

    await tester.pump(const Duration(milliseconds: 300));
    await tester.pump();
    expect(find.byType(ImageShimmerGrid), findsNothing);
    expect(find.byType(MallowArtworkMedia), findsNWidgets(2));
  });

  testWidgets('the next page leaves the artworks above it alone', (
    tester,
  ) async {
    await _pump(tester, artworks: _artworks(4, aspectRatio: 1));
    final settled = _rects(tester, find.byType(MallowArtworkMedia));

    await _pump(
      tester,
      artworks: _artworks(4, aspectRatio: 1),
      isLoading: true,
    );
    expect(_rects(tester, find.byType(MallowArtworkMedia)), settled);
    final loading = _columns(tester);

    await _pump(tester, artworks: _artworks(20, aspectRatio: 1));
    expect(_rects(tester, find.byType(MallowArtworkMedia)).take(4), settled);
    final first = _columns(tester);
    for (final left in loading.keys) {
      expect(first[left]!.take(loading[left]!.length), loading[left]);
    }

    await tester.pump(const Duration(milliseconds: 200));
    expect(_rects(tester, find.byType(MallowArtworkMedia)).take(4), settled);
    await tester.pump(const Duration(milliseconds: 250));
  });

  testWidgets('a page landing mid-morph carries on from what is on screen', (
    tester,
  ) async {
    await _pump(tester, isLoading: true);
    await _pump(tester, artworks: _artworks(6), isLoading: true);
    await tester.pump(const Duration(milliseconds: 200));
    final interrupted = _columns(tester);

    await _pump(tester, artworks: _artworks(30));
    final resumed = _columns(tester);
    for (final left in interrupted.keys) {
      final before = interrupted[left]!;
      for (var i = 0; i < before.length; i++) {
        expect(resumed[left]![i].top, moreOrLessEquals(before[i].top));
        expect(resumed[left]![i].height, moreOrLessEquals(before[i].height));
      }
    }
    await tester.pump(const Duration(milliseconds: 450));
  });

  testWidgets('Reduce Motion goes straight to the artworks', (tester) async {
    await _pump(tester, isLoading: true, reduceMotion: true);
    await _pump(tester, artworks: _artworks(30), reduceMotion: true);

    final tile = tester.getSize(find.byType(MallowArtworkMedia).first);
    expect(tile.height, moreOrLessEquals(tile.width * 2));
    expect(find.byType(ImageShimmerGrid), findsNothing);
  });

  test('the visible range holds every tile that overlaps the viewport', () {
    // Very different shapes, halfway between two arrangements: neither edge of
    // a tile is in index order here.
    final layout = MosaicGridDelegate(
      aspectRatios: [
        for (var i = 0; i < 60; i++) const [0.2, 3.0, 1.0, 0.6][i % 4],
      ],
      from: MosaicGridDelegate(
        aspectRatios: [
          for (var i = 0; i < 40; i++) const [2.5, 0.4, 1.2][i % 3],
        ],
      ),
      progress: 0.5,
    ).layoutFor(360);

    final end = layout.computeMaxScrollOffset(60);
    for (var top = 0.0; top < end + 200; top += 13) {
      final bottom = top + 500;
      final first = layout.getMinChildIndexForScrollOffset(top);
      final last = layout.getMaxChildIndexForScrollOffset(bottom);
      expect(first, lessThanOrEqualTo(last));
      for (var i = 0; i < 60; i++) {
        final tile = layout.tiles[i];
        if (tile.bottom > top && tile.top < bottom) {
          expect(i, inInclusiveRange(first, last));
        }
      }
    }
  });
}
