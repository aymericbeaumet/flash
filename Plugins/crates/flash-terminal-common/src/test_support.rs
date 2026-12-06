//! Temporary executable script fixtures shared by terminal plugin unit tests.

use std::os::unix::fs::PermissionsExt;
use std::path::PathBuf;
use std::sync::atomic::{AtomicU64, Ordering};

pub struct ExecutableFixture(pub PathBuf);

impl ExecutableFixture {
    pub async fn new() -> Self {
        static SEQUENCE: AtomicU64 = AtomicU64::new(0);
        let path = std::env::temp_dir().join(format!(
            "flash-terminal-test-{}-{}",
            std::process::id(),
            SEQUENCE.fetch_add(1, Ordering::Relaxed)
        ));
        tokio::fs::create_dir_all(&path).await.unwrap();
        Self(path)
    }

    pub async fn script(&self, name: &str, body: &str) -> String {
        let path = self.0.join(name);
        tokio::fs::write(&path, format!("#!/bin/sh\n{body}\n"))
            .await
            .unwrap();
        tokio::fs::set_permissions(&path, std::fs::Permissions::from_mode(0o700))
            .await
            .unwrap();
        path.to_string_lossy().into_owned()
    }

    pub async fn cleanup(self) {
        tokio::fs::remove_dir_all(self.0).await.unwrap();
    }
}
