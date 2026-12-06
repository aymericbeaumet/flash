//! Ergonomic builders and helpers over the generated Protocol v1 types:
//! `ItemBuilder`, `ItemExt`, `PerformOutcome`, command argument parsing,
//! bounded subprocess runner (`run_command`), and shared vocabulary constants.

use std::collections::BTreeMap;
use std::time::{Duration, Instant};

use serde::{Serialize, de::DeserializeOwned};
use tokio::process::Command;

use crate::context::Context;
use crate::generated::{
    Alert, BinaryEncode, Effect, HintTarget, Item, ItemIcon, ItemPriority, ItemVariant, LogLevel,
    PerformContext, PerformParams, PerformReply, Rect, ReplyOutcome, SubmitVariant,
};
use crate::process;

/// Role tag that distinguishes clickable terminal links from terminal panes.
pub const TERMINAL_LINK_ROLE: &str = "FlashTerminalLink";

/// Well-known `Item.metadata` keys understood by the Flash host
/// (`CandidateMetadata.swift`).
pub mod item_metadata {
    pub const KIND: &str = "kind";
    pub const ENTITY: &str = "entity";
    pub const ENTITY_LOCATION: &str = "location";
    pub const CURRENT_LOCATION: &str = "current_location";
    pub const NAVIGATION_URL: &str = "navigation_url";
    pub const BUNDLE_ID: &str = "bundle_id";
    pub const PID: &str = "pid";
    pub const PAYLOAD: &str = "payload";
    pub const ALIASES: &str = "aliases";
    pub const KEYWORDS: &str = "keywords";
    pub const FINISHES_COMMAND: &str = "finishes_command";
}

// ---------------------------------------------------------------------------
// ItemBuilder & ItemExt
// ---------------------------------------------------------------------------

/// Ergonomic builder for [`Item`].
#[derive(Debug, Clone)]
pub struct ItemBuilder {
    item: Item,
}

impl ItemBuilder {
    pub fn new(id: impl Into<String>, title: impl Into<String>) -> Self {
        Self {
            item: Item {
                id: id.into(),
                source: None,
                title: title.into(),
                subtitle: None,
                url: None,
                metadata: None,
                effect: None,
                confirm: None,
                priority: None,
                order: None,
                icon: None,
                frecency_key: None,
                variants: None,
            },
        }
    }

    pub fn source(mut self, source: impl Into<String>) -> Self {
        self.item.source = Some(source.into());
        self
    }

    pub fn subtitle(mut self, subtitle: impl Into<String>) -> Self {
        let s = subtitle.into();
        if !s.is_empty() {
            self.item.subtitle = Some(s);
        }
        self
    }

    pub fn url(mut self, url: impl Into<String>) -> Self {
        let u = url.into();
        if !u.is_empty() {
            self.item.url = Some(u);
        }
        self
    }

    pub fn metadata(mut self, key: impl Into<String>, value: impl Into<String>) -> Self {
        let val = value.into();
        if !val.is_empty() {
            self.item
                .metadata
                .get_or_insert_with(BTreeMap::new)
                .insert(key.into(), val);
        }
        self
    }

    pub fn kind(self, kind: impl Into<String>) -> Self {
        self.metadata(item_metadata::KIND, kind)
    }

    pub fn location(self) -> Self {
        self.metadata(item_metadata::ENTITY, item_metadata::ENTITY_LOCATION)
    }

    pub fn current_location(self, is_current: bool) -> Self {
        if is_current {
            self.metadata(item_metadata::CURRENT_LOCATION, "1")
        } else {
            self
        }
    }

    pub fn finishes_command(self, finishes: bool) -> Self {
        if finishes {
            self.metadata(item_metadata::FINISHES_COMMAND, "1")
        } else {
            self
        }
    }

    pub fn navigation_url(self, url: impl Into<String>) -> Self {
        self.metadata(item_metadata::NAVIGATION_URL, url)
    }

    pub fn bundle_id(self, bundle_id: impl Into<String>) -> Self {
        self.metadata(item_metadata::BUNDLE_ID, bundle_id)
    }

    pub fn pid(self, pid: i32) -> Self {
        self.metadata(item_metadata::PID, pid.to_string())
    }

    pub fn payload(self, payload: impl Into<String>) -> Self {
        self.metadata(item_metadata::PAYLOAD, payload)
    }

    pub fn payload_json<T: Serialize>(self, value: &T) -> Self {
        match serde_json::to_string(value) {
            Ok(json) => self.payload(json),
            Err(_) => self,
        }
    }

    pub fn aliases<I, S>(self, aliases: I) -> Self
    where
        I: IntoIterator<Item = S>,
        S: AsRef<str>,
    {
        let joined: String = aliases
            .into_iter()
            .map(|s| s.as_ref().trim().to_owned())
            .filter(|s| !s.is_empty())
            .collect::<Vec<_>>()
            .join(" ");
        self.metadata(item_metadata::ALIASES, joined)
    }

    pub fn keywords(self, keywords: &[&str]) -> Self {
        let joined: String = keywords
            .iter()
            .map(|s| s.trim())
            .filter(|s| !s.is_empty())
            .collect::<Vec<_>>()
            .join("|");
        self.metadata(item_metadata::KEYWORDS, joined)
    }

    pub fn copy_text(mut self, text: impl Into<String>) -> Self {
        self.item.effect = Some(Effect::CopyText { text: text.into() });
        self
    }

    pub fn insert_text(mut self, text: impl Into<String>) -> Self {
        self.item.effect = Some(Effect::InsertText { text: text.into() });
        self
    }

    pub fn open_url_effect(mut self, url: impl Into<String>) -> Self {
        self.item.effect = Some(Effect::Open { url: url.into() });
        self
    }

    pub fn confirm(mut self, prompt: impl Into<String>) -> Self {
        let p = prompt.into();
        if !p.is_empty() {
            self.item.confirm = Some(p);
        }
        self
    }

    pub fn priority(mut self, priority: ItemPriority) -> Self {
        self.item.priority = Some(priority);
        self
    }

    pub fn order(mut self, order: u32) -> Self {
        self.item.order = Some(order);
        self
    }

    pub fn icon(mut self, icon: ItemIcon) -> Self {
        self.item.icon = Some(icon);
        self
    }

    pub fn frecency_key(mut self, key: impl Into<String>) -> Self {
        let key = key.into();
        if !key.is_empty() {
            self.item.frecency_key = Some(key);
        }
        self
    }

    pub fn variant(mut self, variant: SubmitVariant, override_spec: ItemVariant) -> Self {
        let key = match variant {
            SubmitVariant::Shift => "shift",
            SubmitVariant::Option => "option",
        };
        self.item
            .variants
            .get_or_insert_with(BTreeMap::new)
            .insert(key.to_owned(), override_spec);
        self
    }

    pub fn build(self) -> Item {
        self.item
    }
}

/// Convenience constructors and accessors for [`Item`].
pub trait ItemExt {
    fn copy_answer(
        id: impl Into<String>,
        title: impl Into<String>,
        subtitle: Option<String>,
    ) -> Item;
    fn meta(&self, key: &str) -> Option<&str>;
    fn pid_value(&self) -> Option<i32>;
    fn payload_str(&self) -> Option<&str>;
    fn payload_as<T: DeserializeOwned>(&self) -> Option<T>;
}

impl ItemExt for Item {
    fn copy_answer(
        id: impl Into<String>,
        title: impl Into<String>,
        subtitle: Option<String>,
    ) -> Item {
        let title = title.into();
        Item {
            id: id.into(),
            source: None,
            subtitle,
            url: None,
            metadata: None,
            effect: Some(Effect::CopyText {
                text: title.clone(),
            }),
            confirm: None,
            priority: None,
            order: None,
            icon: None,
            frecency_key: None,
            variants: None,
            title,
        }
    }

    fn meta(&self, key: &str) -> Option<&str> {
        self.metadata.as_ref()?.get(key).map(String::as_str)
    }

    fn pid_value(&self) -> Option<i32> {
        self.meta(item_metadata::PID)?.parse().ok()
    }

    fn payload_str(&self) -> Option<&str> {
        self.meta(item_metadata::PAYLOAD)
    }

    fn payload_as<T: DeserializeOwned>(&self) -> Option<T> {
        serde_json::from_str(self.payload_str()?).ok()
    }
}

// ---------------------------------------------------------------------------
// HintTarget & Rect helpers
// ---------------------------------------------------------------------------

impl Rect {
    pub fn new(x: f64, y: f64, width: f64, height: f64) -> Self {
        Self {
            x,
            y,
            width,
            height,
        }
    }
}

impl HintTarget {
    pub fn new(id: impl Into<String>, frame: Rect) -> Self {
        Self {
            id: id.into(),
            frame,
            role: None,
            label: None,
            url: None,
            pid: None,
            priority: None,
            context_id: None,
        }
    }

    pub fn role(mut self, role: impl Into<String>) -> Self {
        self.role = Some(role.into());
        self
    }

    pub fn label(mut self, label: impl Into<String>) -> Self {
        self.label = Some(label.into());
        self
    }

    pub fn url(mut self, url: impl Into<String>) -> Self {
        self.url = Some(url.into());
        self
    }

    pub fn pid(mut self, pid: i32) -> Self {
        self.pid = Some(pid);
        self
    }

    pub fn priority(mut self, priority: ItemPriority) -> Self {
        if priority != ItemPriority::Normal {
            self.priority = Some(priority);
        }
        self
    }

    pub fn context_id(mut self, context_id: impl Into<String>) -> Self {
        self.context_id = Some(context_id.into());
        self
    }
}

// ---------------------------------------------------------------------------
// PerformOutcome & CommandView
// ---------------------------------------------------------------------------

/// Typed result of `Plugin::perform`, mapping directly onto `ReplyOutcome`.
#[derive(Debug, Clone, PartialEq)]
pub enum PerformOutcome {
    Ok(PerformReply),
    Unhandled,
    Error(String),
}

impl PerformOutcome {
    pub fn ok() -> Self {
        Self::Ok(PerformReply {
            target_pid: None,
            navigation_url: None,
            message: None,
            alert: None,
        })
    }

    pub fn unhandled() -> Self {
        Self::Unhandled
    }

    pub fn fail(message: impl Into<String>) -> Self {
        let msg = message.into();
        Self::Error(if msg.trim().is_empty() {
            "command failed".to_owned()
        } else {
            msg
        })
    }

    pub fn target_pid(mut self, pid: i32) -> Self {
        if let Self::Ok(reply) = &mut self {
            reply.target_pid = Some(pid);
        }
        self
    }

    pub fn navigation_url(mut self, url: impl Into<String>) -> Self {
        if let Self::Ok(reply) = &mut self {
            reply.navigation_url = Some(url.into());
        }
        self
    }

    pub fn message(mut self, message: impl Into<String>) -> Self {
        if let Self::Ok(reply) = &mut self {
            reply.message = Some(message.into());
        }
        self
    }

    pub fn alert(mut self, alert: Alert) -> Self {
        if let Self::Ok(reply) = &mut self {
            reply.alert = Some(alert);
        }
        self
    }

    pub fn is_ok(&self) -> bool {
        matches!(self, Self::Ok(_))
    }

    pub fn is_unhandled(&self) -> bool {
        matches!(self, Self::Unhandled)
    }

    pub fn error_message(&self) -> Option<&str> {
        match self {
            Self::Error(msg) => Some(msg.as_str()),
            _ => None,
        }
    }

    pub fn message_str(&self) -> Option<&str> {
        match self {
            Self::Ok(reply) => reply.message.as_deref(),
            _ => None,
        }
    }

    pub fn into_reply_outcome(self) -> ReplyOutcome {
        match self {
            Self::Ok(reply) => ReplyOutcome::Ok(reply.encode_binary()),
            Self::Unhandled => ReplyOutcome::Unhandled,
            Self::Error(message) => ReplyOutcome::Error(message),
        }
    }
}

impl Alert {
    pub fn message(title: impl Into<String>) -> Self {
        Self {
            title: title.into(),
            value: None,
            widest_value: None,
        }
    }

    pub fn value(title: impl Into<String>, value: impl Into<String>) -> Self {
        Self {
            title: title.into(),
            value: Some(value.into()),
            widest_value: None,
        }
    }

    pub fn widest_value(mut self, widest: impl Into<String>) -> Self {
        self.widest_value = Some(widest.into());
        self
    }
}

/// Borrowed view over `PerformParams::Command` with flag/positional parsers.
#[derive(Debug, Clone, Copy)]
pub struct CommandView<'a> {
    pub command: &'a str,
    pub subcommand: &'a str,
    pub args: &'a [String],
    pub context: Option<&'a PerformContext>,
    pub count: Option<u32>,
    pub confirmed: bool,
    pub variant: Option<SubmitVariant>,
    pub target_pid: Option<i32>,
}

impl<'a> CommandView<'a> {
    pub fn from_params(params: &'a PerformParams) -> Option<Self> {
        match params {
            PerformParams::Command {
                command,
                subcommand,
                args,
                context,
                count,
                confirmed,
                variant,
                target_pid,
            } => Some(Self {
                command,
                subcommand,
                args,
                context: context.as_ref(),
                count: *count,
                confirmed: confirmed.unwrap_or(false),
                variant: *variant,
                target_pid: *target_pid,
            }),
            _ => None,
        }
    }

    pub fn name(&self) -> String {
        format!("{} {}", self.command, self.subcommand)
    }

    pub fn query(&self) -> String {
        self.args.join(" ")
    }

    pub fn value(&self, flag: &str) -> Option<&'a str> {
        let prefix = format!("--{flag}=");
        for (i, arg) in self.args.iter().enumerate() {
            if let Some(val) = arg.strip_prefix(&prefix) {
                return Some(val);
            }
            if arg.strip_prefix("--") == Some(flag)
                && let Some(next) = self.args.get(i + 1)
                && !next.starts_with("--")
            {
                return Some(next.as_str());
            }
        }
        None
    }

    pub fn integer(&self, flag: &str) -> Option<i64> {
        self.value(flag)?.parse().ok()
    }

    pub fn flag(&self, flag: &str) -> bool {
        let exact = format!("--{flag}");
        self.args.iter().any(|arg| arg == &exact)
    }

    pub fn positional(&self) -> Vec<&'a str> {
        let mut out = Vec::new();
        let mut i = 0;
        while i < self.args.len() {
            let arg = &self.args[i];
            if arg.starts_with("--") {
                if !arg.contains('=')
                    && self
                        .args
                        .get(i + 1)
                        .is_some_and(|next| !next.starts_with("--"))
                {
                    i += 2;
                } else {
                    i += 1;
                }
            } else {
                out.push(arg.as_str());
                i += 1;
            }
        }
        out
    }
}

// ---------------------------------------------------------------------------
// Text & subprocess utilities
// ---------------------------------------------------------------------------

/// Trim and bound a diagnostic string to 2000 Unicode scalars.
pub fn shorten(text: &str) -> String {
    let trimmed = text.trim();
    if trimmed.chars().count() <= 2_000 {
        return trimmed.to_owned();
    }
    let mut out: String = trimmed.chars().take(1_997).collect();
    out.push_str("...");
    out
}

#[derive(Debug, Default, Clone)]
pub struct CommandOutput {
    pub ok: bool,
    pub status: i32,
    pub stdout: String,
    pub stderr: String,
    pub timed_out: bool,
}

const DEFAULT_OUTPUT_LIMIT: usize = 2 * 1024 * 1024;

/// Run a subprocess with bounded wall-clock timeout and output caps.
pub async fn run_command(ctx: &Context, argv: &[String], timeout: Duration) -> CommandOutput {
    run_command_with_slow_threshold(ctx, argv, timeout, Duration::from_secs(2)).await
}

pub async fn run_command_with_slow_threshold(
    ctx: &Context,
    argv: &[String],
    timeout: Duration,
    slow_threshold: Duration,
) -> CommandOutput {
    let Some((program, args)) = argv.split_first() else {
        return CommandOutput {
            ok: false,
            status: -1,
            stderr: "empty command".into(),
            ..CommandOutput::default()
        };
    };
    let started = Instant::now();
    let mut cmd = Command::new(program);
    cmd.args(args);
    match process::capture(
        &mut cmd,
        None,
        timeout,
        DEFAULT_OUTPUT_LIMIT,
        DEFAULT_OUTPUT_LIMIT,
    )
    .await
    {
        Ok(captured) => {
            let elapsed = started.elapsed();
            if elapsed >= slow_threshold {
                ctx.log_fields(
                    LogLevel::Warn,
                    "slow subprocess",
                    BTreeMap::from([("elapsed_ms".into(), elapsed.as_millis().to_string())]),
                );
            }
            CommandOutput {
                ok: captured.status.success(),
                status: captured.status.code().unwrap_or(-1),
                stdout: String::from_utf8_lossy(&captured.stdout).into_owned(),
                stderr: String::from_utf8_lossy(&captured.stderr).into_owned(),
                timed_out: false,
            }
        }
        Err(error) => {
            let timed_out = matches!(error, process::CaptureError::Timeout { .. });
            CommandOutput {
                ok: false,
                status: error.status(),
                stdout: String::new(),
                stderr: error.diagnostic(),
                timed_out,
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::generated::{BinaryDecode, ItemsQueryParams};

    fn assert_binary_roundtrip<T>(value: &T)
    where
        T: BinaryEncode + BinaryDecode + PartialEq + std::fmt::Debug,
    {
        let encoded = value.encode_binary();
        let decoded = T::decode_binary(&encoded).expect("binary decode");
        assert_eq!(&decoded, value);
    }

    #[test]
    fn item_builder_v1_fields_round_trip_binary() {
        let item = ItemBuilder::new("row-1", "Row One")
            .source("demo.items")
            .order(7)
            .icon(ItemIcon::Pid {
                pid: 42,
                gui_only: Some(true),
            })
            .frecency_key("demo:row-1")
            .variant(
                SubmitVariant::Shift,
                ItemVariant {
                    confirm: Some("Delete this item?".into()),
                    effect: None,
                    payload: None,
                },
            )
            .build();

        assert_eq!(item.order, Some(7));
        assert_eq!(
            item.icon,
            Some(ItemIcon::Pid {
                pid: 42,
                gui_only: Some(true),
            })
        );
        assert_eq!(item.frecency_key.as_deref(), Some("demo:row-1"));
        let variants = item.variants.as_ref().expect("variants map");
        assert_eq!(
            variants.get("shift"),
            Some(&ItemVariant {
                confirm: Some("Delete this item?".into()),
                effect: None,
                payload: None,
            })
        );

        assert_binary_roundtrip(&item);
    }

    #[test]
    fn items_query_params_scoped_round_trip_binary() {
        let scoped = ItemsQueryParams {
            source: Some("demo.items".into()),
            query: "needle".into(),
            scoped: Some(true),
        };
        assert_binary_roundtrip(&scoped);

        let unscoped = ItemsQueryParams {
            source: None,
            query: String::new(),
            scoped: None,
        };
        assert_binary_roundtrip(&unscoped);
    }

    #[test]
    fn perform_params_variant_and_target_pid_round_trip_and_command_view() {
        let item = ItemBuilder::new("item-1", "Example")
            .source("demo.items")
            .build();
        let resolve = PerformParams::Resolve {
            item,
            confirmed: Some(true),
            variant: Some(SubmitVariant::Shift),
            target_pid: Some(1234),
        };
        assert_binary_roundtrip(&resolve);
        assert!(CommandView::from_params(&resolve).is_none());

        let command = PerformParams::Command {
            command: "demo".into(),
            subcommand: "run".into(),
            args: vec!["--flag".into(), "value".into()],
            context: None,
            count: Some(3),
            confirmed: Some(true),
            variant: Some(SubmitVariant::Shift),
            target_pid: Some(1234),
        };
        assert_binary_roundtrip(&command);

        let view = CommandView::from_params(&command).expect("CommandView from Command");
        assert_eq!(view.command, "demo");
        assert_eq!(view.subcommand, "run");
        assert_eq!(view.args, ["--flag", "value"]);
        assert_eq!(view.count, Some(3));
        assert!(view.confirmed);
        assert_eq!(view.variant, Some(SubmitVariant::Shift));
        assert_eq!(view.target_pid, Some(1234));

        let row_action = PerformParams::RowAction {
            action: "toggle_pin".into(),
            item: ItemBuilder::new("clip-1", "Example")
                .source("clipboard.history")
                .build(),
        };
        assert_binary_roundtrip(&row_action);
        assert!(CommandView::from_params(&row_action).is_none());
    }
}
