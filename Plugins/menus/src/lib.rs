//! Standalone sandboxed zero-unsafe `menus` plugin: walks the active
//! menu-bar-owning app's menu bar via `host.ax` (`root: "menu_bar"`) to serve
//! `@menus` live rows and performs `AXPress` on selection.

use std::sync::Arc;

use flash_plugin::{
    AxColumnarSnapshot, AxSnapshotRequest, BinaryValue, CallCtx, Context, Item, ItemBuilder,
    ItemsQueryParams, PerformOutcome, PerformParams, Plugin,
};
use tokio::sync::{Mutex, broadcast};

pub const SOURCE_NAME: &str = "menus.items";
pub const SNAPSHOT_MAX_NODES: u32 = 3_000;
pub const MAX_DEPTH: usize = 4;
pub const MAX_VISITED: usize = 2_500;
pub const PATH_SEPARATOR: &str = " › ";
const STALE_HANDLE_ERROR: &str = "stale ax handle";

/// Standalone menu-bar plugin. Coalesces concurrent `@menus` / prewarm walks
/// onto one `host.ax` snapshot while subsequent explicit `@menus` queries still
/// snapshot fresh handles.
#[derive(Default)]
pub struct MenusPlugin {
    in_flight: Mutex<Option<broadcast::Sender<Arc<Vec<Item>>>>>,
}

impl Plugin for MenusPlugin {
    fn id(&self) -> &'static str {
        "menus"
    }

    async fn query(&self, call: CallCtx, params: ItemsQueryParams) -> Result<Vec<Item>, String> {
        if params.source.as_deref() != Some(SOURCE_NAME) {
            return Ok(Vec::new());
        }
        let mut maybe_rx = None;
        let tx = {
            let mut guard = self.in_flight.lock().await;
            if let Some(existing) = guard.as_ref() {
                maybe_rx = Some(existing.subscribe());
                None
            } else {
                let (tx, _) = broadcast::channel(1);
                *guard = Some(tx.clone());
                Some(tx)
            }
        };

        if let Some(mut rx) = maybe_rx {
            return Ok(rx
                .recv()
                .await
                .map(|items| (*items).clone())
                .unwrap_or_default());
        }

        let tx = tx.expect("leader branch owns sender");
        let rows = fetch_menu_rows(call.ctx()).await;
        {
            let mut guard = self.in_flight.lock().await;
            *guard = None;
        }
        let _ = tx.send(Arc::new(rows.clone()));
        Ok(rows)
    }

    async fn perform(&self, call: CallCtx, req: PerformParams) -> PerformOutcome {
        let PerformParams::Resolve { item, .. } = req else {
            return PerformOutcome::unhandled();
        };
        let Some(handle) = item
            .metadata
            .as_ref()
            .and_then(|m| m.get("payload"))
            .and_then(|raw| raw.parse::<u64>().ok())
        else {
            return PerformOutcome::fail("unknown menu item");
        };
        let row_pid = item
            .metadata
            .as_ref()
            .and_then(|m| m.get("pid"))
            .and_then(|raw| raw.parse::<i32>().ok());
        match call.ctx().host().ax_perform(handle, Some("AXPress")).await {
            Ok(()) => {
                let mut outcome = PerformOutcome::ok();
                if let Some(pid) = row_pid {
                    outcome = outcome.target_pid(pid);
                }
                outcome
            }
            Err(error) if error.0 == STALE_HANDLE_ERROR => {
                PerformOutcome::fail("menu item is gone: search @menus again")
            }
            Err(error) => {
                call.ctx()
                    .warn(format!("[menu] press unconfirmed: {}", error.0));
                PerformOutcome::unhandled()
            }
        }
    }
}

async fn fetch_menu_rows(ctx: &Context) -> Vec<Item> {
    let mut request = AxSnapshotRequest::menu_bar(None);
    request.follow = Some(vec!["AXChildren".to_string()]);
    request.collect = Some(vec![
        "AXRole".to_string(),
        "AXTitle".to_string(),
        "AXEnabled".to_string(),
        "AXDescription".to_string(),
    ]);
    request.max_nodes = Some(SNAPSHOT_MAX_NODES);

    let snapshot = match ctx.host().ax_snapshot(request).await {
        Ok(snapshot) => snapshot,
        Err(error) => {
            ctx.warn(format!("[menu] snapshot failed: {}", error.0));
            return Vec::new();
        }
    };
    let Some(pid) = snapshot.pid else {
        return Vec::new();
    };
    let Some(tree) = MenuBarTree::from_snapshot(&snapshot, SNAPSHOT_MAX_NODES as usize) else {
        ctx.warn("[menu] snapshot failed: malformed snapshot node");
        return Vec::new();
    };
    let items = tree.items();
    items
        .into_iter()
        .map(|item| {
            ItemBuilder::new(SOURCE_NAME, item.title)
                .kind("plugin")
                .pid(pid)
                .payload(item.handle.to_string())
                .finishes_command(true)
                .build()
        })
        .collect()
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct MenuItem {
    pub title: String,
    pub handle: u64,
}

#[derive(Clone, Copy, PartialEq, Eq)]
enum Role {
    Menu,
    MenuItem,
    MenuBarItem,
    Other,
}

impl Role {
    fn from_str(raw: &str) -> Self {
        match raw {
            "AXMenu" => Self::Menu,
            "AXMenuItem" => Self::MenuItem,
            "AXMenuBarItem" => Self::MenuBarItem,
            _ => Self::Other,
        }
    }
}

struct Node {
    handle: u64,
    role: Role,
    title: Option<String>,
    description: Option<String>,
    enabled: bool,
    children: Vec<usize>,
}

pub struct MenuBarTree {
    nodes: Vec<Node>,
    root_indices: Vec<usize>,
    /// Nodes at index `< expanded` had their children visited before any
    /// `max_nodes` BFS budget cutoff.
    expanded: usize,
}

impl MenuBarTree {
    pub fn from_snapshot(snapshot: &AxColumnarSnapshot, max_nodes: usize) -> Option<Self> {
        let count = snapshot.handles.len();
        if snapshot.roles.len() != count
            || snapshot.titles.len() != count
            || snapshot.parents.len() != count
            || snapshot.enabled.len() != count
        {
            return None;
        }
        let descriptions = snapshot
            .extra
            .as_ref()
            .and_then(|map| map.get("AXDescription"))
            .filter(|col| col.len() == count);

        let mut nodes = Vec::with_capacity(count);
        let mut root_indices = Vec::new();
        let mut last_parent: Option<usize> = None;

        for idx in 0..count {
            let description = descriptions.and_then(|col| match col[idx].as_ref() {
                Some(BinaryValue::String(s)) => Some(s.clone()),
                _ => None,
            });
            nodes.push(Node {
                handle: snapshot.handles[idx],
                role: Role::from_str(&snapshot.roles[idx]),
                title: snapshot.titles[idx].clone(),
                description,
                enabled: snapshot.enabled[idx].unwrap_or(true),
                children: Vec::new(),
            });
            let parent = snapshot.parents[idx];
            if parent < 0 {
                root_indices.push(idx);
                last_parent = None;
            } else {
                let parent_idx = usize::try_from(parent).ok()?;
                if parent_idx >= idx {
                    return None;
                }
                nodes[parent_idx].children.push(idx);
                last_parent = Some(parent_idx);
            }
        }

        let expanded = if count >= max_nodes {
            last_parent.unwrap_or(0)
        } else {
            count
        };

        Some(Self {
            nodes,
            root_indices,
            expanded,
        })
    }

    pub fn items(&self) -> Vec<MenuItem> {
        if self.nodes.is_empty() {
            return Vec::new();
        }
        let mut out = Vec::new();
        let mut visited = 0usize;
        let mut path = Vec::new();

        for (root_offset, &root_index) in self.root_indices.iter().enumerate() {
            let is_extras_bar = root_offset > 0;
            for (item_offset, &bar_item) in self.nodes[root_index].children.iter().enumerate() {
                let node = &self.nodes[bar_item];
                let fallback_title = (!is_extras_bar && item_offset == 0).then_some("Apple");
                let Some(title) = trimmed_title(node.title.as_deref())
                    .or_else(|| {
                        if is_extras_bar {
                            trimmed_title(node.description.as_deref())
                        } else {
                            None
                        }
                    })
                    .or(fallback_title)
                else {
                    continue;
                };
                path.clear();
                if is_extras_bar {
                    let has_submenu = node
                        .children
                        .iter()
                        .any(|&child| self.nodes[child].role == Role::Menu);
                    if !has_submenu {
                        if node.enabled && bar_item < self.expanded {
                            out.push(MenuItem {
                                title: format!("Status Bar{PATH_SEPARATOR}{title}"),
                                handle: node.handle,
                            });
                        }
                        continue;
                    }
                    path.push("Status Bar".to_string());
                }
                path.push(title.to_string());
                self.descend(bar_item, &mut path, 1, &mut visited, &mut out);
            }
        }

        out
    }

    fn descend(
        &self,
        parent: usize,
        path: &mut Vec<String>,
        depth: usize,
        visited: &mut usize,
        out: &mut Vec<MenuItem>,
    ) {
        if depth > MAX_DEPTH || *visited >= MAX_VISITED {
            return;
        }
        for &child in &self.nodes[parent].children {
            *visited += 1;
            if *visited >= MAX_VISITED {
                return;
            }
            let node = &self.nodes[child];
            match node.role {
                Role::Menu => self.descend(child, path, depth, visited, out),
                Role::MenuItem | Role::MenuBarItem => {
                    let Some(title) = trimmed_title(node.title.as_deref()) else {
                        continue;
                    };
                    let submenus: Vec<usize> = node
                        .children
                        .iter()
                        .copied()
                        .filter(|&c| self.nodes[c].role == Role::Menu)
                        .collect();
                    path.push(title.to_string());
                    if submenus.is_empty() {
                        if node.role == Role::MenuItem && node.enabled && child < self.expanded {
                            out.push(MenuItem {
                                title: path.join(PATH_SEPARATOR),
                                handle: node.handle,
                            });
                        }
                    } else {
                        for submenu in submenus {
                            self.descend(submenu, path, depth + 1, visited, out);
                        }
                    }
                    path.pop();
                }
                Role::Other => continue,
            }
        }
    }
}

/// Trims horizontal spaces (matching `NSCharacterSet.whitespaces`, leaving
/// `\n`/`\r` intact).
fn trimmed_title(raw: Option<&str>) -> Option<&str> {
    let raw = raw?;
    let trimmed = raw.trim_matches(is_horizontal_space);
    (!trimmed.is_empty()).then_some(trimmed)
}

fn is_horizontal_space(ch: char) -> bool {
    matches!(
        ch as u32,
        0x0009 | 0x0020 | 0x00A0 | 0x1680 | 0x2000..=0x200A | 0x202F | 0x205F | 0x3000
    )
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::collections::BTreeMap;

    fn sample_snapshot() -> AxColumnarSnapshot {
        // 0: AXMenuBar (root)
        // 1: Apple (AXMenuBarItem, parent 0)
        // 2: File (AXMenuBarItem, parent 0)
        // 3: View (AXMenuBarItem, parent 0, no menu)
        // 4: AXMenu (parent 1)
        // 5: About This Mac (AXMenuItem, parent 4)
        // 6: AXMenu (parent 2)
        // 7: New Tab (AXMenuItem, parent 6)
        // 8: Close All (AXMenuItem disabled, parent 6)
        // 9: " Export " (AXMenuItem, parent 6)
        // 10: AXMenu (parent 9)
        // 11: PDF… (AXMenuItem, parent 10)
        // 12: PNG… (AXMenuItem, parent 10)
        AxColumnarSnapshot {
            pid: Some(42),
            handles: (100..113).collect(),
            roles: vec![
                "AXMenuBar".into(),
                "AXMenuBarItem".into(),
                "AXMenuBarItem".into(),
                "AXMenuBarItem".into(),
                "AXMenu".into(),
                "AXMenuItem".into(),
                "AXMenu".into(),
                "AXMenuItem".into(),
                "AXMenuItem".into(),
                "AXMenuItem".into(),
                "AXMenu".into(),
                "AXMenuItem".into(),
                "AXMenuItem".into(),
            ],
            titles: vec![
                None,
                None, // Apple fallback
                Some("File".into()),
                Some("View".into()),
                None,
                Some("About This Mac".into()),
                None,
                Some("New Tab".into()),
                Some("Close All".into()),
                Some(" Export ".into()),
                None,
                Some("PDF…".into()),
                Some("PNG…".into()),
            ],
            frames: vec![None; 13],
            parents: vec![-1, 0, 0, 0, 1, 4, 2, 6, 6, 6, 9, 10, 10],
            enabled: vec![
                None,
                Some(true),
                Some(true),
                Some(true),
                Some(true),
                Some(true),
                Some(true),
                Some(true),
                Some(false),
                Some(true),
                Some(true),
                Some(true),
                Some(true),
            ],
            extra: None,
        }
    }

    #[test]
    fn walks_menu_bar_in_order_skipping_disabled_and_empty_menus() {
        let tree = MenuBarTree::from_snapshot(&sample_snapshot(), SNAPSHOT_MAX_NODES as usize)
            .expect("valid tree");
        let titles: Vec<String> = tree.items().into_iter().map(|i| i.title).collect();
        assert_eq!(
            titles,
            vec![
                "Apple › About This Mac",
                "File › New Tab",
                "File › Export › PDF…",
                "File › Export › PNG…",
            ]
        );
    }

    #[test]
    fn walks_status_bar_extras_with_description_fallback() {
        let mut extra = BTreeMap::new();
        extra.insert(
            "AXDescription".to_string(),
            vec![None, None, Some(BinaryValue::String("Wi-Fi".into()))],
        );
        let snap = AxColumnarSnapshot {
            pid: Some(7),
            handles: vec![1, 2, 3],
            roles: vec![
                "AXMenuBar".into(),
                "AXMenuBar".into(),
                "AXMenuBarItem".into(),
            ],
            titles: vec![None, None, None],
            frames: vec![None; 3],
            parents: vec![-1, -1, 1],
            enabled: vec![None, None, Some(true)],
            extra: Some(extra),
        };
        let tree = MenuBarTree::from_snapshot(&snap, 100).expect("valid tree");
        assert_eq!(
            tree.items(),
            vec![MenuItem {
                title: "Status Bar › Wi-Fi".into(),
                handle: 3,
            }]
        );
    }
}
