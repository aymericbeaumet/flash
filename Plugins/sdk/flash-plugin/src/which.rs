//! Zero-unsafe async CLI binary and version-manager shim resolver for Flash plugins.
//!
//! Resolves executables on `PATH` plus standard macOS install prefixes
//! (`/opt/homebrew`, `/usr/local`, `/opt/local`, `/usr`) and user tool shims
//! (e.g. `mise` shims) off the blocking path using `tokio::fs`.
//!
//! Preserves symlink paths rather than canonicalizing them: multi-call shims
//! such as `mise` (`~/.local/share/mise/shims/<tool> -> /opt/homebrew/bin/mise`)
//! dispatch on `argv[0]` and break if resolved to their symlink target.

use std::collections::HashSet;
use std::ffi::OsString;
use std::os::unix::fs::PermissionsExt;
use std::path::{Path, PathBuf};

const STANDARD_PREFIXES: [&str; 4] = ["/opt/homebrew", "/usr/local", "/opt/local", "/usr"];

/// Return `true` when `path` is a regular executable file (following symlinks).
pub async fn is_executable(path: &Path) -> bool {
    tokio::fs::metadata(path)
        .await
        .map(|meta| meta.is_file() && (meta.permissions().mode() & 0o111) != 0)
        .unwrap_or(false)
}

/// Ordered candidate search directories: current `PATH`, user shims and user
/// bin directories (mise shims, user local/cargo bins), and standard macOS prefixes.
pub fn search_dirs() -> Vec<PathBuf> {
    let mut dirs: Vec<PathBuf> = Vec::new();
    let mut seen: HashSet<PathBuf> = HashSet::new();
    let mut push_unique = |dir: PathBuf| {
        if !dir.as_os_str().is_empty() && seen.insert(dir.clone()) {
            dirs.push(dir);
        }
    };
    if let Some(path_var) = std::env::var_os("PATH") {
        for dir in std::env::split_paths(&path_var) {
            push_unique(dir);
        }
    }
    let home = std::env::var_os("HOME").map(PathBuf::from);
    if let Some(ref home_dir) = home {
        push_unique(home_dir.join(".local/share/mise/shims"));
        push_unique(home_dir.join(".local").join("bin"));
        push_unique(home_dir.join(".cargo").join("bin"));
    }
    for prefix in STANDARD_PREFIXES {
        push_unique(Path::new(prefix).join("bin"));
    }
    push_unique(PathBuf::from("/bin"));
    push_unique(PathBuf::from("/usr/sbin"));
    push_unique(PathBuf::from("/sbin"));
    dirs
}

/// Build an augmented `PATH` value so CLIs launched from a macOS GUI app
/// (whose LaunchServices `PATH` is `/usr/bin:/bin:/usr/sbin:/sbin`) still
/// resolve interpreter shebangs (`#!/usr/bin/env node`) and sibling binaries.
pub fn augmented_path(extra_dir: Option<&Path>) -> OsString {
    let mut dirs: Vec<PathBuf> = Vec::new();
    let mut seen: HashSet<PathBuf> = HashSet::new();
    if let Some(dir) = extra_dir
        && !dir.as_os_str().is_empty()
        && seen.insert(dir.to_path_buf())
    {
        dirs.push(dir.to_path_buf());
    }
    for dir in search_dirs() {
        if seen.insert(dir.clone()) {
            dirs.push(dir);
        }
    }
    std::env::join_paths(dirs).unwrap_or_else(|_| OsString::from("/usr/bin:/bin:/usr/sbin:/sbin"))
}

/// Construct a `tokio::process::Command` for a resolved CLI executable with
/// [`augmented_path`] injected into `PATH`.
pub fn cli_command(exe: &Path) -> tokio::process::Command {
    let mut cmd = tokio::process::Command::new(exe);
    cmd.env("PATH", augmented_path(exe.parent()));
    cmd
}

/// Resolve a bare CLI executable name across `PATH` and standard macOS / mise
/// locations without canonicalizing symlinks so multi-call shims preserve
/// `argv[0]`.
pub async fn resolve_cli(name: &str) -> Option<PathBuf> {
    let trimmed = name.trim();
    if trimmed.is_empty() {
        return None;
    }
    if trimmed.contains('/') {
        let direct = PathBuf::from(trimmed);
        return is_executable(&direct).await.then_some(direct);
    }

    for dir in search_dirs() {
        let candidate = dir.join(trimmed);
        if is_executable(&candidate).await {
            return Some(candidate);
        }
    }
    None
}

#[cfg(test)]
mod tests {
    use super::*;

    #[tokio::test]
    async fn resolves_standard_system_binary() {
        let found = resolve_cli("sh").await.expect("sh should exist");
        assert!(is_executable(&found).await);
    }

    #[tokio::test]
    async fn returns_none_for_missing_binary() {
        assert!(
            resolve_cli("definitely-not-a-real-flash-binary-xyz")
                .await
                .is_none()
        );
    }

    #[tokio::test]
    async fn preserves_symlink_shim_path_without_canonicalizing() {
        let tmp = std::env::temp_dir().join(format!("flash-which-test-{}", std::process::id()));
        let _ = tokio::fs::remove_dir_all(&tmp).await;
        tokio::fs::create_dir_all(&tmp).await.unwrap();
        let target = tmp.join("multicall-mise");
        tokio::fs::write(&target, b"#!/bin/sh\necho ok\n")
            .await
            .unwrap();
        tokio::fs::set_permissions(&target, std::fs::Permissions::from_mode(0o755))
            .await
            .unwrap();
        let shim = tmp.join("codex");
        tokio::fs::symlink(&target, &shim).await.unwrap();

        let resolved = resolve_cli(&shim.to_string_lossy()).await.expect("shim");
        assert_eq!(
            resolved, shim,
            "multi-call symlink shim must preserve argv[0] instead of resolving to target"
        );
        let _ = tokio::fs::remove_dir_all(&tmp).await;
    }
}
