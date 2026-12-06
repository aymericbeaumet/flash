//! Clipboard history plugin: retains copied text, HTML, images, and files with
//! atomic owner-only persistence, pins, `!clip` / `@clipboard` catalogs, and the
//! internal `clipboard.history.v1` service.

use std::collections::HashSet;
use std::io;
use std::os::unix::fs::PermissionsExt;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicU64, Ordering};

use flash_plugin::{
    Alert, BinaryValue, CallCtx, Context, DoctorCheckEntry, DoctorCheckReply, DoctorStatus, Event,
    HostClipboardParams, Item, ItemBuilder, ItemExt, PerformOutcome, PerformParams, Plugin,
    ServiceCallParams, ServiceCallReply, SubmitVariant, host_events,
};
use serde::{Deserialize, Serialize};
use tokio::io::AsyncWriteExt;
use tokio::sync::Mutex;

pub const PLUGIN_ID: &str = "clipboard";
pub const SOURCE_PINNED: &str = "clipboard.pinned";
pub const SOURCE_HISTORY: &str = "clipboard.history";
pub const EVENT_HISTORY_CHANGED: &str = "clipboard:history.changed";
pub const SERVICE_INTERFACE: &str = "clipboard.history.v1";
pub const SERVICE_INTERFACE_QUALIFIED: &str = "clipboard/clipboard.history.v1";

pub const DEFAULT_CAPACITY: usize = 1_000;
pub const MAX_CAPACITY: usize = 10_000;
pub const PAGE_LIMIT: usize = 100;
pub const PAGE_BYTES: usize = 3 * 1024 * 1024;
pub const HISTORY_ROW_LIMIT: usize = 1_000;
pub const TITLE_LIMIT: usize = 80;
pub const EXCERPT_LIMIT: usize = 120;
pub const MAX_TEXT_BYTES: usize = 128 * 1024;
pub const MAX_HTML_BYTES: usize = 64 * 1024;
pub const MAX_FILES: usize = 20;

const IMAGE_EXTENSIONS: [&str; 4] = ["png", "jpg", "gif", "webp"];

static TMP_SEQ: AtomicU64 = AtomicU64::new(0);

fn is_false(value: &bool) -> bool {
    !*value
}

/// 32 lowercase hexadecimal characters, the only valid clipboard entry ID.
pub fn is_entry_id(id: &str) -> bool {
    id.len() == 32
        && id
            .bytes()
            .all(|byte| byte.is_ascii_digit() || (b'a'..=b'f').contains(&byte))
}

/// 64 lowercase hexadecimal characters for stored image SHA-256 digests.
pub fn is_sha256_hex(hash: &str) -> bool {
    hash.len() == 64
        && hash
            .bytes()
            .all(|byte| byte.is_ascii_digit() || (b'a'..=b'f').contains(&byte))
}

/// File extension for a supported clipboard image MIME type.
pub fn image_ext(mime: &str) -> Option<&'static str> {
    match mime {
        "image/png" => Some("png"),
        "image/jpeg" => Some("jpg"),
        "image/gif" => Some("gif"),
        "image/webp" => Some("webp"),
        _ => None,
    }
}

/// Display format label for a supported clipboard image MIME type.
pub fn format_name(mime: &str) -> Option<&'static str> {
    match mime {
        "image/png" => Some("PNG"),
        "image/jpeg" => Some("JPEG"),
        "image/gif" => Some("GIF"),
        "image/webp" => Some("WebP"),
        _ => None,
    }
}

/// Error message displayed when pinning would leave no room for unpinned copies.
pub fn pins_full_message(capacity: usize) -> String {
    format!(
        "Pins may fill {} of the {} clipboard history entries: unpin one, or raise [plugins.clipboard] history_size",
        capacity.saturating_sub(1),
        capacity
    )
}

/// One persisted clipboard history entry in `history.json`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct StoredEntry {
    pub id: String,
    pub kind: String,
    pub text: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub html: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub mime: Option<String>,
    #[serde(default)]
    pub files: Vec<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub sha256: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub width: Option<i64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub height: Option<i64>,
    #[serde(default, skip_serializing_if = "is_false")]
    pub pinned: bool,
}

impl StoredEntry {
    /// Strict validation matching `ClipboardHistoryStore.valid`.
    pub fn is_valid(&self) -> bool {
        if !is_entry_id(&self.id)
            || self.text.len() > MAX_TEXT_BYTES
            || self
                .html
                .as_deref()
                .is_some_and(|h| h.is_empty() || h.len() > MAX_HTML_BYTES)
            || self.files.len() > MAX_FILES
            || self.files.iter().any(String::is_empty)
        {
            return false;
        }
        match (self.width, self.height) {
            (None, None) => {}
            (Some(width), Some(height)) => {
                if self.mime.is_none() || width <= 0 || height <= 0 {
                    return false;
                }
            }
            _ => return false,
        }
        if let Some(mime) = self.mime.as_deref() {
            if image_ext(mime).is_none() || !self.sha256.as_deref().is_some_and(is_sha256_hex) {
                return false;
            }
        } else if self.sha256.is_some() {
            return false;
        }
        match self.kind.as_str() {
            "text" => {
                !self.text.is_empty()
                    && self.html.is_none()
                    && self.mime.is_none()
                    && self.files.is_empty()
            }
            "image" => self.mime.is_some() && self.html.is_none() && self.files.is_empty(),
            "html" => self.html.is_some() && self.mime.is_none() && self.files.is_empty(),
            "files" => !self.files.is_empty() && self.html.is_none(),
            _ => false,
        }
    }

    /// Payload equality used for deduplication (ignores `id`, `width`, `height`, `pinned`).
    pub fn same_payload(&self, other: &Self) -> bool {
        self.kind == other.kind
            && self.text == other.text
            && self.html == other.html
            && self.files == other.files
            && self.sha256 == other.sha256
    }

    /// One-line modal preview matching `ClipboardHistoryStore.StoredEntry.preview`.
    pub fn preview(&self) -> String {
        if self.kind == "image" && self.text.trim().is_empty() {
            return match self.mime.as_deref() {
                Some("image/png") => "PNG image".to_owned(),
                Some("image/jpeg") => "JPEG image".to_owned(),
                Some("image/gif") => "GIF image".to_owned(),
                Some("image/webp") => "WebP image".to_owned(),
                _ => "Image".to_owned(),
            };
        }
        if self.kind == "files" && self.text.trim().is_empty() {
            if self.files.len() == 1 {
                return short_preview(&self.files[0]);
            }
            return format!("{} files", self.files.len());
        }
        if self.kind == "html" && self.text.trim().is_empty() {
            return "Formatted text".to_owned();
        }
        short_preview(&self.text)
    }

    /// Encode this entry as a paginated modal row.
    pub fn to_modal_entry(&self) -> ClipboardModalEntry {
        ClipboardModalEntry {
            id: self.id.clone(),
            kind: self.kind.clone(),
            preview: self.preview(),
            value: self.text.clone(),
            html: self.html.clone(),
            mime: self.mime.clone(),
            files: self.files.clone(),
            pinned: self.pinned,
        }
    }

    /// Flashlight row title matching `ClipboardFlashlight.title(for:)`.
    pub fn title(&self) -> String {
        match self.kind.as_str() {
            "image" => {
                let mut words = vec!["Image".to_owned()];
                if let (Some(width), Some(height)) = (self.width, self.height) {
                    words.push(format!("{width}×{height}"));
                }
                if let Some(format) = self.mime.as_deref().and_then(format_name) {
                    words.push(format.to_owned());
                }
                words.join(" ")
            }
            "files" => {
                let Some(first_path) = self.files.first() else {
                    return "Files".to_owned();
                };
                let first = last_path_component(first_path);
                if self.files.len() == 1 {
                    first.to_owned()
                } else {
                    format!("{first} and {} more", self.files.len() - 1)
                }
            }
            _ => {
                let line = first_line(&self.text);
                if !line.is_empty() {
                    line
                } else if self.kind == "html" {
                    "Formatted text".to_owned()
                } else {
                    "Text".to_owned()
                }
            }
        }
    }

    /// Searchable subtitle excerpt matching `ClipboardFlashlight.excerpt(for:)`.
    pub fn excerpt(&self) -> String {
        match self.kind.as_str() {
            "files" => excerpt_text(&self.files.join(" ")),
            "image" => excerpt_text(&self.text),
            _ => {
                let line = first_line(&self.text);
                let shown = line.strip_suffix('…').unwrap_or(&line);
                let start =
                    collapse_whitespace(take_chars(&self.text, (TITLE_LIMIT + EXCERPT_LIMIT) * 4));
                match start.strip_prefix(shown) {
                    Some(rest) => excerpt_text(rest),
                    None => excerpt_text(&start),
                }
            }
        }
    }

    /// Build a published catalog `Item` for `clipboard.pinned` or `clipboard.history`.
    pub fn to_catalog_item(&self, order: u32) -> Item {
        let (source, toggle_target) = if self.pinned {
            (SOURCE_PINNED, SOURCE_HISTORY)
        } else {
            (SOURCE_HISTORY, SOURCE_PINNED)
        };
        ItemBuilder::new(&self.id, self.title())
            .source(source)
            .subtitle(self.excerpt())
            .order(order)
            .payload(&self.id)
            .finishes_command(true)
            .kind("clipboard_entry")
            .metadata("toggle_pin_target_source", toggle_target)
            .build()
    }
}

/// Paginated row returned by `clipboard.history.v1` `page`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ClipboardModalEntry {
    pub id: String,
    pub kind: String,
    pub preview: String,
    pub value: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub html: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub mime: Option<String>,
    #[serde(default)]
    pub files: Vec<String>,
    #[serde(default, skip_serializing_if = "is_false")]
    pub pinned: bool,
}

/// Page envelope returned by `clipboard.history.v1` `page`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ClipboardHistoryPage {
    pub entries: Vec<ClipboardModalEntry>,
    pub total: usize,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub next_offset: Option<usize>,
}

/// Result of pinning or unpinning an entry.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum PinResult {
    Changed,
    Unchanged,
    Missing,
    Full(usize),
    Failed,
}

fn is_newline(c: char) -> bool {
    matches!(
        c,
        '\n' | '\r' | '\u{000B}' | '\u{000C}' | '\u{0085}' | '\u{2028}' | '\u{2029}'
    )
}

fn take_chars(text: &str, max_chars: usize) -> &str {
    match text.char_indices().nth(max_chars) {
        Some((idx, _)) => &text[..idx],
        None => text,
    }
}

fn collapse_whitespace(text: &str) -> String {
    text.split_whitespace().collect::<Vec<_>>().join(" ")
}

fn last_path_component(path: &str) -> &str {
    Path::new(path)
        .file_name()
        .and_then(|name| name.to_str())
        .unwrap_or(path)
}

/// First non-empty line collapsed and truncated to 80 characters with `…`.
pub fn short_preview(value: &str) -> String {
    let line = value
        .split(is_newline)
        .find(|segment| !segment.is_empty())
        .unwrap_or("");
    let collapsed = collapse_whitespace(line);
    if collapsed.chars().count() <= 80 {
        return collapsed;
    }
    let mut out: String = collapsed.chars().take(79).collect();
    out.push('…');
    out
}

/// First non-blank line collapsed and truncated to `TITLE_LIMIT` characters with `…`.
pub fn first_line(text: &str) -> String {
    let prefix = take_chars(text, TITLE_LIMIT * 8);
    for line in prefix.split(is_newline) {
        let collapsed = collapse_whitespace(line);
        if collapsed.is_empty() {
            continue;
        }
        if collapsed.chars().count() <= TITLE_LIMIT {
            return collapsed;
        }
        let mut out: String = collapsed.chars().take(TITLE_LIMIT - 1).collect();
        out.push('…');
        return out;
    }
    String::new()
}

/// Leading text collapsed and truncated to `EXCERPT_LIMIT` characters.
pub fn excerpt_text(text: &str) -> String {
    let prefix = take_chars(text, EXCERPT_LIMIT * 4);
    let collapsed = collapse_whitespace(prefix);
    collapsed.chars().take(EXCERPT_LIMIT).collect()
}

/// Pinned entries newest-first, then unpinned entries newest-first.
pub fn display_order(entries: &[StoredEntry]) -> Vec<StoredEntry> {
    let mut ordered = Vec::with_capacity(entries.len());
    ordered.extend(entries.iter().filter(|entry| entry.pinned).cloned());
    ordered.extend(entries.iter().filter(|entry| !entry.pinned).cloned());
    ordered
}

/// Retain every pinned entry plus up to `max(1, capacity - pinned_count)` newest unpinned entries.
pub fn retained(entries: Vec<StoredEntry>, capacity: usize) -> Vec<StoredEntry> {
    let pinned_count = entries.iter().filter(|entry| entry.pinned).count();
    let mut room = capacity.saturating_sub(pinned_count).max(1);
    entries
        .into_iter()
        .filter(|entry| {
            if entry.pinned {
                return true;
            }
            if room > 0 {
                room -= 1;
                true
            } else {
                false
            }
        })
        .collect()
}

fn clamp_capacity(raw: Option<i64>) -> usize {
    match raw {
        Some(value) => value.clamp(1, MAX_CAPACITY as i64) as usize,
        None => DEFAULT_CAPACITY,
    }
}

async fn prepare_directory(dir: &Path) -> io::Result<()> {
    tokio::fs::create_dir_all(dir)
        .await
        .map_err(|e| io::Error::new(e.kind(), format!("create_dir_all: {e}")))?;
    tokio::fs::set_permissions(dir, std::fs::Permissions::from_mode(0o700))
        .await
        .map_err(|e| io::Error::new(e.kind(), format!("chmod_dir: {e}")))?;
    Ok(())
}

async fn write_private_atomic(path: &Path, bytes: &[u8]) -> io::Result<()> {
    let parent = path
        .parent()
        .ok_or_else(|| io::Error::new(io::ErrorKind::InvalidInput, "path has no parent"))?;
    prepare_directory(parent).await?;
    let file_name = path
        .file_name()
        .and_then(|n| n.to_str())
        .unwrap_or("history.json");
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

async fn remove_images(data_dir: &Path, id: &str) {
    if !is_entry_id(id) {
        return;
    }
    let images_dir = data_dir.join("images");
    for ext in IMAGE_EXTENSIONS {
        let _ = tokio::fs::remove_file(images_dir.join(format!("{id}.{ext}"))).await;
    }
}

async fn remove_orphaned_images(
    data_dir: &Path,
    kept_entries: &[StoredEntry],
    preserve_id: Option<&str>,
) {
    let images_dir = data_dir.join("images");
    let Ok(mut dir) = tokio::fs::read_dir(&images_dir).await else {
        return;
    };

    let retained_files: HashSet<(String, &'static str)> = kept_entries
        .iter()
        .filter_map(|entry| {
            let ext = entry.mime.as_deref().and_then(image_ext)?;
            Some((entry.id.clone(), ext))
        })
        .collect();

    while let Ok(Some(item)) = dir.next_entry().await {
        let file_name = item.file_name();
        let Some(name) = file_name.to_str() else {
            continue;
        };
        let Some((stem, ext)) = name.split_once('.') else {
            continue;
        };
        let Some(&matched_ext) = IMAGE_EXTENSIONS.iter().find(|&&e| e == ext) else {
            continue;
        };
        if !is_entry_id(stem) {
            continue;
        }
        if preserve_id == Some(stem) {
            continue;
        }
        if !retained_files.contains(&(stem.to_owned(), matched_ext)) {
            let _ = tokio::fs::remove_file(item.path()).await;
        }
    }
}

/// Serialized persistent clipboard history store.
pub struct ClipboardStore {
    data_dir: PathBuf,
    entries: Vec<StoredEntry>,
    capacity: usize,
}

impl ClipboardStore {
    pub fn new(data_dir: PathBuf, capacity: usize) -> Self {
        Self {
            data_dir,
            entries: Vec::new(),
            capacity: capacity.clamp(1, MAX_CAPACITY),
        }
    }

    pub fn history_path(&self) -> PathBuf {
        self.data_dir.join("history.json")
    }

    pub fn entries(&self) -> &[StoredEntry] {
        &self.entries
    }

    pub fn capacity(&self) -> usize {
        self.capacity
    }

    pub fn counts(&self) -> (usize, usize, usize) {
        let pinned = self.entries.iter().filter(|e| e.pinned).count();
        (self.entries.len(), pinned, self.capacity)
    }

    pub fn entry(&self, id: &str) -> Option<StoredEntry> {
        if !is_entry_id(id) {
            return None;
        }
        self.entries.iter().find(|e| e.id == id).cloned()
    }

    /// Load `history.json`, drop invalid entries, trim to capacity, clean up
    /// orphaned images, and persist back if the list changed.
    pub async fn load(&mut self, preserve_id: Option<&str>) {
        if prepare_directory(&self.data_dir).await.is_err() {
            return;
        }
        let history_path = self.history_path();
        let raw = match tokio::fs::read(&history_path).await {
            Ok(bytes) => bytes,
            Err(err) if err.kind() == io::ErrorKind::NotFound => {
                remove_orphaned_images(&self.data_dir, &[], preserve_id).await;
                return;
            }
            Err(_) => return,
        };
        let Ok(decoded) = serde_json::from_slice::<Vec<StoredEntry>>(&raw) else {
            return;
        };

        let valid: Vec<StoredEntry> = decoded
            .iter()
            .filter(|entry| entry.is_valid())
            .cloned()
            .collect();
        let next = retained(valid, self.capacity);
        let changed = next != decoded;
        self.entries = next;
        if changed {
            let _ = self.persist(&self.entries).await;
        }
        remove_orphaned_images(&self.data_dir, &self.entries, preserve_id).await;
    }

    /// Record a newly captured entry at index 0, deduplicating against any
    /// prior entry with the same payload (preserving its `id` and `pinned`).
    pub async fn record(&mut self, incoming: StoredEntry) -> bool {
        let incoming_id = incoming.id.clone();
        if !incoming.is_valid() {
            if is_entry_id(&incoming_id) && !self.entries.iter().any(|e| e.id == incoming_id) {
                remove_images(&self.data_dir, &incoming_id).await;
            }
            return false;
        }

        let prior = self
            .entries
            .iter()
            .find(|entry| entry.same_payload(&incoming))
            .cloned();
        let mut next: Vec<StoredEntry> = self
            .entries
            .iter()
            .filter(|entry| !entry.same_payload(&incoming) && entry.id != incoming_id)
            .cloned()
            .collect();
        next.insert(0, prior.clone().unwrap_or(incoming));
        next = retained(next, self.capacity);

        if !self.persist(&next).await {
            if !self.entries.iter().any(|e| e.id == incoming_id) {
                remove_images(&self.data_dir, &incoming_id).await;
            }
            return false;
        }

        let retained_ids: HashSet<String> = next.iter().map(|entry| entry.id.clone()).collect();
        let removed_ids: Vec<String> = self
            .entries
            .iter()
            .filter(|entry| !retained_ids.contains(&entry.id))
            .map(|entry| entry.id.clone())
            .collect();
        self.entries = next;

        if let Some(ref existing) = prior
            && existing.id != incoming_id
        {
            remove_images(&self.data_dir, &incoming_id).await;
        } else if !retained_ids.contains(&incoming_id) {
            remove_images(&self.data_dir, &incoming_id).await;
        }
        for id in removed_ids {
            remove_images(&self.data_dir, &id).await;
        }
        true
    }

    /// Move an existing entry to index 0 (preserving its `id`, `pinned`, and image).
    pub async fn touch(&mut self, id: &str) -> bool {
        if !is_entry_id(id) {
            return false;
        }
        let Some(index) = self.entries.iter().position(|entry| entry.id == id) else {
            return false;
        };
        if index == 0 {
            return false;
        }
        let mut next = self.entries.clone();
        let moved = next.remove(index);
        next.insert(0, moved);
        if !self.persist(&next).await {
            return false;
        }
        self.entries = next;
        true
    }

    /// Delete an entry by ID and clean up its image files.
    pub async fn delete(&mut self, id: &str) -> bool {
        if !is_entry_id(id) || !self.entries.iter().any(|entry| entry.id == id) {
            return false;
        }
        let next: Vec<StoredEntry> = self
            .entries
            .iter()
            .filter(|entry| entry.id != id)
            .cloned()
            .collect();
        if !self.persist(&next).await {
            return false;
        }
        self.entries = next;
        remove_images(&self.data_dir, id).await;
        true
    }

    /// Delete every entry (or every unpinned entry when `keep_pinned` is true)
    /// and clean up staged image files for removed rows.
    pub async fn clear(&mut self, keep_pinned: bool) -> bool {
        let next: Vec<StoredEntry> = if keep_pinned {
            self.entries
                .iter()
                .filter(|entry| entry.pinned)
                .cloned()
                .collect()
        } else {
            Vec::new()
        };
        if next.len() == self.entries.len() {
            return true;
        }
        if !self.persist(&next).await {
            return false;
        }
        let retained_ids: HashSet<String> = next.iter().map(|entry| entry.id.clone()).collect();
        let removed_ids: Vec<String> = self
            .entries
            .iter()
            .filter(|entry| !retained_ids.contains(&entry.id))
            .map(|entry| entry.id.clone())
            .collect();
        self.entries = next;
        for id in removed_ids {
            remove_images(&self.data_dir, &id).await;
        }
        true
    }

    /// Pin or unpin an entry while preserving at least one unpinned slot.
    pub async fn set_pinned(&mut self, id: &str, pinned: bool) -> PinResult {
        if !is_entry_id(id) {
            return PinResult::Missing;
        }
        let Some(index) = self.entries.iter().position(|entry| entry.id == id) else {
            return PinResult::Missing;
        };
        if self.entries[index].pinned == pinned {
            return PinResult::Unchanged;
        }
        if pinned && self.entries.iter().filter(|e| e.pinned).count() + 1 >= self.capacity {
            return PinResult::Full(self.capacity);
        }
        let mut next = self.entries.clone();
        next[index].pinned = pinned;
        next = retained(next, self.capacity);
        if !self.persist(&next).await {
            return PinResult::Failed;
        }
        let retained_ids: HashSet<String> = next.iter().map(|entry| entry.id.clone()).collect();
        let removed_ids: Vec<String> = self
            .entries
            .iter()
            .filter(|entry| !retained_ids.contains(&entry.id))
            .map(|entry| entry.id.clone())
            .collect();
        self.entries = next;
        for removed in removed_ids {
            remove_images(&self.data_dir, &removed).await;
        }
        PinResult::Changed
    }

    /// Update capacity and trim unpinned entries if the new limit is smaller.
    pub async fn set_capacity(&mut self, value: usize) -> bool {
        self.capacity = value.clamp(1, MAX_CAPACITY);
        let next = retained(self.entries.clone(), self.capacity);
        if next.len() >= self.entries.len() {
            return false;
        }
        if !self.persist(&next).await {
            return false;
        }
        let retained_ids: HashSet<String> = next.iter().map(|entry| entry.id.clone()).collect();
        let removed_ids: Vec<String> = self
            .entries
            .iter()
            .filter(|entry| !retained_ids.contains(&entry.id))
            .map(|entry| entry.id.clone())
            .collect();
        self.entries = next;
        for removed in removed_ids {
            remove_images(&self.data_dir, &removed).await;
        }
        true
    }

    /// Return a byte- and row-bounded page in display order.
    pub fn page(&self, offset: usize) -> Option<ClipboardHistoryPage> {
        if offset > MAX_CAPACITY {
            return None;
        }
        let ordered = display_order(&self.entries);
        let start = offset.min(ordered.len());
        let mut shown = Vec::new();
        let mut bytes: usize = 32;
        for entry in ordered.iter().skip(start).take(PAGE_LIMIT) {
            let display = entry.to_modal_entry();
            let size = serde_json::to_vec(&display)
                .map(|encoded| encoded.len())
                .unwrap_or(PAGE_BYTES + 1);
            if bytes + size > PAGE_BYTES {
                break;
            }
            shown.push(display);
            bytes += size;
        }
        if shown.is_empty() && offset < ordered.len() {
            return None;
        }
        let next = start + shown.len();
        Some(ClipboardHistoryPage {
            entries: shown,
            total: ordered.len(),
            next_offset: (next < ordered.len()).then_some(next),
        })
    }

    /// Build `(pinned_items, history_items)` for catalog publication.
    pub fn catalog_items(&self) -> (Vec<Item>, Vec<Item>) {
        let ordered = display_order(&self.entries);
        let mut pinned = Vec::new();
        let mut history = Vec::new();
        for entry in ordered {
            if entry.pinned {
                let order = pinned.len() as u32;
                pinned.push(entry.to_catalog_item(order));
            } else if history.len() < HISTORY_ROW_LIMIT {
                let order = history.len() as u32;
                history.push(entry.to_catalog_item(order));
            }
        }
        (pinned, history)
    }

    async fn persist(&self, entries: &[StoredEntry]) -> bool {
        let Ok(encoded) = serde_json::to_vec(entries) else {
            return false;
        };
        if let Err(err) = write_private_atomic(&self.history_path(), &encoded).await {
            eprintln!(
                "[clipboard] persist {} failed: {err}",
                self.history_path().display()
            );
            return false;
        }
        true
    }
}

fn is_history_service(service: &str) -> bool {
    service == SERVICE_INTERFACE || service == SERVICE_INTERFACE_QUALIFIED
}

fn item_entry_id(item: &Item) -> &str {
    item.payload_str()
        .filter(|s| !s.is_empty())
        .unwrap_or(item.id.as_str())
}

fn parse_record_entry(payload: &BinaryValue) -> Option<StoredEntry> {
    let id = payload.get("id")?.as_str()?.to_owned();
    let kind = payload.get("kind")?.as_str()?.to_owned();
    let text = payload
        .get("text")
        .and_then(BinaryValue::as_str)
        .unwrap_or_default()
        .to_owned();
    let html = payload
        .get("html")
        .and_then(BinaryValue::as_str)
        .map(ToOwned::to_owned);
    let mime = payload
        .get("mime")
        .and_then(BinaryValue::as_str)
        .map(ToOwned::to_owned);
    let files = match payload.get("files") {
        None | Some(BinaryValue::Null) => Vec::new(),
        Some(value) => value
            .as_array()?
            .iter()
            .map(|entry| entry.as_str().map(ToOwned::to_owned))
            .collect::<Option<Vec<_>>>()?,
    };
    let sha256 = payload
        .get("sha256")
        .and_then(BinaryValue::as_str)
        .map(ToOwned::to_owned);
    let width = payload.get("width").and_then(BinaryValue::as_i64);
    let height = payload.get("height").and_then(BinaryValue::as_i64);
    Some(StoredEntry {
        id,
        kind,
        text,
        html,
        mime,
        files,
        sha256,
        width,
        height,
        pinned: false,
    })
}

fn clipboard_write_params(
    entry: StoredEntry,
    plain: bool,
    paste: bool,
    target_pid: Option<i32>,
) -> HostClipboardParams {
    HostClipboardParams::Write {
        id: entry.id,
        kind: entry.kind,
        text: entry.text,
        html: entry.html,
        files: if entry.files.is_empty() {
            None
        } else {
            Some(entry.files)
        },
        mime: entry.mime,
        plain,
        paste,
        target_pid,
    }
}

#[derive(Debug, Default, Deserialize)]
struct PageRequest {
    #[serde(default)]
    offset: usize,
}

#[derive(Debug, Deserialize)]
struct DeleteRequest {
    id: String,
}

#[derive(Debug, Deserialize, Default)]
struct ClearRequest {
    #[serde(default)]
    keep_pinned: bool,
}

#[derive(Debug, Deserialize)]
struct PinRequest {
    id: String,
    pinned: bool,
}

#[derive(Debug, Serialize)]
struct PinResponse {
    status: &'static str,
    #[serde(skip_serializing_if = "Option::is_none")]
    capacity: Option<usize>,
}

#[derive(Debug, Deserialize)]
struct RestoreRequest {
    id: String,
    #[serde(default)]
    paste: bool,
    #[serde(default)]
    plain: bool,
    #[serde(default)]
    target_pid: Option<i32>,
}

#[derive(Debug, Serialize)]
struct OkResponse {
    ok: bool,
}

#[derive(Default)]
pub struct ClipboardPlugin {
    store: Mutex<Option<ClipboardStore>>,
}

pub fn plugin() -> ClipboardPlugin {
    ClipboardPlugin::default()
}

impl ClipboardPlugin {
    async fn ensure_store<'a>(
        guard: &'a mut Option<ClipboardStore>,
        ctx: &Context,
        preserve_id: Option<&str>,
    ) -> &'a mut ClipboardStore {
        if guard.is_none() {
            let capacity = clamp_capacity(ctx.config_i64("history_size"));
            let mut store = ClipboardStore::new(ctx.data_dir().to_path_buf(), capacity);
            store.load(preserve_id).await;
            *guard = Some(store);
        }
        guard.as_mut().expect("clipboard store initialized")
    }

    fn publish_catalogs(ctx: &Context, pinned: Vec<Item>, history: Vec<Item>) {
        ctx.catalog_publish(SOURCE_PINNED, pinned);
        ctx.catalog_publish(SOURCE_HISTORY, history);
    }

    async fn publish_and_emit(ctx: &Context, pinned: Vec<Item>, history: Vec<Item>) {
        Self::publish_catalogs(ctx, pinned, history);
        if let Err(err) = ctx
            .host()
            .emit(EVENT_HISTORY_CHANGED, BinaryValue::empty_map())
            .await
        {
            ctx.debug(format!("[clipboard] emit {EVENT_HISTORY_CHANGED}: {err}"));
        }
    }
}

impl Plugin for ClipboardPlugin {
    fn id(&self) -> &'static str {
        PLUGIN_ID
    }

    async fn on_start(&self, ctx: Context) {
        let (pinned, history) = {
            let mut guard = self.store.lock().await;
            let store = Self::ensure_store(&mut guard, &ctx, None).await;
            store.catalog_items()
        };
        Self::publish_catalogs(&ctx, pinned, history);
    }

    async fn on_event(&self, ctx: Context, event: Event) {
        match event.name.as_str() {
            host_events::CLIPBOARD_CHANGED => {
                match event.payload.get("op").and_then(BinaryValue::as_str) {
                    Some("record") => {
                        let Some(incoming) = parse_record_entry(&event.payload) else {
                            return;
                        };
                        let changed_catalog = {
                            let mut guard = self.store.lock().await;
                            let preserve = incoming.id.clone();
                            let store = Self::ensure_store(&mut guard, &ctx, Some(&preserve)).await;
                            if store.record(incoming).await {
                                Some(store.catalog_items())
                            } else {
                                None
                            }
                        };
                        if let Some((pinned, history)) = changed_catalog {
                            Self::publish_and_emit(&ctx, pinned, history).await;
                        }
                    }
                    Some("touch") => {
                        let Some(id) = event.payload.get("id").and_then(BinaryValue::as_str) else {
                            return;
                        };
                        let changed_catalog = {
                            let mut guard = self.store.lock().await;
                            let store = Self::ensure_store(&mut guard, &ctx, None).await;
                            if store.touch(id).await {
                                Some(store.catalog_items())
                            } else {
                                None
                            }
                        };
                        if let Some((pinned, history)) = changed_catalog {
                            Self::publish_and_emit(&ctx, pinned, history).await;
                        }
                    }
                    _ => {}
                }
            }
            host_events::CONFIG_CHANGED => {
                let capacity = clamp_capacity(
                    event
                        .payload
                        .get("history_size")
                        .and_then(BinaryValue::as_i64)
                        .or_else(|| ctx.config_i64("history_size")),
                );
                let changed_catalog = {
                    let mut guard = self.store.lock().await;
                    let store = Self::ensure_store(&mut guard, &ctx, None).await;
                    if store.set_capacity(capacity).await {
                        Some(store.catalog_items())
                    } else {
                        None
                    }
                };
                if let Some((pinned, history)) = changed_catalog {
                    Self::publish_and_emit(&ctx, pinned, history).await;
                }
            }
            _ => {}
        }
    }

    async fn perform(&self, call: CallCtx, params: PerformParams) -> PerformOutcome {
        match params {
            PerformParams::Resolve {
                item,
                variant,
                target_pid,
                ..
            } => {
                let id = item_entry_id(&item);
                let entry = {
                    let mut guard = self.store.lock().await;
                    let store = Self::ensure_store(&mut guard, &call, None).await;
                    store.entry(id)
                };
                let Some(entry) = entry else {
                    return PerformOutcome::fail("clipboard entry not found");
                };
                let (plain, paste) = match variant {
                    None => (false, true),
                    Some(SubmitVariant::Shift) => (true, true),
                    Some(SubmitVariant::Option) => (false, false),
                };
                match call
                    .host()
                    .clipboard_write(clipboard_write_params(entry, plain, paste, target_pid))
                    .await
                {
                    Ok(true) => PerformOutcome::ok(),
                    Ok(false) => PerformOutcome::fail("clipboard restore failed"),
                    Err(err) => PerformOutcome::fail(err.0),
                }
            }
            PerformParams::RowAction { action, item } => {
                if action != "toggle_pin" {
                    return PerformOutcome::unhandled();
                }
                let id = item_entry_id(&item);
                let (result, catalog) = {
                    let mut guard = self.store.lock().await;
                    let store = Self::ensure_store(&mut guard, &call, None).await;
                    let Some(current) = store.entry(id) else {
                        return PerformOutcome::fail("clipboard entry not found");
                    };
                    let res = store.set_pinned(id, !current.pinned).await;
                    let catalog = matches!(res, PinResult::Changed | PinResult::Unchanged)
                        .then(|| store.catalog_items());
                    (res, catalog)
                };
                match result {
                    PinResult::Full(capacity) => {
                        PerformOutcome::ok().alert(Alert::message(pins_full_message(capacity)))
                    }
                    PinResult::Changed | PinResult::Unchanged => {
                        if let Some((pinned, history)) = catalog {
                            Self::publish_and_emit(&call, pinned, history).await;
                        }
                        PerformOutcome::ok()
                    }
                    PinResult::Missing => PerformOutcome::fail("clipboard entry not found"),
                    PinResult::Failed => PerformOutcome::fail("failed to update clipboard history"),
                }
            }
            PerformParams::Command { .. } | PerformParams::Navigate { .. } => {
                PerformOutcome::unhandled()
            }
        }
    }

    async fn on_service_call(
        &self,
        call: CallCtx,
        params: ServiceCallParams,
    ) -> Option<Result<ServiceCallReply, String>> {
        if !is_history_service(&params.service) {
            return None;
        }
        match params.method.as_str() {
            "page" => {
                let req: PageRequest = if params.payload.is_empty() {
                    PageRequest::default()
                } else {
                    match serde_json::from_slice(&params.payload) {
                        Ok(req) => req,
                        Err(err) => return Some(Err(format!("invalid page request: {err}"))),
                    }
                };
                let page = {
                    let mut guard = self.store.lock().await;
                    let store = Self::ensure_store(&mut guard, &call, None).await;
                    store.page(req.offset)
                };
                let Some(page) = page else {
                    return Some(Err("invalid clipboard page offset".to_owned()));
                };
                Some(
                    serde_json::to_vec(&page)
                        .map(|payload| ServiceCallReply { payload })
                        .map_err(|err| format!("encode_failed: {err}")),
                )
            }
            "delete" => {
                let req: DeleteRequest = match serde_json::from_slice(&params.payload) {
                    Ok(req) => req,
                    Err(err) => return Some(Err(format!("invalid delete request: {err}"))),
                };
                let (ok, catalog) = {
                    let mut guard = self.store.lock().await;
                    let store = Self::ensure_store(&mut guard, &call, None).await;
                    let ok = store.delete(&req.id).await;
                    let catalog = ok.then(|| store.catalog_items());
                    (ok, catalog)
                };
                if let Some((pinned, history)) = catalog {
                    Self::publish_and_emit(&call, pinned, history).await;
                }
                Some(
                    serde_json::to_vec(&OkResponse { ok })
                        .map(|payload| ServiceCallReply { payload })
                        .map_err(|err| format!("encode_failed: {err}")),
                )
            }
            "clear" => {
                let req: ClearRequest = if params.payload.is_empty() {
                    ClearRequest::default()
                } else {
                    match serde_json::from_slice(&params.payload) {
                        Ok(req) => req,
                        Err(err) => return Some(Err(format!("invalid clear request: {err}"))),
                    }
                };
                let (ok, catalog) = {
                    let mut guard = self.store.lock().await;
                    let store = Self::ensure_store(&mut guard, &call, None).await;
                    let ok = store.clear(req.keep_pinned).await;
                    let catalog = ok.then(|| store.catalog_items());
                    (ok, catalog)
                };
                if let Some((pinned, history)) = catalog {
                    Self::publish_and_emit(&call, pinned, history).await;
                }
                Some(
                    serde_json::to_vec(&OkResponse { ok })
                        .map(|payload| ServiceCallReply { payload })
                        .map_err(|err| format!("encode_failed: {err}")),
                )
            }
            "pin" => {
                let req: PinRequest = match serde_json::from_slice(&params.payload) {
                    Ok(req) => req,
                    Err(err) => return Some(Err(format!("invalid pin request: {err}"))),
                };
                let (result, catalog) = {
                    let mut guard = self.store.lock().await;
                    let store = Self::ensure_store(&mut guard, &call, None).await;
                    let res = store.set_pinned(&req.id, req.pinned).await;
                    let catalog = (res == PinResult::Changed).then(|| store.catalog_items());
                    (res, catalog)
                };
                if let Some((pinned, history)) = catalog {
                    Self::publish_and_emit(&call, pinned, history).await;
                }
                let response = match result {
                    PinResult::Changed => PinResponse {
                        status: "changed",
                        capacity: None,
                    },
                    PinResult::Unchanged => PinResponse {
                        status: "unchanged",
                        capacity: None,
                    },
                    PinResult::Missing => PinResponse {
                        status: "missing",
                        capacity: None,
                    },
                    PinResult::Full(capacity) => PinResponse {
                        status: "full",
                        capacity: Some(capacity),
                    },
                    PinResult::Failed => PinResponse {
                        status: "failed",
                        capacity: None,
                    },
                };
                Some(
                    serde_json::to_vec(&response)
                        .map(|payload| ServiceCallReply { payload })
                        .map_err(|err| format!("encode_failed: {err}")),
                )
            }
            "restore" => {
                let req: RestoreRequest = match serde_json::from_slice(&params.payload) {
                    Ok(req) => req,
                    Err(err) => return Some(Err(format!("invalid restore request: {err}"))),
                };
                let entry = {
                    let mut guard = self.store.lock().await;
                    let store = Self::ensure_store(&mut guard, &call, None).await;
                    store.entry(&req.id)
                };
                let ok = match entry {
                    Some(entry) => call
                        .host()
                        .clipboard_write(clipboard_write_params(
                            entry,
                            req.plain,
                            req.paste,
                            req.target_pid,
                        ))
                        .await
                        .unwrap_or(false),
                    None => false,
                };
                Some(
                    serde_json::to_vec(&OkResponse { ok })
                        .map(|payload| ServiceCallReply { payload })
                        .map_err(|err| format!("encode_failed: {err}")),
                )
            }
            other => Some(Err(format!("unknown clipboard.history.v1 method: {other}"))),
        }
    }

    async fn doctor_check(&self, call: CallCtx) -> DoctorCheckReply {
        if let Err(err) = prepare_directory(call.data_dir()).await {
            return DoctorCheckReply {
                status: DoctorStatus::Warn,
                checks: vec![DoctorCheckEntry {
                    name: "storage".to_owned(),
                    status: DoctorStatus::Warn,
                    detail: Some(format!("Clipboard data directory unavailable: {err}")),
                }],
            };
        }
        let (total, pinned, capacity) = {
            let mut guard = self.store.lock().await;
            let store = Self::ensure_store(&mut guard, &call, None).await;
            store.counts()
        };
        DoctorCheckReply {
            status: DoctorStatus::Ok,
            checks: vec![DoctorCheckEntry {
                name: "history".to_owned(),
                status: DoctorStatus::Ok,
                detail: Some(format!(
                    "{total} entries ({pinned} pinned, capacity {capacity})"
                )),
            }],
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use flash_plugin::{
        BinaryDecode, HostEmitParams, MethodTag, OkReply, ServiceCallContext, testing::TestHarness,
    };
    use serde_json::{Value, json};
    use std::sync::Arc;

    fn hex_id(ch: char) -> String {
        std::iter::repeat_n(ch, 32).collect()
    }

    fn numbered_id(n: usize) -> String {
        format!("{n:032x}")
    }

    fn sha(ch: char) -> String {
        std::iter::repeat_n(ch, 64).collect()
    }

    fn text_entry(id: String, text: &str) -> StoredEntry {
        StoredEntry {
            id,
            kind: "text".to_owned(),
            text: text.to_owned(),
            html: None,
            mime: None,
            files: Vec::new(),
            sha256: None,
            width: None,
            height: None,
            pinned: false,
        }
    }

    fn image_entry(
        id: String,
        mime: &str,
        hash: String,
        width: Option<i64>,
        height: Option<i64>,
    ) -> StoredEntry {
        StoredEntry {
            id,
            kind: "image".to_owned(),
            text: String::new(),
            html: None,
            mime: Some(mime.to_owned()),
            files: Vec::new(),
            sha256: Some(hash),
            width,
            height,
            pinned: false,
        }
    }

    fn service_params(service: &str, method: &str, payload: Value) -> ServiceCallParams {
        ServiceCallParams {
            service: service.to_owned(),
            method: method.to_owned(),
            payload: serde_json::to_vec(&payload).unwrap(),
            context: ServiceCallContext {
                origin: "host".to_owned(),
                call_chain: vec!["host".to_owned()],
                depth: 0,
                deadline_ns: 0,
                confirmed_token: None,
                taint: Vec::new(),
            },
        }
    }

    async fn temp_dir(name: &str) -> PathBuf {
        let seq = TMP_SEQ.fetch_add(1, Ordering::Relaxed);
        let dir = std::env::temp_dir().join(format!(
            "flash-clipboard-test-{name}-{}-{seq}",
            std::process::id()
        ));
        tokio::fs::create_dir_all(&dir).await.unwrap();
        dir
    }

    #[test]
    fn manifest_matches_wave_6e_contract() {
        let manifest: Value = serde_json::from_str(include_str!("../manifest.json")).unwrap();
        assert_eq!(manifest["id"], "clipboard");
        assert_eq!(manifest["binary"], "flash-plugin-clipboard");
        assert!(manifest.get("sandbox").is_none());
        assert_eq!(
            manifest["capabilities"],
            json!(["clipboard_read", "clipboard_write"])
        );
        assert_eq!(
            manifest["listen"],
            json!(["core:clipboard.changed", "core:config.changed"])
        );
        assert_eq!(manifest["emits"], json!(["clipboard:history.changed"]));
        assert_eq!(manifest["settings"]["history_size"]["default"], 1000);
        assert_eq!(manifest["sources"][0]["name"], "clipboard.pinned");
        assert_eq!(manifest["sources"][0]["priority"], "high");
        assert_eq!(manifest["sources"][0]["row_actions"], json!(["toggle_pin"]));
        assert_eq!(manifest["sources"][1]["name"], "clipboard.history");
        assert_eq!(manifest["sources"][1]["row_actions"], json!(["toggle_pin"]));
        assert_eq!(manifest["bangs"][0]["token"], "clip");
        assert_eq!(manifest["bangs"][0]["type"], "clipboard");
        assert_eq!(manifest["services"][0]["interface"], "clipboard.history.v1");
        assert_eq!(manifest["services"][0]["effect"], "local_write");
        assert_eq!(manifest["services"][0]["visibility"], "internal");
    }

    #[test]
    fn validation_enforces_exact_store_invariants() {
        assert!(text_entry(hex_id('a'), "hello").is_valid());
        assert!(!text_entry("short".to_owned(), "hello").is_valid());
        assert!(!text_entry(hex_id('A'), "hello").is_valid());
        assert!(!text_entry(hex_id('a'), "").is_valid());
        assert!(!text_entry(hex_id('a'), &"x".repeat(MAX_TEXT_BYTES + 1)).is_valid());

        let mut bad_text_with_html = text_entry(hex_id('a'), "hi");
        bad_text_with_html.html = Some("<b>hi</b>".to_owned());
        assert!(!bad_text_with_html.is_valid());

        let html = StoredEntry {
            id: hex_id('b'),
            kind: "html".to_owned(),
            text: String::new(),
            html: Some("<b>hi</b>".to_owned()),
            mime: None,
            files: Vec::new(),
            sha256: None,
            width: None,
            height: None,
            pinned: false,
        };
        assert!(html.is_valid());
        let mut empty_html = html.clone();
        empty_html.html = Some(String::new());
        assert!(!empty_html.is_valid());
        let mut huge_html = html.clone();
        huge_html.html = Some("x".repeat(MAX_HTML_BYTES + 1));
        assert!(!huge_html.is_valid());

        let img = image_entry(hex_id('c'), "image/png", sha('1'), Some(1280), Some(800));
        assert!(img.is_valid());

        let mut half_size = img.clone();
        half_size.height = None;
        assert!(!half_size.is_valid());

        let mut zero_size = img.clone();
        zero_size.width = Some(0);
        assert!(!zero_size.is_valid());

        let mut bad_mime = img.clone();
        bad_mime.mime = Some("image/bmp".to_owned());
        assert!(!bad_mime.is_valid());

        let mut bad_sha = img.clone();
        bad_sha.sha256 = Some("1234".to_owned());
        assert!(!bad_sha.is_valid());

        let mut stray_sha = text_entry(hex_id('d'), "hi");
        stray_sha.sha256 = Some(sha('1'));
        assert!(!stray_sha.is_valid());

        let files = StoredEntry {
            id: hex_id('e'),
            kind: "files".to_owned(),
            text: "/tmp/a.txt".to_owned(),
            html: None,
            mime: Some("image/jpeg".to_owned()),
            files: vec!["/tmp/a.txt".to_owned()],
            sha256: Some(sha('2')),
            width: Some(10),
            height: Some(20),
            pinned: false,
        };
        assert!(files.is_valid());

        let mut too_many_files = files.clone();
        too_many_files.files = (0..=MAX_FILES).map(|i| format!("/tmp/{i}")).collect();
        assert!(!too_many_files.is_valid());

        let mut empty_file_path = files;
        empty_file_path.files = vec![String::new()];
        assert!(!empty_file_path.is_valid());

        let mut unknown_kind = text_entry(hex_id('f'), "hi");
        unknown_kind.kind = "audio".to_owned();
        assert!(!unknown_kind.is_valid());
    }

    #[test]
    fn title_excerpt_and_preview_match_swift_formatting() {
        let multiline = text_entry(hex_id('a'), "\n  \n  first   line\n  then   more\n");
        assert_eq!(multiline.title(), "first line");
        assert_eq!(multiline.excerpt(), "then more");
        assert_eq!(multiline.preview(), "");

        let plain = text_entry(hex_id('a'), "first   line\nsecond");
        assert_eq!(plain.preview(), "first line");

        let long_line = text_entry(hex_id('a'), &"x".repeat(500));
        assert_eq!(long_line.title().chars().count(), TITLE_LIMIT);
        assert!(long_line.title().ends_with('…'));
        assert_eq!(long_line.preview().chars().count(), 80);
        assert!(long_line.preview().ends_with('…'));

        assert_eq!(
            excerpt_text(&"word ".repeat(1_000)).chars().count(),
            EXCERPT_LIMIT
        );

        let html_empty = StoredEntry {
            id: hex_id('b'),
            kind: "html".to_owned(),
            text: "   ".to_owned(),
            html: Some("<b>hi</b>".to_owned()),
            mime: None,
            files: Vec::new(),
            sha256: None,
            width: None,
            height: None,
            pinned: false,
        };
        assert_eq!(html_empty.title(), "Formatted text");
        assert_eq!(html_empty.preview(), "Formatted text");

        let img_sized = image_entry(hex_id('c'), "image/png", sha('1'), Some(1280), Some(800));
        assert_eq!(img_sized.title(), "Image 1280×800 PNG");
        assert_eq!(img_sized.preview(), "PNG image");

        let img_unsized = image_entry(hex_id('d'), "image/jpeg", sha('2'), None, None);
        assert_eq!(img_unsized.title(), "Image JPEG");
        assert_eq!(img_unsized.preview(), "JPEG image");

        let single_file = StoredEntry {
            id: hex_id('e'),
            kind: "files".to_owned(),
            text: String::new(),
            html: None,
            mime: None,
            files: vec!["/tmp/report.pdf".to_owned()],
            sha256: None,
            width: None,
            height: None,
            pinned: false,
        };
        assert_eq!(single_file.title(), "report.pdf");
        assert_eq!(single_file.preview(), "/tmp/report.pdf");
        assert_eq!(single_file.excerpt(), "/tmp/report.pdf");

        let multi_files = StoredEntry {
            id: hex_id('f'),
            kind: "files".to_owned(),
            text: String::new(),
            html: None,
            mime: None,
            files: vec![
                "/tmp/a.txt".to_owned(),
                "/tmp/b.txt".to_owned(),
                "/tmp/c.txt".to_owned(),
            ],
            sha256: None,
            width: None,
            height: None,
            pinned: false,
        };
        assert_eq!(multi_files.title(), "a.txt and 2 more");
        assert_eq!(multi_files.preview(), "3 files");
        assert_eq!(multi_files.excerpt(), "/tmp/a.txt /tmp/b.txt /tmp/c.txt");
    }

    #[tokio::test]
    async fn atomic_persistence_enforces_owner_only_permissions_and_cleans_orphans_on_load() {
        let dir = temp_dir("persist").await;
        let images_dir = dir.join("images");
        tokio::fs::create_dir_all(&images_dir).await.unwrap();

        let valid_id = hex_id('a');
        let invalid_id = "bad-id".to_owned();
        let trimmed_id = hex_id('b');
        let orphan_id = hex_id('c');

        tokio::fs::write(images_dir.join(format!("{valid_id}.png")), b"valid")
            .await
            .unwrap();
        tokio::fs::write(images_dir.join(format!("{trimmed_id}.png")), b"trimmed")
            .await
            .unwrap();
        tokio::fs::write(images_dir.join(format!("{orphan_id}.jpg")), b"orphan")
            .await
            .unwrap();

        let raw = json!([
            {
                "id": valid_id,
                "kind": "image",
                "text": "",
                "mime": "image/png",
                "files": [],
                "sha256": sha('1'),
                "width": 10,
                "height": 20
            },
            {
                "id": invalid_id,
                "kind": "text",
                "text": "broken",
                "files": []
            },
            {
                "id": trimmed_id,
                "kind": "image",
                "text": "",
                "mime": "image/png",
                "files": [],
                "sha256": sha('2'),
                "width": 5,
                "height": 5
            }
        ]);
        tokio::fs::write(dir.join("history.json"), serde_json::to_vec(&raw).unwrap())
            .await
            .unwrap();

        let mut store = ClipboardStore::new(dir.clone(), 1);
        store.load(None).await;

        assert_eq!(store.entries().len(), 1);
        assert_eq!(store.entries()[0].id, valid_id);

        let dir_mode = tokio::fs::metadata(&dir)
            .await
            .unwrap()
            .permissions()
            .mode()
            & 0o777;
        assert_eq!(dir_mode, 0o700);
        let file_mode = tokio::fs::metadata(dir.join("history.json"))
            .await
            .unwrap()
            .permissions()
            .mode()
            & 0o777;
        assert_eq!(file_mode, 0o600);

        let persisted = tokio::fs::read_to_string(dir.join("history.json"))
            .await
            .unwrap();
        assert!(!persisted.contains("pinned"), "unpinned omits pinned key");
        assert!(
            tokio::fs::try_exists(images_dir.join(format!("{valid_id}.png")))
                .await
                .unwrap()
        );
        assert!(
            !tokio::fs::try_exists(images_dir.join(format!("{trimmed_id}.png")))
                .await
                .unwrap()
        );
        assert!(
            !tokio::fs::try_exists(images_dir.join(format!("{orphan_id}.jpg")))
                .await
                .unwrap()
        );

        let _ = tokio::fs::remove_dir_all(&dir).await;
    }

    #[tokio::test]
    async fn dedup_preserves_prior_id_and_pin_and_cleans_duplicate_staged_image() {
        let dir = temp_dir("dedup").await;
        let images_dir = dir.join("images");
        tokio::fs::create_dir_all(&images_dir).await.unwrap();

        let id1 = hex_id('1');
        let id2 = hex_id('2');
        let id3 = hex_id('3');
        let hash = sha('a');

        tokio::fs::write(images_dir.join(format!("{id1}.png")), b"img1")
            .await
            .unwrap();
        tokio::fs::write(images_dir.join(format!("{id3}.png")), b"img3")
            .await
            .unwrap();

        let mut store = ClipboardStore::new(dir.clone(), 3);
        assert!(
            store
                .record(image_entry(
                    id1.clone(),
                    "image/png",
                    hash.clone(),
                    Some(4),
                    Some(4)
                ))
                .await
        );
        assert_eq!(store.set_pinned(&id1, true).await, PinResult::Changed);
        assert!(store.record(text_entry(id2.clone(), "between")).await);

        // Re-copying the same image with a fresh staged ID keeps id1 & its pin, and removes id3's file.
        assert!(
            store
                .record(image_entry(
                    id3.clone(),
                    "image/png",
                    hash,
                    Some(4),
                    Some(4)
                ))
                .await
        );
        assert_eq!(store.entries().len(), 2);
        assert_eq!(store.entries()[0].id, id1);
        assert!(store.entries()[0].pinned);
        assert_eq!(store.entries()[1].id, id2);
        assert!(
            tokio::fs::try_exists(images_dir.join(format!("{id1}.png")))
                .await
                .unwrap()
        );
        assert!(
            !tokio::fs::try_exists(images_dir.join(format!("{id3}.png")))
                .await
                .unwrap()
        );

        let _ = tokio::fs::remove_dir_all(&dir).await;
    }

    #[tokio::test]
    async fn pins_respect_limit_survive_capacity_shrink_and_order_before_history() {
        let dir = temp_dir("pins").await;
        let mut store = ClipboardStore::new(dir.clone(), 3);
        let id1 = numbered_id(1);
        let id2 = numbered_id(2);
        let id3 = numbered_id(3);
        let id4 = numbered_id(4);
        let id5 = numbered_id(5);

        assert!(store.record(text_entry(id1.clone(), "oldest")).await);
        assert!(store.record(text_entry(id2.clone(), "middle")).await);
        assert!(store.record(text_entry(id3.clone(), "newest")).await);

        assert_eq!(store.set_pinned(&id1, true).await, PinResult::Changed);
        assert_eq!(store.set_pinned(&id1, true).await, PinResult::Unchanged);
        assert_eq!(store.set_pinned(&id2, true).await, PinResult::Changed);
        // Capacity 3 allows at most 2 pins (leaves room for 1 unpinned copy).
        assert_eq!(store.set_pinned(&id3, true).await, PinResult::Full(3));
        assert_eq!(
            store.set_pinned(&hex_id('f'), true).await,
            PinResult::Missing
        );

        assert_eq!(store.set_pinned(&id2, false).await, PinResult::Changed);
        assert!(store.record(text_entry(id4.clone(), "fourth")).await);
        assert!(store.record(text_entry(id5.clone(), "fifth")).await);

        let page = store.page(0).unwrap();
        let values: Vec<&str> = page.entries.iter().map(|e| e.value.as_str()).collect();
        assert_eq!(values, vec!["oldest", "fifth", "fourth"]);
        assert_eq!(
            page.entries.iter().map(|e| e.pinned).collect::<Vec<_>>(),
            vec![true, false, false]
        );
        assert_eq!(page.total, 3);
        assert_eq!(page.next_offset, None);

        // Shrinking capacity below pinned+1 preserves all pinned entries and at least 1 unpinned.
        assert!(store.set_capacity(1).await);
        let shrunk = store.page(0).unwrap();
        let shrunk_values: Vec<&str> = shrunk.entries.iter().map(|e| e.value.as_str()).collect();
        assert_eq!(shrunk_values, vec!["oldest", "fifth"]);

        let _ = tokio::fs::remove_dir_all(&dir).await;
    }

    #[tokio::test]
    async fn pagination_respects_page_limit_byte_budget_and_omits_null_next_offset() {
        let dir = temp_dir("page").await;
        let mut store = ClipboardStore::new(dir.clone(), 500);

        // 105 small entries -> page 0 has 100 entries and next_offset=Some(100), page 1 has 5 and None.
        for i in 0..105 {
            assert!(
                store
                    .record(text_entry(numbered_id(i + 1), &format!("item-{i}")))
                    .await
            );
        }
        let first = store.page(0).unwrap();
        assert_eq!(first.entries.len(), PAGE_LIMIT);
        assert_eq!(first.total, 105);
        assert_eq!(first.next_offset, Some(100));

        let second = store.page(100).unwrap();
        assert_eq!(second.entries.len(), 5);
        assert_eq!(second.total, 105);
        assert_eq!(second.next_offset, None);
        let serialized: Value = serde_json::to_value(&second).unwrap();
        assert!(serialized.get("next_offset").is_none());

        assert!(store.page(MAX_CAPACITY + 1).is_none());

        // Byte budget check: 30 entries * ~120 KiB > 3 MiB PAGE_BYTES forces an earlier split.
        let dir_big = temp_dir("page-bytes").await;
        let mut big_store = ClipboardStore::new(dir_big.clone(), 50);
        let big_body = "a".repeat(120 * 1024);
        for i in 0..30 {
            assert!(
                big_store
                    .record(text_entry(
                        numbered_id(i + 1),
                        &format!("{i:02}-{big_body}")
                    ))
                    .await
            );
        }
        let big_page = big_store.page(0).unwrap();
        assert!(big_page.entries.len() < 30);
        assert!(!big_page.entries.is_empty());
        assert_eq!(big_page.next_offset, Some(big_page.entries.len()));

        let _ = tokio::fs::remove_dir_all(&dir).await;
        let _ = tokio::fs::remove_dir_all(&dir_big).await;
    }

    #[tokio::test]
    async fn plugin_lifecycle_events_catalogs_perform_and_service_calls() {
        let mut harness = TestHarness::with_json_config("clipboard", json!({ "history_size": 2 }));
        let plugin = Arc::new(plugin());

        // Mount / on_start publishes both empty catalogs.
        plugin.on_start(harness.context()).await;
        let initial = harness.drain_catalog();
        assert_eq!(initial.len(), 2);
        assert_eq!(initial[0].0, SOURCE_PINNED);
        assert!(initial[0].1.is_empty());
        assert_eq!(initial[1].0, SOURCE_HISTORY);
        assert!(initial[1].1.is_empty());

        // Record two entries via core:clipboard.changed events.
        let id1 = numbered_id(1);
        let id2 = numbered_id(2);
        for (id, text) in [(&id1, "first copy"), (&id2, "second copy\nmore detail")] {
            let p = Arc::clone(&plugin);
            let ctx = harness.context();
            let ev = Event::from_wire(
                host_events::CLIPBOARD_CHANGED.to_owned(),
                BinaryValue::from_json_value(json!({
                    "op": "record",
                    "id": id,
                    "kind": "text",
                    "text": text
                })),
            );
            let task = tokio::spawn(async move { p.on_event(ctx, ev).await });
            let (call_id, method, payload) = harness.next_host_call().await.expect("host.emit");
            assert_eq!(method, MethodTag::HostEmit);
            let emit = HostEmitParams::decode_binary(&payload).unwrap();
            assert_eq!(emit.event, EVENT_HISTORY_CHANGED);
            harness.reply_host_ok(call_id, &OkReply { ok: true });
            task.await.unwrap();
        }

        // Verify published catalog metadata & ordering (id2 newest at order 0, id1 at order 1).
        let catalog_updates = harness.drain_catalog();
        let last_history = catalog_updates
            .iter()
            .rev()
            .find(|(src, _, _)| src == SOURCE_HISTORY)
            .unwrap();
        let row2 = last_history.1.iter().find(|i| i.id == id2).unwrap();
        assert_eq!(row2.title, "second copy");
        assert_eq!(row2.subtitle.as_deref(), Some("more detail"));
        assert_eq!(row2.order, Some(0));
        assert_eq!(row2.meta("payload"), Some(id2.as_str()));
        assert_eq!(row2.meta("finishes_command"), Some("1"));
        assert_eq!(row2.meta("kind"), Some("clipboard_entry"));
        assert_eq!(row2.meta("toggle_pin_target_source"), Some(SOURCE_PINNED));

        // Perform Resolve with Shift variant -> plain=true, paste=true.
        {
            let p = Arc::clone(&plugin);
            let call = harness.call_ctx();
            let item = row2.clone();
            let task = tokio::spawn(async move {
                p.perform(
                    call,
                    PerformParams::Resolve {
                        item,
                        confirmed: None,
                        variant: Some(SubmitVariant::Shift),
                        target_pid: Some(777),
                    },
                )
                .await
            });
            let (call_id, method, payload) =
                harness.next_host_call().await.expect("host.clipboard");
            assert_eq!(method, MethodTag::HostClipboard);
            let params = HostClipboardParams::decode_binary(&payload).unwrap();
            assert_eq!(
                params,
                HostClipboardParams::Write {
                    id: id2.clone(),
                    kind: "text".to_owned(),
                    text: "second copy\nmore detail".to_owned(),
                    html: None,
                    files: None,
                    mime: None,
                    plain: true,
                    paste: true,
                    target_pid: Some(777),
                }
            );
            harness.reply_host_ok(call_id, &OkReply { ok: true });
            assert_eq!(task.await.unwrap(), PerformOutcome::ok());
        }

        // Perform RowAction toggle_pin on id2 -> pins it and emits change.
        {
            let p = Arc::clone(&plugin);
            let call = harness.call_ctx();
            let item = row2.clone();
            let task = tokio::spawn(async move {
                p.perform(
                    call,
                    PerformParams::RowAction {
                        action: "toggle_pin".to_owned(),
                        item,
                    },
                )
                .await
            });
            let (call_id, method, _) = harness.next_host_call().await.expect("host.emit");
            assert_eq!(method, MethodTag::HostEmit);
            harness.reply_host_ok(call_id, &OkReply { ok: true });
            assert_eq!(task.await.unwrap(), PerformOutcome::ok());
        }

        // Pinning id1 now exceeds capacity 2 -> returns PerformOutcome with Alert.
        let item1 = ItemBuilder::new(&id1, "first copy")
            .source(SOURCE_HISTORY)
            .payload(&id1)
            .build();
        let outcome = plugin
            .perform(
                harness.call_ctx(),
                PerformParams::RowAction {
                    action: "toggle_pin".to_owned(),
                    item: item1.clone(),
                },
            )
            .await;
        assert_eq!(
            outcome,
            PerformOutcome::ok().alert(Alert::message(pins_full_message(2)))
        );

        // Unknown row action returns Unhandled.
        let unhandled = plugin
            .perform(
                harness.call_ctx(),
                PerformParams::RowAction {
                    action: "unknown_action".to_owned(),
                    item: item1,
                },
            )
            .await;
        assert_eq!(unhandled, PerformOutcome::unhandled());

        // Service call: page returns pinned first.
        let page_reply = plugin
            .on_service_call(
                harness.call_ctx(),
                service_params(SERVICE_INTERFACE, "page", json!({ "offset": 0 })),
            )
            .await
            .unwrap()
            .unwrap();
        let page: ClipboardHistoryPage = serde_json::from_slice(&page_reply.payload).unwrap();
        assert_eq!(page.total, 2);
        assert_eq!(page.entries[0].id, id2);
        assert!(page.entries[0].pinned);
        assert_eq!(page.entries[1].id, id1);
        assert!(!page.entries[1].pinned);

        // Service call: pin full returns status="full", capacity=2.
        let pin_full = plugin
            .on_service_call(
                harness.call_ctx(),
                service_params(
                    SERVICE_INTERFACE_QUALIFIED,
                    "pin",
                    json!({ "id": id1, "pinned": true }),
                ),
            )
            .await
            .unwrap()
            .unwrap();
        let pin_json: Value = serde_json::from_slice(&pin_full.payload).unwrap();
        assert_eq!(pin_json, json!({ "status": "full", "capacity": 2 }));

        // Service call: restore calls host.clipboard with Option-like copy (paste=false).
        {
            let p = Arc::clone(&plugin);
            let call = harness.call_ctx();
            let id = id1.clone();
            let task = tokio::spawn(async move {
                p.on_service_call(
                    call,
                    service_params(
                        SERVICE_INTERFACE,
                        "restore",
                        json!({ "id": id, "paste": false, "plain": false }),
                    ),
                )
                .await
            });
            let (call_id, method, payload) =
                harness.next_host_call().await.expect("host.clipboard");
            assert_eq!(method, MethodTag::HostClipboard);
            let params = HostClipboardParams::decode_binary(&payload).unwrap();
            assert_eq!(
                params,
                HostClipboardParams::Write {
                    id: id1.clone(),
                    kind: "text".to_owned(),
                    text: "first copy".to_owned(),
                    html: None,
                    files: None,
                    mime: None,
                    plain: false,
                    paste: false,
                    target_pid: None,
                }
            );
            harness.reply_host_ok(call_id, &OkReply { ok: true });
            let reply = task.await.unwrap().unwrap().unwrap();
            assert_eq!(
                serde_json::from_slice::<Value>(&reply.payload).unwrap(),
                json!({ "ok": true })
            );
        }

        // Service call: delete removes entry and emits history.changed.
        {
            let p = Arc::clone(&plugin);
            let call = harness.call_ctx();
            let id = id1.clone();
            let task = tokio::spawn(async move {
                p.on_service_call(
                    call,
                    service_params(SERVICE_INTERFACE, "delete", json!({ "id": id })),
                )
                .await
            });
            let (call_id, method, _) = harness.next_host_call().await.expect("host.emit");
            assert_eq!(method, MethodTag::HostEmit);
            harness.reply_host_ok(call_id, &OkReply { ok: true });
            let reply = task.await.unwrap().unwrap().unwrap();
            assert_eq!(
                serde_json::from_slice::<Value>(&reply.payload).unwrap(),
                json!({ "ok": true })
            );
        }

        // Doctor check reports OK with entry and pinned counts.
        let doctor = plugin.doctor_check(harness.call_ctx()).await;
        assert_eq!(doctor.status, DoctorStatus::Ok);
        assert_eq!(doctor.checks.len(), 1);
        assert_eq!(
            doctor.checks[0].detail.as_deref(),
            Some("1 entries (1 pinned, capacity 2)")
        );
    }

    #[tokio::test]
    async fn touch_and_config_changed_events_republish_and_clean_dropped_images() {
        let mut harness = TestHarness::with_json_config("clipboard", json!({ "history_size": 4 }));
        let plugin = Arc::new(plugin());
        plugin.on_start(harness.context()).await;
        let _ = harness.drain_catalog();

        let images_dir = harness.data_dir().join("images");
        tokio::fs::create_dir_all(&images_dir).await.unwrap();

        let id1 = numbered_id(1);
        let id2 = numbered_id(2);
        let id3 = numbered_id(3);
        tokio::fs::write(images_dir.join(format!("{id1}.png")), b"img1")
            .await
            .unwrap();

        for payload in [
            json!({
                "op": "record",
                "id": id1,
                "kind": "image",
                "text": "",
                "mime": "image/png",
                "sha256": sha('1'),
                "width": 100,
                "height": 50
            }),
            json!({ "op": "record", "id": id2, "kind": "text", "text": "two" }),
            json!({ "op": "record", "id": id3, "kind": "text", "text": "three" }),
        ] {
            let p = Arc::clone(&plugin);
            let ctx = harness.context();
            let ev = Event::from_wire(
                host_events::CLIPBOARD_CHANGED.to_owned(),
                BinaryValue::from_json_value(payload),
            );
            let task = tokio::spawn(async move { p.on_event(ctx, ev).await });
            let (call_id, _, _) = harness.next_host_call().await.expect("host.emit");
            harness.reply_host_ok(call_id, &OkReply { ok: true });
            task.await.unwrap();
        }
        let _ = harness.drain_catalog();

        // Touch id2 moves it before id3 (order: id2, id3, id1).
        {
            let p = Arc::clone(&plugin);
            let ctx = harness.context();
            let ev = Event::from_wire(
                host_events::CLIPBOARD_CHANGED.to_owned(),
                BinaryValue::from_json_value(json!({ "op": "touch", "id": id2 })),
            );
            let task = tokio::spawn(async move { p.on_event(ctx, ev).await });
            let (call_id, method, _) = harness.next_host_call().await.expect("host.emit");
            assert_eq!(method, MethodTag::HostEmit);
            harness.reply_host_ok(call_id, &OkReply { ok: true });
            task.await.unwrap();
        }
        let page_reply = plugin
            .on_service_call(
                harness.call_ctx(),
                service_params(SERVICE_INTERFACE, "page", json!({})),
            )
            .await
            .unwrap()
            .unwrap();
        let page: ClipboardHistoryPage = serde_json::from_slice(&page_reply.payload).unwrap();
        let ids: Vec<&str> = page.entries.iter().map(|e| e.id.as_str()).collect();
        assert_eq!(ids, vec![id2.as_str(), id3.as_str(), id1.as_str()]);

        // Shrinking history_size to 2 via core:config.changed drops id1 and deletes its image.
        {
            let p = Arc::clone(&plugin);
            let ctx = harness.context();
            let ev = Event::from_wire(
                host_events::CONFIG_CHANGED.to_owned(),
                BinaryValue::from_json_value(json!({ "history_size": 2 })),
            );
            let task = tokio::spawn(async move { p.on_event(ctx, ev).await });
            let (call_id, method, _) = harness.next_host_call().await.expect("host.emit");
            assert_eq!(method, MethodTag::HostEmit);
            harness.reply_host_ok(call_id, &OkReply { ok: true });
            task.await.unwrap();
        }
        assert!(
            !tokio::fs::try_exists(images_dir.join(format!("{id1}.png")))
                .await
                .unwrap()
        );
        let page_reply = plugin
            .on_service_call(
                harness.call_ctx(),
                service_params(SERVICE_INTERFACE, "page", json!({})),
            )
            .await
            .unwrap()
            .unwrap();
        let page: ClipboardHistoryPage = serde_json::from_slice(&page_reply.payload).unwrap();
        let ids: Vec<&str> = page.entries.iter().map(|e| e.id.as_str()).collect();
        assert_eq!(ids, vec![id2.as_str(), id3.as_str()]);
    }

    #[tokio::test]
    async fn resolve_variants_map_to_expected_plain_and_paste_flags() {
        let mut harness = TestHarness::new("clipboard");
        let plugin = Arc::new(plugin());
        let id = numbered_id(42);
        {
            let p = Arc::clone(&plugin);
            let ctx = harness.context();
            let ev = Event::from_wire(
                host_events::CLIPBOARD_CHANGED.to_owned(),
                BinaryValue::from_json_value(json!({
                    "op": "record",
                    "id": id,
                    "kind": "html",
                    "text": "plain",
                    "html": "<b>plain</b>"
                })),
            );
            let task = tokio::spawn(async move { p.on_event(ctx, ev).await });
            let (call_id, _, _) = harness.next_host_call().await.expect("host.emit");
            harness.reply_host_ok(call_id, &OkReply { ok: true });
            task.await.unwrap();
        }

        let item = ItemBuilder::new(&id, "plain")
            .source(SOURCE_HISTORY)
            .payload(&id)
            .build();
        for (variant, expected_plain, expected_paste) in [
            (None, false, true),
            (Some(SubmitVariant::Shift), true, true),
            (Some(SubmitVariant::Option), false, false),
        ] {
            let p = Arc::clone(&plugin);
            let call = harness.call_ctx();
            let it = item.clone();
            let task = tokio::spawn(async move {
                p.perform(
                    call,
                    PerformParams::Resolve {
                        item: it,
                        confirmed: None,
                        variant,
                        target_pid: Some(99),
                    },
                )
                .await
            });
            let (call_id, method, payload) =
                harness.next_host_call().await.expect("host.clipboard");
            assert_eq!(method, MethodTag::HostClipboard);
            let HostClipboardParams::Write {
                plain,
                paste,
                html,
                target_pid,
                ..
            } = HostClipboardParams::decode_binary(&payload).unwrap();
            assert_eq!(plain, expected_plain);
            assert_eq!(paste, expected_paste);
            assert_eq!(html.as_deref(), Some("<b>plain</b>"));
            assert_eq!(target_pid, Some(99));
            harness.reply_host_ok(call_id, &OkReply { ok: true });
            assert_eq!(task.await.unwrap(), PerformOutcome::ok());
        }
    }

    #[tokio::test]
    async fn catalog_items_keep_all_pinned_and_cap_unpinned_at_history_row_limit() {
        let dir = temp_dir("catalog-cap").await;
        let mut store = ClipboardStore::new(dir.clone(), MAX_CAPACITY);
        let mut entries = Vec::with_capacity(HISTORY_ROW_LIMIT + 10);
        for i in 0..3 {
            let mut e = text_entry(numbered_id(i + 1), &format!("pin-{i}"));
            e.pinned = true;
            entries.push(e);
        }
        for i in 0..(HISTORY_ROW_LIMIT + 7) {
            entries.push(text_entry(numbered_id(100 + i), &format!("item-{i}")));
        }
        store.entries = entries;

        let (pinned, history) = store.catalog_items();
        assert_eq!(pinned.len(), 3);
        assert_eq!(history.len(), HISTORY_ROW_LIMIT);
        assert_eq!(pinned[0].order, Some(0));
        assert_eq!(
            pinned[0].meta("toggle_pin_target_source"),
            Some(SOURCE_HISTORY)
        );
        assert_eq!(history[0].order, Some(0));
        assert_eq!(
            history[0].meta("toggle_pin_target_source"),
            Some(SOURCE_PINNED)
        );

        let _ = tokio::fs::remove_dir_all(&dir).await;
    }

    #[tokio::test]
    async fn doctor_warns_when_data_dir_cannot_be_created() {
        let harness = TestHarness::new("clipboard");
        // Occupy data_dir with a regular file so prepare_directory fails.
        tokio::fs::write(harness.data_dir(), b"not a directory")
            .await
            .unwrap();
        let plugin = plugin();
        let reply = plugin.doctor_check(harness.call_ctx()).await;
        assert_eq!(reply.status, DoctorStatus::Warn);
        assert_eq!(reply.checks.len(), 1);
        assert_eq!(reply.checks[0].status, DoctorStatus::Warn);
        let _ = tokio::fs::remove_file(harness.data_dir()).await;
    }

    #[tokio::test]
    async fn persist_failure_cleans_up_staged_image() {
        let dir = temp_dir("persist-fail").await;
        let images_dir = dir.join("images");
        tokio::fs::create_dir_all(&images_dir).await.unwrap();
        // Make history.json a directory so atomic rename over it fails.
        tokio::fs::create_dir_all(dir.join("history.json"))
            .await
            .unwrap();

        let id = hex_id('9');
        let staged = images_dir.join(format!("{id}.png"));
        tokio::fs::write(&staged, b"staged-bytes").await.unwrap();

        let mut store = ClipboardStore::new(dir.clone(), 10);
        assert!(
            !store
                .record(image_entry(id, "image/png", sha('9'), Some(10), Some(10)))
                .await
        );
        assert!(store.entries().is_empty());
        assert!(!tokio::fs::try_exists(&staged).await.unwrap());

        let _ = tokio::fs::remove_dir_all(&dir).await;
    }

    #[tokio::test]
    async fn clear_removes_entries_and_images_and_honors_keep_pinned() {
        let dir = temp_dir("clear").await;
        let images_dir = dir.join("images");
        tokio::fs::create_dir_all(&images_dir).await.unwrap();

        let pinned_id = hex_id('1');
        let unpinned_id = hex_id('2');
        let pinned_img = images_dir.join(format!("{pinned_id}.png"));
        let unpinned_img = images_dir.join(format!("{unpinned_id}.png"));
        tokio::fs::write(&pinned_img, b"pinned").await.unwrap();
        tokio::fs::write(&unpinned_img, b"unpinned").await.unwrap();

        let mut store = ClipboardStore::new(dir.clone(), 10);
        assert!(
            store
                .record(image_entry(
                    pinned_id.clone(),
                    "image/png",
                    sha('1'),
                    Some(4),
                    Some(4),
                ))
                .await
        );
        assert!(
            store
                .record(image_entry(
                    unpinned_id.clone(),
                    "image/png",
                    sha('2'),
                    Some(4),
                    Some(4),
                ))
                .await
        );
        assert_eq!(store.set_pinned(&pinned_id, true).await, PinResult::Changed);

        assert!(store.clear(true).await);
        assert_eq!(store.entries().len(), 1);
        assert_eq!(store.entries()[0].id, pinned_id);
        assert!(tokio::fs::try_exists(&pinned_img).await.unwrap());
        assert!(!tokio::fs::try_exists(&unpinned_img).await.unwrap());

        assert!(store.clear(false).await);
        assert!(store.entries().is_empty());
        assert!(!tokio::fs::try_exists(&pinned_img).await.unwrap());

        let _ = tokio::fs::remove_dir_all(&dir).await;
    }
}
