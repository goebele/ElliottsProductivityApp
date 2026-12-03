import 'package:drift/drift.dart' show Value;
import 'package:elliotts_productivity_app/data/database.dart';
import 'package:elliotts_productivity_app/domain/node_repository.dart';
import 'package:elliotts_productivity_app/domain/planning.dart';
import 'package:elliotts_productivity_app/domain/repeat_rule.dart';
import 'package:elliotts_productivity_app/domain/search.dart';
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

  Future<NodeStatus> statusOf(String id) async => (await nodes.get(id))!.status;
  Future<String?> dueOf(String id) async => (await nodes.get(id))!.dueDate;

  group('priority', () {
    test('High / Normal / Low, stored as 1 / null / 3', () async {
      final id = await nodes.create(title: 'Report');
      expect(priorityOf((await nodes.get(id))!), TaskPriority.normal);
      await nodes.setPriority(id, TaskPriority.high);
      expect((await nodes.get(id))!.priority, 1);
      await nodes.setPriority(id, TaskPriority.low);
      expect(priorityOf((await nodes.get(id))!), TaskPriority.low);
      await nodes.setPriority(id, TaskPriority.normal);
      expect((await nodes.get(id))!.priority, isNull);
    });
  });

  group('active by itself', () {
    test('time, counts, logs and finished subtasks make it Active, up the '
        'tree', () async {
      final project = await nodes.create(title: 'Project');
      final task = await nodes.create(title: 'Feature', parentId: project);
      final other = await nodes.create(title: 'Docs', parentId: project);
      await nodes.time.addManual(
        task,
        start: DateTime(2026, 12, 1, 9),
        end: DateTime(2026, 12, 1, 10),
      );
      expect(await statusOf(task), NodeStatus.active);
      expect(await statusOf(project), NodeStatus.active);
      expect(await statusOf(other), NodeStatus.open);

      // Set back by hand: it stays until the next thing happens.
      await nodes.setStatus(task, NodeStatus.open);
      expect(await statusOf(task), NodeStatus.open);

      final counted = await nodes.create(title: 'Pushups');
      await nodes.completion.setCounter(counted, 20);
      await nodes.completion.tick(counted);
      expect(await statusOf(counted), NodeStatus.active);

      // A finished subtask is work on its parent.
      final trip = await nodes.create(title: 'Trip');
      final book = await nodes.create(title: 'Book', parentId: trip);
      await nodes.setStatus(book, NodeStatus.done);
      expect(await statusOf(trip), NodeStatus.active);
    });

    test('repeating items and finished ones are left alone', () async {
      final daily = await nodes.create(title: 'Meds');
      await nodes.setRepeat(daily, const RepeatRule.daily().toRrule());
      await nodes.time.addManual(
        daily,
        start: DateTime(2026, 12, 1, 9),
        end: DateTime(2026, 12, 1, 9, 5),
      );
      expect(await statusOf(daily), NodeStatus.open);

      final done = await nodes.create(title: 'Old');
      final under = await nodes.create(title: 'Leftover', parentId: done);
      await nodes.setStatus(done, NodeStatus.done);
      await nodes.time.start(under);
      expect(await statusOf(under), NodeStatus.active);
      expect(await statusOf(done), NodeStatus.done);
    });
  });

  group('needs first', () {
    test('waiting until prerequisites finish; loops refused', () async {
      final dinner = await nodes.create(title: 'Dinner');
      final shop = await nodes.create(title: 'Shop');
      final d = nodes.dependencies;
      expect(await d.add(dinner, shop), isTrue);
      expect(await d.add(shop, dinner), isFalse, reason: 'a loop');
      expect(await d.add(dinner, dinner), isFalse);
      final third = await nodes.create(title: 'Recipe');
      await d.add(shop, third);
      expect(await d.add(third, dinner), isFalse, reason: 'a longer loop');

      expect((await d.waitingOn(dinner)).map((n) => n.title), ['Shop']);
      expect(await d.waitingIds(), {dinner, shop});
      await nodes.setStatus(shop, NodeStatus.done);
      expect(await d.waitingOn(dinner), isEmpty);
      expect((await d.dependents(shop)).single.id, dinner);

      await d.remove(dinner, shop);
      expect(await d.prerequisites(dinner), isEmpty);
    });

    test('search finds waiting items under the Waiting status', () async {
      final dinner = await nodes.create(title: 'Dinner');
      final shop = await nodes.create(title: 'Shop');
      await nodes.dependencies.add(dinner, shop);
      final found = await nodes.search.search(
        const SearchQuery(),
        filters: const SearchFilters(statuses: {NodeStatus.waiting}),
      );
      expect(found.map((r) => r.node.title), ['Dinner']);
    });
  });

  group('deadlines from dependencies', () {
    test('a prerequisite gets the day before, follows it, and steps aside '
        'for one set by hand', () async {
      final dinner = await nodes.create(title: 'Dinner');
      final shop = await nodes.create(title: 'Shop');
      final list = await nodes.create(title: 'List');
      await nodes.setDueDate(dinner, DateTime(2026, 12, 11));
      await nodes.dependencies.add(dinner, shop);
      await nodes.dependencies.add(shop, list);
      expect(await dueOf(shop), '2026-12-10');
      expect((await nodes.get(shop))!.deadlineAuto, isTrue);
      expect(await dueOf(list), '2026-12-09', reason: 'down the chain');

      await nodes.setDueDate(dinner, DateTime(2026, 12, 15));
      expect(await dueOf(shop), '2026-12-14');
      expect(await dueOf(list), '2026-12-13');

      // Set by hand: kept, and flagged when it's too late.
      await nodes.setDueDate(shop, DateTime(2026, 12, 20));
      expect((await nodes.get(shop))!.deadlineAuto, isFalse);
      final c = await nodes.dependencies.conflicts(dinner);
      expect(c.single.prerequisite.id, shop);
      expect(c.single.wanted, DateTime(2026, 12, 14));
      await nodes.dependencies.moveEarlier(shop);
      expect(await dueOf(shop), '2026-12-14');
      expect(await nodes.dependencies.conflicts(dinner), isEmpty);

      // No longer needed: an automatic deadline goes.
      await nodes.dependencies.remove(dinner, shop);
      expect(await dueOf(shop), isNull);
    });

    test('the earliest of several dependents wins', () async {
      final a = await nodes.create(title: 'A');
      final b = await nodes.create(title: 'B');
      final shared = await nodes.create(title: 'Shared');
      await nodes.setDueDate(a, DateTime(2026, 12, 20));
      await nodes.setDueDate(b, DateTime(2026, 12, 12));
      await nodes.dependencies.add(a, shared);
      expect(await dueOf(shared), '2026-12-19');
      await nodes.dependencies.add(b, shared);
      expect(await dueOf(shared), '2026-12-11');
      // B done: only A holds it now.
      await nodes.setStatus(b, NodeStatus.done);
      expect(await dueOf(shared), '2026-12-19');
    });
  });

  group('ranking', () {
    test(
      'ready, active, deadline, priority, estimate, then given order',
      () async {
        Future<Node> n(
          String title, {
          bool active = false,
          TaskPriority? p,
          int? e,
        }) async {
          final id = await nodes.create(title: title);
          if (active) {
            await nodes.update(
              id,
              const NodesCompanion(status: Value(NodeStatus.active)),
            );
          }
          if (p != null) await nodes.setPriority(id, p);
          if (e != null) await nodes.setEstimate(id, e);
          return (await nodes.get(id))!;
        }

        final ranked = rankForPlanning([
          PlanFacts(await n('waiting'), waiting: true),
          PlanFacts(await n('plain')),
          PlanFacts(await n('long', e: 90)),
          PlanFacts(await n('short', e: 15)),
          PlanFacts(await n('high', p: TaskPriority.high)),
          PlanFacts(await n('low', p: TaskPriority.low)),
          PlanFacts(await n('soon'), deadline: DateTime(2026, 12, 4)),
          PlanFacts(await n('later'), deadline: DateTime(2026, 12, 9)),
          PlanFacts(await n('active', active: true)),
          PlanFacts(await n('plain2')),
        ]);
        expect(ranked.map((f) => f.node.title), [
          'active',
          'soon',
          'later',
          'high',
          'short',
          'long',
          'plain',
          'plain2',
          'low',
          'waiting',
        ]);
      },
    );
  });
}
