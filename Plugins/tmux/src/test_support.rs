//! Fixtures shared by the unit tests of several modules.

pub(crate) use flash_terminal_common::test_support::ExecutableFixture;

use crate::clients::TmuxClient;

pub(crate) fn client(tty: &str, session: &str, client_pid: i64, activity: i64) -> TmuxClient {
    TmuxClient {
        tty: tty.to_string(),
        session: session.to_string(),
        client_pid,
        activity,
        backend_id: "local".to_string(),
        remote: false,
        ..TmuxClient::default()
    }
}
