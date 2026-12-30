//! File Namer AI Windows update/rollback helper: a named,
//! versioned GUI-subsystem exe (icon + VERSIONINFO embedded,
//! no console, no shell/script-host children) spawned from
//! its %LOCALAPPDATA%\FileNamerAI\UpdateCache copy under its
//! real name, so the installer can overwrite the install
//! folder. Job JSON path is argv[1]; every step appends a
//! sanitized line to the job's log file (bounded rotation),
//! which the app folds into its diagnostics log on next
//! launch. A panic writes to the same log before dying.
#![cfg_attr(windows, windows_subsystem = "windows")]

use sha2::{Digest, Sha256};
use std::io::{Read, Write};
use std::path::{Path, PathBuf};

#[derive(serde::Deserialize)]
struct Job {
    mode: String, // "update" | "rollback"
    pid: u32,
    installer: Option<String>,
    install_dir: String,
    exe: String,
    pending_marker: Option<String>,
    installed_marker: Option<String>,
    backup_dir: String,
    expected_version: Option<String>,
    outcome_marker: Option<String>,
    log: String,
}

/// Defender-relevant classification of a Windows error code.
fn classify(code: i32) -> &'static str {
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

fn log(job: &Job, msg: &str) {
    // Bounded rotation: one 1 MiB backup, like the app log.
    if std::fs::metadata(&job.log).map(|m| m.len()).unwrap_or(0)
        > 1024 * 1024
    {
        let _ = std::fs::rename(
            &job.log,
            format!("{}.1", job.log),
        );
    }
    if let Ok(mut f) = std::fs::OpenOptions::new()
        .create(true)
        .append(true)
        .open(&job.log)
    {
        let _ = writeln!(
            f,
            "{} helper: {msg}",
            chrono::Local::now().format("%Y-%m-%dT%H:%M:%S%.3f")
        );
    }
}

/// Spawn line in the same shape the app logs: app, pid, exe
/// basename, sanitized args (basenames only — install paths
/// carry the username), creation flags, parent context.
/// The log() prefix carries the timestamp.
fn spawn_log(job: &Job, pid: u32, exe: &str, args: &[String], flags: &str, context: &str) {
    let base = |p: &str| {
        Path::new(p)
            .file_name()
            .map(|n| n.to_string_lossy().into_owned())
            .unwrap_or_else(|| p.to_string())
    };
    let clean: Vec<String> = args
        .iter()
        .map(|a| {
            if a.contains('\\') || a.contains('/') {
                base(a)
            } else {
                a.clone()
            }
        })
        .collect();
    log(
        job,
        &format!(
            "spawn app=FileNamerAI pid={pid} exe={} args={} \
             flags={flags} parent_context={context}",
            base(exe),
            if clean.is_empty() {
                "(none)".into()
            } else {
                clean.join(" ")
            },
        ),
    );
}

/// Wait (up to 60s) for the app process to exit so the
/// installer can replace its exe. OpenProcess +
/// WaitForSingleObject directly — no console tool spawn.
#[cfg(windows)]
fn wait_pid(pid: u32) {
    #[link(name = "kernel32")]
    extern "system" {
        fn OpenProcess(access: u32, inherit: i32, pid: u32) -> *mut std::ffi::c_void;
        fn WaitForSingleObject(handle: *mut std::ffi::c_void, ms: u32) -> u32;
        fn CloseHandle(handle: *mut std::ffi::c_void) -> i32;
    }
    const SYNCHRONIZE: u32 = 0x0010_0000;
    unsafe {
        let handle = OpenProcess(SYNCHRONIZE, 0, pid);
        if !handle.is_null() {
            WaitForSingleObject(handle, 60_000);
            CloseHandle(handle);
        }
    }
}
#[cfg(not(windows))]
fn wait_pid(_pid: u32) {}

/// Files renamed aside so a locked exe/DLL can be replaced:
/// Windows lets a running/locked file be renamed even when it
/// cannot be overwritten or deleted. The suffix marks them
/// for cleanup and keeps them out of backups/manifests.
fn is_aside(path: &Path) -> bool {
    path.file_name()
        .map(|n| n.to_string_lossy().contains(".update-old"))
        .unwrap_or(false)
}

fn aside_path(path: &Path) -> PathBuf {
    let name = path
        .file_name()
        .map(|n| n.to_string_lossy().into_owned())
        .unwrap_or_default();
    let mut candidate = path.with_file_name(format!(
        "{name}.update-old-{}",
        std::process::id()
    ));
    let mut n = 0;
    while candidate.exists() {
        n += 1;
        candidate = path.with_file_name(format!(
            "{name}.update-old-{}-{n}",
            std::process::id()
        ));
    }
    candidate
}

/// Rename a (possibly locked) file aside. Returns the aside
/// path, or None when the file is absent / cannot be moved.
fn rename_aside(path: &Path) -> Option<PathBuf> {
    if !path.exists() {
        return None;
    }
    let aside = aside_path(path);
    std::fs::rename(path, &aside).ok().map(|()| aside)
}

/// Best-effort removal of renamed-aside leftovers under dir
/// (a still-locked one stays for the next helper run).
fn cleanup_asides(dir: &Path) -> usize {
    let mut removed = 0;
    if let Ok(entries) = std::fs::read_dir(dir) {
        for entry in entries.flatten() {
            let path = entry.path();
            if is_aside(&path) {
                let ok = if path.is_dir() {
                    std::fs::remove_dir_all(&path).is_ok()
                } else {
                    std::fs::remove_file(&path).is_ok()
                };
                if ok {
                    removed += 1;
                }
            } else if path.is_dir() {
                removed += cleanup_asides(&path);
            }
        }
    }
    removed
}

/// Copy src over dst, renaming a locked dst aside first when
/// a plain overwrite fails (running exe, AV scan, another
/// instance). On failure after the rename, the aside copy is
/// moved back when dst is still missing, so a failed restore
/// never leaves the install without its exe.
fn copy_file_replace(src: &Path, dst: &Path) -> std::io::Result<()> {
    if let Some(parent) = dst.parent() {
        std::fs::create_dir_all(parent)?;
    }
    match std::fs::copy(src, dst) {
        Ok(_) => Ok(()),
        Err(first) => {
            let Some(aside) = rename_aside(dst) else {
                return Err(first);
            };
            match std::fs::copy(src, dst) {
                Ok(_) => Ok(()),
                Err(e) => {
                    if !dst.exists() {
                        let _ = std::fs::rename(&aside, dst);
                    }
                    Err(e)
                }
            }
        }
    }
}

fn copy_tree(src: &Path, dst: &Path) -> std::io::Result<()> {
    std::fs::create_dir_all(dst)?;
    for entry in std::fs::read_dir(src)? {
        let entry = entry?;
        if is_aside(&entry.path()) {
            continue; // renamed-aside leftovers are not payload
        }
        let to = dst.join(entry.file_name());
        if entry.file_type()?.is_dir() {
            copy_tree(&entry.path(), &to)?;
        } else {
            copy_file_replace(&entry.path(), &to)?;
        }
    }
    Ok(())
}

/// Mirror src over dst (robocopy /MIR semantics): copy
/// everything, then delete dst entries src does not have, so
/// a rollback cannot leave new-build files behind. Locked
/// extras are renamed aside instead of failing the restore.
/// Refuses root/empty destinations.
fn mirror_tree(src: &Path, dst: &Path) -> std::io::Result<()> {
    if dst.as_os_str().is_empty() || dst.parent().is_none() || src == dst {
        return Err(std::io::Error::new(
            std::io::ErrorKind::InvalidInput,
            "unsafe mirror destination",
        ));
    }
    copy_tree(src, dst)?;
    for entry in std::fs::read_dir(dst)? {
        let entry = entry?;
        let path = entry.path();
        if is_aside(&path) {
            let _ = if path.is_dir() {
                std::fs::remove_dir_all(&path)
            } else {
                std::fs::remove_file(&path)
            };
            continue;
        }
        if !src.join(entry.file_name()).exists() {
            let removed = if entry.file_type()?.is_dir() {
                std::fs::remove_dir_all(&path)
            } else {
                std::fs::remove_file(&path)
            };
            if removed.is_err() {
                // Locked extra: rename aside; cleanup retries
                // deletion, and it is out of the payload's way.
                let _ = rename_aside(&path);
            }
        }
    }
    Ok(())
}

/// Payload proof evidence for an install folder: SHA-256
/// over every payload file's relative path, size, and
/// content hash, plus totals. version.txt, the uninstaller,
/// and renamed-aside files are excluded — version.txt is
/// the build stamp, checked separately, and proof must
/// never rest on its timestamp alone.
#[derive(Debug, PartialEq)]
struct PayloadManifest {
    hash: String,
    total_size: u64,
    files: usize,
    exe_size: u64,
    exe_hash: String,
}

fn file_sha256(path: &Path) -> Option<String> {
    let mut f = std::fs::File::open(path).ok()?;
    let mut hasher = Sha256::new();
    let mut buf = [0u8; 64 * 1024];
    loop {
        let n = f.read(&mut buf).ok()?;
        if n == 0 {
            break;
        }
        hasher.update(&buf[..n]);
    }
    Some(format!("{:x}", hasher.finalize()))
}

fn payload_manifest(dir: &Path, exe_name: &str) -> PayloadManifest {
    fn collect(
        base: &Path,
        dir: &Path,
        out: &mut Vec<PathBuf>,
    ) {
        if let Ok(entries) = std::fs::read_dir(dir) {
            for entry in entries.flatten() {
                let path = entry.path();
                if is_aside(&path) {
                    continue;
                }
                if path.is_dir() {
                    collect(base, &path, out);
                } else {
                    let rel = path
                        .strip_prefix(base)
                        .unwrap_or(&path)
                        .to_string_lossy()
                        .replace('\\', "/");
                    if rel == "version.txt" || rel == "Uninstall.exe" {
                        continue;
                    }
                    out.push(path);
                }
            }
        }
    }
    let mut files = Vec::new();
    collect(dir, dir, &mut files);
    files.sort();
    let mut hasher = Sha256::new();
    let mut total_size = 0u64;
    let mut exe_size = 0u64;
    let mut exe_hash = String::new();
    for path in &files {
        let rel = path
            .strip_prefix(dir)
            .unwrap_or(path)
            .to_string_lossy()
            .replace('\\', "/");
        let size = std::fs::metadata(path).map(|m| m.len()).unwrap_or(0);
        let hash = file_sha256(path)
            .unwrap_or_else(|| "unreadable".to_string());
        hasher.update(rel.as_bytes());
        hasher.update(size.to_le_bytes());
        hasher.update(hash.as_bytes());
        total_size += size;
        if path.file_name().map(|n| n == exe_name).unwrap_or(false)
            && path.parent() == Some(dir)
        {
            exe_size = size;
            exe_hash = hash;
        }
    }
    PayloadManifest {
        hash: format!("{:x}", hasher.finalize()),
        total_size,
        files: files.len(),
        exe_size,
        exe_hash,
    }
}

/// Landed proof (pure). The old rule required version.txt to
/// change, so a same-version reinstall whose stamp was
/// byte-identical (same asset, or a rebuild inside the
/// stamp's minute) read as failure: backup restored, failure
/// counted, auto-blocked after two — the proof loop. Now:
/// installer success + exe present/non-empty + version match
/// + the payload was actually rewritten, proven by the exe
/// having been renamed aside before the installer ran (a
/// present exe afterwards was written by it, even when its
/// hash is identical) or by the payload hash/size changing.
/// A changed stamp/timestamp alone proves nothing.
fn proof_landed(
    installer_success: bool,
    exe_present: bool,
    exe_size: u64,
    version_matches: bool,
    renamed_aside_exe: bool,
    old: &PayloadManifest,
    new: &PayloadManifest,
) -> bool {
    installer_success
        && exe_present
        && exe_size > 0
        && version_matches
        && (renamed_aside_exe
            || old.hash != new.hash
            || old.total_size != new.total_size)
}

/// Record landed/failed for the app, atomically (tmp +
/// rename). No outcome file = helper never reported, which
/// the app does not count as a failure.
fn write_outcome_to(path: &Path, text: &str) -> bool {
    if let Some(parent) = path.parent() {
        let _ = std::fs::create_dir_all(parent);
    }
    let tmp = path.with_extension(format!(
        "tmp-{}",
        std::process::id()
    ));
    if std::fs::write(&tmp, format!("{text}\n")).is_ok()
        && std::fs::rename(&tmp, path).is_ok()
    {
        return true;
    }
    let _ = std::fs::remove_file(&tmp);
    std::fs::write(path, format!("{text}\n")).is_ok()
}

fn write_outcome(job: &Job, text: &str) {
    if let Some(path) = &job.outcome_marker {
        if !write_outcome_to(Path::new(path), text) {
            log(job, "outcome marker write failed");
        }
    }
}

fn spawn_hidden(program: &str, args: &[String], detached: bool) -> std::io::Result<u32> {
    let mut cmd = std::process::Command::new(program);
    cmd.args(args)
        .stdin(std::process::Stdio::null())
        .stdout(std::process::Stdio::null())
        .stderr(std::process::Stdio::null());
    #[cfg(windows)]
    {
        use std::os::windows::process::CommandExt;
        // CREATE_NO_WINDOW, plus DETACHED_PROCESS for relaunch.
        cmd.creation_flags(if detached {
            0x0800_0000 | 0x0000_0008
        } else {
            0x0800_0000
        });
    }
    #[cfg(not(windows))]
    let _ = detached;
    Ok(cmd.spawn()?.id())
}

fn relaunch(job: &Job) {
    match spawn_hidden(&job.exe, &[], true) {
        Ok(pid) => spawn_log(
            job,
            pid,
            &job.exe,
            &[],
            "CREATE_NO_WINDOW|DETACHED_PROCESS(0x08000008)",
            "update-helper-relaunch",
        ),
        Err(e) => log(job, &format!(
            "defender-relevant: relaunch failed: {e} [{}]",
            classify(e.raw_os_error().unwrap_or(-1)))),
    }
}

fn restore_backup(job: &Job, install_dir: &Path, backup: &Path) {
    if backup.join("filenamer_ai_flutter.exe").exists() {
        match mirror_tree(backup, install_dir) {
            Ok(()) => log(job, "backup restored"),
            Err(e) => log(job, &format!("restore copy failed: {e}")),
        }
    } else {
        log(job, "no backup exe, nothing restored");
    }
}

fn main() {
    let Some(job_path) = std::env::args().nth(1) else {
        return;
    };
    let Ok(text) = std::fs::read_to_string(&job_path) else {
        return;
    };
    let Ok(job) = serde_json::from_str::<Job>(&text) else {
        return;
    };
    {
        let log_path = job.log.clone();
        std::panic::set_hook(Box::new(move |info| {
            let msg = info.payload().downcast_ref::<&str>()
                .map(|s| s.to_string())
                .or_else(|| info.payload()
                    .downcast_ref::<String>().cloned())
                .unwrap_or_else(|| "unknown panic".into());
            if let Ok(mut f) = std::fs::OpenOptions::new()
                .create(true).append(true).open(&log_path)
            {
                let _ = writeln!(f, "{} helper: panic: {msg} \
                    (helper pid={})",
                    chrono::Local::now()
                        .format("%Y-%m-%dT%H:%M:%S%.3f"),
                    std::process::id());
            }
        }));
    }
    log(
        &job,
        &format!(
            "start app=FileNamerAI pid={} exe=fna_update_helper.exe \
             args={} mode={} parent_pid={} \
             flags=CREATE_NO_WINDOW|DETACHED_PROCESS(0x08000008) \
             parent_context=update-helper",
            std::process::id(),
            Path::new(&job_path)
                .file_name()
                .map(|n| n.to_string_lossy().into_owned())
                .unwrap_or_default(),
            job.mode,
            job.pid,
        ),
    );
    wait_pid(job.pid);
    std::thread::sleep(std::time::Duration::from_secs(1));
    let install_dir = PathBuf::from(&job.install_dir);
    let backup = PathBuf::from(&job.backup_dir);
    if job.mode == "rollback" {
        restore_backup(&job, &install_dir, &backup);
        let cleaned = cleanup_asides(&install_dir);
        if cleaned > 0 {
            log(&job, &format!("cleaned {cleaned} renamed-aside file(s)"));
        }
        relaunch(&job);
        log(
            &job,
            &format!(
                "exit app=FileNamerAI pid={} exe=fna_update_helper.exe \
                 code=0 parent_context=update-helper-rollback",
                std::process::id()
            ),
        );
        let _ = std::fs::remove_file(&job_path);
        return;
    }
    // update
    let exe_name = Path::new(&job.exe)
        .file_name()
        .map(|n| n.to_string_lossy().into_owned())
        .unwrap_or_else(|| "filenamer_ai_flutter.exe".to_string());
    let cleaned = cleanup_asides(&install_dir);
    if cleaned > 0 {
        log(&job, &format!("cleaned {cleaned} renamed-aside file(s)"));
    }
    let old_mark =
        std::fs::read_to_string(install_dir.join("version.txt")).unwrap_or_default();
    let old_manifest = payload_manifest(&install_dir, &exe_name);
    log(
        &job,
        &format!(
            "proof before old_mark={:?} payload_sha256={} \
             payload_size={} payload_files={} exe_size={} \
             exe_sha256={}",
            old_mark.trim(),
            &old_manifest.hash[..16.min(old_manifest.hash.len())],
            old_manifest.total_size,
            old_manifest.files,
            old_manifest.exe_size,
            &old_manifest.exe_hash[..16.min(old_manifest.exe_hash.len())],
        ),
    );
    let _ = std::fs::remove_dir_all(&backup);
    if let Err(e) = copy_tree(&install_dir, &backup) {
        // No complete backup, no install: proceeding would
        // leave nothing to roll back to. This is a real
        // failure, recorded as such; the old build relaunches.
        log(&job, &format!("backup copy failed: {e}; install aborted"));
        write_outcome(&job, "failed reason=backup");
        if let Some(p) = &job.pending_marker {
            let _ = std::fs::remove_file(p);
        }
        relaunch(&job);
        let _ = std::fs::remove_file(&job_path);
        return;
    }
    log(&job, "backup copied");
    // Rename the exe and build stamp aside before the
    // installer runs: a locked exe (another instance, AV
    // scan) can be renamed when it cannot be overwritten,
    // so the installer can write the new one — and a present
    // exe/stamp afterwards was written by the installer,
    // which is proof even when hash and stamp are identical
    // to the old build's (same-version reinstall).
    let renamed_exe = rename_aside(Path::new(&job.exe));
    let renamed_mark = rename_aside(&install_dir.join("version.txt"));
    log(
        &job,
        &format!(
            "renamed aside exe={} version_txt={}",
            renamed_exe.is_some(),
            renamed_mark.is_some()
        ),
    );
    let installer = job.installer.clone().unwrap_or_default();
    // NSIS silent install; /D= must be last (NSIS takes the
    // rest of the command line, spaces included).
    let mut cmd = std::process::Command::new(&installer);
    cmd.arg("/S").arg(format!("/D={}", job.install_dir));
    #[cfg(windows)]
    {
        use std::os::windows::process::CommandExt;
        cmd.creation_flags(0x0800_0000); // CREATE_NO_WINDOW
    }
    cmd.stdin(std::process::Stdio::null())
        .stdout(std::process::Stdio::piped())
        .stderr(std::process::Stdio::piped());
    let installer_args = vec![
        "/S".to_string(),
        format!("/D={}", job.install_dir),
    ];
    let started = std::time::Instant::now();
    let status = match cmd.spawn() {
        Ok(child) => {
            spawn_log(
                &job,
                child.id(),
                &installer,
                &installer_args,
                "CREATE_NO_WINDOW(0x08000000)",
                "update-helper-installer",
            );
            let pid = child.id();
            let out = child.wait_with_output();
            if let Ok(out) = &out {
                log(
                    &job,
                    &format!(
                        "spawn exit app=FileNamerAI pid={pid} \
                         exe={} code={:?} ms={} \
                         parent_context=update-helper-installer",
                        Path::new(&installer)
                            .file_name()
                            .map(|n| n.to_string_lossy().into_owned())
                            .unwrap_or_default(),
                        out.status.code(),
                        started.elapsed().as_millis(),
                    ),
                );
            }
            out
        }
        Err(e) => Err(e),
    };
    let mut landed = false;
    let mut fail_reason = "proof";
    match &status {
        Ok(out) => {
            log(
                &job,
                &format!("installer exit={:?} code={:?}", out.status, out.status.code()),
            );
            let new_mark = std::fs::read_to_string(install_dir.join("version.txt"))
                .unwrap_or_default();
            let new_ver = new_mark.split_whitespace().next().unwrap_or("");
            let new_manifest = payload_manifest(&install_dir, &exe_name);
            let exe_present = Path::new(&job.exe).exists();
            log(
                &job,
                &format!(
                    "proof old_mark={:?} new_mark={:?} \
                     payload_sha256={}->{} payload_size={}->{} \
                     payload_files={}->{} exe_size={}->{} \
                     exe_sha256={} renamed_aside_exe={}",
                    old_mark.trim(),
                    new_mark.trim(),
                    &old_manifest.hash[..16.min(old_manifest.hash.len())],
                    &new_manifest.hash[..16.min(new_manifest.hash.len())],
                    old_manifest.total_size,
                    new_manifest.total_size,
                    old_manifest.files,
                    new_manifest.files,
                    old_manifest.exe_size,
                    new_manifest.exe_size,
                    &new_manifest.exe_hash
                        [..16.min(new_manifest.exe_hash.len())],
                    renamed_exe.is_some(),
                ),
            );
            if out.status.success() && !exe_present {
                log(&job, "defender-relevant: installer finished \
                          but the app exe is missing \
                          (quarantine-suspected)");
            }
            if !out.status.success() {
                fail_reason = "installer-exit";
            }
            landed = proof_landed(
                out.status.success(),
                exe_present,
                new_manifest.exe_size,
                Some(new_ver) == job.expected_version.as_deref(),
                renamed_exe.is_some(),
                &old_manifest,
                &new_manifest,
            );
        }
        Err(e) => {
            fail_reason = "installer-spawn";
            log(&job, &format!("installer spawn failed: {e}"));
        }
    }
    if landed {
        // Verified success: promote, record, and never
        // restore the backup over the new build.
        if let (Some(p), Some(m)) = (&job.pending_marker, &job.installed_marker) {
            let _ = std::fs::rename(p, m);
        }
        write_outcome(&job, "landed");
        let _ = std::fs::remove_file(&installer);
        let cleaned = cleanup_asides(&install_dir);
        log(
            &job,
            &format!(
                "landed, marker promoted, backup kept for \
                 first-launch proof, cleaned {cleaned} \
                 renamed-aside file(s)"
            ),
        );
    } else {
        if let Some(p) = &job.pending_marker {
            let _ = std::fs::remove_file(p);
        }
        write_outcome(&job, &format!("failed reason={fail_reason}"));
        restore_backup(&job, &install_dir, &backup);
        let cleaned = cleanup_asides(&install_dir);
        if cleaned > 0 {
            log(&job, &format!("cleaned {cleaned} renamed-aside file(s)"));
        }
    }
    relaunch(&job);
    log(
        &job,
        &format!(
            "exit app=FileNamerAI pid={} exe=fna_update_helper.exe \
             code=0 landed={landed} parent_context=update-helper-update",
            std::process::id()
        ),
    );
    let _ = std::fs::remove_file(&job_path);
}

#[cfg(test)]
mod tests {
    use super::*;

    fn temp_dir(tag: &str) -> PathBuf {
        let dir = std::env::temp_dir().join(format!(
            "fna-helper-test-{tag}-{}",
            std::process::id()
        ));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).unwrap();
        dir
    }

    #[test]
    fn mirror_copies_and_deletes_extras() {
        let root = temp_dir("mirror");
        let src = root.join("src");
        let dst = root.join("dst");
        std::fs::create_dir_all(src.join("data")).unwrap();
        std::fs::create_dir_all(&dst).unwrap();
        std::fs::write(src.join("filenamer_ai_flutter.exe"), b"new").unwrap();
        std::fs::write(src.join("data/app.so"), b"so").unwrap();
        std::fs::write(dst.join("stale.dll"), b"old").unwrap();
        mirror_tree(&src, &dst).unwrap();
        assert_eq!(
            std::fs::read(dst.join("filenamer_ai_flutter.exe")).unwrap(),
            b"new"
        );
        assert!(dst.join("data/app.so").exists());
        assert!(!dst.join("stale.dll").exists());
        let _ = std::fs::remove_dir_all(&root);
    }

    #[test]
    fn mirror_refuses_root() {
        assert!(mirror_tree(Path::new("/tmp"), Path::new("/")).is_err());
    }
    fn manifest(hash: &str, total: u64) -> PayloadManifest {
        PayloadManifest {
            hash: hash.to_string(),
            total_size: total,
            files: 3,
            exe_size: 100,
            exe_hash: "exe".to_string(),
        }
    }

    #[test]
    fn proof_same_stamp_reinstall_lands() {
        // The proof loop: old_mark == new_mark and identical
        // payload (same asset reinstalled) must land when the
        // exe was renamed aside and rewritten — not restore
        // the backup and count a failure.
        let old = manifest("aaa", 1000);
        let new = manifest("aaa", 1000);
        assert!(proof_landed(true, true, 100, true, true, &old, &new));
    }

    #[test]
    fn proof_payload_change_lands_without_rename() {
        // Rename-aside failed (exe locked even for rename)
        // but hash/size prove the payload was replaced.
        let old = manifest("aaa", 1000);
        assert!(proof_landed(
            true, true, 100, true, false, &old,
            &manifest("bbb", 1000)
        ));
        assert!(proof_landed(
            true, true, 100, true, false, &old,
            &manifest("aaa", 1001)
        ));
    }

    #[test]
    fn proof_stamp_alone_never_lands() {
        // Nothing renamed, payload identical: a changed
        // version.txt timestamp is not proof the payload
        // landed (locked files, stamp rewritten anyway).
        let old = manifest("aaa", 1000);
        let new = manifest("aaa", 1000);
        assert!(!proof_landed(true, true, 100, true, false, &old, &new));
    }

    #[test]
    fn proof_requires_success_exe_and_version() {
        let old = manifest("aaa", 1000);
        let new = manifest("bbb", 1001);
        assert!(!proof_landed(false, true, 100, true, true, &old, &new));
        assert!(!proof_landed(true, false, 0, true, true, &old, &new));
        assert!(!proof_landed(true, true, 0, true, true, &old, &new));
        assert!(!proof_landed(true, true, 100, false, true, &old, &new));
    }

    #[test]
    fn manifest_hashes_payload_not_stamp_or_asides() {
        let root = temp_dir("manifest");
        std::fs::create_dir_all(root.join("data")).unwrap();
        std::fs::write(root.join("filenamer_ai_flutter.exe"), b"exe-v1").unwrap();
        std::fs::write(root.join("data/app.so"), b"dart-v1").unwrap();
        std::fs::write(root.join("version.txt"), b"1.4.13 stamp-a").unwrap();
        std::fs::write(root.join("Uninstall.exe"), b"uninst").unwrap();
        let a = payload_manifest(&root, "filenamer_ai_flutter.exe");
        assert_eq!(a.files, 2);
        assert_eq!(a.exe_size, 6);
        // Stamp-only change: manifest unchanged.
        std::fs::write(root.join("version.txt"), b"1.4.13 stamp-b").unwrap();
        assert_eq!(payload_manifest(&root, "filenamer_ai_flutter.exe"), a);
        // Same-size content change: hash moves, size does not.
        std::fs::write(root.join("data/app.so"), b"dart-v2").unwrap();
        let b = payload_manifest(&root, "filenamer_ai_flutter.exe");
        assert_ne!(b.hash, a.hash);
        assert_eq!(b.total_size, a.total_size);
        // Renamed-aside leftovers are not payload.
        std::fs::write(
            root.join("filenamer_ai_flutter.exe.update-old-1"),
            b"exe-v1",
        )
        .unwrap();
        assert_eq!(payload_manifest(&root, "filenamer_ai_flutter.exe"), b);
        let _ = std::fs::remove_dir_all(&root);
    }

    #[test]
    fn replace_renames_aside_when_overwrite_fails() {
        // A directory where the exe belongs makes a plain
        // copy fail the way a locked exe does; the replace
        // must rename it aside and land the new file.
        let root = temp_dir("replace");
        let src = root.join("new.exe");
        let dst = root.join("filenamer_ai_flutter.exe");
        std::fs::write(&src, b"new").unwrap();
        std::fs::create_dir_all(&dst).unwrap();
        std::fs::write(dst.join("locked"), b"x").unwrap();
        copy_file_replace(&src, &dst).unwrap();
        assert_eq!(std::fs::read(&dst).unwrap(), b"new");
        assert!(std::fs::read_dir(&root).unwrap().flatten().any(|e| {
            is_aside(&e.path()) && e.path().is_dir()
        }));
        assert_eq!(cleanup_asides(&root), 1);
        let _ = std::fs::remove_dir_all(&root);
    }

    #[test]
    fn copy_tree_skips_asides() {
        let root = temp_dir("copy-aside");
        let src = root.join("src");
        let dst = root.join("dst");
        std::fs::create_dir_all(&src).unwrap();
        std::fs::write(src.join("filenamer_ai_flutter.exe"), b"new").unwrap();
        std::fs::write(src.join("filenamer_ai_flutter.exe.update-old-9"), b"old")
            .unwrap();
        copy_tree(&src, &dst).unwrap();
        assert!(dst.join("filenamer_ai_flutter.exe").exists());
        assert!(!dst.join("filenamer_ai_flutter.exe.update-old-9").exists());
        let _ = std::fs::remove_dir_all(&root);
    }

    #[test]
    fn outcome_marker_written_atomically() {
        let root = temp_dir("outcome");
        let path = root.join("outcome.txt");
        assert!(write_outcome_to(&path, "failed reason=proof"));
        assert_eq!(
            std::fs::read_to_string(&path).unwrap().trim(),
            "failed reason=proof"
        );
        assert!(write_outcome_to(&path, "landed"));
        assert_eq!(std::fs::read_to_string(&path).unwrap().trim(), "landed");
        let _ = std::fs::remove_dir_all(&root);
    }

}