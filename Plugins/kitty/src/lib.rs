//! Direct screen-text hint and text-grid plugin for Kitty.
//!
//! Runs at priority 15 (strictly below `tmux`'s 20) with `fallback_on_empty`,
//! so a tmux session attached inside Kitty is handled by `tmux` first while
//! plain Kitty tabs and split layouts receive pane chips, link chips and the
//! `s` letter-search text grid directly via `kitten @`.

use std::collections::HashMap;
use std::sync::Arc;
use std::time::Duration;

use flash_plugin::{
    CallCtx, HintsCollectParams, HintsCollectReply, HintsTextGridParams, HintsTextGridReply, Plugin,
};
use flash_terminal_common::cli::{find_binary, run_local};
use flash_terminal_common::grid::{
    NativeGrid, NativePane, hints_from_native_grid, text_grid_from_native_grid,
};
use serde::Deserialize;

pub const KITTY_BUNDLE_ID: &str = "net.kovidgoyal.kitty";
const CLI_TIMEOUT: Duration = Duration::from_secs(2);
const LOG_PREFIX: &str = "kitty";

async fn find_kitten() -> Option<String> {
    find_binary("/Applications/kitty.app/Contents/MacOS/kitten", "kitten").await
}

#[derive(Deserialize)]
struct KittyOsWindow {
    #[serde(default)]
    is_focused: bool,
    #[serde(default)]
    is_active: bool,
    #[serde(default)]
    tabs: Vec<KittyTab>,
}

#[derive(Deserialize)]
struct KittyTab {
    #[serde(default)]
    is_focused: bool,
    #[serde(default)]
    is_active: bool,
    #[serde(default)]
    layout: String,
    #[serde(default)]
    layout_state: serde_json::Value,
    #[serde(default)]
    windows: Vec<KittyWindow>,
}

#[derive(Deserialize)]
struct KittyWindow {
    id: u64,
    #[serde(default)]
    is_focused: bool,
    #[serde(default)]
    is_active: bool,
    #[serde(default)]
    lines: usize,
    #[serde(default)]
    columns: usize,
}

async fn path_exists(path: &str) -> bool {
    tokio::fs::metadata(path).await.is_ok()
}

async fn resolve_kitty_socket_from(
    listen_on: Option<&str>,
    pid: i64,
    tmpdir: Option<&str>,
) -> Option<String> {
    if let Some(listen_on) = listen_on.map(str::trim).filter(|s| !s.is_empty()) {
        if let Some(raw_path) = listen_on.strip_prefix("unix:") {
            let trimmed = raw_path.strip_prefix('@').unwrap_or(raw_path);
            if raw_path.starts_with('@') {
                return Some(listen_on.to_string());
            }
            if path_exists(trimmed).await {
                return Some(format!("unix:{trimmed}"));
            }
            let with_pid = format!("{trimmed}-{pid}");
            if path_exists(&with_pid).await {
                return Some(format!("unix:{with_pid}"));
            }
            return None;
        }
        return Some(listen_on.to_string());
    }

    let mut candidates = vec![
        format!("/tmp/kitty-{pid}"),
        format!("/tmp/mykitty-{pid}"),
        "/tmp/kitty".to_string(),
    ];
    if let Some(dir) = tmpdir
        .map(|d| d.trim_end_matches('/'))
        .filter(|d| !d.is_empty() && *d != "/tmp")
    {
        candidates.push(format!("{dir}/kitty-{pid}"));
        candidates.push(format!("{dir}/kitty"));
    }
    for candidate in candidates {
        if path_exists(&candidate).await {
            return Some(format!("unix:{candidate}"));
        }
    }
    None
}

async fn discover_kitty_socket(pid: i64) -> Option<String> {
    let listen_on = std::env::var("KITTY_LISTEN_ON").ok();
    let tmpdir = std::env::var("TMPDIR").ok();
    resolve_kitty_socket_from(listen_on.as_deref(), pid, tmpdir.as_deref()).await
}

fn measure_kitty_pair(
    node: &serde_json::Value,
    by_id: &HashMap<u64, &KittyWindow>,
) -> Option<(usize, usize)> {
    if let Some(id) = node.as_u64() {
        let win = by_id.get(&id)?;
        return Some((win.columns, win.lines));
    }
    let obj = node.as_object()?;
    let horizontal = obj.get("horizontal").and_then(serde_json::Value::as_bool)?;
    let one = obj.get("one")?;
    let two = obj.get("two");
    let (w1, h1) = measure_kitty_pair(one, by_id)?;
    let Some(two) = two else {
        return Some((w1, h1));
    };
    let (w2, h2) = measure_kitty_pair(two, by_id)?;
    if horizontal {
        Some((w1 + w2, h1.max(h2)))
    } else {
        Some((w1.max(w2), h1 + h2))
    }
}

fn place_kitty_pair(
    node: &serde_json::Value,
    by_id: &HashMap<u64, &KittyWindow>,
    left: usize,
    top: usize,
    out: &mut Vec<NativePane>,
) -> Option<()> {
    if let Some(id) = node.as_u64() {
        let win = by_id.get(&id)?;
        out.push(NativePane {
            id: win.id.to_string(),
            left,
            top,
            cols: win.columns,
            rows: win.lines,
            text: None,
        });
        return Some(());
    }
    let obj = node.as_object()?;
    let horizontal = obj.get("horizontal").and_then(serde_json::Value::as_bool)?;
    let one = obj.get("one")?;
    let (w1, h1) = measure_kitty_pair(one, by_id)?;
    place_kitty_pair(one, by_id, left, top, out)?;
    if let Some(two) = obj.get("two") {
        let (next_left, next_top) = if horizontal {
            (left + w1, top)
        } else {
            (left, top + h1)
        };
        place_kitty_pair(two, by_id, next_left, next_top, out)?;
    }
    Some(())
}

fn select_kitty_layout(raw_json: &str) -> Option<NativeGrid> {
    let os_windows: Vec<KittyOsWindow> = serde_json::from_str(raw_json).ok()?;
    let os_window = os_windows
        .iter()
        .find(|w| w.is_focused)
        .or_else(|| os_windows.iter().find(|w| w.is_active))
        .or_else(|| os_windows.first())?;
    let tab = os_window
        .tabs
        .iter()
        .find(|t| t.is_focused)
        .or_else(|| os_window.tabs.iter().find(|t| t.is_active))
        .or_else(|| os_window.tabs.first())?;

    let valid: Vec<&KittyWindow> = tab
        .windows
        .iter()
        .filter(|w| w.columns > 0 && w.lines > 0)
        .collect();
    if valid.is_empty() {
        return None;
    }

    let panes: Vec<NativePane> = if valid.len() == 1 || tab.layout == "stack" {
        let active = valid
            .iter()
            .find(|w| w.is_focused)
            .or_else(|| valid.iter().find(|w| w.is_active))
            .copied()
            .unwrap_or(valid[0]);
        vec![NativePane {
            id: active.id.to_string(),
            left: 0,
            top: 0,
            cols: active.columns,
            rows: active.lines,
            text: None,
        }]
    } else if tab.layout == "splits"
        && let Some(pairs) = tab.layout_state.get("pairs")
    {
        let by_id: HashMap<u64, &KittyWindow> = valid.iter().map(|w| (w.id, *w)).collect();
        let mut placed = Vec::with_capacity(valid.len());
        place_kitty_pair(pairs, &by_id, 0, 0, &mut placed)?;
        placed
    } else if tab.layout == "horizontal"
        || (tab.layout != "vertical" && valid.iter().all(|w| w.lines == valid[0].lines))
    {
        let mut left = 0usize;
        valid
            .into_iter()
            .map(|w| {
                let pane = NativePane {
                    id: w.id.to_string(),
                    left,
                    top: 0,
                    cols: w.columns,
                    rows: w.lines,
                    text: None,
                };
                left += w.columns;
                pane
            })
            .collect()
    } else if tab.layout == "vertical" || valid.iter().all(|w| w.columns == valid[0].columns) {
        let mut top = 0usize;
        valid
            .into_iter()
            .map(|w| {
                let pane = NativePane {
                    id: w.id.to_string(),
                    left: 0,
                    top,
                    cols: w.columns,
                    rows: w.lines,
                    text: None,
                };
                top += w.lines;
                pane
            })
            .collect()
    } else {
        return None;
    };

    let columns = panes.iter().map(|p| p.left + p.cols).max().unwrap_or(0);
    let rows = panes.iter().map(|p| p.top + p.rows).max().unwrap_or(0);
    if columns == 0 || rows == 0 {
        return None;
    }
    Some(NativeGrid {
        provider: "kitty",
        columns,
        rows,
        panes,
    })
}

async fn capture_kitty_grid(kitten_path: &str, to: &str) -> Option<NativeGrid> {
    let ls_argv = vec![
        kitten_path.to_string(),
        "@".to_string(),
        "--to".to_string(),
        to.to_string(),
        "ls".to_string(),
    ];
    let ls_result = run_local(LOG_PREFIX, &ls_argv, CLI_TIMEOUT).await;
    if !ls_result.ok {
        return None;
    }
    let mut grid = select_kitty_layout(&ls_result.stdout)?;

    let mut tasks = tokio::task::JoinSet::new();
    for (idx, pane) in grid.panes.iter().enumerate() {
        let argv = vec![
            kitten_path.to_string(),
            "@".to_string(),
            "--to".to_string(),
            to.to_string(),
            "get-text".to_string(),
            "--match".to_string(),
            format!("id:{}", pane.id),
            "--extent=screen".to_string(),
            "--ansi".to_string(),
        ];
        tasks.spawn(async move {
            let result = run_local(LOG_PREFIX, &argv, CLI_TIMEOUT).await;
            (idx, result.ok.then_some(result.stdout))
        });
    }
    while let Some(joined) = tasks.join_next().await {
        if let Ok((idx, text)) = joined {
            grid.panes[idx].text = text;
        }
    }
    Some(grid)
}

#[derive(Clone, Default)]
pub struct Kitty {
    kitten_path: Arc<tokio::sync::OnceCell<Option<String>>>,
}

impl Kitty {
    async fn resolved_kitten_path(&self) -> Option<&str> {
        self.kitten_path.get_or_init(find_kitten).await.as_deref()
    }

    async fn capture_grid(&self, bundle_id: &str, pid: i64) -> Option<NativeGrid> {
        if bundle_id != KITTY_BUNDLE_ID || pid <= 0 {
            return None;
        }
        let to = discover_kitty_socket(pid).await?;
        let kitten = self.resolved_kitten_path().await?;
        capture_kitty_grid(kitten, &to).await
    }

    async fn hints_for_context(&self, req: &HintsCollectParams) -> HintsCollectReply {
        if req.pid <= 0 {
            return HintsCollectReply {
                targets: vec![],
                context_pid: None,
            };
        }
        let empty = HintsCollectReply {
            targets: vec![],
            context_pid: Some(req.pid),
        };
        if req.front_window_frame.width <= 0.0 || req.front_window_frame.height <= 0.0 {
            return empty;
        }
        let Some(grid) = self
            .capture_grid(req.bundle_id.as_str(), i64::from(req.pid))
            .await
        else {
            return empty;
        };
        hints_from_native_grid(&grid, req.pid, &req.front_window_frame)
    }

    async fn text_grid_for_context(&self, req: &HintsTextGridParams) -> Option<HintsTextGridReply> {
        let grid = self
            .capture_grid(req.bundle_id.as_str(), i64::from(req.pid))
            .await?;
        let window = (req.front_window_frame.width > 0.0 && req.front_window_frame.height > 0.0)
            .then_some(&req.front_window_frame);
        text_grid_from_native_grid(&grid, window)
    }
}

pub fn plugin() -> Kitty {
    Kitty::default()
}

impl Plugin for Kitty {
    fn id(&self) -> &'static str {
        "kitty"
    }

    async fn hints(&self, _call: CallCtx, params: HintsCollectParams) -> HintsCollectReply {
        self.hints_for_context(&params).await
    }

    async fn text_grid(
        &self,
        _call: CallCtx,
        params: HintsTextGridParams,
    ) -> Option<HintsTextGridReply> {
        self.text_grid_for_context(&params).await
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    use flash_plugin::Rect;
    use flash_terminal_common::test_support::ExecutableFixture;

    #[test]
    fn kitty_layout_handles_single_stack_splits_and_horizontal_vertical() {
        // Splits layout with nested horizontal + vertical pairs.
        let splits_json = r#"[{
            "id": 1, "is_focused": true, "is_active": true,
            "tabs": [{
                "id": 1, "is_focused": true, "is_active": true,
                "layout": "splits",
                "layout_state": {
                    "pairs": {
                        "horizontal": true,
                        "one": 1,
                        "two": {"horizontal": false, "one": 2, "two": 3}
                    }
                },
                "windows": [
                    {"id": 1, "is_focused": true, "is_active": true, "lines": 20, "columns": 40},
                    {"id": 2, "is_focused": false, "is_active": false, "lines": 10, "columns": 40},
                    {"id": 3, "is_focused": false, "is_active": false, "lines": 10, "columns": 40}
                ]
            }]
        }]"#;
        let splits = select_kitty_layout(splits_json).expect("kitty splits");
        assert_eq!((splits.columns, splits.rows), (80, 20));
        assert_eq!(splits.panes.len(), 3);
        assert_eq!((splits.panes[0].left, splits.panes[0].top), (0, 0));
        assert_eq!((splits.panes[1].left, splits.panes[1].top), (40, 0));
        assert_eq!((splits.panes[2].left, splits.panes[2].top), (40, 10));

        // Stack layout keeps only the focused window.
        let stack_json = r#"[{
            "id": 1, "is_focused": true, "is_active": true,
            "tabs": [{
                "id": 1, "is_focused": true, "is_active": true,
                "layout": "stack",
                "windows": [
                    {"id": 1, "is_focused": false, "is_active": false, "lines": 20, "columns": 80},
                    {"id": 2, "is_focused": true, "is_active": true, "lines": 20, "columns": 80}
                ]
            }]
        }]"#;
        let stack = select_kitty_layout(stack_json).expect("kitty stack");
        assert_eq!(stack.panes.len(), 1);
        assert_eq!(stack.panes[0].id, "2");

        // Malformed JSON or empty windows returns None without panicking.
        assert!(select_kitty_layout("not json").is_none());
        assert!(select_kitty_layout("[]").is_none());
    }

    #[tokio::test]
    async fn kitty_cli_adapter_runs_end_to_end_and_fails_cleanly_when_missing() {
        let fixture = ExecutableFixture::new().await;

        // Socket discovery resolves `<prefix>-<pid>` and rejects nonexistent sockets.
        let fake_socket = fixture.0.join("kitty-555");
        tokio::fs::write(&fake_socket, b"").await.unwrap();
        let resolved = resolve_kitty_socket_from(
            Some(&format!("unix:{}", fixture.0.join("kitty").display())),
            555,
            None,
        )
        .await;
        assert_eq!(resolved, Some(format!("unix:{}", fake_socket.display())));
        assert_eq!(
            resolve_kitty_socket_from(Some("unix:/nonexistent/flash-kitty-test"), 555, None).await,
            None
        );

        let fake_kitten = fixture
            .script(
                "kitten",
                r#"if test "$1" = "@" && test "$4" = ls; then
  printf '[{"id":1,"is_focused":true,"is_active":true,"tabs":[{"id":1,"is_focused":true,"is_active":true,"layout":"tall","windows":[{"id":9,"is_focused":true,"is_active":true,"lines":10,"columns":40}]}]}]\n'
elif test "$1" = "@" && test "$4" = get-text && test "$6" = "id:9" && test "$7" = "--extent=screen" && test "$8" = "--ansi"; then
  printf 'clone git@github.com:org/repo.git\n'
else
  exit 1
fi"#,
            )
            .await;
        let kitty_grid = capture_kitty_grid(&fake_kitten, &resolved.unwrap())
            .await
            .expect("kitty grid");
        let frame = Rect::new(0.0, 0.0, 400.0, 100.0);
        let kitty_reply = hints_from_native_grid(&kitty_grid, 555, &frame);
        assert_eq!(
            kitty_reply
                .targets
                .iter()
                .filter_map(|t| t.url.as_deref())
                .collect::<Vec<_>>(),
            vec!["git@github.com:org/repo.git"]
        );
        let text_grid =
            text_grid_from_native_grid(&kitty_grid, Some(&frame)).expect("kitty text grid");
        assert_eq!((text_grid.columns, text_grid.rows), (40, 10));
        assert_eq!(text_grid.lines.len(), 1);

        // Missing binary fails cleanly with empty targets and None text grid.
        let harness = flash_plugin::testing::TestHarness::new("kitty");
        let plugin = Kitty::default();
        plugin.kitten_path.set(None).unwrap();
        assert_eq!(plugin.id(), "kitty");
        let missing_reply = plugin
            .hints(
                harness.call_ctx(),
                HintsCollectParams {
                    bundle_id: KITTY_BUNDLE_ID.to_string(),
                    pid: 555,
                    front_window_frame: frame.clone(),
                    display_scale: None,
                },
            )
            .await;
        assert!(missing_reply.targets.is_empty());
        assert_eq!(missing_reply.context_pid, Some(555));
        assert!(
            plugin
                .text_grid(
                    harness.call_ctx(),
                    HintsTextGridParams {
                        bundle_id: KITTY_BUNDLE_ID.to_string(),
                        pid: 555,
                        front_window_frame: frame.clone(),
                        display_scale: None,
                    },
                )
                .await
                .is_none()
        );

        fixture.cleanup().await;
    }
}
