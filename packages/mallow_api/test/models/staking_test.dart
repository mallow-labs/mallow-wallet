import 'package:mallow_api/mallow_api.dart';
import 'package:test/test.dart';

// `GET /v1/staking` reports the current season as an object, as an object
// whose reward pool is 0, or as null. Only the first is a reward season, and
// the app reads `hasRewardSeason` to decide whether to show any season, prize
// or staking-points UI. A missing season used to be parsed into an empty one
// (season 0, pool 0), which the app could not tell from a real season.
void main() {
  Map<String, dynamic> payload({Object? currentSeason}) => {
    'nativeApy': 0.07,
    'liquidApy': 0.05,
    'solPerMallowSol': 1.1,
    'totalSolStaked': '1000000000000',
    'totalStakers': 120,
    'totalSeasonPoints': 0,
    'userData': {
      'spPerDay': 0,
      'liquidStake': 0,
      'nativeStake': {'active': 0, 'inactive': 0, 'activating': 0, 'deactivating': 0},
    },
    'currentSeason': currentSeason,
    'leaderboard': [
      {
        'address': 'STAKER',
        'points': 0,
        'stakedAmount': 512.5,
        'rank': 1,
        'user': {'username': 'whale'},
      },
    ],
  };

  group('StakingDataResponse.currentSeason', () {
    test('a season with a reward pool is a reward season', () {
      final data = StakingDataResponse.fromJson(
        payload(
          currentSeason: {
            'season': 6,
            'label': 'Season 6',
            'endsAt': '2027-01-01T00:00:00.000Z',
            'rewardPool': 125000,
            'rewardsSentAt': null,
          },
        ),
      );

      expect(data.currentSeason?.season, 6);
      expect(data.currentSeason?.rewardPool, 125000);
      expect(data.hasRewardSeason, isTrue);
    });

    test('a season with an empty reward pool is not a reward season', () {
      final data = StakingDataResponse.fromJson(
        payload(
          currentSeason: {
            'season': 7,
            'label': 'Season 7',
            'endsAt': '2099-01-01T00:00:00.000Z',
            'rewardPool': 0,
            'rewardsSentAt': null,
          },
        ),
      );

      // The season itself is still parsed: only the reading of it changes.
      expect(data.currentSeason?.season, 7);
      expect(data.hasRewardSeason, isFalse);
    });

    test('a null season stays null', () {
      final data = StakingDataResponse.fromJson(payload());

      expect(data.currentSeason, isNull);
      expect(data.hasRewardSeason, isFalse);
    });

    test('an omitted season stays null', () {
      final json = payload()..remove('currentSeason');
      final data = StakingDataResponse.fromJson(json);

      expect(data.currentSeason, isNull);
      expect(data.hasRewardSeason, isFalse);
    });

    test('the rest of the payload parses without a season', () {
      final data = StakingDataResponse.fromJson(payload());

      expect(data.nativeApy, 0.07);
      expect(data.totalStakers, 120);
      expect(data.totalSeasonPoints, 0);
      expect(data.userData.spPerDay, 0);
      expect(data.leaderboard.single.address, 'STAKER');
      expect(data.leaderboard.single.points, 0);
      expect(data.leaderboard.single.stakedAmountSol, 512.5);
      expect(data.leaderboard.single.username, 'whale');
    });
  });
}
