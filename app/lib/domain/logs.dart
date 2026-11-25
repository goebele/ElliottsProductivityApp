import 'dart:convert';

import '../data/database.dart';

/// What a log records (§6.7.1, v0.24). One kind per log; a task that logs
/// several things has several logs.
enum LogKind {
  /// Words, kept as a note under the task ("Task: 18 Nov 2026").
  text,

  /// A number ("72.5").
  number,

  /// A length of time, in minutes.
  duration,
}

/// One log on a task: its id (submissions point at it), kind and label
/// (Markdown, one line).
class LogDef {
  const LogDef({required this.id, required this.kind, this.label = ''});

  final String id;
  final LogKind kind;
  final String label;

  LogDef copyWith({String? label}) =>
      LogDef(id: id, kind: kind, label: label ?? this.label);

  Map<String, Object?> toJson() => {
    'id': id,
    'kind': kind.name,
    'label': label,
  };

  static LogDef? fromJson(Object? json) {
    if (json is! Map) return null;
    final id = json['id'];
    if (id is! String) return null;
    return LogDef(
      id: id,
      // An unknown kind (a newer version) reads as a number log.
      kind: LogKind.values.firstWhere(
        (k) => k.name == json['kind'],
        orElse: () => LogKind.number,
      ),
      label: json['label'] is String ? json['label'] as String : '',
    );
  }
}

/// A task's logs, from [Node.logDefs]; empty if none (or unreadable).
List<LogDef> logDefsOf(Node node) => decodeLogDefs(node.logDefs);

List<LogDef> decodeLogDefs(String? json) {
  if (json == null || json.isEmpty) return const [];
  try {
    final list = jsonDecode(json);
    if (list is! List) return const [];
    return [for (final j in list) ?LogDef.fromJson(j)];
  } catch (_) {
    return const [];
  }
}

/// Null for none, so a task without logs stores nothing.
String? encodeLogDefs(List<LogDef> defs) =>
    defs.isEmpty ? null : jsonEncode([for (final d in defs) d.toJson()]);

/// A log's standing for the current occurrence: its submissions so far
/// (this occurrence) and the newest one ever.
class LogStatus {
  const LogStatus({required this.def, required this.count, this.last});

  final LogDef def;
  final int count;
  final LogEntry? last;

  bool get met => count > 0;
}

/// Minutes from what someone types for a duration: `25` (minutes),
/// `1:10`, `1h 10m`, `1h`, `90m`, `1.5h`. Null if it isn't one.
int? parseMinutes(String input) {
  final s = input.trim().toLowerCase();
  if (s.isEmpty) return null;
  if (RegExp(r'^\d+$').hasMatch(s)) return int.parse(s);
  final colon = RegExp(r'^(\d+):([0-5]\d)$').firstMatch(s);
  if (colon != null) {
    return int.parse(colon[1]!) * 60 + int.parse(colon[2]!);
  }
  final hm = RegExp(
    r'^(?:(\d+(?:\.\d+)?)\s*h(?:ours?|rs?)?)?\s*(?:(\d+)\s*m(?:in(?:utes?|s)?)?)?$',
  ).firstMatch(s);
  if (hm == null || (hm[1] == null && hm[2] == null)) return null;
  final h = hm[1] == null ? 0.0 : double.parse(hm[1]!);
  final m = hm[2] == null ? 0 : int.parse(hm[2]!);
  return (h * 60).round() + m;
}

/// A number as typed back: `72.5`, `5` (no `.0`).
String formatLogNumber(double n) =>
    n == n.roundToDouble() ? n.toInt().toString() : n.toString();
