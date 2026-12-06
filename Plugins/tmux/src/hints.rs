//! Hint discovery: the focused client's layout, its pane chips and the link
//! chips found in visible pane captures.

use std::collections::HashMap;

use flash_plugin::{
    Context, HintTarget, HintsCollectParams, HintsCollectReply, ItemPriority, TERMINAL_LINK_ROLE,
};
use flash_terminal_common::grid::build_target;
use flash_terminal_common::links::captured_pane_links;
use flash_terminal_common::pane_capture;

use crate::clients::{
    PaneCaptureRunner, TMUX_FIELD_SEP, TmuxClient, focused_tmux_client,
    run_tmux_for_client_observed,
};
use crate::geometry::resolve_geometry;
use crate::{Tmux, status_hints};

const PANE_TARGET_ROLE: &str = "tmux-pane";

/// Status lines `#{status}` turns on: `on` is one, a number is that many.
fn status_line_count(raw: &str) -> i64 {
    raw.parse::<i64>()
        .unwrap_or(if raw == "on" { 1 } else { 0 })
}

/// Returns the status-line top offset in rows: the number of status lines
/// occupying the top of the client when `status-position` is `top`.
pub(crate) fn parse_status_top_offset(line: &str) -> i64 {
    let mut parts = line.split_whitespace();
    let lines = status_line_count(parts.next().unwrap_or(""));
    let at_top = parts.next() == Some("top");
    if at_top { lines } else { 0 }
}

/// Client row of `status-format[0]` from `#{status} #{status-position}`. A
/// top status occupies row 0; a bottom one the last status rows, line 0
/// first.
pub(crate) fn status_format_row(status: &str, client_rows: i64) -> Option<i64> {
    let mut fields = status.split_whitespace();
    let lines = status_line_count(fields.next()?);
    if lines <= 0 || client_rows <= 0 {
        return None;
    }
    match fields.next()? {
        "top" => Some(0),
        "bottom" => Some((client_rows - lines).max(0)),
        _ => None,
    }
}

fn status_hint_row(status: &str, client_rows: i64) -> Option<i64> {
    let mut fields = status.split_whitespace();
    if !matches!(fields.next()?, "on" | "1") || client_rows <= 0 {
        return None;
    }
    let row = match fields.next()? {
        "top" => 0,
        "bottom" => client_rows - 1,
        _ => return None,
    };
    matches!(fields.next()?, "on" | "1").then_some(row)
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub(crate) struct Pane {
    id: String,
    pub(crate) left: i64,
    pub(crate) top: i64,
    pub(crate) cols: i64,
    pub(crate) rows: i64,
    pub(crate) border: String,
    pub(crate) in_mode: bool,
    pub(crate) mode: String,
    pub(crate) scroll_position: usize,
    pub(crate) history_size: usize,
    pub(crate) active: bool,
    pub(crate) title: String,
}

impl Pane {
    pub(crate) fn is_copy_mode(&self) -> bool {
        self.in_mode && matches!(self.mode.as_str(), "copy-mode" | "copy-mode-vi")
    }

    pub(crate) fn is_non_copy_mode(&self) -> bool {
        self.in_mode && !self.is_copy_mode()
    }

    /// The `-S start -E end` viewport range for a pane in copy-mode, clamped
    /// against `history_size`. Returns `None` for normal or non-copy-mode panes.
    pub(crate) fn copy_mode_capture_range(&self) -> Option<(isize, isize)> {
        if !self.is_copy_mode() {
            return None;
        }
        let clamped_scroll = self.scroll_position.min(self.history_size);
        let scroll = isize::try_from(clamped_scroll).unwrap_or(isize::MAX);
        let height = isize::try_from(self.rows).unwrap_or(1).max(1);
        Some((-scroll, height - 1 - scroll))
    }
}

#[derive(Clone, Debug, PartialEq, Eq)]
struct HintContext {
    server_pid: i64,
    session_id: String,
    window_id: String,
}

impl HintContext {
    pub(crate) fn parse(raw: &str) -> Option<Self> {
        let fields: Vec<_> = raw.split_whitespace().collect();
        if fields.len() != 3 {
            return None;
        }
        let server_pid = fields[0].parse::<i64>().ok().filter(|pid| *pid > 0)?;
        for (value, marker) in [(fields[1], '$'), (fields[2], '@')] {
            value.strip_prefix(marker)?.parse::<u64>().ok()?;
        }
        Some(Self {
            server_pid,
            session_id: fields[1].to_string(),
            window_id: fields[2].to_string(),
        })
    }

    fn target_id(&self, client: &TmuxClient, pane_id: &str) -> String {
        serde_json::json!([
            client.backend_id,
            client.tty,
            self.server_pid,
            self.session_id,
            self.window_id,
            pane_id,
        ])
        .to_string()
    }
}

fn parse_hint_pane(line: &str, context: &HintContext) -> Option<Pane> {
    let mut parts = line.splitn(5, TMUX_FIELD_SEP);
    let geometry = parts.next()?;
    let pane_mode = parts.next()?.trim();
    let scroll_raw = parts.next()?.trim();
    let raw_context = parts.next()?;
    let title = parts.next().unwrap_or("");
    if HintContext::parse(raw_context).as_ref() != Some(context) {
        return None;
    }
    let fields: Vec<_> = geometry.split_whitespace().collect();
    if fields.len() != 9 {
        return None;
    }
    let border = fields[5];
    fields[0].strip_prefix('%')?.parse::<u64>().ok()?;
    let in_mode = fields[6].parse::<u64>().ok()? != 0;
    let active = match fields[7] {
        "0" => false,
        "1" => true,
        _ => return None,
    };
    let history_size = fields[8].parse::<usize>().ok()?;
    let scroll_position = if scroll_raw.is_empty() {
        0
    } else {
        scroll_raw.parse::<usize>().ok()?
    };
    Some(Pane {
        id: fields[0].to_string(),
        left: fields[1].parse::<i64>().ok().filter(|value| *value >= 0)?,
        top: fields[2].parse::<i64>().ok().filter(|value| *value >= 0)?,
        cols: fields[3].parse::<i64>().ok().filter(|value| *value > 0)?,
        rows: fields[4].parse::<i64>().ok().filter(|value| *value > 0)?,
        border: border.to_string(),
        in_mode,
        mode: pane_mode.to_string(),
        scroll_position,
        history_size,
        active,
        title: title.to_string(),
    })
}

/// One consistent read of a client's visible layout: its cell grid, its
/// status line and the panes of its current window, from one compound
/// `display-message ; list-panes` reply whose halves both name the server,
/// session and window they describe.
#[derive(Clone, Debug, PartialEq, Eq)]
pub(crate) struct ClientLayout {
    pub(crate) columns: i64,
    pub(crate) rows: i64,
    pub(crate) cell_width: i64,
    pub(crate) cell_height: i64,
    /// `#{status} #{status-position} #{mouse} #{window_zoomed_flag}`.
    pub(crate) status: String,
    pub(crate) window_zoomed: bool,
    pub(crate) popup_active: bool,
    context: HintContext,
    /// `#{W:#{window_index} #{window_id};}`.
    windows: String,
    /// `#{T:status-format[0]}`.
    pub(crate) status_format: String,
    pub(crate) panes: Vec<Pane>,
}

impl ClientLayout {
    pub(crate) fn has_pane_in_mode(&self) -> bool {
        self.panes.iter().any(|pane| pane.in_mode)
    }

    /// Layouts with an active popup or any pane in mode (copy-mode scrollback
    /// moves without emitting a tmux control-mode notification) must never be
    /// served from `ClientLayoutCache`.
    pub(crate) fn is_cacheable(&self) -> bool {
        !self.popup_active && !self.has_pane_in_mode()
    }

    /// `combined` is the `display-message` reply, `pane_list` the
    /// `list-panes` one. Any malformed pane, or one from another context,
    /// rejects the read.
    pub(crate) fn parse(combined: &str, pane_list: &str) -> Option<Self> {
        let fields: Vec<&str> = combined
            .trim_end_matches(['\r', '\n'])
            .splitn(6, TMUX_FIELD_SEP)
            .collect();
        let [size, status, popup_raw, context, windows, status_format] = fields.as_slice() else {
            return None;
        };
        let status_fields: Vec<_> = status.split_whitespace().collect();
        if status_fields.len() != 4 {
            return None;
        }
        let window_zoomed = match status_fields[3] {
            "0" => false,
            "1" => true,
            _ => return None,
        };
        let popup_trimmed = popup_raw.trim();
        let popup_active = !popup_trimmed.is_empty() && popup_trimmed != "0";
        let context = HintContext::parse(context)?;
        let values = size
            .split_whitespace()
            .map(str::parse::<i64>)
            .collect::<Result<Vec<_>, _>>()
            .ok()?;
        let [columns, rows, cell_width, cell_height] = values.as_slice() else {
            return None;
        };
        let (columns, rows, cell_width, cell_height) = (*columns, *rows, *cell_width, *cell_height);
        if columns <= 0 || rows <= 0 {
            return None;
        }
        let all_panes: Vec<Pane> = pane_list
            .lines()
            .filter(|line| !line.trim().is_empty())
            .map(|line| parse_hint_pane(line, &context))
            .collect::<Option<_>>()?;
        let panes: Vec<Pane> = if window_zoomed {
            all_panes.into_iter().filter(|pane| pane.active).collect()
        } else {
            all_panes
        };
        if panes.is_empty() {
            return None;
        }
        Some(Self {
            columns,
            rows,
            cell_width,
            cell_height,
            status: status.to_string(),
            window_zoomed,
            popup_active,
            context,
            windows: windows.to_string(),
            status_format: status_format.to_string(),
            panes,
        })
    }
    /// Parse the output of the compound `display-message ; list-panes`
    /// command: the first line is the `display-message` reply and the
    /// remaining lines are `list-panes`.
    pub(crate) fn parse_compound(raw: &str) -> Option<Self> {
        let (combined, pane_list) = raw.split_once('\n')?;
        Self::parse(combined, pane_list)
    }
}

const CLIENT_LAYOUT_CACHE_LIMIT: usize = 64;

/// Latest `ClientLayout` per `(socket_path, client_tty)` paired with the
/// observer `layout_gen` at which it was read.
#[derive(Default)]
pub(crate) struct ClientLayoutCache {
    entries: HashMap<(String, String), (u64, ClientLayout)>,
}

impl ClientLayoutCache {
    pub(crate) fn get(
        &self,
        socket_path: &str,
        client_tty: &str,
        layout_gen: u64,
    ) -> Option<ClientLayout> {
        self.entries
            .iter()
            .find(|((socket, tty), _)| socket == socket_path && tty == client_tty)
            .and_then(|(_, (generation, layout))| {
                (*generation == layout_gen && layout.is_cacheable()).then(|| layout.clone())
            })
    }

    pub(crate) fn insert(
        &mut self,
        socket_path: &str,
        client_tty: &str,
        layout_gen: u64,
        layout: ClientLayout,
    ) {
        let key = (socket_path.to_string(), client_tty.to_string());
        if !layout.is_cacheable() {
            self.entries.remove(&key);
            return;
        }
        if self.entries.len() >= CLIENT_LAYOUT_CACHE_LIMIT && !self.entries.contains_key(&key) {
            self.entries.clear();
        }
        self.entries.insert(key, (layout_gen, layout));
    }

    pub(crate) fn remove(&mut self, socket_path: &str, client_tty: &str) {
        self.entries
            .remove(&(socket_path.to_string(), client_tty.to_string()));
    }
}

/// Read `client`'s layout directly in a single compound `;`-separated
/// command (`display-message ; list-panes`), returning the layout and whether
/// it ran over the server's control-mode observer.
async fn fetch_client_layout(plugin: &Tmux, client: &TmuxClient) -> (Option<ClientLayout>, bool) {
    // Pack client geometry and status onto one line separated by the literal
    // `|||` field marker rather than a `\n`. An embedded newline in a
    // `display-message -p` format is NOT reliably rendered as a line break —
    // depending on tmux server state it can collapse, in which case the client
    // dimensions and the status fields arrive on a single line and
    // `parse_two_ints` chokes on `"<height> <status>"`. The read then fails
    // and `f` silently produces zero hints over a live tmux window. `|||` is
    // literal text the server always emits verbatim (the same separator
    // `list-clients`/`list-windows` rely on), so the split is deterministic.
    let combined_format = format!(
        "#{{client_width}} #{{client_height}} #{{client_cell_width}} #{{client_cell_height}}{TMUX_FIELD_SEP}#{{status}} #{{status-position}} #{{mouse}} #{{window_zoomed_flag}}{TMUX_FIELD_SEP}#{{popup_active}}{TMUX_FIELD_SEP}#{{pid}} #{{session_id}} #{{window_id}}{TMUX_FIELD_SEP}#{{W:#{{window_index}} #{{window_id}};}}{TMUX_FIELD_SEP}#{{T:status-format[0]}}"
    );
    let pane_format = format!(
        "#{{pane_id}} #{{pane_left}} #{{pane_top}} #{{pane_width}} #{{pane_height}} #{{pane-border-status}} #{{pane_in_mode}} #{{pane_active}} #{{history_size}}{TMUX_FIELD_SEP}#{{pane_mode}}{TMUX_FIELD_SEP}#{{scroll_position}}{TMUX_FIELD_SEP}#{{pid}} #{{session_id}} #{{window_id}}{TMUX_FIELD_SEP}#{{T:pane-border-format}}"
    );
    let args = [
        "display-message",
        "-c",
        &client.tty,
        "-t",
        &client.tty,
        "-p",
        &combined_format,
        ";",
        "list-panes",
        "-t",
        &client.tty,
        "-F",
        &pane_format,
    ];
    let (raw, via_observer) = run_tmux_for_client_observed(plugin, client, &args).await;
    (
        raw.as_deref().and_then(ClientLayout::parse_compound),
        via_observer,
    )
}

/// Read `client`'s layout, returning an instant cache hit when a control-mode
/// observer is attached to `client`'s session and its `layout_gen` has not
/// changed since the last query. Also returns `Some(gen)` when `layout` is
/// bound to a live observer generation so the post-capture check can compare
/// `layout_gen` instead of re-querying tmux.
pub(crate) async fn client_layout_with_gen(
    plugin: &Tmux,
    client: &TmuxClient,
) -> Option<(ClientLayout, Option<u64>)> {
    let gen_before = (!client.remote)
        .then(|| {
            plugin
                .observers()
                .layout_gen(&client.socket_path, &client.session_id)
        })
        .flatten();
    if let Some(generation) = gen_before
        && let Some(cached) = plugin
            .client_layout_cache()
            .lock()
            .ok()
            .and_then(|cache| cache.get(&client.socket_path, &client.tty, generation))
    {
        return Some((cached, Some(generation)));
    }
    let (layout, via_observer) = fetch_client_layout(plugin, client).await;
    let layout = layout?;
    if !layout.is_cacheable() {
        if let Ok(mut cache) = plugin.client_layout_cache().lock() {
            cache.remove(&client.socket_path, &client.tty);
        }
        return Some((layout, None));
    }
    let gen_after = if via_observer {
        plugin
            .observers()
            .layout_gen(&client.socket_path, &client.session_id)
    } else {
        None
    };
    // Cache and bind to `generation` only when the observer stayed at the same
    // generation across the round trip; a concurrent notification leaves it
    // uncached so the post-capture check verifies with a fresh layout read.
    let stable_gen = match (gen_before, gen_after) {
        (Some(before), Some(after)) if before == after => {
            if let Ok(mut cache) = plugin.client_layout_cache().lock() {
                cache.insert(&client.socket_path, &client.tty, after, layout.clone());
            }
            Some(after)
        }
        _ => None,
    };
    Some((layout, stable_gen))
}

/// Verify that `client`'s layout did not change while `capture_panes` ran.
/// When both the layout and every pane capture ran over the live control-mode
/// observer, checking `layout_gen == Some(gen_before)` is an O(1) atomic read:
/// the observer processes every earlier tmux notification on stdout before
/// delivering the capture marker. Without an attached observer (or while any
/// pane is in mode, where scrolling emits no observer event), fall back to
/// re-reading the layout.
pub(crate) async fn layout_unchanged_after_capture(
    plugin: &Tmux,
    client: &TmuxClient,
    layout: &ClientLayout,
    layout_gen: Option<u64>,
    all_captures_via_observer: bool,
) -> bool {
    if layout.is_cacheable()
        && let Some(gen_before) = layout_gen
        && all_captures_via_observer
    {
        return plugin
            .observers()
            .layout_gen(&client.socket_path, &client.session_id)
            == Some(gen_before);
    }
    fetch_client_layout(plugin, client).await.0.as_ref() == Some(layout)
}

/// `capture-pane -p -e` of every capturable pane, by index, along with whether
/// every pane capture rode the control-mode observer. Copy-mode panes pass
/// explicit `-S`/`-E` viewport bounds; non-copy-mode panes (`tree-mode`,
/// `clock-mode`, etc.) are skipped (`None`) without aborting the window.
pub(crate) async fn capture_panes(
    plugin: &Tmux,
    client: &TmuxClient,
    panes: &[Pane],
) -> (Vec<Option<String>>, bool) {
    let capture_runner = if client.remote {
        PaneCaptureRunner::Remote(plugin.remote_config(&client.backend_id))
    } else {
        PaneCaptureRunner::Local {
            tmux_path: plugin.resolved_tmux_path().await.map(str::to_string),
            socket_registry: std::sync::Arc::clone(&plugin.tmux_socket_registry_arc),
            socket_path: client.socket_path.clone(),
        }
    };
    let mut capture_tasks = tokio::task::JoinSet::new();
    let mut spawned = 0usize;
    for (i, pane) in panes.iter().enumerate() {
        if pane.is_non_copy_mode() {
            continue;
        }
        let runner = capture_runner.clone();
        let pane_id = pane.id.clone();
        let range = pane.copy_mode_capture_range();
        spawned += 1;
        capture_tasks.spawn(async move {
            let (raw, via_observer) = runner.capture(&pane_id, range).await;
            (i, raw, via_observer)
        });
    }
    let mut captures: Vec<Option<String>> = vec![None; panes.len()];
    let mut all_via_observer = spawned > 0;
    while let Some(joined) = capture_tasks.join_next().await {
        match joined {
            Ok((i, raw, via_observer)) => {
                captures[i] = raw;
                all_via_observer &= via_observer;
            }
            Err(_) => all_via_observer = false,
        }
    }
    (captures, all_via_observer)
}

pub(crate) async fn hints_for_context(
    plugin: &Tmux,
    ctx: &Context,
    req: &HintsCollectParams,
) -> HintsCollectReply {
    let pid = req.pid;
    if pid <= 0 {
        return HintsCollectReply {
            targets: vec![],
            context_pid: None,
        };
    }
    let empty = || HintsCollectReply {
        targets: vec![],
        context_pid: Some(pid),
    };
    let bundle_id = req.bundle_id.as_str();
    let frame = &req.front_window_frame;
    let win_w = frame.width;
    let win_h = frame.height;
    let min_x = frame.x;
    let min_y = frame.y;
    if win_w <= 0.0 || win_h <= 0.0 {
        return empty();
    }

    let pid_i64 = i64::from(pid);
    let Some(client) = focused_tmux_client(plugin, ctx, pid_i64, false).await else {
        return empty();
    };
    let Some((layout, layout_gen)) = client_layout_with_gen(plugin, &client).await else {
        return empty();
    };
    if layout.popup_active {
        return empty();
    }
    let (client_cols, client_rows) = (layout.columns, layout.rows);
    let hint_context = &layout.context;
    let panes = &layout.panes;

    let Some((cell_w, cell_h, pad_x, pad_y)) =
        resolve_geometry(bundle_id, pid_i64, win_w, win_h, &layout, req.display_scale).await
    else {
        return empty();
    };

    let top_offset = parse_status_top_offset(&layout.status);

    // Pane chip is 3-cells wide so the hint label is readable. Anchored at
    // pane center, chip extends 1 cell left and right.
    let pane_chip_cells: i64 = 3;
    let mut pane_targets: Vec<HintTarget> = Vec::new();

    struct RawLink {
        screen_row: i64,
        screen_col: i64,
        text: String,
        context_id: String,
        url: Option<String>,
    }
    let mut raw_links: Vec<RawLink> = Vec::new();

    let (mut captures, all_via_observer) = capture_panes(plugin, &client, panes).await;
    if !layout_unchanged_after_capture(plugin, &client, &layout, layout_gen, all_via_observer).await
    {
        return empty();
    }
    for (i, pane) in panes.iter().enumerate() {
        let context_id = hint_context.target_id(&client, &pane.id);
        let center_col = pane.left + pane.cols / 2;
        let center_row = top_offset + pane.top + pane.rows / 2;
        let chip_x = min_x + pad_x + (center_col - pane_chip_cells / 2) as f64 * cell_w;
        let chip_y = min_y + win_h - pad_y - (center_row + 1) as f64 * cell_h;
        let target_id = format!("tmux-{pid}-p{i}");
        // A pane target delegates a plain click to the terminal.
        pane_targets.push(
            build_target(
                &target_id,
                chip_x,
                chip_y,
                pane_chip_cells as f64 * cell_w,
                cell_h,
                PANE_TARGET_ROLE,
                &pane.id,
                pid,
                // Pane chips are the structural anchors of a tmux window, so the
                // renderer paints them in the accent style. Link chips below are
                // everyday clutter and stay in the default yellow.
                ItemPriority::Urgent,
            )
            .context_id(&context_id),
        );

        if let Some(row) =
            status_hints::pane_title_row(&pane.border, top_offset, pane.top, pane.rows)
            && (0..client_rows).contains(&row)
            && let Some(placed) = status_hints::place_format_line(&pane.title, pane.cols as usize)
        {
            pane_targets.push(
                build_target(
                    &format!("tmux-{pid}-t{i}"),
                    min_x + pad_x + (pane.left + placed.column as i64) as f64 * cell_w,
                    min_y + win_h - pad_y - (row + 1) as f64 * cell_h,
                    placed.width as f64 * cell_w,
                    cell_h,
                    "tmux-pane-title",
                    &placed.text,
                    pid,
                    ItemPriority::Important,
                )
                .context_id(&context_id),
            );
        }

        if pane.is_non_copy_mode() {
            continue;
        }
        let Some(lines) = captures[i]
            .take()
            .and_then(|raw| pane_capture::parse(&raw, pane.cols as usize, pane.rows as usize))
        else {
            continue;
        };
        for link in captured_pane_links(&lines, pane.cols as usize) {
            raw_links.push(RawLink {
                screen_row: top_offset + pane.top + link.row as i64,
                screen_col: pane.left + link.col as i64,
                text: link.text,
                context_id: context_id.clone(),
                url: link.url,
            });
        }
    }

    if let Some(row) = status_hint_row(&layout.status, client_rows)
        && let Some(spans) =
            status_hints::parse_status_hints(&layout.status_format, client_cols as usize)
    {
        let windows: HashMap<u32, &str> = layout
            .windows
            .split(';')
            .filter_map(|entry| {
                let (index, id) = entry.split_once(' ')?;
                id.strip_prefix('@')?.parse::<u64>().ok()?;
                Some((index.parse().ok()?, id))
            })
            .collect();
        for (index, span) in spans.into_iter().enumerate() {
            let Some(window_id) = windows.get(&span.index) else {
                continue;
            };
            let context_id = hint_context.target_id(&client, &format!("window:{window_id}"));
            pane_targets.push(
                build_target(
                    &format!("tmux-{pid}-w{index}"),
                    min_x + pad_x + span.column as f64 * cell_w,
                    min_y + win_h - pad_y - (row + 1) as f64 * cell_h,
                    span.width as f64 * cell_w,
                    cell_h,
                    "tmux-window",
                    &span.label,
                    pid,
                    ItemPriority::Important,
                )
                .context_id(context_id),
            );
        }
    }

    // Pane chips emit first so the hint assigner allocates the shortest
    // labels to them. Link chips sort across all panes by screen position
    // (top-to-bottom, left-to-right).
    raw_links.sort_by(|a, b| {
        a.screen_row
            .cmp(&b.screen_row)
            .then(a.screen_col.cmp(&b.screen_col))
    });
    let mut targets = pane_targets;
    for (idx, link) in raw_links.into_iter().enumerate() {
        let x = min_x + pad_x + link.screen_col as f64 * cell_w;
        let y = min_y + win_h - pad_y - (link.screen_row + 1) as f64 * cell_h;
        let target_id = format!("tmux-{pid}-l{idx}");
        // Terminal links use a generic host-understood semantic role. The host
        // sends `f` as Shift-click and `F` as Command-Shift-click so Alacritty
        // handles the link instead of forwarding a pane click to tmux.
        let target = build_target(
            &target_id,
            x,
            y,
            cell_w,
            cell_h,
            TERMINAL_LINK_ROLE,
            &link.text,
            pid,
            ItemPriority::Normal,
        )
        .context_id(link.context_id);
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

#[cfg(test)]
mod tests {
    use super::*;

    use flash_plugin::{HintsTextGridParams, Rect};
    use flash_terminal_common::links::is_url;

    use crate::remote::shell_quote;
    use crate::test_support::{ExecutableFixture, client};
    use crate::text_grid::text_grid_for_context;

    #[tokio::test]
    async fn hints_include_every_pane_and_all_visible_links() {
        let fixture = ExecutableFixture::new().await;
        let binary = fixture.script(
            "tmux",
            r#"case "$1" in
display-message)
    printf '%s\n' \
        '120 61 0 0|||on top on 0|||0|||123 $0 @1|||0 @1;1 @2;|||#[range=user|0]first#[norange] #[range=window|1]second#[norange]' \
        '%1 0 0 60 60 off 0 1 0|||||||||123 $0 @1|||' \
        '%2 61 0 59 60 off 0 0 0|||||||||123 $0 @1|||' ;;
capture-pane)
    i=0
    while test "$i" -lt 50; do
        printf 'https://example.com/%s/%s\n' "$3" "$i"
        i=$((i + 1))
    done ;;
*) exit 1 ;;
esac"#,
        ).await;
        let plugin = Tmux::default();
        plugin.tmux_path.set(Some(binary)).unwrap();
        plugin.client_snapshot().lock().unwrap().clients =
            vec![client("/dev/ttys000", "work", 42, 0)];
        let harness = flash_plugin::testing::TestHarness::new("tmux");
        let request = HintsCollectParams {
            bundle_id: String::new(),
            pid: 42,
            front_window_frame: Rect::new(100.0, 200.0, 1200.0, 610.0),
            display_scale: None,
        };
        let response = hints_for_context(&plugin, &harness.context(), &request).await;
        assert_eq!(response.context_pid, Some(42));
        let panes: Vec<_> = response
            .targets
            .iter()
            .filter(|t| t.role.as_deref() == Some(PANE_TARGET_ROLE))
            .collect();
        assert_eq!(panes.len(), 2);
        let tabs: Vec<_> = response
            .targets
            .iter()
            .filter(|t| t.role.as_deref() == Some("tmux-window"))
            .collect();
        assert_eq!(tabs.len(), 2);
        assert_eq!(tabs[0].frame, Rect::new(100.0, 800.0, 50.0, 10.0));
        assert_eq!(tabs[1].frame, Rect::new(160.0, 800.0, 60.0, 10.0));
        assert_ne!(tabs[0].context_id, tabs[1].context_id);
        let links: Vec<_> = response
            .targets
            .iter()
            .filter(|t| t.role.as_deref() == Some(TERMINAL_LINK_ROLE))
            .collect();
        assert_eq!(links.len(), 100);
        assert_eq!(links[0].frame, Rect::new(100.0, 790.0, 10.0, 10.0));
        assert_eq!(links[1].frame, Rect::new(710.0, 790.0, 10.0, 10.0));
        assert!(
            links
                .iter()
                .any(|t| t.label.as_deref() == Some("https://example.com/%1/49"))
        );
        assert!(
            links
                .iter()
                .any(|t| t.label.as_deref() == Some("https://example.com/%2/49"))
        );

        // An unsupported status layout must not disable pane/link discovery.
        let path = fixture.0.join("tmux");
        let script = tokio::fs::read_to_string(&path).await.unwrap();
        tokio::fs::write(
            &path,
            script.replace("#[range=user|0]", "#[align=right,range=user|0]"),
        )
        .await
        .unwrap();
        let response = hints_for_context(&plugin, &harness.context(), &request).await;
        assert_eq!(response.targets.len(), 102);
        assert!(
            response
                .targets
                .iter()
                .all(|t| t.role.as_deref() != Some("tmux-window"))
        );
        fixture.cleanup().await;
    }

    #[tokio::test]
    async fn hints_recover_osc8_label_and_destination_from_visible_snapshot() {
        let fixture = ExecutableFixture::new().await;
        let binary = fixture.script("tmux", r#"case "$1" in
display-message)
    printf '%s\n' \
        '80 24 0 0|||off top on 0|||0|||123 $0 @1||||||' \
        '%1 0 0 80 24 off 0 1 0|||||||||123 $0 @1|||' ;;
capture-pane) printf '\033[4m界 e\314\201 \033]8;id=docs;https://example.com/actual\033\\Read docs\033]8;;\007\033[0m\n' ;;
*) exit 1 ;;
esac"#).await;
        let plugin = Tmux::default();
        plugin.tmux_path.set(Some(binary)).unwrap();
        plugin.client_snapshot().lock().unwrap().clients =
            vec![client("/dev/ttys000", "work", 42, 0)];
        let harness = flash_plugin::testing::TestHarness::new("tmux");
        let request = HintsCollectParams {
            bundle_id: String::new(),
            pid: 42,
            front_window_frame: Rect::new(100.0, 200.0, 800.0, 240.0),
            display_scale: None,
        };
        let response = hints_for_context(&plugin, &harness.context(), &request).await;
        let links: Vec<_> = response
            .targets
            .iter()
            .filter(|t| t.role.as_deref() == Some(TERMINAL_LINK_ROLE))
            .collect();
        assert_eq!(links.len(), 1);
        assert_eq!(links[0].label.as_deref(), Some("Read docs"));
        assert_eq!(links[0].url.as_deref(), Some("https://example.com/actual"));
        assert_eq!(links[0].frame, Rect::new(150.0, 430.0, 10.0, 10.0));
        fixture.cleanup().await;
    }

    #[tokio::test]
    async fn switching_or_resizing_during_capture_rejects_hint_and_text_grids() {
        for changed in [
            "80 24 0 0|||off top on 0|||0|||123 $0 @2||||||",
            "79 24 0 0|||off top on 0|||0|||123 $0 @1||||||",
        ] {
            let fixture = ExecutableFixture::new().await;
            let marker = shell_quote(fixture.0.join("captured").to_str().unwrap());
            let binary = fixture.script("tmux", &format!(r#"case "$1" in
display-message)
    if test -f {marker}; then printf '%s\n' '{changed}'; else printf '%s\n' '80 24 0 0|||off top on 0|||0|||123 $0 @1||||||'; fi
    printf '%s\n' '%1 0 0 80 24 off 0 1 0|||||||||123 $0 @1|||' ;;
capture-pane) touch {marker}; printf 'https://example.com\n' ;;
*) exit 1 ;;
esac"#)).await;
            let plugin = Tmux::default();
            plugin.tmux_path.set(Some(binary)).unwrap();
            plugin.client_snapshot().lock().unwrap().clients =
                vec![client("/dev/ttys000", "work", 42, 0)];
            let harness = flash_plugin::testing::TestHarness::new("tmux");
            let request = HintsCollectParams {
                bundle_id: String::new(),
                pid: 42,
                front_window_frame: Rect::new(0.0, 0.0, 800.0, 240.0),
                display_scale: None,
            };
            assert!(
                hints_for_context(&plugin, &harness.context(), &request)
                    .await
                    .targets
                    .is_empty()
            );
            tokio::fs::remove_file(fixture.0.join("captured"))
                .await
                .unwrap();
            let grid = text_grid_for_context(
                &plugin,
                &harness.context(),
                &HintsTextGridParams {
                    bundle_id: String::new(),
                    pid: 42,
                    front_window_frame: Rect::new(0.0, 0.0, 0.0, 0.0),
                    display_scale: None,
                },
            )
            .await;
            assert_eq!(grid, None);
            fixture.cleanup().await;
        }
    }

    #[test]
    fn layout_parses_zoom_copy_mode_popup_and_rejects_malformed_headers() {
        let combined = "80 24 0 0|||off top on 0|||0|||123 $0 @1||||||";
        let pane = "%1 0 0 80 24 off 0 1 100|||||||||123 $0 @1|||";
        let normal = ClientLayout::parse(combined, pane).expect("normal");
        assert!(!normal.window_zoomed);
        assert!(!normal.popup_active);
        assert!(normal.is_cacheable());

        // Empty popup_active (older tmux < 3.4) defaults to false.
        let older_tmux = ClientLayout::parse("80 24 0 0|||off top on 0||||||123 $0 @1||||||", pane)
            .expect("older tmux");
        assert!(!older_tmux.popup_active);
        assert!(older_tmux.is_cacheable());

        // Active popup parses with popup_active = true and is never cacheable.
        let popup = ClientLayout::parse("80 24 0 0|||off top on 0|||1|||123 $0 @1||||||", pane)
            .expect("popup");
        assert!(popup.popup_active);
        assert!(!popup.is_cacheable());

        // Zoomed window retains ONLY the active pane at its full-window geometry.
        let zoomed_panes = concat!(
            "%1 0 0 40 24 off 0 0 10|||||||||123 $0 @1|||\n",
            "%2 0 0 80 24 off 0 1 10|||||||||123 $0 @1|||\n",
        );
        let zoomed = ClientLayout::parse(
            &combined.replace("off top on 0", "off top on 1"),
            zoomed_panes,
        )
        .expect("zoomed");
        assert!(zoomed.window_zoomed);
        assert_eq!(zoomed.panes.len(), 1);
        assert_eq!(zoomed.panes[0].id, "%2");
        assert_eq!((zoomed.panes[0].cols, zoomed.panes[0].rows), (80, 24));

        // Copy-mode panes parse mode, scroll_position, and history_size; never cacheable.
        let copy = ClientLayout::parse(
            combined,
            "%1 0 0 80 24 off 1 1 50|||copy-mode|||10|||123 $0 @1|||",
        )
        .expect("copy-mode");
        assert!(copy.has_pane_in_mode());
        assert!(!copy.is_cacheable());
        assert!(copy.panes[0].is_copy_mode());
        assert_eq!(copy.panes[0].copy_mode_capture_range(), Some((-10, 13)));

        // copy-mode-vi at scroll 0 captures (0, H-1); scroll > history clamps to history.
        let copy_zero = ClientLayout::parse(
            combined,
            "%1 0 0 80 24 off 1 1 50|||copy-mode-vi|||0|||123 $0 @1|||",
        )
        .unwrap();
        assert_eq!(copy_zero.panes[0].copy_mode_capture_range(), Some((0, 23)));
        let copy_clamped = ClientLayout::parse(
            combined,
            "%1 0 0 80 10 off 1 1 20|||copy-mode|||99|||123 $0 @1|||",
        )
        .unwrap();
        assert_eq!(
            copy_clamped.panes[0].copy_mode_capture_range(),
            Some((-20, -11))
        );

        // Non-copy mode parses without aborting and returns no capture range.
        let tree = ClientLayout::parse(
            combined,
            "%1 0 0 80 24 off 1 1 0|||tree-mode||||||123 $0 @1|||",
        )
        .expect("tree-mode");
        assert!(tree.panes[0].is_non_copy_mode());
        assert_eq!(tree.panes[0].copy_mode_capture_range(), None);

        // Malformed status header still rejects.
        assert!(
            ClientLayout::parse(&combined.replace("off top on 0", "off top on"), pane).is_none()
        );
    }

    #[tokio::test]
    async fn copy_mode_zoom_popup_and_non_copy_mode_hints_behave_deterministically() {
        let fixture = ExecutableFixture::new().await;
        let dir = fixture.0.to_string_lossy().into_owned();
        let args_log = fixture.0.join("capture_args");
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
    cat "$dir/pane_$3" ;;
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
        let request = HintsCollectParams {
            bundle_id: String::new(),
            pid: 42,
            front_window_frame: Rect::new(0.0, 0.0, 800.0, 240.0),
            display_scale: None,
        };

        // 1. Copy-mode scrolled up by 10 in a 24-row pane (history 100) uses -S -10 -E 13.
        tokio::fs::write(
            fixture.0.join("layout"),
            "80 24 0 0|||off top on 0|||0|||123 $0 @1||||||\n\
             %1 0 0 80 24 off 1 1 100|||copy-mode|||10|||123 $0 @1|||\n",
        )
        .await
        .unwrap();
        tokio::fs::write(
            fixture.0.join("pane_%1"),
            "history link https://example.com/from-scrollback\n",
        )
        .await
        .unwrap();
        let copy_reply = hints_for_context(&plugin, &harness.context(), &request).await;
        let links: Vec<_> = copy_reply
            .targets
            .iter()
            .filter(|t| t.role.as_deref() == Some(TERMINAL_LINK_ROLE))
            .collect();
        assert_eq!(links.len(), 1);
        assert_eq!(
            links[0].url.as_deref(),
            Some("https://example.com/from-scrollback")
        );
        let captured = tokio::fs::read_to_string(&args_log).await.unwrap();
        assert!(
            captured.contains("capture-pane -t %1 -p -e -S -10 -E 13"),
            "got {captured}"
        );

        // 2. Active popup returns empty targets without invoking capture-pane.
        tokio::fs::write(
            fixture.0.join("layout"),
            "80 24 0 0|||off top on 0|||1|||123 $0 @1||||||\n\
             %1 0 0 80 24 off 0 1 0|||||||||123 $0 @1|||\n",
        )
        .await
        .unwrap();
        tokio::fs::write(&args_log, b"").await.unwrap();
        let popup_reply = hints_for_context(&plugin, &harness.context(), &request).await;
        assert!(popup_reply.targets.is_empty());
        assert!(
            tokio::fs::read_to_string(&args_log)
                .await
                .unwrap()
                .is_empty()
        );

        // 3. Zoomed window keeps ONLY the active zoomed pane (%2) and its full-window links.
        tokio::fs::write(
            fixture.0.join("layout"),
            "80 24 0 0|||off top on 1|||0|||123 $0 @1||||||\n\
             %1 0 0 40 24 off 0 0 0|||||||||123 $0 @1|||\n\
             %2 0 0 80 24 off 0 1 0|||||||||123 $0 @1|||\n",
        )
        .await
        .unwrap();
        tokio::fs::write(fixture.0.join("pane_%2"), "https://example.com/zoomed\n")
            .await
            .unwrap();
        tokio::fs::write(&args_log, b"").await.unwrap();
        let zoom_reply = hints_for_context(&plugin, &harness.context(), &request).await;
        let zoom_panes: Vec<_> = zoom_reply
            .targets
            .iter()
            .filter(|t| t.role.as_deref() == Some(PANE_TARGET_ROLE))
            .collect();
        assert_eq!(zoom_panes.len(), 1);
        assert_eq!(zoom_panes[0].label.as_deref(), Some("%2"));
        assert!(
            zoom_reply
                .targets
                .iter()
                .any(|t| t.url.as_deref() == Some("https://example.com/zoomed"))
        );

        // 4. Non-copy mode (tree-mode) on %1 skips links on %1 only, preserving %1 pane chip + %2 links.
        tokio::fs::write(
            fixture.0.join("layout"),
            "80 24 0 0|||off top on 0|||0|||123 $0 @1||||||\n\
             %1 0 0 40 24 off 1 0 0|||tree-mode||||||123 $0 @1|||\n\
             %2 40 0 40 24 off 0 1 0|||||||||123 $0 @1|||\n",
        )
        .await
        .unwrap();
        tokio::fs::write(fixture.0.join("pane_%2"), "https://example.com/sibling\n")
            .await
            .unwrap();
        tokio::fs::write(&args_log, b"").await.unwrap();
        let tree_reply = hints_for_context(&plugin, &harness.context(), &request).await;
        let pane_ids: Vec<_> = tree_reply
            .targets
            .iter()
            .filter(|t| t.role.as_deref() == Some(PANE_TARGET_ROLE))
            .filter_map(|t| t.label.as_deref())
            .collect();
        assert_eq!(pane_ids, vec!["%1", "%2"]);
        let link_urls: Vec<_> = tree_reply
            .targets
            .iter()
            .filter(|t| t.role.as_deref() == Some(TERMINAL_LINK_ROLE))
            .filter_map(|t| t.url.as_deref())
            .collect();
        assert_eq!(link_urls, vec!["https://example.com/sibling"]);
        let captured = tokio::fs::read_to_string(&args_log).await.unwrap();
        assert!(!captured.contains("-t %1"));

        // 5. Soft-wrapped URL + wrapped OSC 8 emit single unwrapped hints anchored at start row/col.
        tokio::fs::write(
            fixture.0.join("layout"),
            "40 10 0 0|||off top on 0|||0|||123 $0 @1||||||\n\
             %1 0 0 40 10 off 0 1 0|||||||||123 $0 @1|||\n",
        )
        .await
        .unwrap();
        tokio::fs::write(
            fixture.0.join("pane_%1"),
            "go https://example.com/very/long/wrapped\npath/page.html\n\
             \x1b]8;;file:///Users/ab/doc.md\x07open\ndoc\x1b]8;;\x07\n",
        )
        .await
        .unwrap();
        let wrapped_req = HintsCollectParams {
            bundle_id: String::new(),
            pid: 42,
            front_window_frame: Rect::new(0.0, 0.0, 400.0, 100.0),
            display_scale: None,
        };
        let wrapped_reply = hints_for_context(&plugin, &harness.context(), &wrapped_req).await;
        let wrapped_links: Vec<_> = wrapped_reply
            .targets
            .iter()
            .filter(|t| t.role.as_deref() == Some(TERMINAL_LINK_ROLE))
            .collect();
        assert_eq!(wrapped_links.len(), 2);
        assert_eq!(
            wrapped_links[0].label.as_deref(),
            Some("https://example.com/very/long/wrappedpath/page.html")
        );
        assert_eq!(
            wrapped_links[0].url.as_deref(),
            Some("https://example.com/very/long/wrappedpath/page.html")
        );
        // Row 0 col 3 in 400x100 (10x10 cells): x = 30, y = 100 - 10 = 90.
        assert_eq!(wrapped_links[0].frame, Rect::new(30.0, 90.0, 10.0, 10.0));
        assert_eq!(
            wrapped_links[1].url.as_deref(),
            Some("file:///Users/ab/doc.md")
        );
        // Row 2 col 0: x = 0, y = 100 - 30 = 70.
        assert_eq!(wrapped_links[1].frame, Rect::new(0.0, 70.0, 10.0, 10.0));

        // 6. One pane failing parse (e.g. Arabic ligature ambiguity) never aborts sibling panes.
        tokio::fs::write(
            fixture.0.join("layout"),
            "80 24 0 0|||off top on 0|||0|||123 $0 @1||||||\n\
             %1 0 0 40 24 off 0 0 0|||||||||123 $0 @1|||\n\
             %2 40 0 40 24 off 0 1 0|||||||||123 $0 @1|||\n",
        )
        .await
        .unwrap();
        tokio::fs::write(fixture.0.join("pane_%1"), "لا https://bad.example\n")
            .await
            .unwrap();
        tokio::fs::write(fixture.0.join("pane_%2"), "https://good.example\n")
            .await
            .unwrap();
        let resilient_reply = hints_for_context(&plugin, &harness.context(), &request).await;
        assert_eq!(
            resilient_reply
                .targets
                .iter()
                .filter(|t| t.role.as_deref() == Some(TERMINAL_LINK_ROLE))
                .filter_map(|t| t.url.as_deref())
                .collect::<Vec<_>>(),
            vec!["https://good.example"]
        );

        fixture.cleanup().await;
    }

    #[test]
    fn status_tab_hints_require_one_visible_mouse_enabled_row() {
        assert_eq!(status_hint_row("on top on", 25), Some(0));
        assert_eq!(status_hint_row("1 bottom 1", 25), Some(24));
        for status in [
            "off top on",
            "0 bottom 1",
            "2 top on",
            "on top off",
            "on bottom 0",
            "on top",
            "on unknown on",
        ] {
            assert_eq!(status_hint_row(status, 25), None, "{status}");
        }
        assert_eq!(status_hint_row("on top on", 0), None);
    }

    #[test]
    fn only_link_targets_use_link_semantics() {
        let pane = build_target(
            "pane",
            0.0,
            0.0,
            10.0,
            10.0,
            PANE_TARGET_ROLE,
            "%1",
            42,
            ItemPriority::Urgent,
        );
        let link = build_target(
            "link",
            0.0,
            0.0,
            10.0,
            10.0,
            TERMINAL_LINK_ROLE,
            "example.com",
            42,
            ItemPriority::Normal,
        );

        // A pane is terminal content, a link is navigation; neither says
        // anything about the mode, which a click never changes.
        assert_eq!(pane.role.as_deref(), Some("tmux-pane"));
        assert_eq!(pane.url, None);
        assert_eq!(link.role.as_deref(), Some("FlashTerminalLink"));
    }

    #[test]
    fn tmux_http_links_publish_their_click_url() {
        for label in [
            "https://example.com/page",
            "http://example.com/page",
            "src/main.rs",
        ] {
            let target = build_target(
                "link",
                0.0,
                0.0,
                10.0,
                10.0,
                TERMINAL_LINK_ROLE,
                label,
                42,
                ItemPriority::Normal,
            );
            assert_eq!(target.url.as_deref(), is_url(label).then_some(label));
        }
    }

    #[test]
    fn hint_context_separates_reused_pane_ids_across_live_contexts() {
        let mut client = client("/dev/ttys000", "work", 42, 0);
        let initial = HintContext::parse("123 $0 @1").unwrap();
        let original = initial.target_id(&client, "%1");
        for raw in ["124 $0 @1", "123 $1 @1", "123 $0 @2"] {
            assert_ne!(
                original,
                HintContext::parse(raw).unwrap().target_id(&client, "%1")
            );
        }
        assert_ne!(original, initial.target_id(&client, "%2"));
        client.tty = "/dev/ttys001".to_string();
        assert_ne!(original, initial.target_id(&client, "%1"));
        client.tty = "/dev/ttys000".to_string();
        client.backend_id = "remote:work".to_string();
        assert_ne!(original, initial.target_id(&client, "%1"));
    }

    #[test]
    fn hint_context_rejects_a_window_switch_between_geometry_and_pane_replies() {
        let context = HintContext::parse("123 $0 @1").unwrap();
        let pane =
            parse_hint_pane("%1 0 0 80 24 off 0 1 0|||||||||123 $0 @1|||", &context).unwrap();
        assert_eq!(pane.id, "%1");
        assert!(parse_hint_pane("%1 0 0 80 24 off 0 1 0|||||||||123 $0 @2|||", &context).is_none());
        for invalid in ["", "0 $0 @1", "123 work @1", "123 $0 1", "123 $0 @1 extra"] {
            assert!(HintContext::parse(invalid).is_none(), "{invalid}");
        }
    }

    #[test]
    fn compound_client_layout_parses_metadata_and_panes() {
        let raw = "120 40 16 32|||on top on 0|||0|||123 $0 @1|||0 @1;|||#[range=window|0]work#[norange]\n\
                   %1 0 0 60 39 off 0 1 0|||||||||123 $0 @1|||left\n\
                   %2 61 0 59 39 off 0 0 0|||||||||123 $0 @1|||right\n";
        let layout = ClientLayout::parse_compound(raw).expect("valid compound layout");
        assert_eq!((layout.columns, layout.rows), (120, 40));
        assert_eq!((layout.cell_width, layout.cell_height), (16, 32));
        assert_eq!(layout.panes.len(), 2);
        assert_eq!(layout.panes[0].id, "%1");
        assert_eq!(layout.panes[1].id, "%2");

        // CRLF line endings still parse cleanly.
        assert_eq!(
            ClientLayout::parse_compound(&raw.replace('\n', "\r\n")),
            Some(layout)
        );
        // Missing pane section, missing metadata, or mismatched context reject.
        assert!(
            ClientLayout::parse_compound("120 40 16 32|||on top on 0|||0|||123 $0 @1||||||")
                .is_none()
        );
        assert!(
            ClientLayout::parse_compound("120 40 16 32|||on top on 0|||0|||123 $0 @1||||||\n")
                .is_none()
        );
        assert!(
            ClientLayout::parse_compound("%1 0 0 60 39 off 0 1 0|||||||||123 $0 @1|||\n").is_none()
        );
        assert!(
            ClientLayout::parse_compound(
                "120 40 16 32|||on top on 0|||0|||123 $0 @1||||||\n%1 0 0 60 39 off 0 1 0|||||||||123 $0 @2|||\n"
            )
            .is_none()
        );
    }

    #[test]
    fn client_layout_cache_keys_by_socket_tty_and_layout_gen() {
        let layout_a = ClientLayout::parse(
            "80 24 0 0|||off top on 0|||0|||123 $0 @1||||||",
            "%1 0 0 80 24 off 0 1 0|||||||||123 $0 @1|||",
        )
        .unwrap();
        let layout_b = ClientLayout::parse(
            "120 40 0 0|||off top on 0|||0|||123 $0 @1||||||",
            "%1 0 0 120 40 off 0 1 0|||||||||123 $0 @1|||",
        )
        .unwrap();
        let copy_mode = ClientLayout::parse(
            "80 24 0 0|||off top on 0|||0|||123 $0 @1||||||",
            "%1 0 0 80 24 off 1 1 50|||copy-mode|||5|||123 $0 @1|||",
        )
        .unwrap();

        let mut cache = ClientLayoutCache::default();
        assert_eq!(cache.get("/tmp/s1", "/dev/ttys000", 1), None);

        cache.insert("/tmp/s1", "/dev/ttys000", 1, layout_a.clone());
        assert_eq!(cache.get("/tmp/s1", "/dev/ttys000", 1), Some(layout_a));
        assert_eq!(cache.get("/tmp/s1", "/dev/ttys000", 2), None, "stale gen");
        assert_eq!(cache.get("/tmp/s1", "/dev/ttys001", 1), None, "other tty");
        assert_eq!(
            cache.get("/tmp/s2", "/dev/ttys000", 1),
            None,
            "other socket"
        );

        // Inserting a newer generation replaces the previous entry for that key.
        cache.insert("/tmp/s1", "/dev/ttys000", 2, layout_b.clone());
        assert_eq!(cache.get("/tmp/s1", "/dev/ttys000", 1), None);
        assert_eq!(cache.get("/tmp/s1", "/dev/ttys000", 2), Some(layout_b));

        // Copy-mode layouts are never cached and evict any prior cached layout.
        cache.insert("/tmp/s1", "/dev/ttys000", 2, copy_mode);
        assert_eq!(cache.get("/tmp/s1", "/dev/ttys000", 2), None);
    }

    #[tokio::test]
    async fn observer_caches_layout_and_skips_second_layout_query_until_layout_gen_changes() {
        use std::collections::BTreeMap;
        use std::sync::Arc;
        use std::time::Duration;
        use tokio::sync::Notify;

        let fixture = ExecutableFixture::new().await;
        let dir = fixture.0.to_string_lossy().into_owned();
        let ops_file = fixture.0.join("ops");
        let mutate_flag = fixture.0.join("mutate_on_capture");
        let binary = fixture
            .script(
                "tmux",
                &format!(
                    r#"dir={dir}
printf '%%begin 1 1 0\n%%end 1 1 0\n%%session-changed $0 work\n'
n=1
while IFS= read -r line; do
  n=$((n + 1))
  case "$line" in
    "display-message -p '"*)
      marker=${{line#"display-message -p '"}}
      marker=${{marker%"'"}}
      printf '%%begin 1 %s 1\n%s\n%%end 1 %s 1\n' "$n" "$marker" "$n" ;;
    "'display-message'"*" ; 'list-panes'"*)
      printf 'layout\n' >> "$dir/ops"
      if test -f "$dir/scroll_pos"; then
        pos=$(cat "$dir/scroll_pos")
        printf '%%begin 1 %s 1\n80 24 0 0|||off top on 0|||0|||123 $0 @1||||||\n%%1 0 0 80 24 off 1 1 100|||copy-mode|||%s|||123 $0 @1|||\n%%end 1 %s 1\n' "$n" "$pos" "$n"
      else
        printf '%%begin 1 %s 1\n80 24 0 0|||off top on 0|||0|||123 $0 @1||||||\n%%1 0 0 80 24 off 0 1 0|||||||||123 $0 @1|||\n%%end 1 %s 1\n' "$n" "$n"
      fi ;;
    "'capture-pane'"*)
      printf 'capture:%s\n' "$line" >> "$dir/ops"
      if test -f "$dir/mutate_on_capture"; then
        rm -f "$dir/mutate_on_capture"
        printf '%%layout-change @1 d2a1,120x40,0,0,1 d2a1,120x40,0,0,1 *\n'
      fi
      if test -f "$dir/enter_copy_mode"; then
        rm -f "$dir/enter_copy_mode"
        printf '%%pane-mode-changed %%1\n'
      fi
      printf '%%begin 1 %s 1\nhttps://example.com\n%%end 1 %s 1\n' "$n" "$n" ;;
    *)
      printf 'unexpected:%s\n' "$line" >> "$dir/ops"
      printf '%%begin 1 %s 1\n%%error 1 %s 1\n' "$n" "$n" ;;
  esac
done"#
                ),
            )
            .await;

        let socket = "/tmp/flash-hints-observer.sock";
        let plugin = Tmux::default();
        plugin.tmux_path.set(Some(binary.clone())).unwrap();
        let mut attached = client("/dev/ttys000", "work", 42, 0);
        attached.session_id = "$0".to_string();
        attached.socket_path = socket.to_string();
        plugin.client_snapshot().lock().unwrap().clients = vec![attached];

        let harness = flash_plugin::testing::TestHarness::new("tmux");
        let ctx = harness.context();
        let ready = Arc::new(Notify::new());
        let changed: Arc<dyn Fn() + Send + Sync> = {
            let ready = Arc::clone(&ready);
            Arc::new(move || ready.notify_one())
        };
        plugin.observers().reconcile(
            &BTreeMap::from([(socket.to_string(), "$0".to_string())]),
            |socket, follow, channel| {
                tokio::spawn(crate::control_mode::observe(
                    ctx.clone(),
                    binary.clone(),
                    socket.to_string(),
                    follow,
                    channel,
                    Arc::clone(&changed),
                ))
            },
        );
        tokio::time::timeout(Duration::from_secs(5), async {
            while plugin.observers().layout_gen(socket, "$0").is_none() {
                tokio::task::yield_now().await;
            }
        })
        .await
        .expect("observer attached");

        let request = HintsCollectParams {
            bundle_id: String::new(),
            pid: 42,
            front_window_frame: Rect::new(0.0, 0.0, 800.0, 240.0),
            display_scale: None,
        };

        let op_names = |raw: &str| -> Vec<String> {
            raw.lines()
                .map(|line| line.split(':').next().unwrap_or(line).to_string())
                .collect()
        };

        // 1. Cold call: one compound layout query + one capture, no second layout query.
        let first = hints_for_context(&plugin, &ctx, &request).await;
        assert_eq!(first.targets.len(), 2, "pane chip + link chip");
        assert_eq!(
            op_names(&tokio::fs::read_to_string(&ops_file).await.unwrap()),
            vec!["layout", "capture"]
        );

        // 2. Warm call with unchanged `layout_gen`: instant cache hit — zero layout queries!
        let second = hints_for_context(&plugin, &ctx, &request).await;
        assert_eq!(second.targets.len(), 2);
        assert_eq!(
            op_names(&tokio::fs::read_to_string(&ops_file).await.unwrap()),
            vec!["layout", "capture", "capture"]
        );

        // 3. Mid-capture `%layout-change` (even a resize with identical pane ids)
        //    bumps `layout_gen` before the capture marker lands, rejecting the
        //    stale hints without a second `client_layout` round trip.
        tokio::fs::write(&mutate_flag, b"1").await.unwrap();
        let torn = hints_for_context(&plugin, &ctx, &request).await;
        assert!(torn.targets.is_empty(), "mid-capture layout change rejects");
        assert_eq!(
            op_names(&tokio::fs::read_to_string(&ops_file).await.unwrap()),
            vec!["layout", "capture", "capture", "capture"]
        );

        // 4. Subsequent call sees the advanced `layout_gen`, misses cache, and
        //    refreshes with one compound layout query + one capture.
        let refreshed = hints_for_context(&plugin, &ctx, &request).await;
        assert_eq!(refreshed.targets.len(), 2);
        assert_eq!(
            op_names(&tokio::fs::read_to_string(&ops_file).await.unwrap()),
            vec![
                "layout", "capture", "capture", "capture", "layout", "capture"
            ]
        );

        // 5. Enter copy-mode (%pane-mode-changed bumps layout_gen), then scroll
        //    without any new tmux notification: cache MUST be bypassed so the
        //    updated scroll_position (-S -15 -E 8) is always captured!
        tokio::fs::write(fixture.0.join("enter_copy_mode"), b"1")
            .await
            .unwrap();
        let _ = hints_for_context(&plugin, &ctx, &request).await;
        tokio::fs::write(fixture.0.join("scroll_pos"), b"0")
            .await
            .unwrap();
        tokio::fs::write(&ops_file, b"").await.unwrap();
        let copy_0 = hints_for_context(&plugin, &ctx, &request).await;
        assert_eq!(copy_0.targets.len(), 2);
        let ops_0 = tokio::fs::read_to_string(&ops_file).await.unwrap();
        assert!(ops_0.contains("'-S' '0' '-E' '23'"), "ops_0={ops_0}");

        // Scroll up to 15 with NO observer event (same layout_gen!).
        tokio::fs::write(fixture.0.join("scroll_pos"), b"15")
            .await
            .unwrap();
        tokio::fs::write(&ops_file, b"").await.unwrap();
        let copy_15 = hints_for_context(&plugin, &ctx, &request).await;
        assert_eq!(copy_15.targets.len(), 2);
        let ops_15 = tokio::fs::read_to_string(&ops_file).await.unwrap();
        assert!(ops_15.contains("'-S' '-15' '-E' '8'"), "ops_15={ops_15}");

        plugin.observers().shutdown().await;
        fixture.cleanup().await;
    }
}
