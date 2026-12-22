//! Removes the location from a JPEG while it is being read.
//!
//! Photos are streamed into the vault, so this works on the stream: only
//! the metadata segments before the picture are looked at, one at a time,
//! and the picture itself passes through untouched.

use std::io::{self, Read};

use zeroize::{Zeroize, Zeroizing};

const SOI: [u8; 2] = [0xFF, 0xD8];
/// Start of scan: the picture follows.
const SOS: u8 = 0xDA;
/// Exif or XMP.
const APP1: u8 = 0xE1;
/// Photoshop and IPTC, which can name a place.
const APP13: u8 = 0xED;
const EXIF: &[u8] = b"Exif\0\0";
const TAG_GPS_IFD: u16 = 0x8825;
/// Marker, then a 16-bit length that counts itself.
const MAX_SEGMENT: usize = 2 + 0xFFFF;

/// A JPEG without its location: the Exif GPS block is removed, and XMP and
/// IPTC metadata are blanked. Other Exif fields, such as the orientation and
/// time, stay. Exif that can't be parsed is blanked too, since it can't be
/// checked. The size doesn't change.
///
/// Reading fails with [`io::ErrorKind::InvalidData`] if the input is not a
/// JPEG.
pub struct WithoutLocation<R> {
    input: R,
    /// The segment being handed out. Never grows past its first allocation,
    /// so no copy is left behind.
    segment: Zeroizing<Vec<u8>>,
    position: usize,
    state: State,
}

#[derive(Clone, Copy, PartialEq, Eq)]
enum State {
    Start,
    Metadata,
    Picture,
}

impl<R> core::fmt::Debug for WithoutLocation<R> {
    fn fmt(&self, f: &mut core::fmt::Formatter<'_>) -> core::fmt::Result {
        f.write_str("WithoutLocation([REDACTED])")
    }
}

impl<R: Read> WithoutLocation<R> {
    /// Wraps a JPEG.
    pub fn new(input: R) -> Self {
        Self {
            input,
            segment: Zeroizing::new(Vec::with_capacity(MAX_SEGMENT)),
            position: 0,
            state: State::Start,
        }
    }

    /// Reads the next `n` bytes onto the end of the segment.
    fn take(&mut self, n: usize) -> io::Result<()> {
        let start = self.segment.len();
        self.segment.resize(start + n, 0);
        self.input.read_exact(&mut self.segment[start..])
    }

    fn next_segment(&mut self) -> io::Result<()> {
        self.segment.as_mut_slice().zeroize();
        self.segment.clear();
        self.position = 0;
        self.take(2)?;
        if self.state == State::Start {
            if self.segment[..] != SOI {
                return Err(io::ErrorKind::InvalidData.into());
            }
            self.state = State::Metadata;
            return Ok(());
        }
        if self.segment[0] != 0xFF {
            return Err(io::ErrorKind::InvalidData.into());
        }
        // Any number of 0xFF may come before a marker.
        while self.segment[1] == 0xFF {
            self.input.read_exact(&mut self.segment[1..])?;
        }
        let marker = self.segment[1];
        if marker == SOS {
            self.state = State::Picture;
            return Ok(());
        }
        self.take(2)?;
        let length = usize::from(u16::from_be_bytes([self.segment[2], self.segment[3]]));
        self.take(length.checked_sub(2).ok_or(io::ErrorKind::InvalidData)?)?;
        let payload = &mut self.segment[4..];
        match marker {
            APP1 => {
                let removed = payload.strip_prefix_mut(EXIF).and_then(remove_gps);
                if removed.is_none() {
                    payload.zeroize();
                }
            }
            APP13 => payload.zeroize(),
            _ => {}
        }
        Ok(())
    }
}

impl<R: Read> Read for WithoutLocation<R> {
    fn read(&mut self, buf: &mut [u8]) -> io::Result<usize> {
        if buf.is_empty() {
            return Ok(0);
        }
        if self.position == self.segment.len() {
            if self.state == State::Picture {
                return self.input.read(buf);
            }
            self.next_segment()?;
        }
        let rest = &self.segment[self.position..];
        let n = rest.len().min(buf.len());
        buf[..n].copy_from_slice(&rest[..n]);
        self.position += n;
        Ok(n)
    }
}

trait StripPrefixMut {
    fn strip_prefix_mut(&mut self, prefix: &[u8]) -> Option<&mut [u8]>;
}

impl StripPrefixMut for [u8] {
    fn strip_prefix_mut(&mut self, prefix: &[u8]) -> Option<&mut [u8]> {
        if self.starts_with(prefix) {
            self.get_mut(prefix.len()..)
        } else {
            None
        }
    }
}

const ENTRY_LEN: usize = 12;

/// The TIFF structure inside an Exif segment.
struct Tiff<'a> {
    bytes: &'a mut [u8],
    big_endian: bool,
}

impl Tiff<'_> {
    fn u16(&self, at: usize) -> Option<u16> {
        let b = self.bytes.get(at..at.checked_add(2)?)?.try_into().ok()?;
        Some(if self.big_endian {
            u16::from_be_bytes(b)
        } else {
            u16::from_le_bytes(b)
        })
    }

    fn offset(&self, at: usize) -> Option<usize> {
        let b = self.bytes.get(at..at.checked_add(4)?)?.try_into().ok()?;
        usize::try_from(if self.big_endian {
            u32::from_be_bytes(b)
        } else {
            u32::from_le_bytes(b)
        })
        .ok()
    }

    fn set_u16(&mut self, at: usize, value: u16) -> Option<()> {
        let b = if self.big_endian {
            value.to_be_bytes()
        } else {
            value.to_le_bytes()
        };
        self.bytes.get_mut(at..at + 2)?.copy_from_slice(&b);
        Some(())
    }

    fn blank(&mut self, at: usize, len: usize) -> Option<()> {
        self.bytes.get_mut(at..at.checked_add(len)?)?.zeroize();
        Some(())
    }

    /// Blanks a directory and every value it points to.
    fn blank_directory(&mut self, at: usize) -> Option<()> {
        let count = usize::from(self.u16(at)?);
        for i in 0..count {
            let entry = at + 2 + i * ENTRY_LEN;
            let size = match self.u16(entry + 2)? {
                1 | 2 | 6 | 7 => 1,
                3 | 8 => 2,
                4 | 9 | 11 => 4,
                5 | 10 | 12 => 8,
                _ => return None,
            };
            let len = self.offset(entry + 4)?.checked_mul(size)?;
            if len > 4 {
                let value = self.offset(entry + 8)?;
                self.blank(value, len)?;
            }
        }
        self.blank(at, 2 + count * ENTRY_LEN)
    }
}

/// Removes the GPS block. `None` if the structure makes no sense; then
/// nothing in it can be trusted to be clean.
fn remove_gps(bytes: &mut [u8]) -> Option<()> {
    let big_endian = match bytes.get(..4)? {
        b"MM\0\x2A" => true,
        b"II\x2A\0" => false,
        _ => return None,
    };
    let mut tiff = Tiff { bytes, big_endian };
    let mut directory = tiff.offset(4)?;
    // The photo's own directory, then its thumbnail's. More is not Exif, and
    // could be a loop.
    for _ in 0..2 {
        if directory == 0 {
            return Some(());
        }
        let mut count = usize::from(tiff.u16(directory)?);
        let mut i = 0;
        while i < count {
            let entry = directory + 2 + i * ENTRY_LEN;
            if tiff.u16(entry)? != TAG_GPS_IFD {
                i += 1;
                continue;
            }
            let gps = tiff.offset(entry + 8)?;
            tiff.blank_directory(gps)?;
            // Close the gap: the entries after it, and the link to the next
            // directory.
            let end = directory + 2 + count * ENTRY_LEN + 4;
            tiff.bytes.get(entry + ENTRY_LEN..end)?;
            tiff.bytes.copy_within(entry + ENTRY_LEN..end, entry);
            tiff.blank(end - ENTRY_LEN, ENTRY_LEN)?;
            count -= 1;
            tiff.set_u16(directory, u16::try_from(count).ok()?)?;
        }
        directory = tiff.offset(directory + 2 + count * ENTRY_LEN)?;
    }
    (directory == 0).then_some(())
}

#[cfg(test)]
mod tests {
    use std::io::Cursor;

    use image::codecs::jpeg::JpegEncoder;
    use image::metadata::Orientation;
    use image::{ImageDecoder, ImageReader, RgbImage};

    use super::*;

    const SECRET: &[u8] = b"51.5007N";

    /// Exif with an orientation of 6, a GPS block holding [`SECRET`], and
    /// one more field after it.
    fn exif(big_endian: bool) -> Vec<u8> {
        let short = |v: u16| {
            if big_endian {
                v.to_be_bytes()
            } else {
                v.to_le_bytes()
            }
        };
        let long = |v: u32| {
            if big_endian {
                v.to_be_bytes()
            } else {
                v.to_le_bytes()
            }
        };
        let entry = |tag: u16, kind: u16, count: u32, value: [u8; 4]| {
            [
                &short(tag)[..],
                &short(kind)[..],
                &long(count)[..],
                &value[..],
            ]
            .concat()
        };
        let six = short(6);
        let mut tiff: Vec<u8> = if big_endian { b"MM\0\x2A" } else { b"II\x2A\0" }.to_vec();
        tiff.extend(long(8));
        tiff.extend(short(3));
        tiff.extend(entry(0x0112, 3, 1, [six[0], six[1], 0, 0]));
        tiff.extend(entry(TAG_GPS_IFD, 4, 1, long(50)));
        tiff.extend(entry(0x9999, 2, 4, *b"kept"));
        tiff.extend(long(0));
        assert_eq!(tiff.len(), 50);
        tiff.extend(short(2));
        tiff.extend(entry(1, 2, 2, *b"N\0\0\0"));
        tiff.extend(entry(2, 5, 1, long(80)));
        tiff.extend(long(0));
        assert_eq!(tiff.len(), 80);
        tiff.extend(SECRET);
        [EXIF, &tiff].concat()
    }

    fn jpeg(segments: &[(u8, &[u8])]) -> Vec<u8> {
        let mut plain = Vec::new();
        JpegEncoder::new(&mut plain)
            .encode_image(&RgbImage::new(40, 20))
            .expect("jpeg");
        let mut added = Vec::new();
        for (marker, payload) in segments {
            added.extend([0xFF, *marker]);
            added.extend(
                u16::try_from(payload.len() + 2)
                    .expect("fits")
                    .to_be_bytes(),
            );
            added.extend(*payload);
        }
        plain.splice(2..2, added);
        plain
    }

    fn strip(jpeg: &[u8]) -> io::Result<Vec<u8>> {
        let mut out = Vec::new();
        WithoutLocation::new(jpeg).read_to_end(&mut out)?;
        Ok(out)
    }

    fn contains(haystack: &[u8], needle: &[u8]) -> bool {
        haystack.windows(needle.len()).any(|w| w == needle)
    }

    fn orientation(jpeg: &[u8]) -> Orientation {
        ImageReader::new(Cursor::new(jpeg))
            .with_guessed_format()
            .expect("format")
            .into_decoder()
            .expect("decoder")
            .orientation()
            .expect("orientation")
    }

    #[test]
    fn removes_gps_and_keeps_the_rest() {
        for big_endian in [true, false] {
            let source = jpeg(&[(APP1, &exif(big_endian))]);
            assert!(contains(&source, SECRET));
            let out = strip(&source).expect("strip");
            assert_eq!(out.len(), source.len());
            assert!(!contains(&out, SECRET));
            let tag = if big_endian {
                TAG_GPS_IFD.to_be_bytes()
            } else {
                TAG_GPS_IFD.to_le_bytes()
            };
            assert!(!contains(&out[..200], &tag));
            assert!(contains(&out, b"kept"));
            assert_eq!(orientation(&out), Orientation::Rotate90);
            image::load_from_memory(&out).expect("still decodes");
        }
    }

    #[test]
    fn blanks_xmp_and_iptc() {
        let xmp = b"http://ns.adobe.com/xap/1.0/\0<exif:GPSLatitude>51.5007N";
        let out = strip(&jpeg(&[(APP1, xmp), (APP13, SECRET)])).expect("strip");
        assert!(!contains(&out, SECRET));
        image::load_from_memory(&out).expect("still decodes");
    }

    #[test]
    fn blanks_exif_it_cannot_parse() {
        let whole = exif(true);
        // Cut anywhere, with the secret still at the end.
        for cut in EXIF.len()..whole.len() - SECRET.len() {
            let broken = [&whole[..cut], SECRET].concat();
            if broken == whole {
                continue;
            }
            let out = strip(&jpeg(&[(APP1, &broken)])).expect("strip");
            assert!(!contains(&out, SECRET), "cut at {cut}");
        }
    }

    #[test]
    fn a_photo_without_location_is_unchanged() {
        let source = jpeg(&[(0xE0, b"JFIF\0"), (0xE2, b"ICC_PROFILE\0")]);
        assert_eq!(strip(&source).expect("strip"), source);
    }

    #[test]
    fn works_with_tiny_reads() {
        struct OneByte<'a>(&'a [u8]);
        impl Read for OneByte<'_> {
            fn read(&mut self, buf: &mut [u8]) -> io::Result<usize> {
                let n = buf.len().min(1);
                self.0.read(&mut buf[..n])
            }
        }
        let source = jpeg(&[(APP1, &exif(true))]);
        let mut out = Vec::new();
        WithoutLocation::new(OneByte(&source))
            .read_to_end(&mut out)
            .expect("strip");
        assert_eq!(out, strip(&source).expect("strip"));
    }

    #[test]
    fn rejects_anything_else() {
        assert_eq!(
            strip(b"\x89PNG....").expect_err("png").kind(),
            io::ErrorKind::InvalidData
        );
        // Ends inside the metadata.
        let source = jpeg(&[(APP1, &exif(true))]);
        assert!(strip(&source[..60]).is_err());
        assert!(strip(b"").is_err());
    }
}
