import 'package:drift/drift.dart';

import '../data/database.dart';
import '../sync/change_writer.dart';
import 'ids.dart';
import 'inline_tags.dart';

/// A tag on a node, and whether it came from the node's text.
class NodeTagEntry {
  const NodeTagEntry(this.tag, this.origin, {this.passDown = false});
  final Tag tag;
  final LinkOrigin origin;

  /// Passed down to every item below (§6.14).
  final bool passDown;

  /// From `#name` in the title or text: removed by editing the text.
  bool get inline => origin == LinkOrigin.inline;
}

/// A tag an item has because an item above passes it down (§6.14).
class InheritedTag {
  const InheritedTag(this.tag, this.from);
  final Tag tag;

  /// The nearest item above that passes it down.
  final Node from;
}

/// A tag and how many items use it.
class TagUsage {
  const TagUsage(this.tag, this.count);
  final Tag tag;

  /// Items (not deleted, archived ones included) that have the tag.
  final int count;
}

/// Tags and the nodes they are on (DESIGN.md §6.14). In v1 every tag is
/// private, in your personal space.
class TagRepository {
  TagRepository(this._db, this._writer, {required this.spaceId});

  final AppDatabase _db;
  final ChangeWriter _writer;
  final String spaceId;

  /// Live tags, by name.
  Stream<List<Tag>> watchAll() =>
      (_db.select(_db.tags)
            ..where((t) => t.deleted.equals(false))
            ..orderBy([
              (t) => OrderingTerm(expression: t.name.collate(Collate.noCase)),
            ]))
          .watch();

  Future<List<Tag>> all() =>
      (_db.select(_db.tags)
            ..where((t) => t.deleted.equals(false))
            ..orderBy([
              (t) => OrderingTerm(expression: t.name.collate(Collate.noCase)),
            ]))
          .get();

  /// Live tags with how many items use each: favourites first, then by name.
  /// A passed-down tag counts on every item below too.
  Stream<List<TagUsage>> watchUsage() => _db
      .customSelect(
        'SELECT 1 AS tag_usage',
        readsFrom: {_db.tags, _db.nodeTags, _db.nodes, _db.placements},
      )
      .watch()
      .asyncMap((_) async {
        final counts = {
          for (final e in (await taggedItems()).entries) e.key: e.value.length,
        };
        final tags = await all();
        return [
          for (final t in tags.where((t) => t.favorite))
            TagUsage(t, counts[t.id] ?? 0),
          for (final t in tags.where((t) => !t.favorite))
            TagUsage(t, counts[t.id] ?? 0),
        ];
      });

  /// Creates a tag on the Tags page (kept even while unused). An existing
  /// name is kept instead. Returns its id.
  Future<String> create(String name) => _db.transaction(() async {
    final id = await ensure(_clean(name));
    await _writer.update(_db.tags, id, const TagsCompanion(kept: Value(true)));
    return id;
  });

  Future<void> setFavorite(String tagId, bool favorite) => _writer.update(
    _db.tags,
    tagId,
    TagsCompanion(favorite: Value(favorite), kept: const Value(true)),
  );

  Future<void> setColor(String tagId, int? color) => _writer.update(
    _db.tags,
    tagId,
    TagsCompanion(color: Value(color), kept: const Value(true)),
  );

  /// Renames [tagId], rewriting `#old` in every title and text that has it.
  /// If another tag already has the name, the two are merged into that one.
  /// Returns the id of the tag that remains.
  Future<String> rename(String tagId, String newName) => _db.transaction(
    () async {
      final name = _clean(newName);
      final tag = await _tag(tagId);
      if (tag == null) return tagId;
      final other = (await _named(name))
          .where((t) => !t.deleted && t.id != tagId)
          .firstOrNull;
      final inlineNodes = await _inlineNodes(tagId);

      if (other == null) {
        await _writer.update(
          _db.tags,
          tagId,
          TagsCompanion(name: Value(name), kept: const Value(true)),
        );
        await _rewrite(inlineNodes, tag.name, name);
        return tagId;
      }

      // Merge into [other]: move each use across, once per item.
      for (final r in await (_db.select(
        _db.nodeTags,
      )..where((r) => r.tagId.equals(tagId) & r.deleted.equals(false))).get()) {
        if ((await _rows(r.nodeId, other.id)).isNotEmpty) {
          await _tombstone(r.id);
        } else {
          await _writer.update(
            _db.nodeTags,
            r.id,
            NodeTagsCompanion(tagId: Value(other.id)),
          );
        }
      }
      await _writer.update(
        _db.tags,
        other.id,
        TagsCompanion(
          kept: const Value(true),
          favorite: Value(other.favorite || tag.favorite),
          color: Value(other.color ?? tag.color),
        ),
      );
      await _writer.update(
        _db.tags,
        tagId,
        const TagsCompanion(deleted: Value(true)),
      );
      await _rewrite(inlineNodes, tag.name, other.name);
      return other.id;
    },
  );

  /// Removes [tagId] from every item and deletes it. `#name` in titles and
  /// text becomes plain `name`, so it doesn't come back.
  Future<void> delete(String tagId) => _db.transaction(() async {
    final tag = await _tag(tagId);
    if (tag == null) return;
    final inlineNodes = await _inlineNodes(tagId);
    for (final r in await (_db.select(
      _db.nodeTags,
    )..where((r) => r.tagId.equals(tagId) & r.deleted.equals(false))).get()) {
      await _tombstone(r.id);
    }
    await _writer.update(
      _db.tags,
      tagId,
      const TagsCompanion(
        deleted: Value(true),
        favorite: Value(false),
        kept: Value(false),
      ),
    );
    await _rewrite(inlineNodes, tag.name, null);
  });

  Future<Tag?> _tag(String id) =>
      (_db.select(_db.tags)..where((t) => t.id.equals(id))).getSingleOrNull();

  /// A valid tag name, or [ArgumentError] (see [normalizeTagName]).
  static String _clean(String name) =>
      normalizeTagName(name) ??
      (throw ArgumentError.value(name, 'name', 'Not a valid tag name'));

  Future<List<String>> _inlineNodes(String tagId) async => [
    for (final r
        in await (_db.select(_db.nodeTags)..where(
              (r) =>
                  r.tagId.equals(tagId) &
                  r.deleted.equals(false) &
                  r.origin.equals(LinkOrigin.inline.name),
            ))
            .get())
      r.nodeId,
  ];

  /// Rewrites `#from` in each node's title and text, then re-reads its
  /// inline tags.
  Future<void> _rewrite(List<String> nodeIds, String from, String? to) async {
    for (final id in {...nodeIds}) {
      final node = await (_db.select(
        _db.nodes,
      )..where((n) => n.id.equals(id))).getSingleOrNull();
      if (node == null) continue;
      final title = replaceInlineTag(node.title, from, to);
      final body = replaceInlineTag(node.bodyMd, from, to);
      if (title != node.title || body != node.bodyMd) {
        await _writer.update(
          _db.nodes,
          id,
          NodesCompanion(
            title: title == node.title ? const Value.absent() : Value(title),
            bodyMd: body == node.bodyMd ? const Value.absent() : Value(body),
          ),
        );
      }
      await syncInline(id, title, body);
    }
  }

  /// Tag id → the items (not deleted) that have it, their own or passed
  /// down from above (§6.14).
  Future<Map<String, Set<String>>> taggedItems() async {
    final live = <String>{};
    final below = <String, List<String>>{};
    for (final r
        in await _db
            .customSelect(
              'SELECT id, parent_id FROM nodes WHERE deleted = 0',
              readsFrom: {_db.nodes},
            )
            .get()) {
      final id = r.read<String>('id');
      live.add(id);
      if (r.readNullable<String>('parent_id') case final p?) {
        (below[p] ??= []).add(id);
      }
    }
    for (final p in await (_db.select(
      _db.placements,
    )..where((p) => p.deleted.equals(false))).get()) {
      if (p.parentNodeId != null) (below[p.parentNodeId!] ??= []).add(p.nodeId);
    }
    final out = <String, Set<String>>{};
    for (final r in await (_db.select(
      _db.nodeTags,
    )..where((r) => r.deleted.equals(false))).get()) {
      if (!live.contains(r.nodeId)) continue;
      final items = out[r.tagId] ??= {};
      items.add(r.nodeId);
      if (!r.passDown) continue;
      final stack = [r.nodeId];
      final seen = <String>{r.nodeId};
      while (stack.isNotEmpty && seen.length < 100000) {
        for (final c in below[stack.removeLast()] ?? const <String>[]) {
          if (live.contains(c) && seen.add(c)) {
            items.add(c);
            stack.add(c);
          }
        }
      }
    }
    return out;
  }

  /// Passes [tagId] on [nodeId] down to every item below, or stops.
  Future<void> setPassDown(String nodeId, String tagId, bool passDown) =>
      _db.transaction(() async {
        for (final r in await _rows(nodeId, tagId)) {
          await _writer.update(
            _db.nodeTags,
            r.id,
            NodeTagsCompanion(passDown: Value(passDown)),
          );
        }
      });

  /// Tags [nodeId] gets from items above that pass them down, nearest item
  /// first; none it has itself. "Above" is the real parent and the parents
  /// of shortcuts to it, as for values (§5.2).
  Future<List<InheritedTag>> inheritedOf(String nodeId) async {
    final own = {for (final e in await of(nodeId)) e.tag.id};
    final out = <InheritedTag>[];
    final visited = <String>{nodeId};
    var frontier = [nodeId];
    for (var depth = 0; frontier.isNotEmpty && depth < 1000; depth++) {
      final next = <String>[];
      for (final id in frontier) {
        for (final parentId in await _parentsOf(id)) {
          if (!visited.add(parentId)) continue;
          final parent = await (_db.select(
            _db.nodes,
          )..where((n) => n.id.equals(parentId))).getSingleOrNull();
          if (parent == null || parent.deleted) continue;
          for (final e in await of(parentId)) {
            if (e.passDown && own.add(e.tag.id)) {
              out.add(InheritedTag(e.tag, parent));
            }
          }
          next.add(parentId);
        }
      }
      frontier = next;
    }
    return out;
  }

  /// Re-reads [inheritedOf] whenever items, tags or shortcuts change.
  Stream<List<InheritedTag>> watchInherited(String nodeId) => _db
      .customSelect(
        'SELECT 1 AS inherited_tags',
        readsFrom: {_db.nodes, _db.tags, _db.nodeTags, _db.placements},
      )
      .watch()
      .asyncMap((_) => inheritedOf(nodeId));

  Future<List<String>> _parentsOf(String id) async {
    final node = await (_db.select(
      _db.nodes,
    )..where((n) => n.id.equals(id))).getSingleOrNull();
    final placed = await (_db.select(
      _db.placements,
    )..where((p) => p.nodeId.equals(id) & p.deleted.equals(false))).get();
    return [
      if (node?.parentId != null) node!.parentId!,
      for (final p in placed)
        if (p.parentNodeId != null) p.parentNodeId!,
    ];
  }

  /// The live tag called [name] (any case), if there is one.
  Future<Tag?> byName(String name) async =>
      (await _named(name)).where((t) => !t.deleted).firstOrNull;

  Future<List<Tag>> _named(String name) =>
      (_db.select(_db.tags)
            ..where((t) => t.name.lower().equals(name.toLowerCase()))
            ..orderBy([(t) => OrderingTerm(expression: t.createdAt)]))
          .get();

  /// The tags on [nodeId], by name, each once.
  Future<List<NodeTagEntry>> of(String nodeId) => _ofQuery(nodeId).get();

  Stream<List<NodeTagEntry>> watchOf(String nodeId) => _ofQuery(nodeId).watch();

  Selectable<NodeTagEntry> _ofQuery(String nodeId) {
    final q =
        _db.select(_db.nodeTags).join([
            innerJoin(_db.tags, _db.tags.id.equalsExp(_db.nodeTags.tagId)),
          ])
          ..where(
            _db.nodeTags.nodeId.equals(nodeId) &
                _db.nodeTags.deleted.equals(false) &
                _db.tags.deleted.equals(false),
          )
          ..orderBy([
            OrderingTerm(expression: _db.tags.name.collate(Collate.noCase)),
          ]);
    return q.map(
      (r) => NodeTagEntry(
        r.readTable(_db.tags),
        r.readTable(_db.nodeTags).origin,
        passDown: r.readTable(_db.nodeTags).passDown,
      ),
    );
  }

  /// The id of the tag called [name], bringing back a removed one of that
  /// name or creating it.
  Future<String> ensure(String name) async {
    final rows = await _named(name);
    final live = rows.where((t) => !t.deleted).firstOrNull;
    if (live != null) return live.id;
    if (rows.isNotEmpty) {
      await _writer.update(
        _db.tags,
        rows.first.id,
        const TagsCompanion(deleted: Value(false)),
      );
      return rows.first.id;
    }
    final id = newId();
    await _writer.insert(
      _db.tags,
      TagsCompanion(
        id: Value(id),
        spaceId: Value(spaceId),
        name: Value(name),
        kind: const Value(TagKind.normal),
        deleted: const Value(false),
      ),
    );
    return id;
  }

  /// Tags [nodeId] with [name] from the picker. Already tagged: no change.
  Future<void> add(String nodeId, String name) async {
    final trimmed = normalizeTagName(name);
    if (trimmed == null) return;
    await _db.transaction(() async {
      final tagId = await ensure(trimmed);
      if ((await _rows(nodeId, tagId)).isNotEmpty) return;
      await _insert(nodeId, tagId, LinkOrigin.attached);
    });
  }

  /// Removes the picker tag [tagId] from [nodeId]. A tag from the node's
  /// text stays until the text changes.
  Future<void> remove(String nodeId, String tagId) => _db.transaction(() async {
    for (final r in await _rows(nodeId, tagId)) {
      if (r.origin == LinkOrigin.attached) await _tombstone(r.id);
    }
    await _dropIfUnused(tagId);
  });

  /// Keeps [nodeId]'s inline tags in step with its title and text.
  Future<void> syncInline(String nodeId, String title, String bodyMd) =>
      _db.transaction(() async {
        final names = inlineTagNames('$title\n$bodyMd');
        final wanted = {for (final n in names) n.toLowerCase(): n};
        final current =
            await (_db.select(_db.nodeTags).join([
                  innerJoin(
                    _db.tags,
                    _db.tags.id.equalsExp(_db.nodeTags.tagId),
                  ),
                ])..where(
                  _db.nodeTags.nodeId.equals(nodeId) &
                      _db.nodeTags.deleted.equals(false),
                ))
                .get();
        final have = <String>{};
        for (final r in current) {
          final row = r.readTable(_db.nodeTags);
          final tag = r.readTable(_db.tags);
          final key = tag.name.toLowerCase();
          if (!tag.deleted) have.add(key);
          if (row.origin == LinkOrigin.inline && !wanted.containsKey(key)) {
            await _tombstone(row.id);
            await _dropIfUnused(tag.id);
          }
        }
        for (final MapEntry(:key, :value) in wanted.entries) {
          if (have.contains(key)) continue;
          await _insert(nodeId, await ensure(value), LinkOrigin.inline);
        }
      });

  Future<List<NodeTag>> _rows(String nodeId, String tagId) =>
      (_db.select(_db.nodeTags)..where(
            (r) =>
                r.nodeId.equals(nodeId) &
                r.tagId.equals(tagId) &
                r.deleted.equals(false),
          ))
          .get();

  Future<void> _insert(String nodeId, String tagId, LinkOrigin origin) =>
      _writer.upsert(
        _db.nodeTags,
        NodeTagsCompanion(
          id: Value(pairId('node_tags', [nodeId, tagId])),
          spaceId: Value(spaceId),
          nodeId: Value(nodeId),
          tagId: Value(tagId),
          origin: Value(origin),
          passDown: const Value(false),
          deleted: const Value(false),
        ),
      );

  Future<void> _tombstone(String nodeTagId) => _writer.update(
    _db.nodeTags,
    nodeTagId,
    const NodeTagsCompanion(deleted: Value(true)),
  );

  /// A tag lasts while something uses it, unless it is kept or a favourite.
  Future<void> _dropIfUnused(String tagId) async {
    final tag = await _tag(tagId);
    if (tag == null || tag.kept || tag.favorite) return;
    final used =
        await (_db.select(_db.nodeTags)
              ..where((r) => r.tagId.equals(tagId) & r.deleted.equals(false))
              ..limit(1))
            .getSingleOrNull();
    if (used == null) {
      await _writer.update(
        _db.tags,
        tagId,
        const TagsCompanion(deleted: Value(true)),
      );
    }
  }
}
