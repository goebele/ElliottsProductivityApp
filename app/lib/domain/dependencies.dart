import 'package:drift/drift.dart';

import '../data/database.dart';
import '../sync/change_writer.dart';
import 'ids.dart';
import 'node_repository.dart';

/// A task that needs another done first, and that one's deadline is later
/// than it should be (the day before the task that needs it).
class DeadlineConflict {
  const DeadlineConflict(this.prerequisite, this.due, this.wanted);
  final Node prerequisite;
  final DateTime due;
  final DateTime wanted;
}

/// "Needs first" (v0.27, §6.18): a task can need other tasks done first.
/// Until they are, it is **Waiting**: derived from these rows, never set
/// by hand. A prerequisite with no deadline of its own gets one, the day
/// before the earliest deadline of the tasks that need it
/// (`nodes.deadline_auto`), and keeps following it until you set one.
class DependencyService {
  DependencyService(this._db, this._writer, this._nodes);

  final AppDatabase _db;
  final ChangeWriter _writer;
  final NodeRepository _nodes;

  static const _maxDepth = 1000;

  /// Makes [nodeId] need [needsId] first. Refused (false) for itself, a
  /// note, or a loop (it already needs [nodeId], however indirectly).
  Future<bool> add(String nodeId, String needsId) async {
    if (nodeId == needsId) return false;
    final node = await _nodes.get(nodeId);
    final needs = await _nodes.get(needsId);
    if (node == null || needs == null) return false;
    if (!node.type.isItem || !needs.type.isItem) return false;
    if (await _needs(needsId, nodeId)) return false;
    await _writer.upsert(
      _db.nodeDependencies,
      NodeDependenciesCompanion(
        id: Value(pairId('node_dependencies', [nodeId, needsId])),
        spaceId: Value(node.spaceId),
        nodeId: Value(nodeId),
        needsId: Value(needsId),
        deleted: const Value(false),
      ),
    );
    await syncDeadline(needsId);
    return true;
  }

  Future<void> remove(String nodeId, String needsId) async {
    final row =
        await (_db.select(_db.nodeDependencies)..where(
              (d) =>
                  d.nodeId.equals(nodeId) &
                  d.needsId.equals(needsId) &
                  d.deleted.equals(false),
            ))
            .getSingleOrNull();
    if (row == null) return;
    await _writer.update(
      _db.nodeDependencies,
      row.id,
      const NodeDependenciesCompanion(deleted: Value(true)),
    );
    await syncDeadline(needsId);
  }

  /// Whether [from] needs [target], directly or through others.
  Future<bool> _needs(String from, String target) async {
    final seen = <String>{from};
    final stack = [from];
    while (stack.isNotEmpty && seen.length < _maxDepth) {
      final n = stack.removeLast();
      for (final p in await _prerequisiteIds(n)) {
        if (p == target) return true;
        if (seen.add(p)) stack.add(p);
      }
    }
    return false;
  }

  Future<List<String>> _prerequisiteIds(String nodeId) async => [
    for (final d in await (_db.select(
      _db.nodeDependencies,
    )..where((d) => d.nodeId.equals(nodeId) & d.deleted.equals(false))).get())
      d.needsId,
  ];

  Future<List<String>> _dependentIds(String needsId) async => [
    for (final d in await (_db.select(
      _db.nodeDependencies,
    )..where((d) => d.needsId.equals(needsId) & d.deleted.equals(false))).get())
      d.nodeId,
  ];

  /// Live items [nodeId] needs first, by title.
  Future<List<Node>> prerequisites(String nodeId) =>
      _live(_prerequisiteIds(nodeId));

  /// Live items that need [needsId] first, by title.
  Future<List<Node>> dependents(String needsId) =>
      _live(_dependentIds(needsId));

  Future<List<Node>> _live(Future<List<String>> ids) async {
    final out = <Node>[
      for (final id in await ids)
        if (await _nodes.get(id) case final n?
            when !n.deleted && n.lifecycle == Lifecycle.live)
          n,
    ]..sort((a, b) => a.title.toLowerCase().compareTo(b.title.toLowerCase()));
    return out;
  }

  /// Whether [node] is finished: done or dropped, or for a repeating item
  /// its current occurrence done.
  Future<bool> finished(Node node, {DateTime? today}) async {
    if (isFinished(node.status)) return true;
    final occ = await _nodes.occurrenceStatus(
      node.id,
      today: today ?? DateTime.now(),
    );
    return occ?.done ?? false;
  }

  /// What [nodeId] is waiting on: the prerequisites not finished yet. Empty
  /// means it's ready.
  Future<List<Node>> waitingOn(String nodeId, {DateTime? today}) async => [
    for (final p in await prerequisites(nodeId))
      if (!await finished(p, today: today)) p,
  ];

  Stream<T> _watch<T>(Future<T> Function() read) => _db
      .customSelect(
        'SELECT 1 AS dependencies',
        readsFrom: {_db.nodes, _db.nodeDependencies, _db.occurrenceCompletions},
      )
      .watch()
      .asyncMap((_) => read());

  Stream<List<Node>> watchPrerequisites(String nodeId) =>
      _watch(() => prerequisites(nodeId));
  Stream<List<Node>> watchDependents(String nodeId) =>
      _watch(() => dependents(nodeId));
  Stream<List<Node>> watchWaitingOn(String nodeId) =>
      _watch(() => waitingOn(nodeId));
  Stream<List<DeadlineConflict>> watchConflicts(String nodeId) =>
      _watch(() => conflicts(nodeId));

  /// Every item that is waiting on something, for lists that show many
  /// (search, Today).
  Future<Set<String>> waitingIds({DateTime? today}) async {
    final rows = await (_db.select(
      _db.nodeDependencies,
    )..where((d) => d.deleted.equals(false))).get();
    final settled = <String, bool>{};
    final out = <String>{};
    for (final d in rows) {
      if (out.contains(d.nodeId)) continue;
      final done = settled[d.needsId] ??= await () async {
        final p = await _nodes.get(d.needsId);
        return p == null ||
            p.deleted ||
            p.lifecycle != Lifecycle.live ||
            await finished(p, today: today);
      }();
      if (!done) out.add(d.nodeId);
    }
    return out;
  }

  /// An item's deadline as a day: its all-day deadline, or the day of its
  /// timed one.
  static DateTime? deadlineOf(Node n) {
    if (n.dueDate != null) return parseDateKey(n.dueDate!);
    if (n.dueAt != null) {
      final l = n.dueAt!.toLocal();
      return DateTime(l.year, l.month, l.day);
    }
    return null;
  }

  /// The deadline [needsId] should have: the day before the earliest
  /// deadline among the unfinished tasks that need it (null if none have
  /// one). Their own deadlines may be automatic too.
  Future<DateTime?> wantedDeadline(String needsId) async {
    DateTime? earliest;
    for (final d in await dependents(needsId)) {
      if (await finished(d)) continue;
      final due = deadlineOf(d);
      if (due != null && (earliest == null || due.isBefore(earliest))) {
        earliest = due;
      }
    }
    return earliest?.subtract(const Duration(days: 1));
  }

  /// Brings [needsId]'s automatic deadline in line with the tasks that
  /// need it, then those it needs in turn. A deadline you set yourself is
  /// never changed (see [conflicts]).
  Future<void> syncDeadline(String needsId, {Set<String>? seen}) async {
    final visited = seen ?? <String>{};
    if (!visited.add(needsId) || visited.length > _maxDepth) return;
    final p = await _nodes.get(needsId);
    if (p == null) return;
    final own = deadlineOf(p);
    if (own == null || p.deadlineAuto) {
      final wanted = await wantedDeadline(needsId);
      if (wanted == null) {
        if (p.deadlineAuto) {
          await _nodes.update(
            needsId,
            const NodesCompanion(
              dueDate: Value(null),
              deadlineAuto: Value(false),
            ),
          );
        }
      } else if (own == null || !_sameDay(own, wanted)) {
        await _nodes.update(
          needsId,
          NodesCompanion(
            dueDate: Value(dateKey(wanted)),
            dueAt: const Value(null),
            deadlineAuto: const Value(true),
          ),
        );
      }
    }
    for (final q in await _prerequisiteIds(needsId)) {
      await syncDeadline(q, seen: visited);
    }
  }

  /// After [nodeId]'s deadline changes: its prerequisites follow.
  Future<void> deadlineChanged(String nodeId) async {
    final seen = <String>{nodeId};
    for (final q in await _prerequisiteIds(nodeId)) {
      await syncDeadline(q, seen: seen);
    }
  }

  /// Prerequisites of [nodeId] whose own (hand-set) deadline is later than
  /// the day before [nodeId]'s, unfinished ones only.
  Future<List<DeadlineConflict>> conflicts(String nodeId) async {
    final out = <DeadlineConflict>[];
    for (final p in await prerequisites(nodeId)) {
      final due = deadlineOf(p);
      if (p.deadlineAuto || due == null || await finished(p)) continue;
      final wanted = await wantedDeadline(p.id);
      if (wanted != null && due.isAfter(wanted)) {
        out.add(DeadlineConflict(p, due, wanted));
      }
    }
    return out;
  }

  /// Accepts the suggestion: [needsId]'s deadline becomes the wanted one,
  /// and follows from now on.
  Future<void> moveEarlier(String needsId) async {
    final wanted = await wantedDeadline(needsId);
    if (wanted == null) return;
    await _nodes.update(
      needsId,
      NodesCompanion(
        dueDate: Value(dateKey(wanted)),
        dueAt: const Value(null),
        deadlineAuto: const Value(true),
      ),
    );
    await syncDeadline(needsId);
  }

  static bool _sameDay(DateTime a, DateTime b) =>
      a.year == b.year && a.month == b.month && a.day == b.day;
}
