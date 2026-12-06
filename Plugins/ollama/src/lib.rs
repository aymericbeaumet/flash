//! Local-first Ollama LLM backend exposing the `llm.v1` service over `host.fetch`.

use std::net::IpAddr;
use std::time::Instant;

use flash_plugin::{
    CallCtx, Context, DoctorCheckEntry, DoctorCheckReply, DoctorStatus, HostError, Plugin,
    ServiceCallParams, ServiceCallReply,
};
use serde::{Deserialize, Deserializer, Serialize};
use url::Url;

pub const DEFAULT_URL: &str = "http://127.0.0.1:11434";
pub const DEFAULT_MODEL: &str = "ministral-3:8b";
pub const DEFAULT_KEEP_ALIVE: &str = "30m";
pub const DEFAULT_CONTEXT_WINDOW: u32 = 2_048;
pub const MIN_CONTEXT_WINDOW: u32 = 256;
pub const MAX_CONTEXT_WINDOW: u32 = 131_072;
pub const DEFAULT_TIMEOUT_MS: u32 = 5_000;
pub const MIN_TIMEOUT_MS: u32 = 50;
pub const MAX_TIMEOUT_MS: u32 = 30_000;
pub const STATUS_MAX_TIMEOUT_MS: u32 = 3_000;
pub const PREWARM_MIN_TIMEOUT_MS: u32 = 5_000;
pub const DEFAULT_TEMPERATURE: f64 = 0.1;
pub const DEFAULT_TOP_P: f64 = 0.9;
pub const DEFAULT_REPEAT_PENALTY: f64 = 1.0;

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct OllamaSettings {
    pub url: String,
    pub model: String,
    pub allow_remote: bool,
    pub keep_alive: String,
    pub context_window: u32,
    pub timeout_ms: u32,
}

impl OllamaSettings {
    pub fn from_context(ctx: &Context) -> Self {
        let url = ctx
            .config_value("url")
            .and_then(|v| v.as_str().map(ToOwned::to_owned))
            .unwrap_or_else(|| DEFAULT_URL.to_owned());

        let model = ctx
            .config_value("model")
            .and_then(|v| v.as_str().map(str::trim).map(ToOwned::to_owned))
            .filter(|s| !s.is_empty())
            .unwrap_or_else(|| DEFAULT_MODEL.to_owned());

        let allow_remote = ctx.config_bool("allow_remote").unwrap_or(false);

        let keep_alive = ctx
            .config_value("keep_alive")
            .and_then(|v| v.as_str().map(str::trim).map(ToOwned::to_owned))
            .filter(|s| !s.is_empty())
            .unwrap_or_else(|| DEFAULT_KEEP_ALIVE.to_owned());

        let context_window = ctx
            .config_i64("context_window")
            .map(|v| v.clamp(i64::from(MIN_CONTEXT_WINDOW), i64::from(MAX_CONTEXT_WINDOW)) as u32)
            .unwrap_or(DEFAULT_CONTEXT_WINDOW);

        let timeout_ms = ctx
            .config_i64("timeout_ms")
            .map(|v| v.clamp(i64::from(MIN_TIMEOUT_MS), i64::from(MAX_TIMEOUT_MS)) as u32)
            .unwrap_or(DEFAULT_TIMEOUT_MS);

        Self {
            url,
            model,
            allow_remote,
            keep_alive,
            context_window,
            timeout_ms,
        }
    }
}

/// Returns true when `host` refers to the local loopback interface.
pub fn is_loopback_host(host: &str) -> bool {
    let trimmed = host.trim().to_ascii_lowercase();
    let bare = trimmed
        .strip_prefix('[')
        .and_then(|s| s.strip_suffix(']'))
        .unwrap_or(&trimmed);

    if bare == "localhost" || bare == "::1" || bare == "0:0:0:0:0:0:0:1" {
        return true;
    }

    if let Ok(ip) = bare.parse::<IpAddr>() {
        return match ip {
            IpAddr::V4(v4) => v4.is_loopback(),
            IpAddr::V6(v6) => {
                v6.is_loopback() || v6.to_ipv4_mapped().is_some_and(|v4| v4.is_loopback())
            }
        };
    }

    false
}

/// Validates an Ollama endpoint URL, enforcing loopback unless `allow_remote` is true.
///
/// On success returns `(parsed_url, locality)` where `locality` is `"local"` or `"remote"`.
/// On failure returns `(error_code, detail)`.
pub fn validate_endpoint(
    endpoint: &str,
    allow_remote: bool,
) -> Result<(Url, &'static str), (String, String)> {
    let trimmed = endpoint.trim();
    if trimmed.is_empty() {
        return Err((
            "invalid_endpoint".to_owned(),
            format!("Invalid Ollama endpoint URL: {endpoint}"),
        ));
    }

    let parsed = Url::parse(trimmed).map_err(|_| {
        (
            "invalid_endpoint".to_owned(),
            format!("Invalid Ollama endpoint URL: {endpoint}"),
        )
    })?;

    let scheme = parsed.scheme();
    if scheme != "http" && scheme != "https" {
        return Err((
            "invalid_endpoint".to_owned(),
            format!("Invalid Ollama endpoint URL: {endpoint}"),
        ));
    }

    let Some(host) = parsed.host_str() else {
        return Err((
            "invalid_endpoint".to_owned(),
            format!("Invalid Ollama endpoint URL: {endpoint}"),
        ));
    };
    if host.is_empty() {
        return Err((
            "invalid_endpoint".to_owned(),
            format!("Invalid Ollama endpoint URL: {endpoint}"),
        ));
    }

    let loopback = is_loopback_host(host);
    if !allow_remote && !loopback {
        return Err((
            "remote_endpoint_not_allowed".to_owned(),
            format!(
                "Remote Ollama endpoint is not allowed unless allow_remote is true: {endpoint}"
            ),
        ));
    }

    Ok((parsed, if loopback { "local" } else { "remote" }))
}

/// Matches an installed Ollama tag name against a configured model name.
pub fn matches_model_name(installed: &str, configured: &str) -> bool {
    let a = installed.trim().to_ascii_lowercase();
    let b = configured.trim().to_ascii_lowercase();
    if a == b {
        return true;
    }
    if !b.contains(':') && a == format!("{b}:latest") {
        return true;
    }
    false
}

/// Appends path segments to an Ollama base URL while preserving any base path prefix.
pub fn append_api_path(base: &Url, segments: &[&str]) -> String {
    let mut url = base.clone();
    if let Ok(mut path_segments) = url.path_segments_mut() {
        path_segments.pop_if_empty();
        for segment in segments {
            path_segments.push(segment);
        }
    }
    url.into()
}

/// Maps a `HostError` from `host.fetch` to a prefixed `llm.v1` error string.
pub fn format_transport_error(err: &HostError) -> String {
    let msg = err.message();
    let lower = msg.to_ascii_lowercase();
    if lower.contains("timed out") || lower.contains("timeout") {
        format!("timeout: {msg}")
    } else {
        format!("network_error: {msg}")
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ChatMessage {
    pub role: String,
    pub content: String,
}

#[derive(Debug, Clone, Deserialize)]
pub struct CompleteRequest {
    pub messages: Vec<ChatMessage>,
    #[serde(default)]
    pub temperature: Option<f64>,
    #[serde(default)]
    pub top_p: Option<f64>,
    #[serde(default)]
    pub max_tokens: Option<u32>,
    #[serde(default)]
    pub context_window: Option<u32>,
    #[serde(default)]
    pub timeout_ms: Option<u32>,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct CompleteResponse {
    pub text: String,
    pub latency_ms: f64,
    pub model: String,
    pub locality: String,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct StatusResponse {
    pub reachable: bool,
    pub model_available: bool,
    pub endpoint: String,
    pub model: String,
    pub locality: String,
    pub detail: Option<String>,
}

#[derive(Debug, Serialize)]
struct OllamaChatOptions {
    num_ctx: u32,
    temperature: f64,
    top_p: f64,
    repeat_penalty: f64,
    #[serde(skip_serializing_if = "Option::is_none")]
    num_predict: Option<u32>,
}

#[derive(Debug, Serialize)]
struct OllamaChatRequest<'a> {
    model: &'a str,
    stream: bool,
    keep_alive: &'a str,
    messages: &'a [ChatMessage],
    options: OllamaChatOptions,
}

#[derive(Debug, Serialize)]
struct OllamaPrewarmOptions {
    num_ctx: u32,
}

#[derive(Debug, Serialize)]
struct OllamaPrewarmRequest<'a> {
    model: &'a str,
    messages: &'a [ChatMessage],
    keep_alive: &'a str,
    options: OllamaPrewarmOptions,
}

#[derive(Debug, Deserialize)]
struct OllamaChatResponse {
    message: OllamaChatResponseMessage,
}

#[derive(Debug, Deserialize)]
struct OllamaChatResponseMessage {
    content: String,
}

#[derive(Debug, Deserialize)]
struct TagsResponse {
    #[serde(default, deserialize_with = "deserialize_null_default")]
    models: Vec<TagEntry>,
}

#[derive(Debug, Deserialize)]
struct TagEntry {
    name: String,
}

fn deserialize_null_default<'de, D, T>(deserializer: D) -> Result<T, D::Error>
where
    T: Default + Deserialize<'de>,
    D: Deserializer<'de>,
{
    Ok(Option::deserialize(deserializer)?.unwrap_or_default())
}

fn is_llm_service(service: &str) -> bool {
    service == "llm.v1" || service == "ollama/llm.v1"
}

fn build_chat_request_body(
    settings: &OllamaSettings,
    request: &CompleteRequest,
) -> Result<Vec<u8>, String> {
    let num_ctx = request
        .context_window
        .unwrap_or(settings.context_window)
        .clamp(MIN_CONTEXT_WINDOW, MAX_CONTEXT_WINDOW);
    let payload = OllamaChatRequest {
        model: &settings.model,
        stream: false,
        keep_alive: &settings.keep_alive,
        messages: &request.messages,
        options: OllamaChatOptions {
            num_ctx,
            temperature: request.temperature.unwrap_or(DEFAULT_TEMPERATURE),
            top_p: request.top_p.unwrap_or(DEFAULT_TOP_P),
            repeat_penalty: DEFAULT_REPEAT_PENALTY,
            num_predict: request.max_tokens,
        },
    };
    serde_json::to_vec(&payload).map_err(|err| format!("encode_failed: {err}"))
}

fn build_prewarm_request_body(settings: &OllamaSettings) -> Result<Vec<u8>, String> {
    let payload = OllamaPrewarmRequest {
        model: &settings.model,
        messages: &[],
        keep_alive: &settings.keep_alive,
        options: OllamaPrewarmOptions {
            num_ctx: settings.context_window,
        },
    };
    serde_json::to_vec(&payload).map_err(|err| format!("encode_failed: {err}"))
}

fn parse_chat_response(body: &[u8]) -> Result<String, String> {
    let decoded: OllamaChatResponse =
        serde_json::from_slice(body).map_err(|err| format!("invalid_json: {err}"))?;
    Ok(decoded.message.content)
}

async fn handle_complete(call: &CallCtx, payload: &[u8]) -> Result<ServiceCallReply, String> {
    let request: CompleteRequest =
        serde_json::from_slice(payload).map_err(|err| format!("invalid_json: {err}"))?;
    let settings = OllamaSettings::from_context(call);
    let (base_url, locality) = validate_endpoint(&settings.url, settings.allow_remote)
        .map_err(|(code, msg)| format!("{code}: {msg}"))?;

    let body = build_chat_request_body(&settings, &request)?;
    let chat_url = append_api_path(&base_url, &["api", "chat"]);
    let effective_timeout_ms = match request.timeout_ms {
        Some(ms) if ms > 0 => ms,
        _ => settings.timeout_ms,
    }
    .clamp(MIN_TIMEOUT_MS, MAX_TIMEOUT_MS);

    let start = Instant::now();
    let reply = call
        .host()
        .fetch_post(
            &chat_url,
            body,
            "application/json",
            Some(effective_timeout_ms),
            None,
        )
        .await
        .map_err(|err| format_transport_error(&err))?;

    let latency_ms = start.elapsed().as_secs_f64() * 1_000.0;
    if reply.status != 200 {
        return Err(format!(
            "http_status_{}: Ollama returned HTTP {}",
            reply.status, reply.status
        ));
    }

    let text = parse_chat_response(&reply.body)?;
    let response = CompleteResponse {
        text,
        latency_ms,
        model: settings.model,
        locality: locality.to_owned(),
    };
    let encoded = serde_json::to_vec(&response).map_err(|err| format!("encode_failed: {err}"))?;
    Ok(ServiceCallReply { payload: encoded })
}

async fn handle_prewarm(call: &CallCtx) -> Result<ServiceCallReply, String> {
    let settings = OllamaSettings::from_context(call);
    let (base_url, _locality) = validate_endpoint(&settings.url, settings.allow_remote)
        .map_err(|(code, msg)| format!("{code}: {msg}"))?;

    let body = build_prewarm_request_body(&settings)?;
    let chat_url = append_api_path(&base_url, &["api", "chat"]);
    let prewarm_timeout_ms = settings
        .timeout_ms
        .max(PREWARM_MIN_TIMEOUT_MS)
        .clamp(MIN_TIMEOUT_MS, MAX_TIMEOUT_MS);

    let _ = call
        .host()
        .fetch_post(
            &chat_url,
            body,
            "application/json",
            Some(prewarm_timeout_ms),
            None,
        )
        .await
        .map_err(|err| format_transport_error(&err))?;

    Ok(ServiceCallReply {
        payload: br#"{"ok":true}"#.to_vec(),
    })
}

pub async fn check_status(call: &CallCtx) -> StatusResponse {
    let settings = OllamaSettings::from_context(call);
    let (base_url, locality) = match validate_endpoint(&settings.url, settings.allow_remote) {
        Ok(validated) => validated,
        Err((code, msg)) => {
            return StatusResponse {
                reachable: false,
                model_available: false,
                endpoint: settings.url,
                model: settings.model,
                locality: "remote".to_owned(),
                detail: Some(format!("{code}: {msg}")),
            };
        }
    };

    let tags_url = append_api_path(&base_url, &["api", "tags"]);
    let status_timeout_ms = settings
        .timeout_ms
        .clamp(MIN_TIMEOUT_MS, STATUS_MAX_TIMEOUT_MS);

    let reply = match call
        .host()
        .fetch_get(&tags_url, Some(status_timeout_ms), None)
        .await
    {
        Ok(reply) => reply,
        Err(err) => {
            return StatusResponse {
                reachable: false,
                model_available: false,
                endpoint: settings.url,
                model: settings.model,
                locality: locality.to_owned(),
                detail: Some(err.0),
            };
        }
    };

    if reply.status != 200 {
        return StatusResponse {
            reachable: false,
            model_available: false,
            endpoint: settings.url,
            model: settings.model,
            locality: locality.to_owned(),
            detail: Some(format!("HTTP {} from /api/tags.", reply.status)),
        };
    }

    let decoded: TagsResponse = match serde_json::from_slice(&reply.body) {
        Ok(tags) => tags,
        Err(err) => {
            return StatusResponse {
                reachable: false,
                model_available: false,
                endpoint: settings.url,
                model: settings.model,
                locality: locality.to_owned(),
                detail: Some(format!("Invalid JSON from /api/tags: {err}")),
            };
        }
    };

    let model_available = decoded
        .models
        .iter()
        .any(|entry| matches_model_name(&entry.name, &settings.model));
    let detail = if model_available {
        None
    } else {
        Some(format!("Model {} is not pulled in Ollama.", settings.model))
    };

    StatusResponse {
        reachable: true,
        model_available,
        endpoint: settings.url,
        model: settings.model,
        locality: locality.to_owned(),
        detail,
    }
}

#[derive(Default)]
pub struct OllamaPlugin;

pub fn plugin() -> OllamaPlugin {
    OllamaPlugin
}

impl Plugin for OllamaPlugin {
    fn id(&self) -> &'static str {
        "ollama"
    }

    async fn on_service_call(
        &self,
        call: CallCtx,
        params: ServiceCallParams,
    ) -> Option<Result<ServiceCallReply, String>> {
        if !is_llm_service(&params.service) {
            return None;
        }
        match params.method.as_str() {
            "complete" => Some(handle_complete(&call, &params.payload).await),
            "prewarm" => Some(handle_prewarm(&call).await),
            "status" => {
                let status = check_status(&call).await;
                Some(
                    serde_json::to_vec(&status)
                        .map(|payload| ServiceCallReply { payload })
                        .map_err(|err| format!("encode_failed: {err}")),
                )
            }
            other => Some(Err(format!("unknown llm.v1 method: {other}"))),
        }
    }

    async fn doctor_check(&self, call: CallCtx) -> DoctorCheckReply {
        let status = check_status(&call).await;
        if status.reachable && status.model_available {
            DoctorCheckReply {
                status: DoctorStatus::Ok,
                checks: vec![
                    DoctorCheckEntry {
                        name: "endpoint".to_owned(),
                        status: DoctorStatus::Ok,
                        detail: Some(format!(
                            "Ollama reachable at {} ({})",
                            status.endpoint, status.locality
                        )),
                    },
                    DoctorCheckEntry {
                        name: "model".to_owned(),
                        status: DoctorStatus::Ok,
                        detail: Some(format!("{} available", status.model)),
                    },
                ],
            }
        } else if status.reachable {
            DoctorCheckReply {
                status: DoctorStatus::Warn,
                checks: vec![
                    DoctorCheckEntry {
                        name: "endpoint".to_owned(),
                        status: DoctorStatus::Ok,
                        detail: Some(format!(
                            "Ollama reachable at {} ({})",
                            status.endpoint, status.locality
                        )),
                    },
                    DoctorCheckEntry {
                        name: "model".to_owned(),
                        status: DoctorStatus::Warn,
                        detail: Some(status.detail.unwrap_or_else(|| {
                            format!("Model {} is not pulled in Ollama.", status.model)
                        })),
                    },
                ],
            }
        } else {
            DoctorCheckReply {
                status: DoctorStatus::Warn,
                checks: vec![DoctorCheckEntry {
                    name: "endpoint".to_owned(),
                    status: DoctorStatus::Warn,
                    detail: Some(status.detail.unwrap_or_else(|| {
                        format!("Ollama not reachable at {}.", status.endpoint)
                    })),
                }],
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use flash_plugin::{
        BinaryDecode, HostFetchParams, HostFetchReply, MethodTag, ServiceCallContext,
        testing::TestHarness,
    };
    use serde_json::{Value, json};

    fn service_params(service: &str, method: &str, payload: Vec<u8>) -> ServiceCallParams {
        ServiceCallParams {
            service: service.to_owned(),
            method: method.to_owned(),
            payload,
            context: ServiceCallContext {
                origin: "host".to_owned(),
                call_chain: vec!["host".to_owned()],
                depth: 0,
                deadline_ns: 0,
                confirmed_token: None,
                taint: Vec::new(),
            },
        }
    }

    #[test]
    fn manifest_declares_sandboxed_loopback_llm_service() {
        let manifest: Value = serde_json::from_str(include_str!("../manifest.json")).unwrap();
        assert_eq!(manifest["id"], "ollama");
        assert_eq!(manifest["binary"], "flash-plugin-ollama");
        assert!(manifest.get("sandbox").is_none());
        assert_eq!(
            manifest["capabilities"],
            json!(["network_fetch", "fetch_loopback"])
        );
        assert_eq!(
            manifest["fetch_urls"],
            json!([
                "http://127.0.0.1:11434",
                "http://localhost:11434",
                "http://[::1]:11434"
            ])
        );
        assert_eq!(manifest["fetch_settings"], json!(["url"]));
        assert_eq!(manifest["services"][0]["interface"], "llm.v1");
        assert_eq!(manifest["modules"][0]["on_service"], json!(["llm.v1"]));
    }

    #[test]
    fn loopback_host_detection_matches_ipv4_ipv6_and_localhost() {
        assert!(is_loopback_host("127.0.0.1"));
        assert!(is_loopback_host("127.255.0.42"));
        assert!(is_loopback_host("localhost"));
        assert!(is_loopback_host("  LOCALHOST  "));
        assert!(is_loopback_host("::1"));
        assert!(is_loopback_host("[::1]"));
        assert!(is_loopback_host("0:0:0:0:0:0:0:1"));
        assert!(is_loopback_host("[0:0:0:0:0:0:0:1]"));

        assert!(!is_loopback_host("192.168.1.42"));
        assert!(!is_loopback_host("10.0.0.1"));
        assert!(!is_loopback_host("ollama.example.com"));
        assert!(!is_loopback_host("localhost.evil.com"));
        assert!(!is_loopback_host(""));
    }

    #[test]
    fn validate_endpoint_blocks_remote_unless_allowed() {
        let (local_url, locality) =
            validate_endpoint("http://127.0.0.1:11434", false).expect("loopback allowed");
        assert_eq!(local_url.as_str(), "http://127.0.0.1:11434/");
        assert_eq!(locality, "local");

        let (_, v6_locality) =
            validate_endpoint("http://[::1]:11434", false).expect("ipv6 loopback allowed");
        assert_eq!(v6_locality, "local");

        let (code, _) =
            validate_endpoint("http://192.168.1.42:11434", false).expect_err("remote blocked");
        assert_eq!(code, "remote_endpoint_not_allowed");

        let (_, remote_locality) =
            validate_endpoint("https://ollama.example.com", true).expect("remote allowed");
        assert_eq!(remote_locality, "remote");

        let (invalid_code, _) =
            validate_endpoint("ftp://127.0.0.1:11434", false).expect_err("non-http rejected");
        assert_eq!(invalid_code, "invalid_endpoint");

        let (empty_code, _) = validate_endpoint("   ", false).expect_err("empty rejected");
        assert_eq!(empty_code, "invalid_endpoint");
    }

    #[test]
    fn model_name_matching_handles_case_and_latest_tag() {
        assert!(matches_model_name("ministral-3:8b", "ministral-3:8b"));
        assert!(matches_model_name("  Ministral-3:8B ", "ministral-3:8b"));
        assert!(matches_model_name("llama3:latest", "llama3"));
        assert!(matches_model_name("LLAMA3:LATEST", "llama3"));
        assert!(!matches_model_name("llama3:8b", "llama3"));
        assert!(!matches_model_name("llama3:latest", "llama3:8b"));
    }

    #[test]
    fn append_api_path_preserves_optional_base_prefix() {
        let bare = Url::parse("http://127.0.0.1:11434").unwrap();
        assert_eq!(
            append_api_path(&bare, &["api", "chat"]),
            "http://127.0.0.1:11434/api/chat"
        );

        let trailing = Url::parse("http://127.0.0.1:11434/").unwrap();
        assert_eq!(
            append_api_path(&trailing, &["api", "tags"]),
            "http://127.0.0.1:11434/api/tags"
        );

        let prefixed = Url::parse("https://proxy.example.com/ollama").unwrap();
        assert_eq!(
            append_api_path(&prefixed, &["api", "chat"]),
            "https://proxy.example.com/ollama/api/chat"
        );
    }

    #[test]
    fn format_transport_error_classifies_timeouts_and_network_errors() {
        assert_eq!(
            format_transport_error(&HostError("host call timed out".to_owned())),
            "timeout: host call timed out"
        );
        assert_eq!(
            format_transport_error(&HostError("NSURLErrorTimedOut (timeout)".to_owned())),
            "timeout: NSURLErrorTimedOut (timeout)"
        );
        assert_eq!(
            format_transport_error(&HostError("connection refused".to_owned())),
            "network_error: connection refused"
        );
    }

    #[tokio::test]
    async fn complete_serializes_ollama_chat_payload_and_parses_reply() {
        let mut harness = TestHarness::with_json_config(
            "ollama",
            json!({
                "url": "http://127.0.0.1:11434",
                "model": "ministral-3:8b",
                "allow_remote": false,
                "keep_alive": "30m",
                "context_window": 2048,
                "timeout_ms": 4000
            }),
        );
        let call = harness.call_ctx();
        let req_payload = serde_json::to_vec(&json!({
            "messages": [
                { "role": "system", "content": "Clean text." },
                { "role": "user", "content": "<transcript>\neuh bonjour\n</transcript>" }
            ],
            "max_tokens": 128
        }))
        .unwrap();

        let task = tokio::spawn(async move {
            OllamaPlugin
                .on_service_call(call, service_params("llm.v1", "complete", req_payload))
                .await
        });

        let (id, method, raw_params) = harness.next_host_call().await.expect("host.fetch");
        assert_eq!(method, MethodTag::HostFetch);
        let fetch = HostFetchParams::decode_binary(&raw_params).unwrap();
        assert_eq!(fetch.url, "http://127.0.0.1:11434/api/chat");
        assert_eq!(fetch.method.as_deref(), Some("POST"));
        assert_eq!(fetch.content_type.as_deref(), Some("application/json"));
        assert_eq!(fetch.timeout_ms, Some(4_000));

        let body: Value = serde_json::from_slice(fetch.body.as_deref().unwrap()).unwrap();
        assert_eq!(body["model"], "ministral-3:8b");
        assert_eq!(body["stream"], false);
        assert_eq!(body["keep_alive"], "30m");
        assert_eq!(body["options"]["num_ctx"], 2_048);
        assert_eq!(body["options"]["temperature"], 0.1);
        assert_eq!(body["options"]["top_p"], 0.9);
        assert_eq!(body["options"]["repeat_penalty"], 1.0);
        assert_eq!(body["options"]["num_predict"], 128);
        assert_eq!(body["messages"].as_array().unwrap().len(), 2);

        harness.reply_host_ok(
            id,
            &HostFetchReply {
                status: 200,
                body: br#"{"message":{"role":"assistant","content":"Bonjour."}}"#.to_vec(),
                content_type: Some("application/json".to_owned()),
            },
        );

        let reply = task.await.unwrap().expect("handled").expect("ok");
        let parsed: CompleteResponse = serde_json::from_slice(&reply.payload).unwrap();
        assert_eq!(parsed.text, "Bonjour.");
        assert_eq!(parsed.model, "ministral-3:8b");
        assert_eq!(parsed.locality, "local");
        assert!(parsed.latency_ms >= 0.0);
    }

    #[tokio::test]
    async fn complete_rejects_remote_endpoint_without_issuing_fetch() {
        let mut harness = TestHarness::with_json_config(
            "ollama",
            json!({
                "url": "https://remote.example.com",
                "allow_remote": false
            }),
        );
        let req_payload = serde_json::to_vec(&json!({
            "messages": [{ "role": "user", "content": "hi" }]
        }))
        .unwrap();

        let outcome = OllamaPlugin
            .on_service_call(
                harness.call_ctx(),
                service_params("ollama/llm.v1", "complete", req_payload),
            )
            .await
            .expect("handled");
        let err = outcome.expect_err("must reject remote");
        assert!(
            err.starts_with("remote_endpoint_not_allowed:"),
            "unexpected error: {err}"
        );
        assert!(harness.drain().is_empty(), "must not issue host.fetch");
    }

    #[tokio::test]
    async fn complete_reports_timeout_http_status_and_invalid_json_prefixes() {
        // 1. Timeout
        {
            let mut harness = TestHarness::new("ollama");
            let call = harness.call_ctx();
            let payload = serde_json::to_vec(&json!({
                "messages": [{ "role": "user", "content": "hi" }],
                "timeout_ms": 999_999
            }))
            .unwrap();
            let task = tokio::spawn(async move {
                OllamaPlugin
                    .on_service_call(call, service_params("llm.v1", "complete", payload))
                    .await
            });
            let (id, _, raw_params) = harness.next_host_call().await.unwrap();
            let fetch = HostFetchParams::decode_binary(&raw_params).unwrap();
            assert_eq!(fetch.timeout_ms, Some(MAX_TIMEOUT_MS));
            harness.reply_host_err(id, "The request timed out.");
            let err = task.await.unwrap().unwrap().unwrap_err();
            assert!(err.starts_with("timeout:"), "got: {err}");
        }

        // 2. Non-200 HTTP status
        {
            let mut harness = TestHarness::new("ollama");
            let call = harness.call_ctx();
            let payload = serde_json::to_vec(&json!({
                "messages": [{ "role": "user", "content": "hi" }]
            }))
            .unwrap();
            let task = tokio::spawn(async move {
                OllamaPlugin
                    .on_service_call(call, service_params("llm.v1", "complete", payload))
                    .await
            });
            let (id, _, _) = harness.next_host_call().await.unwrap();
            harness.reply_host_ok(
                id,
                &HostFetchReply {
                    status: 503,
                    body: Vec::new(),
                    content_type: None,
                },
            );
            let err = task.await.unwrap().unwrap().unwrap_err();
            assert!(err.starts_with("http_status_503:"), "got: {err}");
        }

        // 3. Invalid JSON response
        {
            let mut harness = TestHarness::new("ollama");
            let call = harness.call_ctx();
            let payload = serde_json::to_vec(&json!({
                "messages": [{ "role": "user", "content": "hi" }]
            }))
            .unwrap();
            let task = tokio::spawn(async move {
                OllamaPlugin
                    .on_service_call(call, service_params("llm.v1", "complete", payload))
                    .await
            });
            let (id, _, _) = harness.next_host_call().await.unwrap();
            harness.reply_host_ok(
                id,
                &HostFetchReply {
                    status: 200,
                    body: b"not-json".to_vec(),
                    content_type: None,
                },
            );
            let err = task.await.unwrap().unwrap().unwrap_err();
            assert!(err.starts_with("invalid_json:"), "got: {err}");
        }
    }

    #[tokio::test]
    async fn prewarm_posts_empty_messages_with_minimum_five_second_timeout() {
        let mut harness = TestHarness::with_json_config(
            "ollama",
            json!({
                "model": "qwen2.5:7b",
                "keep_alive": "15m",
                "context_window": 4096,
                "timeout_ms": 1500
            }),
        );
        let call = harness.call_ctx();
        let task = tokio::spawn(async move {
            OllamaPlugin
                .on_service_call(call, service_params("llm.v1", "prewarm", b"{}".to_vec()))
                .await
        });

        let (id, method, raw_params) = harness.next_host_call().await.unwrap();
        assert_eq!(method, MethodTag::HostFetch);
        let fetch = HostFetchParams::decode_binary(&raw_params).unwrap();
        assert_eq!(fetch.url, "http://127.0.0.1:11434/api/chat");
        assert_eq!(fetch.method.as_deref(), Some("POST"));
        assert_eq!(fetch.timeout_ms, Some(5_000));

        let body: Value = serde_json::from_slice(fetch.body.as_deref().unwrap()).unwrap();
        assert_eq!(
            body,
            json!({
                "model": "qwen2.5:7b",
                "messages": [],
                "keep_alive": "15m",
                "options": { "num_ctx": 4096 }
            })
        );

        harness.reply_host_ok(
            id,
            &HostFetchReply {
                status: 200,
                body: b"{}".to_vec(),
                content_type: Some("application/json".to_owned()),
            },
        );
        let reply = task.await.unwrap().unwrap().unwrap();
        let parsed: Value = serde_json::from_slice(&reply.payload).unwrap();
        assert_eq!(parsed, json!({ "ok": true }));
    }

    #[tokio::test]
    async fn status_and_doctor_check_report_reachable_missing_model_and_unreachable() {
        // 1. Reachable and model available
        {
            let mut harness = TestHarness::with_json_config(
                "ollama",
                json!({ "model": "llama3", "timeout_ms": 10000 }),
            );
            let call = harness.call_ctx();
            let task = tokio::spawn(async move {
                OllamaPlugin
                    .on_service_call(call, service_params("llm.v1", "status", Vec::new()))
                    .await
            });
            let (id, _, raw_params) = harness.next_host_call().await.unwrap();
            let fetch = HostFetchParams::decode_binary(&raw_params).unwrap();
            assert_eq!(fetch.url, "http://127.0.0.1:11434/api/tags");
            assert_eq!(fetch.method, None);
            assert_eq!(fetch.timeout_ms, Some(3_000));
            harness.reply_host_ok(
                id,
                &HostFetchReply {
                    status: 200,
                    body: br#"{"models":[{"name":"llama3:latest"}]}"#.to_vec(),
                    content_type: Some("application/json".to_owned()),
                },
            );
            let reply = task.await.unwrap().unwrap().unwrap();
            let status: StatusResponse = serde_json::from_slice(&reply.payload).unwrap();
            assert!(status.reachable);
            assert!(status.model_available);
            assert_eq!(status.locality, "local");
            assert_eq!(status.detail, None);
        }

        // 2. Reachable without model -> doctor warns
        {
            let mut harness =
                TestHarness::with_json_config("ollama", json!({ "model": "missing:7b" }));
            let call = harness.call_ctx();
            let task = tokio::spawn(async move { OllamaPlugin.doctor_check(call).await });
            let (id, _, _) = harness.next_host_call().await.unwrap();
            harness.reply_host_ok(
                id,
                &HostFetchReply {
                    status: 200,
                    body: br#"{"models":[{"name":"ministral-3:8b"}]}"#.to_vec(),
                    content_type: Some("application/json".to_owned()),
                },
            );
            let doctor = task.await.unwrap();
            assert_eq!(doctor.status, DoctorStatus::Warn);
            assert_eq!(doctor.checks.len(), 2);
            assert_eq!(doctor.checks[0].status, DoctorStatus::Ok);
            assert_eq!(doctor.checks[1].status, DoctorStatus::Warn);
        }

        // 3. Unreachable -> status returns Ok(reachable: false), doctor returns Warn
        {
            let mut harness = TestHarness::new("ollama");
            let call = harness.call_ctx();
            let task = tokio::spawn(async move {
                OllamaPlugin
                    .on_service_call(call, service_params("llm.v1", "status", Vec::new()))
                    .await
            });
            let (id, _, _) = harness.next_host_call().await.unwrap();
            harness.reply_host_err(id, "Could not connect to the server.");
            let reply = task
                .await
                .unwrap()
                .unwrap()
                .expect("status never RPC-errors");
            let status: StatusResponse = serde_json::from_slice(&reply.payload).unwrap();
            assert!(!status.reachable);
            assert!(!status.model_available);
            assert!(status.detail.unwrap().contains("Could not connect"));
        }
    }

    #[tokio::test]
    async fn unrelated_service_returns_none() {
        let harness = TestHarness::new("ollama");
        let outcome = OllamaPlugin
            .on_service_call(
                harness.call_ctx(),
                service_params("other.v1", "complete", Vec::new()),
            )
            .await;
        assert!(outcome.is_none());
    }
}
