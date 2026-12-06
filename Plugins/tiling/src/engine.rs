//! AeroSpace-style tiling engine over cataloged windows.
//!
//! Deterministic relayout writes only changed frames in display -> tree -> floating
//! order, then parks hidden workspaces in listed -> tree -> floating order.

use std::collections::{BTreeMap, HashMap, HashSet};
use std::hash::Hash;

use flash_plugin::BinaryValue;

use crate::command::{
    TilingCommand, TilingLayoutRequest, TilingOutcome, TilingResizeDimension, WorkspaceCommand,
};
use crate::geometry::{
    AX_STANDARD_WINDOW_SUBROLE, AX_WINDOW_ROLE, Frame, Point, WindowFocusDirection, WindowRule,
    WindowScreenLayout, nearest_in_direction, rect_for_layout, relative_screen_index, screen_index,
    screen_owning,
};
use crate::persistence::{
    TilingPersistedState, TilingPersistedWorkspace, TilingRestore, TilingWindowIdentity, title_hash,
};
use crate::settings::{
    TilingGaps, TilingLayoutKind, TilingOrientation, TilingSettings, is_valid_workspace_name,
};
use crate::solver;
use crate::workspaces::{TilingDisplay, TilingWorkspaces};

/// What the tiling engine asks of the host window broker (or fake driver in tests).
pub trait TilingWindowDriver<Key> {
    fn tiling_window_number(&self, key: &Key) -> Option<u32>;
    fn tiling_title(&self, key: &Key) -> Option<String>;
    fn tiling_frame(&self, key: &Key) -> Option<Frame>;
    fn tiling_apply(&mut self, frame: Frame, key: &Key, bounds: Frame);
    fn tiling_park(&mut self, key: &Key, top_left: Point);
    fn tiling_raise(&mut self, key: &Key);
}

/// The workspace state published to the status bar and `tiling:workspace.changed`.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct TilingStatus {
    pub focused: Option<String>,
    pub listed: Vec<String>,
    pub previous: Option<String>,
}

impl TilingStatus {
    pub fn workspace_change_payload(&self, before: Option<&TilingStatus>) -> Option<BinaryValue> {
        let focused = self.focused.as_deref()?;
        if before.and_then(|b| b.focused.as_deref()) == Some(focused) {
            return None;
        }
        let mut map = BTreeMap::new();
        map.insert(
            "workspace".to_owned(),
            BinaryValue::String(focused.to_owned()),
        );
        map.insert(
            "workspaces".to_owned(),
            BinaryValue::Array(
                self.listed
                    .iter()
                    .map(|name| BinaryValue::String(name.clone()))
                    .collect(),
            ),
        );
        if let Some(prev) = &self.previous {
            map.insert("previous".to_owned(), BinaryValue::String(prev.clone()));
        }
        Some(BinaryValue::Map(map))
    }
}

/// Candidate window submitted to `TilingEngine::adopt` or `float_scratchpad`.
#[derive(Debug, Clone, PartialEq)]
pub struct Candidate<Key> {
    pub key: Key,
    pub pid: i32,
    pub bundle_id: Option<String>,
    pub app_name: Option<String>,
    pub frame: Frame,
    pub role: Option<String>,
    /// `None` when unreadable; a window that is not `AXStandardWindow` floats.
    pub subrole: Option<String>,
    pub title: Option<String>,
}

impl<Key> Candidate<Key> {
    pub fn new(key: Key, pid: i32, frame: Frame) -> Self {
        Self {
            key,
            pid,
            bundle_id: None,
            app_name: None,
            frame,
            role: Some(AX_WINDOW_ROLE.to_owned()),
            subrole: Some(AX_STANDARD_WINDOW_SUBROLE.to_owned()),
            title: None,
        }
    }
}

/// Pure, synchronous tiling engine parameterized by window key and driver.
pub struct TilingEngine<Key: Clone + Eq + Hash, Driver: TilingWindowDriver<Key>> {
    driver: Driver,
    settings: TilingSettings,
    window_rules: Vec<WindowRule>,
    workspaces: TilingWorkspaces<Key>,
    pids: HashMap<Key, i32>,
    identities: HashMap<Key, TilingWindowIdentity>,
    bundle_ids: HashMap<Key, String>,
    restoring: Option<TilingRestore<Key>>,
    screens: Vec<WindowScreenLayout>,
    applied: HashMap<Key, Frame>,
    parked: HashSet<Key>,
    reparked: HashSet<Key>,
    floating_frames: HashMap<Key, Frame>,
    focused: Option<Key>,
    last_focused: HashMap<String, Key>,
    last_status: Option<TilingStatus>,
    layout_dirty: bool,
    layout_change_count: u64,
    pending_status_changes: Vec<TilingStatus>,
}

impl<Key: Clone + Eq + Hash, Driver: TilingWindowDriver<Key>> TilingEngine<Key, Driver> {
    pub fn new(driver: Driver, settings: TilingSettings, window_rules: Vec<WindowRule>) -> Self {
        let workspaces = TilingWorkspaces::new(
            settings.workspaces.clone(),
            settings.pinned.clone(),
            settings.layout,
            settings.orientation,
        );
        Self {
            driver,
            settings,
            window_rules,
            workspaces,
            pids: HashMap::new(),
            identities: HashMap::new(),
            bundle_ids: HashMap::new(),
            restoring: None,
            screens: Vec::new(),
            applied: HashMap::new(),
            parked: HashSet::new(),
            reparked: HashSet::new(),
            floating_frames: HashMap::new(),
            focused: None,
            last_focused: HashMap::new(),
            last_status: None,
            layout_dirty: false,
            layout_change_count: 0,
            pending_status_changes: Vec::new(),
        }
    }

    pub fn driver(&self) -> &Driver {
        &self.driver
    }

    pub fn driver_mut(&mut self) -> &mut Driver {
        &mut self.driver
    }

    pub fn settings(&self) -> &TilingSettings {
        &self.settings
    }

    pub fn workspaces(&self) -> &TilingWorkspaces<Key> {
        &self.workspaces
    }

    pub fn screens(&self) -> &[WindowScreenLayout] {
        &self.screens
    }

    pub fn focused(&self) -> Option<&Key> {
        self.focused.as_ref()
    }

    pub fn last_focused(&self) -> &HashMap<String, Key> {
        &self.last_focused
    }

    pub fn update_window_rules(&mut self, rules: Vec<WindowRule>) {
        self.window_rules = rules;
    }

    pub fn manages(&self, key: &Key) -> bool {
        self.pids.contains_key(key)
    }

    pub fn managed_keys(&self) -> Vec<Key> {
        self.pids.keys().cloned().collect()
    }

    pub fn is_parked(&self, key: &Key) -> bool {
        self.parked.contains(key)
    }

    /// True when `key` is managed by the engine and currently tiled (not floating).
    pub fn is_tiled(&self, key: &Key) -> bool {
        let Some(name) = self.workspaces.workspace_of(key) else {
            return false;
        };
        let Some(workspace) = self.workspaces.workspace(&name) else {
            return false;
        };
        !workspace.floating.contains(key)
    }

    pub fn status(&self) -> TilingStatus {
        TilingStatus {
            focused: self.workspaces.focused().map(ToOwned::to_owned),
            listed: self.workspaces.listed(),
            previous: self.workspaces.previous().map(ToOwned::to_owned),
        }
    }

    pub fn take_layout_dirty(&mut self) -> bool {
        std::mem::take(&mut self.layout_dirty)
    }

    pub fn layout_change_count(&self) -> u64 {
        self.layout_change_count
    }

    pub fn take_status_changes(&mut self) -> Vec<TilingStatus> {
        std::mem::take(&mut self.pending_status_changes)
    }

    /// Ensures `candidate` floats on the currently visible workspace of `display_id`
    /// (adopting if new, unparking if hidden, untiling if tiled).
    pub fn float_scratchpad(&mut self, candidate: Candidate<Key>, frame: Frame, display_id: &str) {
        let target_workspace = self
            .workspaces
            .visible()
            .get(display_id)
            .cloned()
            .or_else(|| self.workspaces.focused().map(ToOwned::to_owned));
        let Some(target_workspace) = target_workspace else {
            return;
        };
        let key = candidate.key;
        if !self.pids.contains_key(&key) {
            let focused_anchor = self.focused.clone();
            self.workspaces.add(
                key.clone(),
                Some(display_id),
                Some(&target_workspace),
                true,
                focused_anchor.as_ref(),
            );
            self.pids.insert(key.clone(), candidate.pid);
            if let Some(bundle) = candidate.bundle_id {
                self.bundle_ids.insert(key.clone(), bundle);
            }
        } else {
            if self.workspaces.workspace_of(&key).as_deref() != Some(target_workspace.as_str()) {
                self.workspaces.move_window(&key, &target_workspace);
            }
            if self.is_tiled(&key) {
                self.workspaces.toggle_floating(&key, None);
            }
        }
        self.parked.remove(&key);
        self.reparked.remove(&key);
        self.floating_frames.insert(key.clone(), frame);
        self.applied.insert(key.clone(), frame);
        self.focused = Some(key.clone());
        self.last_focused.insert(target_workspace, key);
        self.workspaces.focus_display(display_id);
        self.relayout();
        self.publish();
    }

    /// Routes standard `window move --position=...` commands to tiling equivalents
    /// when `key` is managed and tiled.
    pub fn route_window_move(&mut self, key: &Key, position: &str) -> bool {
        let Some(cmd) = tiling_command_for_position(position) else {
            return false;
        };
        if !self.manages(key) || !self.is_tiled(key) {
            return false;
        }
        self.focus(key.clone());
        let _ = self.perform_tile(cmd);
        true
    }

    /// Directional focus across visible tiled windows: first within the focused
    /// workspace, then crossing into another display's visible workspace.
    pub fn focus_directional(&mut self, direction: WindowFocusDirection) -> Option<Key> {
        let source = self.focused.clone()?;
        let source_workspace = self.workspaces.workspace_of(&source)?;

        let make_candidate = |key: &Key| -> Option<(Key, Frame)> {
            if self.parked.contains(key) {
                return None;
            }
            let frame = self
                .applied
                .get(key)
                .copied()
                .or_else(|| self.floating_frames.get(key).copied())
                .or_else(|| self.driver.tiling_frame(key))?;
            Some((key.clone(), frame))
        };

        // 1. Prefer a visible tiled sibling in the same workspace.
        let same_keys = self
            .workspaces
            .workspace(&source_workspace)
            .map(|ws| ws.tree.windows())
            .unwrap_or_default();
        let same_candidates: Vec<(Key, Frame)> =
            same_keys.iter().filter_map(make_candidate).collect();
        if let Some(target) = nearest_in_direction(direction, &source, &same_candidates) {
            self.focus(target.clone());
            self.driver.tiling_raise(&target);
            return Some(target);
        }

        // 2. Otherwise cross monitor boundaries into another display's visible workspace.
        let mut visible_keys = Vec::new();
        for display in self.workspaces.displays() {
            if let Some(name) = self.workspaces.visible().get(&display.identity)
                && let Some(ws) = self.workspaces.workspace(name)
            {
                visible_keys.extend(ws.tree.windows());
            }
        }
        let all_candidates: Vec<(Key, Frame)> =
            visible_keys.iter().filter_map(make_candidate).collect();
        if let Some(target) = nearest_in_direction(direction, &source, &all_candidates) {
            self.focus(target.clone());
            self.driver.tiling_raise(&target);
            return Some(target);
        }
        None
    }

    pub fn restore(&mut self, state: TilingPersistedState) {
        if !self.pids.is_empty() || state.malformation().is_some() {
            return;
        }
        self.workspaces.restore(&state);
        self.restoring = Some(TilingRestore::new(state));
    }

    pub fn snapshot(&self) -> TilingPersistedState {
        let mut windows = Vec::new();
        let mut slots: HashMap<Key, usize> = HashMap::new();
        let listed = self.workspaces.listed();
        for name in &listed {
            if let Some(ws) = self.workspaces.workspace(name) {
                for key in ws.windows() {
                    let Some(mut identity) = self.identities.get(&key).cloned() else {
                        continue;
                    };
                    identity.frame = self
                        .floating_frames
                        .get(&key)
                        .copied()
                        .or_else(|| self.applied.get(&key).copied())
                        .or(identity.frame);
                    slots.insert(key, windows.len());
                    windows.push(identity);
                }
            }
        }
        let mut stored = Vec::new();
        for name in &listed {
            let Some(workspace) = self.workspaces.workspace(name) else {
                continue;
            };
            stored.push(TilingPersistedWorkspace {
                name: name.clone(),
                display: self.workspaces.home().get(name).cloned(),
                tree: workspace
                    .tree
                    .compact_map_windows(|k| slots.get(k).copied()),
                floating: workspace
                    .floating
                    .iter()
                    .filter_map(|k| slots.get(k).copied())
                    .collect(),
                fullscreen: workspace
                    .fullscreen
                    .as_ref()
                    .and_then(|k| slots.get(k).copied()),
            });
        }
        TilingPersistedState::new(
            self.workspaces.focused_display().map(ToOwned::to_owned),
            self.workspaces.visible().clone(),
            stored,
            windows,
        )
    }

    // -- Inputs --------------------------------------------------------------

    pub fn update_settings(&mut self, settings: TilingSettings) {
        if settings == self.settings {
            return;
        }
        let starts_persisting = settings.persist && !self.settings.persist;
        self.settings = settings;
        if starts_persisting {
            for name in self.workspaces.listed() {
                if let Some(ws) = self.workspaces.workspace(&name) {
                    for key in ws.windows() {
                        let Some(bundle) = self.bundle_ids.get(&key).cloned() else {
                            continue;
                        };
                        let number = self.driver.tiling_window_number(&key);
                        let hash = self.driver.tiling_title(&key).map(|t| title_hash(&t));
                        let frame = self
                            .floating_frames
                            .get(&key)
                            .copied()
                            .or_else(|| self.applied.get(&key).copied());
                        self.identities.insert(
                            key,
                            TilingWindowIdentity {
                                bundle_id: bundle,
                                window_number: number,
                                title_hash: hash,
                                frame,
                            },
                        );
                    }
                }
            }
        }
        self.workspaces.configure(
            self.settings.workspaces.clone(),
            self.settings.pinned.clone(),
            self.settings.layout,
            self.settings.orientation,
        );
        let current_displays = self.workspaces.displays().to_vec();
        self.workspaces.set_displays(current_displays);
        self.relayout();
        self.publish();
    }

    pub fn set_screens(&mut self, screens: Vec<WindowScreenLayout>) {
        if screens.is_empty() {
            return;
        }
        let prev_ids: Vec<&str> = self.screens.iter().map(|s| s.identity.as_str()).collect();
        let next_ids: Vec<&str> = screens.iter().map(|s| s.identity.as_str()).collect();
        let displays_changed = prev_ids != next_ids;
        self.screens = screens;
        if displays_changed {
            let displays = Self::displays(&self.screens);
            self.workspaces.set_displays(displays);
        }
        self.relayout();
        self.publish();
    }

    pub fn adopt(&mut self, candidates: Vec<Candidate<Key>>) {
        let mut adopted = false;
        for candidate in candidates {
            if self.pids.contains_key(&candidate.key) {
                continue;
            }
            let mut cached_title: Option<Option<String>> = None;
            let rule = WindowRule::first_matching(
                &self.window_rules,
                candidate.bundle_id.as_deref(),
                candidate.app_name.as_deref(),
                || candidate.role.clone(),
                || candidate.subrole.clone(),
                || {
                    cached_title
                        .get_or_insert_with(|| {
                            candidate
                                .title
                                .clone()
                                .or_else(|| self.driver.tiling_title(&candidate.key))
                        })
                        .clone()
                },
                WindowRule::has_tiling_action,
            )
            .cloned();

            let number = if self.settings.persist {
                self.driver.tiling_window_number(&candidate.key)
            } else {
                None
            };

            let restore_match = candidate.bundle_id.as_deref().and_then(|bundle| {
                self.restoring.as_mut()?.claim(
                    candidate.key.clone(),
                    bundle,
                    || number,
                    || {
                        cached_title
                            .get_or_insert_with(|| {
                                candidate
                                    .title
                                    .clone()
                                    .or_else(|| self.driver.tiling_title(&candidate.key))
                            })
                            .clone()
                    },
                    candidate.frame,
                )
            });

            let floats = rule
                .as_ref()
                .and_then(|r| r.floats)
                .or_else(|| restore_match.as_ref().map(|m| m.floating))
                .unwrap_or_else(|| {
                    candidate
                        .subrole
                        .as_deref()
                        .is_some_and(|s| s != AX_STANDARD_WINDOW_SUBROLE)
                });

            let destination = rule
                .as_ref()
                .and_then(|r| r.workspace.as_deref())
                .or_else(|| restore_match.as_ref().map(|m| m.workspace.as_str()));

            let display_id = self.identity_containing(candidate.frame);
            let focused_anchor = self.focused.clone();
            self.workspaces.add(
                candidate.key.clone(),
                display_id.as_deref(),
                destination,
                floats,
                focused_anchor.as_ref(),
            );

            if !floats && let Some(rule_layout) = rule.as_ref().and_then(|r| r.layout) {
                let key_ref = candidate.key.clone();
                self.workspaces.update_tree_holding(&key_ref, |tree| {
                    tree.set_layout(rule_layout, Some(&key_ref))
                });
            }

            self.pids.insert(candidate.key.clone(), candidate.pid);
            if let Some(bundle) = &candidate.bundle_id {
                self.bundle_ids
                    .insert(candidate.key.clone(), bundle.clone());
            }

            if self.settings.persist
                && let Some(bundle) = &candidate.bundle_id
            {
                if restore_match.is_none() {
                    cached_title.get_or_insert_with(|| {
                        candidate
                            .title
                            .clone()
                            .or_else(|| self.driver.tiling_title(&candidate.key))
                    });
                }
                let hash = cached_title
                    .as_ref()
                    .and_then(|t| t.as_deref())
                    .map(title_hash)
                    .or_else(|| {
                        self.restoring
                            .as_ref()
                            .and_then(|r| r.identity(&candidate.key))
                            .and_then(|id| id.title_hash.clone())
                    });
                self.identities.insert(
                    candidate.key.clone(),
                    TilingWindowIdentity {
                        bundle_id: bundle.clone(),
                        window_number: number,
                        title_hash: hash,
                        frame: Some(candidate.frame),
                    },
                );
            }

            if let Some(matched) = restore_match
                && let Some(name) = self.workspaces.workspace_of(&candidate.key)
            {
                let rule_overrides = rule.as_ref().is_some_and(|r| {
                    r.workspace.is_some() || r.floats.is_some() || r.layout.is_some()
                });
                if rule_overrides && let Some(restoring) = self.restoring.as_mut() {
                    restoring.forget(&candidate.key);
                    restoring.close(&name);
                    restoring.close(&matched.workspace);
                }
                if let Some((tree, floating, fullscreen)) = self
                    .restoring
                    .as_ref()
                    .and_then(|r| r.projection(&matched.workspace))
                {
                    self.workspaces.restore_workspace(
                        &matched.workspace,
                        tree,
                        floating,
                        fullscreen,
                    );
                }
            }

            if floats {
                if let Some(move_params) = rule.as_ref().and_then(|r| r.move_params)
                    && let Some(move_layout) = move_params.layout
                    && !self.screens.is_empty()
                {
                    let current_index = screen_index(candidate.frame, &self.screens);
                    let target_index =
                        relative_screen_index(current_index, move_params.screen, &self.screens);
                    let target_screen = self.screens[target_index].clone();
                    let target_frame = rect_for_layout(move_layout, target_screen.usable_frame);
                    self.floating_frames
                        .insert(candidate.key.clone(), target_frame);
                    if let Some(ws_name) = self.workspaces.workspace_of(&candidate.key)
                        && self.workspaces.display_showing(&ws_name).is_some()
                    {
                        self.driver.tiling_apply(
                            target_frame,
                            &candidate.key,
                            target_screen.usable_frame,
                        );
                        self.applied.insert(candidate.key.clone(), target_frame);
                    }
                } else {
                    self.floating_frames
                        .insert(candidate.key.clone(), candidate.frame);
                }
            }
            adopted = true;
        }
        if !adopted {
            return;
        }
        self.relayout();
        self.publish();
    }

    fn remove_window_state(&mut self, key: &Key) -> bool {
        if self.pids.remove(key).is_none() {
            return false;
        }
        self.workspaces.remove(key);
        if let Some(restoring) = self.restoring.as_mut() {
            restoring.forget(key);
        }
        self.identities.remove(key);
        self.bundle_ids.remove(key);
        self.applied.remove(key);
        self.parked.remove(key);
        self.reparked.remove(key);
        self.floating_frames.remove(key);
        if self.focused.as_ref() == Some(key) {
            self.focused = None;
        }
        self.last_focused.retain(|_, v| v != key);
        true
    }

    /// The window closed, was minimized, or its app quit.
    pub fn forget(&mut self, key: &Key) {
        if !self.remove_window_state(key) {
            return;
        }
        self.relayout();
        self.publish();
    }

    /// Batch-remove every window of a terminated app before one relayout/publish.
    pub fn forget_pid(&mut self, pid: i32) -> Vec<Key> {
        let keys: Vec<Key> = self
            .pids
            .iter()
            .filter(|(_, p)| **p == pid)
            .map(|(k, _)| k.clone())
            .collect();
        if keys.is_empty() {
            return keys;
        }
        for key in &keys {
            self.remove_window_state(key);
        }
        self.relayout();
        self.publish();
        keys
    }

    pub fn focus(&mut self, key: Key) {
        if !self.pids.contains_key(&key) {
            return;
        }
        let Some(name) = self.workspaces.workspace_of(&key) else {
            return;
        };
        self.focused = Some(key.clone());
        self.last_focused.insert(name.clone(), key);
        if let Some(display) = self.workspaces.display_showing(&name) {
            self.workspaces.focus_display(&display);
        } else {
            self.workspaces.switch_to(&name);
            self.relayout();
        }
        self.publish();
    }

    pub fn user_moved(&mut self, key: &Key, frame: Frame, point: Option<Point>) {
        let Some(name) = self.hand_drag(key, frame) else {
            return;
        };
        if let Some(restoring) = self.restoring.as_mut() {
            restoring.close(&name);
        }
        let drop = point.unwrap_or_else(|| frame.center());
        let drop_other = self.workspaces.workspace(&name).and_then(|ws| {
            if ws.fullscreen.as_ref() == Some(key) {
                return None;
            }
            solver::drop_target(key, drop, &ws.tree, &self.applied)
        });
        if let Some(other) = drop_other {
            self.workspaces
                .update_tree_holding(key, |tree| tree.swap(key, &other));
            self.applied.remove(&other);
        } else if let Some(target) = self
            .identity_at(drop)
            .or_else(|| self.identity_containing(frame))
            && let Some(shown) = self.workspaces.visible().get(&target).cloned()
            && shown != name
        {
            self.workspaces.move_window(key, &shown);
            self.workspaces.focus_display(&target);
        }
        self.applied.remove(key);
        self.relayout();
        self.publish();
    }

    pub fn user_resized(&mut self, key: &Key, frame: Frame) {
        let Some(name) = self.hand_drag(key, frame) else {
            return;
        };
        if let Some(restoring) = self.restoring.as_mut() {
            restoring.close(&name);
        }
        if let Some(before) = self.applied.get(key).copied()
            && let Some(ws) = self.workspaces.workspace(&name)
            && ws.fullscreen.as_ref() != Some(key)
            && let Some(usable) = self.usable_frame_showing(&name)
        {
            let growth: Vec<(WindowFocusDirection, f64)> = [
                (WindowFocusDirection::Left, before.min_x() - frame.min_x()),
                (WindowFocusDirection::Right, frame.max_x() - before.max_x()),
                (WindowFocusDirection::Up, frame.max_y() - before.max_y()),
                (WindowFocusDirection::Down, before.min_y() - frame.min_y()),
            ]
            .into_iter()
            .filter(|(_, delta)| delta.abs() >= 1.0)
            .collect();
            if !growth.is_empty() {
                let mut tree = ws.tree.clone();
                let container_frames = solver::container_frames(
                    &tree,
                    usable,
                    self.settings.gaps,
                    self.settings.accordion_padding,
                );
                for (direction, points) in growth {
                    let Some(path) = tree.resize_edge_target(key, direction) else {
                        continue;
                    };
                    let Some(container) = tree.container(&path) else {
                        continue;
                    };
                    let Some(&rect) = container_frames.get(&path) else {
                        continue;
                    };
                    let axis = TilingOrientation::from_direction(direction);
                    let gap = match axis {
                        TilingOrientation::Horizontal => self.settings.gaps.inner_horizontal,
                        TilingOrientation::Vertical => self.settings.gaps.inner_vertical,
                    };
                    let axis_len = match axis {
                        TilingOrientation::Horizontal => rect.width,
                        TilingOrientation::Vertical => rect.height,
                    };
                    let length = axis_len - gap * (container.children.len() - 1) as f64;
                    if length <= 0.0 {
                        continue;
                    }
                    tree.resize_edge(key, direction, points / length);
                }
                self.workspaces.update_tree_of(&name, |t| *t = tree);
            }
        }
        self.applied.remove(key);
        self.relayout();
        self.publish();
    }

    fn hand_drag(&mut self, key: &Key, frame: Frame) -> Option<String> {
        if !self.pids.contains_key(key) {
            return None;
        }
        let name = self.workspaces.workspace_of(key)?;
        if self.parked.contains(key) {
            if !self.reparked.insert(key.clone()) {
                return None;
            }
            self.parked.remove(key);
            self.relayout();
            return None;
        }
        if self
            .workspaces
            .workspace(&name)
            .is_some_and(|ws| ws.floating.contains(key))
        {
            if let Some(restoring) = self.restoring.as_mut() {
                restoring.close(&name);
            }
            self.floating_frames.insert(key.clone(), frame);
            self.mark_layout_changed();
            self.applied.remove(key);
            return None;
        }
        Some(name)
    }

    pub fn release_all(&mut self) {
        let Some(main) = self
            .screens
            .iter()
            .find(|s| s.frame.x == 0.0 && s.frame.y == 0.0)
            .or_else(|| self.screens.first())
            .cloned()
        else {
            self.parked.clear();
            self.reparked.clear();
            return;
        };
        let mut ordered = Vec::new();
        for name in self.workspaces.listed() {
            if let Some(ws) = self.workspaces.workspace(&name) {
                for key in ws.windows() {
                    if self.parked.contains(&key) {
                        ordered.push(key);
                    }
                }
            }
        }
        for key in ordered {
            let frame = self
                .floating_frames
                .get(&key)
                .copied()
                .or_else(|| self.applied.get(&key).copied())
                .unwrap_or_else(|| {
                    main.usable_frame.inset_by(
                        main.usable_frame.width / 6.0,
                        main.usable_frame.height / 6.0,
                    )
                });
            let bounds = screen_owning(frame, &self.screens)
                .map(|s| s.usable_frame)
                .unwrap_or(main.usable_frame);
            self.driver.tiling_apply(frame, &key, bounds);
        }
        self.parked.clear();
        self.reparked.clear();
    }

    // -- Commands ------------------------------------------------------------

    pub fn perform_tile(&mut self, command: TilingCommand) -> TilingOutcome {
        let Some(key) = self.focused.clone() else {
            return TilingOutcome::Failed(
                "no focused window is tiled: focus a window Flash tiles first".to_owned(),
            );
        };
        let Some(name) = self.workspaces.workspace_of(&key) else {
            return TilingOutcome::Failed(
                "no focused window is tiled: focus a window Flash tiles first".to_owned(),
            );
        };
        let floating = self
            .workspaces
            .workspace(&name)
            .is_some_and(|ws| ws.floating.contains(&key));
        match command {
            TilingCommand::Move(_)
            | TilingCommand::Swap(_)
            | TilingCommand::Join(_)
            | TilingCommand::Resize { .. }
            | TilingCommand::Fullscreen => {
                if floating {
                    return TilingOutcome::Failed(
                        "the focused window floats: tile float tiles it again".to_owned(),
                    );
                }
            }
            TilingCommand::Float
            | TilingCommand::Layout(_)
            | TilingCommand::Balance
            | TilingCommand::Flatten => {}
        }
        if let Some(restoring) = self.restoring.as_mut() {
            restoring.close(&name);
        }
        match command {
            TilingCommand::Float => {
                self.workspaces.toggle_floating(&key, None);
                if !floating {
                    let remembered = self
                        .applied
                        .get(&key)
                        .copied()
                        .or_else(|| self.driver.tiling_frame(&key));
                    if let Some(f) = remembered {
                        self.floating_frames.insert(key.clone(), f);
                    }
                }
            }
            TilingCommand::Move(direction) => {
                self.workspaces.update_tree_holding(&key, |tree| {
                    tree.move_window(&key, direction);
                });
            }
            TilingCommand::Swap(direction) => {
                let candidates: Vec<(Key, Frame)> = self
                    .workspaces
                    .workspace(&name)
                    .map(|ws| ws.tree.windows())
                    .unwrap_or_default()
                    .into_iter()
                    .filter_map(|id| self.applied.get(&id).copied().map(|f| (id, f)))
                    .collect();
                let Some(other) = nearest_in_direction(direction, &key, &candidates) else {
                    return TilingOutcome::Done;
                };
                self.workspaces.update_tree_holding(&key, |tree| {
                    tree.swap(&key, &other);
                });
            }
            TilingCommand::Join(direction) => {
                self.workspaces.update_tree_holding(&key, |tree| {
                    tree.join(&key, direction);
                });
            }
            TilingCommand::Layout(request) => {
                self.workspaces
                    .update_tree_holding(&key, |tree| match request {
                        TilingLayoutRequest::Tiles => {
                            tree.set_layout(TilingLayoutKind::Tiles, Some(&key))
                        }
                        TilingLayoutRequest::Accordion => {
                            tree.set_layout(TilingLayoutKind::Accordion, Some(&key));
                        }
                        TilingLayoutRequest::Horizontal => {
                            tree.set_orientation(TilingOrientation::Horizontal, Some(&key));
                        }
                        TilingLayoutRequest::Vertical => {
                            tree.set_orientation(TilingOrientation::Vertical, Some(&key));
                        }
                        TilingLayoutRequest::Toggle => {
                            let next = tree.layout_around(Some(&key)).0.toggled();
                            tree.set_layout(next, Some(&key));
                        }
                    });
            }
            TilingCommand::Resize { dimension, amount } => {
                let Some(tree) = self.workspaces.workspace(&name).map(|ws| ws.tree.clone()) else {
                    return TilingOutcome::Done;
                };
                let Some(usable) = self.usable_frame_showing(&name) else {
                    return TilingOutcome::Done;
                };
                let axis = match dimension {
                    TilingResizeDimension::Width => TilingOrientation::Horizontal,
                    TilingResizeDimension::Height => TilingOrientation::Vertical,
                    TilingResizeDimension::Smart => tree.layout_around(Some(&key)).1,
                };
                let lengths = solver::container_frames(
                    &tree,
                    usable,
                    self.settings.gaps,
                    self.settings.accordion_padding,
                );
                let Some(path) = tree.resize_target(&key, axis) else {
                    return TilingOutcome::Done;
                };
                let Some(&rect) = lengths.get(&path) else {
                    return TilingOutcome::Done;
                };
                let length = match axis {
                    TilingOrientation::Horizontal => rect.width,
                    TilingOrientation::Vertical => rect.height,
                };
                if length <= 0.0 {
                    return TilingOutcome::Done;
                }
                self.workspaces.update_tree_holding(&key, |tree| {
                    tree.resize(&key, axis, f64::from(amount) / length);
                });
            }
            TilingCommand::Balance => {
                self.workspaces.update_tree_of(&name, |tree| tree.balance());
            }
            TilingCommand::Flatten => {
                self.workspaces.update_tree_of(&name, |tree| tree.flatten());
            }
            TilingCommand::Fullscreen => {
                self.workspaces.toggle_fullscreen(&key);
            }
        }
        self.relayout();
        if matches!(command, TilingCommand::Fullscreen) {
            self.driver.tiling_raise(&key);
        }
        self.publish();
        TilingOutcome::Done
    }

    pub fn perform_workspace(&mut self, command: WorkspaceCommand) -> TilingOutcome {
        match command {
            WorkspaceCommand::SwitchTo(name) => {
                if !is_valid_workspace_name(&name) {
                    return TilingOutcome::Failed(
                        "a workspace name is one word, at most 32 characters".to_owned(),
                    );
                }
                self.workspaces.switch_to(&name);
            }
            WorkspaceCommand::Next => self.workspaces.cycle(1),
            WorkspaceCommand::Previous => self.workspaces.cycle(-1),
            WorkspaceCommand::BackAndForth => {
                if self.workspaces.previous().is_none() {
                    return TilingOutcome::Failed("no previous workspace yet".to_owned());
                }
                self.workspaces.back_and_forth();
            }
            WorkspaceCommand::MoveWindow(name) => {
                if !is_valid_workspace_name(&name) {
                    return TilingOutcome::Failed(
                        "a workspace name is one word, at most 32 characters".to_owned(),
                    );
                }
                let Some(key) = self.focused.clone().filter(|k| self.pids.contains_key(k)) else {
                    return TilingOutcome::Failed(
                        "no focused window is tiled: focus a window Flash tiles first".to_owned(),
                    );
                };
                if let Some(old) = self.workspaces.workspace_of(&key)
                    && let Some(restoring) = self.restoring.as_mut()
                {
                    restoring.close(&old);
                }
                if let Some(restoring) = self.restoring.as_mut() {
                    restoring.close(&name);
                }
                self.workspaces.move_window(&key, &name);
            }
            WorkspaceCommand::MoveToMonitor(step) => {
                if self.workspaces.displays().len() <= 1 {
                    return TilingOutcome::Failed("only one display".to_owned());
                }
                self.workspaces.move_focused_workspace(step);
            }
            WorkspaceCommand::List => {
                return TilingOutcome::Output(self.listing());
            }
        }
        self.relayout();
        self.focus_focused_workspace();
        self.publish();
        TilingOutcome::Done
    }

    pub fn listing(&self) -> String {
        self.workspaces
            .listed()
            .into_iter()
            .map(|name| {
                let count = self
                    .workspaces
                    .workspace(&name)
                    .map_or(0, |ws| ws.windows().len());
                let plural = if count == 1 { "" } else { "s" };
                let mut line = format!("{name}\t{count} window{plural}");
                if let Some(display) = self.workspaces.display_showing(&name)
                    && let Some(index) = self
                        .workspaces
                        .displays()
                        .iter()
                        .position(|d| d.identity == display)
                {
                    line.push_str(&format!("\tdisplay {}", index + 1));
                }
                if self.workspaces.focused() == Some(name.as_str()) {
                    line.push_str("\t*");
                }
                line
            })
            .collect::<Vec<_>>()
            .join("\n")
    }

    // -- Layout --------------------------------------------------------------

    /// Write what changed in deterministic display -> tree -> floating order,
    /// then park hidden workspaces in listed -> tree -> floating order.
    pub fn relayout(&mut self) {
        let mut desired: Vec<(Key, Frame, Frame)> = Vec::new();
        for display in self.workspaces.displays() {
            let Some(name) = self.workspaces.visible().get(&display.identity) else {
                continue;
            };
            let Some(screen) = self.screens.iter().find(|s| s.identity == display.identity) else {
                continue;
            };
            let Some(workspace) = self.workspaces.workspace(name) else {
                continue;
            };
            let usable = screen.usable_frame;
            let mut frames = solver::frames(
                &workspace.tree,
                usable,
                self.settings.gaps,
                self.settings.accordion_padding,
            );
            if let Some(full) = &workspace.fullscreen {
                frames.insert(full.clone(), Self::outer_area(usable, self.settings.gaps));
            }
            for key in workspace.tree.windows() {
                if let Some(&frame) = frames.get(&key) {
                    desired.push((key, frame, usable));
                }
            }
            for key in &workspace.floating {
                if self.parked.contains(key) {
                    let frame = self.floating_frames.get(key).copied().unwrap_or_else(|| {
                        usable
                            .inset_by(usable.width / 6.0, usable.height / 6.0)
                            .integral()
                    });
                    desired.push((key.clone(), frame, usable));
                }
            }
        }
        for (key, frame, bounds) in desired {
            if self.parked.contains(&key) || self.applied.get(&key).copied() != Some(frame) {
                self.driver.tiling_apply(frame, &key, bounds);
                self.applied.insert(key.clone(), frame);
                self.parked.remove(&key);
                self.reparked.remove(&key);
            }
        }
        let hidden = self.workspaces.hidden_windows();
        for key in hidden {
            if self.parked.contains(&key) {
                continue;
            }
            if let Some(name) = self.workspaces.workspace_of(&key)
                && self
                    .workspaces
                    .workspace(&name)
                    .is_some_and(|ws| ws.floating.contains(&key))
                && let Some(live_frame) = self.driver.tiling_frame(&key)
            {
                self.floating_frames.insert(key.clone(), live_frame);
            }
            let Some(top_left) = self.parking_origin(&key) else {
                continue;
            };
            self.driver.tiling_park(&key, top_left);
            self.parked.insert(key);
        }
    }

    fn outer_area(usable: Frame, gaps: TilingGaps) -> Frame {
        Frame::new(
            usable.min_x() + gaps.outer_left,
            usable.min_y() + gaps.outer_bottom,
            usable.width - gaps.outer_left - gaps.outer_right,
            usable.height - gaps.outer_top - gaps.outer_bottom,
        )
        .integral()
    }

    fn parking_origin(&self, key: &Key) -> Option<Point> {
        let home = self
            .workspaces
            .workspace_of(key)
            .and_then(|ws| self.workspaces.home().get(&ws).cloned());
        let screen = home
            .as_deref()
            .and_then(|h| self.screens.iter().find(|s| s.identity == h))
            .or_else(|| {
                self.screens
                    .iter()
                    .find(|s| s.frame.x == 0.0 && s.frame.y == 0.0)
            })
            .or_else(|| self.screens.first())?;
        let size = self
            .applied
            .get(key)
            .map(|f| f.size())
            .or_else(|| self.floating_frames.get(key).map(|f| f.size()))
            .or_else(|| self.driver.tiling_frame(key).map(|f| f.size()))
            .unwrap_or_else(|| screen.frame.size());
        let top = screen.frame.min_y() + 1.0;
        let origins = [
            Point::new(screen.frame.max_x() - 1.0, top),
            Point::new(screen.frame.min_x() + 1.0 - size.width, top),
        ];
        let others: Vec<Frame> = self
            .screens
            .iter()
            .filter(|s| s.identity != screen.identity)
            .map(|s| s.frame)
            .collect();
        let covered = |origin: Point| -> f64 {
            let rect = Frame::new(origin.x, origin.y - size.height, size.width, size.height);
            others
                .iter()
                .map(|frame| frame.intersection_area(rect))
                .sum()
        };
        if covered(origins[1]) < covered(origins[0]) {
            Some(origins[1])
        } else {
            Some(origins[0])
        }
    }

    fn usable_frame_showing(&self, name: &str) -> Option<Frame> {
        let identity = self.workspaces.display_showing(name)?;
        self.screens
            .iter()
            .find(|s| s.identity == identity)
            .map(|s| s.usable_frame)
    }

    fn focus_focused_workspace(&mut self) {
        let Some(name) = self.workspaces.focused().map(ToOwned::to_owned) else {
            return;
        };
        let Some(workspace) = self.workspaces.workspace(&name) else {
            return;
        };
        let windows = workspace.windows();
        let target = self
            .last_focused
            .get(&name)
            .filter(|k| windows.contains(*k))
            .cloned()
            .or_else(|| windows.into_iter().next());
        if let Some(target) = target {
            self.driver.tiling_raise(&target);
        }
    }

    fn identity_at(&self, point: Point) -> Option<String> {
        self.screens
            .iter()
            .find(|s| s.frame.contains_point(point))
            .map(|s| s.identity.clone())
    }

    fn identity_containing(&self, frame: Frame) -> Option<String> {
        screen_owning(frame, &self.screens).map(|s| s.identity.clone())
    }

    fn mark_layout_changed(&mut self) {
        self.layout_dirty = true;
        self.layout_change_count += 1;
    }

    fn publish(&mut self) {
        self.mark_layout_changed();
        let current = self.status();
        if self.last_status.as_ref() == Some(&current) {
            return;
        }
        self.last_status = Some(current.clone());
        self.pending_status_changes.push(current);
    }

    /// Displays left to right, then top to bottom.
    pub fn displays(screens: &[WindowScreenLayout]) -> Vec<TilingDisplay> {
        let mut sorted = screens.to_vec();
        sorted.sort_by(|lhs, rhs| {
            if lhs.frame.min_x() != rhs.frame.min_x() {
                lhs.frame.min_x().total_cmp(&rhs.frame.min_x())
            } else {
                rhs.frame.max_y().total_cmp(&lhs.frame.max_y())
            }
        });
        sorted
            .into_iter()
            .map(|s| TilingDisplay {
                identity: s.identity,
                is_main: s.frame.x == 0.0 && s.frame.y == 0.0,
                is_wide: s.frame.width >= s.frame.height,
            })
            .collect()
    }
}

/// Maps standard NORMAL `window move --position=...` names to their tiling equivalents.
pub fn tiling_command_for_position(position: &str) -> Option<TilingCommand> {
    match position.to_ascii_lowercase().as_str() {
        "lefthalf" => Some(TilingCommand::Move(WindowFocusDirection::Left)),
        "righthalf" => Some(TilingCommand::Move(WindowFocusDirection::Right)),
        "tophalf" => Some(TilingCommand::Move(WindowFocusDirection::Up)),
        "bottomhalf" => Some(TilingCommand::Move(WindowFocusDirection::Down)),
        "maximized" => Some(TilingCommand::Fullscreen),
        "centered" => Some(TilingCommand::Balance),
        _ => None,
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::geometry::{MoveWindowParams, WindowLayout, WindowPosition};
    use crate::tree::TilingTree;

    #[derive(Default)]
    struct FakeDriver {
        frames: HashMap<String, Frame>,
        titles: HashMap<String, String>,
        numbers: HashMap<String, u32>,
        applies: Vec<(String, Frame)>,
        parks: Vec<(String, Point)>,
        raises: Vec<String>,
    }

    impl TilingWindowDriver<String> for FakeDriver {
        fn tiling_window_number(&self, key: &String) -> Option<u32> {
            self.numbers.get(key).copied()
        }

        fn tiling_title(&self, key: &String) -> Option<String> {
            self.titles.get(key).cloned()
        }

        fn tiling_frame(&self, key: &String) -> Option<Frame> {
            self.frames.get(key).copied()
        }

        fn tiling_apply(&mut self, frame: Frame, key: &String, _bounds: Frame) {
            self.applies.push((key.clone(), frame));
            self.frames.insert(key.clone(), frame);
        }

        fn tiling_park(&mut self, key: &String, top_left: Point) {
            self.parks.push((key.clone(), top_left));
            if let Some(&frame) = self.frames.get(key) {
                self.frames.insert(
                    key.clone(),
                    Frame::new(
                        top_left.x,
                        top_left.y - frame.height,
                        frame.width,
                        frame.height,
                    ),
                );
            }
        }

        fn tiling_raise(&mut self, key: &String) {
            self.raises.push(key.clone());
        }
    }

    fn main_screen() -> WindowScreenLayout {
        WindowScreenLayout::new(
            "MAIN",
            Frame::new(0.0, 0.0, 1000.0, 600.0),
            Frame::new(0.0, 0.0, 1000.0, 600.0),
        )
    }

    fn side_screen() -> WindowScreenLayout {
        WindowScreenLayout::new(
            "SIDE",
            Frame::new(1000.0, 0.0, 800.0, 600.0),
            Frame::new(1000.0, 0.0, 800.0, 600.0),
        )
    }

    fn default_settings() -> TilingSettings {
        TilingSettings {
            workspaces: vec!["1".into(), "2".into(), "3".into()],
            ..TilingSettings::default()
        }
    }

    fn make_engine(
        settings: TilingSettings,
        rules: Vec<WindowRule>,
        screens: Vec<WindowScreenLayout>,
    ) -> TilingEngine<String, FakeDriver> {
        let mut engine = TilingEngine::new(FakeDriver::default(), settings, rules);
        engine.set_screens(screens);
        engine
    }

    fn make_window(
        engine: &mut TilingEngine<String, FakeDriver>,
        key: &str,
        pid: i32,
        bundle: &str,
        subrole: Option<&str>,
    ) -> Candidate<String> {
        let frame = Frame::new(100.0, 100.0, 300.0, 200.0);
        engine.driver_mut().frames.insert(key.to_owned(), frame);
        Candidate {
            key: key.to_owned(),
            pid,
            bundle_id: Some(bundle.to_owned()),
            app_name: None,
            frame,
            role: Some(AX_WINDOW_ROLE.to_owned()),
            subrole: subrole.map(ToOwned::to_owned),
            title: None,
        }
    }

    #[test]
    fn adopted_windows_tile_the_display_and_dialogs_float() {
        let mut engine = make_engine(default_settings(), vec![], vec![main_screen()]);
        let a = make_window(
            &mut engine,
            "a",
            1,
            "com.example.App",
            Some(AX_STANDARD_WINDOW_SUBROLE),
        );
        let b = make_window(
            &mut engine,
            "b",
            1,
            "com.example.App",
            Some(AX_STANDARD_WINDOW_SUBROLE),
        );
        let dialog = make_window(
            &mut engine,
            "dialog",
            1,
            "com.example.App",
            Some("AXDialog"),
        );
        engine.adopt(vec![a, b, dialog]);

        assert_eq!(
            engine.driver().frames["a"],
            Frame::new(0.0, 0.0, 500.0, 600.0)
        );
        assert_eq!(
            engine.driver().frames["b"],
            Frame::new(500.0, 0.0, 500.0, 600.0)
        );
        assert!(!engine.driver().applies.iter().any(|(k, _)| k == "dialog"));
        assert!(engine.manages(&"dialog".to_owned()));
        assert!(!engine.is_tiled(&"dialog".to_owned()));
        assert!(engine.is_tiled(&"a".to_owned()));
    }

    #[test]
    fn only_changed_frames_are_written() {
        let mut engine = make_engine(default_settings(), vec![], vec![main_screen()]);
        let a = make_window(
            &mut engine,
            "a",
            1,
            "com.example.App",
            Some(AX_STANDARD_WINDOW_SUBROLE),
        );
        let b = make_window(
            &mut engine,
            "b",
            1,
            "com.example.App",
            Some(AX_STANDARD_WINDOW_SUBROLE),
        );
        engine.adopt(vec![a, b]);
        let writes = engine.driver().applies.len();
        engine.relayout();
        assert_eq!(engine.driver().applies.len(), writes);
    }

    #[test]
    fn rules_float_place_or_send_window_to_workspace() {
        let settings = TilingSettings {
            workspaces: vec!["1".into(), "2".into()],
            ..TilingSettings::default()
        };
        let rules = vec![
            WindowRule {
                bundle_id: Some("com.example.Chat".into()),
                workspace: Some("2".into()),
                ..WindowRule::default()
            },
            WindowRule {
                bundle_id: Some("com.example.Tool".into()),
                title_contains: Some("palette".into()),
                floats: Some(true),
                move_params: Some(MoveWindowParams {
                    layout: Some(WindowLayout::Position(WindowPosition::Centered)),
                    screen: 0,
                }),
                ..WindowRule::default()
            },
            WindowRule {
                app: Some("Notes".into()),
                subrole: Some(AX_STANDARD_WINDOW_SUBROLE.into()),
                layout: Some(TilingLayoutKind::Accordion),
                ..WindowRule::default()
            },
        ];
        let mut engine = make_engine(settings, rules, vec![main_screen()]);
        engine
            .driver_mut()
            .titles
            .insert("tool".to_owned(), "Color Palette".to_owned());
        let a = make_window(
            &mut engine,
            "a",
            1,
            "com.example.App",
            Some(AX_STANDARD_WINDOW_SUBROLE),
        );
        let chat = make_window(
            &mut engine,
            "chat",
            1,
            "com.example.Chat",
            Some(AX_STANDARD_WINDOW_SUBROLE),
        );
        let tool = make_window(
            &mut engine,
            "tool",
            1,
            "com.example.Tool",
            Some(AX_STANDARD_WINDOW_SUBROLE),
        );
        engine.adopt(vec![a, chat, tool]);

        assert_eq!(
            engine
                .workspaces()
                .workspace_of(&"chat".to_owned())
                .as_deref(),
            Some("2")
        );
        assert!(engine.is_parked(&"chat".to_owned()));
        assert_eq!(
            engine.driver().parks.last().map(|(_, p)| *p),
            Some(Point::new(999.0, 1.0))
        );
        assert_eq!(
            engine.workspaces().workspace("1").unwrap().floating,
            vec!["tool"]
        );
        // Floating rule with centered move applied centered frame: 700x480 at (150, 60).
        assert_eq!(
            engine.driver().frames["tool"],
            Frame::new(150.0, 60.0, 700.0, 480.0)
        );
        assert_eq!(
            engine.driver().frames["a"],
            Frame::new(0.0, 0.0, 1000.0, 600.0)
        );

        let mut notes = make_window(
            &mut engine,
            "notes",
            1,
            "com.example.Notes",
            Some(AX_STANDARD_WINDOW_SUBROLE),
        );
        notes.app_name = Some("Notes".into());
        engine.adopt(vec![notes]);
        assert_eq!(
            engine
                .workspaces()
                .workspace("1")
                .unwrap()
                .tree
                .layout_around(Some(&"notes".to_owned()))
                .0,
            TilingLayoutKind::Accordion
        );
    }

    #[test]
    fn switching_parks_and_restores_workspaces() {
        let mut engine = make_engine(default_settings(), vec![], vec![main_screen()]);
        let a = make_window(
            &mut engine,
            "a",
            1,
            "com.example.App",
            Some(AX_STANDARD_WINDOW_SUBROLE),
        );
        let b = make_window(
            &mut engine,
            "b",
            1,
            "com.example.App",
            Some(AX_STANDARD_WINDOW_SUBROLE),
        );
        engine.adopt(vec![a, b]);
        engine.focus("a".to_owned());
        assert_eq!(
            engine.perform_workspace(WorkspaceCommand::SwitchTo("2".into())),
            TilingOutcome::Done
        );
        let parked_keys: HashSet<&str> = engine
            .driver()
            .parks
            .iter()
            .map(|(k, _)| k.as_str())
            .collect();
        assert_eq!(parked_keys, HashSet::from(["a", "b"]));

        let c = make_window(
            &mut engine,
            "c",
            1,
            "com.example.App",
            Some(AX_STANDARD_WINDOW_SUBROLE),
        );
        engine.adopt(vec![c]);
        assert_eq!(
            engine.driver().frames["c"],
            Frame::new(0.0, 0.0, 1000.0, 600.0)
        );

        engine.driver_mut().raises.clear();
        assert_eq!(
            engine.perform_workspace(WorkspaceCommand::BackAndForth),
            TilingOutcome::Done
        );
        assert_eq!(
            engine.driver().frames["a"],
            Frame::new(0.0, 0.0, 500.0, 600.0)
        );
        assert!(engine.is_parked(&"c".to_owned()));
        assert_eq!(engine.driver().raises, vec!["a"]);
        let statuses = engine.take_status_changes();
        let last = statuses.last().unwrap();
        assert_eq!(last.focused.as_deref(), Some("1"));
        assert_eq!(last.previous.as_deref(), Some("2"));
    }

    #[test]
    fn window_parks_away_from_neighboring_display() {
        let mut engine = make_engine(
            default_settings(),
            vec![],
            vec![main_screen(), side_screen()],
        );
        let a = make_window(
            &mut engine,
            "a",
            1,
            "com.example.App",
            Some(AX_STANDARD_WINDOW_SUBROLE),
        );
        engine.adopt(vec![a]);
        engine.focus("a".to_owned());
        assert_eq!(
            engine.perform_workspace(WorkspaceCommand::SwitchTo("3".into())),
            TilingOutcome::Done
        );
        assert_eq!(
            engine.driver().parks.last(),
            Some(&("a".to_owned(), Point::new(-999.0, 1.0)))
        );
        let parked = engine.driver().frames["a"];
        assert_eq!(parked.intersection_area(side_screen().frame), 0.0);
    }

    #[test]
    fn parked_window_app_brings_back_parks_again_once() {
        let mut engine = make_engine(
            default_settings(),
            vec![],
            vec![main_screen(), side_screen()],
        );
        let a = make_window(
            &mut engine,
            "a",
            1,
            "com.example.App",
            Some(AX_STANDARD_WINDOW_SUBROLE),
        );
        engine.adopt(vec![a]);
        engine.focus("a".to_owned());
        let _ = engine.perform_workspace(WorkspaceCommand::SwitchTo("3".into()));
        assert_eq!(engine.driver().parks.len(), 1);

        engine.user_moved(
            &"a".to_owned(),
            Frame::new(1100.0, 100.0, 300.0, 200.0),
            None,
        );
        assert_eq!(engine.driver().parks.len(), 2);
        assert_eq!(
            engine.workspaces().workspace_of(&"a".to_owned()).as_deref(),
            Some("1")
        );

        engine.user_moved(
            &"a".to_owned(),
            Frame::new(1100.0, 100.0, 300.0, 200.0),
            None,
        );
        assert_eq!(engine.driver().parks.len(), 2);
        assert!(engine.is_parked(&"a".to_owned()));
    }

    #[test]
    fn focusing_a_parked_window_shows_its_workspace() {
        let mut engine = make_engine(default_settings(), vec![], vec![main_screen()]);
        let a = make_window(
            &mut engine,
            "a",
            1,
            "com.example.App",
            Some(AX_STANDARD_WINDOW_SUBROLE),
        );
        engine.adopt(vec![a]);
        let _ = engine.perform_workspace(WorkspaceCommand::SwitchTo("2".into()));
        engine.focus("a".to_owned());
        assert_eq!(engine.workspaces().focused(), Some("1"));
        assert!(!engine.is_parked(&"a".to_owned()));
    }

    #[test]
    fn tree_commands_act_on_focused_window() {
        let mut engine = make_engine(default_settings(), vec![], vec![main_screen()]);
        let a = make_window(
            &mut engine,
            "a",
            1,
            "com.example.App",
            Some(AX_STANDARD_WINDOW_SUBROLE),
        );
        let b = make_window(
            &mut engine,
            "b",
            1,
            "com.example.App",
            Some(AX_STANDARD_WINDOW_SUBROLE),
        );
        let c = make_window(
            &mut engine,
            "c",
            1,
            "com.example.App",
            Some(AX_STANDARD_WINDOW_SUBROLE),
        );
        engine.adopt(vec![a, b, c]);
        engine.focus("a".to_owned());

        assert_eq!(
            engine.perform_tile(TilingCommand::Move(WindowFocusDirection::Right)),
            TilingOutcome::Done
        );
        assert_eq!(
            engine.workspaces().workspace("1").unwrap().tree.windows(),
            vec!["b", "a", "c"]
        );
        assert_eq!(
            engine.perform_tile(TilingCommand::Swap(WindowFocusDirection::Right)),
            TilingOutcome::Done
        );
        assert_eq!(
            engine.workspaces().workspace("1").unwrap().tree.windows(),
            vec!["b", "c", "a"]
        );
        assert_eq!(
            engine.perform_tile(TilingCommand::Layout(TilingLayoutRequest::Accordion)),
            TilingOutcome::Done
        );
        assert_eq!(
            engine
                .workspaces()
                .workspace("1")
                .unwrap()
                .tree
                .layout_around(Some(&"a".to_owned()))
                .0,
            TilingLayoutKind::Accordion
        );
        assert_eq!(
            engine.perform_tile(TilingCommand::Layout(TilingLayoutRequest::Toggle)),
            TilingOutcome::Done
        );
        let before = engine.driver().frames["a"].width;
        assert_eq!(
            engine.perform_tile(TilingCommand::Resize {
                dimension: TilingResizeDimension::Width,
                amount: 100
            }),
            TilingOutcome::Done
        );
        assert!((engine.driver().frames["a"].width - (before + 100.0)).abs() <= 1.0);
        assert_eq!(
            engine.perform_tile(TilingCommand::Balance),
            TilingOutcome::Done
        );
        assert!((engine.driver().frames["a"].width - before).abs() <= 1.0);
    }

    #[test]
    fn float_and_fullscreen() {
        let mut engine = make_engine(default_settings(), vec![], vec![main_screen()]);
        let a = make_window(
            &mut engine,
            "a",
            1,
            "com.example.App",
            Some(AX_STANDARD_WINDOW_SUBROLE),
        );
        let b = make_window(
            &mut engine,
            "b",
            1,
            "com.example.App",
            Some(AX_STANDARD_WINDOW_SUBROLE),
        );
        engine.adopt(vec![a, b]);
        engine.focus("a".to_owned());

        assert_eq!(
            engine.perform_tile(TilingCommand::Fullscreen),
            TilingOutcome::Done
        );
        assert_eq!(
            engine.driver().frames["a"],
            Frame::new(0.0, 0.0, 1000.0, 600.0)
        );
        assert_eq!(engine.driver().raises.last().map(String::as_str), Some("a"));
        assert_eq!(
            engine.perform_tile(TilingCommand::Fullscreen),
            TilingOutcome::Done
        );
        assert_eq!(
            engine.perform_tile(TilingCommand::Float),
            TilingOutcome::Done
        );
        assert_eq!(
            engine.driver().frames["b"],
            Frame::new(0.0, 0.0, 1000.0, 600.0)
        );
        assert_eq!(
            engine.perform_tile(TilingCommand::Move(WindowFocusDirection::Left)),
            TilingOutcome::Failed(
                "the focused window floats: tile float tiles it again".to_owned()
            )
        );
    }

    #[test]
    fn drag_onto_another_display_joins_its_workspace() {
        let mut engine = make_engine(
            default_settings(),
            vec![],
            vec![main_screen(), side_screen()],
        );
        let a = make_window(
            &mut engine,
            "a",
            1,
            "com.example.App",
            Some(AX_STANDARD_WINDOW_SUBROLE),
        );
        let b = make_window(
            &mut engine,
            "b",
            1,
            "com.example.App",
            Some(AX_STANDARD_WINDOW_SUBROLE),
        );
        engine.adopt(vec![a, b]);
        engine.user_moved(
            &"b".to_owned(),
            Frame::new(1200.0, 100.0, 300.0, 200.0),
            None,
        );
        assert_eq!(
            engine.workspaces().workspace_of(&"b".to_owned()).as_deref(),
            Some("2")
        );
        assert_eq!(engine.driver().frames["b"], side_screen().usable_frame);
        assert_eq!(engine.driver().frames["a"], main_screen().usable_frame);
    }

    #[test]
    fn drag_dropped_on_another_tile_swaps_them_and_elsewhere_snaps_back() {
        let mut engine = make_engine(default_settings(), vec![], vec![main_screen()]);
        let a = make_window(
            &mut engine,
            "a",
            1,
            "com.example.App",
            Some(AX_STANDARD_WINDOW_SUBROLE),
        );
        let b = make_window(
            &mut engine,
            "b",
            1,
            "com.example.App",
            Some(AX_STANDARD_WINDOW_SUBROLE),
        );
        let c = make_window(
            &mut engine,
            "c",
            1,
            "com.example.App",
            Some(AX_STANDARD_WINDOW_SUBROLE),
        );
        engine.adopt(vec![a, b, c]);
        let from = engine.driver().frames["a"];
        let onto = engine.driver().frames["c"];
        engine.user_moved(
            &"a".to_owned(),
            from.offset_by(onto.mid_x() - from.mid_x(), 0.0),
            Some(Point::new(onto.mid_x(), 300.0)),
        );
        assert_eq!(
            engine.workspaces().workspace("1").unwrap().tree.windows(),
            vec!["c", "b", "a"]
        );
        assert_eq!(engine.driver().frames["a"], onto);
        assert_eq!(engine.driver().frames["c"], from);
        assert_eq!(engine.driver().frames["b"].min_x(), from.max_x());

        // Dropping on own tile snaps back.
        let tile = engine.driver().frames["c"];
        engine.user_moved(
            &"c".to_owned(),
            tile.offset_by(40.0, -30.0),
            Some(Point::new(tile.mid_x(), 270.0)),
        );
        assert_eq!(
            engine.workspaces().workspace("1").unwrap().tree.windows(),
            vec!["c", "b", "a"]
        );
        assert_eq!(engine.driver().frames["c"], tile);
    }

    #[test]
    fn hand_resize_moves_the_split_instead_of_snapping_back() {
        let settings = TilingSettings {
            workspaces: vec!["1".into()],
            gaps: TilingGaps::uniform(10.0, 0.0),
            ..TilingSettings::default()
        };
        let mut engine = make_engine(settings, vec![], vec![main_screen()]);
        let a = make_window(
            &mut engine,
            "a",
            1,
            "com.example.App",
            Some(AX_STANDARD_WINDOW_SUBROLE),
        );
        let b = make_window(
            &mut engine,
            "b",
            1,
            "com.example.App",
            Some(AX_STANDARD_WINDOW_SUBROLE),
        );
        engine.adopt(vec![a, b]);
        assert_eq!(
            engine.driver().frames["a"],
            Frame::new(0.0, 0.0, 495.0, 600.0)
        );
        engine.user_resized(&"a".to_owned(), Frame::new(0.0, 0.0, 595.0, 600.0));
        assert_eq!(
            engine.driver().frames["a"],
            Frame::new(0.0, 0.0, 595.0, 600.0)
        );
        assert_eq!(
            engine.driver().frames["b"],
            Frame::new(605.0, 0.0, 395.0, 600.0)
        );

        engine.user_resized(&"a".to_owned(), Frame::new(-50.0, 0.0, 645.0, 600.0));
        assert_eq!(
            engine.driver().frames["a"],
            Frame::new(0.0, 0.0, 595.0, 600.0)
        );

        let c = make_window(
            &mut engine,
            "c",
            1,
            "com.example.App",
            Some(AX_STANDARD_WINDOW_SUBROLE),
        );
        engine.adopt(vec![c]);
        engine.focus("c".to_owned());
        assert_eq!(
            engine.perform_tile(TilingCommand::Join(WindowFocusDirection::Left)),
            TilingOutcome::Done
        );
        assert_eq!(
            engine.workspaces().workspace("1").unwrap().tree.shape(),
            "h_tiles[a, v_tiles[b, c]]"
        );
        let c_frame = engine.driver().frames["c"];
        assert_eq!(c_frame, Frame::new(605.0, 0.0, 395.0, 295.0));
        engine.user_resized(
            &"c".to_owned(),
            Frame::new(
                c_frame.min_x(),
                c_frame.min_y(),
                c_frame.width,
                c_frame.height + 100.0,
            ),
        );
        assert_eq!(
            engine.driver().frames["c"],
            Frame::new(605.0, 0.0, 395.0, 395.0)
        );
        assert_eq!(
            engine.driver().frames["b"],
            Frame::new(605.0, 405.0, 395.0, 195.0)
        );
    }

    #[test]
    fn workspace_list_marks_focused_and_release_shows_parked() {
        let mut engine = make_engine(
            default_settings(),
            vec![],
            vec![main_screen(), side_screen()],
        );
        let a = make_window(
            &mut engine,
            "a",
            1,
            "com.example.App",
            Some(AX_STANDARD_WINDOW_SUBROLE),
        );
        engine.adopt(vec![a]);
        assert_eq!(
            engine.perform_workspace(WorkspaceCommand::List),
            TilingOutcome::Output(
                "1\t1 window\tdisplay 1\t*\n2\t0 windows\tdisplay 2\n3\t0 windows".to_owned()
            )
        );
        let _ = engine.perform_workspace(WorkspaceCommand::SwitchTo("3".into()));
        assert!(engine.is_parked(&"a".to_owned()));
        engine.release_all();
        assert_eq!(
            engine.driver().frames["a"],
            Frame::new(0.0, 0.0, 1000.0, 600.0)
        );
        assert!(!engine.is_parked(&"a".to_owned()));
    }

    #[test]
    fn forget_pid_batches_and_prunes_last_focused() {
        let mut engine = make_engine(default_settings(), vec![], vec![main_screen()]);
        let keep = make_window(
            &mut engine,
            "keep",
            1,
            "com.example.App",
            Some(AX_STANDARD_WINDOW_SUBROLE),
        );
        let q1 = make_window(
            &mut engine,
            "q1",
            2,
            "com.example.App",
            Some(AX_STANDARD_WINDOW_SUBROLE),
        );
        let q2 = make_window(
            &mut engine,
            "q2",
            2,
            "com.example.App",
            Some(AX_STANDARD_WINDOW_SUBROLE),
        );
        let q3 = make_window(
            &mut engine,
            "q3",
            2,
            "com.example.App",
            Some(AX_STANDARD_WINDOW_SUBROLE),
        );
        engine.adopt(vec![keep, q1, q2, q3]);
        engine.focus("q1".to_owned());
        engine.driver_mut().applies.clear();
        let before_publishes = engine.layout_change_count();

        engine.forget_pid(2);

        let applied_keys: Vec<&str> = engine
            .driver()
            .applies
            .iter()
            .map(|(k, _)| k.as_str())
            .collect();
        assert_eq!(applied_keys, vec!["keep"]);
        assert_eq!(engine.driver().frames["keep"], main_screen().usable_frame);
        assert_eq!(engine.layout_change_count(), before_publishes + 1);
        assert!(!engine.manages(&"q1".to_owned()));
        assert!(!engine.last_focused().contains_key("1"));
    }

    #[test]
    fn float_scratchpad_route_window_move_and_focus_directional() {
        let mut engine = make_engine(
            default_settings(),
            vec![],
            vec![main_screen(), side_screen()],
        );
        let a = make_window(
            &mut engine,
            "a",
            1,
            "com.example.App",
            Some(AX_STANDARD_WINDOW_SUBROLE),
        );
        let b = make_window(
            &mut engine,
            "b",
            1,
            "com.example.App",
            Some(AX_STANDARD_WINDOW_SUBROLE),
        );
        let c = make_window(
            &mut engine,
            "c",
            1,
            "com.example.App",
            Some(AX_STANDARD_WINDOW_SUBROLE),
        );
        engine.adopt(vec![a, b]);
        engine.focus("a".to_owned());

        // Directional focus within workspace.
        assert_eq!(
            engine.focus_directional(WindowFocusDirection::Right),
            Some("b".to_owned())
        );
        assert_eq!(engine.focused().map(String::as_str), Some("b"));

        // Put b on SIDE display, adopt c on MAIN (`[a, c]` on MAIN, `[b]` on SIDE),
        // then step right from a -> c (same workspace) -> b (cross monitor).
        engine.user_moved(
            &"b".to_owned(),
            Frame::new(1200.0, 100.0, 300.0, 200.0),
            None,
        );
        engine.adopt(vec![c]);
        engine.focus("a".to_owned());
        assert_eq!(
            engine.focus_directional(WindowFocusDirection::Right),
            Some("c".to_owned())
        );
        assert_eq!(
            engine.focus_directional(WindowFocusDirection::Right),
            Some("b".to_owned())
        );
        assert_eq!(engine.workspaces().focused(), Some("2"));

        // route_window_move routes lefthalf/maximized/centered on tiled windows, refuses unknown/floating.
        engine.focus("a".to_owned());
        assert!(engine.route_window_move(&"a".to_owned(), "maximized"));
        assert_eq!(
            engine
                .workspaces()
                .workspace("1")
                .unwrap()
                .fullscreen
                .as_deref(),
            Some("a")
        );
        assert!(!engine.route_window_move(&"a".to_owned(), "topleft"));
        assert!(!engine.route_window_move(&"missing".to_owned(), "lefthalf"));

        // float_scratchpad adopts/floats window on display's active workspace.
        let scratch = make_window(
            &mut engine,
            "scratch",
            9,
            "com.example.Term",
            Some(AX_STANDARD_WINDOW_SUBROLE),
        );
        let scratch_frame = Frame::new(200.0, 100.0, 600.0, 400.0);
        engine.float_scratchpad(scratch, scratch_frame, "MAIN");
        assert!(engine.manages(&"scratch".to_owned()));
        assert!(!engine.is_tiled(&"scratch".to_owned()));
        assert!(!engine.route_window_move(&"scratch".to_owned(), "lefthalf"));
    }

    #[test]
    fn restored_workspace_takes_stored_shape_as_windows_arrive() {
        let mut stored = TilingTree::default();
        stored.insert("0".to_owned(), None);
        stored.insert("1".to_owned(), None);
        stored.insert("2".to_owned(), None);
        stored.join(&"1".to_owned(), WindowFocusDirection::Left);
        assert!(stored.resize(&"2".to_owned(), TilingOrientation::Horizontal, 0.25));
        assert_eq!(stored.shape(), "h_tiles[v_tiles[0, 1], 2]");

        let mut displays = BTreeMap::new();
        displays.insert("MAIN".to_owned(), "2".to_owned());
        let id = |bundle: &str, num: Option<u32>, title: Option<&str>| TilingWindowIdentity {
            bundle_id: bundle.to_owned(),
            window_number: num,
            title_hash: title.map(title_hash),
            frame: None,
        };
        let state = TilingPersistedState::new(
            Some("MAIN".to_owned()),
            displays,
            vec![
                TilingPersistedWorkspace {
                    name: "1".to_owned(),
                    display: Some("MAIN".to_owned()),
                    tree: stored.compact_map_windows(|s| s.parse::<usize>().ok()),
                    floating: vec![3],
                    fullscreen: None,
                },
                TilingPersistedWorkspace {
                    name: "2".to_owned(),
                    display: Some("MAIN".to_owned()),
                    tree: TilingTree::window(4),
                    floating: vec![],
                    fullscreen: None,
                },
            ],
            vec![
                id("com.example.App", Some(10), Some("Alpha")),
                id("com.example.App", Some(11), Some("Beta")),
                id("com.example.App", Some(12), Some("Gamma")),
                id("com.example.Tool", None, Some("Palette")),
                id("com.example.Chat", Some(30), Some("Inbox")),
            ],
        );

        let settings = TilingSettings {
            workspaces: vec!["1".into(), "2".into()],
            ..TilingSettings::default()
        };
        let mut engine = TilingEngine::new(FakeDriver::default(), settings, vec![]);
        engine.restore(state);
        engine.set_screens(vec![main_screen()]);
        assert_eq!(engine.workspaces().focused(), Some("2"));

        let win = |eng: &mut TilingEngine<String, FakeDriver>,
                   key: &str,
                   num: Option<u32>,
                   title: Option<&str>,
                   bundle: &str| {
            let c = make_window(eng, key, 1, bundle, Some(AX_STANDARD_WINDOW_SUBROLE));
            if let Some(n) = num {
                eng.driver_mut().numbers.insert(key.to_owned(), n);
            }
            if let Some(t) = title {
                eng.driver_mut().titles.insert(key.to_owned(), t.to_owned());
            }
            c
        };

        let wa = win(&mut engine, "a", Some(10), None, "com.example.App");
        let wb = win(&mut engine, "b", Some(11), None, "com.example.App");
        engine.adopt(vec![wa, wb]);
        assert_eq!(
            engine.workspaces().workspace_of(&"a".to_owned()).as_deref(),
            Some("1")
        );
        assert_eq!(
            engine.workspaces().workspace("1").unwrap().tree.shape(),
            "v_tiles[a, b]"
        );
        assert!(engine.is_parked(&"a".to_owned()));

        let wc = win(&mut engine, "c", Some(99), Some("Gamma"), "com.example.App");
        let wchat = win(&mut engine, "chat", Some(30), None, "com.example.Chat");
        let wnew = win(&mut engine, "new", Some(50), Some("New"), "com.example.App");
        engine.adopt(vec![wc, wchat, wnew]);
        assert_eq!(
            engine.workspaces().workspace("1").unwrap().tree.shape(),
            "h_tiles[v_tiles[a, b], c]"
        );
        assert_eq!(
            engine
                .workspaces()
                .workspace_of(&"chat".to_owned())
                .as_deref(),
            Some("2")
        );
        assert!(!engine.is_parked(&"chat".to_owned()));
        assert_eq!(
            engine.workspaces().workspace("2").unwrap().tree.shape(),
            "h_tiles[chat, new]"
        );

        let wtool = win(
            &mut engine,
            "tool",
            None,
            Some("Palette"),
            "com.example.Tool",
        );
        engine.adopt(vec![wtool]);
        assert_eq!(
            engine.workspaces().workspace("1").unwrap().floating,
            vec!["tool"]
        );

        let _ = engine.perform_workspace(WorkspaceCommand::SwitchTo("1".into()));
        let weights = &engine
            .workspaces()
            .workspace("1")
            .unwrap()
            .tree
            .root()
            .weights;
        assert!((weights[0] - 0.5).abs() < 1e-9);
        assert!((weights[1] - 1.5).abs() < 1e-9);

        let snap = engine.snapshot();
        assert_eq!(snap.windows.len(), 6);
        assert_eq!(snap.displays.get("MAIN").map(String::as_str), Some("1"));
        assert_eq!(snap.focused_display.as_deref(), Some("MAIN"));
        assert_eq!(snap.malformation(), None);
        let one = snap.workspaces.iter().find(|w| w.name == "1").unwrap();
        let nums: Vec<Option<u32>> = one
            .tree
            .windows()
            .iter()
            .map(|&slot| snap.windows[slot].window_number)
            .collect();
        assert_eq!(nums, vec![Some(10), Some(11), Some(99)]);
        let hashes: Vec<Option<&str>> = one
            .tree
            .windows()
            .iter()
            .map(|&slot| snap.windows[slot].title_hash.as_deref())
            .collect();
        let expected_hashes = [title_hash("Alpha"), title_hash("Beta"), title_hash("Gamma")];
        assert_eq!(
            hashes,
            vec![
                Some(expected_hashes[0].as_str()),
                Some(expected_hashes[1].as_str()),
                Some(expected_hashes[2].as_str())
            ]
        );
        let encoded = snap.encode_pretty().unwrap();
        assert_eq!(TilingPersistedState::decode(&encoded).unwrap(), snap);
    }

    #[test]
    fn enabling_persistence_captures_already_managed_windows() {
        let mut settings = TilingSettings {
            persist: false,
            workspaces: vec!["1".into()],
            ..TilingSettings::default()
        };
        let mut engine = make_engine(settings.clone(), vec![], vec![main_screen()]);
        let a = make_window(
            &mut engine,
            "a",
            1,
            "com.example.App",
            Some(AX_STANDARD_WINDOW_SUBROLE),
        );
        engine.driver_mut().numbers.insert("a".to_owned(), 10);
        engine
            .driver_mut()
            .titles
            .insert("a".to_owned(), "Alpha".to_owned());
        engine.adopt(vec![a]);
        assert!(engine.snapshot().windows.is_empty());

        settings.persist = true;
        engine.update_settings(settings);
        let snap = engine.snapshot();
        assert_eq!(snap.windows.len(), 1);
        assert_eq!(snap.windows[0].window_number, Some(10));
        assert_eq!(snap.windows[0].title_hash, Some(title_hash("Alpha")));
    }
}
