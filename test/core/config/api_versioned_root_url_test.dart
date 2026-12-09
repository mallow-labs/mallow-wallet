import 'package:flutter_test/flutter_test.dart';
import 'package:mallow_wallet/core/config/environment.dart';

/// `MallowApiV2Client` is registered at [Config.apiVersionedRootUrl] and
/// writes `/v2/...` and `/v3/...` itself, so the root must be exactly
/// [Config.apiV2BaseUrl] minus its `/v2` segment: anything else sends one of
/// the two prefixes to a path that does not exist.
void main() {
  tearDown(Config.debugOverrides.clear);

  test('an https base keeps its host and drops nothing else', () {
    Config.debugOverrides['API_BASE_URL'] = 'https://api.example.org';
    expect(Config.apiV2BaseUrl, 'https://api.example.org/v2');
    expect(Config.apiVersionedRootUrl, 'https://api.example.org');
  });

  test('a local http base keeps the swapped port', () {
    Config.debugOverrides['API_BASE_URL'] = 'http://localhost:8100';
    expect(Config.apiVersionedRootUrl, 'http://localhost:8090');
  });

  test('an explicit API_V2_BASE_URL keeps any path above /v2', () {
    Config.debugOverrides['API_V2_BASE_URL'] = 'https://gw.example.org/api/v2/';
    expect(Config.apiVersionedRootUrl, 'https://gw.example.org/api');
  });

  test('an API_V2_BASE_URL without a /v2 segment resolves to empty', () {
    Config.debugOverrides['API_V2_BASE_URL'] = 'https://gw.example.org/rust';
    expect(Config.apiVersionedRootUrl, isEmpty);
  });

  test('no API_BASE_URL resolves to empty, not to a relative root', () {
    Config.debugOverrides['API_BASE_URL'] = '';
    expect(Config.apiVersionedRootUrl, isEmpty);
  });
}
