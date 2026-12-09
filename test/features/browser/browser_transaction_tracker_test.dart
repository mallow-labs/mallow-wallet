import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:mallow_wallet/features/browser/services/browser_transaction_tracker.dart';

void main() {
  testWidgets('Ethereum confirms after the Solana polling window', (
    tester,
  ) async {
    final tracker = BrowserTransactionTracker();
    addTearDown(tracker.dispose);
    var calls = 0;
    var mined = false;
    tracker.start(
      signature: 'hash',
      chain: 'eip155:1',
      lookup: (_, _) async {
        calls++;
        return {
          'value': [
            if (mined)
              {'err': null, 'confirmationStatus': 'confirmed', 'slot': 123}
            else
              null,
          ],
        };
      },
    );
    for (var i = 0; i < 40; i++) {
      await tester.pump(const Duration(seconds: 3));
    }
    expect(tracker.records.single.status, BrowserTransactionStatus.pending);
    expect(calls, 10);
    for (var i = 10; i < 14; i++) {
      await tester.pump(const Duration(seconds: 12));
    }
    mined = true;
    await tester.pump(const Duration(seconds: 12));
    expect(tracker.records.single.status, BrowserTransactionStatus.confirmed);
    expect(tracker.records.single.slot, 123);
    await tester.pump(const Duration(hours: 1));
    expect(calls, 15);
  });

  testWidgets('Ethereum polling stops uncertain after one hour', (
    tester,
  ) async {
    final tracker = BrowserTransactionTracker();
    addTearDown(tracker.dispose);
    var calls = 0;
    tracker.start(
      signature: 'hash',
      chain: 'eip155:1',
      lookup: (_, _) async {
        calls++;
        return {
          'value': [null],
        };
      },
    );
    for (var i = 0; i < 299; i++) {
      await tester.pump(const Duration(seconds: 12));
    }
    expect(calls, 299);
    expect(tracker.records.single.status, BrowserTransactionStatus.pending);
    await tester.pump(const Duration(seconds: 12));
    expect(calls, 300);
    expect(tracker.records.single.status, BrowserTransactionStatus.uncertain);
    await tester.pump(const Duration(hours: 1));
    expect(calls, 300);
  });

  testWidgets('Solana retains its three-second forty-poll budget', (
    tester,
  ) async {
    final tracker = BrowserTransactionTracker();
    addTearDown(tracker.dispose);
    var calls = 0;
    tracker.start(
      signature: 'signature',
      chain: 'solana:mainnet',
      lookup: (_, _) async {
        calls++;
        return {
          'value': [null],
        };
      },
    );
    for (var i = 0; i < 39; i++) {
      await tester.pump(const Duration(seconds: 3));
    }
    expect(calls, 39);
    expect(tracker.records.single.status, BrowserTransactionStatus.pending);
    await tester.pump(const Duration(seconds: 3));
    expect(tracker.records.single.status, BrowserTransactionStatus.uncertain);
    await tester.pump(const Duration(hours: 1));
    expect(calls, 40);
  });

  testWidgets('uncertain broadcast remains tracked and later confirms', (
    tester,
  ) async {
    final tracker = BrowserTransactionTracker(
      interval: const Duration(seconds: 1),
    );
    addTearDown(tracker.dispose);
    var calls = 0;
    final seen = <String>[];
    tracker.start(
      signature: 'signature',
      chain: 'solana:mainnet',
      lookup: (chain, signature) async {
        seen.addAll([chain, signature]);
        calls++;
        return {
          'value': [
            {'err': null, 'confirmationStatus': 'confirmed', 'slot': 123},
          ],
        };
      },
    );
    tracker.markUncertain('solana:mainnet', 'signature');
    expect(tracker.records.single.status, BrowserTransactionStatus.uncertain);
    await tester.pump(const Duration(seconds: 1));
    expect(seen, ['solana:mainnet', 'signature']);
    expect(calls, 1);
    expect(tracker.records.single.status, BrowserTransactionStatus.confirmed);
    expect(tracker.records.single.slot, 123);
  });
  testWidgets('exhausted status polling means uncertain, not failed', (
    tester,
  ) async {
    final tracker = BrowserTransactionTracker(
      interval: const Duration(seconds: 1),
      maxPolls: 2,
    );
    addTearDown(tracker.dispose);
    var calls = 0;
    tracker.start(
      signature: 'signature',
      chain: 'solana:devnet',
      lookup: (_, _) async {
        calls++;
        return {
          'value': [null],
        };
      },
    );
    await tester.pump(const Duration(seconds: 1));
    await tester.pump(const Duration(seconds: 1));
    expect(tracker.records.single.status, BrowserTransactionStatus.uncertain);
    await tester.pump(const Duration(seconds: 10));
    expect(calls, 2);
  });
  testWidgets(
    'clear browsing data prevents outstanding reads restoring records',
    (tester) async {
      final tracker = BrowserTransactionTracker(
        interval: const Duration(seconds: 1),
      );
      addTearDown(tracker.dispose);
      tracker.start(
        signature: 'signature',
        chain: 'solana:mainnet',
        lookup: (_, _) async => {
          'value': [
            {'err': 'failure'},
          ],
        },
      );
      tracker.clear();
      await tester.pump(const Duration(seconds: 2));
      expect(tracker.records, isEmpty);
    },
  );
  testWidgets('a signed transaction is listed once the network sees it', (
    tester,
  ) async {
    final tracker = BrowserTransactionTracker(
      interval: const Duration(seconds: 1),
    );
    addTearDown(tracker.dispose);
    var landed = false;
    tracker.watchSigned(
      signature: 'signature',
      chain: 'solana:mainnet',
      lookup: (_, _) async => {
        'value': [
          if (landed)
            {'err': null, 'confirmationStatus': 'confirmed', 'slot': 9}
          else
            null,
        ],
      },
    );
    expect(tracker.records, isEmpty, reason: 'not broadcast yet');
    await tester.pump(const Duration(seconds: 1));
    expect(tracker.records, isEmpty);
    landed = true;
    await tester.pump(const Duration(seconds: 1));
    expect(tracker.records.single.status, BrowserTransactionStatus.confirmed);
  });
  testWidgets('a signed transaction never sent leaves no record', (
    tester,
  ) async {
    final tracker = BrowserTransactionTracker(
      interval: const Duration(seconds: 1),
      maxPolls: 2,
    );
    addTearDown(tracker.dispose);
    tracker.watchSigned(
      signature: 'signature',
      chain: 'solana:mainnet',
      lookup: (_, _) async => {
        'value': [null],
      },
    );
    await tester.pump(const Duration(seconds: 5));
    expect(tracker.records, isEmpty);
  });

  group('history search', () {
    const chain = 'solana:mainnet';
    const confirmed = {
      'err': null,
      'confirmationStatus': 'finalized',
      'slot': 77,
    };

    testWidgets('a transaction confirmed while the app was suspended resolves '
        'from history instead of ending uncertain', (tester) async {
      var now = DateTime.utc(2026, 1, 1);
      final tracker = BrowserTransactionTracker(now: () => now);
      addTearDown(tracker.dispose);
      final recentCalls = <List<String>>[];
      final historyCalls = <List<String>>[];
      tracker.start(
        signature: 'signature',
        chain: chain,
        lookup: (_, _) => throw StateError('single lookup must not run'),
        // The recent-status cache never has it: it landed minutes ago.
        batchLookup: (_, signatures) async {
          recentCalls.add(List.of(signatures));
          return {
            'value': [for (final _ in signatures) null],
          };
        },
        historyLookup: (_, signatures) async {
          historyCalls.add(List.of(signatures));
          return {
            'value': [for (final _ in signatures) confirmed],
          };
        },
      );

      await tester.pump(const Duration(seconds: 3));
      expect(recentCalls, hasLength(1));
      expect(historyCalls, isEmpty, reason: 'a young watch stays cheap');
      expect(tracker.records.single.status, BrowserTransactionStatus.pending);

      // Suspended: no timer ran, the wall clock moved on.
      now = now.add(const Duration(minutes: 5));
      await tester.pump(const Duration(seconds: 3));

      expect(recentCalls, hasLength(1));
      expect(historyCalls, [
        ['signature'],
      ]);
      expect(tracker.records.single.status, BrowserTransactionStatus.confirmed);
      expect(tracker.records.single.slot, 77);
    });

    testWidgets('the last poll searches history before giving up', (
      tester,
    ) async {
      final now = DateTime.utc(2026, 1, 1);
      final tracker = BrowserTransactionTracker(
        interval: const Duration(seconds: 1),
        maxPolls: 3,
        now: () => now,
      );
      addTearDown(tracker.dispose);
      var recentCalls = 0;
      var historyCalls = 0;
      tracker.start(
        signature: 'signature',
        chain: chain,
        lookup: (_, _) => throw StateError('single lookup must not run'),
        batchLookup: (_, _) async {
          recentCalls++;
          return {
            'value': [null],
          };
        },
        historyLookup: (_, _) async {
          historyCalls++;
          return {
            'value': [confirmed],
          };
        },
      );

      await tester.pump(const Duration(seconds: 1));
      await tester.pump(const Duration(seconds: 1));
      expect((recentCalls, historyCalls), (2, 0));
      expect(tracker.records.single.status, BrowserTransactionStatus.pending);

      await tester.pump(const Duration(seconds: 1));
      expect((recentCalls, historyCalls), (2, 1));
      expect(tracker.records.single.status, BrowserTransactionStatus.confirmed);
    });

    testWidgets('history that does not know it either still ends uncertain', (
      tester,
    ) async {
      final now = DateTime.utc(2026, 1, 1);
      final tracker = BrowserTransactionTracker(
        interval: const Duration(seconds: 1),
        maxPolls: 2,
        now: () => now,
      );
      addTearDown(tracker.dispose);
      tracker.start(
        signature: 'signature',
        chain: chain,
        lookup: (_, _) => throw StateError('single lookup must not run'),
        batchLookup: (_, _) async => {
          'value': [null],
        },
        historyLookup: (_, _) async => {
          'value': [null],
        },
      );

      await tester.pump(const Duration(seconds: 1));
      await tester.pump(const Duration(seconds: 1));
      expect(tracker.records.single.status, BrowserTransactionStatus.uncertain);
    });

    testWidgets('only the old watches of a batch search history', (
      tester,
    ) async {
      var now = DateTime.utc(2026, 1, 1);
      final tracker = BrowserTransactionTracker(
        interval: const Duration(seconds: 1),
        now: () => now,
      );
      addTearDown(tracker.dispose);
      final recentCalls = <List<String>>[];
      final historyCalls = <List<String>>[];
      Future<Object?> recent(String _, List<String> signatures) async {
        recentCalls.add(List.of(signatures));
        return {
          'value': [for (final _ in signatures) null],
        };
      }

      Future<Object?> history(String _, List<String> signatures) async {
        historyCalls.add(List.of(signatures));
        return {
          'value': [for (final _ in signatures) null],
        };
      }

      void start(String signature) => tracker.start(
        signature: signature,
        chain: chain,
        lookup: (_, _) => throw StateError('single lookup must not run'),
        batchLookup: recent,
        historyLookup: history,
      );

      start('old');
      now = now.add(BrowserTransactionTracker.historyAfter);
      start('young');
      await tester.pump(const Duration(seconds: 1));

      expect(recentCalls, [
        ['young'],
      ]);
      expect(historyCalls, [
        ['old'],
      ]);
      tracker.clear();
    });
  });

  testWidgets('a poll that outlives its bucket leaves a newer watch on the '
      'same chain polling', (tester) async {
    const chain = 'solana:mainnet';
    final tracker = BrowserTransactionTracker(
      interval: const Duration(seconds: 1),
    );
    addTearDown(tracker.dispose);
    final firstLookup = Completer<Object?>();
    final calls = <List<String>>[];
    Future<Object?> batch(String _, List<String> signatures) {
      calls.add(List.of(signatures));
      if (calls.length == 1) return firstLookup.future;
      return Future.value({
        'value': [
          for (final _ in signatures)
            {'err': null, 'confirmationStatus': 'confirmed', 'slot': 5},
        ],
      });
    }

    void start(String signature) => tracker.start(
      signature: signature,
      chain: chain,
      lookup: (_, _) => throw StateError('single lookup must not run'),
      batchLookup: batch,
    );

    start('first');
    await tester.pump(const Duration(seconds: 1));
    expect(calls, [
      ['first'],
    ], reason: 'the first poll is in flight');

    // The only watch of the bucket goes away, which unregisters the bucket,
    // and a new watch on the chain gets a bucket of its own.
    tracker.markRejected(chain, 'first');
    start('second');

    // The old poll finishes with its own, now empty, bucket.
    firstLookup.complete({
      'value': [null],
    });
    await tester.pump();

    await tester.pump(const Duration(seconds: 1));
    expect(calls.last, ['second']);
    expect(
      tracker.recordFor(chain, 'second')?.status,
      BrowserTransactionStatus.confirmed,
    );
  });
}
