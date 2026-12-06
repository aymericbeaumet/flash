//! Thin client over the host's Protocol v1 Accessibility broker (`host.ax`,
//! the `accessibility` capability). The broker walks a subtree and hands back
//! a columnar [`AxColumnarSnapshot`] with opaque handles; which nodes are tabs
//! is the caller's call.

use std::collections::{BTreeMap, HashMap};
use std::sync::{Arc, LazyLock, Mutex, Weak};
use std::time::{Duration, Instant};

use flash_plugin::{AxColumnarSnapshot, AxSnapshotRequest, BinaryValue, Context, LogLevel};

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct AxNode {
    pub handle: u64,
    pub parent: Option<u64>,
    /// Index of the `AXWindows` root this node was reached from.
    pub root: usize,
    pub attrs: BTreeMap<String, String>,
}

impl AxNode {
    pub fn attr(&self, name: &str) -> Option<&str> {
        self.attrs.get(name).map(String::as_str)
    }

    /// Boolean attributes arrive as `NSNumber` strings (`"1"` / `"0"`).
    pub fn flag(&self, name: &str) -> bool {
        matches!(
            self.attr(name).map(str::to_ascii_lowercase).as_deref(),
            Some("1" | "true" | "yes")
        )
    }
}

/// Convert a columnar `AxColumnarSnapshot` into flat [`AxNode`] entries,
/// translating row-index `parents` into parent handles and derived `AXWindows`
/// root indices.
pub fn nodes_from_columnar(snapshot: &AxColumnarSnapshot) -> Vec<AxNode> {
    let n = snapshot.handles.len();
    if n == 0 {
        return Vec::new();
    }

    // Assign sequential root indices (0, 1, ...) to rows with parent == -1,
    // then resolve every descendant's root by walking parent row indices.
    let mut root_of: Vec<Option<usize>> = vec![None; n];
    let mut next_root = 0usize;
    for (i, &p) in snapshot.parents.iter().enumerate() {
        if p < 0 {
            root_of[i] = Some(next_root);
            next_root += 1;
        }
    }
    let mut chain = Vec::new();
    for i in 0..n {
        if root_of[i].is_some() {
            continue;
        }
        chain.clear();
        let mut cur = i;
        let resolved = loop {
            if let Some(root) = root_of[cur] {
                break root;
            }
            chain.push(cur);
            if chain.len() > n {
                break 0;
            }
            let p = snapshot.parents[cur];
            if p < 0 {
                break 0;
            }
            let next = p as usize;
            if next >= n {
                break 0;
            }
            cur = next;
        };
        for &idx in &chain {
            root_of[idx] = Some(resolved);
        }
    }

    let mut nodes = Vec::with_capacity(n);
    for i in 0..n {
        let handle = snapshot.handles[i];
        let parent = snapshot
            .parents
            .get(i)
            .copied()
            .and_then(|p| usize::try_from(p).ok())
            .and_then(|idx| snapshot.handles.get(idx).copied());
        let root = root_of[i].unwrap_or(0);
        let mut attrs = BTreeMap::new();
        if let Some(role) = snapshot.roles.get(i)
            && !role.is_empty()
        {
            attrs.insert("AXRole".to_owned(), role.clone());
        }
        if let Some(Some(title)) = snapshot.titles.get(i) {
            attrs.insert("AXTitle".to_owned(), title.clone());
        }
        if let Some(Some(enabled)) = snapshot.enabled.get(i) {
            attrs.insert(
                "AXEnabled".to_owned(),
                if *enabled { "1" } else { "0" }.to_owned(),
            );
        }
        if let Some(extra) = &snapshot.extra {
            for (key, col) in extra {
                if let Some(Some(value)) = col.get(i)
                    && let Some(text) = wire_to_attr_string(value)
                {
                    attrs.insert(key.clone(), text);
                }
            }
        }
        nodes.push(AxNode {
            handle,
            parent,
            root,
            attrs,
        });
    }
    nodes
}

fn wire_to_attr_string(value: &BinaryValue) -> Option<String> {
    match value {
        BinaryValue::String(s) => Some(s.clone()),
        BinaryValue::Bool(b) => Some(if *b { "1" } else { "0" }.to_owned()),
        BinaryValue::Int(v) => Some(v.to_string()),
        BinaryValue::Uint(v) => Some(v.to_string()),
        BinaryValue::Float(v) => Some(v.to_string()),
        _ => None,
    }
}

/// Walk `pid`'s `AXWindows` breadth-first, reading `collect` on every node
/// and not descending below `prune_roles`. `None` when the broker refuses
/// (no grant, app gone, timeout): a failed walk, not an empty one.
pub async fn snapshot(
    ctx: &Context,
    pid: i32,
    collect: &[&str],
    max_nodes: u32,
    prune_roles: &[&str],
) -> Option<Vec<AxNode>> {
    let request = AxSnapshotRequest::windows(pid)
        .collect(collect)
        .max_nodes(max_nodes)
        .prune_roles(prune_roles);
    match ctx.host().ax_snapshot(request).await {
        Ok(snapshot) => Some(nodes_from_columnar(&snapshot)),
        Err(error) => {
            ctx.log(
                failure_level(pid, error.message(), Instant::now()),
                format!("[firefox] host.ax snapshot failed pid={pid} error={error}"),
            );
            None
        }
    }
}

/// One warning per pid and error per window: a Firefox whose walks keep
/// failing would otherwise warn on every refresh (the listing's own failure
/// streak is logged once by the caller).
const FAILURE_WARNING_WINDOW: Duration = Duration::from_secs(60);
static FAILURE_WARNINGS: LazyLock<Mutex<HashMap<(i32, String), Instant>>> =
    LazyLock::new(|| Mutex::new(HashMap::new()));

fn failure_level(pid: i32, error: &str, now: Instant) -> LogLevel {
    let mut warnings = FAILURE_WARNINGS
        .lock()
        .unwrap_or_else(|poisoned| poisoned.into_inner());
    warnings.retain(|_, last| now.duration_since(*last) < FAILURE_WARNING_WINDOW);
    let key = (pid, error.to_string());
    if warnings.contains_key(&key) {
        return LogLevel::Debug;
    }
    warnings.insert(key, now);
    LogLevel::Warn
}

/// Per-pid AX session lock. The broker purges a pid's handles at the start of
/// every `host.ax` snapshot, so a snapshot and the presses that use its
/// handles must never interleave with another snapshot of the same pid.
/// Different pids have independent handle tables and run concurrently.
static SESSIONS: LazyLock<Mutex<HashMap<i32, Weak<tokio::sync::Mutex<()>>>>> =
    LazyLock::new(|| Mutex::new(HashMap::new()));

pub fn session(pid: i32) -> Arc<tokio::sync::Mutex<()>> {
    let mut sessions = SESSIONS
        .lock()
        .unwrap_or_else(|poisoned| poisoned.into_inner());
    sessions.retain(|_, session| session.strong_count() > 0);
    if let Some(session) = sessions.get(&pid).and_then(Weak::upgrade) {
        return session;
    }
    let session = Arc::new(tokio::sync::Mutex::new(()));
    sessions.insert(pid, Arc::downgrade(&session));
    session
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn repeated_walk_failures_warn_once_per_window() {
        // A pid no other test uses: the gate is process-wide.
        let pid = -4242;
        let start = Instant::now();
        assert_eq!(failure_level(pid, "timeout", start), LogLevel::Warn);
        let later = start + Duration::from_secs(10);
        assert_eq!(failure_level(pid, "timeout", later), LogLevel::Debug);
        assert_eq!(
            failure_level(pid, "app gone", later),
            LogLevel::Warn,
            "per error"
        );
        assert_eq!(
            failure_level(pid, "timeout", start + FAILURE_WARNING_WINDOW),
            LogLevel::Warn
        );
    }

    #[test]
    fn columnar_snapshot_derives_parent_handles_roots_and_extra_attrs() {
        let mut extra = BTreeMap::new();
        extra.insert(
            "AXMain".to_owned(),
            vec![
                Some(BinaryValue::String("0".into())),
                None,
                None,
                Some(BinaryValue::Bool(true)),
                None,
            ],
        );
        extra.insert(
            "AXURL".to_owned(),
            vec![
                None,
                None,
                Some(BinaryValue::String("https://docs.example/".into())),
                None,
                Some(BinaryValue::String("https://mail.example/".into())),
            ],
        );
        extra.insert(
            "AXSelected".to_owned(),
            vec![
                None,
                None,
                Some(BinaryValue::String("1".into())),
                None,
                Some(BinaryValue::Bool(false)),
            ],
        );

        let snapshot = AxColumnarSnapshot {
            pid: Some(99),
            handles: vec![10, 20, 30, 40, 50],
            roles: vec![
                "AXWindow".into(),
                "AXTabGroup".into(),
                "AXTab".into(),
                "AXWindow".into(),
                "AXTab".into(),
            ],
            titles: vec![
                Some("Docs — Mozilla Firefox".into()),
                None,
                Some("Docs".into()),
                Some("Mail".into()),
                Some("Inbox".into()),
            ],
            frames: vec![None; 5],
            parents: vec![-1, 0, 1, -1, 3],
            enabled: vec![Some(true), Some(true), Some(true), Some(true), Some(true)],
            extra: Some(extra),
        };

        let nodes = nodes_from_columnar(&snapshot);
        assert_eq!(nodes.len(), 5);
        // Window 0 (root 0) -> TabGroup (parent 10, root 0) -> Tab (parent 20, root 0)
        assert_eq!(
            (nodes[0].handle, nodes[0].parent, nodes[0].root),
            (10, None, 0)
        );
        assert!(!nodes[0].flag("AXMain"));
        assert_eq!(
            (nodes[1].handle, nodes[1].parent, nodes[1].root),
            (20, Some(10), 0)
        );
        assert_eq!(
            (nodes[2].handle, nodes[2].parent, nodes[2].root),
            (30, Some(20), 0)
        );
        assert_eq!(nodes[2].attr("AXTitle"), Some("Docs"));
        assert_eq!(nodes[2].attr("AXURL"), Some("https://docs.example/"));
        assert!(nodes[2].flag("AXSelected"));
        // Window 1 (root 1) -> Tab (parent 40, root 1)
        assert_eq!(
            (nodes[3].handle, nodes[3].parent, nodes[3].root),
            (40, None, 1)
        );
        assert!(nodes[3].flag("AXMain"));
        assert_eq!(
            (nodes[4].handle, nodes[4].parent, nodes[4].root),
            (50, Some(40), 1)
        );
        assert!(!nodes[4].flag("AXSelected"));
    }
}
