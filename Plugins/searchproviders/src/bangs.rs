//! The bang table: DuckDuckGo's list first, Kagi's community list for the
//! triggers DuckDuckGo lacks, each bang resolved locally to its site's URL.
//!
//! Kagi's snapshot is AOT-indexed at build time (`build.rs` -> `kagi_keys.bin`)
//! so `KAGI` lives entirely in `.rodata` with zero startup parse or heap allocation.

use std::borrow::Cow;
use std::cmp::Ordering;

use flash_plugin::{Item, ItemBuilder, ItemPriority};
use serde::Deserialize;

include!(concat!(env!("OUT_DIR"), "/kagi_meta.rs"));

pub const SOURCE: &str = "searchproviders.bangs";
const PLACEHOLDER: &str = "{{{s}}}";
const DUCKDUCKGO_ORIGIN: &str = "https://duckduckgo.com";
pub const MAX_BANGS: usize = 32_768;
pub const MAX_CATALOG_ROWS: usize = 10_000;
pub const MAX_LIST_BYTES: usize = 8 * 1024 * 1024;
const MAX_TRIGGER_BYTES: usize = 64;
const MAX_TEMPLATE_BYTES: usize = 4_096;
const MAX_TEXT_BYTES: usize = 256;

const KAGI_TEXT: &str = include_str!("../kagi-bangs.tsv");
const KAGI_KEYS_BIN: &[u8] = include_bytes!(concat!(env!("OUT_DIR"), "/kagi_keys.bin"));

/// The vendored Kagi snapshot, pre-indexed at build time in `.rodata` (zero startup work).
pub static KAGI: List = List::kagi_aot();

/// No list: the DuckDuckGo side before its first download.
pub static EMPTY: List = List::empty();

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Format(u8);

impl Format {
    const BASE_PATH: u8 = 1;
    const SNAP_DOMAIN: u8 = 2;
    const ENCODE: u8 = 4;
    const PLUS: u8 = 8;
    const DOMAIN: u8 = 16;

    pub const DUCKDUCKGO: Format = Format(Self::ENCODE | Self::DOMAIN);

    fn kagi(letters: &str) -> Option<Format> {
        if letters == "-" {
            return Some(Format(0));
        }
        if letters.is_empty() {
            return None;
        }
        letters.chars().try_fold(Format(0), |format, letter| {
            let bit = match letter {
                'b' => Self::BASE_PATH,
                'd' => Self::SNAP_DOMAIN,
                'e' => Self::ENCODE,
                'p' => Self::PLUS,
                _ => return None,
            };
            Some(Format(format.0 | bit))
        })
    }

    fn has(self, bit: u8) -> bool {
        self.0 & bit != 0
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Bang<'a> {
    pub trigger: &'a str,
    pub template: &'a str,
    pub name: &'a str,
    pub domain: &'a str,
    pub snap: &'a str,
    pub category: &'a str,
    pub subcategory: &'a str,
    pub pattern: &'a str,
    pub format: Format,
    pub rank: u64,
}

fn fold(text: &str) -> impl Iterator<Item = char> + '_ {
    text.chars().flat_map(char::to_lowercase)
}

fn cmp_folded(left: &str, right: &str) -> Ordering {
    fold(left).cmp(fold(right))
}

fn fields<const N: usize>(line: &str) -> Option<[&str; N]> {
    let mut out = [""; N];
    let mut parts = line.split('\t');
    for slot in &mut out {
        *slot = parts.next()?;
    }
    parts.next().is_none().then_some(out)
}

fn records(text: &str) -> impl Iterator<Item = (usize, &str)> {
    let base = text.as_ptr() as usize;
    text.lines()
        .filter(|line| !line.is_empty() && !line.starts_with('#'))
        .map(move |line| (line.as_ptr() as usize - base, line))
}

fn kagi_record(line: &str) -> Option<(Bang<'_>, &str)> {
    let [
        trigger,
        aliases,
        format,
        template,
        name,
        domain,
        snap,
        category,
        subcategory,
        pattern,
    ] = fields(line)?;
    let bang = Bang {
        trigger,
        template,
        name,
        domain,
        snap,
        category,
        subcategory,
        pattern,
        format: Format::kagi(format)?,
        rank: 0,
    };
    Some((bang, aliases))
}

fn duckduckgo_record(line: &str) -> Option<Bang<'_>> {
    let [trigger, rank, template, name, domain, category, subcategory] = fields(line)?;
    Some(Bang {
        trigger,
        template,
        name,
        domain,
        snap: "",
        category,
        subcategory,
        pattern: "",
        format: Format::DUCKDUCKGO,
        rank: rank.parse().ok()?,
    })
}

fn plain_text(value: &str, limit: usize) -> bool {
    value.len() <= limit && !value.chars().any(char::is_control)
}

fn valid_trigger(trigger: &str) -> bool {
    !trigger.is_empty()
        && trigger.len() <= MAX_TRIGGER_BYTES
        && !trigger.starts_with('#')
        && !trigger
            .chars()
            .any(|c| c.is_whitespace() || c.is_control() || c == '!')
}

fn valid(bang: &Bang) -> bool {
    valid_trigger(bang.trigger)
        && plain_text(bang.template, MAX_TEMPLATE_BYTES)
        && (bang.template.starts_with("https://") || bang.template.starts_with("http://"))
        && [
            bang.name,
            bang.domain,
            bang.snap,
            bang.category,
            bang.subcategory,
            bang.pattern,
        ]
        .into_iter()
        .all(|value| plain_text(value, MAX_TEXT_BYTES))
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum Shape {
    DuckDuckGo,
    Kagi,
}

#[derive(Clone, Copy, Debug)]
struct Key {
    start: u32,
    len: u32,
    line: u32,
}

#[derive(Debug)]
enum KeyStore {
    Static(&'static [u8]),
    Owned(Vec<Key>),
}

impl KeyStore {
    const ENTRY_BYTES: usize = 12;

    fn len(&self) -> usize {
        match self {
            Self::Static(bytes) => bytes.len() / Self::ENTRY_BYTES,
            Self::Owned(keys) => keys.len(),
        }
    }

    fn get(&self, index: usize) -> Option<Key> {
        match self {
            Self::Static(bytes) => {
                let off = index.checked_mul(Self::ENTRY_BYTES)?;
                let chunk = bytes.get(off..off + Self::ENTRY_BYTES)?;
                Some(Key {
                    start: u32::from_le_bytes(chunk[0..4].try_into().ok()?),
                    len: u32::from_le_bytes(chunk[4..8].try_into().ok()?),
                    line: u32::from_le_bytes(chunk[8..12].try_into().ok()?),
                })
            }
            Self::Owned(keys) => keys.get(index).copied(),
        }
    }
}

#[derive(Debug)]
pub struct List {
    text: Cow<'static, str>,
    shape: Shape,
    keys: KeyStore,
    dropped: usize,
}

impl List {
    pub const fn empty() -> List {
        List {
            text: Cow::Borrowed(""),
            shape: Shape::DuckDuckGo,
            keys: KeyStore::Static(&[]),
            dropped: 0,
        }
    }

    const fn kagi_aot() -> List {
        List {
            text: Cow::Borrowed(KAGI_TEXT),
            shape: Shape::Kagi,
            keys: KeyStore::Static(KAGI_KEYS_BIN),
            dropped: KAGI_DROPPED,
        }
    }

    pub fn duckduckgo(text: String) -> List {
        let mut keys = Vec::new();
        let mut dropped = 0;
        let body: &str = &text;
        let base = body.as_ptr() as usize;
        let offset = |part: &str| u32::try_from(part.as_ptr() as usize - base).ok();
        for (line, record) in records(body) {
            let Some(bang) = duckduckgo_record(record) else {
                dropped += 1;
                continue;
            };
            if !valid(&bang) {
                dropped += 1;
                continue;
            }
            let key = (|| {
                Some(Key {
                    start: offset(bang.trigger)?,
                    len: u32::try_from(bang.trigger.len()).ok()?,
                    line: u32::try_from(line).ok()?,
                })
            })();
            match key {
                Some(key) if valid_trigger(bang.trigger) => {
                    keys.push(key);
                }
                _ => dropped += 1,
            }
        }
        let key_text = |key: &Key| &body[key.start as usize..(key.start + key.len) as usize];
        keys.sort_by(|left, right| cmp_folded(key_text(left), key_text(right)));
        let before = keys.len();
        keys.dedup_by(|later, earlier| cmp_folded(key_text(later), key_text(earlier)).is_eq());
        dropped += before - keys.len();
        if keys.len() > MAX_BANGS {
            dropped += keys.len() - MAX_BANGS;
            keys.truncate(MAX_BANGS);
        }
        keys.shrink_to_fit();
        List {
            text: Cow::Owned(text),
            shape: Shape::DuckDuckGo,
            keys: KeyStore::Owned(keys),
            dropped,
        }
    }

    pub fn len(&self) -> usize {
        self.keys.len()
    }

    pub fn dropped(&self) -> usize {
        self.dropped
    }

    fn key_text(&self, key: Key) -> &str {
        &self.text[key.start as usize..(key.start + key.len) as usize]
    }

    fn bang(&self, key: Key) -> Option<Bang<'_>> {
        let line = self.text[key.line as usize..].lines().next()?;
        let mut bang = match self.shape {
            Shape::DuckDuckGo => duckduckgo_record(line)?,
            Shape::Kagi => kagi_record(line)?.0,
        };
        bang.trigger = self.key_text(key);
        Some(bang)
    }

    fn position(&self, trigger: &str) -> Option<usize> {
        let mut lo = 0usize;
        let mut hi = self.keys.len();
        while lo < hi {
            let mid = lo + (hi - lo) / 2;
            let key = self.keys.get(mid)?;
            match cmp_folded(self.key_text(key), trigger) {
                Ordering::Less => lo = mid + 1,
                Ordering::Greater => hi = mid,
                Ordering::Equal => return Some(mid),
            }
        }
        None
    }

    pub fn get(&self, trigger: &str) -> Option<Bang<'_>> {
        let key = self.keys.get(self.position(trigger)?)?;
        self.bang(key)
    }

    fn bangs(&self) -> impl Iterator<Item = Bang<'_>> {
        (0..self.keys.len()).filter_map(|i| self.bang(self.keys.get(i)?))
    }
}

#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct Counts {
    pub duckduckgo: usize,
    pub kagi: usize,
    pub dropped: usize,
}

#[derive(Debug)]
pub struct Table {
    duckduckgo: List,
    kagi: &'static List,
}

impl Default for Table {
    fn default() -> Table {
        Table::new(List::empty(), &EMPTY)
    }
}

impl Table {
    pub fn new(duckduckgo: List, kagi: &'static List) -> Table {
        Table { duckduckgo, kagi }
    }

    fn kagi_fills(&self) -> impl Iterator<Item = Bang<'_>> {
        self.kagi
            .bangs()
            .filter(|bang| self.duckduckgo.position(bang.trigger).is_none())
    }

    pub fn counts(&self) -> Counts {
        Counts {
            duckduckgo: self.duckduckgo.len(),
            kagi: self.kagi_fills().count(),
            dropped: self.duckduckgo.dropped() + self.kagi.dropped(),
        }
    }

    pub fn get(&self, trigger: &str) -> Option<Bang<'_>> {
        self.duckduckgo
            .get(trigger)
            .or_else(|| self.kagi.get(trigger))
    }

    pub fn resolve(&self, trigger: &str, query: &str) -> Result<String, &'static str> {
        if trigger.len() > MAX_TRIGGER_BYTES {
            return Err("bang token too long");
        }
        url(&self.get(trigger).ok_or("unknown bang")?, query)
    }

    pub fn catalog(&self) -> Vec<Item> {
        let mut order: Vec<Bang> = self.duckduckgo.bangs().chain(self.kagi_fills()).collect();
        order.sort_by(|left, right| {
            right
                .rank
                .cmp(&left.rank)
                .then(left.trigger.len().cmp(&right.trigger.len()))
                .then_with(|| left.trigger.cmp(right.trigger))
        });
        order.truncate(MAX_CATALOG_ROWS);
        order.iter().map(row).collect()
    }
}

fn row(bang: &Bang) -> Item {
    ItemBuilder::new(bang.trigger, format!("!{}", bang.trigger))
        .source(SOURCE)
        .kind("bang")
        .subtitle(subtitle(bang))
        .payload(bang.trigger)
        .priority(priority(bang.rank))
        .build()
}

fn subtitle(bang: &Bang) -> String {
    let site = if bang.name.is_empty() {
        bang.domain
    } else {
        bang.name
    };
    let category = match (bang.category, bang.subcategory) {
        ("", "") => String::new(),
        (category, "") | ("", category) => category.to_string(),
        (category, subcategory) => format!("{category} › {subcategory}"),
    };
    match (site.is_empty(), category.is_empty()) {
        (_, true) => site.to_string(),
        (true, false) => category,
        (false, false) => format!("{site} · {category}"),
    }
}

fn priority(rank: u64) -> ItemPriority {
    match rank {
        100_000.. => ItemPriority::Urgent,
        10_000.. => ItemPriority::Important,
        1.. => ItemPriority::Normal,
        0 => ItemPriority::Low,
    }
}

// -- DuckDuckGo's list --------------------------------------------------------

#[derive(Deserialize)]
struct DuckDuckGoEntry<'a> {
    #[serde(borrow)]
    t: Cow<'a, str>,
    #[serde(borrow)]
    u: Cow<'a, str>,
    #[serde(borrow, default)]
    s: Option<Cow<'a, str>>,
    #[serde(borrow, default)]
    d: Option<Cow<'a, str>>,
    #[serde(borrow, default)]
    c: Option<Cow<'a, str>>,
    #[serde(borrow, default)]
    sc: Option<Cow<'a, str>>,
    #[serde(default)]
    r: Option<serde_json::Value>,
}

const CACHE_HEADER: &str = "# DuckDuckGo bangs (https://duckduckgo.com/bang.js) fetched at ";
const CACHE_COLUMNS: &str = "# trigger, rank, URL template, site name, domain, category, subcategory; sorted by lowercase trigger\n";

pub fn duckduckgo_cache(json: &str, fetched_at: u64) -> Result<(String, usize), &'static str> {
    let entries: Vec<DuckDuckGoEntry> =
        serde_json::from_str(json).map_err(|_| "not a bang list")?;
    let text = |value: &Option<Cow<str>>| value.as_deref().unwrap_or("").trim().to_string();
    let mut rows: Vec<[String; 7]> = entries
        .iter()
        .filter_map(|entry| {
            let template = entry.u.trim();
            let template = if template.starts_with('/') {
                format!("{DUCKDUCKGO_ORIGIN}{template}")
            } else {
                template.to_string()
            };
            let rank = entry
                .r
                .as_ref()
                .and_then(serde_json::Value::as_u64)
                .unwrap_or(0);
            let row = [
                entry.t.trim().to_string(),
                rank.to_string(),
                template,
                text(&entry.s),
                text(&entry.d),
                text(&entry.c),
                text(&entry.sc),
            ];
            let bang = Bang {
                trigger: &row[0],
                template: &row[2],
                name: &row[3],
                domain: &row[4],
                snap: "",
                category: &row[5],
                subcategory: &row[6],
                pattern: "",
                format: Format::DUCKDUCKGO,
                rank,
            };
            valid(&bang).then_some(row)
        })
        .collect();
    drop(entries);
    rows.sort_by(|left, right| cmp_folded(&left[0], &right[0]));
    rows.dedup_by(|later, earlier| cmp_folded(&later[0], &earlier[0]).is_eq());
    let mut out = format!("{CACHE_HEADER}{fetched_at}\n{CACHE_COLUMNS}");
    for row in &rows {
        out.push_str(&row.join("\t"));
        out.push('\n');
    }
    Ok((out, rows.len()))
}

pub fn cache_fetched_at(text: &str) -> Option<u64> {
    text.lines()
        .next()?
        .strip_prefix(CACHE_HEADER)?
        .parse()
        .ok()
}

// -- Resolution (zero regex-lite!) --------------------------------------------

pub fn url(bang: &Bang, query: &str) -> Result<String, &'static str> {
    let query = query.trim();
    let url = if query.is_empty() {
        empty_query_url(bang)
    } else if !bang.pattern.is_empty() {
        pattern_url(bang, query)?
    } else if bang.template.contains(PLACEHOLDER) {
        bang.template
            .replace(PLACEHOLDER, &encode(query, bang.format))
    } else {
        bang.template.to_string()
    };
    Ok(escape_url(&url))
}

fn empty_query_url(bang: &Bang) -> String {
    if bang.format.has(Format::SNAP_DOMAIN) && !bang.snap.is_empty() {
        return format!("https://{}", bang.snap);
    }
    if bang.format.has(Format::DOMAIN) && !bang.domain.is_empty() {
        return format!("https://{}", bang.domain);
    }
    if (bang.format.has(Format::BASE_PATH) || !bang.pattern.is_empty())
        && let Some(origin) = origin(bang.template)
    {
        return format!("{origin}/");
    }
    bang.template.replace(PLACEHOLDER, "")
}

fn origin(template: &str) -> Option<&str> {
    let start = template.find("://")? + 3;
    let end = template[start..]
        .find(['/', '?', '#'])
        .map_or(template.len(), |offset| start + offset);
    (end > start).then(|| &template[..end])
}

/// Zero-dependency pattern matcher covering Kagi's query-pattern bangs (`ktr`, `rsr`, `mankier`, `xec`).
fn match_kagi_pattern<'a>(pattern: &str, query: &'a str) -> Option<Vec<&'a str>> {
    match pattern {
        r"(\w+)\s+(.*)" => {
            let mut idx = 0usize;
            for (i, ch) in query.char_indices() {
                if ch.is_ascii_alphanumeric() || ch == '_' {
                    idx = i + ch.len_utf8();
                } else {
                    break;
                }
            }
            if idx == 0 {
                return None;
            }
            let first = &query[..idx];
            let rest = &query[idx..];
            let trimmed = rest.trim_start_matches(|c: char| c.is_ascii_whitespace());
            if trimmed.len() == rest.len() {
                return None;
            }
            Some(vec![first, trimmed])
        }
        r"^(?:(\d\w*)\s+)?(.+)$" => {
            if query.is_empty() {
                return None;
            }
            let mut parts = query.splitn(2, |c: char| c.is_ascii_whitespace());
            if let (Some(head), Some(tail)) = (parts.next(), parts.next()) {
                let tail = tail.trim_start_matches(|c: char| c.is_ascii_whitespace());
                let is_section = head.as_bytes().first().is_some_and(u8::is_ascii_digit)
                    && head.bytes().all(|b| b.is_ascii_alphanumeric() || b == b'_');
                if is_section && !tail.is_empty() {
                    return Some(vec![head, tail]);
                }
            }
            Some(vec!["", query])
        }
        r"([A-Z]{3})\s+([A-Z]{3})\s+(\d+(?:\.\d+)?)" => {
            let mut tokens = query.split_ascii_whitespace();
            let from = tokens.next()?;
            let to = tokens.next()?;
            let amt = tokens.next()?;
            if from.len() == 3
                && from.bytes().all(|b| b.is_ascii_uppercase())
                && to.len() == 3
                && to.bytes().all(|b| b.is_ascii_uppercase())
                && is_decimal(amt)
            {
                Some(vec![from, to, amt])
            } else {
                None
            }
        }
        _ => None,
    }
}

fn is_decimal(s: &str) -> bool {
    let mut parts = s.split('.');
    let Some(int) = parts.next() else {
        return false;
    };
    if int.is_empty() || !int.bytes().all(|b| b.is_ascii_digit()) {
        return false;
    }
    match parts.next() {
        None => true,
        Some(frac) => {
            !frac.is_empty() && frac.bytes().all(|b| b.is_ascii_digit()) && parts.next().is_none()
        }
    }
}

fn pattern_url(bang: &Bang, query: &str) -> Result<String, &'static str> {
    let captures = match_kagi_pattern(bang.pattern, query)
        .ok_or("the query does not match the bang's pattern")?;
    let mut url = bang.template.to_string();
    for group in (1..=captures.len()).rev() {
        let value = captures[group - 1];
        url = url.replace(&format!("${group}"), &encode(value, bang.format));
    }
    Ok(url)
}

fn encode(query: &str, format: Format) -> String {
    let mut out = Vec::with_capacity(query.len() * 3);
    for &byte in query.as_bytes() {
        match byte {
            b' ' if format.has(Format::PLUS) => out.push(b'+'),
            b' ' => out.extend_from_slice(b"%20"),
            _ if !format.has(Format::ENCODE) => out.push(byte),
            b'A'..=b'Z'
            | b'a'..=b'z'
            | b'0'..=b'9'
            | b'!'
            | b'('
            | b')'
            | b'*'
            | b'.'
            | b'_'
            | b'~' => out.push(byte),
            _ => out.extend_from_slice(format!("%{byte:02X}").as_bytes()),
        }
    }
    String::from_utf8(out).unwrap_or_default()
}

fn escape_url(url: &str) -> String {
    let mut out = String::with_capacity(url.len());
    for &byte in url.as_bytes() {
        match byte {
            b'!'..=b'~'
                if !matches!(
                    byte,
                    b'"' | b'<' | b'>' | b'\\' | b'^' | b'`' | b'{' | b'|' | b'}'
                ) =>
            {
                out.push(char::from(byte));
            }
            _ => out.push_str(&format!("%{byte:02X}")),
        }
    }
    out
}

#[cfg(test)]
mod tests {
    use super::*;
    use flash_plugin::ItemExt;

    const DUCKDUCKGO_SAMPLE: &str = r#"[
      {"c":"Online Services","d":"www.google.com","r":1750254,"s":"Google","sc":"Google","t":"g","u":"https://www.google.com/search?q={{{s}}}"},
      {"c":"Online Services","d":"en.wikipedia.org","r":184304,"s":"Wikipedia","sc":"Search","t":"w","u":"https://en.wikipedia.org/wiki/Special:Search?search={{{s}}}"},
      {"c":"Tech","d":"github.com","r":11610,"s":"GitHub","sc":"Programming","t":"gh","u":"https://github.com/search?utf8=%E2%9C%93&q={{{s}}}"},
      {"c":"Multimedia","d":"www.youtube.com","r":423271,"s":"YouTube","sc":"Video","t":"yt","u":"https://www.youtube.com/results?search_query={{{s}}}"},
      {"c":"Online Services","d":"duckduckgo.com","r":13881,"s":"DuckDuckGo Images","sc":"Search (DDG)","t":"i","u":"https://duckduckgo.com/?q={{{s}}}&ia=images&iax=images"},
      {"c":"Shopping","d":"","r":9,"s":"App Store on iTunes","sc":"Tech","t":"appstore","u":"/?q=site%3Aitunes.apple.com%2Fus%2Fapp%2F+{{{s}}}"},
      {"c":"Research","d":"www.climedweb.com","r":0,"s":"Climed Seviços de Saude","sc":"Health","t":"climed","u":"http://www.climedweb.com/wp/?s="},
      {"c":"Entertainment","d":"www.abcya.com","r":0,"s":"abcya","sc":"Games (offline)","t":"abcya","u":"https://www.abcya.com/search/?term={{{s}}}&type={{{s}}}"},
      {"c":"Research","d":"www.duckduckgo.com","r":7072,"s":"Duck.ai","sc":"Reference","t":"ai","u":"https://www.duckduckgo.com/?q={{{s}}}&ia=chat&bang=true "},
      {"c":"Online Services","d":"www.facebook.com","r":4389,"s":"Facebook","sc":"Social","t":"fb","u":"https://www.facebook.com/search.php/?q={{{s}}}"},
      {"c":"Online Services","d":"www.flickr.com","r":769,"s":"Flickr","sc":"Search","t":"f","u":"http://www.flickr.com/search/?q={{{s}}}"},
      {"c":"Tech","d":"mxtoolbox.com","r":10,"s":"MxToolbox","sc":"Sysadmin","t":"mx","u":"http://mxtoolbox.com/SuperTool.aspx?action=mx%3a{{{s}}}&run=networktools"},
      {"c":"Tech","d":"www.aptoide.com","r":0,"s":"Aptoide","sc":"Downloads (apps)","t":"aapt","u":"http://www.aptoide.com/search/view?search_top= {{{s}}} &x=0&y=0"},
      {"c":"Tech","d":"wiki.archlinux.fr","r":0,"s":"Wiki Français Archlinux","sc":"Sysadmin (Arch)","t":"archlinuxfr","u":"https://wiki.archlinux.fr/index.php?title=Spécial%3ARecherche&profile=default&fulltext=Search&search={{{s}}}"},
      {"c":"Online Services","d":"www.xe.com","r":0,"s":"XE (AUD2EUR)","sc":"Tools","t":"AUD2EUR","u":"http://www.xe.com/currencyconverter/convert/?Amount={{{s}}}&From=AUD&To=EUR"},
      {"c":"Tech","d":"","r":735,"s":"Search all !bangs","sc":"Search (DDG)","t":"bang","u":"/bang?q={{{s}}}"},
      {"c":"Entertainment","d":"www.allocine.fr","r":0,"s":"Allociné","sc":"Movies","t":"allociné","u":"http://www.allocine.fr/recherche/?q={{{s}}}"},
      {"c":"Tech","d":"x.test","r":5,"s":"Broken","sc":"Tab","t":"tabbed","u":"https://x.test/?q={{{s}}}\t&x=1"},
      {"c":"Tech","d":"x.test","r":5,"s":"Spaced","sc":"Space","t":"two words","u":"https://x.test/?q={{{s}}}"},
      {"c":"Tech","d":"x.test","r":5,"s":"Relative to nothing","sc":"Bad","t":"ftp","u":"ftp://x.test/{{{s}}}"}
    ]"#;

    fn duckduckgo(json: &str) -> List {
        List::duckduckgo(
            duckduckgo_cache(json, 1_700_000_000)
                .expect("sample parses")
                .0,
        )
    }

    fn sample() -> Table {
        Table::new(duckduckgo(DUCKDUCKGO_SAMPLE), &KAGI)
    }

    fn resolve(table: &Table, trigger: &str, query: &str) -> String {
        table.resolve(trigger, query).expect(trigger)
    }

    #[test]
    fn duckduckgo_bangs_resolve_to_the_site_like_duckduckgo_does() {
        let table = sample();
        assert_eq!(
            resolve(&table, "g", "café (x) ~*!' a&b=c/d?e+f foo-bar"),
            "https://www.google.com/search?q=caf%C3%A9%20(x)%20~*!%27%20a%26b%3Dc%2Fd%3Fe%2Bf%20foo%2Dbar"
        );
        assert_eq!(
            resolve(&table, "w", "100%"),
            "https://en.wikipedia.org/wiki/Special:Search?search=100%25"
        );
        assert_eq!(
            resolve(&table, "gh", "rust;lang:x"),
            "https://github.com/search?utf8=%E2%9C%93&q=rust%3Blang%3Ax"
        );
        assert_eq!(
            resolve(&table, "yt", "a#b"),
            "https://www.youtube.com/results?search_query=a%23b"
        );
        assert_eq!(
            resolve(&table, "mx", "a b"),
            "http://mxtoolbox.com/SuperTool.aspx?action=mx%3aa%20b&run=networktools"
        );
        assert_eq!(
            resolve(&table, "abcya", "cat dog"),
            "https://www.abcya.com/search/?term=cat%20dog&type=cat%20dog"
        );
        assert_eq!(
            resolve(&table, "G", "x"),
            "https://www.google.com/search?q=x"
        );
        assert_eq!(
            resolve(&table, "aud2eur", "12"),
            "http://www.xe.com/currencyconverter/convert/?Amount=12&From=AUD&To=EUR"
        );
        assert_eq!(
            resolve(&table, "ALLOCINÉ", "amélie"),
            "http://www.allocine.fr/recherche/?q=am%C3%A9lie"
        );
    }

    #[test]
    fn duckduckgo_edge_templates_follow_its_redirects() {
        let table = sample();
        assert_eq!(resolve(&table, "g", ""), "https://www.google.com");
        assert_eq!(resolve(&table, "mx", "  "), "https://mxtoolbox.com");
        assert_eq!(
            resolve(&table, "climed", "foo"),
            "http://www.climedweb.com/wp/?s="
        );
        assert_eq!(
            resolve(&table, "appstore", "x y"),
            "https://duckduckgo.com/?q=site%3Aitunes.apple.com%2Fus%2Fapp%2F+x%20y"
        );
        assert_eq!(
            resolve(&table, "bang", ""),
            "https://duckduckgo.com/bang?q="
        );
        assert_eq!(
            resolve(&table, "aapt", "x"),
            "http://www.aptoide.com/search/view?search_top=%20x%20&x=0&y=0"
        );
        assert_eq!(
            resolve(&table, "archlinuxfr", "é"),
            "https://wiki.archlinux.fr/index.php?title=Sp%C3%A9cial%3ARecherche&profile=default&fulltext=Search&search=%C3%A9"
        );
        assert_eq!(table.resolve("missing", "x"), Err("unknown bang"));
        assert_eq!(
            table.resolve(&"x".repeat(65), "x"),
            Err("bang token too long")
        );
    }

    #[test]
    fn kagi_bangs_follow_their_format_flags_and_patterns_without_regex() {
        let table = Table::new(List::empty(), &KAGI);
        assert_eq!(
            resolve(&table, "gh", "async await"),
            "https://github.com/search?q=async+await"
        );
        assert_eq!(
            resolve(&table, "github", "x"),
            "https://github.com/search?q=x"
        );
        assert_eq!(resolve(&table, "hn", ""), "https://news.ycombinator.com");
        assert_eq!(resolve(&table, "gh", ""), "https://github.com/");
        assert_eq!(
            resolve(&table, "rsr", "rust async await"),
            "https://reddit.com/r/rust/search?q=async+await&restrict_sr=on"
        );
        assert_eq!(
            resolve(&table, "ktr", "fr hello world"),
            "https://translate.kagi.com/fr/hello%20world"
        );
        assert_eq!(
            resolve(&table, "mankier", "2 open"),
            "https://www.mankier.com/?q=open&sections=2"
        );
        assert_eq!(
            resolve(&table, "mankier", "grep"),
            "https://www.mankier.com/?q=grep&sections="
        );
        assert_eq!(
            resolve(&table, "xec", "USD EUR 12.5"),
            "https://www.xe.com/currencyconverter/convert/?Amount=12.5&From=USD&To=EUR"
        );
        assert_eq!(
            table.resolve("xec", "twelve dollars"),
            Err("the query does not match the bang's pattern")
        );
        assert_eq!(resolve(&table, "rsr", ""), "https://reddit.com/");
        assert!(table.get("4chan").is_none());
        assert!(table.get("deepwiki").is_none());
        assert!(table.get("ДРОМ").is_some());
    }

    #[test]
    fn unencoded_kagi_queries_change_only_spaces() {
        let bang = Bang {
            trigger: "raw",
            template: "https://example.test/{{{s}}}",
            name: "",
            domain: "",
            snap: "",
            category: "",
            subcategory: "",
            pattern: "",
            format: Format::kagi("-").unwrap(),
            rank: 0,
        };
        assert_eq!(
            url(&bang, "a/b c?d é").unwrap(),
            "https://example.test/a/b%20c?d%20%C3%A9"
        );
        let plus = Bang {
            format: Format::kagi("p").unwrap(),
            ..bang
        };
        assert_eq!(url(&plus, "a b").unwrap(), "https://example.test/a+b");
        assert_eq!(url(&plus, "").unwrap(), "https://example.test/");
        assert_eq!(Format::kagi("bx"), None);
        assert_eq!(Format::kagi(""), None);
    }

    #[test]
    fn duckduckgo_wins_and_kagi_fills_the_triggers_it_lacks() {
        let table = sample();
        assert_eq!(
            table.get("gh").map(|bang| bang.template),
            Some("https://github.com/search?utf8=%E2%9C%93&q={{{s}}}")
        );
        assert_eq!(
            table.get("github").map(|bang| bang.template),
            Some("https://github.com/search?q={{{s}}}")
        );
        let duckduckgo_only = Table::new(duckduckgo(DUCKDUCKGO_SAMPLE), &EMPTY).counts();
        assert_eq!(
            duckduckgo_only,
            Counts {
                duckduckgo: 17,
                kagi: 0,
                dropped: 0
            }
        );
        let served = [
            "g",
            "w",
            "gh",
            "yt",
            "i",
            "appstore",
            "climed",
            "abcya",
            "ai",
            "fb",
            "f",
            "mx",
            "aapt",
            "archlinuxfr",
            "AUD2EUR",
            "bang",
            "allociné",
        ];
        let shadowed: Vec<&str> = KAGI
            .bangs()
            .map(|bang| bang.trigger)
            .filter(|trigger| {
                served
                    .iter()
                    .any(|served| cmp_folded(served, trigger).is_eq())
            })
            .collect();
        assert!(
            ["g", "w", "gh", "yt"]
                .iter()
                .all(|trigger| shadowed.contains(trigger))
        );
        let counts = sample().counts();
        assert_eq!(counts.duckduckgo, served.len());
        assert_eq!(counts.kagi, KAGI.len() - shadowed.len());
    }

    #[test]
    fn manifest_registers_as_wildcard_only_and_host_owns_exact_bang_exclusion() {
        let manifest: serde_json::Value =
            serde_json::from_str(include_str!("../manifest.json")).unwrap();
        let tokens: Vec<&str> = manifest["bangs"]
            .as_array()
            .unwrap()
            .iter()
            .map(|item| item["token"].as_str().unwrap())
            .collect();
        assert_eq!(tokens, ["*"]);
    }

    #[test]
    fn the_vendored_snapshot_is_complete_sorted_and_bounded() {
        assert!(KAGI_TEXT.len() < 2 * 1024 * 1024);
        assert!(KAGI_TEXT.contains("at commit af28e0bd9169fc76ada4db54536e4d72c5350a4a"));
        let triggers: Vec<&str> = records(KAGI_TEXT)
            .map(|(_, line)| line.split('\t').next().unwrap())
            .collect();
        assert_eq!(triggers.len(), 10_911);
        assert!(
            triggers
                .windows(2)
                .all(|pair| cmp_folded(pair[0], pair[1]).is_lt())
        );
        let aliases: usize = records(KAGI_TEXT)
            .filter_map(|(_, line)| kagi_record(line))
            .map(|(_, aliases)| aliases.split(' ').filter(|a| !a.is_empty()).count())
            .sum();
        assert_eq!(triggers.len() + aliases, 13_641);
        assert_eq!(KAGI.len() + KAGI.dropped(), 13_641);
        assert!(KAGI.len() > 13_000 && KAGI.len() <= MAX_BANGS);
    }

    #[test]
    fn the_catalog_lists_the_best_ranked_bangs_within_the_quota() {
        let table = sample();
        let rows = table.catalog();
        assert_eq!(rows.len(), MAX_CATALOG_ROWS);
        let titles: Vec<&str> = rows.iter().take(4).map(|row| row.title.as_str()).collect();
        assert_eq!(titles, ["!g", "!yt", "!w", "!i"]);
        let google = &rows[0];
        assert_eq!(google.source.as_deref(), Some(SOURCE));
        assert_eq!(google.meta("kind"), Some("bang"));
        assert_eq!(
            google.subtitle.as_deref(),
            Some("Google · Online Services › Google")
        );
        assert_eq!(google.payload_str(), Some("g"));
        assert_eq!(google.priority, Some(ItemPriority::Urgent));
        let encoded = flash_plugin::BinaryEncode::encode_binary(&flash_plugin::ItemsQueryReply {
            items: rows,
        });
        assert!(encoded.len() < 4 * 1024 * 1024);
    }

    #[test]
    fn the_cache_is_sorted_valid_and_reloads() {
        let (cache, count) = duckduckgo_cache(DUCKDUCKGO_SAMPLE, 1_700_000_000).unwrap();
        assert_eq!(count, 17);
        assert_eq!(cache_fetched_at(&cache), Some(1_700_000_000));
        let triggers: Vec<&str> = records(&cache)
            .map(|(_, line)| line.split('\t').next().unwrap())
            .collect();
        assert_eq!(triggers.len(), count);
        assert!(
            triggers
                .windows(2)
                .all(|pair| cmp_folded(pair[0], pair[1]).is_lt())
        );
        assert!(cache.contains("\nappstore\t9\thttps://duckduckgo.com/?q=site%3A"));
        assert!(!cache.contains("bang=true \t"));
        assert_eq!(cache_fetched_at("g\t1\thttps://x/{{{s}}}\t\t\t\t\n"), None);
        assert_eq!(
            duckduckgo_cache("{\"not\":\"a list\"}", 0),
            Err("not a bang list")
        );
        let (repeated, count) = duckduckgo_cache(
            r#"[{"t":"x","u":"https://one.test/{{{s}}}","r":1},{"t":"X","u":"https://two.test/{{{s}}}","r":2}]"#,
            0,
        )
        .unwrap();
        assert_eq!(count, 1);
        assert_eq!(
            List::duckduckgo(repeated)
                .get("x")
                .map(|bang| bang.template),
            Some("https://one.test/{{{s}}}")
        );
    }

    #[test]
    fn an_unsorted_or_damaged_cache_still_indexes_its_valid_lines() {
        let list = List::duckduckgo(
            "# header\nzz\t1\thttps://z.test/{{{s}}}\t\t\t\t\naa\t2\thttps://a.test/{{{s}}}\t\t\t\t\nbad line\nrel\t0\t/relative\t\t\t\t\n"
                .to_string(),
        );
        assert_eq!(list.len(), 2);
        assert_eq!(list.dropped(), 2);
        assert_eq!(list.get("AA").map(|bang| bang.rank), Some(2));
        assert_eq!(list.get("zz").map(|bang| bang.rank), Some(1));
    }

    #[test]
    fn subtitles_and_priorities_follow_the_data() {
        let table = sample();
        assert_eq!(
            subtitle(&table.get("gh").unwrap()),
            "GitHub · Tech › Programming"
        );
        assert_eq!(priority(0), ItemPriority::Low);
        assert_eq!(priority(735), ItemPriority::Normal);
        assert_eq!(priority(13_881), ItemPriority::Important);
        assert_eq!(priority(1_750_254), ItemPriority::Urgent);
    }
}
