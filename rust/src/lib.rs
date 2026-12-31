//! File Namer AI — Rust core (RustDesk-style: Rust logic, Flutter UI).
//! Extracted from the egui app (branch egui-legacy, v1.3.20), with ALL
//! egui UI code stripped. The Flutter UI calls this library through a
//! plain C ABI (see the fna_* exports at the bottom) via Dart's ffi
//! package. No flutter_rust_bridge codegen is used: codegen output is
//! version-sensitive to the Flutter/Dart toolchain and cannot be
//! verified on a Linux VM without a Flutter SDK, whereas a C ABI
//! cdylib needs only `cargo build` on the Actions Windows runner.
//! Behaviour is the egui logic, unchanged: photo/video date naming,
//! document extraction, Ollama naming guards, model pull, menu
//! registration, and batch collision resolution.

mod delta;

use chrono::{Datelike, Timelike};
use serde::{Deserialize, Serialize};
use std::ffi::{CStr, CString};
use std::io::{BufReader, Read, Seek, SeekFrom, Write};
use std::os::raw::c_char;
use std::path::{Path, PathBuf};
use std::process::Command;
use std::time::Duration;

const DEFAULT_OLLAMA_URL: &str = "http://localhost:11434";
const DEFAULT_MODEL: &str = "qwen2.5:3b";
const DEFAULT_VISION_MODEL: &str = "moondream";
const MAX_CONTENT_CHARS: usize = 4000;
const MENU_KEY: &str = r"Software\Classes\*\shell\FileNamerAI";
const QUICK_MENU_KEY: &str = r"Software\Classes\*\shell\FileNamerAIQuick";
const OLLAMA_SETUP_URL: &str = "https://ollama.com/download/OllamaSetup.exe";

const CRASH_APP_NAME: &str = "FileNamerAI";

/// Diagnostics log path before Dart registers the real one
/// (app-support folder, resolved by path_provider in Dart).
fn fallback_log_path() -> PathBuf {
    if let Ok(appdata) = std::env::var("APPDATA") {
        return PathBuf::from(appdata)
            .join("FileNamerAI")
            .join("filenamer_diagnostics.log");
    }
    if let Ok(home) = std::env::var("HOME") {
        return PathBuf::from(home)
            .join("Library/Application Support")
            .join("filenamer_diagnostics.log");
    }
    std::env::temp_dir().join("filenamer_diagnostics.log")
}

fn ffi_guard_i32(name: &str, f: impl FnOnce() -> i32) -> i32 {
    install_panic_hook();
    std::panic::catch_unwind(std::panic::AssertUnwindSafe(f)).unwrap_or_else(|_| {
        let _ = name;
        0
    })
}

fn ffi_guard_void(f: impl FnOnce()) {
    install_panic_hook();
    let _ = std::panic::catch_unwind(std::panic::AssertUnwindSafe(f));
}

// ---------------------------------------------------------------------------
// Crash reports + diagnostics containment
//
// A Rust panic writes <App>-crash-<timestamp>.log into the real
// Downloads folder (Windows Known Folder, so a redirected
// D:\Downloads is honoured; ~/Downloads elsewhere): version,
// panic message/location, backtrace when available, and the
// recent diagnostics log tail. Never overwrites, throttled so a
// repeating panic cannot fill Downloads, and redacted (profile
// paths, usernames, UNC hosts) because the file is meant to be
// sent for diagnosis. The Dart side registers the Downloads
// folder it resolved and the diagnostics log path via
// set_crash_context; before that (crash on opening) the Rust
// side resolves Downloads itself and tails the fallback log.
// ---------------------------------------------------------------------------

static CRASH_CONTEXT: std::sync::Mutex<Option<(PathBuf, PathBuf)>> =
    std::sync::Mutex::new(None);
static CRASH_WRITTEN: std::sync::atomic::AtomicUsize =
    std::sync::atomic::AtomicUsize::new(0);
static CRASH_LAST: std::sync::Mutex<Option<(String, std::time::Instant)>> =
    std::sync::Mutex::new(None);
static CRASH_IN_HOOK: std::sync::atomic::AtomicBool =
    std::sync::atomic::AtomicBool::new(false);

fn set_crash_context(downloads: PathBuf, log_file: PathBuf) {
    if let Ok(mut slot) = CRASH_CONTEXT.lock() {
        *slot = Some((downloads, log_file));
    }
    install_panic_hook();
}

#[cfg(windows)]
fn downloads_dir() -> PathBuf {
    // SHGetKnownFolderPath(FOLDERID_Downloads) — the real Known
    // Folder, which may be redirected off the profile drive.
    #[repr(C)]
    struct Guid {
        data1: u32,
        data2: u16,
        data3: u16,
        data4: [u8; 8],
    }
    const FOLDERID_DOWNLOADS: Guid = Guid {
        data1: 0x374de290,
        data2: 0x123f,
        data3: 0x4565,
        data4: [0x91, 0x64, 0x39, 0xc4, 0x92, 0x5e, 0x46, 0x7b],
    };
    #[link(name = "shell32")]
    extern "system" {
        fn SHGetKnownFolderPath(
            rfid: *const Guid,
            flags: u32,
            token: *mut std::ffi::c_void,
            path: *mut *mut u16,
        ) -> i32;
    }
    #[link(name = "ole32")]
    extern "system" {
        fn CoTaskMemFree(pv: *mut std::ffi::c_void);
    }
    unsafe {
        let mut raw: *mut u16 = std::ptr::null_mut();
        let hr = SHGetKnownFolderPath(
            &FOLDERID_DOWNLOADS,
            0,
            std::ptr::null_mut(),
            &mut raw,
        );
        if hr == 0 && !raw.is_null() {
            let mut len = 0usize;
            while *raw.add(len) != 0 {
                len += 1;
            }
            let path = String::from_utf16_lossy(
                std::slice::from_raw_parts(raw, len),
            );
            CoTaskMemFree(raw as *mut std::ffi::c_void);
            if !path.is_empty() {
                return PathBuf::from(path);
            }
        }
    }
    if let Ok(profile) = std::env::var("USERPROFILE") {
        if !profile.is_empty() {
            return PathBuf::from(profile).join("Downloads");
        }
    }
    std::env::temp_dir()
}

#[cfg(not(windows))]
fn downloads_dir() -> PathBuf {
    if let Ok(home) = std::env::var("HOME") {
        if !home.is_empty() {
            return PathBuf::from(home).join("Downloads");
        }
    }
    std::env::temp_dir()
}

/// Strip profile paths / usernames / UNC hosts from crash text.
fn redact_sensitive(text: &str) -> String {
    let mut out = text.to_string();
    for (var, label) in [
        ("APPDATA", "%APPDATA%"),
        ("LOCALAPPDATA", "%LOCALAPPDATA%"),
        ("USERPROFILE", "~"),
        ("HOME", "~"),
        ("TEMP", "%TEMP%"),
        ("TMP", "%TEMP%"),
    ] {
        if let Ok(v) = std::env::var(var) {
            if v.len() > 3 {
                out = out.replace(&v, label);
                out = out.replace(&v.replace('\\', "/"), label);
            }
        }
    }
    // Generic shapes: C:\Users\<name>\, /Users/<name>/,
    // /home/<name>/, \\<host>\.
    for marker in ["\\Users\\", "/Users/", "/home/"] {
        let lower = out.to_ascii_lowercase();
        let needle = marker.to_ascii_lowercase();
        let mut rebuilt = String::new();
        let mut rest = out.as_str();
        let mut rest_lower = lower.as_str();
        while let Some(pos) = rest_lower.find(&needle) {
            let after = pos + marker.len();
            let tail = &rest[after..];
            let end = tail
                .find(|c| c == '\\' || c == '/' || c == ' ' || c == '"')
                .unwrap_or(tail.len());
            rebuilt.push_str(&rest[..after]);
            rebuilt.push_str("<user>");
            rest = &tail[end..];
            rest_lower = &rest_lower[after + end..];
        }
        rebuilt.push_str(rest);
        out = rebuilt;
    }
    // UNC host: \\HOST\share
    {
        let mut rebuilt = String::new();
        let mut rest = out.as_str();
        while let Some(pos) = rest.find("\\\\") {
            let after = pos + 2;
            let tail = &rest[after..];
            match tail.find('\\') {
                Some(end) if end > 0 && !tail[..end].contains(' ') => {
                    rebuilt.push_str(&rest[..pos]);
                    rebuilt.push_str("\\\\<host>");
                    rest = &tail[end..];
                }
                _ => break,
            }
        }
        rebuilt.push_str(rest);
        out = rebuilt;
    }
    out
}

fn crash_log_tail(log_file: &PathBuf) -> String {
    let Ok(text) = std::fs::read_to_string(log_file) else {
        return String::new();
    };
    let lines: Vec<&str> = text.lines().collect();
    let start = lines.len().saturating_sub(200);
    let tail = lines[start..].join("\n");
    if tail.len() > 32768 {
        let mut cut = tail.len() - 32768;
        while !tail.is_char_boundary(cut) {
            cut += 1;
        }
        tail[cut..].to_string()
    } else {
        tail
    }
}

/// Write one crash report; returns its path. Throttled: at most
/// 5 per process, same signature at most once a minute. Never
/// overwrites an existing file. Never panics.
fn write_crash_report(kind: &str, message: &str, backtrace: &str) -> Option<PathBuf> {
    use std::io::Write;
    let signature = format!("{kind}:{message}");
    {
        let mut last = CRASH_LAST.lock().ok()?;
        if let Some((sig, when)) = last.as_ref() {
            if *sig == signature && when.elapsed() < Duration::from_secs(60) {
                return None;
            }
        }
        if CRASH_WRITTEN.load(std::sync::atomic::Ordering::SeqCst) >= 5 {
            return None;
        }
        *last = Some((signature, std::time::Instant::now()));
    }
    CRASH_WRITTEN.fetch_add(1, std::sync::atomic::Ordering::SeqCst);
    let (dir, log_file) = match CRASH_CONTEXT.lock() {
        Ok(slot) => match slot.as_ref() {
            Some((d, l)) => (d.clone(), l.clone()),
            None => (downloads_dir(), fallback_log_path()),
        },
        Err(_) => (downloads_dir(), fallback_log_path()),
    };
    std::fs::create_dir_all(&dir).ok()?;
    let stamp = chrono::Local::now().format("%Y%m%d-%H%M%S");
    let mut file = None;
    let mut path = PathBuf::new();
    for i in 1..=99 {
        let name = if i == 1 {
            format!("{CRASH_APP_NAME}-crash-{stamp}.log")
        } else {
            format!("{CRASH_APP_NAME}-crash-{stamp}-{i}.log")
        };
        path = dir.join(&name);
        match std::fs::OpenOptions::new()
            .write(true)
            .create_new(true)
            .open(&path)
        {
            Ok(f) => {
                file = Some(f);
                break;
            }
            Err(_) => continue,
        }
    }
    let mut file = file?;
    let tail = crash_log_tail(&log_file);
    let body = format!(
        "{CRASH_APP_NAME} crash report\ntime: {}\nversion: {}\nos: {} {}\nkind: {kind}\nerror: {message}\n\nbacktrace:\n{}\n\nrecent log tail:\n{}\n",
        chrono::Local::now().to_rfc3339(),
        env!("CARGO_PKG_VERSION"),
        std::env::consts::OS,
        std::env::consts::ARCH,
        if backtrace.trim().is_empty() {
            "(not available)"
        } else {
            backtrace.trim()
        },
        if tail.trim().is_empty() {
            "(empty)"
        } else {
            tail.trim()
        },
    );
    file.write_all(redact_sensitive(&body).as_bytes()).ok()?;
    // Log line (basename only) into the diagnostics log itself.
    if let Some(parent) = log_file.parent() {
        let _ = std::fs::create_dir_all(parent);
    }
    if let Ok(mut log) = std::fs::OpenOptions::new()
        .create(true)
        .append(true)
        .open(&log_file)
    {
        let name = path
            .file_name()
            .map(|n| n.to_string_lossy().to_string())
            .unwrap_or_default();
        let _ = writeln!(
            log,
            "{} crash report written to Downloads: {name} ({kind})",
            chrono::Local::now().format("%Y-%m-%dT%H:%M:%S")
        );
    }
    Some(path)
}

fn install_panic_hook() {
    static ONCE: std::sync::Once = std::sync::Once::new();
    ONCE.call_once(|| {
        let previous = std::panic::take_hook();
        std::panic::set_hook(Box::new(move |info| {
            // Re-entry guard: a failure inside the hook must not
            // recurse or abort the process from the hook itself.
            if !CRASH_IN_HOOK.swap(true, std::sync::atomic::Ordering::SeqCst) {
                let loc = info
                    .location()
                    .map(|l| format!("{}:{}", l.file(), l.line()))
                    .unwrap_or_default();
                let payload = if let Some(s) = info.payload().downcast_ref::<&str>() {
                    s.to_string()
                } else if let Some(s) = info.payload().downcast_ref::<String>() {
                    s.clone()
                } else {
                    "panic".to_string()
                };
                let bt = std::backtrace::Backtrace::force_capture().to_string();
                let _ = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
                    write_crash_report(
                        "rust panic",
                        &format!("{loc}: {payload}"),
                        &bt,
                    );
                }));
                CRASH_IN_HOOK.store(false, std::sync::atomic::Ordering::SeqCst);
            }
            previous(info);
        }));
    });
}

/// FFI panic containment: a Rust panic must never unwind across
/// the C ABI into Dart (that aborts the whole app). Failure
/// returns honest JSON; the panic hook has already written the
/// crash report to Downloads.
fn ffi_guard(name: &str, f: impl FnOnce() -> serde_json::Value) -> *mut c_char {
    install_panic_hook();
    match std::panic::catch_unwind(std::panic::AssertUnwindSafe(f)) {
        Ok(v) => json_ptr(v),
        Err(_) => json_ptr(serde_json::json!({
            "ok": false,
            "kind": "error",
            "error": format!("{name} failed internally (contained); a crash report was written to Downloads"),
            "log": [format!("ERROR: {name} failed internally and was contained; the app stays open. A crash report was written to Downloads.")],
        })),
    }
}

/// Sanitize spawn args for the log: URL query stripped,
/// profile paths/UNC hosts redacted, each arg capped.
fn sanitize_spawn_args(args: &[String]) -> String {
    if args.is_empty() {
        return "(none)".into();
    }
    args.iter()
        .map(|arg| {
            let mut a = arg.clone();
            if a.starts_with("http://") || a.starts_with("https://") {
                if let Some(q) = a.find(['?', '#']) {
                    a.truncate(q);
                }
            }
            let a = redact_sensitive(&a);
            if a.chars().count() > 120 {
                format!("{}...", a.chars().take(117).collect::<String>())
            } else {
                a
            }
        })
        .collect::<Vec<_>>()
        .join(" ")
}

/// Defender-relevant classification of a Windows error code:
/// a quarantined/blocked file must be distinguishable in the
/// log from an ordinary failure.
pub fn classify_os_error(code: i32) -> &'static str {
    match code {
        2 | 3 => "not-found (quarantine-suspected if the file was installed)",
        5 => "access-denied (Defender/SmartScreen block suspected)",
        32 | 33 => "sharing-violation (file locked)",
        225 => "virus-infected/blocked by antivirus",
        226 => "virus-deleted (quarantined by antivirus)",
        1223 => "uac-cancelled (elevation declined)",
        _ => "other",
    }
}

/// Append one line to the diagnostics log (same file Dart
/// writes, registered via set_crash_context). Best effort.
fn diag_log(msg: &str) {
    let log_file = match CRASH_CONTEXT.lock() {
        Ok(slot) => match slot.as_ref() {
            Some((_, l)) => l.clone(),
            None => fallback_log_path(),
        },
        Err(_) => fallback_log_path(),
    };
    if let Some(parent) = log_file.parent() {
        let _ = std::fs::create_dir_all(parent);
    }
    if let Ok(mut log) = std::fs::OpenOptions::new()
        .create(true)
        .append(true)
        .open(&log_file)
    {
        let _ = writeln!(
            log,
            "{} {}",
            chrono::Local::now().format("%Y-%m-%dT%H:%M:%S%.3f"),
            msg
        );
    }
}

/// Spawn instrumentation: EVERY process the Rust core starts
/// appends one line to the diagnostics log — timestamp, app,
/// pid, exe basename, sanitized args, creation flags, parent
/// context — so a stray console window can be pinned to the
/// exact spawn that made it. Best effort, never fails a spawn.
fn spawn_log(pid: u32, exe: &str, args: &[String], flags: &str, context: &str) {
    let log_file = match CRASH_CONTEXT.lock() {
        Ok(slot) => match slot.as_ref() {
            Some((_, l)) => l.clone(),
            None => fallback_log_path(),
        },
        Err(_) => fallback_log_path(),
    };
    if let Some(parent) = log_file.parent() {
        let _ = std::fs::create_dir_all(parent);
    }
    if let Ok(mut log) = std::fs::OpenOptions::new()
        .create(true)
        .append(true)
        .open(&log_file)
    {
        let base = Path::new(exe)
            .file_name()
            .map(|n| n.to_string_lossy().into_owned())
            .unwrap_or_else(|| exe.to_string());
        let _ = writeln!(
            log,
            "{} spawn app=FileNamerAI pid={pid} exe={base} args={} \
             flags={flags} parent_context={context}",
            chrono::Local::now().format("%Y-%m-%dT%H:%M:%S%.3f"),
            sanitize_spawn_args(args),
        );
    }
}

fn spawn_exit_log(pid: u32, exe: &str, code: i32, ms: u128, context: &str) {
    let log_file = match CRASH_CONTEXT.lock() {
        Ok(slot) => match slot.as_ref() {
            Some((_, l)) => l.clone(),
            None => fallback_log_path(),
        },
        Err(_) => fallback_log_path(),
    };
    if let Ok(mut log) = std::fs::OpenOptions::new()
        .create(true)
        .append(true)
        .open(&log_file)
    {
        let base = Path::new(exe)
            .file_name()
            .map(|n| n.to_string_lossy().into_owned())
            .unwrap_or_else(|| exe.to_string());
        let _ = writeln!(
            log,
            "{} spawn exit app=FileNamerAI pid={pid} exe={base} \
             code={code} ms={ms} parent_context={context}",
            chrono::Local::now().format("%Y-%m-%dT%H:%M:%S%.3f"),
        );
    }
}

/// Spawn a GUI exe (the update helper, from the LocalAppData
/// update cache under its real name) with no console:
/// CREATE_NO_WINDOW | DETACHED_PROCESS, returning its pid.
/// No shell, no batch file, no script host. Dropping the
/// Child handle does not kill it, so the helper outlives us.
fn spawn_hidden_exe(program: &str, args: &[String]) -> Result<u32, String> {
    if program.trim().is_empty() {
        return Err("empty program path".into());
    }
    #[cfg(windows)]
    {
        let mut cmd = Command::new(program);
        cmd.args(args)
            .stdin(std::process::Stdio::null())
            .stdout(std::process::Stdio::null())
            .stderr(std::process::Stdio::null());
        use std::os::windows::process::CommandExt;
        // CREATE_NO_WINDOW | DETACHED_PROCESS
        cmd.creation_flags(0x0800_0000 | 0x0000_0008);
        let child = cmd.spawn().map_err(|e| {
            diag_log(&format!(
                "defender-relevant: helper spawn failed: {e} [{}]",
                classify_os_error(e.raw_os_error().unwrap_or(-1))));
            format!("could not spawn helper: {e} [{}]",
                    classify_os_error(
                        e.raw_os_error().unwrap_or(-1)))
        })?;
        spawn_log(
            child.id(),
            program,
            args,
            "CREATE_NO_WINDOW|DETACHED_PROCESS(0x08000008)",
            "rust-spawn-hidden-exe",
        );
        Ok(child.id())
    }
    #[cfg(not(windows))]
    {
        let _ = args;
        Err("hidden exe spawn is Windows-only".into())
    }
}

#[derive(Clone, Debug, Serialize, Deserialize)]
#[serde(default)]
pub struct PhotoSettings {
    pub date_order: String,
    pub separator: String,
    pub include_time: bool,
    pub seconds: String,
    pub source: String,
    pub collision_suffix: String,
    pub prefix: String,
    pub suffix_text: String,
}
impl Default for PhotoSettings {
    fn default() -> Self {
        Self {
            date_order: "mm-dd-yy".into(),
            separator: "-".into(),
            include_time: true,
            seconds: "current".into(),
            source: "earliest".into(),
            collision_suffix: "_1".into(),
            prefix: String::new(),
            suffix_text: String::new(),
        }
    }
}
impl PhotoSettings {
    fn validated(mut self) -> Self {
        if !["mm-dd-yy", "yyyy-mm-dd", "dd-mm-yy"].contains(&self.date_order.as_str()) {
            self.date_order = "mm-dd-yy".into();
        }
        if self.separator != "-" && self.separator != "_" {
            self.separator = "-".into();
        }
        if !["current", "always", "never"].contains(&self.seconds.as_str()) {
            self.seconds = "current".into();
        }
        if !["earliest", "latest", "exif_only"].contains(&self.source.as_str()) {
            self.source = "earliest".into();
        }
        if !["_1", "-1", "(1)"].contains(&self.collision_suffix.as_str()) {
            self.collision_suffix = "_1".into();
        }
        self
    }
}

#[derive(Clone, Debug, Serialize, Deserialize)]
#[serde(default)]
pub struct Config {
    pub ollama_url: String,
    pub model: String,
    pub vision_model: String,
    pub append_date: bool,
    pub never_dates: bool,
    pub force_ocr: bool,
    pub photo: PhotoSettings,
}
impl Default for Config {
    fn default() -> Self {
        Self {
            ollama_url: DEFAULT_OLLAMA_URL.into(),
            model: DEFAULT_MODEL.into(),
            vision_model: DEFAULT_VISION_MODEL.into(),
            append_date: true,
            never_dates: false,
            force_ocr: false,
            photo: PhotoSettings::default(),
        }
    }
}
fn parse_config(json: &str) -> Config {
    let mut cfg: Config = serde_json::from_str(json).unwrap_or_default();
    cfg.photo = cfg.photo.validated();
    cfg
}

enum Extracted {
    /// Text for the AI to read (documents).
    Text(String),
    /// Deterministic date-based naming, no AI (photos, videos), plus the
    /// human-readable source of the date ("EXIF date taken", ...).
    DateTime(chrono::NaiveDateTime, &'static str),
}

fn parse_exif_dt(s: &str) -> Option<chrono::NaiveDateTime> {
    let s = s.trim().trim_matches('"').trim();
    // display_value() may render datetimes with colons (2026:01:01 12:05:40)
    // or dashes (2026-01-01 12:05:40) depending on the tag/writer.
    for fmt in ["%Y:%m:%d %H:%M:%S", "%Y-%m-%d %H:%M:%S"] {
        if let Ok(dt) = chrono::NaiveDateTime::parse_from_str(s, fmt) {
            return Some(dt);
        }
    }
    None
}

/// One EXIF parse answering both questions date naming asks:
/// (has a real DateTimeOriginal tag 0x9003, best EXIF datetime).
/// Other EXIF date tags (0x9004 Digitized, 0x0132 DateTime) don't count
/// as "real" — they're often just modification stamps on downloads /
/// screenshots — but they still serve as the datetime fallback, in
/// that priority order. Previously this opened and parsed the file
/// twice per photo (once per question).
fn exif_info(path: &Path) -> (bool, Option<chrono::NaiveDateTime>) {
    let file = match std::fs::File::open(path) {
        Ok(f) => f,
        Err(_) => return (false, None),
    };
    let mut reader = BufReader::new(file);
    let exif = match exif::Reader::new().read_from_container(&mut reader) {
        Ok(e) => e,
        Err(_) => return (false, None),
    };
    // Match by tag NUMBER across every IFD: some writers store EXIF tags
    // (e.g. DateTimeOriginal) as plain TIFF tags instead of in the EXIF IFD.
    // 0x9003 = DateTimeOriginal, 0x9004 = DateTimeDigitized, 0x0132 = DateTime.
    let mut has_original = false;
    let mut cands: Vec<(u8, String)> = Vec::new();
    for f in exif.fields() {
        match f.tag.number() {
            0x9003 => {
                has_original = true;
                cands.push((0, f.display_value().to_string()));
            }
            0x9004 => cands.push((1, f.display_value().to_string())),
            0x0132 => cands.push((2, f.display_value().to_string())),
            _ => {}
        }
    }
    cands.sort_by_key(|(prio, _)| *prio);
    let dt = cands.into_iter().find_map(|(_, s)| parse_exif_dt(&s));
    (has_original, dt)
}

/// Best available timestamp: EXIF (photos) / embedded media date (videos),
/// then file Created, then Modified, then now. Returns the source label too.
///
/// Default selection: the EARLIEST timestamp wins: file operations (copy,
/// rename, edit) happen at or after capture, so the earliest date is
/// closest to the original. Advanced settings can switch this to latest,
/// or to EXIF/media date only (file dates as fallback).
fn best_datetime_with_settings(
    path: &Path,
    is_video: bool,
    settings: &PhotoSettings,
) -> (chrono::NaiveDateTime, &'static str) {
    let mut primary: Vec<(chrono::NaiveDateTime, &'static str)> = Vec::new();
    // Seconds rule:
    // - "current" (default, per Shawn 2026-10-22, BRU parity):
    //   videos always truncate to :00; photos with real EXIF keep full
    //   seconds; photos without EXIF (screenshots, downloads) truncate.
    // - "always": truncate every candidate to :00.
    // - "never": keep full seconds for every candidate.
    // Applied before comparison so priority order is preserved.
    let (has_real_exif, exif_dt) = if is_video {
        (false, None)
    } else {
        exif_info(path)
    };
    let truncate = match settings.seconds.as_str() {
        "always" => true,
        "never" => false,
        _ => is_video || !has_real_exif,
    };
    let trunc = |dt: chrono::NaiveDateTime| -> chrono::NaiveDateTime {
        if truncate {
            dt.with_second(0)
                .and_then(|d| d.with_nanosecond(0))
                .unwrap_or(dt)
        } else {
            dt
        }
    };
    if is_video {
        if let Some(dt) = mp4_creation_datetime(path) {
            primary.push((trunc(dt), "video media date"));
        }
    } else if let Some(dt) = exif_dt {
        primary.push((trunc(dt), "EXIF date taken"));
    }
    let mut file_cands: Vec<(chrono::NaiveDateTime, &'static str)> = Vec::new();
    if let Ok(md) = std::fs::metadata(path) {
        if let Ok(st) = md.created() {
            let dt: chrono::DateTime<chrono::Local> = st.into();
            file_cands.push((trunc(dt.naive_local()), "file created date"));
        }
        if let Ok(st) = md.modified() {
            let dt: chrono::DateTime<chrono::Local> = st.into();
            file_cands.push((trunc(dt.naive_local()), "file modified date"));
        }
    }
    // EXIF-only: use the primary date alone when it exists; otherwise
    // fall back to the file dates (earliest of them) and label that
    // fallback honestly, so the UI never claims an EXIF date it didn't use.
    let cands: Vec<(chrono::NaiveDateTime, &'static str)> =
        if settings.source == "exif_only" {
            if primary.is_empty() {
                file_cands.clone()
            } else {
                primary
            }
        } else {
            primary.into_iter().chain(file_cands).collect()
        };
    if settings.source == "exif_only" && !cands.is_empty() {
        // Fallback path above already narrowed to file dates; pick earliest
        // among them regardless of the latest setting elsewhere.
        // (When a primary date exists, cands has exactly one entry.)
        if cands.len() > 1 {
            return cands
                .into_iter()
                .min_by_key(|(dt, _)| *dt)
                .unwrap();
        }
        return cands.into_iter().next().unwrap();
    }
    if settings.source == "latest" {
        cands.into_iter().max_by_key(|(dt, _)| *dt)
    } else {
        cands.into_iter().min_by_key(|(dt, _)| *dt)
    }
    .unwrap_or_else(|| {
        (
            chrono::Local::now().naive_local(),
            "current time (no date found)",
        )
    })
}

/// Single formatting path for photo/video date names, used by BOTH the
/// single-file and batch DateTime paths so they cannot drift apart.
/// Default output is exactly MM-DD-YY-HH-MM-SS (prefix/suffix blank).
/// The separator joins every component, including date-to-time.
fn format_photo_name(dt: chrono::NaiveDateTime, settings: &PhotoSettings) -> String {
    let sep = if settings.separator == "_" { "_" } else { "-" };
    let date = match settings.date_order.as_str() {
        "yyyy-mm-dd" => format!(
            "{:04}{}{:02}{}{:02}",
            dt.year(),
            sep,
            dt.month(),
            sep,
            dt.day()
        ),
        "dd-mm-yy" => format!(
            "{:02}{}{:02}{}{:02}",
            dt.day(),
            sep,
            dt.month(),
            sep,
            dt.year() % 100
        ),
        _ => format!(
            "{:02}{}{:02}{}{:02}",
            dt.month(),
            sep,
            dt.day(),
            sep,
            dt.year() % 100
        ),
    };
    let base = if settings.include_time {
        format!(
            "{}{}{:02}{}{:02}{}{:02}",
            date,
            sep,
            dt.hour(),
            sep,
            dt.minute(),
            sep,
            dt.second()
        )
    } else {
        date
    };
    format!("{}{}{}", settings.prefix, base, settings.suffix_text)
}

/// Collision suffix for date names only (AI document names keep "_1").
fn collision_name(stem: &str, n: u32, style: &str) -> String {
    match style {
        "-1" => format!("{stem}-{n}"),
        "(1)" => format!("{stem} ({n})"),
        _ => format!("{stem}_{n}"),
    }
}

/// One MP4 box header read by seeking: (type, content_start, box_end).
/// Handles 32-bit sizes, 64-bit largesize (size == 1), and size == 0
/// (to the end of the parent). A box that would run past its parent
/// is invalid, exactly as the old in-memory walker treated it.
fn read_box_header(
    file: &mut std::fs::File,
    pos: u64,
    parent_end: u64,
) -> Option<([u8; 4], u64, u64)> {
    if pos.checked_add(8)? > parent_end {
        return None;
    }
    let mut head = [0u8; 16];
    file.seek(SeekFrom::Start(pos)).ok()?;
    file.read_exact(&mut head[..8]).ok()?;
    let mut size = u32::from_be_bytes(head[..4].try_into().ok()?) as u64;
    let typ: [u8; 4] = head[4..8].try_into().ok()?;
    let mut header = 8u64;
    if size == 1 {
        if pos.checked_add(16)? > parent_end {
            return None;
        }
        file.read_exact(&mut head[8..16]).ok()?;
        size = u64::from_be_bytes(head[8..16].try_into().ok()?);
        header = 16;
    } else if size == 0 {
        size = parent_end - pos;
    }
    if size < header {
        return None;
    }
    let end = pos.checked_add(size)?;
    if end > parent_end {
        return None;
    }
    Some((typ, pos + header, end))
}

/// First child box of the given type inside [start, end), found by
/// seeking over siblings — payload bytes are never read.
fn find_child_box(
    file: &mut std::fs::File,
    start: u64,
    end: u64,
    want: &[u8; 4],
) -> Option<(u64, u64)> {
    let mut pos = start;
    while let Some((typ, content_start, box_end)) = read_box_header(file, pos, end) {
        if &typ == want {
            return Some((content_start, box_end));
        }
        pos = box_end;
    }
    None
}

/// Creation time from an mvhd or mdhd box (same FullBox layout).
/// QuickTime epoch is 1904-01-01; a zero value means "not set".
fn parse_box_time(body: &[u8]) -> Option<chrono::NaiveDateTime> {
    const QT_TO_UNIX: i64 = 2_082_844_800; // seconds between 1904-01-01 and 1970-01-01
    if body.len() < 4 {
        return None;
    }
    let creation: u64 = if body[0] == 1 {
        if body.len() < 12 {
            return None;
        }
        u64::from_be_bytes(body[4..12].try_into().ok()?)
    } else {
        if body.len() < 8 {
            return None;
        }
        u32::from_be_bytes(body[4..8].try_into().ok()?) as u64
    };
    if creation == 0 {
        return None;
    }
    // from_timestamp gives DateTime<Utc>; naive_local() on that would just
    // return the UTC wall time, so convert to Local first.
    chrono::DateTime::from_timestamp(creation as i64 - QT_TO_UNIX, 0)
        .map(|dt| dt.with_timezone(&chrono::Local).naive_local())
}

/// Embedded creation time from an MP4/MOV/M4V/3GP: moov/mvhd first,
/// then moov/trak/mdia/mdhd as fallback. Seek-based: only box
/// headers and the few timestamp bytes are read, so a multi-GB
/// video costs kilobytes of I/O instead of a whole-file read into
/// RAM just to get its date.
fn mp4_creation_datetime(path: &Path) -> Option<chrono::NaiveDateTime> {
    let mut file = std::fs::File::open(path).ok()?;
    let file_len = file.metadata().ok()?.len();
    let (moov_start, moov_end) = find_child_box(&mut file, 0, file_len, b"moov")?;
    let read_time = |file: &mut std::fs::File, (cs, end): (u64, u64)| {
        // parse_box_time needs at most the first 12 body bytes.
        let want = (end - cs).min(32) as usize;
        let mut body = vec![0u8; want];
        file.seek(SeekFrom::Start(cs)).ok()?;
        file.read_exact(&mut body).ok()?;
        parse_box_time(&body)
    };
    if let Some(mvhd) = find_child_box(&mut file, moov_start, moov_end, b"mvhd") {
        if let Some(dt) = read_time(&mut file, mvhd) {
            return Some(dt);
        }
    }
    // First track is enough.
    let (trak_start, trak_end) = find_child_box(&mut file, moov_start, moov_end, b"trak")?;
    let (mdia_start, mdia_end) = find_child_box(&mut file, trak_start, trak_end, b"mdia")?;
    let mdhd = find_child_box(&mut file, mdia_start, mdia_end, b"mdhd")?;
    read_time(&mut file, mdhd)
}

/// Unescape the XML entities found in Office document XML, including
/// numeric character references (&#65; / &#x41;). `&amp;` is decoded last
/// so a doubly-escaped sequence does not get decoded twice.
fn unescape_xml_entities(s: &str) -> String {
    // Numeric references first.
    let mut out = String::with_capacity(s.len());
    let mut rest = s;
    while let Some(amp) = rest.find('&') {
        out.push_str(&rest[..amp]);
        let after = &rest[amp + 1..];
        match after.find(';') {
            Some(semi) if semi <= 10 => {
                let body = &after[..semi];
                let decoded = if let Some(hex) = body.strip_prefix("#x").or_else(|| body.strip_prefix("#X")) {
                    u32::from_str_radix(hex, 16).ok().and_then(char::from_u32)
                } else if let Some(dec) = body.strip_prefix('#') {
                    dec.parse::<u32>().ok().and_then(char::from_u32)
                } else {
                    None
                };
                match decoded {
                    Some(c) => out.push(c),
                    None => {
                        out.push('&');
                        out.push_str(body);
                        out.push(';');
                    }
                }
                rest = &after[semi + 1..];
            }
            _ => {
                out.push('&');
                rest = after;
            }
        }
    }
    out.push_str(rest);
    out.replace("&lt;", "<")
        .replace("&gt;", ">")
        .replace("&quot;", "\"")
        .replace("&apos;", "'")
        .replace("&amp;", "&")
}

/// Whitespace-normalize raw XML text: unescape entities, collapse
/// each line's whitespace, drop empty lines.
fn normalize_plain_text(raw: &str) -> String {
    let unescaped = unescape_xml_entities(raw);
    unescaped
        .lines()
        .map(|l| l.split_whitespace().collect::<Vec<_>>().join(" "))
        .filter(|l| !l.is_empty())
        .collect::<Vec<_>>()
        .join("\n")
}

/// Strip XML tags from Office document XML, keeping paragraph/row breaks.
/// Text nodes that were separated only by a tag get a space, so
/// `<t>foo</t><t>bar</t>` becomes "foo bar", not "foobar".
#[cfg(test)]
fn xml_to_plain_text(xml: &str) -> String {
    xml_plain_capped(xml, usize::MAX).0
}

/// `xml_to_plain_text` capped at `cap` chars, stopping the scan as
/// soon as the normalized prefix is comfortably past the cap
/// (cap + 64). Naming only ever reads the first MAX_CONTENT_CHARS
/// chars, so converting a whole multi-MB document.xml to throw
/// away everything past 4,000 was pure waste. The 64-char margin
/// makes the first `cap` chars identical to the full conversion:
/// anything a cut-off tag, entity, word, or whitespace-only line
/// could still change lies past that margin (conversion is
/// sequential, so later content can only append after the prefix
/// already normalized). Returns (text, reached_cap), where
/// reached_cap means the first `cap` chars are final and no more
/// XML needs reading.
fn xml_plain_capped(xml: &str, cap: usize) -> (String, bool) {
    let mut out = String::new();
    let mut rest = xml;
    // Geometric checkpoints: normalizing the prefix at each one
    // costs O(prefix) total, not O(n^2) on whitespace-heavy XML.
    let mut next_check = 16_384usize.max(cap.saturating_mul(4));
    while let Some(lt) = rest.find('<') {
        out.push_str(&rest[..lt]);
        let after = &rest[lt + 1..];
        let Some(gt) = after.find('>') else { break };
        let tag = after[..gt].trim();
        let (is_close, name) = match tag.strip_prefix('/') {
            Some(n) => (true, n.split_whitespace().next().unwrap_or("")),
            None => (
                false,
                tag.split_whitespace()
                    .next()
                    .unwrap_or("")
                    .trim_end_matches('/'),
            ),
        };
        if name == "br" || name == "w:br" || name.ends_with(":br") {
            out.push('\n');
        } else if is_close
            && (name == "p"
                || name.ends_with(":p")
                || name == "tr"
                || name.ends_with(":tr")
                || name == "si"
                || name == "row")
        {
            out.push('\n');
        } else {
            out.push(' ');
        }
        rest = &after[gt + 1..];
        if cap != usize::MAX && out.len() >= next_check {
            let plain = normalize_plain_text(&out);
            if plain.chars().count() >= cap + 64 {
                return (plain.chars().take(cap).collect(), true);
            }
            next_check = next_check.saturating_mul(2);
        }
    }
    out.push_str(rest);
    let plain = normalize_plain_text(&out);
    let reached = cap != usize::MAX && plain.chars().count() >= cap + 64;
    (plain.chars().take(cap).collect(), reached)
}

/// Plain text (capped at `cap` chars) from one ZIP/XML entry,
/// decompressing only until the cap is secured. Chunk sizes double
/// so re-scanning the accumulated XML stays O(total read).
/// Returns (text, decompressed bytes read) — the byte count is
/// for tests/diagnostics proving the early stop.
fn read_entry_plain_capped(
    archive: &mut zip::ZipArchive<std::fs::File>,
    entry: &str,
    cap: usize,
) -> Option<(String, u64)> {
    let mut entry_file = archive.by_name(entry).ok()?;
    let mut xml_bytes: Vec<u8> = Vec::new();
    let mut chunk_len = 65_536usize;
    loop {
        let start = xml_bytes.len();
        xml_bytes.resize(start + chunk_len, 0);
        let n = entry_file.read(&mut xml_bytes[start..]).ok()?;
        xml_bytes.truncate(start + n);
        // A chunk can split a UTF-8 char; convert the valid prefix.
        // Genuinely invalid UTF-8 fails the entry, as read_to_string
        // did before.
        let xml = match std::str::from_utf8(&xml_bytes) {
            Ok(s) => s,
            Err(e) if e.error_len().is_none() => {
                std::str::from_utf8(&xml_bytes[..e.valid_up_to()]).ok()?
            }
            Err(_) => return None,
        };
        let (plain, reached) = xml_plain_capped(xml, cap);
        if reached || n == 0 {
            return Some((plain, xml_bytes.len() as u64));
        }
        chunk_len = chunk_len.saturating_mul(2);
    }
}

/// Accumulates plain-text parts up to MAX_CONTENT_CHARS (the most
/// naming ever reads), tracking the joined length including the
/// "\n" separators so entry reads can cap at exactly what is
/// still needed.
struct CappedParts {
    parts: Vec<String>,
    joined_chars: usize,
}
impl CappedParts {
    fn new() -> Self {
        Self {
            parts: Vec::new(),
            joined_chars: 0,
        }
    }
    /// Chars still wanted from the next part; 0 = stop reading.
    fn remaining(&self) -> usize {
        let sep = if self.parts.is_empty() { 0 } else { 1 };
        MAX_CONTENT_CHARS.saturating_sub(self.joined_chars + sep)
    }
    fn push(&mut self, plain: String) {
        if plain.trim().is_empty() {
            return;
        }
        if !self.parts.is_empty() {
            self.joined_chars += 1;
        }
        self.joined_chars += plain.chars().count();
        self.parts.push(plain);
    }
    fn join(self) -> String {
        self.parts.join("\n")
    }
}

fn open_archive(path: &Path) -> Option<zip::ZipArchive<std::fs::File>> {
    zip::ZipArchive::new(std::fs::File::open(path).ok()?).ok()
}

/// Plain text from one main ZIP/XML entry, plus any extra entries whose
/// names start with one of `extra_prefixes` (e.g. DOCX headers/footers).
/// Stops at MAX_CONTENT_CHARS: headers/footers are not even opened
/// once the main entry already fills what naming reads.
fn office_zip_text(path: &Path, main: &str, extra_prefixes: &[&str]) -> String {
    let Some(mut archive) = open_archive(path) else {
        return String::new();
    };
    let mut acc = CappedParts::new();
    if let Some((plain, _)) = read_entry_plain_capped(&mut archive, main, acc.remaining()) {
        acc.push(plain);
    }
    if !extra_prefixes.is_empty() && acc.remaining() > 0 {
        let names: Vec<String> = archive.file_names().map(|s| s.to_string()).collect();
        for name in names {
            if acc.remaining() == 0 {
                break;
            }
            if name != main
                && name.ends_with(".xml")
                && extra_prefixes.iter().any(|p| name.starts_with(p))
            {
                if let Some((plain, _)) =
                    read_entry_plain_capped(&mut archive, &name, acc.remaining())
                {
                    acc.push(plain);
                }
            }
        }
    }
    acc.join()
}

/// XLSX text: shared strings first (the actual cell text); fall back to
/// sheet XML, which at least yields the stored values.
fn xlsx_text(path: &Path) -> String {
    let shared = office_zip_text(path, "xl/sharedStrings.xml", &[]);
    if !shared.trim().is_empty() {
        return shared;
    }
    let Some(mut archive) = open_archive(path) else {
        return String::new();
    };
    let mut names: Vec<String> = archive.file_names().map(|s| s.to_string()).collect();
    names.sort();
    let mut acc = CappedParts::new();
    for name in names {
        if acc.remaining() == 0 {
            break;
        }
        if name.starts_with("xl/worksheets/sheet") && name.ends_with(".xml") {
            if let Some((plain, _)) =
                read_entry_plain_capped(&mut archive, &name, acc.remaining())
            {
                acc.push(plain);
            }
        }
    }
    acc.join()
}

/// PPTX text: slides in slide order, until MAX_CONTENT_CHARS.
fn pptx_text(path: &Path) -> String {
    let Some(mut archive) = open_archive(path) else {
        return String::new();
    };
    let mut names: Vec<String> = archive.file_names().map(|s| s.to_string()).collect();
    names.sort();
    let mut acc = CappedParts::new();
    for name in names {
        if acc.remaining() == 0 {
            break;
        }
        if name.starts_with("ppt/slides/slide") && name.ends_with(".xml") {
            if let Some((plain, _)) =
                read_entry_plain_capped(&mut archive, &name, acc.remaining())
            {
                acc.push(plain);
            }
        }
    }
    acc.join()
}

/// First MAX_CONTENT_CHARS chars of a text file, reading only
/// as much of the file as that takes. Naming never looks past
/// 4,000 chars, so reading a multi-GB .log (or an unknown file
/// that turns out to be huge) whole just to keep the first
/// 4,000 chars was pure waste. Output is identical to
/// `read_to_string(path)` truncated to MAX_CONTENT_CHARS for
/// every file whose first 4,000 chars are valid UTF-8 —
/// including multi-byte chars split across chunk boundaries.
/// Invalid UTF-8 inside those 4,000 chars errors exactly like
/// read_to_string; invalid bytes past them are never read.
/// Returns (text, bytes read) — the byte count is for
/// tests/diagnostics proving the early stop.
fn read_text_capped(path: &Path) -> std::io::Result<(String, u64)> {
    let mut file = std::fs::File::open(path)?;
    let mut text = String::new();
    let mut chars = 0usize;
    let mut pending: Vec<u8> = Vec::new();
    let mut bytes_read = 0u64;
    let invalid = || {
        std::io::Error::new(
            std::io::ErrorKind::InvalidData,
            "stream did not contain valid UTF-8",
        )
    };
    loop {
        let mut chunk = [0u8; 8192];
        let n = file.read(&mut chunk)?;
        if n == 0 {
            // EOF with a dangling partial char is invalid UTF-8,
            // same as read_to_string.
            if pending.is_empty() {
                return Ok((text, bytes_read));
            }
            return Err(invalid());
        }
        bytes_read += n as u64;
        pending.extend_from_slice(&chunk[..n]);
        // Decode the valid prefix; a chunk can split a char, so
        // an incomplete tail stays pending for the next chunk.
        let (valid, rest, bad) = match std::str::from_utf8(&pending) {
            Ok(_) => (pending.len(), 0, false),
            Err(e) => (
                e.valid_up_to(),
                pending.len() - e.valid_up_to(),
                e.error_len().is_some(),
            ),
        };
        // SAFETY of unwrap: `valid` is a UTF-8 boundary by
        // construction (valid_up_to, or the whole buffer).
        let piece = std::str::from_utf8(&pending[..valid]).unwrap();
        chars += piece.chars().count();
        text.push_str(piece);
        if chars >= MAX_CONTENT_CHARS {
            return Ok((
                text.chars().take(MAX_CONTENT_CHARS).collect(),
                bytes_read,
            ));
        }
        if bad {
            return Err(invalid());
        }
        pending.drain(..pending.len() - rest);
    }
}

/// Best available timestamp: EXIF (photos) / embedded media date (videos),
/// then file Created, then Modified, then now.
// Default-settings entry point, used by tests; production paths go
// through extract_content_with_config with the user's settings.
#[allow(dead_code)]
fn extract_content(path: &Path) -> Result<Extracted, String> {
    extract_content_with_config(path, &PhotoSettings::default())
}

fn extract_content_with_config(
    path: &Path,
    settings: &PhotoSettings,
) -> Result<Extracted, String> {
    let ext = path
        .extension()
        .and_then(|s| s.to_str())
        .unwrap_or("")
        .to_lowercase();
    match ext.as_str() {
        "pdf" => {
            let bytes = std::fs::read(path).map_err(|e| format!("Couldn't read file: {e}"))?;
            let text =
                pdf_extract::extract_text_from_mem(&bytes).map_err(|e| format!("Couldn't read PDF: {e}"))?;
            let text: String = text.chars().take(MAX_CONTENT_CHARS).collect();
            if text.trim().is_empty() {
                return Err("This PDF has no readable text (it may be scanned images).".into());
            }
            Ok(Extracted::Text(text))
        }
        // Office documents are ZIP/XML: DOCX word/document.xml (+
        // headers/footers), ODT content.xml, XLSX shared strings,
        // PPTX slide XML. The extracted text then goes through the
        // same Ollama naming, date guard, and title guard as PDFs.
        "docx" => {
            let text = office_zip_text(path, "word/document.xml", &["word/header", "word/footer"]);
            let text: String = text.chars().take(MAX_CONTENT_CHARS).collect();
            if text.trim().is_empty() {
                return Err("This document has no readable text.".into());
            }
            Ok(Extracted::Text(text))
        }
        "odt" => {
            let text = office_zip_text(path, "content.xml", &[]);
            let text: String = text.chars().take(MAX_CONTENT_CHARS).collect();
            if text.trim().is_empty() {
                return Err("This document has no readable text.".into());
            }
            Ok(Extracted::Text(text))
        }
        "xlsx" => {
            let text = xlsx_text(path);
            let text: String = text.chars().take(MAX_CONTENT_CHARS).collect();
            if text.trim().is_empty() {
                return Err("This document has no readable text.".into());
            }
            Ok(Extracted::Text(text))
        }
        "pptx" => {
            let text = pptx_text(path);
            let text: String = text.chars().take(MAX_CONTENT_CHARS).collect();
            if text.trim().is_empty() {
                return Err("This document has no readable text.".into());
            }
            Ok(Extracted::Text(text))
        }
        "txt" | "md" | "markdown" | "csv" | "log" | "json" | "xml" | "html" | "htm" => {
            // Capped prefix read: naming uses the first 4,000
            // chars only, so a huge log is not read whole.
            let (text, _) = read_text_capped(path)
                .map_err(|e| format!("Couldn't read file: {e}"))?;
            if text.trim().is_empty() {
                return Err("The file is empty.".into());
            }
            Ok(Extracted::Text(text))
        }
        "jpg" | "jpeg" | "png" | "tif" | "tiff" | "webp" | "heic" | "heif" => {
            // Photos: EXIF "Date Taken", else file dates. No AI.
            let (dt, src) = best_datetime_with_settings(path, false, settings);
            Ok(Extracted::DateTime(dt, src))
        }
        "mp4" | "mov" | "m4v" | "3gp" | "avi" | "mkv" | "webm" => {
            // Videos: embedded media-created date, else file dates. No AI.
            let (dt, src) = best_datetime_with_settings(path, true, settings);
            Ok(Extracted::DateTime(dt, src))
        }
        _ => {
            // Any other file type: if it reads as plain text, name it
            // from its contents like a text document. Otherwise, don't
            // error out for the extension alone — fall back to
            // date-based naming from the file's own dates, like
            // photos/videos (earliest of created/modified, via
            // best_datetime).
            if let Ok((text, _)) = read_text_capped(path) {
                if !text.trim().is_empty() {
                    return Ok(Extracted::Text(text));
                }
            }
            let (dt, src) = best_datetime_with_settings(path, false, settings);
            Ok(Extracted::DateTime(dt, src))
        }
    }
}

// ---------------------------------------------------------------------------
// ollama
// ---------------------------------------------------------------------------

// ---------------------------------------------------------------------------
// model management — download models in-app via Ollama's API, no terminal
// ---------------------------------------------------------------------------

const MONTHS_FULL: [&str; 12] = [
    "january", "february", "march", "april", "may", "june", "july", "august", "september",
    "october", "november", "december",
];
const MONTHS_ABBR: [&str; 12] = [
    "jan", "feb", "mar", "apr", "may", "jun", "jul", "aug", "sep", "oct", "nov", "dec",
];


/// One HTTP client for every Ollama call in the process, instead
/// of building a fresh client (new connection pool, no keep-alive
/// reuse) for every file in a document batch. Timeouts stay
/// per-request at each call site, exactly as they were when each
/// call built its own client. A failed build is not cached, so
/// the next call retries just like before.
fn ollama_client(err_prefix: &str) -> Result<reqwest::blocking::Client, String> {
    static CLIENT: std::sync::Mutex<Option<reqwest::blocking::Client>> =
        std::sync::Mutex::new(None);
    let mut slot = CLIENT.lock().unwrap_or_else(|e| e.into_inner());
    if let Some(c) = slot.as_ref() {
        return Ok(c.clone());
    }
    let client = reqwest::blocking::Client::builder()
        .build()
        .map_err(|e| format!("{err_prefix}: {e}"))?;
    *slot = Some(client.clone());
    Ok(client)
}

pub fn check_models_sync(url: &str) -> Result<Vec<String>, String> {
    let client = ollama_client("Couldn't start HTTP client")?;
    let resp = client
        .get(format!("{}/api/tags", url.trim_end_matches('/')))
        .timeout(Duration::from_secs(10))
        .send()
        .map_err(|e| format!("Check failed: {e}"))?;
    if !resp.status().is_success() {
        return Err(format!("Ollama returned HTTP {}.", resp.status()));
    }
    let v: serde_json::Value = resp.json().map_err(|e| format!("Bad response: {e}"))?;
    Ok(v["models"]
        .as_array()
        .cloned()
        .unwrap_or_default()
        .iter()
        .filter_map(|m| m["name"].as_str().map(|s| s.to_string()))
        .collect())
}

pub fn pull_model_sync(url: &str, model: &str) -> Result<(), String> {
    let client = ollama_client("Couldn't start HTTP client")?;
    let resp = client
        .post(format!("{}/api/pull", url.trim_end_matches('/')))
        .timeout(Duration::from_secs(3600))
        .json(&serde_json::json!({"name": model, "stream": true}))
        .send()
        .map_err(|e| format!("Pull failed: {e}"))?;
    if !resp.status().is_success() {
        return Err(format!("Ollama returned HTTP {}.", resp.status()));
    }
    use std::io::BufRead;
    let reader = std::io::BufReader::new(resp);
    for line in reader.lines() {
        let line = match line { Ok(l) => l, Err(_) => break };
        if line.trim().is_empty() { continue; }
        let v: serde_json::Value = match serde_json::from_str(&line) { Ok(v) => v, Err(_) => continue };
        if let Some(err) = v["error"].as_str() {
            return Err(err.to_string());
        }
        if v["status"].as_str() == Some("success") {
            return Ok(());
        }
    }
    Ok(())
}

/// %LOCALAPPDATA%\FileNamerAI\UpdateCache on Windows (the
/// Dart side uses the same folder for the update installer
/// and helper); temp elsewhere.
pub fn update_cache_dir() -> PathBuf {
    #[cfg(windows)]
    {
        if let Ok(local) = std::env::var("LOCALAPPDATA") {
            if !local.is_empty() {
                return PathBuf::from(local)
                    .join("FileNamerAI")
                    .join("UpdateCache");
            }
        }
    }
    std::env::temp_dir().join("FileNamerAI-UpdateCache")
}

pub fn download_ollama_installer_sync() -> Result<PathBuf, String> {
    let client = reqwest::blocking::Client::builder()
        .timeout(Duration::from_secs(3600))
        .user_agent("FileNamerAI-ollama-download")
        .build()
        .map_err(|e| format!("Couldn't start HTTP client: {e}"))?;
    let mut resp = client
        .get(OLLAMA_SETUP_URL)
        .send()
        .map_err(|e| format!("Download failed: {e}"))?;
    if !resp.status().is_success() {
        return Err(format!("Download failed (HTTP {}).", resp.status()));
    }
    // Real name in the LocalAppData update cache, never a
    // temp-folder exe spawn (Defender heuristic).
    let cache = update_cache_dir();
    let _ = std::fs::create_dir_all(&cache);
    let dest = cache.join("OllamaSetup.exe");
    diag_log("update cache: Ollama installer staged as \
              UpdateCache/OllamaSetup.exe");
    let mut file = std::fs::File::create(&dest)
        .map_err(|_| "Couldn't write the installer file.".to_string())?;
    let mut buf = [0u8; 8192];
    loop {
        match resp.read(&mut buf) {
            Ok(0) => break,
            Ok(n) => {
                file.write_all(&buf[..n])
                    .map_err(|_| "Couldn't write the installer file.".to_string())?;
            }
            Err(_) => return Err("Download interrupted.".into()),
        }
    }
    match std::fs::metadata(&dest) {
        Ok(m) if m.len() > 0 => Ok(dest),
        _ => Err("Downloaded file is empty.".into()),
    }
}

fn ollama_up(url: &str) -> bool {
    match ollama_client("Couldn't start HTTP client") {
        Ok(c) => c
            .get(format!("{url}/api/tags"))
            .timeout(Duration::from_secs(5))
            .send()
            .map(|r| r.status().is_success())
            .unwrap_or(false),
        Err(_) => false,
    }
}

fn build_prompt(original: &str, content: &str, append_date: bool, attempt: u32) -> String {
    let date_rule = if append_date {
        "- If the content contains an obvious document date (invoice date, letter date, statement date), append it after an underscore as _DD-Mon-YYYY with the month capitalized, e.g. Example Document Title_28-May-2023.\n\
         - Never invent, guess, or approximate a date. If no date appears in the content, output the name with no date at all.\n"
    } else {
        ""
    };
    let retry_rule = if attempt > 0 {
        "- IMPORTANT: you already proposed a name for this file and it was rejected. Propose a DIFFERENT name this time — different wording, not a tweak.\n"
    } else {
        ""
    };
    format!(
        "Propose a concise descriptive filename for the file described below.\n\
         \n\
         First, figure out what the document IS: its main heading or subject, who sent it, and what kind of document it is (notification, invoice, letter, confirmation, statement, etc.). The title should name that subject — sender + document type when possible (e.g. First Advantage Screening Notification).\n\
         \n\
         Rules (follow exactly):\n\
         - Output ONLY the filename: no quotes, no explanation, no file extension.\n\
         - Use spaces between words with normal Title Case (e.g. Example Document Title). Never ALL CAPS, never dashes or underscores between words (e.g. Important Safety Recall, not important-safety-recall).\n\
         - The title must use ONLY words that appear in the document content below. Never invent a title or borrow words from these instructions.\n\
         - NEVER use a field label as the title: not Today's Date, From, To, Subject, Date, an address, a phone number, or any other metadata label. Those describe the document; they are not its subject.\n\
         - Ignore email headers (From/To/Date lines), page headers/footers, and boilerplate — name the document by its actual content, not its envelope.\n\
         - Maximum 50 characters.\n\
         {date_rule}\
         {retry_rule}\
         \n\
         Original filename: {original}\n\
         Content:\n\
         ---\n\
         {content}\n\
         ---"
    )
}

/// Remove characters Windows forbids in filenames; tidy up model output.
fn sanitize_filename(raw: &str) -> String {
    let mut s: String = raw
        .trim()
        .trim_matches('"')
        .trim_matches('\'')
        .chars()
        .filter(|c| !matches!(c, '<' | '>' | ':' | '"' | '/' | '\\' | '|' | '?' | '*'))
        .filter(|c| !c.is_control())
        .collect();
    // collapse whitespace runs into a single space
    let mut out = String::with_capacity(s.len());
    let mut prev_sp = false;
    for c in s.chars() {
        if c.is_whitespace() {
            if !prev_sp && !out.is_empty() {
                out.push(' ');
                prev_sp = true;
            }
        } else {
            out.push(c);
            prev_sp = false;
        }
    }
    s = out;
    s = s.trim_matches(|c| c == '.' || c == '_' || c == '-').to_string();
    s.chars().take(80).collect()
}

// ---------------------------------------------------------------------------
// AI OCR (Ollama vision model) — for scanned PDFs and forced OCR
// ---------------------------------------------------------------------------

/// Pull embedded JPEG images out of a PDF (scanned pages are usually
/// DCTDecode/JPEG streams). Returns raw JPEG bytes, one per image found.
fn extract_pdf_images(path: &Path) -> Vec<Vec<u8>> {
    let doc = match lopdf::Document::load(path) {
        Ok(d) => d,
        Err(_) => return Vec::new(),
    };
    let mut images = Vec::new();
    for (_id, obj) in doc.objects.iter() {
        let lopdf::Object::Stream(stream) = obj else {
            continue;
        };
        // Must be an Image XObject.
        let is_image = stream
            .dict
            .get(b"Subtype")
            .and_then(|s| s.as_name())
            .map(|n| n == b"Image")
            .unwrap_or(false);
        if !is_image {
            continue;
        }
        // Only DCTDecode (JPEG) streams are usable as-is; the raw
        // content is already a valid JPEG. Other filters (Flate, etc.)
        // would need pixel decoding + re-encoding, which we skip.
        let is_jpeg = match stream.dict.get(b"Filter") {
            Ok(f) => match f.as_name() {
                Ok(n) => n == b"DCTDecode",
                Err(_) => f
                    .as_array()
                    .map(|arr| {
                        arr.iter().any(|x| {
                            x.as_name().map(|n| n == b"DCTDecode").unwrap_or(false)
                        })
                    })
                    .unwrap_or(false),
            },
            Err(_) => false,
        };
        if is_jpeg && !stream.content.is_empty() {
            images.push(stream.content.clone());
        }
    }
    images
}

/// Ask the vision model to transcribe one image. Returns the raw text.
fn ocr_image(cfg: &Config, image_bytes: &[u8]) -> Result<String, String> {
    let client = ollama_client("OCR request failed")?;
    let b64 = base64::Engine::encode(&base64::engine::general_purpose::STANDARD, image_bytes);
    let body = serde_json::json!({
        "model": cfg.vision_model,
        "stream": false,
        "messages": [{
            "role": "user",
            "content": "Transcribe all text visible in this image exactly, preserving line breaks. Do not add any explanation, summary, or extra words — only the transcribed text.",
            "images": [b64]
        }]
    });
    let resp = client
        .post(format!("{}/api/chat", cfg.ollama_url.trim_end_matches('/')))
        .timeout(Duration::from_secs(120))
        .json(&body)
        .send()
        .map_err(|e| format!("OCR request failed: {e}"))?;
    if !resp.status().is_success() {
        return Err(format!(
            "Vision model \"{}\" returned {}. Is it pulled? (ollama pull {})",
            cfg.vision_model,
            resp.status(),
            cfg.vision_model
        ));
    }
    let v: serde_json::Value = resp
        .json()
        .map_err(|e| format!("OCR response unreadable: {e}"))?;
    let text = v["message"]["content"]
        .as_str()
        .unwrap_or("")
        .trim()
        .to_string();
    if text.is_empty() {
        return Err("Vision model returned no text for this image.".into());
    }
    Ok(text)
}

/// OCR a PDF: transcribe embedded images (first page first) and
/// join the results — but stop once MAX_CONTENT_CHARS chars are in
/// hand. Naming truncates to that many chars anyway, so OCR-ing
/// every page of a long scan was minutes of vision-model work
/// thrown away. The first MAX_CONTENT_CHARS chars are identical
/// to transcribing everything (pages only append). Split from
/// ocr_pdf so tests can count page calls without a vision model.
fn ocr_images_with<F>(images: &[Vec<u8>], mut ocr: F) -> Result<String, String>
where
    F: FnMut(&[u8]) -> Result<String, String>,
{
    let mut parts: Vec<String> = Vec::new();
    let mut joined_chars = 0usize;
    let mut first_err: Option<String> = None;
    for img in images {
        match ocr(img) {
            Ok(t) => {
                if !parts.is_empty() {
                    joined_chars += 1; // the "\n" separator
                }
                joined_chars += t.chars().count();
                parts.push(t);
                if joined_chars >= MAX_CONTENT_CHARS {
                    break;
                }
            }
            Err(e) => {
                // A model-level failure (e.g. not pulled) means the
                // rest won't work either — bail immediately.
                // But an image with no readable text (a logo, a
                // blank page) just gets skipped; try the next one.
                if e.contains("returned") && e.contains("404") {
                    return Err(e);
                }
                if first_err.is_none() {
                    first_err = Some(e);
                }
                continue;
            }
        }
    }
    if parts.is_empty() {
        return Err(first_err.unwrap_or_else(|| "OCR produced no text.".into()));
    }
    let combined = parts.join("\n").trim().to_string();
    if combined.is_empty() {
        return Err("OCR produced no text.".into());
    }
    Ok(combined)
}

fn ocr_pdf(cfg: &Config, path: &Path) -> Result<String, String> {
    let images = extract_pdf_images(path);
    if images.is_empty() {
        return Err(
            "No usable images found in this PDF (scanned pages must be JPEG).".into(),
        );
    }
    ocr_images_with(&images, |img| ocr_image(cfg, img))
}

fn ask_ollama(cfg: &Config, path: &Path, content: &str, attempt: u32) -> Result<String, String> {
    let client = ollama_client("Couldn't start HTTP client")?;

    let original = path
        .file_name()
        .and_then(|s| s.to_str())
        .unwrap_or("file");
    let temp = if attempt == 0 { 0.2 } else { 0.7 };
    let body = serde_json::json!({
        "model": cfg.model,
        "messages": [
            {"role": "system", "content": "You are a file renaming assistant. You output only the proposed filename, nothing else."},
            {"role": "user", "content": build_prompt(original, content, cfg.append_date && !cfg.never_dates, attempt)}
        ],
        "stream": false,
        "options": {"temperature": temp}
    });

    let resp = client
        .post(format!("{}/api/chat", cfg.ollama_url.trim_end_matches('/')))
        .timeout(Duration::from_secs(180))
        .json(&body)
        .send()
        .map_err(|e| format!("Ollama request failed: {e}"))?;
    if !resp.status().is_success() {
        let status = resp.status();
        let body: String = resp.text().unwrap_or_default().chars().take(200).collect();
        return Err(format!("Ollama returned HTTP {status}: {body}"));
    }
    let v: serde_json::Value = resp.json().map_err(|e| format!("Bad response from Ollama: {e}"))?;
    let text = v["message"]["content"].as_str().unwrap_or("").trim();
    let name = sanitize_filename(text);
    if name.is_empty() {
        return Err("The model returned an empty name.".into());
    }
    // No shouting here yet — the date suffix is split off first below, since
    // its own lowercase (e.g. "Aug") would defeat the all-caps check.
    let mut name = name;
    // A trailing bare year (_2026) or month-year (_Oct-2026) isn't a usable
    // date — drop it so the best-effort fallback can supply the file's date.
    if let Some(stem) = strip_partial_date(&name) {
        name = stem.to_string();
    }
    // Split off any full trailing date, then de-shout and normalize the stem
    // only: underscores belong only right before the date.
    let (raw_stem, raw_date) = match split_date_suffix(&name) {
        Some((stem, d, m, y)) => (stem.to_string(), Some((d, m, y))),
        None => (name.clone(), None),
    };
    // Normalize the descriptive stem to Title Case words separated by
    // spaces. The model sometimes returns a lowercase dash slug (e.g.
    // "important-safety-recall") despite the prompt asking for Title
    // Case, so the formatting is enforced here too. The date suffix was
    // already split off above, so it is untouched by this step.
    let stem: String = title_case_slug(&de_shout(&raw_stem));
    // Verify the title itself, not just the date: the model must not
    // invent a title (or parrot the prompt's example). If the title's
    // words aren't in the document, reject so the user can re-roll.
    if !title_in_content(&stem, content) {
        return Err(format!(
            "The model proposed a title that doesn't match the document content (\"{stem}\") — click \"New name\" to try again."
        ));
    }
    // Verify any date the model added: it must actually appear in the content.
    // If not — or if the user disabled dates entirely — strip it.
    // Otherwise normalize it to Shawn's format (28-Mar-2012).
    // Never ship an invented date.
    let mut name = match raw_date {
        Some(_) if cfg.never_dates => stem,
        Some((d, m, y)) if date_in_content(content, d, m, y) => {
            format!("{stem}_{}", fmt_doc_date(d, m, y))
        }
        Some(_) => stem,
        None => stem,
    };
    // Best effort: if the name still has no date, fall back to the file's own
    // date (Created, else Modified) — unless dates are disabled entirely.
    if cfg.append_date && !cfg.never_dates && split_date_suffix(&name).is_none() {
        if let Some((d, m, y)) = file_ymd(path) {
            name = format!("{name}_{}", fmt_doc_date(d, m, y));
        }
    }
    Ok(name)
}

// ---------------------------------------------------------------------------
// context menu registration (HKCU, no admin needed)
// ---------------------------------------------------------------------------

/// HKCU registry access through advapi32 directly. No
/// reg.exe child: spawning reg.exe to write shell verbs (or
/// Run keys — this app registers no autostart) is a classic
/// Defender trojan heuristic, and the old code ran it on
/// every launch to enforce the menu values.
#[cfg(windows)]
mod registry {
    const HKCU: *mut std::ffi::c_void =
        0x8000_0001usize as *mut std::ffi::c_void;
    #[link(name = "advapi32")]
    extern "system" {
        fn RegCreateKeyExW(
            key: *mut std::ffi::c_void, sub: *const u16,
            reserved: u32, class: *const u16, options: u32,
            sam: u32, sa: *mut std::ffi::c_void,
            result: *mut *mut std::ffi::c_void,
            disposition: *mut u32,
        ) -> i32;
        fn RegSetValueExW(
            key: *mut std::ffi::c_void, name: *const u16,
            reserved: u32, ty: u32, data: *const u8, len: u32,
        ) -> i32;
        fn RegGetValueW(
            key: *mut std::ffi::c_void, sub: *const u16,
            value: *const u16, flags: u32, ty: *mut u32,
            data: *mut std::ffi::c_void, len: *mut u32,
        ) -> i32;
        fn RegDeleteTreeW(
            key: *mut std::ffi::c_void, sub: *const u16,
        ) -> i32;
        fn RegCloseKey(key: *mut std::ffi::c_void) -> i32;
    }
    fn wide(s: &str) -> Vec<u16> {
        s.encode_utf16().chain(std::iter::once(0)).collect()
    }
    /// Set a string value; `name` None = the key's default.
    pub fn set(key: &str, name: Option<&str>, data: &str)
        -> Result<(), String>
    {
        unsafe {
            let sub = wide(key);
            let mut handle: *mut std::ffi::c_void =
                std::ptr::null_mut();
            // KEY_SET_VALUE
            let rc = RegCreateKeyExW(
                HKCU, sub.as_ptr(), 0, std::ptr::null(), 0,
                0x0002, std::ptr::null_mut(), &mut handle,
                std::ptr::null_mut());
            if rc != 0 {
                return Err(format!(
                    "registry create {key} failed ({rc}: {})",
                    super::classify_os_error(rc)));
            }
            let name_w = wide(name.unwrap_or(""));
            let data_w = wide(data);
            let rc = RegSetValueExW(
                handle, name_w.as_ptr(), 0, 1,
                data_w.as_ptr() as *const u8,
                (data_w.len() * 2) as u32);
            RegCloseKey(handle);
            if rc != 0 {
                return Err(format!(
                    "registry set {key} failed ({rc}: {})",
                    super::classify_os_error(rc)));
            }
            Ok(())
        }
    }
    pub fn get(key: &str, name: Option<&str>) -> Option<String> {
        unsafe {
            let sub = wide(key);
            let val = wide(name.unwrap_or(""));
            // RRF_RT_REG_SZ | RRF_RT_REG_EXPAND_SZ | RRF_NOEXPAND
            let flags = 0x0002 | 0x0004 | 0x1000_0000;
            let mut len: u32 = 0;
            if RegGetValueW(HKCU, sub.as_ptr(), val.as_ptr(),
                            flags, std::ptr::null_mut(),
                            std::ptr::null_mut(), &mut len) != 0
                || len == 0
            {
                return None;
            }
            let mut buf = vec![0u16; (len as usize) / 2 + 1];
            let mut len2 = (buf.len() * 2) as u32;
            if RegGetValueW(HKCU, sub.as_ptr(), val.as_ptr(),
                            flags, std::ptr::null_mut(),
                            buf.as_mut_ptr()
                                as *mut std::ffi::c_void,
                            &mut len2) != 0
            {
                return None;
            }
            let text = String::from_utf16_lossy(&buf);
            let text = text.trim_end_matches('\0').to_string();
            if text.is_empty() { None } else { Some(text) }
        }
    }
    pub fn exists(key: &str) -> bool {
        get(key, None).is_some()
            || get(key, Some("MultiSelectModel")).is_some()
    }
    pub fn delete_tree(key: &str) -> Result<(), String> {
        unsafe {
            let sub = wide(key);
            let rc = RegDeleteTreeW(HKCU, sub.as_ptr());
            if rc == 0 || rc == 2 {
                Ok(())
            } else {
                Err(format!(
                    "registry delete {key} failed ({rc}: {})",
                    super::classify_os_error(rc)))
            }
        }
    }
}
#[cfg(not(windows))]
mod registry {
    pub fn set(_k: &str, _n: Option<&str>, _d: &str)
        -> Result<(), String>
    {
        Err("Explorer menu is Windows-only".into())
    }
    pub fn get(_k: &str, _n: Option<&str>) -> Option<String> {
        None
    }
    pub fn exists(_k: &str) -> bool {
        false
    }
    pub fn delete_tree(_k: &str) -> Result<(), String> {
        Ok(())
    }
}

/// Icon for the right-click menu: the FileNamerAI-v4.ico installed
/// beside the exe (backgroundless Windows icon, 2026-12-21 patch),
/// not the exe itself. A newly-named icon file busts the Windows shell icon
/// cache, which otherwise keeps showing the old icon for the same
/// exe path. Falls back to the exe when the .ico is not there
/// (e.g. a bare exe copied somewhere on its own).
fn menu_icon_path(exe_s: &str) -> String {
    if let Some(dir) = Path::new(exe_s).parent() {
        let ico = dir.join("FileNamerAI-v4.ico");
        if ico.exists() {
            return ico.to_string_lossy().into_owned();
        }
    }
    exe_s.to_string()
}

fn install_verb(key: &str, label: &str, exe_s: &str, extra_arg: &str) -> Result<(), String> {
    registry::set(key, None, label)?;
    registry::set(key, Some("Icon"), &menu_icon_path(exe_s))?;
    registry::set(key, Some("MultiSelectModel"), "Player")?;
    let cmd = format!("\"{exe_s}\" {extra_arg}\"%1\"");
    registry::set(&format!("{key}\\command"), None, &cmd)?;
    diag_log(&format!(
        "persistence: Explorer verb registered ({})",
        key.rsplit('\\').next().unwrap_or(key)));
    Ok(())
}

fn install_both_verbs(exe_s: &str) -> Result<(), String> {
    install_verb(MENU_KEY, "Rename with File Namer AI", exe_s, "")?;
    install_verb(QUICK_MENU_KEY, "Quick rename with File Namer AI", exe_s, "--quick-rename ")?;
    Ok(())
}

fn menu_installed() -> bool {
    registry::exists(MENU_KEY)
}

fn install_menu() -> Result<(), String> {
    let exe = std::env::current_exe().map_err(|e| e.to_string())?;
    install_both_verbs(&exe.to_string_lossy())
}

/// Existing installs predate multi-select support (v1.3.0 even set the
/// wrong model). Enforce Player on every launch — but only write
/// when a value actually differs, and log the state change.
/// (The old version rewrote the keys through reg.exe on every
/// launch; that pattern is exactly what Defender flags.)
fn ensure_multiselect() {
    if !menu_installed() {
        return;
    }
    let mut changed: Vec<&str> = Vec::new();
    if registry::get(MENU_KEY, Some("MultiSelectModel"))
        .as_deref() != Some("Player")
        && registry::set(MENU_KEY, Some("MultiSelectModel"),
                         "Player").is_ok()
    {
        changed.push("MultiSelectModel");
    }
    if let Ok(exe) = std::env::current_exe() {
        let icon = menu_icon_path(&exe.to_string_lossy());
        for key in [MENU_KEY, QUICK_MENU_KEY] {
            if registry::exists(key)
                && registry::get(key, Some("Icon")).as_deref()
                    != Some(icon.as_str())
                && registry::set(key, Some("Icon"), &icon).is_ok()
            {
                changed.push("Icon");
            }
        }
        if !registry::exists(QUICK_MENU_KEY)
            && install_verb(
                QUICK_MENU_KEY,
                "Quick rename with File Namer AI",
                &exe.to_string_lossy(),
                "--quick-rename ",
            ).is_ok()
        {
            changed.push("QuickVerb");
        }
    }
    if changed.is_empty() {
        diag_log("persistence: Explorer menu present, values \
                  already correct (no registry writes)");
    } else {
        diag_log(&format!(
            "persistence: Explorer menu repaired ({})",
            changed.join(",")));
    }
}

/// Current MultiSelectModel value, for the Settings diagnostic line.
fn multiselect_model() -> Option<String> {
    registry::get(MENU_KEY, Some("MultiSelectModel"))
}

fn uninstall_menu() -> Result<(), String> {
    registry::delete_tree(MENU_KEY)?;
    let _ = registry::delete_tree(QUICK_MENU_KEY);
    diag_log("persistence: Explorer verbs removed");
    Ok(())
}

fn valid_ymd(day: u32, mon: u32, year: i32) -> bool {
    (1..=31).contains(&day) && (1..=12).contains(&mon) && (1900..=2100).contains(&year)
}

fn normalize_year(y: i32) -> i32 {
    // 2-digit years: 00-29 -> 2000s, 30-99 -> 1900s.
    if y < 100 {
        if y < 30 {
            2000 + y
        } else {
            1900 + y
        }
    } else {
        y
    }
}

/// Parse a trailing date suffix in common formats. Returns (stem, day, month, year).
/// Handles _DD-Mon-YYYY (e.g. _13-Oct-2025), _DD-Mon-YY (e.g. _28-Aug-20),
/// _YYYY-MM-DD (e.g. _2025-10-13), and _MM-DD-YYYY (e.g. _10-13-2025).
fn split_date_suffix(s: &str) -> Option<(&str, u32, u32, i32)> {
    let i = s.rfind('_')?;
    let (stem, tail) = (&s[..i], &s[i + 1..]);
    let parts: Vec<&str> = tail.split('-').collect();
    match parts.as_slice() {
        [d, m, y] if m.chars().any(|c| c.is_alphabetic()) => {
            let day: u32 = d.parse().ok()?;
            let year: i32 = normalize_year(y.parse().ok()?);
            let mon = MONTHS_ABBR.iter().position(|x| x.eq_ignore_ascii_case(m))? as u32 + 1;
            valid_ymd(day, mon, year).then_some((stem, day, mon, year))
        }
        [y, m, d] if y.len() == 4 => {
            let (year, mon, day): (i32, u32, u32) =
                (y.parse().ok()?, m.parse().ok()?, d.parse().ok()?);
            valid_ymd(day, mon, year).then_some((stem, day, mon, year))
        }
        [a, b, c] if c.len() == 4 => {
            // All-numeric _MM-DD-YYYY (US order); if first > 12 it must be DD-MM-YYYY.
            let (n1, n2, year): (u32, u32, i32) = (a.parse().ok()?, b.parse().ok()?, c.parse().ok()?);
            let (day, mon) = if n1 > 12 { (n1, n2) } else { (n2, n1) };
            valid_ymd(day, mon, year).then_some((stem, day, mon, year))
        }
        _ => None,
    }
}

/// File's own date (Created, else Modified) as (day, month, year).
fn file_ymd(path: &Path) -> Option<(u32, u32, i32)> {
    let md = std::fs::metadata(path).ok()?;
    let st = md.created().or_else(|_| md.modified()).ok()?;
    let dt: chrono::DateTime<chrono::Local> = st.into();
    let d = dt.naive_local();
    Some((d.day(), d.month(), d.year()))
}

/// Format a date the way Shawn wants it: 28-Mar-2012.
fn fmt_doc_date(day: u32, mon: u32, year: i32) -> String {
    let abbr = MONTHS_ABBR[(mon - 1) as usize];
    let mut chars = abbr.chars();
    let cap: String = chars
        .next()
        .map(|c| c.to_uppercase().to_string())
        .unwrap_or_default()
        + chars.as_str();
    format!("{day:02}-{cap}-{year}")
}

/// True if the content actually mentions the given date in a common format.
/// Guards against the model inventing dates that aren't in the file.
fn date_in_content(content: &str, day: u32, mon: u32, year: i32) -> bool {
    let lower = content.to_lowercase();
    let abbr = MONTHS_ABBR[(mon - 1) as usize];
    let full = MONTHS_FULL[(mon - 1) as usize];
    let yy = (year % 100) as u32;
    let cands = [
        format!("{day:02}-{abbr}-{year}"),
        format!("{day}-{abbr}-{year}"),
        format!("{day:02}-{abbr}-{yy:02}"),
        format!("{abbr} {day}, {year}"),
        format!("{abbr} {day} {year}"),
        format!("{full} {day}, {year}"),
        format!("{full} {day} {year}"),
        format!("{day}/{mon}/{year}"),
        format!("{mon}/{day}/{year}"),
        format!("{day:02}/{mon:02}/{year}"),
        format!("{mon:02}/{day:02}/{year}"),
        format!("{mon:02}/{day:02}/{yy:02}"),
        format!("{day:02}/{mon:02}/{yy:02}"),
        format!("{year}/{mon:02}/{day:02}"),
        format!("{year}/{mon}/{day}"),
        format!("{year}-{mon:02}-{day:02}"),
        format!("{year}.{mon:02}.{day:02}"),
        format!("{day:02}.{mon:02}.{year}"),
    ];
    cands.iter().any(|c| lower.contains(c.as_str()))
}

/// True when the proposed title actually comes from the document.
/// Guards against the model hallucinating a title (or parroting the
/// prompt's example) instead of reading the content: at least half
/// of the title's significant words must appear in the content.
/// Stop words and very short tokens are skipped; matching is
/// case-insensitive substring, so "Confirmation" matches
/// "confirmations" and "Opt-Out" matches "opt-out".
fn title_in_content(stem: &str, content: &str) -> bool {
    const STOP: &[&str] = &[
        "the", "a", "an", "and", "or", "of", "for", "to", "in", "on", "at", "by", "with",
        "from", "is", "are", "was", "were", "be", "been",
    ];
    let lower = content.to_lowercase();
    let words: Vec<&str> = stem
        .split(|c: char| !c.is_alphanumeric())
        .filter(|w| w.len() >= 3)
        .filter(|w| !STOP.contains(&w.to_lowercase().as_str()))
        .collect();
    if words.is_empty() {
        return true; // nothing checkable — don't block on it
    }
    let found = words
        .iter()
        .filter(|w| lower.contains(&w.to_lowercase()))
        .count();
    // At least half the significant words must be in the document.
    found * 2 >= words.len()
}

/// If the name is SHOUTING (all caps), convert to Title Case.
fn de_shout(s: &str) -> String {
    let has_lower = s.chars().any(|c| c.is_lowercase());
    let has_upper = s.chars().any(|c| c.is_uppercase());
    if !(has_upper && !has_lower) {
        return s.to_string();
    }
    let mut out = String::with_capacity(s.len());
    let mut cap_next = true;
    for c in s.chars() {
        if c == ' ' || c == '_' || c == '-' {
            out.push(c);
            cap_next = true;
        } else if cap_next {
            out.extend(c.to_uppercase());
            cap_next = false;
        } else {
            out.extend(c.to_lowercase());
        }
    }
    out
}

/// "important-safety-recall" / "important_safety_recall" / "important safety
/// recall" -> "Important Safety Recall". Splits on dashes, underscores, and
/// whitespace; capitalizes the first letter of EVERY word (no small-word
/// exceptions — and/of/the are capitalized like any other word); leaves
/// the rest of each word untouched; joins with single spaces. Applied to
/// the descriptive stem only — never to a date suffix or an extension.
fn title_case_slug(s: &str) -> String {
    s.split(|c: char| c == '-' || c == '_' || c.is_whitespace())
        .filter(|w| !w.is_empty())
        .map(|w| {
            let mut chars = w.chars();
            match chars.next() {
                Some(first) => first.to_uppercase().collect::<String>() + chars.as_str(),
                None => String::new(),
            }
        })
        .collect::<Vec<_>>()
        .join(" ")
}

/// Trailing incomplete date: _YYYY or _Mon-YYYY. Returns the stem without it.
fn strip_partial_date(s: &str) -> Option<&str> {
    let i = s.rfind('_')?;
    let (stem, tail) = (&s[..i], &s[i + 1..]);
    let parts: Vec<&str> = tail.split('-').collect();
    match parts.as_slice() {
        [y] if y.len() == 4 && y.chars().all(|c| c.is_ascii_digit()) => Some(stem),
        [m, y]
            if y.len() == 4
                && y.chars().all(|c| c.is_ascii_digit())
                && MONTHS_ABBR.iter().any(|x| x.eq_ignore_ascii_case(m)) =>
        {
            Some(stem)
        }
        _ => None,
    }
}

/// "T_1" / "T-1" / "T (1)" -> "T" (for the given style); "T" -> "T".
/// Used so a collision suffix doesn't stop us recognizing an
/// already-correctly-named file. The legacy "_1" form is always also
/// recognised, so files named under the old default still match after
/// a style switch. Note the "-" form is ambiguous with "-" date
/// separators (a plain "10-26-26" date ends in "-26"); that is safe in
/// practice because no-op detection first checks exact equality, and
/// suffix stripping only matters for names already carrying a suffix.
fn strip_numeric_suffix<'a>(stem: &'a str, style: &str) -> &'a str {
    fn strip_sep<'a>(stem: &'a str, sep: char) -> Option<&'a str> {
        let i = stem.rfind(sep)?;
        let (base, suffix) = stem.split_at(i);
        let digits = &suffix[1..];
        if !base.is_empty() && !digits.is_empty() && digits.chars().all(|c| c.is_ascii_digit()) {
            Some(base)
        } else {
            None
        }
    }
    if style == "(1)" && stem.ends_with(')') {
        if let Some(i) = stem.rfind(" (") {
            let digits = &stem[i + 2..stem.len() - 1];
            if !digits.is_empty() && digits.chars().all(|c| c.is_ascii_digit()) {
                return &stem[..i];
            }
        }
    } else if style == "-1" {
        if let Some(base) = strip_sep(stem, '-') {
            return base;
        }
    }
    // Default style, and legacy fallback for every style.
    if let Some(base) = strip_sep(stem, '_') {
        return base;
    }
    stem
}

/// If "stem.ext" already exists next to the file, return "stem_1",
/// "stem_2", ... (default style). The file's own current name is never
/// treated as a collision — including when it carries a _N suffix from
/// an earlier batch (already correctly named -> keep as-is).
fn unique_stem(path: &Path, stem: &str, ext: &str) -> String {
    unique_stem_with_style(path, stem, ext, "_1")
}

/// Same as unique_stem, but with the advanced photo/video collision
/// suffix style. Only date names use this; AI document names keep "_1".
fn unique_stem_with_style(path: &Path, stem: &str, ext: &str, style: &str) -> String {
    if let Some(cur) = path.file_stem().and_then(|s| s.to_str()) {
        if cur == stem || strip_numeric_suffix(cur, style) == stem {
            return cur.to_string();
        }
    }
    let name_for = |s: &str| {
        if ext.is_empty() {
            s.to_string()
        } else {
            format!("{s}.{ext}")
        }
    };
    let ok = |s: &str| {
        let cand = path.with_file_name(name_for(s));
        cand == path || !cand.exists()
    };
    if ok(stem) {
        return stem.to_string();
    }
    for n in 1..1000 {
        let s = collision_name(stem, n, style);
        if ok(&s) {
            return s;
        }
    }
    stem.to_string()
}

// ---------------------------------------------------------------------------
// app
// ---------------------------------------------------------------------------

fn extract_for_naming(cfg: &Config, path: &Path) -> Result<Extracted, String> {
    let is_pdf = path
        .extension()
        .and_then(|s| s.to_str())
        .map(|s| s.eq_ignore_ascii_case("pdf"))
        .unwrap_or(false);
    if is_pdf && cfg.force_ocr {
        match ocr_pdf(cfg, path) {
            Ok(text) => {
                let text: String = text.chars().take(MAX_CONTENT_CHARS).collect();
                if !text.trim().is_empty() {
                    return Ok(Extracted::Text(text));
                }
                // OCR ran but found nothing usable — fall through to
                // the text layer rather than leaving the user with an
                // error when readable text exists.
            }
            Err(_) => {
                // Same: OCR unavailable or unusable — fall back to
                // text extraction instead of erroring out.
            }
        }
    }
    match extract_content_with_config(path, &cfg.photo) {
        Ok(e) => Ok(e),
        Err(e) if is_pdf && e.contains("no readable text") => {
            match ocr_pdf(cfg, path) {
                Ok(text) => {
                    let text: String = text.chars().take(MAX_CONTENT_CHARS).collect();
                    if text.trim().is_empty() {
                        Err(e)
                    } else {
                        Ok(Extracted::Text(text))
                    }
                }
                Err(_) => Err(e),
            }
        }
        Err(e) => Err(e),
    }
}


// ---------------------------------------------------------------------------
// Dart config mapping + JSON resolve + C ABI exports
// ---------------------------------------------------------------------------

fn parse_config_dart(json: &str) -> Config {
    let v: serde_json::Value = serde_json::from_str(json).unwrap_or(serde_json::Value::Null);
    let get_s = |k: &str, d: &str| -> String {
        v.get(k).and_then(|x| x.as_str()).unwrap_or(d).to_string()
    };
    let get_b = |k: &str, d: bool| -> bool {
        v.get(k).and_then(|x| x.as_bool()).unwrap_or(d)
    };
    let date_order = match get_s("dateOrder", "MM-DD-YY").as_str() {
        "DD-MM-YY" => "dd-mm-yy",
        "YY-MM-DD" => "yyyy-mm-dd",
        _ => "mm-dd-yy",
    };
    let seconds = match get_s("secondsRule", "auto").as_str() {
        "keep" => "never",
        "truncate" => "always",
        _ => "current",
    };
    let source = match get_s("timestampSource", "earliest").as_str() {
        "latest" => "latest",
        "exif-only" => "exif_only",
        _ => "earliest",
    };
    let mut cfg = Config {
        ollama_url: get_s("ollamaUrl", DEFAULT_OLLAMA_URL),
        model: get_s("model", DEFAULT_MODEL),
        vision_model: get_s("visionModel", DEFAULT_VISION_MODEL),
        append_date: get_b("appendDate", true),
        never_dates: get_b("neverDates", false),
        force_ocr: v.get("forceOcr").and_then(|x| x.as_bool()).unwrap_or(false),
        photo: PhotoSettings {
            date_order: date_order.into(),
            separator: get_s("separator", "-"),
            include_time: get_b("timeOn", true),
            seconds: seconds.into(),
            source: source.into(),
            collision_suffix: "_1".into(),
            prefix: get_s("prefix", ""),
            suffix_text: get_s("suffix", ""),
        },
    };
    cfg.photo = cfg.photo.validated();
    cfg
}

fn propose_file(path: &str, config_json: &str, attempt: u32) -> serde_json::Value {
    let cfg = parse_config_dart(config_json);
    let p = Path::new(path);
    match extract_for_naming(&cfg, p) {
        Ok(Extracted::DateTime(dt, src)) => serde_json::json!({
            "kind": "date",
            "proposed": format_photo_name(dt, &cfg.photo),
            "date_source": src,
        }),
        Ok(Extracted::Text(content)) => {
            if !ollama_up(&cfg.ollama_url) {
                return serde_json::json!({"kind": "need_ollama", "error": "Ollama isn't running. Start it, then try again."});
            }
            match ask_ollama(&cfg, p, &content, attempt) {
                Ok(name) => serde_json::json!({"kind": "document", "proposed": name}),
                Err(e) => serde_json::json!({"kind": "error", "error": e}),
            }
        }
        Err(e) => serde_json::json!({"kind": "error", "error": e}),
    }
}

#[derive(Debug, Deserialize)]
struct ResolveRow {
    path: String,
    current_name: String,
    ext: String,
    proposed: String,
    ready: bool,
    error: bool,
    date_source: Option<String>,
}

fn resolve_batch_json(input: &str) -> serde_json::Value {
    let v: serde_json::Value = serde_json::from_str(input).unwrap_or(serde_json::Value::Null);
    let photo_style = v
        .get("photo_collision_suffix")
        .and_then(|x| x.as_str())
        .unwrap_or("_1")
        .to_string();
    let rows: Vec<ResolveRow> = v
        .get("rows")
        .and_then(|x| serde_json::from_value(x.clone()).ok())
        .unwrap_or_default();
    use std::collections::{HashMap, HashSet};
    let mut out: Vec<serde_json::Value> = vec![];
    for _ in &rows {
        out.push(serde_json::json!({"final_name": "", "status": "working", "suffixed": false}));
    }
    let eff: Vec<Option<String>> = rows
        .iter()
        .map(|r| {
            if r.error || !r.ready {
                None
            } else {
                let s = sanitize_filename(&r.proposed);
                if s.is_empty() { None } else { Some(s) }
            }
        })
        .collect();
    for (i, r) in rows.iter().enumerate() {
        if r.error {
            out[i] = serde_json::json!({"final_name": r.current_name, "status": "error", "suffixed": false});
        }
    }
    let mut by_dir: HashMap<PathBuf, Vec<usize>> = HashMap::new();
    for (i, r) in rows.iter().enumerate() {
        if eff[i].is_none() { continue; }
        let dir = Path::new(&r.path).parent().map(|p| p.to_path_buf()).unwrap_or_default();
        by_dir.entry(dir).or_default().push(i);
    }
    for (dir, indices) in by_dir {
        let mut taken: HashSet<String> = HashSet::new();
        if let Ok(rd) = std::fs::read_dir(&dir) {
            for e in rd.flatten() {
                if let Some(n) = e.file_name().to_str() {
                    taken.insert(n.to_lowercase());
                }
            }
        }
        let mut is_noop: HashMap<usize, bool> = HashMap::new();
        for &i in &indices {
            let r = &rows[i];
            let s = eff[i].as_ref().unwrap();
            let cur_stem = Path::new(&r.path)
                .file_stem()
                .and_then(|x| x.to_str())
                .unwrap_or(&r.current_name)
                .to_string();
            let style = if r.date_source.is_some() { photo_style.as_str() } else { "_1" };
            let noop = s.to_lowercase() == cur_stem.to_lowercase()
                || s.to_lowercase() == strip_numeric_suffix(&cur_stem.to_lowercase(), style);
            // strip_numeric_suffix expects the original case-insensitive form;
            // the egui code compares lowercased stems, and strip_numeric_suffix
            // on a lowercased stem is equivalent for _N / -N / (N) suffixes.
            is_noop.insert(i, noop);
            if noop {
                out[i] = serde_json::json!({"final_name": r.current_name, "status": "noop", "suffixed": false});
            } else {
                taken.remove(&r.current_name.to_lowercase());
            }
        }
        let mut groups: HashMap<(String, String), Vec<usize>> = HashMap::new();
        for &i in &indices {
            if is_noop[&i] { continue; }
            let r = &rows[i];
            groups
                .entry((eff[i].as_ref().unwrap().clone(), r.ext.clone()))
                .or_default()
                .push(i);
        }
        let mut keys: Vec<(String, String)> = groups.keys().cloned().collect();
        keys.sort();
        for (stem, ext) in keys {
            let mut members = groups[&(stem.clone(), ext.clone())].clone();
            members.sort_by(|&a, &b| rows[a].current_name.cmp(&rows[b].current_name));
            let full = |s: &str| -> String {
                if ext.is_empty() { s.to_string() } else { format!("{s}.{ext}") }
            };
            if members.len() == 1 && !taken.contains(&full(&stem).to_lowercase()) {
                taken.insert(full(&stem).to_lowercase());
                out[members[0]] = serde_json::json!({"final_name": full(&stem), "status": "ready", "suffixed": false});
            } else {
                let mut n = 1u32;
                for &idx in &members {
                    // A collision is being resolved here (two or more files
                    // want the same stem, or the stem already exists on
                    // disk), so a suffix is mandatory: without one, the
                    // second rename would overwrite the first and delete
                    // a file. "None" only means "no suffix when there is
                    // no collision" — it must never produce two identical
                    // final names, so fall back to _1 for this case.
                    let style = if rows[idx].date_source.is_some() { photo_style.as_str() } else { "_1" };
                    let style = if style.is_empty() { "_1" } else { style };
                    loop {
                        let cand = collision_name(&stem, n, style);
                        if n > 9999 { break; }
                        if !taken.contains(&full(&cand).to_lowercase()) {
                            taken.insert(full(&cand).to_lowercase());
                            out[idx] = serde_json::json!({"final_name": full(&cand), "status": "ready", "suffixed": true});
                            n += 1;
                            break;
                        }
                        n += 1;
                    }
                }
            }
        }
    }
    serde_json::json!({"results": out})
}

fn install_menu_with_exe(exe_path: &str) -> Result<(), String> {
    let exe_s = if exe_path.is_empty() {
        std::env::current_exe().map_err(|e| e.to_string())?.to_string_lossy().into_owned()
    } else {
        exe_path.to_string()
    };
    install_both_verbs(&exe_s)
}

fn cstr_to_string(ptr: *const c_char) -> String {
    if ptr.is_null() {
        return String::new();
    }
    unsafe { CStr::from_ptr(ptr).to_string_lossy().into_owned() }
}
fn string_to_ptr(s: String) -> *mut c_char {
    match CString::new(s) {
        Ok(c) => c.into_raw(),
        Err(_) => std::ptr::null_mut(),
    }
}
fn json_ptr(v: serde_json::Value) -> *mut c_char {
    string_to_ptr(v.to_string())
}

/// Free bytes available to this user on the volume holding
/// `path`, for the pre-update disk-space log line. Windows
/// asks GetDiskFreeSpaceExW directly (no child process, so
/// no console flash); other platforms parse `df -kP`.
/// None when it cannot be determined — the caller logs
/// unknown rather than guessing.
pub fn free_disk_bytes(path: &Path) -> Option<u64> {
    #[cfg(windows)]
    {
        use std::os::windows::ffi::OsStrExt;
        #[link(name = "kernel32")]
        extern "system" {
            fn GetDiskFreeSpaceExW(
                dir: *const u16,
                free_to_caller: *mut u64,
                total: *mut u64,
                total_free: *mut u64,
            ) -> i32;
        }
        let wide: Vec<u16> = path.as_os_str().encode_wide()
            .chain(std::iter::once(0)).collect();
        let mut free: u64 = 0;
        let ok = unsafe {
            GetDiskFreeSpaceExW(wide.as_ptr(), &mut free,
                std::ptr::null_mut(), std::ptr::null_mut())
        };
        if ok != 0 { return Some(free); }
        return None;
    }
    #[cfg(not(windows))]
    {
        let out = std::process::Command::new("/bin/df")
            .arg("-kP").arg(path).output().ok()?;
        if !out.status.success() { return None; }
        parse_df_available_kb(&String::from_utf8_lossy(&out.stdout))
            .map(|kb| kb.saturating_mul(1024))
    }
}

/// Available KiB from `df -kP` output (4th column of the
/// data row). Pure.
fn parse_df_available_kb(text: &str) -> Option<u64> {
    let row = text.lines().nth(1)?;
    row.split_whitespace().nth(3)?.parse().ok()
}

#[no_mangle]
pub extern "C" fn fna_free_string(ptr: *mut c_char) {
    if !ptr.is_null() {
        unsafe { let _ = CString::from_raw(ptr); }
    }
}

/// Free disk bytes for the volume holding the given path,
/// or -1 when unknown. Pre-update diagnostics only.
#[no_mangle]
pub extern "C" fn fna_free_disk_bytes(path: *const c_char) -> i64 {
    let p = cstr_to_string(path);
    if p.is_empty() { return -1; }
    free_disk_bytes(Path::new(&p))
        .map(|b| b.min(i64::MAX as u64) as i64)
        .unwrap_or(-1)
}

#[no_mangle]
pub extern "C" fn fna_version() -> *mut c_char {
    string_to_ptr(format!("{}-rust", env!("CARGO_PKG_VERSION")))
}

/// JSON: {"ok": true, "pid": n, "mode":
/// "create_no_window|detached"} or {"ok": false, "error": ...}.
/// Args arrive as a JSON array of strings. See spawn_hidden_exe.
#[no_mangle]
pub extern "C" fn fna_spawn_hidden_exe(
    program: *const c_char,
    args_json: *const c_char,
) -> *mut c_char {
    let program = cstr_to_string(program);
    let args: Vec<String> =
        serde_json::from_str(&cstr_to_string(args_json)).unwrap_or_default();
    ffi_guard("fna_spawn_hidden_exe", move || {
        match spawn_hidden_exe(&program, &args) {
            Ok(pid) => serde_json::json!({"ok": true, "pid": pid,
                "mode": "create_no_window|detached"}),
            Err(e) => serde_json::json!({"ok": false, "error": e}),
        }
    })
}

/// Open a URL in the default browser through ShellExecuteW
/// (no rundll host, no shell child). JSON {"ok": bool}.
#[no_mangle]
pub extern "C" fn fna_open_url(url: *const c_char) -> *mut c_char {
    let url = cstr_to_string(url);
    ffi_guard("fna_open_url", move || {
        #[cfg(windows)]
        {
            #[link(name = "shell32")]
            extern "system" {
                fn ShellExecuteW(
                    hwnd: *mut std::ffi::c_void,
                    verb: *const u16,
                    file: *const u16,
                    params: *const u16,
                    dir: *const u16,
                    show: i32,
                ) -> isize;
            }
            let wide = |s: &str| -> Vec<u16> {
                s.encode_utf16().chain(std::iter::once(0)).collect()
            };
            let verb = wide("open");
            let file = wide(&url);
            let rc = unsafe {
                ShellExecuteW(std::ptr::null_mut(), verb.as_ptr(),
                              file.as_ptr(), std::ptr::null(),
                              std::ptr::null(), 1)
            };
            if rc > 32 {
                return serde_json::json!({"ok": true});
            }
            diag_log(&format!(
                "defender-relevant: browser open refused \
                 ({rc}: {})",
                classify_os_error(rc as i32)));
            return serde_json::json!({"ok": false, "error":
                format!("ShellExecute failed ({rc})")});
        }
        #[cfg(not(windows))]
        {
            let _ = url;
            serde_json::json!({"ok": false,
                "error": "open-url is Windows-only"})
        }
    })
}

/// The real Downloads folder (Windows Known Folder via
/// SHGetKnownFolderPath — no `reg query` process, so no
/// console flash; ~/Downloads elsewhere).
#[no_mangle]
pub extern "C" fn fna_downloads_dir() -> *mut c_char {
    string_to_ptr(downloads_dir().to_string_lossy().into_owned())
}

#[no_mangle]
pub extern "C" fn fna_propose(path: *const c_char, config_json: *const c_char, attempt: u32) -> *mut c_char {
    let p = cstr_to_string(path);
    let c = cstr_to_string(config_json);
    ffi_guard("fna_propose", move || propose_file(&p, &c, attempt))
}

/// Dart registers the resolved Downloads folder and diagnostics
/// log path so a Rust panic can write its crash report there
/// with the recent log tail. Also installs the panic hook.
#[no_mangle]
pub extern "C" fn fna_set_crash_context(
    downloads: *const c_char,
    log_file: *const c_char,
) {
    let d = cstr_to_string(downloads);
    let l = cstr_to_string(log_file);
    if !d.is_empty() && !l.is_empty() {
        set_crash_context(PathBuf::from(d), PathBuf::from(l));
    } else {
        install_panic_hook();
    }
}

#[no_mangle]
pub extern "C" fn fna_extract_text(path: *const c_char, config_json: *const c_char) -> *mut c_char {
    let cfg = parse_config_dart(&cstr_to_string(config_json));
    let path_s = cstr_to_string(path);
    let p = Path::new(&path_s);
    ffi_guard("fna_extract_text", move || match extract_for_naming(&cfg, p) {
        Ok(Extracted::Text(t)) => serde_json::json!({"kind": "text", "text": t}),
        Ok(Extracted::DateTime(dt, src)) => serde_json::json!({"kind": "date", "proposed": format_photo_name(dt, &cfg.photo), "date_source": src}),
        Err(e) => serde_json::json!({"kind": "error", "error": e}),
    })
}

#[no_mangle]
pub extern "C" fn fna_resolve_batch(input_json: *const c_char) -> *mut c_char {
    ffi_guard("fna_resolve_batch", move || resolve_batch_json(&cstr_to_string(input_json)))
}

#[no_mangle]
pub extern "C" fn fna_check_models(ollama_url: *const c_char) -> *mut c_char {
    let url = cstr_to_string(ollama_url);
    ffi_guard("fna_check_models", move || match check_models_sync(&url) {
        Ok(models) => serde_json::json!({"models": models}),
        Err(e) => serde_json::json!({"error": e}),
    })
}

#[no_mangle]
pub extern "C" fn fna_pull_model(ollama_url: *const c_char, model: *const c_char) -> *mut c_char {
    let url = cstr_to_string(ollama_url);
    let model = cstr_to_string(model);
    ffi_guard("fna_pull_model", move || match pull_model_sync(&url, &model) {
        Ok(()) => serde_json::json!({"ok": true}),
        Err(e) => serde_json::json!({"ok": false, "error": e}),
    })
}

#[no_mangle]
pub extern "C" fn fna_download_ollama_installer() -> *mut c_char {
    ffi_guard("fna_download_ollama_installer", || {
        match download_ollama_installer_sync() {
            Ok(p) => serde_json::json!({"path": p.to_string_lossy()}),
            Err(e) => serde_json::json!({"error": e}),
        }
    })
}

#[no_mangle]
pub extern "C" fn fna_ensure_multiselect() {
    ffi_guard_void(ensure_multiselect);
}

#[no_mangle]
pub extern "C" fn fna_menu_installed() -> i32 {
    ffi_guard_i32("fna_menu_installed", || if menu_installed() { 1 } else { 0 })
}

#[no_mangle]
pub extern "C" fn fna_install_menu(exe_path: *const c_char) -> *mut c_char {
    let exe = cstr_to_string(exe_path);
    ffi_guard("fna_install_menu", move || match install_menu_with_exe(&exe) {
        Ok(()) => serde_json::json!({"ok": true}),
        Err(e) => serde_json::json!({"ok": false, "error": e}),
    })
}

/// True when another app is fullscreen in the foreground
/// (Windows): the auto-update restart defers so it never
/// steals focus mid-game/session. Desktop/taskbar/own window
/// and ordinary maximized windows do not count: the foreground
/// rect must cover its whole monitor. Checked only at the
/// install gate, never polled. Non-Windows: always false
/// (the busy gate still applies there; macOS probes
/// fullscreen in Dart instead).
#[cfg(windows)]
fn foreground_fullscreen() -> bool {
    use std::ffi::c_void;
    type Hwnd = *mut c_void;
    #[repr(C)]
    #[derive(Default)]
    struct Rect { left: i32, top: i32, right: i32, bottom: i32 }
    #[repr(C)]
    struct MonitorInfo {
        cb_size: u32,
        monitor: Rect,
        work: Rect,
        flags: u32,
    }
    #[link(name = "user32")]
    extern "system" {
        fn GetForegroundWindow() -> Hwnd;
        fn GetWindowRect(hwnd: Hwnd, rect: *mut Rect) -> i32;
        fn GetWindowThreadProcessId(hwnd: Hwnd, pid: *mut u32) -> u32;
        fn GetClassNameW(hwnd: Hwnd, name: *mut u16, max: i32) -> i32;
        fn MonitorFromWindow(hwnd: Hwnd, flags: u32) -> *mut c_void;
        fn GetMonitorInfoW(mon: *mut c_void, info: *mut MonitorInfo) -> i32;
    }
    unsafe {
        let fg = GetForegroundWindow();
        if fg.is_null() { return false; }
        let mut pid = 0u32;
        GetWindowThreadProcessId(fg, &mut pid);
        if pid == std::process::id() { return false; }
        let mut class = [0u16; 64];
        let len = GetClassNameW(fg, class.as_mut_ptr(), 64);
        if len > 0 {
            let class = String::from_utf16_lossy(&class[..len as usize]);
            if matches!(class.as_str(), "Progman" | "WorkerW" | "Shell_TrayWnd") {
                return false;
            }
        }
        let mut r = Rect::default();
        if GetWindowRect(fg, &mut r) == 0 { return false; }
        let mon = MonitorFromWindow(fg, 2); // MONITOR_DEFAULTTONEAREST
        if mon.is_null() { return false; }
        let mut info = MonitorInfo {
            cb_size: std::mem::size_of::<MonitorInfo>() as u32,
            monitor: Rect::default(),
            work: Rect::default(),
            flags: 0,
        };
        if GetMonitorInfoW(mon, &mut info) == 0 { return false; }
        let m = &info.monitor;
        r.left <= m.left && r.top <= m.top && r.right >= m.right && r.bottom >= m.bottom
    }
}

#[cfg(not(windows))]
fn foreground_fullscreen() -> bool { false }


// ---- Delta updates (patched 2026-12-31) ----
// Dart downloads the manifest/delta; planning (hashing the
// cached previous installer) and reconstruction live here.
// Any failure returns ok:false and Dart falls back to the
// full download; nothing partial is ever staged.

fn delta_plan_value(v: &serde_json::Value) -> serde_json::Value {
    let get = |k: &str| {
        v.get(k).and_then(|x| x.as_str()).unwrap_or("").to_string()
    };
    let manifest = v.get("manifest").cloned().unwrap_or_default();
    match delta::plan(
        &manifest,
        &get("app"),
        &get("version"),
        &get("platform"),
        &get("asset_name"),
        &get("full_sha256"),
        v.get("full_size").and_then(|x| x.as_u64()).unwrap_or(0),
        std::path::Path::new(&get("cache_dir")),
        &get("cache_prefix"),
    ) {
        Ok(plan) => serde_json::json!({
            "ok": true,
            "from_path": plan.from_path.to_string_lossy(),
            "from_sha256": plan.from_sha256,
            "delta_asset": plan.delta_asset,
            "delta_sha256": plan.delta_sha256,
            "delta_size": plan.delta_size,
        }),
        Err(e) => serde_json::json!({ "ok": false, "error": e }),
    }
}

fn delta_apply_value(v: &serde_json::Value) -> serde_json::Value {
    let get = |k: &str| {
        v.get(k).and_then(|x| x.as_str()).unwrap_or("").to_string()
    };
    let fail = |e: String| serde_json::json!({ "ok": false, "error": e });
    let plan = delta::DeltaPlan {
        from_path: PathBuf::from(get("from_path")),
        from_sha256: get("from_sha256"),
        delta_asset: get("delta_asset"),
        delta_sha256: get("delta_sha256"),
        delta_size: v.get("delta_size")
            .and_then(|x| x.as_u64()).unwrap_or(0),
    };
    let from_bytes = match std::fs::read(&plan.from_path) {
        Ok(b) => b,
        Err(e) => return fail(format!("cached installer unreadable: {e}")),
    };
    let delta_bytes = match std::fs::read(get("delta_path")) {
        Ok(b) => b,
        Err(e) => return fail(format!("delta unreadable: {e}")),
    };
    let bytes = match delta::reconstruct(
        &from_bytes,
        &delta_bytes,
        &plan,
        &get("full_sha256"),
        v.get("full_size").and_then(|x| x.as_u64()).unwrap_or(0),
    ) {
        Ok(b) => b,
        Err(e) => return fail(e),
    };
    // Stage via .part + rename; out_path may be the cached
    // installer itself (same-version patch), whose bytes are
    // already in memory, and a failed write leaves it intact.
    let out = PathBuf::from(get("out_path"));
    let part = out.with_extension("part");
    if let Err(e) = std::fs::write(&part, &bytes) {
        return fail(format!("reconstructed write failed: {e}"));
    }
    // Windows rename cannot replace an existing file.
    let _ = std::fs::remove_file(&out);
    if let Err(e) = std::fs::rename(&part, &out) {
        return fail(format!("reconstructed rename failed: {e}"));
    }
    serde_json::json!({ "ok": true, "bytes": bytes.len() })
}

#[no_mangle]
pub extern "C" fn fna_delta_plan(input: *const c_char) -> *mut c_char {
    let text = cstr_to_string(input);
    ffi_guard("fna_delta_plan", move || {
        let v = serde_json::from_str::<serde_json::Value>(&text)
            .unwrap_or_default();
        delta_plan_value(&v)
    })
}

#[no_mangle]
pub extern "C" fn fna_apply_delta(input: *const c_char) -> *mut c_char {
    let text = cstr_to_string(input);
    ffi_guard("fna_apply_delta", move || {
        let v = serde_json::from_str::<serde_json::Value>(&text)
            .unwrap_or_default();
        delta_apply_value(&v)
    })
}

#[no_mangle]
pub extern "C" fn fna_foreground_fullscreen() -> i32 {
    ffi_guard_i32("fna_foreground_fullscreen", || {
        if foreground_fullscreen() { 1 } else { 0 }
    })
}

#[no_mangle]
pub extern "C" fn fna_uninstall_menu() -> *mut c_char {
    ffi_guard("fna_uninstall_menu", || match uninstall_menu() {
        Ok(()) => serde_json::json!({"ok": true}),
        Err(e) => serde_json::json!({"ok": false, "error": e}),
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn hidden_runner_rejects_empty_program() {
        assert!(spawn_hidden_exe("", &[]).is_err());
        assert!(spawn_hidden_exe("   ", &[]).is_err());
    }

    #[test]
    fn df_available_parse() {
        let text = "Filesystem 1024-blocks Used Available Capacity Mounted on\n                    /dev/disk1 1000000 400000 600000 40% /\n";
        assert_eq!(parse_df_available_kb(text), Some(600000));
        assert_eq!(parse_df_available_kb(""), None);
        assert_eq!(parse_df_available_kb("header only\n"), None);
    }

    #[test]
    fn defender_error_classification() {
        assert!(classify_os_error(226).contains("quarantined"));
        assert!(classify_os_error(1223).contains("uac-cancelled"));
        assert!(classify_os_error(5).contains("block suspected"));
        assert!(update_cache_dir().ends_with("UpdateCache")
            || update_cache_dir().ends_with("FileNamerAI-UpdateCache"));
    }

    #[test]
    fn no_defender_heuristic_children() {
        // 2026-12-28 hardening: registry and browser opens go
        // through Win32 APIs; no script-host/reg/cmd children
        // in the core, helper, Dart, or installer.
        for src in [include_str!("lib.rs"),
                    include_str!("bin/fna_update_helper.rs"),
                    include_str!("../../lib/main.dart"),
                    include_str!("../../lib/rust_bridge.dart"),
                    include_str!("../../installer/installer.nsi")] {
            for bad in [concat!("Execution", "Policy"),
                        concat!("power", "shell"),
                        concat!("rundll", "32"),
                        concat!("run_", "reg")] {
                assert!(!src.to_lowercase().contains(
                    &bad.to_lowercase()),
                    "Defender-heuristic child found: {bad}");
            }
        }
    }

    #[test]
    fn redact_strips_profile_and_unc_host() {
        let out = redact_sensitive(
            r"failed C:\Users\bob\Docs\a.pdf on \\NASBOX\share\b.pdf and /Users/bob/x",
        );
        assert!(!out.contains("bob"), "{out}");
        assert!(!out.contains("NASBOX"), "{out}");
        assert!(out.contains("a.pdf"), "{out}");
    }

    #[test]
    fn crash_report_never_overwrites() {
        let dir = std::env::temp_dir().join(format!(
            "fna-crash-test-{}",
            std::process::id()
        ));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).unwrap();
        let log = dir.join("diag.log");
        std::fs::write(&log, "recent line\n").unwrap();
        set_crash_context(dir.clone(), log);
        let a = write_crash_report("test", "boom one", "bt").unwrap();
        let b = write_crash_report("test", "boom two", "bt").unwrap();
        assert_ne!(a, b);
        let body = std::fs::read_to_string(&a).unwrap();
        assert!(body.contains("recent line"), "{body}");
        assert!(a
            .file_name()
            .unwrap()
            .to_string_lossy()
            .starts_with("FileNamerAI-crash-"));
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn dash_slug_becomes_title_case_spaces() {
        assert_eq!(
            title_case_slug("important-safety-recall"),
            "Important Safety Recall"
        );
    }

    #[test]
    fn underscore_and_space_slugs_become_title_case_spaces() {
        assert_eq!(
            title_case_slug("important_safety_recall"),
            "Important Safety Recall"
        );
        assert_eq!(
            title_case_slug("important safety recall"),
            "Important Safety Recall"
        );
        assert_eq!(
            title_case_slug("important  safety   recall"),
            "Important Safety Recall"
        );
    }

    #[test]
    fn already_title_case_passes_through_unchanged() {
        assert_eq!(
            title_case_slug("Important Safety Recall"),
            "Important Safety Recall"
        );
        assert_eq!(
            title_case_slug("Example Document Title"),
            "Example Document Title"
        );
    }

    #[test]
    fn every_word_capitalized_including_small_words() {
        assert_eq!(
            title_case_slug("terms-and-conditions-of-use"),
            "Terms And Conditions Of Use"
        );
    }

    #[test]
    fn all_caps_slug_de_shouts_then_title_cases() {
        // de_shout runs first in ask_ollama; the composition must match.
        assert_eq!(
            title_case_slug(&de_shout("IMPORTANT-SAFETY-RECALL")),
            "Important Safety Recall"
        );
    }

    #[test]
    fn date_suffix_split_off_untouched_by_stem_normalization() {
        // The user's exact case: stem normalizes, date suffix is preserved
        // byte-identical through split + re-format.
        let name = "important-safety-recall_01-Nov-2026";
        let (stem, d, m, y) = split_date_suffix(name).expect("date suffix");
        assert_eq!(stem, "important-safety-recall");
        assert_eq!(title_case_slug(stem), "Important Safety Recall");
        assert_eq!(fmt_doc_date(d, m, y), "01-Nov-2026");
        assert_eq!(
            format!("{}_{}", title_case_slug(stem), fmt_doc_date(d, m, y)),
            "Important Safety Recall_01-Nov-2026"
        );
    }

    #[test]
    fn numbers_and_apostrophes_survive_normalization() {
        assert_eq!(title_case_slug("form-1040"), "Form 1040");
        assert_eq!(title_case_slug("mother's-day-card"), "Mother's Day Card");
    }

    // Collision resolution (2026-11-12 regression): two files sharing a
    // timestamp must never resolve to the same final name, or the second
    // rename overwrites the first and deletes a file. That is what
    // happened with two Messenger downloads proposing
    // 11-12-26-12-19-00 in v1.4.5: both finals were plain
    // 11-12-26-12-19-00.jpg and one file was lost.
    fn resolve_finals(dir: &Path, style: &str, rows: Vec<serde_json::Value>) -> Vec<String> {
        let input = serde_json::json!({
            "photo_collision_suffix": style,
            "rows": rows,
        })
        .to_string();
        let out = resolve_batch_json(&input);
        out["results"]
            .as_array()
            .unwrap()
            .iter()
            .map(|r| r["final_name"].as_str().unwrap_or("").to_string())
            .collect()
    }

    fn date_row(dir: &Path, name: &str) -> serde_json::Value {
        serde_json::json!({
            "path": dir.join(name).to_string_lossy(),
            "current_name": name,
            "ext": "jpg",
            "proposed": "11-12-26-12-19-00",
            "ready": true,
            "error": false,
            "date_source": "file created date",
        })
    }

    fn fresh_dir(tag: &str) -> std::path::PathBuf {
        let dir = std::env::temp_dir().join(format!("fna-collision-{tag}"));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).unwrap();
        dir
    }

    #[test]
    fn duplicate_stems_get_suffix_even_with_none_style() {
        let dir = fresh_dir("none");
        for name in ["Messenger_creation_8FB31831-5.jpg", "Messenger_creation_F50394A2-1.jpg"] {
            std::fs::write(dir.join(name), b"fake").unwrap();
        }
        let finals = resolve_finals(
            &dir,
            "",
            vec![
                date_row(&dir, "Messenger_creation_8FB31831-5.jpg"),
                date_row(&dir, "Messenger_creation_F50394A2-1.jpg"),
            ],
        );
        assert_eq!(
            finals,
            vec!["11-12-26-12-19-00_1.jpg", "11-12-26-12-19-00_2.jpg"]
        );
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn duplicate_stems_get_suffix_with_default_style() {
        let dir = fresh_dir("default");
        for name in ["Messenger_creation_8FB31831-5.jpg", "Messenger_creation_F50394A2-1.jpg"] {
            std::fs::write(dir.join(name), b"fake").unwrap();
        }
        let finals = resolve_finals(
            &dir,
            "_1",
            vec![
                date_row(&dir, "Messenger_creation_8FB31831-5.jpg"),
                date_row(&dir, "Messenger_creation_F50394A2-1.jpg"),
            ],
        );
        assert_eq!(
            finals,
            vec!["11-12-26-12-19-00_1.jpg", "11-12-26-12-19-00_2.jpg"]
        );
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn single_file_with_none_style_stays_plain() {
        // "None" still means no suffix when there is no collision.
        let dir = fresh_dir("single");
        std::fs::write(dir.join("Messenger_creation_8FB31831-5.jpg"), b"fake").unwrap();
        let finals = resolve_finals(
            &dir,
            "",
            vec![date_row(&dir, "Messenger_creation_8FB31831-5.jpg")],
        );
        assert_eq!(finals, vec!["11-12-26-12-19-00.jpg"]);
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn single_file_colliding_with_disk_file_gets_suffix_even_with_none_style() {
        let dir = fresh_dir("disk");
        std::fs::write(dir.join("11-12-26-12-19-00.jpg"), b"existing").unwrap();
        std::fs::write(dir.join("Messenger_creation_8FB31831-5.jpg"), b"fake").unwrap();
        let finals = resolve_finals(
            &dir,
            "",
            vec![date_row(&dir, "Messenger_creation_8FB31831-5.jpg")],
        );
        assert_eq!(finals, vec!["11-12-26-12-19-00_1.jpg"]);
        let _ = std::fs::remove_dir_all(&dir);
    }

    // --- 2026-12-24 optimization patch: early stops + seek dates ---

    #[test]
    fn ocr_stops_once_naming_has_enough_text() {
        // 10 pages x 1,000 chars: naming truncates to 4,000, so
        // pages 5-10 must never reach the vision model, and the
        // first 4,000 chars must match transcribing everything.
        let images = vec![vec![0u8; 1]; 10];
        let mut calls = 0usize;
        let out = ocr_images_with(&images, |_| {
            calls += 1;
            Ok("x".repeat(1000))
        })
        .unwrap();
        assert_eq!(calls, 4);
        let full = vec!["x".repeat(1000); 10].join("\n");
        assert_eq!(
            out.chars().take(MAX_CONTENT_CHARS).collect::<String>(),
            full.chars().take(MAX_CONTENT_CHARS).collect::<String>()
        );
    }

    #[test]
    fn ocr_short_pages_all_attempted_and_blank_skipped() {
        let images = vec![vec![0u8; 1]; 3];
        let mut calls = 0usize;
        let out = ocr_images_with(&images, |_| {
            calls += 1;
            if calls == 2 {
                Err("Vision model returned no text for this image.".into())
            } else {
                Ok(format!("page {calls}"))
            }
        })
        .unwrap();
        assert_eq!(calls, 3);
        assert_eq!(out, "page 1\npage 3");
    }

    #[test]
    fn xml_capped_matches_full_conversion_prefix() {
        // Entities (incl. doubly-escaped), whitespace-only lines,
        // paragraph breaks — capped output must be the exact
        // prefix of the full conversion.
        let para = "<w:p><w:r><w:t>Alpha &amp; beta &amp;lt;tag&gt; &#65;&#x42;</w:t></w:r></w:p>\
                    <w:p><w:r><w:t>   </w:t></w:r></w:p>\
                    <w:p><w:r><w:t>gamma    delta</w:t></w:r></w:p>";
        let xml = format!("<w:document>{}</w:document>", para.repeat(400));
        let full = xml_to_plain_text(&xml);
        for cap in [10usize, 100, 1000, MAX_CONTENT_CHARS] {
            let (capped, reached) = xml_plain_capped(&xml, cap);
            assert!(reached, "cap {cap} should be reached");
            assert_eq!(
                capped,
                full.chars().take(cap).collect::<String>(),
                "cap {cap}"
            );
        }
        // Short XML: no early stop, full text returned.
        let (capped, reached) = xml_plain_capped(para, MAX_CONTENT_CHARS);
        assert!(!reached);
        assert_eq!(capped, xml_to_plain_text(para));
    }

    fn write_zip(path: &Path, entries: &[(&str, String)]) {
        let file = std::fs::File::create(path).unwrap();
        let mut zip = zip::ZipWriter::new(file);
        let opts = zip::write::SimpleFileOptions::default()
            .compression_method(zip::CompressionMethod::Deflated);
        for (name, body) in entries {
            zip.start_file(*name, opts).unwrap();
            zip.write_all(body.as_bytes()).unwrap();
        }
        zip.finish().unwrap();
    }

    #[test]
    fn office_stops_at_cap_and_skips_headers() {
        let dir = fresh_dir("office-cap");
        let para = "<w:p><w:r><w:t>Quarterly report body text here.</w:t></w:r></w:p>";
        let document = format!("<w:document>{}</w:document>", para.repeat(3000));
        let header = "<w:hdr><w:p><w:r><w:t>HEADERONLY</w:t></w:r></w:p></w:hdr>".to_string();
        let path = dir.join("big.docx");
        write_zip(
            &path,
            &[("word/document.xml", document.clone()), ("word/header1.xml", header)],
        );
        // Entry read itself stops early: ~190 KB of XML, first
        // 64 KB chunk already secures the cap.
        let mut archive = open_archive(&path).unwrap();
        let (plain, bytes_read) =
            read_entry_plain_capped(&mut archive, "word/document.xml", MAX_CONTENT_CHARS)
                .unwrap();
        assert_eq!(plain.chars().count(), MAX_CONTENT_CHARS);
        assert!(
            bytes_read <= 65_536,
            "read {bytes_read} decompressed bytes, expected one chunk"
        );
        // Whole-document extraction: exact 4,000-char prefix of the
        // old full conversion, header never appended.
        let text = office_zip_text(&path, "word/document.xml", &["word/header"]);
        assert_eq!(text.chars().count(), MAX_CONTENT_CHARS);
        assert_eq!(
            text,
            xml_to_plain_text(&document)
                .chars()
                .take(MAX_CONTENT_CHARS)
                .collect::<String>()
        );
        assert!(!text.contains("HEADERONLY"));
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn office_header_fills_when_main_is_short() {
        let dir = fresh_dir("office-header");
        let main_para = "<w:p><w:r><w:t>main body</w:t></w:r></w:p>";
        let document = format!("<w:document>{}</w:document>", main_para.repeat(200));
        let header_para = "<w:p><w:r><w:t>header words</w:t></w:r></w:p>";
        let header = format!("<w:hdr>{}</w:hdr>", header_para.repeat(400));
        let path = dir.join("small.docx");
        write_zip(
            &path,
            &[("word/document.xml", document.clone()), ("word/header1.xml", header.clone())],
        );
        let text = office_zip_text(&path, "word/document.xml", &["word/header"]);
        let expected_full = format!(
            "{}\n{}",
            xml_to_plain_text(&document),
            xml_to_plain_text(&header)
        );
        assert_eq!(text.chars().count(), MAX_CONTENT_CHARS);
        assert_eq!(
            text,
            expected_full.chars().take(MAX_CONTENT_CHARS).collect::<String>()
        );
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn pptx_stops_after_enough_slides() {
        let dir = fresh_dir("pptx-cap");
        let slide = |word: &str| {
            format!(
                "<p:sld>{}</p:sld>",
                format!("<a:p><a:r><a:t>{word} slide text</a:t></a:r></a:p>").repeat(400)
            )
        };
        let path = dir.join("deck.pptx");
        write_zip(
            &path,
            &[
                ("ppt/slides/slide1.xml", slide("first")),
                ("ppt/slides/slide2.xml", slide("secondonly")),
            ],
        );
        let text = pptx_text(&path);
        assert_eq!(text.chars().count(), MAX_CONTENT_CHARS);
        assert!(!text.contains("secondonly"));
        let _ = std::fs::remove_dir_all(&dir);
    }

    fn mp4_box(typ: &[u8; 4], body: &[u8]) -> Vec<u8> {
        let mut v = ((body.len() + 8) as u32).to_be_bytes().to_vec();
        v.extend_from_slice(typ);
        v.extend_from_slice(body);
        v
    }

    fn mvhd_body(qt_creation: u32) -> Vec<u8> {
        let mut body = vec![0u8; 100];
        body[4..8].copy_from_slice(&qt_creation.to_be_bytes());
        body
    }

    #[test]
    fn mp4_date_seeks_over_huge_mdat() {
        // Sparse 64 MB mdat with moov at the end: the date must be
        // found by seeking, and match parse_box_time exactly.
        let dir = fresh_dir("mp4-seek");
        let path = dir.join("big.mp4");
        let qt = 3_800_000_000u32; // a 2024 QuickTime-epoch time
        let moov = mp4_box(b"moov", &mp4_box(b"mvhd", &mvhd_body(qt)));
        let ftyp = mp4_box(b"ftyp", b"isom0000isom");
        let mdat_len: u64 = 64 * 1024 * 1024;
        let mut f = std::fs::File::create(&path).unwrap();
        f.write_all(&ftyp).unwrap();
        // mdat header with 64-bit largesize, payload left sparse.
        f.write_all(&1u32.to_be_bytes()).unwrap();
        f.write_all(b"mdat").unwrap();
        f.write_all(&(mdat_len + 16).to_be_bytes()).unwrap();
        f.seek(SeekFrom::Start(ftyp.len() as u64 + 16 + mdat_len))
            .unwrap();
        f.write_all(&moov).unwrap();
        drop(f);
        let expected = parse_box_time(&mvhd_body(qt)).unwrap();
        assert_eq!(mp4_creation_datetime(&path), Some(expected));
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn mp4_date_falls_back_to_mdhd_and_rejects_truncated() {
        let dir = fresh_dir("mp4-mdhd");
        let qt = 3_700_000_000u32;
        let mdia = mp4_box(b"mdia", &mp4_box(b"mdhd", &mvhd_body(qt)));
        let trak = mp4_box(b"trak", &mdia);
        // mvhd present but zero (unset) -> mdhd wins.
        let mut moov_body = mp4_box(b"mvhd", &mvhd_body(0));
        moov_body.extend_from_slice(&trak);
        let path = dir.join("clip.mov");
        std::fs::write(&path, mp4_box(b"moov", &moov_body)).unwrap();
        assert_eq!(
            mp4_creation_datetime(&path),
            parse_box_time(&mvhd_body(qt))
        );
        // Box claiming to run past EOF: no date, no panic.
        let bad = dir.join("bad.mp4");
        let mut bytes = 999_999u32.to_be_bytes().to_vec();
        bytes.extend_from_slice(b"moov");
        std::fs::write(&bad, bytes).unwrap();
        assert_eq!(mp4_creation_datetime(&bad), None);
        let _ = std::fs::remove_dir_all(&dir);
    }

    /// Minimal little-endian TIFF with 0x0132 in IFD0 and,
    /// optionally, 0x9003 in the Exif IFD.
    fn tiff_bytes(with_original: bool) -> Vec<u8> {
        fn u16le(v: &mut Vec<u8>, n: u16) {
            v.extend_from_slice(&n.to_le_bytes());
        }
        fn u32le(v: &mut Vec<u8>, n: u32) {
            v.extend_from_slice(&n.to_le_bytes());
        }
        // Layout: header 8, IFD0 at 8 (2 entries when with_original:
        // 0x0132 + ExifIFD pointer; else 1), Exif IFD, then strings.
        let ifd0_entries: u16 = if with_original { 2 } else { 1 };
        let exif_ifd_off = 8 + 2 + 12 * ifd0_entries as u32 + 4;
        let strings_off = if with_original {
            exif_ifd_off + 2 + 12 + 4
        } else {
            exif_ifd_off
        };
        let mut v = Vec::new();
        v.extend_from_slice(b"II");
        u16le(&mut v, 42);
        u32le(&mut v, 8);
        u16le(&mut v, ifd0_entries);
        // 0x0132 DateTime, ASCII x20 at strings_off
        u16le(&mut v, 0x0132);
        u16le(&mut v, 2);
        u32le(&mut v, 20);
        u32le(&mut v, strings_off);
        if with_original {
            // 0x8769 ExifIFD pointer, LONG x1
            u16le(&mut v, 0x8769);
            u16le(&mut v, 4);
            u32le(&mut v, 1);
            u32le(&mut v, exif_ifd_off);
        }
        u32le(&mut v, 0); // next IFD
        if with_original {
            u16le(&mut v, 1);
            // 0x9003 DateTimeOriginal, ASCII x20 after first string
            u16le(&mut v, 0x9003);
            u16le(&mut v, 2);
            u32le(&mut v, 20);
            u32le(&mut v, strings_off + 20);
            u32le(&mut v, 0);
        }
        v.extend_from_slice(b"2019:05:06 07:08:09\0");
        if with_original {
            v.extend_from_slice(b"2020:01:02 03:04:05\0");
        }
        v
    }

    #[test]
    fn exif_info_single_parse_answers_both() {
        let dir = fresh_dir("exif-info");
        let with = dir.join("with.tif");
        std::fs::write(&with, tiff_bytes(true)).unwrap();
        let (has, dt) = exif_info(&with);
        assert!(has, "DateTimeOriginal present");
        assert_eq!(
            dt,
            chrono::NaiveDateTime::parse_from_str("2020-01-02 03:04:05", "%Y-%m-%d %H:%M:%S")
                .ok()
        );
        let without = dir.join("without.tif");
        std::fs::write(&without, tiff_bytes(false)).unwrap();
        let (has, dt) = exif_info(&without);
        assert!(!has, "only DateTime: not a real Date Taken");
        assert_eq!(
            dt,
            chrono::NaiveDateTime::parse_from_str("2019-05-06 07:08:09", "%Y-%m-%d %H:%M:%S")
                .ok()
        );
        let _ = std::fs::remove_dir_all(&dir);
    }

    fn extracted_text(path: &Path) -> Result<String, String> {
        match extract_content(path)? {
            Extracted::Text(t) => Ok(t),
            Extracted::DateTime(..) => Err("date naming".into()),
        }
    }

    #[test]
    fn text_reads_stop_at_4000_chars() {
        let dir = fresh_dir("text-cap");
        // A 1 MB log: same first 4,000 chars as the old whole
        // read, but only a chunk or two actually read.
        let big = dir.join("big.log");
        std::fs::write(&big, "x".repeat(1_000_000)).unwrap();
        let (text, bytes) = read_text_capped(&big).unwrap();
        assert_eq!(text, "x".repeat(MAX_CONTENT_CHARS));
        assert!(bytes <= 16_384, "read {bytes} bytes of a 1 MB log");
        assert_eq!(extracted_text(&big).unwrap(), text);
        // Unknown extension gets the same capped read.
        let unknown = dir.join("big.unknownext");
        std::fs::write(&unknown, "y".repeat(1_000_000)).unwrap();
        assert_eq!(
            extracted_text(&unknown).unwrap(),
            "y".repeat(MAX_CONTENT_CHARS)
        );
        // Short files are untouched, BOM included.
        let small = dir.join("small.md");
        std::fs::write(&small, "\u{feff}Hello world").unwrap();
        assert_eq!(extracted_text(&small).unwrap(), "\u{feff}Hello world");
        // Whitespace past the cap still reads as empty, exactly
        // like truncating the whole file did.
        let blank = dir.join("blank.txt");
        std::fs::write(&blank, format!("{}real text", " ".repeat(5000))).unwrap();
        assert_eq!(extracted_text(&blank).unwrap_err(), "The file is empty.");
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn text_cap_handles_multibyte_boundaries() {
        let dir = fresh_dir("text-cap-utf8");
        // 3-byte chars: one is split across the 8 KiB chunk
        // boundary (2730 * 3 = 8190) inside the capped prefix.
        let euros = dir.join("euros.txt");
        std::fs::write(&euros, "€".repeat(5000)).unwrap();
        assert_eq!(
            extracted_text(&euros).unwrap(),
            "€".repeat(MAX_CONTENT_CHARS)
        );
        // The 4,000th char is multi-byte; nothing past it leaks in.
        let edge = dir.join("edge.md");
        std::fs::write(&edge, format!("{}é{}", "a".repeat(3999), "b".repeat(100)))
            .unwrap();
        let text = extracted_text(&edge).unwrap();
        assert_eq!(text.chars().count(), MAX_CONTENT_CHARS);
        assert!(text.ends_with('é'));
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn text_cap_invalid_utf8_rules() {
        let dir = fresh_dir("text-cap-invalid");
        // Invalid inside the first 4,000 chars: same failure as
        // read_to_string (error for .txt, date fallback unknown).
        let bad = dir.join("bad.txt");
        std::fs::write(&bad, b"hello \xff world").unwrap();
        assert!(extracted_text(&bad)
            .unwrap_err()
            .starts_with("Couldn't read file:"));
        let bad_unknown = dir.join("bad.unknownext");
        std::fs::write(&bad_unknown, b"hello \xff world").unwrap();
        assert!(matches!(
            extract_content(&bad_unknown).unwrap(),
            Extracted::DateTime(..)
        ));
        // A dangling partial char at EOF is invalid too.
        let dangling = dir.join("dangling.log");
        std::fs::write(&dangling, b"abc\xc3").unwrap();
        assert!(read_text_capped(&dangling).is_err());
        // Invalid bytes past the 4,000 chars naming uses are
        // never read, so they no longer fail the file.
        let late = dir.join("late.log");
        let mut bytes = "z".repeat(5000).into_bytes();
        bytes.push(0xff);
        std::fs::write(&late, bytes).unwrap();
        assert_eq!(
            extracted_text(&late).unwrap(),
            "z".repeat(MAX_CONTENT_CHARS)
        );
        let _ = std::fs::remove_dir_all(&dir);
    }
}
