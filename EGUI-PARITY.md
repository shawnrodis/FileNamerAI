# File Namer AI — egui parity checklist (local working note, NOT committed)

Rule (Shawn, 2026-10-27): ALL behaviours of the egui version are the spec.
No Flutter-only shortcuts. A gap is reported as a blocker, not silently dropped.

## Already parity (Rust core extracted from egui-legacy, so naming is shared)
- Photo/video deterministic naming: BRU-style MM-DD-YY-HH-MM-SS, earliest wins
  (EXIF DateTimeOriginal + file Created + Modified), videos always :00,
  photos WITH real EXIF (0x9003) keep seconds, WITHOUT truncate :00,
  _1/_2 collisions only, trailing _N ignored for already-correct.
- Documents: pdf-extract / Office zip-XML, Ollama /api/chat, sender+type
  prompt (never field labels), _DD-Mon-YYYY Title Case, invented-date and
  invented-title guards, Force AI OCR for image-only PDFs via vision model.
- Batch collision resolution via Rust resolve_batch (date style vs _1 for docs).
- Settings migration from egui FileNamerAI.ini on first launch only.
- Right-click verb: HKCU *\shell\FileNamerAI, "Rename with File Namer AI",
  MultiSelectModel Player, Win11 "Show more options", per-user, no admin.
- Models section: Refresh, Download & Install Ollama, Download missing models,
  per-model Download, Installed/Not installed status.
- Advanced photo/video naming: date order, separator, time, seconds rule,
  timestamp source (earliest/latest/exif-only), prefix/suffix, live preview,
  Reset to defaults. Settings order matches egui: updates, Local AI, Models,
  right-click menu, Advanced (collapsing), dating explainer.

## Fixed in v1.4.1 (unreleased at time of writing)
- Trial label removed (was "File Namer AI — Flutter Trial" in AppBar/title).
- Windows exe icon restored (workflow now copies assets/FileNamerAI.ico).
- Checkboxes instead of toggles (egui used checkboxes).
- Collision suffix choice _1 / -1 / (1) / None (egui had _1/-1/(1)).
- Update auto-check on start (egui auto-checked on Settings open).
- Version via single appVersion constant (was hardcoded '1.4.0' in check).
- Right-click launch args: main() ignored them, app opened empty. Now
  main(List<String> args) + Platform.executableArguments fallback, flags
  filtered, files added + auto-proposed (single view / batch table).
- Drop + Add Files instantly propose (egui auto-proposed on drop).
  Only newly added files are proposed; collisions re-checked across all.

## Fixed in v1.4.2 (unreleased at time of writing)
- Multi-select right-click opens ONE window: egui coordinate_files() ported to Dart main() (coordinator lock + 900ms drop collection in %TEMP%/FileNamerAI-batch, stragglers exit quietly before any window). Plus fna_ensure_multiselect exposed and called on every launch, as egui main() did, repairing a wrong-model verb for the NEXT multi-select.
- Note: this fixes simultaneous multi-select launches. Adding to an already-open window is NOT egui behaviour either (egui opened a new batch window for a later launch) — do not claim it.

## Fixed in v1.4.3 (unreleased at time of writing)
- Batch no-rename indicator (egui parity): already-correct rows now show
  "✓ <name>" in green in the Final name column (like egui's NoOp row),
  the propose log counts "X to rename • Y already named • Z errors"
  (egui batch footer), a batch where everything is already correct says
  "No renames needed" plainly, and Rename All is disabled when nothing
  is renameable. Single view already had the ✓ message; its Rename
  button is now also disabled when already correct.
- Update auto-install: Dart port of the UC v1.1.2 pattern — HTTP 200,
  non-empty + MZ bytes + size match, download to %TEMP%, launch via a
  delayed temp .bat (timeout /t 2, then start, self-delete), exit only
  after a successful launch, "Download failed" and no exit on any
  failure. Settings shows a Download & Install button + progress %
  when an update is available. Done in Dart (no new Rust FFI needed).

## Still open (do NOT claim parity until these are done)
1. Adding to an already-open window: v1.4.2 fixed simultaneous
   multi-select launches. If the app is already running and another file
   is right-clicked, Flutter still opens a second window; egui opened a
   new batch window for a later launch too, so this is beyond parity —
   only build it if Shawn explicitly asks for single-instance.
2. Drop anywhere: egui Settings window had its own drop zone. Flutter's
   drop zone is only on the Rename tab; dropping on the Settings tab does
   nothing. Fix: global drop (or a Settings drop zone) that adds, proposes,
   and switches to Rename.
3. Window structure: egui had separate windows (single 600x560, batch
   760x540, Settings). Flutter collapses them into Rename/Settings tabs in
   one window. Sections/labels/buttons match; window count does not.
   This is the one structural difference that may stay, but it must be
   named, not hidden — and only if Shawn accepts tabs as equivalent.
4. Mac build: egui had a Mac DMG (v1.3.20). Flutter Mac workflow does not
   exist yet. Windows-only until then, and the description/README must
   keep saying so.

## Not gaps (checked, do not re-open)
- File Created time and EXIF: handled in the Rust core (md.created(),
  exif crate, 0x9003), NOT by Dart FileStat. The old Flutter comment about
  Created/EXIF being Dart-limited is stale.
- Installer seamless update over egui: deletes old FileNamerAI.exe on
  install/uninstall, same install folder, settings migrate (above).
