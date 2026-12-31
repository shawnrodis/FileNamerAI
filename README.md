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

Automatic by default: checks GitHub on opening, downloads and verifies a new version or same-version patch, and installs it without interrupting a rename. Check for updates / Reinstall in Settings run right away. A diagnostics log (on by default) records startup, renames, updates, and crashes; Copy log / Send log are in Settings, and nothing is sent unless you submit it. Latest is v1.4.13. Patched 2026-12-31: updates download a small delta against the cached previous installer/DMG when one matches, verified by hash with a full-download fallback, and CI builds use exact-key caches with a weekly cold build. Patched 2026-12-30 for update-proof and Mac Application Support fixes. Full notes are on the [Releases page](https://github.com/shawnrodis/FileNamerAI/releases).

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
