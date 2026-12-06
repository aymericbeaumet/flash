//! Direct screen-text hint and text-grid plugin for WezTerm.
//!
//! Runs at priority 15 (strictly below `tmux`'s 20) with `fallback_on_empty`,
//! so a tmux session attached inside WezTerm is handled by `tmux` first while
//! plain WezTerm tabs and split panes receive pane chips, link chips and the
//! `s` letter-search text grid directly via `wezterm cli`.

use std::sync::Arc;
use std::time::Duration;

use flash_plugin::{
    CallCtx, Context, HintsCollectParams, HintsCollectReply, HintsTextGridParams,
    HintsTextGridReply, Plugin,
};
use flash_terminal_common::ax_windows::focused_terminal_window_title;
use flash_terminal_common::cli::{find_binary, run_local};
use flash_terminal_common::grid::{
    NativeGrid, NativePane, hints_from_native_grid, text_grid_from_native_grid,
};
use serde::Deserialize;

pub const WEZTERM_BUNDLE_ID: &str = "com.github.wez.wezterm";
const CLI_TIMEOUT: Duration = Duration::from_secs(2);
const LOG_PREFIX: &str = "wezterm";

async fn find_wezterm() -> Option<String> {
    find_binary(
        "/Applications/WezTerm.app/Contents/MacOS/wezterm",
        "wezterm",
    )
    .await
}

#[derive(Deserialize)]
struct WeztermPaneSize {
    rows: usize,
    cols: usize,
}

#[derive(Deserialize)]
struct WeztermPaneEntry {
    window_id: u64,
    tab_id: u64,
    pane_id: u64,
    size: WeztermPaneSize,
    #[serde(default)]
    left_col: usize,
    #[serde(default)]
    top_row: usize,
    #[serde(default)]
    is_active: bool,
    #[serde(default)]
    is_zoomed: bool,
    #[serde(default)]
    title: String,
    #[serde(default)]
    window_title: String,
}

fn select_wezterm_layout(raw_json: &str, focused_title: Option<&str>) -> Option<NativeGrid> {
    let entries: Vec<WeztermPaneEntry> = serde_json::from_str(raw_json).ok()?;
    let entries: Vec<WeztermPaneEntry> = entries
        .into_iter()
        .filter(|entry| entry.size.cols > 0 && entry.size.rows > 0)
        .collect();
    if entries.is_empty() {
        return None;
    }

    let focused_title = focused_title.map(str::trim).filter(|t| !t.is_empty());
    let window_id = focused_title
        .and_then(|title| {
            entries
                .iter()
                .find(|e| e.is_active && (e.window_title == title || e.title == title))
                .or_else(|| {
                    entries
                        .iter()
                        .find(|e| e.window_title == title || e.title == title)
                })
                .map(|e| e.window_id)
        })
        .or_else(|| entries.iter().find(|e| e.is_active).map(|e| e.window_id))
        .unwrap_or(entries[0].window_id);

    let window_panes: Vec<&WeztermPaneEntry> = entries
        .iter()
        .filter(|e| e.window_id == window_id)
        .collect();
    let tab_id = focused_title
        .and_then(|title| {
            window_panes
                .iter()
                .find(|e| e.is_active && (e.window_title == title || e.title == title))
                .map(|e| e.tab_id)
        })
        .or_else(|| window_panes.iter().find(|e| e.is_active).map(|e| e.tab_id))
        .unwrap_or(window_panes[0].tab_id);

    let tab_panes: Vec<&WeztermPaneEntry> = window_panes
        .into_iter()
        .filter(|e| e.tab_id == tab_id)
        .collect();
    if tab_panes.is_empty() {
        return None;
    }

    let zoomed = tab_panes
        .iter()
        .find(|e| e.is_zoomed && e.is_active)
        .or_else(|| tab_panes.iter().find(|e| e.is_zoomed))
        .copied();

    let panes: Vec<NativePane> = if let Some(pane) = zoomed {
        vec![NativePane {
            id: pane.pane_id.to_string(),
            left: 0,
            top: 0,
            cols: pane.size.cols,
            rows: pane.size.rows,
            text: None,
        }]
    } else {
        tab_panes
            .into_iter()
            .map(|pane| NativePane {
                id: pane.pane_id.to_string(),
                left: pane.left_col,
                top: pane.top_row,
                cols: pane.size.cols,
                rows: pane.size.rows,
                text: None,
            })
            .collect()
    };

    let columns = panes.iter().map(|p| p.left + p.cols).max().unwrap_or(0);
    let rows = panes.iter().map(|p| p.top + p.rows).max().unwrap_or(0);
    if columns == 0 || rows == 0 {
        return None;
    }
    Some(NativeGrid {
        provider: "wezterm",
        columns,
        rows,
        panes,
    })
}

async fn capture_wezterm_grid(
    wezterm_path: &str,
    focused_title: Option<&str>,
) -> Option<NativeGrid> {
    let list_argv = vec![
        wezterm_path.to_string(),
        "cli".to_string(),
        "list".to_string(),
        "--format".to_string(),
        "json".to_string(),
    ];
    let list_result = run_local(LOG_PREFIX, &list_argv, CLI_TIMEOUT).await;
    if !list_result.ok {
        return None;
    }
    let mut grid = select_wezterm_layout(&list_result.stdout, focused_title)?;

    let mut tasks = tokio::task::JoinSet::new();
    for (idx, pane) in grid.panes.iter().enumerate() {
        let argv = vec![
            wezterm_path.to_string(),
            "cli".to_string(),
            "get-text".to_string(),
            "--pane-id".to_string(),
            pane.id.clone(),
            "--escapes".to_string(),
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
pub struct Wezterm {
    wezterm_path: Arc<tokio::sync::OnceCell<Option<String>>>,
}

impl Wezterm {
    async fn resolved_wezterm_path(&self) -> Option<&str> {
        self.wezterm_path.get_or_init(find_wezterm).await.as_deref()
    }

    async fn capture_grid(&self, ctx: &Context, bundle_id: &str, pid: i64) -> Option<NativeGrid> {
        if bundle_id != WEZTERM_BUNDLE_ID || pid <= 0 {
            return None;
        }
        let wezterm = self.resolved_wezterm_path().await?;
        let title = focused_terminal_window_title(ctx, pid).await;
        capture_wezterm_grid(wezterm, title.as_deref()).await
    }

    async fn hints_for_context(
        &self,
        ctx: &Context,
        req: &HintsCollectParams,
    ) -> HintsCollectReply {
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
            .capture_grid(ctx, req.bundle_id.as_str(), i64::from(req.pid))
            .await
        else {
            return empty;
        };
        hints_from_native_grid(&grid, req.pid, &req.front_window_frame)
    }

    async fn text_grid_for_context(
        &self,
        ctx: &Context,
        req: &HintsTextGridParams,
    ) -> Option<HintsTextGridReply> {
        let grid = self
            .capture_grid(ctx, req.bundle_id.as_str(), i64::from(req.pid))
            .await?;
        let window = (req.front_window_frame.width > 0.0 && req.front_window_frame.height > 0.0)
            .then_some(&req.front_window_frame);
        text_grid_from_native_grid(&grid, window)
    }
}

pub fn plugin() -> Wezterm {
    Wezterm::default()
}

impl Plugin for Wezterm {
    fn id(&self) -> &'static str {
        "wezterm"
    }

    async fn hints(&self, call: CallCtx, params: HintsCollectParams) -> HintsCollectReply {
        self.hints_for_context(&call, &params).await
    }

    async fn text_grid(
        &self,
        call: CallCtx,
        params: HintsTextGridParams,
    ) -> Option<HintsTextGridReply> {
        self.text_grid_for_context(&call, &params).await
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    use flash_plugin::{AxColumnarSnapshot, Rect, TERMINAL_LINK_ROLE};
    use flash_terminal_common::test_support::ExecutableFixture;

    #[test]
    fn wezterm_layout_selects_active_tab_handles_zoom_and_extracts_wrapped_links() {
        let json = r#"[
            {"window_id": 1, "tab_id": 10, "pane_id": 100, "size": {"rows": 10, "cols": 40}, "left_col": 0, "top_row": 0, "is_active": false, "is_zoomed": false, "window_title": "other"},
            {"window_id": 2, "tab_id": 20, "pane_id": 200, "size": {"rows": 10, "cols": 40}, "left_col": 0, "top_row": 0, "is_active": true, "is_zoomed": false, "window_title": "dev"},
            {"window_id": 2, "tab_id": 20, "pane_id": 201, "size": {"rows": 10, "cols": 40}, "left_col": 40, "top_row": 0, "is_active": false, "is_zoomed": false, "window_title": "dev"},
            {"window_id": 2, "tab_id": 21, "pane_id": 202, "size": {"rows": 10, "cols": 80}, "left_col": 0, "top_row": 0, "is_active": false, "is_zoomed": false, "window_title": "dev"}
        ]"#;
        let mut grid = select_wezterm_layout(json, Some("dev")).expect("wezterm layout");
        assert_eq!((grid.columns, grid.rows), (80, 10));
        assert_eq!(grid.panes.len(), 2);
        assert_eq!(grid.panes[0].id, "200");
        assert_eq!(grid.panes[1].id, "201");
        assert_eq!(grid.panes[1].left, 40);

        grid.panes[0].text = Some(
            "go https://example.com/very/long/wrapped\npath/page.html\n\n\n\n\n\n\n\n\n\n".into(),
        );
        grid.panes[1].text =
            Some("│\x1b]8;;file:///Users/ab/src/lib.rs\x07lib.rs\x1b]8;;\x07│\n".into());

        let reply = hints_from_native_grid(&grid, 77, &Rect::new(0.0, 0.0, 800.0, 100.0));
        let pane_chips: Vec<_> = reply
            .targets
            .iter()
            .filter(|t| t.role.as_deref() == Some("wezterm-pane"))
            .collect();
        assert_eq!(pane_chips.len(), 2);
        let links: Vec<_> = reply
            .targets
            .iter()
            .filter(|t| t.role.as_deref() == Some(TERMINAL_LINK_ROLE))
            .collect();
        assert_eq!(links.len(), 2);
        assert_eq!(
            links[0].url.as_deref(),
            Some("https://example.com/very/long/wrappedpath/page.html")
        );
        assert_eq!(links[0].frame, Rect::new(30.0, 90.0, 10.0, 10.0));
        assert_eq!(links[1].url.as_deref(), Some("file:///Users/ab/src/lib.rs"));
        assert_eq!(links[1].frame, Rect::new(410.0, 90.0, 10.0, 10.0));

        // Zoomed WezTerm tab retains only the zoomed pane at (0, 0).
        let zoomed_json = r#"[
            {"window_id": 2, "tab_id": 20, "pane_id": 200, "size": {"rows": 10, "cols": 40}, "left_col": 0, "top_row": 0, "is_active": false, "is_zoomed": false},
            {"window_id": 2, "tab_id": 20, "pane_id": 201, "size": {"rows": 10, "cols": 80}, "left_col": 0, "top_row": 0, "is_active": true, "is_zoomed": true}
        ]"#;
        let zoomed = select_wezterm_layout(zoomed_json, None).expect("zoomed wezterm");
        assert_eq!(zoomed.panes.len(), 1);
        assert_eq!(zoomed.panes[0].id, "201");
        assert_eq!((zoomed.columns, zoomed.rows), (80, 10));
    }

    #[tokio::test]
    async fn wezterm_cli_adapter_runs_end_to_end_and_fails_cleanly_when_missing() {
        let fixture = ExecutableFixture::new().await;
        let fake_wezterm = fixture
            .script(
                "wezterm",
                r#"if test "$1" = cli && test "$2" = list; then
  printf '[{"window_id":1,"tab_id":1,"pane_id":7,"size":{"rows":10,"cols":40},"left_col":0,"top_row":0,"is_active":true,"is_zoomed":false,"window_title":"dev"}]\n'
elif test "$1" = cli && test "$2" = get-text && test "$4" = 7 && test "$5" = --escapes; then
  printf 'hit localhost:3000/api and \033]8;;https://example.com/k\007docs\033]8;;\007\n'
else
  exit 1
fi"#,
            )
            .await;

        let grid = capture_wezterm_grid(&fake_wezterm, Some("dev"))
            .await
            .expect("wezterm grid");
        let reply = hints_from_native_grid(&grid, 99, &Rect::new(0.0, 0.0, 400.0, 100.0));
        let urls: Vec<_> = reply
            .targets
            .iter()
            .filter_map(|t| t.url.as_deref())
            .collect();
        assert_eq!(urls, vec!["localhost:3000/api", "https://example.com/k"]);

        let mut harness = flash_plugin::testing::TestHarness::new("wezterm");
        let ctx = harness.context();
        let responder = tokio::spawn(async move {
            let empty = AxColumnarSnapshot {
                pid: Some(99),
                handles: Vec::new(),
                roles: Vec::new(),
                titles: Vec::new(),
                frames: Vec::new(),
                parents: Vec::new(),
                enabled: Vec::new(),
                extra: None,
            };
            while let Some((id, _method, _params)) = harness.next_host_call().await {
                harness.reply_host_ok(id, &empty);
            }
        });

        let req = HintsCollectParams {
            bundle_id: WEZTERM_BUNDLE_ID.to_string(),
            pid: 99,
            front_window_frame: Rect::new(0.0, 0.0, 400.0, 100.0),
            display_scale: None,
        };

        // Missing binary fails cleanly with empty targets, never panicking.
        let missing_plugin = Wezterm::default();
        missing_plugin.wezterm_path.set(None).unwrap();
        assert_eq!(missing_plugin.id(), "wezterm");
        let missing_reply = missing_plugin.hints_for_context(&ctx, &req).await;
        assert!(missing_reply.targets.is_empty());
        assert_eq!(missing_reply.context_pid, Some(99));

        // End-to-end dispatch through `Wezterm::hints_for_context` and `text_grid_for_context`.
        let plugin = Wezterm::default();
        plugin.wezterm_path.set(Some(fake_wezterm)).unwrap();
        let reply = plugin.hints_for_context(&ctx, &req).await;
        assert_eq!(
            reply
                .targets
                .iter()
                .filter_map(|t| t.url.as_deref())
                .collect::<Vec<_>>(),
            vec!["localhost:3000/api", "https://example.com/k"]
        );
        let text_grid = plugin
            .text_grid_for_context(
                &ctx,
                &HintsTextGridParams {
                    bundle_id: WEZTERM_BUNDLE_ID.to_string(),
                    pid: 99,
                    front_window_frame: Rect::new(0.0, 0.0, 400.0, 100.0),
                    display_scale: None,
                },
            )
            .await
            .expect("wezterm text grid");
        assert_eq!((text_grid.columns, text_grid.rows), (40, 10));
        assert_eq!(text_grid.lines.len(), 1);

        // Unrelated bundle_id returns empty targets without invoking WezTerm.
        let other = plugin
            .hints_for_context(
                &ctx,
                &HintsCollectParams {
                    bundle_id: "com.apple.Terminal".to_string(),
                    pid: 99,
                    front_window_frame: Rect::new(0.0, 0.0, 400.0, 100.0),
                    display_scale: None,
                },
            )
            .await;
        assert!(other.targets.is_empty());

        responder.abort();
        fixture.cleanup().await;
    }
}
