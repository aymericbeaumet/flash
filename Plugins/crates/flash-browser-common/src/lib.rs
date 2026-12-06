//! Shared zero-unsafe browser plugin runtime: parameterized tab navigation
//! routes, AppleScript browser dialect operations, tab catalog / scripted
//! browser lifecycle, and (behind the `sqlite` feature) lazy 0600-snapshot
//! history and bookmark helpers.

pub mod applescript;
pub mod catalog;
#[cfg(feature = "sqlite")]
pub mod history;
pub mod route;
