// Update helpers for FileNamerAI — pure Dart, no imports.
//
// These mirror Homestead's working updater behavior (numeric version
// comparison, exact versioned-asset matching, same-version patch
// detection via an asset fingerprint, macOS bundle-swap self-update
// with rollback, silent Windows installer + relaunch) in this app's
// own stack. They live here, not in main.dart, so they are
// unit-testable without pulling in Flutter, dart:io, or the Rust
// FFI bridge. Both CI workflows copy the whole lib/ directory into
// the generated runner, so this file ships with the app on Windows
// and macOS.
//
// Privacy: the update check is the app's only network call besides
// local Ollama — it asks GitHub for the latest release of this repo
// and downloads that release's installer/disk image. No files, file
// names, or document contents are ever sent anywhere ("no cloud, no
// uploads" still holds for naming).
//
// History note: an earlier Mac install flow wrote a shell script
// whose $VARIABLE references were escaped as \$ in Dart strings, so
// bash received literal $DMG/$MNT text instead of expansions —
// hdiutil attach failed, the script exited before rm/cp/open ever
// ran, the app had already quit, and the user was left on the old
// version with no error. The helper below is therefore a RAW string
// (r'''...''') with paths passed as argv, never interpolated, and
// the tests assert it contains no backslash-dollar escapes.

/// Parse "vX.Y.Z" (or "X.Y.Z", tolerating a build suffix like "+1")
/// into numeric components, mirroring Homestead's parse_version:
/// trim, strip a leading 'v', split on '.', take the leading digits
/// of each part (or 0 when a part has none).
List<int> parseUpdateVersion(String s) {
  final clean = s.trim().replaceAll(RegExp(r'^v'), '');
  return clean.split('.').map((part) {
    final digits = RegExp(r'^\d+').firstMatch(part)?.group(0) ?? '';
    return digits.isEmpty ? 0 : int.parse(digits);
  }).toList();
}

/// True when [latest] is a strictly newer X.Y.Z than [current]
/// (numeric: 1.10.0 > 1.9.0), mirroring Homestead's version_newer.
/// Equal versions and older versions both return false, so a
/// rollback or a re-offer of the installed version is never
/// presented as an update.
bool updateVersionNewer(String latest, String current) {
  final a = parseUpdateVersion(latest);
  final b = parseUpdateVersion(current);
  final len = a.length > b.length ? a.length : b.length;
  for (var i = 0; i < len; i++) {
    final x = i < a.length ? a[i] : 0;
    final y = i < b.length ? b[i] : 0;
    if (x != y) return x > y;
  }
  return false;
}

/// True when two version strings are numerically the same X.Y.Z.
bool updateVersionSame(String a, String b) =>
    !updateVersionNewer(a, b) && !updateVersionNewer(b, a);

/// The release asset THIS platform installs from — exact name,
/// never a zip or a stray file. macOS: the versioned .dmg.
/// Windows: the NSIS installer. [tag] is the version WITHOUT a
/// leading 'v' (the check strips it from tag_name first).
String expectedUpdateAssetName(String tag, bool isMacOS) {
  return isMacOS ? 'FileNamerAI-v$tag.dmg' : 'FileNamerAI-Setup-v$tag.exe';
}

/// Pick this platform's asset out of a release's asset list — an
/// exact name match, the same strictness Homestead applies.
/// Returns the asset map, or null when the expected file is absent.
Map<String, dynamic>? selectUpdateAsset(
    List<dynamic> assets, String expected) {
  for (final a in assets) {
    if (a is Map<String, dynamic> && a['name'] == expected) return a;
  }
  return null;
}

/// Fingerprint of one release asset: name|size|updated_at|digest,
/// exactly Homestead's format. A same-version patch replaces the
/// asset, which changes size/updated_at/digest, so the fingerprint
/// changes even though the version number does not.
String assetFingerprint(
        String name, int size, String updatedAt, String digest) =>
    '$name|$size|$updatedAt|$digest';

/// Fingerprint straight from a GitHub release-asset JSON map.
/// Missing fields degrade to empty/0 rather than throwing, so a
/// partial API response still produces a stable fingerprint.
String fingerprintFromAsset(Map<String, dynamic> asset) => assetFingerprint(
      (asset['name'] as String?) ?? '',
      (asset['size'] as int?) ?? 0,
      (asset['updated_at'] as String?) ?? '',
      (asset['digest'] as String?) ?? '',
    );

/// Same-version patched build available? Mirrors Homestead's
/// patch_available: the latest release is the SAME version as the
/// installed app, a baseline fingerprint was recorded for the
/// installed build, the latest asset's fingerprint differs from
/// that baseline, and the user has not dismissed this exact asset.
/// An empty baseline (first run with patch detection) is never a
/// patch — the caller records the current asset as the baseline.
bool patchAvailable({
  required String latestVersion,
  required String currentVersion,
  required String installedFingerprint,
  required String dismissedFingerprint,
  required String latestFingerprint,
}) {
  return updateVersionSame(latestVersion, currentVersion) &&
      installedFingerprint.isNotEmpty &&
      latestFingerprint != installedFingerprint &&
      latestFingerprint != dismissedFingerprint;
}

/// Should the banner offer this asset? A newer version, or a
/// same-version patch — unless the user dismissed this exact asset
/// (dismiss is per asset fingerprint, so a re-uploaded/patched
/// asset is offered again, while the dismissed one stays quiet).
/// Settings still offers "Update now" for a dismissed asset; only
/// the banner is silenced.
bool shouldOfferUpdate({
  required String latestVersion,
  required String currentVersion,
  required String installedFingerprint,
  required String dismissedFingerprint,
  required String latestFingerprint,
}) {
  if (latestFingerprint == dismissedFingerprint &&
      dismissedFingerprint.isNotEmpty) {
    return false;
  }
  return updateVersionNewer(latestVersion, currentVersion) ||
      patchAvailable(
        latestVersion: latestVersion,
        currentVersion: currentVersion,
        installedFingerprint: installedFingerprint,
        dismissedFingerprint: dismissedFingerprint,
        latestFingerprint: latestFingerprint,
      );
}

/// The SHA-256 hex GitHub reports for an asset ("sha256:<hex>"),
/// lowercased, or null when the digest is absent/not SHA-256.
/// Downloads are verified against this before anything runs.
String? expectedSha256(String digest) {
  final d = digest.trim().toLowerCase();
  if (!d.startsWith('sha256:')) return null;
  final hex = d.substring('sha256:'.length);
  if (!RegExp(r'^[0-9a-f]{64}$').hasMatch(hex)) return null;
  return hex;
}

/// True when a downloaded file's SHA-256 hex matches the digest
/// GitHub reported. Missing/invalid digest fails closed: an
/// unverifiable download is never auto-installed.
bool sha256Matches(String digest, String actualHex) {
  final want = expectedSha256(digest);
  if (want == null) return false;
  return want == actualHex.trim().toLowerCase();
}

/// The manual macOS fallback command: open the downloaded .dmg and
/// let the user drag the app into Applications. Used only when the
/// automatic bundle swap cannot be staged.
List<String> macOpenCommand(String dmgPath) => ['open', dmgPath];

/// Derive the .app bundle from an executable path inside it
/// (…/FileNamerAI.app/Contents/MacOS/filenamer_ai_flutter).
/// Returns null for a bare dev binary — self-update then falls
/// back to the manual .dmg. POSIX paths only (macOS).
String? macBundleFromExe(String exePath) {
  final parts = exePath.split('/');
  // Need at least: <app>.app / Contents / MacOS / <exe>
  if (parts.length < 4) return null;
  final macos = parts[parts.length - 2];
  final contents = parts[parts.length - 3];
  final app = parts[parts.length - 4];
  if (macos != 'MacOS' || contents != 'Contents') return null;
  if (!app.endsWith('.app')) return null;
  return parts.sublist(0, parts.length - 3).join('/');
}

/// Helper script run after the app quits (macOS), modeled on
/// Homestead's: wait for the pid, move the old bundle aside, move
/// the staged bundle in, strip quarantine, verify the executable,
/// relaunch. Any failure rolls the old bundle back and relaunches
/// it. On success it promotes the pending-update marker (so the
/// next launch records the new asset fingerprint as installed);
/// on rollback it deletes the marker, so the update is offered
/// again instead of being silently swallowed.
///
/// Paths arrive as argv — never interpolated into the script:
///   argv: pid target_app staged_app backup_app log_file dmg_path
///         exe_name pending_marker installed_marker
/// RAW string on purpose: every $ below must reach sh literally.
const String macUpdateHelperScript = r'''#!/bin/sh
# FileNamerAI macOS self-update helper.
# argv: pid target staged backup log dmg exe_name pending marker
PID="$1"; TARGET="$2"; STAGED="$3"; BACKUP="$4"; LOG="$5"; DMG="$6"
EXE_NAME="$7"; PENDING="$8"; MARKER="$9"
exec >>"$LOG" 2>&1
echo "helper: start app=FileNamerAI pid=$$ exe=filenamer-update-helper.sh mode=update parent_pid=$PID flags=detached parent_context=mac-update-helper"
echo "helper: waiting for pid $PID"
i=0
while kill -0 "$PID" 2>/dev/null; do
  i=$((i+1))
  if [ "$i" -gt 600 ]; then echo "helper: app did not quit in 60s, aborting"; rm -f "$PENDING"; exit 1; fi
  sleep 0.1
done
rollback() {
  echo "helper: rolling back"
  rm -rf "$TARGET"
  if [ -e "$BACKUP" ]; then mv "$BACKUP" "$TARGET"; fi
  xattr -dr com.apple.quarantine "$TARGET" 2>/dev/null
  rm -f "$PENDING" "$MARKER"
  open "$TARGET"
}
rm -rf "$BACKUP"
if ! mv "$TARGET" "$BACKUP"; then
  echo "helper: could not move old bundle aside"
  rm -f "$PENDING"
  open "$TARGET"
  exit 1
fi
if ! mv "$STAGED" "$TARGET"; then
  echo "helper: could not move new bundle in"
  rollback
  exit 1
fi
xattr -dr com.apple.quarantine "$TARGET" 2>/dev/null
if [ ! -x "$TARGET/Contents/MacOS/$EXE_NAME" ]; then
  echo "helper: new bundle missing executable"
  rollback
  exit 1
fi
# Promote the marker BEFORE relaunching, so the new build's
# opening check already sees the new fingerprint as installed.
# Rollback deletes it again, so a failed relaunch cannot leave a
# false "installed" record behind.
mv -f "$PENDING" "$MARKER" 2>/dev/null
if ! open "$TARGET"; then
  echo "helper: relaunch failed"
  rollback
  exit 1
fi
echo "helper: spawn app=FileNamerAI exe=open args=FileNamerAI.app flags=n/a parent_context=mac-update-helper-relaunch"
echo "helper: update installed and relaunched"
echo "helper: exit app=FileNamerAI pid=$$ exe=filenamer-update-helper.sh code=0 parent_context=mac-update-helper"
# Backup bundle is kept until the new build proves its first
# launch (crash-on-first-launch guard in the app deletes it).
rm -f "$DMG"
exit 0
''';

/// Job handed to the Windows GUI update helper exe
/// (fna_update_helper.exe, spawned from a temp copy so the
/// installer can overwrite the install folder). A GUI-subsystem
/// exe has no console at all, so no empty console window can
/// appear — there is no batch-file update helper anymore, and
/// paths travel as JSON, so spaces/%/quotes in them are fine.
/// The helper waits for [pid] to exit, backs up [installDir],
/// runs the NSIS installer silently (/S /D=[installDir]),
/// proves the new build landed (installer exit code, exe
/// present, version.txt at [expectedVersion] and changed from
/// the old marker when one existed), promotes the pending
/// marker only on proof, otherwise restores the backup, and
/// relaunches either way. The backup is kept after a proven
/// install until the new build's first launch succeeds
/// (crash-on-first-launch guard in the app deletes it).
Map<String, dynamic> windowsUpdateHelperJob({
  required int pid,
  required String installerPath,
  required String installDir,
  required String exePath,
  required String pendingMarker,
  required String installedMarker,
  required String backupDir,
  required String expectedVersion,
}) =>
    {
      'mode': 'update',
      'pid': pid,
      'installer': installerPath,
      'install_dir': installDir,
      'exe': exePath,
      'pending_marker': pendingMarker,
      'installed_marker': installedMarker,
      'backup_dir': backupDir,
      'expected_version': expectedVersion,
    };

/// Crash-on-first-launch rollback job for the same GUI helper:
/// restore the backed-up install folder over the crashed build
/// and relaunch the old build. Spawned by the crashing build
/// itself on its second start; the helper waits for that
/// process to exit first.
Map<String, dynamic> windowsRollbackHelperJob({
  required int pid,
  required String installDir,
  required String exePath,
  required String backupDir,
}) =>
    {
      'mode': 'rollback',
      'pid': pid,
      'install_dir': installDir,
      'exe': exePath,
      'backup_dir': backupDir,
    };

/// Crash-on-first-launch rollback (macOS): swap the kept backup
/// bundle back in and relaunch it. RAW string, argv paths only:
///   argv: pid target_app backup_app log_file
const String macRollbackHelperScript = r'''#!/bin/sh
# FileNamerAI macOS crash-on-first-launch rollback.
# argv: pid target backup log
PID="$1"; TARGET="$2"; BACKUP="$3"; LOG="$4"
exec >>"$LOG" 2>&1
echo "rollback: start app=FileNamerAI pid=$$ exe=filenamer-rollback-helper.sh mode=rollback parent_pid=$PID flags=detached parent_context=mac-rollback-helper"
echo "rollback: waiting for pid $PID"
i=0
while kill -0 "$PID" 2>/dev/null; do
  i=$((i+1))
  if [ "$i" -gt 600 ]; then echo "rollback: app did not quit in 60s, aborting"; exit 1; fi
  sleep 0.1
done
if [ ! -e "$BACKUP" ]; then echo "rollback: no backup bundle"; open "$TARGET"; exit 1; fi
rm -rf "$TARGET"
mv "$BACKUP" "$TARGET"
xattr -dr com.apple.quarantine "$TARGET" 2>/dev/null
open "$TARGET"
echo "rollback: spawn app=FileNamerAI exe=open args=FileNamerAI.app flags=n/a parent_context=mac-rollback-helper-relaunch"
echo "rollback: old build restored and relaunched"
echo "rollback: exit app=FileNamerAI pid=$$ exe=filenamer-rollback-helper.sh code=0 parent_context=mac-rollback-helper"
exit 0
''';

// ------------------------------------------------ fleet auto-update
//
// Same standard as the rest of the fleet (UtilityCloset /
// MasteringReality / Toolbox): check on opening and periodically
// while open, download/verify/install/restart with no button
// press, manual Check/Reinstall bypasses deferrals, jitter and
// backoff, ETag + rate-limit aware, no staged-rollout delay
// (download/verify runs silently in the background as soon as
// an update is found, paced low-I/O with no window raise or
// prompt over a fullscreen game; only the restart defers --
// an operation already running, or a fullscreen foreground
// app -- swapping the staged verified
// installer in at that moment), rollback on failed verify and on
// crash-on-first-launch, one dismissible changelog toast after
// a proven update. No toggles.

/// Next periodic check: ~10 min after success, exponential
/// backoff 10/20/40/60 min after failures, ±20% jitter either
/// way so a fleet of installs never checks in lockstep.
Duration updateCheckDelay(int failures, double jitter01) {
  final baseMin = failures <= 0 ? 10 : (10 << (failures - 1)).clamp(10, 60);
  final factor = 0.8 + 0.4 * jitter01.clamp(0.0, 1.0);
  return Duration(seconds: (baseMin * 60 * factor).round());
}

/// True only for a real GitHub rate limit: HTTP 429, or 403
/// with x-ratelimit-remaining 0 / a Retry-After header. A
/// plain 403 (abuse detection, bad request, blocked) is not
/// a rate limit and must not be logged or backed off as one.
/// Pure.
bool isRateLimitResponse({
  required int statusCode,
  String? remaining,
  String? retryAfter,
}) {
  if (statusCode == 429) return true;
  if (statusCode != 403) return false;
  return (remaining ?? '').trim() == '0' ||
      (retryAfter ?? '').trim().isNotEmpty;
}

/// A release the updater may install from: never a draft,
/// never a prerelease. /releases/latest already excludes
/// both, but the flags are checked anyway so a changed API
/// response can never push a prerelease as an update. Pure.
bool releaseIsUsable({required bool draft, required bool prerelease}) =>
    !draft && !prerelease;

/// Should the current release asset become the installed
/// baseline instead of counting as a same-version patch?
/// Yes on first sighting (no baseline, or the baseline names
/// another version/platform asset), and yes when this copy
/// was installed after the asset was uploaded
/// ([installMarkerTime] is version.txt beside the exe,
/// written at install time, or the exe time as a fallback):
/// a manual install of the patched build must re-baseline,
/// not reinstall itself once. A copy installed before the
/// asset upload keeps its baseline, so the patch is offered.
/// Pure.
bool shouldRebaselineInstalled({
  required bool sameVersion,
  required String installedFingerprint,
  required String expectedAssetName,
  required DateTime? installMarkerTime,
  required DateTime? assetUpdatedAt,
}) {
  if (!sameVersion) return false;
  if (installedFingerprint.isEmpty ||
      !installedFingerprint.startsWith('$expectedAssetName|')) {
    return true;
  }
  if (installMarkerTime != null &&
      assetUpdatedAt != null &&
      installMarkerTime.isAfter(assetUpdatedAt)) {
    return true;
  }
  return false;
}

/// Updater buttons lock once pressed or once an update is
/// in flight, until a terminal state (up to date, failed,
/// deferred, manual fallback, or install handoff/exit).
/// Double-clicks must never retrigger a check/download.
/// Pure.
bool updateActionLocked({
  required bool pressed,
  required bool checking,
  required bool downloading,
  required bool installing,
}) =>
    pressed || checking || downloading || installing;

/// Label for a locked updater button, with progress.
String updateLockedLabel({
  required bool checking,
  required bool downloading,
  required bool installing,
  required double progress,
}) {
  if (downloading) {
    return 'Downloading ${(progress * 100).toStringAsFixed(0)}%';
  }
  if (installing) return 'Installing…';
  if (checking) return 'Checking…';
  return 'Working…';
}

/// Machine role for the diagnostics line: a hostname
/// containing SERVER is the server copy.
String machineRole(String hostname) =>
    hostname.toUpperCase().contains('SERVER') ? 'server' : 'client';

/// Automatic downloads are paced to this rate so background
/// download/verify stays low-I/O and never disturbs a
/// fullscreen game; manual Check/Reinstall downloads are not
/// paced.
const int autoDownloadBytesPerSecond = 4 * 1024 * 1024;

/// How long to pause after receiving [bytesSoFar] in [elapsed]
/// to hold the automatic download at
/// [autoDownloadBytesPerSecond]. Zero when already at or below
/// the rate (a slow network paces itself).
Duration backgroundPacingDelay({
  required int bytesSoFar,
  required Duration elapsed,
}) {
  if (bytesSoFar <= 0) return Duration.zero;
  final targetMs = bytesSoFar * 1000 ~/ autoDownloadBytesPerSecond;
  final waitMs = targetMs - elapsed.inMilliseconds;
  return waitMs > 0 ? Duration(milliseconds: waitMs) : Duration.zero;
}

/// How long to wait before the next check when GitHub rate
/// limits us: Retry-After wins, else wait for the rate-limit
/// reset, capped at 2h so a bogus header cannot park updates
/// forever. Null when neither header is usable.
Duration? rateLimitDelay({
  String? retryAfterSeconds,
  String? resetEpochSeconds,
  required DateTime nowUtc,
}) {
  const cap = Duration(hours: 2);
  final retry = int.tryParse((retryAfterSeconds ?? '').trim());
  if (retry != null && retry > 0) {
    final d = Duration(seconds: retry);
    return d > cap ? cap : d;
  }
  final reset = int.tryParse((resetEpochSeconds ?? '').trim());
  if (reset != null && reset > 0) {
    final at = DateTime.fromMillisecondsSinceEpoch(reset * 1000, isUtc: true);
    final d = at.difference(nowUtc.toUtc()) + const Duration(seconds: 5);
    if (d <= Duration.zero) return const Duration(minutes: 1);
    return d > cap ? cap : d;
  }
  return null;
}

/// First-launch guard decision for a pending update that has
/// landed (marker promoted / version proven): attempts counts
/// starts of the new build that never reached proof. The first
/// start proceeds (and proofs itself once the window is up); a
/// second start with no proof means the first crashed, so roll
/// back instead of running the bad build again.
enum FirstLaunchDecision { proceed, rollback }

FirstLaunchDecision firstLaunchDecision(int attempts) =>
    attempts >= 1 ? FirstLaunchDecision.rollback : FirstLaunchDecision.proceed;

/// One-line changelog excerpt for the post-update toast: first
/// meaningful line of the release notes, markdown stripped,
/// capped so the toast stays a toast.
String changelogExcerpt(String notes) {
  for (final raw in notes.split('\n')) {
    var line = raw.trim();
    if (line.isEmpty) continue;
    line = line.replaceAll(RegExp(r'^[#>\-\*\s]+'), '').trim();
    line = line.replaceAll('**', '').replaceAll('`', '');
    if (line.isEmpty) continue;
    if (line.length > 220) line = '${line.substring(0, 217)}…';
    return line;
  }
  return '';
}

/// Failed-update quarantine: how long a build that failed to
/// land (or crashed on first launch) is blocked from
/// auto-retry. Never permanent.
const Duration updateQuarantineWindow = Duration(hours: 24);

/// True when automatic install of [fingerprint] is quarantined:
/// this exact fingerprint failed at least twice, the last
/// failure was recorded ([failedAtMs] > 0) and is still inside
/// [updateQuarantineWindow]. A new fingerprint is never blocked
/// by an old one's failures, a legacy quarantine with no
/// timestamp retries instead of blocking forever, an expired
/// quarantine retries, and manual Check/Reinstall always
/// installs. A proven install clears the record (caller).
bool updateQuarantineBlocks({
  required bool manual,
  required String fingerprint,
  required String failedFingerprint,
  required int failedCount,
  required int failedAtMs,
  required int nowMs,
}) {
  if (manual || fingerprint.isEmpty) return false;
  if (failedFingerprint != fingerprint || failedCount < 2) return false;
  if (failedAtMs <= 0) return false; // legacy: no timestamp, retry
  final ageMs = nowMs - failedAtMs;
  return ageMs >= 0 && ageMs < updateQuarantineWindow.inMilliseconds;
}
