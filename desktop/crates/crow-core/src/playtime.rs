//! Per-app playtime, launch count and last played (desktop counterpart of iOS `Playtime.swift`).
//! `<crow_dir>/playtime.json`; one session counts at most 24 h, like iOS.

use serde::{Deserialize, Serialize};
use std::collections::BTreeMap;
use std::path::Path;
use std::sync::Mutex;

pub const MAX_SESSION: u64 = 24 * 3600;
static LOCK: Mutex<()> = Mutex::new(());

#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub struct Playtime {
    pub seconds: u64,
    pub launches: u64,
    /// Unix seconds of the latest launch.
    pub last_played: u64,
}

type Db = BTreeMap<String, Playtime>;

pub fn load(dir: &Path) -> Db {
    std::fs::read(dir.join("playtime.json")).ok().and_then(|b| serde_json::from_slice(&b).ok()).unwrap_or_default()
}

fn update(dir: &Path, id: &str, f: impl FnOnce(&mut Playtime)) -> std::io::Result<()> {
    let _g = LOCK.lock().unwrap_or_else(|e| e.into_inner());
    let mut db = load(dir);
    f(db.entry(id.to_string()).or_default());
    std::fs::create_dir_all(dir)?;
    let tmp = dir.join("playtime.json.tmp");
    std::fs::write(&tmp, serde_json::to_vec_pretty(&db)?)?;
    std::fs::rename(tmp, dir.join("playtime.json"))
}

/// Counts a launch now, so a crash of Crow does not lose it.
pub fn launched(dir: &Path, id: &str, now_unix: u64) -> std::io::Result<()> {
    update(dir, id, |p| {
        p.launches += 1;
        p.last_played = now_unix;
    })
}

/// Adds a finished session (clamped to 24 h).
pub fn finished(dir: &Path, id: &str, secs: u64) -> std::io::Result<()> {
    update(dir, id, |p| p.seconds += secs.min(MAX_SESSION))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn counts_launches_and_clamps_sessions() {
        let d = tempfile::tempdir().unwrap();
        launched(d.path(), "a", 100).unwrap();
        launched(d.path(), "a", 200).unwrap();
        finished(d.path(), "a", 90).unwrap();
        finished(d.path(), "a", 10 * MAX_SESSION).unwrap();
        let p = &load(d.path())["a"];
        assert_eq!((p.launches, p.last_played, p.seconds), (2, 200, 90 + MAX_SESSION));
        assert!(load(d.path()).get("b").is_none());
    }
}
