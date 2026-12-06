//! Persistent location marks stored atomically with owner-only (`0600`)
//! permissions under `$FLASH_PLUGIN_DATA_DIR/marks.json`.

use std::collections::BTreeMap;
use std::fmt;
use std::io;
use std::os::unix::fs::PermissionsExt;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicU64, Ordering};

use serde::{Deserialize, Deserializer, Serialize};
use tokio::io::AsyncWriteExt;

static TMP_SEQ: AtomicU64 = AtomicU64::new(0);

/// One of the 36 mark slots: an ASCII letter or digit, lowercased.
#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord, Hash)]
pub struct MarkSlot(char);

impl MarkSlot {
    /// Parse exactly one ASCII letter or digit (`A` becomes `a`).
    pub fn parse(text: &str) -> Option<Self> {
        let bytes = text.as_bytes();
        if bytes.len() != 1 {
            return None;
        }
        match bytes[0] {
            b'a'..=b'z' | b'0'..=b'9' => Some(Self(bytes[0] as char)),
            b'A'..=b'Z' => Some(Self((bytes[0] + 32) as char)),
            _ => None,
        }
    }

    pub fn as_char(self) -> char {
        self.0
    }
}

impl fmt::Display for MarkSlot {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(f, "{}", self.0)
    }
}

fn deserialize_pid<'de, D>(deserializer: D) -> Result<i32, D::Error>
where
    D: Deserializer<'de>,
{
    Ok(Option::<i32>::deserialize(deserializer)?.unwrap_or(0))
}

/// Full location mark persisted under a slot: the app (`pid` for fast lookup
/// and `bundle_id` as the durable fallback), the exact window (`window_number`
/// and `window_title`), and optional in-app context (`tab_url`, `tmux_target`).
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct LocationMark {
    #[serde(default, deserialize_with = "deserialize_pid")]
    pub pid: i32,
    pub bundle_id: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub window_number: Option<u32>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub window_title: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub tab_url: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub tmux_target: Option<String>,
}

#[derive(Debug, Default, Serialize, Deserialize)]
struct PersistedState {
    entries: BTreeMap<String, LocationMark>,
}

/// Ensure the plugin's private data directory exists with `0700` permissions.
pub async fn prepare_directory(dir: &Path) -> io::Result<()> {
    tokio::fs::create_dir_all(dir)
        .await
        .map_err(|e| io::Error::new(e.kind(), format!("create_dir_all: {e}")))?;
    tokio::fs::set_permissions(dir, std::fs::Permissions::from_mode(0o700))
        .await
        .map_err(|e| io::Error::new(e.kind(), format!("chmod_dir: {e}")))?;
    Ok(())
}

/// Atomically write `bytes` to `path` via a sibling `0600` temp file + rename.
async fn write_private_atomic(path: &Path, bytes: &[u8]) -> io::Result<()> {
    let parent = path
        .parent()
        .ok_or_else(|| io::Error::new(io::ErrorKind::InvalidInput, "path has no parent"))?;
    prepare_directory(parent).await?;
    let file_name = path
        .file_name()
        .and_then(|n| n.to_str())
        .unwrap_or("marks.json");
    let pid = std::process::id();

    let (tmp_path, mut file) = loop {
        let seq = TMP_SEQ.fetch_add(1, Ordering::Relaxed);
        let candidate = parent.join(format!(".{file_name}.{pid}.{seq}.tmp"));
        match tokio::fs::OpenOptions::new()
            .write(true)
            .create_new(true)
            .mode(0o600)
            .open(&candidate)
            .await
        {
            Ok(file) => break (candidate, file),
            Err(err) if err.kind() == io::ErrorKind::AlreadyExists => continue,
            Err(err) => {
                return Err(io::Error::new(
                    err.kind(),
                    format!("open_tmp({}): {err}", candidate.display()),
                ));
            }
        }
    };

    let write_res: io::Result<()> = async {
        file.set_permissions(std::fs::Permissions::from_mode(0o600))
            .await
            .map_err(|e| io::Error::new(e.kind(), format!("fchmod_tmp: {e}")))?;
        file.write_all(bytes)
            .await
            .map_err(|e| io::Error::new(e.kind(), format!("write_tmp: {e}")))?;
        file.flush()
            .await
            .map_err(|e| io::Error::new(e.kind(), format!("flush_tmp: {e}")))?;
        Ok(())
    }
    .await;
    drop(file);

    if let Err(err) = write_res {
        let _ = tokio::fs::remove_file(&tmp_path).await;
        return Err(err);
    }

    if let Err(err) = tokio::fs::rename(&tmp_path, path).await {
        let _ = tokio::fs::remove_file(&tmp_path).await;
        return Err(io::Error::new(err.kind(), format!("rename_tmp: {err}")));
    }

    Ok(())
}

/// Write-first store for location marks backed by `<data_dir>/marks.json`.
pub struct MarkStore {
    data_dir: PathBuf,
    entries: BTreeMap<MarkSlot, LocationMark>,
}

impl MarkStore {
    pub fn new(data_dir: PathBuf) -> Self {
        Self {
            data_dir,
            entries: BTreeMap::new(),
        }
    }

    pub fn marks_path(&self) -> PathBuf {
        self.data_dir.join("marks.json")
    }

    pub fn len(&self) -> usize {
        self.entries.len()
    }

    pub fn is_empty(&self) -> bool {
        self.entries.is_empty()
    }

    pub fn get(&self, slot: MarkSlot) -> Option<&LocationMark> {
        self.entries.get(&slot)
    }

    /// Load marks from disk, discarding invalid slot keys and starting empty
    /// if the file does not exist or cannot be decoded.
    pub async fn load(&mut self) -> Result<(), String> {
        let path = self.marks_path();
        let bytes = match tokio::fs::read(&path).await {
            Ok(bytes) => bytes,
            Err(err) if err.kind() == io::ErrorKind::NotFound => {
                self.entries.clear();
                return Ok(());
            }
            Err(err) => {
                self.entries.clear();
                return Err(format!("read {}: {err}", path.display()));
            }
        };

        let state: PersistedState = match serde_json::from_slice(&bytes) {
            Ok(state) => state,
            Err(err) => {
                self.entries.clear();
                return Err(format!("decode {}: {err}", path.display()));
            }
        };

        let mut loaded = BTreeMap::new();
        for (key, entry) in state.entries {
            if let Some(slot) = MarkSlot::parse(&key) {
                loaded.insert(slot, entry);
            }
        }
        self.entries = loaded;
        Ok(())
    }

    /// Persist `mark` under `slot` first; only updates the in-memory map if
    /// the atomic write succeeds.
    pub async fn set(&mut self, slot: MarkSlot, mark: LocationMark) -> io::Result<()> {
        let mut next = self.entries.clone();
        next.insert(slot, mark);
        self.persist(&next).await?;
        self.entries = next;
        Ok(())
    }

    /// Update `pid` (and optionally `window_number`) while keeping the rest of
    /// the location mark, provided `slot` still holds `expected` and something
    /// actually changed.
    pub async fn rewrite_location(
        &mut self,
        slot: MarkSlot,
        expected: &LocationMark,
        pid: i32,
        window_number: Option<u32>,
    ) -> io::Result<bool> {
        if self.entries.get(&slot) != Some(expected) {
            return Ok(false);
        }
        let mut updated = expected.clone();
        updated.pid = pid;
        if let Some(window_number) = window_number.filter(|&n| n > 0) {
            updated.window_number = Some(window_number);
        }
        if updated == *expected {
            return Ok(false);
        }
        let mut next = self.entries.clone();
        next.insert(slot, updated);
        self.persist(&next).await?;
        self.entries = next;
        Ok(true)
    }

    async fn persist(&self, entries: &BTreeMap<MarkSlot, LocationMark>) -> io::Result<()> {
        let state = PersistedState {
            entries: entries
                .iter()
                .map(|(slot, mark)| (slot.to_string(), mark.clone()))
                .collect(),
        };
        let encoded = serde_json::to_vec(&state)
            .map_err(|err| io::Error::new(io::ErrorKind::InvalidData, err))?;
        write_private_atomic(&self.marks_path(), &encoded).await
    }
}
