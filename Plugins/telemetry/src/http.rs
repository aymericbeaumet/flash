//! HTTP/1.1 framing, loopback & browser security checks, OTLP/HTTP request
//! dispatch, and bounded async TCP listener for `127.0.0.1`.

use std::collections::BTreeMap;
use std::net::SocketAddr;
use std::sync::{Arc, Mutex};
use std::time::Duration;

use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::net::{TcpListener, TcpStream};
use tokio::sync::{Semaphore, watch};

use crate::codec::{CodecError, TelemetrySignal, decode, status_body, success_body};
use crate::gunzip::{GunzipError, gunzip};
use crate::store::TelemetryStore;

/// Largest body as sent, compressed or not (4 MiB).
pub const MAX_BODY_BYTES: usize = 4 * 1024 * 1024;
/// Largest body once inflated (16 MiB).
pub const MAX_DECODED_BYTES: usize = 16 * 1024 * 1024;
/// Largest request header section (16 KiB).
pub const MAX_HEADER_BYTES: usize = 16 * 1024;
/// Maximum concurrent decode/ingest requests; excess returns 503.
pub const MAX_IN_FLIGHT: usize = 8;
/// Maximum simultaneous TCP connections; excess is closed immediately.
pub const MAX_CONNECTIONS: usize = 32;
/// Total per-connection timeout to send a full HTTP request.
pub const REQUEST_TIMEOUT: Duration = Duration::from_secs(30);
/// `User-Agent` prefix of Flash's own OTLP exporter (refused to prevent loops).
pub const EXPORTER_USER_AGENT_PREFIX: &str = "flash-telemetry/";

const MAX_WIRE_BUFFER_BYTES: usize = MAX_BODY_BYTES + MAX_HEADER_BYTES + 64 * 1024;

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct OtlpHttpRequest {
    pub method: String,
    /// Path without query string.
    pub path: String,
    /// Lowercased header names; repeated headers joined with `,`.
    pub headers: BTreeMap<String, String>,
    pub body: Vec<u8>,
}

impl OtlpHttpRequest {
    pub fn header(&self, name: &str) -> Option<&str> {
        self.headers.get(name).map(String::as_str)
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct OtlpHttpResponse {
    pub status: u16,
    pub content_type: &'static str,
    pub body: Vec<u8>,
    pub headers: Vec<(String, String)>,
    pub status_message: String,
}

impl OtlpHttpResponse {
    pub fn ok(body: Vec<u8>) -> Self {
        Self {
            status: 200,
            content_type: "application/json",
            body,
            headers: Vec::new(),
            status_message: String::new(),
        }
    }

    pub fn error(status: u16, message: impl Into<String>) -> Self {
        let message = message.into();
        let code: i32 = match status {
            400 => 3,  // INVALID_ARGUMENT
            401 => 16, // UNAUTHENTICATED
            403 => 7,  // PERMISSION_DENIED
            404 => 5,  // NOT_FOUND
            413 => 8,  // RESOURCE_EXHAUSTED
            503 => 14, // UNAVAILABLE
            _ => 2,    // UNKNOWN
        };
        Self {
            status,
            content_type: "application/json",
            body: status_body(code, &message),
            headers: Vec::new(),
            status_message: message,
        }
    }

    pub fn reason(status: u16) -> &'static str {
        match status {
            200 => "OK",
            400 => "Bad Request",
            401 => "Unauthorized",
            403 => "Forbidden",
            404 => "Not Found",
            405 => "Method Not Allowed",
            413 => "Payload Too Large",
            415 => "Unsupported Media Type",
            503 => "Service Unavailable",
            _ => "Error",
        }
    }

    pub fn serialized(&self) -> Vec<u8> {
        let mut head = format!(
            "HTTP/1.1 {} {}\r\nContent-Type: {}\r\nContent-Length: {}\r\nCache-Control: no-store\r\nX-Content-Type-Options: nosniff\r\nConnection: close",
            self.status,
            Self::reason(self.status),
            self.content_type,
            self.body.len(),
        );
        for (k, v) in &self.headers {
            head.push_str("\r\n");
            head.push_str(k);
            head.push_str(": ");
            head.push_str(v);
        }
        head.push_str("\r\n\r\n");
        let mut out = head.into_bytes();
        out.extend_from_slice(&self.body);
        out
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Assembly {
    Incomplete { expects_continue: bool },
    TooLarge,
    Malformed(String),
    Ready(OtlpHttpRequest),
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Dechunked {
    Complete(Vec<u8>),
    Incomplete,
    TooLarge,
    Malformed,
}

fn find_subslice(haystack: &[u8], needle: &[u8]) -> Option<usize> {
    if needle.is_empty() {
        return Some(0);
    }
    haystack.windows(needle.len()).position(|w| w == needle)
}

fn trim_http_ws(s: &str) -> &str {
    s.trim_matches(|c: char| c == ' ' || c == '\t' || c.is_whitespace())
}

pub fn assemble(data: &[u8], max_body: usize) -> Assembly {
    let Some(header_end) = find_subslice(data, b"\r\n\r\n") else {
        return if data.len() > MAX_HEADER_BYTES {
            Assembly::TooLarge
        } else {
            Assembly::Incomplete {
                expects_continue: false,
            }
        };
    };
    if header_end > MAX_HEADER_BYTES {
        return Assembly::TooLarge;
    }
    let Ok(text) = std::str::from_utf8(&data[..header_end]) else {
        return Assembly::Malformed("headers are not UTF-8".to_owned());
    };
    let mut lines = text.split("\r\n");
    let first_line = lines.next().unwrap_or("");
    let request_line: Vec<&str> = first_line.split(' ').collect();
    if request_line.len() != 3
        || !request_line[2].starts_with("HTTP/1.")
        || request_line[0].is_empty()
    {
        return Assembly::Malformed("malformed request line".to_owned());
    }

    let mut headers = BTreeMap::<String, String>::new();
    for line in lines {
        let Some(first_ch) = line.chars().next() else {
            return Assembly::Malformed("malformed header line".to_owned());
        };
        if first_ch.is_whitespace() {
            return Assembly::Malformed("malformed header line".to_owned());
        }
        let Some(colon) = line.find(':') else {
            return Assembly::Malformed("malformed header line".to_owned());
        };
        let name = line[..colon].to_ascii_lowercase();
        let value = trim_http_ws(&line[colon + 1..]).to_owned();
        headers
            .entry(name)
            .and_modify(|existing| {
                existing.push(',');
                existing.push_str(&value);
            })
            .or_insert(value);
    }

    let target = request_line[1];
    let path = target.split_once('?').map_or(target, |(p, _)| p).to_owned();
    let mut request = OtlpHttpRequest {
        method: request_line[0].to_owned(),
        path,
        headers,
        body: Vec::new(),
    };
    let expects_continue = request
        .header("expect")
        .is_some_and(|v| v.eq_ignore_ascii_case("100-continue"));
    let body = &data[header_end + 4..];

    if let Some(encoding) = request.header("transfer-encoding").map(str::to_owned) {
        if request.headers.contains_key("content-length") {
            return Assembly::Malformed("Content-Length and Transfer-Encoding together".to_owned());
        }
        if !encoding.eq_ignore_ascii_case("chunked") {
            return Assembly::Malformed("unsupported Transfer-Encoding".to_owned());
        }
        return match dechunk(body, max_body) {
            Dechunked::Complete(decoded) => {
                request.body = decoded;
                Assembly::Ready(request)
            }
            Dechunked::Incomplete => Assembly::Incomplete {
                expects_continue: expects_continue && body.is_empty(),
            },
            Dechunked::TooLarge => Assembly::TooLarge,
            Dechunked::Malformed => Assembly::Malformed("malformed chunked body".to_owned()),
        };
    }

    let Some(raw) = request.header("content-length") else {
        return Assembly::Ready(request);
    };
    if raw.is_empty() || raw.len() > 12 || !raw.bytes().all(|b| b.is_ascii_digit()) {
        return Assembly::Malformed("malformed Content-Length".to_owned());
    }
    let Ok(length) = raw.parse::<usize>() else {
        return Assembly::Malformed("malformed Content-Length".to_owned());
    };
    if length > max_body {
        return Assembly::TooLarge;
    }
    if body.len() < length {
        return Assembly::Incomplete {
            expects_continue: expects_continue && body.is_empty(),
        };
    }
    request.body = body[..length].to_vec();
    Assembly::Ready(request)
}

pub fn dechunk(data: &[u8], max_body: usize) -> Dechunked {
    let mut output = Vec::new();
    let mut index = 0usize;
    loop {
        let Some(rel_end) = find_subslice(&data[index..], b"\r\n") else {
            return Dechunked::Incomplete;
        };
        let line_bytes = &data[index..index + rel_end];
        if !line_bytes.is_ascii() {
            return Dechunked::Malformed;
        }
        let Ok(line) = std::str::from_utf8(line_bytes) else {
            return Dechunked::Malformed;
        };
        let size_part = line.split_once(';').map_or(line, |(s, _)| s);
        let size_text = trim_http_ws(size_part);
        if size_text.is_empty() || size_text.len() > 8 {
            return Dechunked::Malformed;
        }
        let Ok(size) = usize::from_str_radix(size_text, 16) else {
            return Dechunked::Malformed;
        };
        index += rel_end + 2;
        if size == 0 {
            let mut cursor = index;
            loop {
                let Some(trailer_rel) = find_subslice(&data[cursor..], b"\r\n") else {
                    return Dechunked::Incomplete;
                };
                if trailer_rel == 0 {
                    return Dechunked::Complete(output);
                }
                cursor += trailer_rel + 2;
            }
        }
        if output.len().checked_add(size).is_none_or(|n| n > max_body) {
            return Dechunked::TooLarge;
        }
        if data.len() - index < size + 2 {
            return Dechunked::Incomplete;
        }
        output.extend_from_slice(&data[index..index + size]);
        if &data[index + size..index + size + 2] != b"\r\n" {
            return Dechunked::Malformed;
        }
        index += size + 2;
    }
}

pub fn host_is_loopback(host: Option<&str>, port: Option<u16>) -> bool {
    let (Some(raw), Some(port)) = (host, port) else {
        return false;
    };
    let value = trim_http_ws(raw).to_ascii_lowercase();
    ["127.0.0.1", "localhost"]
        .iter()
        .any(|name| value == format!("{name}:{port}") || (port == 80 && value == *name))
}

pub fn is_same_origin(origin: &str, port: Option<u16>) -> bool {
    let Some(port) = port else {
        return false;
    };
    let value = trim_http_ws(origin).to_ascii_lowercase();
    ["127.0.0.1", "localhost"]
        .iter()
        .any(|name| value == format!("http://{name}:{port}"))
}

pub fn constant_time_eq(candidate: &str, expected: &str) -> bool {
    let lhs = candidate.as_bytes();
    let rhs = expected.as_bytes();
    if lhs.len() != rhs.len() || rhs.is_empty() {
        return false;
    }
    let mut diff: u8 = 0;
    for (&a, &b) in lhs.iter().zip(rhs.iter()) {
        diff |= a ^ b;
    }
    diff == 0
}

pub struct RespondOutcome {
    pub response: OtlpHttpResponse,
    pub ingested: bool,
    pub touched_observed: bool,
}

/// Pure request evaluation against `store` without socket I/O.
pub fn respond(
    request: &OtlpHttpRequest,
    port: Option<u16>,
    store: &Mutex<TelemetryStore>,
    token: &str,
) -> RespondOutcome {
    let refused = |response: OtlpHttpResponse| RespondOutcome {
        response,
        ingested: false,
        touched_observed: false,
    };

    if !host_is_loopback(request.header("host"), port) {
        return refused(OtlpHttpResponse::error(
            403,
            "the Host header must name this loopback receiver",
        ));
    }
    if let Some(origin) = request.header("origin")
        && !is_same_origin(origin, port)
    {
        return refused(OtlpHttpResponse::error(
            403,
            "cross-origin requests are refused",
        ));
    }
    if let Some(site) = request.header("sec-fetch-site") {
        let lower = site.to_ascii_lowercase();
        if lower != "same-origin" && lower != "none" {
            return refused(OtlpHttpResponse::error(
                403,
                "cross-site requests are refused",
            ));
        }
    }
    if !token.is_empty() {
        let presented = request.header("authorization").and_then(|value| {
            let prefix = value.get(..7)?;
            if prefix.eq_ignore_ascii_case("bearer ") {
                Some(trim_http_ws(&value[7..]))
            } else {
                None
            }
        });
        if !presented.is_some_and(|p| constant_time_eq(p, token)) {
            let mut resp = OtlpHttpResponse::error(
                401,
                "this receiver requires Authorization: Bearer <token>",
            );
            resp.headers
                .push(("WWW-Authenticate".to_owned(), "Bearer".to_owned()));
            return refused(resp);
        }
    }
    let Some(signal) = TelemetrySignal::from_path(&request.path) else {
        return refused(OtlpHttpResponse::error(
            404,
            "no such endpoint; use /v1/metrics, /v1/logs or /v1/traces",
        ));
    };
    if request.method != "POST" {
        let mut resp = OtlpHttpResponse::error(405, "use POST");
        resp.headers.push(("Allow".to_owned(), "POST".to_owned()));
        return refused(resp);
    }
    if request
        .header("user-agent")
        .is_some_and(|ua| ua.starts_with(EXPORTER_USER_AGENT_PREFIX))
    {
        return refused(OtlpHttpResponse::error(
            403,
            "Flash does not receive its own telemetry",
        ));
    }

    let media = request.header("content-type").map(|ct| {
        let first = ct.split_once(';').map_or(ct, |(m, _)| m);
        trim_http_ws(first).to_ascii_lowercase()
    });
    if media.as_deref() != Some("application/json") {
        let message = if media.as_deref() == Some("application/x-protobuf") {
            "application/x-protobuf is not supported; Content-Type must be application/json"
        } else {
            "Content-Type must be application/json"
        };
        return refused(OtlpHttpResponse::error(415, message));
    }

    let inflated;
    let body_slice: &[u8] = match request
        .header("content-encoding")
        .map(str::to_ascii_lowercase)
        .as_deref()
    {
        None | Some("") | Some("identity") => &request.body,
        Some("gzip") => match gunzip(&request.body, MAX_DECODED_BYTES) {
            Ok(bytes) => {
                inflated = bytes;
                &inflated
            }
            Err(GunzipError::TooLarge) => {
                return refused(OtlpHttpResponse::error(413, "decompressed body too large"));
            }
            Err(GunzipError::Malformed(_)) => {
                return refused(OtlpHttpResponse::error(400, "invalid gzip body"));
            }
        },
        Some(_) => {
            return refused(OtlpHttpResponse::error(
                415,
                "Content-Encoding must be gzip or identity",
            ));
        }
    };

    let export = match decode(body_slice, signal) {
        Ok(export) => export,
        Err(CodecError::Malformed(reason)) => {
            return refused(OtlpHttpResponse::error(400, reason));
        }
    };

    let outcome = store
        .lock()
        .unwrap_or_else(|e| e.into_inner())
        .ingest(&export);
    let body = success_body(signal, outcome.result.rejected, &outcome.result.message);
    RespondOutcome {
        response: OtlpHttpResponse::ok(body),
        ingested: true,
        touched_observed: outcome.touched_observed,
    }
}

/// Callback hooks invoked by the live loopback HTTP listener after handling a
/// request.
pub trait ReceiverSink: Send + Sync + 'static {
    fn current_token(&self) -> String;
    fn store(&self) -> Arc<Mutex<TelemetryStore>>;
    fn on_refused(&self, status: u16, message: &str);
    fn on_ingested(&self, touched_observed: bool);
}

/// Running loopback TCP listener handle.
pub struct RunningListener {
    pub bound_port: u16,
    shutdown_tx: watch::Sender<bool>,
    accept_task: tokio::task::JoinHandle<()>,
}

impl RunningListener {
    pub async fn bind_and_spawn(port: u16, sink: Arc<dyn ReceiverSink>) -> std::io::Result<Self> {
        let addr = SocketAddr::from(([127, 0, 0, 1], port));
        let listener = TcpListener::bind(addr).await?;
        let bound_port = listener.local_addr()?.port();
        let (shutdown_tx, mut shutdown_rx) = watch::channel(false);
        let conn_sem = Arc::new(Semaphore::new(MAX_CONNECTIONS));
        let in_flight_sem = Arc::new(Semaphore::new(MAX_IN_FLIGHT));

        let accept_task = tokio::spawn(async move {
            loop {
                let accepted = tokio::select! {
                    biased;
                    _ = shutdown_rx.changed() => {
                        if *shutdown_rx.borrow() {
                            break;
                        }
                        continue;
                    }
                    res = listener.accept() => res,
                };
                let (stream, peer) = match accepted {
                    Ok(pair) => pair,
                    Err(_) => continue,
                };
                if !peer.ip().is_loopback() {
                    drop(stream);
                    continue;
                }
                let Ok(conn_permit) = Arc::clone(&conn_sem).try_acquire_owned() else {
                    drop(stream);
                    continue;
                };
                let in_flight = Arc::clone(&in_flight_sem);
                let sink_clone = Arc::clone(&sink);
                let conn_shutdown = shutdown_rx.clone();
                tokio::spawn(async move {
                    let _conn_permit = conn_permit;
                    handle_connection(stream, bound_port, in_flight, sink_clone, conn_shutdown)
                        .await;
                });
            }
        });

        Ok(Self {
            bound_port,
            shutdown_tx,
            accept_task,
        })
    }

    pub async fn stop(self) {
        let _ = self.shutdown_tx.send(true);
        self.accept_task.abort();
        let _ = self.accept_task.await;
    }
}

async fn handle_connection(
    mut stream: TcpStream,
    bound_port: u16,
    in_flight_sem: Arc<Semaphore>,
    sink: Arc<dyn ReceiverSink>,
    mut shutdown_rx: watch::Receiver<bool>,
) {
    let mut buffer = Vec::new();
    let mut chunk = vec![0u8; 64 * 1024];
    let mut continued = false;

    let read_result = tokio::time::timeout(REQUEST_TIMEOUT, async {
        loop {
            let n = tokio::select! {
                biased;
                _ = shutdown_rx.changed() => {
                    if *shutdown_rx.borrow() {
                        return None;
                    }
                    continue;
                }
                read = stream.read(&mut chunk) => match read {
                    Ok(n) => n,
                    Err(_) => return None,
                },
            };
            if n > 0 {
                buffer.extend_from_slice(&chunk[..n]);
            }
            if buffer.len() > MAX_WIRE_BUFFER_BYTES {
                return Some(Err(OtlpHttpResponse::error(413, "request body too large")));
            }
            match assemble(&buffer, MAX_BODY_BYTES) {
                Assembly::Ready(req) => return Some(Ok(req)),
                Assembly::TooLarge => {
                    return Some(Err(OtlpHttpResponse::error(413, "request body too large")));
                }
                Assembly::Malformed(reason) => {
                    return Some(Err(OtlpHttpResponse::error(400, reason)));
                }
                Assembly::Incomplete { expects_continue } => {
                    if n == 0 {
                        return None;
                    }
                    if expects_continue && !continued {
                        continued = true;
                        let _ = stream.write_all(b"HTTP/1.1 100 Continue\r\n\r\n").await;
                        let _ = stream.flush().await;
                    }
                }
            }
        }
    })
    .await;

    let request = match read_result {
        Ok(Some(Ok(req))) => req,
        Ok(Some(Err(resp))) => {
            send_response(&mut stream, &resp, &*sink).await;
            return;
        }
        Ok(None) | Err(_) => return,
    };

    let Ok(in_flight_permit) = in_flight_sem.try_acquire_owned() else {
        let mut resp = OtlpHttpResponse::error(503, "too many requests in flight");
        resp.headers
            .push(("Retry-After".to_owned(), "1".to_owned()));
        send_response(&mut stream, &resp, &*sink).await;
        return;
    };

    let token = sink.current_token();
    let store = sink.store();
    let outcome = tokio::task::spawn_blocking(move || {
        let _permit = in_flight_permit;
        respond(&request, Some(bound_port), &store, &token)
    })
    .await;

    let Ok(outcome) = outcome else {
        return;
    };

    if outcome.ingested {
        sink.on_ingested(outcome.touched_observed);
    }
    send_response(&mut stream, &outcome.response, &*sink).await;
}

async fn send_response(
    stream: &mut TcpStream,
    response: &OtlpHttpResponse,
    sink: &dyn ReceiverSink,
) {
    if response.status >= 400 {
        sink.on_refused(response.status, &response.status_message);
    }
    let bytes = response.serialized();
    let _ = stream.write_all(&bytes).await;
    let _ = stream.shutdown().await;
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::gunzip::{gzip_stored, gzip_zeros_fixed};
    use crate::store::Limits;

    fn make_req(
        method: &str,
        path: &str,
        host: Option<&str>,
        content_type: Option<&str>,
        extra: &[(&str, &str)],
        body: Vec<u8>,
    ) -> OtlpHttpRequest {
        let mut headers = BTreeMap::new();
        if let Some(h) = host {
            headers.insert("host".to_owned(), h.to_owned());
        }
        if let Some(ct) = content_type {
            headers.insert("content-type".to_owned(), ct.to_owned());
        }
        for &(k, v) in extra {
            headers.insert(k.to_owned(), v.to_owned());
        }
        OtlpHttpRequest {
            method: method.to_owned(),
            path: path.to_owned(),
            headers,
            body,
        }
    }

    #[test]
    fn token_auth_is_checked_before_decode() {
        let store = Mutex::new(TelemetryStore::new(Limits::default()));
        let token = "s3cret-0123456789";

        let r1 = respond(
            &make_req(
                "POST",
                "/v1/metrics",
                Some("127.0.0.1:4318"),
                Some("application/json"),
                &[],
                b"{}".to_vec(),
            ),
            Some(4318),
            &store,
            token,
        );
        assert_eq!(r1.response.status, 401);
        assert_eq!(
            r1.response.headers,
            vec![("WWW-Authenticate".to_owned(), "Bearer".to_owned())]
        );

        let r2 = respond(
            &make_req(
                "POST",
                "/v1/metrics",
                Some("127.0.0.1:4318"),
                Some("application/json"),
                &[("authorization", "Bearer nope")],
                b"{}".to_vec(),
            ),
            Some(4318),
            &store,
            token,
        );
        assert_eq!(r2.response.status, 401);

        let r3 = respond(
            &make_req(
                "POST",
                "/v1/metrics",
                Some("127.0.0.1:4318"),
                Some("application/json"),
                &[("authorization", "Basic s3cret-0123456789")],
                b"{}".to_vec(),
            ),
            Some(4318),
            &store,
            token,
        );
        assert_eq!(r3.response.status, 401);
        assert!(
            store
                .lock()
                .unwrap()
                .counter_snapshot()
                .counters
                .requests
                .is_empty()
        );

        let ok = respond(
            &make_req(
                "POST",
                "/v1/metrics",
                Some("127.0.0.1:4318"),
                Some("application/json"),
                &[("authorization", "Bearer s3cret-0123456789")],
                b"{}".to_vec(),
            ),
            Some(4318),
            &store,
            token,
        );
        assert_eq!(ok.response.status, 200);
    }

    #[test]
    fn security_checks_methods_paths_content_types_and_gzip() {
        let store = Mutex::new(TelemetryStore::new(Limits::default()));

        // Host / Origin / Sec-Fetch-Site / User-Agent
        assert_eq!(
            respond(
                &make_req(
                    "POST",
                    "/v1/metrics",
                    Some("evil.example:4318"),
                    Some("application/json"),
                    &[],
                    b"{}".to_vec()
                ),
                Some(4318),
                &store,
                ""
            )
            .response
            .status,
            403
        );
        assert_eq!(
            respond(
                &make_req(
                    "POST",
                    "/v1/metrics",
                    None,
                    Some("application/json"),
                    &[],
                    b"{}".to_vec()
                ),
                Some(4318),
                &store,
                ""
            )
            .response
            .status,
            403
        );
        assert_eq!(
            respond(
                &make_req(
                    "POST",
                    "/v1/metrics",
                    Some("127.0.0.1:4318"),
                    Some("application/json"),
                    &[("origin", "https://evil.example")],
                    b"{}".to_vec()
                ),
                Some(4318),
                &store,
                ""
            )
            .response
            .status,
            403
        );
        assert_eq!(
            respond(
                &make_req(
                    "POST",
                    "/v1/metrics",
                    Some("127.0.0.1:4318"),
                    Some("application/json"),
                    &[("sec-fetch-site", "cross-site")],
                    b"{}".to_vec()
                ),
                Some(4318),
                &store,
                ""
            )
            .response
            .status,
            403
        );
        assert_eq!(
            respond(
                &make_req(
                    "POST",
                    "/v1/metrics",
                    Some("127.0.0.1:4318"),
                    Some("application/json"),
                    &[("user-agent", "flash-telemetry/1.2.0")],
                    b"{}".to_vec()
                ),
                Some(4318),
                &store,
                ""
            )
            .response
            .status,
            403
        );
        assert_eq!(
            respond(
                &make_req(
                    "POST",
                    "/v1/metrics",
                    Some("localhost:4318"),
                    Some("application/json; charset=utf-8"),
                    &[("origin", "http://localhost:4318")],
                    b"{}".to_vec()
                ),
                Some(4318),
                &store,
                ""
            )
            .response
            .status,
            200
        );

        // 404 & 405
        assert_eq!(
            respond(
                &make_req(
                    "POST",
                    "/v1/profiles",
                    Some("127.0.0.1:4318"),
                    Some("application/json"),
                    &[],
                    b"{}".to_vec()
                ),
                Some(4318),
                &store,
                ""
            )
            .response
            .status,
            404
        );
        let get = respond(
            &make_req(
                "GET",
                "/v1/metrics",
                Some("127.0.0.1:4318"),
                Some("application/json"),
                &[],
                Vec::new(),
            ),
            Some(4318),
            &store,
            "",
        )
        .response;
        assert_eq!(get.status, 405);
        assert_eq!(get.headers, vec![("Allow".to_owned(), "POST".to_owned())]);

        // 415 protobuf message
        let pb = respond(
            &make_req(
                "POST",
                "/v1/metrics",
                Some("127.0.0.1:4318"),
                Some("application/x-protobuf"),
                &[],
                Vec::new(),
            ),
            Some(4318),
            &store,
            "",
        )
        .response;
        assert_eq!(pb.status, 415);
        assert!(pb.status_message.contains("application/x-protobuf"));

        // gzip valid, malformed, unsupported encoding, and bomb -> 413
        let metrics = include_bytes!("../../../Tests/TelemetryFixtures/metrics.json");
        let gz = gzip_stored(metrics);
        let ok_gz = respond(
            &make_req(
                "POST",
                "/v1/metrics",
                Some("127.0.0.1:4318"),
                Some("application/json"),
                &[("content-encoding", "gzip")],
                gz,
            ),
            Some(4318),
            &store,
            "",
        );
        assert_eq!(ok_gz.response.status, 200);
        assert_eq!(
            respond(
                &make_req(
                    "POST",
                    "/v1/metrics",
                    Some("127.0.0.1:4318"),
                    Some("application/json"),
                    &[("content-encoding", "gzip")],
                    b"not gzip".to_vec()
                ),
                Some(4318),
                &store,
                ""
            )
            .response
            .status,
            400
        );
        assert_eq!(
            respond(
                &make_req(
                    "POST",
                    "/v1/metrics",
                    Some("127.0.0.1:4318"),
                    Some("application/json"),
                    &[("content-encoding", "br")],
                    b"{}".to_vec()
                ),
                Some(4318),
                &store,
                ""
            )
            .response
            .status,
            415
        );
        let bomb = gzip_zeros_fixed(MAX_DECODED_BYTES + 1);
        assert!(bomb.len() < MAX_BODY_BYTES);
        assert_eq!(
            respond(
                &make_req(
                    "POST",
                    "/v1/metrics",
                    Some("127.0.0.1:4318"),
                    Some("application/json"),
                    &[("content-encoding", "gzip")],
                    bomb
                ),
                Some(4318),
                &store,
                ""
            )
            .response
            .status,
            413
        );
    }

    #[test]
    fn http_framing_content_length_chunked_expect_and_abuses() {
        let head =
            b"POST /v1/logs?x=1 HTTP/1.1\r\nHost: 127.0.0.1:4318\r\nContent-Length: 5\r\n\r\n";
        let mut partial = head.to_vec();
        partial.extend_from_slice(b"abc");
        assert_eq!(
            assemble(&partial, 1024),
            Assembly::Incomplete {
                expects_continue: false
            }
        );

        let mut full = head.to_vec();
        full.extend_from_slice(b"abcdef");
        let Assembly::Ready(req) = assemble(&full, 1024) else {
            panic!("expected ready");
        };
        assert_eq!(req.method, "POST");
        assert_eq!(req.path, "/v1/logs");
        assert_eq!(req.body, b"abcde");

        // Chunked
        let chunked_head =
            b"POST /v1/metrics HTTP/1.1\r\nHost: h\r\nTransfer-Encoding: chunked\r\n\r\n";
        let mut chunked = chunked_head.to_vec();
        chunked.extend_from_slice(b"3;ext=1\r\nabc\r\nA\r\n0123456789\r\n0\r\nTrailer: x\r\n\r\n");
        let Assembly::Ready(req) = assemble(&chunked, 1024) else {
            panic!("expected ready");
        };
        assert_eq!(req.body, b"abc0123456789");

        // Expect: 100-continue
        let expect_req = b"POST /v1/metrics HTTP/1.1\r\nHost: h\r\nExpect: 100-continue\r\nContent-Length: 5\r\n\r\n";
        assert_eq!(
            assemble(expect_req, 1024),
            Assembly::Incomplete {
                expects_continue: true
            }
        );

        // Abuses
        assert_eq!(
            assemble(
                b"POST /v1/metrics HTTP/1.1\r\nContent-Length: 2000\r\n\r\n",
                1024
            ),
            Assembly::TooLarge
        );
        assert_eq!(
            assemble(b"POST /v1/metrics HTTP/1.1\r\nContent-Length: 5\r\nTransfer-Encoding: chunked\r\n\r\n", 1024),
            Assembly::Malformed("Content-Length and Transfer-Encoding together".into())
        );
        assert_eq!(
            assemble(
                b"POST /v1/metrics HTTP/1.1\r\nTransfer-Encoding: gzip\r\n\r\n",
                1024
            ),
            Assembly::Malformed("unsupported Transfer-Encoding".into())
        );
        assert_eq!(
            assemble(
                b"POST /v1/metrics HTTP/1.1\r\nContent-Length: -1\r\n\r\n",
                1024
            ),
            Assembly::Malformed("malformed Content-Length".into())
        );
        assert_eq!(
            assemble(
                b"POST /v1/metrics HTTP/1.1\r\nHost: a\r\n folded\r\n\r\n",
                1024
            ),
            Assembly::Malformed("malformed header line".into())
        );
        assert_eq!(
            assemble(b"GARBAGE\r\n\r\n", 1024),
            Assembly::Malformed("malformed request line".into())
        );
        assert_eq!(
            assemble(&vec![b'a'; MAX_HEADER_BYTES + 1], 10),
            Assembly::TooLarge
        );

        let err_wire =
            String::from_utf8(OtlpHttpResponse::error(413, "too large").serialized()).unwrap();
        assert!(err_wire.starts_with("HTTP/1.1 413 Payload Too Large\r\n"));
        assert!(err_wire.contains("Connection: close\r\n"));
        assert!(err_wire.ends_with(r#"{"code":8,"message":"too large"}"#));
    }
}
