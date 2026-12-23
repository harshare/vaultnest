//! Hides exact sizes. What is encrypted is first padded to one of a few
//! sizes, so that a file's size on disk or in a backup doesn't show which
//! original it holds, and so which vault it is in.
//!
//! Padding goes inside the encryption and changes no format: content is
//! followed by zeros, and records by spaces, which JSON allows. The real size
//! of content is in the item's sealed record. Blobs from before padding are
//! simply not padded.

use std::io::{self, Read, Write};

use zeroize::Zeroizing;

/// Smallest size content is padded to. Most thumbnails fit in it.
const MIN_BLOB: u64 = 16 * 1024;
/// Smallest size a record is padded to. Records without OCR text fit in it.
const MIN_RECORD: u64 = 1024;
/// Sizes between one power of two and the next. So padding adds at most 1/8.
const STEPS: u64 = 8;

/// The padded size of `len` bytes, but at least `min` (a power of two).
fn padded_len(len: u64, min: u64) -> u64 {
    if len <= min {
        return min;
    }
    len.next_multiple_of((1 << len.ilog2()) / STEPS)
}

/// The padded size of `len` bytes of content.
pub(crate) fn padded_blob_len(len: u64) -> u64 {
    padded_len(len, MIN_BLOB)
}

/// The padded size of a record of `len` bytes.
pub(crate) fn padded_record_len(len: u64) -> u64 {
    padded_len(len, MIN_RECORD)
}

/// A copy of `json` padded with spaces to `padded_len(its length)`. Not in
/// place, because growing a buffer can leave a copy of the plaintext behind.
pub(crate) fn pad_json(json: &[u8], padded_len: fn(u64) -> u64) -> Zeroizing<Vec<u8>> {
    let len = padded_len(json.len() as u64) as usize;
    let mut out = Zeroizing::new(vec![b' '; len]);
    out[..json.len()].copy_from_slice(json);
    out
}

/// Reads `inner`, then the zeros that pad it.
pub(crate) struct Padded<R> {
    inner: R,
    content: u64,
    /// Zeros still to come. `None` until `inner` ends.
    zeros: Option<u64>,
}

impl<R> Padded<R> {
    pub(crate) fn new(inner: R) -> Self {
        Self {
            inner,
            content: 0,
            zeros: None,
        }
    }

    /// Bytes read from `inner` so far.
    pub(crate) fn content_len(&self) -> u64 {
        self.content
    }
}

impl<R: Read> Read for Padded<R> {
    fn read(&mut self, buf: &mut [u8]) -> io::Result<usize> {
        if buf.is_empty() {
            return Ok(0);
        }
        let zeros = match self.zeros {
            Some(zeros) => zeros,
            None => {
                let n = self.inner.read(buf)?;
                self.content += n as u64;
                if n > 0 {
                    return Ok(n);
                }
                padded_blob_len(self.content) - self.content
            }
        };
        let n = zeros.min(buf.len() as u64);
        buf[..n as usize].fill(0);
        self.zeros = Some(zeros - n);
        Ok(n as usize)
    }
}

/// Passes the first `len` bytes on to `inner` and drops the padding.
pub(crate) struct Unpadded<W> {
    inner: W,
    left: u64,
}

impl<W> Unpadded<W> {
    pub(crate) fn new(inner: W, len: u64) -> Self {
        Self { inner, left: len }
    }

    /// Whether all `len` bytes arrived.
    pub(crate) fn is_complete(&self) -> bool {
        self.left == 0
    }
}

impl<W: Write> Write for Unpadded<W> {
    fn write(&mut self, buf: &[u8]) -> io::Result<usize> {
        if self.left == 0 {
            // Lets a writer that wants to stop say so during padding too.
            self.inner.flush()?;
            return Ok(buf.len());
        }
        let n = self.left.min(buf.len() as u64) as usize;
        let written = self.inner.write(&buf[..n])?;
        self.left -= written as u64;
        Ok(written)
    }

    fn flush(&mut self) -> io::Result<()> {
        self.inner.flush()
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn sizes_are_few_and_at_most_an_eighth_larger() {
        for (len, padded) in [
            (0, 16 * 1024),
            (1, 16 * 1024),
            (16 * 1024, 16 * 1024),
            (16 * 1024 + 1, 18 * 1024),
            (31 * 1024, 32 * 1024),
            (3_000_000, 12 * 256 * 1024),
            (1 << 30, 1 << 30),
        ] {
            assert_eq!(padded_blob_len(len), padded, "{len}");
        }
        let mut sizes = std::collections::BTreeSet::new();
        for len in (0..8 * 1024 * 1024).step_by(1009) {
            let padded = padded_blob_len(len);
            assert!(padded >= len);
            assert!(len < MIN_BLOB || padded - len <= len / STEPS);
            sizes.insert(padded);
        }
        // 9 doublings from 16 KiB to 8 MiB.
        assert_eq!(sizes.len(), 1 + 9 * STEPS as usize);
    }

    #[test]
    fn pads_and_unpads_streams() {
        for len in [0usize, 1, 5000, 16 * 1024, 16 * 1024 + 1, 200_000] {
            let data: Vec<u8> = (0..len).map(|i| i as u8 | 1).collect();
            let mut padded = Vec::new();
            let mut reader = Padded::new(&data[..]);
            reader.read_to_end(&mut padded).expect("read");
            assert_eq!(reader.content_len(), len as u64);
            assert_eq!(padded.len() as u64, padded_blob_len(len as u64));
            assert_eq!(padded[..len], data);
            assert!(padded[len..].iter().all(|b| *b == 0));

            let mut out = Vec::new();
            let mut writer = Unpadded::new(&mut out, len as u64);
            for part in padded.chunks(777) {
                writer.write_all(part).expect("write");
            }
            assert!(writer.is_complete());
            assert_eq!(out, data);
        }
        let mut writer = Unpadded::new(io::sink(), 10);
        writer.write_all(b"short").expect("write");
        assert!(!writer.is_complete());
    }

    #[test]
    fn padded_json_still_parses() {
        let json = pad_json(br#"{"a":[1,2]}"#, padded_record_len);
        assert_eq!(json.len(), 1024);
        let value: serde_json::Value = serde_json::from_slice(&json).expect("parse");
        assert_eq!(value["a"][1], 2);
    }
}
