import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../data/database.dart';
import '../domain/markdown_format.dart';
import '../domain/search.dart';
import '../l10n/app_localizations.dart';
import '../providers.dart';
import 'node_link_picker.dart';
import 'peek.dart';
import 'labels.dart';
import 'tags.dart';
import 'tree_pane.dart';
import 'tree_providers.dart';

/// The Notes page (§6.3.1): every note, most recent first, searchable and
/// filterable by tag (the note's own, its task's, or above), by task (all
/// notes under it), or loose notes only; "New note" makes a loose note
/// that belongs to no task.

/// What is typed in the Notes page's search box.
final notesTextProvider = NotifierProvider<NotesText, String>(NotesText.new);

class NotesText extends Notifier<String> {
  @override
  String build() => '';

  void set(String text) => state = text;
}

/// The Notes page's filters.
final notesFiltersProvider = NotifierProvider<NotesFilters, SearchFilters>(
  NotesFilters.new,
);

class NotesFilters extends Notifier<SearchFilters> {
  @override
  SearchFilters build() => const SearchFilters();

  void set(SearchFilters filters) => state = filters;
}

/// The notes listed, re-run when the query, filters or data change.
final notesResultsProvider = StreamProvider<List<SearchResult>>((ref) async* {
  final text = ref.watch(notesTextProvider);
  final filters = ref.watch(notesFiltersProvider);
  final repo = await ref.watch(nodeRepositoryProvider.future);
  final db = ref.watch(databaseProvider);
  final query = SearchQuery.parse(text);
  yield* db
      .customSelect(
        'SELECT 1 AS notes_results',
        readsFrom: {db.nodes, db.tags, db.nodeTags, db.links, db.placements},
      )
      .watch()
      .asyncMap((_) => repo.search.notes(query, filters: filters));
});

class NotesPage extends ConsumerStatefulWidget {
  const NotesPage({super.key, required this.onOpen});

  final OpenNode onOpen;

  @override
  ConsumerState<NotesPage> createState() => _NotesPageState();
}

class _NotesPageState extends ConsumerState<NotesPage> {
  late final _controller = TextEditingController(
    text: ref.read(notesTextProvider),
  );

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  void _clear() {
    _controller.clear();
    ref.read(notesTextProvider.notifier).set('');
  }

  Future<void> _newNote() async {
    final repo = await ref.read(nodeRepositoryProvider.future);
    widget.onOpen(await repo.create(title: '', type: NodeType.note));
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    final theme = Theme.of(context);
    final text = ref.watch(notesTextProvider);
    final filters = ref.watch(notesFiltersProvider);
    final browsing = text.trim().isEmpty && filters.isEmpty;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 12, 16, 0),
          child: Row(
            children: [
              Expanded(
                child: Text(l10n.notesView, style: theme.textTheme.titleLarge),
              ),
              FilledButton.icon(
                icon: const Icon(Icons.add),
                label: Text(l10n.newNote),
                onPressed: _newNote,
              ),
            ],
          ),
        ),
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 12, 16, 0),
          child: CallbackShortcuts(
            bindings: {
              const SingleActivator(LogicalKeyboardKey.escape): _clear,
            },
            child: TextField(
              controller: _controller,
              textInputAction: TextInputAction.search,
              decoration: InputDecoration(
                isDense: true,
                hintText: l10n.notesSearchHint,
                prefixIcon: const Icon(Icons.search),
                border: const OutlineInputBorder(),
                suffixIcon: text.isEmpty
                    ? null
                    : IconButton(
                        tooltip: l10n.searchClear,
                        icon: const Icon(Icons.close),
                        onPressed: _clear,
                      ),
              ),
              onChanged: (t) => ref.read(notesTextProvider.notifier).set(t),
            ),
          ),
        ),
        const Padding(
          padding: EdgeInsets.fromLTRB(16, 8, 16, 0),
          child: _NotesFilterChips(),
        ),
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 8, 16, 0),
          child: Text(switch (ref.watch(notesResultsProvider)) {
            AsyncData(:final value) when browsing => l10n.notesRecent(
              value.length,
            ),
            AsyncData(:final value) => l10n.searchCount(value.length),
            _ => '',
          }, style: theme.textTheme.labelMedium),
        ),
        Expanded(
          child: _NotesList(onOpen: widget.onOpen, browsing: browsing),
        ),
      ],
    );
  }
}

class _NotesFilterChips extends ConsumerWidget {
  const _NotesFilterChips();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final l10n = AppLocalizations.of(context);
    final f = ref.watch(notesFiltersProvider);
    void set(SearchFilters next) =>
        ref.read(notesFiltersProvider.notifier).set(next);
    final allTags = ref.watch(allTagsProvider).value ?? const [];
    final tags = [
      ...allTags.where((t) => t.favorite),
      ...allTags.where((t) => !t.favorite),
    ];
    final under = f.underId == null
        ? null
        : ref.watch(nodeProvider(f.underId!)).value;
    final picked = [
      for (final t in tags)
        if (f.tagIds.contains(t.id)) '#${t.name}',
    ];

    return Wrap(
      spacing: 6,
      runSpacing: 6,
      children: [
        MenuAnchor(
          menuChildren: [
            if (tags.isEmpty)
              MenuItemButton(onPressed: null, child: Text(l10n.tagsEmpty)),
            for (final t in tags)
              CheckboxMenuButton(
                value: f.tagIds.contains(t.id),
                closeOnActivate: false,
                onChanged: (on) => set(
                  f.copyWith(
                    tagIds: on == true
                        ? {...f.tagIds, t.id}
                        : ({...f.tagIds}..remove(t.id)),
                  ),
                ),
                child: Text('#${t.name}'),
              ),
            if (tags.isNotEmpty) ...[
              const Divider(height: 1),
              CheckboxMenuButton(
                value: f.tagChildren,
                closeOnActivate: false,
                onChanged: (on) => set(f.copyWith(tagChildren: on ?? false)),
                child: Text(l10n.notesTagAbove),
              ),
            ],
          ],
          builder: (context, controller, _) => FilterChip(
            visualDensity: VisualDensity.compact,
            label: Text(
              picked.isEmpty
                  ? l10n.filterTag
                  : picked.length == 1
                  ? picked.first
                  : '${l10n.filterTag} (${picked.length})',
            ),
            selected: picked.isNotEmpty,
            showCheckmark: false,
            avatar: const Icon(Icons.arrow_drop_down, size: 18),
            onSelected: (_) =>
                controller.isOpen ? controller.close() : controller.open(),
          ),
        ),
        // Under a task: its notes and those of everything under it.
        InputChip(
          visualDensity: VisualDensity.compact,
          avatar: const Icon(Icons.account_tree_outlined, size: 18),
          label: Text(
            f.underId == null
                ? l10n.notesFilterTask
                : l10n.notesUnder(l10n.titleOrUntitled(under?.title ?? '')),
          ),
          selected: f.underId != null,
          showCheckmark: false,
          onDeleted: f.underId == null
              ? null
              : () => set(f.copyWith(underId: () => null)),
          onPressed: () async {
            final p = await pickNodeLink(
              context,
              title: l10n.notesPickTask,
              itemsOnly: true,
            );
            if (p != null) {
              set(f.copyWith(underId: () => p.id, looseOnly: false));
            }
          },
        ),
        FilterChip(
          visualDensity: VisualDensity.compact,
          label: Text(l10n.notesFilterLoose),
          selected: f.looseOnly,
          onSelected: (on) =>
              set(f.copyWith(looseOnly: on, underId: on ? () => null : null)),
        ),
      ],
    );
  }
}

class _NotesList extends ConsumerWidget {
  const _NotesList({required this.onOpen, required this.browsing});

  final OpenNode onOpen;
  final bool browsing;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final l10n = AppLocalizations.of(context);
    final theme = Theme.of(context);
    return switch (ref.watch(notesResultsProvider)) {
      AsyncData(value: final results) when results.isEmpty => Center(
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Text(
            browsing ? l10n.notesNone : l10n.searchNoResults,
            textAlign: TextAlign.center,
          ),
        ),
      ),
      AsyncData(value: final results) => ListView(
        padding: const EdgeInsets.fromLTRB(0, 4, 0, 24),
        children: [
          for (final r in results)
            PeekTarget(
              nodeId: r.node.id,
              onOpen: onOpen,
              child: ListTile(
                leading: const Icon(Icons.sticky_note_2_outlined),
                title: Text(
                  l10n.titleOrUntitled(r.node.title),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
                subtitle: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      [
                        r.path.isEmpty
                            ? l10n.notesLoose
                            : r.path
                                  .map((p) => l10n.titleOrUntitled(p.title))
                                  .join(' › '),
                        if (r.linkedCount > 0)
                          l10n.searchLinkedIn(r.linkedCount),
                      ].join(' · '),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: theme.textTheme.bodySmall?.copyWith(
                        color: theme.colorScheme.primary,
                      ),
                    ),
                    if (markdownPlainText(r.node.bodyMd).trim() case final text
                        when text.isNotEmpty)
                      Text(
                        text.replaceAll(RegExp(r'\s+'), ' '),
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                      ),
                  ],
                ),
                onTap: () => onOpen(r.node.id),
              ),
            ),
        ],
      ),
      AsyncError(:final error) => Center(child: Text('$error')),
      _ => const Center(child: CircularProgressIndicator()),
    };
  }
}
