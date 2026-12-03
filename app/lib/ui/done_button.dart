import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../data/database.dart';
import '../l10n/app_localizations.dart';
import '../providers.dart';
import 'labels.dart';
import 'planning_ui.dart' show waitingOnProvider;

/// A compact "Open ▾" button that sets any status.
class StatusChip extends ConsumerWidget {
  const StatusChip({super.key, required this.node});

  final Node node;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final l10n = AppLocalizations.of(context);
    final scheme = Theme.of(context).colorScheme;
    // Waiting comes from "needs first" (§6.18), not from the menu.
    final waitingOn = ref.watch(waitingOnProvider(node.id)).value ?? const [];
    final waiting =
        waitingOn.isNotEmpty &&
        (node.status == NodeStatus.open || node.status == NodeStatus.active);
    final shown = waiting ? NodeStatus.waiting : node.status;
    final (bg, fg) = switch (shown) {
      NodeStatus.open => (scheme.surfaceContainerHighest, scheme.onSurface),
      NodeStatus.done => (scheme.primaryContainer, scheme.onPrimaryContainer),
      NodeStatus.dropped => (
        scheme.surfaceContainerHigh,
        scheme.onSurfaceVariant,
      ),
      _ => (scheme.tertiaryContainer, scheme.onTertiaryContainer),
    };
    final chip = MenuAnchor(
      menuChildren: statusMenuItems(context, ref, node),
      builder: (context, controller, _) => Material(
        color: bg,
        shape: const StadiumBorder(),
        child: InkWell(
          customBorder: const StadiumBorder(),
          onTap: () =>
              controller.isOpen ? controller.close() : controller.open(),
          child: Padding(
            padding: const EdgeInsetsDirectional.fromSTEB(12, 4, 6, 4),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(
                  l10n.nodeStatus(shown),
                  style: Theme.of(context).textTheme.labelLarge
                      ?.copyWith(color: fg),
                ),
                Icon(Icons.arrow_drop_down, size: 20, color: fg),
              ],
            ),
          ),
        ),
      ),
    );
    if (!waiting) return chip;
    return Tooltip(
      message: l10n.waitingOn(
        waitingOn.map((n) => l10n.titleOrUntitled(n.title)).join(', '),
      ),
      child: chip,
    );
  }
}

/// All five statuses, the current one ticked. "Done" here ends a repeating
/// item for good; the Done button only completes its current occurrence.
List<Widget> statusMenuItems(BuildContext context, WidgetRef ref, Node node) {
  final l10n = AppLocalizations.of(context);
  return [
    for (final s in NodeStatus.values)
      // Waiting is set by "needs first", never picked (§6.18).
      if (s != NodeStatus.waiting || node.status == NodeStatus.waiting)
        MenuItemButton(
          leadingIcon: Icon(s == node.status ? Icons.check : null),
          onPressed: s == node.status
              ? null
              : () async =>
                    (await ref.read(nodeRepositoryProvider.future))
                        .setStatus(node.id, s),
          child: Text(l10n.nodeStatus(s)),
        ),
  ];
}
