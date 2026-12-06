//! Tiling settings, gaps, layout/orientation enums, and monitor pinning patterns.

use std::collections::BTreeMap;

use flash_plugin::BinaryValue;
use serde::{Deserialize, Serialize};

use crate::geometry::WindowFocusDirection;
use crate::workspaces::TilingDisplay;

pub const GAP_MIN: i64 = 0;
pub const GAP_MAX: i64 = 200;
pub const ACCORDION_PADDING_MIN: i64 = 0;
pub const ACCORDION_PADDING_MAX: i64 = 200;
pub const DEFAULT_ACCORDION_PADDING: f64 = 30.0;

/// How a container shows its children: side by side (`tiles`) or stacked (`accordion`).
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Default, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum TilingLayoutKind {
    #[default]
    Tiles,
    Accordion,
}

impl TilingLayoutKind {
    pub fn parse(raw: &str) -> Option<Self> {
        match raw {
            "tiles" => Some(Self::Tiles),
            "accordion" => Some(Self::Accordion),
            _ => None,
        }
    }

    pub const fn as_str(self) -> &'static str {
        match self {
            Self::Tiles => "tiles",
            Self::Accordion => "accordion",
        }
    }

    pub const fn toggled(self) -> Self {
        match self {
            Self::Tiles => Self::Accordion,
            Self::Accordion => Self::Tiles,
        }
    }
}

/// The axis a container lays its children along.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Default, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum TilingOrientation {
    #[default]
    Horizontal,
    Vertical,
}

impl TilingOrientation {
    pub fn parse(raw: &str) -> Option<Self> {
        match raw {
            "horizontal" => Some(Self::Horizontal),
            "vertical" => Some(Self::Vertical),
            _ => None,
        }
    }

    pub const fn as_str(self) -> &'static str {
        match self {
            Self::Horizontal => "horizontal",
            Self::Vertical => "vertical",
        }
    }

    pub const fn opposite(self) -> Self {
        match self {
            Self::Horizontal => Self::Vertical,
            Self::Vertical => Self::Horizontal,
        }
    }

    pub const fn from_direction(direction: WindowFocusDirection) -> Self {
        match direction {
            WindowFocusDirection::Left | WindowFocusDirection::Right => Self::Horizontal,
            WindowFocusDirection::Up | WindowFocusDirection::Down => Self::Vertical,
        }
    }
}

/// Space between tiled windows (`inner`) and between them and the usable frame's edges (`outer`).
#[derive(Debug, Clone, Copy, PartialEq, Default)]
pub struct TilingGaps {
    pub inner_horizontal: f64,
    pub inner_vertical: f64,
    pub outer_left: f64,
    pub outer_right: f64,
    pub outer_top: f64,
    pub outer_bottom: f64,
}

impl TilingGaps {
    pub const ZERO: Self = Self {
        inner_horizontal: 0.0,
        inner_vertical: 0.0,
        outer_left: 0.0,
        outer_right: 0.0,
        outer_top: 0.0,
        outer_bottom: 0.0,
    };

    pub const fn uniform(inner: f64, outer: f64) -> Self {
        Self {
            inner_horizontal: inner,
            inner_vertical: inner,
            outer_left: outer,
            outer_right: outer,
            outer_top: outer,
            outer_bottom: outer,
        }
    }
}

/// Which display a workspace is pinned to: `main`, `secondary`, or 1-based index.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum TilingMonitorPattern {
    Main,
    Secondary,
    Index(usize),
}

impl TilingMonitorPattern {
    pub fn parse(raw: &str) -> Option<Self> {
        match raw.to_ascii_lowercase().as_str() {
            "main" => Some(Self::Main),
            "secondary" => Some(Self::Secondary),
            _ => {
                let index: usize = raw.parse().ok()?;
                (index >= 1).then_some(Self::Index(index))
            }
        }
    }

    pub fn resolve(self, displays: &[TilingDisplay]) -> Option<String> {
        match self {
            Self::Main => displays
                .iter()
                .find(|d| d.is_main)
                .map(|d| d.identity.clone()),
            Self::Secondary => displays
                .iter()
                .find(|d| !d.is_main)
                .map(|d| d.identity.clone()),
            Self::Index(index) => displays
                .get(index.checked_sub(1)?)
                .map(|d| d.identity.clone()),
        }
    }
}

/// Valid workspace name: non-empty, at most 32 Unicode scalar values, no whitespace or control chars.
pub fn is_valid_workspace_name(name: &str) -> bool {
    !name.is_empty()
        && name.chars().count() <= 32
        && name
            .chars()
            .all(|ch| !ch.is_whitespace() && (ch as u32) >= 0x20)
}

/// Configuration for the tiling plugin, decoded from `[plugins.tiling]`.
#[derive(Debug, Clone, PartialEq)]
pub struct TilingSettings {
    pub persist: bool,
    pub layout: TilingLayoutKind,
    /// `None` (`auto`): horizontal on wide displays, vertical on tall ones.
    pub orientation: Option<TilingOrientation>,
    pub gaps: TilingGaps,
    pub accordion_padding: f64,
    pub workspaces: Vec<String>,
    pub pinned: BTreeMap<String, TilingMonitorPattern>,
}

impl Default for TilingSettings {
    fn default() -> Self {
        Self {
            persist: true,
            layout: TilingLayoutKind::Tiles,
            orientation: None,
            gaps: TilingGaps::ZERO,
            accordion_padding: DEFAULT_ACCORDION_PADDING,
            workspaces: Vec::new(),
            pinned: BTreeMap::new(),
        }
    }
}

impl TilingSettings {
    pub fn from_config(config: &BTreeMap<String, BinaryValue>) -> Self {
        let persist = config
            .get("persist")
            .and_then(BinaryValue::as_bool)
            .unwrap_or(true);
        let layout = config
            .get("layout")
            .and_then(BinaryValue::as_str)
            .and_then(TilingLayoutKind::parse)
            .unwrap_or(TilingLayoutKind::Tiles);
        let orientation = config
            .get("orientation")
            .and_then(BinaryValue::as_str)
            .and_then(|raw| match raw {
                "auto" => None,
                other => TilingOrientation::parse(other),
            });
        let accordion_padding = config
            .get("accordion_padding")
            .and_then(BinaryValue::as_i64)
            .map(|v| v.clamp(ACCORDION_PADDING_MIN, ACCORDION_PADDING_MAX) as f64)
            .unwrap_or(DEFAULT_ACCORDION_PADDING);

        let read_gap = |key: &str| -> Option<f64> {
            config
                .get(key)
                .and_then(BinaryValue::as_i64)
                .map(|v| v.clamp(GAP_MIN, GAP_MAX) as f64)
        };
        let gap_inner = read_gap("gap_inner").unwrap_or(0.0);
        let gap_outer = read_gap("gap_outer").unwrap_or(0.0);
        let gaps = TilingGaps {
            inner_horizontal: read_gap("gap_inner_horizontal").unwrap_or(gap_inner),
            inner_vertical: read_gap("gap_inner_vertical").unwrap_or(gap_inner),
            outer_left: read_gap("gap_outer_left").unwrap_or(gap_outer),
            outer_right: read_gap("gap_outer_right").unwrap_or(gap_outer),
            outer_top: read_gap("gap_outer_top").unwrap_or(gap_outer),
            outer_bottom: read_gap("gap_outer_bottom").unwrap_or(gap_outer),
        };

        let mut workspaces = Vec::new();
        if let Some(items) = config.get("workspaces").and_then(BinaryValue::as_array) {
            for item in items {
                if let Some(name) = item.as_str()
                    && is_valid_workspace_name(name)
                    && !workspaces.iter().any(|existing| existing == name)
                {
                    workspaces.push(name.to_owned());
                }
            }
        }

        let mut pinned = BTreeMap::new();
        if let Some(items) = config.get("monitors").and_then(BinaryValue::as_array) {
            for item in items {
                if let Some(entry) = item.as_str()
                    && let Some((raw_ws, raw_pat)) = entry.split_once('=')
                {
                    let ws = raw_ws.trim();
                    let pat = raw_pat.trim();
                    if is_valid_workspace_name(ws)
                        && let Some(pattern) = TilingMonitorPattern::parse(pat)
                    {
                        pinned.insert(ws.to_owned(), pattern);
                    }
                }
            }
        }

        Self {
            persist,
            layout,
            orientation,
            gaps,
            accordion_padding,
            workspaces,
            pinned,
        }
    }
}
