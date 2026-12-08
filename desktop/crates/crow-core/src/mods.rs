//! Per-app mods (port of iOS `CrowMods`): a mod is a file in the app's mods folder; a disabled mod
//! carries a `.disabled` suffix. Zips are unpacked flat (only `.hmod`), never using archive paths.

use serde::{Deserialize, Serialize};
use std::fs;
use std::io::{Read, Write};
use std::path::{Path, PathBuf};

pub const DISABLED: &str = ".disabled";
const EXTS: [&str; 4] = ["hmod", "hnmod", "zip", "jar"];
const MAX_MOD: u64 = 512 * 1024 * 1024;

#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
pub struct Mod {
    /// File name without `.disabled`; this is the mod's identity.
    pub name: String,
    pub enabled: bool,
    pub size: u64,
}

/// A saved, named set of enabled mods (iOS `CrowModSetup`).
#[derive(Debug, Clone, PartialEq, Eq, Default, Serialize, Deserialize)]
pub struct ModSetup {
    pub id: String,
    pub name: String,
    pub mods: Vec<String>,
}

fn base(file: &str) -> &str {
    file.strip_suffix(DISABLED).unwrap_or(file)
}

fn ext_ok(name: &str) -> bool {
    Path::new(name).extension().and_then(|e| e.to_str()).is_some_and(|e| EXTS.contains(&e.to_ascii_lowercase().as_str()))
}

/// A bare file name that is safe to join onto the mods folder.
fn safe_name(name: &str) -> Result<&str, String> {
    let ok = !name.is_empty()
        && !name.starts_with('.')
        && !name.contains(['/', '\\', '\0', ':'])
        && Path::new(name).file_name().is_some_and(|f| f == name);
    if ok { Ok(name) } else { Err(format!("invalid mod name: {name}")) }
}

pub fn list(dir: &Path) -> Vec<Mod> {
    let mut v: Vec<Mod> = fs::read_dir(dir)
        .into_iter()
        .flatten()
        .flatten()
        .filter_map(|e| {
            let file = e.file_name().into_string().ok()?;
            let md = e.metadata().ok().filter(|m| m.is_file())?;
            if file.starts_with('.') || !ext_ok(base(&file)) {
                return None;
            }
            Some(Mod { name: base(&file).to_string(), enabled: base(&file) == file, size: md.len() })
        })
        .collect();
    v.sort_by_key(|m| m.name.to_lowercase());
    v
}

pub fn set_enabled(dir: &Path, name: &str, on: bool) -> Result<(), String> {
    let name = safe_name(name)?;
    let plain = dir.join(name);
    let off = dir.join(format!("{name}{DISABLED}"));
    let (from, to) = if on { (off, plain) } else { (plain, off) };
    if !from.is_file() {
        return Ok(());
    }
    if to.exists() {
        fs::remove_file(&to).map_err(|e| e.to_string())?;
    }
    fs::rename(&from, &to).map_err(|e| e.to_string())
}

/// Enables exactly `enabled` and disables the rest; stops at the first error.
pub fn apply_set(dir: &Path, enabled: &[String]) -> Result<(), String> {
    for m in list(dir) {
        let want = enabled.contains(&m.name);
        if m.enabled != want {
            set_enabled(dir, &m.name, want)?;
        }
    }
    Ok(())
}

pub fn enabled_set(dir: &Path) -> Vec<String> {
    list(dir).into_iter().filter(|m| m.enabled).map(|m| m.name).collect()
}

pub fn delete(dir: &Path, name: &str) -> Result<(), String> {
    let name = safe_name(name)?;
    for f in [name.to_string(), format!("{name}{DISABLED}")] {
        match fs::remove_file(dir.join(f)) {
            Ok(()) => {}
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => {}
            Err(e) => return Err(e.to_string()),
        }
    }
    Ok(())
}

/// Copies one mod file in (replacing the same name, enabled or not). Returns its name.
pub fn import_file(dir: &Path, src: &Path) -> Result<String, String> {
    let name = src.file_name().and_then(|n| n.to_str()).ok_or("bad file name")?.to_string();
    let name = base(&name).to_string();
    safe_name(&name)?;
    if !ext_ok(&name) || name.to_ascii_lowercase().ends_with(".zip") {
        return Err(format!("not a mod file: {name}"));
    }
    let bytes = fs::read(src).map_err(|e| e.to_string())?;
    write_mod(dir, &name, &bytes)?;
    Ok(name)
}

fn write_mod(dir: &Path, name: &str, bytes: &[u8]) -> Result<(), String> {
    fs::create_dir_all(dir).map_err(|e| e.to_string())?;
    let tmp = dir.join(format!(".{name}.part"));
    let mut f = fs::File::create(&tmp).map_err(|e| e.to_string())?;
    if let Err(e) = f.write_all(bytes) {
        let _ = fs::remove_file(&tmp);
        return Err(e.to_string());
    }
    drop(f);
    delete(dir, name)?; // only after the new bytes are safely on disk
    fs::rename(&tmp, dir.join(name)).map_err(|e| e.to_string())
}

/// Installs every `.hmod` in a zip flat into `dir` (archive paths never used, hidden/Mac metadata and
/// symlinks ignored). Everything is read before anything is written, so a damaged archive installs nothing.
pub fn import_zip(dir: &Path, zip_path: &Path) -> Result<Vec<String>, String> {
    let mut z = zip::ZipArchive::new(fs::File::open(zip_path).map_err(|e| e.to_string())?).map_err(|e| e.to_string())?;
    let mut found: Vec<(String, Vec<u8>)> = vec![];
    for i in 0..z.len() {
        let mut e = z.by_index(i).map_err(|e| e.to_string())?;
        let path = e.name().replace('\\', "/");
        let leaf = path.rsplit('/').next().unwrap_or("").to_string();
        let hidden = path.split('/').any(|s| s.starts_with('.') || s == "__MACOSX");
        let symlink = e.unix_mode().is_some_and(|m| m & 0o170000 == 0o120000);
        if e.is_dir() || hidden || symlink || !leaf.to_ascii_lowercase().ends_with(".hmod") || safe_name(&leaf).is_err() {
            continue;
        }
        if e.size() > MAX_MOD {
            return Err(format!("{leaf} is too large"));
        }
        let mut buf = Vec::with_capacity(e.size() as usize);
        e.by_ref().take(MAX_MOD + 1).read_to_end(&mut buf).map_err(|e| e.to_string())?;
        if buf.len() as u64 > MAX_MOD {
            return Err(format!("{leaf} is too large"));
        }
        found.push((leaf, buf));
    }
    if found.is_empty() {
        return Err("no .hmod files in that zip".into());
    }
    let mut names = vec![];
    for (n, b) in found {
        write_mod(dir, &n, &b)?;
        names.push(n);
    }
    Ok(names)
}

/// The mods folder: per-app `paths.<platform>` with `$HORIZON_HOME` honoured like saves.
pub fn root(template: &str) -> Option<PathBuf> {
    crate::manifest::resolve_root(template, None, std::env::var_os("HORIZON_HOME").as_deref())
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::io::Write as _;

    #[test]
    fn toggle_apply_delete() {
        let d = tempfile::tempdir().unwrap();
        for n in ["a.hmod", "b.hmod.disabled", "c.txt"] {
            fs::write(d.path().join(n), b"x").unwrap();
        }
        assert_eq!(list(d.path()).iter().map(|m| (m.name.as_str(), m.enabled)).collect::<Vec<_>>(), [("a.hmod", true), ("b.hmod", false)]);
        apply_set(d.path(), &["b.hmod".into()]).unwrap();
        assert_eq!(enabled_set(d.path()), ["b.hmod"]);
        delete(d.path(), "b.hmod").unwrap();
        assert!(set_enabled(d.path(), "../x", true).is_err());
        assert_eq!(list(d.path()).len(), 1);
    }

    #[test]
    fn zip_installs_flat_and_refuses_bad() {
        let d = tempfile::tempdir().unwrap();
        let zp = d.path().join("p.zip");
        let mut w = zip::ZipWriter::new(fs::File::create(&zp).unwrap());
        let o = zip::write::SimpleFileOptions::default();
        for n in ["pack/../../evil.hmod", "pack/ok.hmod", "__MACOSX/._ok.hmod", "readme.txt"] {
            w.start_file(n, o).unwrap();
            w.write_all(b"data").unwrap();
        }
        w.finish().unwrap();
        let mods = d.path().join("mods");
        let mut got = import_zip(&mods, &zp).unwrap();
        got.sort();
        assert_eq!(got, ["ok.hmod"]); // the ".." entry is skipped, so nothing escapes
        assert!(!d.path().join("evil.hmod").exists());
        let empty = d.path().join("e.zip");
        zip::ZipWriter::new(fs::File::create(&empty).unwrap()).finish().unwrap();
        assert!(import_zip(&mods, &empty).is_err());
    }
}
