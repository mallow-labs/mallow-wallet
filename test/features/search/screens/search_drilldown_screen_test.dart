import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mallow_api/mallow_api.dart' as api;
import 'package:mallow_wallet/core/result/app_failure.dart';
import 'package:mallow_wallet/core/result/result.dart';
import 'package:mallow_wallet/core/services/preferences_service.dart';
import 'package:mallow_wallet/di.dart';
import 'package:mallow_wallet/features/cast/services/cast_bloc.dart';
import 'package:mallow_wallet/features/portfolio/services/portfolio_bloc.dart';
import 'package:mallow_wallet/features/portfolio/widgets/all_art_masonry.dart';
import 'package:mallow_wallet/features/search/data/search_repository.dart';
import 'package:mallow_wallet/features/search/models/search_models.dart';
import 'package:mallow_wallet/features/search/screens/search_drilldown_screen.dart';
import 'package:mallow_wallet/features/search/services/search_bloc.dart';
import 'package:mallow_wallet/shared/theme/mallow_theme.dart';
import 'package:mallow_wallet/shared/widgets/mallow_artwork_media.dart';
import 'package:mocktail/mocktail.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _MockRepo extends Mock implements SearchRepository {}

class _MockCastBloc extends Mock implements CastBloc {}

void main() {
  testWidgets('the loading mosaic is the one the artworks land in', (
    tester,
  ) async {
    const target = TagDrilldownTarget('sunset');
    registerFallbackValue(const api.ExploreFilter());
    registerFallbackValue(api.ExploreSort.recentActivity);
    registerFallbackValue(target);

    SharedPreferences.setMockInitialValues({});
    await sl.reset();
    addTearDown(sl.reset);
    sl.registerSingleton<PreferencesService>(await PreferencesService.create());
    final castBloc = _MockCastBloc();
    when(() => castBloc.state).thenReturn(const CastState.idle());
    when(
      () => castBloc.stream,
    ).thenAnswer((_) => const Stream<CastState>.empty());
    sl.registerFactory<CastBloc>(() => castBloc);

    final repo = _MockRepo();
    final page = Completer<Result<ArtworkResultsPage, AppFailure>>();
    when(
      () => repo.fetchArtworkResults(
        any(),
        page: any(named: 'page'),
        filter: any(named: 'filter'),
        sort: any(named: 'sort'),
      ),
    ).thenAnswer((_) => page.future);
    sl.registerFactory<SearchBloc>(() => SearchBloc(repo));

    await tester.pumpWidget(
      MaterialApp(
        theme: MallowTheme.lightTheme,
        home: BlocProvider<CastBloc>.value(
          value: castBloc,
          child: const SearchDrilldownScreen(target: target),
        ),
      ),
    );
    await tester.pump();
    final loading = tester.state(find.byType(AllArtMasonry));
    final top = tester.getTopLeft(find.byType(CustomScrollView));

    page.complete(
      Result.success(
        ArtworkResultsPage(
          artworks: [
            for (var i = 0; i < 30; i++)
              PortfolioArtwork(
                mintAccount: 'mint$i',
                title: 'Art $i',
                imageUrl: '',
                artistName: 'Artist',
              ),
          ],
          page: 0,
          hasMore: false,
        ),
      ),
    );
    await tester.pump();
    await tester.pump();

    // WHY: a tile can only morph if its widget survives the page landing, and
    // only looks still if the bar above it was there from the start.
    expect(find.byType(MallowArtworkMedia), findsWidgets);
    expect(tester.state(find.byType(AllArtMasonry)), same(loading));
    expect(tester.getTopLeft(find.byType(CustomScrollView)), top);
    await tester.pump(const Duration(milliseconds: 450));
  });
}
