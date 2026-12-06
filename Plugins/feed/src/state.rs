use crate::feed::{self, Article};
use flash_plugin::status::StatusValue;
use flash_plugin::{Color, Markup, Preview, Published, StatusCarousel, StatusSegment, Style};
use std::time::Duration;
use url::Url;

/// The latest articles from the feed, published as one host-rotated carousel:
/// Flash owns the cadence and the visible line, the plugin only republishes
/// when the set changes.
pub(crate) struct State {
    cycle: Duration,
    articles: Vec<Article>,
    published: Published<Segments>,
}

/// The two segments the plugin owns. Both are the rotating headlines and
/// nothing else: the template writes the name (`#[label]aggr`) and chooses
/// the hover. `summary` keeps the archive and source links plus the inline
/// article preview. `label` is one link to the feed item and has no preview,
/// so a `#[popup=…]` around it is the whole hover.
#[derive(Clone, Debug, PartialEq)]
pub(crate) struct Segments {
    pub(crate) summary: StatusSegment,
    pub(crate) label: StatusSegment,
}

impl State {
    pub(crate) fn new(cycle: Duration) -> Self {
        Self {
            cycle,
            articles: Vec::new(),
            published: Published::new(),
        }
    }

    /// Apply one refresh tick: a successful fetch replaces the articles (an
    /// empty feed clears the segments), while a failed fetch keeps the last
    /// good ones untouched.
    pub(crate) fn refresh(&mut self, articles: Result<Vec<Article>, ()>) -> Option<Segments> {
        if let Ok(articles) = articles {
            self.articles = articles;
        }
        self.publish()
    }

    fn publish(&mut self) -> Option<Segments> {
        let segments = if self.articles.is_empty() {
            Segments {
                summary: StatusSegment::Value(StatusValue::empty()),
                label: StatusSegment::Value(StatusValue::empty()),
            }
        } else {
            Segments {
                summary: StatusSegment::Carousel(StatusCarousel::new(
                    self.articles.iter().map(render),
                    self.cycle,
                )),
                label: StatusSegment::Carousel(StatusCarousel::new(
                    self.articles.iter().map(render_label),
                    self.cycle,
                )),
            }
        };
        self.published.update(segments).cloned()
    }
}

/// One carousel line: the elastic linked title, the item's source, and the
/// outbound arrow, sharing one article preview.
pub(crate) fn render(article: &Article) -> StatusValue {
    let original = Url::parse(&article.original_url).expect("validated article URL");
    let source = Markup::text(&article.source);
    let mut origin = original.clone();
    origin.set_path("/");
    origin.set_query(None);
    origin.set_fragment(None);
    let title = Markup::text(feed::truncate(&article.title, 160));
    let mut preview = Preview::new().raw(Markup::styled(
        title.clone(),
        Style::fg(Color::ACCENT).bold(),
    ));
    if !article.preview.is_empty() {
        preview = preview.blank().raw(&article.preview);
    }
    let row = Markup::raw(format!(
        "{title} {source} #[fg={accent}]{outbound}#[fg={muted}]",
        muted = Color::MUTED,
        accent = Color::ACCENT,
        title = Markup::link(
            Markup::raw("#[shrink]") + title + "#[noshrink]",
            &article.url
        ),
        source = Markup::link(format!("({source})"), origin.as_str()),
        outbound = Markup::link("↗", &article.original_url),
    ));
    StatusValue::text(row).with_preview(preview)
}

/// One popup-free carousel line: the elastic title and its source form a
/// single link to the feed item, with no outbound arrow and no inline
/// preview. The plugin owns the item URL. The template owns the section name,
/// its colour, and the hover, and a link around the whole segment addresses
/// the feed rather than any one item.
pub(crate) fn render_label(article: &Article) -> StatusValue {
    let source = Markup::text(&article.source);
    let title = Markup::text(feed::truncate(&article.title, 160));
    let row = Markup::raw(format!("#[shrink]{title}#[noshrink] ({source})"));
    StatusValue::text(Markup::link(row, &article.url))
}

#[cfg(test)]
mod tests {
    use super::*;

    fn article(name: &str) -> Article {
        Article {
            title: name.into(),
            url: format!("https://aggr.example/{name}"),
            original_url: "https://www.source.example/original".into(),
            source: "source.example".into(),
            preview: "A preview".into(),
        }
    }

    fn carousel(segments: Option<Segments>) -> StatusCarousel {
        match segments.map(|segments| segments.summary) {
            Some(StatusSegment::Carousel(carousel)) => carousel,
            other => panic!("expected a carousel, got {other:?}"),
        }
    }

    fn label_carousel(segments: Option<Segments>) -> StatusCarousel {
        match segments.map(|segments| segments.label) {
            Some(StatusSegment::Carousel(carousel)) => carousel,
            other => panic!("expected a carousel, got {other:?}"),
        }
    }

    fn cleared() -> Option<Segments> {
        Some(Segments {
            summary: StatusSegment::Value(StatusValue::empty()),
            label: StatusSegment::Value(StatusValue::empty()),
        })
    }

    #[test]
    fn refresh_publishes_articles_as_one_host_carousel_and_failures_keep_last_good() {
        let articles: Vec<_> = ["A", "B", "C"].into_iter().map(article).collect();
        let mut state = State::new(Duration::from_secs(30));
        let published = carousel(state.refresh(Ok(articles.clone())));
        assert_eq!(
            published.lines,
            articles.iter().map(render).collect::<Vec<_>>()
        );
        assert_eq!(published.cycle, Duration::from_secs(30));
        assert_eq!(published.prefix.as_str(), "");
        assert_eq!(state.refresh(Ok(articles.clone())), None);
        assert_eq!(state.refresh(Err(())), None);
        let reordered: Vec<_> = articles.iter().rev().cloned().collect();
        assert_eq!(
            carousel(state.refresh(Ok(reordered.clone()))).lines,
            reordered.iter().map(render).collect::<Vec<_>>()
        );
    }

    #[test]
    fn valid_empty_refresh_clears_status() {
        let mut state = State::new(Duration::from_secs(30));
        state.refresh(Ok(vec![article("A")]));
        assert_eq!(state.refresh(Ok(vec![])), cleared());
        assert_eq!(state.refresh(Err(())), None);
    }

    #[test]
    fn label_mirrors_the_summary_carousel_with_one_item_link_and_no_preview() {
        let articles: Vec<_> = ["A", "B"].into_iter().map(article).collect();
        let mut state = State::new(Duration::from_secs(30));
        let published = state.refresh(Ok(articles.clone()));
        let summary = carousel(published.clone());
        let label = label_carousel(published);
        assert_eq!(label.cycle, summary.cycle);
        assert_eq!(label.prefix, summary.prefix);
        assert_eq!(
            label.lines,
            articles.iter().map(render_label).collect::<Vec<_>>()
        );
        for (line, source) in label.lines.iter().zip(&articles) {
            let rendered = line.visible.as_str();
            // Title and domain share one link to the feed item; the arrow and
            // the inline preview are gone, so hover belongs to the template.
            assert_eq!(
                rendered.matches("#[link=").count(),
                1,
                "title and domain must form a single clickable link"
            );
            assert!(rendered.contains(&format!("#[link={}]", source.url)));
            assert!(!rendered.contains("\u{2197}"));
            assert!(line.preview.is_none());
        }
    }

    #[test]
    fn line_preserves_archive_source_links_popup_and_escaped_text() {
        let mut item = article("#[fg=red]Title");
        item.url = "https://aggr.example/a,b]#[bold]".into();
        item.preview = crate::preview::render("Text #[bold]injection");
        let line = render(&item).render().unwrap();
        assert!(line.starts_with("#[popup=inline:"));
        assert!(line.ends_with("#[nopopup]"));
        assert!(line.contains("#[link=https://aggr.example/a%2Cb%5D#%5Bbold%5D]"));
        assert!(line.contains("#[shrink]##[fg=red]Title#[noshrink]"));
        assert!(line.contains("(source.example)"));
        assert!(line.contains("#[link=https://www.source.example/original]"));
        assert!(line.contains("↗"));
        assert!(line.contains("%23%23%5Bbold%5Dinjection"));
    }

    #[test]
    fn both_lines_name_the_feed_source_as_escaped_text() {
        let mut item = article("Title");
        item.source = "youtube.com/@Channel #[bold]".into();
        for line in [render(&item), render_label(&item)] {
            let line = line.render().unwrap();
            assert!(line.contains("(youtube.com/@Channel ##[bold])"), "{line}");
            assert!(!line.contains("source.example)"), "{line}");
        }
    }

    #[test]
    fn line_preview_keeps_its_structure_after_the_title() {
        let mut item = article("Title");
        item.preview = crate::preview::render(
            "<h2>Opening</h2><p>First paragraph.</p><p>Second paragraph.</p>",
        );
        let line = render(&item).render().unwrap();
        let (row, suffix) = line.split_once("#[nopopup]").unwrap();
        assert!(suffix.is_empty());
        assert!(row.contains("Title"));
        let (marker, _) = row.split_once(']').unwrap();
        assert!(marker.contains("Opening"));
        assert!(marker.contains("First"));
    }
}
