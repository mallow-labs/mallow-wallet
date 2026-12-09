import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:mallow_wallet/features/signing_links/services/signing_link_session_store.dart';

SigningLinkSession _session(
  String id, {
  String? dappKey,
  DateTime? lastUsedAt,
}) => SigningLinkSession(
  id: id,
  dappKey: dappKey ?? 'key-$id',
  secretKey: Uint8List.fromList(List.filled(32, id.codeUnitAt(0))),
  origin: Uri.parse('https://$id.example.org'),
  redirectBase: '$id:',
  address: 'address-$id',
  chain: 'solana:mainnet',
  createdAt: DateTime.utc(2026),
  lastUsedAt: lastUsedAt ?? DateTime.utc(2026),
);

void main() {
  String? stored;
  var failWrites = false;
  var failReads = false;

  SigningLinkSessionStore store({int capacity = 32}) => SigningLinkSessionStore(
    read: () async {
      if (failReads) throw StateError('locked');
      return stored;
    },
    write: (value) async {
      if (failWrites) throw StateError('full');
      stored = value;
    },
    capacity: capacity,
  );

  setUp(() {
    stored = null;
    failWrites = false;
    failReads = false;
  });

  test('keeps a connection across instances, key included', () async {
    await store().put(_session('a'));
    final loaded = await store().byDappKey('key-a');
    expect(loaded!.id, 'a');
    expect(loaded.secretKey, List.filled(32, 'a'.codeUnitAt(0)));
    expect(loaded.origin, Uri.parse('https://a.example.org'));
    expect(loaded.redirectBase, 'a:');
    expect(loaded.address, 'address-a');
    expect(loaded.chain, 'solana:mainnet');
    expect(await store().byDappKey('key-b'), isNull);
  });

  test('a new connection for the same app key replaces the old one', () async {
    final sessions = store();
    await sessions.put(_session('a', dappKey: 'shared'));
    await sessions.put(_session('b', dappKey: 'shared'));
    expect((await sessions.list()).map((s) => s.id), ['b']);
    expect((await sessions.byDappKey('shared'))!.id, 'b');
  });

  test('lists the most recently used first', () async {
    final sessions = store();
    await sessions.put(_session('a', lastUsedAt: DateTime.utc(2026, 1, 2)));
    await sessions.put(_session('b', lastUsedAt: DateTime.utc(2026, 1, 3)));
    await sessions.put(_session('c', lastUsedAt: DateTime.utc(2026)));
    expect((await sessions.list()).map((s) => s.id), ['b', 'a', 'c']);
    final a = (await sessions.byDappKey('key-a'))!;
    await sessions.put(a.used(DateTime.utc(2026, 1, 4)));
    expect((await sessions.list()).map((s) => s.id), ['a', 'b', 'c']);
  });

  test('past its capacity, drops the one unused for longest', () async {
    final sessions = store(capacity: 2);
    await sessions.put(_session('a', lastUsedAt: DateTime.utc(2026)));
    await sessions.put(_session('b', lastUsedAt: DateTime.utc(2026, 1, 3)));
    await sessions.put(_session('c', lastUsedAt: DateTime.utc(2026, 1, 2)));
    expect((await sessions.list()).map((s) => s.id), ['b', 'c']);
  });

  test('removes one connection and reports whether it was there', () async {
    final sessions = store();
    await sessions.put(_session('a'));
    await sessions.put(_session('b'));
    expect(await sessions.remove('a'), true);
    expect(await sessions.remove('a'), false);
    expect((await store().list()).map((s) => s.id), ['b']);
    expect(await sessions.remove('b'), true);
    // The entry goes with its last connection.
    expect(stored, isNull);
  });

  test('a write that fails throws and keeps nothing', () async {
    final sessions = store();
    failWrites = true;
    await expectLater(sessions.put(_session('a')), throwsStateError);
    failWrites = false;
    expect(await sessions.list(), isEmpty);
    expect(stored, isNull);
  });

  test('a read that fails throws, and works again once it can', () async {
    await store().put(_session('a'));
    final sessions = store();
    failReads = true;
    await expectLater(sessions.list(), throwsStateError);
    await expectLater(sessions.byDappKey('key-a'), throwsStateError);
    failReads = false;
    expect((await sessions.list()).map((s) => s.id), ['a']);
  });

  test('clear erases the entry even when it cannot be read', () async {
    await store().put(_session('a'));
    final sessions = store();
    failReads = true;
    await sessions.clear();
    failReads = false;
    expect(stored, isNull);
    expect(await sessions.list(), isEmpty);
    expect(await store().list(), isEmpty);
  });

  test('skips an entry it cannot understand', () async {
    await store().put(_session('a'));
    final rows = jsonDecode(stored!) as List;
    stored = jsonEncode([
      {...rows.single as Map, 'id': 'short-key', 'secretKey': 'AAAA'},
      {...rows.single as Map, 'id': 'http', 'origin': 'http://a.example.org'},
      {'id': 'incomplete'},
      'not a map',
      rows.single,
    ]);
    expect((await store().list()).map((s) => s.id), ['a']);
    stored = 'not json';
    expect(await store().list(), isEmpty);
    stored = '{"a": 1}';
    expect(await store().list(), isEmpty);
  });

  test('never prints what it holds', () {
    expect('${_session('a')}', 'SigningLinkSession(<redacted>)');
  });
}
