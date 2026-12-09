import 'package:flutter_test/flutter_test.dart';
import 'package:mallow_api/mallow_api.dart' as api;
import 'package:mallow_wallet/features/notifications/screens/notifications_screen.dart';
import 'package:mallow_wallet/shared/utils/notification_link.dart';

const _solMint = 'So11111111111111111111111111111111111111112';

Map<String, dynamic> _nft({int? editionNumber}) => {
  'name': 'Sunset',
  'mintAccount': 'MINT1',
  'imageUrl': 'https://img/1.png',
  'editionNumber': ?editionNumber,
};

Map<String, dynamic> _user(String username) => {
  'username': username,
  'addresses': ['ADDR1234567890'],
};

void main() {
  group('money in the body (webapp parity)', () {
    // Every one of these types exists to tell the user how much money moved.
    // A body that names the artwork but drops the amount is the wrong
    // information — the user has to open the artwork to learn what they were
    // outbid by, or what their piece sold for.
    test('outbid states the amount that beat you', () {
      final contents = NotificationContentHelper.getContents(
        api.NotificationType.outbid,
        {'nft': _nft(), 'newBidAmount': 1500000000, 'currencyMint': _solMint},
      );
      expect(contents.message, 'You were outbid on "Sunset" for 1.5 SOL');
    });

    test('artwork sold states buyer and price', () {
      final contents = NotificationContentHelper.getContents(
        api.NotificationType.artworkSold,
        {
          'nft': _nft(),
          'price': 2000000000,
          'currencyMint': _solMint,
          'buyer': 'ADDR1234567890',
          'buyerUser': _user('collector'),
        },
      );
      expect(contents.message, '@collector purchased "Sunset" for 2 SOL');
    });

    test('artwork sold tells the seller what they received', () {
      final contents = NotificationContentHelper.getContents(
        api.NotificationType.artworkSold,
        {
          'nft': _nft(),
          'price': 2000000000,
          'sellerReceived': 1900000000,
          'currencyMint': _solMint,
          'buyer': 'ADDR1234567890',
          'buyerUser': _user('collector'),
        },
      );
      expect(
        contents.message,
        '@collector purchased "Sunset" and you received 1.9 SOL',
      );
    });

    test('auction won, new bid and offers all carry their amount', () {
      String? messageFor(
        api.NotificationType type,
        Map<String, dynamic> data,
      ) => NotificationContentHelper.getContents(type, data).message;

      expect(
        messageFor(api.NotificationType.auctionWon, {
          'nft': _nft(),
          'winningBid': 3000000000,
          'currencyMint': _solMint,
        }),
        contains('3 SOL'),
      );
      expect(
        messageFor(api.NotificationType.newBid, {
          'nft': _nft(),
          'bidAmount': 500000000,
          'currencyMint': _solMint,
          'bidderUser': _user('bidder'),
        }),
        '"Sunset" received a bid for 0.5 SOL from @bidder',
      );
      expect(
        messageFor(api.NotificationType.newHighestOffer, {
          'nft': _nft(),
          'offerAmount': 250000000,
          'currencyMint': _solMint,
          'offererUser': _user('offerer'),
        }),
        '@offerer offered 0.25 SOL on "Sunset"',
      );
      expect(
        messageFor(api.NotificationType.offerAccepted, {
          'nft': _nft(),
          'price': 1000000000,
          'currencyMint': _solMint,
        }),
        'Your offer on "Sunset" was accepted for 1 SOL',
      );
    });

    test('an edition print is named with its edition number', () {
      // Two prints of the same edition produce identical copy without this —
      // the user can't tell which one sold.
      final contents = NotificationContentHelper.getContents(
        api.NotificationType.airdropReceived,
        {'nft': _nft(editionNumber: 7), 'creatorUser': _user('artist')},
      );
      expect(contents.message, 'You received "Sunset #7" from @artist');
    });

    test('an unresolvable actor renders as nothing, never "null"', () {
      final contents = NotificationContentHelper.getContents(
        api.NotificationType.artworkSold,
        {'nft': _nft(), 'price': 1000000000, 'currencyMint': _solMint},
      );
      expect(contents.message, isNot(contains('null')));
    });
  });

  group('tap targets (webapp parity)', () {
    test('artwork-scoped rows link to the artwork', () {
      for (final type in [
        api.NotificationType.gumballPurchased,
        api.NotificationType.jellybeanPurchased,
        api.NotificationType.artworkAddedToGumball,
      ]) {
        final contents = NotificationContentHelper.getContents(type, {
          'nft': _nft(),
          'gumball': {
            'publicKey': 'GUMBALL1',
            'metadata': {'name': 'Bag'},
          },
          'jellybean': {
            'publicKey': 'JELLY1',
            'metadata': {'name': 'Bag'},
          },
          'buyerUser': _user('buyer'),
          'sellerUser': _user('seller'),
        });
        expect(contents.linkPath, '/artwork/MINT1', reason: '$type');
        expect(contents.linkLabel, 'View artwork', reason: '$type');
      }
    });

    test('web-only rows still get a link instead of a dead cell', () {
      // Mobile has no Gumball/Jellybean/store/staking screens; the row must
      // still be tappable (the tap handler routes these to mallow.art).
      final gumball = NotificationContentHelper.getContents(
        api.NotificationType.gumballEnded,
        {
          'gumball': {
            'publicKey': 'GUMBALL1',
            'metadata': {'name': 'Bag'},
          },
        },
      );
      expect(gumball.linkPath, '/gumball/GUMBALL1');

      final staking = NotificationContentHelper.getContents(
        api.NotificationType.newStakingRewards,
        {
          'smoresEarned': 12.4,
          'season': {'label': 'Season 2'},
        },
      );
      expect(staking.linkPath, '/stake');
      expect(staking.message, contains('12 SMORES'));

      final product = NotificationContentHelper.getContents(
        api.NotificationType.storeProductSold,
        {
          'storeProduct': {'sku': 'shirt.blue', 'name': 'Shirt'},
          'price': 1000000000,
          'currencyMint': _solMint,
          'buyerUser': _user('buyer'),
        },
      );
      expect(product.linkPath, '/product/shirt_blue');
      expect(product.message, '@buyer bought "Shirt" for 1 SOL');
    });

    test('social rows link to the actor by username when there is one', () {
      final contents = NotificationContentHelper.getContents(
        api.NotificationType.newFollower,
        {'actorUser': _user('artist')},
      );
      expect(contents.linkPath, '/u/artist');

      final noUsername = NotificationContentHelper.getContents(
        api.NotificationType.newFollower,
        {
          'actorUser': {
            'addresses': ['ADDR1234567890'],
          },
        },
      );
      expect(noUsername.linkPath, '/a/ADDR1234567890');
    });

    test('a comment on a non-artwork is labelled by its own content type', () {
      final contents = NotificationContentHelper.getContents(
        api.NotificationType.newComment,
        {
          'actorUser': _user('artist'),
          'targetContent': {'id': 'GUMBALL1', 'type': 'gumball'},
          'contentInfo': {
            'title': 'Bag',
            'url': 'https://mallow.art/gumball/GUMBALL1',
          },
          'actorComment': 'nice',
        },
      );
      expect(contents.title, '@artist commented on "Bag"');
      expect(contents.linkLabel, 'View Gumball');
      expect(contents.linkPath, 'https://mallow.art/gumball/GUMBALL1');
    });

    test('a reply to a comment says so', () {
      final contents = NotificationContentHelper.getContents(
        api.NotificationType.newComment,
        {
          'actorUser': _user('artist'),
          'targetContent': {'id': 'C1', 'type': 'comment'},
          'contentInfo': {'title': 'Sunset'},
          'actorComment': 'agreed',
        },
      );
      expect(contents.title, '@artist replied to your comment');
    });
  });

  group('unknown notification type', () {
    test('degrades one cell instead of blanking the list', () {
      // A new backend enum decodes to NotificationType.unknown; this row must
      // still render so its neighbours survive.
      final contents = NotificationContentHelper.getContents(
        api.NotificationType.unknown,
        const {},
      );
      expect(contents.title, 'Notification');
      expect(contents.message, 'Unable to display notification');
      expect(contents.linkPath, isNull);
    });

    test('an unknown wire value decodes to unknown rather than throwing', () {
      final item = api.NotificationItem.fromJson({
        'id': 1,
        'type': 9999,
        'data': <String, dynamic>{},
        'createdAt': DateTime.utc(2026).toIso8601String(),
      });
      expect(item.type, api.NotificationType.unknown);
    });
  });

  // WHY: the backend renders the push for a received transfer, and this row
  // is the same notification read later in the app. The two must say the same
  // thing, so each sentence below is worded as the push is. A shortened
  // address is the one difference: the push joins its ends with three full
  // stops ("SENDE...ZZZZZ"), the app with its own ellipsis character
  // ("SENDE…ZZZZZ"), and what is pinned here is the app's.
  group('received transfers', () {
    const senderAddress = 'SENDERaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaZZZZZ';

    Map<String, dynamic> token({String? sender, Map<String, dynamic>? user}) =>
        {
          'chain': 'solana',
          'recipient': 'RECIPIENT',
          'kind': 'token',
          'amount': '25000000',
          'currencyMint': 'EPjFWdd5AufqSSqeM2qN1xzybapC8G4wEGGkZwyTDt1v',
          'amountText': '25 USDC',
          'sender': ?sender,
          'senderUser': ?user,
        };

    NotificationContents contentsOf(Map<String, dynamic> data) =>
        NotificationContentHelper.getContents(
          api.NotificationType.assetReceived,
          data,
        );

    test('wire value 53 decodes to assetReceived', () {
      final item = api.NotificationItem.fromJson({
        'id': 1,
        'type': 53,
        'data': token(),
        'createdAt': DateTime.utc(2026).toIso8601String(),
      });
      expect(item.type, api.NotificationType.assetReceived);
    });

    test('the two backend types before it still decode to unknown', () {
      // 51 and 52 have no row in this build. Giving 53 a name must not shift
      // either of them onto it.
      for (final type in [51, 52]) {
        final item = api.NotificationItem.fromJson({
          'id': 1,
          'type': type,
          'data': <String, dynamic>{},
          'createdAt': DateTime.utc(2026).toIso8601String(),
        });
        expect(item.type, api.NotificationType.unknown);
      }
    });

    test('a token names the amount as the backend formatted it', () {
      final contents = contentsOf(
        token(sender: senderAddress, user: _user('sender')),
      );
      expect(contents.title, 'Transfer received');
      expect(contents.message, 'You received 25 USDC from @sender');
    });

    test('a sender profile with no username shows its address', () {
      final contents = contentsOf(
        token(
          sender: senderAddress,
          user: {
            'addresses': ['PROFILEaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaZZZZZ'],
          },
        ),
      );
      expect(contents.message, 'You received 25 USDC from PROFI…ZZZZZ');
    });

    test('a sender with no profile shows the sending address', () {
      final contents = contentsOf(token(sender: senderAddress));
      expect(contents.message, 'You received 25 USDC from SENDE…ZZZZZ');
    });

    test('no single sender ends the sentence at what was received', () {
      expect(contentsOf(token()).message, 'You received 25 USDC');
      expect(
        contentsOf(token(sender: '', user: {'username': ''})).message,
        'You received 25 USDC',
      );
    });

    test('a token row links nowhere, so a tap opens nothing', () {
      final contents = contentsOf(token(sender: senderAddress));
      expect(contents.linkPath, isNull);
      expect(contents.linkLabel, isNull);
      expect(contents.imageUrl, isNull);
      expect(resolveNotificationLink(contents.linkPath), isNull);
    });

    test('a row that names its transaction says it opens the transfer', () {
      // The tap opens the receiving wallet's activity on the transaction.
      // There is still no link path: nothing here may resolve to the website.
      final tokenRow = contentsOf({...token(), 'txId': 'TX1'});
      expect(tokenRow.linkLabel, 'View transfer');
      expect(tokenRow.linkPath, isNull);

      final several = contentsOf({
        'kind': 'multiple',
        'count': 3,
        'recipient': 'RECIPIENT',
        'txId': 'TX1',
      });
      expect(several.linkLabel, 'View transfer');
      expect(several.linkPath, isNull);
    });

    test('an artwork row opens the artwork, transaction or not', () {
      final artwork = contentsOf({
        'kind': 'nft',
        'recipient': 'RECIPIENT',
        'txId': 'TX1',
        'nft': _nft(),
      });
      expect(artwork.linkLabel, 'View artwork');
      expect(artwork.linkPath, '/artwork/MINT1');

      // With no artwork to open, the transaction is what is left.
      final unnamed = contentsOf({
        'kind': 'nft',
        'recipient': 'RECIPIENT',
        'txId': 'TX1',
      });
      expect(unnamed.linkLabel, 'View transfer');
      expect(unnamed.linkPath, isNull);
    });

    test('an artwork is named with its edition, pictured and linked', () {
      final contents = contentsOf({
        'chain': 'solana',
        'recipient': 'RECIPIENT',
        'kind': 'nft',
        'sender': senderAddress,
        'senderUser': _user('sender'),
        'nft': _nft(editionNumber: 4),
      });
      expect(contents.title, 'Artwork received');
      expect(contents.message, 'You received "Sunset #4" from @sender');
      expect(contents.imageUrl, 'https://img/1.png');
      expect(contents.linkPath, '/artwork/MINT1');
      expect(contents.linkLabel, 'View artwork');
      expect(resolveNotificationLink(contents.linkPath), '/artwork/MINT1');
    });

    test('an artwork with no sender and no image still renders', () {
      final contents = contentsOf({
        'kind': 'nft',
        'nft': {'name': 'Sunset', 'mintAccount': 'MINT1'},
      });
      expect(contents.message, 'You received "Sunset"');
      expect(contents.imageUrl, isNull);
      expect(contents.linkPath, '/artwork/MINT1');
    });

    test('several assets are counted, with and without a sender', () {
      final withSender = contentsOf({
        'kind': 'multiple',
        'count': 3,
        'sender': senderAddress,
      });
      expect(withSender.title, 'Transfer received');
      expect(withSender.message, 'You received 3 assets from SENDE…ZZZZZ');
      expect(withSender.linkPath, isNull);
      expect(resolveNotificationLink(withSender.linkPath), isNull);

      final without = contentsOf({'kind': 'multiple', 'count': 3});
      expect(without.message, 'You received 3 assets');
    });

    test('a payload missing its body keeps the title', () {
      // Every body field is optional on the wire. The row must not print
      // "null", and must not rebuild an amount the backend did not format.
      expect(contentsOf({'kind': 'token', 'amount': '5'}).message, isNull);
      expect(contentsOf({'kind': 'multiple'}).message, isNull);
      expect(contentsOf({'kind': 'nft'}).message, isNull);
      expect(contentsOf({'kind': 'nft'}).title, 'Artwork received');
      expect(contentsOf(const {}).title, 'Transfer received');
    });
  });

  // WHY: these six types (wire values 45-50) shipped on the backend while this
  // client still stopped at 44, so every one of them rendered as the "Unable to
  // display notification" placeholder. The copy mirrors the backend's
  // notification handlers so the in-app row and the push that accompanies it
  // say the same thing.
  group('subscription notifications (webapp parity)', () {
    test('a listed artwork states creator, name and price', () {
      final contents = NotificationContentHelper.getContents(
        api.NotificationType.subscribedCreatorListedArtwork,
        {
          'creatorUser': _user('artist'),
          'nft': _nft(),
          'price': 3000000000,
          'currencyMint': _solMint,
          'listingType': 'buy-now',
        },
      );
      expect(contents.title, '@artist listed new work');
      expect(contents.message, '"Sunset" for 3 SOL');
      expect(contents.linkPath, '/artwork/MINT1');
    });

    test('an auction listing says "Starting at", not "for"', () {
      // A reserve price is not a sale price. Saying "for" would tell the user
      // the piece costs the reserve, which is the one number it is guaranteed
      // not to sell at.
      final contents = NotificationContentHelper.getContents(
        api.NotificationType.subscribedCreatorListedArtwork,
        {
          'creatorUser': _user('artist'),
          'nft': _nft(),
          'price': 1000000000,
          'currencyMint': _solMint,
          'listingType': 'auction',
        },
      );
      expect(contents.message, '"Sunset" Starting at 1 SOL');
    });

    test('a raffle listing prices the ticket, not the artwork', () {
      final contents = NotificationContentHelper.getContents(
        api.NotificationType.subscribedCreatorListedArtwork,
        {
          'creatorUser': _user('artist'),
          'nft': _nft(),
          'price': 500000000,
          'currencyMint': _solMint,
          'listingType': 'raffle',
        },
      );
      expect(contents.message, '"Sunset" Tickets 0.5 SOL');
    });

    test('a grouped drop names the group and says "from"', () {
      // The payload carries the drop's CHEAPEST tier, so "for" would quote one
      // tier's price as the whole drop's.
      final contents = NotificationContentHelper.getContents(
        api.NotificationType.subscribedCreatorListedArtwork,
        {
          'creatorUser': _user('artist'),
          'nft': _nft(),
          'price': 1000000000,
          'currencyMint': _solMint,
          'listingType': 'buy-now',
          'groupName': 'Winter Set',
          'itemCount': 4,
        },
      );
      expect(contents.message, '"Winter Set" — 4 works, from 1 SOL');
    });

    test('a one-item group is not pluralised', () {
      final contents = NotificationContentHelper.getContents(
        api.NotificationType.subscribedCreatorListedArtwork,
        {
          'creatorUser': _user('artist'),
          'nft': _nft(),
          'price': 1000000000,
          'currencyMint': _solMint,
          'listingType': 'buy-now',
          'groupName': 'Solo',
          'itemCount': 1,
        },
      );
      expect(contents.message, '"Solo" — 1 work, from 1 SOL');
    });

    test('a gumball launch renders name and UTC start', () {
      final contents = NotificationContentHelper.getContents(
        api.NotificationType.subscribedCreatorGumballLive,
        {
          'creatorUser': _user('artist'),
          'gumball': {
            'publicKey': 'GUM1',
            'metadata': {'name': 'Candy'},
          },
          'startsAt': '2026-01-02T15:04:00.000Z',
        },
      );
      expect(contents.title, '@artist launched a Gumball');
      expect(contents.message, '"Candy" — Starts Jan 2 at 3:04 PM UTC');
      expect(contents.linkPath, '/gumball/GUM1');
    });

    test('a gumball with no start date drops that half of the body', () {
      // A machine can match the upcoming filter with no start date at all, so
      // the date is never assumed.
      final contents = NotificationContentHelper.getContents(
        api.NotificationType.subscribedCreatorGumballLive,
        {
          'creatorUser': _user('artist'),
          'gumball': {
            'publicKey': 'GUM1',
            'metadata': {'name': 'Candy'},
          },
        },
      );
      expect(contents.message, '"Candy"');
    });

    test('a jellybean launch links to the jellybean', () {
      final contents = NotificationContentHelper.getContents(
        api.NotificationType.subscribedCreatorJellybeanLive,
        {
          'creatorUser': _user('artist'),
          'jellybean': {
            'publicKey': 'JB1',
            'metadata': {'name': 'Beans'},
          },
        },
      );
      expect(contents.title, '@artist launched a jellybean');
      expect(contents.message, '"Beans"');
      expect(contents.linkPath, '/jellybean/JB1');
    });

    test('a post carries its title and post link', () {
      final contents = NotificationContentHelper.getContents(
        api.NotificationType.subscribedCreatorPosted,
        {
          'creatorUser': _user('artist'),
          'postId': 'POST1',
          'title': 'Studio update',
        },
      );
      expect(contents.title, '@artist posted');
      expect(contents.message, 'Studio update');
      expect(contents.linkPath, '/p/POST1');
    });

    test('a single new subscriber links to their profile', () {
      final contents = NotificationContentHelper.getContents(
        api.NotificationType.newSubscriber,
        {'actorUser': _user('fan')},
      );
      expect(contents.title, '@fan subscribed to you');
      expect(contents.linkPath, '/u/fan');
    });

    test('grouped subscribers count the others, not the total', () {
      // actorCount is the total; the copy names one actor and counts the rest.
      final contents = NotificationContentHelper.getContents(
        api.NotificationType.newSubscribers,
        {'actorUser': _user('fan'), 'actorCount': 3},
      );
      expect(contents.title, '@fan and 2 others subscribed to you');
    });

    test('exactly two subscribers reads "1 other", singular', () {
      final contents = NotificationContentHelper.getContents(
        api.NotificationType.newSubscribers,
        {'actorUser': _user('fan'), 'actorCount': 2},
      );
      expect(contents.title, '@fan and 1 other subscribed to you');
    });

    test('a malformed payload degrades to the de-camel-cased title', () {
      // Every accessor casts blind, so the blanket catch is what keeps one bad
      // payload from blanking the row.
      final contents = NotificationContentHelper.getContents(
        api.NotificationType.subscribedCreatorListedArtwork,
        const {'nft': 'not-a-map'},
      );
      expect(contents.title, 'Subscribed Creator Listed Artwork');
    });
  });
}
