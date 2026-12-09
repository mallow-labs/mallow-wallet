import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mallow_wallet/features/artwork/data/market_account_repository.dart';

Response<dynamic> _response(int status, Object? body) => Response<dynamic>(
  requestOptions: RequestOptions(path: '/v3/accounts/market/listing/x'),
  statusCode: status,
  data: body,
);

void main() {
  test("a 404 with the backend's AccountNotFound envelope is absence", () {
    expect(
      isAccountNotFoundResponse(
        _response(404, {
          'error': {'message': 'account not found'},
        }),
      ),
      isTrue,
    );
  });

  test('any other 404 leaves existence undetermined', () {
    for (final body in <Object?>[
      null,
      '',
      '<html>Not Found</html>',
      <String, dynamic>{},
      {'error': 'account not found'},
      {
        'error': {'message': 'account at X is not a recognized market listing'},
      },
      {
        'error': {'message': 'Route not found'},
      },
    ]) {
      expect(
        isAccountNotFoundResponse(_response(404, body)),
        isFalse,
        reason: '$body',
      );
    }
  });

  test('the envelope on another status is not absence', () {
    expect(
      isAccountNotFoundResponse(
        _response(500, {
          'error': {'message': 'account not found'},
        }),
      ),
      isFalse,
    );
    expect(isAccountNotFoundResponse(null), isFalse);
  });
}
