import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../data/database.dart';
import '../domain/completion.dart';
import '../domain/logs.dart';
import '../domain/review.dart' show formatMinutes;
import '../l10n/app_localizations.dart';
import '../providers.dart';
import 'logs_ui.dart';
import 'markdown.dart';
import 'prompt_dialog.dart';
import 'timer.dart';
import 'tree_pane.dart';

/// Requirements in a task's Items (DESIGN.md §6.7.1): its timer, counter
/// and log rows, and "+ Completion condition". Its checkboxes are its items.

final requirementsProvider = StreamProvider.family<RequirementsState, String>((
  ref,
  id,
) async* {
  final repo = await ref.watch(nodeRepositoryProvider.future);
  final db = ref.watch(databaseProvider);
  yield* db
      .customSelect(
        'SELECT 1 AS requirements_state',
        readsFrom: {
          db.nodes,
          db.occurrenceCompletions,
          db.counterTicks,
          db.logEntries,
          db.timeEntries,
        },
      )
      .watch()
      .asyncMap((_) => repo.completion.state(id));
});

Future<CompletionService> _svc(WidgetRef ref) async =>
    (await ref.read(nodeRepositoryProvider.future)).completion;

/// "+ Completion condition": Finished (a checkbox), a counter, a timer or
/// a log.
class AddRequirementButton extends ConsumerWidget {
  const AddRequirementButton({super.key, required this.node});

  final Node node;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final l10n = AppLocalizations.of(context);
    return MenuAnchor(
      menuChildren: [
        MenuItemButton(
          leadingIcon: const Icon(Icons.check_box_outlined),
          onPressed: () async {
            final title = await promptText(
              context,
              title: l10n.requirementCheckboxAsk,
              hint: l10n.requirementCheckbox,
            );
            if (title == null) return;
            await (await _svc(ref)).addCheckbox(
              node.id,
              title.isEmpty ? l10n.requirementCheckbox : title,
            );
          },
          child: Text(l10n.requirementCheckbox),
        ),
        MenuItemButton(
          leadingIcon: const Icon(Icons.exposure_plus_1),
          onPressed: node.counterTarget != null
              ? null
              : () async {
                  final n = await promptNumber(
                    context,
                    title: l10n.completionCounterAsk,
                    initial: 4,
                  );
                  if (n != null) await (await _svc(ref)).setCounter(node.id, n);
                },
          child: Text(l10n.completionCounter),
        ),
        MenuItemButton(
          leadingIcon: const Icon(Icons.timer_outlined),
          onPressed: node.timerMinutes != null
              ? null
              : () async {
                  final n = await promptNumber(
                    context,
                    title: l10n.completionTimerAsk,
                    initial: 30,
                    suffix: 'min',
                  );
                  if (n != null) await (await _svc(ref)).setTimer(node.id, n);
                },
          child: Text(l10n.completionTimer),
        ),
        // Any number of logs: one per thing to record.
        MenuItemButton(
          leadingIcon: const Icon(Icons.post_add),
          onPressed: () => addLogDialog(context, ref, node),
          child: Text(l10n.completionLog),
        ),
      ],
      builder: (context, controller, _) => TextButton.icon(
        icon: const Icon(Icons.add_task),
        label: Text(l10n.requirementAdd),
        onPressed: () =>
            controller.isOpen ? controller.close() : controller.open(),
      ),
    );
  }
}

/// A requirement's label: Markdown on one line (links open), in the row's
/// title style.
class RequirementLabel extends StatelessWidget {
  const RequirementLabel(this.markdown, {super.key, this.onOpenNode});

  final String markdown;
  final OpenNode? onOpenNode;

  @override
  Widget build(BuildContext context) => MarkdownView(
    markdown,
    onOpenNode: onOpenNode,
    textStyle: Theme.of(context).textTheme.titleSmall,
  );
}

/// The timer, counter and log rows above a task's checkboxes.
class RequirementRows extends ConsumerWidget {
  const RequirementRows({super.key, required this.node, required this.onOpen});

  final Node node;
  final OpenNode onOpen;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final l10n = AppLocalizations.of(context);
    final theme = Theme.of(context);
    final s = ref.watch(requirementsProvider(node.id)).value;

    Future<void> editLabel(
      String current,
      Future<void> Function(String) save,
    ) async {
      final text = await promptText(
        context,
        title: l10n.labelEdit,
        initial: current,
        hint: l10n.labelMarkdownHelp,
      );
      if (text != null) await save(text);
    }

    Widget row({
      required IconData icon,
      required String label,
      required bool met,
      double? progress,
      required String text,
      required List<Widget> actions,
      VoidCallback? onEdit,
      required VoidCallback onEditLabel,
      required VoidCallback onRemove,
      Widget? textWidget,
      Widget? bottom,
    }) {
      return Card(
        margin: const EdgeInsets.only(bottom: 6),
        child: Padding(
          padding: const EdgeInsets.fromLTRB(12, 4, 0, 8),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Row(
                children: [
                  Icon(
                    met ? Icons.check_circle : icon,
                    size: 20,
                    color: met ? theme.colorScheme.primary : null,
                  ),
                  const SizedBox(width: 10),
                  // Long labels wrap; links in them open.
                  Flexible(
                    child: ConstrainedBox(
                      constraints: const BoxConstraints(maxWidth: 280),
                      child: RequirementLabel(label, onOpenNode: onOpen),
                    ),
                  ),
                  const SizedBox(width: 12),
                  Expanded(
                    child: InkWell(
                      borderRadius: BorderRadius.circular(4),
                      onTap: onEdit,
                      child: Padding(
                        padding: const EdgeInsets.symmetric(vertical: 8),
                        child:
                            textWidget ??
                            Text(text, style: theme.textTheme.bodyLarge),
                      ),
                    ),
                  ),
                  ...actions,
                  PopupMenuButton<VoidCallback>(
                    tooltip: l10n.requirementMenu,
                    icon: const Icon(Icons.more_vert, size: 20),
                    onSelected: (f) => f(),
                    itemBuilder: (_) => [
                      PopupMenuItem(
                        value: onEditLabel,
                        child: Text(l10n.labelEdit),
                      ),
                      PopupMenuItem(
                        value: onRemove,
                        child: Text(l10n.requirementRemove),
                      ),
                    ],
                  ),
                ],
              ),
              if (bottom != null)
                Padding(
                  padding: const EdgeInsets.only(right: 12),
                  child: bottom,
                )
              else if (progress != null)
                Padding(
                  padding: const EdgeInsets.only(right: 12),
                  child: ClipRRect(
                    borderRadius: BorderRadius.circular(4),
                    child: LinearProgressIndicator(
                      value: progress.clamp(0, 1),
                      minHeight: 6,
                    ),
                  ),
                ),
            ],
          ),
        ),
      );
    }

    double frac(Tally? t) =>
        t == null || t.target == 0 ? 0 : t.value / t.target;
    bool reached(Tally? t) => t != null && t.value >= t.target;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (node.timerMinutes case final minutes?)
          row(
            icon: Icons.timer_outlined,
            label: node.timerLabel ?? l10n.completionTimer,
            met: reached(s?.timer),
            text: '',
            // The current run against the target (not all time tracked);
            // once a run has reached it, done for this occurrence.
            textWidget: reached(s?.timer)
                ? Text(
                    l10n.timerConditionDone(formatMinutes(minutes)),
                    style: theme.textTheme.bodyLarge,
                  )
                : TimerRunBuilder(
                    nodeId: node.id,
                    builder: (context, seconds) => Text(
                      l10n.timerConditionRun(
                        formatClock(Duration(seconds: seconds)),
                        formatClock(Duration(minutes: minutes)),
                      ),
                      style: theme.textTheme.bodyLarge,
                    ),
                  ),
            bottom: ClipRRect(
              borderRadius: BorderRadius.circular(4),
              child: reached(s?.timer)
                  ? const LinearProgressIndicator(value: 1, minHeight: 6)
                  : TimerRunBuilder(
                      nodeId: node.id,
                      builder: (context, seconds) => LinearProgressIndicator(
                        value: (seconds / (minutes * 60)).clamp(0, 1),
                        minHeight: 6,
                      ),
                    ),
            ),
            actions: [TimerButton(node: node)],
            onEdit: () async {
              final n = await promptNumber(
                context,
                title: l10n.completionTimerAsk,
                initial: minutes,
                suffix: 'min',
              );
              if (n != null) await (await _svc(ref)).setTimer(node.id, n);
            },
            onEditLabel: () => editLabel(
              node.timerLabel ?? '',
              (t) async => (await _svc(ref)).setTimerLabel(node.id, t),
            ),
            onRemove: () async => (await _svc(ref)).setTimer(node.id, null),
          ),
        if (node.counterTarget case final target?)
          row(
            icon: Icons.exposure_plus_1,
            label: node.counterLabel ?? l10n.completionCounter,
            met: reached(s?.counter),
            progress: frac(s?.counter),
            text: l10n.completionCounterState(s?.counter?.value ?? 0, target),
            actions: [
              IconButton(
                tooltip: l10n.completionCountDown,
                icon: const Icon(Icons.remove),
                onPressed: (s?.counter?.value ?? 0) <= 0
                    ? null
                    : () async => (await _svc(ref)).tick(node.id, delta: -1),
              ),
              FilledButton.icon(
                icon: const Icon(Icons.add, size: 18),
                label: Text(l10n.completionCountUp),
                onPressed: () async => (await _svc(ref)).tick(node.id),
              ),
            ],
            onEdit: () async {
              final n = await promptNumber(
                context,
                title: l10n.completionCounterAsk,
                initial: target,
              );
              if (n != null) await (await _svc(ref)).setCounter(node.id, n);
            },
            onEditLabel: () => editLabel(
              node.counterLabel ?? '',
              (t) async => (await _svc(ref)).setCounterLabel(node.id, t),
            ),
            onRemove: () async => (await _svc(ref)).setCounter(node.id, null),
          ),
        for (final def in logDefsOf(node))
          () {
            final status = s?.logs
                ?.where((l) => l.def.id == def.id)
                .firstOrNull;
            final last = status?.last;
            return row(
              icon: logIcon(def.kind),
              label: logLabelOf(l10n, def),
              met: status?.met ?? false,
              text: last == null
                  ? l10n.logNever
                  : def.kind == LogKind.text
                  ? l10n.logLastNote(logWhenText(context, last.loggedAt))
                  : l10n.logLast(
                      logValueText(l10n, last),
                      logWhenText(context, last.loggedAt),
                    ),
              actions: [
                // A text log: open the newest note again to change it.
                if (def.kind == LogKind.text && last?.noteId != null)
                  IconButton(
                    tooltip: l10n.logEditLast,
                    icon: const Icon(Icons.edit_outlined),
                    onPressed: () => onOpen(last!.noteId!),
                  ),
                FilledButton.tonalIcon(
                  icon: Icon(
                    def.kind == LogKind.text ? Icons.edit_note : Icons.add,
                    size: 18,
                  ),
                  label: Text(
                    def.kind == LogKind.text ? l10n.logWrite : l10n.logSubmit,
                  ),
                  onPressed: () =>
                      submitLog(context, ref, node, def, onOpen: onOpen),
                ),
              ],
              onEditLabel: () => editLabel(
                def.label,
                (t) async => (await _svc(ref)).setLogLabel(node.id, def.id, t),
              ),
              onRemove: () async =>
                  (await _svc(ref)).removeLog(node.id, def.id),
            );
          }(),
      ],
    );
  }
}
