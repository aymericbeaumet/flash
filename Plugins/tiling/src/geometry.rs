//! NSScreen geometry, display ownership, directional focus planning, and window rules.

use flash_plugin::{BinaryValue, HostWindowRule, HostWindowScreen, Rect as WireRect};
use serde::{Deserialize, Serialize};

use crate::settings::TilingLayoutKind;

/// Standard Accessibility window role and subrole constants.
pub const AX_WINDOW_ROLE: &str = "AXWindow";
pub const AX_STANDARD_WINDOW_SUBROLE: &str = "AXStandardWindow";

/// Point in NSScreen coordinates (origin at primary display's bottom-left, y up).
#[derive(Debug, Clone, Copy, PartialEq, Default, Serialize, Deserialize)]
pub struct Point {
    pub x: f64,
    pub y: f64,
}

impl Point {
    pub const fn new(x: f64, y: f64) -> Self {
        Self { x, y }
    }
}

/// Width and height in points.
#[derive(Debug, Clone, Copy, PartialEq, Default, Serialize, Deserialize)]
pub struct Size {
    pub width: f64,
    pub height: f64,
}

impl Size {
    pub const fn new(width: f64, height: f64) -> Self {
        Self { width, height }
    }
}

/// Rectangle in NSScreen coordinates (origin at primary display's bottom-left, y up).
#[derive(Debug, Clone, Copy, PartialEq, Default, Serialize, Deserialize)]
pub struct Frame {
    pub x: f64,
    pub y: f64,
    pub width: f64,
    pub height: f64,
}

impl Frame {
    pub const ZERO: Self = Self {
        x: 0.0,
        y: 0.0,
        width: 0.0,
        height: 0.0,
    };

    pub const fn new(x: f64, y: f64, width: f64, height: f64) -> Self {
        Self {
            x,
            y,
            width,
            height,
        }
    }

    pub const fn min_x(self) -> f64 {
        self.x
    }

    pub const fn min_y(self) -> f64 {
        self.y
    }

    pub fn max_x(self) -> f64 {
        self.x + self.width
    }

    pub fn max_y(self) -> f64 {
        self.y + self.height
    }

    pub fn mid_x(self) -> f64 {
        self.x + self.width / 2.0
    }

    pub fn mid_y(self) -> f64 {
        self.y + self.height / 2.0
    }

    pub const fn size(self) -> Size {
        Size::new(self.width, self.height)
    }

    pub fn center(self) -> Point {
        Point::new(self.mid_x(), self.mid_y())
    }

    pub fn is_finite_positive(self) -> bool {
        self.x.is_finite()
            && self.y.is_finite()
            && self.width.is_finite()
            && self.height.is_finite()
            && self.width > 0.0
            && self.height > 0.0
    }

    /// CoreGraphics `CGRect.contains(CGPoint)` semantics: `[minX, maxX) × [minY, maxY)`.
    pub fn contains_point(self, point: Point) -> bool {
        self.width > 0.0
            && self.height > 0.0
            && point.x >= self.min_x()
            && point.x < self.max_x()
            && point.y >= self.min_y()
            && point.y < self.max_y()
    }

    /// CoreGraphics `CGRect.integral`: floor origin, ceil far edge.
    pub fn integral(self) -> Self {
        let min_x = self.x.floor();
        let min_y = self.y.floor();
        let max_x = (self.x + self.width).ceil();
        let max_y = (self.y + self.height).ceil();
        Self::new(min_x, min_y, max_x - min_x, max_y - min_y)
    }

    pub fn inset_by(self, dx: f64, dy: f64) -> Self {
        Self::new(
            self.x + dx,
            self.y + dy,
            (self.width - 2.0 * dx).max(0.0),
            (self.height - 2.0 * dy).max(0.0),
        )
    }

    pub fn offset_by(self, dx: f64, dy: f64) -> Self {
        Self::new(self.x + dx, self.y + dy, self.width, self.height)
    }

    /// Overlap area between two rectangles, or `0.0` when disjoint.
    pub fn intersection_area(self, other: Self) -> f64 {
        let min_x = self.min_x().max(other.min_x());
        let min_y = self.min_y().max(other.min_y());
        let max_x = self.max_x().min(other.max_x());
        let max_y = self.max_y().min(other.max_y());
        if max_x > min_x && max_y > min_y {
            (max_x - min_x) * (max_y - min_y)
        } else {
            0.0
        }
    }

    /// CoreGraphics `CGRect.intersects`: true when rectangles overlap with non-empty interior.
    pub fn intersects(self, other: Self) -> bool {
        self.width > 0.0
            && self.height > 0.0
            && other.width > 0.0
            && other.height > 0.0
            && self.min_x() < other.max_x()
            && other.min_x() < self.max_x()
            && self.min_y() < other.max_y()
            && other.min_y() < self.max_y()
    }
}

impl From<WireRect> for Frame {
    fn from(r: WireRect) -> Self {
        Self::new(r.x, r.y, r.width, r.height)
    }
}

impl From<Frame> for WireRect {
    fn from(f: Frame) -> Self {
        Self {
            x: f.x,
            y: f.y,
            width: f.width,
            height: f.height,
        }
    }
}

/// One display layout in global NSScreen coordinates.
#[derive(Debug, Clone, PartialEq)]
pub struct WindowScreenLayout {
    pub identity: String,
    pub frame: Frame,
    pub usable_frame: Frame,
    pub is_main: bool,
    pub is_active: bool,
}

impl WindowScreenLayout {
    pub fn new(identity: impl Into<String>, frame: Frame, usable_frame: Frame) -> Self {
        let is_main = frame.x == 0.0 && frame.y == 0.0;
        Self {
            identity: identity.into(),
            frame,
            usable_frame,
            is_main,
            is_active: is_main,
        }
    }
}

impl From<HostWindowScreen> for WindowScreenLayout {
    fn from(s: HostWindowScreen) -> Self {
        Self {
            identity: s.identity,
            frame: s.frame.into(),
            usable_frame: s.usable_frame.into(),
            is_main: s.is_main,
            is_active: s.is_active,
        }
    }
}

/// Cardinal direction for tree operations and directional focus.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum WindowFocusDirection {
    Left,
    Right,
    Up,
    Down,
}

impl WindowFocusDirection {
    pub fn parse(raw: &str) -> Option<Self> {
        match raw {
            "left" => Some(Self::Left),
            "right" => Some(Self::Right),
            "up" => Some(Self::Up),
            "down" => Some(Self::Down),
            _ => None,
        }
    }

    pub const fn as_str(self) -> &'static str {
        match self {
            Self::Left => "left",
            Self::Right => "right",
            Self::Up => "up",
            Self::Down => "down",
        }
    }

    /// Left and up come first in a container's child order.
    pub const fn toward_start(self) -> bool {
        matches!(self, Self::Left | Self::Up)
    }
}

/// Nearest candidate in `direction` from `source_id`, matching `WindowFocusPlanner.nearest`.
pub fn nearest_in_direction<ID: Clone + Eq>(
    direction: WindowFocusDirection,
    source_id: &ID,
    windows: &[(ID, Frame)],
) -> Option<ID> {
    let (_, source) = windows.iter().find(|(id, _)| id == source_id)?;
    let origin = source.center();
    let mut best: Option<(ID, f64, usize)> = None;
    for (index, (id, frame)) in windows.iter().enumerate() {
        if id == source_id {
            continue;
        }
        let point = frame.center();
        let (primary, cross_gap) = match direction {
            WindowFocusDirection::Left => (
                origin.x - point.x,
                0.0_f64.max((source.min_y() - frame.max_y()).max(frame.min_y() - source.max_y())),
            ),
            WindowFocusDirection::Right => (
                point.x - origin.x,
                0.0_f64.max((source.min_y() - frame.max_y()).max(frame.min_y() - source.max_y())),
            ),
            WindowFocusDirection::Up => (
                point.y - origin.y,
                0.0_f64.max((source.min_x() - frame.max_x()).max(frame.min_x() - source.max_x())),
            ),
            WindowFocusDirection::Down => (
                origin.y - point.y,
                0.0_f64.max((source.min_x() - frame.max_x()).max(frame.min_x() - source.max_x())),
            ),
        };
        if primary <= 0.0 {
            continue;
        }
        let score = primary + cross_gap * 4.0;
        let better = match best {
            None => true,
            Some((_, best_score, best_index)) => {
                if score == best_score {
                    index < best_index
                } else {
                    score < best_score
                }
            }
        };
        if better {
            best = Some((id.clone(), score, index));
        }
    }
    best.map(|(id, _, _)| id)
}

/// Named window placement slots matching `WindowPosition`.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum WindowPosition {
    TopLeft,
    TopRight,
    BottomLeft,
    BottomRight,
    LeftHalf,
    RightHalf,
    TopHalf,
    BottomHalf,
    Maximized,
    Centered,
}

impl WindowPosition {
    pub fn parse(raw: &str) -> Option<Self> {
        match raw.to_ascii_lowercase().as_str() {
            "topleft" => Some(Self::TopLeft),
            "topright" => Some(Self::TopRight),
            "bottomleft" => Some(Self::BottomLeft),
            "bottomright" => Some(Self::BottomRight),
            "lefthalf" => Some(Self::LeftHalf),
            "righthalf" => Some(Self::RightHalf),
            "tophalf" => Some(Self::TopHalf),
            "bottomhalf" => Some(Self::BottomHalf),
            "maximized" => Some(Self::Maximized),
            "centered" => Some(Self::Centered),
            _ => None,
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq)]
pub struct ProportionalWindowFrame {
    pub x_percent: f64,
    pub y_percent: f64,
    pub width_percent: f64,
    pub height_percent: f64,
}

#[derive(Debug, Clone, Copy, PartialEq)]
pub enum WindowLayout {
    Position(WindowPosition),
    Proportional(ProportionalWindowFrame),
}

#[derive(Debug, Clone, Copy, PartialEq)]
pub struct MoveWindowParams {
    pub layout: Option<WindowLayout>,
    pub screen: i32,
}

/// A slot's edges on whole points so neighboring slots share an exact edge.
pub fn point_aligned(rect: Frame) -> Frame {
    let min_x = rect.min_x().round();
    let min_y = rect.min_y().round();
    Frame::new(
        min_x,
        min_y,
        rect.max_x().round() - min_x,
        rect.max_y().round() - min_y,
    )
}

/// Map a `WindowPosition` onto a slot of `vf` (NSScreen / Y-up).
pub fn rect_for_position(position: WindowPosition, vf: Frame) -> Frame {
    let half_w = vf.width / 2.0;
    let half_h = vf.height / 2.0;
    let raw = match position {
        WindowPosition::Maximized => vf,
        WindowPosition::LeftHalf => Frame::new(vf.min_x(), vf.min_y(), half_w, vf.height),
        WindowPosition::RightHalf => Frame::new(vf.mid_x(), vf.min_y(), half_w, vf.height),
        WindowPosition::TopHalf => Frame::new(vf.min_x(), vf.mid_y(), vf.width, half_h),
        WindowPosition::BottomHalf => Frame::new(vf.min_x(), vf.min_y(), vf.width, half_h),
        WindowPosition::TopLeft => Frame::new(vf.min_x(), vf.mid_y(), half_w, half_h),
        WindowPosition::TopRight => Frame::new(vf.mid_x(), vf.mid_y(), half_w, half_h),
        WindowPosition::BottomLeft => Frame::new(vf.min_x(), vf.min_y(), half_w, half_h),
        WindowPosition::BottomRight => Frame::new(vf.mid_x(), vf.min_y(), half_w, half_h),
        WindowPosition::Centered => {
            let w = vf.width * 0.7;
            let h = vf.height * 0.8;
            Frame::new(
                vf.min_x() + (vf.width - w) / 2.0,
                vf.min_y() + (vf.height - h) / 2.0,
                w,
                h,
            )
        }
    };
    point_aligned(raw)
}

/// Map a `WindowLayout` onto `usable_frame` (proportional x/y measured from top-left).
pub fn rect_for_layout(layout: WindowLayout, usable_frame: Frame) -> Frame {
    match layout {
        WindowLayout::Position(position) => rect_for_position(position, usable_frame),
        WindowLayout::Proportional(frame) => {
            let width = usable_frame.width * (frame.width_percent / 100.0);
            let height = usable_frame.height * (frame.height_percent / 100.0);
            point_aligned(Frame::new(
                usable_frame.min_x() + usable_frame.width * (frame.x_percent / 100.0),
                usable_frame.max_y() - usable_frame.height * (frame.y_percent / 100.0) - height,
                width,
                height,
            ))
        }
    }
}

/// Index of the display containing `frame`'s center, or the one it overlaps most.
pub fn screen_owning_index(frame: Frame, screens: &[WindowScreenLayout]) -> Option<usize> {
    let center = frame.center();
    if let Some(index) = screens.iter().position(|s| s.frame.contains_point(center)) {
        return Some(index);
    }
    let mut best_index = None;
    let mut best_area = 0.0_f64;
    for (index, screen) in screens.iter().enumerate() {
        let area = frame.intersection_area(screen.frame);
        if area > best_area {
            best_area = area;
            best_index = Some(index);
        }
    }
    best_index
}

pub fn screen_owning(frame: Frame, screens: &[WindowScreenLayout]) -> Option<&WindowScreenLayout> {
    screen_owning_index(frame, screens).map(|index| &screens[index])
}

pub fn screen_index(frame: Frame, screens: &[WindowScreenLayout]) -> usize {
    screen_owning_index(frame, screens).unwrap_or(0)
}

/// The display `offset` steps from `screens[index]`, walking left-to-right then top-to-bottom.
pub fn relative_screen_index(index: usize, offset: i32, screens: &[WindowScreenLayout]) -> usize {
    if screens.is_empty() || offset == 0 {
        return index;
    }
    let mut arranged: Vec<usize> = (0..screens.len()).collect();
    arranged.sort_by(|&lhs, &rhs| {
        let a = screens[lhs].frame;
        let b = screens[rhs].frame;
        if a.min_x() != b.min_x() {
            a.min_x().total_cmp(&b.min_x())
        } else {
            b.max_y().total_cmp(&a.max_y())
        }
    });
    let Some(position) = arranged.iter().position(|&i| i == index) else {
        return index;
    };
    let count = arranged.len() as isize;
    let next = (position as isize + offset as isize).rem_euclid(count) as usize;
    arranged[next]
}

/// One authored `[[window_rules]]` entry projected from the host.
#[derive(Debug, Clone, PartialEq, Default)]
pub struct WindowRule {
    pub bundle_id: Option<String>,
    pub app: Option<String>,
    pub title_contains: Option<String>,
    pub role: Option<String>,
    pub subrole: Option<String>,
    pub move_params: Option<MoveWindowParams>,
    pub floats: Option<bool>,
    pub workspace: Option<String>,
    pub layout: Option<TilingLayoutKind>,
}

impl WindowRule {
    pub fn has_tiling_action(&self) -> bool {
        self.floats.is_some() || self.workspace.is_some() || self.layout.is_some()
    }

    pub fn from_host(raw: HostWindowRule) -> Self {
        let layout = raw
            .move_position
            .as_deref()
            .and_then(WindowPosition::parse)
            .map(WindowLayout::Position)
            .or_else(|| {
                let (Some(x), Some(y), Some(w), Some(h)) =
                    (raw.move_x, raw.move_y, raw.move_width, raw.move_height)
                else {
                    return None;
                };
                if ![x, y, w, h]
                    .iter()
                    .all(|v| v.is_finite() && (0.0..=100.0).contains(v))
                    || w <= 0.0
                    || h <= 0.0
                    || x + w > 100.0
                    || y + h > 100.0
                {
                    return None;
                }
                Some(WindowLayout::Proportional(ProportionalWindowFrame {
                    x_percent: x,
                    y_percent: y,
                    width_percent: w,
                    height_percent: h,
                }))
            });
        let move_params = if layout.is_some() {
            Some(MoveWindowParams {
                layout,
                screen: raw.move_screen.unwrap_or(0),
            })
        } else if let Some(screen) = raw.move_screen
            && screen != 0
        {
            Some(MoveWindowParams {
                layout: None,
                screen,
            })
        } else {
            None
        };
        Self {
            bundle_id: raw.bundle_id,
            app: raw.app,
            title_contains: raw.title_contains,
            role: raw.role,
            subrole: raw.subrole,
            move_params,
            floats: raw.floats,
            workspace: raw.workspace,
            layout: raw.layout.as_deref().and_then(TilingLayoutKind::parse),
        }
    }

    pub fn from_binary_value(value: &BinaryValue) -> Option<Self> {
        let map = value.as_map()?;
        let get_str = |k: &str| {
            map.get(k)
                .and_then(BinaryValue::as_str)
                .map(ToOwned::to_owned)
        };
        let get_f64 = |k: &str| map.get(k).and_then(BinaryValue::as_f64);
        let get_i32 = |k: &str| {
            map.get(k)
                .and_then(BinaryValue::as_i64)
                .and_then(|v| i32::try_from(v).ok())
        };
        Some(Self::from_host(HostWindowRule {
            bundle_id: get_str("bundle_id"),
            app: get_str("app"),
            title_contains: get_str("title_contains"),
            role: get_str("role"),
            subrole: get_str("subrole"),
            floats: map.get("floats").and_then(BinaryValue::as_bool),
            workspace: get_str("workspace"),
            layout: get_str("layout"),
            move_position: get_str("move_position"),
            move_x: get_f64("move_x"),
            move_y: get_f64("move_y"),
            move_width: get_f64("move_width"),
            move_height: get_f64("move_height"),
            move_screen: get_i32("move_screen"),
        }))
    }

    /// First rule matching a window, calling lazy closures only when needed.
    pub fn first_matching<'a, FRole, FSubrole, FTitle, FPred>(
        rules: &'a [WindowRule],
        bundle_id: Option<&str>,
        app_name: Option<&str>,
        mut role: FRole,
        mut subrole: FSubrole,
        mut title: FTitle,
        predicate: FPred,
    ) -> Option<&'a WindowRule>
    where
        FRole: FnMut() -> Option<String>,
        FSubrole: FnMut() -> Option<String>,
        FTitle: FnMut() -> Option<String>,
        FPred: Fn(&WindowRule) -> bool,
    {
        let mut cached_role: Option<Option<String>> = None;
        let mut cached_subrole: Option<Option<String>> = None;
        let mut cached_title: Option<Option<String>> = None;
        let lower_app = app_name.map(str::to_lowercase);
        for rule in rules {
            if !predicate(rule) {
                continue;
            }
            if let Some(required_bundle) = rule.bundle_id.as_deref()
                && bundle_id != Some(required_bundle)
            {
                continue;
            }
            if let Some(required_app) = rule.app.as_deref()
                && lower_app.as_deref() != Some(required_app.to_lowercase().as_str())
            {
                continue;
            }
            if let Some(required_role) = rule.role.as_deref() {
                let val = cached_role.get_or_insert_with(&mut role);
                if val.as_deref() != Some(required_role) {
                    continue;
                }
            }
            if let Some(required_subrole) = rule.subrole.as_deref() {
                let val = cached_subrole.get_or_insert_with(&mut subrole);
                if val.as_deref() != Some(required_subrole) {
                    continue;
                }
            }
            if let Some(required_title) = rule.title_contains.as_deref() {
                let val = cached_title.get_or_insert_with(&mut title);
                let needle = required_title.to_lowercase();
                let matches = val
                    .as_deref()
                    .is_some_and(|t| t.to_lowercase().contains(&needle));
                if !matches {
                    continue;
                }
            }
            return Some(rule);
        }
        None
    }
}
