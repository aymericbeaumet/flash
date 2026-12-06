//! Builders shared by the Firefox engine's unit tests.

use std::collections::BTreeMap;

use flash_plugin::testing::TestHarness;
use flash_plugin::{
    AxColumnarSnapshot, BinaryDecode, BinaryEncode, BinaryValue, Frame, HostAppParams,
    HostAxParams, MethodTag, OkReply, StateSetPayload, TimerSpec,
};
use tokio::task::JoinHandle;

use super::strip::{AxWindow, Strip, Tab};

pub(super) fn tab(root: usize, title: &str, url: &str) -> Tab {
    Tab {
        root,
        title: title.into(),
        url: url.into(),
        ..Tab::default()
    }
}

/// `windows` AX windows (none main) holding `tabs`.
pub(super) fn strip(windows: usize, tabs: Vec<Tab>) -> Strip {
    Strip {
        windows: vec![AxWindow::default(); windows],
        tabs,
    }
}

/// A Protocol v1 columnar `host.ax` snapshot reply: one untitled main window
/// holding `(title, url, selected)` tabs, each exposing its URL.
pub(super) fn ax_reply(tabs: &[(&str, &str, bool)]) -> AxColumnarSnapshot {
    let n = 1 + tabs.len();
    let mut handles = Vec::with_capacity(n);
    let mut roles = Vec::with_capacity(n);
    let mut titles = Vec::with_capacity(n);
    let mut frames = Vec::with_capacity(n);
    let mut parents = Vec::with_capacity(n);
    let mut enabled = Vec::with_capacity(n);
    let mut ax_main = Vec::with_capacity(n);
    let mut ax_url = Vec::with_capacity(n);
    let mut ax_selected = Vec::with_capacity(n);

    // Root window (row 0)
    handles.push(1);
    roles.push("AXWindow".to_owned());
    titles.push(None);
    frames.push(None);
    parents.push(-1);
    enabled.push(Some(true));
    ax_main.push(Some(BinaryValue::String("1".to_owned())));
    ax_url.push(None);
    ax_selected.push(None);

    for (offset, (title, url, selected)) in tabs.iter().enumerate() {
        handles.push(10 + offset as u64);
        roles.push("AXTab".to_owned());
        titles.push(Some((*title).to_owned()));
        frames.push(None);
        parents.push(0);
        enabled.push(Some(true));
        ax_main.push(None);
        ax_url.push(Some(BinaryValue::String((*url).to_owned())));
        ax_selected.push(Some(BinaryValue::String(
            if *selected { "1" } else { "0" }.to_owned(),
        )));
    }

    let mut extra = BTreeMap::new();
    extra.insert("AXMain".to_owned(), ax_main);
    extra.insert("AXURL".to_owned(), ax_url);
    extra.insert("AXSelected".to_owned(), ax_selected);

    AxColumnarSnapshot {
        pid: Some(1),
        handles,
        roles,
        titles,
        frames,
        parents,
        enabled,
        extra: Some(extra),
    }
}

/// Reply returned by a mock host handler in [`serve_host`].
pub(super) enum HostReply {
    Ok(Vec<u8>),
    Error(String),
}

impl HostReply {
    pub(super) fn ok<T: BinaryEncode>(value: &T) -> Self {
        Self::Ok(value.encode_binary())
    }

    pub(super) fn ok_bool(ok: bool) -> Self {
        Self::ok(&OkReply { ok })
    }

    pub(super) fn err(msg: impl Into<String>) -> Self {
        Self::Error(msg.into())
    }
}

fn call_label(method: MethodTag, params: &[u8]) -> String {
    match method {
        MethodTag::HostApp => match HostAppParams::decode_binary(params) {
            Ok(HostAppParams::Activate { .. }) => "host.app:activate".into(),
            Ok(HostAppParams::Focused) => "host.app:focused".into(),
            Ok(HostAppParams::PostKeys { .. }) => "host.app:post_keys".into(),
            Ok(HostAppParams::Running { .. }) => "host.app:running".into(),
            Ok(HostAppParams::Installed { .. }) => "host.app:installed".into(),
            Ok(HostAppParams::Launch { .. }) => "host.app:launch".into(),
            Ok(HostAppParams::RunningAll) => "host.app:running_all".into(),
            Ok(HostAppParams::Hide { .. }) => "host.app:hide".into(),
            Ok(HostAppParams::Unhide { .. }) => "host.app:unhide".into(),
            Ok(HostAppParams::LaunchQuery { .. }) => "host.app:launch_query".into(),
            Err(_) => method.wire_name().into(),
        },
        MethodTag::HostAx => match HostAxParams::decode_binary(params) {
            Ok(HostAxParams::Snapshot { .. }) => "host.ax:snapshot".into(),
            Ok(HostAxParams::Perform { .. }) => "host.ax:perform".into(),
            Ok(HostAxParams::Set { .. }) => "host.ax:set".into(),
            Ok(HostAxParams::SelectChild { .. }) => "host.ax:select_child".into(),
            Err(_) => method.wire_name().into(),
        },
        _ => method.wire_name().into(),
    }
}

/// Play the host for `task`: answer each of its host RPCs with
/// `reply(label)` (where `label` is `"<method>:<op>"` when `params` carries
/// an `op` discriminator, else `"<method>"`) until it finishes, firing any
/// `after` timers immediately. Returns its output and the call labels in order.
pub(super) async fn serve_host<T>(
    harness: &mut TestHarness,
    mut task: JoinHandle<T>,
    mut reply: impl FnMut(&str) -> HostReply,
) -> (T, Vec<String>) {
    let mut calls = Vec::new();
    loop {
        tokio::select! {
            biased;
            done = &mut task => return (done.expect("task completes"), calls),
            frame = harness.next_frame() => {
                let frame = frame.expect("a frame within the harness deadline");
                match frame {
                    Frame::Call { id, method, params, .. } => {
                        let label = call_label(method, &params);
                        match reply(&label) {
                            HostReply::Ok(bytes) => harness.reply_host_raw(id, bytes),
                            HostReply::Error(message) => harness.reply_host_err(id, message),
                        }
                        calls.push(label);
                    }
                    Frame::StateSet(StateSetPayload::Timers { registrations }) => {
                        for (name, spec) in registrations {
                            if matches!(spec, TimerSpec::After { .. }) {
                                let _ = harness.deliver_timer_tick(&name);
                            }
                        }
                    }
                    _ => {}
                }
            }
        }
    }
}
