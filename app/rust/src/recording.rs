//! A video being recorded by the in-vault camera.
//!
//! Android's encoder pushes frames, while the vault pulls what it encrypts.
//! [`Recording`] connects them: frames go into an MP4 writer, whose output
//! goes through a short queue to a thread that runs a normal import. So a
//! recording is encrypted while it is made, whatever its length, and only
//! the last moments of it are ever in memory.

use std::io::{self, Read, Write};
use std::sync::mpsc::{self, Receiver, RecvTimeoutError, SyncSender};
use std::sync::Arc;
use std::thread::{self, JoinHandle};
use std::time::Duration;

use vault_core::media::mp4::{Mp4Info, Mp4Writer, TrackKind};
use vault_core::store::ImportRequest;
use zeroize::Zeroizing;

use crate::api::vault::VaultError;
use crate::documents::Session;
use crate::shared::SharedStore;

/// Writes waiting to be encrypted. The MP4 writer makes them up to 256 KiB
/// each, and waits when the queue is full.
const QUEUE: usize = 4;
/// How often a waiting import looks whether the vault is locking.
const POLL: Duration = Duration::from_millis(50);

pub(crate) struct Recording {
    mp4: Mp4Writer<Sender>,
    import: JoinHandle<Result<String, VaultError>>,
}

impl Recording {
    /// Starts importing a new video into the vault that `session` is of.
    pub(crate) fn start(
        store: Arc<SharedStore>,
        session: Session,
        request: ImportRequest,
        info: Mp4Info,
    ) -> Result<Self, VaultError> {
        store.documents.check(session)?;
        let (sender, receiver) = mpsc::sync_channel(QUEUE);
        let mp4 = Mp4Writer::new(Sender(sender), info).map_err(|_| VaultError::InvalidInput)?;
        let import = thread::Builder::new()
            .spawn(move || {
                let input = Incoming {
                    receiver,
                    current: Zeroizing::default(),
                    position: 0,
                    ended: false,
                };
                store.import(session, input, request).map(|id| id.to_hex())
            })
            .map_err(|_| VaultError::Internal)?;
        Ok(Self { mp4, import })
    }

    /// Adds an encoded frame. Fails if the import stopped, for example
    /// because the vault locked; [`Recording::finish`] says why.
    pub(crate) fn write_sample(
        &mut self,
        track: TrackKind,
        data: &[u8],
        time: i64,
        keyframe: bool,
    ) -> io::Result<()> {
        self.mp4.write_sample(track, data, time, keyframe)
    }

    /// Completes the video and returns the new item's id. Dropping a
    /// recording instead keeps nothing of it.
    pub(crate) fn finish(self) -> Result<String, VaultError> {
        let written = self.mp4.finish().and_then(|sender| sender.send(None));
        // If writing failed, the queue was dropped without its end marker,
        // so the import fails too, and it knows the reason.
        let imported = self.import.join().map_err(|_| VaultError::Internal)?;
        written.map_err(|_| imported.clone().err().unwrap_or(VaultError::Internal))?;
        imported
    }
}

/// The writing end. `None` marks the end of a complete file; without it the
/// import fails, so a broken-off recording never looks complete.
struct Sender(SyncSender<Option<Zeroizing<Vec<u8>>>>);

impl Sender {
    fn send(&self, bytes: Option<Zeroizing<Vec<u8>>>) -> io::Result<()> {
        self.0
            .send(bytes)
            .map_err(|_| io::ErrorKind::BrokenPipe.into())
    }
}

impl Write for Sender {
    fn write(&mut self, bytes: &[u8]) -> io::Result<usize> {
        self.send(Some(Zeroizing::new(bytes.to_vec())))?;
        Ok(bytes.len())
    }

    fn flush(&mut self) -> io::Result<()> {
        Ok(())
    }
}

/// The reading end.
struct Incoming {
    receiver: Receiver<Option<Zeroizing<Vec<u8>>>>,
    current: Zeroizing<Vec<u8>>,
    position: usize,
    ended: bool,
}

impl Read for Incoming {
    fn read(&mut self, buf: &mut [u8]) -> io::Result<usize> {
        while self.position == self.current.len() {
            if self.ended {
                return Ok(0);
            }
            match self.receiver.recv_timeout(POLL) {
                Ok(Some(bytes)) => {
                    self.current = bytes;
                    self.position = 0;
                }
                Ok(None) => self.ended = true,
                // The caller tries again, and `SharedStore` then checks for
                // a lock. Without this a lock would wait for the next frame.
                Err(RecvTimeoutError::Timeout) => {
                    return Err(io::ErrorKind::Interrupted.into());
                }
                Err(RecvTimeoutError::Disconnected) => {
                    return Err(io::ErrorKind::UnexpectedEof.into());
                }
            }
        }
        let rest = &self.current[self.position..];
        let n = rest.len().min(buf.len());
        buf[..n].copy_from_slice(&rest[..n]);
        self.position += n;
        Ok(n)
    }
}

#[cfg(test)]
mod tests {
    use std::path::{Path, PathBuf};

    use vault_core::media::mp4::VideoTrack;
    use vault_core::store::{ItemType, ListFilter};
    use vault_core::{KdfParams, VaultStore};

    use super::*;

    fn unlocked(dir: &Path) -> (Arc<SharedStore>, PathBuf) {
        let mut store = VaultStore::open(dir).expect("open");
        let vault = store
            .create_vault(b"correct horse", KdfParams::MOBILE)
            .expect("create")
            .vault_id;
        store.unlock(b"correct horse").expect("unlock");
        let blobs = dir.join("vaults").join(vault.to_hex()).join("blobs");
        (Arc::new(SharedStore::new(store)), blobs)
    }

    fn start(store: &Arc<SharedStore>) -> Result<Recording, VaultError> {
        Recording::start(
            Arc::clone(store),
            store.session()?,
            ImportRequest::new("clip.mp4", ItemType::Video, 0),
            Mp4Info {
                created_at: 0,
                rotation: 0,
                location: None,
                video: VideoTrack {
                    width: 64,
                    height: 64,
                    sps: vec![0x67, 0x42, 0xC0, 0x1E],
                    pps: vec![0x68, 0xCE],
                },
                audio: None,
            },
        )
    }

    fn frame(recording: &mut Recording, time: i64) -> io::Result<()> {
        recording.write_sample(TrackKind::Video, &[7; 100_000], time, true)
    }

    fn count(dir: &Path) -> usize {
        std::fs::read_dir(dir).expect("blobs").count()
    }

    #[test]
    fn records_into_the_vault_or_keeps_nothing() {
        let dir = tempfile::tempdir().expect("tempdir");
        let (store, blobs) = unlocked(dir.path());

        // Finished: the whole file is there, and more than the queue holds.
        let mut recording = start(&store).expect("start");
        for i in 0..30 {
            frame(&mut recording, i * 33_000).expect("frame");
        }
        let id = recording.finish().expect("finish");
        let items = store.read().expect("read").list(ListFilter::default());
        let items = items.expect("list");
        assert_eq!(items.len(), 1);
        assert_eq!(items[0].id.to_hex(), id);
        assert!(items[0].size > 3_000_000);
        let mut file = Vec::new();
        store.read_to(items[0].id, &mut file).expect("read back");
        assert_eq!(&file[4..8], b"ftyp");
        assert!(file.windows(4).any(|w| w == b"moov"));
        assert_eq!(count(&blobs), 1);

        // Dropped: nothing is kept.
        let mut recording = start(&store).expect("start");
        frame(&mut recording, 0).expect("frame");
        let Recording { mp4, import } = recording;
        drop(mp4);
        assert!(import.join().expect("join").is_err());
        assert_eq!(count(&blobs), 1);

        // No frames: not a video.
        assert!(start(&store).expect("start").finish().is_err());
        assert_eq!(count(&blobs), 1);

        // Locked meanwhile, while no frames arrive.
        let mut recording = start(&store).expect("start");
        frame(&mut recording, 0).expect("frame");
        store.lock();
        assert_eq!(recording.finish(), Err(VaultError::Locked));
        assert_eq!(count(&blobs), 1);
        assert_eq!(start(&store).err(), Some(VaultError::Locked));
    }
}
