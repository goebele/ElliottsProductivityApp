import 'package:drift/drift.dart' hide Column;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:intl/intl.dart';

import '../data/database.dart';
import '../domain/completion.dart';
import '../domain/logs.dart';
import '../domain/markdown_format.dart';
import '../domain/review.dart' show formatMinutes;
import '../l10n/app_localizations.dart';
import '../providers.dart';
import 'labels.dart';
import 'tree_pane.dart';
import 'tree_providers.dart';

/// Logs (DESIGN.md §6.7.1, v0.24): adding one, submitting to it (from the
/// task page or Today), and the Logs view in the notes panel.

Future<CompletionService> _svc(WidgetRef ref) async =>
    (await ref.read(nodeRepositoryProvider.future)).completion;

/// Every live submission to [nodeId]'s logs, newest first.
final logEntriesProvider = StreamProvider.family<List<LogEntry>, String>((
  ref,
  nodeId,
) async* {
  final db = ref.watch(databaseProvider);
  yield* (db.select(db.logEntries)
        ..where((t) => t.nodeId.equals(nodeId) & t.deleted.equals(false))
        ..orderBy([(t) => OrderingTerm.desc(t.loggedAt)]))
      .watch();
});

IconData logIcon(LogKind kind) => switch (kind) {
  LogKind.text => Icons.edit_note,
  LogKind.number => Icons.numbers,
  LogKind.duration => Icons.hourglass_bottom,
};

/// The label, or "Log" when it has none.
String logLabelOf(AppLocalizations l10n, LogDef d) =>
    d.label.trim().isEmpty ? l10n.completionLog : d.label;

/// How a submission reads: "72.5", "1h 10m", or "Note".
String logValueText(AppLocalizations l10n, LogEntry e) => e.number != null
    ? formatLogNumber(e.number!)
    : e.minutes != null
    ? formatMinutes(e.minutes!)
    : l10n.logNoteEntry;

String logWhenText(BuildContext context, DateTime at) {
  final locale = Localizations.localeOf(context).toLanguageTag();
  final local = at.toLocal();
  return '${DateFormat.yMMMd(locale).format(local)} '
      '${DateFormat.jm(locale).format(local)}';
}

/// "+ Completion condition" › Log: what it records and its label.
Future<void> addLogDialog(
  BuildContext context,
  WidgetRef ref,
  Node node,
) async {
  final picked = await showDialog<(LogKind, String)>(
    context: context,
    builder: (_) => const _NewLogDialog(),
  );
  if (picked == null) return;
  await (await _svc(ref)).addLog(node.id, picked.$1, picked.$2);
}

class _NewLogDialog extends StatefulWidget {
  const _NewLogDialog();

  @override
  State<_NewLogDialog> createState() => _NewLogDialogState();
}

class _NewLogDialogState extends State<_NewLogDialog> {
  var _kind = LogKind.number;
  final _label = TextEditingController();

  @override
  void dispose() {
    _label.dispose();
    super.dispose();
  }

  void _submit() => Navigator.pop(context, (_kind, _label.text.trim()));

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    final theme = Theme.of(context);
    return AlertDialog(
      title: Text(l10n.logNewTitle),
      content: SizedBox(
        width: 380,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            SegmentedButton<LogKind>(
              segments: [
                for (final k in LogKind.values)
                  ButtonSegment(
                    value: k,
                    icon: Icon(logIcon(k)),
                    label: Text(switch (k) {
                      LogKind.text => l10n.logKindText,
                      LogKind.number => l10n.logKindNumber,
                      LogKind.duration => l10n.logKindDuration,
                    }),
                  ),
              ],
              selected: {_kind},
              onSelectionChanged: (s) => setState(() => _kind = s.single),
            ),
            const SizedBox(height: 8),
            Text(
              switch (_kind) {
                LogKind.text => l10n.logKindTextHelp,
                LogKind.number => l10n.logKindNumberHelp,
                LogKind.duration => l10n.logKindDurationHelp,
              },
              style: theme.textTheme.bodySmall?.copyWith(
                color: theme.colorScheme.onSurfaceVariant,
              ),
            ),
            const SizedBox(height: 12),
            TextField(
              controller: _label,
              autofocus: true,
              decoration: InputDecoration(
                labelText: l10n.logLabel,
                hintText: switch (_kind) {
                  LogKind.text => l10n.logLabelHintText,
                  LogKind.number => l10n.logLabelHintNumber,
                  LogKind.duration => l10n.logLabelHintDuration,
                },
                helperText: l10n.labelMarkdownHelp,
              ),
              onSubmitted: (_) => _submit(),
            ),
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: Text(MaterialLocalizations.of(context).cancelButtonLabel),
        ),
        FilledButton(onPressed: _submit, child: Text(l10n.logAdd)),
      ],
    );
  }
}

/// Submits to [def] on [node]: a text log makes its note and opens it; a
/// number or duration asks for the value and when.
Future<void> submitLog(
  BuildContext context,
  WidgetRef ref,
  Node node,
  LogDef def, {
  required OpenNode onOpen,
}) async {
  final l10n = AppLocalizations.of(context);
  if (def.kind == LogKind.text) {
    final locale = Localizations.localeOf(context).toLanguageTag();
    final title = l10n.logNoteTitle(
      l10n.titleOrUntitled(node.title),
      DateFormat.yMMMd(locale).format(DateTime.now()),
    );
    final note = await (await _svc(ref))
        .writeTextLog(node.id, def.id, title: title);
    onOpen(note);
    return;
  }
  final got = await showDialog<_EntryValue>(
    context: context,
    builder: (_) => _LogEntryDialog(
      title: markdownPlainText(logLabelOf(l10n, def)),
      kind: def.kind,
    ),
  );
  if (got == null) return;
  await (await _svc(ref)).submitLog(
    node.id,
    def.id,
    number: got.number,
    minutes: got.minutes,
    at: got.at,
  );
}

typedef _EntryValue = ({double? number, int? minutes, DateTime at});

/// A number or duration, and when it was logged (now, unless changed).
class _LogEntryDialog extends StatefulWidget {
  const _LogEntryDialog({required this.title, required this.kind, this.entry});

  final String title;
  final LogKind kind;

  /// Editing this submission, or null for a new one.
  final LogEntry? entry;

  @override
  State<_LogEntryDialog> createState() => _LogEntryDialogState();
}

class _LogEntryDialogState extends State<_LogEntryDialog> {
  late final _value = TextEditingController(
    text: switch (widget.entry) {
      LogEntry(:final number?) => formatLogNumber(number),
      LogEntry(:final minutes?) => formatMinutes(minutes),
      _ => '',
    },
  );
  late DateTime _at = widget.entry?.loggedAt.toLocal() ?? DateTime.now();
  String? _error;

  @override
  void dispose() {
    _value.dispose();
    super.dispose();
  }

  void _submit() {
    final l10n = AppLocalizations.of(context);
    final text = _value.text.trim().replaceAll(',', '.');
    if (widget.kind == LogKind.duration) {
      final m = parseMinutes(text);
      if (m == null) return setState(() => _error = l10n.logBadDuration);
      Navigator.pop(context, (number: null, minutes: m, at: _at));
    } else {
      final n = double.tryParse(text);
      if (n == null) return setState(() => _error = l10n.logBadNumber);
      Navigator.pop(context, (number: n, minutes: null, at: _at));
    }
  }

  Future<void> _pickDate() async {
    final d = await showDatePicker(
      context: context,
      initialDate: _at,
      firstDate: DateTime(2000),
      lastDate: DateTime(2100),
    );
    if (d != null) {
      setState(
        () => _at = DateTime(d.year, d.month, d.day, _at.hour, _at.minute),
      );
    }
  }

  Future<void> _pickTime() async {
    final t = await showTimePicker(
      context: context,
      initialTime: TimeOfDay.fromDateTime(_at),
    );
    if (t != null) {
      setState(
        () => _at = DateTime(_at.year, _at.month, _at.day, t.hour, t.minute),
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    final locale = Localizations.localeOf(context).toLanguageTag();
    final duration = widget.kind == LogKind.duration;
    return AlertDialog(
      title: Text(widget.title),
      content: SizedBox(
        width: 340,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            TextField(
              controller: _value,
              autofocus: true,
              keyboardType: duration
                  ? TextInputType.text
                  : const TextInputType.numberWithOptions(
                      decimal: true,
                      signed: true,
                    ),
              inputFormatters: duration
                  ? null
                  : [FilteringTextInputFormatter.allow(RegExp(r'[-0-9.,]'))],
              decoration: InputDecoration(
                labelText: duration ? l10n.logDurationField : l10n.logValue,
                hintText: duration ? l10n.logDurationHint : null,
                errorText: _error,
              ),
              onSubmitted: (_) => _submit(),
            ),
            const SizedBox(height: 16),
            Text(l10n.logWhen, style: Theme.of(context).textTheme.labelLarge),
            const SizedBox(height: 4),
            Wrap(
              spacing: 8,
              children: [
                ActionChip(
                  avatar: const Icon(Icons.calendar_today_outlined, size: 18),
                  label: Text(DateFormat.yMMMd(locale).format(_at)),
                  onPressed: _pickDate,
                ),
                ActionChip(
                  avatar: const Icon(Icons.schedule, size: 18),
                  label: Text(DateFormat.jm(locale).format(_at)),
                  onPressed: _pickTime,
                ),
              ],
            ),
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: Text(MaterialLocalizations.of(context).cancelButtonLabel),
        ),
        FilledButton(
          onPressed: _submit,
          child: Text(widget.entry == null ? l10n.logSubmit : l10n.save),
        ),
      ],
    );
  }
}

/// "Logs (n)" in the notes panel: number and duration submissions, to look
/// over and correct. Text logs are notes, listed with the others.
class LogsButton extends ConsumerWidget {
  const LogsButton({super.key, required this.nodeId});

  final String nodeId;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final l10n = AppLocalizations.of(context);
    final node = ref.watch(nodeProvider(nodeId)).value;
    final entries = [
      for (final e
          in ref.watch(logEntriesProvider(nodeId)).value ?? const <LogEntry>[])
        if (e.noteId == null) e,
    ];
    final hasLogs =
        node != null && logDefsOf(node).any((d) => d.kind != LogKind.text);
    if (!hasLogs && entries.isEmpty) return const SizedBox.shrink();
    return Align(
      alignment: Alignment.centerLeft,
      child: Padding(
        padding: const EdgeInsets.only(bottom: 4),
        child: OutlinedButton.icon(
          icon: const Icon(Icons.table_rows_outlined),
          label: Text(l10n.logsButton(entries.length)),
          onPressed: () => showDialog<void>(
            context: context,
            builder: (_) => LogsDialog(nodeId: nodeId),
          ),
        ),
      ),
    );
  }
}

/// Each number or duration log's submissions, newest first, with a short
/// summary; tap one to correct it, or delete it.
class LogsDialog extends ConsumerWidget {
  const LogsDialog({super.key, required this.nodeId});

  final String nodeId;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final l10n = AppLocalizations.of(context);
    final theme = Theme.of(context);
    final node = ref.watch(nodeProvider(nodeId)).value;
    final entries = [
      for (final e
          in ref.watch(logEntriesProvider(nodeId)).value ?? const <LogEntry>[])
        if (e.noteId == null) e,
    ];
    final defs = node == null ? const <LogDef>[] : logDefsOf(node);
    final byId = {for (final d in defs) d.id: d};
    // Logs it has, then removed ones that still have submissions.
    final ids = [
      for (final d in defs)
        if (d.kind != LogKind.text) d.id,
      for (final id in {for (final e in entries) e.logId})
        if (!byId.containsKey(id)) id,
    ];

    Widget section(String id) {
      final def = byId[id];
      final mine = [
        for (final e in entries)
          if (e.logId == id) e,
      ];
      final kind =
          def?.kind ??
          (mine.any((e) => e.minutes != null)
              ? LogKind.duration
              : LogKind.number);
      final title = id == timerLogId
          ? markdownPlainText(node?.timerLabel ?? l10n.completionTimer)
          : def == null
          ? l10n.logRemoved
          : markdownPlainText(logLabelOf(l10n, def));
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Padding(
            padding: const EdgeInsets.only(top: 8),
            child: Row(
              children: [
                Icon(logIcon(kind), size: 20),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(title, style: theme.textTheme.titleMedium),
                ),
              ],
            ),
          ),
          if (mine.isNotEmpty)
            Padding(
              padding: const EdgeInsets.only(top: 2, bottom: 4),
              child: Text(
                _summary(l10n, kind, mine),
                style: theme.textTheme.bodySmall?.copyWith(
                  color: theme.colorScheme.onSurfaceVariant,
                ),
              ),
            ),
          if (mine.isEmpty)
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 8),
              child: Text(l10n.logsEmpty),
            ),
          for (final e in mine)
            ListTile(
              dense: true,
              contentPadding: const EdgeInsets.only(left: 4),
              title: Text(
                logValueText(l10n, e),
                style: theme.textTheme.bodyLarge,
              ),
              subtitle: Text(logWhenText(context, e.loggedAt)),
              trailing: IconButton(
                tooltip: l10n.logEntryDelete,
                icon: const Icon(Icons.delete_outline),
                onPressed: () async => (await _svc(ref)).deleteLogEntry(e.id),
              ),
              onTap: () async {
                final got = await showDialog<_EntryValue>(
                  context: context,
                  builder: (_) =>
                      _LogEntryDialog(title: title, kind: kind, entry: e),
                );
                if (got == null) return;
                await (await _svc(ref)).editLogEntry(
                  e.id,
                  number: got.number,
                  minutes: got.minutes,
                  at: got.at,
                );
              },
            ),
          const Divider(),
        ],
      );
    }

    return AlertDialog(
      title: Text(l10n.logsTitle(l10n.titleOrUntitled(node?.title ?? ''))),
      contentPadding: const EdgeInsets.fromLTRB(24, 12, 16, 0),
      content: SizedBox(
        width: 460,
        child: ids.isEmpty
            ? Text(l10n.logsEmpty)
            : ListView(
                shrinkWrap: true,
                children: [for (final id in ids) section(id)],
              ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: Text(MaterialLocalizations.of(context).closeButtonLabel),
        ),
      ],
    );
  }

  static String _summary(
    AppLocalizations l10n,
    LogKind kind,
    List<LogEntry> mine,
  ) {
    if (kind == LogKind.duration) {
      final m = [for (final e in mine) e.minutes ?? 0];
      final total = m.fold<int>(0, (a, b) => a + b);
      return l10n.logSummaryDuration(
        mine.length,
        formatMinutes(total),
        formatMinutes((total / m.length).round()),
      );
    }
    final n = [for (final e in mine) e.number ?? 0];
    final avg = n.fold<double>(0, (a, b) => a + b) / n.length;
    String f(double v) => formatLogNumber(double.parse(v.toStringAsFixed(2)));
    return l10n.logSummaryNumber(
      mine.length,
      f(avg),
      f(n.reduce((a, b) => a < b ? a : b)),
      f(n.reduce((a, b) => a > b ? a : b)),
    );
  }
}
