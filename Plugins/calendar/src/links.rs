//! Meeting-link extractor for calendar events (Zoom, Meet, Teams, Webex,
//! Around, Whereby, FaceTime, Slack huddle, Jitsi, GoTo, Chime, plus generic
//! web URL fallback). Zero `unsafe`.

use std::sync::LazyLock;

use regex::Regex;

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct MeetingLink {
    pub service: String,
    pub url: String,
    pub app_url: Option<String>,
}

struct Rule {
    service: &'static str,
    regex: Regex,
    filter: Option<fn(&str) -> bool>,
    app_url: Option<fn(&str) -> Option<String>>,
}

const BODY: &str = r#"[^\s<>"'()\[\]{}]+"#;
const MAX_UNWRAP_DEPTH: usize = 4;
const SAFELINKS_SUFFIX: &str = ".safelinks.protection.outlook.com";

static WEB_URL_REGEX: LazyLock<Regex> =
    LazyLock::new(|| Regex::new(&format!(r"(?i)https?://{BODY}")).expect("valid web url regex"));

static RULES: LazyLock<Vec<Rule>> = LazyLock::new(|| {
    let compile = |pat: String| Regex::new(&format!("(?i){pat}")).expect("valid meeting regex");
    vec![
        Rule {
            service: "Zoom",
            regex: compile(format!(
                r"https?://(?:[a-z0-9-]+\.)*zoom(?:gov)?\.(?:us|com)/(?:j|my|w|s|wc/join)/{BODY}"
            )),
            filter: None,
            app_url: Some(zoom_app_url),
        },
        Rule {
            service: "Zoom",
            regex: compile(format!(r"zoom(?:mtg|us)://{BODY}")),
            filter: None,
            app_url: None,
        },
        Rule {
            service: "Google Meet",
            regex: compile(format!(
                r"https?://meet\.google\.com/(?:lookup/)?[a-z0-9_-]+(?:\?{BODY})?"
            )),
            filter: None,
            app_url: None,
        },
        Rule {
            service: "Microsoft Teams",
            regex: compile(format!(
                r"https?://teams\.(?:microsoft|live)\.com/(?:l/meetup-join|meet|v2)/{BODY}"
            )),
            filter: None,
            app_url: Some(teams_app_url),
        },
        Rule {
            service: "Microsoft Teams",
            regex: compile(format!(r"msteams:/{BODY}")),
            filter: None,
            app_url: None,
        },
        Rule {
            service: "Webex",
            regex: compile(format!(r"https?://(?:[a-z0-9-]+\.)+webex\.com/{BODY}")),
            filter: Some(|matched| {
                let Some((_, rest)) = matched.split_once("://") else {
                    return false;
                };
                let lower = rest.to_ascii_lowercase();
                !lower.starts_with("help.") && !lower.starts_with("www.")
            }),
            app_url: None,
        },
        Rule {
            service: "Around",
            regex: compile(format!(r"https?://(?:meet\.)?around\.co/{BODY}")),
            filter: None,
            app_url: None,
        },
        Rule {
            service: "Whereby",
            regex: compile(format!(r"https?://(?:[a-z0-9-]+\.)?whereby\.com/{BODY}")),
            filter: None,
            app_url: None,
        },
        Rule {
            service: "FaceTime",
            regex: compile(format!(r"https?://facetime\.apple\.com/join{BODY}")),
            filter: None,
            app_url: None,
        },
        Rule {
            service: "FaceTime",
            regex: compile(format!(r"facetime(?:-audio)?://{BODY}")),
            filter: None,
            app_url: None,
        },
        Rule {
            service: "Slack huddle",
            regex: compile(format!(r"https?://app\.slack\.com/huddle/{BODY}")),
            filter: None,
            app_url: None,
        },
        Rule {
            service: "Jitsi Meet",
            regex: compile(format!(r"https?://meet\.jit\.si/{BODY}")),
            filter: None,
            app_url: None,
        },
        Rule {
            service: "GoTo Meeting",
            regex: compile(format!(
                r"https?://(?:(?:global|www)\.gotomeeting\.com/join|meet\.goto\.com|(?:www\.)?gotomeet\.me)/{BODY}"
            )),
            filter: None,
            app_url: None,
        },
        Rule {
            service: "Amazon Chime",
            regex: compile(format!(r"https?://chime\.aws/{BODY}")),
            filter: None,
            app_url: None,
        },
    ]
});

pub fn find_meeting_link(
    url: Option<&str>,
    location: Option<&str>,
    notes_links: &[String],
) -> Option<MeetingLink> {
    if let Some(u) = url.filter(|s| !s.is_empty())
        && let Some(found) = find_in(u)
    {
        return Some(found);
    }
    if let Some(loc) = location.filter(|s| !s.is_empty())
        && let Some(found) = find_in(loc)
    {
        return Some(found);
    }
    if !notes_links.is_empty() {
        let joined = notes_links.join("\n");
        if let Some(found) = find_in(&joined) {
            return Some(found);
        }
    }
    if let Some(u) = url
        && is_web(u)
    {
        let unwrapped = unwrap_redirect(u);
        return Some(generic(&unwrapped));
    }
    if let Some(loc) = location {
        let trimmed = loc.trim();
        if !trimmed.is_empty()
            && !trimmed.chars().any(char::is_whitespace)
            && is_web(trimmed)
            && host_of(trimmed).is_some()
        {
            let unwrapped = unwrap_redirect(trimmed);
            return Some(generic(&unwrapped));
        }
    }
    None
}

fn find_in(raw: &str) -> Option<MeetingLink> {
    let whitespace_normalized: String = raw
        .chars()
        .map(|c| if c.is_whitespace() { ' ' } else { c })
        .collect();
    let normalized = unwrap_redirects_in_text(&whitespace_normalized);
    let mut best: Option<(usize, usize, MeetingLink)> = None;

    for (rule_index, rule) in RULES.iter().enumerate() {
        let mut offset = 0usize;
        while offset < normalized.len() {
            let Some(m) = rule.regex.find(&normalized[offset..]) else {
                break;
            };
            let start = offset + m.start();
            if let Some((best_start, _, _)) = &best
                && start >= *best_start
            {
                break;
            }
            let matched = m.as_str();
            if let Some(filter) = rule.filter
                && !filter(matched)
            {
                let next_char_len = normalized[start..]
                    .chars()
                    .next()
                    .map(char::len_utf8)
                    .unwrap_or(1);
                offset = start + next_char_len;
                continue;
            }
            let cleaned = clean(matched);
            let app_url = rule.app_url.and_then(|f| f(&cleaned));
            best = Some((
                start,
                rule_index,
                MeetingLink {
                    service: rule.service.to_owned(),
                    url: cleaned,
                    app_url,
                },
            ));
            break;
        }
    }

    best.map(|(_, _, link)| link)
}

fn clean(text: &str) -> String {
    let mut result = text.replace("&amp;", "&");
    while matches!(
        result.chars().last(),
        Some('.' | ',' | ';' | ':' | '!' | '?')
    ) {
        result.pop();
    }
    result
}

/// Replaces Outlook SafeLinks and Google `/url` redirect wrappers embedded in
/// `text` with their percent-decoded `http(s)://` target URLs so meeting rules
/// match the real destination.
fn unwrap_redirects_in_text(text: &str) -> String {
    WEB_URL_REGEX
        .replace_all(text, |caps: &regex::Captures<'_>| {
            let raw = &caps[0];
            let cleaned = clean(raw);
            let unwrapped = unwrap_redirect(&cleaned);
            if unwrapped != cleaned {
                unwrapped
            } else {
                raw.to_owned()
            }
        })
        .into_owned()
}

fn unwrap_redirect(url: &str) -> String {
    let mut current = clean(url);
    for _ in 0..MAX_UNWRAP_DEPTH {
        let Some(next) = unwrap_redirect_once(&current) else {
            break;
        };
        if next == current {
            break;
        }
        current = next;
    }
    current
}

fn unwrap_redirect_once(url: &str) -> Option<String> {
    let host = host_of(url)?.to_ascii_lowercase();
    let (_, after_scheme) = url.split_once("://")?;
    let path_and_query = &after_scheme[after_scheme.find(['/', '?'])?..];
    let without_frag = path_and_query.split('#').next().unwrap_or("");
    let (path, query) = without_frag.split_once('?')?;

    let candidate_keys: &[&str] =
        if host.len() > SAFELINKS_SUFFIX.len() && host.ends_with(SAFELINKS_SUFFIX) {
            &["url"]
        } else if (host == "google.com" || host == "www.google.com")
            && path.eq_ignore_ascii_case("/url")
        {
            &["q", "url"]
        } else {
            return None;
        };

    let raw_target = candidate_keys
        .iter()
        .find_map(|key| query_param(query, key))?;
    let decoded = percent_decode(raw_target)?;
    let decoded_clean = clean(decoded.trim());
    (is_web(&decoded_clean) && host_of(&decoded_clean).is_some()).then_some(decoded_clean)
}

fn query_param<'a>(query: &'a str, key: &str) -> Option<&'a str> {
    for pair in query.split('&') {
        if let Some((k, v)) = pair.split_once('=')
            && k.eq_ignore_ascii_case(key)
            && !v.is_empty()
        {
            return Some(v);
        }
    }
    None
}

fn hex_value(byte: u8) -> Option<u8> {
    match byte {
        b'0'..=b'9' => Some(byte - b'0'),
        b'a'..=b'f' => Some(byte - b'a' + 10),
        b'A'..=b'F' => Some(byte - b'A' + 10),
        _ => None,
    }
}

fn percent_decode(input: &str) -> Option<String> {
    let bytes = input.as_bytes();
    let mut out = Vec::with_capacity(bytes.len());
    let mut i = 0;
    while i < bytes.len() {
        if bytes[i] == b'%' {
            let hi = hex_value(*bytes.get(i + 1)?)?;
            let lo = hex_value(*bytes.get(i + 2)?)?;
            out.push((hi << 4) | lo);
            i += 3;
        } else {
            out.push(bytes[i]);
            i += 1;
        }
    }
    String::from_utf8(out).ok()
}

fn is_web(url: &str) -> bool {
    let Some((scheme, rest)) = url.split_once("://") else {
        return false;
    };
    !rest.is_empty()
        && (scheme.eq_ignore_ascii_case("http") || scheme.eq_ignore_ascii_case("https"))
}

fn host_of(url: &str) -> Option<&str> {
    let (_, after_scheme) = url.split_once("://")?;
    let authority_end = after_scheme
        .find(['/', '?', '#'])
        .unwrap_or(after_scheme.len());
    let mut authority = &after_scheme[..authority_end];
    if let Some((_, after_at)) = authority.rsplit_once('@') {
        authority = after_at;
    }
    if let Some((host, port)) = authority.rsplit_once(':')
        && !port.is_empty()
        && port.chars().all(|c| c.is_ascii_digit())
    {
        authority = host;
    }
    (!authority.is_empty()).then_some(authority)
}

fn generic(url: &str) -> MeetingLink {
    let service = if let Some(mut h) = host_of(url) {
        if h.len() > 4 && h[..4].eq_ignore_ascii_case("www.") {
            h = &h[4..];
        }
        if h.is_empty() { url } else { h }
    } else {
        url
    };
    MeetingLink {
        service: service.to_owned(),
        url: url.to_owned(),
        app_url: None,
    }
}

pub fn zoom_app_url(url: &str) -> Option<String> {
    let host = host_of(url)?;
    let (_, after_scheme) = url.split_once("://")?;
    let slash_idx = after_scheme.find('/')?;
    let without_frag = after_scheme[slash_idx..].split('#').next().unwrap_or("");
    let (path, query) = match without_frag.split_once('?') {
        Some((p, q)) => (p, Some(q)),
        None => (without_frag, None),
    };
    let segments: Vec<&str> = path.split('/').filter(|s| !s.is_empty()).collect();
    if segments.len() != 2
        || !segments[0].eq_ignore_ascii_case("j")
        || segments[1].is_empty()
        || !segments[1].chars().all(|c| c.is_ascii_digit())
    {
        return None;
    }
    let mut deep = format!("zoommtg://{host}/join?action=join&confno={}", segments[1]);
    if let Some(q) = query {
        for param in q.split('&') {
            if param == "pwd" || param.starts_with("pwd=") {
                deep.push('&');
                deep.push_str(param);
            }
        }
    }
    Some(deep)
}

pub fn teams_app_url(url: &str) -> Option<String> {
    let (_, rest) = url.split_once(':')?;
    Some(format!("msteams:{rest}"))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn extracts_zoom_and_teams_deep_links() {
        let zoom = find_meeting_link(
            None,
            Some("Join https://us02web.zoom.us/j/123456789?pwd=abc."),
            &[],
        )
        .unwrap();
        assert_eq!(zoom.service, "Zoom");
        assert_eq!(zoom.url, "https://us02web.zoom.us/j/123456789?pwd=abc");
        assert_eq!(
            zoom.app_url.as_deref(),
            Some("zoommtg://us02web.zoom.us/join?action=join&confno=123456789&pwd=abc")
        );

        let teams = find_meeting_link(
            None,
            None,
            &["https://teams.microsoft.com/l/meetup-join/xyz".into()],
        )
        .unwrap();
        assert_eq!(teams.service, "Microsoft Teams");
        assert_eq!(
            teams.app_url.as_deref(),
            Some("msteams://teams.microsoft.com/l/meetup-join/xyz")
        );
    }

    #[test]
    fn skips_webex_help_and_falls_back_to_generic_web_url() {
        assert!(find_meeting_link(None, Some("See https://help.webex.com/guide"), &[]).is_none());
        let generic = find_meeting_link(Some("https://www.example.com/room"), None, &[]).unwrap();
        assert_eq!(generic.service, "example.com");
    }

    #[test]
    fn unwraps_outlook_safelinks_before_matching_meeting_services() {
        let safelink = "https://nam12.safelinks.protection.outlook.com/?url=https%3A%2F%2Fus02web.zoom.us%2Fj%2F987654321%3Fpwd%3Dsecret%2B1&amp;data=05%7C01&amp;sdata=abc";
        let found = find_meeting_link(None, Some(&format!("Join: {safelink}.")), &[]).unwrap();
        assert_eq!(found.service, "Zoom");
        assert_eq!(
            found.url,
            "https://us02web.zoom.us/j/987654321?pwd=secret+1"
        );
        assert_eq!(
            found.app_url.as_deref(),
            Some("zoommtg://us02web.zoom.us/join?action=join&confno=987654321&pwd=secret+1")
        );

        let teams = "https://eur01.safelinks.protection.outlook.com/?url=https%3A%2F%2Fteams.microsoft.com%2Fl%2Fmeetup-join%2Fabc%2F0";
        let found = find_meeting_link(None, None, &[teams.into()]).unwrap();
        assert_eq!(found.service, "Microsoft Teams");
        assert_eq!(found.url, "https://teams.microsoft.com/l/meetup-join/abc/0");
    }

    #[test]
    fn unwraps_google_redirects_and_nested_wrappers() {
        let google_q = "https://www.google.com/url?q=https%3A%2F%2Fmeet.google.com%2Fabc-defg-hij&sa=D&source=calendar";
        let found = find_meeting_link(None, None, &[google_q.into()]).unwrap();
        assert_eq!(found.service, "Google Meet");
        assert_eq!(found.url, "https://meet.google.com/abc-defg-hij");

        let google_apex_url =
            "https://google.com/url?url=https%3A%2F%2Ffacetime.apple.com%2Fjoin%23v%3D1%26p%3Dxyz";
        let found = find_meeting_link(Some(google_apex_url), None, &[]).unwrap();
        assert_eq!(found.service, "FaceTime");
        assert_eq!(found.url, "https://facetime.apple.com/join#v=1&p=xyz");

        // Nested SafeLink wrapping a Google redirect.
        let nested = "https://nam01.safelinks.protection.outlook.com/?url=https%3A%2F%2Fwww.google.com%2Furl%3Fq%3Dhttps%253A%252F%252Fmeet.google.com%252Fxyz-uvwx-rst";
        let found = find_meeting_link(None, None, &[nested.into()]).unwrap();
        assert_eq!(found.service, "Google Meet");
        assert_eq!(found.url, "https://meet.google.com/xyz-uvwx-rst");
    }

    #[test]
    fn redirect_wrappers_to_non_meeting_or_invalid_urls_do_not_false_positive() {
        let doc = "https://www.google.com/url?q=https%3A%2F%2Fdocs.example.com%2Fagenda&sa=D";
        assert!(find_meeting_link(None, None, &[doc.into()]).is_none());
        let generic = find_meeting_link(Some(doc), None, &[]).unwrap();
        assert_eq!(generic.service, "docs.example.com");
        assert_eq!(generic.url, "https://docs.example.com/agenda");

        let bad_pct = "https://nam12.safelinks.protection.outlook.com/?url=https%3A%2F%2Fmeet.google.com%2F%ZZ";
        assert!(find_meeting_link(None, None, &[bad_pct.into()]).is_none());

        let js_scheme = "https://www.google.com/url?q=javascript%3Aalert(1)";
        assert!(find_meeting_link(None, None, &[js_scheme.into()]).is_none());

        let non_redirect_path =
            "https://www.google.com/urls?q=https%3A%2F%2Fmeet.google.com%2Fabc-defg-hij";
        assert!(find_meeting_link(None, None, &[non_redirect_path.into()]).is_none());
    }
}
