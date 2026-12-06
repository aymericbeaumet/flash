#![allow(clippy::disallowed_methods)]

//! AOT build script for `answers`: walks macOS `/usr/share/zoneinfo` at build
//! time and generates a static sorted `&[(&str, &str)]` timezone alias table
//! so runtime lookup needs zero startup parsing and zero bundled `tzdb` data.

use std::collections::BTreeMap;
use std::env;
use std::fs::{self, File};
use std::io::{Read, Write};
use std::path::{Path, PathBuf};

fn main() {
    println!("cargo:rerun-if-changed=build.rs");
    let root = fs::canonicalize("/usr/share/zoneinfo")
        .unwrap_or_else(|_| PathBuf::from("/usr/share/zoneinfo"));
    let mut names = Vec::new();
    collect_zones(&root, &root, &mut names);
    names.sort();
    names.dedup();

    let mut aliases: BTreeMap<String, String> = BTreeMap::new();
    let mut zone_count = 0usize;
    for name in &names {
        if (name.starts_with("Etc/") || name.starts_with("SystemV/")) && name != "Etc/UTC" {
            continue;
        }
        zone_count += 1;
        let full = name.to_ascii_lowercase().replace('_', " ");
        let city = full.rsplit('/').next().unwrap_or(&full).to_string();
        aliases.entry(full).or_insert_with(|| name.clone());
        aliases.entry(city).or_insert_with(|| name.clone());
    }
    aliases
        .entry("utc".to_string())
        .or_insert_with(|| "Etc/UTC".to_string());

    let out_dir = PathBuf::from(env::var_os("OUT_DIR").expect("OUT_DIR"));
    let mut out = File::create(out_dir.join("tz_aliases.rs")).expect("create tz_aliases.rs");
    writeln!(out, "pub const TZ_ZONE_COUNT: usize = {zone_count};").unwrap();
    writeln!(out, "pub static TZ_ALIASES: &[(&str, &str)] = &[").unwrap();
    for (alias, canonical) in &aliases {
        writeln!(out, "    ({alias:?}, {canonical:?}),").unwrap();
    }
    writeln!(out, "];").unwrap();
}

fn collect_zones(root: &Path, dir: &Path, out: &mut Vec<String>) {
    let Ok(entries) = fs::read_dir(dir) else {
        return;
    };
    for entry in entries.flatten() {
        let path = entry.path();
        let Some(name) = path.file_name().and_then(|n| n.to_str()) else {
            continue;
        };
        if name.starts_with('.')
            || name.starts_with('+')
            || matches!(
                name,
                "posix" | "right" | "Factory" | "SECURITY" | "leapseconds" | "tzdata.zi"
            )
            || name.ends_with(".tab")
            || name.ends_with(".list")
        {
            continue;
        }
        let Ok(meta) = fs::metadata(&path) else {
            continue;
        };
        if meta.is_dir() {
            collect_zones(root, &path, out);
        } else if meta.is_file()
            && is_tzif(&path)
            && let Ok(rel) = path.strip_prefix(root)
            && let Some(zone) = rel.to_str()
        {
            out.push(zone.to_string());
        }
    }
}

fn is_tzif(path: &Path) -> bool {
    let Ok(mut f) = File::open(path) else {
        return false;
    };
    let mut magic = [0u8; 4];
    f.read_exact(&mut magic).is_ok() && &magic == b"TZif"
}
