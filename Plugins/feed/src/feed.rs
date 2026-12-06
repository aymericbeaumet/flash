use std::collections::HashSet;

use chrono::DateTime;
use roxmltree::{Document, Node, ParsingOptions};
use url::Url;

/// The most a feed weighs: what the manifest's `fetch_limits` has the host
/// accept.
pub(crate) const MAX_BYTES: usize = 4 * 1024 * 1024;
const MAX_ITEMS: usize = 2000;
pub(crate) const MAX_PUBLISHED_ITEMS: usize = 200;

#[derive(Clone, Debug, Eq, PartialEq)]
pub(crate) struct Article {
    pub title: String,
    pub url: String,
    pub original_url: String,
    // The item's RSS `<source>`, or the original link's host when it names none.
    pub source: String,
    // Rich status text with external content already escaped by preview::render.
    pub preview: String,
}

struct ParsedItem<'a> {
    node: Node<'a, 'a>,
    title: String,
    url: String,
    original_url: String,
    source: String,
    published_at: i64,
}

pub(crate) fn parse(xml: &str, now: i64, max_items: usize) -> Result<Vec<Article>, &'static str> {
    if xml.len() > MAX_BYTES {
        return Err("feed exceeds byte limit");
    }
    let doc = Document::parse_with_options(
        xml,
        ParsingOptions {
            nodes_limit: 100_000,
            ..ParsingOptions::default()
        },
    )
    .map_err(|_| "invalid feed XML")?;
    let root = doc.root_element();
    if !root.has_tag_name("rss") {
        return Err("expected RSS feed");
    }
    let channel = root
        .children()
        .find(|node| node.has_tag_name("channel"))
        .ok_or("missing RSS channel")?;
    let items: Vec<_> = channel
        .children()
        .filter(|node| node.has_tag_name("item"))
        .collect();
    if items.len() > MAX_ITEMS {
        return Err("feed exceeds item limit");
    }
    let mut parsed: Vec<_> = items
        .into_iter()
        .filter_map(|node| parse_item(node, now))
        .collect();
    parsed.sort_by(|a, b| {
        b.published_at
            .cmp(&a.published_at)
            .then_with(|| a.url.cmp(&b.url))
            .then_with(|| a.title.cmp(&b.title))
    });
    let mut seen = HashSet::new();
    parsed.retain(|item| seen.insert(item.url.clone()));
    parsed.truncate(max_items);
    let articles = parsed
        .into_iter()
        .map(|item| {
            let content = item
                .node
                .children()
                .find(|child| {
                    child.has_tag_name(("http://purl.org/rss/1.0/modules/content/", "encoded"))
                })
                .and_then(|child| child.text());
            let mut preview = crate::preview::render(content.unwrap_or_default());
            if preview.is_empty() {
                preview = crate::preview::render(
                    child_text(item.node, "description").unwrap_or_default(),
                );
            }
            Article {
                title: item.title,
                url: item.url,
                original_url: item.original_url,
                source: item.source,
                preview,
            }
        })
        .collect();
    Ok(articles)
}

fn child_text<'a>(node: Node<'a, '_>, tag: &str) -> Option<&'a str> {
    node.children()
        .find(|child| child.has_tag_name(tag))?
        .text()
}

fn parse_item<'a>(node: Node<'a, 'a>, now: i64) -> Option<ParsedItem<'a>> {
    let published_at = DateTime::parse_from_rfc2822(child_text(node, "pubDate")?.trim())
        .ok()?
        .timestamp();
    if published_at > now {
        return None;
    }
    let title = truncate(
        &child_text(node, "title")?
            .split_whitespace()
            .collect::<Vec<_>>()
            .join(" "),
        1000,
    );
    if title.is_empty() {
        return None;
    }
    let url = web_url(child_text(node, "link")?)?.to_string();
    let original_url = node
        .children()
        .filter(|child| child.has_tag_name(("http://www.w3.org/2005/Atom", "link")))
        .find(|child| child.attribute("rel") == Some("via"))
        .and_then(|child| child.attribute("href"))
        .and_then(web_url)
        .map(|url| url.to_string())
        .unwrap_or_else(|| url.clone());
    let source = truncate(
        &child_text(node, "source")
            .unwrap_or_default()
            .split_whitespace()
            .collect::<Vec<_>>()
            .join(" "),
        80,
    );
    let source = if source.is_empty() {
        let host = web_url(&original_url)?.host_str()?.to_string();
        host.strip_prefix("www.").unwrap_or(&host).to_string()
    } else {
        source
    };
    Some(ParsedItem {
        node,
        title,
        url,
        original_url,
        source,
        published_at,
    })
}

pub(crate) fn web_url(value: &str) -> Option<Url> {
    let url = Url::parse(value.trim()).ok()?;
    (matches!(url.scheme(), "https" | "http")
        && url.host_str().is_some()
        && url.username().is_empty()
        && url.password().is_none())
    .then_some(url)
}

pub(crate) fn truncate(value: &str, max_chars: usize) -> String {
    if value.chars().count() <= max_chars {
        value.to_string()
    } else {
        let mut result: String = value.chars().take(max_chars.saturating_sub(1)).collect();
        result.push('…');
        result
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    const NOW: i64 = 1_783_598_400; // 2026-07-09 12:00 UTC

    fn document(items: &str) -> String {
        format!(
            r#"<rss version="2.0" xmlns:atom="http://www.w3.org/2005/Atom" xmlns:content="http://purl.org/rss/1.0/modules/content/"><channel><title>Feed</title>{items}</channel></rss>"#
        )
    }

    fn item(title: &str, url: &str, at: i64, extra: &str) -> String {
        let date = chrono::DateTime::from_timestamp(at, 0)
            .unwrap()
            .to_rfc2822();
        format!(
            "<item><title>{title}</title><link>{url}</link><pubDate>{date}</pubDate>{extra}</item>"
        )
    }

    #[test]
    fn rss_extracts_archive_original_and_html_preview() {
        let xml = document(&item(
            "Rust &amp; RSS",
            "https://aggr.example/article",
            NOW - 1,
            r#"<description>Fallback</description><content:encoded><![CDATA[<style>hide me</style><p>Read <b>this</b> &amp; that.</p><script>bad()</script>]]></content:encoded><atom:link rel="via" href="https://www.example.com/article"/>"#,
        ));
        let articles = parse(&xml, NOW, 20).unwrap();
        assert_eq!(
            articles,
            vec![Article {
                title: "Rust & RSS".into(),
                url: "https://aggr.example/article".into(),
                original_url: "https://www.example.com/article".into(),
                source: "example.com".into(),
                preview: crate::preview::render("<p>Read <b>this</b> &amp; that.</p>"),
            }]
        );
    }

    #[test]
    fn keeps_most_recent_items_beyond_24h_excludes_future_dedupes_and_respects_max_items() {
        let xml = document(
            &[
                item("WeekOld", "https://example.com/week", NOW - 7 * 86_400, ""),
                item(
                    "TwoDaysOld",
                    "https://example.com/two-days",
                    NOW - 48 * 3_600,
                    "",
                ),
                item("Future", "https://example.com/future", NOW + 1, ""),
                item("B", "https://example.com/b", NOW, ""),
                item(
                    "OlderThanDay",
                    "https://example.com/31h",
                    NOW - 31 * 3_600,
                    "",
                ),
                item("A", "https://example.com/a", NOW, ""),
                item("A", "https://example.com/a", NOW, ""),
            ]
            .concat(),
        );
        assert_eq!(
            parse(&xml, NOW, 20)
                .unwrap()
                .iter()
                .map(|a| a.title.as_str())
                .collect::<Vec<_>>(),
            ["A", "B", "OlderThanDay", "TwoDaysOld", "WeekOld"]
        );
        // Capping to max_items keeps only the newest N unique items.
        assert_eq!(
            parse(&xml, NOW, 3)
                .unwrap()
                .iter()
                .map(|a| a.title.as_str())
                .collect::<Vec<_>>(),
            ["A", "B", "OlderThanDay"]
        );
    }

    #[test]
    fn missing_dates_and_unsafe_urls_are_skipped_description_is_fallback() {
        let xml = document(
            &[
                "<item><title>No date</title><link>https://example.com</link></item>".into(),
                item("Unsafe", "javascript:alert(1)", NOW, ""),
                item(
                    "OK",
                    "https://example.com/item",
                    NOW,
                    "<description><![CDATA[<p>Hello&nbsp;world</p>]]></description>",
                ),
            ]
            .concat(),
        );
        let articles = parse(&xml, NOW, 20).unwrap();
        assert_eq!(articles.len(), 1);
        assert_eq!(articles[0].preview, "Hello world");
        assert_eq!(articles[0].original_url, articles[0].url);
    }

    #[test]
    fn rss_source_names_the_item_and_the_original_host_stands_in_without_one() {
        let xml = document(
            &[
                item(
                    "Named",
                    "https://aggr.example/named",
                    NOW,
                    r#"<atom:link rel="via" href="https://www.youtube.com/watch?v=1"/><source url="https://aggr.example/sources/a/rss.xml"> youtube.com/@Channel
                    </source>"#,
                ),
                item(
                    "Blank",
                    "https://aggr.example/blank",
                    NOW - 1,
                    r#"<atom:link rel="via" href="https://www.example.com/post"/><source url="https://aggr.example/rss.xml"> </source>"#,
                ),
                item("Bare", "https://example.org/bare", NOW - 2, ""),
            ]
            .concat(),
        );
        let sources: Vec<_> = parse(&xml, NOW, 20)
            .unwrap()
            .into_iter()
            .map(|article| article.source)
            .collect();
        assert_eq!(
            sources,
            ["youtube.com/@Channel", "example.com", "example.org"]
        );
    }

    #[test]
    fn malformed_xml_and_html_are_failures_valid_empty_rss_is_authoritative() {
        assert!(parse("<rss><channel>", NOW, 20).is_err());
        assert!(parse("<html><body>Not a feed</body></html>", NOW, 20).is_err());
        assert!(parse(&document(""), NOW, 20).unwrap().is_empty());
    }

    #[test]
    fn title_is_plain_xml_text_and_html_preview_preserves_unicode() {
        let xml = document(&item(
            "Rust Vec&lt;T&gt; &amp; C#",
            "https://example.com/a",
            NOW,
            &format!(
                "<description><![CDATA[<p>{}</p>]]></description>",
                "é".repeat(4000)
            ),
        ));
        let articles = parse(&xml, NOW, 20).unwrap();
        assert_eq!(articles[0].title, "Rust Vec<T> & C#");
        assert!(articles[0].preview.contains('é'));
        assert!(articles[0].preview.contains('…'));
        assert!(!articles[0].preview.contains('�'));
    }

    #[test]
    fn parser_rejects_oversized_input_and_excess_items() {
        assert!(parse(&" ".repeat(MAX_BYTES + 1), NOW, 20).is_err());
        assert!(parse(&document(&"<item/>".repeat(MAX_ITEMS + 1)), NOW, 20).is_err());
    }
}
