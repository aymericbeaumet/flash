//! Terminal windows through the host Accessibility broker: lookup by title
//! and focus state.

use std::collections::HashMap;

use flash_plugin::{AxColumnarSnapshot, AxSnapshotRequest, BinaryValue, Context};

#[derive(Clone, Debug)]
pub struct AxWindowNode {
    pub handle: u64,
    pub attrs: HashMap<String, String>,
}

fn wire_value_to_attr_string(value: &BinaryValue) -> Option<String> {
    match value {
        BinaryValue::String(s) => Some(s.clone()),
        BinaryValue::Bool(b) => Some(if *b { "1" } else { "0" }.to_string()),
        BinaryValue::Int(v) => Some(v.to_string()),
        BinaryValue::Uint(v) => Some(v.to_string()),
        _ => None,
    }
}

fn ax_window_nodes(snapshot: AxColumnarSnapshot) -> Vec<AxWindowNode> {
    let focused_col = snapshot
        .extra
        .as_ref()
        .and_then(|extra| extra.get("AXFocused"));
    let main_col = snapshot
        .extra
        .as_ref()
        .and_then(|extra| extra.get("AXMain"));
    snapshot
        .handles
        .into_iter()
        .enumerate()
        .map(|(index, handle)| {
            let mut attrs = HashMap::new();
            if let Some(title) = snapshot.titles.get(index).and_then(|t| t.as_ref()) {
                attrs.insert("AXTitle".to_string(), title.clone());
            }
            if let Some(val) = focused_col
                .and_then(|col| col.get(index))
                .and_then(|opt| opt.as_ref())
                .and_then(wire_value_to_attr_string)
            {
                attrs.insert("AXFocused".to_string(), val);
            }
            if let Some(val) = main_col
                .and_then(|col| col.get(index))
                .and_then(|opt| opt.as_ref())
                .and_then(wire_value_to_attr_string)
            {
                attrs.insert("AXMain".to_string(), val);
            }
            AxWindowNode { handle, attrs }
        })
        .collect()
}

pub fn focused_window_from_nodes(nodes: &[AxWindowNode]) -> Option<&AxWindowNode> {
    nodes
        .iter()
        .find(|node| {
            node.attrs.get("AXFocused").map(String::as_str) == Some("1")
                || node.attrs.get("AXMain").map(String::as_str) == Some("1")
        })
        .or_else(|| nodes.first())
}

pub fn focused_window_title_from_nodes(nodes: &[AxWindowNode]) -> Option<&str> {
    focused_window_from_nodes(nodes)
        .and_then(|node| node.attrs.get("AXTitle"))
        .map(String::as_str)
}

pub fn window_handle_for_title(nodes: &[AxWindowNode], title: &str) -> Option<u64> {
    nodes
        .iter()
        .find(|node| node.attrs.get("AXTitle").map(String::as_str) == Some(title))
        .map(|node| node.handle)
}

pub async fn terminal_window_nodes(ctx: &Context, pid: i64) -> Vec<AxWindowNode> {
    let Some(pid) = i32::try_from(pid).ok().filter(|pid| *pid > 0) else {
        return Vec::new();
    };
    let Ok(snapshot) = ctx
        .host()
        .ax_snapshot(
            AxSnapshotRequest::windows(pid)
                .follow(&["AXFlashNoChildren"])
                .collect(&["AXTitle", "AXFocused", "AXMain"])
                .max_nodes(64),
        )
        .await
    else {
        return Vec::new();
    };
    ax_window_nodes(snapshot)
}

pub async fn focused_terminal_window_title(ctx: &Context, pid: i64) -> Option<String> {
    let nodes = terminal_window_nodes(ctx, pid).await;
    focused_window_title_from_nodes(&nodes).map(str::to_string)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn focused_and_named_windows_resolve_independently() {
        let nodes = vec![
            AxWindowNode {
                handle: 11,
                attrs: HashMap::from([
                    ("AXTitle".to_string(), "other".to_string()),
                    ("AXFocused".to_string(), "0".to_string()),
                ]),
            },
            AxWindowNode {
                handle: 22,
                attrs: HashMap::from([
                    ("AXTitle".to_string(), "dev".to_string()),
                    ("AXFocused".to_string(), "1".to_string()),
                ]),
            },
        ];

        assert_eq!(focused_window_title_from_nodes(&nodes), Some("dev"));
        assert_eq!(window_handle_for_title(&nodes, "other"), Some(11));
        assert_eq!(window_handle_for_title(&nodes, "dev"), Some(22));
    }
}
