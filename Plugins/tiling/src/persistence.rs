//! Layout persistence (`tiling.json` v1), restore claim matching, pure-Rust SHA-256,
//! and atomic owner-only (`0600`) async file storage.

use std::collections::{BTreeMap, HashMap, HashSet};
use std::hash::Hash;
use std::io;
use std::os::unix::fs::PermissionsExt;
use std::path::Path;
use std::sync::atomic::{AtomicU64, Ordering};

use serde::de::{self, Deserializer};
use serde::ser::Serializer;
use serde::{Deserialize, Serialize};
use tokio::io::AsyncWriteExt;

use crate::geometry::Frame;
use crate::settings::is_valid_workspace_name;
use crate::tree::TilingTree;

pub const STATE_VERSION: i64 = 1;
pub const STATE_FILE_NAME: &str = "tiling.json";

static TMP_SEQ: AtomicU64 = AtomicU64::new(0);

// ---------------------------------------------------------------------------
// Pure-Rust zero-unsafe FIPS 180-4 SHA-256
// ---------------------------------------------------------------------------

const SHA256_K: [u32; 64] = [
    0x428a2f98, 0x71374491, 0xb5c0fbcf, 0xe9b5dba5, 0x3956c25b, 0x59f111f1, 0x923f82a4, 0xab1c5ed5,
    0xd807aa98, 0x12835b01, 0x243185be, 0x550c7dc3, 0x72be5d74, 0x80deb1fe, 0x9bdc06a7, 0xc19bf174,
    0xe49b69c1, 0xefbe4786, 0x0fc19dc6, 0x240ca1cc, 0x2de92c6f, 0x4a7484aa, 0x5cb0a9dc, 0x76f988da,
    0x983e5152, 0xa831c66d, 0xb00327c8, 0xbf597fc7, 0xc6e00bf3, 0xd5a79147, 0x06ca6351, 0x14292967,
    0x27b70a85, 0x2e1b2138, 0x4d2c6dfc, 0x53380d13, 0x650a7354, 0x766a0abb, 0x81c2c92e, 0x92722c85,
    0xa2bfe8a1, 0xa81a664b, 0xc24b8b70, 0xc76c51a3, 0xd192e819, 0xd6990624, 0xf40e3585, 0x106aa070,
    0x19a4c116, 0x1e376c08, 0x2748774c, 0x34b0bcb5, 0x391c0cb3, 0x4ed8aa4a, 0x5b9cca4f, 0x682e6ff3,
    0x748f82ee, 0x78a5636f, 0x84c87814, 0x8cc70208, 0x90befffa, 0xa4506ceb, 0xbef9a3f7, 0xc67178f2,
];

fn sha256(data: &[u8]) -> [u8; 32] {
    let mut h: [u32; 8] = [
        0x6a09e667, 0xbb67ae85, 0x3c6ef372, 0xa54ff53a, 0x510e527f, 0x9b05688c, 0x1f83d9ab,
        0x5be0cd19,
    ];
    let bit_len = (data.len() as u64).wrapping_mul(8);
    let mut padded = Vec::with_capacity(data.len() + 72);
    padded.extend_from_slice(data);
    padded.push(0x80);
    while (padded.len() % 64) != 56 {
        padded.push(0);
    }
    padded.extend_from_slice(&bit_len.to_be_bytes());

    for chunk in padded.as_chunks::<64>().0 {
        let mut w = [0u32; 64];
        for (slot, word_bytes) in w.iter_mut().take(16).zip(chunk.as_chunks::<4>().0) {
            *slot = u32::from_be_bytes(*word_bytes);
        }
        for i in 16..64 {
            let s0 = w[i - 15].rotate_right(7) ^ w[i - 15].rotate_right(18) ^ (w[i - 15] >> 3);
            let s1 = w[i - 2].rotate_right(17) ^ w[i - 2].rotate_right(19) ^ (w[i - 2] >> 10);
            w[i] = w[i - 16]
                .wrapping_add(s0)
                .wrapping_add(w[i - 7])
                .wrapping_add(s1);
        }

        let [mut a, mut b, mut c, mut d, mut e, mut f, mut g, mut hh] = h;
        for i in 0..64 {
            let s1 = e.rotate_right(6) ^ e.rotate_right(11) ^ e.rotate_right(25);
            let ch = (e & f) ^ ((!e) & g);
            let temp1 = hh
                .wrapping_add(s1)
                .wrapping_add(ch)
                .wrapping_add(SHA256_K[i])
                .wrapping_add(w[i]);
            let s0 = a.rotate_right(2) ^ a.rotate_right(13) ^ a.rotate_right(22);
            let maj = (a & b) ^ (a & c) ^ (b & c);
            let temp2 = s0.wrapping_add(maj);

            hh = g;
            g = f;
            f = e;
            e = d.wrapping_add(temp1);
            d = c;
            c = b;
            b = a;
            a = temp1.wrapping_add(temp2);
        }

        h[0] = h[0].wrapping_add(a);
        h[1] = h[1].wrapping_add(b);
        h[2] = h[2].wrapping_add(c);
        h[3] = h[3].wrapping_add(d);
        h[4] = h[4].wrapping_add(e);
        h[5] = h[5].wrapping_add(f);
        h[6] = h[6].wrapping_add(g);
        h[7] = h[7].wrapping_add(hh);
    }

    let mut out = [0u8; 32];
    for (i, word) in h.iter().enumerate() {
        out[i * 4..(i + 1) * 4].copy_from_slice(&word.to_be_bytes());
    }
    out
}

/// First sixteen lowercase hexadecimal characters of the title's SHA-256.
pub fn title_hash(title: &str) -> String {
    const HEX: &[u8; 16] = b"0123456789abcdef";
    let digest = sha256(title.as_bytes());
    let mut out = String::with_capacity(16);
    for &byte in &digest[..8] {
        out.push(char::from(HEX[usize::from(byte >> 4)]));
        out.push(char::from(HEX[usize::from(byte & 0x0f)]));
    }
    out
}

// ---------------------------------------------------------------------------
// Persisted state types (tiling.json v1)
// ---------------------------------------------------------------------------

mod encoded_rect_opt {
    use super::*;

    pub fn serialize<S: Serializer>(
        value: &Option<Frame>,
        serializer: S,
    ) -> Result<S::Ok, S::Error> {
        match value {
            Some(rect) => [rect.x, rect.y, rect.width, rect.height].serialize(serializer),
            None => serializer.serialize_none(),
        }
    }

    pub fn deserialize<'de, D: Deserializer<'de>>(
        deserializer: D,
    ) -> Result<Option<Frame>, D::Error> {
        let opt = Option::<Vec<f64>>::deserialize(deserializer)?;
        let Some(values) = opt else {
            return Ok(None);
        };
        if values.len() != 4 || !values.iter().all(|v| v.is_finite()) {
            return Err(de::Error::custom("frame must be [x, y, width, height]"));
        }
        Ok(Some(Frame::new(values[0], values[1], values[2], values[3])))
    }
}

/// Stored window fingerprint: app bundle ID, window number, hashed title, and last frame.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct TilingWindowIdentity {
    pub bundle_id: String,
    #[serde(
        default,
        with = "encoded_rect_opt",
        skip_serializing_if = "Option::is_none"
    )]
    pub frame: Option<Frame>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub title_hash: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub window_number: Option<u32>,
}

/// One persisted workspace over window slot indices.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct TilingPersistedWorkspace {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub display: Option<String>,
    pub floating: Vec<usize>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub fullscreen: Option<usize>,
    pub name: String,
    pub tree: TilingTree<usize>,
}

/// Versioned layout state (`tiling.json` v1).
#[derive(Debug, Clone, PartialEq)]
pub struct TilingPersistedState {
    pub version: i64,
    pub focused_display: Option<String>,
    /// Display identity -> the workspace it showed.
    pub displays: BTreeMap<String, String>,
    pub workspaces: Vec<TilingPersistedWorkspace>,
    pub windows: Vec<TilingWindowIdentity>,
}

impl TilingPersistedState {
    pub fn new(
        focused_display: Option<String>,
        displays: BTreeMap<String, String>,
        workspaces: Vec<TilingPersistedWorkspace>,
        windows: Vec<TilingWindowIdentity>,
    ) -> Self {
        Self {
            version: STATE_VERSION,
            focused_display,
            displays,
            workspaces,
            windows,
        }
    }

    /// Why the state cannot be trusted; `None` when structurally well-formed.
    pub fn malformation(&self) -> Option<String> {
        if self.version != STATE_VERSION {
            return Some(format!("version {} is not {}", self.version, STATE_VERSION));
        }
        let known: HashSet<&str> = self.workspaces.iter().map(|w| w.name.as_str()).collect();
        let unique_shown: HashSet<&str> = self.displays.values().map(String::as_str).collect();
        if !self.displays.values().all(|ws| known.contains(ws.as_str()))
            || unique_shown.len() != self.displays.len()
            || self
                .focused_display
                .as_deref()
                .is_some_and(|d| !self.displays.contains_key(d))
        {
            return Some("display assignment".to_owned());
        }
        let mut seen_slots = HashSet::new();
        let mut seen_names = HashSet::new();
        for workspace in &self.workspaces {
            if !is_valid_workspace_name(&workspace.name)
                || !seen_names.insert(workspace.name.as_str())
            {
                return Some(format!("workspace name {}", workspace.name));
            }
            let tiled = workspace.tree.windows();
            for &slot in tiled.iter().chain(&workspace.floating) {
                if slot >= self.windows.len() || !seen_slots.insert(slot) {
                    return Some(format!("window {slot}"));
                }
            }
            if let Some(full) = workspace.fullscreen
                && !tiled.contains(&full)
            {
                return Some(format!("fullscreen window {full}"));
            }
        }
        None
    }

    pub fn decode(data: &[u8]) -> Result<Self, serde_json::Error> {
        serde_json::from_slice(data)
    }

    pub fn encode_pretty(&self) -> Result<Vec<u8>, serde_json::Error> {
        serde_json::to_vec_pretty(self)
    }

    pub fn encode_compact(&self) -> Result<Vec<u8>, serde_json::Error> {
        serde_json::to_vec(self)
    }
}

#[derive(Serialize)]
struct RawPersistedStateRef<'a> {
    displays: &'a BTreeMap<String, String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    focused_display: &'a Option<String>,
    version: i64,
    windows: &'a [TilingWindowIdentity],
    workspaces: &'a [TilingPersistedWorkspace],
}

#[derive(Deserialize)]
struct RawPersistedState {
    version: i64,
    #[serde(default)]
    focused_display: Option<String>,
    displays: BTreeMap<String, String>,
    workspaces: Vec<TilingPersistedWorkspace>,
    windows: Vec<TilingWindowIdentity>,
}

impl Serialize for TilingPersistedState {
    fn serialize<S: Serializer>(&self, serializer: S) -> Result<S::Ok, S::Error> {
        RawPersistedStateRef {
            displays: &self.displays,
            focused_display: &self.focused_display,
            version: self.version,
            windows: &self.windows,
            workspaces: &self.workspaces,
        }
        .serialize(serializer)
    }
}

impl<'de> Deserialize<'de> for TilingPersistedState {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        let raw = RawPersistedState::deserialize(deserializer)?;
        let state = TilingPersistedState {
            version: raw.version,
            focused_display: raw.focused_display,
            displays: raw.displays,
            workspaces: raw.workspaces,
            windows: raw.windows,
        };
        if let Some(problem) = state.malformation() {
            return Err(de::Error::custom(problem));
        }
        Ok(state)
    }
}

// ---------------------------------------------------------------------------
// Incremental restore claim tracker
// ---------------------------------------------------------------------------

/// Where a live window matched a stored slot.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct TilingRestoreMatch {
    pub workspace: String,
    pub floating: bool,
    pub fullscreen: bool,
}

/// Stored windows claimed by live ones as they arrive, projecting each open
/// workspace's stored tree over claimed windows.
#[derive(Debug, Clone)]
pub struct TilingRestore<ID: Clone + Eq + Hash> {
    state: TilingPersistedState,
    home: HashMap<usize, String>,
    floating: HashSet<usize>,
    fullscreen: HashMap<String, usize>,
    unclaimed: HashSet<usize>,
    claimed: HashMap<usize, ID>,
    slots: HashMap<ID, usize>,
    open: HashSet<String>,
}

impl<ID: Clone + Eq + Hash> TilingRestore<ID> {
    pub fn new(state: TilingPersistedState) -> Self {
        let open: HashSet<String> = state.workspaces.iter().map(|w| w.name.clone()).collect();
        let mut home = HashMap::new();
        let mut floating = HashSet::new();
        let mut fullscreen = HashMap::new();
        for workspace in &state.workspaces {
            for slot in workspace.tree.windows() {
                home.insert(slot, workspace.name.clone());
            }
            for &slot in &workspace.floating {
                home.insert(slot, workspace.name.clone());
                floating.insert(slot);
            }
            if let Some(full) = workspace.fullscreen {
                fullscreen.insert(workspace.name.clone(), full);
            }
        }
        let unclaimed: HashSet<usize> = home.keys().copied().collect();
        Self {
            state,
            home,
            floating,
            fullscreen,
            unclaimed,
            claimed: HashMap::new(),
            slots: HashMap::new(),
            open,
        }
    }

    pub fn pending(&self) -> usize {
        self.unclaimed.len()
    }

    pub fn is_open(&self, name: &str) -> bool {
        self.open.contains(name)
    }

    /// Claim the stored window matching `id` by window number, else title hash
    /// (nearest stored frame center breaking ties, then lowest slot index).
    pub fn claim<FNum, FTitle>(
        &mut self,
        id: ID,
        bundle_id: &str,
        mut window_number: FNum,
        mut title: FTitle,
        frame: Frame,
    ) -> Option<TilingRestoreMatch>
    where
        FNum: FnMut() -> Option<u32>,
        FTitle: FnMut() -> Option<String>,
    {
        if self.slots.contains_key(&id) {
            return None;
        }
        let mut candidates: Vec<usize> = self
            .unclaimed
            .iter()
            .copied()
            .filter(|&slot| self.state.windows[slot].bundle_id == bundle_id)
            .collect();
        candidates.sort_unstable();
        if candidates.is_empty() {
            return None;
        }

        let mut matched_slot: Option<usize> = None;
        if let Some(number) = window_number()
            && let Some(&by_number) = candidates
                .iter()
                .find(|&&slot| self.state.windows[slot].window_number == Some(number))
        {
            matched_slot = Some(by_number);
        } else if let Some(live_title) = title() {
            let hash = title_hash(&live_title);
            let center = frame.center();
            let distance = |slot: usize| -> f64 {
                match self.state.windows[slot].frame {
                    Some(stored) => (stored.mid_x() - center.x).hypot(stored.mid_y() - center.y),
                    None => f64::INFINITY,
                }
            };
            let mut best: Option<(usize, f64)> = None;
            for slot in candidates {
                if self.state.windows[slot].title_hash.as_deref() != Some(hash.as_str()) {
                    continue;
                }
                let dist = distance(slot);
                let replace = match best {
                    None => true,
                    Some((best_slot, best_dist)) => {
                        if dist != best_dist {
                            dist < best_dist
                        } else {
                            slot < best_slot
                        }
                    }
                };
                if replace {
                    best = Some((slot, dist));
                }
            }
            matched_slot = best.map(|(slot, _)| slot);
        }

        let slot = matched_slot?;
        let name = self.home.get(&slot)?.clone();
        self.unclaimed.remove(&slot);
        self.claimed.insert(slot, id.clone());
        self.slots.insert(id, slot);
        Some(TilingRestoreMatch {
            floating: self.floating.contains(&slot),
            fullscreen: self.fullscreen.get(&name).copied() == Some(slot),
            workspace: name,
        })
    }

    /// The stored tree of `name` projected over the windows claimed so far.
    pub fn projection(&self, name: &str) -> Option<(TilingTree<ID>, Vec<ID>, Option<ID>)> {
        if !self.open.contains(name) {
            return None;
        }
        let workspace = self.state.workspaces.iter().find(|w| w.name == name)?;
        let tree = workspace
            .tree
            .compact_map_windows(|slot| self.claimed.get(slot).cloned());
        let floating = workspace
            .floating
            .iter()
            .filter_map(|slot| self.claimed.get(slot).cloned())
            .collect();
        let fullscreen = workspace
            .fullscreen
            .and_then(|slot| self.claimed.get(&slot).cloned());
        Some((tree, floating, fullscreen))
    }

    pub fn identity(&self, id: &ID) -> Option<&TilingWindowIdentity> {
        let &slot = self.slots.get(id)?;
        self.state.windows.get(slot)
    }

    pub fn close(&mut self, name: &str) {
        self.open.remove(name);
    }

    pub fn forget(&mut self, id: &ID) {
        if let Some(slot) = self.slots.remove(id) {
            self.claimed.remove(&slot);
        }
    }
}

// ---------------------------------------------------------------------------
// Async atomic owner-only (0600) storage over tokio::fs
// ---------------------------------------------------------------------------

pub async fn prepare_directory(dir: &Path) -> io::Result<()> {
    tokio::fs::create_dir_all(dir)
        .await
        .map_err(|e| io::Error::new(e.kind(), format!("create_dir_all: {e}")))?;
    tokio::fs::set_permissions(dir, std::fs::Permissions::from_mode(0o700))
        .await
        .map_err(|e| io::Error::new(e.kind(), format!("chmod_dir: {e}")))?;
    Ok(())
}

pub async fn write_private_atomic(path: &Path, bytes: &[u8]) -> io::Result<()> {
    let parent = path
        .parent()
        .ok_or_else(|| io::Error::new(io::ErrorKind::InvalidInput, "path has no parent"))?;
    prepare_directory(parent).await?;
    let file_name = path
        .file_name()
        .and_then(|n| n.to_str())
        .unwrap_or(STATE_FILE_NAME);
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

pub async fn load_persisted(path: &Path) -> Result<Option<TilingPersistedState>, String> {
    let bytes = match tokio::fs::read(path).await {
        Ok(bytes) => bytes,
        Err(err) if err.kind() == io::ErrorKind::NotFound => return Ok(None),
        Err(err) => return Err(format!("read {}: {err}", path.display())),
    };
    TilingPersistedState::decode(&bytes)
        .map(Some)
        .map_err(|err| format!("decode {}: {err}", path.display()))
}

pub async fn save_persisted(path: &Path, state: &TilingPersistedState) -> Result<(), String> {
    let encoded = state
        .encode_pretty()
        .map_err(|err| format!("encode {}: {err}", path.display()))?;
    write_private_atomic(path, &encoded)
        .await
        .map_err(|err| format!("write {}: {err}", path.display()))
}

pub async fn remove_persisted(path: &Path) -> Result<(), String> {
    match tokio::fs::remove_file(path).await {
        Ok(()) => Ok(()),
        Err(err) if err.kind() == io::ErrorKind::NotFound => Ok(()),
        Err(err) => Err(format!("remove {}: {err}", path.display())),
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::geometry::WindowFocusDirection;
    use crate::settings::{TilingLayoutKind, TilingOrientation};
    use crate::tree::{Container, Node};

    fn htree(windows: &[&str]) -> TilingTree<String> {
        let mut t = TilingTree::new(TilingLayoutKind::Tiles, TilingOrientation::Horizontal);
        for w in windows {
            t.insert((*w).to_owned(), None);
        }
        t
    }

    fn identity(
        bundle: &str,
        number: Option<u32>,
        title: Option<&str>,
        frame: Option<Frame>,
    ) -> TilingWindowIdentity {
        TilingWindowIdentity {
            bundle_id: bundle.to_owned(),
            window_number: number,
            title_hash: title.map(title_hash),
            frame,
        }
    }

    fn sample() -> TilingPersistedState {
        let mut split = htree(&["0", "1", "2"]);
        split.join(&"1".to_owned(), WindowFocusDirection::Right);
        let mut displays = BTreeMap::new();
        displays.insert("MAIN".to_owned(), "1".to_owned());
        displays.insert("SIDE".to_owned(), "web".to_owned());
        TilingPersistedState::new(
            Some("MAIN".to_owned()),
            displays,
            vec![
                TilingPersistedWorkspace {
                    name: "1".to_owned(),
                    display: Some("MAIN".to_owned()),
                    tree: split.compact_map_windows(|s| s.parse::<usize>().ok()),
                    floating: vec![3],
                    fullscreen: Some(0),
                },
                TilingPersistedWorkspace {
                    name: "web".to_owned(),
                    display: Some("SIDE".to_owned()),
                    tree: TilingTree::window(4),
                    floating: Vec::new(),
                    fullscreen: None,
                },
            ],
            vec![
                identity(
                    "com.example.App",
                    Some(10),
                    Some("Alpha"),
                    Some(Frame::new(0.0, 0.0, 500.0, 600.0)),
                ),
                identity("com.example.App", Some(11), Some("Beta"), None),
                identity("com.example.App", Some(12), None, None),
                identity("com.example.Tool", None, Some("Palette"), None),
                identity("com.example.Browser", Some(40), Some("Docs"), None),
            ],
        )
    }

    #[test]
    fn sha256_matches_standard_fips_vectors() {
        assert_eq!(title_hash(""), "e3b0c44298fc1c14");
        assert_eq!(title_hash("abc"), "ba7816bf8f01cfea");
        let hash = title_hash("Inbox - Mail");
        assert_eq!(hash.len(), 16);
        assert_eq!(hash, title_hash("Inbox - Mail"));
        assert_ne!(hash, title_hash("Inbox - Mail "));
        assert!(hash.chars().all(|c| c.is_ascii_hexdigit()));
        assert!(!hash.contains("Inbox"));
    }

    #[test]
    fn file_is_versioned_json_with_snake_case_keys() {
        let state = sample();
        let data = state.encode_pretty().unwrap();
        let json: serde_json::Value = serde_json::from_slice(&data).unwrap();
        assert_eq!(json["version"], 1);
        assert_eq!(json["focused_display"], "MAIN");
        assert_eq!(json["displays"]["MAIN"], "1");
        assert_eq!(json["displays"]["SIDE"], "web");
        assert_eq!(json["workspaces"][0]["name"], "1");
        assert_eq!(json["workspaces"][0]["display"], "MAIN");
        assert_eq!(json["workspaces"][0]["floating"], serde_json::json!([3]));
        assert_eq!(json["workspaces"][0]["fullscreen"], 0);
        let root = &json["workspaces"][0]["tree"];
        assert_eq!(root["layout"], "tiles");
        assert_eq!(root["orientation"], "horizontal");
        assert_eq!(root["weights"], serde_json::json!([1.0, 1.0]));
        assert_eq!(root["children"][0]["window"], 0);
        assert_eq!(root["children"][1]["orientation"], "vertical");
        assert_eq!(
            json["workspaces"][1]["tree"]["children"],
            serde_json::json!([{"window": 4}])
        );
        let win0 = &json["windows"][0];
        assert_eq!(win0["bundle_id"], "com.example.App");
        assert_eq!(win0["window_number"], 10);
        assert_eq!(win0["title_hash"], title_hash("Alpha"));
        assert_eq!(win0["frame"], serde_json::json!([0.0, 0.0, 500.0, 600.0]));
        assert!(json["windows"][2].get("title_hash").is_none());
        assert!(json["windows"][3].get("window_number").is_none());
        assert_eq!(TilingPersistedState::decode(&data).unwrap(), state);
    }

    #[test]
    fn malformed_files_are_rejected() {
        let state = sample();
        let mut future: serde_json::Value =
            serde_json::from_slice(&state.encode_pretty().unwrap()).unwrap();
        future["version"] = serde_json::json!(2);
        assert!(TilingPersistedState::decode(&serde_json::to_vec(&future).unwrap()).is_err());

        let mut dangling = sample();
        dangling.workspaces[1].tree = TilingTree::window(9);
        assert!(TilingPersistedState::decode(&dangling.encode_pretty().unwrap()).is_err());

        let mut twice = sample();
        twice.workspaces[1].tree = TilingTree::window(0);
        assert!(TilingPersistedState::decode(&twice.encode_pretty().unwrap()).is_err());

        let mut negative = sample();
        negative.workspaces[1].tree = TilingTree::from_root(Container {
            layout: TilingLayoutKind::Tiles,
            orientation: TilingOrientation::Vertical,
            children: vec![Node::Window(4)],
            weights: vec![-1.0],
        });
        assert!(TilingPersistedState::decode(&negative.encode_pretty().unwrap()).is_err());

        let mut unnamed = sample();
        unnamed.workspaces[1].name = "two words".to_owned();
        assert!(TilingPersistedState::decode(&unnamed.encode_pretty().unwrap()).is_err());

        assert!(TilingPersistedState::decode(b"{").is_err());
    }

    #[tokio::test]
    async fn store_writes_private_file_and_ignores_garbage() {
        let seq = TMP_SEQ.fetch_add(1, Ordering::Relaxed);
        let dir = std::env::temp_dir().join(format!(
            "flash-tiling-persist-test-{}-{seq}",
            std::process::id()
        ));
        let path = dir.join(STATE_FILE_NAME);
        let state = sample();

        assert_eq!(load_persisted(&path).await.unwrap(), None);
        save_persisted(&path, &state).await.unwrap();
        assert_eq!(load_persisted(&path).await.unwrap(), Some(state));

        let mode = tokio::fs::metadata(&path)
            .await
            .unwrap()
            .permissions()
            .mode()
            & 0o777;
        assert_eq!(mode, 0o600);

        tokio::fs::write(&path, b"not json").await.unwrap();
        assert!(load_persisted(&path).await.is_err());

        remove_persisted(&path).await.unwrap();
        assert!(!tokio::fs::try_exists(&path).await.unwrap());
        remove_persisted(&path).await.unwrap();

        let _ = tokio::fs::remove_dir_all(&dir).await;
    }

    #[test]
    fn windows_match_by_number_then_title_then_nearest_frame() {
        let mut restore = TilingRestore::<String>::new(sample());
        assert_eq!(restore.pending(), 5);
        assert_eq!(
            restore.claim(
                "other".to_owned(),
                "com.example.Other",
                || Some(10),
                || Some("Alpha".to_owned()),
                Frame::ZERO,
            ),
            None
        );

        let mut title_reads = 0usize;
        assert_eq!(
            restore.claim(
                "a".to_owned(),
                "com.example.App",
                || Some(10),
                || {
                    title_reads += 1;
                    Some("Changed since".to_owned())
                },
                Frame::ZERO,
            ),
            Some(TilingRestoreMatch {
                workspace: "1".to_owned(),
                floating: false,
                fullscreen: true,
            })
        );
        assert_eq!(title_reads, 0);

        assert_eq!(
            restore.claim(
                "b".to_owned(),
                "com.example.App",
                || Some(77),
                || Some("Beta".to_owned()),
                Frame::ZERO,
            ),
            Some(TilingRestoreMatch {
                workspace: "1".to_owned(),
                floating: false,
                fullscreen: false,
            })
        );
        assert_eq!(
            restore.claim(
                "x".to_owned(),
                "com.example.App",
                || Some(78),
                || Some("Alpha".to_owned()),
                Frame::ZERO,
            ),
            None
        );
        assert_eq!(
            restore.claim(
                "tool".to_owned(),
                "com.example.Tool",
                || None,
                || Some("Palette".to_owned()),
                Frame::ZERO,
            ),
            Some(TilingRestoreMatch {
                workspace: "1".to_owned(),
                floating: true,
                fullscreen: false,
            })
        );
        assert_eq!(
            restore.claim(
                "c".to_owned(),
                "com.example.App",
                || Some(79),
                || Some("Untitled".to_owned()),
                Frame::ZERO,
            ),
            None
        );
        assert_eq!(restore.pending(), 2);

        let proj1 = restore.projection("1").unwrap();
        assert_eq!(proj1.0.shape(), "h_tiles[a, b]");
        assert_eq!(proj1.1, vec!["tool"]);
        assert_eq!(proj1.2.as_deref(), Some("a"));
        assert_eq!(restore.projection("web").unwrap().0.shape(), "h_tiles[]");

        restore.forget(&"a".to_owned());
        let proj1 = restore.projection("1").unwrap();
        assert_eq!(proj1.0.shape(), "h_tiles[b]");
        assert_eq!(proj1.2, None);

        restore.close("1");
        assert!(restore.projection("1").is_none());
        assert_eq!(
            restore
                .claim(
                    "browser".to_owned(),
                    "com.example.Browser",
                    || Some(40),
                    || None,
                    Frame::ZERO,
                )
                .map(|m| m.workspace)
                .as_deref(),
            Some("web")
        );
    }

    #[test]
    fn equal_titles_prefer_the_nearest_stored_frame() {
        let t = htree(&["0", "1"]).compact_map_windows(|s| s.parse::<usize>().ok());
        let state = TilingPersistedState::new(
            None,
            BTreeMap::new(),
            vec![TilingPersistedWorkspace {
                name: "1".to_owned(),
                display: None,
                tree: t,
                floating: Vec::new(),
                fullscreen: None,
            }],
            vec![
                identity(
                    "com.example.App",
                    Some(1),
                    Some("zsh"),
                    Some(Frame::new(0.0, 0.0, 500.0, 600.0)),
                ),
                identity(
                    "com.example.App",
                    Some(2),
                    Some("zsh"),
                    Some(Frame::new(500.0, 0.0, 500.0, 600.0)),
                ),
            ],
        );
        let mut restore = TilingRestore::<String>::new(state);
        restore.claim(
            "right".to_owned(),
            "com.example.App",
            || Some(9),
            || Some("zsh".to_owned()),
            Frame::new(510.0, 10.0, 480.0, 580.0),
        );
        restore.claim(
            "left".to_owned(),
            "com.example.App",
            || Some(8),
            || Some("zsh".to_owned()),
            Frame::new(0.0, 0.0, 500.0, 600.0),
        );
        assert_eq!(
            restore.projection("1").unwrap().0.windows(),
            vec!["left", "right"]
        );
    }
}
