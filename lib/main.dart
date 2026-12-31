// File Namer AI — Rust/Flutter version (v1.4.0). Flutter UI, Rust core
// (rust/src/lib.rs, extracted from the egui app, branch egui-legacy).
// Naming, extraction, and Ollama behaviour come from Rust via FFI;
// Dart code in this file is UI only and must not reimplement naming.
//
// Core parity with the egui app, in one file on purpose: the GitHub Actions
// workflow generates the Windows runner with `flutter create` and copies
// this file over the generated lib/main.dart, so everything must live here.
//
// Rules implemented (from the egui app):
//  - Photos/videos: deterministic, NO AI, Bulk Rename Utility-style
//    MM-DD-YY-HH-MM-SS. Earliest timestamp wins across EXIF DateTimeOriginal
//    and file Modified (see note on Created below). Videos always truncate
//    seconds to :00. Photos WITH a real DateTimeOriginal keep full seconds;
//    photos WITHOUT it (screenshots, Messenger downloads) truncate to :00.
//    _1/_2 suffixes on real collisions only; a trailing _N is ignored when
//    detecting an already-correct name.
//  - Documents: Ollama /api/chat (temp 0.2, re-roll 0.7). Prompt asks for
//    subject/sender + document type, NEVER field labels as titles. Date
//    format DD-Mon-YYYY, underscore only before the date, Title Case.
//    Guards: a date must appear in the document content or it is stripped;
//    title words must appear in the content or the model re-rolls. Dates and
//    titles are never invented.
//  - Already-correctly-named files are left alone.
//
// NOTES (honest, not faked): Mac DMG ships since v1.4.5 (universal,
// ad-hoc signed). Automatic update (fleet standard, v1.4.13):
// GitHub check on opening and every ~10 min while open — the
// app's only network call besides local Ollama, nothing is
// uploaded — installs itself with no press (same-version patch
// detection via asset fingerprint, SHA-256-verified streamed
// download, silent NSIS + relaunch on Windows, bundle-swap +
// quarantine strip on macOS, rollback on failed install and on
// crash-on-first-launch, Launching Reality periodic-check
// deferral while its catalog state is fresh, fullscreen/busy
// restart deferral
// with silent low-I/O background download/verify and
// no staged-rollout delay, manual Check/Reinstall bypasses
// deferrals). AI OCR for image-only PDFs works via the Rust core
// (Ollama vision model), with a Force AI OCR toggle in Settings.
// Diagnostics: rotating log in the app-support folder (Settings >
// Diagnostics, on by default, Copy log / Open log) covering
// startup/display, lifecycle, settings keys changed, updates,
// rename batches, Ollama results with durations, and quick
// rename — basenames only, never file contents, profile paths
// redacted. Uncaught Dart/Flutter errors and Rust panics write
// a timestamped FileNamerAI-crash-<timestamp>.log (version,
// error, stack/backtrace, recent log tail, never overwritten,
// throttled) into the real Downloads folder. Windows right-click menu
// install/remove is implemented via per-user HKCU reg commands. File "Created" time is NOT exposed by Dart's FileStat
// on all platforms, so the earliest-timestamp rule uses EXIF DateTimeOriginal
// + file Modified here; on Windows that is usually the closest available
// equivalent. EXIF parsing here covers JPEG (the common case); PNG/HEIC
// files fall back to Modified and therefore truncate seconds, per the rule
// for photos without a real DateTimeOriginal.

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:crypto/crypto.dart' as crypto;
import 'package:desktop_drop/desktop_drop.dart';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/scheduler.dart';
import 'package:http/http.dart' as http;
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import 'batch.dart';
import 'diagnostics.dart';
import 'rust_bridge.dart';
import 'updater.dart';

// ---------------------------------------------------------------- settings

// KEEP IN SYNC WITH pubspec.yaml's version. This constant is the
// version the updater compares against, and it is NOT derived from
// pubspec at build time — v1.4.6 shipped with this still at 1.4.5,
// so every install was offered its own version as an "update"
// forever. The release checklist has five version locations;
// this is one of them.
const String appVersion = '1.4.13';

// Blue/purple card theme (2026-12-21), matching Utility Closet:
// deep navy surfaces, cyan accent, purple secondary, grouped
// cards, pill switches.
const Color accentCyan = Color(0xFF22B8E6);
const Color accentPurple = Color(0xFF7C6BD9); // subtle only
const Color navyBg = Color(0xFF05070B); // OLED near-black
const Color navySidebar = Color(0xFF090D14);
const Color navyCard = Color(0xFF121A2A); // charcoal-navy, one step lighter
const Color navyCardBorder = Color(0xFF22314D);
const Color navyText = Color(0xFFE8EEF7);
const Color navyMuted = Color(0xFF9FB0C3);

class Settings {
  String ollamaUrl;
  String model;
  String visionModel;
  String dateOrder; // 'MM-DD-YY', 'DD-MM-YY', 'YY-MM-DD'
  String separator;
  bool timeOn;
  String secondsRule; // 'auto', 'keep', 'truncate'
  String timestampSource; // 'earliest', 'latest', 'exif-only'
  String collisionStyle; // '_1', '-1', or '(1)' — no "none" option
  String prefix;
  String suffix;
  // Document-naming options from the egui app (Rust core reads all
  // three via parse_config_dart: forceOcr, appendDate, neverDates).
  // forceOcr: use Ollama vision OCR even when a PDF has a text layer.
  // appendDate: append _DD-Mon-YYYY to document names (default true).
  // neverDates: never add dates to document names (overrides appendDate
  // in Rust: append_date && !never_dates, and a never-dated name keeps
  // its stem). These were previously lost on update because Flutter
  // Settings did not expose them, even though Rust supported them.
  bool forceOcr;
  bool appendDate;
  bool neverDates;
  // Diagnostics log (Settings > Diagnostics): on by default so a
  // problem can be diagnosed after the fact; Copy log / Open log
  // live next to the toggle. See lib/diagnostics.dart.
  bool diagnosticsLogging;

  Settings({
    this.ollamaUrl = 'http://localhost:11434',
    this.model = 'qwen2.5:3b',
    this.visionModel = 'moondream',
    this.dateOrder = 'MM-DD-YY',
    this.separator = '-',
    this.timeOn = true,
    this.secondsRule = 'auto',
    this.timestampSource = 'earliest',
    this.collisionStyle = '_1',
    this.prefix = '',
    this.suffix = '',
    this.forceOcr = false,
    this.appendDate = true,
    this.neverDates = false,
    this.diagnosticsLogging = true,
  });

  Map<String, dynamic> toJson() => {
        'ollamaUrl': ollamaUrl,
        'model': model,
        'visionModel': visionModel,
        'dateOrder': dateOrder,
        'separator': separator,
        'timeOn': timeOn,
        'secondsRule': secondsRule,
        'timestampSource': timestampSource,
        'collisionSuffix': collisionStyle,
        'prefix': prefix,
        'suffix': suffix,
        'forceOcr': forceOcr,
        'appendDate': appendDate,
        'neverDates': neverDates,
        'diagnosticsLogging': diagnosticsLogging,
      };

  // Collision suffix styles, after 2026-11-12: "None" is gone. It let
  // two files share a final name and lose one to an overwrite, so any
  // stored value that isn't a real style (including "None" from an
  // older settings file, or the old true/false form) falls back to
  // the default _1 on load.
  static String _validCollisionStyle(dynamic v) {
    if (v is String && ['_1', '-1', '(1)'].contains(v)) return v;
    return '_1';
  }

  static Settings fromJson(Map<String, dynamic> j) => Settings(
        ollamaUrl: j['ollamaUrl'] as String? ?? 'http://localhost:11434',
        model: j['model'] as String? ?? 'qwen2.5:3b',
        visionModel: j['visionModel'] as String? ?? 'moondream',
        dateOrder: j['dateOrder'] as String? ?? 'MM-DD-YY',
        separator: j['separator'] as String? ?? '-',
        timeOn: j['timeOn'] as bool? ?? true,
        secondsRule: j['secondsRule'] as String? ?? 'auto',
        timestampSource: j['timestampSource'] as String? ?? 'earliest',
        collisionStyle: _validCollisionStyle(j['collisionSuffix']),
        prefix: j['prefix'] as String? ?? '',
        suffix: j['suffix'] as String? ?? '',
        forceOcr: j['forceOcr'] as bool? ?? false,
        appendDate: j['appendDate'] as bool? ?? true,
        neverDates: j['neverDates'] as bool? ?? false,
        diagnosticsLogging: j['diagnosticsLogging'] as bool? ?? true,
      );
}

Future<Directory>? _supportDirFuture;

/// App-support folder, resolved once and shared by settings,
/// diagnostics, and update state (was re-resolved, with a
/// create, on every settings save — i.e. every keystroke).
Future<Directory> _supportDir() {
  return _supportDirFuture ??= () async {
    try {
      final dir = await getApplicationSupportDirectory();
      await dir.create(recursive: true);
      await _migrateSupportDir(dir);
      return dir;
    } catch (_) {
      _supportDirFuture = null; // retry next call, don't cache failure
      rethrow;
    }
  }();
}

/// Where the update installer, helper copy, job, helper
/// logs, and rollback backup live on Windows:
/// %LOCALAPPDATA%\FileNamerAI\UpdateCache, always under
/// real names. Never %TEMP% and never a pid/hash-named exe:
/// Defender heuristics flag executables spawned from temp
/// under generated names. macOS keeps the temp staging the
/// bundle swap already uses.
Directory updateCacheDir() {
  if (Platform.isWindows) {
    final local = Platform.environment['LOCALAPPDATA'] ?? '';
    if (local.isNotEmpty) {
      return Directory(
          p.join(local, 'FileNamerAI', 'UpdateCache'));
    }
  }
  return Directory(
      p.join(Directory.systemTemp.path, 'FileNamerAI-UpdateCache'));
}

String _cacheLabel(String path) =>
    'UpdateCache/${p.basename(path)}';

/// One-time migration when the Windows VERSIONINFO identity
/// (CompanyName/ProductName) moved the app-support folder
/// out of the old com.example location: copy settings,
/// update state, and the diagnostics log across if the new
/// folder has none yet. The Companion log bundle scans
/// Roaming for the log name either way; this keeps the
/// user's settings and history continuous.
Future<void> _migrateSupportDir(Directory dir) async {
  if (!Platform.isWindows) return;
  try {
    final appdata = Platform.environment['APPDATA'] ?? '';
    if (appdata.isEmpty) return;
    const names = [
      'filenamer_ai_flutter_settings.json',
      'filenamer_diagnostics.log',
      'filenamer_update_state.json',
      'filenamer_update_pending.json',
      'filenamer_update_pending.txt',
      'filenamer_update_installed.txt',
    ];
    for (final oldName in [
      'filenamer_ai_flutter',
      'filenamer_flutter'
    ]) {
      final old = Directory(
          p.join(appdata, 'com.example', oldName));
      if (old.path == dir.path || !await old.exists()) continue;
      var copied = 0;
      for (final name in names) {
        final src = File(p.join(old.path, name));
        final dst = File(p.join(dir.path, name));
        if (await src.exists() && !await dst.exists()) {
          await src.copy(dst.path);
          copied++;
        }
      }
      if (copied > 0) {
        _supportMigratedFrom = oldName;
        return;
      }
    }
  } catch (_) {}
}

String _supportMigratedFrom = '';

Future<File> _settingsFile() async => File(
    p.join((await _supportDir()).path, 'filenamer_ai_flutter_settings.json'));

// One-time migration from the old egui settings file
// (FileNamerAI.ini, plain key=value lines, egui load_config).
// Runs ONLY if the new settings file does not already exist, and the
// migrated settings are saved immediately, so migration runs exactly
// once and never overwrites a user's new settings. A missing or
// corrupt old file is silently ignored (defaults, no crash).
// Old locations (egui config_path): Windows = directory of the exe +
// "FileNamerAI.ini"; macOS = ~/Library/Application Support/
// FileNamerAI/FileNamerAI.ini. Both candidates are tried, in that
// order, so a Windows install moved to Mac (or vice versa) still
// migrates if the old file is present.
// Known limitation: egui collision suffixes "-1" and "(1)" collapse
// to "_1" in Flutter, which only supports on/off with "_1".
Future<Settings?> _migrateEguiSettings() async {
  try {
    final candidates = <File>[];
    try {
      candidates.add(File(p.join(
          p.dirname(Platform.resolvedExecutable), 'FileNamerAI.ini')));
    } catch (_) {}
    try {
      final home = Platform.environment['HOME'] ??
          Platform.environment['USERPROFILE'] ??
          '';
      if (home.isNotEmpty) {
        candidates.add(File(p.join(home, 'Library', 'Application Support',
            'FileNamerAI', 'FileNamerAI.ini')));
      }
    } catch (_) {}
    File? old;
    for (final c in candidates) {
      try {
        if (await c.exists()) {
          old = c;
          break;
        }
      } catch (_) {}
    }
    if (old == null) return null;
    final kv = <String, String>{};
    for (final line in await old.readAsLines()) {
      final eq = line.indexOf('=');
      if (eq < 0) continue;
      kv[line.substring(0, eq).trim()] = line.substring(eq + 1).trim();
    }
    if (kv.isEmpty) return null;
    String nonEmpty(String key, String fallback) {
      final v = kv[key];
      return (v == null || v.isEmpty) ? fallback : v;
    }

    final s = Settings();
    s.ollamaUrl = nonEmpty('ollama_url', 'http://localhost:11434');
    s.model = nonEmpty('model', 'qwen2.5:3b');
    s.visionModel = nonEmpty('vision_model', 'moondream');
    s.appendDate = kv['append_date'] != 'false';
    s.neverDates = kv['never_dates'] == 'true';
    s.forceOcr = kv['force_ocr'] == 'true';
    // egui internal values, validated exactly as egui did
    // (PhotoSettings::validated + load_config defaults).
    switch (kv['photo_date_order']) {
      case 'dd-mm-yy':
        s.dateOrder = 'DD-MM-YY';
        break;
      case 'yyyy-mm-dd':
        s.dateOrder = 'YY-MM-DD';
        break;
      case 'mm-dd-yy':
      default:
        s.dateOrder = 'MM-DD-YY';
    }
    final sep = kv['photo_separator'];
    s.separator = (sep == '-' || sep == '_') ? sep! : '-';
    s.timeOn = kv['photo_include_time'] != 'false';
    switch (kv['photo_seconds']) {
      case 'never':
        s.secondsRule = 'keep';
        break;
      case 'always':
        s.secondsRule = 'truncate';
        break;
      case 'current':
      default:
        s.secondsRule = 'auto';
    }
    switch (kv['photo_source']) {
      case 'latest':
        s.timestampSource = 'latest';
        break;
      case 'exif_only':
        s.timestampSource = 'exif-only';
        break;
      case 'earliest':
      default:
        s.timestampSource = 'earliest';
    }
    // Any egui suffix ("_1", "-1", "(1)") carries over; anything
    // else (including empty, which used to mean "none") becomes _1.
    final coll = kv['photo_collision_suffix'];
    s.collisionStyle = coll != null && ['_1', '-1', '(1)'].contains(coll) ? coll : '_1';
    s.prefix = kv['photo_prefix'] ?? '';
    s.suffix = kv['photo_suffix_text'] ?? '';
    return s;
  } catch (_) {
    return null;
  }
}

Future<Settings> loadSettings() async {
  try {
    final f = await _settingsFile();
    if (await f.exists()) {
      return Settings.fromJson(jsonDecode(await f.readAsString()));
    }
    // v1.4.12 Mac builds run unsandboxed (the bundle-swap
    // self-update cannot work from inside the app sandbox, and a
    // local file renamer needs broad file access anyway — same
    // posture as the Windows build and Homestead). Unsandboxed,
    // the application-support folder moves out of the old sandbox
    // container, so import the settings file from there once if
    // the new location has none yet.
    if (Platform.isMacOS) {
      try {
        final home = Platform.environment['HOME'] ?? '';
        final containers =
            Directory(p.join(home, 'Library', 'Containers'));
        if (home.isNotEmpty && await containers.exists()) {
          await for (final entry in containers.list()) {
            final candidate = File(p.join(
                entry.path,
                'Data',
                'Library',
                'Application Support',
                p.basename(entry.path),
                'filenamer_ai_flutter_settings.json'));
            if (await candidate.exists()) {
              final s = Settings.fromJson(
                  jsonDecode(await candidate.readAsString()));
              await saveSettings(s);
              return s;
            }
          }
        }
      } catch (_) {}
    }
    // First launch only: import egui settings, then save them as the
    // new settings file so this never runs again.
    final migrated = await _migrateEguiSettings();
    if (migrated != null) {
      await saveSettings(migrated);
      return migrated;
    }
  } catch (_) {}
  return Settings();
}

String _lastSavedSettings = '';

Future<void> saveSettings(Settings s) async {
  try {
    final encoded = jsonEncode(s.toJson());
    if (encoded == _lastSavedSettings) return; // unchanged: no write
    // Log which settings changed — keys only, never values
    // (prefix/suffix/URL can be personal). The first save after
    // load has no baseline diff worth logging.
    if (_lastSavedSettings.isNotEmpty) {
      try {
        final before =
            jsonDecode(_lastSavedSettings) as Map<String, dynamic>;
        final after = s.toJson();
        final changed = [
          for (final k in after.keys)
            if (before[k] != after[k]) k
        ];
        if (changed.isNotEmpty) {
          diag.log('settings changed: ${changed.join(', ')}');
        }
      } catch (_) {}
    }
    _lastSavedSettings = encoded;
    await _writeAtomic(await _settingsFile(), encoded);
  } catch (_) {}
}

// -------------------------------------------------------- diagnostics
//
// One rotating log (lib/diagnostics.dart) in the app-support
// folder next to the settings file, falling back to the temp
// folder if app support is unavailable. Quick rename writes to
// the same log. Logging never throws and never blocks renaming.

final DiagnosticsLog diag = DiagnosticsLog();

/// Process start, for the health line's uptime.
final DateTime _processStart = DateTime.now();

/// Last update status the UI showed, mirrored for crash
/// reports (written outside the widget tree).
String _lastUpdateStatus = 'not checked';

String? _buildStampCache;

/// Build stamp of this install: version.txt beside the exe
/// on Windows (version, compile time, CI commit), the
/// bundle's build-stamp.txt on macOS. 'unknown' for a dev
/// build with neither. Cached; never throws.
String _buildStamp() {
  final cached = _buildStampCache;
  if (cached != null) return cached;
  var stamp = 'unknown';
  try {
    final exeDir = p.dirname(Platform.resolvedExecutable);
    final candidates = [
      File(p.join(exeDir, 'version.txt')),
      File(p.join(exeDir, '..', 'Resources', 'build-stamp.txt')),
    ];
    for (final f in candidates) {
      if (f.existsSync()) {
        final text = f.readAsStringSync().trim();
        if (text.isNotEmpty) {
          stamp = text;
          break;
        }
      }
    }
  } catch (_) {}
  return _buildStampCache = stamp;
}

/// The one-line health summary that leads every copied or
/// shared log (see healthSummaryLine in diagnostics.dart).
String _healthLine(String updateStatus) => healthSummaryLine(
      appName: 'FileNamerAI',
      version: appVersion,
      build: _buildStamp(),
      os: '${Platform.operatingSystem} '
          '${Platform.operatingSystemVersion}',
      uptime: DateTime.now().difference(_processStart),
      updateStatus: updateStatus,
    );

/// Real Downloads folder: Rust core resolves the Windows
/// Known Folder (SHGetKnownFolderPath, no process spawn);
/// Dart fallback is ~/Downloads. The old Dart `reg query`
/// flashed a console window on Windows.
Directory _downloadsDir() {
  final fromCore = RustBridge.downloadsDir();
  return fromCore.isNotEmpty ? Directory(fromCore) : resolveDownloadsDir();
}

/// Spawn instrumentation: EVERY process this app starts
/// logs app, pid, exe basename, sanitized args, creation
/// flags/mode, and parent context (the diag line carries
/// the timestamp), so a stray console window can be pinned
/// to the exact spawn that made it. Helpers log their own
/// start/exit the same way.
void _logSpawn({
  required int pid,
  required String exe,
  required List<String> args,
  required String flags,
  required String context,
}) {
  diag.log('spawn app=FileNamerAI pid=$pid exe=${p.basename(exe)} '
      'args=${sanitizeSpawnArgs(args)} flags=$flags '
      'parent_context=$context');
}

/// Process.run replacement that logs the spawn (pid
/// included — Process.run hides it) and the exit. On
/// [timeout] the child is killed and TimeoutException
/// thrown, matching Process.run(...).timeout(...) callers.
Future<ProcessResult> _runLogged(
  String program,
  List<String> args, {
  required String context,
  Duration? timeout,
}) async {
  final sw = Stopwatch()..start();
  final proc = await Process.start(program, args);
  _logSpawn(
      pid: proc.pid,
      exe: program,
      args: args,
      flags: Platform.isWindows ? '0' : 'n/a',
      context: context);
  final outFuture = proc.stdout.transform(utf8.decoder).join();
  final errFuture = proc.stderr.transform(utf8.decoder).join();
  int exitCode;
  try {
    exitCode = timeout == null
        ? await proc.exitCode
        : await proc.exitCode.timeout(timeout);
  } on TimeoutException {
    proc.kill();
    diag.log('spawn exit app=FileNamerAI pid=${proc.pid} '
        'exe=${p.basename(program)} code=timeout-killed '
        'ms=${sw.elapsedMilliseconds} parent_context=$context');
    rethrow;
  }
  final result =
      ProcessResult(proc.pid, exitCode, await outFuture, await errFuture);
  diag.log('spawn exit app=FileNamerAI pid=${proc.pid} '
      'exe=${p.basename(program)} code=$exitCode '
      'ms=${sw.elapsedMilliseconds} parent_context=$context');
  return result;
}

Future<File> _diagnosticsFile() async {
  try {
    final dir = await _supportDir();
    return File(p.join(dir.path, 'filenamer_diagnostics.log'));
  } catch (_) {
    return File(p.join(
        Directory.systemTemp.path, 'filenamer_diagnostics.log'));
  }
}

Future<void> _initDiagnostics(Settings s) async {
  try {
    diag.init(await _diagnosticsFile(),
        loggingEnabled: s.diagnosticsLogging);
    // Tell the Rust core where Downloads and this log are, so a
    // Rust panic writes its crash report there with the log
    // tail. Best effort: the core resolves Downloads itself
    // (Known Folder) if this never runs.
    RustBridge.setCrashContext(_downloadsDir().path, diag.path);
    final pruned = pruneCrashLogs(_downloadsDir(), 'FileNamerAI-crash-');
    if (pruned > 0) {
      diag.log('crash logs pruned at startup: $pruned old file(s) '
          'removed, newest 10 kept');
      diag.flush();
    }
  } catch (_) {}
}

// ------------------------------------------------------------ crashes
//
// Uncaught Dart/Flutter errors write a timestamped crash file
// to the real Downloads folder (never overwritten, throttled,
// redacted) and a line in the diagnostics log. Rust panics do
// the same from the core's panic hook. Logging a crash must
// never crash the crash handler: everything here swallows.

final CrashThrottle _crashThrottle = CrashThrottle();

void _reportCrash(String kind, Object error, StackTrace? stack) {
  try {
    final signature = '$kind:${error.runtimeType}:$error';
    if (!_crashThrottle.allow(
        signature.length > 200 ? signature.substring(0, 200) : signature,
        DateTime.now())) {
      return;
    }
    diag.flush();
    final file = writeCrashReport(
      dir: _downloadsDir(),
      appName: 'FileNamerAI',
      version: appVersion,
      healthLine: _healthLine(_lastUpdateStatus),
      kind: kind,
      error: error,
      stack: stack,
      logTail: diag.enabled ? diag.tail() : '',
    );
    diag.log(file != null
        ? 'crash report written to Downloads: '
            '${p.basename(file.path)} ($kind: $error)'
        : 'crash ($kind: $error); crash report could not be written');
    diag.flush();
  } catch (_) {}
}

void _installCrashHandlers() {
  FlutterError.onError = (details) {
    _reportCrash('flutter error', details.exception, details.stack);
    FlutterError.presentError(details);
  };
  ui.PlatformDispatcher.instance.onError = (error, stack) {
    _reportCrash('uncaught error', error, stack);
    return true;
  };
}

// ------------------------------------------------------- update state
//
// Auto-update bookkeeping, kept apart from Settings so Reset to
// defaults cannot wipe it (mirrors Homestead's cfg.update):
//  - installedFingerprint: fingerprint (name|size|updated_at|
//    digest) of the release asset this install came from. Same
//    version + different latest fingerprint = patched build.
//  - dismissedFingerprint: a build that crashed on first launch
//    (blocked from auto-reinstall; manual still works).
//  - etag: last GitHub release ETag, for 304 periodic checks.
//  - failedFingerprint/failedCount/failedAtMs: builds that
//    failed to land, auto-blocked after two failures for at
//    most 24h (manual still works; a new fingerprint is never
//    blocked, a legacy record with no timestamp retries, and
//    a proven install clears it — never permanent).
//  - changelog*: the one dismissible post-update toast.
// The pending record + marker files bridge the quit-and-relaunch
// gap: before installing, the pending update (fingerprint,
// version, notes, backup path, first-launch attempts) is
// written; the Windows GUI helper / macOS helper promotes the pending
// marker only after a proven install and deletes it on failure/
// rollback. On the next start the app reconciles: landed +
// first start = proof once the window is up (changelog armed,
// backup deleted); landed + second start with no proof = the
// new build crashed on first launch, so roll back to the kept
// backup and block that build; not landed = count the failure
// and offer again (auto-blocked after two).

class UpdateState {
  String installedFingerprint;
  String dismissedFingerprint;
  String etag;
  String failedFingerprint;
  int failedCount;
  int failedAtMs;
  // Last successful update check / last fresh catalog fetch
  // (epoch ms, 0 = never / unknown) and the tag it saw, so a
  // stale catalog is visible in the log instead of silent.
  int lastSuccessfulCheckMs;
  int lastCatalogFetchMs;
  String lastCatalogTag;
  String changelogVersion;
  String changelogNotes;
  String changelogFingerprint;
  String dismissedChangelogFingerprint;
  UpdateState({
    this.installedFingerprint = '',
    this.dismissedFingerprint = '',
    this.etag = '',
    this.failedFingerprint = '',
    this.failedCount = 0,
    this.failedAtMs = 0,
    this.lastSuccessfulCheckMs = 0,
    this.lastCatalogFetchMs = 0,
    this.lastCatalogTag = '',
    this.changelogVersion = '',
    this.changelogNotes = '',
    this.changelogFingerprint = '',
    this.dismissedChangelogFingerprint = '',
  });
}

class PendingUpdate {
  String fingerprint;
  String version;
  String notes;
  int attempts;
  String backupPath;
  PendingUpdate({
    this.fingerprint = '',
    this.version = '',
    this.notes = '',
    this.attempts = 0,
    this.backupPath = '',
  });
  Map<String, dynamic> toJson() => {
        'fingerprint': fingerprint,
        'version': version,
        'notes': notes,
        'attempts': attempts,
        'backupPath': backupPath,
      };
  static PendingUpdate fromJson(Map<String, dynamic> j) => PendingUpdate(
        fingerprint: (j['fingerprint'] as String?) ?? '',
        version: (j['version'] as String?) ?? '',
        notes: (j['notes'] as String?) ?? '',
        attempts: (j['attempts'] as int?) ?? 0,
        backupPath: (j['backupPath'] as String?) ?? '',
      );
}

Future<File> _updateStateFile() async =>
    File(p.join((await _supportDir()).path, 'filenamer_update_state.json'));

Future<File> _pendingMarkerFile() async =>
    File(p.join((await _supportDir()).path, 'filenamer_update_pending.txt'));

Future<File> _installedMarkerFile() async => File(
    p.join((await _supportDir()).path, 'filenamer_update_installed.txt'));

Future<File> _pendingUpdateFile() async =>
    File(p.join((await _supportDir()).path, 'filenamer_update_pending.json'));

/// Explicit landed/failed record written by the install
/// helper (Windows GUI helper / macOS script). Only a
/// reported failure counts toward the auto-block; no outcome
/// (helper never ran, manual install never completed) counts
/// nothing.
Future<File> _outcomeMarkerFile() async => File(
    p.join((await _supportDir()).path, 'filenamer_update_outcome.txt'));

Future<PendingUpdate?> loadPendingUpdate() async {
  try {
    final f = await _pendingUpdateFile();
    if (await f.exists()) {
      return PendingUpdate.fromJson(
          jsonDecode(await f.readAsString()) as Map<String, dynamic>);
    }
  } catch (_) {}
  return null;
}

Future<void> savePendingUpdate(PendingUpdate pending) async {
  try {
    final f = await _pendingUpdateFile();
    await _writeAtomic(f, jsonEncode(pending.toJson()));
  } catch (_) {}
}

Future<void> clearPendingUpdate() async {
  try {
    final f = await _pendingUpdateFile();
    if (await f.exists()) await f.delete();
  } catch (_) {}
  try {
    final marker = await _pendingMarkerFile();
    if (await marker.exists()) await marker.delete();
  } catch (_) {}
  try {
    final outcome = await _outcomeMarkerFile();
    if (await outcome.exists()) await outcome.delete();
  } catch (_) {}
}

Future<UpdateState> loadUpdateState() async {
  final state = UpdateState();
  try {
    final f = await _updateStateFile();
    if (await f.exists()) {
      final j = jsonDecode(await f.readAsString()) as Map<String, dynamic>;
      state.installedFingerprint =
          (j['installedFingerprint'] as String?) ?? '';
      state.dismissedFingerprint =
          (j['dismissedFingerprint'] as String?) ?? '';
      state.etag = (j['etag'] as String?) ?? '';
      state.failedFingerprint = (j['failedFingerprint'] as String?) ?? '';
      state.failedCount = (j['failedCount'] as int?) ?? 0;
      state.failedAtMs = (j['failedAtMs'] as int?) ?? 0;
      state.lastSuccessfulCheckMs =
          (j['lastSuccessfulCheckMs'] as int?) ?? 0;
      state.lastCatalogFetchMs = (j['lastCatalogFetchMs'] as int?) ?? 0;
      state.lastCatalogTag = (j['lastCatalogTag'] as String?) ?? '';
      state.changelogVersion = (j['changelogVersion'] as String?) ?? '';
      state.changelogNotes = (j['changelogNotes'] as String?) ?? '';
      state.changelogFingerprint =
          (j['changelogFingerprint'] as String?) ?? '';
      state.dismissedChangelogFingerprint =
          (j['dismissedChangelogFingerprint'] as String?) ?? '';
    }
  } catch (_) {}
  return state;
}

Future<void> saveUpdateState(UpdateState state) async {
  try {
    final f = await _updateStateFile();
    await _writeAtomic(
        f,
        jsonEncode({
          'installedFingerprint': state.installedFingerprint,
          'dismissedFingerprint': state.dismissedFingerprint,
          'etag': state.etag,
          'failedFingerprint': state.failedFingerprint,
          'failedCount': state.failedCount,
          'failedAtMs': state.failedAtMs,
          'lastSuccessfulCheckMs': state.lastSuccessfulCheckMs,
          'lastCatalogFetchMs': state.lastCatalogFetchMs,
          'lastCatalogTag': state.lastCatalogTag,
          'changelogVersion': state.changelogVersion,
          'changelogNotes': state.changelogNotes,
          'changelogFingerprint': state.changelogFingerprint,
          'dismissedChangelogFingerprint':
              state.dismissedChangelogFingerprint,
        }));
  } catch (_) {}
}

/// Write-then-rename: a crash or the updater's restart mid-write
/// can never leave a torn settings/state file behind.
Future<void> _writeAtomic(File f, String content) async {
  final tmp = File('${f.path}.tmp');
  await tmp.writeAsString(content, flush: true);
  await tmp.rename(f.path);
}

/// Collects a streamed SHA-256 digest (crypto chunked sink).
class _DigestSink implements Sink<crypto.Digest> {
  crypto.Digest? _digest;
  String get hex => _digest?.toString() ?? '';
  @override
  void add(crypto.Digest data) => _digest = data;
  @override
  void close() {}
}

// ------------------------------------------------------------ date helpers

const _months = [
  'Jan', 'Feb', 'Mar', 'Apr', 'May', 'Jun',
  'Jul', 'Aug', 'Sep', 'Oct', 'Nov', 'Dec'
];
const _monthNames = [
  'January', 'February', 'March', 'April', 'May', 'June',
  'July', 'August', 'September', 'October', 'November', 'December'
];

String _two(int n) => n.toString().padLeft(2, '0');

String formatPhotoName(DateTime dt, Settings s, bool hasRealExif) {
  final yy = _two(dt.year % 100);
  final mm = _two(dt.month);
  final dd = _two(dt.day);
  final sep = s.separator.isEmpty ? '-' : s.separator;
  String date;
  switch (s.dateOrder) {
    case 'DD-MM-YY':
      date = '$dd$sep$mm$sep$yy';
      break;
    case 'YY-MM-DD':
      date = '$yy$sep$mm$sep$dd';
      break;
    default:
      date = '$mm$sep$dd$sep$yy';
  }
  if (!s.timeOn) return date;
  bool keepSeconds;
  if (s.secondsRule == 'keep') {
    keepSeconds = true;
  } else if (s.secondsRule == 'truncate') {
    keepSeconds = false;
  } else {
    keepSeconds = hasRealExif;
  }
  final time = keepSeconds
      ? '${_two(dt.hour)}$sep${_two(dt.minute)}$sep${_two(dt.second)}'
      : '${_two(dt.hour)}$sep${_two(dt.minute)}${sep}00';
  // For the default '-' separator and the classic BRU form, the time part
  // above already reads MM-DD-YY-HH-MM-SS. For a custom separator the same
  // separator is used throughout, which is what the Settings preview shows.
  return '$date$sep$time';
}

String formatDocDate(DateTime dt) =>
    '${_two(dt.day)}-${_months[dt.month - 1]}-${dt.year}';


// ------------------------------------------------------------- Rust core
// Naming, extraction, and Ollama logic are NOT implemented in Dart.
// They live in rust/src/lib.rs (extracted from the egui app) and are
// called through lib/rust_bridge.dart via FFI. The Dart formatter
// above (formatPhotoName / formatDocDate) is used only for the
// Settings live preview and is never used for actual naming.

// --------------------------------------------------------------- file items

enum FileKind { photo, video, document, other }

FileKind kindForExt(String ext) {
  const photos = {'jpg', 'jpeg', 'png', 'heic', 'heif', 'webp', 'tif', 'tiff', 'bmp'};
  const videos = {'mp4', 'mov', 'm4v', 'avi', 'mkv', 'wmv'};
  const docs = {'pdf', 'docx', 'odt', 'xlsx', 'pptx', 'txt', 'md', 'csv'};
  if (photos.contains(ext)) return FileKind.photo;
  if (videos.contains(ext)) return FileKind.video;
  if (docs.contains(ext)) return FileKind.document;
  return FileKind.other;
}

class FileItem {
  final File file;
  String proposed = '';
  String finalName = '';
  String status = 'Pending';
  String source = '';
  bool alreadyCorrect = false;
  bool proposeError = false;
  final controllers = <String, TextEditingController>{};

  FileItem(this.file);

  String get ext => p.extension(file.path).replaceFirst('.', '').toLowerCase();
  String get baseName => p.basename(file.path);
  String get stem => p.basenameWithoutExtension(file.path);
}

String stripTrailingSuffix(String stem) {
  final m = RegExp(r'^(.*)_\d+$').firstMatch(stem);
  return m != null ? m.group(1)! : stem;
}

// ---------------------------------------------------------------------- UI

// egui coordinate_files(), ported to Dart: when Windows invokes the
// app once per selected file (despite MultiSelectModel Player), the
// first process becomes coordinator, collects drop files from the
// stragglers, and opens ONE window with all of them.
// A straggler writes its file path to %TEMP%\FileNamerAI-batch and
// exits quietly, before any window is created.
//
// Collection is quiet-period based, not a fixed window: a fixed
// 900 ms cap split large selections into several windows (44 files
// became 37 + 4 + 3) because dozens of Flutter processes starting at
// once contend, and the tail reached the handoff after the cap
// expired. The coordinator now collects for at least 900 ms and
// keeps going until no new file has arrived for 700 ms (10 s hard
// cap), so the batch closes when arrivals actually stop.
Future<List<String>> _coordinateFiles(List<String> files,
    {String batchDir = 'FileNamerAI-batch'}) async {
  if (!Platform.isWindows || files.length != 1) return files;
  final dir = Directory(p.join(Directory.systemTemp.path, batchDir));
  try {
    dir.createSync(recursive: true);
  } catch (_) {
    return files;
  }
  final lock = File(p.join(dir.path, 'coordinator.lock'));
  bool fresh(File f) {
    try {
      return DateTime.now().difference(f.statSync().modified) <
          const Duration(seconds: 10);
    } catch (_) {
      return false;
    }
  }

  // Elect a coordinator. If a fresh coordinator already holds the
  // lock, hand our file over via a drop file and exit — but verify
  // the handoff: if the coordinator finished (lock gone) without
  // reading our drop file, take over as coordinator rather than
  // silently losing the file.
  var isCoordinator = false;
  for (var attempt = 0; attempt < 3 && !isCoordinator; attempt++) {
    try {
      lock.createSync(exclusive: true);
      isCoordinator = true;
    } catch (_) {
      if (!fresh(lock)) {
        // Stale lock from a crashed coordinator: clear it and retry.
        try {
          lock.deleteSync();
        } catch (_) {}
        continue;
      }
      final tag = p.basename(files[0]).split('').map((c) {
        return RegExp(r'[A-Za-z0-9]').hasMatch(c) ? c : '_';
      }).join();
      final drop = File(p.join(dir.path, '${pid}_$tag.txt'));
      try {
        drop.writeAsStringSync(files[0]);
      } catch (_) {
        return files; // cannot hand off; open our own window
      }
      if (lock.existsSync() || !drop.existsSync()) {
        exit(0); // coordinator is collecting, or already read our file
      }
      // Coordinator finished before reading our drop file: take over.
      try {
        drop.deleteSync();
      } catch (_) {}
    }
  }
  if (!isCoordinator) return files;

  // Clear leftovers from previous sessions.
  try {
    for (final e in dir.listSync()) {
      if (e.path != lock.path &&
          e.path.endsWith('.txt') &&
          !fresh(File(e.path))) {
        try {
          e.deleteSync();
        } catch (_) {}
      }
    }
  } catch (_) {}

  final all = List<String>.from(files);
  void drain() {
    try {
      for (final e in dir.listSync()) {
        if (e.path == lock.path || !e.path.endsWith('.txt')) continue;
        final f = File(e.path);
        if (!fresh(f)) continue;
        try {
          final content = f.readAsStringSync().trim();
          if (content.isNotEmpty &&
              File(content).existsSync() &&
              !all.contains(content)) {
            all.add(content);
          }
        } catch (_) {}
        try {
          f.deleteSync();
        } catch (_) {}
      }
    } catch (_) {}
  }

  final sw = Stopwatch()..start();
  var lastArrival = Duration.zero;
  while (true) {
    final before = all.length;
    drain();
    if (all.length > before) lastArrival = sw.elapsed;
    final elapsed = sw.elapsed;
    if (elapsed >= const Duration(seconds: 10)) break;
    if (elapsed >= const Duration(milliseconds: 900) &&
        elapsed - lastArrival >= const Duration(milliseconds: 700)) {
      break;
    }
    // Keep the lock fresh so late stragglers do not mistake a
    // long-running collection for a crashed coordinator.
    try {
      lock.setLastModifiedSync(DateTime.now());
    } catch (_) {}
    await Future.delayed(const Duration(milliseconds: 60));
  }
  drain(); // final sweep for anything dropped in the last poll gap
  try {
    lock.deleteSync();
  } catch (_) {}
  return all;
}


// Quick rename (right-click, no confirmation): photos/videos only,
// renamed in place with the deterministic date rules. Any other
// file type is never renamed silently — it opens the normal window
// instead (see main). Collisions get _1-style suffixes via the same
// resolve_batch as the window; a rename never overwrites.
Future<void> _quickRename(List<String> files) async {
  WidgetsFlutterBinding.ensureInitialized();
  // Same diagnostics log as the window (Settings toggle applies).
  void log(String s) => diag.log('quick rename: $s');

  try {
    final settings = await loadSettings();
    await _initDiagnostics(settings);
    final sw = Stopwatch()..start();
    log('startup v$appVersion on ${Platform.operatingSystem} '
        '${Platform.operatingSystemVersion}, ${files.length} file(s) '
        'via Explorer quick rename, '
        'arch=${archFromDartVersion(Platform.version)}, '
        'pid=$pid, elevated=unknown, hidden=true');
    final configJson = jsonEncode(settings.toJson());
    final items = files.map((f) => FileItem(File(f))).toList();
    // Date-only batch: propose a few at a time (local I/O).
    await runBounded(items, 4, (item) async {
      try {
        final result =
            await RustBridge.propose(item.file.path, configJson, 0);
        final kind = result['kind'] as String? ?? 'error';
        if (kind == 'date' &&
            (result['proposed'] as String? ?? '').isNotEmpty) {
          item.proposed = result['proposed'] as String;
          item.source = result['date_source'] as String? ?? '';
          item.proposeError = false;
        } else {
          item.proposed = item.stem;
          item.proposeError = true;
          log('left alone: ${item.baseName} (${result['error'] ?? kind})');
        }
      } catch (e) {
        item.proposed = item.stem;
        item.proposeError = true;
        log('left alone: ${item.baseName} ($e)');
      }
    });
    final rows = items.map((item) {
      final kind = kindForExt(item.ext);
      final isDate = kind == FileKind.photo || kind == FileKind.video;
      return {
        'path': item.file.path,
        'current_name': item.baseName,
        'ext': item.ext,
        'proposed': item.proposed,
        'ready': !item.proposeError && item.proposed.isNotEmpty,
        'error': item.proposeError,
        'date_source': isDate ? item.source : null,
      };
    }).toList();
    final resolved = RustBridge.resolveBatch(jsonEncode({
      'photo_collision_suffix': settings.collisionStyle,
      'rows': rows,
    }));
    final results = (resolved['results'] as List?) ?? [];
    var renamed = 0;
    for (var i = 0; i < items.length && i < results.length; i++) {
      final item = items[i];
      final r = results[i] as Map<String, dynamic>;
      if (r['status'] != 'ready') continue;
      final finalName = r['final_name'] as String? ?? '';
      if (finalName.isEmpty || finalName == item.baseName) continue;
      final target = p.join(p.dirname(item.file.path), finalName);
      if (File(target).existsSync()) {
        log('blocked, target exists: $finalName');
        continue;
      }
      try {
        await item.file.rename(target);
        renamed++;
        log('renamed: ${item.baseName} -> $finalName');
      } catch (e) {
        log('rename failed: ${item.baseName} ($e)');
      }
    }
    log('done: $renamed of ${items.length} renamed in ${sw.elapsedMilliseconds} ms');
  } catch (e) {
    log('failed: $e [${errorCodeOf(e)}]');
  }
  log('session end: reason=quick-rename');
  diag.flush();
}

Future<void> main(List<String> args) async {
  WidgetsFlutterBinding.ensureInitialized();
  _installCrashHandlers();
  await runZonedGuarded(() => _mainInner(args), (error, stack) {
    _reportCrash('uncaught zone error', error, stack);
  });
}

Future<void> _mainInner(List<String> args) async {
  // Right-click (and any shell launch) passes file paths as arguments.
  // Flutter desktop delivers them via main's args; fall back to
  // Platform.executableArguments as well, in case the engine route
  // differs. Flags are dropped, files are filtered here and in _addPaths.
  final initial = <String>{};
  for (final a in [...args, ...Platform.executableArguments]) {
    if (!a.startsWith('-')) initial.add(a);
  }
  var files =
      initial.where((f) => File(f).existsSync()).toList();
  final quickRename = [...args, ...Platform.executableArguments]
      .contains('--quick-rename');
  if (quickRename) {
    files = await _coordinateFiles(files,
        batchDir: 'FileNamerAI-quick-batch');
    // Media renames in place; anything else opens the window below
    // with those files loaded, so AI naming always gets a review.
    final media = <String>[];
    final rest = <String>[];
    for (final f in files) {
      final kind =
          kindForExt(p.extension(f).replaceFirst('.', '').toLowerCase());
      if (kind == FileKind.photo || kind == FileKind.video) {
        media.add(f);
      } else {
        rest.add(f);
      }
    }
    if (media.isNotEmpty) await _quickRename(media);
    if (rest.isNotEmpty) {
      // Non-media files from the verb open the window for review;
      // diag may not be initialised yet on this path, so this
      // only lands when quick rename already initialised it.
      diag.log('explorer verb: ${rest.length} non-media file(s) '
          'opened in the window for review');
      diag.flush();
    }
    if (rest.isEmpty) exit(0);
    files = rest;
  }
  if (Platform.isWindows) {
    // Coordinate first so straggler processes hand off their file
    // and exit before doing any other startup work; the coordinator
    // (or a solo launch) then repairs a wrong-model verb (v1.3.0 set
    // the wrong model) so the NEXT multi-select is Player, as egui
    // main() did on every launch.
    files = await _coordinateFiles(files);
    RustBridge.ensureMultiselect();
  }
  runApp(FileNamerApp(initialPaths: files));
}

ThemeData _blueCardTheme() {
  final scheme = ColorScheme.fromSeed(
    seedColor: accentCyan,
    brightness: Brightness.dark,
  ).copyWith(
    primary: accentCyan,
    secondary: accentPurple,
    surface: navyCard,
    onSurface: navyText,
    surfaceContainerLowest: navyBg,
    surfaceContainerLow: navySidebar,
    surfaceContainer: navyCard,
    surfaceContainerHigh: const Color(0xFF182238),
    outline: navyCardBorder,
    outlineVariant: navyCardBorder,
  );
  final inputBorder = OutlineInputBorder(
    borderRadius: BorderRadius.circular(10),
    borderSide: const BorderSide(color: navyCardBorder),
  );
  return ThemeData(
    colorScheme: scheme,
    useMaterial3: true,
    scaffoldBackgroundColor: navyBg,
    canvasColor: navyBg,
    visualDensity: VisualDensity.compact,
    appBarTheme: const AppBarTheme(
      toolbarHeight: 44,
      titleTextStyle: TextStyle(color: navyText, fontSize: 16, fontWeight: FontWeight.w600),
      backgroundColor: navySidebar,
      foregroundColor: navyText,
      elevation: 0,
      surfaceTintColor: Colors.transparent,
    ),
    tabBarTheme: TabBarThemeData(
      labelColor: Colors.white,
      unselectedLabelColor: navyMuted,
      indicator: BoxDecoration(
        color: const Color(0xFF4F63D2), // blue with a hint of purple
        borderRadius: BorderRadius.circular(999),
      ),
      indicatorSize: TabBarIndicatorSize.tab,
      labelStyle: const TextStyle(fontSize: 13, fontWeight: FontWeight.w600),
      unselectedLabelStyle: const TextStyle(fontSize: 13),
      dividerColor: Colors.transparent,
    ),
    cardTheme: CardThemeData(
      color: navyCard,
      elevation: 0,
      margin: EdgeInsets.zero,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(12),
        side: const BorderSide(color: navyCardBorder),
      ),
    ),
    switchTheme: SwitchThemeData(
      thumbColor: WidgetStateProperty.all(Colors.white),
      trackColor: WidgetStateProperty.resolveWith((states) =>
          states.contains(WidgetState.selected)
              ? accentCyan
              : const Color(0xFF2A3A55)),
      trackOutlineColor: WidgetStateProperty.resolveWith((states) =>
          states.contains(WidgetState.selected)
              ? accentCyan
              : navyCardBorder),
    ),
    elevatedButtonTheme: ElevatedButtonThemeData(
      style: ElevatedButton.styleFrom(
        backgroundColor: const Color(0xFF1D6FE0),
        foregroundColor: Colors.white,
        disabledBackgroundColor: const Color(0xFF0E1522),
        disabledForegroundColor: navyMuted,
        elevation: 0,
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 9),
        textStyle: const TextStyle(fontSize: 13, fontWeight: FontWeight.w600),
        minimumSize: const Size(0, 36),
        tapTargetSize: MaterialTapTargetSize.shrinkWrap,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(999),
          side: const BorderSide(color: navyCardBorder),
        ),
      ),
    ),
    textButtonTheme: TextButtonThemeData(
      style: TextButton.styleFrom(foregroundColor: accentCyan, padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8), textStyle: const TextStyle(fontSize: 13, fontWeight: FontWeight.w600), minimumSize: const Size(0, 36), tapTargetSize: MaterialTapTargetSize.shrinkWrap),
    ),
    dividerTheme: const DividerThemeData(color: navyCardBorder),
    inputDecorationTheme: InputDecorationTheme(
      filled: true,
      fillColor: navySidebar,
      isDense: true,
      contentPadding: const EdgeInsets.symmetric(horizontal: 12, vertical: 11),
      labelStyle: const TextStyle(color: navyMuted, fontSize: 13),
      floatingLabelStyle: const TextStyle(color: navyMuted, fontSize: 12),
      hintStyle: const TextStyle(color: navyMuted, fontSize: 13),
      border: inputBorder,
      enabledBorder: inputBorder,
      focusedBorder: OutlineInputBorder(
        borderRadius: BorderRadius.circular(10),
        borderSide: const BorderSide(color: accentPurple),
      ),
    ),
    dropdownMenuTheme: const DropdownMenuThemeData(
      menuStyle: MenuStyle(
        backgroundColor: WidgetStatePropertyAll(navyCard),
      ),
    ),
    expansionTileTheme: const ExpansionTileThemeData(
      iconColor: accentCyan,
      collapsedIconColor: navyMuted,
      textColor: navyText,
      collapsedTextColor: navyText,
      shape: Border(),
      collapsedShape: Border(),
    ),
    listTileTheme: const ListTileThemeData(
      textColor: navyText,
      iconColor: accentCyan,
      contentPadding: EdgeInsets.zero,
      dense: true,
      minVerticalPadding: 4,
      titleTextStyle: TextStyle(color: navyText, fontSize: 13.5),
      subtitleTextStyle: TextStyle(color: navyMuted, fontSize: 12.5, height: 1.35),
    ),
    dataTableTheme: DataTableThemeData(
      headingRowColor: WidgetStateProperty.all(navySidebar),
      headingTextStyle: const TextStyle(
          color: accentCyan, fontWeight: FontWeight.bold),
      dataTextStyle: const TextStyle(color: navyText),
      dividerThickness: 1,
    ),
    dialogTheme: DialogThemeData(
      backgroundColor: navyCard,
      shape:
          RoundedRectangleBorder(borderRadius: BorderRadius.circular(14)),
    ),
    progressIndicatorTheme:
        const ProgressIndicatorThemeData(color: accentCyan),
    textTheme: const TextTheme(
      bodyMedium: TextStyle(color: navyText, fontSize: 13.5, height: 1.4),
      bodySmall: TextStyle(color: navyMuted, fontSize: 12.5, height: 1.35),
      titleMedium: TextStyle(color: navyText, fontSize: 14, fontWeight: FontWeight.w600),
      titleSmall: TextStyle(color: navyText, fontSize: 13, fontWeight: FontWeight.w600),
    ),
  );
}

final ThemeData _appTheme = _blueCardTheme();

class FileNamerApp extends StatelessWidget {
  final List<String> initialPaths;
  const FileNamerApp({super.key, this.initialPaths = const []});

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'File Namer AI',
      theme: _appTheme,
      darkTheme: _appTheme,
      themeMode: ThemeMode.dark,
      home: HomePage(initialPaths: initialPaths),
    );
  }
}

class HomePage extends StatefulWidget {
  final List<String> initialPaths;
  const HomePage({super.key, this.initialPaths = const []});

  @override
  State<HomePage> createState() => _HomePageState();
}

class _HomePageState extends State<HomePage>
    with SingleTickerProviderStateMixin, WidgetsBindingObserver {
  Settings settings = Settings();
  final List<FileItem> items = [];
  bool processing = false;
  String log = 'Add files, then Propose Names.';
  bool _settingsLoaded = false;
  int _settingsVersion = 0;
  String ollamaStatus = 'Not checked';
  List<String> ollamaModels = [];
  String ollamaSetupLog = '';
  bool ollamaBusy = false;
  String settingsStatus = '';
  String updateStatus = 'Not checked';
  bool updateChecking = false;
  String? updateTag;
  String updateAssetUrl = '';
  String updateAssetName = '';
  int updateAssetSize = 0;
  String updateAssetDigest = '';
  String updateFingerprint = '';
  String updateNotes = '';
  bool updateIsPatch = false;
  bool updateDownloading = false;
  double updateProgress = 0;
  String? updateStage;
  String? updateManualPath;
  UpdateState _updateState = UpdateState();
  Timer? _updateTimer;
  Timer? _deferTimer;
  Timer? _settingsSaveTimer;
  int _updateFailures = 0;
  bool _manualPending = false;
  String _verifiedFingerprint = '';
  String _lastDeferReason = '';
  String _updateResult = 'not checked yet';
  String _lastLoggedResult = '';
  DateTime? _lastCheckAt;
  Duration? _rateLimitWait;
  String _changelogVersion = '';
  String _changelogNotes = '';
  String _changelogFingerprint = '';
  PendingUpdate? _pendingProof;
  DateTime? _lastLrDeferLogAt;
  String _lastLrDeferReason = '';
  String _lastLrSelectionKey = '';
  final _rng = Random();
  String menuStatus = 'Not checked';
  bool menuInstalled = false;
  int lastRenamed = 0;
  int lastFailed = 0;
  bool renameDone = false;
  late final TabController _tabs;
  final GlobalKey _shotKey = GlobalKey();
  final ScrollController _settingsScroll = ScrollController();
  bool _advancedExpanded = false;
  bool _capturing = false;
  String _shotStatus = '';
  String _diagStatus = '';
  final DateTime _sessionStart = DateTime.now();
  bool _sessionEndLogged = false;
  final UiStallWatchdog _stallWatchdog = UiStallWatchdog();
  bool _clockSkewLogged = false;

  /// UI freeze watchdog: Flutter frame timings; a frame
  /// stall over 2s logs once (repeats deduped for 60s), so
  /// a freeze leaves evidence without flooding the log.
  void _onFrameTimings(List<ui.FrameTiming> timings) {
    for (final t in timings) {
      if (_stallWatchdog.allow(t.totalSpan, DateTime.now())) {
        diag.log('ui freeze watchdog: frame stall '
            '${t.totalSpan.inMilliseconds}ms (>2000ms, '
            'build=${t.buildDuration.inMilliseconds}ms '
            'raster=${t.rasterDuration.inMilliseconds}ms); '
            'logged once, repeats deduped 60s');
        diag.flush();
      }
    }
  }

  /// Clock skew vs GitHub's Date header, checked on every
  /// update-check response: over 5 minutes logs one warning
  /// per session. Logging only — the update proceeds.
  void _logClockSkew(String? dateHeader) {
    if (_clockSkewLogged || dateHeader == null) return;
    try {
      final server = HttpDate.parse(dateHeader);
      final skew =
          clockSkewSeconds(DateTime.now().toUtc(), server);
      if (clockSkewWarns(skew)) {
        _clockSkewLogged = true;
        diag.log('clock skew warning: local clock differs '
            'from GitHub Date by ${skew}s (>300s); logging '
            'only, update continues');
        diag.flush();
      }
    } catch (_) {}
  }

  /// Free disk space before an update download, on the
  /// update-cache volume (and the install volume when it
  /// differs). Warns when it looks insufficient for the
  /// download/staging/backup/install; logging only — the
  /// download's own failure handling still decides.
  void _logFreeDiskBeforeUpdate(int assetSizeBytes) {
    try {
      final needed = updateDiskNeededBytes(assetSizeBytes);
      final cache = updateCacheDir();
      try {
        cache.createSync(recursive: true);
      } catch (_) {}
      final freeCache = RustBridge.freeDiskBytes(cache.path);
      final installDir = p.dirname(Platform.resolvedExecutable);
      final sameVolume = Platform.isWindows
          ? cache.path.toLowerCase().startsWith(
              installDir.substring(0, 2).toLowerCase())
          : true;
      final freeInstall =
          sameVolume ? null : RustBridge.freeDiskBytes(installDir);
      String fmt(int? v) => v == null
          ? 'unknown'
          : '${(v / (1024 * 1024)).toStringAsFixed(0)}MiB';
      final insufficient =
          (freeCache != null && !diskSpaceSufficient(freeCache, needed)) ||
              (freeInstall != null &&
                  !diskSpaceSufficient(freeInstall, needed));
      diag.log('update pre-check: free disk cache=${fmt(freeCache)}'
          '${sameVolume ? '' : ' install=${fmt(freeInstall)}'} '
          'needed~=${fmt(needed)} '
          'asset=${fmt(assetSizeBytes)}'
          '${insufficient ? ' WARNING insufficient free disk space for update; logging only, update continues' : ''}');
      diag.flush();
    } catch (_) {}
  }

  /// One session-end line with reason + duration, whichever
  /// exit path fires first (dispose, detached, update exit).
  void _logSessionEnd(String reason) {
    if (_sessionEndLogged) return;
    _sessionEndLogged = true;
    diag.log('session end: reason=$reason '
        'duration=${DateTime.now().difference(_sessionStart).inSeconds}s');
    diag.flush();
  }

  // The banner reports an update in flight (downloading /
  // restart-deferred / manual fallback); there is no Dismiss —
  // updates install themselves, only the post-update changelog
  // toast is dismissible.
  bool get _updateBannerVisible =>
      updateTag != null &&
      (updateDownloading || updateStage != null || updateManualPath != null);

  bool get _changelogVisible =>
      _changelogVersion.isNotEmpty &&
      _changelogFingerprint != _updateState.dismissedChangelogFingerprint;

  String _lastDisplayLog = '';
  DateTime _lastDisplayLogAt = DateTime.fromMillisecondsSinceEpoch(0);

  // Display/DPI snapshot for the log: logical size, physical
  // size, device pixel ratio. Throttled and change-only, so a
  // window drag does not flood the log.
  void _logDisplay(String why) {
    try {
      final view = ui.PlatformDispatcher.instance.views.first;
      final logical = view.physicalSize / view.devicePixelRatio;
      final line = 'display ($why): '
          '${logical.width.round()}x${logical.height.round()} logical, '
          '${view.physicalSize.width.round()}x'
          '${view.physicalSize.height.round()} physical, '
          'dpr ${view.devicePixelRatio.toStringAsFixed(2)}';
      final now = DateTime.now();
      if (line == _lastDisplayLog ||
          now.difference(_lastDisplayLogAt) <
              const Duration(seconds: 5)) {
        return;
      }
      _lastDisplayLog = line;
      _lastDisplayLogAt = now;
      diag.log(line);
    } catch (_) {}
  }

  @override
  void didChangeMetrics() => _logDisplay('metrics changed');

  DateTime? _lifecycleAwaySince;

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed &&
        _lifecycleAwaySince != null) {
      diag.log('lifecycle: resumed after '
          '${DateTime.now().difference(_lifecycleAwaySince!).inSeconds}s away');
      _lifecycleAwaySince = null;
    } else {
      diag.log('lifecycle: ${state.name}');
      if (state != AppLifecycleState.resumed) {
        _lifecycleAwaySince ??= DateTime.now();
      }
    }
    diag.flush();
    if (state == AppLifecycleState.resumed) {
      _logDisplay('resumed');
      // Timers can stall while hidden/asleep: check now if
      // the last attempt is old.
      final last = _lastCheckAttemptAt;
      if (last != null &&
          DateTime.now().difference(last) >
              const Duration(minutes: 15)) {
        diag.log('update check: resumed with stale check '
            '(last attempt ${ageLabel(last, DateTime.now())} ago), checking now');
        diag.flush();
        _checkUpdates(trigger: 'resumed');
      }
    }
    if (state == AppLifecycleState.detached) {
      _logSessionEnd('lifecycle-detached');
    }
  }

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    SchedulerBinding.instance.addTimingsCallback(_onFrameTimings);
    _tabs = TabController(length: 2, vsync: this);
    _tabs.addListener(
        () => _onTabChanged(const ['Rename', 'Settings']));
    loadSettings().then((s) async {
      await _initDiagnostics(s);
      diag.log('startup v$appVersion on ${Platform.operatingSystem} '
          '${Platform.operatingSystemVersion}, '
          'exe ${p.basename(Platform.resolvedExecutable)}, '
          'locale ${Platform.localeName}, '
          '${Platform.numberOfProcessors} cpu(s), '
          'rust core ${() { try { return RustBridge.version(); } catch (_) { return 'not loaded'; } }()}, '
          'gpu=not-exposed-by-flutter, '
          'arch=${archFromDartVersion(Platform.version)}, '
          'pid=$pid, elevated=unknown, hidden=false, '
          '${widget.initialPaths.length} file(s) passed in');
      _logDisplay('startup');
      diag.flush();
      _lastTabLogged = 0;
      _logNav('Rename');
      if (!mounted) return;
      setState(() {
        settings = s;
        _settingsLoaded = true;
      });
      // Reconcile any pending update first (landed / crashed /
      // failed — may roll back and exit), then the on-opening
      // check; periodic checks follow while open.
      _updateState = await loadUpdateState();
      // Startup state: update fingerprint/patch status,
      // persistence, and Defender-relevant presence checks,
      // so a quarantined exe/helper/shortcut is visible in
      // the log instead of failing silently later. This app
      // registers no autostart (no Run key, no Startup
      // shortcut); the Explorer verb is its only persistence.
      try {
        final exeDir = p.dirname(Platform.resolvedExecutable);
        final helperPresent = await File(
                p.join(exeDir, 'fna_update_helper.exe'))
            .exists();
        var shortcuts = '';
        if (Platform.isWindows) {
          final appdata =
              Platform.environment['APPDATA'] ?? '';
          final profile =
              Platform.environment['USERPROFILE'] ?? '';
          final startMenu = await File(p.join(appdata,
                  'Microsoft', 'Windows', 'Start Menu',
                  'Programs', 'File Namer AI',
                  'File Namer AI.lnk'))
              .exists();
          final desktop = await File(p.join(
                  profile, 'Desktop', 'File Namer AI.lnk'))
              .exists();
          shortcuts = ' start_menu_shortcut=$startMenu'
              ' desktop_shortcut=$desktop';
          if (!helperPresent) {
            diag.log('defender-relevant: update helper exe '
                'missing beside the app (quarantine-suspected '
                'if it was installed); automatic install will '
                'fall back to the manual installer');
            _exportDiagnosticsToDownloads(
                'update helper exe missing (quarantine-suspected)');
          }
        }
        diag.log('startup state: installed_fp='
            '${shortFingerprint(_updateState.installedFingerprint)} '
            'last_check_tag=${_updateState.lastCatalogTag} '
            'autostart=none (no Run key, no Startup shortcut) '
            'persistence=explorer-verb-only '
            'exe_present=true helper_present=$helperPresent'
            '$shortcuts'
            '${_supportMigratedFrom.isEmpty ? '' : ' support_migrated_from=com.example/$_supportMigratedFrom'}');
        diag.flush();
      } catch (_) {}
      await _reconcilePendingUpdate();
      if (!mounted) return;
      setState(() {
        _changelogVersion = _updateState.changelogVersion;
        _changelogNotes = _updateState.changelogNotes;
        _changelogFingerprint = _updateState.changelogFingerprint;
      });
      _checkUpdates(fresh: true, trigger: 'opening');
      _startHeartbeat();
      // First-launch proof: the window is up and settings
      // loaded, so this build works. Arm the changelog toast,
      // drop the rollback backup, clear the pending record.
      WidgetsBinding.instance.addPostFrameCallback((_) {
        _proveFirstLaunch();
      });
      if (widget.initialPaths.isNotEmpty) {
        final added = await _addPaths(widget.initialPaths);
        await _proposeItems(added);
      }
    });
    if (Platform.isWindows) _checkMenu();
  }

  // Debounced: text fields call this per keystroke; one write
  // 400 ms after typing stops instead of one per character.
  Future<void> _save() async {
    _settingsSaveTimer?.cancel();
    _settingsSaveTimer =
        Timer(const Duration(milliseconds: 400), () => saveSettings(settings));
  }

  Future<void> _flushSettings() async {
    _settingsSaveTimer?.cancel();
    await saveSettings(settings);
  }

  /// Reconcile a pending update against the build actually
  /// running. Landed = helper promoted the marker, or (manual
  /// installer) the pending version is the running version.
  /// Landed + no prior attempt: count the attempt and proof in
  /// _proveFirstLaunch. Landed + attempt already counted: the
  /// new build crashed before proof — roll back to the kept
  /// backup, block that build from auto-reinstalling, exit.
  /// Not landed: count the failure (auto-blocked after two).
  Future<void> _reconcilePendingUpdate() async {
    // Fold the Windows GUI helper's log into diagnostics, so
    // its pid/mode/proof lines survive the relaunch.
    try {
      for (final name in [
        'filenamer-update-helper.log',
        'filenamer-rollback.log',
      ]) {
        var helperLog =
            File(p.join(updateCacheDir().path, name));
        if (!await helperLog.exists()) {
          // Legacy temp location from before the cache move.
          helperLog =
              File(p.join(Directory.systemTemp.path, name));
        }
        if (!await helperLog.exists()) continue;
        final lines =
            (await helperLog.readAsString()).trim().split('\n');
        for (final line in lines.length > 20
            ? lines.sublist(lines.length - 20)
            : lines) {
          if (line.trim().isNotEmpty) diag.log('update $line');
        }
        await helperLog.delete();
      }
    } catch (_) {}
    final pending = await loadPendingUpdate();
    if (pending == null || pending.fingerprint.isEmpty) return;
    var outcome = UpdateOutcome.unknown;
    var outcomeText = '';
    try {
      final outcomeFile = await _outcomeMarkerFile();
      if (await outcomeFile.exists()) {
        outcomeText = (await outcomeFile.readAsString()).trim();
        outcome = parseUpdateOutcome(outcomeText);
      }
    } catch (_) {}
    var markerFp = '';
    try {
      final marker = await _installedMarkerFile();
      if (await marker.exists()) {
        markerFp = (await marker.readAsString()).trim();
      }
    } catch (_) {}
    final landed = outcome == UpdateOutcome.landed ||
        markerFp == pending.fingerprint ||
        (markerFp.isEmpty &&
            updateVersionSame(pending.version, appVersion) &&
            pending.fingerprint.startsWith(
                '${expectedUpdateAssetName(appVersion, Platform.isMacOS)}|') &&
            _updateState.installedFingerprint != pending.fingerprint &&
            pending.attempts > 0);
    // A manual-installer landing has attempts == 0 and no
    // marker; version equality alone cannot tell it from a
    // same-version patch that never landed, so only the
    // marker (or a counted attempt) proves a patch. A newer
    // version running proves itself.
    final landedNewer = markerFp.isEmpty &&
        pending.attempts == 0 &&
        updateVersionSame(pending.version, appVersion) &&
        _updateState.installedFingerprint.isNotEmpty &&
        !_updateState.installedFingerprint.startsWith(
            '${expectedUpdateAssetName(appVersion, Platform.isMacOS)}|');
    if (landed || landedNewer) {
      if (firstLaunchDecision(pending.attempts) ==
          FirstLaunchDecision.rollback) {
        diag.log('update: v${pending.version} crashed on first '
            'launch; rolling back');
        diag.flush();
        _updateState.dismissedFingerprint = pending.fingerprint;
        _updateState.failedFingerprint = pending.fingerprint;
        _updateState.failedCount = 2;
        _updateState.failedAtMs =
            DateTime.now().millisecondsSinceEpoch;
        await saveUpdateState(_updateState);
        await clearPendingUpdate();
        try {
          final marker = await _installedMarkerFile();
          if (await marker.exists()) await marker.delete();
        } catch (_) {}
        await _rollbackPending(pending);
        return; // _rollbackPending exits on success
      }
      pending.attempts++;
      await savePendingUpdate(pending);
      _pendingProof = pending;
      diag.log('update: first launch of v${pending.version} '
          'after update; proof pending');
      diag.flush();
      return;
    }
    // Not landed. Count only a real failure: the helper ran
    // and reported failed. No outcome (helper never ran,
    // manual installer never completed, proof inconclusive)
    // counts nothing — the update is offered again without
    // marching toward the auto-block.
    if (outcome == UpdateOutcome.failed) {
      diag.log('update: v${pending.version} did not land '
          '($outcomeText); counting the failure');
      _exportDiagnosticsToDownloads(
          'update v${pending.version} did not land');
      final record = failedUpdateAfterOutcome(
        outcome: outcome,
        pendingFingerprint: pending.fingerprint,
        failedFingerprint: _updateState.failedFingerprint,
        failedCount: _updateState.failedCount,
        failedAtMs: _updateState.failedAtMs,
        nowMs: DateTime.now().millisecondsSinceEpoch,
      );
      _updateState.failedFingerprint = record.fingerprint;
      _updateState.failedCount = record.count;
      _updateState.failedAtMs = record.failedAtMs;
      await saveUpdateState(_updateState);
    } else {
      diag.log('update: v${pending.version} pending with no '
          'helper outcome; not counted as a failure, '
          'offering again');
    }
    diag.flush();
    await clearPendingUpdate();
    try {
      final marker = await _installedMarkerFile();
      if (await marker.exists()) await marker.delete();
    } catch (_) {}
  }

  Future<void> _proveFirstLaunch() async {
    final pending = _pendingProof;
    if (pending == null) return;
    _pendingProof = null;
    _updateState.installedFingerprint = pending.fingerprint;
    if (_updateState.dismissedFingerprint == pending.fingerprint) {
      _updateState.dismissedFingerprint = '';
    }
    // Proven success clears the failure record whatever
    // fingerprint it named — a landed build is never still
    // auto-blocked by an earlier build's failures.
    _updateState.failedFingerprint = '';
    _updateState.failedCount = 0;
    _updateState.failedAtMs = 0;
    _updateState.changelogVersion = pending.version;
    _updateState.changelogNotes = pending.notes;
    _updateState.changelogFingerprint = pending.fingerprint;
    await saveUpdateState(_updateState);
    await clearPendingUpdate();
    try {
      final marker = await _installedMarkerFile();
      if (await marker.exists()) await marker.delete();
    } catch (_) {}
    // Proven: the rollback backup has done its job.
    try {
      if (pending.backupPath.isNotEmpty) {
        final backup = Directory(pending.backupPath);
        if (await backup.exists()) await backup.delete(recursive: true);
      }
    } catch (_) {}
    diag.log('update: v${pending.version} proven on first launch');
    diag.flush();
    if (mounted) {
      setState(() {
        _changelogVersion = pending.version;
        _changelogNotes = pending.notes;
        _changelogFingerprint = pending.fingerprint;
        _updateResult = 'updated to v${pending.version}';
      });
    }
  }

  /// Spawn the Windows GUI update helper (no console at all)
  /// from its update-cache copy under its real name, so the
  /// installer can overwrite the install folder. Returns its pid, or null when the helper
  /// exe is not present (a build from before it shipped, or a
  /// partial install) — the caller then falls back to the
  /// manual installer / keeps running. There is no batch-file
  /// update helper anymore.
  Future<int?> _spawnUpdateHelper(Map<String, dynamic> job) async {
    final helperSrc = File(p.join(
        p.dirname(Platform.resolvedExecutable), 'fna_update_helper.exe'));
    if (!await helperSrc.exists()) return null;
    final cache = updateCacheDir();
    await cache.create(recursive: true);
    final helperCopy =
        File(p.join(cache.path, 'fna_update_helper.exe'));
    await helperSrc.copy(helperCopy.path);
    final jobFile = File(
        p.join(cache.path, 'filenamer-update-job.json'));
    job['log'] =
        p.join(cache.path, 'filenamer-update-helper.log');
    diag.log('update cache: helper ${_cacheLabel(helperCopy.path)} '
        'job ${_cacheLabel(jobFile.path)} '
        'log ${_cacheLabel(job['log'] as String)}');
    await jobFile.writeAsString(jsonEncode(job));
    final helperPid =
        RustBridge.spawnHiddenExe(helperCopy.path, [jobFile.path]);
    _logSpawn(
        pid: helperPid,
        exe: helperCopy.path,
        args: [jobFile.path],
        flags: 'CREATE_NO_WINDOW|DETACHED_PROCESS(0x08000008)',
        context: 'update-helper-${job['mode']}');
    return helperPid;
  }

  /// Spawn the rollback helper for a crashed first launch and
  /// exit; the helper restores the backup and relaunches the
  /// old build. If the helper cannot spawn, keep running the
  /// new build rather than stranding the user with nothing.
  Future<void> _rollbackPending(PendingUpdate pending) async {
    try {
      await _flushSettings();
      if (Platform.isMacOS) {
        final bundle = macBundleFromExe(Platform.resolvedExecutable);
        if (bundle == null || pending.backupPath.isEmpty) return;
        final helper = File(p.join(Directory.systemTemp.path,
            'filenamer-rollback-helper.sh'));
        await helper.writeAsString(macRollbackHelperScript);
        try {
          await _runLogged('chmod', ['755', helper.path],
              context: 'update-rollback-helper-chmod');
        } catch (_) {}
        final shArgs = [
          helper.path,
          '$pid',
          bundle,
          pending.backupPath,
          p.join(Directory.systemTemp.path, 'filenamer-rollback.log'),
        ];
        final proc = await Process.start('/bin/sh', shArgs,
            mode: ProcessStartMode.detached);
        _logSpawn(
            pid: proc.pid,
            exe: '/bin/sh',
            args: shArgs,
            flags: 'detached',
            context: 'update-rollback-helper');
        diag.flush();
        exit(0);
      } else {
        final exePath = Platform.resolvedExecutable;
        final helperPid = await _spawnUpdateHelper(
            windowsRollbackHelperJob(
          pid: pid,
          installDir: p.dirname(exePath),
          exePath: exePath,
          backupDir: pending.backupPath,
        ));
        if (helperPid == null) {
          diag.log('update rollback: helper exe missing, '
              'keeping the new build running');
          diag.flush();
          return;
        }
        diag.log('update rollback: helper spawned pid=$helperPid '
            'mode=create_no_window|detached exe=fna_update_helper.exe');
        diag.flush();
        exit(0);
      }
    } catch (e) {
      diag.log('update rollback failed to spawn: $e [${errorCodeOf(e)}]');
      diag.flush();
    }
  }

  Future<void> _resetSettings() async {
    _logAction('reset-settings', 'hit');
    setState(() {
      settings = Settings();
      _settingsVersion++;
    });
    diag.setEnabled(settings.diagnosticsLogging);
    diag.log('settings reset to defaults');
    await _save();
    _setLog('Settings reset to defaults.');
  }

  Future<void> _checkOllama() async {
    _logAction('check-ollama', 'hit');
    setState(() {
      ollamaBusy = true;
      ollamaStatus = 'Checking…';
    });
    final sw = Stopwatch()..start();
    try {
      final models = await RustBridge.checkModels(settings.ollamaUrl);
      diag.log('ollama check ok in ${sw.elapsedMilliseconds} ms: '
          '${models.length} model(s) installed '
          '(${models.join(', ')}); configured model '
          '${settings.model}, vision ${settings.visionModel}');
      diag.flush();
      setState(() {
        ollamaModels = models;
        ollamaStatus = 'Ollama running — ${models.length} model(s) installed';
        ollamaSetupLog = '';
      });
    } catch (e) {
      diag.log('ollama check failed after ${sw.elapsedMilliseconds} ms: $e');
      diag.flush();
      setState(() {
        ollamaStatus = 'Ollama not running / not installed';
        ollamaModels = [];
      });
    }
    setState(() => ollamaBusy = false);
  }

  /// Open a URL in the browser. Windows goes through the
  /// Rust core's ShellExecuteW — no shell/rundll child, and
  /// a query string's & cannot split a command anyway.
  Future<void> _openUrl(String url) async {
    try {
      if (Platform.isWindows) {
        final ok = RustBridge.openUrl(url);
        diag.log('spawn app=FileNamerAI exe=shell32-ShellExecute '
            'args=${sanitizeSpawnArgs([url])} '
            'flags=SW_SHOWNORMAL parent_context=open-url ok=$ok');
        if (!ok) {
          diag.log('defender-relevant: browser open refused '
              '(block suspected)');
        }
        return;
      }
      final exe = Platform.isMacOS ? 'open' : 'xdg-open';
      final proc = await Process.start(exe, [url]);
      _logSpawn(
          pid: proc.pid,
          exe: exe,
          args: [url],
          flags: 'n/a(open)',
          context: 'open-url');
    } catch (e) {
      diag.log('open url failed: $e [${errorCodeOf(e)}] '
          '[${classifySpawnError(e)}]');
    }
  }

  Future<void> _openOllamaSite() => _openUrl('https://ollama.com');

  Future<void> _downloadOllama() async {
    if (!Platform.isWindows) {
      await _openOllamaSite();
      return;
    }
    setState(() {
      ollamaBusy = true;
      ollamaSetupLog = 'Downloading Ollama installer…';
    });
    try {
      final path = await RustBridge.downloadOllamaInstaller();
      diag.log('ollama installer downloaded, launching');
      diag.flush();
      final proc =
          await Process.start(path, [], mode: ProcessStartMode.detached);
      _logSpawn(
          pid: proc.pid,
          exe: path,
          args: const [],
          flags: 'DETACHED_PROCESS(0x8,gui)',
          context: 'ollama-installer');
      setState(() => ollamaSetupLog =
          'Ollama installer launched — complete its steps, then come back and Check again.');
    } catch (e) {
      diag.log('ollama installer download failed: $e');
      diag.flush();
      setState(() => ollamaSetupLog = 'Download failed: $e');
    }
    setState(() => ollamaBusy = false);
  }

  Future<void> _pullModel(String model) async {
    setState(() {
      ollamaBusy = true;
      ollamaSetupLog = 'Pulling $model…';
    });
    final sw = Stopwatch()..start();
    try {
      await RustBridge.pullModel(settings.ollamaUrl, model);
      diag.log('ollama pull ok: model $model in '
          '${(sw.elapsedMilliseconds / 1000).toStringAsFixed(1)} s');
      diag.flush();
      setState(() => ollamaSetupLog = 'Pulled $model.');
      await _checkOllama();
    } catch (e) {
      diag.log('ollama pull failed: model $model after ${sw.elapsedMilliseconds} ms ($e)');
      diag.flush();
      setState(() => ollamaSetupLog = 'Pull failed: $e');
    }
    setState(() => ollamaBusy = false);
  }

  Future<void> _downloadMissingModels() async {
    await _checkOllama();
    for (final m in [settings.model, settings.visionModel]) {
      if (!ollamaModels.any((n) => n == m || n.startsWith('$m:'))) {
        await _pullModel(m);
      }
    }
    await _checkOllama();
  }

  void _setLog(String s) {
    if (mounted) setState(() => log = s);
  }

  Future<List<FileItem>> _addPaths(List<String> paths) async {
    final added = <FileItem>[];
    // Set lookup + parallel existence checks: a big drop was
    // O(n^2) comparisons behind n sequential stats.
    final known = items.map((it) => it.file.path).toSet();
    final exists = await Future.wait(paths.map((p) => File(p).exists()));
    for (var i = 0; i < paths.length; i++) {
      if (!exists[i] || !known.add(paths[i])) continue;
      final item = FileItem(File(paths[i]));
      items.add(item);
      added.add(item);
    }
    setState(() {});
    diag.log('files added: ${added.length} of ${paths.length} '
        '(${paths.length - added.length} duplicate/missing), '
        '${items.length} in list');
    _setLog(added.isNotEmpty ? 'Added ${added.length} file(s).' : 'No new files added.');
    return added;
  }

  Future<void> _pickFiles() async {
    _logAction('add-files', 'hit');
    final result = await FilePicker.platform.pickFiles(allowMultiple: true);
    if (result == null) return;
    final added = await _addPaths(result.paths.whereType<String>().toList());
    await _proposeItems(added);
  }

  Future<void> _proposeOne(FileItem item, {bool reroll = false}) async {
    // Naming, extraction, and Ollama behaviour come from the Rust core
    // (rust/src/lib.rs, extracted from the egui app) via FFI — not
    // from Dart logic. That is what makes file Created time, PDF/Office
    // extraction, and AI OCR for image-only PDFs work exactly like egui.
    final sw = Stopwatch()..start();
    try {
      item.status = 'Proposing…';
      if (mounted) setState(() {});
      final configJson = jsonEncode(settings.toJson());
      final result = await RustBridge.propose(
          item.file.path, configJson, reroll ? 1 : 0);
      final kind = result['kind'] as String? ?? 'error';
      if (kind == 'date') {
        item.proposed = result['proposed'] as String? ?? '';
        item.source = result['date_source'] as String? ?? '';
        item.status = 'Date-based (${item.source})';
        item.proposeError = false;
      } else if (kind == 'document') {
        item.proposed = result['proposed'] as String? ?? '';
        diag.log('ollama naming ok: model ${settings.model}, '
            '${item.baseName}${reroll ? ' (re-roll)' : ''} in '
            '${sw.elapsedMilliseconds} ms');
        item.status = reroll ? 'Re-rolled' : 'AI named';
        item.source = item.status;
        item.proposeError = false;
      } else {
        item.proposed = item.stem;
        diag.log('propose failed: ${item.baseName} '
            '(${(result['error'] as String?) ?? kind}) after '
            '${sw.elapsedMilliseconds} ms');
        item.status = (result['error'] as String?) ?? 'Naming failed';
        item.source = '';
        item.proposeError = true;
      }
    } catch (e) {
      item.proposed = item.stem;
      diag.log('propose failed: ${item.baseName} ($e) after '
          '${sw.elapsedMilliseconds} ms');
      item.status = 'Error: $e';
      item.source = '';
      item.proposeError = true;
    }
    item.finalName = item.proposed +
        (item.ext.isEmpty ? '' : '.${item.ext}');
  }

  Future<void> _proposeItems(List<FileItem> toPropose) async {
    if (toPropose.isEmpty) return;
    final batchSw = Stopwatch()..start();
    setState(() {
      processing = true;
      renameDone = false;
    });
    // Photos/videos are local date work — a few at a time.
    // Documents pipeline two deep into the local Ollama model
    // (see documentConcurrency in batch.dart): while one file
    // is being named, the next is already being read/extracted
    // and queued, instead of Ollama idling between files. The
    // two groups also run together, so a mixed drop does not
    // wait for the photos before starting on the documents.
    // Every proposal lands on its own FileItem (see
    // _proposeOne), so finishing out of order cannot put one
    // file's name on another; collision resolution below
    // still waits for all of them and runs in list order.
    final dateItems = <FileItem>[];
    final otherItems = <FileItem>[];
    for (final i in toPropose) {
      final kind = kindForExt(i.ext);
      if (kind == FileKind.photo || kind == FileKind.video) {
        dateItems.add(i);
      } else {
        otherItems.add(i);
      }
    }
    if (otherItems.length > 1) {
      diag.log('document pipeline: ${otherItems.length} file(s), '
          '$documentConcurrency at a time');
    }
    final dateRun = runBounded(dateItems, 4, (item) => _proposeOne(item));
    final documentRun = runBoundedWithBackoff(
      otherItems,
      documentConcurrency,
      (item) async {
        await _proposeOne(item);
        if (!item.proposeError) return TaskOutcome.success;
        // Only a struggling server pauses the pipeline; a
        // per-file failure (guard rejection, Ollama not
        // running, ...) keeps the old no-pause behaviour.
        return isOverloadError(item.status)
            ? TaskOutcome.overload
            : TaskOutcome.failure;
      },
    );
    await dateRun;
    final documentStats = await documentRun;
    await _resolveBatch();
    setState(() => processing = false);
    // egui batch footer counts: to rename / already named / errors.
    // A batch where every file is already correct must say so plainly
    // instead of inviting a Rename All that would rename nothing.
    final toRename = items
        .where((i) =>
            !i.alreadyCorrect &&
            i.finalName.isNotEmpty &&
            i.finalName != i.baseName)
        .length;
    final alreadyNamed = items.where((i) => i.alreadyCorrect).length;
    final errors = items.where((i) => i.proposeError).length;
    diag.log('propose batch: ${toPropose.length} proposed '
        '(${dateItems.length} date, ${otherItems.length} document'
        '${otherItems.isEmpty ? '' : ' at $documentConcurrency at a time, max ${documentStats.maxInFlight} in flight'}'
        '${documentStats.backoffs > 0 ? ', ${documentStats.backoffs} overload backoff(s)' : ''}) '
        'in ${batchSw.elapsedMilliseconds} ms; ${items.length} '
        'file(s) in list, $toRename to rename, $alreadyNamed '
        'already named, $errors error(s)');
    diag.flush();
    if (toRename == 0 && alreadyNamed > 0 && errors == 0) {
      _setLog(
          'No renames needed — all $alreadyNamed file(s) already correctly named.');
    } else {
      _setLog(
          '$toRename to rename • $alreadyNamed already named • $errors errors. Edit Final Name, then Rename All.');
    }
  }

  Future<void> _proposeAll() async {
    _logAction('propose-all', 'hit');
    if (items.isEmpty) {
      _setLog('No files to name.');
      return;
    }
    await _proposeItems(List<FileItem>.from(items));
  }

  Future<void> _resolveBatch() async {
    // Already-correct detection + collisions, via the Rust core
    // (egui resolve_batch): date rows use the advanced collision style,
    // document rows keep "_1", already-correct names are left alone.
    try {
      final rows = items.map((item) {
        final kind = kindForExt(item.ext);
        final isDate = kind == FileKind.photo || kind == FileKind.video;
        return {
          'path': item.file.path,
          'current_name': item.baseName,
          'ext': item.ext,
          'proposed': item.proposed,
          'ready': !item.proposeError && item.proposed.isNotEmpty,
          'error': item.proposeError,
          'date_source': isDate ? item.source : null,
        };
      }).toList();
      final resolved = RustBridge.resolveBatch(jsonEncode({
        'photo_collision_suffix': settings.collisionStyle,
        'rows': rows,
      }));
      final results = (resolved['results'] as List?) ?? [];
      for (var i = 0; i < items.length && i < results.length; i++) {
        final item = items[i];
        final r = results[i] as Map<String, dynamic>;
        final status = r['status'] as String? ?? 'ready';
        if (status == 'noop') {
          item.alreadyCorrect = true;
          item.finalName = item.baseName;
          item.status = 'Already correct — left alone';
        } else if (status == 'ready') {
          item.alreadyCorrect = false;
          item.finalName = r['final_name'] as String? ?? item.finalName;
        } else if (status == 'error') {
          item.alreadyCorrect = false;
          item.finalName = item.baseName;
        }
      }
    } catch (e) {
      diag.log('collision resolution failed: $e');
      diag.flush();
      _setLog('Collision resolution failed ($e) — final names are the proposed names.');
    }
  }

  Future<void> _renameSingle(FileItem item) async {
    if (item.alreadyCorrect) {
      _setLog('Already correct — left alone.');
      return;
    }
    if (item.finalName.isEmpty || item.finalName == item.baseName) {
      _setLog('Nothing to rename.');
      return;
    }
    setState(() => processing = true);
    try {
      final target = p.join(p.dirname(item.file.path), item.finalName);
      // Never rename over an existing file: a rename must fail, not
      // delete the file already at the target.
      if (await File(target).exists() &&
          p.normalize(target).toLowerCase() !=
              p.normalize(item.file.path).toLowerCase()) {
        item.status = 'Rename blocked: ${item.finalName} already exists.';
        setState(() {
          lastRenamed = 0;
          lastFailed = 1;
          renameDone = true;
        });
        diag.log('rename blocked, target exists: ${item.baseName} '
            '-> ${item.finalName}');
        diag.flush();
        _setLog('Rename blocked: ${item.finalName} already exists.');
        setState(() => processing = false);
        return;
      }
      await item.file.rename(target);
      diag.log('renamed: ${item.baseName} -> ${item.finalName}');
      diag.flush();
      item.status = 'Renamed to ${item.finalName}';
      setState(() {
        lastRenamed = 1;
        lastFailed = 0;
        renameDone = true;
      });
      _setLog('Done: 1 renamed • 0 failed.');
    } catch (e) {
      diag.log('rename failed: ${item.baseName} ($e) [${errorCodeOf(e)}]');
      diag.flush();
      item.status = 'Rename failed: $e';
      setState(() {
        lastRenamed = 0;
        lastFailed = 1;
        renameDone = true;
      });
      _setLog('Done: 0 renamed • 1 failed.');
    }
    setState(() => processing = false);
  }

  Future<void> _renameAll() async {
    _logAction('rename-all', 'hit');
    final sw = Stopwatch()..start();
    var renamed = 0;
    var failed = 0;
    var blockedExists = 0;
    var blockedDuplicate = 0;
    var ioFailed = 0;
    var skipped = 0;
    setState(() {
      processing = true;
      renameDone = false;
    });
    // Last-resort guard (2026-11-12): a rename must never delete a
    // file. Collision resolution is supposed to prevent identical
    // final names, but in v1.4.5 two files sharing a timestamp got
    // the same final name and the second rename overwrote the first.
    // So check the actual targets before renaming anything: two items
    // aiming at the same target are blocked, and a target that already
    // exists on disk (even if another batch item is about to vacate
    // it — loop order must not decide which file survives) is blocked.
    // Blocked items are left alone with a clear status; the rest of
    // the batch still renames.
    final toRename = <FileItem>[];
    for (final item in items) {
      if (item.alreadyCorrect) {
        skipped++;
        continue;
      }
      if (item.finalName.isEmpty || item.finalName == item.baseName) {
        skipped++;
        continue;
      }
      toRename.add(item);
    }
    final targetOf = <FileItem, String>{};
    final byTarget = <String, List<FileItem>>{};
    for (final item in toRename) {
      final target = p.join(p.dirname(item.file.path), item.finalName);
      targetOf[item] = target;
      byTarget.putIfAbsent(target.toLowerCase(), () => []).add(item);
    }
    final blocked = <FileItem>{};
    for (final entry in byTarget.entries) {
      if (entry.value.length > 1) {
        for (final item in entry.value) {
          item.status =
              'Rename blocked: duplicate final name ${item.finalName} — fix the Final name and try again.';
          blocked.add(item);
        }
      }
    }
    var blockedDuplicates = false;
    for (final item in toRename) {
      if (blocked.contains(item)) {
        blockedDuplicates = true;
        blockedDuplicate++;
        failed++;
        continue;
      }
      final target = targetOf[item]!;
      if (await File(target).exists() &&
          p.normalize(target).toLowerCase() !=
              p.normalize(item.file.path).toLowerCase()) {
        item.status =
            'Rename blocked: ${item.finalName} already exists — fix the Final name and try again.';
        diag.log('rename blocked, target exists: ${item.baseName} '
            '-> ${item.finalName}');
        blockedExists++;
        failed++;
        continue;
      }
      try {
        await item.file.rename(target);
        item.status = 'Renamed';
        diag.log('renamed: ${item.baseName} -> ${item.finalName}');
        renamed++;
      } catch (e) {
        item.status = 'Rename failed: $e';
        diag.log('rename failed: ${item.baseName} ($e) [${errorCodeOf(e)}]');
        ioFailed++;
        failed++;
      }
    }
    setState(() {
      processing = false;
      lastRenamed = renamed;
      lastFailed = failed;
      renameDone = true;
    });
    diag.log(renameBatchSummaryLine(
        renamed: renamed,
        blockedExists: blockedExists,
        blockedDuplicate: blockedDuplicate,
        ioFailed: ioFailed,
        skipped: skipped,
        elapsedMs: sw.elapsedMilliseconds));
    diag.flush();
    _setLog('Done: $renamed renamed • $failed failed. (Skipped: $skipped.)'
        '${blockedDuplicates ? ' Duplicate final names were blocked, not overwritten.' : ''}');
  }

  // ---------------------------------------------------------- updates
  //
  // Fleet auto-update standard (same as UtilityCloset /
  // MasteringReality / Toolbox): check on opening and every
  // ~10 min while open (jitter + exponential backoff, ETag /
  // rate-limit aware), and a found update — newer version or
  // same-version patched build by asset fingerprint — downloads,
  // verifies (exact name/size + SHA-256), installs silently and
  // relaunches with no button press. No staged-rollout delay:
  // download/verify runs silently in the background as soon as
  // an update is found -- paced low-I/O, no window raise or
  // prompt over a fullscreen game -- and only the restart
  // defers while an operation is already running or another
  // app is fullscreen, swapping the staged verified installer
  // in at that
  // moment; the manual Check / Reinstall buttons bypass every
  // deferral except busy.
  // Failed verify installs nothing; a failed install rolls back
  // to the backed-up copy; a build that crashes on first launch
  // is rolled back on its next start and blocked from
  // auto-reinstalling. After a proven update, one dismissible
  // changelog toast shows. This check is the app's only network
  // call besides local Ollama; no files or names are uploaded.

  bool get _updateBusy =>
      processing || ollamaBusy || _capturing || updateDownloading;

  String _clock(DateTime t) =>
      '${_two(t.hour)}:${_two(t.minute)}';

  /// Fleet diagnostics status line: version / role / last check
  /// / result. Always visible (Rename footer + Settings).
  String get _updateDiagLine {
    final role = machineRole(Platform.localHostname);
    final last = _lastCheckAt;
    final when = last == null ? 'not checked yet' : 'checked ${_clock(last)}';
    return 'Auto-update: on · v$appVersion · $role · $when · $_updateResult';
  }

  void _scheduleNextCheck([Duration? override]) {
    _updateTimer?.cancel();
    if (!mounted || updateDownloading) return;
    _updateTimer = Timer(
        override ?? updateCheckDelay(_updateFailures, _rng.nextDouble()),
        () => _checkUpdates());
  }

  /// Fetch the latest release and this platform's exact asset.
  /// Returns null on 304 (ETag unchanged). Throws StateError
  /// with a user-readable message; rate limits carry their
  /// wait in _rateLimitWait for the scheduler.
  Future<({String tag, Map<String, dynamic> asset, String expected, String notes})?>
      _fetchLatestRelease({bool manual = false}) async {
    final headers = {
      'User-Agent': 'FileNamerAI',
      'Accept': 'application/vnd.github+json',
    };
    // Manual checks always fetch fresh; periodic checks reuse
    // the ETag so an unchanged release costs a 304, no body,
    // and does not count against the rate limit.
    if (!manual && _updateState.etag.isNotEmpty) {
      headers['If-None-Match'] = _updateState.etag;
    }
    final resp = await http
        .get(
          Uri.parse(
              'https://api.github.com/repos/shawnrodis/FileNamerAI/releases/latest'),
          headers: headers,
        )
        .timeout(const Duration(seconds: 15));
    _logClockSkew(resp.headers['date']);
    if (resp.statusCode == 304) return null;
    if (isRateLimitResponse(
      statusCode: resp.statusCode,
      remaining: resp.headers['x-ratelimit-remaining'],
      retryAfter: resp.headers['retry-after'],
    )) {
      _rateLimitWait = rateLimitDelay(
        retryAfterSeconds: resp.headers['retry-after'],
        resetEpochSeconds: resp.headers['x-ratelimit-reset'],
        nowUtc: DateTime.now().toUtc(),
      );
      diag.log('update check: GitHub rate limit '
          '(HTTP ${resp.statusCode}, '
          'remaining=${resp.headers['x-ratelimit-remaining'] ?? 'unknown'}, '
          'catalog stale since '
          '${_updateState.lastCatalogFetchMs > 0 ? DateTime.fromMillisecondsSinceEpoch(_updateState.lastCatalogFetchMs).toIso8601String() : 'unknown'}, '
          'last successful check '
          '${_updateState.lastSuccessfulCheckMs > 0 ? DateTime.fromMillisecondsSinceEpoch(_updateState.lastSuccessfulCheckMs).toIso8601String() : 'unknown'})');
      diag.flush();
      throw StateError('GitHub rate limit (HTTP ${resp.statusCode})');
    }
    if (resp.statusCode != 200) {
      throw StateError('HTTP ${resp.statusCode}');
    }
    final body = jsonDecode(resp.body) as Map<String, dynamic>;
    if (!releaseIsUsable(
      draft: body['draft'] == true,
      prerelease: body['prerelease'] == true,
    )) {
      // Never install a draft/prerelease; drop the ETag so
      // the next periodic check fetches fresh instead of
      // 304-hiding a later stable release behind this one.
      _updateState.etag = '';
      await saveUpdateState(_updateState);
      throw StateError('latest release is a draft/prerelease, skipped');
    }
    final tag =
        ((body['tag_name'] as String?) ?? '').replaceAll(RegExp(r'^v'), '');
    if (tag.isEmpty) throw StateError('no releases found');
    // Exact asset name, per platform — never a zip or a stray file.
    // Windows: the NSIS installer. macOS: the DMG.
    final expected = expectedUpdateAssetName(tag, Platform.isMacOS);
    final asset = selectUpdateAsset((body['assets'] as List?) ?? [], expected);
    final assetUrl =
        asset == null ? '' : (asset['browser_download_url'] as String?) ?? '';
    if (asset == null || assetUrl.isEmpty) {
      // The ETag must not be kept here: a 304 on the next
      // periodic check would hide this asset appearing later
      // (for example the Mac DMG still uploading). Clear it
      // so the next check fetches fresh.
      _updateState.etag = '';
      await saveUpdateState(_updateState);
      diag.log('update check: asset $expected missing on '
          'v$tag; ETag cleared so the next check refetches');
      diag.flush();
      throw StateError('update file $expected not found on the releases page');
    }
    // ETag is stored only after tag + exact asset validated.
    final etag = resp.headers['etag'] ?? '';
    if (etag.isNotEmpty && etag != _updateState.etag) {
      _updateState.etag = etag;
    }
    _updateState.lastCatalogFetchMs =
        DateTime.now().millisecondsSinceEpoch;
    _updateState.lastCatalogTag = tag;
    await saveUpdateState(_updateState);
    return (
      tag: tag,
      asset: asset,
      expected: expected,
      notes: (body['body'] as String?) ?? '',
    );
  }

  void _recordLatestAsset(String tag, Map<String, dynamic> asset,
      String expected, String notes) {
    updateTag = tag;
    updateAssetUrl = (asset['browser_download_url'] as String?) ?? '';
    updateAssetName = expected;
    updateAssetSize = (asset['size'] as int?) ?? 0;
    updateAssetDigest = (asset['digest'] as String?) ?? '';
    updateFingerprint = fingerprintFromAsset(asset);
    updateNotes = notes;
  }

  void _clearLatestAsset() {
    updateTag = null;
    updateAssetUrl = '';
    updateAssetName = '';
    updateAssetSize = 0;
    updateAssetDigest = '';
    updateFingerprint = '';
    updateNotes = '';
    updateIsPatch = false;
    updateManualPath = null;
    updateStage = null;
  }

  DateTime? _lastCheckAttemptAt;
  Timer? _heartbeatTimer;

  final ActionLogThrottle _actionThrottle = ActionLogThrottle();
  int _lastTabLogged = -1;

  /// Screen-enter line (tab mismatch diagnosis): which
  /// screen the user is actually on, throttled/sanitized.
  void _logNav(String screen) {
    final name = sanitizeActionName(screen);
    if (!_actionThrottle.allow('nav:$name', DateTime.now())) return;
    diag.log('nav enter: screen=$name');
    diag.flush();
  }

  /// Button hit + outcome. [result] is a short outcome slug
  /// (started/ok/failed/skipped), never user content.
  void _logAction(String action, String result) {
    final name = sanitizeActionName(action);
    if (!_actionThrottle.allow('action:$name:$result', DateTime.now())) {
      return;
    }
    diag.log('action: $name result=${sanitizeActionName(result)}');
    diag.flush();
  }

  void _onTabChanged(List<String> names) {
    if (_tabs.indexIsChanging) return;
    final i = _tabs.index;
    if (i == _lastTabLogged || i < 0 || i >= names.length) return;
    _lastTabLogged = i;
    _logNav(names[i]);
  }


  // Button lock: set synchronously on press / update start,
  // before any await, so a double-click in the same frame
  // cannot retrigger. Cleared only at a terminal state,
  // with the reason logged.
  bool _updatePressed = false;
  bool get _updaterLocked => updateActionLocked(
        pressed: _updatePressed,
        checking: updateChecking,
        downloading: updateDownloading,
        installing: updateStage != null,
      );
  void _lockUpdater(String reason) {
    if (_updatePressed) return;
    _updatePressed = true;
    diag.log('updater buttons locked: $reason');
    diag.flush();
    if (mounted) setState(() {});
  }

  void _unlockUpdater(String reason) {
    if (!_updatePressed) return;
    _updatePressed = false;
    diag.log('updater buttons unlocked: $reason');
    diag.flush();
    if (mounted) setState(() {});
  }

  Widget _updaterButtonChild(String label) {
    if (!_updaterLocked) return Text(label);
    return Row(mainAxisSize: MainAxisSize.min, children: [
      const SizedBox(
        width: 14,
        height: 14,
        child: CircularProgressIndicator(strokeWidth: 2),
      ),
      const SizedBox(width: 8),
      Text(updateLockedLabel(
        checking: updateChecking,
        downloading: updateDownloading,
        installing: updateStage != null,
        progress: updateProgress,
      )),
    ]);
  }


  /// Idle heartbeat every 10 min: proves the hidden app is
  /// alive and carries update-catalog freshness, so a log
  /// gap means sleep/hang, not quiet success.
  void _startHeartbeat() {
    _heartbeatTimer?.cancel();
    _heartbeatTimer = Timer.periodic(const Duration(minutes: 10), (_) {
      if (!mounted) return;
      _lastUpdateStatus = updateStatus;
      diag.log('heartbeat uptime='
          '${DateTime.now().difference(_sessionStart).inMinutes}m '
          'busy=$_updateBusy checking=$updateChecking '
          'downloading=$updateDownloading '
          'last_successful_check_age='
          '${ageLabel(_updateState.lastSuccessfulCheckMs > 0 ? DateTime.fromMillisecondsSinceEpoch(_updateState.lastSuccessfulCheckMs) : null, DateTime.now())} '
          'catalog_age='
          '${ageLabel(_updateState.lastCatalogFetchMs > 0 ? DateTime.fromMillisecondsSinceEpoch(_updateState.lastCatalogFetchMs) : null, DateTime.now())} '
          'catalog_tag=${_updateState.lastCatalogTag.isEmpty ? 'unknown' : 'v${_updateState.lastCatalogTag}'}');
      diag.flush();
    });
  }

  /// Launching Reality deferral for periodic checks: while
  /// its state.json (<Documents>/Launching Reality on
  /// Windows; on macOS only ~/Library/Application Support/
  /// Launching Reality, never Documents; or
  /// LAUNCHING_REALITY_DIR) is fresh and this app is current
  /// or owed, Launching Reality is already polling GitHub
  /// for the fleet, so the periodic check skips GitHub and
  /// reschedules with jitter. Explicit (manual/opening)
  /// checks never defer; missing/stale/corrupt state checks
  /// standalone. Returns true when deferred.
  Future<bool> _deferToLaunchingReality(
      {required bool periodic, required bool explicit}) async {
    Map<String, dynamic>? state;
    try {
      final override =
          (Platform.environment['LAUNCHING_REALITY_DIR'] ?? '').trim();
      // Documents is only resolved off-Mac: on macOS no
      // Documents path is constructed, let alone touched
      // (TCC prompt; stale-copy reads).
      final docsPath = Platform.isMacOS
          ? null
          : (await getApplicationDocumentsDirectory()).path;
      final (path, source) = launchingRealityStatePath(
        isMacOS: Platform.isMacOS,
        home: Platform.environment['HOME'] ?? '',
        documentsPath: docsPath,
        overrideDir: override,
      );
      final file = path == null ? null : File(path);
      int? ageSeconds;
      if (file != null && await file.exists()) {
        ageSeconds = DateTime.now()
            .difference(await file.lastModified())
            .inSeconds;
        final decoded = jsonDecode(await file.readAsString());
        if (decoded is Map<String, dynamic>) state = decoded;
      }
      // Selection logging on change only: source, path,
      // age bucket; warn absent/stale with the reason.
      final bucket = launchingRealityAgeBucket(ageSeconds);
      final key = '$path|$source|$bucket';
      if (key != _lastLrSelectionKey) {
        _lastLrSelectionKey = key;
        diag.log('lr-state selection source=$source path=$path '
            'state_age=${ageSeconds == null ? 'absent' : '${ageSeconds}s'} '
            'bucket=$bucket purpose=update-deferral'
            '${bucket == 'absent' ? ' stale_reason=no state.json in the chosen base; standalone check runs (macOS never falls back to ~/Documents)' : ''}'
            '${bucket == 'stale' ? ' stale_reason=state.json older than 3600s; LR heartbeat/catalog not refreshing it' : ''}');
        diag.flush();
      }
    } catch (_) {
      state = null; // unreadable state: standalone check
    }
    final decision = launchingRealityDeferral(
      state: state,
      now: DateTime.now(),
      periodic: periodic,
      explicit: explicit,
    );
    if (!decision.defer) return false;
    final delay = launchingRealityDeferDelay(_rng.nextDouble());
    _updateResult =
        'deferred to Launching Reality (app ${decision.updateState})';
    final now = DateTime.now();
    final lastLog = _lastLrDeferLogAt;
    if (_lastLrDeferReason != decision.reason ||
        lastLog == null ||
        now.difference(lastLog) > const Duration(hours: 1)) {
      _lastLrDeferReason = decision.reason;
      _lastLrDeferLogAt = now;
      diag.log('update check deferred to Launching Reality: '
          'state=${decision.updateState} '
          'generated_age=${decision.generatedAgeSeconds}s '
          'catalog_age=${decision.catalogAgeSeconds}s '
          'next_periodic_in=${delay.inMinutes}m');
      diag.flush();
    }
    if (mounted) {
      setState(() => updateStatus = decision.updateState == 'owed'
          ? 'Update owed — Launching Reality owns the install.'
          : 'Up to date (v$appVersion, via Launching Reality).');
    }
    _updateTimer?.cancel();
    _updateTimer = Timer(delay, () => _checkUpdates());
    return true;
  }

  /// Automatic (opening + periodic) and manual check. A found
  /// update installs itself; manual only changes deferrals.
  Future<void> _checkUpdates(
      {bool manual = false,
      bool fresh = false,
      String trigger = 'periodic'}) async {
    if (updateChecking || updateDownloading) {
      diag.log('update check skipped ($trigger): '
          '${updateDownloading ? 'download in progress' : 'check already running'}');
      return;
    }
    // Periodic checks defer to a fresh Launching Reality
    // catalog; manual and opening (explicit) checks always
    // ask GitHub directly.
    if (await _deferToLaunchingReality(
      periodic: trigger == 'periodic' && !manual && !fresh,
      explicit: manual || fresh,
    )) {
      return;
    }
    final checkSw = Stopwatch()..start();
    final checkTrigger = manual ? 'manual' : trigger;
    if (manual) _lockUpdater('check pressed');
    _lastCheckAttemptAt = DateTime.now();
    diag.log('update check started: trigger=$checkTrigger '
        'fresh=${manual || fresh} '
        'catalog_age=${ageLabel(_updateState.lastCatalogFetchMs > 0 ? DateTime.fromMillisecondsSinceEpoch(_updateState.lastCatalogFetchMs) : null, DateTime.now())} '
        'last_successful_check=${_updateState.lastSuccessfulCheckMs > 0 ? DateTime.fromMillisecondsSinceEpoch(_updateState.lastSuccessfulCheckMs).toIso8601String() : 'unknown'}');
    diag.flush();
    _updateTimer?.cancel();
    setState(() {
      updateChecking = true;
      if (manual) updateStatus = 'Checking…';
    });
    _lastCheckAt = DateTime.now();
    try {
      // Opening check fetches fresh: a 304 there would strand an
      // update found (and deferred) in a previous session.
      final latest = await _fetchLatestRelease(manual: manual || fresh);
      _updateFailures = 0;
      _updateState.lastSuccessfulCheckMs =
          DateTime.now().millisecondsSinceEpoch;
      if (latest != null) {
        await saveUpdateState(_updateState);
      }
      if (latest == null) {
        await saveUpdateState(_updateState);
        diag.log('update check ($checkTrigger): release unchanged '
            '(ETag), catalog_age=${ageLabel(_updateState.lastCatalogFetchMs > 0 ? DateTime.fromMillisecondsSinceEpoch(_updateState.lastCatalogFetchMs) : null, DateTime.now())} '
            'catalog_tag=${_updateState.lastCatalogTag.isEmpty ? 'unknown' : 'v${_updateState.lastCatalogTag}'}');
        diag.flush();
        // 304: nothing changed since the last check.
        _updateResult = _updateResult == 'not checked yet'
            ? 'up to date'
            : _updateResult;
        if (manual) {
          setState(() => updateStatus = 'Up to date (v$appVersion).');
        }
        _scheduleNextCheck();
        _unlockUpdater('up to date (ETag unchanged)');
        return;
      }
      final tag = latest.tag;
      final fingerprint = fingerprintFromAsset(latest.asset);
      // Baseline: first sighting on this version, or this copy
      // was installed after the asset was uploaded (manual
      // install of the patched build) — re-baseline instead of
      // reinstalling itself. version.txt beside the exe is
      // written at install time; the exe time is the fallback.
      DateTime? installMarkerTime;
      try {
        final marker =
            File(p.join(p.dirname(Platform.resolvedExecutable), 'version.txt'));
        installMarkerTime = marker.existsSync()
            ? marker.statSync().modified
            : File(Platform.resolvedExecutable).statSync().modified;
      } catch (_) {}
      if (shouldRebaselineInstalled(
        sameVersion: updateVersionSame(tag, appVersion),
        installedFingerprint: _updateState.installedFingerprint,
        expectedAssetName:
            expectedUpdateAssetName(appVersion, Platform.isMacOS),
        installMarkerTime: installMarkerTime,
        assetUpdatedAt:
            DateTime.tryParse((latest.asset['updated_at'] as String?) ?? ''),
      )) {
        if (_updateState.installedFingerprint != fingerprint) {
          diag.log('update check: installed baseline set to '
              '${shortFingerprint(fingerprint)} '
              '(first sighting or installed after upload)');
        }
        _updateState.installedFingerprint = fingerprint;
        await saveUpdateState(_updateState);
      }
      final newer = updateVersionNewer(tag, appVersion);
      final patched = patchAvailable(
        latestVersion: tag,
        currentVersion: appVersion,
        installedFingerprint: _updateState.installedFingerprint,
        dismissedFingerprint: '',
        latestFingerprint: fingerprint,
      );
      // A new fingerprint clears an old fingerprint's
      // failure record (and a failed fingerprint that is now
      // installed landed after all): never auto-block a
      // patched build for its predecessor's failures.
      if (failedUpdateClearedByCheck(
        failedFingerprint: _updateState.failedFingerprint,
        observedFingerprint: fingerprint,
        installedFingerprint: _updateState.installedFingerprint,
      )) {
        diag.log('update check: clearing failed-update record '
            'for ${shortFingerprint(_updateState.failedFingerprint)} '
            '(saw ${shortFingerprint(fingerprint)})');
        _updateState.failedFingerprint = '';
        _updateState.failedCount = 0;
        _updateState.failedAtMs = 0;
        await saveUpdateState(_updateState);
      }
      // A build that failed to land / crashed twice is not
      // auto-retried for up to 24h; manual Check/Reinstall
      // still installs it, a new fingerprint is never blocked,
      // and a legacy no-timestamp quarantine retries.
      final blocked = updateQuarantineBlocks(
        manual: manual,
        fingerprint: fingerprint,
        failedFingerprint: _updateState.failedFingerprint,
        failedCount: _updateState.failedCount,
        failedAtMs: _updateState.failedAtMs,
        nowMs: DateTime.now().millisecondsSinceEpoch,
      );
      if (newer || patched) {
        if (!manual &&
            _deferTimer?.isActive == true &&
            fingerprint == updateFingerprint) {
          _scheduleNextCheck();
          return; // already downloaded/deferred; defer timer owns it
        }
        _recordLatestAsset(tag, latest.asset, latest.expected, latest.notes);
        updateIsPatch = patched;
        _updateResult = blocked
            ? 'v$tag blocked after failed installs — use Reinstall / patch'
            : patched
                ? 'patched build v$tag found'
                : 'v$tag found';
        diag.log('update check ($checkTrigger, '
            '${checkSw.elapsedMilliseconds} ms): latest v$tag, '
            'running v$appVersion, '
            '${patched ? 'patched build' : 'newer version'}, '
            'asset ${latest.expected} '
            '${(latest.asset['size'] as int?) ?? 0} bytes, '
            'digest ${((latest.asset['digest'] as String?) ?? '').length > 19 ? ((latest.asset['digest'] as String).substring(0, 19)) : (latest.asset['digest'] ?? 'none')}'
            '${blocked ? ' (auto blocked after failures)' : manual ? ' (manual)' : ' — installing automatically'}');
        diag.flush();
        setState(() => updateStatus = blocked
            ? 'Update v$tag failed to install before, so auto-retry pauses for a day. Use Reinstall / patch to try now.'
            : patched
                ? 'Patched build found — v$tag was rebuilt since you installed it. Installing automatically…'
                : 'Update found: v$tag (you have v$appVersion). Installing automatically…');
        if (!blocked) {
          await _maybeInstall(manual: manual);
        }
      } else {
        final older = updateVersionNewer(appVersion, tag);
        _updateResult = older ? 'latest v$tag is older, no downgrade' : 'up to date';
        // Log only on change: a line every 10 min forever is
        // noise, the status line carries the steady state.
        if (_lastLoggedResult != _updateResult || manual) {
          _lastLoggedResult = _updateResult;
          diag.log('update check ($checkTrigger, '
              '${checkSw.elapsedMilliseconds} ms): latest v$tag, '
              'running v$appVersion, $_updateResult, '
              'latest ${shortFingerprint(fingerprint)}, '
              'installed ${shortFingerprint(_updateState.installedFingerprint)}');
          diag.flush();
        }
        setState(() {
          _clearLatestAsset();
          updateStatus = older
              ? 'Latest release is v$tag, older than v$appVersion — no downgrade.'
              : 'Up to date (v$appVersion).';
        });
      }
    } catch (e) {
      final msg = e is StateError ? e.message : '$e';
      _updateFailures++;
      final retry = _rateLimitWait ??
          updateCheckDelay(_updateFailures, 0.5);
      _updateResult = 'check failed, retry in ~${retry.inMinutes} min';
      diag.log('update check failed ($checkTrigger, ${checkSw.elapsedMilliseconds} ms): $msg [${errorCodeOf(e)}]; retry in ~${retry.inMinutes} min, catalog stale since ${_updateState.lastCatalogFetchMs > 0 ? DateTime.fromMillisecondsSinceEpoch(_updateState.lastCatalogFetchMs).toIso8601String() : 'unknown'}');
      diag.flush();
      setState(() => updateStatus =
          'Could not check for updates ($msg). Retrying in ~${retry.inMinutes} min.');
      _scheduleNextCheck(retry);
      _rateLimitWait = null;
      _unlockUpdater('check failed');
      return;
    } finally {
      if (mounted) setState(() => updateChecking = false);
    }
    _scheduleNextCheck();
    if (!updateDownloading && updateStage == null) {
      _unlockUpdater('check finished');
    }
  }

  /// Best-effort fullscreen probe: an automatic restart must
  /// not pop over a fullscreen game/video. Windows reads the
  /// foreground window in the Rust core; macOS compares the
  /// frontmost app's window to the desktop bounds. Any probe
  /// failure reads as not-fullscreen, so updates never wedge.
  Future<bool> _isFullscreen() async {
    try {
      if (Platform.isWindows) return RustBridge.foregroundFullscreen();
      if (Platform.isMacOS) {
        const script = 'tell application "System Events" to set frontApp '
            'to first application process whose frontmost is true\n'
            'if name of frontApp is "FileNamerAI" then return "false"\n'
            'if name of frontApp is "filenamer_ai_flutter" then return "false"\n'
            'tell application "Finder" to set db to bounds of window of desktop\n'
            'tell application "System Events" to set wb to '
            '(position of window 1 of frontApp) & (size of window 1 of frontApp)\n'
            'if (item 3 of wb) >= (item 3 of db) and '
            '(item 4 of wb) >= (item 4 of db) then return "true"\n'
            'return "false"';
        final r = await _runLogged('osascript', ['-e', script],
            context: 'fullscreen-probe',
            timeout: const Duration(seconds: 10));
        return r.stdout.toString().trim() == 'true';
      }
    } catch (_) {}
    return false;
  }

  void _deferInstall(String reason, Duration wait, {bool manual = false}) {
    if (_lastDeferReason != reason) {
      _lastDeferReason = reason;
      diag.log('update v$updateTag restart deferred: $reason');
      diag.flush();
    }
    _updateResult = 'v$updateTag deferred — $reason';
    if (!mounted) return;
    setState(() => updateStage =
        'Update v$updateTag downloaded — restart deferred: $reason.');
    _deferTimer?.cancel();
    _deferTimer =
        Timer(wait, () => _maybeInstall(manual: manual || _manualPending));
  }

  /// Busy (an operation already running) always defers (even
  /// manual). The fullscreen gate is checked after
  /// download/verify, so the download runs silently in the
  /// background while it applies and only the restart waits.
  Future<void> _maybeInstall({bool manual = false}) async {
    if (updateTag == null || updateDownloading) return;
    if (_updateBusy) {
      if (manual) _manualPending = true;
      _deferInstall(
          'another operation is running', const Duration(minutes: 1),
          manual: manual);
      return;
    }
    _manualPending = false;
    await _downloadAndInstallUpdate(auto: !manual);
  }

  // Reinstall / patch: download the latest release and install it
  // over this copy, even when it is the same version — the repair
  // path for a broken install, and the manual fallback when an
  // automatic update fails. A newer release simply updates; an
  // older one is refused so a reinstall can never downgrade.
  // Manual: bypasses the fullscreen restart gate.
  Future<void> _reinstallPatch() async {
    diag.log('reinstall/patch requested (manual)');
    if (_updaterLocked) {
      diag.log('reinstall skipped: updater locked (deduped)');
      return;
    }
    _lockUpdater('reinstall pressed');
    setState(() {
      updateChecking = true;
      updateStatus = 'Preparing reinstall…';
    });
    try {
      final latest = await _fetchLatestRelease(manual: true);
      if (latest == null) throw StateError('no release data');
      final tag = latest.tag;
      if (updateVersionNewer(appVersion, tag)) {
        diag.log('reinstall skipped: latest v$tag is older than '
            'running v$appVersion');
        diag.flush();
        setState(() => updateStatus =
            'Latest release is v$tag, older than your v$appVersion — reinstall skipped so it cannot downgrade you.');
        _unlockUpdater('reinstall skipped, latest is older');
      } else {
        _recordLatestAsset(tag, latest.asset, latest.expected, latest.notes);
        if (failedUpdateClearedByCheck(
          failedFingerprint: _updateState.failedFingerprint,
          observedFingerprint: updateFingerprint,
          installedFingerprint: _updateState.installedFingerprint,
        )) {
          _updateState.failedFingerprint = '';
          _updateState.failedCount = 0;
          _updateState.failedAtMs = 0;
          await saveUpdateState(_updateState);
        }
        updateIsPatch = updateVersionSame(tag, appVersion);
        setState(() => updateStatus = updateVersionNewer(tag, appVersion)
            ? 'Installing v$tag (you have v$appVersion) — downloading…'
            : 'Reinstalling v$tag over this copy — downloading…');
        setState(() => updateChecking = false);
        await _maybeInstall(manual: true);
        return;
      }
    } catch (e) {
      final msg = e is StateError ? e.message : '$e';
      diag.log('reinstall prepare failed: $msg');
      diag.flush();
      setState(() => updateStatus = 'Could not prepare reinstall ($msg).');
      _unlockUpdater('reinstall prepare failed');
    }
    setState(() => updateChecking = false);
  }

/// One bounded delta attempt (patched 2026-12-31): fetch
  /// the release manifest, let the Rust core match the
  /// cached previous installer/DMG by hash, download only
  /// the delta, and reconstruct into [dest]. True when the
  /// reconstructed file also passes _verifyFile; false with
  /// the fallback reason logged — the caller then downloads
  /// in full. Never throws.
  Future<bool> _tryDeltaDownload(File dest) async {
    try {
      const prefix =
          'https://github.com/shawnrodis/FileNamerAI/releases/download/';
      if (!updateAssetUrl.startsWith(prefix)) {
        throw StateError('installer URL is not this repo\'s release');
      }
      final base =
          updateAssetUrl.substring(0, updateAssetUrl.lastIndexOf('/'));
      final fullSha = updateAssetDigest.startsWith('sha256:')
          ? updateAssetDigest.substring(7)
          : '';
      final resp = await http
          .get(Uri.parse('$base/delta-manifest.json'),
              headers: {'User-Agent': 'FileNamerAI'})
          .timeout(const Duration(seconds: 30));
      if (resp.statusCode != 200) {
        throw StateError('manifest HTTP ${resp.statusCode}');
      }
      if (resp.bodyBytes.length > 1024 * 1024) {
        throw StateError('manifest over 1 MB');
      }
      final manifest = jsonDecode(resp.body);
      if (manifest is! Map<String, dynamic>) {
        throw StateError('manifest is not a JSON object');
      }
      final plan = await RustBridge.deltaPlan({
        'manifest': manifest,
        'app': 'filenamerai',
        'version': updateTag ?? '',
        'platform': Platform.isMacOS ? 'macos' : 'windows',
        'asset_name': updateAssetName,
        'full_sha256': fullSha,
        'full_size': updateAssetSize,
        'cache_dir': dest.parent.path,
        'cache_prefix': 'FileNamerAI-',
      });
      if (plan['ok'] != true) {
        throw StateError((plan['error'] ?? 'no delta plan').toString());
      }
      final deltaAsset = (plan['delta_asset'] ?? '').toString();
      final deltaSize = (plan['delta_size'] as int?) ?? 0;
      final deltaFile = File(p.join(dest.parent.path, deltaAsset));
      final dresp = await http
          .get(Uri.parse('$base/$deltaAsset'),
              headers: {'User-Agent': 'FileNamerAI'})
          .timeout(const Duration(seconds: 60));
      if (dresp.statusCode != 200) {
        throw StateError('delta HTTP ${dresp.statusCode}');
      }
      if (dresp.bodyBytes.length != deltaSize) {
        throw StateError(
            'delta size ${dresp.bodyBytes.length} != $deltaSize');
      }
      await deltaFile.writeAsBytes(dresp.bodyBytes, flush: true);
      final applied = await RustBridge.applyDelta({
        'from_path': plan['from_path'],
        'delta_path': deltaFile.path,
        'out_path': dest.path,
        'from_sha256': plan['from_sha256'],
        'delta_asset': deltaAsset,
        'delta_sha256': plan['delta_sha256'],
        'delta_size': deltaSize,
        'full_sha256': fullSha,
        'full_size': updateAssetSize,
      });
      try {
        await deltaFile.delete();
      } catch (_) {}
      if (applied['ok'] != true) {
        throw StateError(
            (applied['error'] ?? 'delta apply failed').toString());
      }
      if (!await _verifyFile(dest)) {
        throw StateError('reconstructed file failed re-verify');
      }
      diag.log('delta: path=delta asset=$updateAssetName '
          'delta_bytes=$deltaSize full_bytes=$updateAssetSize '
          'saved_bytes=${updateAssetSize - deltaSize} '
          'from_sha256=${(plan['from_sha256'] ?? '').toString().substring(0, 12)}');
      diag.flush();
      return true;
    } catch (e) {
      final reason = e is StateError ? e.message : '$e';
      diag.log('delta: path=full fallback_reason='
          '${reason.length > 160 ? reason.substring(0, 160) : reason}');
      diag.flush();
      return false;
    }
  }

  Future<void> _downloadAndInstallUpdate({bool auto = true}) async {
    if (updateAssetUrl.isEmpty || updateAssetName.isEmpty) {
      _unlockUpdater('no update asset recorded');
      return;
    }
    if (updateDownloading) {
      diag.log('update download skipped: already downloading (deduped)');
      return;
    }
    _lockUpdater(auto ? 'automatic update' : 'update now pressed');
    if (_updateBusy) {
      if (!auto) _manualPending = true;
      _deferInstall(
          'another operation is running', const Duration(minutes: 1),
          manual: !auto);
      return;
    }
    _logFreeDiskBeforeUpdate(updateAssetSize);
    setState(() {
      updateDownloading = true;
      updateProgress = 0;
      updateStage = null;
      updateManualPath = null;
    });
    File? dest;
    var verified = false;
    final downloadSw = Stopwatch()..start();
    diag.log('update download start: $updateAssetName '
        '($updateAssetSize bytes, ${auto ? 'automatic, paced' : 'manual'})');
    try {
      final cache = updateCacheDir();
      await cache.create(recursive: true);
      dest = File(p.join(cache.path, updateAssetName));
      diag.log('update cache: installer staged as '
          '${_cacheLabel(dest.path)}');
      // Reuse an already-verified download (restart deferred
      // by fullscreen after downloading) instead of
      // fetching the installer again; re-verify from disk.
      if (_verifiedFingerprint == updateFingerprint &&
          await dest.exists() &&
          await dest.length() == updateAssetSize &&
          await _verifyFile(dest)) {
        diag.log('update: reusing verified $updateAssetName');
      } else if (!await _tryDeltaDownload(dest)) {
        await _downloadVerified(dest, paced: auto);
      }
      verified = true;
      _verifiedFingerprint = updateFingerprint;
      diag.log('update download verified: $updateAssetName '
          '($updateAssetSize bytes, SHA-256 ok) in '
          '${downloadSw.elapsedMilliseconds} ms, installing v$updateTag');
      diag.flush();
      // Restart gates (automatic only), checked after
      // download/verify: the download already ran silently in
      // the background, so only the restart waits here and the
      // verified installer stays staged for the safe moment.
      // Manual installs bypass all but busy.
      if (auto) {
        String? reason;
        var wait = const Duration(minutes: 2);
        if (processing || ollamaBusy || _capturing) {
          reason = 'another operation is running';
          wait = const Duration(minutes: 1);
        } else if (await _isFullscreen()) {
          reason = 'fullscreen app in foreground';
        }
        if (reason != null) {
          setState(() => updateDownloading = false);
          diag.log('update v$updateTag downloaded and verified; '
              'restart deferred: $reason');
          diag.flush();
          _deferInstall(reason, wait);
          _scheduleNextCheck();
          _unlockUpdater('restart deferred: $reason');
          return;
        }
      }
      _lastDeferReason = '';
      // Preserve settings/state across the restart: flush the
      // debounced settings save and the log before anything
      // quits, and record the pending update (fingerprint,
      // version, notes, first-launch guard) the helpers and
      // the relaunched build reconcile against.
      await _flushSettings();
      diag.flush();
      await _recordPendingUpdate();
      if (Platform.isMacOS) {
        await _installMacUpdate(dest);
      } else {
        await _installWindowsUpdate(dest);
      }
    } catch (e) {
      final msg = e is StateError ? e.message : '$e';
      diag.log('update download/install failed after ${downloadSw.elapsedMilliseconds} ms: $msg');
      _exportDiagnosticsToDownloads('update download/install failed');
      diag.flush();
      _unlockUpdater('download/install failed');
      if (!verified) {
        // Bad download: never reuse it, install nothing, keep
        // running. Backoff retry via the periodic check.
        _verifiedFingerprint = '';
        try {
          if (dest != null && await dest.exists()) await dest.delete();
        } catch (_) {}
        if (auto) _updateFailures++;
      }
      final retry = updateCheckDelay(_updateFailures, 0.5);
      _updateResult = auto
          ? 'v$updateTag failed, retry in ~${retry.inMinutes} min'
          : 'update failed — see Settings';
      setState(() {
        updateDownloading = false;
        updateStage = null;
        updateStatus =
            'Update failed ($msg) — nothing was installed. ${auto ? 'Retrying automatically in ~${retry.inMinutes} min, or use Reinstall / patch.' : 'Try Reinstall / patch again.'}';
      });
      _scheduleNextCheck();
    }
  }

  /// Stream the installer to disk hashing as it arrives: the
  /// whole file never sits in RAM, and progress rebuilds only
  /// on whole-percent changes. Verifies exact size, the Windows
  /// MZ header, and SHA-256 against GitHub's digest before
  /// returning — a redirect/error page or truncated/tampered
  /// file must never be installed, and must never exit the app.
  Future<void> _downloadVerified(File dest, {bool paced = false}) async {
    if (updateAssetSize <= 0) {
      throw StateError('release reported no size — download it manually');
    }
    final client = http.Client();
    try {
      final req = await client
          .send(http.Request('GET', Uri.parse(updateAssetUrl)));
      if (req.statusCode != 200) throw StateError('HTTP ${req.statusCode}');
      final total = req.contentLength ?? updateAssetSize;
      final sink = dest.openWrite();
      final digestSink = _DigestSink();
      final hashInput = crypto.sha256.startChunkedConversion(digestSink);
      var got = 0;
      var lastPct = -1;
      var head = <int>[];
      // Automatic downloads are paced low-I/O so background
      // download/verify never disturbs a fullscreen game;
      // manual Check/Reinstall runs at full speed.
      final pacing = Stopwatch()..start();
      try {
        await for (final chunk in req.stream) {
          sink.add(chunk);
          hashInput.add(chunk);
          if (head.length < 2) head = [...head, ...chunk.take(2 - head.length)];
          got += chunk.length;
          if (total > 0 && mounted) {
            final pct = (got / total * 100).floor();
            if (pct != lastPct) {
              lastPct = pct;
              setState(() => updateProgress = got / total);
            }
          }
          if (paced) {
            final wait = backgroundPacingDelay(
                bytesSoFar: got, elapsed: pacing.elapsed);
            if (wait > Duration.zero) await Future.delayed(wait);
          }
        }
        await sink.flush();
      } finally {
        await sink.close();
        hashInput.close();
      }
      if (got == 0) throw StateError('download was empty');
      if (got != updateAssetSize) {
        throw StateError(
            'downloaded size $got does not match release size $updateAssetSize');
      }
      if (total > 0 && got != total) {
        throw StateError('download truncated ($got of $total bytes)');
      }
      if (!Platform.isMacOS &&
          !(head.length >= 2 && head[0] == 0x4D && head[1] == 0x5A)) {
        throw StateError('downloaded installer failed verification');
      }
      if (!sha256Matches(updateAssetDigest, digestSink.hex)) {
        throw StateError('downloaded file failed SHA-256 verification');
      }
    } finally {
      client.close();
    }
  }

  /// Re-verify a downloaded file from disk (streamed hash).
  Future<bool> _verifyFile(File f) async {
    try {
      final digestSink = _DigestSink();
      final hashInput = crypto.sha256.startChunkedConversion(digestSink);
      await for (final chunk in f.openRead()) {
        hashInput.add(chunk);
      }
      hashInput.close();
      return sha256Matches(updateAssetDigest, digestSink.hex);
    } catch (_) {
      return false;
    }
  }

  Future<void> _recordPendingUpdate() async {
    final pending = PendingUpdate(
      fingerprint: updateFingerprint,
      version: updateTag ?? '',
      notes: updateNotes,
      attempts: 0,
      backupPath: Platform.isMacOS
          ? p.join(p.dirname(macBundleFromExe(Platform.resolvedExecutable) ?? ''),
              '.FileNamerAI.app.update-backup')
          : p.join(updateCacheDir().path, 'FileNamerAI-rollback'),
    );
    await savePendingUpdate(pending);
    try {
      final outcomeFile = await _outcomeMarkerFile();
      if (await outcomeFile.exists()) await outcomeFile.delete();
    } catch (_) {}
    try {
      final markerFile = await _pendingMarkerFile();
      final installed = await _installedMarkerFile();
      if (await installed.exists()) await installed.delete();
      await markerFile.writeAsString(updateFingerprint);
    } catch (_) {}
  }

  /// Windows: silent NSIS install into the current install
  /// folder + relaunch, via the GUI helper exe
  /// (fna_update_helper.exe, temp copy) that waits for this
  /// process to exit, backs up the install, proves the new
  /// build landed, and rolls back on failure. No batch file:
  /// a GUI exe has no console to flash. Falls back to
  /// launching the installer GUI when the helper is missing
  /// or cannot spawn — the manual path, never a silent
  /// dead end.
  Future<void> _installWindowsUpdate(File installer) async {
    final exePath = Platform.resolvedExecutable;
    final installDir = p.dirname(exePath);
    final pending = await _pendingMarkerFile();
    final marker = await _installedMarkerFile();
    final outcome = await _outcomeMarkerFile();
    final backupDir = p.join(updateCacheDir().path, 'FileNamerAI-rollback');
    try {
      final helperPid = await _spawnUpdateHelper(windowsUpdateHelperJob(
        pid: pid,
        installerPath: installer.path,
        installDir: installDir,
        exePath: exePath,
        pendingMarker: pending.path,
        installedMarker: marker.path,
        backupDir: backupDir,
        expectedVersion: updateTag ?? '',
        outcomeMarker: outcome.path,
      ));
      if (helperPid != null) {
        setState(() {
          updateDownloading = false;
          updateStage =
              'Installing — File Namer AI will quit, update silently, and relaunch…';
          updateStatus = updateStage!;
        });
        _updateResult = 'installing v$updateTag, will relaunch';
        diag.log('update install: silent Windows installer handed '
            'off, quitting to install and relaunch, '
            '${shortFingerprint(updateFingerprint)}');
        _logSessionEnd('update-install');
        diag.log('update install: helper spawned pid=$helperPid '
            'mode=create_no_window|detached exe=fna_update_helper.exe');
        diag.flush();
        exit(0);
      }
      diag.log('defender-relevant: update install helper exe missing (quarantine-suspected if it was installed)');
    } catch (e) {
      diag.log('update install: helper spawn failed: $e '
          '[${errorCodeOf(e)}] [${classifySpawnError(e)}]');
    }
    setState(() {
      updateDownloading = false;
      updateStage = null;
      updateManualPath = installer.path;
      updateStatus =
          'Downloaded ${updateAssetName} — launching the installer manually; complete its steps to update.';
    });
    diag.log('update install: falling back to manual installer');
    diag.flush();
    _unlockUpdater('manual installer fallback');
    try {
      final proc = await Process.start(installer.path, [],
          mode: ProcessStartMode.detached);
      _logSpawn(
          pid: proc.pid,
          exe: installer.path,
          args: const [],
          flags: 'DETACHED_PROCESS(0x8,gui)',
          context: 'update-manual-installer');
      diag.flush();
      exit(0);
    } catch (_) {
      setState(() => updateStatus =
          'Downloaded ${updateAssetName} to ${installer.path} — run it manually to update, or use Reinstall / patch.');
    }
  }

  Future<void> _runChecked(String program, List<String> args) async {
    final result =
        await _runLogged(program, args, context: 'mac-update-staging');
    if (result.exitCode != 0) {
      final err = (result.stderr as String).trim();
      throw StateError(
          '$program failed${err.isEmpty ? '' : ': $err'}');
    }
  }

  Future<String> _plistValue(File plist, String key) async {
    try {
      final result = await _runLogged(
          '/usr/libexec/PlistBuddy', ['-c', 'Print :$key', plist.path],
          context: 'mac-update-plist');
      if (result.exitCode != 0) return '';
      return (result.stdout as String).trim();
    } catch (_) {
      return '';
    }
  }

  /// macOS: stage the new bundle from the downloaded .dmg
  /// (mount read-only, ditto the .app out, verify it is the same
  /// app, strip quarantine), then hand the swap to the helper
  /// script and quit — the helper moves the old bundle aside,
  /// moves the new one in, strips quarantine again, relaunches,
  /// and rolls back on any failure (Homestead's flow). The old
  /// bundle stays as the crash-on-first-launch backup until the
  /// new build proofs itself. If staging fails for any reason,
  /// the downloaded .dmg is offered for manual install and the
  /// app keeps running.
  Future<void> _installMacUpdate(File dmg) async {
    setState(() {
      updateDownloading = false;
      updateStage = 'Preparing update…';
      updateStatus = 'Preparing update…';
    });
    try {
      final bundle = macBundleFromExe(Platform.resolvedExecutable);
      if (bundle == null) {
        throw StateError('not running from an .app bundle');
      }
      final staging =
          Directory(p.join(Directory.systemTemp.path, 'filenamer-update-$pid'));
      if (await staging.exists()) await staging.delete(recursive: true);
      await staging.create(recursive: true);
      final mount = Directory(p.join(staging.path, 'mnt'));
      await mount.create();
      final stagedApp = Directory(p.join(staging.path, 'FileNamerAI.app'));
      var exeName = 'filenamer_ai_flutter';
      await _runChecked('hdiutil', [
        'attach',
        '-nobrowse',
        '-readonly',
        '-mountpoint',
        mount.path,
        dmg.path,
      ]);
      try {
        var src = Directory(p.join(mount.path, 'FileNamerAI.app'));
        if (!await src.exists()) {
          // Accept any single .app in the image, not just the
          // expected name, before giving up to manual install.
          final apps = await mount
              .list()
              .where((e) => e is Directory && e.path.endsWith('.app'))
              .cast<Directory>()
              .toList();
          if (apps.length != 1) {
            throw StateError('disk image does not contain FileNamerAI.app');
          }
          src = apps.single;
        }
        final srcPlist = File(p.join(src.path, 'Contents', 'Info.plist'));
        final plistExe = await _plistValue(srcPlist, 'CFBundleExecutable');
        if (plistExe.isNotEmpty) exeName = plistExe;
        if (!await File(p.join(src.path, 'Contents', 'MacOS', exeName))
            .exists()) {
          throw StateError('disk image app is missing its executable');
        }
        // Same app? Compare bundle identifiers when both read
        // cleanly, without hardcoding the generated identifier.
        final srcId = await _plistValue(srcPlist, 'CFBundleIdentifier');
        final targetId = await _plistValue(
            File(p.join(bundle, 'Contents', 'Info.plist')),
            'CFBundleIdentifier');
        if (srcId.isNotEmpty && targetId.isNotEmpty && srcId != targetId) {
          throw StateError('unexpected bundle identifier $srcId');
        }
        await _runChecked('ditto', [src.path, stagedApp.path]);
      } finally {
        try {
          await _runLogged('hdiutil', ['detach', mount.path],
              context: 'mac-update-detach');
        } catch (_) {}
      }
      // Downloaded in-app, so normally no quarantine flag; strip
      // defensively (the helper strips again after the swap).
      try {
        await _runLogged(
            'xattr', ['-dr', 'com.apple.quarantine', stagedApp.path],
            context: 'mac-update-quarantine-strip');
      } catch (_) {}
      final backup =
          p.join(p.dirname(bundle), '.FileNamerAI.app.update-backup');
      final helper = File(p.join(staging.path, 'filenamer-update-helper.sh'));
      await helper.writeAsString(macUpdateHelperScript);
      try {
        await _runLogged('chmod', ['755', helper.path],
            context: 'mac-update-helper-chmod');
      } catch (_) {}
      final pending = await _pendingMarkerFile();
      final marker = await _installedMarkerFile();
      final outcome = await _outcomeMarkerFile();
      setState(() {
        updateStage =
            'Installing — File Namer AI will quit, update, and relaunch…';
        updateStatus = updateStage!;
      });
      _updateResult = 'installing v$updateTag, will relaunch';
      diag.log('update install: macOS bundle swap handed off, '
          'quitting to install and relaunch, '
          '${shortFingerprint(updateFingerprint)}');
      _logSessionEnd('update-install');
      diag.flush();
      final shArgs = [
        helper.path,
        '$pid',
        bundle,
        stagedApp.path,
        backup,
        p.join(Directory.systemTemp.path,
            'filenamer-update-helper.log'),
        dmg.path,
        exeName,
        pending.path,
        marker.path,
        outcome.path,
      ];
      final helperProc = await Process.start('/bin/sh', shArgs,
          mode: ProcessStartMode.detached);
      _logSpawn(
          pid: helperProc.pid,
          exe: '/bin/sh',
          args: shArgs,
          flags: 'detached',
          context: 'mac-update-helper');
      diag.flush();
      exit(0);
    } catch (e) {
      final msg = e is StateError ? e.message : '$e';
      diag.log('update install failed (macOS staging): $msg');
      diag.flush();
      _unlockUpdater('macOS staging failed, manual fallback');
      // Manual fallback: keep the downloaded .dmg, drop the
      // pending record so the update is offered again if the
      // manual install does not happen, and keep running.
      await clearPendingUpdate();
      setState(() {
        updateDownloading = false;
        updateStage = null;
        updateManualPath = dmg.path;
        updateStatus =
            'Automatic update failed ($msg). Open the downloaded disk image and drag FileNamerAI into Applications to install manually.';
      });
    }
  }

  Future<void> _openManualUpdate() async {
    final path = updateManualPath;
    if (path == null) return;
    try {
      if (Platform.isMacOS) {
        final cmd = macOpenCommand(path);
        final proc = await Process.start(cmd[0], cmd.sublist(1));
        _logSpawn(
            pid: proc.pid,
            exe: cmd[0],
            args: cmd.sublist(1),
            flags: 'n/a(open)',
            context: 'manual-update-dmg');
        setState(() => updateStatus =
            'Disk image opened — drag FileNamerAI into Applications to update, then relaunch it.');
      } else {
        final proc =
            await Process.start(path, [], mode: ProcessStartMode.detached);
        _logSpawn(
            pid: proc.pid,
            exe: path,
            args: const [],
            flags: 'DETACHED_PROCESS(0x8,gui)',
            context: 'manual-update-installer');
        diag.flush();
        exit(0);
      }
    } catch (_) {
      setState(() =>
          updateStatus = 'Could not open $path — install it manually.');
    }
  }

  Future<void> _openReleasesPage() =>
      _openUrl('https://github.com/shawnrodis/FileNamerAI/releases/latest');

  Future<void> _dismissChangelog() async {
    _logAction('dismiss-changelog', 'hit');
    final fp = _changelogFingerprint;
    setState(() {
      _changelogVersion = '';
      _changelogNotes = '';
      _changelogFingerprint = '';
    });
    if (fp.isNotEmpty) {
      _updateState.dismissedChangelogFingerprint = fp;
      await saveUpdateState(_updateState);
    }
  }

  /// Timestamped diagnostic export in the Downloads known
  /// folder (resolved by the Rust core, never hardcoded),
  /// ready to upload. Also fired automatically on update
  /// failure and missing/quarantine-suspected files.
  File? _exportDiagnosticsToDownloads(String reason) {
    diag.flush();
    _lastUpdateStatus = updateStatus;
    final file = writeDiagnosticsExport(
      dir: _downloadsDir(),
      appName: 'FileNamerAI',
      version: appVersion,
      reason: reason,
      logText: diag.readAll(),
      healthLine: _healthLine(updateStatus),
    );
    diag.log(file != null
        ? 'diagnostics export written to '
            'Downloads/${p.basename(file.path)} reason=$reason'
        : 'diagnostics export to Downloads failed reason=$reason');
    diag.flush();
    return file;
  }

  Future<void> _exportDiagnosticsLog() async {
    _logAction('export-log-downloads', 'hit');
    final file = _exportDiagnosticsToDownloads('manual export');
    setState(() => _diagStatus = file != null
        ? 'Saved ${p.basename(file.path)} in Downloads — '
            'upload that file.'
        : 'Could not write the diagnostics export to Downloads.');
  }

  Future<void> _copyDiagnosticsLog() async {
    _logAction('copy-log', 'hit');
    try {
      _lastUpdateStatus = updateStatus;
      final text = diag.copyText(healthLine: _healthLine(updateStatus));
      if (text.isEmpty) {
        setState(() => _diagStatus = 'Log is empty — nothing to copy yet.');
        return;
      }
      await Clipboard.setData(ClipboardData(text: text));
      final back = await Clipboard.getData(Clipboard.kTextPlain);
      final ok = back?.text == text;
      diag.log('diagnostics copy: chars=${text.length} '
          'readback=${back?.text?.length ?? 0} ok=$ok');
      diag.flush();
      if (!mounted) return;
      setState(() => _diagStatus = ok
          ? 'Log copied (${text.length} characters, newest lines). '
              'Paste it wherever it was asked for.'
          : 'Copy may not have landed — clipboard readback differed. '
              'Try Copy log again.');
    } catch (e) {
      diag.log('diagnostics copy failed: $e [${errorCodeOf(e)}]');
      if (mounted) {
        setState(() => _diagStatus = 'Could not copy log: $e');
      }
    }
  }

  /// Open a prefilled GitHub issue with the recent log tail.
  /// Nothing is sent by the app (no token, no API call): the
  /// user reviews/edits the form in the browser and submits.
  Future<void> _sendDiagnosticsLog() async {
    _logAction('send-log', 'hit');
    try {
      _lastUpdateStatus = updateStatus;
      final url = buildSendLogIssueUrl(
        repo: 'shawnrodis/FileNamerAI',
        appName: 'File Namer AI',
        version: appVersion,
        os: Platform.operatingSystem,
        logText: redactSensitive(diag.readAll()),
        healthLine: _healthLine(updateStatus),
      );
      await _openUrl(url);
      diag.log('send log: opened prefilled GitHub issue');
      setState(() => _diagStatus =
          'Opened a prefilled GitHub issue — review the log '
          'there, then submit.');
    } catch (e) {
      setState(() => _diagStatus = 'Could not open GitHub issue: $e');
    }
  }

  Future<void> _openDiagnosticsLog() async {
    _logAction('open-log', 'hit');
    try {
      diag.flush();
      final file = File(diag.path);
      if (!await file.exists()) {
        await file.parent.create(recursive: true);
        await file.writeAsString('');
      }
      final String exe;
      final List<String> args;
      final String flags;
      if (Platform.isWindows) {
        // explorer.exe is a GUI program; cmd /c start flashed
        // a console. /select shows the log in its folder.
        exe = 'explorer.exe';
        args = ['/select,${diag.path}'];
        flags = '0(gui_explorer)';
      } else if (Platform.isMacOS) {
        exe = 'open';
        args = [diag.path];
        flags = 'n/a(open)';
      } else {
        exe = 'xdg-open';
        args = [diag.path];
        flags = 'n/a(xdg-open)';
      }
      final proc = await Process.start(exe, args);
      _logSpawn(
          pid: proc.pid,
          exe: exe,
          args: args,
          flags: flags,
          context: 'diagnostics-open-log');
      setState(() => _diagStatus = 'Opened ${diag.path}');
    } catch (e) {
      setState(() => _diagStatus = 'Could not open log: $e');
    }
  }

  Future<void> _checkMenu() async {
    _logAction('check-menu', 'hit');
    if (!Platform.isWindows) return;
    try {
      final installed = RustBridge.menuInstalled();
      diag.log('explorer menu check: ${installed ? 'installed' : 'not installed'}');
      setState(() {
        menuInstalled = installed;
        menuStatus = installed
            ? 'Right-click menu: installed.'
            : 'Right-click menu: not installed.';
      });
    } catch (e) {
      diag.log('explorer menu check failed: $e');
      setState(() => menuStatus = 'Right-click menu: could not check.');
    }
  }

  Future<void> _addMenu() async {
    _logAction('add-menu', 'hit');
    if (!Platform.isWindows) return;
    try {
      await RustBridge.installMenu(Platform.resolvedExecutable);
      diag.log('explorer menu installed');
      diag.flush();
      setState(() => menuStatus = 'Right-click menu: installed.');
      await _checkMenu();
    } catch (e) {
      diag.log('explorer menu install failed: $e');
      setState(() => menuStatus = 'Right-click menu: failed to install ($e).');
    }
  }

  Future<void> _removeMenu() async {
    _logAction('remove-menu', 'hit');
    if (!Platform.isWindows) return;
    try {
      await RustBridge.uninstallMenu();
      diag.log('explorer menu removed');
      diag.flush();
      setState(() => menuStatus = 'Right-click menu: removed.');
      await _checkMenu();
    } catch (e) {
      diag.log('explorer menu remove failed: $e');
      setState(() => menuStatus = 'Right-click menu: failed to remove ($e).');
    }
  }

  @override
  void dispose() {
    SchedulerBinding.instance.removeTimingsCallback(_onFrameTimings);
    WidgetsBinding.instance.removeObserver(this);
    _logSessionEnd('dispose');
    diag.flush();
    _updateTimer?.cancel();
    _deferTimer?.cancel();
    _heartbeatTimer?.cancel();
    _settingsSaveTimer?.cancel();
    _tabs.dispose();
    _settingsScroll.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    // RepaintBoundary wraps the whole window so Settings > Screenshots
    // can capture each tab exactly as shown.
    return RepaintBoundary(
      key: _shotKey,
      child: Scaffold(
        appBar: AppBar(
          title: const Text('File Namer AI'),
          bottom: PreferredSize(
            preferredSize: const Size.fromHeight(40),
            child: Center(
              child: SizedBox(
                width: 240,
                child: TabBar(controller: _tabs, indicatorPadding: const EdgeInsets.symmetric(vertical: 5, horizontal: 5), tabs: const [
                  Tab(text: 'Rename'),
                  Tab(text: 'Settings'),
                ]),
              ),
            ),
          ),
        ),
        body: TabBarView(controller: _tabs, children: [
          _buildRenameTab(),
          _buildSettingsTab(),
        ]),
      ),
    );
  }

  // ---------------------------------------------------------- Screenshots
  // Settings > Screenshots: capture the Rename tab (in whatever state
  // it is staged) and the whole Settings tab top to bottom, as PNGs
  // Stable filenames, overwritten
  // each run, in the Downloads folder.

  Directory _screenshotDir() => _downloadsDir();

  Future<void> _openScreenshotFolder() async {
    _logAction('open-screenshot-folder', 'hit');
    final dir = _screenshotDir();
    try {
      await dir.create(recursive: true);
      final exe = Platform.isWindows ? 'explorer.exe' : 'open';
      final proc = await Process.start(exe, [dir.path]);
      _logSpawn(
          pid: proc.pid,
          exe: exe,
          args: [dir.path],
          flags: Platform.isWindows ? '0(gui_explorer)' : 'n/a(open)',
          context: 'screenshot-open-folder');
    } catch (e) {
      if (mounted) {
        setState(() => _shotStatus = 'Could not open folder: $e');
      }
    }
  }

  Future<void> _captureAllTabs() async {
    _logAction('capture-all', 'hit');
    if (_capturing) return;
    setState(() {
      _capturing = true;
      _shotStatus = '';
    });
    final dir = _screenshotDir();
    var saved = 0;
    final originalTab = _tabs.index;
    final savedOffset =
        _settingsScroll.hasClients ? _settingsScroll.offset : 0.0;
    final wasExpanded = _advancedExpanded;
    try {
      await dir.create(recursive: true);
      Future<void> settle() async {
        await WidgetsBinding.instance.endOfFrame;
        await Future.delayed(const Duration(milliseconds: 120));
        await WidgetsBinding.instance.endOfFrame;
      }

      // Tab switches animate the page swipe even with a zero
      // duration, so wait for the animation to finish (plus a
      // minimum beat) before capturing, or the shot catches both
      // tabs mid-swipe.
      Future<void> waitTab() async {
        final sw = Stopwatch()..start();
        while (_tabs.indexIsChanging &&
            sw.elapsed < const Duration(seconds: 2)) {
          await Future.delayed(const Duration(milliseconds: 30));
        }
        final remaining = const Duration(milliseconds: 600) - sw.elapsed;
        if (remaining > Duration.zero) {
          await Future.delayed(remaining);
        }
        await settle();
      }

      Future<void> shot(String name) async {
        final boundary = _shotKey.currentContext?.findRenderObject()
            as RenderRepaintBoundary?;
        if (boundary == null) return;
        final image = await boundary.toImage(pixelRatio: 2.0);
        final data = await image.toByteData(format: ui.ImageByteFormat.png);
        if (data == null) return;
        await File(p.join(dir.path, name))
            .writeAsBytes(data.buffer.asUint8List());
        saved++;
      }

      // Rename tab, in whatever state it is staged (empty / single /
      // batch), named for that state so staging each one in turn
      // builds the full set without overwriting.
      _tabs.animateTo(0, duration: Duration.zero);
      await waitTab();
      await shot(items.isEmpty
          ? 'rename-empty.png'
          : items.length == 1
              ? 'rename-single.png'
              : 'rename-batch.png');

      // Settings tab with Advanced expanded, scrolled top to bottom.
      if (!wasExpanded) setState(() => _advancedExpanded = true);
      _tabs.animateTo(1, duration: Duration.zero);
      await waitTab();
      var settingsShots = 0;
      if (_settingsScroll.hasClients) {
        var offset = 0.0;
        var i = 1;
        while (true) {
          final pos = _settingsScroll.position;
          final max = pos.maxScrollExtent;
          _settingsScroll.jumpTo(offset.clamp(0.0, max));
          await settle();
          await shot('settings-$i.png');
          i++;
          // Stop once the bottom is visible in the shot just taken;
          // a final clamped step would only duplicate it.
          if (offset + pos.viewportDimension >= max || i > 50) break;
          offset += pos.viewportDimension * 0.92;
          if (offset > max) offset = max;
        }
        settingsShots = i - 1;
      } else {
        await shot('settings-1.png');
        settingsShots = 1;
      }
      // Remove higher-numbered leftovers from a previous, longer
      // capture so an old settings-5.png cannot linger. Downloads
      // is a shared folder, so nothing else is touched.
      for (var n = settingsShots + 1; n <= settingsShots + 20; n++) {
        final stale = File(p.join(dir.path, 'settings-$n.png'));
        try {
          if (await stale.exists()) await stale.delete();
        } catch (_) {}
      }

      if (mounted) {
        setState(
            () => _shotStatus = 'Saved $saved screenshot(s) to ${dir.path}');
      }
      diag.log('screenshot capture: $saved file(s) saved to Downloads');
    } catch (e) {
      diag.log('screenshot capture failed: $e');
      if (mounted) setState(() => _shotStatus = 'Screenshot failed: $e');
    } finally {
      // Put the window back the way it was found.
      if (mounted) {
        if (!wasExpanded) setState(() => _advancedExpanded = false);
        _tabs.animateTo(originalTab, duration: Duration.zero);
        await WidgetsBinding.instance.endOfFrame;
        if (mounted && originalTab == 1 && _settingsScroll.hasClients) {
          final max = _settingsScroll.position.maxScrollExtent;
          _settingsScroll.jumpTo(savedOffset.clamp(0.0, max));
        }
        if (mounted) setState(() => _capturing = false);
      }
    }
  }

  Widget _buildRenameTab() {
    // Single file: egui-style dialog layout. Batch (2+): table layout.
    final single = items.length == 1 ? items.first : null;
    return Center(
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 860),
        child: Column(children: [
      // Post-update changelog toast: shown once after a proven
      // update, dismissible, never again for that build.
      if (_changelogVisible)
        Padding(
          padding: const EdgeInsets.fromLTRB(12, 12, 12, 0),
          child: Card(
            child: Padding(
              padding: const EdgeInsets.all(12),
              child: Row(children: [
                Expanded(
                  child: Text(
                      'Updated to v$_changelogVersion'
                      '${changelogExcerpt(_changelogNotes).isEmpty ? '' : ' — ${changelogExcerpt(_changelogNotes)}'}',
                      style: const TextStyle(fontWeight: FontWeight.bold)),
                ),
                TextButton(
                    onPressed: _dismissChangelog,
                    child: const Text('Dismiss')),
              ]),
            ),
          ),
        ),
      // An update in flight reports here too, not just in
      // Settings — otherwise nobody sees it. No button press is
      // needed; it installs and relaunches itself.
      if (_updateBannerVisible)
        Padding(
          padding: const EdgeInsets.fromLTRB(12, 12, 12, 0),
          child: Card(
            child: Padding(
              padding: const EdgeInsets.all(12),
              child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(children: [
                      Expanded(
                        child: Text(
                            updateDownloading
                                ? 'Downloading v$updateTag… ${(updateProgress * 100).toStringAsFixed(0)}%'
                                : updateStage ??
                                    (updateIsPatch
                                        ? 'Patched build available — v$updateTag was rebuilt since you installed it'
                                        : 'Update available: v$updateTag (you have v$appVersion)'),
                            style:
                                const TextStyle(fontWeight: FontWeight.bold)),
                      ),
                    ]),
                    if (updateManualPath != null) ...[
                      const SizedBox(height: 8),
                      Text(updateStatus),
                      const SizedBox(height: 8),
                      Wrap(spacing: 8, children: [
                        ElevatedButton(
                            onPressed: _openManualUpdate,
                            child: Text(Platform.isMacOS
                                ? 'Open downloaded disk image'
                                : 'Run downloaded installer')),
                        TextButton(
                            onPressed: _openReleasesPage,
                            child: const Text('Open releases page')),
                      ]),
                    ],
                  ]),
            ),
          ),
        ),
      Padding(
        padding: const EdgeInsets.all(12),
        child: DropTarget(
          onDragDone: (detail) async {
            final added =
                await _addPaths(detail.files.map((f) => f.path).toList());
            await _proposeItems(added);
          },
          child: CustomPaint(
            painter: _DashedBorderPainter(),
            child: Container(
              height: 138,
              width: double.infinity,
              decoration: BoxDecoration(
                color: navySidebar,
                borderRadius: BorderRadius.circular(14),
              ),
              child: const Center(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Icon(Icons.cloud_upload_outlined,
                        size: 34, color: accentCyan),
                    SizedBox(height: 10),
                    Text('Drop files here to rename them',
                        textAlign: TextAlign.center,
                        style: TextStyle(
                            fontSize: 15, fontWeight: FontWeight.w600)),
                    SizedBox(height: 4),
                    Text(
                      'One file opens the rename dialog right here. Several files open the batch window.',
                      textAlign: TextAlign.center,
                      style: TextStyle(color: navyMuted),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
      Padding(
        padding: const EdgeInsets.symmetric(horizontal: 12),
        child: Wrap(
            spacing: 8,
            alignment: WrapAlignment.center,
            children: [
          ElevatedButton.icon(
            onPressed: processing ? null : _pickFiles,
            icon: const Icon(Icons.folder_open),
            label: const Text('Add Files'),
          ),
          if (single == null)
            ElevatedButton.icon(
              onPressed: processing ? null : _proposeAll,
              icon: const Icon(Icons.auto_awesome),
              label: const Text('Propose Names'),
            ),
          if (single == null)
            ElevatedButton.icon(
              onPressed: processing ||
                      (items.isNotEmpty &&
                          !items.any((i) =>
                              !i.alreadyCorrect &&
                              i.finalName.isNotEmpty &&
                              i.finalName != i.baseName))
                  ? null
                  : _renameAll,
              icon: const Icon(Icons.drive_file_rename_outline),
              label: const Text('Rename All'),
            ),
          TextButton(
            onPressed: processing
                ? null
                : () {
                    setState(() => items.clear());
                    _setLog('Cleared.');
                  },
            child: const Text('Clear'),
          ),
          if (processing)
            const Padding(
              padding: EdgeInsets.only(left: 8),
              child: SizedBox(
                  width: 20, height: 20, child: CircularProgressIndicator(strokeWidth: 2)),
            ),
        ]),
      ),
      const SizedBox(height: 8),
      Expanded(
        child: items.isEmpty
            ? const Center(child: Column(mainAxisSize: MainAxisSize.min, children: [
                    Icon(Icons.inbox_outlined, size: 30, color: navyMuted),
                    SizedBox(height: 8),
                    Text('No files yet', style: TextStyle(fontSize: 14, fontWeight: FontWeight.w600)),
                    SizedBox(height: 3),
                    Text('Drop files above or use Add Files.', style: TextStyle(color: navyMuted, fontSize: 12.5)),
                  ]))
            : single != null
                ? _buildSingleFileView(single)
                : _buildBatchTable(),
      ),
      Container(
        width: double.infinity,
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
        color: navySidebar,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(processing
                ? 'Working on… $log'
                : renameDone
                    ? 'Done: $lastRenamed renamed • $lastFailed failed.'
                    : log),
            Text(_updateDiagLine,
                style: const TextStyle(color: navyMuted, fontSize: 11.5)),
          ],
        ),
      ),
        ]),
      ),
    );
  }

  Widget _buildSingleFileView(FileItem item) {
    final extLabel = item.ext.isEmpty ? '' : '.${item.ext}';
    return SingleChildScrollView(
      padding: const EdgeInsets.all(16),
      child: Card(
        child: Padding(
          padding: const EdgeInsets.all(16),
          child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Text('File: ${item.baseName}',
            style: const TextStyle(fontWeight: FontWeight.bold)),
        const SizedBox(height: 12),
        if (item.alreadyCorrect)
          Text('✓ Already correctly named as ${item.finalName}',
              style: const TextStyle(color: Color(0xFF34D399))),
        if (item.source.isNotEmpty && !item.alreadyCorrect)
          Text(kindForExt(item.ext) == FileKind.document
              ? 'Source: ${item.source}'
              : 'Date source: ${item.source}'),
        const SizedBox(height: 12),
        const Text('Proposed name (edit if you like):'),
        const SizedBox(height: 6),
        Row(children: [
          Expanded(
            child: TextFormField(
              key: ValueKey('single|${item.file.path}|${item.finalName}'),
              initialValue: item.finalName.isEmpty
                  ? ''
                  : (extLabel.isEmpty || !item.finalName.endsWith(extLabel)
                      ? item.finalName
                      : item.finalName.substring(
                          0, item.finalName.length - extLabel.length)),
              decoration: const InputDecoration(
                border: OutlineInputBorder(),
                isDense: true,
              ),
              onChanged: (v) => item.finalName = '$v$extLabel',
            ),
          ),
          const SizedBox(width: 6),
          Text(extLabel),
        ]),
        const SizedBox(height: 4),
        Text(item.proposed.isEmpty
            ? '— press Propose Names —'
            : 'Proposed: ${item.proposed}'),
        const SizedBox(height: 16),
        Wrap(spacing: 8, children: [
          ElevatedButton(
            onPressed: processing || item.alreadyCorrect
                ? null
                : () async {
                    if (item.proposed.isEmpty) {
                      await _proposeAll();
                    } else {
                      await _renameSingle(item);
                    }
                  },
            child: Text(item.proposed.isEmpty ? 'Propose Names' : 'Rename'),
          ),
          ElevatedButton(
            onPressed: processing
                ? null
                : () async {
                    setState(() {
                      processing = true;
                      renameDone = false;
                    });
                    await _proposeOne(item, reroll: true);
                    // Re-apply already-correct detection for the single file.
                    final stemOk = stripTrailingSuffix(item.stem) ==
                            stripTrailingSuffix(item.proposed) &&
                        item.stem == item.proposed ||
                        stripTrailingSuffix(item.stem) == item.proposed;
                    if (stemOk) {
                      item.alreadyCorrect = true;
                      item.finalName = item.baseName;
                      item.status = 'Already correct — left alone';
                    } else {
                      item.alreadyCorrect = false;
                    }
                    setState(() => processing = false);
                    _setLog('New name proposed.');
                  },
            child: const Text('New name'),
          ),
          TextButton(
            onPressed: processing
                ? null
                : () {
                    setState(() => items.clear());
                    _setLog('Cleared.');
                  },
            child: const Text('Cancel'),
          ),
        ]),
          ]),
        ),
      ),
    );
  }

  Widget _buildBatchTable() {
    // Table-like layout: File | Proposed name | Final name | Source.
    return SingleChildScrollView(
      scrollDirection: Axis.horizontal,
      child: SizedBox(
        width: 920,
        child: SingleChildScrollView(
          child: DataTable(
            columns: const [
              DataColumn(label: Text('File')),
              DataColumn(label: Text('Proposed name')),
              DataColumn(label: Text('Final name')),
              DataColumn(label: Text('Source')),
            ],
            rows: items.map((item) {
              return DataRow(cells: [
                DataCell(SizedBox(
                    width: 220,
                    child: Text(item.baseName, overflow: TextOverflow.ellipsis))),
                DataCell(SizedBox(
                    width: 220,
                    child: Text(
                        item.proposed.isEmpty ? '— press Propose Names —' : item.proposed,
                        overflow: TextOverflow.ellipsis))),
                DataCell(SizedBox(
                  width: 240,
                  child: item.alreadyCorrect
                      ? Text('✓ ${item.finalName}',
                          style: const TextStyle(color: Color(0xFF34D399)))
                      : TextFormField(
                          key: ValueKey('${item.file.path}|${item.finalName}'),
                          initialValue: item.finalName,
                          decoration: const InputDecoration(
                              border: OutlineInputBorder(), isDense: true),
                          onChanged: (v) => item.finalName = v,
                        ),
                )),
                DataCell(SizedBox(
                    width: 180,
                    child: Text(item.source.isNotEmpty ? item.source : item.status,
                        overflow: TextOverflow.ellipsis))),
              ]);
            }).toList(),
          ),
        ),
      ),
    );
  }

  IconData _sectionIcon(String title) {
    switch (title) {
      case 'Check for updates':
        return Icons.sync;
      case 'Local AI (Ollama)':
        return Icons.psychology_outlined;
      case 'Models':
        return Icons.layers_outlined;
      case 'Right-click menu':
        return Icons.mouse_outlined;
      case 'Advanced':
        return Icons.tune;
      case 'Diagnostics':
        return Icons.description_outlined;
      case 'Screenshots':
        return Icons.photo_camera_outlined;
      default:
        return Icons.info_outline;
    }
  }

  Widget _sectionCard(String title, List<Widget> children) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 10),
      child: Card(
        child: Padding(
          padding: const EdgeInsets.fromLTRB(16, 14, 16, 14),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(children: [
                Icon(_sectionIcon(title), color: accentPurple, size: 18),
                const SizedBox(width: 8),
                Text(title,
                    style: const TextStyle(
                        color: navyText,
                        fontSize: 15,
                        fontWeight: FontWeight.w600)),
              ]),
              const SizedBox(height: 8),
              for (var i = 0; i < children.length; i++) ...[
                if (i > 0) const SizedBox(height: 8),
                children[i],
              ],
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildSettingsTab() {
    final sample = formatPhotoName(
        DateTime(2026, 10, 26, 14, 30, 45), settings, true);
    final installed = (String m) =>
        ollamaModels.any((n) => n == m || n.startsWith('$m:'));
    return Align(
      alignment: Alignment.topCenter,
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 860),
        child: ListView(
        controller: _settingsScroll,
        padding: const EdgeInsets.fromLTRB(16, 12, 16, 16),
        children: [
      _sectionCard('Check for updates', [
      Text(_updateDiagLine,
          style: const TextStyle(color: navyMuted, fontSize: 12)),
      Text(updateStatus),
      Row(children: [
        Expanded(
          child: ElevatedButton(
            onPressed: _updaterLocked
                ? null
                : () => _checkUpdates(manual: true),
            child: _updaterButtonChild('Check for updates'),
          ),
        ),
        const SizedBox(width: 8),
        Expanded(
          child: ElevatedButton(
            onPressed: _updaterLocked ? null : _reinstallPatch,
            child: _updaterButtonChild('Reinstall / patch'),
          ),
        ),
      ]),
      Text(
          'You\'re running v$appVersion. Updates are automatic: the app checks GitHub on opening and every ~10 minutes while open (periodic checks defer to Launching Reality while its catalog is fresh) — that check is its only network call besides local Ollama; no files or names are uploaded. '
          '${Platform.isMacOS ? 'A found update downloads the disk image in-app (verified by name, size and SHA-256), swaps the app bundle in place, and relaunches — no press needed. If anything fails, the old version is restored.' : 'A found update downloads the installer in-app (verified by name, size and SHA-256), installs silently over this copy, and relaunches — no press needed. If anything fails, the old version is restored.'} '
          'The download runs silently in the background at a reduced rate, even over a fullscreen game — no prompts, no focus steal; only the restart waits while an operation is already running or another app is fullscreen, and the verified installer is swapped in at that moment.'),
      const Text(
          'Check for updates and Reinstall / patch are the manual path: they install right away, skipping those waits. Reinstall / patch also repairs a broken install.'),
      if (updateManualPath != null) ...[
        const SizedBox(height: 8),
        Wrap(spacing: 8, children: [
          ElevatedButton(
              onPressed: _openManualUpdate,
              child: Text(Platform.isMacOS
                  ? 'Open downloaded disk image'
                  : 'Run downloaded installer')),
          TextButton(
              onPressed: _openReleasesPage,
              child: const Text('Open releases page')),
        ]),
      ],
      if (updateDownloading)
        Text('Downloading… ${(updateProgress * 100).toStringAsFixed(0)}%'),
      if (updateStage != null && !updateDownloading) Text(updateStage!),
      ]),
      _sectionCard('Local AI (Ollama)', [
      const Text('Ollama (documents only — photos/videos never use AI)'),
      TextFormField(
        key: ValueKey('ollamaUrl_$_settingsVersion'),
        initialValue: settings.ollamaUrl,
        decoration: const InputDecoration(labelText: 'Ollama URL'),
        onChanged: (v) {
          settings.ollamaUrl = v;
          _save();
        },
      ),
      TextFormField(
        key: ValueKey('model_$_settingsVersion'),
        initialValue: settings.model,
        decoration: const InputDecoration(labelText: 'Model (naming documents)'),
        onChanged: (v) {
          settings.model = v;
          _save();
        },
      ),
      TextFormField(
        key: ValueKey('visionModel_$_settingsVersion'),
        initialValue: settings.visionModel,
        decoration: const InputDecoration(labelText: 'Vision model (PDF OCR)'),
        onChanged: (v) {
          settings.visionModel = v;
          _save();
        },
      ),
      SwitchListTile(
        title: const Text('Force AI OCR for PDFs'),
        subtitle: const Text(
            'Use Ollama vision OCR even when a PDF already has a text layer. Off = OCR only for image-only PDFs.'),
        value: settings.forceOcr,
        onChanged: (v) {
          setState(() => settings.forceOcr = v);
          _save();
        },
      ),
      SwitchListTile(
        title: const Text('Append date to document names'),
        subtitle: const Text(
            'Documents get _DD-Mon-YYYY, checked against the document itself.'),
        value: settings.appendDate,
        onChanged: (v) {
          setState(() => settings.appendDate = v);
          _save();
        },
      ),
      SwitchListTile(
        title: const Text('Never add dates to document names'),
        subtitle: const Text(
            'Overrides "Append date" above: document names keep their stem, no date added.'),
        value: settings.neverDates,
        onChanged: (v) {
          setState(() => settings.neverDates = v);
          _save();
        },
      ),
      const SizedBox(height: 8),
      ElevatedButton(
        onPressed: () async {
          await _save();
          setState(() => settingsStatus = 'Settings saved.');
        },
        child: const Text('Save settings'),
      ),
      if (settingsStatus.isNotEmpty) Text(settingsStatus),
      const Text(
          'First-time setup: install Ollama from ollama.com, start it, then download the models in the Models section below — no terminal needed.'),
      ]),
      // (c) Models — consolidated: one row per configured model
      // (naming documents / PDF OCR) with its installed state, plus
      // a single line for any extra models Ollama happens to have.
      // Previously this section listed the same models three times:
      // an "Installed: ..." log line, a full installed list with a
      // misleading Download button on already-installed models, and
      // the per-model rows. The log line now only carries
      // pull/installer progress and results.
      _sectionCard('Models', [
      const Text(
          'Names are edited above in Local AI. This is what Ollama actually has installed — download right here, no terminal needed.'),
      Text('Status: $ollamaStatus'),
      if (ollamaSetupLog.isNotEmpty) Text(ollamaSetupLog),
      if (ollamaModels
          .where((n) => ![settings.model, settings.visionModel]
              .any((m) => n == m || n.startsWith('$m:')))
          .isNotEmpty)
        Text(
            'Also installed: ${ollamaModels.where((n) => ![settings.model, settings.visionModel].any((m) => n == m || n.startsWith('$m:'))).join(', ')}'),
      Wrap(spacing: 8, children: [
        ElevatedButton(
          onPressed: ollamaBusy ? null : _checkOllama,
          child: const Text('Refresh'),
        ),
        ElevatedButton(
          onPressed: ollamaBusy ? null : _downloadOllama,
          child: const Text('Download & Install Ollama'),
        ),
        ElevatedButton(
          onPressed: ollamaBusy ? null : _downloadMissingModels,
          child: const Text('Download missing models'),
        ),
      ]),
      const SizedBox(height: 8),
      // Per-model rows for the naming + vision models, like egui.
      for (final m in [settings.model, settings.visionModel])
        Row(children: [
          Expanded(
              child: Text(
                  '$m (${m == settings.model ? 'naming documents' : 'PDF OCR'})')),
          Text(installed(m) ? 'Installed' : 'Not installed'),
          const SizedBox(width: 8),
          TextButton(
            onPressed: ollamaBusy ? null : () => _pullModel(m),
            // "Download" on an installed model was misleading — it
            // re-pulls. Say so when that is what it does.
            child: Text(installed(m) ? 'Re-download' : 'Download'),
          ),
        ]),
      if (!Platform.isWindows)
        const SizedBox(height: 4),
      ]),
      _sectionCard('Right-click menu', [
      if (Platform.isWindows) ...[
        Text(menuStatus),
        Wrap(spacing: 8, children: [
          ElevatedButton(
            onPressed: _addMenu,
            child: const Text('Add to right-click menu'),
          ),
          ElevatedButton(
            onPressed: _removeMenu,
            child: const Text('Remove from right-click menu'),
          ),
          TextButton(
            onPressed: _checkMenu,
            child: const Text('Check'),
          ),
        ]),
        const Text(
            'Note: on Windows 11 the item lives under "Show more options". You can also drag files onto this window to rename them.'),
      ] else
        const Text(
            'Right-click menu integration is Windows-only. On Mac, drag files onto this window to rename them — one file opens the rename dialog here, several open the batch window.'),
      ]),
      _sectionCard('Advanced', [
      ExpansionTile(
        // Keyed on the expanded flag so the screenshot capture can
        // force it open (and restore it) deterministically.
        key: ValueKey('advanced-$_advancedExpanded'),
        initiallyExpanded: _advancedExpanded,
        onExpansionChanged: (v) => _advancedExpanded = v,
        title: const Text('Advanced photo/video naming'),
        children: [
          const Text(
              'These change how photos and videos are named. Defaults reproduce the current logic — change nothing and nothing changes. Save settings (above) or Reset to defaults saves these too.'),
          const SizedBox(height: 10),
          DropdownButtonFormField<String>(
            value: settings.dateOrder,
            decoration: const InputDecoration(labelText: 'Date order'),
            items: const [
              DropdownMenuItem(value: 'MM-DD-YY', child: Text('MM-DD-YY')),
              DropdownMenuItem(value: 'DD-MM-YY', child: Text('DD-MM-YY')),
              DropdownMenuItem(value: 'YY-MM-DD', child: Text('YY-MM-DD')),
            ],
            onChanged: (v) {
              if (v != null) setState(() => settings.dateOrder = v);
              _save();
            },
          ),
          const SizedBox(height: 10),
          TextFormField(
            key: ValueKey('separator_$_settingsVersion'),
            initialValue: settings.separator,
            decoration: const InputDecoration(labelText: 'Separator'),
            onChanged: (v) {
              settings.separator = v;
              _save();
            },
          ),
          const SizedBox(height: 2),
          SwitchListTile(
            title: const Text('Include time'),
            value: settings.timeOn,
            onChanged: (v) {
              setState(() => settings.timeOn = v);
              _save();
            },
          ),
          const SizedBox(height: 10),
          DropdownButtonFormField<String>(
            value: settings.secondsRule,
            decoration: const InputDecoration(labelText: 'Seconds rule'),
            items: const [
              DropdownMenuItem(
                  value: 'auto',
                  child: Text('Auto (EXIF keeps seconds, others :00)')),
              DropdownMenuItem(
                  value: 'keep', child: Text('Always keep seconds')),
              DropdownMenuItem(
                  value: 'truncate', child: Text('Always truncate to :00')),
            ],
            onChanged: (v) {
              if (v != null) setState(() => settings.secondsRule = v);
              _save();
            },
          ),
          const SizedBox(height: 10),
          DropdownButtonFormField<String>(
            value: settings.timestampSource,
            decoration: const InputDecoration(labelText: 'Timestamp source'),
            items: const [
              DropdownMenuItem(value: 'earliest', child: Text('Earliest')),
              DropdownMenuItem(value: 'latest', child: Text('Latest')),
              DropdownMenuItem(
                  value: 'exif-only',
                  child: Text('EXIF-only (fallback: file date)')),
            ],
            onChanged: (v) {
              if (v != null) setState(() => settings.timestampSource = v);
              _save();
            },
          ),
          const SizedBox(height: 10),
          DropdownButtonFormField<String>(
            value: settings.collisionStyle,
            decoration: const InputDecoration(labelText: 'Collision suffix style'),
            items: const [
              DropdownMenuItem(value: '_1', child: Text('_1')),
              DropdownMenuItem(value: '-1', child: Text('-1')),
              DropdownMenuItem(value: '(1)', child: Text('(1)')),
            ],
            onChanged: (v) {
              if (v != null) setState(() => settings.collisionStyle = v);
              _save();
            },
          ),
          const SizedBox(height: 10),
          TextFormField(
            key: ValueKey('prefix_$_settingsVersion'),
            initialValue: settings.prefix,
            decoration: const InputDecoration(labelText: 'Prefix'),
            onChanged: (v) {
              settings.prefix = v;
              _save();
            },
          ),
          const SizedBox(height: 10),
          TextFormField(
            key: ValueKey('suffix_$_settingsVersion'),
            initialValue: settings.suffix,
            decoration: const InputDecoration(labelText: 'Suffix'),
            onChanged: (v) {
              settings.suffix = v;
              _save();
            },
          ),
          const SizedBox(height: 12),
          Text(
              'Live preview (sample 26 Oct 2026, 14:30:45, with EXIF): $sample'),
          const SizedBox(height: 8),
          Text(
              'Document preview: Example Document_${formatDocDate(DateTime(2026, 10, 26))}'),
          const SizedBox(height: 12),
          ElevatedButton.icon(
            onPressed: _resetSettings,
            icon: const Icon(Icons.restore),
            label: const Text('Reset to defaults'),
          ),
          const Text(
              'Reset restores all settings above to their defaults and saves them.'),
          const Text(
              'Note: Save settings (in Local AI above) also saves these. The collision suffix only affects date names — AI document names still use _1.'),
        ],
      ),
      ]),
      _sectionCard('How photos and videos are named', [
      const Text(
          '• By default, photos with a real Date Taken in EXIF keep full seconds (MM-DD-YY-HH-MM-SS).'),
      const Text(
          '• By default, photos without real Date Taken (screenshots, chat downloads) are truncated to the minute (:00 seconds).'),
      const Text(
          '• By default, videos use the embedded media-created date, always truncated to the minute (:00).'),
      const Text(
          '• By default, if the dates disagree, the earliest one wins (EXIF/media date, file Created, file Modified). Note: naming uses the Rust core, so file Created time works exactly like egui.'),
      const Text(
          '• Two files sharing a timestamp get a collision suffix (_1, _2 by default); already-correct names are left alone.'),
      const Text(
          '• The Advanced photo/video naming section above can change any of these defaults.'),
      const SizedBox(height: 16),
      const Text(
        'Notes: Mac build ships as a universal DMG since v1.4.5. Automatic update (v1.4.13): checks GitHub on opening and every ~10 minutes while open and installs itself — no press needed (silent installer on Windows, bundle swap on Mac, rollback if anything fails, restart waits while busy/fullscreen). Check for updates and Reinstall / patch in Settings install right away. AI OCR for image-only PDFs now works via the Rust core (Ollama vision model), and file Created time works via Rust. Settings are saved on disk and reloaded on launch.',
        style: TextStyle(color: navyMuted),
      ),
      ]),
      _sectionCard('Diagnostics', [
      SwitchListTile(
        title: const Text('Enable diagnostics logging'),
        subtitle: const Text(
            'Keeps a small rotating log (startup, updates, rename results, Ollama results — file names only, never file contents) so problems can be diagnosed after the fact.'),
        value: settings.diagnosticsLogging,
        onChanged: (v) {
          setState(() => settings.diagnosticsLogging = v);
          diag.setEnabled(v);
          _save();
        },
      ),
      if (diag.path.isNotEmpty) Text('Log file: ${diag.path}'),
      Wrap(spacing: 8, children: [
        ElevatedButton.icon(
          onPressed: _copyDiagnosticsLog,
          icon: const Icon(Icons.content_copy),
          label: const Text('Copy log'),
        ),
        ElevatedButton.icon(
          onPressed: _openDiagnosticsLog,
          icon: const Icon(Icons.description),
          label: const Text('Open log'),
        ),
        ElevatedButton.icon(
          onPressed: _exportDiagnosticsLog,
          icon: const Icon(Icons.download),
          label: const Text('Export log to Downloads'),
        ),
        ElevatedButton.icon(
          onPressed: _sendDiagnosticsLog,
          icon: const Icon(Icons.send),
          label: const Text('Send log'),
        ),
      ]),
      if (_diagStatus.isNotEmpty) Text(_diagStatus),
      ]),
      _sectionCard('Screenshots', [
      const Text(
          'Capture the Rename tab (as currently staged — empty, single file, or batch) and every part of Settings, scrolled top to bottom with Advanced expanded. Saved as PNGs in your Downloads folder, overwriting previous captures.'),
      Wrap(spacing: 8, children: [
        ElevatedButton.icon(
          onPressed: processing ? null : _captureAllTabs,
          icon: const Icon(Icons.photo_camera),
          label: const Text('Capture all tabs'),
        ),
        TextButton(
          onPressed: _openScreenshotFolder,
          child: const Text('Open folder'),
        ),
      ]),
      if (_shotStatus.isNotEmpty) Text(_shotStatus),
      ]),
      if (!_settingsLoaded) const Text('Loading saved settings…'),
        ]),
      ),
    );
  }
}


class _DashedBorderPainter extends CustomPainter {
  @override
  void paint(Canvas canvas, Size size) {
    final paint = Paint()
      ..color = accentCyan
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1.6;
    final rrect = RRect.fromRectAndRadius(
        Offset.zero & size, const Radius.circular(14));
    final path = Path()..addRRect(rrect);
    for (final metric in path.computeMetrics()) {
      var distance = 0.0;
      while (distance < metric.length) {
        final next = distance + 7;
        canvas.drawPath(
            metric.extractPath(distance, next.clamp(0, metric.length)),
            paint);
        distance = next + 5;
      }
    }
  }

  @override
  bool shouldRepaint(covariant CustomPainter oldDelegate) => false;
}
