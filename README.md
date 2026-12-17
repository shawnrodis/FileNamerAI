# File Namer AI

<p align="center">
  <img src="assets/icon.png" alt="File Namer AI app icon" width="120">
</p>

Right-click any file, or drag files onto the app, to rename them locally:
photos and videos get automatic, customizable date-based names, documents —
including Word, Excel, and PowerPoint files — get smart names from their
contents, in batches too. Available for Windows and Mac.
No cloud, no uploads — naming is fully local. The one network call the
app makes besides local Ollama is checking GitHub for a newer release of
itself (below); no files or names are ever sent anywhere.

Built with a Rust core and a [Flutter](https://flutter.dev/) UI, in the
style of RustDesk: all naming, extraction, and Ollama logic lives in
`rust/` (extracted from the egui app) and is called from Flutter via
FFI (`lib/rust_bridge.dart`, hand-written C ABI — no codegen). The
previous all-Rust egui version is preserved on the `egui-legacy`
branch. Distributed as an installer, no console window. Runs as a
normal user (no administrator rights needed).

<p align="center">
  <img src="assets/screenshot-rename.png" alt="The File Namer AI Rename tab: drop files here to rename them" width="640">
  <br><em>The Rename tab — drop files in, propose names, rename.</em>
</p>

<p align="center">
  <img src="assets/screenshot-settings.png" alt="The File Namer AI Settings tab: update check, Reinstall / patch, and local AI (Ollama) connection" width="640">
  <br><em>Settings — updates, Reinstall / patch, and local AI (Ollama).</em>
</p>

<p align="center">
  <img src="assets/screenshot-settings-2.png" alt="More Settings: Ollama models, right-click menu options, and advanced photo/video naming" width="640">
  <br><em>Models, the right-click menu, and advanced photo/video naming.</em>
</p>

## Download

Grab the latest release from
[Releases](https://github.com/shawnrodis/FileNamerAI/releases):

- **Windows:** `FileNamerAI-Setup-vX.Y.Z.exe` installer — per-user
  install, no admin rights needed. It places the app in
  `%LOCALAPPDATA%\FileNamerAI`, registers the right-click menu, and adds
  an uninstaller.
- **Mac:** `FileNamerAI-vX.Y.Z.dmg` — available since v1.4.5.

## What's new in v1.4.12

- **Automatic update, modeled on Homestead.** The app checks GitHub for
  updates each time it opens. A newer version — or a same-version
  *patched build* (detected by the release asset's fingerprint:
  name|size|updated_at|digest, so a rebuilt release under the same
  version number is still offered) — shows a banner on the Rename tab
  and in Settings, with **Update now** and **Dismiss**. Dismiss is per
  exact build: that build stays quiet, a newer or re-patched one is
  offered again, and Update now in Settings still works after a
  dismiss.
- **Update now installs and relaunches.** The download is verified
  (exact asset name and size, plus SHA-256 against the digest GitHub
  reports) before anything runs. On Windows the installer then runs
  silently over the current copy and the app relaunches. On Mac the
  disk image is downloaded in-app, the new app bundle is swapped in
  place (quarantine stripped, so no Gatekeeper prompt), and the app
  relaunches — if anything fails, the old version is restored and the
  downloaded disk image is offered for manual install instead.
- **Manual fallback stays.** Settings > **Reinstall / patch** still
  downloads the latest release and installs it over the current copy,
  for repairing a broken install.
- The update check is the app's only network call besides local
  Ollama: it asks GitHub for the latest release of this repo and
  downloads that release's installer/disk image. Nothing is uploaded.
- Mac builds now run unsandboxed (like the Windows build and
  Homestead): the bundle-swap self-update cannot work from inside the
  app sandbox, and a local file renamer needs broad file access
  anyway. Settings migrate out of the old sandbox container on first
  launch.
- Optional donation links (Venmo / Cash App) at the bottom of this
  README — any amount, none expected.

## How it works

1. Run the app once and click **"Add to right-click menu"** (writes a
   per-user registry entry — no admin needed).
2. For documents: install [Ollama](https://ollama.com), then download the
   naming model in the app's Settings > Models section (or
   `ollama pull qwen2.5:3b`, a ~2GB download, one time). Not needed for
   photos/videos.
3. Right-click any file → "Rename with File Namer AI" (select several files
   to rename them all in one batch window), or drag files onto the app:
   one file opens the rename dialog, several open the batch table.

## Naming rules

- **Photos and videos, deterministic, no AI:** automatic date-based names
  (`MM-DD-YY-HH-MM-SS`). The earliest date wins across the photo's date
  taken, the video's embedded media-created date, and file dates.
  Photos with a real date taken keep full seconds; photos without one
  (screenshots, chat downloads) are truncated to the minute (`:00`
  seconds). Videos are always truncated to the minute.
- **Documents, local AI only:** the app reads the document's text and asks
  local Ollama for a descriptive name — the document's subject, or sender
  + document type, never a field label from the document. Dates are
  written as `DD-Mon-YYYY`, with an underscore only before the date.
  Dates and titles are checked against the document's actual contents
  and are never invented; if a date or title can't be verified, it is
  stripped or the model tries again.
- **Collisions and already-correct names:** two files sharing a timestamp
  get a `_1`, `_2` suffix; files that are already correctly named are
  left alone.

## Settings

Settings mirror the previous version: Check for updates / Update now /
Dismiss this build / Reinstall / patch at the top, Ollama connection and models
(Check, Download & Install Ollama, Download missing models, per-model
download with progress), right-click menu, advanced photo/video naming
(date order, separator, time on/off, seconds rule, timestamp source,
collision suffix, prefix/suffix, live preview), Reset to defaults, and
The app also checks for updates on opening and offers Update now in a
banner (see What's new in v1.4.12); Reinstall / patch downloads the
latest release and installs it over the current copy, for repairing a
broken install. The app follows your Windows light/dark
mode automatically.

## Building (Windows, via GitHub Actions)

This repo is built on `windows-latest` by `.github/workflows/windows.yml`:
Flutter stable → `flutter create --platforms=windows` → copy
`lib/main.dart` and `pubspec.yaml` over the generated project →
`flutter pub get` → `flutter build windows --release` → zip the whole
Release folder (and build the NSIS installer from
`installer/installer.nsi`) → upload artifacts. The exe alone will not
run: it needs `flutter_windows.dll` and `data/`. Extract the whole zip,
or use the setup exe, then run the app inside it.

## Gaps (honest, not hidden)

- AI OCR for image-only PDFs via Ollama vision — not wired up yet
  (the vision model field exists in Settings, but image-only PDFs fall
  back to date-based names for now).
- Automatic update needs the app installed as a normal app (Windows
  installer folder / Mac .app bundle). A copy run from an extracted
  zip or a bare binary falls back to manual install — the downloaded
  installer/disk image is offered instead of swapping in place.
- File Created time is not available in Dart on all platforms, so the
  earliest-date rule uses the photo/video embedded date + file Modified
  here, where the previous version also used file Created.

## Donations

File Namer AI is free and open source, and it will stay that way.
If it helped you and you'd like to say thanks, donations are
completely optional — any amount is good, and no amount is expected.

- **Venmo:** [@Shawn-Rodis](https://venmo.com/u/Shawn-Rodis)
- **Cash App:** [$ShawnRodis](https://cash.app/$ShawnRodis)

## License

GNU General Public License v3.0 — see [LICENSE](LICENSE).
