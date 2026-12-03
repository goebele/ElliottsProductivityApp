import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:intl/intl.dart';

import '../data/database.dart';
import '../domain/dependencies.dart';
import '../domain/planning.dart';
import '../l10n/app_localizations.dart';
import '../providers.dart';
import 'labels.dart';
import 'node_link_picker.dart';
import 'peek.dart';
import 'property_rows.dart';
import 'tree_pane.dart' show OpenNode;

/// Planning facts on a task (v0.27, §6.18): priority, "needs first" and
/// Waiting.

final waitingOnProvider = StreamProvider.family<List<Node>, String>((
  ref,
  id,
) async* {
  final repo = await ref.watch(nodeRepositoryProvider.future);
  yield* repo.dependencies.watchWaitingOn(id);
});

final prerequisitesProvider = StreamProvider.family<List<Node>, String>((
  ref,
  id,
) async* {
  final repo = await ref.watch(nodeRepositoryProvider.future);
  yield* repo.dependencies.watchPrerequisites(id);
});

final dependentsProvider = StreamProvider.family<List<Node>, String>((
  ref,
  id,
) async* {
  final repo = await ref.watch(nodeRepositoryProvider.future);
  yield* repo.dependencies.watchDependents(id);
});

final deadlineConflictsProvider =
    StreamProvider.family<List<DeadlineConflict>, String>((ref, id) async* {
      final repo = await ref.watch(nodeRepositoryProvider.future);
      yield* repo.dependencies.watchConflicts(id);
    });

/// A flag for High, an arrow for Low, nothing for Normal.
IconData? priorityIcon(TaskPriority p) => switch (p) {
  TaskPriority.high => Icons.flag,
  TaskPriority.low => Icons.south,
  TaskPriority.normal => null,
};

Color? priorityColor(TaskPriority p, ThemeData theme) => switch (p) {
  TaskPriority.high => theme.colorScheme.error,
  TaskPriority.low => theme.colorScheme.onSurfaceVariant,
  TaskPriority.normal => null,
};

String priorityName(AppLocalizations l10n, TaskPriority p) => switch (p) {
  TaskPriority.high => l10n.priorityHigh,
  TaskPriority.normal => l10n.priorityNormal,
  TaskPriority.low => l10n.priorityLow,
};

/// The small priority mark before a title in lists; nothing for Normal.
class PriorityMark extends StatelessWidget {
  const PriorityMark({super.key, required this.node, this.size = 16});

  final Node node;
  final double size;

  @override
  Widget build(BuildContext context) {
    final p = priorityOf(node);
    final icon = priorityIcon(p);
    if (icon == null) return const SizedBox.shrink();
    return Tooltip(
      message: priorityName(AppLocalizations.of(context), p),
      child: Padding(
        padding: const EdgeInsetsDirectional.only(end: 4),
        child: Icon(
          icon,
          size: size,
          color: priorityColor(p, Theme.of(context)),
        ),
      ),
    );
  }
}

/// The task page's priority chip, after the status: High / Normal / Low.
class PriorityChip extends ConsumerWidget {
  const PriorityChip({super.key, required this.node});

  final Node node;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final l10n = AppLocalizations.of(context);
    final theme = Theme.of(context);
    final p = priorityOf(node);
    return MenuAnchor(
      menuChildren: [
        for (final q in TaskPriority.values)
          MenuItemButton(
            leadingIcon: Icon(
              q == p ? Icons.check : priorityIcon(q),
              color: q == p ? null : priorityColor(q, theme),
            ),
            onPressed: q == p
                ? null
                : () async =>
                      (await ref.read(nodeRepositoryProvider.future))
                          .setPriority(node.id, q),
            child: Text(priorityName(l10n, q)),
          ),
      ],
      // Just an icon (it shares the title row with the status): a flag for
      // High, an arrow for Low, a faint outlined flag for Normal.
      builder: (context, controller, _) => IconButton(
        tooltip: l10n.priorityIs(priorityName(l10n, p)),
        visualDensity: VisualDensity.compact,
        icon: Icon(
          priorityIcon(p) ?? Icons.outlined_flag,
          size: 20,
          color:
              priorityColor(p, theme) ??
              theme.colorScheme.onSurfaceVariant.withValues(alpha: 0.6),
        ),
        onPressed: () =>
            controller.isOpen ? controller.close() : controller.open(),
      ),
    );
  }
}

/// "Needs first": the tasks to finish before this one (✕ removes, + adds),
/// a warning for one due too late, and "Needed by" when others need it.
class NeedsFirstRows extends ConsumerWidget {
  const NeedsFirstRows({super.key, required this.node, required this.onOpen});

  final Node node;
  final OpenNode onOpen;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final l10n = AppLocalizations.of(context);
    final theme = Theme.of(context);
    final needs = ref.watch(prerequisitesProvider(node.id)).value ?? const [];
    final waiting = {
      for (final n in ref.watch(waitingOnProvider(node.id)).value ?? const [])
        n.id,
    };
    final conflicts =
        ref.watch(deadlineConflictsProvider(node.id)).value ?? const [];
    final dependents = ref.watch(dependentsProvider(node.id)).value ?? const [];
    final day = DateFormat.MMMd(Localizations.localeOf(context).toString());

    Future<void> add() async {
      final picked = await pickNodeLink(
        context,
        title: l10n.needsFirstPick,
        itemsOnly: true,
      );
      if (picked == null || !context.mounted) return;
      final repo = await ref.read(nodeRepositoryProvider.future);
      final ok = await repo.dependencies.add(node.id, picked.id);
      if (!ok && context.mounted) {
        ScaffoldMessenger.of(context)
          ..hideCurrentSnackBar()
          ..showSnackBar(SnackBar(content: Text(l10n.needsFirstRefused)));
      }
    }

    Widget chip(Node n, {VoidCallback? onDeleted}) {
      final done = !waiting.contains(n.id);
      return PeekTarget(
        nodeId: n.id,
        onOpen: onOpen,
        child: InputChip(
          visualDensity: VisualDensity.compact,
          avatar: Icon(
            done ? Icons.check_circle_outline : Icons.hourglass_empty,
            size: 16,
          ),
          label: Text(
            l10n.titleOrUntitled(n.title),
            style: done
                ? const TextStyle(decoration: TextDecoration.lineThrough)
                : null,
          ),
          onPressed: () => onOpen(n.id),
          onDeleted: onDeleted,
          deleteButtonTooltipMessage: l10n.needsFirstRemove,
        ),
      );
    }

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        PropertyRow(
          label: l10n.needsFirst,
          child: Wrap(
            spacing: 6,
            runSpacing: 6,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              for (final n in needs)
                chip(
                  n,
                  onDeleted: () async =>
                      (await ref.read(nodeRepositoryProvider.future))
                          .dependencies
                          .remove(node.id, n.id),
                ),
              // A prerequisite due after this one needs it: offer the fix.
              for (final c in conflicts)
                ActionChip(
                  visualDensity: VisualDensity.compact,
                  avatar: Icon(
                    Icons.warning_amber,
                    size: 16,
                    color: theme.colorScheme.error,
                  ),
                  label: Text(
                    l10n.needsFirstLate(
                      l10n.titleOrUntitled(c.prerequisite.title),
                      day.format(c.due),
                      day.format(c.wanted),
                    ),
                  ),
                  onPressed: () async =>
                      (await ref.read(nodeRepositoryProvider.future))
                          .dependencies
                          .moveEarlier(c.prerequisite.id),
                ),
              RowAddButton(tooltip: l10n.needsFirstAdd, onPressed: add),
            ],
          ),
        ),
        if (dependents.isNotEmpty)
          PropertyRow(
            label: l10n.neededBy,
            child: Wrap(
              spacing: 6,
              runSpacing: 6,
              children: [
                for (final n in dependents)
                  PeekTarget(
                    nodeId: n.id,
                    onOpen: onOpen,
                    child: ActionChip(
                      visualDensity: VisualDensity.compact,
                      avatar: Icon(nodeTypeIcon(n.type), size: 16),
                      label: Text(l10n.titleOrUntitled(n.title)),
                      onPressed: () => onOpen(n.id),
                    ),
                  ),
              ],
            ),
          ),
      ],
    );
  }
}
