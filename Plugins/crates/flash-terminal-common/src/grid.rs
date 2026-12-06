//! Shared hint target construction and native terminal grid -> hints /
//! text_grid projection.

use flash_plugin::{
    HintTarget, HintsCollectReply, HintsTextGridReply, ItemPriority, Rect, TERMINAL_LINK_ROLE,
    TextGridCell, TextGridLine,
};

use crate::links::{captured_pane_links, is_url};
use crate::pane_capture;

// Nine positional args is on the high side, but `HintTarget` itself is the
// shape — collapsing this into a `BuildTargetArgs` struct would just rename
// the same data without making the call sites clearer.
#[allow(clippy::too_many_arguments)]
pub fn build_target(
    target_id: &str,
    x: f64,
    y: f64,
    width: f64,
    height: f64,
    role: &str,
    label: &str,
    pid: i32,
    priority: ItemPriority,
) -> HintTarget {
    let target = HintTarget::new(target_id, Rect::new(x, y, width, height))
        .role(role)
        .label(label)
        .pid(pid)
        .priority(priority);
    if role == TERMINAL_LINK_ROLE && is_url(label) {
        target.url(label)
    } else {
        target
    }
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct NativePane {
    pub id: String,
    pub left: usize,
    pub top: usize,
    pub cols: usize,
    pub rows: usize,
    pub text: Option<String>,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct NativeGrid {
    pub provider: &'static str,
    pub columns: usize,
    pub rows: usize,
    pub panes: Vec<NativePane>,
}

/// Trim trailing blank lines only when a terminal's screen dump emits extra
/// blank lines past `rows`. Non-blank overflow is left untouched.
pub fn trim_trailing_blank_lines_to_rows(raw: &str, rows: usize) -> &str {
    let mut slice = raw;
    let line_count = |s: &str| {
        if s.is_empty() {
            0
        } else {
            s.strip_suffix('\n').unwrap_or(s).split('\n').count()
        }
    };
    while line_count(slice) > rows {
        let without_final_nl = slice.strip_suffix('\n').unwrap_or(slice);
        let Some((head, tail)) = without_final_nl.rsplit_once('\n') else {
            break;
        };
        if !tail.trim().is_empty() {
            break;
        }
        slice = head;
    }
    slice
}

pub fn hints_from_native_grid(grid: &NativeGrid, pid: i32, frame: &Rect) -> HintsCollectReply {
    let win_w = frame.width;
    let win_h = frame.height;
    let min_x = frame.x;
    let min_y = frame.y;
    if win_w <= 0.0 || win_h <= 0.0 || grid.columns == 0 || grid.rows == 0 {
        return HintsCollectReply {
            targets: vec![],
            context_pid: Some(pid),
        };
    }

    let cell_w = win_w / grid.columns as f64;
    let cell_h = win_h / grid.rows as f64;
    let pane_chip_cells: usize = 3;
    let mut pane_targets: Vec<HintTarget> = Vec::new();

    struct RawLink {
        screen_row: usize,
        screen_col: usize,
        text: String,
        url: Option<String>,
    }
    let mut raw_links: Vec<RawLink> = Vec::new();

    let emit_pane_chips = grid.panes.len() > 1;
    let pane_role = format!("{}-pane", grid.provider);

    for (i, pane) in grid.panes.iter().enumerate() {
        if emit_pane_chips {
            let center_col = pane.left + pane.cols / 2;
            let center_row = pane.top + pane.rows / 2;
            let chip_x =
                min_x + (center_col as isize - (pane_chip_cells / 2) as isize) as f64 * cell_w;
            let chip_y = min_y + win_h - (center_row + 1) as f64 * cell_h;
            pane_targets.push(build_target(
                &format!("{}-{pid}-p{i}", grid.provider),
                chip_x,
                chip_y,
                pane_chip_cells as f64 * cell_w,
                cell_h,
                &pane_role,
                &pane.id,
                pid,
                ItemPriority::Urgent,
            ));
        }

        let Some(raw) = pane.text.as_deref() else {
            continue;
        };
        let trimmed = trim_trailing_blank_lines_to_rows(raw, pane.rows);
        let Some(lines) = pane_capture::parse(trimmed, pane.cols, pane.rows) else {
            continue;
        };
        for link in captured_pane_links(&lines, pane.cols) {
            raw_links.push(RawLink {
                screen_row: pane.top + link.row,
                screen_col: pane.left + link.col,
                text: link.text,
                url: link.url,
            });
        }
    }

    raw_links.sort_by(|a, b| {
        a.screen_row
            .cmp(&b.screen_row)
            .then(a.screen_col.cmp(&b.screen_col))
    });

    let mut targets = pane_targets;
    for (idx, link) in raw_links.into_iter().enumerate() {
        let x = min_x + link.screen_col as f64 * cell_w;
        let y = min_y + win_h - (link.screen_row + 1) as f64 * cell_h;
        let target = build_target(
            &format!("{}-{pid}-l{idx}", grid.provider),
            x,
            y,
            cell_w,
            cell_h,
            TERMINAL_LINK_ROLE,
            &link.text,
            pid,
            ItemPriority::Normal,
        );
        targets.push(if let Some(uri) = link.url {
            target.url(uri)
        } else {
            target
        });
    }

    HintsCollectReply {
        targets,
        context_pid: Some(pid),
    }
}

pub fn text_grid_from_native_grid(
    grid: &NativeGrid,
    window: Option<&Rect>,
) -> Option<HintsTextGridReply> {
    let columns = u32::try_from(grid.columns).ok()?;
    let rows = u32::try_from(grid.rows).ok()?;
    if columns == 0 || rows == 0 {
        return None;
    }
    let mut lines = Vec::new();
    for pane in &grid.panes {
        let Some(raw) = pane.text.as_deref() else {
            continue;
        };
        let trimmed = trim_trailing_blank_lines_to_rows(raw, pane.rows);
        let Some(parsed) = pane_capture::parse(trimmed, pane.cols, pane.rows) else {
            continue;
        };
        for (idx, line) in parsed.iter().enumerate() {
            let row = pane.top + idx;
            if row >= grid.rows || pane.left >= grid.columns || line.text.trim().is_empty() {
                continue;
            }
            if let (Ok(row), Ok(column)) = (u32::try_from(row), u32::try_from(pane.left)) {
                lines.push(TextGridLine::Text {
                    row,
                    column,
                    text: line.text.clone(),
                });
            }
        }
    }
    let cell = window
        .filter(|_| !lines.is_empty())
        .map(|frame| TextGridCell {
            width: frame.width / grid.columns as f64,
            height: frame.height / grid.rows as f64,
            pad_x: 0.0,
            pad_y: 0.0,
        });
    Some(HintsTextGridReply {
        columns,
        rows,
        lines,
        cell,
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn trim_trailing_blank_lines_trims_only_blank_overflow() {
        assert_eq!(trim_trailing_blank_lines_to_rows("a\nb\n\n\n", 2), "a\nb\n");
        assert_eq!(
            trim_trailing_blank_lines_to_rows("a\nb\nc\n", 2),
            "a\nb\nc\n"
        );
        assert_eq!(trim_trailing_blank_lines_to_rows("", 2), "");
    }

    #[test]
    fn build_target_publishes_url_only_for_terminal_link_urls() {
        let pane = build_target(
            "p0",
            0.0,
            0.0,
            30.0,
            10.0,
            "wezterm-pane",
            "https://example.com",
            42,
            ItemPriority::Urgent,
        );
        assert_eq!(pane.url, None);

        let url_link = build_target(
            "l0",
            0.0,
            0.0,
            10.0,
            10.0,
            TERMINAL_LINK_ROLE,
            "https://example.com/docs",
            42,
            ItemPriority::Normal,
        );
        assert_eq!(url_link.url.as_deref(), Some("https://example.com/docs"));

        let path_link = build_target(
            "l1",
            0.0,
            0.0,
            10.0,
            10.0,
            TERMINAL_LINK_ROLE,
            "src/lib.rs",
            42,
            ItemPriority::Normal,
        );
        assert_eq!(path_link.url, None);
    }

    #[test]
    fn native_grid_projects_pane_chips_links_and_text_grid_cells() {
        let grid = NativeGrid {
            provider: "term",
            columns: 80,
            rows: 10,
            panes: vec![
                NativePane {
                    id: "1".into(),
                    left: 0,
                    top: 0,
                    cols: 40,
                    rows: 10,
                    text: Some(
                        "go https://example.com/very/long/wrapped\npath/page.html\n\n\n\n\n\n\n\n\n\n"
                            .into(),
                    ),
                },
                NativePane {
                    id: "2".into(),
                    left: 40,
                    top: 0,
                    cols: 40,
                    rows: 10,
                    text: Some("│\x1b]8;;file:///Users/ab/src/lib.rs\x07lib.rs\x1b]8;;\x07│\n".into()),
                },
            ],
        };

        let frame = Rect::new(0.0, 0.0, 800.0, 100.0);
        let reply = hints_from_native_grid(&grid, 77, &frame);
        let pane_chips: Vec<_> = reply
            .targets
            .iter()
            .filter(|t| t.role.as_deref() == Some("term-pane"))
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

        let text_grid = text_grid_from_native_grid(&grid, Some(&frame)).expect("text grid");
        assert_eq!((text_grid.columns, text_grid.rows), (80, 10));
        assert_eq!(text_grid.lines.len(), 3);
        assert_eq!(
            text_grid.cell,
            Some(TextGridCell {
                width: 10.0,
                height: 10.0,
                pad_x: 0.0,
                pad_y: 0.0,
            })
        );
    }
}
