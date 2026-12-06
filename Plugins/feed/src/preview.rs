//! Compact, zero-dependency iterative HTML-to-Flash-markup preview renderer
//! (replaces `scraper`/`html5ever`/`cssparser`/`selectors`).

use flash_plugin::{Color, Markup};

const MAX_CHARS: usize = 900;
const MAX_LINES: usize = 12;
const MAX_MARKUP_BYTES: usize = 4000;

#[derive(Clone, Copy, Default, Eq, PartialEq)]
struct Style {
    bold: bool,
    italics: bool,
    heading: bool,
    code: bool,
}

impl Style {
    fn markup(self) -> flash_plugin::Style {
        flash_plugin::Style {
            fg: if self.heading {
                Some(Color::ACCENT)
            } else if self.code {
                Some(Color::Palette(246))
            } else {
                None
            },
            bold: self.bold,
            italics: self.italics,
            dim: false,
        }
    }
}

#[derive(Clone)]
struct FrameState {
    tag: String,
    prev_style: Style,
    prev_pre: bool,
    ol_next: Option<i64>,
    has_emitted_child: bool,
}

pub(crate) fn render(html: &str) -> String {
    let mut excerpt = Excerpt::default();
    let mut stack: Vec<FrameState> = Vec::new();
    let mut style = Style::default();
    let mut preformatted = false;
    let mut hidden_tag: Option<String> = None;

    let bytes = html.as_bytes();
    let mut pos = 0usize;

    while pos < bytes.len() && !excerpt.truncated {
        if bytes[pos] == b'<' {
            // HTML comment <!-- ... -->
            if html[pos..].starts_with("<!--") {
                pos = html[pos + 4..]
                    .find("-->")
                    .map_or(bytes.len(), |end| pos + 4 + end + 3);
                continue;
            }
            // Find end of tag (respecting quotes)
            let Some(end_rel) = find_tag_end(&bytes[pos + 1..]) else {
                // Bare '<' text
                if hidden_tag.is_none() {
                    mark_child_emitted(&mut stack);
                    excerpt.text("<", style, preformatted);
                }
                pos += 1;
                continue;
            };
            let raw_tag = &html[pos + 1..pos + 1 + end_rel];
            pos += end_rel + 2;

            let trimmed = raw_tag.trim();
            if trimmed.is_empty() || trimmed.starts_with('!') || trimmed.starts_with('?') {
                continue;
            }

            if let Some(rest) = trimmed.strip_prefix('/') {
                let name = tag_name(rest);
                if let Some(ref hide) = hidden_tag {
                    if *hide == name {
                        hidden_tag = None;
                    }
                    continue;
                }
                excerpt.line_break(block_breaks(&name));
                if let Some(idx) = stack.iter().rposition(|f| f.tag == name) {
                    let frame = stack.remove(idx);
                    stack.truncate(idx);
                    style = frame.prev_style;
                    preformatted = frame.prev_pre;
                }
                continue;
            }

            let self_closing = trimmed.ends_with('/');
            let inner = trimmed.strip_suffix('/').unwrap_or(trimmed).trim();
            let name = tag_name(inner);
            if name.is_empty() {
                continue;
            }

            if hidden_tag.is_some() {
                continue;
            }
            if matches!(name.as_str(), "script" | "style" | "template" | "noscript") {
                if !self_closing {
                    hidden_tag = Some(name);
                }
                continue;
            }

            let breaks = block_breaks(&name);
            let starts_prefixed_paragraph = name == "p"
                && stack.last().is_some_and(|p| {
                    matches!(p.tag.as_str(), "li" | "blockquote") && !p.has_emitted_child
                });

            if !starts_prefixed_paragraph {
                excerpt.line_break(breaks);
            }

            if self_closing || is_void_tag(&name) {
                mark_child_emitted(&mut stack);
                continue;
            }

            let prev_style = style;
            let prev_pre = preformatted;

            match name.as_str() {
                "h1" | "h2" | "h3" | "h4" | "h5" | "h6" => {
                    style.bold = true;
                    style.heading = true;
                }
                "strong" | "b" => style.bold = true,
                "em" | "i" => style.italics = true,
                "code" | "pre" => style.code = true,
                _ => {}
            }
            preformatted |= name == "pre";

            let ol_next = if name == "ol" {
                Some(parse_attr_i64(inner, "start").unwrap_or(1))
            } else {
                None
            };

            if name == "li" {
                // Close any implicit sibling <li> on the stack.
                if stack.last().is_some_and(|f| f.tag == "li")
                    && let Some(prev_li) = stack.pop()
                {
                    style = prev_li.prev_style;
                    preformatted = prev_li.prev_pre;
                }
                let prefix = if let Some(parent) = stack.last_mut().filter(|f| f.tag == "ol") {
                    let n = parent.ol_next.unwrap_or(1);
                    parent.ol_next = Some(n.saturating_add(1));
                    format!("{n}. ")
                } else {
                    "• ".to_string()
                };
                excerpt.text(&prefix, style, false);
            } else if name == "blockquote" {
                style.italics = true;
                excerpt.text("│ ", style, false);
            }

            mark_child_emitted(&mut stack);
            stack.push(FrameState {
                tag: name,
                prev_style,
                prev_pre,
                ol_next,
                has_emitted_child: false,
            });
        } else {
            let next_lt = html[pos..].find('<').map_or(bytes.len(), |i| pos + i);
            let raw_text = &html[pos..next_lt];
            pos = next_lt;
            if hidden_tag.is_some() {
                continue;
            }
            let decoded = decode_entities(raw_text);
            if !decoded.trim().is_empty() {
                mark_child_emitted(&mut stack);
            }
            excerpt.text(&decoded, style, preformatted);
        }
    }

    excerpt.finish()
}

fn mark_child_emitted(stack: &mut [FrameState]) {
    if let Some(top) = stack.last_mut() {
        top.has_emitted_child = true;
    }
}

fn find_tag_end(bytes: &[u8]) -> Option<usize> {
    let mut quote: Option<u8> = None;
    for (i, &b) in bytes.iter().enumerate() {
        match quote {
            Some(q) if b == q => quote = None,
            Some(_) => {}
            None if b == b'"' || b == b'\'' => quote = Some(b),
            None if b == b'>' => return Some(i),
            None => {}
        }
    }
    None
}

fn tag_name(s: &str) -> String {
    s.trim_start()
        .split(|c: char| c.is_ascii_whitespace() || c == '/' || c == '>')
        .next()
        .unwrap_or_default()
        .to_ascii_lowercase()
}

fn parse_attr_i64(tag_inner: &str, attr: &str) -> Option<i64> {
    let lower = tag_inner.to_ascii_lowercase();
    let needle = format!("{attr}=");
    let idx = lower.find(&needle)?;
    let rest = tag_inner[idx + needle.len()..].trim_start();
    let val = if let Some(quoted) = rest.strip_prefix('"') {
        quoted.split('"').next()?
    } else if let Some(quoted) = rest.strip_prefix('\'') {
        quoted.split('\'').next()?
    } else {
        rest.split(|c: char| c.is_ascii_whitespace() || c == '>')
            .next()?
    };
    val.trim().parse().ok()
}

fn is_void_tag(name: &str) -> bool {
    matches!(
        name,
        "br" | "hr"
            | "img"
            | "input"
            | "meta"
            | "link"
            | "area"
            | "base"
            | "col"
            | "embed"
            | "param"
            | "source"
            | "track"
            | "wbr"
    )
}

fn block_breaks(name: &str) -> usize {
    match name {
        "p" | "div" | "section" | "article" | "h1" | "h2" | "h3" | "h4" | "h5" | "h6" | "ul"
        | "ol" | "blockquote" | "pre" | "hr" => 2,
        "li" | "br" | "tr" => 1,
        _ => 0,
    }
}

fn decode_entities(input: &str) -> String {
    if !input.contains('&') {
        return input.to_owned();
    }
    let mut out = String::with_capacity(input.len());
    let mut rest = input;
    while let Some(amp) = rest.find('&') {
        out.push_str(&rest[..amp]);
        rest = &rest[amp + 1..];
        if let Some(semi) = rest.find(';').filter(|&i| i <= 12) {
            let entity = &rest[..semi];
            if let Some(decoded) = decode_one_entity(entity) {
                out.push_str(decoded);
                rest = &rest[semi + 1..];
                continue;
            } else if let Some(ch) = decode_numeric_entity(entity) {
                out.push(ch);
                rest = &rest[semi + 1..];
                continue;
            }
        }
        out.push('&');
    }
    out.push_str(rest);
    out
}

fn decode_one_entity(entity: &str) -> Option<&'static str> {
    Some(match entity {
        "amp" => "&",
        "lt" => "<",
        "gt" => ">",
        "quot" => "\"",
        "apos" | "#39" => "'",
        "nbsp" => "\u{00a0}",
        "ndash" => "–",
        "mdash" => "—",
        "hellip" => "…",
        "lsquo" => "‘",
        "rsquo" => "’",
        "ldquo" => "“",
        "rdquo" => "”",
        "copy" => "©",
        "trade" => "™",
        "reg" => "®",
        "bull" => "•",
        "middot" => "·",
        _ => return None,
    })
}

fn decode_numeric_entity(entity: &str) -> Option<char> {
    let rest = entity.strip_prefix('#')?;
    let code = if let Some(hex) = rest.strip_prefix(['x', 'X']) {
        u32::from_str_radix(hex, 16).ok()?
    } else {
        rest.parse::<u32>().ok()?
    };
    char::from_u32(code)
}

#[derive(Default)]
struct Excerpt {
    chars: Vec<(char, Style)>,
    newlines: usize,
    pending_breaks: usize,
    pending_space: bool,
    truncated: bool,
}

impl Excerpt {
    fn line_break(&mut self, count: usize) {
        self.pending_breaks = self.pending_breaks.max(count);
    }

    fn push(&mut self, ch: char, style: Style) {
        if self.chars.len() >= MAX_CHARS || (ch == '\n' && self.newlines >= MAX_LINES - 1) {
            self.truncated = true;
        } else if !self.truncated {
            self.newlines += usize::from(ch == '\n');
            self.chars.push((ch, style));
        }
    }

    fn text(&mut self, text: &str, style: Style, preformatted: bool) {
        for ch in text.chars() {
            if self.truncated {
                return;
            }
            if !preformatted && ch.is_whitespace() {
                self.pending_space = true;
                continue;
            }
            if ch.is_control() && !(preformatted && matches!(ch, '\n' | '\t')) {
                continue;
            }
            if !self.chars.is_empty() {
                if self.pending_breaks > 0 {
                    let existing = self
                        .chars
                        .iter()
                        .rev()
                        .take_while(|(ch, _)| *ch == '\n')
                        .count();
                    for _ in existing..self.pending_breaks {
                        self.push('\n', Style::default());
                    }
                } else if self.pending_space {
                    self.push(' ', style);
                }
            }
            self.pending_breaks = 0;
            self.pending_space = false;
            if ch == '\t' {
                for _ in 0..4 {
                    self.push(' ', style);
                }
            } else {
                self.push(ch, style);
            }
        }
    }

    fn finish(mut self) -> String {
        while self.chars.last().is_some_and(|(ch, _)| ch.is_whitespace()) {
            self.chars.pop();
        }
        if self.truncated {
            if self.chars.len() == MAX_CHARS {
                self.chars.pop();
            }
            let style = self
                .chars
                .last()
                .map(|(_, style)| *style)
                .unwrap_or_default();
            self.chars.push(('…', style));
        }
        let mut output = Markup::new();
        let mut run = String::new();
        let mut current = Style::default();
        for &(ch, style) in &self.chars {
            if style != current {
                output += Markup::styled(Markup::text(&run), current.markup());
                run.clear();
                current = style;
            }
            run.push(ch);
        }
        output += Markup::styled(Markup::text(&run), current.markup());
        if output.as_str().len() > MAX_MARKUP_BYTES {
            output = Markup::text(self.chars.iter().map(|(ch, _)| ch).collect::<String>());
        }
        output.into_string()
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn visible(markup: &str) -> String {
        let mut chars = markup.chars().peekable();
        let mut text = String::new();
        while let Some(ch) = chars.next() {
            if ch == '#' && chars.peek() == Some(&'#') {
                chars.next();
                text.push('#');
            } else if ch == '#' && chars.peek() == Some(&'[') {
                for ch in chars.by_ref() {
                    if ch == ']' {
                        break;
                    }
                }
            } else {
                text.push(ch);
            }
        }
        text
    }

    #[test]
    fn opening_paragraphs_headings_lists_and_quotes_remain_readable() {
        let html = "<h2>Opening</h2><p>First <strong>important</strong> paragraph.</p><p>Second <em>thought</em>.</p><ul><li>One</li><li>Two</li></ul><blockquote>A quote</blockquote>";
        let markup = render(html);
        assert_eq!(
            visible(&markup),
            "Opening\n\nFirst important paragraph.\n\nSecond thought.\n\n• One\n• Two\n\n│ A quote"
        );
        assert!(markup.contains("bold"));
        assert!(markup.contains("italics"));
    }

    #[test]
    fn preformatted_code_retains_indentation_and_line_breaks() {
        assert_eq!(
            visible(&render(
                "<p>Example <code>x &lt; y</code>:</p><pre><code>fn main() {\n    run();\n}</code></pre>"
            )),
            "Example x < y:\n\nfn main() {\n    run();\n}"
        );
    }

    #[test]
    fn whitespace_entities_and_hidden_content_are_normalized() {
        assert_eq!(
            render("<style>bad</style><script>bad</script><template><p>bad</p></template>"),
            ""
        );
        assert_eq!(
            visible(&render(
                "<p> Hello&nbsp;\n world &amp; <span>friends</span>! </p><div> Next<br>line </div>"
            )),
            "Hello world & friends!\n\nNext\nline"
        );
    }

    #[test]
    fn ordered_lists_use_their_start_number() {
        assert_eq!(
            visible(&render("<ol start=3><li>Third</li><li>Fourth</li></ol>")),
            "3. Third\n4. Fourth"
        );
    }

    #[test]
    fn paragraphs_inside_lists_and_quotes_stay_with_their_prefix() {
        assert_eq!(
            visible(&render(
                "<ul><li><p>Item</p></li></ul><blockquote><p>Quote</p></blockquote>"
            )),
            "• Item\n\n│ Quote"
        );
    }

    #[test]
    fn deeply_nested_html_is_walked_without_recursion() {
        assert_eq!(
            render(&format!(
                "{}Opening{}",
                "<div>".repeat(4000),
                "</div>".repeat(4000)
            )),
            "Opening"
        );
    }

    #[test]
    fn pathological_styling_stays_within_inline_popup_byte_budget() {
        let markup = render(&"<b>🦀</b>x".repeat(450));
        assert!(markup.len() <= MAX_MARKUP_BYTES);
        assert_eq!(visible(&markup), "🦀x".repeat(450));
    }

    #[test]
    fn truncation_is_unicode_safe_and_closes_styles() {
        let markup = render(&format!("<strong>{}</strong>", "é".repeat(1000)));
        let text = visible(&markup);
        assert_eq!(text.chars().count(), 900);
        assert!(text.ends_with('…'));
        assert!(markup.ends_with("#[default]"));
        assert_eq!(visible(&render(&"é".repeat(900))), "é".repeat(900));
    }

    #[test]
    fn excerpt_has_at_most_twelve_lines_and_marks_omitted_content() {
        let markup = render(&"<p>A paragraph.</p>".repeat(20));
        let text = visible(&markup);
        assert!(text.lines().count() <= 12);
        assert!(text.ends_with('…'));
        assert_eq!(render("<p>Complete.</p>"), "Complete.");
    }

    #[test]
    fn external_markup_and_terminal_controls_cannot_escape_text() {
        let markup = render("<p>#[bold] #{E:secret} #(command) \u{1b}[31mred\u{7}\u{9b}hide</p>");
        assert!(markup.contains("##[bold] ##{E:secret} ##(command)"));
        assert!(!markup.chars().any(|ch| ch.is_control() && ch != '\n'));
        assert!(visible(&markup).contains("#[bold] #{E:secret} #(command)"));
    }

    #[test]
    fn nested_emphasis_restores_the_outer_style() {
        let markup = render("<strong>Bold <em>both</em> still bold</strong> plain");
        assert_eq!(visible(&markup), "Bold both still bold plain");
        assert!(markup.contains("#[default]#[bold] still bold"));
    }
}
