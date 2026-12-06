//! AeroSpace-style emulated workspaces over displays. Pure value state.

use std::cmp::Ordering;
use std::collections::{BTreeMap, HashSet};
use std::hash::Hash;

use crate::persistence::TilingPersistedState;
use crate::settings::{TilingLayoutKind, TilingMonitorPattern, TilingOrientation};
use crate::tree::TilingTree;

/// One workspace: its tiled windows, floating windows, and zoomed window.
#[derive(Debug, Clone, PartialEq)]
pub struct TilingWorkspace<ID> {
    pub name: String,
    pub tree: TilingTree<ID>,
    pub floating: Vec<ID>,
    pub fullscreen: Option<ID>,
}

impl<ID: Clone> TilingWorkspace<ID> {
    pub fn windows(&self) -> Vec<ID> {
        let mut out = self.tree.windows();
        out.extend(self.floating.iter().cloned());
        out
    }

    pub fn is_empty(&self) -> bool {
        self.tree.is_empty() && self.floating.is_empty()
    }
}

/// A display as workspaces see it: stable UUID identity, main flag, and aspect.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct TilingDisplay {
    pub identity: String,
    pub is_main: bool,
    pub is_wide: bool,
}

/// Emulated workspaces mapped over connected displays.
#[derive(Debug, Clone, PartialEq)]
pub struct TilingWorkspaces<ID> {
    pub layout: TilingLayoutKind,
    /// `None`: horizontal on wide displays, vertical on tall ones.
    pub orientation: Option<TilingOrientation>,
    persistent: Vec<String>,
    pinned: BTreeMap<String, TilingMonitorPattern>,

    workspaces: BTreeMap<String, TilingWorkspace<ID>>,
    displays: Vec<TilingDisplay>,
    /// Display identity -> workspace currently shown on it.
    visible: BTreeMap<String, String>,
    /// Workspace name -> home display identity.
    home: BTreeMap<String, String>,
    focused_display: Option<String>,
    previous: Option<String>,
}

impl<ID: Clone + Eq + Hash> Default for TilingWorkspaces<ID> {
    fn default() -> Self {
        Self::new(Vec::new(), BTreeMap::new(), TilingLayoutKind::Tiles, None)
    }
}

impl<ID: Clone + Eq + Hash> TilingWorkspaces<ID> {
    pub fn new(
        persistent: Vec<String>,
        pinned: BTreeMap<String, TilingMonitorPattern>,
        layout: TilingLayoutKind,
        orientation: Option<TilingOrientation>,
    ) -> Self {
        Self {
            layout,
            orientation,
            persistent,
            pinned,
            workspaces: BTreeMap::new(),
            displays: Vec::new(),
            visible: BTreeMap::new(),
            home: BTreeMap::new(),
            focused_display: None,
            previous: None,
        }
    }

    pub fn configure(
        &mut self,
        persistent: Vec<String>,
        pinned: BTreeMap<String, TilingMonitorPattern>,
        layout: TilingLayoutKind,
        orientation: Option<TilingOrientation>,
    ) {
        self.persistent = persistent;
        self.pinned = pinned;
        self.layout = layout;
        self.orientation = orientation;
    }

    pub fn restore(&mut self, state: &TilingPersistedState) {
        for workspace in &state.workspaces {
            self.ensure(&workspace.name);
            if let Some(display) = &workspace.display {
                self.home.insert(workspace.name.clone(), display.clone());
            } else {
                self.home.remove(&workspace.name);
            }
        }
        self.visible = state.displays.clone();
        self.focused_display = state.focused_display.clone();
    }

    pub fn restore_workspace(
        &mut self,
        name: &str,
        tree: TilingTree<ID>,
        floating: Vec<ID>,
        fullscreen: Option<ID>,
    ) {
        self.ensure(name);
        let existing = self
            .workspaces
            .get(name)
            .expect("workspace ensured")
            .clone();
        let mut restored = HashSet::new();
        for id in tree.windows() {
            restored.insert(id);
        }
        for id in &floating {
            restored.insert(id.clone());
        }
        let mut merged = tree;
        for id in existing.tree.windows() {
            if !restored.contains(&id) {
                merged.insert(id, None);
            }
        }
        let mut merged_floating = floating;
        for id in existing.floating {
            if !restored.contains(&id) {
                merged_floating.push(id);
            }
        }
        let ws = self.workspaces.get_mut(name).expect("workspace ensured");
        ws.tree = merged;
        ws.floating = merged_floating;
        ws.fullscreen = fullscreen;
    }

    // -- Reading -------------------------------------------------------------

    pub fn workspaces(&self) -> &BTreeMap<String, TilingWorkspace<ID>> {
        &self.workspaces
    }

    pub fn workspace(&self, name: &str) -> Option<&TilingWorkspace<ID>> {
        self.workspaces.get(name)
    }

    pub fn displays(&self) -> &[TilingDisplay] {
        &self.displays
    }

    pub fn visible(&self) -> &BTreeMap<String, String> {
        &self.visible
    }

    pub fn home(&self) -> &BTreeMap<String, String> {
        &self.home
    }

    pub fn focused_display(&self) -> Option<&str> {
        self.focused_display.as_deref()
    }

    pub fn previous(&self) -> Option<&str> {
        self.previous.as_deref()
    }

    pub fn focused(&self) -> Option<&str> {
        let display = self.focused_display.as_deref()?;
        self.visible.get(display).map(String::as_str)
    }

    pub fn workspace_of(&self, id: &ID) -> Option<String> {
        self.workspaces
            .values()
            .find(|ws| ws.tree.contains(id) || ws.floating.contains(id))
            .map(|ws| ws.name.clone())
    }

    pub fn display_showing(&self, name: &str) -> Option<String> {
        self.visible
            .iter()
            .find(|(_, shown)| shown.as_str() == name)
            .map(|(display, _)| display.clone())
    }

    /// Windows of workspaces no display shows, in workspace then tree then floating order.
    pub fn hidden_windows(&self) -> Vec<ID> {
        let shown: HashSet<&str> = self.visible.values().map(String::as_str).collect();
        let mut out = Vec::new();
        for name in self.listed() {
            if !shown.contains(name.as_str())
                && let Some(ws) = self.workspaces.get(&name)
            {
                out.extend(ws.windows());
            }
        }
        out
    }

    pub fn listed(&self) -> Vec<String> {
        let mut out = self.persistent.clone();
        let mut extra: Vec<String> = self
            .workspaces
            .keys()
            .filter(|name| !self.persistent.contains(*name))
            .cloned()
            .collect();
        extra.sort_by(|a, b| Self::name_order(a, b));
        out.extend(extra);
        out
    }

    /// Numbers in numeric order, then names lexicographically.
    pub fn name_order(lhs: &str, rhs: &str) -> Ordering {
        match (lhs.parse::<i64>(), rhs.parse::<i64>()) {
            (Ok(l), Ok(r)) => l.cmp(&r),
            (Ok(_), Err(_)) => Ordering::Less,
            (Err(_), Ok(_)) => Ordering::Greater,
            (Err(_), Err(_)) => lhs.cmp(rhs),
        }
    }

    // -- Displays ------------------------------------------------------------

    pub fn set_displays(&mut self, connected: Vec<TilingDisplay>) {
        self.displays = connected.clone();
        let identities: HashSet<String> = connected.iter().map(|d| d.identity.clone()).collect();
        self.visible.retain(|k, _| identities.contains(k));
        for display in &connected {
            if self.visible.contains_key(&display.identity) {
                continue;
            }
            let shown: HashSet<String> = self.visible.values().cloned().collect();
            let mut pinned_candidates: Vec<String> = self
                .pinned
                .iter()
                .filter(|(ws, pat)| {
                    pat.resolve(&connected).as_deref() == Some(display.identity.as_str())
                        && !shown.contains(*ws)
                })
                .map(|(ws, _)| ws.clone())
                .collect();
            pinned_candidates.sort_by(|a, b| Self::name_order(a, b));
            let pinned_here = pinned_candidates.first().map(String::as_str);
            let name =
                self.fallback_workspace(&display.identity, None, pinned_here, &connected, true);
            self.show(&name, &display.identity);
        }
        let keep_focus = self
            .focused_display
            .as_ref()
            .is_some_and(|d| identities.contains(d));
        if !keep_focus {
            self.focused_display = connected
                .iter()
                .find(|d| d.is_main)
                .or_else(|| connected.first())
                .map(|d| d.identity.clone());
        }
        self.prune();
    }

    pub fn focus_display(&mut self, identity: &str) {
        if !self.visible.contains_key(identity) || self.focused_display.as_deref() == Some(identity)
        {
            return;
        }
        let before = self.focused().map(ToOwned::to_owned);
        self.focused_display = Some(identity.to_owned());
        if before.as_deref() != self.focused() {
            self.previous = before;
        }
    }

    // -- Windows -------------------------------------------------------------

    pub fn add(
        &mut self,
        id: ID,
        display: Option<&str>,
        workspace: Option<&str>,
        floating: bool,
        focused: Option<&ID>,
    ) {
        if self.workspace_of(&id).is_some() {
            return;
        }
        let name = workspace
            .map(ToOwned::to_owned)
            .or_else(|| {
                let d = display.or(self.focused_display.as_deref())?;
                self.visible.get(d).cloned()
            })
            .or_else(|| self.focused().map(ToOwned::to_owned));
        let Some(name) = name else { return };
        self.ensure(&name);
        if floating {
            if let Some(ws) = self.workspaces.get_mut(&name) {
                ws.floating.push(id);
            }
        } else {
            let anchor = focused.filter(|f| self.workspace_of(f).as_deref() == Some(name.as_str()));
            if let Some(ws) = self.workspaces.get_mut(&name) {
                ws.tree.insert(id, anchor);
            }
        }
    }

    pub fn remove(&mut self, id: &ID) {
        if self.detach(id).is_none() {
            return;
        }
        self.prune();
    }

    pub fn toggle_floating(&mut self, id: &ID, focused: Option<&ID>) {
        let Some(name) = self.workspace_of(id) else {
            return;
        };
        let Some(ws) = self.workspaces.get_mut(&name) else {
            return;
        };
        if ws.floating.contains(id) {
            ws.floating.retain(|existing| existing != id);
            ws.tree.insert(id.clone(), focused);
        } else {
            ws.tree.remove(id);
            ws.floating.push(id.clone());
            if ws.fullscreen.as_ref() == Some(id) {
                ws.fullscreen = None;
            }
        }
    }

    pub fn toggle_fullscreen(&mut self, id: &ID) {
        let Some(name) = self.workspace_of(id) else {
            return;
        };
        let Some(ws) = self.workspaces.get_mut(&name) else {
            return;
        };
        if !ws.tree.contains(id) {
            return;
        }
        ws.fullscreen = if ws.fullscreen.as_ref() == Some(id) {
            None
        } else {
            Some(id.clone())
        };
    }

    pub fn update_tree_holding<F>(&mut self, id: &ID, change: F)
    where
        F: FnOnce(&mut TilingTree<ID>),
    {
        let Some(name) = self.workspace_of(id) else {
            return;
        };
        if let Some(ws) = self.workspaces.get_mut(&name) {
            change(&mut ws.tree);
        }
    }

    pub fn update_tree_of<F>(&mut self, name: &str, change: F)
    where
        F: FnOnce(&mut TilingTree<ID>),
    {
        if let Some(ws) = self.workspaces.get_mut(name) {
            change(&mut ws.tree);
        }
    }

    pub fn move_window(&mut self, id: &ID, to: &str) {
        let Some(source) = self.workspace_of(id) else {
            return;
        };
        if source == to {
            return;
        }
        let Some((_, was_floating)) = self.detach(id) else {
            return;
        };
        self.ensure(to);
        if let Some(ws) = self.workspaces.get_mut(to) {
            if was_floating {
                ws.floating.push(id.clone());
            } else {
                ws.tree.insert(id.clone(), None);
            }
        }
        self.prune();
    }

    // -- Switching -----------------------------------------------------------

    pub fn switch_to(&mut self, name: &str) {
        let before = self.focused().map(ToOwned::to_owned);
        if let Some(shown_on) = self.display_showing(name) {
            self.focused_display = Some(shown_on);
        } else {
            let target = self
                .pinned
                .get(name)
                .and_then(|pat| pat.resolve(&self.displays))
                .or_else(|| self.focused_display.clone())
                .or_else(|| self.displays.first().map(|d| d.identity.clone()));
            let Some(target) = target else { return };
            self.ensure(name);
            self.show(name, &target);
            self.focused_display = Some(target);
        }
        if before.as_deref() != self.focused()
            && let Some(prev) = before
        {
            self.previous = Some(prev);
        }
        self.prune();
    }

    pub fn back_and_forth(&mut self) {
        let Some(prev) = self.previous.clone() else {
            return;
        };
        if !self.workspaces.contains_key(&prev) && !self.persistent.contains(&prev) {
            return;
        }
        self.switch_to(&prev);
    }

    pub fn cycle(&mut self, step: i32) {
        let names = self.listed();
        let Some(current) = self.focused().map(ToOwned::to_owned) else {
            return;
        };
        let Some(index) = names.iter().position(|n| n == &current) else {
            return;
        };
        if names.len() <= 1 {
            return;
        }
        let others: HashSet<&str> = self
            .visible
            .iter()
            .filter(|(d, _)| Some(d.as_str()) != self.focused_display.as_deref())
            .map(|(_, ws)| ws.as_str())
            .collect();
        let mut next = index;
        for _ in 0..names.len() {
            next = (next as isize + step as isize).rem_euclid(names.len() as isize) as usize;
            if !others.contains(names[next].as_str()) {
                break;
            }
        }
        if names[next] == current {
            return;
        }
        let target = names[next].clone();
        self.switch_to(&target);
    }

    pub fn move_focused_workspace(&mut self, step: i32) {
        let Some(name) = self.focused().map(ToOwned::to_owned) else {
            return;
        };
        if self.pinned.contains_key(&name) {
            return;
        }
        let Some(source) = self.focused_display.clone() else {
            return;
        };
        let Some(index) = self.displays.iter().position(|d| d.identity == source) else {
            return;
        };
        if self.displays.len() <= 1 {
            return;
        }
        let target_idx =
            (index as isize + step as isize).rem_euclid(self.displays.len() as isize) as usize;
        let target = self.displays[target_idx].identity.clone();
        let displaced = self
            .visible
            .get(&target)
            .filter(|ws| !self.pinned.contains_key(*ws))
            .cloned();
        self.visible.remove(&source);
        self.show(&name, &target);
        let connected = self.displays.clone();
        let fallback =
            self.fallback_workspace(&source, displaced.as_deref(), None, &connected, false);
        self.show(&fallback, &source);
        self.focused_display = Some(target);
        self.prune();
    }

    // -- Storage -------------------------------------------------------------

    fn detach(&mut self, id: &ID) -> Option<(String, bool)> {
        let name = self.workspace_of(id)?;
        let ws = self.workspaces.get_mut(&name)?;
        let was_floating = ws.floating.contains(id);
        ws.tree.remove(id);
        ws.floating.retain(|existing| existing != id);
        if ws.fullscreen.as_ref() == Some(id) {
            ws.fullscreen = None;
        }
        Some((name, was_floating))
    }

    fn fallback_workspace(
        &self,
        display: &str,
        preferred: Option<&str>,
        pinned_here: Option<&str>,
        connected: &[TilingDisplay],
        allow_pinned: bool,
    ) -> String {
        let shown: HashSet<&str> = self.visible.values().map(String::as_str).collect();
        let mut returning: Vec<&str> = self
            .home
            .iter()
            .filter(|(ws, home_d)| home_d.as_str() == display && !shown.contains(ws.as_str()))
            .map(|(ws, _)| ws.as_str())
            .collect();
        returning.sort_by(|a, b| Self::name_order(a, b));

        let free = self.persistent.iter().find(|name| {
            if shown.contains(name.as_str()) {
                return false;
            }
            if allow_pinned {
                self.pinned
                    .get(*name)
                    .and_then(|pat| pat.resolve(connected))
                    .as_deref()
                    .unwrap_or(display)
                    == display
            } else {
                !self.pinned.contains_key(*name)
            }
        });

        preferred
            .or_else(|| returning.first().copied())
            .or(pinned_here)
            .or_else(|| free.map(String::as_str))
            .map(ToOwned::to_owned)
            .unwrap_or_else(|| self.unused_name())
    }

    fn ensure(&mut self, name: &str) {
        if self.workspaces.contains_key(name) {
            return;
        }
        let orientation = self.root_orientation(name);
        self.workspaces.insert(
            name.to_owned(),
            TilingWorkspace {
                name: name.to_owned(),
                tree: TilingTree::new(self.layout, orientation),
                floating: Vec::new(),
                fullscreen: None,
            },
        );
    }

    fn root_orientation(&self, name: &str) -> TilingOrientation {
        if let Some(orientation) = self.orientation {
            return orientation;
        }
        let id = self
            .display_showing(name)
            .or_else(|| self.home.get(name).cloned())
            .or_else(|| self.focused_display.clone());
        let is_wide = id
            .as_deref()
            .and_then(|d| self.displays.iter().find(|disp| disp.identity == d))
            .is_none_or(|disp| disp.is_wide);
        if is_wide {
            TilingOrientation::Horizontal
        } else {
            TilingOrientation::Vertical
        }
    }

    fn show(&mut self, name: &str, identity: &str) {
        if let Some(other) = self.display_showing(name)
            && other != identity
        {
            self.visible.remove(&other);
        }
        self.visible.insert(identity.to_owned(), name.to_owned());
        self.home.insert(name.to_owned(), identity.to_owned());
        self.ensure(name);
    }

    fn unused_name(&self) -> String {
        let mut index = 1usize;
        loop {
            let candidate = index.to_string();
            let used = self.workspaces.contains_key(&candidate)
                || self.persistent.contains(&candidate)
                || self.visible.values().any(|v| v == &candidate);
            if !used {
                return candidate;
            }
            index += 1;
        }
    }

    fn prune(&mut self) {
        let shown: HashSet<String> = self.visible.values().cloned().collect();
        let drop_names: Vec<String> = self
            .workspaces
            .iter()
            .filter(|(name, ws)| {
                ws.is_empty() && !shown.contains(*name) && !self.persistent.contains(*name)
            })
            .map(|(name, _)| name.clone())
            .collect();
        for name in drop_names {
            self.workspaces.remove(&name);
            self.home.remove(&name);
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn main_display() -> TilingDisplay {
        TilingDisplay {
            identity: "MAIN".to_owned(),
            is_main: true,
            is_wide: true,
        }
    }

    fn side_display() -> TilingDisplay {
        TilingDisplay {
            identity: "SIDE".to_owned(),
            is_main: false,
            is_wide: false,
        }
    }

    fn spaces_with(persistent: &[&str]) -> TilingWorkspaces<String> {
        TilingWorkspaces::new(
            persistent.iter().map(|s| (*s).to_owned()).collect(),
            BTreeMap::new(),
            TilingLayoutKind::Tiles,
            None,
        )
    }

    #[test]
    fn each_display_shows_a_workspace_and_new_windows_join_the_focused_one() {
        let mut spaces = spaces_with(&["1", "2", "3"]);
        spaces.set_displays(vec![main_display(), side_display()]);
        assert_eq!(spaces.visible().get("MAIN").map(String::as_str), Some("1"));
        assert_eq!(spaces.visible().get("SIDE").map(String::as_str), Some("2"));
        assert_eq!(spaces.focused(), Some("1"));
        spaces.add("a".to_owned(), None, None, false, None);
        spaces.add("b".to_owned(), Some("SIDE"), None, false, None);
        assert_eq!(spaces.workspace_of(&"a".to_owned()).as_deref(), Some("1"));
        assert_eq!(spaces.workspace_of(&"b".to_owned()).as_deref(), Some("2"));
        assert_eq!(
            spaces.workspace("2").unwrap().tree.layout_around(None).1,
            TilingOrientation::Vertical
        );
    }

    #[test]
    fn switching_hides_old_workspace_and_back_and_forth_returns() {
        let mut spaces = spaces_with(&["1", "2", "3"]);
        spaces.set_displays(vec![main_display()]);
        spaces.add("a".to_owned(), None, None, false, None);
        spaces.switch_to("3");
        assert_eq!(spaces.visible().get("MAIN").map(String::as_str), Some("3"));
        assert_eq!(spaces.hidden_windows(), vec!["a"]);
        spaces.add("b".to_owned(), None, None, false, None);
        assert_eq!(spaces.workspace_of(&"b".to_owned()).as_deref(), Some("3"));
        spaces.back_and_forth();
        assert_eq!(spaces.focused(), Some("1"));
        assert_eq!(spaces.hidden_windows(), vec!["b"]);
        spaces.switch_to("scratch");
        assert_eq!(spaces.listed(), vec!["1", "2", "3", "scratch"]);
        spaces.switch_to("1");
        assert_eq!(spaces.listed(), vec!["1", "2", "3"]);
    }

    #[test]
    fn moving_a_window_to_a_hidden_workspace_parks_it() {
        let mut spaces = spaces_with(&["1", "2"]);
        spaces.set_displays(vec![main_display()]);
        spaces.add("a".to_owned(), None, None, false, None);
        spaces.add("b".to_owned(), None, None, false, None);
        spaces.move_window(&"b".to_owned(), "2");
        assert_eq!(spaces.workspace_of(&"b".to_owned()).as_deref(), Some("2"));
        assert_eq!(spaces.hidden_windows(), vec!["b"]);
        assert_eq!(spaces.workspace("1").unwrap().tree.windows(), vec!["a"]);
    }

    #[test]
    fn pinned_workspace_shows_only_on_its_display() {
        let mut pinned = BTreeMap::new();
        pinned.insert("9".to_owned(), TilingMonitorPattern::Secondary);
        let mut spaces: TilingWorkspaces<String> = TilingWorkspaces::new(
            vec!["1".into(), "2".into(), "9".into()],
            pinned,
            TilingLayoutKind::Tiles,
            None,
        );
        spaces.set_displays(vec![main_display(), side_display()]);
        assert_eq!(spaces.visible().get("MAIN").map(String::as_str), Some("1"));
        assert_eq!(spaces.visible().get("SIDE").map(String::as_str), Some("9"));
        spaces.switch_to("2");
        assert_eq!(spaces.visible().get("MAIN").map(String::as_str), Some("2"));
        assert_eq!(spaces.visible().get("SIDE").map(String::as_str), Some("9"));
        spaces.switch_to("9");
        assert_eq!(spaces.focused_display(), Some("SIDE"));
    }

    #[test]
    fn workspace_returns_to_its_display_when_plugged_back_in() {
        let mut spaces = spaces_with(&["1", "2"]);
        spaces.set_displays(vec![main_display(), side_display()]);
        spaces.add("a".to_owned(), Some("SIDE"), None, false, None);
        spaces.set_displays(vec![main_display()]);
        assert_eq!(spaces.visible().get("MAIN").map(String::as_str), Some("1"));
        assert_eq!(spaces.hidden_windows(), vec!["a"]);
        spaces.set_displays(vec![main_display(), side_display()]);
        assert_eq!(spaces.visible().get("SIDE").map(String::as_str), Some("2"));
        assert!(spaces.hidden_windows().is_empty());
    }

    #[test]
    fn cycling_skips_workspaces_other_displays_show() {
        let mut spaces = spaces_with(&["1", "2", "3"]);
        spaces.set_displays(vec![main_display(), side_display()]);
        spaces.cycle(1);
        assert_eq!(spaces.visible().get("MAIN").map(String::as_str), Some("3"));
        spaces.cycle(1);
        assert_eq!(spaces.visible().get("MAIN").map(String::as_str), Some("1"));
        spaces.cycle(-1);
        assert_eq!(spaces.visible().get("MAIN").map(String::as_str), Some("3"));
    }

    #[test]
    fn moving_the_focused_workspace_to_another_display() {
        let mut spaces = spaces_with(&["1", "2", "3"]);
        spaces.set_displays(vec![main_display(), side_display()]);
        spaces.add("a".to_owned(), None, None, false, None);
        spaces.move_focused_workspace(1);
        assert_eq!(spaces.visible().get("SIDE").map(String::as_str), Some("1"));
        assert_eq!(spaces.focused_display(), Some("SIDE"));
        assert_eq!(spaces.visible().get("MAIN").map(String::as_str), Some("2"));
        assert!(spaces.hidden_windows().is_empty());
    }

    #[test]
    fn moving_a_workspace_swaps_it_with_the_one_it_displaces() {
        let mut spaces = spaces_with(&["1", "2", "3"]);
        spaces.set_displays(vec![main_display(), side_display()]);
        spaces.focus_display("SIDE");
        spaces.switch_to("3");
        spaces.focus_display("MAIN");
        spaces.move_focused_workspace(1);
        assert_eq!(spaces.visible().get("SIDE").map(String::as_str), Some("1"));
        assert_eq!(spaces.visible().get("MAIN").map(String::as_str), Some("3"));
    }

    #[test]
    fn floating_and_fullscreen_stay_in_their_workspace() {
        let mut spaces: TilingWorkspaces<String> = TilingWorkspaces::default();
        spaces.set_displays(vec![main_display()]);
        spaces.add("a".to_owned(), None, None, false, None);
        spaces.add("dialog".to_owned(), None, None, true, None);
        assert_eq!(spaces.workspace("1").unwrap().floating, vec!["dialog"]);
        spaces.toggle_floating(&"dialog".to_owned(), None);
        assert_eq!(
            spaces.workspace("1").unwrap().tree.windows(),
            vec!["a", "dialog"]
        );
        spaces.toggle_fullscreen(&"a".to_owned());
        assert_eq!(
            spaces.workspace("1").unwrap().fullscreen.as_deref(),
            Some("a")
        );
        spaces.remove(&"a".to_owned());
        assert_eq!(spaces.workspace("1").unwrap().fullscreen, None);
    }

    #[test]
    fn monitor_patterns_resolve() {
        let displays = vec![main_display(), side_display()];
        assert_eq!(
            TilingMonitorPattern::parse("main").and_then(|p| p.resolve(&displays)),
            Some("MAIN".to_owned())
        );
        assert_eq!(
            TilingMonitorPattern::parse("secondary").and_then(|p| p.resolve(&displays)),
            Some("SIDE".to_owned())
        );
        assert_eq!(
            TilingMonitorPattern::parse("2").and_then(|p| p.resolve(&displays)),
            Some("SIDE".to_owned())
        );
        assert_eq!(
            TilingMonitorPattern::parse("3").and_then(|p| p.resolve(&displays)),
            None
        );
        assert_eq!(TilingMonitorPattern::parse("left"), None);
        assert_eq!(TilingMonitorPattern::parse("0"), None);
    }
}
