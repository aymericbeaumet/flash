//! The text grid for letter search: the focused client's cells as rows and
//! columns.

use flash_plugin::{Context, HintsTextGridParams, HintsTextGridReply, TextGridCell, TextGridLine};
use flash_terminal_common::pane_capture;

use crate::clients::focused_tmux_client;
use crate::geometry::{reports_cells, resolve_geometry};
use crate::hints::{
    ClientLayout, capture_panes, client_layout_with_gen, layout_unchanged_after_capture,
    parse_status_top_offset, status_format_row,
};
use crate::{Tmux, status_hints};

/// The focused client's cells for a letter search: the same client, layout
/// read, pane captures and cell geometry as `hints`, so both see one
/// surface. A terminal whose cells cannot be placed exactly gets no grid,
/// as it gets no hints.
pub(crate) async fn text_grid_for_context(
    plugin: &Tmux,
    ctx: &Context,
    req: &HintsTextGridParams,
) -> Option<HintsTextGridReply> {
    if req.pid <= 0 {
        return None;
    }
    let pid = i64::from(req.pid);
    let client = focused_tmux_client(plugin, ctx, pid, false).await?;
    let (layout, layout_gen) = client_layout_with_gen(plugin, &client).await?;
    if layout.popup_active {
        return None;
    }
    let bundle_id = req.bundle_id.as_str();
    let window = (req.front_window_frame.width > 0.0 && req.front_window_frame.height > 0.0)
        .then_some(&req.front_window_frame);
    let cell = match window {
        Some(window) => {
            let (width, height, pad_x, pad_y) = resolve_geometry(
                bundle_id,
                pid,
                window.width,
                window.height,
                &layout,
                req.display_scale,
            )
            .await?;
            Some(TextGridCell {
                width,
                height,
                pad_x,
                pad_y,
            })
        }
        None if reports_cells(bundle_id) => return None,
        // No window to measure: the host divides its own evenly.
        None => None,
    };
    let (captures, all_via_observer) = capture_panes(plugin, &client, &layout.panes).await;
    if !layout_unchanged_after_capture(plugin, &client, &layout, layout_gen, all_via_observer).await
    {
        return None;
    }
    let mut grid = text_grid(&layout, &captures)?;
    if let Some(cell) = cell
        && !grid.lines.is_empty()
    {
        grid.cell = Some(cell);
    }
    Some(grid)
}

/// Lay one client out as grid lines. The status line and each pane-border
/// title stay formats for the host to lay out; pane text is captured cells,
/// a pane's line `n` on client row `top_offset + pane_top + n`. Blank
/// lines carry no letter and are left out; cells outside the client are
/// dropped so every line stays on the grid.
fn text_grid(layout: &ClientLayout, captures: &[Option<String>]) -> Option<HintsTextGridReply> {
    if layout.popup_active {
        return None;
    }
    let cell = |value: i64| u32::try_from(value).ok();
    let (columns, rows) = (cell(layout.columns)?, cell(layout.rows)?);
    let on_grid = |row: i64, column: i64| {
        (0..layout.rows).contains(&row) && (0..layout.columns).contains(&column)
    };
    let top_offset = parse_status_top_offset(&layout.status);
    let mut lines = Vec::new();
    if let Some(row) = status_format_row(&layout.status, layout.rows)
        && !layout.status_format.is_empty()
        && let Some(row) = cell(row)
    {
        lines.push(TextGridLine::Format {
            row,
            column: 0,
            width: columns,
            format: layout.status_format.clone(),
        });
    }
    for (pane, capture) in layout.panes.iter().zip(captures) {
        if let Some(row) =
            status_hints::pane_title_row(&pane.border, top_offset, pane.top, pane.rows)
            && on_grid(row, pane.left)
            && !pane.title.is_empty()
            && let (Some(row), Some(column), Some(width)) = (
                cell(row),
                cell(pane.left),
                cell(pane.cols.min(layout.columns - pane.left)),
            )
        {
            lines.push(TextGridLine::Format {
                row,
                column,
                width,
                format: pane.title.clone(),
            });
        }
        let Some(capture) = capture else {
            continue;
        };
        let capture = pane_capture::parse(capture, pane.cols as usize, pane.rows as usize)?;
        for (index, line) in capture.iter().enumerate() {
            let text = &line.text;
            let row = top_offset + pane.top + index as i64;
            if !on_grid(row, pane.left) {
                break;
            }
            if text.trim().is_empty() {
                continue;
            }
            if let (Some(row), Some(column)) = (cell(row), cell(pane.left)) {
                lines.push(TextGridLine::Text {
                    row,
                    column,
                    text: text.clone(),
                });
            }
        }
    }
    Some(HintsTextGridReply {
        columns,
        rows,
        lines,
        cell: None,
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    use flash_plugin::Rect;
    use flash_terminal_common::links::captured_links;

    use crate::test_support::{ExecutableFixture, client};

    fn text_line(row: u32, column: u32, text: &str) -> TextGridLine {
        TextGridLine::Text {
            row,
            column,
            text: text.to_string(),
        }
    }

    fn format_line(row: u32, column: u32, width: u32, format: &str) -> TextGridLine {
        TextGridLine::Format {
            row,
            column,
            width,
            format: format.to_string(),
        }
    }

    #[test]
    fn osc_spans_own_their_labels_and_text_grid_never_exposes_control_payloads() {
        let capture = "\x1b]52;c;secret\x07\x1b[4m\x1b]8;;https://actual.example\x07https://display.example\x1b]8;;\x1b\\ plain.txt\x1b[0m";
        let lines = pane_capture::parse(capture, 80, 1).unwrap();
        assert_eq!(
            captured_links(&lines[0], 80),
            vec![
                (
                    0,
                    "https://display.example".into(),
                    Some("https://actual.example".into())
                ),
                (24, "plain.txt".into(), None),
            ]
        );
        // `file://` OSC 8 links are allowed, while `javascript:` stays rejected and owns its label.
        let file_capture = capture.replace("https://actual.example", "file:///tmp/allowed.txt");
        let file_lines = pane_capture::parse(&file_capture, 80, 1).unwrap();
        assert_eq!(
            captured_links(&file_lines[0], 80),
            vec![
                (
                    0,
                    "https://display.example".into(),
                    Some("file:///tmp/allowed.txt".into())
                ),
                (24, "plain.txt".into(), None),
            ]
        );
        let unsafe_capture = capture.replace("https://actual.example", "javascript:alert(1)");
        let unsafe_lines = pane_capture::parse(&unsafe_capture, 80, 1).unwrap();
        assert_eq!(
            captured_links(&unsafe_lines[0], 80),
            vec![(24, "plain.txt".into(), None)]
        );
        let layout = ClientLayout::parse(
            "80 1 0 0|||off top on 0|||0|||123 $0 @1||||||",
            "%1 0 0 80 1 off 0 1 0|||||||||123 $0 @1|||",
        )
        .unwrap();
        assert_eq!(
            text_grid(&layout, &[Some(capture.into())]),
            Some(HintsTextGridReply {
                columns: 80,
                rows: 1,
                lines: vec![text_line(0, 0, "https://display.example plain.txt")],
                cell: None,
            })
        );
    }

    #[tokio::test]
    async fn text_grid_reads_the_focused_client_it_hints() {
        let fixture = ExecutableFixture::new().await;
        let binary = fixture
            .script(
                "tmux",
                r#"case "$1" in
display-message)
    printf '%s\n' \
        '20 6 0 0|||on top on 0|||0|||123 $0 @1|||0 @1;|||#[fg=colour178 bold]za' \
        '%1 0 0 9 5 top 0 1 0|||||||||123 $0 @1|||#[align=centre] t' \
        '%2 10 0 10 5 off 0 0 0|||||||||123 $0 @1|||' ;;
capture-pane) printf '%s\nb\n' "$3" ;;
*) exit 1 ;;
esac"#,
            )
            .await;
        let plugin = Tmux::default();
        plugin.tmux_path.set(Some(binary)).unwrap();
        plugin.client_snapshot().lock().unwrap().clients =
            vec![client("/dev/ttys000", "work", 42, 0)];
        let harness = flash_plugin::testing::TestHarness::new("tmux");
        let request = HintsTextGridParams {
            bundle_id: String::new(),
            pid: 42,
            front_window_frame: Rect::new(0.0, 0.0, 0.0, 0.0),
            display_scale: None,
        };
        let grid = text_grid_for_context(&plugin, &harness.context(), &request)
            .await
            .expect("grid");
        assert_eq!(
            grid,
            HintsTextGridReply {
                columns: 20,
                rows: 6,
                lines: vec![
                    format_line(0, 0, 20, "#[fg=colour178 bold]za"),
                    format_line(0, 0, 9, "#[align=centre] t"),
                    text_line(1, 0, "%1"),
                    text_line(2, 0, "b"),
                    text_line(1, 10, "%2"),
                    text_line(2, 10, "b"),
                ],
                cell: None,
            }
        );
        assert_eq!(
            text_grid_for_context(
                &plugin,
                &harness.context(),
                &HintsTextGridParams {
                    bundle_id: String::new(),
                    pid: 0,
                    front_window_frame: Rect::new(0.0, 0.0, 0.0, 0.0),
                    display_scale: None,
                },
            )
            .await,
            None
        );

        // With the window, the grid says where its cells are: an even split
        // for a terminal that fills its window.
        let measured = text_grid_for_context(
            &plugin,
            &harness.context(),
            &HintsTextGridParams {
                bundle_id: "com.example.term".into(),
                pid: 42,
                front_window_frame: Rect::new(0.0, 0.0, 200.0, 60.0),
                display_scale: Some(2.0),
            },
        )
        .await
        .expect("measured grid");
        assert_eq!(measured.lines, grid.lines);
        assert_eq!(
            measured.cell,
            Some(TextGridCell {
                width: 10.0,
                height: 10.0,
                pad_x: 0.0,
                pad_y: 0.0,
            })
        );

        // Alacritty's cells are the ones it reports to tmux; with no window
        // or an unsupported layout there is no grid, as there are no hints.
        for frame in [
            Rect::new(0.0, 0.0, 0.0, 0.0),
            Rect::new(0.0, 0.0, 200.0, 60.0),
        ] {
            assert_eq!(
                text_grid_for_context(
                    &plugin,
                    &harness.context(),
                    &HintsTextGridParams {
                        bundle_id: "org.alacritty".into(),
                        pid: 42,
                        front_window_frame: frame,
                        display_scale: Some(2.0),
                    },
                )
                .await,
                None
            );
        }
        fixture.cleanup().await;
    }

    #[tokio::test]
    async fn text_grid_handles_copy_mode_zoom_and_popups() {
        let fixture = ExecutableFixture::new().await;
        let args_log = fixture.0.join("capture_args");
        let dir = fixture.0.to_string_lossy().into_owned();
        let binary = fixture
            .script(
                "tmux",
                &format!(
                    r#"dir={dir}
case "$1" in
display-message)
    cat "$dir/layout" ;;
capture-pane)
    printf '%s\n' "$*" >> "$dir/capture_args"
    printf 'scrolled-line-1\nscrolled-line-2\n' ;;
*) exit 1 ;;
esac"#
                ),
            )
            .await;
        let plugin = Tmux::default();
        plugin.tmux_path.set(Some(binary)).unwrap();
        plugin.client_snapshot().lock().unwrap().clients =
            vec![client("/dev/ttys000", "work", 42, 0)];
        let harness = flash_plugin::testing::TestHarness::new("tmux");
        let request = HintsTextGridParams {
            bundle_id: String::new(),
            pid: 42,
            front_window_frame: Rect::new(0.0, 0.0, 0.0, 0.0),
            display_scale: None,
        };

        // 1. Copy-mode scrolled up by 12 lines in a 10-row pane (history 50):
        //    captures -S -12 -E -3 instead of aborting.
        tokio::fs::write(
            fixture.0.join("layout"),
            "80 10 0 0|||off top on 0|||0|||123 $0 @1||||||\n\
             %1 0 0 80 10 off 1 1 50|||copy-mode|||12|||123 $0 @1|||\n",
        )
        .await
        .unwrap();
        let copy_grid = text_grid_for_context(&plugin, &harness.context(), &request)
            .await
            .expect("copy-mode text grid");
        assert_eq!(
            copy_grid.lines,
            vec![
                text_line(0, 0, "scrolled-line-1"),
                text_line(1, 0, "scrolled-line-2"),
            ]
        );
        let captured = tokio::fs::read_to_string(&args_log).await.unwrap();
        assert!(
            captured.contains("capture-pane -t %1 -p -e -S -12 -E -3"),
            "unexpected capture args: {captured}"
        );

        // 2. Zoomed window keeps only the active zoomed pane.
        tokio::fs::write(
            fixture.0.join("layout"),
            "80 10 0 0|||off top on 1|||0|||123 $0 @1||||||\n\
             %1 0 0 40 10 off 0 0 0|||||||||123 $0 @1|||\n\
             %2 0 0 80 10 off 0 1 0|||||||||123 $0 @1|||\n",
        )
        .await
        .unwrap();
        tokio::fs::write(&args_log, b"").await.unwrap();
        let zoomed_grid = text_grid_for_context(&plugin, &harness.context(), &request)
            .await
            .expect("zoomed text grid");
        assert_eq!(zoomed_grid.lines.len(), 2);
        let captured = tokio::fs::read_to_string(&args_log).await.unwrap();
        assert!(captured.contains("-t %2"));
        assert!(!captured.contains("-t %1"));

        // 3. Active tmux popup returns None without capturing panes.
        tokio::fs::write(
            fixture.0.join("layout"),
            "80 10 0 0|||off top on 0|||1|||123 $0 @1||||||\n\
             %1 0 0 80 10 off 0 1 0|||||||||123 $0 @1|||\n",
        )
        .await
        .unwrap();
        tokio::fs::write(&args_log, b"").await.unwrap();
        assert_eq!(
            text_grid_for_context(&plugin, &harness.context(), &request).await,
            None
        );
        assert!(
            tokio::fs::read_to_string(&args_log)
                .await
                .unwrap()
                .is_empty()
        );

        fixture.cleanup().await;
    }

    #[test]
    fn text_grid_rows_follow_the_status_line_and_pane_border_titles() {
        let top = ClientLayout::parse(
            "20 6 0 0|||on top on 0|||0|||123 $0 @1|||0 @1;|||#[fg=colour178 bold]za",
            "%7 10 1 9 4 top 0 1 0|||||||||123 $0 @1|||#[align=centre] a\n\
             %8 0 1 9 4 off 0 0 0|||||||||123 $0 @1|||#[align=left]hidden",
        )
        .unwrap();
        assert_eq!(
            text_grid(&top, &[Some("xa\n\n  \nb\n".into()), Some("left\n".into())]),
            Some(HintsTextGridReply {
                columns: 20,
                rows: 6,
                lines: vec![
                    // A top status sits on row 0 and pushes every pane down.
                    format_line(0, 0, 20, "#[fg=colour178 bold]za"),
                    // A top border is the row above the pane's content.
                    format_line(1, 10, 9, "#[align=centre] a"),
                    text_line(2, 10, "xa"),
                    text_line(5, 10, "b"),
                    text_line(2, 0, "left"),
                ],
                cell: None,
            })
        );

        let bottom = ClientLayout::parse(
            "9 5 0 0|||on bottom on 0|||0|||123 $0 @1||||||#[align=left]s",
            "%1 0 0 9 3 bottom 0 1 0|||||||||123 $0 @1|||#[align=left]t",
        )
        .unwrap();
        assert_eq!(
            text_grid(&bottom, &[Some("a\nb\nc\n".into())]),
            Some(HintsTextGridReply {
                columns: 9,
                rows: 5,
                lines: vec![
                    // A bottom status is the last row; a bottom border the
                    // row after the pane, which shows only its own rows.
                    format_line(4, 0, 9, "#[align=left]s"),
                    format_line(3, 0, 9, "#[align=left]t"),
                    text_line(0, 0, "a"),
                    text_line(1, 0, "b"),
                    text_line(2, 0, "c"),
                ],
                cell: None,
            })
        );
        assert_eq!(text_grid(&bottom, &[Some("a\nb\nc\nd\n".into())]), None);
        assert_eq!(status_format_row("2 bottom on", 10), Some(8));
        assert_eq!(status_format_row("off top on", 10), None);
        assert_eq!(status_format_row("on left on", 10), None);
    }

    /// A window larger than its client keeps every line on the client's
    /// grid: a title is cut at the right edge, rows below it are dropped.
    #[test]
    fn text_grid_lines_stay_on_the_client_grid() {
        let layout = ClientLayout::parse(
            "10 3 0 0|||off top on 0|||0|||123 $0 @1||||||",
            "%1 5 0 9 4 bottom 0 1 0|||||||||123 $0 @1|||t",
        )
        .unwrap();
        assert_eq!(
            text_grid(&layout, &[Some("a\nb\nc\nd\n".into())]),
            Some(HintsTextGridReply {
                columns: 10,
                rows: 3,
                lines: vec![
                    text_line(0, 5, "a"),
                    text_line(1, 5, "b"),
                    text_line(2, 5, "c"),
                ],
                cell: None,
            })
        );
        let wide = ClientLayout::parse(
            "10 6 0 0|||off top on 0|||0|||123 $0 @1||||||",
            "%1 5 0 9 4 bottom 0 1 0|||||||||123 $0 @1|||t",
        )
        .unwrap();
        assert_eq!(
            text_grid(&wide, &[None]).expect("wide grid").lines,
            vec![format_line(4, 5, 5, "t")]
        );
        assert!(ClientLayout::parse("10 6 0 0|||off top on 0|||0|||123 $0 @1||||||", "").is_none());
    }
}
