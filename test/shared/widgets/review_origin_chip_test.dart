import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mallow_wallet/shared/theme/mallow_theme.dart';
import 'package:mallow_wallet/shared/widgets/signing_review_layout.dart';

void main() {
  Future<void> pump(WidgetTester tester, {required bool byLink}) {
    const chip = ReviewOriginChip(origin: 'https://jup.ag');
    return tester.pumpWidget(
      MaterialApp(
        theme: MallowTheme.lightTheme,
        home: Scaffold(
          body: byLink ? const ReviewUnverifiedSender(child: chip) : chip,
        ),
      ),
    );
  }

  Finder lock() => find.byWidgetPredicate(
    (widget) => widget is ReviewIcon && widget.glyph == ReviewGlyph.lock,
  );

  testWidgets('an origin the browser committed has its lock and no notice', (
    tester,
  ) async {
    await pump(tester, byLink: false);
    expect(find.text('jup.ag'), findsOneWidget);
    expect(lock(), findsOneWidget);
    expect(find.byKey(const Key('review-sender-notice')), findsNothing);
    expect(find.bySemanticsLabel('Request from https://jup.ag'), findsOne);
  });

  testWidgets('an origin a link reported has no lock, and says that nothing '
      'verifies it', (tester) async {
    await pump(tester, byLink: true);
    expect(find.text('jup.ag'), findsOneWidget);
    expect(lock(), findsNothing);
    expect(
      find.text(
        'This request came by link from another app or website, which says '
        "it is jup.ag. mallow can't verify that.",
      ),
      findsOneWidget,
    );
    expect(
      find.bySemanticsLabel(
        'Request by link, from a sender that says it is https://jup.ag',
      ),
      findsOne,
    );
  });
}
