import 'package:flutter_test/flutter_test.dart';
import 'package:mallow_wallet/shared/utils/notification_link.dart';

void main() {
  group('resolveNotificationLink', () {
    test('maps artwork links to the in-app artwork route', () {
      // The in-app row carries a relative path; a push carries the same link
      // absolutised by the sender. Both must land on the same screen — that
      // equivalence is the whole point of the shared resolver.
      expect(resolveNotificationLink('/artwork/MINT1'), '/artwork/MINT1');
      expect(
        resolveNotificationLink('https://mallow.art/artwork/MINT1'),
        '/artwork/MINT1',
      );
    });

    test('maps both profile link shapes to a profile route', () {
      expect(resolveNotificationLink('/a/ADDR1'), '/profile/ADDR1');
      // Username links used to dead-end on /activity because an address
      // couldn't be resolved client-side; the app has a username route.
      expect(resolveNotificationLink('/u/artist'), '/profile/u/artist');
      expect(
        resolveNotificationLink('https://mallow.art/@artist'),
        '/profile/u/artist',
      );
    });

    test(
      'degrades a destination with no mobile screen to a mallow.art URL',
      () {
        // Gumball / Jellybean / store / Talk / staking are web-only. Pushing
        // these paths into go_router is what produced "Page not found".
        for (final path in [
          '/gumball/PK1',
          '/gumball/i/PK1',
          '/jellybean/PK1',
          '/product/SKU_1',
          '/p/POST1',
          '/stake',
        ]) {
          final resolved = resolveNotificationLink(path);
          expect(resolved, 'https://mallow.art$path');
          expect(isNotificationWebLink(resolved!), isTrue);
        }
      },
    );

    test('keeps the query on a comment deep link', () {
      // ?commentId= is what anchors the web page on the actual comment.
      expect(
        resolveNotificationLink('https://mallow.art/p/POST1?commentId=abc'),
        'https://mallow.art/p/POST1?commentId=abc',
      );
    });

    test('returns null when there is nothing to open', () {
      expect(resolveNotificationLink(null), isNull);
      expect(resolveNotificationLink(''), isNull);
      expect(resolveNotificationLink('https://mallow.art'), isNull);
    });

    test('a link in the app\'s own scheme stays as it is', () {
      // It names something a feature opens, so it is neither a route nor a
      // web page.
      const link = 'mallowwallet://something';
      expect(resolveNotificationLink(link), link);
      expect(isNotificationAppLink(link), isTrue);
      expect(isNotificationWebLink(link), isFalse);
      expect(resolveNotificationLink('mallowwallet:something'), isNull);
      expect(isNotificationAppLink('/artwork/MINT1'), isFalse);
      expect(isNotificationAppLink('https://mallow.art/gumball/PK1'), isFalse);
    });

    test('an in-app route is never mistaken for a web link', () {
      expect(isNotificationWebLink('/artwork/MINT1'), isFalse);
      expect(isNotificationWebLink('https://mallow.art/gumball/PK1'), isTrue);
    });
  });

  // WHY: a transfer has no page to link to. Its notification names the wallet
  // that received and the transaction instead, and a tap opens that wallet's
  // activity on it. The same two fields arrive in a row's `data` and in a
  // push's `data`, and a tapped push carries them to the widget layer as a
  // destination string, beside route paths and web links.
  group('ReceivedTransferTarget', () {
    const recipient = '9WzDXwBbmkg8ZTbNMqUxvQRAyrZzDsGYdLVL9zYtAWWM';
    const txId =
        '5VERv8NMvzbJMEkV8xnrLkEaWRtSz9CosKDYjCJjBRnbJLgp8uirBgmQpjKhoR4tjF3ZpRzrFmBV6UjKdiSZkQUW';

    test('a row names its target with the wallet and the transaction', () {
      final at = DateTime.utc(2026, 11, 16, 9);
      final target = ReceivedTransferTarget.fromData({
        'kind': 'token',
        'recipient': recipient,
        'txId': txId,
      }, receivedAt: at);
      expect(target?.recipient, recipient);
      expect(target?.txId, txId);
      expect(target?.receivedAt, at);
    });

    test('one artwork is what opens, with or without a transaction', () {
      // The link is the row's own, relative, or a push's, made absolute.
      final row = ReceivedTransferTarget.fromData({
        'kind': 'nft',
        'recipient': recipient,
        'txId': txId,
      }, link: '/artwork/MINT1');
      expect(row?.artworkRoute, '/artwork/MINT1');
      expect(row?.txId, txId);

      // A row from before the transaction was stored still names the wallet
      // the artwork belongs to.
      final old = ReceivedTransferTarget.fromData({
        'kind': 'nft',
        'recipient': recipient,
      }, link: '/artwork/MINT1');
      expect(old?.artworkRoute, '/artwork/MINT1');
      expect(old?.txId, isNull);

      final push = ReceivedTransferTarget.fromPushData({
        'type': '53',
        'recipient': recipient,
        'txId': txId,
        'link': 'https://mallow.art/artwork/MINT1',
      });
      expect(push?.artworkRoute, '/artwork/MINT1');
    });

    test('a link that is not an artwork is not what a transfer opens', () {
      for (final link in ['/gumball/PK', 'https://mallow.art/a/WALLET', '']) {
        final target = ReceivedTransferTarget.fromData({
          'recipient': recipient,
          'txId': txId,
        }, link: link);
        expect(target?.artworkRoute, isNull, reason: link);
        expect(target?.txId, txId, reason: link);
        expect(
          ReceivedTransferTarget.fromData({'recipient': recipient}, link: link),
          isNull,
          reason: link,
        );
      }
    });

    test('a row from before the transaction was stored names none', () {
      expect(ReceivedTransferTarget.fromData({'recipient': recipient}), isNull);
      expect(
        ReceivedTransferTarget.fromData({'recipient': recipient, 'txId': ''}),
        isNull,
      );
      expect(ReceivedTransferTarget.fromData({'txId': txId}), isNull);
      expect(
        ReceivedTransferTarget.fromData({'recipient': 7, 'txId': txId}),
        isNull,
      );
    });

    test('a push names a target only as a received transfer', () {
      final data = {'type': '53', 'recipient': recipient, 'txId': txId};
      expect(ReceivedTransferTarget.fromPushData(data)?.txId, txId);

      // Another type, or an older backend that sends no type, even with the
      // same fields: those follow their link.
      expect(
        ReceivedTransferTarget.fromPushData({...data, 'type': '26'}),
        isNull,
      );
      expect(
        ReceivedTransferTarget.fromPushData({
          'recipient': recipient,
          'txId': txId,
        }),
        isNull,
      );
      // A device that has not proven the wallet gets a push with no data.
      expect(ReceivedTransferTarget.fromPushData(const {}), isNull);
    });

    test('a destination round-trips the target', () {
      final at = DateTime.fromMillisecondsSinceEpoch(1794819600000);
      final destination = ReceivedTransferTarget(
        recipient: recipient,
        txId: txId,
        receivedAt: at,
      ).toDestination();

      // It travels beside web links, and must not be taken for one.
      expect(isNotificationWebLink(destination), isFalse);

      final target = ReceivedTransferTarget.fromDestination(destination);
      expect(target?.recipient, recipient);
      expect(target?.txId, txId);
      expect(target?.receivedAt, at);
    });

    test('a destination round-trips an artwork, with no transaction too', () {
      final target = ReceivedTransferTarget.fromDestination(
        const ReceivedTransferTarget(
          recipient: recipient,
          txId: txId,
          artworkRoute: '/artwork/MINT1',
        ).toDestination(),
      );
      expect(target?.artworkRoute, '/artwork/MINT1');
      expect(target?.txId, txId);

      final withoutTx = ReceivedTransferTarget.fromDestination(
        const ReceivedTransferTarget(
          recipient: recipient,
          artworkRoute: '/artwork/MINT1',
        ).toDestination(),
      );
      expect(withoutTx?.recipient, recipient);
      expect(withoutTx?.artworkRoute, '/artwork/MINT1');
      expect(withoutTx?.txId, isNull);
    });

    test('a destination without a time round-trips without one', () {
      final target = ReceivedTransferTarget.fromDestination(
        const ReceivedTransferTarget(
          recipient: recipient,
          txId: txId,
        ).toDestination(),
      );
      expect(target?.txId, txId);
      expect(target?.receivedAt, isNull);
    });

    test('route paths and web links are not transfer destinations', () {
      for (final destination in [
        '/',
        '/activity',
        '/activity?tx=$txId',
        '/activity?recipient=$recipient',
        '/artwork/MINT1',
        '/artwork/MINT1?recipient=$recipient&tx=$txId',
        'https://mallow.art/activity?recipient=$recipient&tx=$txId',
      ]) {
        expect(
          ReceivedTransferTarget.fromDestination(destination),
          isNull,
          reason: destination,
        );
      }
    });
  });
}
