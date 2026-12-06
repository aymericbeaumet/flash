//! Keyed Plugin -> Host state store helpers:
//! - [`CatalogTable`]: hash-only delta differ emitting `state.set` / `state.patch`.
//! - [`StatusPublisher`]: hash-deduplicated status publisher tracking `core:status.observed`.

use std::collections::{BTreeMap, BTreeSet, HashMap};

use crate::generated::{
    Effect, Frame, Item, ItemIcon, ItemPriority, StatePatchPayload, StateSetPayload, StatusValue,
    constants,
};

// ---------------------------------------------------------------------------
// Deterministic zero-alloc 64-bit FNV-1a hasher
// ---------------------------------------------------------------------------

struct Fnv64(u64);

impl Fnv64 {
    const OFFSET: u64 = 0xcbf2_9ce4_8422_2325;
    const PRIME: u64 = 0x0000_0100_0000_01b3;

    fn new() -> Self {
        Self(Self::OFFSET)
    }

    fn write_bytes(&mut self, bytes: &[u8]) {
        self.write_u64(bytes.len() as u64);
        for &b in bytes {
            self.0 ^= u64::from(b);
            self.0 = self.0.wrapping_mul(Self::PRIME);
        }
    }

    fn write_u8(&mut self, v: u8) {
        self.0 ^= u64::from(v);
        self.0 = self.0.wrapping_mul(Self::PRIME);
    }

    fn write_u64(&mut self, v: u64) {
        for b in v.to_le_bytes() {
            self.0 ^= u64::from(b);
            self.0 = self.0.wrapping_mul(Self::PRIME);
        }
    }

    fn write_opt_str(&mut self, s: Option<&str>) {
        match s {
            Some(v) => {
                self.write_u8(1);
                self.write_bytes(v.as_bytes());
            }
            None => self.write_u8(0),
        }
    }

    fn finish(self) -> u64 {
        self.0
    }
}

pub fn hash_item(item: &Item) -> u64 {
    let mut h = Fnv64::new();
    h.write_bytes(item.id.as_bytes());
    h.write_opt_str(item.source.as_deref());
    h.write_bytes(item.title.as_bytes());
    h.write_opt_str(item.subtitle.as_deref());
    h.write_opt_str(item.url.as_deref());
    match &item.metadata {
        Some(meta) => {
            h.write_u8(1);
            h.write_u64(meta.len() as u64);
            for (k, v) in meta {
                h.write_bytes(k.as_bytes());
                h.write_bytes(v.as_bytes());
            }
        }
        None => h.write_u8(0),
    }
    match &item.effect {
        Some(Effect::CopyText { text }) => {
            h.write_u8(1);
            h.write_bytes(text.as_bytes());
        }
        Some(Effect::InsertText { text }) => {
            h.write_u8(2);
            h.write_bytes(text.as_bytes());
        }
        Some(Effect::Open { url }) => {
            h.write_u8(3);
            h.write_bytes(url.as_bytes());
        }
        None => h.write_u8(0),
    }
    h.write_opt_str(item.confirm.as_deref());
    h.write_u8(match item.priority {
        None => 0,
        Some(ItemPriority::Low) => 1,
        Some(ItemPriority::Normal) => 2,
        Some(ItemPriority::Important) => 3,
        Some(ItemPriority::Urgent) => 4,
    });
    match item.order {
        Some(order) => {
            h.write_u8(1);
            h.write_u64(u64::from(order));
        }
        None => h.write_u8(0),
    }
    match &item.icon {
        None => h.write_u8(0),
        Some(ItemIcon::Bundle {
            bundle_id,
            fallback_scheme,
        }) => {
            h.write_u8(1);
            h.write_bytes(bundle_id.as_bytes());
            h.write_opt_str(fallback_scheme.as_deref());
        }
        Some(ItemIcon::Bundles {
            bundle_ids,
            fallback_scheme,
        }) => {
            h.write_u8(2);
            h.write_u64(bundle_ids.len() as u64);
            for id in bundle_ids {
                h.write_bytes(id.as_bytes());
            }
            h.write_opt_str(fallback_scheme.as_deref());
        }
        Some(ItemIcon::Pid { pid, gui_only }) => {
            h.write_u8(3);
            h.write_u64(*pid as u64);
            h.write_u8(match gui_only {
                None => 0,
                Some(false) => 1,
                Some(true) => 2,
            });
        }
        Some(ItemIcon::File { path }) => {
            h.write_u8(4);
            h.write_bytes(path.as_bytes());
        }
        Some(ItemIcon::Scheme { scheme }) => {
            h.write_u8(5);
            h.write_bytes(scheme.as_bytes());
        }
        Some(ItemIcon::Terminal) => h.write_u8(6),
        Some(ItemIcon::Hidden) => h.write_u8(7),
    }
    h.write_opt_str(item.frecency_key.as_deref());
    match &item.variants {
        None => h.write_u8(0),
        Some(variants) => {
            h.write_u8(1);
            h.write_u64(variants.len() as u64);
            for (key, variant) in variants {
                h.write_bytes(key.as_bytes());
                h.write_opt_str(variant.confirm.as_deref());
                match &variant.effect {
                    Some(Effect::CopyText { text }) => {
                        h.write_u8(1);
                        h.write_bytes(text.as_bytes());
                    }
                    Some(Effect::InsertText { text }) => {
                        h.write_u8(2);
                        h.write_bytes(text.as_bytes());
                    }
                    Some(Effect::Open { url }) => {
                        h.write_u8(3);
                        h.write_bytes(url.as_bytes());
                    }
                    None => h.write_u8(0),
                }
                h.write_opt_str(variant.payload.as_deref());
            }
        }
    }
    h.finish()
}

pub fn hash_status_value(val: &StatusValue) -> u64 {
    let mut h = Fnv64::new();
    match val {
        StatusValue::Text { value } => {
            h.write_u8(1);
            h.write_bytes(value.as_bytes());
        }
        StatusValue::Carousel {
            prefix,
            lines,
            cycle_seconds,
        } => {
            h.write_u8(2);
            h.write_opt_str(prefix.as_deref());
            h.write_u64(u64::from(*cycle_seconds));
            h.write_u64(lines.len() as u64);
            for line in lines {
                h.write_bytes(line.as_bytes());
            }
        }
    }
    h.finish()
}

// ---------------------------------------------------------------------------
// CatalogTable — hash-only delta differ
// ---------------------------------------------------------------------------

/// Hash-only delta differ for `catalog:<source>` state keys.
///
/// Stores only `HashMap<id, u64>` per source — never retains a duplicate
/// `Vec<Item>` — and automatically emits `state.set` on first publish (or large
/// diffs above `PATCH_MAX_OPS`) and minimal `state.patch` deltas afterwards.
#[derive(Debug, Default)]
pub struct CatalogTable {
    sources: HashMap<String, HashMap<String, u64>>,
}

impl CatalogTable {
    pub fn new() -> Self {
        Self::default()
    }

    /// Reconcile `source` with `items` and produce the minimal wire frame
    /// (`state_set` or `state_patch`), or `None` if nothing changed.
    pub fn diff_frame(&mut self, source: &str, mut items: Vec<Item>) -> Option<Frame> {
        if items.len() > constants::quotas::CATALOG_ROWS {
            items.truncate(constants::quotas::CATALOG_ROWS);
        }
        // Ensure every item carries its source and deduplicate repeated IDs (first wins).
        let mut next_hashes: HashMap<String, u64> = HashMap::with_capacity(items.len());
        let mut deduped = Vec::with_capacity(items.len());
        for mut item in items {
            if item.source.is_none() {
                item.source = Some(source.to_owned());
            }
            if next_hashes.contains_key(&item.id) {
                continue;
            }
            let digest = hash_item(&item);
            next_hashes.insert(item.id.clone(), digest);
            deduped.push(item);
        }

        let Some(prev) = self.sources.get_mut(source) else {
            self.sources.insert(source.to_owned(), next_hashes);
            return Some(Frame::StateSet(StateSetPayload::Catalog {
                source: source.to_owned(),
                items: deduped,
            }));
        };

        let mut upsert = Vec::new();
        for item in &deduped {
            let digest = next_hashes[&item.id];
            if prev.get(&item.id) != Some(&digest) {
                upsert.push(item.clone());
            }
        }
        let mut remove = Vec::new();
        for old_id in prev.keys() {
            if !next_hashes.contains_key(old_id) {
                remove.push(old_id.clone());
            }
        }
        if upsert.is_empty() && remove.is_empty() {
            return None;
        }
        *prev = next_hashes;

        if upsert.len() + remove.len() <= constants::quotas::PATCH_MAX_OPS {
            remove.sort();
            Some(Frame::StatePatch(StatePatchPayload {
                source: source.to_owned(),
                upsert,
                remove,
            }))
        } else {
            Some(Frame::StateSet(StateSetPayload::Catalog {
                source: source.to_owned(),
                items: deduped,
            }))
        }
    }

    /// Clear `source` to an empty catalog if it had items (or was never published).
    pub fn clear_frame(&mut self, source: &str) -> Option<Frame> {
        self.diff_frame(source, Vec::new())
    }

    /// Number of currently tracked items in `source`.
    pub fn len(&self, source: &str) -> usize {
        self.sources.get(source).map_or(0, HashMap::len)
    }

    pub fn is_empty(&self, source: &str) -> bool {
        self.len(source) == 0
    }
}

// ---------------------------------------------------------------------------
// StatusPublisher — hash-deduplicated atomic status state
// ---------------------------------------------------------------------------

/// Tracks a plugin's status segments and `core:status.observed` membership.
///
/// Merges partial segment updates into the plugin's full status map (since
/// `state.set key="status"` replaces the plugin's whole segment map), while
/// suppressing frames whenever every updated segment's 64-bit hash is unchanged.
#[derive(Debug, Default)]
pub struct StatusPublisher {
    segments: BTreeMap<String, StatusValue>,
    hashes: HashMap<String, u64>,
    observed: Option<BTreeSet<String>>,
}

impl StatusPublisher {
    pub fn new() -> Self {
        Self::default()
    }

    /// Merge `entries` into the current segment map and return a `state_set`
    /// frame iff at least one segment's value changed.
    pub fn update_frame<K, V, I>(&mut self, entries: I) -> Option<Frame>
    where
        K: Into<String>,
        V: Into<StatusValue>,
        I: IntoIterator<Item = (K, V)>,
    {
        let mut changed = false;
        for (key, value) in entries {
            let key = key.into();
            let value = value.into();
            let digest = hash_status_value(&value);
            if self.hashes.get(&key) == Some(&digest) {
                continue;
            }
            self.hashes.insert(key.clone(), digest);
            self.segments.insert(key, value);
            changed = true;
        }
        if !changed {
            return None;
        }
        Some(Frame::StateSet(StateSetPayload::Status {
            segments: self.segments.clone(),
        }))
    }

    /// Record a `core:status.observed` update from the host.
    pub fn set_observed(&mut self, segments: Vec<String>) {
        self.observed = Some(segments.into_iter().collect());
    }

    /// Currently observed segment names (`None` before the host sends the first report).
    pub fn observed_segments(&self) -> Option<&BTreeSet<String>> {
        self.observed.as_ref()
    }

    /// Returns `true` if `segment` is observed or no report has arrived yet.
    pub fn is_observed(&self, segment: &str) -> bool {
        match &self.observed {
            None => true,
            Some(set) => set.contains(segment),
        }
    }
}

// ---------------------------------------------------------------------------
// Ergonomic conversions into wire `StatusValue`
// ---------------------------------------------------------------------------

impl StatusValue {
    /// Construct a wire text status segment from any string-like value.
    pub fn text(value: impl Into<String>) -> Self {
        Self::Text {
            value: value.into(),
        }
    }
}

impl From<String> for StatusValue {
    fn from(value: String) -> Self {
        Self::Text { value }
    }
}

impl From<&str> for StatusValue {
    fn from(value: &str) -> Self {
        Self::Text {
            value: value.to_owned(),
        }
    }
}

impl From<crate::status::Markup> for StatusValue {
    fn from(markup: crate::status::Markup) -> Self {
        Self::Text {
            value: markup.into_string(),
        }
    }
}

impl From<crate::status::StatusValue> for StatusValue {
    fn from(value: crate::status::StatusValue) -> Self {
        Self::Text {
            value: value.render_or_visible(),
        }
    }
}

impl From<crate::status::StatusCarousel> for StatusValue {
    fn from(carousel: crate::status::StatusCarousel) -> Self {
        let cycle_seconds = u32::try_from(carousel.cycle.as_secs().max(1)).unwrap_or(u32::MAX);
        Self::Carousel {
            prefix: Some(carousel.prefix.into_string()),
            lines: carousel
                .lines
                .into_iter()
                .map(|v| v.render_or_visible())
                .collect(),
            cycle_seconds,
        }
    }
}

impl From<crate::status::StatusSegment> for StatusValue {
    fn from(segment: crate::status::StatusSegment) -> Self {
        match segment {
            crate::status::StatusSegment::Value(v) => v.into(),
            crate::status::StatusSegment::Carousel(c) => c.into(),
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn item(id: &str, title: &str) -> Item {
        Item {
            id: id.into(),
            source: Some("demo.items".into()),
            title: title.into(),
            subtitle: None,
            url: None,
            metadata: None,
            effect: None,
            confirm: None,
            priority: None,
            order: None,
            icon: None,
            frecency_key: None,
            variants: None,
        }
    }

    #[test]
    fn catalog_table_emits_initial_set_then_minimal_patches_and_suppresses_noops() {
        let mut table = CatalogTable::new();
        let first = table
            .diff_frame("demo.items", vec![item("1", "One"), item("2", "Two")])
            .expect("initial set");
        assert!(matches!(
            first,
            Frame::StateSet(StateSetPayload::Catalog { ref source, .. }) if source == "demo.items"
        ));

        // Identical list emits nothing.
        assert!(
            table
                .diff_frame("demo.items", vec![item("1", "One"), item("2", "Two")])
                .is_none()
        );

        // One change + one removal emits a 2-op state_patch.
        let patch = table
            .diff_frame("demo.items", vec![item("1", "One!"), item("3", "Three")])
            .expect("delta patch");
        match patch {
            Frame::StatePatch(StatePatchPayload {
                source,
                upsert,
                remove,
            }) => {
                assert_eq!(source, "demo.items");
                assert_eq!(upsert.len(), 2);
                assert_eq!(remove, vec!["2"]);
            }
            other => panic!("expected StatePatch, got {other:?}"),
        }

        // Changing only `order` must emit a patch so preserve_order reorders take effect.
        let mut reordered_1 = item("1", "One!");
        reordered_1.order = Some(1);
        let mut reordered_3 = item("3", "Three");
        reordered_3.order = Some(0);
        let order_patch = table
            .diff_frame("demo.items", vec![reordered_3, reordered_1])
            .expect("order change patch");
        assert!(matches!(
            order_patch,
            Frame::StatePatch(StatePatchPayload { ref upsert, ref remove, .. })
                if upsert.len() == 2 && remove.is_empty()
        ));
    }

    #[test]
    fn status_publisher_merges_segments_and_suppresses_unchanged_updates() {
        let mut pub_ = StatusPublisher::new();
        let f1 = pub_
            .update_frame([("cpu", "10%"), ("mem", "40%")])
            .expect("first update");
        assert!(matches!(
            f1,
            Frame::StateSet(StateSetPayload::Status { .. })
        ));
        assert!(pub_.update_frame([("cpu", "10%")]).is_none());

        // Partial update keeps "mem" intact while updating "cpu".
        let f2 = pub_.update_frame([("cpu", "12%")]).expect("partial update");
        match f2 {
            Frame::StateSet(StateSetPayload::Status { segments }) => {
                assert_eq!(segments.len(), 2);
                assert_eq!(
                    segments["cpu"],
                    StatusValue::Text {
                        value: "12%".into()
                    }
                );
                assert_eq!(
                    segments["mem"],
                    StatusValue::Text {
                        value: "40%".into()
                    }
                );
            }
            other => panic!("unexpected {other:?}"),
        }
    }
}
