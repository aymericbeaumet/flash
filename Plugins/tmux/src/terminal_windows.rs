//! Terminal windows through the host Accessibility broker: lookup by title,
//! focus and raise.

use std::collections::{BTreeMap, HashMap};

use flash_plugin::Context;
#[cfg(test)]
use flash_terminal_common::ax_windows::focused_window_title_from_nodes;
pub(crate) use flash_terminal_common::ax_windows::{
    AxWindowNode, focused_terminal_window_title, focused_window_from_nodes, terminal_window_nodes,
    window_handle_for_title,
};

use crate::clients::TmuxClient;
use crate::processes::find_top_level_ancestor;

async fn raise_terminal_window_handle(ctx: &Context, pid: i32, handle: u64) -> bool {
    // Discovery already resolved the exact AX window. Activating the app and
    // raising/focusing that cached handle in one host wave keeps a warm remote
    // jump off the AX snapshot path entirely.
    let host = ctx.host();
    let (activated, raised, main, focused) = tokio::join!(
        host.activate(pid),
        host.ax_perform(handle, Some("AXRaise")),
        host.ax_set(handle, "AXMain", true),
        host.ax_set(handle, "AXFocused", true),
    );
    activated.is_ok() && (raised.is_ok() || main.is_ok() || focused.is_ok())
}

pub(crate) async fn raise_terminal_window(
    ctx: &Context,
    pid: i64,
    cached_handle: Option<u64>,
    title: &str,
) -> bool {
    let Some(pid_i32) = i32::try_from(pid).ok().filter(|pid| *pid > 0) else {
        return false;
    };
    if let Some(handle) = cached_handle
        && raise_terminal_window_handle(ctx, pid_i32, handle).await
    {
        return true;
    }
    // AX handles expire when a terminal window is recreated. Fall through
    // to the title lookup once so stale discovery heals transparently.
    let host = ctx.host();
    if title.is_empty() {
        return host.activate(pid_i32).await.is_ok();
    }
    // App activation and the AX lookup are independent. This is the cold/stale
    // fallback; warm candidates use the cached handle above.
    let (activated, nodes) = tokio::join!(host.activate(pid_i32), terminal_window_nodes(ctx, pid));
    let activated = activated.is_ok();
    let Some(handle) = window_handle_for_title(&nodes, title) else {
        return activated;
    };
    // Raising, making main, and making focused are likewise independent AX
    // mutations on the same already-resolved window.
    let (raised, main, focused) = tokio::join!(
        host.ax_perform(handle, Some("AXRaise")),
        host.ax_set(handle, "AXMain", true),
        host.ax_set(handle, "AXFocused", true),
    );
    activated && (raised.is_ok() || main.is_ok() || focused.is_ok())
}

fn local_window_title_score(title: &str, session: &str, local_label: &str) -> usize {
    let title = title.to_ascii_lowercase();
    let session = session.to_ascii_lowercase();
    let local_label = local_label.to_ascii_lowercase();
    let mut score = 0;
    if !local_label.is_empty() && title.contains(&local_label) {
        score += 4;
    }
    if !session.is_empty() && title.contains(&session) {
        score += 2;
    }
    score
}

pub(crate) async fn discover_local_client_windows(
    ctx: &Context,
    clients: &[TmuxClient],
    parent_map: &HashMap<i64, i64>,
    local_label: &str,
) -> (HashMap<i64, String>, HashMap<i64, u64>) {
    let mut clients_by_terminal: BTreeMap<i64, Vec<&TmuxClient>> = BTreeMap::new();
    for client in clients {
        if let Some(terminal_pid) = find_top_level_ancestor(client.client_pid, parent_map) {
            clients_by_terminal
                .entry(terminal_pid)
                .or_default()
                .push(client);
        }
    }
    let mut resolved_titles = HashMap::new();
    let mut resolved_handles = HashMap::new();
    for (terminal_pid, mut hosted_clients) in clients_by_terminal {
        let mut windows = terminal_window_nodes(ctx, terminal_pid).await;
        hosted_clients.sort_by_key(|client| std::cmp::Reverse(client.activity));
        for client in hosted_clients {
            let best = windows
                .iter()
                .enumerate()
                .map(|(index, node)| {
                    let title = node.attrs.get("AXTitle").map(String::as_str).unwrap_or("");
                    (
                        index,
                        local_window_title_score(title, &client.session, local_label),
                    )
                })
                .max_by_key(|(_, score)| *score);
            let Some((index, score)) = best else {
                continue;
            };
            if score == 0 && windows.len() != 1 {
                continue;
            }
            let node = windows.remove(index);
            if let Some(title) = node.attrs.get("AXTitle").filter(|title| !title.is_empty()) {
                resolved_titles.insert(client.client_pid, title.clone());
                resolved_handles.insert(client.client_pid, node.handle);
            }
        }
    }
    (resolved_titles, resolved_handles)
}

#[cfg(test)]
mod tests {
    use super::*;

    use crate::remote::terminal_title_for_host;

    #[test]
    fn focused_and_named_terminal_windows_are_resolved_independently() {
        let nodes = vec![
            AxWindowNode {
                handle: 11,
                attrs: HashMap::from([
                    ("AXTitle".to_string(), "scratch@macbook".to_string()),
                    ("AXFocused".to_string(), "0".to_string()),
                ]),
            },
            AxWindowNode {
                handle: 22,
                attrs: HashMap::from([
                    ("AXTitle".to_string(), "scratch@moria.zone".to_string()),
                    ("AXFocused".to_string(), "1".to_string()),
                ]),
            },
        ];

        assert_eq!(
            focused_window_title_from_nodes(&nodes),
            Some("scratch@moria.zone")
        );
        assert_eq!(window_handle_for_title(&nodes, "scratch@macbook"), Some(11));
        assert_eq!(
            window_handle_for_title(&nodes, "scratch@moria.zone"),
            Some(22)
        );
    }

    #[test]
    fn terminal_title_matching_uses_host_without_terminal_brand_assumptions() {
        let nodes = vec![
            AxWindowNode {
                handle: 1,
                attrs: HashMap::from([("AXTitle".to_string(), "scratch@macbook".to_string())]),
            },
            AxWindowNode {
                handle: 2,
                attrs: HashMap::from([("AXTitle".to_string(), "scratch@moria.zone".to_string())]),
            },
        ];

        assert_eq!(
            terminal_title_for_host(&nodes, "ab@moria.zone"),
            "scratch@moria.zone"
        );
        assert!(
            local_window_title_score("scratch@macbook", "scratch", "macbook")
                > local_window_title_score("scratch@moria.zone", "scratch", "macbook")
        );
    }

    #[tokio::test]
    async fn columnar_ax_snapshot_reads_handles_titles_and_focus_flags() {
        use flash_plugin::{
            AxColumnarSnapshot, AxSnapshotRoot, BinaryDecode, BinaryValue, HostAxParams, MethodTag,
            OkReply,
        };

        let mut harness = flash_plugin::testing::TestHarness::new("tmux");
        let ctx = harness.context();
        let query = tokio::spawn(async move { terminal_window_nodes(&ctx, 1356).await });

        let (id, method, params) = harness.next_host_call().await.expect("host.ax call");
        assert_eq!(method, MethodTag::HostAx);
        let parsed = HostAxParams::decode_binary(&params).expect("HostAxParams");
        assert_eq!(
            parsed,
            HostAxParams::Snapshot {
                root: AxSnapshotRoot::Windows,
                pid: Some(1356),
                follow: Some(vec!["AXFlashNoChildren".to_string()]),
                collect: Some(vec![
                    "AXTitle".to_string(),
                    "AXFocused".to_string(),
                    "AXMain".to_string(),
                ]),
                prune_roles: None,
                max_nodes: Some(64),
            }
        );

        let snapshot = AxColumnarSnapshot {
            pid: Some(1356),
            handles: vec![11, 22],
            roles: vec!["AXWindow".into(), "AXWindow".into()],
            titles: vec![
                Some("scratch@macbook".into()),
                Some("scratch@moria.zone".into()),
            ],
            frames: vec![None, None],
            parents: vec![-1, -1],
            enabled: vec![Some(true), Some(true)],
            extra: Some(BTreeMap::from([
                (
                    "AXFocused".to_string(),
                    vec![
                        Some(BinaryValue::String("0".into())),
                        Some(BinaryValue::Bool(true)),
                    ],
                ),
                (
                    "AXMain".to_string(),
                    vec![
                        Some(BinaryValue::String("0".into())),
                        Some(BinaryValue::String("1".into())),
                    ],
                ),
            ])),
        };
        harness.reply_host_ok(id, &snapshot);

        let nodes = query.await.unwrap();
        assert_eq!(nodes.len(), 2);
        assert_eq!(
            focused_window_title_from_nodes(&nodes),
            Some("scratch@moria.zone")
        );
        assert_eq!(window_handle_for_title(&nodes, "scratch@macbook"), Some(11));
        assert_eq!(
            window_handle_for_title(&nodes, "scratch@moria.zone"),
            Some(22)
        );

        // Raising a cached handle issues activate + AXRaise + AXMain + AXFocused.
        let ctx = harness.context();
        let raise =
            tokio::spawn(async move { raise_terminal_window(&ctx, 1356, Some(22), "").await });
        let mut methods = Vec::new();
        for _ in 0..4 {
            let (id, method, _params) = harness.next_host_call().await.expect("raise host call");
            methods.push(method);
            harness.reply_host_ok(id, &OkReply { ok: true });
        }
        assert!(raise.await.unwrap());
        assert_eq!(
            methods.iter().filter(|m| **m == MethodTag::HostApp).count(),
            1
        );
        assert_eq!(
            methods.iter().filter(|m| **m == MethodTag::HostAx).count(),
            3
        );
    }
}
