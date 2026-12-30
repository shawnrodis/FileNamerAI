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
///         exe_name pending_marker installed_marker outcome_marker
/// The outcome marker records landed/failed explicitly, so the
/// app counts only real install failures — a helper that never
/// ran (or a manual install never completed) writes nothing and
/// is not counted toward the auto-block.
/// RAW string on purpose: every $ below must reach sh literally.
const String macUpdateHelperScript = r'''#!/bin/sh
# FileNamerAI macOS self-update helper.
# argv: pid target staged backup log dmg exe_name pending marker outcome
PID="$1"; TARGET="$2"; STAGED="$3"; BACKUP="$4"; LOG="$5"; DMG="$6"
EXE_NAME="$7"; PENDING="$8"; MARKER="$9"; OUTCOME="${10:-}"
exec >>"$LOG" 2>&1
outcome() {
  if [ -n "$OUTCOME" ]; then
    printf '%s\n' "$1" > "$OUTCOME.tmp" && mv -f "$OUTCOME.tmp" "$OUTCOME"
  fi
}
proof_line() {
  # $1 = old|new, $2 = bundle. Size + SHA-256 of the exe and
  # the build stamp are logged as proof evidence; the swap
  # itself (a verified staged bundle moved in) is the proof,
  # never a timestamp alone.
  _exe="$2/Contents/MacOS/$EXE_NAME"
  _size=$(stat -f%z "$_exe" 2>/dev/null || echo 0)
  _hash=$(shasum -a 256 "$_exe" 2>/dev/null | cut -c1-16)
  _stamp=$(cat "$2/Contents/Resources/build-stamp.txt" 2>/dev/null)
  echo "helper: proof $1 exe_size=$_size exe_sha256_prefix=$_hash build_stamp=$_stamp"
}
proof_line old "$TARGET"
echo "helper: start app=FileNamerAI pid=$$ exe=filenamer-update-helper.sh mode=update parent_pid=$PID flags=detached parent_context=mac-update-helper"
echo "helper: waiting for pid $PID"
i=0
while kill -0 "$PID" 2>/dev/null; do
  i=$((i+1))
  if [ "$i" -gt 600 ]; then echo "helper: app did not quit in 60s, aborting"; outcome "failed reason=app-did-not-quit"; rm -f "$PENDING"; exit 1; fi
  sleep 0.1
done
rollback() {
  echo "helper: rolling back"
  rm -rf "$TARGET"
  if [ -e "$BACKUP" ]; then mv "$BACKUP" "$TARGET"; fi
  xattr -dr com.apple.quarantine "$TARGET" 2>/dev/null
  rm -f "$PENDING" "$MARKER"
  outcome "failed reason=rollback"
  open "$TARGET"
}
rm -rf "$BACKUP"
if ! mv "$TARGET" "$BACKUP"; then
  echo "helper: could not move old bundle aside"
  outcome "failed reason=move-old-aside"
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
proof_line new "$TARGET"
if [ ! -x "$TARGET/Contents/MacOS/$EXE_NAME" ] || [ ! -s "$TARGET/Contents/MacOS/$EXE_NAME" ]; then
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
outcome "landed"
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
/// present and rewritten — renamed aside before the installer
/// ran — or payload hash/size changed, version.txt at
/// [expectedVersion]; never a timestamp alone, so a
/// same-version reinstall whose version.txt is byte-identical
/// still lands instead of restoring the backup and counting a
/// failure), promotes the pending marker only on proof,
/// otherwise restores the backup, and relaunches either way.
/// [outcomeMarker] records landed/failed explicitly so only
/// real failures count toward the auto-block. The backup is kept after a proven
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
  required String outcomeMarker,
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
      'outcome_marker': outcomeMarker,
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

// ------------------------------------------------- failure counting
//
// Only a real failure counts toward the auto-block: the
// install helper ran and reported "failed" (installer error,
// proof mismatch, rollback), or the new build crashed on
// first launch. A pending record with no outcome — helper
// never ran, manual installer never completed, proof
// inconclusive — counts nothing; the update is simply
// offered again. A proven success clears the record whatever
// fingerprint it named, and seeing a new fingerprint clears
// an old fingerprint's record: a patched build is never
// blocked by its predecessor's failures.

/// What the install helper reported, from its outcome marker.
enum UpdateOutcome { landed, failed, unknown }

/// Parse an outcome marker ("landed" / "failed reason=...").
/// Anything else (missing file, torn write) is unknown.
UpdateOutcome parseUpdateOutcome(String text) {
  final t = text.trim();
  if (t == 'landed' || t.startsWith('landed ')) {
    return UpdateOutcome.landed;
  }
  if (t == 'failed' || t.startsWith('failed ')) {
    return UpdateOutcome.failed;
  }
  return UpdateOutcome.unknown;
}

/// The failed-update record after an outcome, as
/// (fingerprint, count, failedAtMs). [outcome] failed counts
/// one real failure (same fingerprint inside the quarantine
/// window increments; a new fingerprint, an expired window,
/// or a legacy no-timestamp record starts at 1). Landed
/// clears. Unknown changes nothing.
({String fingerprint, int count, int failedAtMs})
    failedUpdateAfterOutcome({
  required UpdateOutcome outcome,
  required String pendingFingerprint,
  required String failedFingerprint,
  required int failedCount,
  required int failedAtMs,
  required int nowMs,
}) {
  switch (outcome) {
    case UpdateOutcome.landed:
      return (fingerprint: '', count: 0, failedAtMs: 0);
    case UpdateOutcome.unknown:
      return (
        fingerprint: failedFingerprint,
        count: failedCount,
        failedAtMs: failedAtMs
      );
    case UpdateOutcome.failed:
      final expired = failedAtMs > 0 &&
          nowMs - failedAtMs >= updateQuarantineWindow.inMilliseconds;
      if (failedFingerprint == pendingFingerprint &&
          failedAtMs > 0 &&
          !expired) {
        return (
          fingerprint: pendingFingerprint,
          count: failedCount + 1,
          failedAtMs: nowMs
        );
      }
      return (
        fingerprint: pendingFingerprint,
        count: 1,
        failedAtMs: nowMs
      );
  }
}

/// True when a check that just saw [observedFingerprint]
/// should clear the failed record: the observed build is a
/// new fingerprint (never blocked by the old one's failures),
/// or it is the failed fingerprint but now installed/current
/// (it landed after all, e.g. manually).
bool failedUpdateClearedByCheck({
  required String failedFingerprint,
  required String observedFingerprint,
  required String installedFingerprint,
}) {
  if (failedFingerprint.isEmpty || observedFingerprint.isEmpty) {
    return false;
  }
  return observedFingerprint != failedFingerprint ||
      installedFingerprint == failedFingerprint;
}

// ------------------------------------------- Launching Reality deferral
//
// Launching Reality is the fleet's one GitHub catalog poller;
// it publishes <Documents>/Launching Reality/state.json on
// Windows — on macOS only ~/Library/Application Support/
// Launching Reality/state.json, never Documents (touching
// Documents can raise a TCC prompt, and a stale Documents
// copy must not be read; LAUNCHING_REALITY_DIR overrides
// the folder exclusively) — with
// generated_at + catalog{last_success_at, stale_reason} +
// apps[{id, label, update_state}] (epoch seconds; id is the
// repo name, update_state is current|owed|unknown). While
// that state is fresh, this app's periodic check is redundant
// GitHub traffic, so it defers: generated within ~20 min,
// catalog last success within ~30 min, no stale_reason, and
// this app current or owed (owed = Launching Reality already
// knows and owns the install). Anything else — missing,
// corrupt, stale, unknown, app absent — checks standalone
// exactly as before. Explicit checks (manual Check /
// Reinstall, and the opening check) never defer.

/// Pure LR state path decision. On macOS the only path
/// is ~/Library/Application Support/Launching Reality/
/// state.json — a Documents path is never constructed,
/// even as a fallback; a missing file there means LR
/// state is absent and the standalone check runs.
/// Off-Mac, Documents as before. The override is
/// exclusive everywhere. Returns (path, source).
(String?, String) launchingRealityStatePath({
  required bool isMacOS,
  required String home,
  required String? documentsPath,
  required String overrideDir,
}) {
  final override = overrideDir.trim();
  if (override.isNotEmpty) {
    return (
      override.toLowerCase().endsWith('.json')
          ? override
          : '$override/state.json',
      'override'
    );
  }
  if (isMacOS) {
    if (home.isEmpty) return (null, 'none');
    return (
      '$home/Library/Application Support/Launching Reality/state.json',
      'application_support'
    );
  }
  if (documentsPath == null || documentsPath.isEmpty) {
    return (null, 'none');
  }
  return ('$documentsPath/Launching Reality/state.json', 'documents');
}

/// Age bucket for LR state selection logging (pure).
String launchingRealityAgeBucket(int? ageSeconds) {
  if (ageSeconds == null) return 'absent';
  if (ageSeconds <= 20 * 60) return 'fresh';
  if (ageSeconds <= 3600) return 'aging';
  return 'stale';
}

/// state.json heartbeat freshness window.
const Duration launchingRealityGeneratedFresh =
    Duration(minutes: 20);

/// Catalog last-success freshness window.
const Duration launchingRealityCatalogFresh =
    Duration(minutes: 30);

/// Clock skew tolerated on state.json timestamps.
const Duration launchingRealityClockSkew =
    Duration(minutes: 5);

/// Next periodic attempt after deferring to Launching
/// Reality: ~10 min plus up to ~5 min jitter, so the fleet
/// does not all re-read state.json (or fall back to GitHub)
/// in the same minute.
Duration launchingRealityDeferDelay(double jitter01) {
  final jitter = jitter01.clamp(0.0, 1.0);
  return Duration(seconds: 600 + (300 * jitter).round());
}

/// Epoch seconds from a state.json timestamp: an int/double
/// (seconds, or milliseconds when implausibly large), a
/// numeric string, or an ISO-8601 string. Null when unusable.
int? launchingRealityEpochSeconds(dynamic value) {
  if (value is num) {
    final v = value.toDouble();
    if (v <= 0) return null;
    // Milliseconds since epoch are ~1.7e12; seconds ~1.7e9.
    return v > 100000000000 ? (v / 1000).floor() : v.floor();
  }
  if (value is String) {
    final t = value.trim();
    if (t.isEmpty) return null;
    final n = num.tryParse(t);
    if (n != null) return launchingRealityEpochSeconds(n);
    final dt = DateTime.tryParse(t);
    if (dt == null) return null;
    return dt.millisecondsSinceEpoch ~/ 1000;
  }
  return null;
}

String _normalizeAppKey(dynamic value) =>
    (value is String ? value : '')
        .toLowerCase()
        .replaceAll(RegExp(r'[^a-z0-9]'), '');

/// Decision for one periodic check against a decoded
/// state.json (or null when missing/corrupt). [explicit]
/// (manual/opening) and non-[periodic] checks never defer.
/// [reason] is a short slug for the throttled log line;
/// [updateState]/ages are set when the app entry was found.
({
  bool defer,
  String reason,
  String updateState,
  int? generatedAgeSeconds,
  int? catalogAgeSeconds,
}) launchingRealityDeferral({
  required Map<String, dynamic>? state,
  required DateTime now,
  required bool periodic,
  required bool explicit,
}) {
  ({bool defer, String reason, String updateState,
      int? generatedAgeSeconds, int? catalogAgeSeconds})
      no(String reason,
              {String updateState = '',
              int? generatedAgeSeconds,
              int? catalogAgeSeconds}) =>
          (
            defer: false,
            reason: reason,
            updateState: updateState,
            generatedAgeSeconds: generatedAgeSeconds,
            catalogAgeSeconds: catalogAgeSeconds,
          );
  if (explicit) return no('explicit');
  if (!periodic) return no('not-periodic');
  if (state == null) return no('no-state');
  final nowSec = now.millisecondsSinceEpoch ~/ 1000;
  final generated =
      launchingRealityEpochSeconds(state['generated_at']);
  if (generated == null) return no('no-generated-at');
  final generatedAge = nowSec - generated;
  if (generatedAge < -launchingRealityClockSkew.inSeconds ||
      generatedAge > launchingRealityGeneratedFresh.inSeconds) {
    return no('generated-stale', generatedAgeSeconds: generatedAge);
  }
  final catalog = state['catalog'];
  if (catalog is! Map) {
    return no('no-catalog', generatedAgeSeconds: generatedAge);
  }
  final staleReason = catalog['stale_reason'];
  if (staleReason is String && staleReason.trim().isNotEmpty) {
    return no('catalog-stale',
        generatedAgeSeconds: generatedAge);
  }
  if (staleReason != null && staleReason is! String) {
    return no('catalog-stale',
        generatedAgeSeconds: generatedAge);
  }
  final lastSuccess =
      launchingRealityEpochSeconds(catalog['last_success_at']);
  if (lastSuccess == null) {
    return no('no-catalog-success',
        generatedAgeSeconds: generatedAge);
  }
  final catalogAge = nowSec - lastSuccess;
  if (catalogAge < -launchingRealityClockSkew.inSeconds ||
      catalogAge > launchingRealityCatalogFresh.inSeconds) {
    return no('catalog-old',
        generatedAgeSeconds: generatedAge,
        catalogAgeSeconds: catalogAge);
  }
  final apps = state['apps'];
  if (apps is! List) {
    return no('no-apps',
        generatedAgeSeconds: generatedAge,
        catalogAgeSeconds: catalogAge);
  }
  for (final app in apps) {
    if (app is! Map) continue;
    // id is the repo name (FileNamerAI); label is the
    // display name (File Namer AI). Either identifies us.
    if (_normalizeAppKey(app['id']) != 'filenamerai' &&
        _normalizeAppKey(app['label']) != 'filenamerai') {
      continue;
    }
    final updateState =
        (app['update_state'] as String?)?.trim().toLowerCase() ??
            '';
    if (updateState == 'current' || updateState == 'owed') {
      return (
        defer: true,
        reason: 'fresh-$updateState',
        updateState: updateState,
        generatedAgeSeconds: generatedAge,
        catalogAgeSeconds: catalogAge,
      );
    }
    return no('app-$updateState',
        updateState: updateState,
        generatedAgeSeconds: generatedAge,
        catalogAgeSeconds: catalogAge);
  }
  return no('app-absent',
      generatedAgeSeconds: generatedAge,
      catalogAgeSeconds: catalogAge);
}

// ------------------------------------------- pre-update checks
//
// Before an update downloads, the log records free disk
// space (warn when it looks insufficient for the download,
// staging, backup, and install) and, from the GitHub check
// response, clock skew against the server Date header
// (warn past 5 minutes — a skewed clock breaks TLS and
// freshness checks in ways that look like network faults).
// Both are logging only: neither blocks the update, whose
// existing download/verify failure handling still decides.

/// Free space an update wants on the download/install
/// volume: the asset three times over (download, staged
/// copy, rollback backup) plus headroom for the unpacked
/// install. An unknown asset size still wants the headroom.
int updateDiskNeededBytes(int assetSizeBytes) {
  final asset = assetSizeBytes < 0 ? 0 : assetSizeBytes;
  return asset * 3 + 128 * 1024 * 1024;
}

/// True when [freeBytes] covers [neededBytes]. Unknown free
/// space (null/negative) is not sufficient-or-not; callers
/// log it as unknown instead of warning.
bool diskSpaceSufficient(int? freeBytes, int neededBytes) =>
    freeBytes != null && freeBytes >= neededBytes;

/// Clock skew warning threshold: strictly over 5 minutes
/// between the local clock and GitHub's Date header.
const Duration clockSkewWarnThreshold = Duration(minutes: 5);

/// Signed skew in seconds (local minus server), or null
/// when either side is missing. Pure.
int? clockSkewSeconds(DateTime? localUtc, DateTime? serverUtc) {
  if (localUtc == null || serverUtc == null) return null;
  return localUtc.toUtc().difference(serverUtc.toUtc()).inSeconds;
}

/// True when [skewSeconds] is past the warn threshold.
bool clockSkewWarns(int? skewSeconds) =>
    skewSeconds != null &&
    skewSeconds.abs() > clockSkewWarnThreshold.inSeconds;
