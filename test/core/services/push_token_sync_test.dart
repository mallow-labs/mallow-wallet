import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mallow_wallet/core/config/environment.dart';
import 'package:mallow_wallet/core/models/account.dart';
import 'package:mallow_wallet/core/network/auth_service.dart';
import 'package:mallow_wallet/core/services/preferences_service.dart';
import 'package:mallow_wallet/core/services/push_notification_service.dart';
import 'package:mallow_wallet/core/services/wallet_repository.dart';
import 'package:mallow_wallet/di.dart';
import 'package:mocktail/mocktail.dart';

class _MockPrefs extends Mock implements PreferencesService {}

class _MockWallets extends Mock implements WalletRepository {}

class _MockAuth extends Mock implements AuthService {}

/// Captures every `/v1/deviceToken/sync` body, so the test can assert what the
/// device claimed rather than how it got there.
class _CapturingAdapter implements HttpClientAdapter {
  final List<Map<String, dynamic>> syncs = [];
  final List<String?> cookies = [];
  int status = 200;
  String result = '{"success":true,"unproven":[]}';

  /// What the post after the first answers, when it differs.
  String? resultAfterFirst;
  int? statusAfterFirst;

  /// While set, a post is not answered until this completes, so a test can act
  /// while it is in flight.
  Completer<void>? hold;

  /// The most posts that were in flight at one time.
  int maxInFlight = 0;
  int _inFlight = 0;

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    if (options.path.endsWith('/v1/deviceToken/sync')) {
      syncs.add(Map<String, dynamic>.from(options.data as Map));
      cookies.add(options.headers['Cookie'] as String?);
    }
    // Chosen when the request arrives, whenever it is answered.
    final later = syncs.length > 1;
    final body = '{"result":${later ? resultAfterFirst ?? result : result}}';
    final statusCode = later ? statusAfterFirst ?? status : status;
    maxInFlight = math.max(maxInFlight, ++_inFlight);
    try {
      await hold?.future;
    } finally {
      _inFlight--;
    }
    return ResponseBody.fromString(
      body,
      statusCode,
      headers: {
        Headers.contentTypeHeader: [Headers.jsonContentType],
      },
    );
  }

  @override
  void close({bool force = false}) {}
}

/// The service with the OS permission answered by the test: the real read goes
/// to Firebase, which a hermetic run does not have.
class _Service extends PushNotificationService {
  _Service(super.dio, super.wallets, super.prefs);

  bool authorized = true;
  int authorizationReads = 0;

  @override
  Future<bool> isAuthorized() async {
    authorizationReads++;
    return authorized;
  }
}

WalletInfo _wallet(String address, {WalletType type = WalletType.hd}) =>
    WalletInfo(
      id: 'id-$address',
      address: address,
      name: address,
      walletType: type,
      chain: 'solana',
    );

void main() {
  late _MockPrefs prefs;
  late _MockWallets wallets;
  late _CapturingAdapter adapter;
  late Dio dio;

  setUp(() {
    Config.debugOverrides['API_BASE_URL'] = 'https://api.test';
    prefs = _MockPrefs();
    wallets = _MockWallets();
    adapter = _CapturingAdapter();
    dio = Dio()..httpClientAdapter = adapter;
    when(() => prefs.pushNotificationsEnabled).thenReturn(true);
    when(() => prefs.pushTransfersEnabled).thenReturn(true);
    when(() => wallets.walletsRevision).thenReturn(ValueNotifier(0));
  });

  tearDown(Config.debugOverrides.clear);

  PushNotificationService build() =>
      PushNotificationService(dio, wallets, prefs);

  // WHY: the whole contract is "this token maps to the wallets on this device".
  // Every test below is one clause of that sentence.
  group('syncAddresses', () {
    test('sends every wallet the device can sign for', () async {
      when(
        wallets.getAllWallets,
      ).thenAnswer((_) async => [_wallet('AAA'), _wallet('BBB')]);

      await build().debugSyncWithToken('tok-1');

      expect(adapter.syncs.single['token'], 'tok-1');
      expect(adapter.syncs.single['addresses'], ['AAA', 'BBB']);
    });

    test('excludes view-only wallets', () async {
      // A view-only wallet is an address the user is watching, not holding.
      // Registering it would deliver its owner's sales and offers to a stranger.
      when(wallets.getAllWallets).thenAnswer(
        (_) async => [
          _wallet('MINE'),
          _wallet('WATCHED', type: WalletType.viewOnly),
        ],
      );

      await build().debugSyncWithToken('tok-1');

      expect(adapter.syncs.single['addresses'], ['MINE']);
    });

    test('sends an empty set when the device holds no wallets', () async {
      // A wipe deletes every wallet; the resulting sync is what tells the
      // backend to stop pushing to this handset.
      when(wallets.getAllWallets).thenAnswer((_) async => []);

      await build().debugSyncWithToken('tok-1');

      expect(adapter.syncs.single['addresses'], isEmpty);
    });

    test('re-sends the full set after a wallet is removed', () async {
      // Full replace is the mechanism: the device re-states what it still has
      // and the server drops the rest. No delete call exists.
      final service = build();
      when(
        wallets.getAllWallets,
      ).thenAnswer((_) async => [_wallet('AAA'), _wallet('BBB')]);
      await service.debugSyncWithToken('tok-1');

      when(wallets.getAllWallets).thenAnswer((_) async => [_wallet('AAA')]);
      await service.debugSyncWithToken('tok-1');

      expect(adapter.syncs.map((s) => s['addresses']), [
        ['AAA', 'BBB'],
        ['AAA'],
      ]);
    });

    test('does not re-post when nothing changed', () async {
      // Wallet renames and reorders bump the same revision counter, so an
      // unconditional POST would put the app on the network for every edit.
      final service = build();
      when(wallets.getAllWallets).thenAnswer((_) async => [_wallet('AAA')]);

      await service.debugSyncWithToken('tok-1');
      await service.debugSyncWithToken('tok-1');

      expect(adapter.syncs, hasLength(1));
    });

    test(
      'retries after a failed sync instead of treating it as done',
      () async {
        // The fingerprint is recorded on success only; a device that lost one
        // call must not stay wrong until its wallets change again.
        final service = build();
        when(wallets.getAllWallets).thenAnswer((_) async => [_wallet('AAA')]);

        adapter.status = 500;
        await service.debugSyncWithToken('tok-1');
        adapter.status = 200;
        await service.debugSyncWithToken('tok-1');

        expect(adapter.syncs, hasLength(2));
      },
    );

    test('syncs again while an address is unproven', () async {
      // Its pushes say nothing until a sync carries its proof, so an unchanged
      // wallet set is not done with yet.
      final service = build();
      when(wallets.getAllWallets).thenAnswer((_) async => [_wallet('AAA')]);

      adapter.result = '{"success":true,"unproven":["AAA"]}';
      await service.debugSyncWithToken('tok-1');
      adapter.result = '{"success":true,"unproven":[]}';
      await service.debugSyncWithToken('tok-1');
      await service.debugSyncWithToken('tok-1');

      expect(adapter.syncs, hasLength(2));
    });

    test('treats a response with no unproven list as done', () async {
      final service = build();
      when(wallets.getAllWallets).thenAnswer((_) async => [_wallet('AAA')]);

      adapter.result = '{"success":true}';
      await service.debugSyncWithToken('tok-1');
      await service.debugSyncWithToken('tok-1');

      expect(adapter.syncs, hasLength(1));
    });

    group('wallet proofs', () {
      late _MockAuth auth;

      setUp(() {
        auth = _MockAuth();
        sl.registerSingleton<AuthService>(auth);
        when(
          () => auth.discardWalletProof(any(), any()),
        ).thenAnswer((_) async {});
        when(
          () => auth.storedWalletProofCookie(any()),
        ).thenAnswer((_) async => null);
        when(
          () => auth.signWalletProofCookie(any()),
        ).thenAnswer((inv) async => 'signed-${inv.positionalArguments.first}');
      });

      tearDown(() => sl.unregister<AuthService>());

      void serverSaysUnproven(List<String> addresses) {
        adapter.result = jsonEncode({'success': true, 'unproven': addresses});
      }

      test(
        'reads and signs nothing when the backend holds every proof',
        () async {
          when(wallets.getAllWallets).thenAnswer((_) async => [_wallet('AAA')]);

          await build().debugSyncWithToken('tok-1');

          verifyNever(() => auth.storedWalletProofCookie(any()));
          verifyNever(() => auth.signWalletProofCookie(any()));
          expect(adapter.syncs, hasLength(1));
        },
      );

      test(
        'sends a proof only on the request after the backend asks',
        () async {
          when(wallets.getAllWallets).thenAnswer((_) async => [_wallet('AAA')]);
          when(
            () => auth.storedWalletProofCookie('AAA'),
          ).thenAnswer((_) async => 'stored-AAA');
          serverSaysUnproven(['AAA']);

          await build().debugSyncWithToken('tok-1');

          expect(adapter.cookies, [null, 'stored-AAA']);
          verifyNever(() => auth.signWalletProofCookie(any()));
        },
      );

      test('caps the proofs on one request, however many wallets', () async {
        // Each is about 300 bytes, and servers refuse a header that grows too
        // large. The whole list on one request would fail it, every time.
        final all = [for (var i = 10; i < 40; i++) 'W$i'];
        when(
          wallets.getAllWallets,
        ).thenAnswer((_) async => [for (final a in all) _wallet(a)]);
        when(
          () => auth.storedWalletProofCookie(any()),
        ).thenAnswer((inv) async => 'stored-${inv.positionalArguments.first}');
        serverSaysUnproven(all);

        await build().debugSyncWithToken('tok-1');

        expect(adapter.cookies.last!.split('; '), hasLength(8));
      });

      test('finishes a capped set over later syncs', () async {
        final service = build();
        when(
          wallets.getAllWallets,
        ).thenAnswer((_) async => [_wallet('AAA'), _wallet('BBB')]);
        when(
          () => auth.storedWalletProofCookie(any()),
        ).thenAnswer((inv) async => 'stored-${inv.positionalArguments.first}');
        serverSaysUnproven(['BBB']);

        await service.debugSyncWithToken('tok-1');
        expect(adapter.cookies.last, 'stored-BBB');

        serverSaysUnproven([]);
        await service.debugSyncWithToken('tok-1');
        final posts = adapter.syncs.length;
        await service.debugSyncWithToken('tok-1');

        expect(adapter.syncs, hasLength(posts));
      });

      test('discards a stored proof the backend refused', () async {
        // Its local expiry says nothing about a proof from before the format
        // changed. Left stored it would be resent until it expired.
        when(wallets.getAllWallets).thenAnswer(
          (_) async => [_wallet('AAA'), _wallet('BBB'), _wallet('CCC')],
        );
        when(() => auth.storedWalletProofCookie(any())).thenAnswer((inv) async {
          final address = inv.positionalArguments.first;
          return address == 'CCC' ? null : 'stored-$address';
        });
        when(
          () => auth.signWalletProofCookie('CCC'),
        ).thenAnswer((_) async => null);
        serverSaysUnproven(['AAA', 'BBB', 'CCC']);
        adapter.resultAfterFirst = jsonEncode({
          'success': true,
          'unproven': ['AAA', 'CCC'],
        });

        await build().debugSyncWithToken('tok-1');

        verify(() => auth.discardWalletProof('AAA', 'stored-AAA')).called(1);
        // BBB was accepted, and CCC was never sent a proof.
        verifyNever(() => auth.discardWalletProof('BBB', any()));
        verifyNever(() => auth.discardWalletProof('CCC', any()));
      });

      test('keeps the proofs when the post carrying them failed', () async {
        when(wallets.getAllWallets).thenAnswer((_) async => [_wallet('AAA')]);
        when(
          () => auth.storedWalletProofCookie(any()),
        ).thenAnswer((_) async => 'stored-AAA');
        serverSaysUnproven(['AAA']);
        adapter.statusAfterFirst = 500;

        await build().debugSyncWithToken('tok-1');

        verifyNever(() => auth.discardWalletProof(any(), any()));
      });

      test('still syncs the wallet set when a proof lookup throws', () async {
        // A removed wallet must stop receiving push whatever else is true.
        when(wallets.getAllWallets).thenAnswer((_) async => [_wallet('AAA')]);
        when(
          () => auth.storedWalletProofCookie(any()),
        ).thenThrow(StateError('secure storage'));
        serverSaysUnproven(['AAA']);

        await build().debugSyncWithToken('tok-1');

        expect(adapter.syncs.single['addresses'], ['AAA']);
      });

      test(
        'posts nothing after the proofs when push went off meanwhile',
        () async {
          when(wallets.getAllWallets).thenAnswer((_) async => [_wallet('AAA')]);
          when(() => auth.signWalletProofCookie('AAA')).thenAnswer((_) async {
            when(() => prefs.pushNotificationsEnabled).thenReturn(false);
            return 'signed-AAA';
          });
          serverSaysUnproven(['AAA']);

          await build().debugSyncWithToken('tok-1');

          expect(adapter.syncs, hasLength(1));
        },
      );

      test('posts the wallet set as it is after the proofs', () async {
        when(
          wallets.getAllWallets,
        ).thenAnswer((_) async => [_wallet('AAA'), _wallet('BBB')]);
        when(() => auth.signWalletProofCookie('AAA')).thenAnswer((_) async {
          when(wallets.getAllWallets).thenAnswer((_) async => [_wallet('AAA')]);
          return 'signed-AAA';
        });
        serverSaysUnproven(['AAA']);

        await build().debugSyncWithToken('tok-1');

        expect(adapter.syncs.last['addresses'], ['AAA']);
      });

      test('uses a hardware wallet\'s proof on disk but never signs', () async {
        // Its proof needs an approval on the device, and a sync has no user
        // action behind it to ask for one.
        when(wallets.getAllWallets).thenAnswer(
          (_) async => [
            _wallet('LEDGER_A', type: WalletType.ledger),
            _wallet('LEDGER_B', type: WalletType.ledger),
          ],
        );
        when(
          () => auth.storedWalletProofCookie('LEDGER_A'),
        ).thenAnswer((_) async => 'stored-LEDGER_A');
        serverSaysUnproven(['LEDGER_A', 'LEDGER_B']);

        await build().debugSyncWithToken('tok-1');

        verifyNever(() => auth.signWalletProofCookie(any()));
        expect(adapter.cookies.last, 'stored-LEDGER_A');
      });

      test(
        'signs for a few wallets per sync, to stay under the rate limit',
        () async {
          final all = [for (var i = 0; i < 9; i++) 'W$i'];
          when(
            wallets.getAllWallets,
          ).thenAnswer((_) async => [for (final a in all) _wallet(a)]);
          serverSaysUnproven(all);

          await build().debugSyncWithToken('tok-1');

          verify(() => auth.signWalletProofCookie(any())).called(4);
        },
      );

      test('does not spend the budget on wallets that yield no proof', () async {
        // A social row whose key needs a re-login answers null without a request.
        final all = [for (var i = 0; i < 9; i++) 'W$i'];
        when(
          wallets.getAllWallets,
        ).thenAnswer((_) async => [for (final a in all) _wallet(a)]);
        for (final a in all.take(4)) {
          when(
            () => auth.signWalletProofCookie(a),
          ).thenAnswer((_) async => null);
        }
        serverSaysUnproven(all);

        await build().debugSyncWithToken('tok-1');

        expect(adapter.cookies.last, startsWith('signed-W4'));
      });

      test('stops signing after repeated failures', () async {
        final all = [for (var i = 0; i < 9; i++) 'W$i'];
        when(
          wallets.getAllWallets,
        ).thenAnswer((_) async => [for (final a in all) _wallet(a)]);
        when(
          () => auth.signWalletProofCookie(any()),
        ).thenThrow(StateError('rate limited'));
        serverSaysUnproven(all);

        await build().debugSyncWithToken('tok-1');

        verify(() => auth.signWalletProofCookie(any())).called(4);
      });
    });

    test('sends nothing while push is switched off', () async {
      when(() => prefs.pushNotificationsEnabled).thenReturn(false);
      when(wallets.getAllWallets).thenAnswer((_) async => [_wallet('AAA')]);

      await build().syncAddresses();

      expect(adapter.syncs, isEmpty);
    });

    test(
      'turning push off during a sync posts the empty set after it',
      () async {
        // Sent beside the sync, the two could arrive in either order, and the
        // wallets landing last would leave a device that asked for no push
        // registered.
        final service = build();
        when(
          wallets.getAllWallets,
        ).thenAnswer((_) async => [_wallet('AAA'), _wallet('BBB')]);
        await service.debugSyncWithToken('tok-1');

        adapter.hold = Completer<void>();
        when(wallets.getAllWallets).thenAnswer((_) async => [_wallet('AAA')]);
        final sync = service.syncAddresses();
        await pumpEventQueue();
        expect(adapter.syncs, hasLength(2));

        when(() => prefs.pushNotificationsEnabled).thenReturn(false);
        final off = service.unregister();
        await pumpEventQueue();
        expect(adapter.syncs, hasLength(2));

        adapter.hold!.complete();
        await Future.wait([sync, off]);

        expect(adapter.syncs.last['addresses'], isEmpty);
        expect(adapter.maxInFlight, 1);
      },
    );

    // WHY: the Transfers switch is a device setting the backend stores from
    // the sync body. It keeps its stored value for a request without the
    // field, so a build that has the switch must state it every time, and a
    // toggle (which changes neither the token nor the wallets) must not be
    // mistaken for "nothing changed".
    group('the Transfers switch', () {
      test('every sync states the switch', () async {
        when(wallets.getAllWallets).thenAnswer((_) async => [_wallet('AAA')]);

        await build().debugSyncWithToken('tok-1');

        expect(adapter.syncs.single['transfers'], isTrue);
      });

      test('states it off when the user turned it off', () async {
        when(() => prefs.pushTransfersEnabled).thenReturn(false);
        when(wallets.getAllWallets).thenAnswer((_) async => [_wallet('AAA')]);

        await build().debugSyncWithToken('tok-1');

        expect(adapter.syncs.single['transfers'], isFalse);
      });

      test('a toggle re-posts an unchanged wallet set', () async {
        final service = build();
        when(wallets.getAllWallets).thenAnswer((_) async => [_wallet('AAA')]);
        await service.debugSyncWithToken('tok-1');

        when(() => prefs.pushTransfersEnabled).thenReturn(false);
        await service.syncAddresses();
        // And is then done: the new value is what was confirmed.
        await service.syncAddresses();

        when(() => prefs.pushTransfersEnabled).thenReturn(true);
        await service.syncAddresses();

        expect(adapter.syncs.map((s) => s['transfers']), [true, false, true]);
        expect(adapter.syncs.map((s) => s['addresses']), everyElement(['AAA']));
      });

      // WHY: the switch can be tapped faster than a post returns. The backend
      // keeps whatever arrives last, so the last value the switch showed has to
      // be the last one posted, and no two posts may be in flight together.
      test(
        'a toggle made while a post is in flight is posted after it',
        () async {
          final service = build();
          when(wallets.getAllWallets).thenAnswer((_) async => [_wallet('AAA')]);
          await service.debugSyncWithToken('tok-1');

          // Off, then on again before the first post is answered. Neither sync
          // is awaited, as two taps are not.
          adapter.hold = Completer<void>();
          when(() => prefs.pushTransfersEnabled).thenReturn(false);
          final off = service.syncAddresses();
          await pumpEventQueue();
          expect(adapter.syncs.last['transfers'], isFalse);

          when(() => prefs.pushTransfersEnabled).thenReturn(true);
          final on = service.syncAddresses();
          await pumpEventQueue();
          // It waits its turn: the first post is still unanswered.
          expect(adapter.syncs, hasLength(2));

          adapter.hold!.complete();
          await Future.wait([off, on]);

          expect(adapter.syncs.map((s) => s['transfers']), [true, false, true]);
          expect(adapter.maxInFlight, 1);
        },
      );

      test('toggles made during one post share the next, which states the '
          'last', () async {
        final service = build();
        when(wallets.getAllWallets).thenAnswer((_) async => [_wallet('AAA')]);
        await service.debugSyncWithToken('tok-1');

        adapter.hold = Completer<void>();
        when(() => prefs.pushTransfersEnabled).thenReturn(false);
        final pending = [service.syncAddresses()];
        await pumpEventQueue();
        for (final value in [true, false, true, false]) {
          when(() => prefs.pushTransfersEnabled).thenReturn(value);
          pending.add(service.syncAddresses());
          await pumpEventQueue();
        }

        adapter.hold!.complete();
        await Future.wait(pending);

        // The post in flight already said off, so the one after it has
        // nothing to add.
        expect(adapter.syncs.map((s) => s['transfers']), [true, false]);

        adapter.hold = Completer<void>();
        when(() => prefs.pushTransfersEnabled).thenReturn(true);
        pending.add(service.syncAddresses());
        await pumpEventQueue();
        for (final value in [false, true, false, true]) {
          when(() => prefs.pushTransfersEnabled).thenReturn(value);
          pending.add(service.syncAddresses());
          await pumpEventQueue();
        }

        adapter.hold!.complete();
        await Future.wait(pending);

        expect(adapter.syncs.map((s) => s['transfers']), [true, false, true]);
        expect(adapter.maxInFlight, 1);
      });

      test('toggles never overlap while an address is unproven', () async {
        // Nothing is skipped then, since an unproven set is never recorded as
        // done. Both posts go out, so they have to go out one after the other.
        final service = build();
        when(wallets.getAllWallets).thenAnswer((_) async => [_wallet('AAA')]);
        adapter.result = '{"success":true,"unproven":["AAA"]}';
        await service.debugSyncWithToken('tok-1');

        adapter.hold = Completer<void>();
        when(() => prefs.pushTransfersEnabled).thenReturn(false);
        final off = service.syncAddresses();
        await pumpEventQueue();
        when(() => prefs.pushTransfersEnabled).thenReturn(true);
        final on = service.syncAddresses();
        await pumpEventQueue();
        expect(adapter.syncs, hasLength(2));

        adapter.hold!.complete();
        await Future.wait([off, on]);

        expect(adapter.syncs.map((s) => s['transfers']), [true, false, true]);
        expect(adapter.maxInFlight, 1);
      });

      test('a toggle back after a post that got no answer is posted', () async {
        // The backend may have stored the value whose answer was lost, so the
        // set confirmed before it is no longer known to be what it holds.
        final service = build();
        when(wallets.getAllWallets).thenAnswer((_) async => [_wallet('AAA')]);
        await service.debugSyncWithToken('tok-1');

        when(() => prefs.pushTransfersEnabled).thenReturn(false);
        adapter.statusAfterFirst = 502;
        await service.syncAddresses();
        adapter.statusAfterFirst = 200;
        when(() => prefs.pushTransfersEnabled).thenReturn(true);
        await service.syncAddresses();

        expect(adapter.syncs.map((s) => s['transfers']), [true, false, true]);
      });

      test('the post that carries the proofs states it too', () async {
        final auth = _MockAuth();
        sl.registerSingleton<AuthService>(auth);
        addTearDown(() => sl.unregister<AuthService>());
        when(
          () => auth.discardWalletProof(any(), any()),
        ).thenAnswer((_) async {});
        when(
          () => auth.storedWalletProofCookie(any()),
        ).thenAnswer((_) async => 'stored-AAA');
        when(wallets.getAllWallets).thenAnswer((_) async => [_wallet('AAA')]);
        adapter.result = '{"success":true,"unproven":["AAA"]}';
        adapter.resultAfterFirst = '{"success":true,"unproven":[]}';

        await build().debugSyncWithToken('tok-1');

        expect(adapter.syncs.map((s) => s['transfers']), [true, true]);
      });

      test('the post that turns push off states it too', () async {
        final service = build();
        when(wallets.getAllWallets).thenAnswer((_) async => [_wallet('AAA')]);
        await service.debugSyncWithToken('tok-1');

        await service.unregister();

        expect(adapter.syncs.last['addresses'], isEmpty);
        expect(adapter.syncs.last['transfers'], isTrue);
      });
    });

    test('orders addresses so the fingerprint is stable', () async {
      // Wallet order is a user-visible sort that changes on reorder; without a
      // canonical order the same set would look like a change every time.
      when(
        wallets.getAllWallets,
      ).thenAnswer((_) async => [_wallet('ZZZ'), _wallet('AAA')]);

      await build().debugSyncWithToken('tok-1');

      expect(adapter.syncs.single['addresses'], ['AAA', 'ZZZ']);
    });
  });

  // WHY: the backend reads a device's last sync as the last time the app was
  // opened, and stops sending to a device that has not synced for 90 days. The
  // app syncs on a cold start and skips an unchanged wallet set, so one kept in
  // memory for weeks would age out while in daily use. A resume therefore
  // repeats the sync once the last is more than a day old, past the skip.
  group('syncIfStale', () {
    late DateTime now;

    _Service buildAt(DateTime start) {
      now = start;
      return _Service(dio, wallets, prefs)..clock = () => now;
    }

    final start = DateTime.utc(2026, 11, 13, 9);

    setUp(() {
      when(wallets.getAllWallets).thenAnswer((_) async => [_wallet('AAA')]);
    });

    test('leaves a sync from the last day alone', () async {
      final service = buildAt(start);
      await service.debugSyncWithToken('tok-1');

      now = start.add(const Duration(hours: 24));
      await service.syncIfStale();

      expect(adapter.syncs, hasLength(1));
      // Not even the permission was read: nothing was due.
      expect(service.authorizationReads, 0);
    });

    test('repeats an unchanged sync once it is more than a day old', () async {
      final service = buildAt(start);
      await service.debugSyncWithToken('tok-1');

      now = start.add(const Duration(hours: 24, seconds: 1));
      await service.syncIfStale();

      expect(adapter.syncs, hasLength(2));
      expect(adapter.syncs.last, adapter.syncs.first);
    });

    test('the repeat starts the day again', () async {
      final service = buildAt(start);
      await service.debugSyncWithToken('tok-1');
      now = start.add(const Duration(hours: 30));
      await service.syncIfStale();

      now = start.add(const Duration(hours: 50));
      await service.syncIfStale();
      expect(adapter.syncs, hasLength(2));

      now = start.add(const Duration(hours: 55));
      await service.syncIfStale();
      expect(adapter.syncs, hasLength(3));
    });

    test('the repeat does not make an ordinary sync post again', () async {
      // The forced post confirmed the same set, so a wallet rename right after
      // it is still "nothing changed".
      final service = buildAt(start);
      await service.debugSyncWithToken('tok-1');
      now = start.add(const Duration(days: 2));
      await service.syncIfStale();

      await service.syncAddresses();

      expect(adapter.syncs, hasLength(2));
    });

    test('sends nothing while push is switched off', () async {
      final service = buildAt(start);
      await service.debugSyncWithToken('tok-1');
      when(() => prefs.pushNotificationsEnabled).thenReturn(false);

      now = start.add(const Duration(days: 3));
      await service.syncIfStale();

      expect(adapter.syncs, hasLength(1));
      expect(service.authorizationReads, 0);
    });

    test('sends nothing when the OS would not deliver', () async {
      final service = buildAt(start);
      await service.debugSyncWithToken('tok-1');
      service.authorized = false;

      now = start.add(const Duration(days: 3));
      await service.syncIfStale();

      expect(adapter.syncs, hasLength(1));
    });

    test('resumes that land together share one post', () async {
      // One resume reaches the service once per mounted session.
      final service = buildAt(start);
      await service.debugSyncWithToken('tok-1');

      now = start.add(const Duration(days: 2));
      await Future.wait([
        service.syncIfStale(),
        service.syncIfStale(),
        service.syncIfStale(),
      ]);

      expect(adapter.syncs, hasLength(2));
    });

    test('retries a failed sync on the next resume, not a day later', () async {
      // The case that matters is a Transfers toggle made offline: the backend
      // never heard about it, and would keep sending for a day.
      final service = buildAt(start);
      await service.debugSyncWithToken('tok-1');
      when(() => prefs.pushTransfersEnabled).thenReturn(false);
      adapter.statusAfterFirst = 500;
      await service.syncAddresses();
      expect(adapter.syncs, hasLength(2));

      adapter.statusAfterFirst = 200;
      now = start.add(const Duration(minutes: 5));
      await service.syncIfStale();

      expect(adapter.syncs, hasLength(3));
      expect(adapter.syncs.last['transfers'], isFalse);
    });

    test('a failed repeat is tried again on the next resume', () async {
      final service = buildAt(start);
      await service.debugSyncWithToken('tok-1');

      now = start.add(const Duration(days: 2));
      adapter.statusAfterFirst = 500;
      await service.syncIfStale();
      adapter.statusAfterFirst = 200;
      await service.syncIfStale();
      await service.syncIfStale();

      expect(adapter.syncs, hasLength(3));
    });

    test('does not post an empty wallet set on every resume', () async {
      // A device with no wallets has no row to keep fresh. Its empty sync was
      // confirmed once, and a resume has nothing to add to that.
      when(wallets.getAllWallets).thenAnswer((_) async => []);
      final service = buildAt(start);
      await service.debugSyncWithToken('tok-1');

      now = start.add(const Duration(days: 2));
      await service.syncIfStale();
      await service.syncIfStale();

      expect(adapter.syncs, hasLength(1));
    });

    test('a device that lost its last wallet is not posted on every '
        'resume', () async {
      // It synced with a wallet, so it has a sync time on record, and the
      // empty set that followed must not leave that time to go stale.
      final service = buildAt(start);
      await service.debugSyncWithToken('tok-1');
      when(wallets.getAllWallets).thenAnswer(
        (_) async => [_wallet('WATCHED', type: WalletType.viewOnly)],
      );
      now = start.add(const Duration(hours: 1));
      await service.syncAddresses();
      expect(adapter.syncs, hasLength(2));
      expect(adapter.syncs.last['addresses'], isEmpty);

      for (final days in [2, 3, 4]) {
        now = start.add(Duration(days: days));
        await service.syncIfStale();
        await service.syncIfStale();
      }

      expect(adapter.syncs, hasLength(2));
    });

    test('a wallet set first found empty on a resume is posted once', () async {
      // The wallet went while the app was in the background, and the stale
      // resume is what carries the removal.
      final service = buildAt(start);
      await service.debugSyncWithToken('tok-1');
      when(wallets.getAllWallets).thenAnswer((_) async => []);

      for (final days in [2, 3, 4]) {
        now = start.add(Duration(days: days));
        await service.syncIfStale();
        await service.syncIfStale();
      }

      expect(adapter.syncs, hasLength(2));
      expect(adapter.syncs.last['addresses'], isEmpty);
    });

    test('a wallet added to an emptied device starts the day again', () async {
      final service = buildAt(start);
      await service.debugSyncWithToken('tok-1');
      when(wallets.getAllWallets).thenAnswer((_) async => []);
      await service.syncAddresses();
      when(wallets.getAllWallets).thenAnswer((_) async => [_wallet('BBB')]);
      now = start.add(const Duration(days: 2));
      await service.syncAddresses();
      expect(adapter.syncs, hasLength(3));

      now = start.add(const Duration(days: 2, hours: 24));
      await service.syncIfStale();
      expect(adapter.syncs, hasLength(3));

      now = start.add(const Duration(days: 2, hours: 25));
      await service.syncIfStale();
      expect(adapter.syncs, hasLength(4));
    });

    // WHY: a 4xx is the backend's answer to the request, and the same request
    // gets it again. Retried like a lost connection it would post on every
    // resume for as long as the app stays in memory.
    test('a refused sync is tried again once a day, not on every '
        'resume', () async {
      final service = buildAt(start);
      await service.debugSyncWithToken('tok-1');
      when(() => prefs.pushTransfersEnabled).thenReturn(false);
      adapter.statusAfterFirst = 400;
      await service.syncAddresses();
      expect(adapter.syncs, hasLength(2));

      now = start.add(const Duration(minutes: 5));
      await service.syncIfStale();
      now = start.add(const Duration(hours: 24));
      await service.syncIfStale();
      expect(adapter.syncs, hasLength(2));

      // The accepted sync is a day old by now too, and that changes nothing:
      // each day gets one attempt.
      now = start.add(const Duration(hours: 25));
      await service.syncIfStale();
      await service.syncIfStale();
      expect(adapter.syncs, hasLength(3));
      expect(adapter.syncs.last['transfers'], isFalse);

      now = start.add(const Duration(hours: 48));
      await service.syncIfStale();
      expect(adapter.syncs, hasLength(3));

      now = start.add(const Duration(hours: 50));
      await service.syncIfStale();
      await service.syncIfStale();
      expect(adapter.syncs, hasLength(4));
    });

    test('a sync refused from the start is tried again once a day', () async {
      // No sync was ever accepted, so there is no sync time to measure from.
      adapter.status = 422;
      final service = buildAt(start);
      await service.debugSyncWithToken('tok-1');
      expect(adapter.syncs, hasLength(1));

      now = start.add(const Duration(hours: 3));
      await service.syncIfStale();
      await service.syncIfStale();
      expect(adapter.syncs, hasLength(1));

      now = start.add(const Duration(hours: 25));
      await service.syncIfStale();
      await service.syncIfStale();
      expect(adapter.syncs, hasLength(2));
    });

    test('an accepted sync ends the wait a refusal started', () async {
      final service = buildAt(start);
      await service.debugSyncWithToken('tok-1');
      when(() => prefs.pushTransfersEnabled).thenReturn(false);
      adapter.statusAfterFirst = 400;
      await service.syncAddresses();

      // The next trigger is accepted, and then fails for want of a network.
      adapter.statusAfterFirst = 200;
      now = start.add(const Duration(hours: 1));
      await service.syncAddresses();
      when(() => prefs.pushTransfersEnabled).thenReturn(true);
      adapter.statusAfterFirst = 503;
      await service.syncAddresses();
      expect(adapter.syncs, hasLength(4));

      adapter.statusAfterFirst = 200;
      now = start.add(const Duration(hours: 2));
      await service.syncIfStale();

      expect(adapter.syncs, hasLength(5));
      expect(adapter.syncs.last['transfers'], isTrue);
    });

    test('a rate-limited sync is retried on the next resume', () async {
      // A 429 says to come back later, not that the request is wrong.
      final service = buildAt(start);
      await service.debugSyncWithToken('tok-1');
      when(() => prefs.pushTransfersEnabled).thenReturn(false);
      adapter.statusAfterFirst = 429;
      await service.syncAddresses();

      adapter.statusAfterFirst = 200;
      now = start.add(const Duration(minutes: 5));
      await service.syncIfStale();

      expect(adapter.syncs, hasLength(3));
    });

    test('a failure inside it never reaches the caller', () async {
      // The caller is a lifecycle callback with nowhere to send an error.
      final service = buildAt(start);
      await service.debugSyncWithToken('tok-1');
      when(wallets.getAllWallets).thenThrow(StateError('database closed'));

      now = start.add(const Duration(days: 2));
      await expectLater(service.syncIfStale(), completes);
    });
  });
}
