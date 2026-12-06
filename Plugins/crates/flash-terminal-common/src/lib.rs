//! Shared zero-unsafe terminal screen parsing, link extraction, subprocess
//! helpers, native terminal grid projection, and AX window lookup used by
//! Flash's terminal plugins (`tmux`, `wezterm`, `kitty`).

pub mod ax_windows;
pub mod cli;
pub mod grid;
pub mod links;
pub mod pane_capture;
#[cfg(any(test, feature = "test-support"))]
pub mod test_support;
