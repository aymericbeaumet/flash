//! Link extraction from pane text: plain URL/path matches (including soft-wrapped
//! lines) and OSC 8 spans (with multi-row wrap deduplication).

use std::sync::OnceLock;

use regex::Regex;
use unicode_width::{UnicodeWidthChar, UnicodeWidthStr};

use crate::pane_capture;

#[derive(Debug, PartialEq, Eq)]
pub struct PaneLink {
    pub row: usize,
    pub col: usize,
    pub text: String,
    pub url: Option<String>,
}

fn is_box_drawing(c: char) -> bool {
    ('\u{2500}'..='\u{257f}').contains(&c)
}

fn is_path_start_boundary(c: char) -> bool {
    c.is_whitespace()
        || is_box_drawing(c)
        || matches!(
            c,
            '(' | '[' | '{' | '<' | '"' | '\'' | '`' | '=' | ':' | ',' | ';'
        )
}

fn link_pattern() -> &'static Regex {
    static RE: OnceLock<Regex> = OnceLock::new();
    RE.get_or_init(|| {
        // 1. Quoted shell-style paths (may contain spaces / Unicode, never box borders)
        // 2. Scheme URLs (http://, https://, ssh://, file://)
        // 3. mailto: addresses
        // 4. SCP-style git URLs (git@host:org/repo[.git])
        // 5. Localhost / IPv4 / IPv6 host:port with optional path/query/fragment
        // 6. $VAR / ${VAR} shell-style env-prefixed paths
        // 7. ~/ home-relative paths (including extensionless)
        // 8. ./ and ../ dot-relative paths (including extensionless)
        // 9. Absolute / paths (2+ segments extensionless, or 1+ segment with extension)
        // 10. Relative paths with extension (Sources/Foo/Bar.swift:42)
        // 11. Bare file.ext / domain.tld (final segment starts with letter, 2+ chars)
        // 12. Rust/compiler E#### error codes
        let pattern = concat!(
            r#""(?:/|~/|\./|\.\./|\$\w+/|\$\{\w+\}/)[^"\r\n\u{2500}-\u{257f}]+""#,
            r#"|'(?:/|~/|\./|\.\./|\$\w+/|\$\{\w+\}/)[^'\r\n\u{2500}-\u{257f}]+'"#,
            r#"|(?:https?|ssh|file)://[^\s<>"'`\u{2500}-\u{257f}\x00-\x1f\x7f]+"#,
            r#"|mailto:[\w.+%-]+@[\w.-]+(?:\?[^\s<>"'`\u{2500}-\u{257f}\x00-\x1f\x7f]*)?"#,
            r#"|(?-u:\b)git@[A-Za-z0-9._-]+:[A-Za-z0-9._~-]+/[A-Za-z0-9._~/-]+"#,
            r#"|(?:(?-u:\b)(?:localhost|(?:\d{1,3}\.){3}\d{1,3})|\[[0-9a-fA-F:]+\]):\d+(?:[/?#][^\s<>"'`\u{2500}-\u{257f}\x00-\x1f\x7f]*)?"#,
            r#"|\$\{?\w+\}?(?:/[\w.@~+-]+)+(?::\d+(?::\d+)?)?"#,
            r#"|~/(?:[\w.@~+-]+/)*[\w.@~+-]+/?(?::\d+(?::\d+)?)?"#,
            r#"|\.{1,2}/(?:[\w.@~+-]+/)*[\w.@~+-]+/?(?::\d+(?::\d+)?)?"#,
            r#"|/(?:[\w.@~+-]+/)+[\w.@~+-]+/?(?::\d+(?::\d+)?)?"#,
            r#"|/[\w.@~+-]+\.[\w-]+(?::\d+(?::\d+)?)?"#,
            r#"|[\w.@+-]+(?:/[\w.@~+-]+)+\.[\w-]+(?:/[\w.@~+-]+)*(?::\d+(?::\d+)?)?"#,
            r#"|[\w.@+-]+\.[a-zA-Z][\w-]+(?::\d+(?::\d+)?)?"#,
            r#"|(?-u:\b)E\d{4}(?-u:\b)"#,
        );
        Regex::new(pattern).expect("tmux link regex")
    })
}

/// A bare `Type.lowerCamelMember` is source syntax, not a file or host. Slash
/// paths remain path-shaped regardless of their final component, and ordinary
/// lowercase extensions (`.swift`, `.toml`, `.com`) are unaffected.
fn is_dotted_code_identifier(text: &str) -> bool {
    if text.contains('/') {
        return false;
    }
    let Some((owner, member)) = text.rsplit_once('.') else {
        return false;
    };
    if owner.is_empty() || member.is_empty() {
        return false;
    }

    let mut chars = member.chars();
    chars.next().is_some_and(|first| first.is_ascii_lowercase())
        && chars.any(|character| character.is_ascii_uppercase())
}

fn valid_port(port: &str) -> bool {
    port.parse::<u16>().is_ok_and(|p| p > 0)
}

fn is_ipv4(host: &str) -> bool {
    let mut count = 0usize;
    for part in host.split('.') {
        if part.is_empty() || part.parse::<u8>().is_err() {
            return false;
        }
        count += 1;
    }
    count == 4
}

fn is_host_port_url(text: &str) -> bool {
    let authority = text.split(['/', '?', '#']).next().unwrap_or("");
    if let Some(rest) = authority.strip_prefix('[') {
        let Some((ipv6, port)) = rest.split_once("]:") else {
            return false;
        };
        return !ipv6.is_empty() && ipv6.contains(':') && valid_port(port);
    }
    let Some((host, port)) = authority.rsplit_once(':') else {
        return false;
    };
    (host == "localhost" || is_ipv4(host)) && valid_port(port)
}

/// A real clickable URL, as opposed to a path, dotted host or error code.
pub fn is_url(text: &str) -> bool {
    text.starts_with("http://")
        || text.starts_with("https://")
        || text.starts_with("mailto:")
        || text.starts_with("ssh://")
        || text.starts_with("file://")
        || text.starts_with("git@")
        || is_host_port_url(text)
}

fn looks_like_url_token(raw: &str) -> bool {
    raw.starts_with("http://")
        || raw.starts_with("https://")
        || raw.starts_with("mailto:")
        || raw.starts_with("ssh://")
        || raw.starts_with("file://")
        || raw.starts_with("git@")
        || raw.starts_with("localhost:")
        || raw.starts_with('[')
        || raw
            .split(['/', '?', '#'])
            .next()
            .and_then(|head| head.rsplit_once(':'))
            .is_some_and(|(h, p)| {
                !h.is_empty()
                    && h.contains('.')
                    && h.bytes().all(|b| b.is_ascii_digit() || b == b'.')
                    && !p.is_empty()
                    && p.bytes().all(|b| b.is_ascii_digit())
            })
}

/// Trim trailing sentence punctuation, quotes, backticks, box-drawing borders,
/// and unmatched closing brackets/parens while preserving balanced `()` / `[]` /
/// `{}` and valid URL tails like `=`, `~`, `-`, `/`.
fn trim_url_boundaries(raw: &str) -> &str {
    let mut text = raw;
    loop {
        let before = text;
        text = text.trim_end_matches(|c: char| {
            is_box_drawing(c)
                || matches!(
                    c,
                    '.' | ',' | ';' | ':' | '!' | '?' | '\'' | '"' | '`' | '<' | '>'
                )
        });
        for (open, close) in [(b'(', b')'), (b'[', b']'), (b'{', b'}')] {
            if text.as_bytes().last() == Some(&close)
                && text.bytes().filter(|&b| b == close).count()
                    > text.bytes().filter(|&b| b == open).count()
            {
                text = &text[..text.len() - 1];
            }
        }
        if text.len() == before.len() {
            break;
        }
    }
    text
}

fn strip_line_col_suffix(path: &str) -> &str {
    if let Some((base, last)) = path.rsplit_once(':')
        && !last.is_empty()
        && last.bytes().all(|b| b.is_ascii_digit())
    {
        if let Some((base2, mid)) = base.rsplit_once(':')
            && !mid.is_empty()
            && mid.bytes().all(|b| b.is_ascii_digit())
        {
            return base2;
        }
        return base;
    }
    path
}

fn validate_match(line: &str, match_start: usize, quoted: bool, text: &str) -> bool {
    if text.is_empty() {
        return false;
    }
    if quoted {
        return true;
    }
    if text.starts_with("http://") || text.starts_with("https://") || text.starts_with("ssh://") {
        let after = text.split_once("://").map(|(_, rest)| rest).unwrap_or("");
        let host = after.split(['/', '?', '#']).next().unwrap_or("");
        return !host.is_empty();
    }
    if let Some(after) = text.strip_prefix("file://") {
        return after
            .split_once('/')
            .is_some_and(|(_, path)| !path.is_empty());
    }
    if let Some(after) = text.strip_prefix("mailto:") {
        let addr = after.split('?').next().unwrap_or("");
        return addr
            .split_once('@')
            .is_some_and(|(local, host)| !local.is_empty() && !host.is_empty());
    }
    if text.starts_with("git@") {
        return text
            .split_once(':')
            .is_some_and(|(head, path)| head.len() > 4 && path.contains('/'));
    }
    if looks_like_url_token(text) {
        return is_host_port_url(text);
    }
    if text.starts_with('/')
        || text.starts_with("~/")
        || text.starts_with("./")
        || text.starts_with("../")
    {
        if match_start > 0
            && !line[..match_start]
                .chars()
                .next_back()
                .is_some_and(is_path_start_boundary)
        {
            return false;
        }
        let base = strip_line_col_suffix(text);
        if let Some(rest) = base
            .strip_prefix("~/")
            .or_else(|| base.strip_prefix("../"))
            .or_else(|| base.strip_prefix("./"))
        {
            let segs: Vec<&str> = rest.split('/').filter(|s| !s.is_empty()).collect();
            return !segs.is_empty() && (segs.len() >= 2 || segs[0].len() >= 2);
        }
        let segs: Vec<&str> = base.split('/').filter(|s| !s.is_empty()).collect();
        if segs.len() >= 2 {
            return segs.iter().any(|seg| seg.len() >= 2 && *seg != "..");
        }
        if segs.len() == 1 {
            return segs[0]
                .rsplit_once('.')
                .is_some_and(|(stem, ext)| !stem.is_empty() && !ext.is_empty());
        }
        return false;
    }
    !is_dotted_code_identifier(text)
}

/// Extract `(byte_start, byte_end, text)` for every plain link match in `line`.
fn extract_links_with_bytes(line: &str) -> Vec<(usize, usize, String)> {
    let mut out = Vec::new();
    for m in link_pattern().find_iter(line) {
        let raw = m.as_str();
        let (leading_quote_bytes, quoted, raw) = if let Some(inner) = raw
            .strip_prefix('"')
            .and_then(|text| text.strip_suffix('"'))
        {
            (1, true, inner)
        } else if let Some(inner) = raw
            .strip_prefix('\'')
            .and_then(|text| text.strip_suffix('\''))
        {
            (1, true, inner)
        } else {
            (0, false, raw)
        };
        let text = if quoted {
            raw.trim_end_matches(|c: char| {
                is_box_drawing(c) || matches!(c, '.' | ',' | ';' | ':' | ')' | ']' | '}' | '>')
            })
        } else if looks_like_url_token(raw) {
            trim_url_boundaries(raw)
        } else {
            raw.trim_end_matches(|c: char| {
                is_box_drawing(c)
                    || matches!(
                        c,
                        '.' | ','
                            | ';'
                            | ':'
                            | '!'
                            | '?'
                            | '\''
                            | '"'
                            | '`'
                            | ')'
                            | ']'
                            | '}'
                            | '>'
                            | '<'
                    )
            })
        };
        if !validate_match(line, m.start(), quoted, text) {
            continue;
        }
        let byte_start = m.start() + leading_quote_bytes;
        let byte_end = byte_start + text.len();
        out.push((byte_start, byte_end, text.to_string()));
    }
    out
}

/// Yield `(column, text)` for each link match on a line, bounded by `max_cols`
/// columns. Columns use display cells, including wide and combining text.
#[cfg(test)]
fn extract_links(line: &str, max_cols: usize) -> Vec<(usize, String)> {
    extract_links_with_bytes(line)
        .into_iter()
        .filter_map(|(byte_start, _, text)| {
            let col = line[..byte_start].width();
            (col < max_cols).then_some((col, text))
        })
        .collect()
}

fn row_reaches_right_edge(prev: &str, next: &str, columns: usize) -> bool {
    let prev_width = prev.width();
    let next_first_width = next
        .chars()
        .next()
        .and_then(UnicodeWidthChar::width)
        .unwrap_or(1);
    prev_width >= columns || (next_first_width == 2 && prev_width + 1 == columns)
}

fn token_continues_across_wrap(logical_so_far: &str, next_row: &str) -> bool {
    let prev_tail = logical_so_far
        .rsplit(|c: char| c.is_whitespace())
        .next()
        .unwrap_or("");
    let next_head = next_row
        .split(|c: char| c.is_whitespace())
        .next()
        .unwrap_or("");
    if prev_tail.is_empty() || next_head.is_empty() {
        return false;
    }
    if prev_tail
        .ends_with(|c: char| is_box_drawing(c) || matches!(c, '"' | '\'' | '`' | '>' | ',' | ';'))
        || next_head.starts_with(is_box_drawing)
    {
        return false;
    }
    let tail = prev_tail.trim_start_matches(|c: char| {
        is_box_drawing(c) || matches!(c, '(' | '[' | '{' | '<' | '"' | '\'' | '`')
    });
    let after_eq = tail
        .rsplit_once('=')
        .map(|(_, rhs)| rhs.trim_start_matches(['"', '\'', '`']))
        .unwrap_or(tail);
    for candidate in [tail, after_eq] {
        if candidate.contains("://")
            || candidate.starts_with("mailto:")
            || candidate.starts_with("git@")
            || candidate.starts_with("localhost:")
            || candidate.starts_with("127.0.0.1:")
            || candidate.starts_with("[::1]:")
            || candidate.starts_with('/')
            || candidate.starts_with("~/")
            || candidate.starts_with("./")
            || candidate.starts_with("../")
            || (candidate.starts_with('$') && candidate.contains('/'))
            || (candidate.contains('/')
                && candidate
                    .chars()
                    .next()
                    .is_some_and(|c| c.is_alphanumeric() || matches!(c, '_' | '.')))
        {
            return true;
        }
    }
    // Handle a scheme or host prefix itself split across the right edge.
    let combined = format!("{after_eq}{next_head}");
    combined.starts_with("http://")
        || combined.starts_with("https://")
        || combined.starts_with("mailto:")
        || combined.starts_with("ssh://")
        || combined.starts_with("file://")
        || combined.starts_with("git@")
        || combined.starts_with("localhost:")
        || combined.starts_with("127.0.0.1:")
        || combined.starts_with("[::1]:")
}

/// Extract every link across a pane's rows:
/// - OSC 8 spans with `http://`, `https://`, `mailto:`, or `file://` URIs,
///   deduplicating hyperlinks wrapped across consecutive rows into one hint at
///   the start `(row, col)`.
/// - Plain-text URLs and paths, joining soft-wrapped tokens across full-width
///   row boundaries into one unwrapped target anchored at its start `(row, col)`.
pub fn captured_pane_links(lines: &[pane_capture::Line], columns: usize) -> Vec<PaneLink> {
    let mut out: Vec<PaneLink> = Vec::new();

    // 1. OSC 8 links with multi-row wrap deduplication.
    let mut prev_eol_osc8: Option<(Option<usize>, String)> = None;
    for (row_idx, line) in lines.iter().enumerate() {
        let mut next_eol_osc8 = None;
        let prev_reached_edge =
            row_idx > 0 && row_reaches_right_edge(&lines[row_idx - 1].text, &line.text, columns);
        for link in &line.links {
            let is_continuation = link.start == 0
                && prev_eol_osc8.as_ref().is_some_and(|(_, prev_uri)| {
                    *prev_uri == link.uri && (link.continued_from_prev || prev_reached_edge)
                });
            if is_continuation {
                let emitted_idx = prev_eol_osc8.as_ref().and_then(|(idx, _)| *idx);
                if let Some(idx) = emitted_idx {
                    out[idx].text.push_str(&line.text[link.start..link.end]);
                }
                if link.end == line.text.len() {
                    next_eol_osc8 = Some((emitted_idx, link.uri.clone()));
                }
                continue;
            }
            let emitted_idx = if pane_capture::allowed_osc8_uri(&link.uri) {
                let col = line.column(link.start);
                if col < columns {
                    let idx = out.len();
                    out.push(PaneLink {
                        row: row_idx,
                        col,
                        text: line.text[link.start..link.end].to_string(),
                        url: Some(link.uri.clone()),
                    });
                    Some(idx)
                } else {
                    None
                }
            } else {
                None
            };
            if link.end == line.text.len() {
                next_eol_osc8 = Some((emitted_idx, link.uri.clone()));
            }
        }
        prev_eol_osc8 = next_eol_osc8;
    }

    // 2. Plain-text URLs and paths over soft-wrapped logical line runs.
    let mut row_start = 0;
    while row_start < lines.len() {
        let mut logical_text = lines[row_start].text.clone();
        let mut row_spans = vec![(row_start, 0usize, logical_text.len())];
        let mut row_end = row_start;
        while row_end + 1 < lines.len() {
            let prev = &lines[row_end].text;
            let next = &lines[row_end + 1].text;
            if prev.is_empty()
                || next.is_empty()
                || prev.ends_with(char::is_whitespace)
                || next.starts_with(char::is_whitespace)
                || !row_reaches_right_edge(prev, next, columns)
                || !token_continues_across_wrap(&logical_text, next)
            {
                break;
            }
            row_end += 1;
            let span_start = logical_text.len();
            logical_text.push_str(next);
            row_spans.push((row_end, span_start, logical_text.len()));
        }

        let mut osc8_ranges = Vec::new();
        for &(row_idx, span_start, _) in &row_spans {
            for link in &lines[row_idx].links {
                osc8_ranges.push((span_start + link.start, span_start + link.end));
            }
        }

        for (byte_start, byte_end, text) in extract_links_with_bytes(&logical_text) {
            // An OSC span owns its label, including an unsafe destination whose
            // URL-shaped label must not masquerade as an ordinary clickable URL.
            if osc8_ranges
                .iter()
                .any(|&(osc_start, osc_end)| byte_start < osc_end && byte_end > osc_start)
            {
                continue;
            }
            let Some(&(row_idx, span_start, _)) = row_spans
                .iter()
                .find(|&&(_, start, end)| byte_start >= start && byte_start < end)
            else {
                continue;
            };
            let col = lines[row_idx].column(byte_start - span_start);
            if col >= columns {
                continue;
            }
            out.push(PaneLink {
                row: row_idx,
                col,
                text,
                url: None,
            });
        }

        row_start = row_end + 1;
    }

    out
}

#[cfg(any(test, feature = "test-support"))]
pub fn captured_links(
    content: &pane_capture::Line,
    columns: usize,
) -> Vec<(usize, String, Option<String>)> {
    captured_pane_links(std::slice::from_ref(content), columns)
        .into_iter()
        .map(|link| (link.col, link.text, link.url))
        .collect()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn plain_link_columns_follow_terminal_cells() {
        assert_eq!(
            extract_links("界 e\u{301} 👩‍💻 https://example.com", 80),
            vec![(8, "https://example.com".into())]
        );
    }

    #[test]
    fn extract_links_keeps_port_and_path() {
        let only = |s: &str| extract_links(s, 1000).into_iter().next().map(|(_, t)| t);
        assert_eq!(
            only("https://admin.test.com:1234").as_deref(),
            Some("https://admin.test.com:1234")
        );
        assert_eq!(
            only("https://google.com:443/test/a/b/c").as_deref(),
            Some("https://google.com:443/test/a/b/c")
        );
        assert_eq!(
            only("open https://admin.test.com:1234/x?y=1 now").as_deref(),
            Some("https://admin.test.com:1234/x?y=1")
        );
    }

    #[test]
    fn extract_links_keeps_quoted_unicode_and_relative_paths() {
        assert_eq!(
            extract_links(r#""/Applications/Flash 🧪.app""#, 1000),
            vec![(1, "/Applications/Flash 🧪.app".to_string())]
        );
        assert_eq!(
            extract_links(r#""/Applications/Flash 🧪.app/Contents/MacOS/flash""#, 1000),
            vec![(
                1,
                "/Applications/Flash 🧪.app/Contents/MacOS/flash".to_string()
            )]
        );
        assert_eq!(
            extract_links("edit Sources/FlashCore/JumpTarget.swift", 1000),
            vec![(5, "Sources/FlashCore/JumpTarget.swift".to_string())]
        );
        assert_eq!(
            extract_links(r#""Sources/FlashCore/JumpTarget.swift""#, 1000),
            vec![(1, "Sources/FlashCore/JumpTarget.swift".to_string())]
        );
        assert_eq!(
            extract_links("open ~/.dotfiles/setup.sh", 1000),
            vec![(5, "~/.dotfiles/setup.sh".to_string())]
        );
    }

    #[test]
    fn extract_links_drops_dotted_code_identifiers() {
        assert!(extract_links("JumpTarget.isTextInput", 1000).is_empty());
        assert!(extract_links("SomeType.someHTTPHandler", 1000).is_empty());

        assert_eq!(
            extract_links("JumpTarget.swift", 1000),
            vec![(0, "JumpTarget.swift".to_string())]
        );
    }

    #[test]
    fn extract_links_drops_size_abbrev_version_noise() {
        let has = |line: &str, want: &str| extract_links(line, 1000).iter().any(|(_, t)| t == want);
        // Real filenames / domains / URLs are kept.
        assert!(has("see Cargo.toml here", "Cargo.toml"));
        assert!(has("open README.md now", "README.md"));
        assert!(has("ship config.default.toml ok", "config.default.toml"));
        assert!(has("host beside.com is up", "beside.com"));
        assert!(has(
            "go to https://app.beside.com x",
            "https://app.beside.com"
        ));
        assert!(has("edit src/main.rs:42 fast", "src/main.rs:42"));
        // Noise must NOT be matched as links.
        for (line, junk) in [
            ("size 8.2k total", "8.2k"),
            ("for e.g. this", "e.g"),
            ("tag v0.1.0 rc", "v0.1.0"),
        ] {
            assert!(!has(line, junk), "expected {junk:?} to be dropped");
        }
    }

    #[test]
    fn extract_links_matches_rich_schemes_hosts_and_git_urls() {
        let only = |s: &str| extract_links(s, 1000).into_iter().next().map(|(_, t)| t);
        for (input, want) in [
            (
                "email mailto:alice+dev@example.com.",
                "mailto:alice+dev@example.com",
            ),
            (
                "clone ssh://git@github.com:22/org/repo.git,",
                "ssh://git@github.com:22/org/repo.git",
            ),
            (
                "git clone git@github.com:aymericbeaumet/flash.git!",
                "git@github.com:aymericbeaumet/flash.git",
            ),
            (
                "origin git@gitlab.internal:team/sub/repo;",
                "git@gitlab.internal:team/sub/repo",
            ),
            (
                "open file:///Users/ab/workspace/flash",
                "file:///Users/ab/workspace/flash",
            ),
            ("dev server at localhost:3000 right now", "localhost:3000"),
            (
                "hit localhost:3000/api/v1?ok=1#top.",
                "localhost:3000/api/v1?ok=1#top",
            ),
            (
                "listening on 127.0.0.1:8080/health!",
                "127.0.0.1:8080/health",
            ),
            ("ipv6 at [::1]:8080/ws?tok=abc==", "[::1]:8080/ws?tok=abc=="),
            ("([::1]:8080).", "[::1]:8080"),
        ] {
            assert_eq!(only(input).as_deref(), Some(want), "input: {input}");
            assert!(is_url(want), "expected is_url({want:?}) == true");
        }
        assert!(extract_links("bad 999.0.0.1:8080 or localhost:99999", 1000).is_empty());
    }

    #[test]
    fn extract_links_matches_extensionless_unix_paths_and_rejects_noise() {
        let usr_local_tmux = format!("run /{}/bin/tmux --version", "usr/local");
        let want_usr_local = format!("/{}/bin/tmux", "usr/local");
        let only = |s: &str| extract_links(s, 1000).into_iter().next().map(|(_, t)| t);
        for (input, want) in [
            (usr_local_tmux.as_str(), want_usr_local.as_str()),
            ("cd ~/workspace/flash && ls", "~/workspace/flash"),
            ("exec ./Scripts/install now", "./Scripts/install"),
            ("see ../foo/bar ok", "../foo/bar"),
            ("jump ../foo/bar:42:7: error", "../foo/bar:42:7"),
            (
                "check ~/workspace/flash/Makefile:10.",
                "~/workspace/flash/Makefile:10",
            ),
            (
                "PATH=/opt/homebrew/bin/tmux:/etc/hosts",
                "/opt/homebrew/bin/tmux",
            ),
        ] {
            assert_eq!(only(input).as_deref(), Some(want), "input: {input}");
        }
        assert_eq!(
            extract_links("PATH=/opt/homebrew/bin/tmux:/etc/hosts", 1000),
            vec![
                (5, "/opt/homebrew/bin/tmux".to_string()),
                (28, "/etc/hosts".to_string()),
            ]
        );
        for noise in [
            "a / b",
            "use /help or /compact or /x",
            "//comment/foo/bar",
            "choose yes/no or read/write",
            "date 12/31/2026 ok",
            "tiny /a/b here",
            "bare ~/ ./ ../ tokens",
        ] {
            assert!(
                extract_links(noise, 1000).is_empty(),
                "expected no links in {noise:?}, got {:?}",
                extract_links(noise, 1000)
            );
        }
    }

    #[test]
    fn extract_links_preserves_balanced_delimiters_and_strips_punctuation_backticks_and_borders() {
        let only = |s: &str| extract_links(s, 1000).into_iter().next();
        for (input, col, want) in [
            (
                "https://en.wikipedia.org/wiki/Rust_(programming_language).",
                0,
                "https://en.wikipedia.org/wiki/Rust_(programming_language)",
            ),
            (
                "(https://en.wikipedia.org/wiki/Rust_(programming_language))",
                1,
                "https://en.wikipedia.org/wiki/Rust_(programming_language)",
            ),
            (
                "https://[::1]:8080/api?a[0]=1&tok=abc==",
                0,
                "https://[::1]:8080/api?a[0]=1&tok=abc==",
            ),
            (
                "https://example.com/~user~",
                0,
                "https://example.com/~user~",
            ),
            ("https://example.com/foo-/", 0, "https://example.com/foo-/"),
            ("https://example.com/foo-", 0, "https://example.com/foo-"),
            ("see https://example.com/q? !", 4, "https://example.com/q"),
            ("`https://example.com/docs`", 1, "https://example.com/docs"),
            ("`~/workspace/flash`", 1, "~/workspace/flash"),
            ("│https://example.com/box│", 1, "https://example.com/box"),
            ("┃~/workspace/flash┃", 1, "~/workspace/flash"),
            ("║./Scripts/install║", 1, "./Scripts/install"),
            ("┌─https://example.com/a─┐", 2, "https://example.com/a"),
            ("└─../foo/bar:9─┘", 2, "../foo/bar:9"),
            ("═src/main.rs:42═", 1, "src/main.rs:42"),
        ] {
            assert_eq!(only(input), Some((col, want.to_string())), "input: {input}");
        }
    }

    #[test]
    fn captured_pane_links_joins_soft_wrapped_urls_and_paths_and_dedups_wrapped_osc8() {
        // 3-row soft-wrapped URL anchored at row 0 col 5.
        let cols = 40;
        let raw = concat!(
            "open https://example.com/oauth?token=aaa\n",
            "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb\n",
            "cccc done\n",
        );
        let lines = pane_capture::parse(raw, cols, 5).unwrap();
        let links = captured_pane_links(&lines, cols);
        assert_eq!(
            links,
            vec![PaneLink {
                row: 0,
                col: 5,
                text: format!("https://example.com/oauth?token=aaa{}cccc", "b".repeat(40)),
                url: None,
            }]
        );

        // Soft-wrapped extensionless path anchored at row 0 col 5.
        let raw_path = "edit /Users/ab/workspace/aymericbeaumet/\nflash/Plugins/terminals:42 ok\n";
        let path_lines = pane_capture::parse(raw_path, cols, 5).unwrap();
        assert_eq!(
            captured_pane_links(&path_lines, cols),
            vec![PaneLink {
                row: 0,
                col: 5,
                text: "/Users/ab/workspace/aymericbeaumet/flash/Plugins/terminals:42".to_string(),
                url: None,
            }]
        );

        // Non-full-width lines are NOT joined.
        let hard_break = "https://a.example\nhttps://b.example\n";
        let hard_lines = pane_capture::parse(hard_break, 40, 5).unwrap();
        assert_eq!(
            captured_pane_links(&hard_lines, 40),
            vec![
                PaneLink {
                    row: 0,
                    col: 0,
                    text: "https://a.example".to_string(),
                    url: None,
                },
                PaneLink {
                    row: 1,
                    col: 0,
                    text: "https://b.example".to_string(),
                    url: None,
                },
            ]
        );

        // Wrapped OSC 8 (open across newline) collapses into one hint at start row/col.
        let osc8_open = "go \x1b]8;;https://example.com/docs\x07read\nmore\x1b]8;;\x07\n";
        let osc8_lines = pane_capture::parse(osc8_open, 40, 5).unwrap();
        assert_eq!(
            captured_pane_links(&osc8_lines, 40),
            vec![PaneLink {
                row: 0,
                col: 3,
                text: "readmore".to_string(),
                url: Some("https://example.com/docs".to_string()),
            }]
        );

        // Wrapped OSC 8 (closed and reopened across full-width boundary) collapses too.
        let osc8_reopened = concat!(
            "go \x1b]8;;file:///Users/ab/flash\x0712345678901234567\x1b]8;;\x07\n",
            "\x1b]8;;file:///Users/ab/flash\x0789012345678901234567\x1b]8;;\x07\n",
            "\x1b]8;;file:///Users/ab/flash\x07end\x1b]8;;\x07\n",
        );
        let osc8_reopened_lines = pane_capture::parse(osc8_reopened, 20, 5).unwrap();
        assert_eq!(
            captured_pane_links(&osc8_reopened_lines, 20),
            vec![PaneLink {
                row: 0,
                col: 3,
                text: "1234567890123456789012345678901234567end".to_string(),
                url: Some("file:///Users/ab/flash".to_string()),
            }]
        );

        // Two separate short-line OSC 8 links with same URI stay distinct.
        let distinct_osc8 = "\x1b]8;;https://example.com\x07first\x1b]8;;\x07\n\x1b]8;;https://example.com\x07second\x1b]8;;\x07\n";
        let distinct_lines = pane_capture::parse(distinct_osc8, 40, 5).unwrap();
        assert_eq!(distinct_lines.len(), 2);
        assert_eq!(captured_pane_links(&distinct_lines, 40).len(), 2);

        // Scheme split across right edge still joins cleanly at row 0 anchor.
        let split_scheme =
            "check out this really cool website: http\ns://example.com/path?a=1&b= done\n";
        let split_lines = pane_capture::parse(split_scheme, 40, 5).unwrap();
        assert_eq!(
            captured_pane_links(&split_lines, 40),
            vec![PaneLink {
                row: 0,
                col: 36,
                text: "https://example.com/path?a=1&b=".to_string(),
                url: None,
            }]
        );

        // Unrelated full-width rows ending in a plain word do not fuse into next row.
        let unrelated = format!("{}foo\nbar.rs\n", "a".repeat(37));
        let unrelated_lines = pane_capture::parse(&unrelated, 40, 5).unwrap();
        assert_eq!(
            captured_pane_links(&unrelated_lines, 40),
            vec![PaneLink {
                row: 1,
                col: 0,
                text: "bar.rs".to_string(),
                url: None,
            }]
        );
    }
}
