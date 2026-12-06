//! Standalone sandboxed zero-unsafe Web AI chat bangs (`!ai`, `!gemini`,
//! `!perplexity`, `!deepseek`, `!mistral`, `!t3`, `!v0`, …).

use flash_ai_common::chat;
use flash_plugin::{CallCtx, CommandView, PerformOutcome, PerformParams, Plugin};

#[derive(Debug, PartialEq, Eq)]
struct WebProvider {
    token: &'static str,
    home: &'static str,
    template: Option<&'static str>,
}

const fn p(token: &'static str, home: &'static str, template: Option<&'static str>) -> WebProvider {
    WebProvider {
        token,
        home,
        template,
    }
}

const DUCK_AI_HOME: &str = "https://duck.ai/";
const DUCK_AI: Option<&str> = Some("https://duckduckgo.com/?q={query}&ia=chat&bang=true");
const GOOGLE_AI_HOME: &str = "https://www.google.com/?udm=50";
const GOOGLE_AI: Option<&str> = Some("https://www.google.com/search?q={query}&udm=50");
const LE_CHAT_HOME: &str = "https://chat.mistral.ai/chat";
const LE_CHAT: Option<&str> = Some("https://chat.mistral.ai/chat?q={query}");
const LUMO_HOME: &str = "https://lumo.proton.me/";
const LUMO: Option<&str> = Some("https://lumo.proton.me/?q={query}");
const PERPLEXITY_HOME: &str = "https://www.perplexity.ai/search";
const PERPLEXITY: Option<&str> = Some("https://www.perplexity.ai/search?q={query}");

/// Sorted by token for allocation-free binary search.
const PROVIDERS: &[WebProvider] = &[
    p("ai", DUCK_AI_HOME, DUCK_AI),
    p("aichat", DUCK_AI_HOME, DUCK_AI),
    p("chat", DUCK_AI_HOME, DUCK_AI),
    p(
        "copilot",
        "https://copilot.microsoft.com/",
        Some("https://copilot.microsoft.com/?q={query}&bypassredir=1"),
    ),
    p("ddg-ai", DUCK_AI_HOME, DUCK_AI),
    p("ddg-chat", DUCK_AI_HOME, DUCK_AI),
    p("deepseek", "https://chat.deepseek.com/", None),
    p("duckai", DUCK_AI_HOME, DUCK_AI),
    p(
        "felo",
        "https://felo.ai/",
        Some("https://felo.ai/search?q={query}"),
    ),
    p("gai", GOOGLE_AI_HOME, GOOGLE_AI),
    p(
        "gemini",
        "https://gemini.google.com/app",
        Some("https://gemini.google.com/app?q={query}"),
    ),
    p("googleai", GOOGLE_AI_HOME, GOOGLE_AI),
    p("huggingchat", "https://huggingface.co/chat/", None),
    p(
        "ithy",
        "https://ithy.com/",
        Some("https://ithy.com/?query={query}"),
    ),
    p(
        "kagiassistant",
        "https://kagi.com/assistant",
        Some("https://kagi.com/assistant?q={query}"),
    ),
    p("kimi", "https://www.kimi.com/", None),
    p("lechat", LE_CHAT_HOME, LE_CHAT),
    p("lmarena", "https://lmarena.ai/", None),
    p("lumo", LUMO_HOME, LUMO),
    p("metaai", "https://www.meta.ai/", None),
    p("mistral", LE_CHAT_HOME, LE_CHAT),
    p("perplexity", PERPLEXITY_HOME, PERPLEXITY),
    p(
        "phind",
        "https://www.phind.com/",
        Some("https://www.phind.com/search?q={query}"),
    ),
    p("piai", "https://pi.ai/", None),
    p("poeai", "https://poe.com/", None),
    p("pplx", PERPLEXITY_HOME, PERPLEXITY),
    p("ppx", PERPLEXITY_HOME, PERPLEXITY),
    p("protonlumo", LUMO_HOME, LUMO),
    p("qwen", "https://chat.qwen.ai/", None),
    p(
        "t3",
        "https://www.t3.chat/",
        Some("https://www.t3.chat/new?q={query}"),
    ),
    p("v0", "https://v0.app/", Some("https://v0.app/?q={query}")),
    p(
        "youai",
        "https://you.com/",
        Some("https://you.com/search?q={query}"),
    ),
    p("zai", "https://chat.z.ai/", None),
    p("гии", GOOGLE_AI_HOME, GOOGLE_AI),
];

fn lookup(bang: &str) -> Option<&'static WebProvider> {
    PROVIDERS
        .binary_search_by(|provider| provider.token.cmp(bang))
        .ok()
        .map(|idx| &PROVIDERS[idx])
}

#[derive(Default)]
pub struct WebAiPlugin;

pub fn plugin() -> WebAiPlugin {
    WebAiPlugin
}

impl Plugin for WebAiPlugin {
    fn id(&self) -> &'static str {
        "webai"
    }

    async fn perform(&self, call: CallCtx, params: PerformParams) -> PerformOutcome {
        let Some(command) = CommandView::from_params(&params) else {
            return PerformOutcome::Unhandled;
        };
        let bang = command.subcommand.to_lowercase();
        let Some(provider) = lookup(&bang) else {
            return PerformOutcome::fail(format!("unknown webai provider: !{bang}"));
        };
        chat::open_web_and_autosend(&call, provider.home, provider.template, &command.query()).await
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn provider_table_is_strictly_sorted() {
        for pair in PROVIDERS.windows(2) {
            assert!(
                pair[0].token < pair[1].token,
                "out of order: {} >= {}",
                pair[0].token,
                pair[1].token
            );
        }
        assert!(lookup("gemini").is_some());
        assert!(lookup("perplexity").is_some());
        assert!(lookup("claude").is_none());
        assert!(lookup("codex").is_none());
        assert!(lookup("grok").is_none());
    }
}
