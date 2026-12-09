import 'dart:async';
import 'dart:convert';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mallow_wallet/core/config/environment.dart';
import 'package:mallow_wallet/core/security/attestation/attestation_channel.dart';
import 'package:mallow_wallet/core/security/attestation/attestation_key_store.dart';
import 'package:mallow_wallet/core/security/attestation/attestation_service.dart';

const _projectKey = 'PLAY_INTEGRITY_CLOUD_PROJECT_NUMBER';

AttestationChannelError _err(AttestationChannelErrorCode code) =>
    AttestationChannelError(code);

Uint8List _hex(String hex) => Uint8List.fromList([
  for (var i = 0; i < hex.length; i += 2)
    int.parse(hex.substring(i, i + 2), radix: 16),
]);

String _toHex(List<int> bytes) =>
    bytes.map((b) => b.toRadixString(16).padLeft(2, '0')).join();

/// A 32-byte digest.
final _digest = _hex(
  '5872ce6004bd64432dfb98784cc54c99ff4ec5198087382cd3997c7088cb6343',
);

class _FakeChannel implements AttestationChannel {
  final List<String> calls = [];
  int _keys = 0;

  Future<bool> Function() onIsSupported = () async => true;
  late Future<String> Function() onGenerateKey = () async => 'key-${++_keys}';
  Future<Uint8List> Function(String keyId, Uint8List hash) onAttest =
      (keyId, _) async => Uint8List.fromList(utf8.encode('att:$keyId'));
  Future<Uint8List> Function(String keyId, Uint8List hash) onAssert =
      (keyId, _) async => Uint8List.fromList(utf8.encode('assert:$keyId'));
  Future<void> Function(String projectNumber) onWarmUp = (_) async {};
  Future<String> Function(String requestHash) onRequestToken = (hash) async =>
      'token:$hash';

  final List<({String keyId, Uint8List hash})> attests = [];
  final List<({String keyId, Uint8List hash})> asserts = [];
  final List<String> warmUps = [];
  final List<String> requestHashes = [];

  @override
  Future<bool> isSupported() {
    calls.add('isSupported');
    return onIsSupported();
  }

  @override
  Future<String> generateKey() {
    calls.add('generateKey');
    return onGenerateKey();
  }

  @override
  Future<Uint8List> attestKey(String keyId, Uint8List clientDataHash) {
    calls.add('attestKey');
    attests.add((keyId: keyId, hash: clientDataHash));
    return onAttest(keyId, clientDataHash);
  }

  @override
  Future<Uint8List> generateAssertion(String keyId, Uint8List clientDataHash) {
    calls.add('generateAssertion');
    asserts.add((keyId: keyId, hash: clientDataHash));
    return onAssert(keyId, clientDataHash);
  }

  @override
  Future<void> warmUp(String cloudProjectNumber) {
    calls.add('warmUp');
    warmUps.add(cloudProjectNumber);
    return onWarmUp(cloudProjectNumber);
  }

  @override
  Future<String> requestToken(String requestHash) {
    calls.add('requestToken');
    requestHashes.add(requestHash);
    return onRequestToken(requestHash);
  }
}

class _FakeRegistrar implements AttestationKeyRegistrar {
  int _challenges = 0;
  final List<String> calls = [];
  final List<({String keyId, Uint8List attestation, String challenge})>
  registrations = [];

  late Future<String?> Function() onChallenge = () async =>
      'challenge-${++_challenges}';
  Future<bool> Function() onRegister = () async => true;

  @override
  Future<String?> fetchChallenge() {
    calls.add('challenge');
    return onChallenge();
  }

  @override
  Future<bool> registerKey({
    required String keyId,
    required Uint8List attestation,
    required String challenge,
  }) {
    calls.add('register');
    registrations.add((
      keyId: keyId,
      attestation: attestation,
      challenge: challenge,
    ));
    return onRegister();
  }
}

class _MemoryKeyStore implements AttestationKeyStore {
  AttestationKeyRecord? record;
  bool failLoad = false;

  @override
  Future<AttestationKeyRecord?> load() async {
    if (failLoad) throw StateError('unreadable');
    return record;
  }

  @override
  Future<void> save(AttestationKeyRecord value) async => record = value;

  @override
  Future<void> delete() async => record = null;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late _FakeChannel channel;
  late _FakeRegistrar registrar;
  late _MemoryKeyStore store;

  AttestationService service(AttestationPlatform? platform) =>
      AttestationService(channel: channel, keyStore: store, platform: platform);

  setUp(() {
    channel = _FakeChannel();
    registrar = _FakeRegistrar();
    store = _MemoryKeyStore();
  });

  tearDown(Config.debugOverrides.clear);

  group('helpers', () {
    test('the challenge hash is SHA-256 of the UTF-8 challenge (vector)', () {
      expect(
        _toHex(
          attestationChallengeHash(
            'q83vEjRWeJCrze8SNFZ4kKvN7xI0VniQq83vEjRWeJA',
          ),
        ),
        '53c90ed83c02ae89d5aa748975ed3b64af5e67792f82a5a9792659be215a5255',
      );
    });

    test('the request hash is 64 lowercase hex characters', () {
      final hash = attestationRequestHash(_digest);
      expect(
        hash,
        '5872ce6004bd64432dfb98784cc54c99ff4ec5198087382cd3997c7088cb6343',
      );
      expect(
        attestationRequestHash(Uint8List.fromList(List.filled(32, 0x0a))),
        '0a' * 32,
        reason: 'every byte is two digits, leading zero kept',
      );
    });

    test('a proof never prints its token', () {
      const proof = AttestationProof(
        platform: AttestationPlatform.ios,
        token: 'secret-token',
        keyId: 'key',
      );
      expect(proof.toString(), isNot(contains('secret-token')));
      expect(proof.toString(), isNot(contains('key)')));
    });

    test('a key record round-trips and rejects what it cannot read', () {
      const record = AttestationKeyRecord(keyId: 'k', registered: true);
      expect(
        AttestationKeyRecord.tryParse(jsonEncode(record.toJson())),
        record,
      );
      expect(AttestationKeyRecord.tryParse(null), isNull);
      expect(AttestationKeyRecord.tryParse('not json'), isNull);
      expect(AttestationKeyRecord.tryParse('{"v":2,"keyId":"k"}'), isNull);
      expect(AttestationKeyRecord.tryParse('{"v":1,"keyId":""}'), isNull);
    });
  });

  group('iOS', () {
    test('first time: generate, challenge, attest, register, store', () async {
      final s = service(AttestationPlatform.ios);

      await s.prepare(registrar);

      expect(channel.calls, ['isSupported', 'generateKey', 'attestKey']);
      expect(registrar.calls, ['challenge', 'register']);
      expect(channel.attests.single.keyId, 'key-1');
      expect(
        channel.attests.single.hash,
        attestationChallengeHash('challenge-1'),
        reason: 'attested over the SHA-256 of the challenge string',
      );
      final registration = registrar.registrations.single;
      expect(registration.keyId, 'key-1');
      expect(registration.challenge, 'challenge-1');
      expect(utf8.decode(registration.attestation), 'att:key-1');
      expect(
        store.record,
        const AttestationKeyRecord(keyId: 'key-1', registered: true),
      );

      final result = await s.prove(_digest, registrar);

      final proof = (result as AttestationProven).proof;
      expect(proof.platform, AttestationPlatform.ios);
      expect(proof.keyId, 'key-1');
      expect(proof.token, base64Encode(utf8.encode('assert:key-1')));
      expect(channel.asserts.single.keyId, 'key-1');
      expect(channel.asserts.single.hash, _digest);
    });

    test('a registered key is reused: nothing is generated or sent', () async {
      store.record = const AttestationKeyRecord(
        keyId: 'stored',
        registered: true,
      );
      final s = service(AttestationPlatform.ios);

      await s.prepare(registrar);
      await s.prepare(registrar);
      final result = await s.prove(_digest, registrar);

      expect(channel.calls, ['isSupported', 'generateAssertion']);
      expect(registrar.calls, isEmpty);
      expect((result as AttestationProven).proof.keyId, 'stored');
    });

    test(
      'invalid_key while attesting: a new key, once, in the same call',
      () async {
        channel.onAttest = (keyId, _) async {
          if (keyId == 'key-1') {
            throw _err(AttestationChannelErrorCode.invalidKey);
          }
          return Uint8List.fromList([1, 2, 3]);
        };
        final s = service(AttestationPlatform.ios);

        await s.prepare(registrar);

        expect(channel.attests.map((a) => a.keyId), ['key-1', 'key-2']);
        expect(registrar.registrations.single.keyId, 'key-2');
        expect(
          store.record,
          const AttestationKeyRecord(keyId: 'key-2', registered: true),
        );
      },
    );

    test('invalid_key twice: stops, with no key left', () async {
      channel.onAttest = (_, _) async =>
          throw _err(AttestationChannelErrorCode.invalidKey);
      final s = service(AttestationPlatform.ios);

      await s.prepare(registrar);

      expect(channel.attests, hasLength(2));
      expect(store.record, isNull);
      expect(await s.prove(_digest, registrar), isA<AttestationUnavailable>());
    });

    test(
      'invalid_key on the assertion: forgotten, then re-registered',
      () async {
        store.record = const AttestationKeyRecord(
          keyId: 'old',
          registered: true,
        );
        channel.onAssert = (keyId, _) async {
          if (keyId == 'old') {
            throw _err(AttestationChannelErrorCode.invalidKey);
          }
          return Uint8List.fromList([9]);
        };
        final s = service(AttestationPlatform.ios);

        final first = await s.prove(_digest, registrar);
        expect(first, isA<AttestationUnavailable>());
        expect(store.record, isNull, reason: 'reset: the key is forgotten');

        final second = await s.prove(_digest, registrar);
        expect((second as AttestationProven).proof.keyId, 'key-1');
        expect(registrar.registrations.single.keyId, 'key-1');
      },
    );

    test(
      'no challenge: the key is kept unattested and reused next time',
      () async {
        registrar.onChallenge = () async => null;
        final s = service(AttestationPlatform.ios);

        await s.prepare(registrar);
        expect(channel.calls, ['isSupported', 'generateKey']);
        expect(
          store.record,
          const AttestationKeyRecord(keyId: 'key-1', registered: false),
        );
        expect(
          await s.prove(_digest, registrar),
          isA<AttestationUnavailable>(),
        );

        registrar.onChallenge = () async => 'later';
        await s.prepare(registrar);
        expect(
          channel.calls.where((c) => c == 'generateKey'),
          hasLength(1),
          reason: 'the same key is attested',
        );
        expect(channel.attests.single.keyId, 'key-1');
        expect(
          store.record,
          const AttestationKeyRecord(keyId: 'key-1', registered: true),
        );
      },
    );

    test(
      'a registrar that throws counts as a failure, then succeeds',
      () async {
        var throwing = true;
        registrar.onChallenge = () async {
          if (throwing) throw StateError('network');
          return 'c';
        };
        final s = service(AttestationPlatform.ios);

        await s.prepare(registrar);
        expect(store.record?.registered, isFalse);

        throwing = false;
        final result = await s.prove(_digest, registrar);
        expect(result, isA<AttestationProven>());
      },
    );

    test('registration refused: the attested key is dropped, a new one '
        'next time', () async {
      registrar.onRegister = () async => false;
      final s = service(AttestationPlatform.ios);

      await s.prepare(registrar);
      expect(store.record, isNull);

      registrar.onRegister = () async => true;
      await s.prepare(registrar);
      expect(registrar.registrations.map((r) => r.keyId), ['key-1', 'key-2']);
      expect(store.record?.keyId, 'key-2');
      expect(store.record?.registered, isTrue);
    });

    test('attestKey unavailable keeps the key; failed drops it', () async {
      var code = AttestationChannelErrorCode.unavailable;
      var failing = true;
      channel.onAttest = (_, _) async {
        if (failing) throw _err(code);
        return Uint8List.fromList([1]);
      };
      final s = service(AttestationPlatform.ios);

      await s.prepare(registrar);
      expect(store.record?.keyId, 'key-1', reason: 'kept after unavailable');

      code = AttestationChannelErrorCode.failed;
      await s.prepare(registrar);
      expect(store.record, isNull, reason: 'dropped after another failure');

      failing = false;
      await s.prepare(registrar);
      expect(store.record?.keyId, 'key-2');
      expect(store.record?.registered, isTrue);
    });

    test(
      'unsupported: remembered for the process, nothing else is asked',
      () async {
        channel.onIsSupported = () async => false;
        final s = service(AttestationPlatform.ios);

        await s.prepare(registrar);
        await s.prepare(registrar);
        final result = await s.prove(_digest, registrar);

        expect(result, isA<AttestationUnsupported>());
        expect(channel.calls, ['isSupported']);
        expect(registrar.calls, isEmpty);
      },
    );

    test('unavailable from isSupported is retried later', () async {
      var transient = true;
      channel.onIsSupported = () async {
        if (transient) throw _err(AttestationChannelErrorCode.unavailable);
        return true;
      };
      final s = service(AttestationPlatform.ios);

      expect(await s.prove(_digest, registrar), isA<AttestationUnavailable>());
      transient = false;
      expect(await s.prove(_digest, registrar), isA<AttestationProven>());
    });

    test(
      'prove waits for a prepare in flight, and they share one run',
      () async {
        final gate = Completer<String?>();
        registrar.onChallenge = () => gate.future;
        final s = service(AttestationPlatform.ios);

        final preparing = s.prepare(registrar);
        final proving = s.prove(
          _digest,
          registrar,
          timeout: const Duration(seconds: 5),
        );
        await Future<void>.delayed(Duration.zero);
        expect(channel.calls, ['isSupported', 'generateKey']);

        gate.complete('c');
        await preparing;
        final result = await proving;

        expect(result, isA<AttestationProven>());
        expect(channel.calls.where((c) => c == 'generateKey'), hasLength(1));
        expect(registrar.calls, ['challenge', 'register']);
      },
    );

    test('prove gives up after its timeout while prepare hangs', () async {
      final gate = Completer<String?>();
      registrar.onChallenge = () => gate.future;
      final s = service(AttestationPlatform.ios);

      final result = await s.prove(
        _digest,
        registrar,
        timeout: const Duration(milliseconds: 20),
      );

      expect(result, isA<AttestationUnavailable>());
      expect(channel.asserts, isEmpty);
      gate.complete(null);
    });

    test(
      'reset forgets the key: the next prepare registers a new one',
      () async {
        final s = service(AttestationPlatform.ios);
        await s.prepare(registrar);
        expect(store.record?.keyId, 'key-1');

        await s.reset();
        expect(store.record, isNull);
        await s.prepare(registrar);
        expect(store.record?.keyId, 'key-2');
      },
    );

    test('an unreadable key store makes no key and proves nothing', () async {
      store.failLoad = true;
      final s = service(AttestationPlatform.ios);

      await s.prepare(registrar);
      final result = await s.prove(_digest, registrar);

      expect(channel.calls, ['isSupported']);
      expect(result, isA<AttestationUnavailable>());
    });

    test('a digest that is not 32 bytes proves nothing', () async {
      final s = service(AttestationPlatform.ios);
      final result = await s.prove(Uint8List(31), registrar);
      expect(result, isA<AttestationUnavailable>());
      expect(channel.calls, isEmpty);
    });
  });

  group('Android', () {
    test(
      'prepare warms up for the project; prove sends the digest hex',
      () async {
        Config.debugOverrides[_projectKey] = '123456789012';
        final s = service(AttestationPlatform.android);

        await s.prepare(registrar);
        await s.prepare(registrar);
        expect(channel.warmUps, ['123456789012'], reason: 'warmed up once');

        final result = await s.prove(_digest, registrar);

        final proof = (result as AttestationProven).proof;
        expect(proof.platform, AttestationPlatform.android);
        expect(proof.keyId, isNull);
        expect(
          channel.requestHashes.single,
          '5872ce6004bd64432dfb98784cc54c99ff4ec5198087382cd3997c7088cb6343',
        );
        expect(proof.token, 'token:${channel.requestHashes.single}');
        expect(registrar.calls, isEmpty, reason: 'no key to register');
      },
    );

    test('an empty project number is unsupported, and asks nothing', () async {
      Config.debugOverrides[_projectKey] = '  ';
      final s = service(AttestationPlatform.android);

      await s.prepare(registrar);
      final result = await s.prove(_digest, registrar);

      expect(result, isA<AttestationUnsupported>());
      expect(channel.calls, isEmpty);
    });

    test('a warm-up that fails is retried by the next prove', () async {
      Config.debugOverrides[_projectKey] = '42';
      var failing = true;
      channel.onWarmUp = (_) async {
        if (failing) throw _err(AttestationChannelErrorCode.unavailable);
      };
      final s = service(AttestationPlatform.android);

      expect(await s.prove(_digest, registrar), isA<AttestationUnavailable>());
      failing = false;
      expect(await s.prove(_digest, registrar), isA<AttestationProven>());
      expect(channel.warmUps, hasLength(2));
    });

    test('a token request that fails warms up again next time', () async {
      Config.debugOverrides[_projectKey] = '42';
      var failing = true;
      channel.onRequestToken = (hash) async {
        if (failing) throw _err(AttestationChannelErrorCode.failed);
        return 't';
      };
      final s = service(AttestationPlatform.android);

      expect(await s.prove(_digest, registrar), isA<AttestationUnavailable>());
      failing = false;
      expect(await s.prove(_digest, registrar), isA<AttestationProven>());
      expect(channel.warmUps, hasLength(2));
    });

    test('unsupported from the warm-up is remembered', () async {
      Config.debugOverrides[_projectKey] = '42';
      channel.onWarmUp = (_) async =>
          throw _err(AttestationChannelErrorCode.unsupported);
      final s = service(AttestationPlatform.android);

      expect(await s.prove(_digest, registrar), isA<AttestationUnsupported>());
      expect(await s.prove(_digest, registrar), isA<AttestationUnsupported>());
      expect(channel.warmUps, hasLength(1));
    });
  });

  group('the real channel', () {
    const name = 'mallow_wallet/attestation';
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;

    tearDown(
      () => messenger.setMockMethodCallHandler(const MethodChannel(name), null),
    );

    test('a missing native side is unsupported, on both platforms', () async {
      Config.debugOverrides[_projectKey] = '42';
      for (final platform in AttestationPlatform.values) {
        final s = AttestationService(
          channel: const AttestationChannel(),
          keyStore: _MemoryKeyStore(),
          platform: platform,
        );
        await s.prepare(registrar);
        expect(
          await s.prove(_digest, registrar),
          isA<AttestationUnsupported>(),
          reason: platform.name,
        );
      }
      expect(registrar.calls, isEmpty);
    });

    test('no platform is unsupported', () async {
      final s = service(null);
      expect(await s.prove(_digest, registrar), isA<AttestationUnsupported>());
      expect(channel.calls, isEmpty);
    });

    test('platform error codes map onto the channel error codes', () async {
      var code = 'invalid_key';
      final seen = <MethodCall>[];
      messenger.setMockMethodCallHandler(const MethodChannel(name), (call) {
        seen.add(call);
        throw PlatformException(code: code, message: 'detail');
      });
      const channel = AttestationChannel();
      final expected = {
        'unsupported': AttestationChannelErrorCode.unsupported,
        'unavailable': AttestationChannelErrorCode.unavailable,
        'invalid_key': AttestationChannelErrorCode.invalidKey,
        'failed': AttestationChannelErrorCode.failed,
        'invalid_args': AttestationChannelErrorCode.invalidArgs,
        'something_new': AttestationChannelErrorCode.failed,
      };
      for (final entry in expected.entries) {
        code = entry.key;
        await expectLater(
          channel.generateAssertion('k', Uint8List(32)),
          throwsA(
            isA<AttestationChannelError>().having(
              (e) => e.code,
              'code',
              entry.value,
            ),
          ),
        );
      }
      expect(seen.first.method, 'generateAssertion');
      expect(seen.first.arguments, {
        'keyId': 'k',
        'clientDataHash': isA<Uint8List>(),
      });
    });

    test('the channel sends the contract method names and arguments', () async {
      final seen = <MethodCall>[];
      messenger.setMockMethodCallHandler(const MethodChannel(name), (
        call,
      ) async {
        seen.add(call);
        return switch (call.method) {
          'isSupported' => true,
          'generateKey' => 'a2V5',
          'attestKey' || 'generateAssertion' => Uint8List.fromList([1]),
          'requestToken' => 'tok',
          _ => null,
        };
      });
      const channel = AttestationChannel();
      final hash = Uint8List(32);

      expect(await channel.isSupported(), isTrue);
      expect(await channel.generateKey(), 'a2V5');
      await channel.attestKey('a2V5', hash);
      await channel.generateAssertion('a2V5', hash);
      await channel.warmUp('42');
      expect(await channel.requestToken('ab'), 'tok');

      expect(seen.map((c) => c.method), [
        'isSupported',
        'generateKey',
        'attestKey',
        'generateAssertion',
        'warmUp',
        'requestToken',
      ]);
      expect(seen[2].arguments, {'keyId': 'a2V5', 'clientDataHash': hash});
      expect(seen[4].arguments, {'cloudProjectNumber': '42'});
      expect(seen[5].arguments, {'requestHash': 'ab'});
    });

    test('an empty result is a failure, not a value', () async {
      messenger.setMockMethodCallHandler(
        const MethodChannel(name),
        (call) async => call.method == 'generateKey' ? '' : null,
      );
      const channel = AttestationChannel();
      await expectLater(
        channel.generateKey(),
        throwsA(isA<AttestationChannelError>()),
      );
      await expectLater(
        channel.requestToken('ab'),
        throwsA(isA<AttestationChannelError>()),
      );
    });
  });
}
