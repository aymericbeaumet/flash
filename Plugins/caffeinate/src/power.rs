//! Power-management assertions delegated to the Flash host (`host.power`)
//! behind an async trait seam so keep-awake logic is unit-tested without
//! holding the test machine awake.
//!
//! Assertions are tracked per plugin ID in the host and released automatically
//! if this plugin exits or crashes.

use std::fmt;
use std::future::Future;
use std::pin::Pin;

use flash_plugin::Context;

/// One assertion powerd holds on behalf of this plugin.
pub type AssertionId = u32;

/// An error returned by `host.power`.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct PowerError(pub String);

impl fmt::Display for PowerError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(f, "caffeinate: {}", self.0)
    }
}

pub type BoxFuture<'a, T> = Pin<Box<dyn Future<Output = T> + Send + 'a>>;

pub trait Power: Send + Sync {
    /// Take every assertion `caffeinate -dimsu` takes; `seconds` bounds them.
    fn acquire<'a>(
        &'a self,
        ctx: &'a Context,
        seconds: Option<u64>,
    ) -> BoxFuture<'a, Result<Vec<AssertionId>, PowerError>>;

    fn release<'a>(&'a self, ctx: &'a Context, assertions: Vec<AssertionId>) -> BoxFuture<'a, ()>;
}

/// Host-brokered IOKit power assertions via `host.power`.
pub struct HostPower;

impl Power for HostPower {
    fn acquire<'a>(
        &'a self,
        ctx: &'a Context,
        seconds: Option<u64>,
    ) -> BoxFuture<'a, Result<Vec<AssertionId>, PowerError>> {
        Box::pin(async move {
            ctx.host()
                .power_acquire(seconds)
                .await
                .map_err(|err| PowerError(err.0))
        })
    }

    fn release<'a>(&'a self, ctx: &'a Context, assertions: Vec<AssertionId>) -> BoxFuture<'a, ()> {
        Box::pin(async move {
            if !assertions.is_empty() {
                let _ = ctx.host().power_release(assertions).await;
            }
        })
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn error_prefixes_plugin_name() {
        assert_eq!(
            PowerError("power assertion failed (0xe00002bd)".into()).to_string(),
            "caffeinate: power assertion failed (0xe00002bd)"
        );
    }
}
