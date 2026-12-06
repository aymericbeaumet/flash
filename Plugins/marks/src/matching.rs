//! Pure process and window matching logic for `mark jump`, mirroring
//! `MarkStore.target` and `WindowLayoutManager.matchWindow` precedence.

use flash_plugin::{HostRunningAppEntry, HostWindowEntry};

use crate::store::LocationMark;

/// Select the process a jump activates: the saved PID while it still belongs to
/// the same bundle, else the first running instance of `bundle_id`, else `None`
/// (triggering an app launch when bundled). Unbundled apps (`bundle_id == ""`)
/// only match their own saved PID.
pub fn resolve_target_pid(mark: &LocationMark, running: &[HostRunningAppEntry]) -> Option<i32> {
    if mark.pid > 0
        && running.iter().any(|app| {
            app.pid == mark.pid && app.bundle_id.as_deref().unwrap_or("") == mark.bundle_id
        })
    {
        return Some(mark.pid);
    }
    if mark.bundle_id.is_empty() {
        return None;
    }
    running
        .iter()
        .find(|app| app.pid > 0 && app.bundle_id.as_deref() == Some(mark.bundle_id.as_str()))
        .map(|app| app.pid)
}

/// Locate the best matching window: scope to `bundle_id` (falling back to `pid`
/// for windows lacking a bundle ID) or `pid` when unbundled; then prefer exact
/// `window_number` match (`pid` match before cross-PID match), then exact
/// `window_title` match (`pid` match before cross-PID match).
pub fn match_window<'a>(
    windows: &'a [HostWindowEntry],
    bundle_id: &str,
    pid: Option<i32>,
    window_number: Option<u32>,
    window_title: Option<&str>,
) -> Option<&'a HostWindowEntry> {
    let scoped: Vec<&'a HostWindowEntry> = if !bundle_id.is_empty() {
        windows
            .iter()
            .filter(|window| match window.bundle_id.as_deref() {
                Some(window_bundle) if !window_bundle.is_empty() => window_bundle == bundle_id,
                _ => pid.is_some_and(|p| window.pid == p),
            })
            .collect()
    } else if let Some(pid) = pid {
        windows.iter().filter(|window| window.pid == pid).collect()
    } else {
        windows.iter().collect()
    };

    if let Some(window_number) = window_number.filter(|&n| n > 0) {
        if let Some(pid) = pid
            && let Some(exact) = scoped
                .iter()
                .copied()
                .find(|w| w.window_number == Some(window_number) && w.pid == pid)
        {
            return Some(exact);
        }
        if let Some(matched) = scoped
            .iter()
            .copied()
            .find(|w| w.window_number == Some(window_number))
        {
            return Some(matched);
        }
    }

    if let Some(window_title) = window_title.filter(|t| !t.is_empty()) {
        if let Some(pid) = pid
            && let Some(exact) = scoped
                .iter()
                .copied()
                .find(|w| w.title.as_deref() == Some(window_title) && w.pid == pid)
        {
            return Some(exact);
        }
        if let Some(matched) = scoped
            .iter()
            .copied()
            .find(|w| w.title.as_deref() == Some(window_title))
        {
            return Some(matched);
        }
    }

    None
}
