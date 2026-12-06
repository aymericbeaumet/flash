//! `tile` and `workspace` command types and argument parser.

use flash_plugin::CommandView;

use crate::geometry::WindowFocusDirection;

/// `tile layout --type=`: the focused window's container.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum TilingLayoutRequest {
    Tiles,
    Accordion,
    Horizontal,
    Vertical,
    /// tiles <-> accordion.
    Toggle,
}

impl TilingLayoutRequest {
    pub fn parse(raw: &str) -> Option<Self> {
        match raw {
            "tiles" => Some(Self::Tiles),
            "accordion" => Some(Self::Accordion),
            "horizontal" => Some(Self::Horizontal),
            "vertical" => Some(Self::Vertical),
            "toggle" => Some(Self::Toggle),
            _ => None,
        }
    }
}

/// `tile resize --dimension=`: `smart` is the axis of the focused window's container.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum TilingResizeDimension {
    Width,
    Height,
    Smart,
}

impl TilingResizeDimension {
    pub fn parse(raw: &str) -> Option<Self> {
        match raw {
            "width" => Some(Self::Width),
            "height" => Some(Self::Height),
            "smart" => Some(Self::Smart),
            _ => None,
        }
    }
}

/// The `tile` topic: the focused window's place in its workspace's tree.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum TilingCommand {
    Move(WindowFocusDirection),
    Swap(WindowFocusDirection),
    Join(WindowFocusDirection),
    Layout(TilingLayoutRequest),
    /// Points; positive grows the window.
    Resize {
        dimension: TilingResizeDimension,
        amount: i32,
    },
    Balance,
    Flatten,
    Float,
    Fullscreen,
}

/// The `workspace` topic: emulated workspaces over the displays.
#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub enum WorkspaceCommand {
    SwitchTo(String),
    Next,
    Previous,
    BackAndForth,
    MoveWindow(String),
    MoveToMonitor(i32),
    List,
}

/// Unified parsed command request dispatched to the tiling engine.
#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub enum ParsedCommand {
    Tile(TilingCommand),
    Workspace(WorkspaceCommand),
}

/// Outcome of executing a `tile` or `workspace` command.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum TilingOutcome {
    Done,
    Output(String),
    Failed(String),
}

/// Parse a `PerformParams::Command` view into a typed `tile` or `workspace` command.
/// Returns `Ok(None)` if the command topic/subcommand does not belong to this plugin.
pub fn parse_command(view: CommandView<'_>) -> Result<Option<ParsedCommand>, String> {
    match (view.command, view.subcommand) {
        ("tile", "move") => {
            let dir = parse_direction(view)?;
            Ok(Some(ParsedCommand::Tile(TilingCommand::Move(dir))))
        }
        ("tile", "swap") => {
            let dir = parse_direction(view)?;
            Ok(Some(ParsedCommand::Tile(TilingCommand::Swap(dir))))
        }
        ("tile", "join") => {
            let dir = parse_direction(view)?;
            Ok(Some(ParsedCommand::Tile(TilingCommand::Join(dir))))
        }
        ("tile", "layout") => {
            let raw = view.value("type").ok_or_else(|| {
                "tile layout requires --type=tiles|accordion|horizontal|vertical|toggle".to_owned()
            })?;
            let req = TilingLayoutRequest::parse(raw).ok_or_else(|| {
                format!("tile layout: invalid --type={raw} (expected tiles, accordion, horizontal, vertical, or toggle)")
            })?;
            Ok(Some(ParsedCommand::Tile(TilingCommand::Layout(req))))
        }
        ("tile", "resize") => {
            let raw_dim = view
                .value("dimension")
                .ok_or_else(|| "tile resize requires --dimension=width|height|smart".to_owned())?;
            let dimension = TilingResizeDimension::parse(raw_dim).ok_or_else(|| {
                format!(
                    "tile resize: invalid --dimension={raw_dim} (expected width, height, or smart)"
                )
            })?;
            let raw_amount = view
                .value("amount")
                .ok_or_else(|| "tile resize requires --amount=<points>".to_owned())?;
            let trimmed = raw_amount.strip_prefix('+').unwrap_or(raw_amount);
            let amount: i32 = trimmed
                .parse()
                .map_err(|_| format!("tile resize: invalid --amount={raw_amount}"))?;
            if amount == 0 || amount.abs() > 10_000 {
                return Err(
                    "tile resize: --amount must be a non-zero integer within -10000..=10000"
                        .to_owned(),
                );
            }
            Ok(Some(ParsedCommand::Tile(TilingCommand::Resize {
                dimension,
                amount,
            })))
        }
        ("tile", "balance") => {
            reject_extra_args(view)?;
            Ok(Some(ParsedCommand::Tile(TilingCommand::Balance)))
        }
        ("tile", "flatten") => {
            reject_extra_args(view)?;
            Ok(Some(ParsedCommand::Tile(TilingCommand::Flatten)))
        }
        ("tile", "float") => {
            reject_extra_args(view)?;
            Ok(Some(ParsedCommand::Tile(TilingCommand::Float)))
        }
        ("tile", "fullscreen") => {
            reject_extra_args(view)?;
            Ok(Some(ParsedCommand::Tile(TilingCommand::Fullscreen)))
        }
        ("workspace", "switch") => {
            let name = view
                .value("name")
                .ok_or_else(|| "workspace switch requires --name=<workspace>".to_owned())?;
            Ok(Some(ParsedCommand::Workspace(WorkspaceCommand::SwitchTo(
                name.to_owned(),
            ))))
        }
        ("workspace", "next") => {
            reject_extra_args(view)?;
            Ok(Some(ParsedCommand::Workspace(WorkspaceCommand::Next)))
        }
        ("workspace", "previous") => {
            reject_extra_args(view)?;
            Ok(Some(ParsedCommand::Workspace(WorkspaceCommand::Previous)))
        }
        ("workspace", "back_and_forth") => {
            reject_extra_args(view)?;
            Ok(Some(ParsedCommand::Workspace(
                WorkspaceCommand::BackAndForth,
            )))
        }
        ("workspace", "move_window") => {
            let name = view
                .value("name")
                .ok_or_else(|| "workspace move_window requires --name=<workspace>".to_owned())?;
            Ok(Some(ParsedCommand::Workspace(
                WorkspaceCommand::MoveWindow(name.to_owned()),
            )))
        }
        ("workspace", "move_to_monitor") => {
            let raw = view.value("direction").ok_or_else(|| {
                "workspace move_to_monitor requires --direction=next|previous".to_owned()
            })?;
            let step = match raw {
                "next" => 1,
                "previous" => -1,
                _ => {
                    return Err(format!(
                        "workspace move_to_monitor: invalid --direction={raw} (expected next or previous)"
                    ));
                }
            };
            Ok(Some(ParsedCommand::Workspace(
                WorkspaceCommand::MoveToMonitor(step),
            )))
        }
        ("workspace", "list") => {
            reject_extra_args(view)?;
            Ok(Some(ParsedCommand::Workspace(WorkspaceCommand::List)))
        }
        _ => Ok(None),
    }
}

fn parse_direction(view: CommandView<'_>) -> Result<WindowFocusDirection, String> {
    let raw = view.value("direction").ok_or_else(|| {
        format!(
            "{} {} requires --direction=left|right|up|down",
            view.command, view.subcommand
        )
    })?;
    WindowFocusDirection::parse(raw).ok_or_else(|| {
        format!(
            "{} {}: invalid --direction={raw} (expected left, right, up, or down)",
            view.command, view.subcommand
        )
    })
}

fn reject_extra_args(view: CommandView<'_>) -> Result<(), String> {
    if !view.args.is_empty() {
        return Err(format!(
            "{} {} takes no arguments",
            view.command, view.subcommand
        ));
    }
    Ok(())
}
