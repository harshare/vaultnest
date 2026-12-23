//! A photographed page: where it is in the photo, and cutting it out straight.

use image::imageops::{rotate180, rotate270, rotate90};
use imageproc::geometric_transformations::{warp_into, Border, Interpolation, Projection};
use zeroize::Zeroizing;

use crate::pixels::{decode, encode, scaled, shrink_factor, Rgb, Wiped};
use crate::{find_page, Result, ScanError};

/// Longest side of a source photo and of a finished page, in pixels. About
/// 250 dots per inch for A4, enough to read small print.
pub const MAX_SIDE: u32 = 3000;
const SOURCE_QUALITY: u8 = 92;
const PAGE_QUALITY: u8 = 85;
/// Smallest part of the photo that can be a page.
const MIN_AREA: f32 = 0.005;

/// The page's corners in a photo: top left, top right, bottom right, bottom
/// left. From 0 to 1 of the photo's width and height.
#[derive(Debug, Clone, Copy, PartialEq)]
pub struct Corners(pub [(f32, f32); 4]);

impl Corners {
    /// The whole photo.
    pub const FULL: Self = Self([(0.0, 0.0), (1.0, 0.0), (1.0, 1.0), (0.0, 1.0)]);

    /// Whether they form a page: inside the photo, in order, without
    /// crossing or folding in, and not tiny.
    pub fn is_valid(&self) -> bool {
        let p = &self.0;
        let inside = p
            .iter()
            .all(|(x, y)| (0.0..=1.0).contains(x) && (0.0..=1.0).contains(y));
        let turns_right = (0..4).all(|i| {
            let (a, b, c) = (p[i], p[(i + 1) % 4], p[(i + 2) % 4]);
            (b.0 - a.0) * (c.1 - b.1) - (b.1 - a.1) * (c.0 - b.0) > 1e-4
        });
        inside && turns_right && self.area() >= MIN_AREA
    }

    fn area(&self) -> f32 {
        let p = &self.0;
        (0..4)
            .map(|i| {
                let (a, b) = (p[i], p[(i + 1) % 4]);
                a.0 * b.1 - b.0 * a.1
            })
            .sum::<f32>()
            / 2.0
    }
}

/// A photo to cut a page from.
pub struct Source {
    /// The photo as a JPEG: upright, at most [`MAX_SIDE`] long, and without
    /// metadata such as where it was taken.
    pub jpeg: Zeroizing<Vec<u8>>,
    /// Width in pixels.
    pub width: u32,
    /// Height in pixels.
    pub height: u32,
    /// Where the page seems to be, or the whole photo.
    pub corners: Corners,
}

impl core::fmt::Debug for Source {
    fn fmt(&self, f: &mut core::fmt::Formatter<'_>) -> core::fmt::Result {
        f.write_str("Source([REDACTED])")
    }
}

impl Source {
    /// Prepares a photo (JPEG or PNG) and looks for the page in it.
    pub fn new(photo: &[u8]) -> Result<Self> {
        let photo = decode(photo)?;
        let factor = shrink_factor(photo.width(), photo.height(), MAX_SIDE);
        let photo = if factor < 1.0 {
            scaled(&photo, factor)
        } else {
            photo
        };
        Ok(Self {
            jpeg: encode(&photo, SOURCE_QUALITY)?,
            width: photo.width(),
            height: photo.height(),
            corners: find_page(&photo).unwrap_or(Corners::FULL),
        })
    }
}

/// Cuts the page out of a photo, straightens it, turns it clockwise by
/// `quarter_turns` and returns it as a JPEG, at most `max_side` long.
pub fn render_page(
    photo: &[u8],
    corners: Corners,
    quarter_turns: u8,
    max_side: u32,
) -> Result<Zeroizing<Vec<u8>>> {
    if !corners.is_valid() {
        return Err(ScanError::Corners);
    }
    let photo = decode(photo)?;
    let page = if corners == Corners::FULL {
        photo
    } else {
        straighten(&photo, corners)?
    };
    let factor = shrink_factor(page.width(), page.height(), max_side.max(1));
    let page = if factor < 1.0 {
        scaled(&page, factor)
    } else {
        page
    };
    let page = match quarter_turns % 4 {
        1 => Wiped(rotate90(&*page)),
        2 => Wiped(rotate180(&*page)),
        3 => Wiped(rotate270(&*page)),
        _ => page,
    };
    encode(&page, PAGE_QUALITY)
}

fn straighten(photo: &Rgb, corners: Corners) -> Result<Rgb> {
    let (w, h) = (photo.width() as f32, photo.height() as f32);
    let from = corners.0.map(|(x, y)| (x * w, y * h));
    let side = |a: usize, b: usize| (from[a].0 - from[b].0).hypot(from[a].1 - from[b].1);
    let width = side(0, 1).max(side(3, 2)).round().max(1.0);
    let height = side(0, 3).max(side(1, 2)).round().max(1.0);
    let to = [(0.0, 0.0), (width, 0.0), (width, height), (0.0, height)];
    let projection = Projection::from_control_points(from, to).ok_or(ScanError::Corners)?;
    let mut page = Wiped(image::RgbImage::new(width as u32, height as u32));
    warp_into(
        photo,
        projection,
        Interpolation::Bilinear,
        Border::Replicate,
        &mut page,
    );
    Ok(page)
}

#[cfg(test)]
mod tests {
    use image::{Rgb as Color, RgbImage};

    use super::*;

    /// A page in four colours, one per quarter: red, green, blue, white.
    fn quarters(width: u32, height: u32) -> RgbImage {
        RgbImage::from_fn(width, height, |x, y| {
            Color(match (x < width / 2, y < height / 2) {
                (true, true) => [220, 0, 0],
                (false, true) => [0, 200, 0],
                (true, false) => [0, 0, 220],
                (false, false) => [255, 255, 255],
            })
        })
    }

    fn close(a: &Color<u8>, b: [u8; 3]) -> bool {
        a.0.iter().zip(b).all(|(a, b)| a.abs_diff(b) < 40)
    }

    #[test]
    fn cuts_out_and_turns_a_slanted_page() {
        // Put the page into a photo, seen at an angle.
        let page = quarters(400, 600);
        let corners = Corners([(0.2, 0.1), (0.8, 0.2), (0.9, 0.9), (0.1, 0.8)]);
        let place = Projection::from_control_points(
            [(0.0, 0.0), (400.0, 0.0), (400.0, 600.0), (0.0, 600.0)],
            corners.0.map(|(x, y)| (x * 1000.0, y * 1000.0)),
        )
        .expect("projection");
        let mut photo = RgbImage::new(1000, 1000);
        let black = Border::Constant(Color([0, 0, 0]));
        warp_into(&page, place, Interpolation::Bilinear, black, &mut photo);
        let photo = encode(&photo, 95).expect("encode");

        let straight =
            decode(&render_page(&photo, corners, 0, MAX_SIDE).expect("page")).expect("decode");
        let (w, h) = straight.dimensions();
        let at = |x: f32, y: f32| *straight.get_pixel((x * w as f32) as u32, (y * h as f32) as u32);
        assert!(close(&at(0.05, 0.05), [220, 0, 0]));
        assert!(close(&at(0.95, 0.05), [0, 200, 0]));
        assert!(close(&at(0.05, 0.95), [0, 0, 220]));
        assert!(close(&at(0.95, 0.95), [255, 255, 255]));

        let turned = decode(&render_page(&photo, corners, 1, 300).expect("page")).expect("decode");
        assert_eq!(turned.width().max(turned.height()), 300);
        // Clockwise: what was at the bottom left is now at the top left.
        assert!(close(turned.get_pixel(10, 10), [0, 0, 220]));
    }

    #[test]
    fn a_source_is_small_upright_and_has_no_metadata() {
        let mut photo = encode(&quarters(4000, 2000), 90).expect("encode");
        // Exif right after the start: orientation 6, turn clockwise.
        let exif = b"\xFF\xE1\x00\x22Exif\0\0MM\0\x2A\0\0\0\x08\0\x01\x01\x12\0\x03\0\0\0\x01\0\x06\0\0\0\0\0\0";
        photo.splice(2..2, exif.iter().copied());

        let source = Source::new(&photo).expect("source");
        assert_eq!((source.width, source.height), (1500, 3000));
        assert!(!source.jpeg.windows(4).any(|w| w == b"Exif"));
        let upright = decode(&source.jpeg).expect("decode");
        assert_eq!(upright.dimensions(), (1500, 3000));
        assert!(close(upright.get_pixel(10, 10), [0, 0, 220]));
    }

    #[test]
    fn refuses_corners_that_are_no_page() {
        assert!(Corners::FULL.is_valid());
        for bad in [
            // Crossed, mirrored, folded in, outside, tiny, not numbers.
            [(0.0, 0.0), (1.0, 1.0), (1.0, 0.0), (0.0, 1.0)],
            [(1.0, 0.0), (0.0, 0.0), (0.0, 1.0), (1.0, 1.0)],
            [(0.0, 0.0), (1.0, 0.0), (0.3, 0.3), (0.0, 1.0)],
            [(0.0, 0.0), (1.2, 0.0), (1.0, 1.0), (0.0, 1.0)],
            [(0.0, 0.0), (0.05, 0.0), (0.05, 0.05), (0.0, 0.05)],
            [(f32::NAN, 0.0), (1.0, 0.0), (1.0, 1.0), (0.0, 1.0)],
        ] {
            assert!(!Corners(bad).is_valid(), "{bad:?}");
            assert_eq!(
                render_page(b"", Corners(bad), 0, 100),
                Err(ScanError::Corners)
            );
        }
    }

    #[test]
    fn refuses_what_is_no_image() {
        let photo = encode(&quarters(200, 200), 90).expect("encode");
        for bad in [&b""[..], b"%PDF-1.7", &photo[..100]] {
            assert_eq!(Source::new(bad).err(), Some(ScanError::Image));
        }
    }
}
