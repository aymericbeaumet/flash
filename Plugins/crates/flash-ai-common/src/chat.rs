//! Shared AI web URL encoding, auto-submit scheduling, and desktop/web
//! prompt delivery helpers over Protocol v1 host RPCs (`host.open`, `host.app`,
//! `host.input`, `host.ae`).

use std::time::Duration;

use flash_plugin::{CallCtx, HostAeParams, PerformOutcome, SubmitVariant, TimerPriority};

pub const AUTOSEND_DELAY: Duration = Duration::from_millis(2_500);

pub const DEFAULT_NEW_CHAT_TITLES: &[&str] = &["New Chat", "New Conversation", "New Thread"];

/// RFC 3986 query-value percent encoding (matching `urllib.parse.quote`
/// default safe set including `/`).
pub fn percent_encode(input: &str) -> String {
    let mut encoded = String::with_capacity(input.len());
    for byte in input.bytes() {
        match byte {
            b'A'..=b'Z' | b'a'..=b'z' | b'0'..=b'9' | b'-' | b'_' | b'.' | b'~' | b'/' => {
                encoded.push(byte as char);
            }
            _ => encoded.push_str(&format!("%{byte:02X}")),
        }
    }
    encoded
}

/// Build `(url, should_autosend)` for a web AI chat provider.
pub fn chat_url(home: &str, template: Option<&str>, query: &str) -> (String, bool) {
    let trimmed = query.trim();
    match template.filter(|_| !trimmed.is_empty()) {
        Some(tmpl) => (tmpl.replace("{query}", &percent_encode(trimmed)), true),
        None => (home.to_owned(), false),
    }
}

/// Return a `HostAeParams::ChatSubmit` only for syntactically clean bundle IDs.
pub fn autosend_script(bundle_id: &str) -> Option<HostAeParams> {
    let valid = !bundle_id.is_empty()
        && bundle_id
            .bytes()
            .all(|byte| byte.is_ascii_alphanumeric() || byte == b'.' || byte == b'-');
    valid.then(|| HostAeParams::ChatSubmit {
        bundle_id: bundle_id.to_owned(),
        timeout_ms: Some(10_000),
    })
}

/// Open a provider's web chat URL via `host.open`, scheduling Return via
/// `host.ae chat_submit` when a non-empty query was pre-filled.
pub async fn open_web_and_autosend(
    call: &CallCtx,
    home: &str,
    template: Option<&str>,
    query: &str,
) -> PerformOutcome {
    let (url, autosend) = chat_url(home, template, query);
    let reply = match call.host().open_url(&url).await {
        Ok(reply) => reply,
        Err(error) => return PerformOutcome::fail(error.0),
    };
    if let Some(ae_params) = reply
        .bundle_id
        .as_deref()
        .filter(|_| autosend)
        .and_then(autosend_script)
    {
        call.after(
            AUTOSEND_DELAY,
            TimerPriority::Normal,
            move |ctx| async move {
                let _ = ctx.host().ae(ae_params).await;
            },
        );
    }
    PerformOutcome::ok()
}

/// Deliver a Flashlight AI prompt to an installed desktop app (default Enter =
/// send, Shift+Enter = draft) via `host.app` + `host.input`, falling back to
/// web delivery on Option+Enter or when no desktop app is installed.
pub async fn deliver_desktop_or_web(
    call: &CallCtx,
    bundle_ids: &[&str],
    home: &str,
    template: Option<&str>,
    query: &str,
    variant: Option<SubmitVariant>,
) -> PerformOutcome {
    if matches!(variant, Some(SubmitVariant::Option)) {
        return open_web_and_autosend(call, home, template, query).await;
    }

    let submit = !matches!(variant, Some(SubmitVariant::Shift));

    // Prefer an already-running desktop app; otherwise launch the first installed one.
    let target = match call.host().app_running(bundle_ids).await {
        Ok(reply) if reply.pid.is_some() && reply.bundle_id.is_some() => Some((
            reply.pid.unwrap_or_default(),
            reply.bundle_id.unwrap_or_default(),
        )),
        _ => match call.host().app_installed(bundle_ids).await {
            Ok(installed) => match installed.bundle_id {
                Some(bid) => match call.host().app_launch(&bid).await {
                    Ok(launched) if launched.pid.is_some() => {
                        Some((launched.pid.unwrap_or_default(), bid))
                    }
                    _ => None,
                },
                None => None,
            },
            Err(_) => None,
        },
    };

    let Some((pid, bundle_id)) = target else {
        return open_web_and_autosend(call, home, template, query).await;
    };

    let titles = DEFAULT_NEW_CHAT_TITLES
        .iter()
        .map(|s| (*s).to_owned())
        .collect();
    match call
        .host()
        .input_borrow_paste_and_submit(
            pid,
            &bundle_id,
            query.trim(),
            Some(titles),
            submit,
            Some(true),
        )
        .await
    {
        Ok(()) => PerformOutcome::ok(),
        Err(_) => open_web_and_autosend(call, home, template, query).await,
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn chat_url_encodes_query_and_skips_autosend_when_empty() {
        assert_eq!(
            chat_url(
                "https://claude.ai/new",
                Some("https://claude.ai/new?q={query}"),
                ""
            ),
            ("https://claude.ai/new".to_owned(), false)
        );
        assert_eq!(
            chat_url(
                "https://claude.ai/new",
                Some("https://claude.ai/new?q={query}"),
                "a & b?"
            ),
            ("https://claude.ai/new?q=a%20%26%20b%3F".to_owned(), true)
        );
    }

    #[test]
    fn autosend_script_rejects_malformed_bundle_ids() {
        assert!(autosend_script("com.google.Chrome").is_some());
        assert!(autosend_script("com.bad\"quote").is_none());
        assert!(autosend_script("").is_none());
    }
}
