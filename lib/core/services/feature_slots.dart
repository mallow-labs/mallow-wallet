import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';
import 'package:injectable/injectable.dart';

/// Builds what an optional feature puts in a slot. [onClose] closes the
/// surface that hosts the slot (the account menu drawer), or is null where
/// there is nothing to close.
typedef FeatureSlotBuilder =
    Widget Function(BuildContext context, {VoidCallback? onClose});

/// Places in shipped screens where optional features can each add a widget
/// without the screen naming them.
///
/// Each slot is empty by default, which leaves its screen exactly as it is. A
/// feature adds its builder when it registers at startup, and the builder
/// decides for itself, on every build, whether to show anything: it returns a
/// zero-size widget when it has nothing to say.
@lazySingleton
class FeatureSlots {
  /// Banners at the top of the home feed, under the account attention banner
  /// and above the daily spotlight.
  final FeatureSlot homeBanner = FeatureSlot();

  /// Rows in the account menu, after the fixed rows.
  final FeatureSlot accountMenuRow = FeatureSlot();
}

/// One place that several features can fill at once.
class FeatureSlot extends ChangeNotifier {
  final Map<String, ({FeatureSlotBuilder builder, int order})> _entries = {};

  /// Every entry, by feature: lowest order first, and equal orders in the
  /// sequence they were added.
  Iterable<MapEntry<String, FeatureSlotBuilder>> get entries {
    final list = _entries.entries.toList();
    final rank = {for (final (i, e) in list.indexed) e.key: i};
    list.sort((a, b) {
      final byOrder = a.value.order.compareTo(b.value.order);
      return byOrder != 0 ? byOrder : rank[a.key]!.compareTo(rank[b.key]!);
    });
    return [for (final e in list) MapEntry(e.key, e.value.builder)];
  }

  /// Puts [feature]'s widget in the slot.
  void add(String feature, FeatureSlotBuilder builder, {int order = 0}) {
    _entries[feature] = (builder: builder, order: order);
    notifyListeners();
  }

  /// Moves [feature]'s widget. Does nothing when it is not in the slot or is
  /// already there.
  void reorder(String feature, int order) {
    final entry = _entries[feature];
    if (entry == null || entry.order == order) return;
    _entries[feature] = (builder: entry.builder, order: order);
    notifyListeners();
  }
}

/// Renders whatever [slot] currently holds, rebuilding when a feature adds or
/// moves its widget. Nothing when it is empty.
class FeatureSlotView extends StatelessWidget {
  const FeatureSlotView({required this.slot, this.onClose, super.key});

  final FeatureSlot slot;
  final VoidCallback? onClose;

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: slot,
      builder: (context, _) {
        final entries = slot.entries;
        if (entries.isEmpty) return const SizedBox.shrink();
        return Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            for (final entry in entries)
              KeyedSubtree(
                // Keeps each feature's state when the order changes.
                key: ValueKey(entry.key),
                child: entry.value(context, onClose: onClose),
              ),
          ],
        );
      },
    );
  }
}
