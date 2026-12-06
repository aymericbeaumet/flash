//! Shared bounded subprocess execution and executable discovery for terminal
//! plugins.

use std::path::Path;
use std::time::{Duration, Instant};

use flash_plugin::process as bounded_process;

pub const SUBPROCESS_STDOUT_LIMIT: usize = 8 * 1024 * 1024;
pub const SUBPROCESS_STDERR_LIMIT: usize = 64 * 1024;

pub const STANDARD_PREFIXES: [&str; 4] = ["/opt/homebrew", "/usr/local", "/opt/local", "/usr"];
pub const ENV_PATH: &str = "/usr/bin/env";

#[derive(Clone, Debug, Default)]
pub struct CliResult {
    pub ok: bool,
    pub stdout: String,
    pub stderr: String,
    pub status: i32,
}

pub async fn is_file(path: &str) -> bool {
    tokio::fs::metadata(path)
        .await
        .map(|meta| meta.is_file())
        .unwrap_or(false)
}

pub async fn which(program: &str) -> Option<String> {
    let path = std::env::var_os("PATH")?;
    for dir in std::env::split_paths(&path) {
        let candidate = dir.join(program);
        if let Ok(meta) = tokio::fs::metadata(&candidate).await
            && meta.is_file()
        {
            return Some(candidate.to_string_lossy().into_owned());
        }
    }
    None
}

pub async fn find_binary(app_path: &str, name: &str) -> Option<String> {
    if is_file(app_path).await {
        return Some(app_path.to_string());
    }
    for prefix in STANDARD_PREFIXES {
        let candidate = Path::new(prefix).join("bin").join(name);
        if let Some(candidate) = candidate.to_str()
            && is_file(candidate).await
        {
            return Some(candidate.to_string());
        }
    }
    which(name).await
}

pub async fn run_local(log_prefix: &str, argv: &[String], timeout: Duration) -> CliResult {
    let Some((program, args)) = argv.split_first() else {
        return CliResult {
            ok: false,
            stderr: "empty argv".to_string(),
            status: -1,
            ..Default::default()
        };
    };
    let mut command = tokio::process::Command::new(program);
    command.args(args);
    let started_at = Instant::now();
    match bounded_process::capture(
        &mut command,
        None,
        timeout,
        SUBPROCESS_STDOUT_LIMIT,
        SUBPROCESS_STDERR_LIMIT,
    )
    .await
    {
        Ok(output) => {
            if started_at.elapsed() >= Duration::from_secs(1) {
                let area = format!("[{log_prefix}]");
                eprintln!(
                    "{area} subprocess slow elapsed_ms={} status={}",
                    started_at.elapsed().as_millis(),
                    output
                        .status
                        .code()
                        .map(|code| code.to_string())
                        .unwrap_or_else(|| "signal".to_string())
                );
            }
            CliResult {
                ok: output.status.success(),
                stdout: String::from_utf8_lossy(&output.stdout).into_owned(),
                stderr: String::from_utf8_lossy(&output.stderr).into_owned(),
                status: output.status.code().unwrap_or(-1),
            }
        }
        Err(error) => {
            let area = format!("[{log_prefix}]");
            eprintln!(
                "{area} subprocess capture failed elapsed_ms={} status={} detail={}",
                started_at.elapsed().as_millis(),
                error.status(),
                error.diagnostic()
            );
            CliResult {
                ok: false,
                stderr: error.diagnostic(),
                status: error.status(),
                ..Default::default()
            }
        }
    }
}

pub async fn run_cmd(
    log_prefix: &str,
    program: &str,
    args: &[&str],
    timeout: Duration,
) -> Option<String> {
    let mut argv = Vec::with_capacity(args.len() + 1);
    argv.push(program.to_string());
    argv.extend(args.iter().map(|s| s.to_string()));
    let result = run_local(log_prefix, &argv, timeout).await;
    if !result.ok {
        return None;
    }
    Some(result.stdout)
}

#[cfg(test)]
mod tests {
    use super::*;

    use crate::test_support::ExecutableFixture;

    #[tokio::test]
    async fn run_local_handles_empty_argv_and_captures_stdout() {
        let empty = run_local("test", &[], Duration::from_secs(1)).await;
        assert!(!empty.ok);
        assert_eq!(empty.status, -1);
        assert_eq!(empty.stderr, "empty argv");

        let fixture = ExecutableFixture::new().await;
        let script = fixture
            .script("echo-ok", "printf 'hello %s\\n' \"$1\"")
            .await;
        let out = run_cmd("test", &script, &["world"], Duration::from_secs(2)).await;
        assert_eq!(out.as_deref(), Some("hello world\n"));
        assert_eq!(
            find_binary(&script, "nonexistent-flash-terminal-tool").await,
            Some(script)
        );
        fixture.cleanup().await;
    }
}
