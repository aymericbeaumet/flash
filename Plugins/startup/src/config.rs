//! Projected `[startup]` configuration (`run`, `timeout_s`, `login_env`).

use std::collections::BTreeMap;

use flash_plugin::BinaryValue;
use serde::Deserialize;

/// Default per-command timeout in seconds (`MonitorRunDefaults.timeoutSeconds`).
pub const DEFAULT_TIMEOUT_SECS: u64 = 600;

/// Projected configuration for `[startup]`.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct StartupConfig {
    pub run: Vec<Vec<String>>,
    pub timeout_s: u64,
    pub login_env: BTreeMap<String, String>,
}

impl Default for StartupConfig {
    fn default() -> Self {
        Self {
            run: Vec::new(),
            timeout_s: DEFAULT_TIMEOUT_SECS,
            login_env: BTreeMap::new(),
        }
    }
}

/// JSON payload accepted by `startup.v1` `configure`, `run_at_launch`, and
/// `mount.config["startup_config_json"]`.
#[derive(Clone, Debug, Default, Deserialize)]
pub struct ConfigPatch {
    #[serde(default)]
    pub run: Option<Vec<Vec<String>>>,
    #[serde(default)]
    pub timeout_s: Option<u64>,
    #[serde(default)]
    pub login_env: Option<BTreeMap<String, String>>,
}

impl StartupConfig {
    /// Apply any fields present in `patch` onto this configuration.
    pub fn apply_patch(&mut self, patch: ConfigPatch) {
        if let Some(run) = patch.run {
            self.run = run;
        }
        if let Some(timeout_s) = patch.timeout_s {
            self.timeout_s = timeout_s;
        }
        if let Some(login_env) = patch.login_env {
            self.login_env = login_env;
        }
    }

    /// Apply projected configuration from `plugin.mount` / `core:config.changed`.
    ///
    /// Supports both the host's projected `startup_config_json` string and direct
    /// `run` / `timeout_s` / `login_env` keys.
    pub fn apply_binary_map(&mut self, map: &BTreeMap<String, BinaryValue>) {
        if let Some(json) = map.get("startup_config_json").and_then(BinaryValue::as_str)
            && let Ok(patch) = serde_json::from_str::<ConfigPatch>(json)
        {
            self.apply_patch(patch);
        }

        if let Some(raw_run) = map.get("run").and_then(BinaryValue::as_array)
            && let Some(parsed_run) = parse_run_list(raw_run)
        {
            self.run = parsed_run;
        }

        if let Some(timeout_s) = map.get("timeout_s").and_then(BinaryValue::as_u64) {
            self.timeout_s = timeout_s;
        }

        if let Some(raw_env) = map.get("login_env").and_then(BinaryValue::as_map) {
            let mut env = BTreeMap::new();
            for (key, value) in raw_env {
                if let Some(val) = value.as_str() {
                    env.insert(key.clone(), val.to_owned());
                }
            }
            self.login_env = env;
        }
    }
}

fn parse_run_list(entries: &[BinaryValue]) -> Option<Vec<Vec<String>>> {
    let mut commands = Vec::with_capacity(entries.len());
    for entry in entries {
        let words = entry.as_array()?;
        let mut argv = Vec::with_capacity(words.len());
        for word in words {
            argv.push(word.as_str()?.to_owned());
        }
        commands.push(argv);
    }
    Some(commands)
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn default_config_is_empty_with_600s_timeout() {
        let cfg = StartupConfig::default();
        assert!(cfg.run.is_empty());
        assert_eq!(cfg.timeout_s, 600);
        assert!(cfg.login_env.is_empty());
    }

    #[test]
    fn apply_patch_updates_present_fields_and_preserves_omitted_ones() {
        let mut cfg = StartupConfig {
            run: vec![vec!["killall".into(), "Dock".into()]],
            timeout_s: 30,
            login_env: BTreeMap::from([("PATH".into(), "/usr/bin".into())]),
        };

        cfg.apply_patch(ConfigPatch {
            run: Some(vec![vec!["true".into()]]),
            timeout_s: None,
            login_env: None,
        });
        assert_eq!(cfg.run, vec![vec!["true".to_owned()]]);
        assert_eq!(cfg.timeout_s, 30);
        assert_eq!(
            cfg.login_env.get("PATH").map(String::as_str),
            Some("/usr/bin")
        );

        cfg.apply_patch(ConfigPatch {
            run: Some(Vec::new()),
            timeout_s: Some(45),
            login_env: Some(BTreeMap::new()),
        });
        assert!(cfg.run.is_empty());
        assert_eq!(cfg.timeout_s, 45);
        assert!(cfg.login_env.is_empty());
    }

    #[test]
    fn apply_binary_map_reads_projected_json_and_direct_keys() {
        let projected = json!({
            "run": [["defaults", "write", "com.apple.dock", "autohide", "-bool", "true"], ["killall", "Dock"]],
            "timeout_s": 45,
            "login_env": {"PATH": "/opt/homebrew/bin:/usr/bin", "HOME": "/Users/test"}
        });
        let map = BTreeMap::from([(
            "startup_config_json".to_owned(),
            BinaryValue::String(projected.to_string()),
        )]);

        let mut cfg = StartupConfig::default();
        cfg.apply_binary_map(&map);
        assert_eq!(cfg.run.len(), 2);
        assert_eq!(cfg.run[1], vec!["killall", "Dock"]);
        assert_eq!(cfg.timeout_s, 45);
        assert_eq!(
            cfg.login_env.get("PATH").map(String::as_str),
            Some("/opt/homebrew/bin:/usr/bin")
        );

        let direct = match BinaryValue::from_json_value(json!({
            "run": [["flash", "caffeinate", "on", "--minutes=60"]],
            "timeout_s": 12,
            "login_env": {"FOO": "bar"}
        })) {
            BinaryValue::Map(m) => m,
            _ => panic!("expected map"),
        };
        let mut direct_cfg = StartupConfig::default();
        direct_cfg.apply_binary_map(&direct);
        assert_eq!(
            direct_cfg.run,
            vec![vec!["flash", "caffeinate", "on", "--minutes=60"]]
        );
        assert_eq!(direct_cfg.timeout_s, 12);
        assert_eq!(
            direct_cfg.login_env.get("FOO").map(String::as_str),
            Some("bar")
        );
    }
}
