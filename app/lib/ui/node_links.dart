import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../data/database.dart';
import '../l10n/app_localizations.dart';
import '../providers.dart';
import 'labels.dart';
import 'peek.dart';
import 'tree_pane.dart';

/// Links written in text to other items and notes (§6.3).

final linkedFromProvider = StreamProvider.family<List<Node>, String>((
  ref,
  id,
) async* {
  final repo = await ref.watch(nodeRepositoryProvider.future);
  yield* repo.watchLinkedFrom(id);
});

/// "Linked from: Trip · Packing ideas": the items and notes whose text
/// links here (backlinks).
class LinkedFromRow extends ConsumerWidget {
  const LinkedFromRow({super.key, required this.nodeId, required this.onOpen});

  final String nodeId;
  final OpenNode onOpen;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final l10n = AppLocalizations.of(context);
    final from = ref.watch(linkedFromProvider(nodeId)).value ?? const [];
    if (from.isEmpty) return const SizedBox.shrink();
    return Padding(
      padding: const EdgeInsets.only(top: 12),
      child: Wrap(
        spacing: 8,
        runSpacing: 4,
        crossAxisAlignment: WrapCrossAlignment.center,
        children: [
          Text(l10n.linkedFrom2(from.length)),
          for (final n in from)
            PeekTarget(
              nodeId: n.id,
              onOpen: onOpen,
              child: ActionChip(
                visualDensity: VisualDensity.compact,
                avatar: Icon(
                  n.type == NodeType.note
                      ? Icons.sticky_note_2_outlined
                      : nodeTypeIcon(n.type),
                  size: 16,
                ),
                label: Text(l10n.titleOrUntitled(n.title)),
                onPressed: () => onOpen(n.id),
              ),
            ),
        ],
      ),
    );
  }
}

/// The items and notes a node's text links to.
final linksFromProvider = StreamProvider.family<List<Node>, String>((
  ref,
  id,
) async* {
  final repo = await ref.watch(nodeRepositoryProvider.future);
  yield* repo.watchLinksFrom(id);
});

/// Whether the Links panel beside a wide note page is open.
final noteLinksOpenProvider = NotifierProvider<NoteLinksOpen, bool>(
  NoteLinksOpen.new,
);

class NoteLinksOpen extends Notifier<bool> {
  @override
  bool build() => true;

  void toggle() => state = !state;
}

/// The links of a note page (§6.3.1): the notes it links to, then the
/// items. Beside the note on wide screens ([NoteLinksPanel]), a collapsed
/// section under it on narrow ones ([NoteLinksSection]).
List<Widget> _linkGroups(
  BuildContext context,
  List<Node> links,
  OpenNode onOpen,
) {
  final l10n = AppLocalizations.of(context);
  final theme = Theme.of(context);
  final notes = [
    for (final n in links)
      if (n.type == NodeType.note) n,
  ];
  final items = [
    for (final n in links)
      if (n.type != NodeType.note) n,
  ];
  Widget heading(String text) => Padding(
    padding: const EdgeInsets.fromLTRB(16, 12, 16, 4),
    child: Text(text, style: theme.textTheme.labelMedium),
  );
  Widget row(Node n) => PeekTarget(
    nodeId: n.id,
    onOpen: onOpen,
    child: ListTile(
      dense: true,
      leading: Icon(
        n.type == NodeType.note
            ? Icons.sticky_note_2_outlined
            : nodeTypeIcon(n.type),
        size: 20,
      ),
      title: Text(
        l10n.titleOrUntitled(n.title),
        maxLines: 2,
        overflow: TextOverflow.ellipsis,
        style: n.type != NodeType.note && isFinished(n.status)
            ? const TextStyle(decoration: TextDecoration.lineThrough)
            : null,
      ),
      onTap: () => onOpen(n.id),
    ),
  );
  return [
    if (links.isEmpty)
      Padding(
        padding: const EdgeInsets.fromLTRB(16, 12, 16, 12),
        child: Text(
          l10n.noteLinksEmpty,
          style: theme.textTheme.bodyMedium?.copyWith(
            color: theme.colorScheme.onSurfaceVariant,
          ),
        ),
      ),
    if (notes.isNotEmpty) ...[
      heading(l10n.noteLinksNotes),
      for (final n in notes) row(n),
    ],
    if (items.isNotEmpty) ...[
      heading(l10n.noteLinksItems),
      for (final n in items) row(n),
    ],
  ];
}

/// Beside a wide note page; collapses to a thin strip with the count.
class NoteLinksPanel extends ConsumerWidget {
  const NoteLinksPanel({super.key, required this.nodeId, required this.onOpen});

  final String nodeId;
  final OpenNode onOpen;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final l10n = AppLocalizations.of(context);
    final open = ref.watch(noteLinksOpenProvider);
    final links = ref.watch(linksFromProvider(nodeId)).value ?? const [];
    void toggle() => ref.read(noteLinksOpenProvider.notifier).toggle();
    return AnimatedSize(
      duration: const Duration(milliseconds: 180),
      alignment: AlignmentDirectional.centerEnd,
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          const VerticalDivider(width: 1),
          if (open)
            SizedBox(
              width: 280,
              child: ListView(
                padding: const EdgeInsets.only(bottom: 24),
                children: [
                  Padding(
                    padding: const EdgeInsets.fromLTRB(16, 4, 4, 0),
                    child: Row(
                      children: [
                        const Icon(Icons.link, size: 20),
                        const SizedBox(width: 8),
                        Expanded(
                          child: Text(
                            l10n.noteLinksTitle(links.length),
                            style: Theme.of(context).textTheme.titleSmall,
                          ),
                        ),
                        IconButton(
                          tooltip: l10n.noteLinksHide,
                          icon: const Icon(Icons.chevron_right),
                          onPressed: toggle,
                        ),
                      ],
                    ),
                  ),
                  ..._linkGroups(context, links, onOpen),
                ],
              ),
            )
          else
            InkWell(
              onTap: toggle,
              child: Tooltip(
                message: l10n.noteLinksShow,
                child: SizedBox(
                  width: 44,
                  child: Column(
                    children: [
                      const SizedBox(height: 12),
                      Badge(
                        isLabelVisible: links.isNotEmpty,
                        label: Text('${links.length}'),
                        child: const Icon(Icons.link),
                      ),
                    ],
                  ),
                ),
              ),
            ),
        ],
      ),
    );
  }
}

/// Under a narrow note page: "Links (n)", collapsed; hidden with none.
class NoteLinksSection extends ConsumerWidget {
  const NoteLinksSection({
    super.key,
    required this.nodeId,
    required this.onOpen,
  });

  final String nodeId;
  final OpenNode onOpen;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final l10n = AppLocalizations.of(context);
    final links = ref.watch(linksFromProvider(nodeId)).value ?? const [];
    if (links.isEmpty) return const SizedBox.shrink();
    return Padding(
      padding: const EdgeInsets.only(top: 12),
      child: ExpansionTile(
        tilePadding: EdgeInsets.zero,
        leading: const Icon(Icons.link),
        title: Text(l10n.noteLinksTitle(links.length)),
        children: _linkGroups(context, links, onOpen),
      ),
    );
  }
}
