//! Cell geometry for hint targets: the terminal window split evenly over the
//! client grid or, for Alacritty, the cell pixels it reports to tmux in a
//! supported layout.

use std::collections::HashMap;
use std::future::Future;
use std::path::PathBuf;
use std::sync::{LazyLock, Mutex};
use std::time::SystemTime;

use crate::hints::ClientLayout;
use crate::processes::process_command;
use crate::remote::executable_name;

const ALACRITTY_BUNDLES: [&str; 2] = ["org.alacritty", "io.alacritty"];

#[derive(Clone, Copy, Debug, Default, PartialEq)]
struct AlacrittyLayout {
    padding_x: f64,
    padding_y: f64,
}

fn toml_non_negative_number(value: &toml::Value) -> Option<f64> {
    let n = value
        .as_float()
        .or_else(|| value.as_integer().map(|v| v as f64))?;
    (n.is_finite() && n >= 0.0).then_some(n)
}

fn supported_alacritty_layout(text: &str) -> Option<AlacrittyLayout> {
    let config = toml::from_str::<toml::Value>(text).ok()?;
    if config.get("import").is_some()
        || config
            .get("general")
            .and_then(|v| v.get("import"))
            .is_some()
    {
        return None;
    }
    let window = config.get("window")?;
    if window.get("decorations").and_then(toml::Value::as_str) != Some("None")
        || window.get("dynamic_padding").and_then(toml::Value::as_bool) != Some(true)
    {
        return None;
    }
    let (padding_x, padding_y) = match window.get("padding") {
        None => (0.0, 0.0),
        Some(padding) => {
            let table = padding.as_table()?;
            let x = match table.get("x") {
                None => 0.0,
                Some(v) => toml_non_negative_number(v)?,
            };
            let y = match table.get("y") {
                None => 0.0,
                Some(v) => toml_non_negative_number(v)?,
            };
            (x, y)
        }
    };
    Some(AlacrittyLayout {
        padding_x,
        padding_y,
    })
}

const PID_CACHE_LIMIT: usize = 64;
const LAYOUT_CACHE_LIMIT: usize = 16;

/// Cached parsed Alacritty config selector per running pid so repeat hint and
/// text-grid activations never re-read process argv. Only the parsed config
/// selector is retained — never the raw command line or `-e` arguments.
#[derive(Default)]
struct AlacrittyPidCache {
    entries: HashMap<i64, Option<Option<PathBuf>>>,
}

impl AlacrittyPidCache {
    fn get(&self, pid: i64) -> Option<Option<Option<PathBuf>>> {
        self.entries.get(&pid).cloned()
    }

    fn insert(&mut self, pid: i64, config: Option<Option<PathBuf>>) {
        if self.entries.len() >= PID_CACHE_LIMIT && !self.entries.contains_key(&pid) {
            self.entries.clear();
        }
        self.entries.insert(pid, config);
    }

    fn invalidate(&mut self, pid: Option<i64>) {
        match pid {
            Some(pid) => {
                self.entries.remove(&pid);
            }
            None => self.entries.clear(),
        }
    }
}

static ALACRITTY_PID_CACHE: LazyLock<Mutex<AlacrittyPidCache>> =
    LazyLock::new(|| Mutex::new(AlacrittyPidCache::default()));

type AlacrittyLayoutCache = HashMap<String, (SystemTime, Option<AlacrittyLayout>)>;
static ALACRITTY_LAYOUT_CACHE: LazyLock<Mutex<AlacrittyLayoutCache>> =
    LazyLock::new(|| Mutex::new(HashMap::new()));

/// Evict cached Alacritty launch-config state when an app exits so a reused
/// pid never inherits a prior process's config selector.
pub(crate) fn invalidate_alacritty_pid(pid: Option<i64>) {
    ALACRITTY_PID_CACHE
        .lock()
        .unwrap_or_else(|e| e.into_inner())
        .invalidate(pid);
}

async fn resolve_alacritty_config_override<F, Fut>(
    cache: &Mutex<AlacrittyPidCache>,
    pid: i64,
    read_command: F,
) -> Option<Option<PathBuf>>
where
    F: FnOnce(i64) -> Fut,
    Fut: Future<Output = Option<String>>,
{
    if let Some(cached) = cache.lock().unwrap_or_else(|e| e.into_inner()).get(pid) {
        return cached;
    }
    let command = read_command(pid).await?;
    let parsed = alacritty_config_override(&command);
    cache
        .lock()
        .unwrap_or_else(|e| e.into_inner())
        .insert(pid, parsed.clone());
    parsed
}

fn alacritty_config_override(command: &str) -> Option<Option<PathBuf>> {
    // ps does not preserve argv boundaries. Accept only unambiguous shapes;
    // never guess a quoted/spaced path or a process with geometry overrides.
    let words: Vec<_> = command.split_whitespace().collect();
    if !words
        .first()
        .is_some_and(|program| executable_name(program) == "alacritty")
    {
        return None;
    }
    let mut path = None;
    let mut index = 1;
    while index < words.len() {
        match words[index] {
            "-e" | "--command" => return (index + 1 < words.len()).then_some(path),
            "--title" | "-T" => {
                words.get(index + 1)?;
                index += 2;
            }
            "--config-file" => {
                let value = words.get(index + 1)?;
                if path.is_some() || !value.starts_with('/') {
                    return None;
                }
                path = Some(PathBuf::from(value));
                index += 2;
            }
            option if option.starts_with("--config-file=") => {
                let value = option.strip_prefix("--config-file=")?;
                if path.is_some() || !value.starts_with('/') {
                    return None;
                }
                path = Some(PathBuf::from(value));
                index += 1;
            }
            option if option.starts_with("--title=") => {
                index += 1;
            }
            _ => return None,
        }
    }
    Some(path)
}

async fn alacritty_layout_supported(pid: i64) -> Option<AlacrittyLayout> {
    let config_override =
        resolve_alacritty_config_override(&ALACRITTY_PID_CACHE, pid, process_command).await?;
    let home = std::env::var("HOME").ok()?;
    let paths = if let Some(path) = config_override {
        vec![path]
    } else {
        // An alternate environment's search root is not proof of the running
        // GUI instance's config. Require an explicit path for that case.
        if std::env::var("XDG_CONFIG_HOME").is_ok_and(|path| path != format!("{home}/.config")) {
            return None;
        }
        vec![
            PathBuf::from(format!("{home}/.config/alacritty/alacritty.toml")),
            PathBuf::from(format!("{home}/.config/alacritty.toml")),
            PathBuf::from(format!("{home}/.alacritty.toml")),
        ]
    };
    for path in paths {
        let Ok(metadata) = tokio::fs::metadata(&path).await else {
            continue;
        };
        if !metadata.is_file() || metadata.len() > 256 * 1024 {
            return None;
        }
        let path = path.to_string_lossy().into_owned();
        let modified = metadata.modified().ok()?;
        if let Some((cached_modified, layout)) = ALACRITTY_LAYOUT_CACHE
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .get(&path)
            .copied()
            && cached_modified == modified
        {
            return layout;
        }
        let file = tokio::fs::File::open(&path).await.ok()?;
        use tokio::io::AsyncReadExt;
        let mut text = String::new();
        if file
            .take(256 * 1024 + 1)
            .read_to_string(&mut text)
            .await
            .is_err()
            || text.len() > 256 * 1024
        {
            return None;
        }
        let layout = supported_alacritty_layout(&text);
        let mut cache = ALACRITTY_LAYOUT_CACHE
            .lock()
            .unwrap_or_else(|e| e.into_inner());
        if cache.len() >= LAYOUT_CACHE_LIMIT && !cache.contains_key(&path) {
            cache.clear();
        }
        cache.insert(path, (modified, layout));
        return layout;
    }
    None
}

/// Alacritty reports its cell dimensions to tmux, including font zoom and
/// offsets. Depending on the Alacritty version and display setup, those
/// dimensions arrive either in physical pixels (`scale`) or in logical points
/// (`1.0`). Its undecorated, dynamically padded grid is centered in the
/// captured window with less than one cell of dynamic slack beyond configured
/// `[window.padding]`, rounded down in physical pixels.
#[allow(clippy::too_many_arguments)]
fn reported_geometry(
    win_w: f64,
    win_h: f64,
    cols: i64,
    rows: i64,
    cell_width: i64,
    cell_height: i64,
    display_scale: Option<f64>,
    layout: AlacrittyLayout,
) -> Option<(f64, f64, f64, f64)> {
    let scale = display_scale.filter(|v| v.is_finite() && *v > 0.0)?;
    if cols <= 0
        || rows <= 0
        || cell_width <= 0
        || cell_height <= 0
        || !win_w.is_finite()
        || !win_h.is_finite()
        || win_w <= 0.0
        || win_h <= 0.0
        || !layout.padding_x.is_finite()
        || layout.padding_x < 0.0
        || !layout.padding_y.is_finite()
        || layout.padding_y < 0.0
    {
        return None;
    }
    let candidates: &[f64] = if (scale - 1.0).abs() > f64::EPSILON {
        &[scale, 1.0]
    } else {
        &[1.0]
    };
    for &unit_scale in candidates {
        let cell_w = cell_width as f64 / unit_scale;
        let cell_h = cell_height as f64 / unit_scale;
        let spare_x = win_w - cols as f64 * cell_w;
        let spare_y = win_h - rows as f64 * cell_h;
        if spare_x < -1e-6 || spare_y < -1e-6 {
            continue;
        }
        let dyn_x = spare_x - 2.0 * layout.padding_x;
        let dyn_y = spare_y - 2.0 * layout.padding_y;
        // `dynamic_padding = true` adds strictly less than one cell per axis
        // beyond `2 * window.padding` (1 pt slack allows pixel rounding of
        // configured padding).
        if dyn_x < -1.0 || dyn_x > cell_w + 1.0 || dyn_y < -1.0 || dyn_y > cell_h + 1.0 {
            continue;
        }
        return Some((
            cell_w,
            cell_h,
            ((spare_x.max(0.0) * scale) / 2.0).floor() / scale,
            ((spare_y.max(0.0) * scale) / 2.0).floor() / scale,
        ));
    }
    None
}

/// Whether `bundle_id`'s cells are read from what the terminal reports, so
/// they cannot be told without the window they are in.
pub(crate) fn reports_cells(bundle_id: &str) -> bool {
    ALACRITTY_BUNDLES.contains(&bundle_id)
}

pub(crate) async fn resolve_geometry(
    bundle_id: &str,
    pid: i64,
    win_w: f64,
    win_h: f64,
    layout: &ClientLayout,
    display_scale: Option<f64>,
) -> Option<(f64, f64, f64, f64)> {
    if ALACRITTY_BUNDLES.contains(&bundle_id) {
        let alacritty_layout = alacritty_layout_supported(pid).await?;
        return reported_geometry(
            win_w,
            win_h,
            layout.columns,
            layout.rows,
            layout.cell_width,
            layout.cell_height,
            display_scale,
            alacritty_layout,
        );
    }
    Some((
        win_w / layout.columns as f64,
        win_h / layout.rows as f64,
        0.0,
        0.0,
    ))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn reported_cells_fit_the_undecorated_alacritty_grid_at_display_scale() {
        let zero_pad = AlacrittyLayout::default();
        // Physical-pixel reporting (Alacritty <= 0.16 on 2x Retina).
        assert_eq!(
            reported_geometry(2048.0, 1122.0, 256, 70, 16, 32, Some(2.0), zero_pad),
            Some((8.0, 16.0, 0.0, 1.0))
        );
        assert_eq!(
            reported_geometry(803.0, 603.0, 80, 30, 20, 40, Some(2.0), zero_pad),
            Some((10.0, 20.0, 1.5, 1.5))
        );
        // Logical-point reporting (Alacritty 0.17+ on 2x Retina: 1920x1050, 240x65, 8x16 cells).
        assert_eq!(
            reported_geometry(1920.0, 1050.0, 240, 65, 8, 16, Some(2.0), zero_pad),
            Some((8.0, 16.0, 0.0, 5.0))
        );
        // Non-zero configured `[window.padding]` works for both physical and logical cell units.
        let padded = AlacrittyLayout {
            padding_x: 12.0,
            padding_y: 10.0,
        };
        assert_eq!(
            reported_geometry(744.0, 428.0, 80, 24, 18, 34, Some(2.0), padded),
            Some((9.0, 17.0, 12.0, 10.0))
        );
        assert_eq!(
            reported_geometry(744.0, 428.0, 80, 24, 9, 17, Some(2.0), padded),
            Some((9.0, 17.0, 12.0, 10.0))
        );
        // 1x non-Retina display.
        assert_eq!(
            reported_geometry(805.0, 605.0, 80, 30, 10, 20, Some(1.0), zero_pad),
            Some((10.0, 20.0, 2.0, 2.0))
        );
        for scale in [None, Some(0.0), Some(-1.0), Some(f64::NAN)] {
            assert!(reported_geometry(800.0, 600.0, 80, 30, 20, 40, scale, zero_pad).is_none());
        }
        assert!(reported_geometry(800.0, 600.0, 80, 30, 0, 40, Some(2.0), zero_pad).is_none());
        assert!(reported_geometry(799.0, 600.0, 80, 30, 20, 40, Some(2.0), zero_pad).is_none());
        // Mismatched cell metrics whose leftover exceeds one dynamic-padding cell are rejected.
        assert!(reported_geometry(1920.0, 1050.0, 240, 65, 5, 10, Some(2.0), zero_pad).is_none());

        assert_eq!(
            supported_alacritty_layout("[window]\ndecorations = 'None'\ndynamic_padding = true"),
            Some(zero_pad)
        );
        assert_eq!(
            supported_alacritty_layout(
                "[window]\ndecorations = 'None'\ndynamic_padding = true\npadding = { x = 12, y = 10 }"
            ),
            Some(padded)
        );
        for config in [
            "",
            "[window]\ndecorations = 'Full'\ndynamic_padding = true",
            "[window]\ndecorations = 'None'\ndynamic_padding = false",
            "[window]\ndecorations = 'None'\ndynamic_padding = true\npadding = { x = -1, y = 0 }",
            "[window]\ndecorations = 'None'\ndynamic_padding = true\npadding = 'bad'",
            "[general]\nimport = ['other.toml']\n[window]\ndecorations = 'None'\ndynamic_padding = true",
        ] {
            assert_eq!(supported_alacritty_layout(config), None, "{config}");
        }
    }

    #[test]
    fn alacritty_launch_config_is_explicit_or_unambiguous() {
        assert_eq!(
            alacritty_config_override(
                "alacritty --title fixture --config-file /tmp/fixture.toml -e tmux -o child-argument"
            ),
            Some(Some(PathBuf::from("/tmp/fixture.toml")))
        );
        assert_eq!(
            alacritty_config_override("alacritty -T fixture --command sh -c example"),
            Some(None)
        );
        assert_eq!(
            alacritty_config_override("/Applications/Alacritty.app/Contents/MacOS/alacritty"),
            Some(None)
        );
        assert_eq!(
            alacritty_config_override("alacritty --config-file /tmp/fixture.toml"),
            Some(Some(PathBuf::from("/tmp/fixture.toml")))
        );
        assert_eq!(
            alacritty_config_override("alacritty --config-file=/tmp/fixture.toml"),
            Some(Some(PathBuf::from("/tmp/fixture.toml")))
        );
        for command in [
            "alacritty -o window.decorations=Full",
            "alacritty --option window.dynamic_padding=false",
            "alacritty --config-file /tmp/has spaces.toml",
            "alacritty --config-file relative.toml",
            "alacritty --config-file /tmp/a -o window.decorations=Full",
            "other",
        ] {
            assert_eq!(alacritty_config_override(command), None, "{command}");
        }
    }

    #[tokio::test]
    async fn alacritty_pid_cache_reuses_parsed_config_and_invalidates_on_exit() {
        use std::sync::atomic::{AtomicUsize, Ordering};

        let cache = Mutex::new(AlacrittyPidCache::default());
        let probes = AtomicUsize::new(0);
        let probe = |reply: Option<&str>| {
            let reply = reply.map(str::to_string);
            let probes = &probes;
            move |_pid| async move {
                probes.fetch_add(1, Ordering::SeqCst);
                reply
            }
        };

        // Cold read queries once and caches the parsed config selector.
        let first = resolve_alacritty_config_override(
            &cache,
            101,
            probe(Some("alacritty --config-file /tmp/a.toml -e tmux")),
        )
        .await;
        assert_eq!(first, Some(Some(PathBuf::from("/tmp/a.toml"))));
        assert_eq!(probes.load(Ordering::SeqCst), 1);

        // Warm read hits the PID cache without invoking `process_command`.
        let second = resolve_alacritty_config_override(&cache, 101, probe(Some("other"))).await;
        assert_eq!(second, Some(Some(PathBuf::from("/tmp/a.toml"))));
        assert_eq!(probes.load(Ordering::SeqCst), 1);

        // Unsupported launch flags are also cached so repeat activations skip `ps`.
        assert_eq!(
            resolve_alacritty_config_override(
                &cache,
                202,
                probe(Some("alacritty -o window.decorations=Full")),
            )
            .await,
            None
        );
        assert_eq!(
            resolve_alacritty_config_override(&cache, 202, probe(Some("alacritty"))).await,
            None
        );
        assert_eq!(probes.load(Ordering::SeqCst), 2);

        // Transient failure (`None` from `process_command`) is not cached.
        assert_eq!(
            resolve_alacritty_config_override(&cache, 303, probe(None)).await,
            None
        );
        assert_eq!(
            resolve_alacritty_config_override(&cache, 303, probe(Some("alacritty"))).await,
            Some(None)
        );
        assert_eq!(probes.load(Ordering::SeqCst), 4);

        // Single-PID invalidation evicts only that pid; other pids stay warm.
        cache.lock().unwrap().invalidate(Some(101));
        assert_eq!(
            resolve_alacritty_config_override(&cache, 303, probe(Some("other"))).await,
            Some(None)
        );
        assert_eq!(probes.load(Ordering::SeqCst), 4);
        assert_eq!(
            resolve_alacritty_config_override(
                &cache,
                101,
                probe(Some("alacritty --config-file /tmp/b.toml")),
            )
            .await,
            Some(Some(PathBuf::from("/tmp/b.toml")))
        );
        assert_eq!(probes.load(Ordering::SeqCst), 5);

        // `None` invalidation clears the entire cache.
        cache.lock().unwrap().invalidate(None);
        assert_eq!(
            resolve_alacritty_config_override(&cache, 303, probe(Some("alacritty"))).await,
            Some(None)
        );
        assert_eq!(probes.load(Ordering::SeqCst), 6);
    }
}
