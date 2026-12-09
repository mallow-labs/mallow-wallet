import 'package:dio/dio.dart';
import 'package:jupiter_aggregator/jupiter_aggregator.dart';
import 'package:test/test.dart';

/// Runs [options] through [ultraExecuteTimeoutInterceptor] and returns what it
/// passed on.
Future<RequestOptions> _through(RequestOptions options) async {
  final handler = _Capture();
  ultraExecuteTimeoutInterceptor.onRequest(options, handler);
  return handler.passed!;
}

class _Capture extends RequestInterceptorHandler {
  RequestOptions? passed;

  @override
  void next(RequestOptions requestOptions) => passed = requestOptions;
}

void main() {
  test('/execute gets longer than the default, inside the resend window', () async {
    final options = await _through(
      RequestOptions(path: '/execute', method: 'POST', receiveTimeout: const Duration(seconds: 30)),
    );
    expect(options.receiveTimeout, ultraExecuteReceiveTimeout);
    // Longer than the shared 30 s, but well inside Jupiter's two-minute
    // window for resending the same order.
    expect(ultraExecuteReceiveTimeout, greaterThan(const Duration(seconds: 30)));
    expect(ultraExecuteReceiveTimeout, lessThanOrEqualTo(const Duration(seconds: 60)));
  });

  test('every other call keeps the default', () async {
    final options = await _through(
      RequestOptions(path: '/order', method: 'GET', receiveTimeout: const Duration(seconds: 30)),
    );
    expect(options.receiveTimeout, const Duration(seconds: 30));
  });
}
