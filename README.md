# File Namer AI

<p align="center">
  <img src="assets/icon-readme.png" alt="File Namer AI app icon" width="120">
</p>

Right-click a file, or drag files onto the app, and get sensible names
without typing them yourself. Photos and videos get date-based names.
Documents, including Word, Excel, and PowerPoint files, get names based
on their contents from a local AI model. Batches work too. Windows and
Mac.

I built this because renaming scans, downloads, and photos by hand got
old fast.

<p align="center">
  <img src="assets/screenshot-rename.png" alt="The File Namer AI Rename tab: drop files here to rename them" width="640">
  <br><em>The Rename tab. Drop files in, check the proposed names, rename.</em>
</p>

## Download

Get the latest build from
[Releases](https://github.com/shawnrodis/FileNamerAI/releases):

- **Windows:** `FileNamerAI-Setup-vX.Y.Z.exe`. Per-user install, no
  admin rights needed. It installs to `%LOCALAPPDATA%\FileNamerAI`,
  registers the right-click menu, and adds an uninstaller.
- **Mac:** `FileNamerAI-vX.Y.Z.dmg` (available since v1.4.5).

## Using it

1. Run the app once and click **Add to right-click menu** (a per-user
   registry entry on Windows, no admin needed).
2. For documents, install [Ollama](https://ollama.com) and download the
   naming model from Settings, under Models, or run
   `ollama pull qwen2.5:3b`. That default model is about a 2 GB
   one-time download. Photos and videos do not need Ollama at all.
3. Right-click files and choose "Rename with File Namer AI", or drag
   files onto the app. One file opens the rename dialog; several open
   the batch table. On Windows, "Quick rename with File Namer AI"
   renames photos and videos in place with no window; other file
   types open the app instead. (The right-click menu is Windows-only.)

## How names are picked

- **Photos and videos (no AI):** a date-based name like
  `MM-DD-YY-HH-MM-SS`, using the earliest date found among the photo's
  date taken, a video's embedded media-created date, and the file
  dates. Photos with a real date taken keep full seconds. Screenshots,
  chat downloads, and videos are truncated to the minute (`:00`
  seconds). The format is customizable in Settings.
- **Documents (local AI):** the app reads the document text and asks
  Ollama for a descriptive name, usually the subject or the sender plus
  document type. Dates are written as `DD-Mon-YYYY`, with an underscore
  only before the date. Proposed dates and titles are checked against
  the document itself; anything that cannot be verified is stripped or
  retried rather than invented.
- **Safety:** renames never overwrite an existing file. Name collisions
  get a `_1`, `_2` suffix, and files that are already named correctly
  are left alone.

## Privacy

Naming is fully local. There is no cloud service and nothing is
uploaded: your files, their contents, and their names never leave your
machine. Document naming talks only to Ollama running on your own
computer.

The single exception is updates. The app checks GitHub for a newer
release of File Namer AI itself when it opens and every ~10 minutes
while open (periodic checks defer to Launching Reality while its
catalog state is fresh), and installs it automatically. That
request carries no file data.

## Updates

Patched 2026-12-30 (same v1.4.13, rebuilt in place): the Windows
update proof no longer rests on version.txt changing — a
same-version reinstall with an identical stamp used to restore
the backup, count a failure, and auto-block after two. The helper
now renames the exe and stamp aside before the installer runs
(a locked exe can be renamed when it cannot be overwritten),
proves the payload by hash/size/build stamp, never restores over
a verified install, and records landed/failed explicitly so only
real failures count; a proven install or a new patched build
clears the failure record. Periodic update checks also defer to
Launching Reality while its published catalog state is fresh and
this app is current or owed (manual and opening checks still ask
GitHub directly); missing or stale state checks standalone as
before. The in-app update check offers it as a patched build.

Patched 2026-12-28 (Defender hardening, same v1.4.13,
rebuilt in place): the app, Rust core, update helper, and
installer now carry proper version info (company, product,
file version) instead of the Flutter template's anonymous
identity. The right-click menu is registered through
Windows APIs directly — no reg.exe child, and no registry
writes at all on launch when the values are already
correct. The update installer, helper copy, job, helper
logs, and rollback backup live in the LocalAppData update
cache under their real names instead of the temp folder
(the helper no longer runs as a pid-named temp exe), and
browser opens go through ShellExecute. Settings, update
state, and the diagnostics log migrate automatically from
the old app-support folder on first launch. The log gained
a startup state line (installed update fingerprint,
autostart — there is none — Explorer-menu persistence, and
whether the exe, helper, and shortcuts are present, so a
quarantined file shows up in the log), update-cache names,
and Defender-relevant error classification (quarantined,
blocked, declined). Export log to Downloads (Settings >
Diagnostics) saves a timestamped, sanitized diagnostics
copy in your Downloads folder to upload, and one is
written there automatically when an update fails or a
file looks quarantined — crash reports already land
there too. No naming or update behaviour changed.

Patched 2026-12-28: diagnostics and update-check hardening.
The log now carries arch/pid/hidden at startup (quick rename
included, with a session-end line), update check start/result
with catalog age and last successful check, a 10-minute
heartbeat, and repeated identical lines are throttled with a
summary instead of flooding the log. Crash logs in Downloads
are pruned to the newest 10 across runs. Update checks no
longer keep an ETag for a release whose installer is missing
(a later upload could be hidden behind a 304),
drafts/prereleases are refused, only a real GitHub rate
limit is treated as one, a manual install of a patched build
re-baselines instead of reinstalling itself, and resuming
after sleep/hidden re-checks if the last check is stale.
Updater buttons lock with progress once pressed or updating,
so a double-click cannot retrigger them, and unlock at the
terminal state. Screen-enter and major button hit/outcome
lines are logged (throttled, sanitized) so a tab mismatch
or dead button shows in the log. Same v1.4.13, rebuilt in
place; the in-app
update check offers it as a patched build.

Patched 2026-12-27: document batches pipeline two files at a
time instead of going to Ollama strictly one at a time — while
one file is being named, the next is already being read and
queued, so the model no longer idles between files. Mixed
drops also name photos/videos and documents at the same time
instead of one group after the other. If Ollama itself starts
struggling (overload responses or timeouts), the batch pauses
before starting more files instead of piling on; a file that
simply fails keeps the old behaviour. Same names out, same
date/title checks, same rename safety — each result still
lands on its own file, and collisions are still resolved
afterwards in list order. Same v1.4.13, rebuilt in place; the
in-app update check offers it as a patched build.

Patched 2026-12-27: diagnostics and crash reports. The log now
also records startup/display, lifecycle, settings keys changed,
update trigger and timing, and Ollama/rename durations, with
profile paths redacted. Uncaught errors and Rust panics (now
contained at the FFI boundary instead of aborting the app)
write a timestamped FileNamerAI-crash-<timestamp>.log — version,
error, stack/backtrace, recent log tail, never overwritten —
into your real Downloads folder. Document batches also reuse
one Ollama HTTP connection instead of building a new client
per file, and log redaction no longer recompiles its patterns
per line. Same v1.4.13, rebuilt in
place; the in-app update check offers it as a patched build.

Patched 2026-12-24: text files stop at what naming uses too —
.txt/.md/.log and unknown files are read only up to the first
4,000 characters instead of whole, so a huge log costs a few
kilobytes of reading. Same names out. Same v1.4.13, rebuilt
in place; the in-app update check offers it as a patched build.

Patched 2026-12-24: speed only, same names out. Scanned-PDF
OCR and Office documents stop reading once they have the
4,000 characters naming actually uses, instead of OCR-ing
every page or converting the whole file. Video dates are
found by seeking through the file's box headers instead of
reading the whole video into memory, photos get one EXIF
parse instead of two, and photo/video batches propose four
files at a time (documents still go to Ollama one at a
time). Same v1.4.13, rebuilt in place; the in-app update
check offers it as a patched build.

Patched 2026-12-24: v1.4.13 re-uploaded with an unneeded
restart deferral removed — a detected update now downloads,
verifies, installs and relaunches right away. The only
remaining restart deferrals are a rename/operation already
running and a fullscreen app (the silent download still
proceeds during a game). Note: a build installed before
that patch still applies its old wait to that one update —
use Check for updates to install it immediately.

New in v1.4.13: updates are fully automatic. The app checks on
opening and every ~10 minutes while open, and a newer version — or
a same-version patched build — downloads, verifies (name, size,
SHA-256), installs silently, and relaunches with no button press.
The download runs silently in the background at a reduced rate,
even over a fullscreen game — no prompts, no focus steal; only
the restart waits while a rename is running or another app is
fullscreen, and the verified
installer is swapped in at that moment. If an
install fails, or the new build crashes on its first launch, the
old version is restored. A short note after an update says what
changed. Settings keeps **Check for updates** and
**Reinstall / patch** as the manual path; they install right away,
skipping the waits. The status line in the footer and Settings
shows the version, machine role, last check, and result.
The update download also streams to disk instead of sitting in
memory, settings save once after typing instead of per
keystroke, and the Windows installer is about 25% smaller.

Patched (2026-12-24): auto-update audit fixes — the restart now
also waits out a fullscreen app on macOS (not just Windows),
and the opening check always fetches fresh so an update found
and deferred in a previous session cannot be stranded by a
cached ETag. Same v1.4.13, rebuilt in place; the in-app update
check offers it as a patched build.

Patched (2026-12-24): removed the staged-rollout delay — updates
now download as soon as they are found on every machine, with no
server-first hour wait. Same v1.4.13, rebuilt in place; the
in-app update check offers it as a patched build.

Patch (2026-12-21): Windows icon is now backgroundless — just
the artwork, no dark square behind it, on the exe, installer,
shortcuts, and right-click menu, which now point at a new
FileNamerAI-v4.ico so Windows drops the cached icon. The Mac
icon keeps its near-black padded background, so the DMG is
unchanged. Same v1.4.12, Windows downloads rebuilt in place.

Patch (2026-12-21): icon corners fixed on Windows — the new
icon's rounded corners now have transparent corners instead of
flat grey squares on the exe, installer, shortcuts, and
right-click menu, which now point at a new FileNamerAI-v3.ico
so Windows drops the cached icon. The Mac icon was already
padded and masked correctly, so the DMG is unchanged. Same
v1.4.12, Windows downloads rebuilt in place.

Patch (2026-12-21): new app icon, matching the rest of my apps —
on the Windows exe, installer, shortcuts, and right-click menu,
and in the Mac app. Same v1.4.12, rebuilt in place; the in-app
update check offers it as a patched build.

New in v1.4.12: the app checks for updates on opening and shows a
banner when a newer version, or a same-version patched build, is
available. **Update now** downloads the release, verifies its name,
size, and SHA-256 digest against what GitHub reports, installs it
(silently on Windows; on Mac the app bundle is swapped in place, with
the old version restored if anything fails), and relaunches.
**Dismiss** quiets that exact build only. Settings also has
**Reinstall / patch** for repairing a broken install. Notes for older
versions are on the
[Releases](https://github.com/shawnrodis/FileNamerAI/releases) page.

Automatic update needs a normal install (the Windows installer folder
or the Mac app bundle). A copy run from an extracted zip falls back to
offering the downloaded installer for manual install.

<p align="center">
  <img src="assets/screenshot-settings.png" alt="The File Namer AI Settings tab: update check, Reinstall / patch, and local AI (Ollama) connection" width="640">
  <br><em>Settings: updates, Reinstall / patch, and the Ollama connection.</em>
</p>

<p align="center">
  <img src="assets/screenshot-settings-2.png" alt="More Settings: Ollama models, right-click menu options, and advanced photo/video naming" width="640">
  <br><em>Models, the right-click menu, and advanced photo/video naming.</em>
</p>

<p align="center">
  <img src="assets/screenshot-settings-3.png" alt="Advanced photo/video naming options in Settings" width="640">
  <br><em>Advanced naming: date order, separator, seconds, and collisions.</em>
</p>

<p align="center">
  <img src="assets/screenshot-settings-4.png" alt="How photos and videos are named, explained in Settings" width="640">
  <br><em>How photos and videos are named.</em>
</p>

<p align="center">
  <img src="assets/screenshot-settings-5.png" alt="Diagnostics and screenshot capture in Settings" width="640">
  <br><em>Diagnostics logging and screenshot capture.</em>
</p>

Settings also covers Ollama setup, model downloads, the right-click
menu, and photo/video naming options with a live preview.

## Known gaps

- Image-only PDFs do not get AI OCR yet; they fall back to date-based
  names.
- The earliest-date rule uses the embedded photo/video date plus file
  Modified, since File Created is not available on all platforms here.

## Building

Rust core (`rust/`) plus a [Flutter](https://flutter.dev/) UI over a
hand-written C ABI; the older egui version is on the `egui-legacy`
branch. Windows builds run in GitHub Actions. The exe needs
`flutter_windows.dll` and `data/` beside it, so use the setup exe or
extract the whole zip.

## Donations

Free and open source, and staying that way. If it helped and you feel
like saying thanks: [Venmo @Shawn-Rodis](https://venmo.com/u/Shawn-Rodis)
or [Cash App $ShawnRodis](https://cash.app/$ShawnRodis). Optional, any
amount, none expected.

## License

GNU General Public License v3.0. See [LICENSE](LICENSE).
