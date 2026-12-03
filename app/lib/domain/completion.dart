import 'package:drift/drift.dart';

import '../data/database.dart';
import '../sync/change_writer.dart';
import 'ids.dart';
import 'logs.dart';
import 'node_repository.dart';

/// A count against a target: ticked boxes, a counter, or minutes tracked.
typedef Tally = ({int value, int target});

/// The log id a timer's completions are recorded under (§6.7.1, v0.24):
/// one entry, per occurrence, when a run reaches the target.
const timerLogId = '_timer';

/// Where a task stands against its requirements (§6.7.1): its checkboxes,
/// its counter and its timer, each only if it has one.
class RequirementsState {
  const RequirementsState({
    this.boxes,
    this.counter,
    this.timer,
    this.logs,
    required this.done,
    this.occurrence,
  });

  /// Ticked checkboxes of all of them; null if it has none.
  final Tally? boxes;

  /// The counter, if it has one.
  final Tally? counter;

  /// The current run's minutes against the timer's minutes, if it has one
  /// (the target, once a run has reached it this occurrence).
  final Tally? timer;

  /// Its logs, if it has any.
  final List<LogStatus>? logs;

  final bool done;

  /// For a repeating task: the occurrence (`YYYY-MM-DD`) this is for.
  final String? occurrence;

  /// No requirements yet: the task is to define it.
  bool get undefined =>
      boxes == null && counter == null && timer == null && logs == null;

  /// Every requirement it has is met (and it has at least one).
  bool get met =>
      !undefined &&
      (boxes == null || (boxes!.target > 0 && boxes!.value >= boxes!.target)) &&
      (counter == null || counter!.value >= counter!.target) &&
      (timer == null || timer!.value >= timer!.target) &&
      (logs == null || logs!.every((l) => l.met));
}

/// Requirements (§6.7.1): what has to happen for a task to be done —
/// checkboxes (its items), a counter, a timer — and finishing it when they
/// are all met.
///
/// A **concrete** task is one Today can show: an item with no items under
/// it, or one whose items are its checkboxes (it has requirements). Items
/// of such a task are checkboxes, not tasks of their own.
class CompletionService {
  CompletionService(this._db, this._writer, this._nodes);

  final AppDatabase _db;
  final ChangeWriter _writer;
  final NodeRepository _nodes;

  /// Whether [node]'s items are its checkboxes: it has requirements.
  static bool hasRequirements(Node node) =>
      node.completion == CompletionKind.checklist ||
      node.counterTarget != null ||
      node.timerMinutes != null ||
      node.logDefs != null;

  /// Has a counter, timer or log (anything but checkboxes).
  static bool _hasOthers(Node node) =>
      node.counterTarget != null ||
      node.timerMinutes != null ||
      logDefsOf(node).isNotEmpty;

  /// Adds a checkbox to [nodeId] (a child item) and makes its items count
  /// as checkboxes. Returns the new item's id.
  Future<String> addCheckbox(String nodeId, String title) async {
    await _checkNoTasks(nodeId);
    final id = await _nodes.create(title: title, parentId: nodeId);
    final node = await _nodes.get(nodeId);
    if (node != null && node.completion != CompletionKind.checklist) {
      await _nodes.update(
        nodeId,
        const NodesCompanion(completion: Value(CompletionKind.checklist)),
      );
      await _nodes.setChildView(nodeId, ChildView.checklist);
    }
    await evaluate(nodeId);
    return id;
  }

  /// Gives [nodeId] a counter to [target], or removes it (null).
  Future<void> setCounter(String nodeId, int? target) async {
    if (target != null) await _checkNoTasks(nodeId);
    await _nodes.update(nodeId, NodesCompanion(counterTarget: Value(target)));
    await _markBoxes(nodeId);
    await evaluate(nodeId);
  }

  /// Gives [nodeId] a timer of [minutes], or removes it (null).
  Future<void> setTimer(String nodeId, int? minutes) async {
    if (minutes != null) await _checkNoTasks(nodeId);
    await _nodes.update(nodeId, NodesCompanion(timerMinutes: Value(minutes)));
    await _markBoxes(nodeId);
    await evaluate(nodeId);
  }

  /// The timer's or counter's label (Markdown); empty for the default.
  Future<void> setTimerLabel(String nodeId, String label) =>
      _nodes.update(nodeId, NodesCompanion(timerLabel: Value(_orNull(label))));

  Future<void> setCounterLabel(String nodeId, String label) => _nodes.update(
    nodeId,
    NodesCompanion(counterLabel: Value(_orNull(label))),
  );

  static String? _orNull(String s) => s.trim().isEmpty ? null : s.trim();

  // ------------------------------------------------------------------ logs

  /// Adds a log of [kind] to [nodeId]. Returns its id.
  Future<String> addLog(String nodeId, LogKind kind, String label) async {
    await _checkNoTasks(nodeId);
    final node = await _nodes.get(nodeId);
    if (node == null) throw StateError('No item $nodeId');
    final def = LogDef(id: newId(), kind: kind, label: label.trim());
    await _setLogs(nodeId, [...logDefsOf(node), def]);
    await _markBoxes(nodeId);
    await evaluate(nodeId);
    return def.id;
  }

  Future<void> setLogLabel(String nodeId, String logId, String label) async {
    final node = await _nodes.get(nodeId);
    if (node == null) return;
    await _setLogs(nodeId, [
      for (final d in logDefsOf(node))
        d.id == logId ? d.copyWith(label: label.trim()) : d,
    ]);
  }

  /// Removes a log (its submissions stay, for the record).
  Future<void> removeLog(String nodeId, String logId) async {
    final node = await _nodes.get(nodeId);
    if (node == null) return;
    await _setLogs(nodeId, [
      for (final d in logDefsOf(node))
        if (d.id != logId) d,
    ]);
    await _markBoxes(nodeId);
    await evaluate(nodeId);
  }

  Future<void> _setLogs(String nodeId, List<LogDef> defs) => _nodes.update(
    nodeId,
    NodesCompanion(logDefs: Value(encodeLogDefs(defs))),
  );

  /// Records a submission to [logId]: a [number] or [minutes], logged
  /// [at] (now by default), for the occurrence of [today]. Returns its id.
  Future<String> submitLog(
    String nodeId,
    String logId, {
    double? number,
    int? minutes,
    String? noteId,
    DateTime? at,
    DateTime? today,
  }) async {
    final node = await _nodes.get(nodeId);
    if (node == null) throw StateError('No item $nodeId');
    final day = today ?? DateTime.now();
    final occ = await _nodes.occurrenceStatus(nodeId, today: day);
    final id = newId();
    await _writer.insert(
      _db.logEntries,
      LogEntriesCompanion(
        id: Value(id),
        spaceId: Value(node.spaceId),
        nodeId: Value(nodeId),
        logId: Value(logId),
        occurrenceDate: Value(
          occ?.period == null ? null : dateKey(occ!.period!),
        ),
        loggedAt: Value((at ?? DateTime.now()).toUtc()),
        number: Value(number),
        minutes: Value(minutes),
        noteId: Value(noteId),
        deleted: const Value(false),
      ),
    );
    await _nodes.markWorkedOn(nodeId);
    await evaluate(nodeId, today: today);
    return id;
  }

  /// A text log: a new note under [nodeId] called [title] (the caller
  /// formats "Task: 18 Nov 2026"), counted as a submission. Returns the
  /// note's id, to open it for writing.
  Future<String> writeTextLog(
    String nodeId,
    String logId, {
    required String title,
    DateTime? today,
  }) async {
    final noteId = await _nodes.create(
      title: title,
      type: NodeType.note,
      parentId: nodeId,
    );
    await submitLog(nodeId, logId, noteId: noteId, today: today);
    return noteId;
  }

  Future<bool> _hasText(String noteId) async {
    final n = await _nodes.get(noteId);
    return n != null &&
        !n.deleted &&
        n.lifecycle == Lifecycle.live &&
        n.bodyMd.trim().isNotEmpty;
  }

  /// A text log's note left without any words: it doesn't count, so it
  /// goes (note to Trash, submission deleted). Returns whether it did.
  Future<bool> dropEmptyTextLog(String noteId) async {
    final entry =
        await (_db.select(_db.logEntries)
              ..where((t) => t.noteId.equals(noteId) & t.deleted.equals(false)))
            .getSingleOrNull();
    if (entry == null || await _hasText(noteId)) return false;
    await _writer.update(
      _db.logEntries,
      entry.id,
      const LogEntriesCompanion(deleted: Value(true)),
    );
    await _nodes.trash(noteId);
    await evaluate(entry.nodeId);
    return true;
  }

  /// Seconds in [nodeId]'s current timer run, up to [now].
  Future<int> _runSeconds(String nodeId, {DateTime? now}) async {
    final p = await _nodes.time.runParts(nodeId);
    final open = p.openSince == null
        ? 0
        : (now ?? DateTime.now()).toUtc().difference(p.openSince!).inSeconds;
    return p.closedSeconds + (open < 0 ? 0 : open);
  }

  /// When [nodeId]'s current run has reached its timer's target: stops the
  /// timer (at the moment it got there) and records the timer as done for
  /// this occurrence. Called while a timer runs. Returns whether it did.
  Future<bool> checkTimer(String nodeId, {DateTime? now}) async {
    final node = await _nodes.get(nodeId);
    final minutes = node?.timerMinutes;
    if (node == null || minutes == null) return false;
    final at = (now ?? DateTime.now()).toUtc();
    final seconds = await _runSeconds(nodeId, now: at);
    if (seconds < minutes * 60) return false;
    final occ = await _nodes.occurrenceStatus(nodeId, today: at.toLocal());
    final key = occ?.period == null ? null : dateKey(occ!.period!);
    final done = (await logEntries(nodeId))
        .any((e) => e.logId == timerLogId && e.occurrenceDate == key);
    final reached = at.subtract(Duration(seconds: seconds - minutes * 60));
    final r = await _nodes.time.running();
    if (r?.nodeId == nodeId) {
      await _nodes.time.stop(now: reached.isAfter(r!.startedAt) ? reached : at);
    }
    await _nodes.time.clearPaused();
    if (!done) {
      await submitLog(
        nodeId,
        timerLogId,
        minutes: minutes,
        at: reached,
        today: at.toLocal(),
      );
    }
    return true;
  }

  /// Corrects a submission: its value or when it was logged.
  Future<void> editLogEntry(
    String entryId, {
    double? number,
    int? minutes,
    DateTime? at,
  }) async {
    await _writer.update(
      _db.logEntries,
      entryId,
      LogEntriesCompanion(
        number: number == null ? const Value.absent() : Value(number),
        minutes: minutes == null ? const Value.absent() : Value(minutes),
        loggedAt: at == null ? const Value.absent() : Value(at.toUtc()),
      ),
    );
  }

  Future<void> deleteLogEntry(String entryId) async {
    final e = await (_db.select(
      _db.logEntries,
    )..where((t) => t.id.equals(entryId))).getSingleOrNull();
    if (e == null) return;
    await _writer.update(
      _db.logEntries,
      entryId,
      const LogEntriesCompanion(deleted: Value(true)),
    );
    await evaluate(e.nodeId);
  }

  /// Every live submission to [nodeId]'s logs, newest first.
  Future<List<LogEntry>> logEntries(String nodeId) =>
      (_db.select(_db.logEntries)
            ..where((t) => t.nodeId.equals(nodeId) & t.deleted.equals(false))
            ..orderBy([(t) => OrderingTerm.desc(t.loggedAt)]))
          .get();

  /// A completion condition and tasks under it are exclusive (§6.7.1); a
  /// checkbox line can't have one either.
  Future<void> _checkNoTasks(String nodeId) async {
    final node = await _nodes.get(nodeId);
    if (node == null || hasRequirements(node)) return;
    if (await isCheckbox(node) ||
        (await _nodes.children(nodeId)).any((c) => c.type.isItem)) {
      throw const PlacementNotAllowedException(
        'A task with tasks under it is done through them.',
      );
    }
  }

  /// A task with any requirement shows its items as checkboxes; with none
  /// left, it's back to undecided.
  Future<void> _markBoxes(String nodeId) async {
    final node = await _nodes.get(nodeId);
    if (node == null) return;
    final boxes = (await _nodes.children(nodeId)).any((c) => c.type.isItem);
    final wants = _hasOthers(node) || boxes;
    final kind = wants ? CompletionKind.checklist : null;
    if (node.completion != kind) {
      await _nodes.update(nodeId, NodesCompanion(completion: Value(kind)));
      if (wants) await _nodes.setChildView(nodeId, ChildView.checklist);
    }
  }

  /// Counts [delta] on [nodeId]'s counter (for today's occurrence if it
  /// repeats). Never below zero.
  Future<void> tick(String nodeId, {int delta = 1, DateTime? today}) async {
    final node = await _nodes.get(nodeId);
    if (node == null) return;
    final occ = await _nodes.occurrenceStatus(
      nodeId,
      today: today ?? DateTime.now(),
    );
    final key = occ?.period == null ? null : dateKey(occ!.period!);
    if (delta < 0 && await _count(nodeId, key) <= 0) return;
    await _writer.insert(
      _db.counterTicks,
      CounterTicksCompanion(
        id: Value(newId()),
        spaceId: Value(node.spaceId),
        nodeId: Value(nodeId),
        occurrenceDate: Value(key),
        delta: Value(delta),
        deleted: const Value(false),
      ),
    );
    if (delta > 0) await _nodes.markWorkedOn(nodeId);
    await evaluate(nodeId, today: today);
  }

  Future<int> _count(String nodeId, String? occurrence) async {
    final rows =
        await (_db.select(_db.counterTicks)..where(
              (t) =>
                  t.nodeId.equals(nodeId) &
                  t.deleted.equals(false) &
                  (occurrence == null
                      ? t.occurrenceDate.isNull()
                      : t.occurrenceDate.equals(occurrence)),
            ))
            .get();
    return rows.fold<int>(0, (a, t) => a + t.delta);
  }

  /// Where [nodeId] stands today.
  Future<RequirementsState> state(String nodeId, {DateTime? today}) async {
    final day = today ?? DateTime.now();
    final node = await _nodes.get(nodeId);
    if (node == null) return const RequirementsState(done: false);
    final occ = await _nodes.occurrenceStatus(nodeId, today: day);
    final period = occ?.period;
    final key = period == null ? null : dateKey(period);
    final explicit = occ != null ? occ.done : isFinished(node.status);

    Tally? boxes;
    if (node.completion == CompletionKind.checklist) {
      final items = [
        for (final c in await _nodes.children(nodeId))
          if (c.type.isItem) c,
      ];
      if (items.isNotEmpty || !_hasOthers(node)) {
        var ticked = 0;
        for (final b in items) {
          final o = await _nodes.occurrenceStatus(b.id, today: day);
          if (o != null ? o.done : isFinished(b.status)) ticked++;
        }
        boxes = (value: ticked, target: items.length);
      }
    }
    final counter = node.counterTarget == null
        ? null
        : (value: await _count(nodeId, key), target: node.counterTarget!);
    Tally? timer;
    final entries = await logEntries(nodeId);
    if (node.timerMinutes case final minutes?) {
      // One run counts (v0.24): met once a run reached the target this
      // occurrence; until then, the current run's minutes.
      final done = entries.any(
        (e) => e.logId == timerLogId && e.occurrenceDate == key,
      );
      timer = (
        value: done ? minutes : await _runSeconds(nodeId) ~/ 60,
        target: minutes,
      );
    }
    List<LogStatus>? logs;
    final defs = logDefsOf(node);
    if (defs.isNotEmpty) {
      // A text log counts once its note has words in it.
      final counted = <LogEntry>[];
      for (final e in entries) {
        if (e.noteId == null || await _hasText(e.noteId!)) counted.add(e);
      }
      logs = [
        for (final d in defs)
          LogStatus(
            def: d,
            count: counted
                .where((e) => e.logId == d.id && e.occurrenceDate == key)
                .length,
            last: counted.where((e) => e.logId == d.id).firstOrNull,
          ),
      ];
    }
    final partial = RequirementsState(
      boxes: boxes,
      counter: counter,
      timer: timer,
      logs: logs,
      done: false,
      occurrence: key,
    );
    return RequirementsState(
      boxes: boxes,
      counter: counter,
      timer: timer,
      logs: logs,
      done: explicit || partial.met,
      occurrence: key,
    );
  }

  /// Finishes (or reopens) [nodeId] when all its requirements are (or no
  /// longer are) met, for today's occurrence if it repeats.
  Future<void> evaluate(String nodeId, {DateTime? today}) async {
    final node = await _nodes.get(nodeId);
    if (node == null ||
        !hasRequirements(node) ||
        node.status == NodeStatus.dropped) {
      return;
    }
    final day = today ?? DateTime.now();
    final met = (await state(nodeId, today: day)).met;
    final occ = await _nodes.occurrenceStatus(nodeId, today: day);
    if (occ != null) {
      final period = occ.period;
      if (period == null) return;
      final completed = await _nodes.hasCompletion(nodeId, period);
      if (met && !completed) await _nodes.completeOccurrence(nodeId, period);
      if (!met && completed) await _nodes.uncompleteOccurrence(nodeId, period);
      return;
    }
    final done = node.status == NodeStatus.done;
    if (met && !done) await _nodes.setStatus(nodeId, NodeStatus.done);
    if (!met && done) await _nodes.setStatus(nodeId, NodeStatus.open);
  }

  // ---------------------------------------------------------- concreteness

  /// A checkbox: an item of a task with requirements.
  Future<bool> isCheckbox(Node node) async {
    if (!node.type.isItem || node.parentId == null) return false;
    final parent = await _nodes.get(node.parentId!);
    return parent != null && hasRequirements(parent);
  }

  /// Whether Today can show [node] as a task of its own.
  Future<bool> isConcrete(Node node) async {
    if (!node.type.isItem || await isCheckbox(node)) return false;
    if (hasRequirements(node)) return true;
    return (await _nodes.children(node.id)).every((c) => !c.type.isItem);
  }

  /// [node] itself if concrete, else the concrete tasks under it at every
  /// level, in tree order (checkboxes excluded).
  Future<List<Node>> concreteTasks(Node node) async {
    if (await isConcrete(node)) return [node];
    if (!node.type.isItem || hasRequirements(node)) return const [];
    final out = <Node>[];
    for (final c in await _nodes.children(node.id)) {
      if (c.type.isItem) out.addAll(await concreteTasks(c));
    }
    return out;
  }
}
