import 'package:mallow_api/mallow_api.dart';
import 'package:test/test.dart';

// `apiDistribution` is whether the profile is listed in the paid mallow API.
// It is on by default: the backend leaves it off a user who never turned it
// off, and off every public render, so a missing key must read as true —
// reading it as false would show an opted-in user a switch in the off
// position, and saving that screen would opt them out.
void main() {
  User parse(Map<String, dynamic> extra) => User.fromJson({
    'addresses': ['ADDR'],
    'username': 'ada',
    ...extra,
  });

  group('User.apiDistribution', () {
    test('defaults to true when the backend omits it', () {
      expect(parse({}).apiDistribution, isTrue);
    });

    test('defaults to true on an explicit null', () {
      expect(parse({'apiDistribution': null}).apiDistribution, isTrue);
    });

    test('parses true', () {
      expect(parse({'apiDistribution': true}).apiDistribution, isTrue);
    });

    test('parses false', () {
      expect(parse({'apiDistribution': false}).apiDistribution, isFalse);
    });

    test('parses through the login result wrapper', () {
      final result = UserWithDetailsResult.fromJson({
        'user': {
          'addresses': ['ADDR'],
          'apiDistribution': false,
        },
      });
      expect(result.user.apiDistribution, isFalse);
    });
  });
}
