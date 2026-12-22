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
// ad-hoc signed). Automatic update (v1.4.12, modeled on Homestead):
// on-opening GitHub check — the app's only network call besides
// local Ollama, nothing is uploaded — with same-version patch
// detection via the release asset fingerprint, per-asset dismiss,
// SHA-256-verified download, silent NSIS install + relaunch on
// Windows, and bundle-swap + quarantine strip + rollback on macOS,
// with manual reinstall as the fallback. AI OCR for image-only PDFs works via the Rust core
// (Ollama vision model), with a Force AI OCR toggle in Settings.
// Diagnostics: rotating log in the app-support folder (Settings >
// Diagnostics, on by default, Copy log / Open log) covering
// startup, updates, rename batches, Ollama results, and quick
// rename — basenames only, never file contents. Windows right-click menu
// install/remove is implemented via per-user HKCU reg commands. File "Created" time is NOT exposed by Dart's FileStat
// on all platforms, so the earliest-timestamp rule uses EXIF DateTimeOriginal
// + file Modified here; on Windows that is usually the closest available
// equivalent. EXIF parsing here covers JPEG (the common case); PNG/HEIC
// files fall back to Modified and therefore truncate seconds, per the rule
// for photos without a real DateTimeOriginal.

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:crypto/crypto.dart' as crypto;
import 'package:desktop_drop/desktop_drop.dart';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter/rendering.dart';
import 'package:http/http.dart' as http;
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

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
const String appVersion = '1.4.12';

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

Future<File> _settingsFile() async {
  final dir = await getApplicationSupportDirectory();
  await dir.create(recursive: true);
  return File(p.join(dir.path, 'filenamer_ai_flutter_settings.json'));
}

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

Future<void> saveSettings(Settings s) async {
  try {
    final f = await _settingsFile();
    await f.writeAsString(jsonEncode(s.toJson()));
  } catch (_) {}
}

// -------------------------------------------------------- diagnostics
//
// One rotating log (lib/diagnostics.dart) in the app-support
// folder next to the settings file, falling back to the temp
// folder if app support is unavailable. Quick rename writes to
// the same log. Logging never throws and never blocks renaming.

final DiagnosticsLog diag = DiagnosticsLog();

Future<File> _diagnosticsFile() async {
  try {
    final dir = await getApplicationSupportDirectory();
    await dir.create(recursive: true);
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
  } catch (_) {}
}

// ------------------------------------------------------- update state
//
// Auto-update bookkeeping, kept apart from Settings so Reset to
// defaults cannot wipe it (mirrors Homestead's cfg.update):
//  - installedFingerprint: fingerprint (name|size|updated_at|
//    digest) of the release asset this install came from. Same
//    version + different latest fingerprint = patched build.
//  - dismissedFingerprint: the exact asset the user dismissed;
//    that asset stays quiet, a re-uploaded one is offered again.
// The pending/installed marker files bridge the quit-and-relaunch
// gap: before installing, the new fingerprint is written to the
// pending marker; the Windows .bat / macOS helper promotes it to
// the installed marker only after a successful install, and
// deletes it on failure/rollback — so the next launch records
// exactly what actually landed, and a rolled-back update is
// offered again instead of being silently swallowed.

class UpdateState {
  String installedFingerprint;
  String dismissedFingerprint;
  UpdateState({this.installedFingerprint = '', this.dismissedFingerprint = ''});
}

Future<Directory> _updateStateDir() async {
  final dir = await getApplicationSupportDirectory();
  await dir.create(recursive: true);
  return dir;
}

Future<File> _updateStateFile() async =>
    File(p.join((await _updateStateDir()).path, 'filenamer_update_state.json'));

Future<File> _pendingMarkerFile() async =>
    File(p.join((await _updateStateDir()).path, 'filenamer_update_pending.txt'));

Future<File> _installedMarkerFile() async => File(
    p.join((await _updateStateDir()).path, 'filenamer_update_installed.txt'));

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
    }
  } catch (_) {}
  try {
    final marker = await _installedMarkerFile();
    final pending = await _pendingMarkerFile();
    if (await marker.exists()) {
      // A self-update landed since last launch: record its asset
      // fingerprint as installed and clear any dismiss of it.
      final fp = (await marker.readAsString()).trim();
      if (fp.isNotEmpty) {
        state.installedFingerprint = fp;
        if (state.dismissedFingerprint == fp) {
          state.dismissedFingerprint = '';
        }
      }
      await marker.delete();
      if (await pending.exists()) await pending.delete();
      await saveUpdateState(state);
    } else if (await pending.exists()) {
      // A pending marker with no promotion means the install
      // failed or rolled back (or never ran): drop it so the
      // update is offered again on this launch's check.
      await pending.delete();
    }
  } catch (_) {}
  return state;
}

Future<void> saveUpdateState(UpdateState state) async {
  try {
    final f = await _updateStateFile();
    await f.writeAsString(jsonEncode({
      'installedFingerprint': state.installedFingerprint,
      'dismissedFingerprint': state.dismissedFingerprint,
    }));
  } catch (_) {}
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
    log('start v$appVersion on ${Platform.operatingSystem} '
        '${Platform.operatingSystemVersion}, ${files.length} file(s)');
    final configJson = jsonEncode(settings.toJson());
    final items = files.map((f) => FileItem(File(f))).toList();
    for (final item in items) {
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
    }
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
    log('done: $renamed of ${items.length} renamed');
  } catch (e) {
    log('failed: $e');
  }
  diag.flush();
}

Future<void> main(List<String> args) async {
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

class FileNamerApp extends StatelessWidget {
  final List<String> initialPaths;
  const FileNamerApp({super.key, this.initialPaths = const []});

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'File Namer AI',
      theme: _blueCardTheme(),
      darkTheme: _blueCardTheme(),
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
    with SingleTickerProviderStateMixin {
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
  bool updateIsPatch = false;
  bool updateDownloading = false;
  double updateProgress = 0;
  String? updateStage;
  String? updateManualPath;
  UpdateState _updateState = UpdateState();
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

  // The banner is silenced only for the exact asset the user
  // dismissed (persisted per fingerprint); Settings still offers
  // Update now for it, and a patched/re-uploaded asset re-offers.
  bool get _updateBannerDismissed =>
      updateFingerprint.isNotEmpty &&
      updateFingerprint == _updateState.dismissedFingerprint;

  bool get _updateBannerVisible =>
      updateTag != null &&
      (!_updateBannerDismissed ||
          updateDownloading ||
          updateStage != null ||
          updateManualPath != null);

  @override
  void initState() {
    super.initState();
    _tabs = TabController(length: 2, vsync: this);
    loadSettings().then((s) async {
      await _initDiagnostics(s);
      diag.log('startup v$appVersion on ${Platform.operatingSystem} '
          '${Platform.operatingSystemVersion}, '
          '${widget.initialPaths.length} file(s) passed in');
      diag.flush();
      if (!mounted) return;
      setState(() {
        settings = s;
        _settingsLoaded = true;
      });
      // On-opening update check (every app checks upon opening),
      // after the persisted update state loads so the patch
      // baseline and per-asset dismiss are known before deciding.
      _updateState = await loadUpdateState();
      _checkUpdates();
      if (widget.initialPaths.isNotEmpty) {
        final added = await _addPaths(widget.initialPaths);
        await _proposeItems(added);
      }
    });
    if (Platform.isWindows) _checkMenu();
  }

  Future<void> _save() => saveSettings(settings);

  Future<void> _resetSettings() async {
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
    setState(() {
      ollamaBusy = true;
      ollamaStatus = 'Checking…';
    });
    try {
      final models = await RustBridge.checkModels(settings.ollamaUrl);
      diag.log('ollama check ok: ${models.length} model(s) installed '
          '(${models.join(', ')})');
      diag.flush();
      setState(() {
        ollamaModels = models;
        ollamaStatus = 'Ollama running — ${models.length} model(s) installed';
        ollamaSetupLog = '';
      });
    } catch (e) {
      diag.log('ollama check failed: $e');
      diag.flush();
      setState(() {
        ollamaStatus = 'Ollama not running / not installed';
        ollamaModels = [];
      });
    }
    setState(() => ollamaBusy = false);
  }

  Future<void> _openOllamaSite() async {
    try {
      if (Platform.isWindows) {
        await Process.start('cmd', ['/c', 'start', '', 'https://ollama.com']);
      } else if (Platform.isMacOS) {
        await Process.start('open', ['https://ollama.com']);
      } else {
        await Process.start('xdg-open', ['https://ollama.com']);
      }
    } catch (_) {}
  }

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
      await Process.start(path, []);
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
    try {
      await RustBridge.pullModel(settings.ollamaUrl, model);
      diag.log('ollama pull ok: model $model');
      diag.flush();
      setState(() => ollamaSetupLog = 'Pulled $model.');
      await _checkOllama();
    } catch (e) {
      diag.log('ollama pull failed: model $model ($e)');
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
    for (final path in paths) {
      final f = File(path);
      if (!await f.exists()) continue;
      if (items.any((it) => it.file.path == path)) continue;
      final item = FileItem(f);
      items.add(item);
      added.add(item);
    }
    setState(() {});
    _setLog(added.isNotEmpty ? 'Added ${added.length} file(s).' : 'No new files added.');
    return added;
  }

  Future<void> _pickFiles() async {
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
    try {
      item.status = 'Proposing…';
      setState(() {});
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
            '${item.baseName}${reroll ? ' (re-roll)' : ''}');
        item.status = reroll ? 'Re-rolled' : 'AI named';
        item.source = item.status;
        item.proposeError = false;
      } else {
        item.proposed = item.stem;
        diag.log('propose failed: ${item.baseName} '
            '(${(result['error'] as String?) ?? kind})');
        item.status = (result['error'] as String?) ?? 'Naming failed';
        item.source = '';
        item.proposeError = true;
      }
    } catch (e) {
      item.proposed = item.stem;
      diag.log('propose failed: ${item.baseName} ($e)');
      item.status = 'Error: $e';
      item.source = '';
      item.proposeError = true;
    }
    item.finalName = item.proposed +
        (item.ext.isEmpty ? '' : '.${item.ext}');
  }

  Future<void> _proposeItems(List<FileItem> toPropose) async {
    if (toPropose.isEmpty) return;
    setState(() {
      processing = true;
      renameDone = false;
    });
    for (final item in toPropose) {
      await _proposeOne(item);
    }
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
    diag.log('propose batch: ${items.length} file(s), $toRename to '
        'rename, $alreadyNamed already named, $errors error(s)');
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
      diag.log('rename failed: ${item.baseName} ($e)');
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
    var renamed = 0;
    var failed = 0;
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
        diag.log('rename failed: ${item.baseName} ($e)');
        failed++;
      }
    }
    setState(() {
      processing = false;
      lastRenamed = renamed;
      lastFailed = failed;
      renameDone = true;
    });
    diag.log('rename batch done: $renamed renamed, $failed failed, '
        '$skipped skipped');
    diag.flush();
    _setLog('Done: $renamed renamed • $failed failed. (Skipped: $skipped.)'
        '${blockedDuplicates ? ' Duplicate final names were blocked, not overwritten.' : ''}');
  }

  // ---------------------------------------------------------- updates
  //
  // Modeled on Homestead's updater: check GitHub's latest release
  // on opening, compare versions numerically, detect same-version
  // patched builds by asset fingerprint, dismiss per asset, verify
  // the download (exact name/size + SHA-256 when GitHub reports a
  // digest), then install automatically — silent NSIS + relaunch
  // on Windows, bundle swap + quarantine strip + rollback on
  // macOS — with manual reinstall as the fallback. This check is
  // the app's only network call besides local Ollama; no files or
  // names are uploaded.

  /// Fetch the latest release and this platform's exact asset.
  /// Throws a StateError with a user-readable message on failure.
  Future<({String tag, Map<String, dynamic> asset, String expected})>
      _fetchLatestRelease() async {
    final resp = await http.get(
      Uri.parse(
          'https://api.github.com/repos/shawnrodis/FileNamerAI/releases/latest'),
      headers: {
        'User-Agent': 'FileNamerAI',
        'Accept': 'application/vnd.github+json'
      },
    ).timeout(const Duration(seconds: 15));
    if (resp.statusCode != 200) {
      throw StateError('HTTP ${resp.statusCode}');
    }
    final body = jsonDecode(resp.body) as Map<String, dynamic>;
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
      throw StateError('update file $expected not found on the releases page');
    }
    return (tag: tag, asset: asset, expected: expected);
  }

  void _recordLatestAsset(
      String tag, Map<String, dynamic> asset, String expected) {
    updateTag = tag;
    updateAssetUrl = (asset['browser_download_url'] as String?) ?? '';
    updateAssetName = expected;
    updateAssetSize = (asset['size'] as int?) ?? 0;
    updateAssetDigest = (asset['digest'] as String?) ?? '';
    updateFingerprint = fingerprintFromAsset(asset);
  }

  void _clearLatestAsset() {
    updateTag = null;
    updateAssetUrl = '';
    updateAssetName = '';
    updateAssetSize = 0;
    updateAssetDigest = '';
    updateFingerprint = '';
    updateIsPatch = false;
    updateManualPath = null;
    updateStage = null;
  }

  Future<void> _checkUpdates() async {
    setState(() {
      updateChecking = true;
      updateStatus = 'Checking…';
      _clearLatestAsset();
    });
    try {
      final latest = await _fetchLatestRelease();
      final tag = latest.tag;
      final fingerprint = fingerprintFromAsset(latest.asset);
      // First check with patch detection on this version: the
      // current release asset is the baseline, so only a later
      // same-version re-upload counts as a patched build.
      if (updateVersionSame(tag, appVersion) &&
          (_updateState.installedFingerprint.isEmpty ||
              !_updateState.installedFingerprint.startsWith(
                  '${expectedUpdateAssetName(appVersion, Platform.isMacOS)}|'))) {
        _updateState.installedFingerprint = fingerprint;
        await saveUpdateState(_updateState);
      }
      final newer = updateVersionNewer(tag, appVersion);
      final patched = patchAvailable(
        latestVersion: tag,
        currentVersion: appVersion,
        installedFingerprint: _updateState.installedFingerprint,
        dismissedFingerprint: _updateState.dismissedFingerprint,
        latestFingerprint: fingerprint,
      );
      // A dismissed patch still records the asset so Settings can
      // offer Update now; only the banner stays quiet.
      final dismissedPatch = updateVersionSame(tag, appVersion) &&
          _updateState.installedFingerprint.isNotEmpty &&
          fingerprint != _updateState.installedFingerprint &&
          fingerprint == _updateState.dismissedFingerprint;
      diag.log('update check: latest v$tag, running v$appVersion, '
          '${newer ? 'newer version available' : patched ? 'patched build available' : dismissedPatch ? 'patched build available (dismissed)' : 'up to date'}');
      diag.flush();
      setState(() {
        if (newer || patched || dismissedPatch) {
          _recordLatestAsset(tag, latest.asset, latest.expected);
          updateIsPatch = patched || dismissedPatch;
          updateStatus = updateIsPatch
              ? 'Patched build available — v$tag was rebuilt since you installed it.'
              : 'Update available: v$tag (you have v$appVersion).';
        } else {
          updateStatus = 'Up to date (v$appVersion).';
        }
      });
    } catch (e) {
      final msg = e is StateError ? e.message : '$e';
      diag.log('update check failed: $msg');
      diag.flush();
      setState(() => updateStatus = 'Could not check for updates ($msg).');
    }
    setState(() => updateChecking = false);
  }

  Future<void> _dismissUpdate() async {
    if (updateFingerprint.isEmpty) return;
    diag.log('update dismissed: v$updateTag build $updateFingerprint');
    diag.flush();
    _updateState.dismissedFingerprint = updateFingerprint;
    await saveUpdateState(_updateState);
    setState(() => updateStatus =
        'Dismissed — this exact build will not be offered again. '
        'Update now in Settings still works, and a newer or patched build will be offered.');
  }

  // Reinstall / patch: download the latest release and install it
  // over this copy, even when it is the same version — the repair
  // path for a broken install, and the manual fallback when an
  // automatic update fails. A newer release simply updates; an
  // older one is refused so a reinstall can never downgrade.
  Future<void> _reinstallPatch() async {
    setState(() {
      updateChecking = true;
      updateStatus = 'Preparing reinstall…';
      _clearLatestAsset();
    });
    try {
      final latest = await _fetchLatestRelease();
      final tag = latest.tag;
      if (updateVersionNewer(appVersion, tag)) {
        diag.log('reinstall skipped: latest v$tag is older than '
            'running v$appVersion');
        diag.flush();
        setState(() => updateStatus =
            'Latest release is v$tag, older than your v$appVersion — reinstall skipped so it cannot downgrade you.');
      } else {
        setState(() {
          _recordLatestAsset(tag, latest.asset, latest.expected);
          updateIsPatch = updateVersionSame(tag, appVersion);
          updateStatus = updateVersionNewer(tag, appVersion)
              ? 'Installing v$tag (you have v$appVersion) — downloading…'
              : 'Reinstalling v$tag over this copy — downloading…';
        });
        setState(() => updateChecking = false);
        await _downloadAndInstallUpdate();
        return;
      }
    } catch (e) {
      final msg = e is StateError ? e.message : '$e';
      diag.log('reinstall prepare failed: $msg');
      diag.flush();
      setState(() => updateStatus = 'Could not prepare reinstall ($msg).');
    }
    setState(() => updateChecking = false);
  }

  Future<void> _downloadAndInstallUpdate() async {
    if (updateAssetUrl.isEmpty || updateAssetName.isEmpty) return;
    setState(() {
      updateDownloading = true;
      updateProgress = 0;
      updateStage = null;
      updateManualPath = null;
    });
    try {
      final req =
          await http.Client().send(http.Request('GET', Uri.parse(updateAssetUrl)));
      if (req.statusCode != 200) throw StateError('HTTP ${req.statusCode}');
      final total = req.contentLength ?? updateAssetSize;
      final chunks = <int>[];
      var got = 0;
      await for (final chunk in req.stream) {
        chunks.addAll(chunk);
        got += chunk.length;
        if (total > 0 && mounted) {
          setState(() => updateProgress = got / total);
        }
      }
      // Verify before anything runs: exact size, Windows MZ header,
      // and SHA-256 against the digest GitHub reported (when it
      // reported one). A redirect/error page or truncated file
      // must never be installed, and must never exit the app.
      if (chunks.isEmpty) throw StateError('download was empty');
      if (updateAssetSize <= 0) {
        throw StateError('release reported no size — download it manually');
      }
      if (got != updateAssetSize) {
        throw StateError(
            'downloaded size $got does not match release size $updateAssetSize');
      }
      if (total > 0 && got != total) {
        throw StateError('download truncated ($got of $total bytes)');
      }
      if (!Platform.isMacOS &&
          !(chunks.length >= 2 && chunks[0] == 0x4D && chunks[1] == 0x5A)) {
        throw StateError('downloaded installer failed verification');
      }
      final actualSha = crypto.sha256.convert(chunks).toString();
      if (!sha256Matches(updateAssetDigest, actualSha)) {
        throw StateError('downloaded file failed SHA-256 verification');
      }
      final dest = File(p.join(Directory.systemTemp.path, updateAssetName));
      await dest.writeAsBytes(chunks);
      diag.log('update download verified: $updateAssetName '
          '($got bytes, SHA-256 ok), installing v$updateTag');
      diag.flush();
      // Record what is about to be installed; the installer helper
      // promotes this pending marker only on success (see the
      // update-state comment above loadUpdateState).
      try {
        final pending = await _pendingMarkerFile();
        final marker = await _installedMarkerFile();
        if (await marker.exists()) await marker.delete();
        await pending.writeAsString(updateFingerprint);
      } catch (_) {}
      if (Platform.isMacOS) {
        await _installMacUpdate(dest);
      } else {
        await _installWindowsUpdate(dest);
      }
    } catch (e) {
      final msg = e is StateError ? e.message : '$e';
      diag.log('update download/install failed: $msg');
      diag.flush();
      setState(() {
        updateDownloading = false;
        updateStage = null;
        updateStatus =
            'Update failed ($msg) — check your connection and try Update now again, or use Reinstall / patch.';
      });
    }
  }

  /// Windows: silent NSIS install into the current install folder
  /// + relaunch, via a .bat that waits for this process to exit
  /// (the installer cannot replace the running exe). Falls back to
  /// launching the installer GUI when a path cannot be embedded
  /// safely in a batch file, or the .bat cannot be spawned — the
  /// manual path, never a silent dead end.
  Future<void> _installWindowsUpdate(File installer) async {
    final exePath = Platform.resolvedExecutable;
    final installDir = p.dirname(exePath);
    final pending = await _pendingMarkerFile();
    final marker = await _installedMarkerFile();
    final paths = [
      installer.path,
      installDir,
      exePath,
      pending.path,
      marker.path
    ];
    if (paths.every(windowsPathSafeForBat)) {
      try {
        final bat =
            File(p.join(Directory.systemTemp.path, 'FileNamerAI-update.bat'));
        await bat.writeAsString(windowsUpdateBatScript(
          pid: pid,
          installerPath: installer.path,
          installDir: installDir,
          exePath: exePath,
          pendingMarker: pending.path,
          installedMarker: marker.path,
        ));
        setState(() {
          updateDownloading = false;
          updateStage =
              'Installing — File Namer AI will quit, update silently, and relaunch…';
          updateStatus = updateStage!;
        });
        diag.log('update install: silent Windows installer handed '
            'off, quitting to install and relaunch');
        diag.flush();
        await Process.start('cmd', ['/C', bat.path],
            mode: ProcessStartMode.detached);
        exit(0);
      } catch (_) {
        // Fall through to the manual installer below.
      }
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
    try {
      await Process.start(installer.path, [],
          mode: ProcessStartMode.detached);
      exit(0);
    } catch (_) {
      setState(() => updateStatus =
          'Downloaded ${updateAssetName} to ${installer.path} — run it manually to update, or use Reinstall / patch.');
    }
  }

  Future<void> _runChecked(String program, List<String> args) async {
    final result = await Process.run(program, args);
    if (result.exitCode != 0) {
      final err = (result.stderr as String).trim();
      throw StateError(
          '$program failed${err.isEmpty ? '' : ': $err'}');
    }
  }

  Future<String> _plistValue(File plist, String key) async {
    try {
      final result = await Process.run(
          '/usr/libexec/PlistBuddy', ['-c', 'Print :$key', plist.path]);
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
  /// and rolls back on any failure (Homestead's flow). If staging
  /// fails for any reason, the downloaded .dmg is offered for
  /// manual install and the app keeps running.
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
          await Process.run('hdiutil', ['detach', mount.path]);
        } catch (_) {}
      }
      // Downloaded in-app, so normally no quarantine flag; strip
      // defensively (the helper strips again after the swap).
      try {
        await Process.run(
            'xattr', ['-dr', 'com.apple.quarantine', stagedApp.path]);
      } catch (_) {}
      final backup =
          p.join(p.dirname(bundle), '.FileNamerAI.app.update-backup');
      final helper = File(p.join(staging.path, 'filenamer-update-helper.sh'));
      await helper.writeAsString(macUpdateHelperScript);
      try {
        await Process.run('chmod', ['755', helper.path]);
      } catch (_) {}
      final pending = await _pendingMarkerFile();
      final marker = await _installedMarkerFile();
      setState(() {
        updateStage =
            'Installing — File Namer AI will quit, update, and relaunch…';
        updateStatus = updateStage!;
      });
      diag.log('update install: macOS bundle swap handed off, '
          'quitting to install and relaunch');
      diag.flush();
      await Process.start(
        '/bin/sh',
        [
          helper.path,
          '$pid',
          bundle,
          stagedApp.path,
          backup,
          p.join(staging.path, 'update.log'),
          dmg.path,
          exeName,
          pending.path,
          marker.path,
        ],
        mode: ProcessStartMode.detached,
      );
      exit(0);
    } catch (e) {
      final msg = e is StateError ? e.message : '$e';
      diag.log('update install failed (macOS staging): $msg');
      diag.flush();
      // Manual fallback: keep the downloaded .dmg, drop the
      // pending marker so the update is offered again if the
      // manual install does not happen, and keep running.
      try {
        final pending = await _pendingMarkerFile();
        if (await pending.exists()) await pending.delete();
      } catch (_) {}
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
        await Process.start(cmd[0], cmd.sublist(1));
        setState(() => updateStatus =
            'Disk image opened — drag FileNamerAI into Applications to update, then relaunch it.');
      } else {
        await Process.start(path, [], mode: ProcessStartMode.detached);
        exit(0);
      }
    } catch (_) {
      setState(() =>
          updateStatus = 'Could not open $path — install it manually.');
    }
  }

  Future<void> _openReleasesPage() async {
    const url = 'https://github.com/shawnrodis/FileNamerAI/releases/latest';
    try {
      if (Platform.isWindows) {
        await Process.start('cmd', ['/c', 'start', '', url]);
      } else if (Platform.isMacOS) {
        await Process.start('open', [url]);
      } else {
        await Process.start('xdg-open', [url]);
      }
    } catch (_) {}
  }

  Future<void> _copyDiagnosticsLog() async {
    try {
      final text = diag.readAll();
      if (text.isEmpty) {
        setState(() => _diagStatus = 'Log is empty — nothing to copy yet.');
        return;
      }
      await Clipboard.setData(ClipboardData(text: text));
      setState(() => _diagStatus =
          'Log copied (${text.length} characters). Paste it wherever it was asked for.');
    } catch (e) {
      setState(() => _diagStatus = 'Could not copy log: $e');
    }
  }

  Future<void> _openDiagnosticsLog() async {
    try {
      diag.flush();
      final file = File(diag.path);
      if (!await file.exists()) {
        await file.parent.create(recursive: true);
        await file.writeAsString('');
      }
      if (Platform.isWindows) {
        await Process.start('cmd', ['/c', 'start', '', diag.path]);
      } else if (Platform.isMacOS) {
        await Process.start('open', [diag.path]);
      } else {
        await Process.start('xdg-open', [diag.path]);
      }
      setState(() => _diagStatus = 'Opened ${diag.path}');
    } catch (e) {
      setState(() => _diagStatus = 'Could not open log: $e');
    }
  }

  Future<void> _checkMenu() async {
    if (!Platform.isWindows) return;
    try {
      final installed = RustBridge.menuInstalled();
      setState(() {
        menuInstalled = installed;
        menuStatus = installed
            ? 'Right-click menu: installed.'
            : 'Right-click menu: not installed.';
      });
    } catch (_) {
      setState(() => menuStatus = 'Right-click menu: could not check.');
    }
  }

  Future<void> _addMenu() async {
    if (!Platform.isWindows) return;
    try {
      await RustBridge.installMenu(Platform.resolvedExecutable);
      setState(() => menuStatus = 'Right-click menu: installed.');
      await _checkMenu();
    } catch (e) {
      setState(() => menuStatus = 'Right-click menu: failed to install ($e).');
    }
  }

  Future<void> _removeMenu() async {
    if (!Platform.isWindows) return;
    try {
      await RustBridge.uninstallMenu();
      setState(() => menuStatus = 'Right-click menu: removed.');
      await _checkMenu();
    } catch (e) {
      setState(() => menuStatus = 'Right-click menu: failed to remove ($e).');
    }
  }

  @override
  void dispose() {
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

  Directory _screenshotDir() {
    if (Platform.isWindows) {
      // Resolve the real Downloads known folder: it is often
      // redirected (OneDrive, another drive), so USERPROFILE\Downloads
      // can be the wrong place entirely. The shell records the
      // actual path under User Shell Folders by its folder GUID.
      try {
        final r = Process.runSync('reg', [
          'query',
          r'HKCU\Software\Microsoft\Windows\CurrentVersion\Explorer\User Shell Folders',
          '/v',
          '{374DE290-123F-4565-9164-39C4925E467B}',
        ]);
        if (r.exitCode == 0) {
          final m = RegExp(r'REG_(?:EXPAND_)?SZ\s+(.+)$', multiLine: true)
              .firstMatch(r.stdout.toString());
          var path = m?.group(1)?.trim() ?? '';
          // Expand %VAR% references (REG_EXPAND_SZ values).
          path = path.replaceAllMapped(RegExp(r'%([^%]+)%'), (mm) {
            return Platform.environment[mm.group(1)] ?? mm.group(0)!;
          });
          if (path.isNotEmpty) return Directory(path);
        }
      } catch (_) {
        // Fall through to the profile default below.
      }
    }
    final home =
        Platform.environment[Platform.isWindows ? 'USERPROFILE' : 'HOME'];
    if (home != null && home.isNotEmpty) {
      return Directory(p.join(home, 'Downloads'));
    }
    return Directory(
        p.join(Directory.systemTemp.path, 'FileNamerAI-screenshots'));
  }

  Future<void> _openScreenshotFolder() async {
    final dir = _screenshotDir();
    try {
      await dir.create(recursive: true);
      await Process.start(
          Platform.isWindows ? 'explorer.exe' : 'open', [dir.path]);
    } catch (e) {
      if (mounted) {
        setState(() => _shotStatus = 'Could not open folder: $e');
      }
    }
  }

  Future<void> _captureAllTabs() async {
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
    } catch (e) {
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
      // The opening update check reports here too, not just in
      // Settings — otherwise nobody sees it (Shawn, 2026-12-15:
      // every app checks for updates upon opening).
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
                      if (!updateDownloading && updateStage == null) ...[
                        ElevatedButton(
                            onPressed: _downloadAndInstallUpdate,
                            child: const Text('Update now')),
                        const SizedBox(width: 8),
                        TextButton(
                            onPressed: _dismissUpdate,
                            child: const Text('Dismiss')),
                      ],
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
        child: Text(processing
            ? 'Working on… $log'
            : renameDone
                ? 'Done: $lastRenamed renamed • $lastFailed failed.'
                : log),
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
      Text(updateStatus),
      Row(children: [
        Expanded(
          child: ElevatedButton(
            onPressed: (updateChecking || updateDownloading)
                ? null
                : _checkUpdates,
            child: const Text('Check for updates'),
          ),
        ),
        const SizedBox(width: 8),
        Expanded(
          child: ElevatedButton(
            onPressed: (updateChecking || updateDownloading)
                ? null
                : _reinstallPatch,
            child: const Text('Reinstall / patch'),
          ),
        ),
      ]),
      Text(
          'You\'re running v$appVersion. The app checks GitHub for updates each time it opens — that check is its only network call besides local Ollama; no files or names are uploaded. '
          '${Platform.isMacOS ? 'Update now downloads the disk image in-app (verified by name, size and SHA-256), swaps the app bundle in place, and relaunches — no browser download, no quarantine prompt. If anything fails, the old version is restored and the downloaded disk image is offered for manual install.' : 'Update now downloads the installer in-app (verified by name, size and SHA-256), installs silently over this copy, and relaunches.'}'),
      const Text(
          'Reinstall / patch downloads the latest release and installs it over this copy — use it to repair a broken install, or as the manual fallback if an automatic update fails.'),
      if (updateTag != null) ...[
        const SizedBox(height: 8),
        Row(children: [
          Expanded(
            child: ElevatedButton(
              onPressed: (updateDownloading || updateStage != null)
                  ? null
                  : _downloadAndInstallUpdate,
              child: const Text('Update now'),
            ),
          ),
          const SizedBox(width: 8),
          Expanded(
            child: TextButton(
              onPressed: (updateDownloading || updateStage != null)
                  ? null
                  : _dismissUpdate,
              child: const Text('Dismiss this build'),
            ),
          ),
        ]),
      ],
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
        'Notes: Mac build ships as a universal DMG since v1.4.5. Automatic update (v1.4.12): on-opening GitHub check with same-version patch detection, Update now installs and relaunches (silent installer on Windows, bundle swap with rollback on Mac), Dismiss silences one exact build, Reinstall / patch is the manual fallback. AI OCR for image-only PDFs now works via the Rust core (Ollama vision model), and file Created time works via Rust. Settings are saved on disk and reloaded on launch.',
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
