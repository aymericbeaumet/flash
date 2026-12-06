//! Watches the local tmux socket directory (`tmux-$UID`) instead of rescanning
//! it on a timer.
//!
//! A tmux server starting or exiting links or unlinks its socket, a write to
//! the directory that kqueue reports as `EVFILT_VNODE`/`NOTE_WRITE`. Until the
//! first server has created the directory, its parent is watched for it to
//! appear; unrelated entries changing there are not reported. Waiting blocks
//! on one kqueue descriptor with an `EVFILT_USER` wake-up on drop, so waiting
//! uses zero timers, zero polling, and 100% safe `nix` wrappers.

use std::io;
use std::os::fd::{AsRawFd, OwnedFd};
use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::thread;

use nix::libc::timespec;
use nix::sys::event::{EvFlags, EventFilter, FilterFlag, KEvent, Kqueue};
use tokio::sync::mpsc;

const NO_WAIT: timespec = timespec {
    tv_sec: 0,
    tv_nsec: 0,
};
const WAKE_IDENT: usize = 1;

/// What the directory watch currently targets.
struct Watched {
    /// Held open for as long as the kqueue watches it; closing it removes
    /// the registration.
    _directory: OwnedFd,
    /// The socket directory itself, rather than its parent.
    socket_directory: bool,
}

pub(crate) struct SocketDirWatch {
    kqueue: Arc<Kqueue>,
    rx: mpsc::Receiver<io::Result<()>>,
}

impl Drop for SocketDirWatch {
    fn drop(&mut self) {
        let wake = KEvent::new(
            WAKE_IDENT,
            EventFilter::EVFILT_USER,
            EvFlags::empty(),
            FilterFlag::NOTE_TRIGGER,
            0,
            0,
        );
        let _ = self.kqueue.kevent(&[wake], &mut [], Some(NO_WAIT));
    }
}

impl SocketDirWatch {
    pub(crate) async fn new(socket_directory: PathBuf) -> io::Result<Self> {
        let kqueue = Arc::new(Kqueue::new()?);
        let register_wake = KEvent::new(
            WAKE_IDENT,
            EventFilter::EVFILT_USER,
            EvFlags::EV_ADD | EvFlags::EV_CLEAR,
            FilterFlag::empty(),
            0,
            0,
        );
        kqueue.kevent(&[register_wake], &mut [], Some(NO_WAIT))?;
        let mut watched = watch_async(&kqueue, &socket_directory).await?;

        let (tx, rx) = mpsc::channel(8);
        let worker_kq = Arc::clone(&kqueue);
        thread::Builder::new()
            .name("flash-tmux-kqueue".to_owned())
            .spawn(move || {
                let mut events = [KEvent::new(
                    0,
                    EventFilter::EVFILT_VNODE,
                    EvFlags::empty(),
                    FilterFlag::empty(),
                    0,
                    0,
                ); 8];
                loop {
                    let count = match worker_kq.kevent(&[], &mut events, None) {
                        Ok(count) => count,
                        Err(nix::errno::Errno::EINTR) => continue,
                        Err(err) => {
                            let _ = tx.blocking_send(Err(io::Error::from(err)));
                            return;
                        }
                    };
                    if count == 0 {
                        continue;
                    }
                    if events[..count]
                        .iter()
                        .any(|ev| ev.filter() == Ok(EventFilter::EVFILT_USER))
                    {
                        return;
                    }
                    let moved = events[..count].iter().any(|event| {
                        event.fflags().intersects(
                            FilterFlag::NOTE_DELETE
                                | FilterFlag::NOTE_RENAME
                                | FilterFlag::NOTE_REVOKE,
                        )
                    });
                    if watched.socket_directory && !moved {
                        if tx.blocking_send(Ok(())).is_err() {
                            return;
                        }
                        continue;
                    }
                    // The parent changed (the socket directory may have appeared), or
                    // the socket directory went away: retarget the watch.
                    let was_socket_directory = watched.socket_directory;
                    match watch(&worker_kq, &socket_directory) {
                        Ok(next) => {
                            watched = next;
                            if (was_socket_directory || watched.socket_directory)
                                && tx.blocking_send(Ok(())).is_err()
                            {
                                return;
                            }
                        }
                        Err(err) => {
                            let _ = tx.blocking_send(Err(err));
                            return;
                        }
                    }
                }
            })?;

        Ok(Self { kqueue, rx })
    }

    /// Wait until an entry of the socket directory appears or disappears, or
    /// the directory itself does.
    pub(crate) async fn changed(&mut self) -> io::Result<()> {
        match self.rx.recv().await {
            Some(result) => result,
            None => Err(io::Error::new(
                io::ErrorKind::BrokenPipe,
                "tmux socket watcher closed",
            )),
        }
    }
}

/// Watch the socket directory when it exists, else its parent (async path for startup).
async fn watch_async(kqueue: &Kqueue, socket_directory: &Path) -> io::Result<Watched> {
    let (directory, socket_dir) = match tokio::fs::File::open(socket_directory).await {
        Ok(directory) => (directory, true),
        Err(error) if error.kind() == io::ErrorKind::NotFound => {
            let parent = socket_directory
                .parent()
                .ok_or_else(|| io::Error::from(io::ErrorKind::NotFound))?;
            (tokio::fs::File::open(parent).await?, false)
        }
        Err(error) => return Err(error),
    };
    register_dir(
        kqueue,
        OwnedFd::from(directory.into_std().await),
        socket_dir,
    )
}

/// Watch the socket directory when it exists, else its parent (runs only on
/// the dedicated blocking kqueue thread, never on the async runtime).
#[allow(clippy::disallowed_methods)]
fn watch(kqueue: &Kqueue, socket_directory: &Path) -> io::Result<Watched> {
    let (directory, socket_dir) = match std::fs::File::open(socket_directory) {
        Ok(directory) => (directory, true),
        Err(error) if error.kind() == io::ErrorKind::NotFound => {
            let parent = socket_directory
                .parent()
                .ok_or_else(|| io::Error::from(io::ErrorKind::NotFound))?;
            (std::fs::File::open(parent)?, false)
        }
        Err(error) => return Err(error),
    };
    register_dir(kqueue, OwnedFd::from(directory), socket_dir)
}

fn register_dir(kqueue: &Kqueue, directory: OwnedFd, socket_dir: bool) -> io::Result<Watched> {
    let change = KEvent::new(
        directory.as_raw_fd() as usize,
        EventFilter::EVFILT_VNODE,
        EvFlags::EV_ADD | EvFlags::EV_CLEAR,
        FilterFlag::NOTE_WRITE
            | FilterFlag::NOTE_DELETE
            | FilterFlag::NOTE_RENAME
            | FilterFlag::NOTE_REVOKE,
        0,
        0,
    );
    kqueue.kevent(&[change], &mut [], Some(NO_WAIT))?;
    Ok(Watched {
        _directory: directory,
        socket_directory: socket_dir,
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::time::Duration;
    use tokio::time::timeout;

    const QUIET: Duration = Duration::from_millis(200);
    const PROMPT: Duration = Duration::from_secs(2);

    #[tokio::test]
    async fn reports_the_directory_appearing_and_its_entries_changing_only() {
        let root = std::env::temp_dir().join(format!("flash-tmux-watch-{}", std::process::id()));
        let _ = tokio::fs::remove_dir_all(&root).await;
        tokio::fs::create_dir_all(&root).await.unwrap();
        let socket_directory = root.join("tmux-501");
        let mut watch = SocketDirWatch::new(socket_directory.clone())
            .await
            .expect("watch");
        assert!(timeout(QUIET, watch.changed()).await.is_err(), "no change");

        // Unrelated churn beside the missing directory is not a change.
        tokio::fs::write(root.join("unrelated"), b"").await.unwrap();
        assert!(timeout(QUIET, watch.changed()).await.is_err());

        // The first server creating the directory is.
        tokio::fs::create_dir(&socket_directory).await.unwrap();
        timeout(PROMPT, watch.changed())
            .await
            .expect("directory appeared")
            .unwrap();

        // A socket appearing or disappearing in it is.
        let socket = socket_directory.join("default");
        tokio::fs::write(&socket, b"").await.unwrap();
        timeout(PROMPT, watch.changed())
            .await
            .expect("entry appeared")
            .unwrap();
        tokio::fs::remove_file(&socket).await.unwrap();
        timeout(PROMPT, watch.changed())
            .await
            .expect("entry removed")
            .unwrap();

        // Once the directory is watched, its parent's churn is not.
        tokio::fs::remove_file(root.join("unrelated"))
            .await
            .unwrap();
        assert!(timeout(QUIET, watch.changed()).await.is_err());

        // The directory going away is, and the watch falls back to waiting
        // for it to reappear.
        tokio::fs::remove_dir(&socket_directory).await.unwrap();
        timeout(PROMPT, watch.changed())
            .await
            .expect("directory removed")
            .unwrap();
        tokio::fs::create_dir(&socket_directory).await.unwrap();
        timeout(PROMPT, watch.changed())
            .await
            .expect("directory reappeared")
            .unwrap();

        tokio::fs::remove_dir_all(&root).await.unwrap();
    }
}
