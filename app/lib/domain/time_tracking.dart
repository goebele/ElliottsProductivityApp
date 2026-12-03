import 'dart:convert';

import 'package:drift/drift.dart';

import '../data/database.dart';
import '../sync/change_writer.dart';
import 'ids.dart';
import 'node_repository.dart';

/// Minutes in [e], or up to [now] while it runs.
int entryMinutes(TimeEntry e, {DateTime? now}) {
  final end = e.endedAt ?? (now ?? DateTime.now()).toUtc();
  return end.difference(e.startedAt).inSeconds ~/ 60;
}

/// Seconds in [e] that fall between [from] and [to].
int overlapSeconds(TimeEntry e, DateTime from, DateTime to, {DateTime? now}) {
  final end = e.endedAt ?? (now ?? DateTime.now()).toUtc();
  final s = e.startedAt.isAfter(from) ? e.startedAt : from;
  final t = end.isBefore(to) ? end : to;
  return t.isAfter(s) ? t.difference(s).inSeconds : 0;
}

/// An item's estimate and tracked time, its own and with everything under
/// it (§6.15).
class TimeRollup {
  const TimeRollup({
    this.ownEstimate,
    this.childEstimates = 0,
    this.ownTracked = 0,
    this.childTracked = 0,
  });

  final int? ownEstimate;

  /// Sum of the estimates of the items under it (at every level).
  final int childEstimates;

  /// Minutes tracked on the item itself, and on the items under it.
  final int ownTracked;
  final int childTracked;

  int get totalTracked => ownTracked + childTracked;
  int get totalEstimate => (ownEstimate ?? 0) + childEstimates;
}

/// Done and total items under a node (at every level), or a hand-set
/// percentage (§6.16).
class Progress {
  const Progress(this.done, this.total, {this.override});
  final int done;
  final int total;

  /// 0–100, set by hand.
  final int? override;

  double get fraction =>
      override != null ? override! / 100 : (total == 0 ? 0 : done / total);
}

/// The durable history behind reports (§6.16): who did what, with the
/// item's title, top-level project and values as they were then.
class ActivityLog {
  ActivityLog(this._db, this._writer, this._nodes, {required this.spaceId});

  final AppDatabase _db;
  final ChangeWriter _writer;
  final NodeRepository _nodes;
  final String spaceId;

  Future<void> record(
    String nodeId,
    ActivityAction action, {
    String? occurrence,
    int? minutes,
    DateTime? at,
  }) async {
    final node = await _nodes.get(nodeId);
    if (node == null) return;
    final ancestors = await _nodes.ancestors(nodeId);
    final top = ancestors.isEmpty ? null : ancestors.first;
    final values = [
      for (final v in await _nodes.values.effectiveOf(nodeId)) v.value.id,
    ];
    await _writer.insert(
      _db.activity,
      ActivityCompanion(
        id: Value(newId()),
        spaceId: Value(spaceId),
        at: Value((at ?? DateTime.now()).toUtc()),
        nodeId: Value(nodeId),
        action: Value(action),
        occurrenceDate: Value(occurrence),
        titleSnapshot: Value(node.title),
        topProjectId: Value(
          top?.id ?? (node.parentId == null ? node.id : null),
        ),
        topProjectSnapshot: Value(top?.title ?? node.title),
        valuesSnapshot: Value(jsonEncode(values)),
        minutes: Value(minutes),
        deleted: const Value(false),
      ),
    );
  }

  Future<List<ActivityData>> between(DateTime from, DateTime to) =>
      (_db.select(_db.activity)
            ..where(
              (a) =>
                  a.deleted.equals(false) &
                  a.at.isBiggerOrEqualValue(from.toUtc()) &
                  a.at.isSmallerThanValue(to.toUtc()),
            )
            ..orderBy([(a) => OrderingTerm(expression: a.at)]))
          .get();
}

/// Timers, focus sessions and time entries (§6.15). Personal. One timer
/// runs at a time: starting another stops the first.
class TimeRepository {
  TimeRepository(
    this._db,
    this._writer,
    this._nodes,
    this._log, {
    required this.spaceId,
  });

  final AppDatabase _db;
  final ChangeWriter _writer;
  final NodeRepository _nodes;
  final ActivityLog _log;
  final String spaceId;

  SimpleSelectStatement<$TimeEntriesTable, TimeEntry> _runningQuery() =>
      _db.select(_db.timeEntries)
        ..where((e) => e.endedAt.isNull() & e.deleted.equals(false))
        ..orderBy([(e) => OrderingTerm.desc(e.startedAt)]);

  /// The paused timer, as a synced setting (§7.6, L10): pausing on one
  /// device shows as paused on the others, and either can resume it.
  static const pausedKey = 'timer.paused';

  /// The current run (synced): `{"nodeId", "since"}`. A run is a timer
  /// started on an item plus its resumes after pauses; it's over once the
  /// timer is stopped (nothing running or paused on that item).
  static const runKey = 'timer.run';

  /// The item and start of the current run, if one is going (running or
  /// paused).
  Future<({String nodeId, DateTime since})?> currentRun() async {
    final json = await _nodes.settings.get(runKey);
    if (json == null) return null;
    try {
      final m = jsonDecode(json) as Map;
      final nodeId = m['nodeId'] as String;
      final since = DateTime.parse(m['since'] as String).toUtc();
      final r = await running();
      final going =
          r?.nodeId == nodeId || (r == null && await pausedNodeId() == nodeId);
      return going ? (nodeId: nodeId, since: since) : null;
    } catch (_) {
      return null;
    }
  }

  /// [nodeId]'s current run: seconds in its finished entries, and when its
  /// running entry started (null if paused or no run).
  Future<({int closedSeconds, DateTime? openSince})> runParts(
    String nodeId,
  ) async {
    final run = await currentRun();
    if (run == null || run.nodeId != nodeId) {
      return (closedSeconds: 0, openSince: null);
    }
    var closed = 0;
    DateTime? open;
    for (final e in await of(nodeId)) {
      if (e.startedAt.isBefore(run.since)) continue;
      if (e.endedAt == null) {
        open = e.startedAt;
      } else {
        closed += e.endedAt!.difference(e.startedAt).inSeconds;
      }
    }
    return (closedSeconds: closed, openSince: open);
  }

  Stream<String?> watchPaused() => _nodes.settings
      .watch(pausedKey)
      .map((json) => json == null ? null : _pausedNode(json));

  Future<String?> pausedNodeId() async {
    final json = await _nodes.settings.get(pausedKey);
    return json == null ? null : _pausedNode(json);
  }

  static String? _pausedNode(String json) {
    try {
      return (jsonDecode(json) as Map<String, dynamic>)['nodeId'] as String?;
    } catch (_) {
      return null;
    }
  }

  /// Stops the running timer and remembers it as paused.
  Future<TimeEntry?> pause({DateTime? now}) async {
    final e = await stop(now: now);
    if (e != null) {
      await _nodes.settings.set(pausedKey, jsonEncode({'nodeId': e.nodeId}));
    }
    return e;
  }

  /// Starts the paused timer again, if there is one.
  Future<void> resume() async {
    final id = await pausedNodeId();
    if (id != null) await start(id, keepRun: true);
  }

  /// Forgets the paused timer (stop, or a break).
  Future<void> clearPaused() => _nodes.settings.set(pausedKey, null);

  Future<TimeEntry?> running() async =>
      (await _runningQuery().get()).firstOrNull;

  Stream<TimeEntry?> watchRunning() =>
      _runningQuery().watch().map((rows) => rows.firstOrNull);

  /// Starts a timer on [nodeId], stopping any other first. [focusMinutes]
  /// makes it a focus session counting down from that.
  Future<String> start(
    String nodeId, {
    int? focusMinutes,
    DateTime? now,
    bool keepRun = false,
  }) async {
    final at = (now ?? DateTime.now()).toUtc();
    await stop(now: at);
    // A fresh start begins a new run; resuming continues the paused one.
    if (!keepRun) {
      await _nodes.settings.set(
        runKey,
        jsonEncode({'nodeId': nodeId, 'since': at.toIso8601String()}),
      );
    }
    // A new timer replaces any paused one.
    if (await pausedNodeId() != null) await clearPaused();
    final id = newId();
    await _writer.insert(
      _db.timeEntries,
      TimeEntriesCompanion(
        id: Value(id),
        spaceId: Value(spaceId),
        nodeId: Value(nodeId),
        startedAt: Value(at),
        source: const Value(TimeSource.timer),
        focusMinutes: Value(focusMinutes),
        deleted: const Value(false),
      ),
    );
    await _nodes.markWorkedOn(nodeId);
    return id;
  }

  /// Stops the running timer, if any, and logs its time. Returns the entry.
  Future<TimeEntry?> stop({DateTime? now}) async {
    final r = await running();
    if (r == null) return null;
    final at = (now ?? DateTime.now()).toUtc();
    await _writer.update(
      _db.timeEntries,
      r.id,
      TimeEntriesCompanion(endedAt: Value(at)),
    );
    final minutes = at.difference(r.startedAt).inSeconds ~/ 60;
    if (minutes > 0) {
      await _log.record(
        r.nodeId,
        ActivityAction.timeLogged,
        minutes: minutes,
        at: at,
      );
    }
    await _nodes.completion.evaluate(r.nodeId);
    return (_db.select(
      _db.timeEntries,
    )..where((e) => e.id.equals(r.id))).getSingle();
  }

  /// Adds time after the fact.
  Future<String> addManual(
    String nodeId, {
    required DateTime start,
    required DateTime end,
    String? note,
  }) async {
    assert(!end.isBefore(start));
    final id = newId();
    await _writer.insert(
      _db.timeEntries,
      TimeEntriesCompanion(
        id: Value(id),
        spaceId: Value(spaceId),
        nodeId: Value(nodeId),
        startedAt: Value(start.toUtc()),
        endedAt: Value(end.toUtc()),
        source: const Value(TimeSource.manual),
        note: Value(note),
        deleted: const Value(false),
      ),
    );
    final minutes = end.difference(start).inMinutes;
    if (minutes > 0) {
      await _log.record(
        nodeId,
        ActivityAction.timeLogged,
        minutes: minutes,
        at: end,
      );
    }
    await _nodes.markWorkedOn(nodeId);
    await _nodes.completion.evaluate(nodeId);
    return id;
  }

  Future<void> edit(
    String id, {
    DateTime? start,
    DateTime? end,
    String? note,
  }) async {
    await _writer.update(
      _db.timeEntries,
      id,
      TimeEntriesCompanion(
        startedAt: start == null ? const Value.absent() : Value(start.toUtc()),
        endedAt: end == null ? const Value.absent() : Value(end.toUtc()),
        note: note == null ? const Value.absent() : Value(note),
      ),
    );
    await _reevaluate(id);
  }

  Future<void> delete(String id) async {
    await _writer.update(
      _db.timeEntries,
      id,
      const TimeEntriesCompanion(deleted: Value(true)),
    );
    await _reevaluate(id);
  }

  Future<void> restore(String id) async {
    await _writer.update(
      _db.timeEntries,
      id,
      const TimeEntriesCompanion(deleted: Value(false)),
    );
    await _reevaluate(id);
  }

  /// A timer condition may be met, or no longer met, after a change.
  Future<void> _reevaluate(String entryId) async {
    final e = await (_db.select(
      _db.timeEntries,
    )..where((t) => t.id.equals(entryId))).getSingleOrNull();
    if (e != null) await _nodes.completion.evaluate(e.nodeId);
  }

  SimpleSelectStatement<$TimeEntriesTable, TimeEntry> _ofQuery(String nodeId) =>
      _db.select(_db.timeEntries)
        ..where((e) => e.nodeId.equals(nodeId) & e.deleted.equals(false))
        ..orderBy([(e) => OrderingTerm.desc(e.startedAt)]);

  Future<List<TimeEntry>> of(String nodeId) => _ofQuery(nodeId).get();
  Stream<List<TimeEntry>> watchOf(String nodeId) => _ofQuery(nodeId).watch();

  /// Live entries that overlap [from]–[to].
  Future<List<TimeEntry>> between(DateTime from, DateTime to) =>
      (_db.select(_db.timeEntries)..where(
            (e) =>
                e.deleted.equals(false) &
                e.startedAt.isSmallerThanValue(to.toUtc()) &
                (e.endedAt.isNull() |
                    e.endedAt.isBiggerThanValue(from.toUtc())),
          ))
          .get();

  /// Estimates and tracked time for [nodeId] and everything under it.
  Future<TimeRollup> rollup(String nodeId, {DateTime? now}) async {
    final node = await _nodes.get(nodeId);
    if (node == null) return const TimeRollup();
    final below = await _nodes.descendantIds(nodeId);
    var childEstimates = 0;
    for (final id in below) {
      final n = await _nodes.get(id);
      if (n != null && n.type.isItem) childEstimates += n.estimateMinutes ?? 0;
    }
    final entries =
        await (_db.select(_db.timeEntries)..where(
              (e) =>
                  e.deleted.equals(false) & e.nodeId.isIn([nodeId, ...below]),
            ))
            .get();
    var own = 0;
    var children = 0;
    for (final e in entries) {
      final m = entryMinutes(e, now: now);
      e.nodeId == nodeId ? own += m : children += m;
    }
    return TimeRollup(
      ownEstimate: node.estimateMinutes,
      childEstimates: childEstimates,
      ownTracked: own,
      childTracked: children,
    );
  }

  /// Re-reads [rollup] when entries or items change.
  Stream<TimeRollup> watchRollup(String nodeId) => _db
      .customSelect(
        'SELECT 1 AS time_rollup',
        readsFrom: {_db.timeEntries, _db.nodes},
      )
      .watch()
      .asyncMap((_) => rollup(nodeId));
}
