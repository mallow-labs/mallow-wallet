import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mallow_api/mallow_api.dart';
import 'package:mallow_wallet/core/services/avatar_service.dart';
import 'package:mallow_wallet/di.dart';
import 'package:mallow_wallet/features/staking/widgets/staking_leaderboard_tab.dart';
import 'package:mallow_wallet/shared/theme/mallow_theme.dart';
import 'package:mocktail/mocktail.dart';

class MockAvatarService extends Mock implements AvatarService {}

/// The leaderboard tab has two readings of one payload. While a reward season
/// runs it is a points race: prize and SP/day cards, and an SP chip on every
/// row. With no reward season (the API reports no season, or one whose reward
/// pool is 0) it is the largest stakers by SOL staked, and nothing on it
/// mentions points or a prize. The API sends `points: 0` in that case, so a
/// tab that kept drawing the points UI would show a column of "0 SP".
void main() {
  const me = 'ME_ADDRESS';

  setUp(() {
    // Rows without a profile image draw an identicon through AvatarService.
    // The stub has no file for any seed, so no row reaches the network.
    final avatars = MockAvatarService();
    when(() => avatars.cachedFile(any())).thenReturn(null);
    when(() => avatars.avatarFile(any())).thenAnswer((_) async => null);
    if (sl.isRegistered<AvatarService>()) sl.unregister<AvatarService>();
    sl.registerFactory<AvatarService>(() => avatars);
  });

  tearDown(() {
    if (sl.isRegistered<AvatarService>()) sl.unregister<AvatarService>();
  });

  Map<String, dynamic> row(
    String address, {
    required int rank,
    required double staked,
    double points = 0,
    String? username,
  }) => {
    'address': address,
    'points': points,
    'stakedAmount': staked,
    'rank': rank,
    'user': {'username': username},
  };

  StakingDataResponse data({
    required Map<String, dynamic>? currentSeason,
    required List<Map<String, dynamic>> leaderboard,
    double totalSeasonPoints = 0,
    double spPerDay = 0,
  }) => StakingDataResponse.fromJson({
    'nativeApy': 0.07,
    'liquidApy': 0.05,
    'solPerMallowSol': 1.0,
    'totalSolStaked': '1000000000000',
    'totalStakers': 120,
    'totalSeasonPoints': totalSeasonPoints,
    'userData': {
      'spPerDay': spPerDay,
      'liquidStake': 0,
      'nativeStake': {
        'active': 0,
        'inactive': 0,
        'activating': 0,
        'deactivating': 0,
      },
    },
    'currentSeason': currentSeason,
    'leaderboard': leaderboard,
  });

  Future<void> pumpTab(
    WidgetTester tester,
    StakingDataResponse data, {
    String? myAddress = me,
  }) async {
    tester.view.physicalSize = const Size(1200, 3000);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      MaterialApp(
        theme: MallowTheme.lightTheme,
        home: Scaffold(
          body: StakingLeaderboardTab(data: data, myAddress: myAddress),
        ),
      ),
    );
    await tester.pump();
  }

  group('while a reward season runs', () {
    final season = {'season': 6, 'label': 'Season 6', 'rewardPool': 125000.0};

    testWidgets('the prize and points cards and the SP chips are shown', (
      tester,
    ) async {
      await pumpTab(
        tester,
        data(
          currentSeason: season,
          totalSeasonPoints: 1000,
          spPerDay: 24,
          leaderboard: [
            row(me, rank: 2, staked: 1, points: 100, username: 'me'),
            row('WHALE', rank: 1, staked: 50, points: 900, username: 'whale'),
          ],
        ),
      );

      expect(find.text('Estimated SMORES prize'), findsOneWidget);
      // 100 of 1,000 points is a tenth of the 125,000 pool.
      expect(find.text('12,500 SMORES'), findsOneWidget);
      expect(find.text('Staking points / day'), findsOneWidget);
      expect(find.text('24 SP'), findsOneWidget);

      expect(find.text('100 SP'), findsOneWidget);
      expect(find.text('900 SP'), findsOneWidget);
      expect(find.text('You'), findsOneWidget);
    });
  });

  // Both shapes the API can use to say "no reward season" must read the same.
  for (final (name, season) in <(String, Map<String, dynamic>?)>[
    ('a null season', null),
    (
      'a season with an empty reward pool',
      {'season': 7, 'label': 'Season 7', 'rewardPool': 0},
    ),
  ]) {
    group('with $name', () {
      final board = [
        row(me, rank: 2, staked: 12.5, username: 'me'),
        row('WHALE', rank: 1, staked: 512.5, username: 'whale'),
        row('MINNOW', rank: 3, staked: 3, username: 'minnow'),
      ];

      testWidgets('there are no prize or points cards', (tester) async {
        await pumpTab(tester, data(currentSeason: season, leaderboard: board));

        expect(find.text('Estimated SMORES prize'), findsNothing);
        expect(find.text('Staking points / day'), findsNothing);
        expect(find.textContaining('SMORES'), findsNothing);
      });

      testWidgets('no row carries an SP chip', (tester) async {
        await pumpTab(tester, data(currentSeason: season, leaderboard: board));

        expect(find.textContaining(' SP'), findsNothing);
      });

      testWidgets('the rows list the stakers with their SOL staked', (
        tester,
      ) async {
        await pumpTab(tester, data(currentSeason: season, leaderboard: board));

        expect(find.text('whale'), findsOneWidget);
        expect(find.text('512.5 SOL'), findsOneWidget);
        expect(find.text('minnow'), findsOneWidget);
        expect(find.text('3 SOL'), findsOneWidget);
        // Ranks are the server's, by SOL staked.
        expect(find.text('1'), findsOneWidget);
        expect(find.text('3'), findsOneWidget);
      });

      testWidgets('the caller\'s own row stays pinned once, with "You"', (
        tester,
      ) async {
        await pumpTab(tester, data(currentSeason: season, leaderboard: board));

        expect(find.text('You'), findsOneWidget);
        expect(find.text('me'), findsOneWidget);
        expect(find.text('12.5 SOL'), findsOneWidget);
        // Pinned above the list, so it is the first row on the tab.
        expect(
          tester.getTopLeft(find.text('me')).dy,
          lessThan(tester.getTopLeft(find.text('whale')).dy),
        );
      });

      testWidgets('a caller with no stake has no pinned row', (tester) async {
        // The server leaves the caller out of the list when they hold no
        // stake, so there is nothing to pin.
        await pumpTab(
          tester,
          data(currentSeason: season, leaderboard: board.sublist(1)),
        );

        expect(find.text('You'), findsNothing);
        expect(find.text('whale'), findsOneWidget);
      });
    });
  }
}
