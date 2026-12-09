import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mallow_wallet/features/portfolio/models/token_balance.dart';
import 'package:mallow_wallet/features/send/widgets/send_amount_step.dart';
import 'package:mallow_wallet/shared/theme/mallow_theme.dart';
import 'package:mallow_wallet/shared/widgets/loading_indicator.dart';
import 'package:mallow_wallet/shared/widgets/mallow_button.dart';

/// A Max reads the balance and prices the fee before it has an amount — a
/// native-SOL Max simulates the transfer — so the step has to show that it is
/// working, and must not take another Half, Max or Next until it lands.
void main() {
  const sol = TokenBalance(
    mint: 'So11111111111111111111111111111111111111112',
    symbol: 'SOL',
    name: 'Solana',
    decimals: 9,
    rawBalance: 1000000000,
    uiBalance: 1.0,
    isNative: true,
  );

  Future<({List<String> taps})> pumpStep(
    WidgetTester tester, {
    required bool isComputingMax,
  }) async {
    final taps = <String>[];
    await tester.pumpWidget(
      MaterialApp(
        theme: MallowTheme.lightTheme,
        home: Scaffold(
          body: SendAmountStep(
            token: sol,
            controller: TextEditingController(),
            focusNode: FocusNode(),
            errorText: null,
            fiatText: null,
            isValidating: false,
            isComputingMax: isComputingMax,
            onChanged: (_) {},
            onHalf: () => taps.add('half'),
            onMax: () => taps.add('max'),
            onBack: null,
            onCancel: () {},
            onNext: () => taps.add('next'),
          ),
        ),
      ),
    );
    // The loader loops, so settle would never return.
    await tester.pump();
    return (taps: taps);
  }

  testWidgets('shows a spinner on Max and holds Half, Max and Next', (
    tester,
  ) async {
    final (:taps) = await pumpStep(tester, isComputingMax: true);

    expect(find.byType(MallowLoader), findsWidgets);
    expect(find.bySemanticsLabel('Calculating Max'), findsOneWidget);
    final next = find.widgetWithText(MallowButton, 'Next');
    expect(tester.widget<MallowButton>(next).isLoading, isTrue);

    await tester.tap(find.text('Half'));
    await tester.tap(find.text('Max'), warnIfMissed: false);
    await tester.tap(next, warnIfMissed: false);
    expect(taps, isEmpty);
  });

  testWidgets('idle: no spinner, and the chips respond', (tester) async {
    final (:taps) = await pumpStep(tester, isComputingMax: false);

    expect(find.byType(MallowLoader), findsNothing);
    await tester.tap(find.text('Half'));
    await tester.tap(find.text('Max'));
    expect(taps, ['half', 'max']);
  });
}
