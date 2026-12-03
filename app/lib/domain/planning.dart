import '../data/database.dart';

/// Priority (v0.27, §6.18): three levels, stored in `nodes.priority` as
/// 1 = High, null = Normal, 3 = Low. Older 2 reads as Normal, 4 as Low.
enum TaskPriority { high, normal, low }

TaskPriority priorityOf(Node n) => switch (n.priority) {
  1 => TaskPriority.high,
  final p? when p >= 3 => TaskPriority.low,
  _ => TaskPriority.normal,
};

int? priorityValue(TaskPriority p) => switch (p) {
  TaskPriority.high => 1,
  TaskPriority.normal => null,
  TaskPriority.low => 3,
};

/// What planning knows about a task, for [rankForPlanning].
class PlanFacts {
  const PlanFacts(this.node, {this.waiting = false, this.deadline});
  final Node node;

  /// Needs something done first (§6.18).
  final bool waiting;

  /// Its deadline as a day (see `DependencyService.deadlineOf`).
  final DateTime? deadline;
}

/// The order tasks are suggested in (§6.18): ready before waiting, then
/// active, then by deadline (earliest, so overdue, first; none last), then
/// priority, then shortest estimate (none last). Ties keep the order given
/// (tree order).
List<PlanFacts> rankForPlanning(List<PlanFacts> tasks) {
  int rank(PlanFacts a, PlanFacts b) {
    if (a.waiting != b.waiting) return a.waiting ? 1 : -1;
    final aActive = a.node.status == NodeStatus.active;
    final bActive = b.node.status == NodeStatus.active;
    if (aActive != bActive) return aActive ? -1 : 1;
    final ad = a.deadline, bd = b.deadline;
    if (ad != bd) {
      if (ad == null) return 1;
      if (bd == null) return -1;
      final c = ad.compareTo(bd);
      if (c != 0) return c;
    }
    final p = priorityOf(a.node).index - priorityOf(b.node).index;
    if (p != 0) return p;
    final ae = a.node.estimateMinutes, be = b.node.estimateMinutes;
    if (ae != be) {
      if (ae == null) return 1;
      if (be == null) return -1;
      return ae - be;
    }
    return 0;
  }

  final indexed = tasks.indexed.toList()
    ..sort((x, y) {
      final c = rank(x.$2, y.$2);
      return c != 0 ? c : x.$1 - y.$1;
    });
  return [for (final (_, t) in indexed) t];
}
