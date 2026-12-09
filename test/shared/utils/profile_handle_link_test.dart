import 'package:flutter_test/flutter_test.dart';
import 'package:mallow_wallet/core/services/deep_link_service.dart';
import 'package:mallow_wallet/shared/utils/profile_handle_link.dart';

void main() {
  group('profileShareLink', () {
    test('a profile with a username is shared as /@name', () {
      final link = profileShareLink(username: 'satoshi', address: 'SoLAddr');
      expect(link.toString(), 'https://mallow.art/@satoshi');
      // What the app shares, the app opens.
      expect(DeepLinkService.mapToLocation(link), '/u/satoshi');
    });

    test('one without a username is shared by its address', () {
      for (final username in [null, '']) {
        final link = profileShareLink(username: username, address: 'SoLAddr');
        expect(link.toString(), 'https://mallow.art/a/SoLAddr');
      }
    });
  });
}
