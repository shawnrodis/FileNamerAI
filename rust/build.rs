// Embed icon + VERSIONINFO into the Windows binaries (core
// DLL and update helper). An unsigned, versionless helper
// exe spawned silently is a Defender heuristic; a named,
// versioned one is ordinary updater behaviour. The .rc is
// generated so the icon path is absolute and the version
// always matches Cargo.toml.
fn main() {
    println!("cargo:rerun-if-changed=../assets/FileNamerAI3.ico");
    println!("cargo:rerun-if-changed=build.rs");
    if std::env::var("CARGO_CFG_TARGET_OS").as_deref() != Ok("windows") {
        return;
    }
    let version = std::env::var("CARGO_PKG_VERSION")
        .unwrap_or_else(|_| "0.0.0".into());
    let parts: Vec<&str> = version.split('.').collect();
    let (a, b, c) = (
        parts.first().copied().unwrap_or("0"),
        parts.get(1).copied().unwrap_or("0"),
        parts.get(2).copied().unwrap_or("0"),
    );
    let manifest = std::env::var("CARGO_MANIFEST_DIR").unwrap();
    let icon = std::path::Path::new(&manifest)
        .join("../assets/FileNamerAI3.ico");
    let icon = icon.to_string_lossy().replace('\\', "\\\\");
    let rc = format!(
        "1 ICON \"{icon}\"\n\n\
         1 VERSIONINFO\n\
         FILEVERSION {a},{b},{c},0\n\
         PRODUCTVERSION {a},{b},{c},0\n\
         FILEFLAGSMASK 0x3fL\nFILEFLAGS 0x0L\n\
         FILEOS 0x40004L\nFILETYPE 0x1L\nFILESUBTYPE 0x0L\n\
         BEGIN\n    BLOCK \"StringFileInfo\"\n    BEGIN\n        \
         BLOCK \"040904b0\"\n        BEGIN\n            \
         VALUE \"CompanyName\", \"Shawn Rodis\"\n            \
         VALUE \"FileDescription\", \"File Namer AI\"\n            \
         VALUE \"FileVersion\", \"{version}\"\n            \
         VALUE \"InternalName\", \"FileNamerAI\"\n            \
         VALUE \"LegalCopyright\", \"Copyright (c) Shawn Rodis\"\n            \
         VALUE \"ProductName\", \"File Namer AI\"\n            \
         VALUE \"ProductVersion\", \"{version}\"\n        \
         END\n    END\n    BLOCK \"VarFileInfo\"\n    BEGIN\n        \
         VALUE \"Translation\", 0x409, 1200\n    END\nEND\n"
    );
    let out = std::env::var("OUT_DIR").unwrap();
    let rc_path = std::path::Path::new(&out).join("app.rc");
    std::fs::write(&rc_path, rc).expect("write app.rc");
    // compile_for_everything: the cdylib needs it too, not
    // just the helper bin.
    embed_resource::compile_for_everything(&rc_path, embed_resource::NONE);
}
