#![allow(clippy::disallowed_methods)]

//! AOT build script for `searchproviders`: compiles the 1.3 MB `kagi-bangs.tsv`
//! into a pre-sorted, pre-validated, deduped binary key index (`kagi_keys.bin`)
//! so runtime startup pays zero parse, zero sort, and zero heap allocation.

use std::cmp::Ordering;
use std::env;
use std::fs::{self, File};
use std::io::Write;
use std::path::PathBuf;

const MAX_BANGS: usize = 32_768;
const MAX_TRIGGER_BYTES: usize = 64;
const MAX_TEMPLATE_BYTES: usize = 4_096;
const MAX_TEXT_BYTES: usize = 256;

#[derive(Clone, Copy)]
struct Key {
    start: u32,
    len: u32,
    line: u32,
}

fn fold(text: &str) -> impl Iterator<Item = char> + '_ {
    text.chars().flat_map(char::to_lowercase)
}

fn cmp_folded(left: &str, right: &str) -> Ordering {
    fold(left).cmp(fold(right))
}

fn valid_trigger(trigger: &str) -> bool {
    !trigger.is_empty()
        && trigger.len() <= MAX_TRIGGER_BYTES
        && !trigger.starts_with('#')
        && !trigger
            .chars()
            .any(|c| c.is_whitespace() || c.is_control() || c == '!')
}

fn plain_text(value: &str, limit: usize) -> bool {
    value.len() <= limit && !value.chars().any(char::is_control)
}

fn valid_format(letters: &str) -> bool {
    letters == "-"
        || (!letters.is_empty() && letters.chars().all(|c| matches!(c, 'b' | 'd' | 'e' | 'p')))
}

fn main() {
    println!("cargo:rerun-if-changed=kagi-bangs.tsv");
    println!("cargo:rerun-if-changed=build.rs");

    let text = fs::read_to_string("kagi-bangs.tsv").expect("read kagi-bangs.tsv");
    let base = text.as_ptr() as usize;
    let mut keys: Vec<Key> = Vec::with_capacity(14_000);
    let mut dropped = 0usize;

    for line in text
        .lines()
        .filter(|l| !l.is_empty() && !l.starts_with('#'))
    {
        let line_off = line.as_ptr() as usize - base;
        let parts: Vec<&str> = line.split('\t').collect();
        if parts.len() != 10 {
            dropped += 1;
            continue;
        }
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
        ] = [
            parts[0], parts[1], parts[2], parts[3], parts[4], parts[5], parts[6], parts[7],
            parts[8], parts[9],
        ];

        if !valid_format(format) {
            dropped += 1;
            continue;
        }

        let triggers = std::iter::once(trigger).chain(aliases.split(' ').filter(|a| !a.is_empty()));
        let valid_row = valid_trigger(trigger)
            && plain_text(template, MAX_TEMPLATE_BYTES)
            && (template.starts_with("https://") || template.starts_with("http://"))
            && [name, domain, snap, category, subcategory, pattern]
                .into_iter()
                .all(|v| plain_text(v, MAX_TEXT_BYTES));

        if !valid_row {
            dropped += triggers.count();
            continue;
        }

        for t in triggers {
            let start = t.as_ptr() as usize - base;
            if valid_trigger(t)
                && let (Ok(start), Ok(len), Ok(line_u32)) = (
                    u32::try_from(start),
                    u32::try_from(t.len()),
                    u32::try_from(line_off),
                )
            {
                keys.push(Key {
                    start,
                    len,
                    line: line_u32,
                });
            } else {
                dropped += 1;
            }
        }
    }

    let key_text = |k: &Key| &text[k.start as usize..(k.start + k.len) as usize];
    keys.sort_by(|l, r| cmp_folded(key_text(l), key_text(r)));
    let before = keys.len();
    keys.dedup_by(|later, earlier| cmp_folded(key_text(later), key_text(earlier)).is_eq());
    dropped += before - keys.len();
    if keys.len() > MAX_BANGS {
        dropped += keys.len() - MAX_BANGS;
        keys.truncate(MAX_BANGS);
    }

    let out_dir = PathBuf::from(env::var_os("OUT_DIR").expect("OUT_DIR"));
    let mut bin = File::create(out_dir.join("kagi_keys.bin")).expect("create kagi_keys.bin");
    let mut buf = Vec::with_capacity(keys.len() * 12);
    for k in &keys {
        buf.extend_from_slice(&k.start.to_le_bytes());
        buf.extend_from_slice(&k.len.to_le_bytes());
        buf.extend_from_slice(&k.line.to_le_bytes());
    }
    bin.write_all(&buf).expect("write kagi_keys.bin");

    let mut meta = File::create(out_dir.join("kagi_meta.rs")).expect("create kagi_meta.rs");
    writeln!(meta, "pub const KAGI_DROPPED: usize = {dropped};").unwrap();
}
