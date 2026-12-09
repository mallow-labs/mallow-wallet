import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mallow_wallet/core/services/feature_slots.dart';

class _Counter extends StatefulWidget {
  const _Counter(this.name);

  final String name;

  @override
  State<_Counter> createState() => _CounterState();
}

class _CounterState extends State<_Counter> {
  int taps = 0;

  @override
  Widget build(BuildContext context) => GestureDetector(
    onTap: () => setState(() => taps++),
    child: Text('${widget.name} $taps'),
  );
}

void main() {
  late FeatureSlot slot;

  setUp(() => slot = FeatureSlot());

  Future<void> pump(WidgetTester tester, {VoidCallback? onClose}) =>
      tester.pumpWidget(
        MaterialApp(
          home: Align(
            alignment: Alignment.topLeft,
            child: FeatureSlotView(slot: slot, onClose: onClose),
          ),
        ),
      );

  List<String> shown(WidgetTester tester) {
    final texts = find.byType(Text).evaluate().toList()
      ..sort(
        (a, b) => tester
            .getTopLeft(find.byWidget(a.widget))
            .dy
            .compareTo(tester.getTopLeft(find.byWidget(b.widget)).dy),
      );
    return [for (final e in texts) (e.widget as Text).data!];
  }

  testWidgets('an empty slot takes no room', (tester) async {
    await pump(tester);
    expect(tester.getSize(find.byType(FeatureSlotView)), Size.zero);
  });

  testWidgets('several features share it, in order', (tester) async {
    await pump(tester);
    slot
      ..add('b', (_, {onClose}) => const Text('b'))
      ..add('c', (_, {onClose}) => const Text('c'), order: 1)
      ..add('a', (_, {onClose}) => const Text('a'), order: -1)
      ..add('b2', (_, {onClose}) => const Text('b2'));
    await tester.pump();
    expect(shown(tester), ['a', 'b', 'b2', 'c']);
  });

  testWidgets('moving one keeps what it holds', (tester) async {
    slot
      ..add('a', (_, {onClose}) => const _Counter('a'))
      ..add('b', (_, {onClose}) => const _Counter('b'));
    await pump(tester);
    await tester.tap(find.text('b 0'));
    slot.reorder('b', -1);
    await tester.pump();
    expect(shown(tester), ['b 1', 'a 0']);

    var changes = 0;
    slot
      ..addListener(() => changes++)
      ..reorder('b', -1)
      ..reorder('missing', 3);
    expect(changes, 0);
  });

  testWidgets('adding again replaces, and the host can be closed', (
    tester,
  ) async {
    var closed = 0;
    slot
      ..add('a', (_, {onClose}) => const Text('old'))
      ..add(
        'a',
        (_, {onClose}) =>
            TextButton(onPressed: onClose, child: const Text('new')),
      );
    await pump(tester, onClose: () => closed++);
    expect(shown(tester), ['new']);
    await tester.tap(find.text('new'));
    expect(closed, 1);
  });
}
