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

use std::io::Write;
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

fn copy_tree(src: &Path, dst: &Path) -> std::io::Result<()> {
    std::fs::create_dir_all(dst)?;
    for entry in std::fs::read_dir(src)? {
        let entry = entry?;
        let to = dst.join(entry.file_name());
        if entry.file_type()?.is_dir() {
            copy_tree(&entry.path(), &to)?;
        } else {
            std::fs::copy(entry.path(), &to)?;
        }
    }
    Ok(())
}

/// Mirror src over dst (robocopy /MIR semantics): copy
/// everything, then delete dst entries src does not have, so
/// a rollback cannot leave new-build files behind. Refuses
/// root/empty destinations.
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
        if !src.join(entry.file_name()).exists() {
            if entry.file_type()?.is_dir() {
                std::fs::remove_dir_all(entry.path())?;
            } else {
                std::fs::remove_file(entry.path())?;
            }
        }
    }
    Ok(())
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
    let old_mark =
        std::fs::read_to_string(install_dir.join("version.txt")).unwrap_or_default();
    let _ = std::fs::remove_dir_all(&backup);
    match copy_tree(&install_dir, &backup) {
        Ok(()) => log(&job, "backup copied"),
        Err(e) => log(&job, &format!("backup copy failed: {e}")),
    }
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
    match &status {
        Ok(out) => {
            log(
                &job,
                &format!("installer exit={:?} code={:?}", out.status, out.status.code()),
            );
            let new_mark = std::fs::read_to_string(install_dir.join("version.txt"))
                .unwrap_or_default();
            let new_ver = new_mark.split_whitespace().next().unwrap_or("");
            log(
                &job,
                &format!(
                    "proof old_mark={:?} new_mark={:?}",
                    old_mark.trim(),
                    new_mark.trim()
                ),
            );
            if out.status.success() && !Path::new(&job.exe).exists() {
                log(&job, "defender-relevant: installer finished \
                          but the app exe is missing \
                          (quarantine-suspected)");
            }
            landed = out.status.success()
                && Path::new(&job.exe).exists()
                && Some(new_ver) == job.expected_version.as_deref()
                && (old_mark.trim().is_empty()
                    || new_mark.trim() != old_mark.trim());
        }
        Err(e) => log(&job, &format!("installer spawn failed: {e}")),
    }
    if landed {
        if let (Some(p), Some(m)) = (&job.pending_marker, &job.installed_marker) {
            let _ = std::fs::rename(p, m);
        }
        let _ = std::fs::remove_file(&installer);
        log(&job, "landed, marker promoted");
    } else {
        if let Some(p) = &job.pending_marker {
            let _ = std::fs::remove_file(p);
        }
        restore_backup(&job, &install_dir, &backup);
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
}
