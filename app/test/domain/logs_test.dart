import 'package:elliotts_productivity_app/data/database.dart';
import 'package:elliotts_productivity_app/domain/completion.dart';
import 'package:elliotts_productivity_app/domain/logs.dart';
import 'package:elliotts_productivity_app/domain/node_repository.dart';
import 'package:elliotts_productivity_app/domain/repeat_rule.dart';
import 'package:flutter_test/flutter_test.dart';

import '../test_support.dart';

void main() {
  late TestEnv env;
  late NodeRepository nodes;

  setUp(() async {
    env = await TestEnv.create();
    nodes = env.nodes;
  });
  tearDown(() => env.close());

  final now = DateTime.now();
  final today = DateTime(now.year, now.month, now.day);

  test('a number log: met once submitted; entries edit and delete', () async {
    final weigh = await nodes.create(title: 'Weigh in');
    final c = nodes.completion;
    final log = await c.addLog(weigh, LogKind.number, 'Weight (kg)');
    expect(c.isConcrete((await nodes.get(weigh))!), completion(isTrue));
    var s = await c.state(weigh);
    expect(
      (s.undefined, s.met, s.logs!.single.def.label),
      (false, false, 'Weight (kg)'),
    );

    final at = DateTime(2026, 11, 18, 7, 30);
    final entry = await c.submitLog(weigh, log, number: 72.5, at: at);
    s = await c.state(weigh);
    expect(s.met, isTrue);
    expect((await nodes.get(weigh))!.status, NodeStatus.done);
    expect(s.logs!.single.last!.number, 72.5);
    expect(s.logs!.single.last!.loggedAt.toLocal(), at);

    await c.editLogEntry(
      entry,
      number: 72.1,
      at: at.add(const Duration(hours: 1)),
    );
    final e = (await c.logEntries(weigh)).single;
    expect((e.number, e.loggedAt.toLocal().hour), (72.1, 8));

    // Deleting the only submission reopens the task.
    await c.deleteLogEntry(entry);
    expect(await c.logEntries(weigh), isEmpty);
    expect((await nodes.get(weigh))!.status, NodeStatus.open);
  });

  test('several logs: all must be submitted; labels; removing', () async {
    final run = await nodes.create(title: 'Run');
    final c = nodes.completion;
    final dist = await c.addLog(run, LogKind.number, 'Distance');
    final time = await c.addLog(run, LogKind.duration, 'Time');
    await c.submitLog(run, dist, number: 5);
    expect((await c.state(run)).met, isFalse);
    await c.submitLog(run, time, minutes: 28);
    expect((await c.state(run)).met, isTrue);

    await c.setLogLabel(run, dist, '[Distance](https://example.com) (km)');
    final defs = logDefsOf((await nodes.get(run))!);
    expect(defs.first.label, '[Distance](https://example.com) (km)');
    expect(defs.last.kind, LogKind.duration);

    await c.removeLog(run, dist);
    await c.removeLog(run, time);
    final node = (await nodes.get(run))!;
    expect(node.logDefs, isNull);
    expect((await c.state(run)).undefined, isTrue);
    // Submissions stay, for the record.
    expect(await c.logEntries(run), hasLength(2));
  });

  test('a text log is a note under the task, and counts', () async {
    final journal = await nodes.create(title: 'Journal');
    final c = nodes.completion;
    final log = await c.addLog(journal, LogKind.text, '');
    final note = await c.writeTextLog(
      journal,
      log,
      title: 'Journal: 18 Nov 2026',
    );
    final n = (await nodes.get(note))!;
    expect(
      (n.type, n.parentId, n.title),
      (NodeType.note, journal, 'Journal: 18 Nov 2026'),
    );
    // Not until the note has words in it.
    expect((await c.state(journal)).met, isFalse);
    await nodes.setBody(note, 'Slept well.');
    expect((await c.state(journal)).met, isTrue);
    expect((await nodes.get(journal))!.status, NodeStatus.done);
    expect((await c.logEntries(journal)).single.noteId, note);
  });

  test('a repeating log is met per occurrence', () async {
    final weigh = await nodes.create(title: 'Weigh in');
    await nodes.setDates(
      weigh,
      NodeDates(rrule: const RepeatRule.daily().toRrule(), repeatStart: today),
    );
    final c = nodes.completion;
    final log = await c.addLog(weigh, LogKind.number, 'kg');
    await c.submitLog(weigh, log, number: 72, today: today);
    expect((await nodes.occurrenceStatus(weigh, today: today))!.done, isTrue);
    final tomorrow = today.add(const Duration(days: 1));
    final s = await c.state(weigh, today: tomorrow);
    expect((s.met, s.logs!.single.count), (false, 0));
    expect(s.logs!.single.last!.number, 72, reason: 'the newest ever');
  });

  test('timer and counter labels; blank goes back to the default', () async {
    final t = await nodes.create(title: 'Practice');
    final c = nodes.completion;
    await c.setTimer(t, 30);
    await c.setTimerLabel(t, ' Scales ');
    await c.setCounterLabel(t, 'Songs');
    var n = (await nodes.get(t))!;
    expect((n.timerLabel, n.counterLabel), ('Scales', 'Songs'));
    await c.setTimerLabel(t, '  ');
    n = (await nodes.get(t))!;
    expect(n.timerLabel, isNull);
  });

  test('log definitions tolerate bad or newer data', () {
    expect(decodeLogDefs('not json'), isEmpty);
    expect(
      decodeLogDefs('[{"id":"a","kind":"photo"}, 3]').single.kind,
      LogKind.number,
    );
    expect(encodeLogDefs(const []), isNull);
  });

  test('durations as typed', () {
    expect(
      [
        for (final s in [
          '25',
          '1:10',
          '1h 10m',
          '1h',
          '90m',
          '1.5h',
          '2 hrs 5 min',
          'x',
          '',
          '1:75',
        ])
          parseMinutes(s),
      ],
      [25, 70, 70, 60, 90, 90, 125, null, null, null],
    );
    expect((formatLogNumber(5), formatLogNumber(72.5)), ('5', '72.5'));
  });

  test('an empty text-log note goes, and does not count', () async {
    final journal = await nodes.create(title: 'Journal');
    final c = nodes.completion;
    final log = await c.addLog(journal, LogKind.text, '');
    final note = await c.writeTextLog(journal, log, title: 'Journal: today');
    expect(await c.dropEmptyTextLog(note), isTrue);
    expect(await c.logEntries(journal), isEmpty);
    expect((await nodes.get(note))!.lifecycle, Lifecycle.trashed);
    // One with words stays.
    final kept = await c.writeTextLog(journal, log, title: 'Journal: today');
    await nodes.setBody(kept, 'Words.');
    expect(await c.dropEmptyTextLog(kept), isFalse);
  });

  test('timer: one run counts; it stops itself at the target', () async {
    final piano = await nodes.create(title: 'Piano');
    final c = nodes.completion;
    final time = nodes.time;
    await c.setTimer(piano, 30);
    final t0 = DateTime.now().subtract(const Duration(minutes: 50));

    // A 10-minute run stopped early: the next run starts from zero.
    await time.start(piano, now: t0);
    await time.stop(now: t0.add(const Duration(minutes: 10)));
    expect((await c.state(piano)).timer!.value, 0);

    // Run 2: 15 min, paused, then resumed: the pause keeps the run.
    final t1 = t0.add(const Duration(minutes: 12));
    await time.start(piano, now: t1);
    await time.pause(now: t1.add(const Duration(minutes: 15)));
    expect((await c.state(piano)).timer!.value, 15);
    await time.resume();
    final now = DateTime.now();
    expect(await c.checkTimer(piano, now: now), isFalse, reason: '15 so far');

    // 15 more minutes later: done, stopped at the 30-minute mark.
    final later = now.add(const Duration(minutes: 16));
    expect(await c.checkTimer(piano, now: later), isTrue);
    expect(await time.running(), isNull);
    final last = (await time.of(piano))
        .reduce((a, b) => a.startedAt.isAfter(b.startedAt) ? a : b);
    expect(
      last.endedAt!.difference(last.startedAt).inMinutes,
      inInclusiveRange(14, 15),
    );
    final s = await c.state(piano);
    expect((s.timer!.value, s.met), (30, true));
    expect((await nodes.get(piano))!.status, NodeStatus.done);
    expect(
      (await c.logEntries(piano)).single.logId,
      timerLogId,
      reason: 'recorded once',
    );
  });
}
