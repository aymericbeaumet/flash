//! A bounded terminal grid snapshot, never an executable stream. Printable
//! cells, SGR and OSC 8 metadata are kept; other valid CSI/OSC/charset/2-byte
//! escapes are stripped, tabs expand to 8-column tabstops, and lines whose
//! measured display width exceeds the pane column count truncate gracefully.
use unicode_width::{UnicodeWidthChar, UnicodeWidthStr};

const MAX_CAPTURE_BYTES: usize = 1024 * 1024;
const MAX_CONTROL_BYTES: usize = 8192;
const MAX_LINK_BYTES: usize = 1024 * 1024;

#[derive(Debug, PartialEq, Eq)]
pub struct Link {
    pub start: usize,
    pub end: usize,
    pub uri: String,
    pub continued_from_prev: bool,
}

#[derive(Debug, Default, PartialEq, Eq)]
pub struct Line {
    pub text: String,
    pub links: Vec<Link>,
}

impl Line {
    pub fn column(&self, byte: usize) -> usize {
        self.text[..byte].width()
    }
}

fn has_forbidden_uri_chars(uri: &str) -> bool {
    uri.chars()
        .any(|c| c.is_control() || c.is_whitespace() || c == '\\')
}

pub fn http_uri(uri: &str) -> bool {
    let Some(rest) = uri
        .strip_prefix("https://")
        .or_else(|| uri.strip_prefix("http://"))
    else {
        return false;
    };
    !rest.split(['/', '?', '#']).next().unwrap_or("").is_empty() && !has_forbidden_uri_chars(uri)
}

/// Safe OSC 8 destinations: web URLs, `mailto:` addresses, and `file://` URIs
/// with a non-empty path. Active schemes (`javascript:`, `data:`, etc.) remain
/// rejected.
pub fn allowed_osc8_uri(uri: &str) -> bool {
    if has_forbidden_uri_chars(uri) {
        return false;
    }
    if http_uri(uri) {
        return true;
    }
    if let Some(rest) = uri.strip_prefix("mailto:") {
        let address = rest.split('?').next().unwrap_or("");
        let Some((local, host)) = address.split_once('@') else {
            return false;
        };
        return !local.is_empty() && !host.is_empty();
    }
    if let Some(rest) = uri.strip_prefix("file://") {
        let Some((_, path)) = rest.split_once('/') else {
            return false;
        };
        return !path.is_empty();
    }
    false
}

fn finish_link(
    line: &mut Line,
    start: &mut usize,
    uri: &Option<String>,
    continued_from_prev: &mut bool,
    link_bytes: &mut usize,
) -> Option<()> {
    if let Some(uri) = uri
        && *start < line.text.len()
    {
        *link_bytes = link_bytes.checked_add(uri.len())?;
        if *link_bytes > MAX_LINK_BYTES {
            return None;
        }
        line.links.push(Link {
            start: *start,
            end: line.text.len(),
            uri: uri.clone(),
            continued_from_prev: *continued_from_prev,
        });
    }
    *start = line.text.len();
    *continued_from_prev = false;
    Some(())
}

fn supported_cell_width(text: &str) -> bool {
    // unicode-width applies script ligatures that tmux does not necessarily
    // combine. Decline ambiguous rows rather than put a target on another cell.
    let script_ligatures = text.chars().any(|c| {
        matches!(c,
        '\u{0590}'..='\u{08ff}' | '\u{1780}'..='\u{17ff}' | '\u{1a00}'..='\u{1a1f}' |
        '\u{2d30}'..='\u{2d7f}' | '\u{a4d0}'..='\u{a4ff}' |
        '\u{10c00}'..='\u{10c4f}' | '\u{16d40}'..='\u{16d7f}')
    });
    !script_ligatures || text.width() == text.chars().map(|c| c.width().unwrap_or(0)).sum::<usize>()
}

fn truncate_line_to_columns(line: &mut Line, columns: usize) {
    if line.text.width() <= columns {
        return;
    }
    let mut cut = 0;
    for (idx, ch) in line.text.char_indices() {
        let end = idx + ch.len_utf8();
        if line.text[..end].width() <= columns {
            cut = end;
        } else {
            break;
        }
    }
    line.text.truncate(cut);
    line.links.retain_mut(|link| {
        if link.start >= cut {
            return false;
        }
        link.end = link.end.min(cut);
        link.start < link.end
    });
}

pub fn parse(raw: &str, columns: usize, rows: usize) -> Option<Vec<Line>> {
    if raw.len() > MAX_CAPTURE_BYTES
        || !(1..=16_384).contains(&columns)
        || !(1..=16_384).contains(&rows)
    {
        return None;
    }
    let bytes = raw.as_bytes();
    let mut i = 0;
    let mut lines = Vec::new();
    let mut line = Line::default();
    let mut uri = None;
    let mut start = 0;
    let mut continued_from_prev = false;
    let mut link_bytes = 0;
    while i < bytes.len() {
        match bytes[i] {
            b'\n' => {
                finish_link(
                    &mut line,
                    &mut start,
                    &uri,
                    &mut continued_from_prev,
                    &mut link_bytes,
                )?;
                if !supported_cell_width(&line.text) || lines.len() >= rows {
                    return None;
                }
                truncate_line_to_columns(&mut line, columns);
                lines.push(line);
                line = Line::default();
                start = 0;
                continued_from_prev = uri.is_some();
                i += 1;
            }
            b'\r' => {
                i += 1;
            }
            b'\t' => {
                let col = line.text.width();
                if col < columns {
                    let target = (((col / 8) + 1) * 8).min(columns);
                    for _ in 0..(target - col) {
                        line.text.push(' ');
                    }
                }
                i += 1;
            }
            0x1b => {
                let begin = i;
                i += 1;
                match *bytes.get(i)? {
                    b'[' => {
                        // ECMA-48 CSI: parameter bytes (0x30..=0x3f), intermediate
                        // bytes (0x20..=0x2f), final byte (0x40..=0x7e).
                        i += 1;
                        while matches!(bytes.get(i), Some(0x30..=0x3f)) {
                            i += 1;
                            if i - begin > MAX_CONTROL_BYTES {
                                return None;
                            }
                        }
                        while matches!(bytes.get(i), Some(0x20..=0x2f)) {
                            i += 1;
                            if i - begin > MAX_CONTROL_BYTES {
                                return None;
                            }
                        }
                        if !matches!(bytes.get(i), Some(0x40..=0x7e)) {
                            return None;
                        }
                        i += 1;
                    }
                    b']' => {
                        i += 1;
                        let payload_start = i;
                        while !matches!(*bytes.get(i)?, 0x07 | 0x1b) {
                            if bytes[i].is_ascii_control() {
                                return None;
                            }
                            i += 1;
                            if i - begin > MAX_CONTROL_BYTES {
                                return None;
                            }
                        }
                        let payload = raw.get(payload_start..i)?;
                        if bytes[i] == 0x1b {
                            if *bytes.get(i + 1)? != b'\\' {
                                return None;
                            }
                            i += 2;
                        } else {
                            i += 1;
                        }
                        if let Some(link) = payload.strip_prefix("8;") {
                            let (_, target) = link.split_once(';')?;
                            finish_link(
                                &mut line,
                                &mut start,
                                &uri,
                                &mut continued_from_prev,
                                &mut link_bytes,
                            )?;
                            uri = (!target.is_empty()).then(|| target.to_string());
                        }
                    }
                    b'P' | b'X' | b'^' | b'_' => {
                        // DCS / SOS / PM / APC string terminated by ST (`ESC \`).
                        i += 1;
                        loop {
                            let b = *bytes.get(i)?;
                            if b == 0x1b && bytes.get(i + 1) == Some(&b'\\') {
                                i += 2;
                                break;
                            }
                            i += 1;
                            if i - begin > MAX_CONTROL_BYTES {
                                return None;
                            }
                        }
                    }
                    0x20..=0x2f => {
                        // nF sequences such as DEC charset switches (`ESC(0`, `ESC(B`).
                        while matches!(bytes.get(i), Some(0x20..=0x2f)) {
                            i += 1;
                            if i - begin > MAX_CONTROL_BYTES {
                                return None;
                            }
                        }
                        if !matches!(bytes.get(i), Some(0x30..=0x7e)) {
                            return None;
                        }
                        i += 1;
                    }
                    0x30..=0x7e => {
                        // 2-byte ESC sequence (e.g. DECSC `ESC 7`, DECRC `ESC 8`, keypad modes).
                        i += 1;
                    }
                    _ => return None,
                }
            }
            // tmux's capture may switch DEC character sets; these occupy no cells.
            0x0e | 0x0f => {
                i += 1;
            }
            0..=0x1f | 0x7f => return None,
            _ => {
                let character = raw.get(i..)?.chars().next()?;
                if character.is_control() {
                    return None;
                }
                line.text.push(character);
                i += character.len_utf8();
            }
        }
    }
    finish_link(
        &mut line,
        &mut start,
        &uri,
        &mut continued_from_prev,
        &mut link_bytes,
    )?;
    if !line.text.is_empty() || lines.is_empty() {
        if !supported_cell_width(&line.text) || lines.len() >= rows {
            return None;
        }
        truncate_line_to_columns(&mut line, columns);
        lines.push(line);
    }
    Some(lines)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn osc8_tracks_wrapped_labels_and_both_terminators_without_style_width() {
        let lines = parse("界e\u{301} 👩‍💻 \x1b[4m\x1b]8;id=x;https://example.com\x07read\nmore\x1b]8;;\x1b\\\x1b[0m", 80, 2).unwrap();
        assert_eq!(lines[0].text, "界e\u{301} 👩‍💻 read");
        assert_eq!(lines[0].column(lines[0].links[0].start), 7);
        assert!(!lines[0].links[0].continued_from_prev);
        assert_eq!(lines[1].text, "more");
        assert_eq!(lines[1].links[0].uri, "https://example.com");
        assert!(lines[1].links[0].continued_from_prev);
    }

    #[test]
    fn unknown_osc_is_metadata_only_and_osc8_uri_allowlist_accepts_file_mailto_http() {
        let lines = parse(
            "\x1b]52;c;secret\x07\x1b]8;;file:///tmp/a\x07https://example.com\x1b]8;;\x07",
            80,
            1,
        )
        .unwrap();
        assert_eq!(lines[0].text, "https://example.com");
        assert!(!http_uri(&lines[0].links[0].uri));
        assert!(allowed_osc8_uri(&lines[0].links[0].uri));
        for uri in [
            "https://example.com",
            "http://example.com/path",
            "mailto:user@example.com",
            "mailto:user+tag@sub.example.com?subject=hi",
            "file:///Users/ab/workspace/flash",
            "file://localhost/tmp/a",
        ] {
            assert!(allowed_osc8_uri(uri), "expected allowed: {uri}");
        }
        for uri in [
            "javascript:alert(1)",
            "data:text/html,<script>",
            "https:///path",
            "https://x\n.example",
            "https://x\\y",
            "file:///",
            "file://host",
            "file:///tmp/a\nb",
            "mailto:missing-at",
            "mailto:@example.com",
            "mailto:user@",
        ] {
            assert!(!http_uri(uri), "{uri}");
            assert!(!allowed_osc8_uri(uri), "expected rejected: {uri}");
        }
    }

    #[test]
    fn tabs_non_sgr_escapes_and_over_width_lines_parse_resiliently() {
        // Tabs advance to the next 8-col tabstop, clamped to pane width.
        let tabbed = parse("a\tb\n\tx\n123456\t", 7, 3).unwrap();
        assert_eq!(tabbed[0].text, "a      ");
        assert_eq!(tabbed[1].text, "       ");
        assert_eq!(tabbed[2].text, "123456 ");
        let tabbed_wide = parse("a\tb\n12345678\tc", 80, 2).unwrap();
        assert_eq!(tabbed_wide[0].text, "a       b");
        assert_eq!(tabbed_wide[1].text, "12345678        c");

        // Non-SGR CSI, DEC charset switches, 2-byte escapes, non-8 OSCs, and CR.
        let escaped = parse(
            "\x1b(0qq\x1b(B \x1b[2J\x1b[?25l\x1b[1;1H\x1b7\x1b8\x1b]0;title\x07\x1b]133;A\x07\x1bPignored\x1b\\https://example.com\x1b[K\r\n",
            80,
            2,
        )
        .unwrap();
        assert_eq!(escaped.len(), 1);
        assert_eq!(escaped[0].text, "qq https://example.com");

        // Over-width Nerd Font / VS16 emoji lines clamp cleanly instead of aborting.
        let wide_emoji = format!("\u{26a0}\u{fe0f} \u{f0219} {}", "x".repeat(80));
        let clamped = parse(&wide_emoji, 80, 1).unwrap();
        assert!(clamped[0].text.width() <= 80);
        assert!(!clamped[0].text.is_empty());

        // Single wide glyph wider than 1 column truncates cleanly to empty line.
        let narrow = parse("界", 1, 1).unwrap();
        assert_eq!(narrow[0].text, "");

        // Over-width line with an OSC 8 link keeps link byte indices valid.
        let linked = parse(
            &format!(
                "{}\x1b]8;;https://example.com\x07abcdef\x1b]8;;\x07",
                "x".repeat(78)
            ),
            80,
            1,
        )
        .unwrap();
        assert_eq!(linked[0].text.width(), 80);
        assert_eq!(linked[0].links.len(), 1);
        let l = &linked[0].links[0];
        assert_eq!(&linked[0].text[l.start..l.end], "ab");
    }

    #[test]
    fn malformed_oversized_or_non_grid_controls_reject_the_capture() {
        for raw in [
            "\x1b]8;;unterminated",
            "\x1b[4",
            "\x1b]8;missing\x07",
            "\x1b]8;;a\n\x07",
        ] {
            assert!(parse(raw, 80, 24).is_none(), "{raw:?}");
        }
        assert!(parse(&"x".repeat(MAX_CAPTURE_BYTES + 1), MAX_CAPTURE_BYTES + 1, 1).is_none());
        assert!(parse("a\nb", 80, 1).is_none());
    }

    #[test]
    fn repeated_destinations_cannot_amplify_a_small_capture_without_bound() {
        let uri = format!("https://example.com/{}", "x".repeat(4000));
        let raw = format!("\x1b]8;;{uri}\x07{}", "a\n".repeat(300));
        assert!(raw.len() < 8192);
        assert!(parse(&raw, 80, 300).is_none());
    }

    #[test]
    fn script_ligature_width_ambiguity_rejects_the_grid() {
        assert!(parse("لا https://example.com", 80, 1).is_none());
        assert!(parse("א\u{200d}ל https://example.com", 80, 1).is_none());
        assert!(parse("界 e\u{301} 👩‍💻 https://example.com", 80, 1).is_some());
    }
}
