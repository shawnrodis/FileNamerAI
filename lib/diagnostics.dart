// Diagnostics log for File Namer AI.
//
// One rotating plain-text log in the app-support folder (the same
// folder as the settings file), capped at ~1 MB: when a write
// would push it past the cap, the oldest lines are dropped and
// roughly the newest half is kept. Settings has an on/off toggle
// (default on) plus Copy log / Open log / Send log buttons.
//
// What gets logged: startup (version, OS, display), lifecycle
// and display changes, settings keys changed (never values that
// could be personal), update check/install lifecycle, rename
// batch counts and errors (file basenames only), Ollama request
// success/failure with model and duration, and quick rename
// (right-click, no window) results. Never file contents, never
// document text or prompts, never keys or credentials. Every
// line is passed through redactSensitive first, so a stray full
// path in an error message cannot leak a username or profile
// folder into a log the user pastes somewhere.
//
// Crashes: uncaught Dart/Flutter errors and Rust panics write a
// timestamped <App>-crash-<timestamp>.log into the real
// Downloads folder (Windows Known Folder, so a redirected
// D:\Downloads is honoured; ~/Downloads on Mac) with version,
// error, stack/backtrace when available, and the recent log
// tail. Crash files are never overwritten and are throttled
// (see CrashThrottle) so a repeating error cannot fill
// Downloads.
//
// Logging must never break renaming (or anything else): every
// operation here swallows its own errors, lines are buffered in
// memory and appended in batches (no per-file disk flush), and a
// failed log write is simply dropped.

import 'dart:convert';
import 'dart:io';

/// Hard cap for the log file (~1 MB).
const int diagnosticsMaxBytes = 1024 * 1024;

/// Keep only the newest whole lines of [content] that fit in
/// [maxBytes] (UTF-8). A single line longer than the cap is
/// truncated from the front. Pure, so rotation is unit-testable.
String trimLogToCap(String content, int maxBytes) {
  if (utf8.encode(content).length <= maxBytes) return content;
  final lines = content.split('\n');
  final kept = <String>[];
  var used = 0;
  for (var i = lines.length - 1; i >= 0; i--) {
    final lineBytes = utf8.encode(lines[i]).length + 1; // + newline
    if (used + lineBytes > maxBytes) break;
    kept.add(lines[i]);
    used += lineBytes;
  }
  if (kept.isEmpty) {
    // One enormous line: keep its tail.
    var tail = content;
    while (utf8.encode(tail).length > maxBytes && tail.isNotEmpty) {
      tail = tail.substring(tail.length ~/ 4 + 1);
    }
    return tail;
  }
  return kept.reversed.join('\n');
}

// Compiled once: log lines arrive per renamed file / per tool
// action, and recompiling these patterns (and rebuilding the
// environment replacement table) for every line was pure waste.
// The process environment does not change while the app runs, so
// its replacement table is cached too; an injected [env] (tests)
// always builds fresh.
final RegExp _flatNewlines = RegExp(r'\s*\n\s*');
final RegExp _winProfile =
    RegExp(r'([A-Za-z]:\\Users\\)[^\\/\s]+', caseSensitive: false);
final RegExp _macProfile = RegExp(r'(/Users/)[^/\s]+');
final RegExp _linuxProfile = RegExp(r'(/home/)[^/\s]+');
final RegExp _uncHost = RegExp(r'\\\\[^\\/\s]+\\');
List<(String, String)>? _envReplacementsCache;

List<(String, String)> _replacementsFor(Map<String, String> e) {
  // Longest first so APPDATA wins over USERPROFILE inside it.
  // Assignments, not a literal: TEMP and TMP often hold the
  // same path, and APPDATA sits inside USERPROFILE.
  final replacements = <String, String>{};
  void add(String varName, String label) {
    final v = e[varName] ?? '';
    if (v.isNotEmpty) replacements[v] = label;
  }

  add('USERPROFILE', '~');
  add('HOME', '~');
  add('TEMP', r'%TEMP%');
  add('TMP', r'%TEMP%');
  add('APPDATA', r'%APPDATA%');
  add('LOCALAPPDATA', r'%LOCALAPPDATA%');
  final keys = replacements.keys.toList()
    ..sort((a, b) => b.length.compareTo(a.length));
  return [
    for (final k in keys) ...[
      (k, replacements[k]!),
      if (k.contains(r'\')) (k.replaceAll(r'\', '/'), replacements[k]!),
    ],
  ];
}

/// One log line: timestamp + message, flattened to a single line
/// so a stray newline in an error message cannot forge entries.
String formatLogLine(DateTime when, String message) {
  final flat = message.replaceAll(_flatNewlines, ' ').trim();
  return '${when.toIso8601String()} $flat';
}


/// One-line health summary placed FIRST in every copied or
/// shared log (Copy log, Send log, diagnostics export, crash
/// report), so whoever reads it knows the exact build, OS,
/// session age, and update state before any log line. Pure:
/// fields are flattened to one line and capped, missing
/// values say unknown instead of guessing.
String healthSummaryLine({
  required String appName,
  required String version,
  required String build,
  required String os,
  required Duration uptime,
  required String updateStatus,
}) {
  String clean(String v, int max) {
    var s = v.replaceAll(_flatNewlines, ' ').trim();
    if (s.isEmpty) s = 'unknown';
    return s.length > max ? '${s.substring(0, max - 1)}…' : s;
  }

  final secs = uptime.inSeconds < 0 ? 0 : uptime.inSeconds;
  final up = secs < 120
      ? '${secs}s'
      : secs < 7200
          ? '${secs ~/ 60}m'
          : '${(secs / 3600).toStringAsFixed(1)}h';
  return 'health: app=${clean(appName, 40)} '
      'version=${clean(version, 24)} '
      'build=${clean(build, 64)} '
      'os=${clean(os, 80)} uptime=$up '
      'update=${clean(updateStatus, 120)}';
}

/// UI freeze watchdog decision: a frame stall over
/// [threshold] logs once, repeats inside [dedupeWindow] are
/// suppressed (one freeze can deliver a burst of long
/// frames). Pure, clock injectable.
class UiStallWatchdog {
  UiStallWatchdog({
    this.threshold = const Duration(seconds: 2),
    this.dedupeWindow = const Duration(seconds: 60),
  });
  final Duration threshold;
  final Duration dedupeWindow;
  DateTime? _lastLoggedAt;
  int suppressed = 0;

  bool allow(Duration stall, DateTime now) {
    if (stall <= threshold) return false;
    if (_lastLoggedAt != null &&
        now.difference(_lastLoggedAt!) < dedupeWindow) {
      suppressed++;
      return false;
    }
    _lastLoggedAt = now;
    return true;
  }
}

/// Strip personal identifiers from a log/crash line: profile and
/// home folder paths, usernames in path position, and UNC host
/// names. App paths and file basenames stay — they are the
/// diagnostic value. [env] is injectable for tests.
String redactSensitive(String text, {Map<String, String>? env}) {
  var out = text;
  final pairs = env != null
      ? _replacementsFor(env)
      : (_envReplacementsCache ??=
          _replacementsFor(Platform.environment));
  for (final (from, to) in pairs) {
    out = out.replaceAll(from, to);
  }
  // Generic profile shapes, for paths from another machine/user.
  out = out.replaceAllMapped(_winProfile, (m) => '${m.group(1)}<user>');
  out = out.replaceAllMapped(_macProfile, (m) => '${m.group(1)}<user>');
  out = out.replaceAllMapped(_linuxProfile, (m) => '${m.group(1)}<user>');
  // UNC host names identify a machine.
  out = out.replaceAllMapped(_uncHost, (m) => '\\\\<host>\\');
  return out;
}

/// Fallback Downloads folder (~/Downloads, else temp). The
/// real Windows Known Folder is resolved by the Rust core
/// (SHGetKnownFolderPath, no process spawn) — the old Dart
/// `reg query` here flashed a console window on Windows, and
/// Dart cannot spawn console tools hidden. Never throws.
Directory resolveDownloadsDir() {
  try {
    final home =
        Platform.environment[Platform.isWindows ? 'USERPROFILE' : 'HOME'];
    if (home != null && home.isNotEmpty) {
      return Directory('$home${Platform.pathSeparator}Downloads');
    }
  } catch (_) {}
  return Directory.systemTemp;
}

/// Throttle for crash files: at most [maxPerSession] per run,
/// and the same error signature at most once per [dedupeWindow].
/// A build error can fire every frame; Downloads must not fill.
class CrashThrottle {
  CrashThrottle(
      {this.maxPerSession = 5,
      this.dedupeWindow = const Duration(seconds: 60)});
  final int maxPerSession;
  final Duration dedupeWindow;
  int _written = 0;
  final Map<String, DateTime> _seen = {};

  bool allow(String signature, DateTime now) {
    if (_written >= maxPerSession) return false;
    final last = _seen[signature];
    if (last != null && now.difference(last) < dedupeWindow) {
      return false;
    }
    _seen[signature] = now;
    _written++;
    return true;
  }
}

String _crashStamp(DateTime t) {
  String two(int v) => v.toString().padLeft(2, '0');
  return '${t.year}${two(t.month)}${two(t.day)}-'
      '${two(t.hour)}${two(t.minute)}${two(t.second)}';
}

/// Write one crash report into [dir] as
/// <appName>-crash-<timestamp>.log, never overwriting an
/// existing file (a -2, -3, ... suffix is added instead).
/// Returns the file, or null when it could not be written.
/// Content is redacted and the log tail is capped. Never throws.
File? writeCrashReport({
  required Directory dir,
  required String appName,
  required String version,
  required String kind,
  required Object error,
  StackTrace? stack,
  String logTail = '',
  String healthLine = '',
  DateTime? now,
}) {
  try {
    final when = now ?? DateTime.now();
    dir.createSync(recursive: true);
    final base = '$appName-crash-${_crashStamp(when)}';
    File? file;
    for (var i = 1; i <= 99; i++) {
      final name = i == 1 ? '$base.log' : '$base-$i.log';
      final candidate =
          File('${dir.path}${Platform.pathSeparator}$name');
      try {
        candidate.createSync(exclusive: true);
        file = candidate;
        break;
      } on FileSystemException {
        continue; // exists (or unwritable): try the next name
      }
    }
    if (file == null) return null;
    final tail = logTail.length > 32768
        ? logTail.substring(logTail.length - 32768)
        : logTail;
    final body = StringBuffer()
      ..writeln(healthLine.isEmpty
          ? '$appName crash report'
          : healthLine)
      ..writeln('$appName crash report')
      ..writeln('time: ${when.toIso8601String()}')
      ..writeln('version: $version')
      ..writeln('os: ${Platform.operatingSystem} '
          '${Platform.operatingSystemVersion}')
      ..writeln('kind: $kind')
      ..writeln('error: $error')
      ..writeln()
      ..writeln('stack:')
      ..writeln(stack?.toString().trim().isNotEmpty == true
          ? stack.toString().trim()
          : '(not available)')
      ..writeln()
      ..writeln('recent log tail:')
      ..writeln(tail.trim().isEmpty ? '(empty)' : tail.trim());
    file.writeAsStringSync(redactSensitive(body.toString()));
    // Cross-launch cap: newest ~10 crash logs in Downloads,
    // including ones earlier runs / the Rust core wrote.
    pruneCrashLogs(dir, '$appName-crash-');
    return file;
  } catch (_) {
    return null;
  }
}

/// Write a timestamped diagnostic export into [dir] (the
/// user's Downloads known folder, resolved by the caller —
/// never hardcoded) as
/// <appName>-diagnostics-<timestamp>.log, for uploading
/// when something misbehaves. Treated like the crash logs:
/// sanitized, bounded (newest ~256 KiB of log), never
/// overwriting, pruned to the newest 10. Written on demand
/// (Export log to Downloads) and automatically on update
/// failure and missing/quarantine-suspected files; crashes
/// already write their report there. Returns the file, or
/// null when it could not be written. Never throws.
File? writeDiagnosticsExport({
  required Directory dir,
  required String appName,
  required String version,
  required String reason,
  String logText = '',
  String healthLine = '',
  DateTime? now,
}) {
  try {
    final when = now ?? DateTime.now();
    dir.createSync(recursive: true);
    final base = '$appName-diagnostics-${_crashStamp(when)}';
    File? file;
    for (var i = 1; i <= 99; i++) {
      final name = i == 1 ? '$base.log' : '$base-$i.log';
      final candidate =
          File('${dir.path}${Platform.pathSeparator}$name');
      try {
        candidate.createSync(exclusive: true);
        file = candidate;
        break;
      } on FileSystemException {
        continue;
      }
    }
    if (file == null) return null;
    final tail = logText.length > 262144
        ? logText.substring(logText.length - 262144)
        : logText;
    final body = StringBuffer()
      ..writeln(healthLine.isEmpty
          ? '$appName diagnostics export'
          : healthLine)
      ..writeln('$appName diagnostics export')
      ..writeln('time: ${when.toIso8601String()}')
      ..writeln('reason: $reason')
      ..writeln('version: $version')
      ..writeln('os: ${Platform.operatingSystem} '
          '${Platform.operatingSystemVersion}')
      ..writeln()
      ..writeln('recent log (newest lines, sanitized):')
      ..writeln(tail.trim().isEmpty ? '(empty)' : tail.trim());
    file.writeAsStringSync(
        redactForIssue(redactSensitive(body.toString())));
    pruneCrashLogs(dir, '$appName-diagnostics-');
    return file;
  } catch (_) {
    return null;
  }
}

/// Sanitize spawn arguments for the diagnostics log: URL
/// query/fragment stripped (a Send-log URL carries the log
/// itself there), paths/emails/IPs/tokens redacted, each arg
/// capped. Spawn lines exist to pinpoint a stray console
/// window's origin, never to leak what was opened. Pure.
String sanitizeSpawnArgs(List<String> args) {
  final clean = args.map((arg) {
    var a = arg;
    final uri = Uri.tryParse(a);
    if (uri != null &&
        (uri.scheme == 'http' || uri.scheme == 'https')) {
      a = '${uri.scheme}://${uri.host}${uri.path}';
    }
    a = redactForIssue(redactSensitive(a));
    return a.length > 120 ? '${a.substring(0, 117)}...' : a;
  }).join(' ');
  return clean.isEmpty ? '(none)' : clean;
}

/// Cap for Copy log: newest whole lines fitting in ~24,000
/// characters (header included in the budget).
const int copyLogMaxChars = 24000;

/// Text for Copy log: a header naming when it was copied and
/// how many of the log's lines it carries, then the NEWEST
/// whole lines that fit in [copyLogMaxChars], sanitized
/// (profile paths, UNC hosts, absolute paths, emails, IPs,
/// token-shaped strings). Copying the whole ~1 MB log put the
/// newest lines at the tail, where paste targets truncate, so
/// pastes showed the oldest head instead. Pure.
String buildCopyLogText(String logText,
    {DateTime? now, String healthLine = ''}) {
  final sanitized = redactForIssue(redactSensitive(logText));
  var lines = sanitized.split('\n');
  // A trailing newline is not an extra empty line.
  while (lines.isNotEmpty && lines.last.isEmpty) {
    lines = lines.sublist(0, lines.length - 1);
  }
  if (lines.isEmpty) return '';
  final total = lines.length;
  final health = healthLine.trim();
  String header(int kept) =>
      '${health.isEmpty ? '' : '$health\n'}'
      'File Namer AI diagnostics (copied '
      '${(now ?? DateTime.now()).toIso8601String()}, '
      'newest $kept of $total lines)';
  // Budget for body lines: cap minus header (health line
  // included) and its newline. Header length varies only
  // with the kept count's digits; reserve for the widest
  // count so the cap always holds.
  final budget = copyLogMaxChars - header(total).length - 1;
  var start = total;
  var chars = 0;
  while (start > 0) {
    final add = lines[start - 1].length + (start < total ? 1 : 0);
    if (chars + add > budget) break;
    start--;
    chars += add;
  }
  if (start == total) {
    // One enormous newest line: keep its tail (the newest
    // characters) rather than copying nothing.
    final tail = lines.last.length > budget
        ? lines.last.substring(lines.last.length - budget)
        : lines.last;
    return '${header(1)}\n$tail';
  }
  return '${header(total - start)}\n${lines.sublist(start).join('\n')}';
}

class DiagnosticsLog {
  bool enabled = true;
  File? _file;
  final List<String> _buffer = [];
  int _bufferedBytes = 0;
  // Repeat throttle: the identical line again within 60s is
  // suppressed and counted; the next different line (or a
  // flush) first emits one summary, so a repeating error or
  // heartbeat cannot flood the log or rotate real history out.
  String? _lastMessage;
  DateTime? _lastMessageAt;
  int _suppressedRepeats = 0;

  // Flush once the buffer is worth a disk write; callers also
  // flush explicitly at batch ends and before quitting for an
  // update install.
  static const int _flushLineThreshold = 32;
  static const int _flushByteThreshold = 16 * 1024;

  String get path => _file?.path ?? '';

  /// Point the log at [file] and set the on/off state. Safe to
  /// call again (e.g. quick rename resolves the same file the
  /// window would). Never throws.
  void init(File file, {required bool loggingEnabled}) {
    try {
      _file = file;
      enabled = loggingEnabled;
      if (!enabled) {
        _buffer.clear();
        _bufferedBytes = 0;
      } else {
        // Lines logged before init (early startup errors)
        // were buffered; land them now.
        flush();
      }
    } catch (_) {}
  }

  void setEnabled(bool value) {
    try {
      if (!value && enabled) {
        // Leave a marker so a copied log explains the gap, then stop.
        log('diagnostics logging turned off');
        flush();
      }
      enabled = value;
      if (!enabled) {
        _buffer.clear();
        _bufferedBytes = 0;
      } else {
        log('diagnostics logging turned on');
        flush();
      }
    } catch (_) {}
  }

  void _bufferLine(String line) {
    if (_file == null) {
      if (_buffer.length < 64) _buffer.add(line);
      return;
    }
    _buffer.add(line);
    _bufferedBytes += line.length + 1;
  }

  void _emitSuppressedSummary(DateTime at) {
    if (_suppressedRepeats == 0) return;
    final n = _suppressedRepeats;
    _suppressedRepeats = 0;
    _bufferLine(formatLogLine(at,
        '(previous line repeated $n more time(s) within 60s, suppressed)'));
  }

  /// Buffer one line. Never throws, never touches disk unless the
  /// buffer crosses the batch threshold. Identical repeats
  /// inside 60s are throttled (see fields above). [now] is
  /// injectable for tests.
  void log(String message, {DateTime? now}) {
    try {
      if (!enabled) return;
      final at = now ?? DateTime.now();
      final clean = redactSensitive(message);
      if (clean == _lastMessage &&
          _lastMessageAt != null &&
          at.difference(_lastMessageAt!) <
              const Duration(seconds: 60)) {
        _suppressedRepeats++;
        return;
      }
      _emitSuppressedSummary(at);
      _lastMessage = clean;
      _lastMessageAt = at;
      _bufferLine(formatLogLine(at, clean));
      if (_file != null &&
          (_buffer.length >= _flushLineThreshold ||
              _bufferedBytes >= _flushByteThreshold)) {
        flush();
      }
    } catch (_) {}
  }

  /// Append buffered lines to the file, rotating first if the
  /// write would pass the cap. Synchronous on purpose: callers
  /// flush right before exit(0) for a silent update install, where
  /// an async write might never land. Never throws.
  void flush() {
    try {
      _emitSuppressedSummary(DateTime.now());
      final file = _file;
      if (file == null || _buffer.isEmpty) return;
      final chunk = '${_buffer.join('\n')}\n';
      _buffer.clear();
      _bufferedBytes = 0;
      file.parent.createSync(recursive: true);
      var existing = '';
      if (file.existsSync()) {
        final size = file.lengthSync();
        if (size + utf8.encode(chunk).length > diagnosticsMaxBytes) {
          // Rotate: keep roughly the newest half, then append.
          existing = trimLogToCap(
              file.readAsStringSync(), diagnosticsMaxBytes ~/ 2);
          if (existing.isNotEmpty && !existing.endsWith('\n')) {
            existing = '$existing\n';
          }
          file.writeAsStringSync(
              trimLogToCap('$existing$chunk', diagnosticsMaxBytes));
          return;
        }
      }
      file.writeAsStringSync(chunk, mode: FileMode.append);
    } catch (_) {
      // A log that cannot be written must never break the app.
      _buffer.clear();
      _bufferedBytes = 0;
    }
  }

  /// Newest [maxLines] lines (buffer flushed first), for the
  /// tail section of a crash report. Never throws.
  String tail({int maxLines = 200}) {
    try {
      final all = readAll();
      if (all.isEmpty) return '';
      final lines = all.trimRight().split('\n');
      return lines.length <= maxLines
          ? lines.join('\n')
          : lines.sublist(lines.length - maxLines).join('\n');
    } catch (_) {
      return '';
    }
  }

  /// Newest ~24,000 characters for Copy log (see
  /// [buildCopyLogText]). '' when there is nothing yet.
  String copyText({DateTime? now, String healthLine = ''}) =>
      buildCopyLogText(readAll(), now: now, healthLine: healthLine);

  /// Whole current log (buffer flushed first).
  /// Returns '' when there is nothing yet. Never throws.
  String readAll() {
    try {
      flush();
      final file = _file;
      if (file == null || !file.existsSync()) return '';
      return file.readAsStringSync();
    } catch (_) {
      return '';
    }
  }
}


/// Architecture from [Platform.version] (for example
/// "... on windows_x64"): x64, arm64, ia32, or unknown. Pure.
String archFromDartVersion(String version) {
  final m = RegExp(r'on\s+[a-z]+_([a-z0-9]+)').firstMatch(version);
  return m == null ? 'unknown' : m.group(1)!;
}

/// Short age for log lines: 45s, 12m, 3.5h, or unknown when
/// there is no timestamp yet (never a fake zero). Pure.
String ageLabel(DateTime? then, DateTime now) {
  if (then == null) return 'unknown';
  final s = now.difference(then).inSeconds;
  if (s < 0) return '0s';
  if (s < 120) return '${s}s';
  if (s < 7200) return '${s ~/ 60}m';
  return '${(s / 3600).toStringAsFixed(1)}h';
}

/// Keep only the newest [keep] crash logs (by modified time)
/// in [dir] whose names start with [prefix]; older ones are
/// deleted. Cross-launch pruning: crash files from earlier
/// runs (Dart or Rust core, same prefix) count too, so
/// Downloads cannot accumulate them forever. Returns how
/// many were removed. Never throws.
int pruneCrashLogs(Directory dir, String prefix, {int keep = 10}) {
  try {
    if (!dir.existsSync()) return 0;
    final files = dir
        .listSync()
        .whereType<File>()
        .where((f) {
          final name = f.path.split(Platform.pathSeparator).last;
          return name.startsWith(prefix) && name.endsWith('.log');
        })
        .toList();
    files.sort((a, b) =>
        b.statSync().modified.compareTo(a.statSync().modified));
    var removed = 0;
    for (final f in files.skip(keep)) {
      try {
        f.deleteSync();
        removed++;
      } catch (_) {}
    }
    return removed;
  } catch (_) {
    return 0;
  }
}

/// Sanitize a navigation/action name for the log: lowercase
/// slug, no paths, URLs, or free text. Pure.
String sanitizeActionName(String name) {
  final slug = name
      .toLowerCase()
      .replaceAll(RegExp(r'[^a-z0-9]+'), '-')
      .replaceAll(RegExp(r'^-+|-+$'), '');
  return slug.isEmpty ? 'unknown' : slug;
}

/// Throttle for navigation/action lines: the same action
/// again inside [window] is suppressed (a held button or a
/// tab swipe must not flood the log); a different action or
/// a later repeat logs. Pure, clock injectable.
class ActionLogThrottle {
  ActionLogThrottle({this.window = const Duration(seconds: 2)});
  final Duration window;
  String? _last;
  DateTime? _lastAt;
  int suppressed = 0;

  bool allow(String action, DateTime now) {
    if (action == _last &&
        _lastAt != null &&
        now.difference(_lastAt!) < window) {
      suppressed++;
      return false;
    }
    _last = action;
    _lastAt = now;
    return true;
  }
}

// ---- Instrumentation helpers ----

/// Short form of an update asset fingerprint
/// (`name|size|updated|sha256:digest`) for log lines: enough
/// to tell two patched builds apart without the full digest.
String shortFingerprint(String fingerprint) {
  if (fingerprint.isEmpty) return 'fp=none';
  final parts = fingerprint.split('|');
  var digest = parts.last;
  if (digest.startsWith('sha256:')) digest = digest.substring(7);
  final size = parts.length > 1 ? parts[1] : '?';
  final short = digest.length > 12 ? digest.substring(0, 12) : digest;
  return 'fp=$short size=$size';
}

/// Defender-relevant classification of a Windows OS error
/// code from a spawn/file failure: quarantined or blocked
/// must be distinguishable from an ordinary failure.
String classifyOsError(int? code) {
  switch (code) {
    case 2:
    case 3:
      return 'not-found (quarantine-suspected if the file was installed)';
    case 5:
      return 'access-denied (Defender/SmartScreen block suspected)';
    case 32:
    case 33:
      return 'sharing-violation (file locked)';
    case 225:
      return 'virus-infected/blocked by antivirus';
    case 226:
      return 'virus-deleted (quarantined by antivirus)';
    case 1223:
      return 'uac-cancelled (elevation declined)';
    default:
      return 'other';
  }
}

/// Classify any spawn/file error for the log.
String classifySpawnError(Object e) {
  try {
    if (e is FileSystemException && e.osError != null) {
      return classifyOsError(e.osError!.errorCode);
    }
    if (e is ProcessException) {
      return classifyOsError(e.errorCode);
    }
  } catch (_) {}
  return 'other';
}

/// Structured error code for log lines: runtime type plus the
/// OS/HTTP code when the error carries one, so failures can
/// be told apart without parsing message text.
String errorCodeOf(Object e) {
  final type = e.runtimeType.toString();
  try {
    if (e is FileSystemException && e.osError != null) {
      return '$type os_error=${e.osError!.errorCode}';
    }
    if (e is SocketException && e.osError != null) {
      return '$type os_error=${e.osError!.errorCode}';
    }
    if (e is HttpException) return '$type http';
    // PlatformException and friends expose a `code` getter;
    // diagnostics.dart stays Flutter-free, so read it loosely.
    final code = (e as dynamic).code;
    if (code != null) return '$type code=$code';
  } catch (_) {}
  return type;
}

// ---- Send log (prefilled GitHub issue) ----
//
// "Send log" opens this app's own GitHub repo issue form in
// the browser, prefilled with the recent log tail. Nothing is
// sent by the app: no token, no API call — the user reads the
// prefilled text, edits it, and submits (or closes the tab).
// The tail is redacted again here and truncated so the whole
// URL stays well under browser/GitHub limits.

/// Hard cap for the prefilled issue URL.
const int sendLogUrlMax = 7000;
const int _sendLogMaxLines = 120;

/// Extra redaction for a public issue, on top of the log's
/// own write-time redaction: absolute paths collapse to
/// <path> (basename kept), emails, non-localhost IPs, and
/// token-shaped strings are removed, backticks (which would
/// break the issue body's code fence) become quotes.
String redactForIssue(String text) {
  String keepBase(String path) {
    final seg = path.split(RegExp(r'[\\/]')).last;
    final clean = seg.replaceAll(RegExp(r'[^A-Za-z0-9._-]'), '');
    return clean.contains('.') && clean.length > 1
        ? '<path>/$clean'
        : '<path>';
  }

  var out = text;
  out = out.replaceAllMapped(
    RegExp(r'''(^|[\s"'(=])([A-Za-z]:[\\/][^\s"']*)'''),
    (m) => '${m.group(1)}${keepBase(m.group(2)!)}',
  );
  out = out.replaceAllMapped(
    RegExp(r'''(^|[\s"'(=])(\\\\[^\s"']+)'''),
    (m) => '${m.group(1)}${keepBase(m.group(2)!)}',
  );
  out = out.replaceAllMapped(
    RegExp(
        r'''(^|[\s"'(=])(/(?:home|Users|var/folders|tmp|opt/homebrew)/[^\s"']*)'''),
    (m) => '${m.group(1)}${keepBase(m.group(2)!)}',
  );
  out = out.replaceAll(
      RegExp(r'[\w.+-]+@[\w-]+\.[\w.-]+'), '<email>');
  out = out.replaceAllMapped(
    RegExp(r'\b(?:\d{1,3}\.){3}\d{1,3}\b'),
    (m) => m.group(0) == '127.0.0.1' ? m.group(0)! : '<ip>',
  );
  out = out.replaceAll(
      RegExp(r'\b(?:ghp_|gho_|ghu_|ghs_|ghr_|github_pat_|sk-|xoxb-|xoxp-)[\w.-]+'),
      '<redacted>');
  return out.replaceAll('`', "'");
}

/// Prefilled new-issue URL for [repo] ("owner/name") carrying
/// the redacted, truncated tail of [logText]. Pure.
String buildSendLogIssueUrl({
  required String repo,
  required String appName,
  required String version,
  required String os,
  required String logText,
  String healthLine = '',
}) {
  final redacted = redactForIssue(logText);
  final lines = redacted.split('\n');
  final start =
      lines.length > _sendLogMaxLines ? lines.length - _sendLogMaxLines : 0;
  var tail = lines.sublist(start).join('\n');
  if (tail.trim().isEmpty) {
    tail = '(log was empty — diagnostics logging may be off)';
  }
  final note = start > 0
      ? ' (last ${lines.length - start} of ${lines.length} lines)'
      : '';
  final title = 'Bug report ($appName v$version)';
  while (true) {
    final body = 'Describe what happened:\n\n\n---\n'
        'App: $appName v$version ($os)\n'
        'Diagnostics log$note, redacted and truncated to fit '
        'this form. Please review it before submitting and '
        'delete anything you do not want to share.\n\n'
        '```\n${healthLine.trim().isEmpty ? '' : '${healthLine.trim()}\n'}'
        '$tail\n```\n';
    final url = 'https://github.com/$repo/issues/new'
        '?title=${Uri.encodeQueryComponent(title)}'
        '&body=${Uri.encodeQueryComponent(body)}';
    if (url.length <= sendLogUrlMax) return url;
    final nl = tail.indexOf('\n', tail.length ~/ 2);
    tail = nl >= 0
        ? '(truncated)\n${tail.substring(nl + 1)}'
        : '(log truncated to fit)';
  }
}
