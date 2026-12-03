# Day planning: implementation plan

Draft, 2026-12-03. Built from `UI walkthrough.txt` and the answers given on
2026-12-03. When a phase is built, its rules move into DESIGN.md (they become §6.7
and a new §6.18) and this file is updated.

## What we're building

- **Blocks:** a stretch of time in the calendar, with a title and a filter
  that says which tasks belong in it (a tag, a value, everything under an
  item). A block repeats like a task does, for example a morning routine
  every day or a work block on weekdays.
- **Two kinds of task in a block:**
  - **Standing tasks** stay in it. A repeating task shows on its own
    cadence: brush teeth every morning, jog every other morning.
  - **Picks** are chosen for one day ("this Tuesday's work").
  - A block can hold both: #work keeps "Check logs" every day and gets
    picks for the rest of its time.
- **Today becomes Tasks:** the day's plan (blocks in time order with their
  tasks, then everything else), plus a filter bar. Opening it from a block
  filters it to that block's criteria, so you can choose tasks to fill the
  block.
- **What the planning needs to know** about each task:
  - **Estimate:** asked for when you plan a task without one.
  - **Priority:** High, Normal or Low.
  - **Active:** set by itself once something happens on the task, and
    still settable by hand.
  - **Waiting:** shown when the task needs other tasks done first. It comes
    from its dependencies and is never picked by hand.
  - **Dependencies:** each one also gives the task it depends on a deadline
    of its own, if that task has none.
- **The calendar** shows only things with a time, plus blocks. Repeating
  tasks without a time leave it.
- **Notifications** come at a block's start and shortly before its end.

## Decisions (2026-12-03)

| # | Question | Decision |
|---|----------|----------|
| P1 | What a block holds | Standing tasks plus picks for one day, mixed. A repeating task kept in a repeating block appears on its own cadence. |
| P2 | Name | **Block** ("Work block", "New block", "Fill this block"). |
| P3 | Views | **Today is renamed Tasks**: the day's plan by default, plus filters. Tree stays separate; merging it in can come later. |
| P4 | Dependencies | "Needs first" links. A task with undone prerequisites is **Waiting**, a status that comes from the links and can't be picked. A prerequisite with no deadline gets one automatically (the day before the dependent's deadline). |
| P5 | Overflow | When a block's tasks add up to more than its length, **that day's** occurrence grows to fit. It warns about overlaps and offers to push later blocks back, also for that day only. |
| P6 | Active | Set automatically when something happens on a task (time tracked, a count, a box ticked, a log, a subtask done). It can still be set or cleared by hand. |
| P7 | Priority | **High / Normal / Low** (Normal by default). Planning a task asks for a missing estimate in the same step (15m, 30m, 1h, 2h, or typed). Tasks without one show a "No estimate" chip. |
| P8 | Calendar | Untimed repeats are hidden from the calendar. Each block notifies at its start and 5 minutes before its end, on by default per block. A block with nothing in it starts with a "Fill this block" entry. |

## Data (schema v19; additive only, §7.5)

- **`blocks`** (synced, personal space): title, filter, start time and zone,
  length in minutes, repeat rule and start, a notifications flag, a colour,
  and the usual lifecycle fields.
  - Blocks get their own table rather than being nodes, so they never show
    up in the tree, in search or in progress. Repeats reuse `RepeatRule`
    and the occurrence code from the calendar.
  - The filter is stored as JSON in the shape of `SearchFilters` (tags,
    values, under an item, types).
- **`block_tasks`** (synced, personal): block, task, occurrence date and
  sort key.
  - With no occurrence date, the row is a standing task. With a date, it's
    a pick for that day.
  - The row id comes from the pair (block, task, date), as rows like this
    are identified elsewhere (L1).
- **`block_days`** (synced, personal): one day's changes to one block: a
  different start or end, or skipped. Growing a block and pushing others
  back write here.
- **`node_dependencies`** (synced; shared, since it is on the node): the
  task and the task it needs first, with the id derived from that pair.
- **`nodes.priority`** already exists (1–4, unused). It's used as **High = 1,
  Normal = null, Low = 3**, which leaves room if four levels are ever
  wanted.
- **`nodes.deadline_auto`** (bool): marks a deadline that was set by a
  dependency, so it can follow the dependent's deadline and step aside when
  you set one yourself.

## Phases

Each phase ends with tests, an update to DESIGN.md, Windows and APK builds,
and UAT. Each phase is usable on its own.

### Phase 1: planning facts on tasks

**Done (v0.27, 2026-12-03; DESIGN.md §6.18).** Differences from below:
a late prerequisite gets a warning chip in its dependent's Needs first row
(not a snack bar); the "No estimate" note is on Today for now (Tasks comes
in Phase 2); the block tables wait for Phase 3; Active passes up to every
Open item above.
1. **Priority:** a High / Normal / Low chip on the task page, next to the
   status. It shows as a small flag in lists, on Today and on peeks.
2. **Estimate prompt:** a shared "How long?" sheet (presets or typed),
   reused wherever a task is planned. A "No estimate" chip shows on
   concrete tasks in Tasks.
3. **Active by itself:** on the first time entry, counter tick, box tick,
   log submission or subtask done, an Open task becomes Active. Its parents
   become Active too, as far as the first finished one. Picking Open by
   hand stays possible. *(Before building: check whether parents should
   follow.)*
4. **Dependencies:**
   - A **Needs first** row on the task page, with + to pick tasks (using
     the link picker in items-only mode).
   - A task with undone prerequisites shows **Waiting on: Shop for dinner**
     and a Waiting label instead of its status. The status menu never
     offers Waiting.
   - Cycles are refused.
   - Finishing the last prerequisite clears Waiting at once.
5. **Automatic deadlines:**
   - Adding a dependency, or changing the dependent's deadline, gives each
     prerequisite without a deadline of its own a deadline one day earlier
     (`deadline_auto`).
   - This passes down chains of dependencies.
   - If a prerequisite already has a later deadline, a snack bar offers to
     move it earlier.
6. **Ordering helper:** one ranking used by Tasks and by "fill for me":
   ready before Waiting, then Active, then by deadline (overdue first),
   then priority, then estimate (short first), then tree order.
7. **Data:** schema v19 adds `node_dependencies` and `nodes.deadline_auto`.
   The block tables can come in the same version, to save a migration.

### Phase 2: Today becomes Tasks
1. Rename it everywhere (the phone tab, the entry under the tree, strings
   and the DESIGN doc). Existing Today entries, picks and settings carry
   over.
2. **Filter bar** (reusing the search chips): Tag, Value, Under an item,
   Active, Priority, Ready only, plus a **Concrete tasks / Full tree**
   switch.
   - Concrete is today's behaviour.
   - Full tree shows the filtered items as a collapsible tree.
3. **Default view:** today's plan, the same as today's Today, ordered by
   the ranking from Phase 1 instead of only by dragging. Dragging still
   stores your own order for the day.
4. **Calendar:** untimed repeats are no longer shown. The Repeats filter
   chip goes away, or shows only timed repeats.

### Phase 3: blocks in the calendar
1. **Creating:** right-click an empty time (long-press on phones) and
   choose **New block · Tue 9:00–12:00**. A block dialog asks for:
   - the title;
   - the time, the length and the repeat (the same controls as an item's
     date and time dialog);
   - the filter (Tag / Value / Under an item, picked with the search
     chips);
   - a colour;
   - whether to notify.
2. **In the calendar:** a tinted band behind the hours. Its title and
   "3 tasks · 2h 10m of 3h" show at the top, with an over or under
   marker. Tapping it opens the block's page.
3. **A block's page:** its settings, its standing tasks, and this
   occurrence's tasks in order, each with its estimate and a ▶ timer. From
   here you can **Fill this block**, **Skip today** and **Edit**.
4. **Repeats:** the block shows on each occurrence. Standing repeating
   tasks show only on occurrences where they are due. Standing one-off
   tasks show until they're done.

### Phase 4: filling blocks
1. **Fill this block** opens Tasks filtered by the block's criteria, with a
   bar across the top: "Filling Work · Tue 9:00 · 1h 20m left".
   - Each task has an **Add** button.
   - Adding asks for a missing estimate (Phase 1), then whether to add it
     **for this day** or **every time**. For a repeating task, "every time"
     is offered first.
   - Filters can be changed, and tasks outside the block's criteria can be
     added too.
2. **Fill for me:** adds ready tasks in ranking order until the block's
   length is used up, skipping Waiting tasks. You can review the result
   and undo it.
3. **Overflow:** when the planned time exceeds the length, that day's
   occurrence grows (`block_days`). If it now overlaps a later block or
   event, you're warned and offered **Push later blocks back** (that day
   only; events never move).
4. **An empty block** shows a **Fill this block** entry as its first task.
   On Tasks and in the start notification, it reads "Plan your Work block".
5. **Left-over picks:** unfinished picks from a past occurrence are offered
   at the top of the next fill ("2 left from Tuesday").

### Phase 5: the day's plan on Tasks
1. **Tasks' default view:**
   - **Now** card: the current block's tasks, with the next ready one
     highlighted ("Next: Feature 1 · 30m ▶").
   - Then later blocks in time order, each collapsible with its tasks.
   - Then **Also today**: due and overdue tasks, routines, and picks not
     in any block.
2. **Starting the timer** on a block task records the time as usual. The
   timer bar shows the block ("Work · Feature 1 · 12:40").
3. **Pick one for me** respects the current block's filter while a block
   is going on.

### Phase 6: notifications
1. At a block's start: "Work block · 3 tasks · 2h 40m", which opens the
   block's tasks. It reads "Plan your Work block" when the block is empty.
2. 5 minutes before the end: "Work block ends at 12:00 · 1 task left".
3. These are scheduled by the existing reminder scheduler (the next 14
   days, rescheduled after changes and sync), and respect each block's
   on/off switch.
4. Later: an alarm-style option for the morning block. The walkthrough
   suggests it; it is not in this plan.

## Things left open (decide during the phases)

- ~~**Active passing up to parents** (Phase 1).~~ Built: yes, up through
  Open items to the first that is neither Open nor Active.
- **Dependencies across shared and personal spaces:** a link from a shared
  task to a personal one. Recommendation: allowed, and visible only to its
  owner.
- **Merging Tree into Tasks** ("Full tree" may be most of the way there):
  revisit after Phase 2's UAT.
- **The 🎲 random pick** may become "Fill for me" with a count of one.
  Revisit after Phase 4.
- **Phone layout for block bands** in week view (narrow columns): a block
  may show as a coloured edge with its title only on day view.
