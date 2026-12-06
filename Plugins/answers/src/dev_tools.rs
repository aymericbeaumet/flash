//! Pure, zero-dependency inline developer utilities: UUID v4, Unix epoch
//! timestamps, Base64 encode/decode, and RFC 3986 URL percent-encode/decode.

use std::collections::hash_map::RandomState;
use std::hash::{BuildHasher, Hasher};
use std::sync::atomic::{AtomicU64, Ordering};
use std::time::{SystemTime, UNIX_EPOCH};

use flash_plugin::{Item, ItemExt};

use crate::Engine;

const MAX_INPUT_BYTES: usize = 4_096;
const BASE64_ALPHABET: &[u8; 64] =
    b"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";

pub(crate) struct DevTools;

impl Engine for DevTools {
    fn answers(&self, query: &str) -> Vec<Item> {
        let now_secs = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .map_or(0, |d| i64::try_from(d.as_secs()).unwrap_or(i64::MAX));
        evaluate(query, now_secs, next_uuid_v4)
    }
}

fn evaluate(query: &str, now_secs: i64, make_uuid: impl FnOnce() -> String) -> Vec<Item> {
    let trimmed = query.trim();
    if trimmed.is_empty() || trimmed.len() > MAX_INPUT_BYTES {
        return Vec::new();
    }
    let Some((head, tail)) = split_command(trimmed) else {
        return match trimmed.to_ascii_lowercase().as_str() {
            "uuid" => vec![Item::copy_answer(
                "devtools:uuid",
                make_uuid(),
                Some("Copy UUID".into()),
            )],
            "epoch" | "unix" | "timestamp" => vec![Item::copy_answer(
                "devtools:epoch",
                now_secs.to_string(),
                Some(format!("Unix timestamp · {}", format_iso_utc(now_secs))),
            )],
            _ => Vec::new(),
        };
    };

    let payload = tail.trim_start_matches(' ');
    if payload.is_empty() {
        return Vec::new();
    }

    match head.to_ascii_lowercase().as_str() {
        "epoch" | "unix" | "timestamp" | "ts" => eval_timestamp(payload.trim()),
        "b64" | "base64" => vec![Item::copy_answer(
            "devtools:b64",
            base64_encode(payload.as_bytes()),
            Some("Base64 encoded".into()),
        )],
        "b64d" | "unbase64" => base64_decode(payload.trim())
            .and_then(|bytes| String::from_utf8(bytes).ok())
            .map(|decoded| {
                vec![Item::copy_answer(
                    "devtools:b64d",
                    decoded,
                    Some("Base64 decoded".into()),
                )]
            })
            .unwrap_or_default(),
        "urlenc" => vec![Item::copy_answer(
            "devtools:urlenc",
            percent_encode(payload.as_bytes()),
            Some("URL encoded".into()),
        )],
        "urldec" => percent_decode(payload)
            .and_then(|bytes| String::from_utf8(bytes).ok())
            .map(|decoded| {
                vec![Item::copy_answer(
                    "devtools:urldec",
                    decoded,
                    Some("URL decoded".into()),
                )]
            })
            .unwrap_or_default(),
        _ => Vec::new(),
    }
}

fn split_command(input: &str) -> Option<(&str, &str)> {
    let idx = input.find(char::is_whitespace)?;
    let (head, rest) = input.split_at(idx);
    Some((head, rest.trim_start()))
}

fn eval_timestamp(raw: &str) -> Vec<Item> {
    let digits = raw.strip_prefix('-').unwrap_or(raw);
    if !digits.bytes().all(|b| b.is_ascii_digit()) {
        return Vec::new();
    }
    let Ok(value) = raw.parse::<i64>() else {
        return Vec::new();
    };
    match digits.len() {
        10 => vec![Item::copy_answer(
            "devtools:ts",
            format_iso_utc(value),
            Some("Unix seconds (UTC)".into()),
        )],
        13 => {
            let secs = value.div_euclid(1_000);
            let rem_ms = value.rem_euclid(1_000);
            let subtitle = if rem_ms == 0 {
                "Unix milliseconds (UTC)".to_string()
            } else {
                format!("Unix milliseconds (UTC, .{rem_ms:03}s)")
            };
            vec![Item::copy_answer(
                "devtools:ts",
                format_iso_utc(secs),
                Some(subtitle),
            )]
        }
        _ => Vec::new(),
    }
}

/// Formats Unix timestamp seconds as ISO-8601 UTC (`YYYY-MM-DDTHH:MM:SSZ`)
/// using Howard Hinnant's `civil_from_days` algorithm.
fn format_iso_utc(unix_secs: i64) -> String {
    let days = unix_secs.div_euclid(86_400);
    let secs_of_day = unix_secs.rem_euclid(86_400) as u32;
    let hour = secs_of_day / 3_600;
    let minute = (secs_of_day % 3_600) / 60;
    let second = secs_of_day % 60;

    let z = days + 719_468;
    let era = z.div_euclid(146_097);
    let doe = z.rem_euclid(146_097) as u64;
    let yoe = (doe - doe / 1_460 + doe / 36_524 - doe / 146_096) / 365;
    let y = yoe as i64 + era * 400;
    let doy = doe - (365 * yoe + yoe / 4 - yoe / 100);
    let mp = (5 * doy + 2) / 153;
    let d = doy - (153 * mp + 2) / 5 + 1;
    let m = if mp < 10 { mp + 3 } else { mp - 9 };
    let year = if m <= 2 { y + 1 } else { y };
    format!("{year:04}-{m:02}-{d:02}T{hour:02}:{minute:02}:{second:02}Z")
}

/// Generates a lowercase RFC 4122 v4 UUID using `std`'s OS-seeded `RandomState`
/// mixed with timestamp nanos, process ID, and a monotonic counter.
fn next_uuid_v4() -> String {
    static COUNTER: AtomicU64 = AtomicU64::new(1);
    let seq = COUNTER.fetch_add(1, Ordering::Relaxed);
    let nanos = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map_or(0, |d| d.as_nanos());
    let pid = u64::from(std::process::id());

    let mut h1 = RandomState::new().build_hasher();
    h1.write_u64(seq);
    h1.write_u128(nanos);
    h1.write_u64(pid);
    let hi = h1.finish();

    let mut h2 = RandomState::new().build_hasher();
    h2.write_u64(seq.wrapping_mul(0x9e37_79b9_7f4a_7c15));
    h2.write_u128(nanos ^ 0xa076_1d64_78bd_642f);
    h2.write_u64(hi);
    let lo = h2.finish();

    let mut b = [0u8; 16];
    b[..8].copy_from_slice(&hi.to_le_bytes());
    b[8..].copy_from_slice(&lo.to_le_bytes());
    b[6] = (b[6] & 0x0f) | 0x40;
    b[8] = (b[8] & 0x3f) | 0x80;
    format!(
        "{:02x}{:02x}{:02x}{:02x}-{:02x}{:02x}-{:02x}{:02x}-{:02x}{:02x}-{:02x}{:02x}{:02x}{:02x}{:02x}{:02x}",
        b[0],
        b[1],
        b[2],
        b[3],
        b[4],
        b[5],
        b[6],
        b[7],
        b[8],
        b[9],
        b[10],
        b[11],
        b[12],
        b[13],
        b[14],
        b[15],
    )
}

fn base64_encode(input: &[u8]) -> String {
    let mut out = String::with_capacity(input.len().div_ceil(3) * 4);
    for chunk in input.chunks(3) {
        let b0 = u32::from(chunk[0]);
        let b1 = u32::from(chunk.get(1).copied().unwrap_or(0));
        let b2 = u32::from(chunk.get(2).copied().unwrap_or(0));
        let triple = (b0 << 16) | (b1 << 8) | b2;
        out.push(BASE64_ALPHABET[((triple >> 18) & 0x3f) as usize] as char);
        out.push(BASE64_ALPHABET[((triple >> 12) & 0x3f) as usize] as char);
        if chunk.len() > 1 {
            out.push(BASE64_ALPHABET[((triple >> 6) & 0x3f) as usize] as char);
        } else {
            out.push('=');
        }
        if chunk.len() > 2 {
            out.push(BASE64_ALPHABET[(triple & 0x3f) as usize] as char);
        } else {
            out.push('=');
        }
    }
    out
}

fn base64_value(byte: u8) -> Option<u8> {
    match byte {
        b'A'..=b'Z' => Some(byte - b'A'),
        b'a'..=b'z' => Some(byte - b'a' + 26),
        b'0'..=b'9' => Some(byte - b'0' + 52),
        b'+' => Some(62),
        b'/' => Some(63),
        _ => None,
    }
}

fn base64_decode(input: &str) -> Option<Vec<u8>> {
    let bytes = input.as_bytes();
    if bytes.is_empty() {
        return None;
    }
    let has_padding = bytes.contains(&b'=');
    if has_padding && !bytes.len().is_multiple_of(4) {
        return None;
    }
    let stripped = if let Some(s) = bytes.strip_suffix(b"==") {
        s
    } else if let Some(s) = bytes.strip_suffix(b"=") {
        s
    } else {
        bytes
    };
    if stripped.len() % 4 == 1 {
        return None;
    }

    let mut out = Vec::with_capacity((stripped.len() * 3) / 4);
    for chunk in stripped.chunks(4) {
        let mut vals = [0u8; 4];
        for (i, &b) in chunk.iter().enumerate() {
            vals[i] = base64_value(b)?;
        }
        match chunk.len() {
            4 => {
                out.push((vals[0] << 2) | (vals[1] >> 4));
                out.push((vals[1] << 4) | (vals[2] >> 2));
                out.push((vals[2] << 6) | vals[3]);
            }
            3 => {
                if vals[2] & 0x03 != 0 {
                    return None;
                }
                out.push((vals[0] << 2) | (vals[1] >> 4));
                out.push((vals[1] << 4) | (vals[2] >> 2));
            }
            2 => {
                if vals[1] & 0x0f != 0 {
                    return None;
                }
                out.push((vals[0] << 2) | (vals[1] >> 4));
            }
            _ => return None,
        }
    }
    Some(out)
}

fn percent_encode(input: &[u8]) -> String {
    const HEX: &[u8; 16] = b"0123456789ABCDEF";
    let mut out = String::with_capacity(input.len());
    for &b in input {
        if b.is_ascii_alphanumeric() || matches!(b, b'-' | b'_' | b'.' | b'~') {
            out.push(b as char);
        } else {
            out.push('%');
            out.push(HEX[(b >> 4) as usize] as char);
            out.push(HEX[(b & 0x0f) as usize] as char);
        }
    }
    out
}

fn hex_value(byte: u8) -> Option<u8> {
    match byte {
        b'0'..=b'9' => Some(byte - b'0'),
        b'a'..=b'f' => Some(byte - b'a' + 10),
        b'A'..=b'F' => Some(byte - b'A' + 10),
        _ => None,
    }
}

fn percent_decode(input: &str) -> Option<Vec<u8>> {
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
    Some(out)
}

#[cfg(test)]
mod tests {
    use super::*;
    use flash_plugin::Effect;

    #[test]
    fn uuid_returns_fresh_rfc4122_v4_copy_answer() {
        let first = DevTools.answers("uuid");
        let second = DevTools.answers("UUID");
        assert_eq!(first.len(), 1);
        assert_eq!(second.len(), 1);
        assert_ne!(first[0].title, second[0].title);
        assert_eq!(first[0].subtitle.as_deref(), Some("Copy UUID"));
        assert!(matches!(
            first[0].effect,
            Some(Effect::CopyText { ref text }) if text == &first[0].title
        ));
        let u = first[0].title.as_bytes();
        assert_eq!(u.len(), 36);
        assert_eq!(u[14], b'4');
        assert!(matches!(u[19], b'8' | b'9' | b'a' | b'b'));
        assert!(
            u.iter()
                .all(|&c| c == b'-' || c.is_ascii_digit() || (b'a'..=b'f').contains(&c))
        );
    }

    #[test]
    fn epoch_keywords_report_current_unix_seconds_with_iso_preview() {
        let now = 1_700_000_000;
        for query in ["epoch", "unix", "timestamp", "EPOCH"] {
            let items = evaluate(query, now, || unreachable!());
            assert_eq!(items.len(), 1, "{query}");
            assert_eq!(items[0].title, "1700000000");
            assert_eq!(
                items[0].subtitle.as_deref(),
                Some("Unix timestamp · 2023-11-14T22:13:20Z")
            );
        }
    }

    #[test]
    fn epoch_and_ts_convert_10_and_13_digit_integers_to_iso_utc() {
        let sec = evaluate("epoch 1700000000", 0, || unreachable!());
        assert_eq!(sec[0].title, "2023-11-14T22:13:20Z");
        assert_eq!(sec[0].subtitle.as_deref(), Some("Unix seconds (UTC)"));

        let ms_exact = evaluate("ts 1700000000000", 0, || unreachable!());
        assert_eq!(ms_exact[0].title, "2023-11-14T22:13:20Z");
        assert_eq!(
            ms_exact[0].subtitle.as_deref(),
            Some("Unix milliseconds (UTC)")
        );

        let ms_frac = evaluate("epoch 1709215655250", 0, || unreachable!());
        assert_eq!(ms_frac[0].title, "2024-02-29T14:07:35Z");
        assert_eq!(
            ms_frac[0].subtitle.as_deref(),
            Some("Unix milliseconds (UTC, .250s)")
        );

        // Wrong digit counts or non-numeric arguments produce no answer.
        for ignored in [
            "epoch 123",
            "epoch 123456789",
            "epoch 12345678901",
            "ts 42",
            "ts now",
            "ts",
        ] {
            assert!(
                evaluate(ignored, 0, || unreachable!()).is_empty(),
                "{ignored}"
            );
        }
    }

    #[test]
    fn base64_encodes_and_decodes_utf8_and_rejects_malformed_input() {
        assert_eq!(
            evaluate("b64 hello world", 0, || unreachable!())[0].title,
            "aGVsbG8gd29ybGQ="
        );
        assert_eq!(evaluate("base64 f", 0, || unreachable!())[0].title, "Zg==");
        assert_eq!(evaluate("b64 fo", 0, || unreachable!())[0].title, "Zm8=");
        assert_eq!(
            evaluate("b64d aGVsbG8gd29ybGQ=", 0, || unreachable!())[0].title,
            "hello world"
        );
        assert_eq!(
            evaluate("unbase64 Zg==", 0, || unreachable!())[0].title,
            "f"
        );
        assert_eq!(evaluate("b64d Zm8", 0, || unreachable!())[0].title, "fo");
        // Invalid padding, misplaced '=', invalid chars, non-zero pad bits, invalid UTF-8.
        for bad in [
            "b64",
            "base64",
            "b64d",
            "unbase64",
            "b64d a",
            "b64d Zg=",
            "b64d a=bc",
            "b64d !!!",
            "b64d Zh==",
            "b64d //8=",
        ] {
            assert!(evaluate(bad, 0, || unreachable!()).is_empty(), "{bad}");
        }
    }

    #[test]
    fn urlenc_and_urldec_follow_rfc3986() {
        assert_eq!(
            evaluate("urlenc hello world/a?b=1&c=~_.-", 0, || unreachable!())[0].title,
            "hello%20world%2Fa%3Fb%3D1%26c%3D~_.-"
        );
        assert_eq!(
            evaluate("urlenc café", 0, || unreachable!())[0].title,
            "caf%C3%A9"
        );
        assert_eq!(
            evaluate(
                "urldec hello%20world+plus%2fcaf%c3%a9",
                0,
                || unreachable!()
            )[0]
            .title,
            "hello world+plus/café"
        );
        for bad in ["urlenc", "urldec", "urldec %2", "urldec %ZZ", "urldec %FF"] {
            assert!(evaluate(bad, 0, || unreachable!()).is_empty(), "{bad}");
        }
    }

    #[test]
    fn ordinary_queries_never_false_positive() {
        for query in [
            "",
            "Safari",
            "Terminal",
            "uuidgen",
            "uuid extra",
            "epochs",
            "unix socket",
            "timestamp notes",
            "time in tokyo",
            "README.md",
            "b64file.txt",
        ] {
            assert!(evaluate(query, 0, || unreachable!()).is_empty(), "{query}");
        }
    }
}
