import 'dart:async';

import 'package:cached_network_image/cached_network_image.dart';
import 'package:flutter/material.dart';
import 'package:flutter_cache_manager/flutter_cache_manager.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mallow_wallet/core/utils/image_fallback.dart';
import 'package:mallow_wallet/shared/theme/mallow_theme.dart';
import 'package:mallow_wallet/shared/widgets/mallow_network_image.dart';

/// Fails every load, so each image goes straight to its error path.
class _FailingCacheManager extends Fake implements BaseCacheManager {
  final requested = <String>[];

  @override
  Stream<FileResponse> getFileStream(
    String url, {
    String? key,
    Map<String, String>? headers,
    bool withProgress = false,
  }) async* {
    requested.add(url);
    throw StateError('simulated image failure');
  }
}

Widget _host(Widget child) => MaterialApp(
  theme: MallowTheme.lightTheme,
  home: Scaffold(body: Center(child: child)),
);

void main() {
  testWidgets('an empty source shows the error widget without a request', (
    tester,
  ) async {
    await tester.pumpWidget(
      _host(
        MallowNetworkImage(
          imageUrl: '',
          logicalSize: 48,
          width: 48,
          height: 48,
          borderRadius: BorderRadius.circular(24),
          errorBuilder: (_) => const Text('no image'),
        ),
      ),
    );

    expect(find.text('no image'), findsOneWidget);
    expect(find.byType(CachedNetworkImage), findsNothing);
    // The caller's shape still applies to the stand-in.
    expect(find.byType(ClipRRect), findsOneWidget);
  });

  testWidgets('an empty override with a source still loads the source', (
    tester,
  ) async {
    await tester.pumpWidget(
      _host(
        const MallowNetworkImage(
          imageUrl: 'https://example.com/a.png',
          cdnUrlOverride: '',
          logicalSize: 48,
        ),
      ),
    );

    expect(find.byType(CachedNetworkImage), findsOneWidget);
  });

  group('a failed load', () {
    late _FailingCacheManager cache;
    late Completer<String?> verdict;
    late List<String> probed;

    setUp(() {
      // The image cache keys a load by URL and size, not by cache manager, so
      // a load left pending by an earlier test would answer for this one.
      PaintingBinding.instance.imageCache.clear();
      PaintingBinding.instance.imageCache.clearLiveImages();
      cache = _FailingCacheManager();
      verdict = Completer<String?>();
      probed = [];
      MallowNetworkImage.probe = (_, {required failedUrl}) {
        probed.add(failedUrl);
        return verdict.future;
      };
    });

    tearDown(() {
      MallowNetworkImage.probe = ImageFallback.directUrlFor;
      PaintingBinding.instance.imageCache.clear();
      PaintingBinding.instance.imageCache.clearLiveImages();
    });

    // The load fails on the image stream, which runs outside the test clock,
    // so give it real time: until [until] holds, or a few rounds without one.
    Future<void> settle(WidgetTester tester, {bool Function()? until}) async {
      for (var i = 0; i < 50; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 10)),
        );
        await tester.pump(const Duration(milliseconds: 200));
        if (until == null ? i >= 4 : until()) return;
      }
    }

    Widget image(String url) => _host(
      MallowNetworkImage(
        key: const ValueKey('image'),
        imageUrl: url,
        logicalSize: 48,
        width: 48,
        height: 48,
        cacheManager: cache,
        placeholderBuilder: (_) => const Text('loading'),
        errorBuilder: (_) => const Text('broken'),
      ),
    );

    testWidgets('keeps the placeholder while the probe is out', (tester) async {
      await tester.pumpWidget(image('https://example.com/a.png'));
      await settle(tester, until: () => probed.isNotEmpty);

      expect(probed, hasLength(1));
      expect(find.text('loading'), findsOneWidget);
      expect(find.text('broken'), findsNothing);

      verdict.complete(null);
      await settle(tester);

      expect(find.text('broken'), findsOneWidget);
      expect(find.text('loading'), findsNothing);
    });

    testWidgets('a retry that fails too ends at the error widget once', (
      tester,
    ) async {
      await tester.pumpWidget(image('https://example.com/a.png'));
      await settle(tester, until: () => probed.isNotEmpty);
      verdict.complete('https://gateway.example/a.png');
      await settle(tester);

      expect(probed, hasLength(1));
      expect(cache.requested.last, 'https://gateway.example/a.png');
      expect(find.text('broken'), findsOneWidget);
      expect(find.text('loading'), findsNothing);
    });

    testWidgets('a verdict about an image no longer shown is dropped', (
      tester,
    ) async {
      await tester.pumpWidget(image('https://example.com/a.png'));
      await settle(tester, until: () => probed.isNotEmpty);
      final first = verdict;
      verdict = Completer<String?>();
      await tester.pumpWidget(image('https://example.com/b.png'));
      await settle(tester);

      first.complete('https://gateway.example/a.png');
      await settle(tester);

      expect(cache.requested, isNot(contains('https://gateway.example/a.png')));
      expect(find.text('loading'), findsOneWidget);
    });

    testWidgets(
      'enableFallback: false skips the probe and shows the error widget at once',
      (tester) async {
        await tester.pumpWidget(
          _host(
            MallowNetworkImage(
              imageUrl: 'https://example.com/a.png',
              cdnUrlOverride: 'https://gateway.example/a.png',
              enableFallback: false,
              logicalSize: 48,
              width: 48,
              height: 48,
              cacheManager: cache,
              placeholderBuilder: (_) => const Text('loading'),
              errorBuilder: (_) => const Text('broken'),
            ),
          ),
        );
        await settle(tester);

        expect(probed, isEmpty);
        expect(find.text('broken'), findsOneWidget);
        expect(find.text('loading'), findsNothing);
      },
    );

    testWidgets('a throwing probe still settles at the error widget', (
      tester,
    ) async {
      MallowNetworkImage.probe = (_, {required failedUrl}) async {
        probed.add(failedUrl);
        throw StateError('probe boom');
      };
      await tester.pumpWidget(image('https://example.com/a.png'));
      await settle(tester);

      expect(probed, hasLength(1));
      expect(find.text('broken'), findsOneWidget);
      expect(find.text('loading'), findsNothing);
    });
  });
}
