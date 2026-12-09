import 'dart:async';

import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mallow_api/mallow_api.dart' as api;
import 'package:mallow_wallet/core/result/app_failure.dart';
import 'package:mallow_wallet/core/result/result.dart';
import 'package:mallow_wallet/features/search/data/search_repository.dart';
import 'package:mallow_wallet/features/search/models/search_models.dart';
import 'package:mocktail/mocktail.dart';

class _Api extends Mock implements api.MallowApiClient {}

class _V2 extends Mock implements api.MallowApiV2Client {}

class _Dio extends Mock implements Dio {}

void main() {
  for (final first in ['mallow', 'curations', 'tokens']) {
    test('$first results appear before the other endpoints finish', () async {
      final client = _Api();
      final dio = _Dio();
      final mallow = Completer<api.ApiResponse<api.SearchResponse>>();
      final curations =
          Completer<api.ApiResponse<api.CurationSearchResponse>>();
      final tokens = Completer<Response<List<dynamic>>>();
      when(() => client.search(any())).thenAnswer((_) => mallow.future);
      when(
        () => client.searchCurations(any()),
      ).thenAnswer((_) => curations.future);
      when(
        () => dio.get<List<dynamic>>(
          any(),
          queryParameters: any(named: 'queryParameters'),
        ),
      ).thenAnswer((_) => tokens.future);
      final updates = <SearchResults>[];
      final firstUpdate = Completer<void>();
      final result = SearchRepository(client, _V2(), dio).search(
        'art',
        onUpdate: (value) {
          updates.add(value);
          if (!firstUpdate.isCompleted) firstUpdate.complete();
        },
      );
      void complete(String source) {
        switch (source) {
          case 'mallow':
            mallow.complete(
              const api.ApiResponse(
                result: api.SearchResponse(
                  users: [api.SearchUserItem(username: 'artist')],
                ),
              ),
            );
          case 'curations':
            curations.complete(
              const api.ApiResponse(
                result: api.CurationSearchResponse(
                  curations: [
                    api.CurationSearchItem(id: 'curation', name: 'Art'),
                  ],
                ),
              ),
            );
          case 'tokens':
            tokens.complete(
              Response(
                requestOptions: RequestOptions(),
                data: [
                  {'id': 'mint', 'name': 'Token', 'symbol': 'TKN'},
                ],
              ),
            );
        }
      }

      complete(first);
      await firstUpdate.future;
      expect(updates.single.isLoading, isTrue);
      expect(
        updates.single.pendingSources,
        SearchSource.values.where((source) => source.name != first).toSet(),
      );
      expect(updates.single.isEmpty, isFalse);
      for (final source in ['mallow', 'curations', 'tokens']) {
        if (source != first) complete(source);
      }
      final finalResult = await result;
      expect(finalResult.isLoading, isFalse);
      expect(finalResult.users.single.username, 'artist');
      expect(finalResult.curations.single.id, 'curation');
      expect(finalResult.tokens.single.mintAddress, 'mint');
      // Published snapshots must not mutate as other responses arrive.
      expect(
        updates.first.users.length +
            updates.first.curations.length +
            updates.first.tokens.length,
        1,
      );
    });
  }

  test('a failed endpoint preserves successful results', () async {
    final client = _Api();
    final dio = _Dio();
    when(() => client.search(any())).thenThrow(Exception('offline'));
    when(() => client.searchCurations(any())).thenAnswer(
      (_) async => const api.ApiResponse(
        result: api.CurationSearchResponse(
          curations: [api.CurationSearchItem(id: 'curation', name: 'Art')],
        ),
      ),
    );
    when(
      () => dio.get<List<dynamic>>(
        any(),
        queryParameters: any(named: 'queryParameters'),
      ),
    ).thenThrow(Exception('offline'));
    final result = await SearchRepository(client, _V2(), dio).search('art');
    expect(result.isLoading, isFalse);
    expect(result.curations.single.id, 'curation');
  });

  group('fetchArtworkResults', () {
    setUpAll(() => registerFallbackValue(const api.ExploreRequest()));

    final targets = <String, ArtworkDrilldownTarget>{
      'category chip': SearchFilterType.categoryPhotography,
      'tag chip': const TagDrilldownTarget('sunset'),
      'landing listing type': SearchFilterType.buyNow,
      'landing 1/1s': SearchFilterType.oneOfOne,
    };
    for (final MapEntry(key: name, value: target) in targets.entries) {
      test('hides edition prints for a $name drilldown', () async {
        final client = _Api();
        when(
          () => client.explore(any()),
        ).thenAnswer((_) async => const api.ExploreResponse());

        await SearchRepository(client, _V2(), _Dio()).fetchArtworkResults(
          target,
          // The user's filter leaves `hidePrints` false, its default; that
          // must not bring the prints back.
          filter: const api.ExploreFilter(),
        );

        final request =
            verify(() => client.explore(captureAny())).captured.single
                as api.ExploreRequest;
        expect(request.filter?.hidePrints, isTrue);
        // The drilldown's own pin still applies.
        expect(
          request.filter,
          target.pinTo(const api.ExploreFilter()).copyWith(hidePrints: true),
        );
      });
    }
  });

  test('the curations drilldown is the public list, most liked first, '
      'by page', () async {
    final v2 = _V2();
    when(
      () => v2.getPublicCurations(
        page: any(named: 'page'),
        pageSize: any(named: 'pageSize'),
        sort: any(named: 'sort'),
      ),
    ).thenAnswer(
      (_) async => api.ApiResponse(
        result: api.PublicCurationsPage.fromJson({
          'curations': [
            {
              'id': 'c1',
              'name': 'Sunsets',
              'shareSlug': 'ABCDEFGH',
              'artworkCount': 7,
              'likes': 3,
              'curator': {'address': 'Curator111', 'username': 'ana'},
              'previewArtworks': [
                {
                  'mintAccount': 'm1',
                  'imageUrl': 'https://img/m1.png',
                  'nsfw': true,
                },
                {
                  'mintAccount': 'm2',
                  'imageUrl': 'https://img/m2.png',
                  'nsfw': false,
                },
              ],
            },
          ],
          'total': 81,
          'nextPage': 3,
        }),
      ),
    );

    final result = await SearchRepository(
      _Api(),
      v2,
      _Dio(),
    ).fetchFilterResults(SearchFilterType.curations, page: 2);

    verify(
      () => v2.getPublicCurations(
        page: 2,
        pageSize: kExplorePageSize,
        sort: 'most-liked',
      ),
    ).called(1);
    final item = (result as ResultSuccess<List<FilterResultItem>, AppFailure>)
        .value
        .single;
    expect(item.curationId, 'c1');
    expect(item.title, 'Sunsets');
    expect(item.artworkCount, 7);
    expect(item.creatorUsername, 'ana');
    expect(item.creatorAddress, 'Curator111');
    expect(item.thumbnailUrl, 'https://img/m1.png');
    expect(item.nsfw, isTrue);
  });
}
