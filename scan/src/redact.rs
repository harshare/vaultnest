//! Makes a copy of a page that is safe to hand out: parts of it black, and
//! perhaps a text across it that says what the copy is for.
//!
//! Both become part of the picture. The pixels under a black box are
//! overwritten before the picture is encoded, so nothing of them is in the
//! result, and the result has no layers, no text and no metadata.

use image::{GrayImage, Luma, Rgb as Color, RgbImage};
use zeroize::Zeroizing;

use crate::pixels::{decode, encode, Gray, Wiped};
use crate::{Result, ScanError};

const QUALITY: u8 = 85;
/// Black boxes grow to multiples of this many pixels, which is the largest
/// block a JPEG is made of. A block that is black all over stays exactly
/// black. In the page it was made from, it also holds all of the smudges that
/// compression leaves around letters.
const BLOCK: u32 = 16;

/// The stamp's letters are this part of the page's longer side tall, unless
/// it wouldn't fit across the page.
const STAMP_HEIGHT: f32 = 1.0 / 28.0;
/// How much of the page's diagonal the stamp may take.
const STAMP_WIDTH: f32 = 0.8;
/// Rising to the right by 30 degrees: cosine and sine.
const DIRECTION: (f32, f32) = (0.866_025_4, 0.5);
/// Grey can't be told from the page's own print by its colour.
const STAMP_COLOR: [u8; 3] = [95, 95, 95];
const STAMP_OPACITY: f32 = 0.4;
/// Largest stamp in pixels.
const MAX_STAMP: usize = 4_000_000;

/// An upright part of a page, from 0 to 1 of its width and height.
#[derive(Debug, Clone, Copy, PartialEq)]
pub struct Area {
    /// Left edge.
    pub left: f32,
    /// Top edge.
    pub top: f32,
    /// Right edge.
    pub right: f32,
    /// Bottom edge.
    pub bottom: f32,
}

impl Area {
    /// The pixels it touches on a page of this size, in whole blocks, as
    /// left, top, right and bottom. `None` if that is no part of the page.
    fn pixels(&self, width: u32, height: u32) -> Option<[u32; 4]> {
        let range = |from: f32, to: f32, side: u32| {
            // Also false if one of them isn't a number.
            if !(from < to && to > 0.0 && from < 1.0) {
                return None;
            }
            let start = (from.max(0.0) * side as f32).floor() as u32;
            let end = (to.min(1.0) * side as f32).ceil() as u32;
            let start = start.min(side - 1) / BLOCK * BLOCK;
            Some((start, end.next_multiple_of(BLOCK).min(side)))
        };
        let (left, right) = range(self.left, self.right, width)?;
        let (top, bottom) = range(self.top, self.bottom, height)?;
        Some([left, top, right, bottom])
    }
}

/// One line of text as a picture, to print across pages. The caller draws it,
/// so it can be in any script.
pub struct Stamp(Gray);

impl core::fmt::Debug for Stamp {
    fn fmt(&self, f: &mut core::fmt::Formatter<'_>) -> core::fmt::Result {
        f.write_str("Stamp([REDACTED])")
    }
}

impl Stamp {
    /// From how opaque each pixel is, row by row. Fails if the size is wrong
    /// or there is nothing to see.
    pub fn new(width: u32, height: u32, opacity: Vec<u8>) -> Result<Self> {
        let size = width as usize * height as usize;
        if size > MAX_STAMP || opacity.iter().all(|o| *o < 128) {
            return Err(ScanError::Image);
        }
        let picture = GrayImage::from_raw(width, height, opacity).ok_or(ScanError::Image)?;
        Ok(Self(Wiped(picture)))
    }

    /// Prints it all over the page, so that no part can be cut out without.
    fn print(&self, page: &mut RgbImage) {
        let (w, h) = (page.width() as f32, page.height() as f32);
        let shape = self.0.width() as f32 / self.0.height() as f32;
        let height = (w.max(h) * STAMP_HEIGHT).min(w.hypot(h) * STAMP_WIDTH / shape);
        let side = |side: f32| (side.round() as u32).max(1);
        let (width, height) = (side(height * shape), side(height));
        let filter = image::imageops::FilterType::Triangle;
        let stamp = Wiped(image::imageops::resize(&*self.0, width, height, filter));

        let (width, height) = (width as f32, height as f32);
        let (column, row) = (width + 2.0 * height, 3.0 * height);
        let (cos, sin) = DIRECTION;
        for (x, y, pixel) in page.enumerate_pixels_mut() {
            let (x, y) = (x as f32, y as f32);
            let (along, down) = (x * cos - y * sin, x * sin + y * cos);
            let line = (down / row).floor();
            let down = down - line * row;
            if down >= height {
                continue;
            }
            // Every other line is shifted.
            let along = (along + line.rem_euclid(2.0) * column / 2.0).rem_euclid(column);
            let opacity = sample(&stamp, along, down) * STAMP_OPACITY;
            for (channel, ink) in pixel.0.iter_mut().zip(STAMP_COLOR) {
                let paper = f32::from(*channel);
                *channel = (paper + (f32::from(ink) - paper) * opacity).round() as u8;
            }
        }
    }
}

/// How opaque a picture is between its pixels, from 0 to 1. Nothing is
/// outside of it.
fn sample(picture: &GrayImage, x: f32, y: f32) -> f32 {
    let at = |x: u32, y: u32| {
        let Luma([value]) = picture
            .get_pixel_checked(x, y)
            .copied()
            .unwrap_or(Luma([0]));
        f32::from(value) / 255.0
    };
    let (left, top) = (x as u32, y as u32);
    let (dx, dy) = (x.fract(), y.fract());
    let above = at(left, top) * (1.0 - dx) + at(left + 1, top) * dx;
    let below = at(left, top + 1) * (1.0 - dx) + at(left + 1, top + 1) * dx;
    above * (1.0 - dy) + below * dy
}

/// A copy of a page (JPEG or PNG) as a JPEG, with `black` parts and the
/// stamp. The parts are at least as large as asked for.
///
/// Fails if one of them is no part of the page: leaving it out would show
/// what should be hidden.
pub fn safe_page(page: &[u8], black: &[Area], stamp: Option<&Stamp>) -> Result<Zeroizing<Vec<u8>>> {
    let mut page = decode(page)?;
    let (width, height) = page.dimensions();
    if let Some(stamp) = stamp {
        stamp.print(&mut page);
    }
    // Last, so that nothing is printed on them.
    for area in black {
        let [left, top, right, bottom] = area.pixels(width, height).ok_or(ScanError::Area)?;
        for y in top..bottom {
            for x in left..right {
                page.put_pixel(x, y, Color([0, 0, 0]));
            }
        }
    }
    encode(&page, QUALITY)
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::write_pdf;

    const PAGE: &[u8] = include_bytes!("../tests/page.jpg");
    const BLACK: Color<u8> = Color([0, 0, 0]);

    fn area(left: f32, top: f32, right: f32, bottom: f32) -> Area {
        Area {
            left,
            top,
            right,
            bottom,
        }
    }

    /// Something different in every pixel.
    fn noise(width: u32, height: u32, seed: u32) -> RgbImage {
        let mut state = seed;
        RgbImage::from_fn(width, height, |_, _| {
            state = state.wrapping_mul(1_664_525).wrapping_add(1_013_904_223);
            Color([(state >> 8) as u8, (state >> 16) as u8, (state >> 24) as u8])
        })
    }

    fn stamp() -> Stamp {
        // Two bars, as if they were letters.
        let opacity = (0..200 * 20).map(|i| if i % 100 < 50 { 255 } else { 0 });
        Stamp::new(200, 20, opacity.collect()).expect("stamp")
    }

    /// Every pixel that an area touches is exactly black.
    fn assert_black(page: &RgbImage, area: &Area) {
        let (w, h) = (page.width() as f32, page.height() as f32);
        let mut count = 0;
        for (x, y, pixel) in page.enumerate_pixels() {
            let inside = (x + 1) as f32 > area.left * w
                && (x as f32) < area.right * w
                && (y + 1) as f32 > area.top * h
                && (y as f32) < area.bottom * h;
            if inside {
                assert_eq!(*pixel, BLACK, "at {x}, {y}");
                count += 1;
            }
        }
        assert!(count > 0);
    }

    #[test]
    fn black_parts_are_exactly_black_in_the_encoded_copy() {
        let areas = [
            area(0.113, 0.207, 0.391, 0.234),
            area(0.7, 0.61, 0.7001, 0.6101),
            // At and over the edges, where blocks are cut off.
            area(0.83, 0.9, 1.0, 1.0),
            area(-0.2, -0.1, 0.05, 0.03),
        ];
        // Sides that aren't multiples of a block.
        let noise = encode(&noise(701, 997, 1), 95).expect("encode");
        for page in [&noise[..], PAGE] {
            for stamp in [None, Some(&stamp())] {
                let copy = safe_page(page, &areas, stamp).expect("copy");
                let copy = decode(&copy).expect("decode");
                for area in &areas {
                    assert_black(&copy, area);
                }
                let black = copy.pixels().filter(|p| **p == BLACK).count();
                assert!(black * 4 < copy.pixels().len());
            }
        }
    }

    #[test]
    fn nothing_of_what_was_there_is_in_the_copy() {
        // Two pages that differ only under the box give the same file.
        let hidden = area(0.25, 0.25, 0.75, 0.5);
        let page = noise(640, 640, 1);
        let mut other = page.clone();
        let secret = noise(320, 160, 2);
        image::imageops::replace(&mut other, &secret, 160, 160);
        // Without loss, so that they don't differ anywhere else.
        let png = |page: &RgbImage| {
            let mut out = std::io::Cursor::new(Vec::new());
            page.write_to(&mut out, image::ImageFormat::Png)
                .expect("png");
            out.into_inner()
        };
        let (page, other) = (png(&page), png(&other));
        let copy = |page: &[u8], areas: &[Area]| {
            safe_page(page, areas, Some(&stamp()))
                .expect("copy")
                .to_vec()
        };
        assert_ne!(copy(&page, &[]), copy(&other, &[]));
        assert_eq!(copy(&page, &[hidden]), copy(&other, &[hidden]));
    }

    /// The markers of a JPEG up to its pixels.
    fn markers(jpeg: &[u8]) -> Vec<u8> {
        let mut found = Vec::new();
        let mut at = 2;
        while jpeg[at + 1] != 0xDA {
            found.push(jpeg[at + 1]);
            at += 2 + usize::from(u16::from_be_bytes([jpeg[at + 2], jpeg[at + 3]]));
        }
        found
    }

    #[test]
    fn a_copy_has_no_metadata_and_no_text() {
        let mut page = PAGE.to_vec();
        let exif = b"\xFF\xE1\x00\x0EExif\0\0MM\0\x2A\0\0";
        page.splice(2..2, exif.iter().copied());
        page.splice(2..2, b"\xFF\xFE\x00\x08secret".iter().copied());
        assert!(markers(&page).contains(&0xE1) && markers(&page).contains(&0xFE));

        let copy = safe_page(&page, &[area(0.1, 0.1, 0.2, 0.2)], None).expect("copy");
        // Only what is needed to decode it: E0 says that it is a JFIF file.
        let allowed = [0xE0, 0xDB, 0xC0, 0xC4];
        assert!(markers(&copy).iter().all(|m| allowed.contains(m)));
        assert!(copy.ends_with(b"\xFF\xD9"));

        let pdf = write_pdf(&[&copy]).expect("pdf");
        // Apart from the picture there is only what places it.
        let at = pdf
            .windows(copy.len())
            .position(|w| w == copy.as_slice())
            .expect("picture");
        let mut rest = pdf[..at].to_vec();
        rest.extend_from_slice(&pdf[at + copy.len()..]);
        let rest = String::from_utf8_lossy(&rest);
        for text in [
            "/Font",
            "BT",
            "Tj",
            "TJ",
            "/Info",
            "/Metadata",
            "/Annot",
            "/OCG",
            "/SMask",
        ] {
            assert!(!rest.contains(text), "{text}");
        }
        assert_eq!(rest.matches("/Subtype /Image").count(), 1);
    }

    #[test]
    fn the_stamp_is_everywhere_but_leaves_the_page_readable() {
        for (width, height) in [(800, 1100), (1100, 300)] {
            let white = RgbImage::from_pixel(width, height, Color([255; 3]));
            let page = encode(&white, 95).expect("encode");
            let copy = safe_page(&page, &[], Some(&stamp())).expect("copy");
            let copy = decode(&copy).expect("decode");
            let printed = |p: &Color<u8>| p.0[0] < 215;
            // In every part of the page that is worth cutting out.
            for (left, top) in (0..width / 150).flat_map(|x| (0..height / 150).map(move |y| (x, y)))
            {
                let part = image::imageops::crop_imm(&*copy, left * 150, top * 150, 150, 150);
                assert!(part.to_image().pixels().any(printed), "{left}, {top}");
            }
            let share =
                copy.pixels().filter(|p| printed(p)).count() as f32 / copy.pixels().len() as f32;
            assert!((0.05..0.3).contains(&share), "{share}");
            assert!(copy.pixels().all(|p| p.0[0] > 150));
        }
    }

    #[test]
    fn refuses_what_would_leave_something_out() {
        for bad in [
            area(0.5, 0.1, 0.4, 0.2),
            area(0.1, 0.2, 0.3, 0.2),
            area(1.1, 0.1, 1.2, 0.2),
            area(0.1, f32::NAN, 0.2, 0.3),
        ] {
            assert_eq!(safe_page(PAGE, &[bad], None).err(), Some(ScanError::Area));
        }
        assert_eq!(
            safe_page(b"no image", &[], None).err(),
            Some(ScanError::Image)
        );
        // Nothing to see, or not the size it says.
        for (width, height, opacity) in [(4, 2, vec![0; 8]), (4, 2, vec![255; 7]), (0, 0, vec![])] {
            assert!(Stamp::new(width, height, opacity).is_err());
        }
        assert_eq!(format!("{:?}", stamp()), "Stamp([REDACTED])");
    }
}
