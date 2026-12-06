//! Zero-unsafe `AF_UNIX` socket transport (`FLASH_PLUGIN_SOCK`), speaking
//! Protocol v1 fixed 16-byte binary frames with buffered 64 KiB reads and
//! vectored `writev` batching (no payload copy).

use std::io::{self, BufReader as StdBufReader, IoSlice, Read, Write};
use std::os::unix::net::UnixStream as StdUnixStream;

use tokio::io::{AsyncRead, AsyncReadExt, AsyncWrite, AsyncWriteExt, BufReader as TokioBufReader};
use tokio::net::UnixStream as TokioUnixStream;

use crate::generated::{BinaryError, Frame, FrameHeader, constants};

const READ_BUFFER_BYTES: usize = 64 * 1024;

/// Transport / framing error on the Protocol v1 binary socket.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum TransportError {
    TruncatedHeader,
    TruncatedPayload,
    Binary(BinaryError),
    Io(String),
}

impl std::fmt::Display for TransportError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            TransportError::TruncatedHeader => f.write_str("truncated 16-byte frame header"),
            TransportError::TruncatedPayload => f.write_str("truncated frame payload"),
            TransportError::Binary(err) => err.fmt(f),
            TransportError::Io(msg) => f.write_str(msg),
        }
    }
}

impl std::error::Error for TransportError {}

impl From<BinaryError> for TransportError {
    fn from(value: BinaryError) -> Self {
        TransportError::Binary(value)
    }
}

/// Read the required `FLASH_PLUGIN_SOCK` environment variable.
fn env_plugin_sock() -> io::Result<String> {
    let raw = std::env::var(constants::transport::ENV_SOCK_VAR).map_err(|_| {
        io::Error::new(
            io::ErrorKind::NotFound,
            format!("missing required {}", constants::transport::ENV_SOCK_VAR),
        )
    })?;
    let trimmed = raw.trim();
    if trimmed.is_empty() {
        return Err(io::Error::new(
            io::ErrorKind::InvalidInput,
            format!("empty {} value", constants::transport::ENV_SOCK_VAR),
        ));
    }
    Ok(trimmed.to_owned())
}

// ---------------------------------------------------------------------------
// Async transport (Tokio)
// ---------------------------------------------------------------------------

pub type AsyncReader = TokioBufReader<tokio::net::unix::OwnedReadHalf>;
pub type AsyncWriter = tokio::net::unix::OwnedWriteHalf;

/// Connect to the host's one-shot `AF_UNIX` handshake socket named by
/// `FLASH_PLUGIN_SOCK`. 100% safe Rust — zero raw file descriptors, zero
/// `unsafe`, and Rust's standard runtime already ignores `SIGPIPE`.
pub async fn open_async_transport() -> io::Result<(AsyncReader, AsyncWriter)> {
    let path = env_plugin_sock()?;
    let stream = TokioUnixStream::connect(&path).await?;
    let (reader, writer) = stream.into_split();
    Ok((
        TokioBufReader::with_capacity(READ_BUFFER_BYTES, reader),
        writer,
    ))
}

/// Read one framed Protocol v1 message from `reader`. Returns `Ok(None)` on clean EOF.
pub async fn read_frame_async<R: AsyncRead + Unpin>(
    reader: &mut R,
) -> Result<Option<Frame>, TransportError> {
    let mut raw_header = [0u8; FrameHeader::BYTE_COUNT];
    let mut read = 0usize;
    while read < raw_header.len() {
        match reader.read(&mut raw_header[read..]).await {
            Ok(0) => {
                return if read == 0 {
                    Ok(None)
                } else {
                    Err(TransportError::TruncatedHeader)
                };
            }
            Ok(n) => read += n,
            Err(err) if err.kind() == io::ErrorKind::Interrupted => continue,
            Err(err) => return Err(TransportError::Io(err.to_string())),
        }
    }
    let header = FrameHeader::decode_bytes(raw_header)?;
    let len = header.payload_len as usize;
    let mut payload = vec![0u8; len];
    if len > 0 {
        reader
            .read_exact(&mut payload)
            .await
            .map_err(|_| TransportError::TruncatedPayload)?;
    }
    let frame = Frame::decode_parts(header, &payload)?;
    Ok(Some(frame))
}

/// Write a batch of encoded `(header, payload)` frame pairs using vectored `write_vectored` (`writev`).
pub async fn write_batch_vectored<W: AsyncWrite + Unpin>(
    writer: &mut W,
    batch: &[([u8; FrameHeader::BYTE_COUNT], Vec<u8>)],
) -> io::Result<()> {
    if batch.is_empty() {
        return Ok(());
    }
    let mut slices: Vec<IoSlice<'_>> = Vec::with_capacity(batch.len() * 2);
    for (hdr, body) in batch {
        slices.push(IoSlice::new(hdr));
        if !body.is_empty() {
            slices.push(IoSlice::new(body));
        }
    }
    let mut cursor = 0usize;
    let mut offset = 0usize;
    while cursor < slices.len() {
        let mut active: Vec<IoSlice<'_>> = Vec::with_capacity(slices.len() - cursor);
        active.push(IoSlice::new(&slices[cursor][offset..]));
        for s in &slices[cursor + 1..] {
            active.push(IoSlice::new(s));
        }
        let written = writer.write_vectored(&active).await?;
        if written == 0 {
            return Err(io::Error::new(
                io::ErrorKind::WriteZero,
                "zero-byte vectored write",
            ));
        }
        let mut rem = written;
        while rem > 0 && cursor < slices.len() {
            let avail = slices[cursor].len() - offset;
            if rem < avail {
                offset += rem;
                rem = 0;
            } else {
                rem -= avail;
                cursor += 1;
                offset = 0;
            }
        }
    }
    writer.flush().await
}

/// Write a single frame asynchronously via vectored I/O (16-byte header + payload, zero copy).
pub async fn write_frame_async<W: AsyncWrite + Unpin>(
    writer: &mut W,
    frame: &Frame,
) -> Result<(), TransportError> {
    let parts = frame.encode_parts()?;
    write_batch_vectored(writer, &[parts])
        .await
        .map_err(|err| TransportError::Io(err.to_string()))
}

// ---------------------------------------------------------------------------
// Blocking zero-Tokio transport (for `run_sync`)
// ---------------------------------------------------------------------------

pub struct SyncTransport {
    reader: StdBufReader<StdUnixStream>,
    writer: StdUnixStream,
}

impl SyncTransport {
    pub fn open() -> io::Result<Self> {
        let path = env_plugin_sock()?;
        let stream = StdUnixStream::connect(&path)?;
        stream.set_nonblocking(false)?;
        Self::from_stream(stream)
    }

    pub fn from_stream(stream: StdUnixStream) -> io::Result<Self> {
        let writer = stream.try_clone()?;
        Ok(Self {
            reader: StdBufReader::with_capacity(READ_BUFFER_BYTES, stream),
            writer,
        })
    }

    pub fn read_frame(&mut self) -> Result<Option<Frame>, TransportError> {
        read_frame_sync(&mut self.reader)
    }

    pub fn write_frame(&mut self, frame: &Frame) -> Result<(), TransportError> {
        write_frame_sync(&mut self.writer, frame)
    }
}

pub fn read_frame_sync<R: Read>(reader: &mut R) -> Result<Option<Frame>, TransportError> {
    let mut raw_header = [0u8; FrameHeader::BYTE_COUNT];
    let mut read = 0usize;
    while read < raw_header.len() {
        match reader.read(&mut raw_header[read..]) {
            Ok(0) => {
                return if read == 0 {
                    Ok(None)
                } else {
                    Err(TransportError::TruncatedHeader)
                };
            }
            Ok(n) => read += n,
            Err(err) if err.kind() == io::ErrorKind::Interrupted => continue,
            Err(err) => return Err(TransportError::Io(err.to_string())),
        }
    }
    let header = FrameHeader::decode_bytes(raw_header)?;
    let len = header.payload_len as usize;
    let mut payload = vec![0u8; len];
    if len > 0 {
        reader
            .read_exact(&mut payload)
            .map_err(|_| TransportError::TruncatedPayload)?;
    }
    let frame = Frame::decode_parts(header, &payload)?;
    Ok(Some(frame))
}

pub fn write_frame_sync<W: Write>(writer: &mut W, frame: &Frame) -> Result<(), TransportError> {
    let (hdr, body) = frame.encode_parts()?;
    let slices: [IoSlice<'_>; 2] = [IoSlice::new(&hdr), IoSlice::new(&body)];
    let slice_count = if body.is_empty() { 1 } else { 2 };
    let mut idx = 0usize;
    let mut off = 0usize;
    while idx < slice_count {
        let mut active: [IoSlice<'_>; 2] = [IoSlice::new(&[]), IoSlice::new(&[])];
        let count = if idx == 0 && slice_count == 2 {
            active[0] = IoSlice::new(&slices[0][off..]);
            active[1] = slices[1];
            2
        } else {
            active[0] = IoSlice::new(&slices[idx][off..]);
            1
        };
        let n = writer
            .write_vectored(&active[..count])
            .map_err(|err| TransportError::Io(err.to_string()))?;
        if n == 0 {
            return Err(TransportError::Io("zero-byte write".into()));
        }
        let mut rem = n;
        while rem > 0 && idx < slice_count {
            let avail = slices[idx].len() - off;
            if rem < avail {
                off += rem;
                rem = 0;
            } else {
                rem -= avail;
                idx += 1;
                off = 0;
            }
        }
    }
    writer
        .flush()
        .map_err(|err| TransportError::Io(err.to_string()))
}
