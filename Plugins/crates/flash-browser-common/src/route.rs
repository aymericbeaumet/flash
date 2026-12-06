//! `<scheme>://tab?pid=<pid>&url=<url>` — or `&title=<title>` for a tab
//! that exposes no URL — is the durable location every tab row carries
//! (`navigation_url`) and every tab pick returns. Movement history restores
//! it through `perform {kind: "navigate"}`, dispatched by each browser
//! plugin's manifest `navigation` scheme (`flash-chromium`, `flash-firefox`,
//! `flash-safari`). The URL identity survives title changes; the pid scopes
//! it to one browser process, so a restarted browser's stale routes fail
//! instead of landing in another edition.

/// What identifies the tab inside its browser.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum TabTarget {
    Url(String),
    Title(String),
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct TabRoute {
    pub pid: i32,
    pub target: TabTarget,
}

impl TabRoute {
    /// The route for a tab: its URL when known, else its title. `None`
    /// without either, or without a real pid.
    pub fn new(pid: i32, url: &str, title: &str) -> Option<Self> {
        if pid <= 0 {
            return None;
        }
        let target = if !url.is_empty() {
            TabTarget::Url(url.to_string())
        } else if !title.is_empty() {
            TabTarget::Title(title.to_string())
        } else {
            return None;
        };
        Some(Self { pid, target })
    }

    /// Every byte outside RFC 3986's unreserved set is percent-encoded, so
    /// the host's URL parser round-trips the route unchanged.
    pub fn to_url(&self, scheme: &str) -> String {
        let (key, value) = match &self.target {
            TabTarget::Url(url) => ("url", url),
            TabTarget::Title(title) => ("title", title),
        };
        format!(
            "{scheme}://tab?pid={}&{key}={}",
            self.pid,
            percent_encode(value)
        )
    }

    /// Strict inverse of [`to_url`](Self::to_url): matching `scheme`, a
    /// positive pid, and exactly one non-empty `url` or `title`. Unknown or
    /// repeated keys reject the route.
    pub fn parse(scheme: &str, raw: &str) -> Option<Self> {
        if scheme.is_empty() {
            return None;
        }
        let query = raw.strip_prefix(scheme)?.strip_prefix("://tab?")?;
        let mut pid = None;
        let mut target = None;
        for pair in query.split('&') {
            let (key, value) = pair.split_once('=')?;
            let value = percent_decode(value)?;
            match key {
                "pid" if pid.is_none() => pid = Some(value.parse::<i32>().ok()?),
                "url" if target.is_none() && !value.is_empty() => {
                    target = Some(TabTarget::Url(value))
                }
                "title" if target.is_none() && !value.is_empty() => {
                    target = Some(TabTarget::Title(value))
                }
                _ => return None,
            }
        }
        Some(Self {
            pid: pid.filter(|pid| *pid > 0)?,
            target: target?,
        })
    }
}

fn percent_encode(raw: &str) -> String {
    let mut out = String::with_capacity(raw.len());
    for byte in raw.bytes() {
        match byte {
            b'A'..=b'Z' | b'a'..=b'z' | b'0'..=b'9' | b'-' | b'.' | b'_' | b'~' => {
                out.push(byte as char)
            }
            _ => out.push_str(&format!("%{byte:02X}")),
        }
    }
    out
}

/// `None` for a malformed escape or a decoding that is not UTF-8.
fn percent_decode(raw: &str) -> Option<String> {
    let bytes = raw.as_bytes();
    let mut out = Vec::with_capacity(bytes.len());
    let mut i = 0;
    while i < bytes.len() {
        if bytes[i] == b'%' {
            let hex = std::str::from_utf8(bytes.get(i + 1..i + 3)?).ok()?;
            out.push(u8::from_str_radix(hex, 16).ok()?);
            i += 3;
        } else {
            out.push(bytes[i]);
            i += 1;
        }
    }
    String::from_utf8(out).ok()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn url_routes_round_trip_and_ignore_title_changes() {
        let url = "https://example.com/a b?q=1&r=é#frag";
        let route = TabRoute::new(99, url, "Page").unwrap();
        for scheme in ["flash-chromium", "flash-firefox", "flash-safari"] {
            let raw = route.to_url(scheme);
            let expected_prefix = format!("{scheme}://tab?pid=99&url=https%3A%2F%2Fexample.com");
            assert!(raw.starts_with(&expected_prefix), "{raw}");
            assert_eq!(TabRoute::parse(scheme, &raw), Some(route.clone()));
            assert_eq!(
                raw,
                TabRoute::new(99, url, "Page (1)").unwrap().to_url(scheme)
            );
        }
    }

    #[test]
    fn title_routes_cover_tabs_without_urls() {
        let route = TabRoute::new(7, "", "Inbox — Mail").unwrap();
        assert_eq!(route.target, TabTarget::Title("Inbox — Mail".into()));
        assert_eq!(
            TabRoute::parse("flash-safari", &route.to_url("flash-safari")),
            Some(route)
        );
        assert_eq!(TabRoute::new(7, "", ""), None);
        assert_eq!(TabRoute::new(0, "https://example.com/", ""), None);
    }

    #[test]
    fn parse_rejects_anything_but_one_pid_and_one_identity() {
        for raw in [
            "flash-chromium://tab?pid=0&url=https%3A%2F%2Fexample.com",
            "flash-chromium://tab?pid=-4&title=Same",
            "flash-chromium://tab?pid=99",
            "flash-chromium://tab?pid=99&title=",
            "flash-chromium://tab?pid=99&url=https%3A%2F%2Fexample.com&title=Same",
            "flash-chromium://tab?pid=99&pid=98&title=Same",
            "flash-chromium://tab?pid=99&id=11",
            "flash-chromium://tab?pid=99&title=%E9",
            "flash-chromium://tab?pid=99&title=%4",
            "flash-chromium://window?pid=99&title=Same",
            "flash-firefox://tab?pid=99&title=Same",
            "flash-safari://tab?pid=99&title=Same",
        ] {
            assert_eq!(TabRoute::parse("flash-chromium", raw), None, "{raw}");
        }
        assert_eq!(
            TabRoute::parse("", "://tab?pid=99&title=Same"),
            None,
            "empty scheme rejected"
        );
    }
}
