import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:intl/intl.dart';

import '../data/database.dart';
import '../domain/logs.dart';
import '../domain/markdown_format.dart';
import '../domain/review.dart' show formatMinutes;
import '../domain/search.dart';
import '../domain/today.dart';
import '../l10n/app_localizations.dart';
import '../providers.dart';
import 'labels.dart';
import 'logs_ui.dart';
import 'peek.dart';
import 'planning_ui.dart';
import 'tags.dart';
import 'time_ui.dart' show askEstimate;
import 'tree_pane.dart';
import 'tree_providers.dart';
import 'values.dart';

/// Today (DESIGN.md §6.7): the home screen. It fills itself with what's due
/// (which kinds is up to you), plus what you add; anything can be removed
/// for the day, and the list can be dragged into order.

final todayProvider = StreamProvider<TodayList>((ref) async* {
  final repo = await ref.watch(nodeRepositoryProvider.future);
  yield* repo.today.watch();
});

final todaySettingsProvider = FutureProvider<TodaySettings>((ref) async {
  final repo = await ref.watch(nodeRepositoryProvider.future);
  ref.watch(todayProvider); // re-read when Today changes
  return repo.today.settings();
});

class TodayPage extends ConsumerWidget {
  const TodayPage({super.key, required this.onOpen});

  final OpenNode onOpen;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final l10n = AppLocalizations.of(context);
    final theme = Theme.of(context);
    final locale = Localizations.localeOf(context).toString();
    final list = ref.watch(todayProvider).value;
    final items = list?.items ?? const <TodayItem>[];
    final blocks = list?.blocks ?? const <TodayBlock>[];

    // Blocks move whole; the order is saved per task.
    Future<void> reorder(int from, int to) async {
      final order = [...blocks];
      final moved = order.removeAt(from);
      order.insert(to.clamp(0, order.length), moved);
      await (await ref.read(nodeRepositoryProvider.future)).today.reorder([
        for (final b in order)
          for (final i in b.items) i.node.id,
      ]);
    }

    // "+": a new task, on Today, opened to be named (§6.7).
    Future<void> newTask() async {
      final repo = await ref.read(nodeRepositoryProvider.future);
      final id = await repo.create(title: '');
      await repo.today.add(id);
      onOpen(id);
    }

    return Stack(
      children: [
        Positioned.fill(
          child: _list(
            context,
            ref,
            l10n,
            theme,
            locale,
            list,
            items,
            blocks,
            reorder,
          ),
        ),
        PositionedDirectional(
          end: 16,
          bottom: 16,
          child: FloatingActionButton(
            tooltip: l10n.todayNewTask,
            onPressed: newTask,
            child: const Icon(Icons.add),
          ),
        ),
      ],
    );
  }

  Widget _list(
    BuildContext context,
    WidgetRef ref,
    AppLocalizations l10n,
    ThemeData theme,
    String locale,
    TodayList? list,
    List<TodayItem> items,
    List<TodayBlock> blocks,
    Future<void> Function(int, int) reorder,
  ) {
    return ListView(
      // Room at the bottom for the + button.
      padding: const EdgeInsets.fromLTRB(24, 16, 24, 96),
      children: [
        Row(
          crossAxisAlignment: CrossAxisAlignment.end,
          children: [
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(l10n.todayView, style: theme.textTheme.headlineSmall),
                  Text(
                    DateFormat.MMMMEEEEd(locale).format(DateTime.now()),
                    style: theme.textTheme.bodyMedium,
                  ),
                ],
              ),
            ),
            if (items.isNotEmpty)
              Padding(
                padding: const EdgeInsets.only(right: 8),
                child: Text(
                  l10n.todayDoneCount(list!.doneCount, items.length),
                  style: theme.textTheme.labelLarge,
                ),
              ),
            IconButton(
              tooltip: l10n.todayPickOne,
              icon: const Icon(Icons.casino_outlined),
              onPressed: () => showDialog<void>(
                context: context,
                builder: (_) => const _PickOneDialog(),
              ),
            ),
            const _SettingsMenu(),
          ],
        ),
        if (items.isNotEmpty) ...[
          const SizedBox(height: 8),
          ClipRRect(
            borderRadius: BorderRadius.circular(4),
            child: LinearProgressIndicator(
              value: list!.doneCount / items.length,
              minHeight: 6,
            ),
          ),
        ],
        if (list != null && list.leftOver.isNotEmpty)
          _LeftOverCard(nodes: list.leftOver),
        const SizedBox(height: 12),
        if (list != null && items.isEmpty)
          Padding(
            padding: const EdgeInsets.all(24),
            child: Text(l10n.todayEmpty, textAlign: TextAlign.center),
          ),
        ReorderableListView(
          shrinkWrap: true,
          physics: const NeverScrollableScrollPhysics(),
          buildDefaultDragHandles: false,
          onReorderItem: reorder,
          children: [
            for (final (i, block) in blocks.indexed)
              _TodayBlockCard(
                key: ValueKey(block.parent?.id ?? block.items.first.node.id),
                block: block,
                index: i,
                onOpen: onOpen,
              ),
          ],
        ),
      ],
    );
  }
}

/// One block: a task on its own, or tasks attached under their parent
/// ("Workout" with Pushups, Cardio, Stretches).
class _TodayBlockCard extends ConsumerWidget {
  const _TodayBlockCard({
    super.key,
    required this.block,
    required this.index,
    required this.onOpen,
  });

  final TodayBlock block;
  final int index;
  final OpenNode onOpen;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final l10n = AppLocalizations.of(context);
    final theme = Theme.of(context);
    final parent = block.parent;
    final handle = ReorderableDragStartListener(
      index: index,
      child: Tooltip(
        message: l10n.reorderHandle,
        child: const Padding(
          padding: EdgeInsets.all(8),
          child: Icon(Icons.drag_indicator),
        ),
      ),
    );

    Future<void> remove(List<TodayItem> items, String title) async {
      final messenger = ScaffoldMessenger.maybeOf(context);
      final today = (await ref.read(nodeRepositoryProvider.future)).today;
      for (final i in items) {
        await today.remove(i.node.id);
      }
      messenger
        ?..hideCurrentSnackBar()
        ..showSnackBar(
          SnackBar(
            persist: false,
            content: Text(l10n.todayRemoved(title)),
            action: SnackBarAction(
              label: l10n.undo,
              onPressed: () async {
                for (final i in items) {
                  await today.add(i.node.id);
                }
              },
            ),
          ),
        );
    }

    if (parent == null) {
      final item = block.items.single;
      return Card(
        margin: const EdgeInsets.only(bottom: 6),
        child: _TodayTaskTile(
          item: item,
          onOpen: onOpen,
          showPath: true,
          trailing: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              IconButton(
                tooltip: l10n.todayRemove,
                icon: const Icon(Icons.close),
                onPressed: () =>
                    remove([item], l10n.titleOrUntitled(item.node.title)),
              ),
              handle,
            ],
          ),
        ),
      );
    }

    final done = block.items.where((i) => i.done).length;
    return Card(
      margin: const EdgeInsets.only(bottom: 6),
      child: Padding(
        padding: const EdgeInsets.only(bottom: 4),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            PeekTarget(
              nodeId: parent.id,
              onOpen: onOpen,
              child: ListTile(
                dense: true,
                title: Text(
                  l10n.titleOrUntitled(parent.title),
                  style: theme.textTheme.titleSmall,
                ),
                subtitle: Text(
                  [
                    _why(context, block.items.first),
                    l10n.todayGroupDone(done, block.items.length),
                  ].join(' · '),
                ),
                trailing: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    IconButton(
                      tooltip: l10n.todayRemove,
                      icon: const Icon(Icons.close),
                      onPressed: () => remove(
                        block.items,
                        l10n.titleOrUntitled(parent.title),
                      ),
                    ),
                    handle,
                  ],
                ),
                onTap: () => onOpen(parent.id),
              ),
            ),
            for (final item in block.items)
              Padding(
                padding: const EdgeInsets.only(left: 24),
                child: _TodayTaskTile(item: item, onOpen: onOpen),
              ),
          ],
        ),
      ),
    );
  }
}

/// Why a task is on Today: "Overdue · 2 days", "Due today", "At 9:00"…
String _why(BuildContext context, TodayItem item) {
  final l10n = AppLocalizations.of(context);
  return switch (item.source) {
    TodaySource.overdue => l10n.todayOverdue(item.overdueDays),
    TodaySource.dueToday => l10n.todayDue,
    TodaySource.event =>
      item.start == null
          ? l10n.calendarEvent
          : l10n.todayAt(TimeOfDay.fromDateTime(item.start!).format(context)),
    TodaySource.routine => l10n.calendarRepeat,
    TodaySource.active => l10n.statusActive,
    TodaySource.picked => l10n.todayPicked,
  };
}

/// A concrete task: its condition's icon and progress ("Checklist 2/6",
/// "1/4", "10/30 min"), or "Define it" when it has none yet.
class _TodayTaskTile extends ConsumerWidget {
  const _TodayTaskTile({
    required this.item,
    required this.onOpen,
    this.showPath = false,
    this.trailing,
  });

  final TodayItem item;
  final OpenNode onOpen;
  final bool showPath;
  final Widget? trailing;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final l10n = AppLocalizations.of(context);
    final theme = Theme.of(context);
    final n = item.node;
    final c = item.condition;
    final undefined = c.undefined && !item.done;
    // One part per requirement: "Checklist 2/6 · 1/4 · 10/30 min".
    final parts = [
      if (c.boxes case final b?)
        l10n.conditionChecklistProgress(b.value, b.target),
      if (c.counter case final k?)
        l10n.conditionCounterProgress(k.value, k.target),
      if (c.timer case final t?) l10n.conditionTimerProgress(t.value, t.target),
      if (c.logs case final logs?)
        l10n.conditionLogProgress(logs.where((l) => l.met).length, logs.length),
    ];
    final icon = undefined
        ? Icons.edit_note
        : c.timer != null && c.boxes == null && c.counter == null
        ? Icons.timer_outlined
        : c.counter != null && c.boxes == null
        ? Icons.exposure_plus_1
        : c.logs != null && c.boxes == null
        ? Icons.post_add
        : Icons.checklist;
    // Logs still to submit (this occurrence): a button to log right here.
    final pending = [
      if (!item.done)
        for (final l in c.logs ?? const <LogStatus>[])
          if (!l.met) l.def,
    ];
    Future<void> log(LogDef d) => submitLog(context, ref, n, d, onOpen: onOpen);
    final Widget? logButton = switch (pending) {
      [] => null,
      [final d] => IconButton(
        tooltip: l10n.todayLog(markdownPlainText(logLabelOf(l10n, d))),
        icon: Icon(logIcon(d.kind)),
        onPressed: () => log(d),
      ),
      _ => PopupMenuButton<LogDef>(
        tooltip: l10n.completionLog,
        icon: const Icon(Icons.post_add),
        onSelected: log,
        itemBuilder: (_) => [
          for (final d in pending)
            PopupMenuItem(
              value: d,
              child: ListTile(
                leading: Icon(logIcon(d.kind)),
                title: Text(markdownPlainText(logLabelOf(l10n, d))),
              ),
            ),
        ],
      ),
    };
    final progress = undefined ? l10n.todayDefineIt : parts.join(' · ');
    // Planning facts (§6.18): what it waits on, and its estimate.
    final waitingOn = item.done
        ? const <Node>[]
        : ref.watch(waitingOnProvider(n.id)).value ?? const <Node>[];
    final estimate = item.done
        ? null
        : n.estimateMinutes == null
        ? l10n.estimateNone
        : formatMinutes(n.estimateMinutes!);
    final ancestors = showPath
        ? ref.watch(ancestorsProvider(n.id)).value ?? const []
        : const [];

    return PeekTarget(
      nodeId: n.id,
      onOpen: onOpen,
      child: ListTile(
        dense: !showPath,
        leading: Icon(
          item.done ? Icons.check_circle : icon,
          color: item.done
              ? theme.colorScheme.primary
              : undefined
              ? theme.colorScheme.tertiary
              : item.source == TodaySource.overdue
              ? theme.colorScheme.error
              : null,
        ),
        title: Row(
          children: [
            if (!item.done) PriorityMark(node: n),
            Flexible(
              child: Text(
                l10n.titleOrUntitled(n.title),
                style: item.done
                    ? TextStyle(
                        decoration: TextDecoration.lineThrough,
                        color: theme.colorScheme.onSurfaceVariant,
                      )
                    : null,
              ),
            ),
          ],
        ),
        subtitle: Text(
          [
            if (waitingOn.isNotEmpty)
              l10n.waitingOn(
                waitingOn.map((w) => l10n.titleOrUntitled(w.title)).join(', '),
              ),
            if (progress.isNotEmpty) progress,
            ?estimate,
            if (showPath) _why(context, item),
            if (ancestors.isNotEmpty)
              ancestors.map((a) => l10n.titleOrUntitled(a.title)).join(' › '),
          ].join(' · '),
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: undefined
              ? TextStyle(color: theme.colorScheme.tertiary)
              : null,
        ),
        trailing: switch ((logButton, trailing)) {
          (null, final t) => t,
          (final b?, null) => b,
          (final b?, final t?) => Row(
            mainAxisSize: MainAxisSize.min,
            children: [b, t],
          ),
        },
        onTap: () => onOpen(n.id),
      ),
    );
  }
}

/// "2 picks from earlier days aren't done" with Keep on today / Drop.
class _LeftOverCard extends ConsumerWidget {
  const _LeftOverCard({required this.nodes});

  final List<Node> nodes;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final l10n = AppLocalizations.of(context);
    final theme = Theme.of(context);
    Future<void> answer(bool keep) async =>
        (await ref.read(nodeRepositoryProvider.future)).today
            .resolveLeftOver([for (final n in nodes) n.id], keep: keep);

    return Card(
      margin: const EdgeInsets.only(top: 12),
      color: theme.colorScheme.secondaryContainer,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(16, 12, 8, 8),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              l10n.todayLeftOver(nodes.length),
              style: theme.textTheme.titleSmall,
            ),
            const SizedBox(height: 4),
            Text(
              nodes.map((n) => l10n.titleOrUntitled(n.title)).join(', '),
              style: theme.textTheme.bodyMedium,
            ),
            Align(
              alignment: AlignmentDirectional.centerEnd,
              child: Wrap(
                spacing: 8,
                children: [
                  TextButton(
                    onPressed: () => answer(false),
                    child: Text(l10n.todayDrop),
                  ),
                  FilledButton(
                    onPressed: () => answer(true),
                    child: Text(l10n.todayKeep),
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// ⚙: which kinds Today adds by itself.
class _SettingsMenu extends ConsumerWidget {
  const _SettingsMenu();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final l10n = AppLocalizations.of(context);
    final s = ref.watch(todaySettingsProvider).value ?? const TodaySettings();
    Future<void> set(TodaySettings next) async {
      await (await ref.read(nodeRepositoryProvider.future)).today
          .setSettings(next);
      ref.invalidate(todaySettingsProvider);
    }

    Widget option(
      String label,
      bool value,
      TodaySettings Function(bool) next,
    ) => CheckboxMenuButton(
      value: value,
      closeOnActivate: false,
      onChanged: (on) => set(next(on ?? false)),
      child: Text(label),
    );

    return MenuAnchor(
      menuChildren: [
        MenuItemButton(onPressed: null, child: Text(l10n.todayAutoTitle)),
        option(
          l10n.todayAutoRoutines,
          s.routines,
          (v) => s.copyWith(routines: v),
        ),
        option(l10n.todayAutoDue, s.dueToday, (v) => s.copyWith(dueToday: v)),
        option(l10n.todayAutoOverdue, s.overdue, (v) => s.copyWith(overdue: v)),
        option(l10n.todayAutoEvents, s.events, (v) => s.copyWith(events: v)),
        option(l10n.todayAutoActive, s.active, (v) => s.copyWith(active: v)),
      ],
      builder: (context, controller, _) => IconButton(
        tooltip: l10n.todaySettings,
        icon: const Icon(Icons.tune),
        onPressed: () =>
            controller.isOpen ? controller.close() : controller.open(),
      ),
    );
  }
}

/// "Pick one for me": a random open item, optionally by tag or value, to
/// add to Today or skip for another.
class _PickOneDialog extends ConsumerStatefulWidget {
  const _PickOneDialog();

  @override
  ConsumerState<_PickOneDialog> createState() => _PickOneDialogState();
}

class _PickOneDialogState extends ConsumerState<_PickOneDialog> {
  final _tagIds = <String>{};
  final _valueIds = <String>{};
  final _skipped = <String>{};
  Node? _pick;
  bool _none = false;

  Future<void> _next() async {
    final today = (await ref.read(nodeRepositoryProvider.future)).today;
    final n = await today.pickOne(
      filters: SearchFilters(tagIds: _tagIds, valueIds: _valueIds),
      exclude: _skipped,
    );
    if (!mounted) return;
    setState(() {
      _pick = n;
      _none = n == null;
      if (n != null) _skipped.add(n.id);
    });
  }

  @override
  void initState() {
    super.initState();
    _next();
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    final theme = Theme.of(context);
    final tags = ref.watch(allTagsProvider).value ?? const [];
    final values = ref.watch(valuesProvider).value ?? const [];
    final pick = _pick;
    final path = pick == null
        ? const <Node>[]
        : ref.watch(ancestorsProvider(pick.id)).value ?? const [];

    void refilter(VoidCallback change) {
      setState(change);
      _skipped.clear();
      _next();
    }

    return AlertDialog(
      title: Text(l10n.todayPickOne),
      content: SizedBox(
        width: 420,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Wrap(
              spacing: 6,
              runSpacing: 6,
              children: [
                for (final v in values)
                  FilterChip(
                    visualDensity: VisualDensity.compact,
                    label: Text(v.name),
                    selected: _valueIds.contains(v.id),
                    onSelected: (on) => refilter(
                      () => on ? _valueIds.add(v.id) : _valueIds.remove(v.id),
                    ),
                  ),
                for (final t in [
                  ...tags.where((t) => t.favorite),
                  ...tags.where((t) => !t.favorite),
                ])
                  FilterChip(
                    visualDensity: VisualDensity.compact,
                    label: Text('#${t.name}'),
                    selected: _tagIds.contains(t.id),
                    onSelected: (on) => refilter(
                      () => on ? _tagIds.add(t.id) : _tagIds.remove(t.id),
                    ),
                  ),
              ],
            ),
            const SizedBox(height: 16),
            if (_none)
              Text(l10n.todayPickNone)
            else if (pick != null)
              Card(
                child: ListTile(
                  leading: Icon(nodeTypeIcon(pick.type)),
                  title: Text(
                    l10n.titleOrUntitled(pick.title),
                    style: theme.textTheme.titleMedium,
                  ),
                  subtitle: path.isEmpty
                      ? null
                      : Text(
                          path
                              .map((a) => l10n.titleOrUntitled(a.title))
                              .join(' › '),
                        ),
                ),
              )
            else
              const Center(child: CircularProgressIndicator()),
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: Text(MaterialLocalizations.of(context).cancelButtonLabel),
        ),
        TextButton(
          onPressed: _none ? null : _next,
          child: Text(l10n.todayPickAnother),
        ),
        FilledButton(
          onPressed: pick == null
              ? null
              : () async {
                  final repo = await ref.read(nodeRepositoryProvider.future);
                  await repo.today.add(pick.id);
                  if (!context.mounted) return;
                  Navigator.pop(context);
                  // Planned without an estimate: ask (§6.18).
                  if (context.mounted) await askEstimate(context, repo, pick);
                },
          child: Text(l10n.todayAdd),
        ),
      ],
    );
  }
}

/// ⋮ "Add to Today" / "Remove from Today" for an item.
class TodayMenuItem extends ConsumerWidget {
  const TodayMenuItem({super.key, required this.node});

  final Node node;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final l10n = AppLocalizations.of(context);
    final container = ProviderScope.containerOf(context, listen: false);
    // Outlives the menu, for asking the estimate afterwards.
    final navigator = Navigator.of(context, rootNavigator: true);
    final on =
        ref
            .watch(todayProvider)
            .value
            ?.items
            .any((i) => i.node.id == node.id) ??
        false;
    return MenuItemButton(
      leadingIcon: Icon(on ? Icons.wb_sunny : Icons.wb_sunny_outlined),
      // The menu (and this item) is gone by the time this runs: use the
      // container, not this widget's ref.
      onPressed: () async {
        final repo = await container.read(nodeRepositoryProvider.future);
        if (on) {
          await repo.today.remove(node.id);
          return;
        }
        await repo.today.add(node.id);
        // Planned without an estimate: ask (§6.18).
        if (navigator.mounted) {
          await askEstimate(navigator.context, repo, node);
        }
      },
      child: Text(on ? l10n.todayRemoveItem : l10n.todayAddItem),
    );
  }
}
