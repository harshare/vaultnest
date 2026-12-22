//! Thumbnail generation. Decodes JPEG or PNG in memory, scales to fit
//! 256×256 and re-encodes as JPEG, which also drops EXIF (including GPS)
//! and any other embedded metadata. Pixel buffers are zeroized afterwards.
//!
//! HEIC, video and PDF are not decoded here; the app renders a JPEG or PNG
//! preview with platform APIs and passes it in, and it goes through the same
//! re-encode.

use std::io::Cursor;

use image::codecs::jpeg::JpegEncoder;
use image::{DynamicImage, ImageDecoder, ImageReader, Limits};
use zeroize::{Zeroize, Zeroizing};

/// Longest side of a thumbnail in pixels.
pub const THUMBNAIL_MAX_SIDE: u32 = 256;
const JPEG_QUALITY: u8 = 80;
/// Decoder limits, against decompression bombs.
const MAX_SOURCE_SIDE: u32 = 16_384;
const MAX_DECODE_BYTES: u64 = 512 * 1024 * 1024;

/// Returns a JPEG thumbnail, or `None` if the input is not a decodable
/// JPEG/PNG within the limits.
pub(crate) fn make_thumbnail(source: &[u8]) -> Option<Zeroizing<Vec<u8>>> {
    let mut reader = ImageReader::new(Cursor::new(source))
        .with_guessed_format()
        .ok()?;
    let mut limits = Limits::default();
    limits.max_image_width = Some(MAX_SOURCE_SIDE);
    limits.max_image_height = Some(MAX_SOURCE_SIDE);
    limits.max_alloc = Some(MAX_DECODE_BYTES);
    reader.limits(limits);
    let mut decoder = reader.into_decoder().ok()?;
    // Phones store portrait photos sideways and note the rotation in EXIF,
    // which the thumbnail won't have.
    let orientation = decoder.orientation().ok();
    let full = DynamicImage::from_decoder(decoder).ok()?;

    // `thumbnail` also scales up, so only call it for images larger than the box.
    let mut small = if full.width() > THUMBNAIL_MAX_SIDE || full.height() > THUMBNAIL_MAX_SIDE {
        full.thumbnail(THUMBNAIL_MAX_SIDE, THUMBNAIL_MAX_SIDE)
            .into_rgb8()
    } else {
        full.to_rgb8()
    };
    full.into_bytes().zeroize();
    if let Some(orientation) = orientation {
        let mut turned = DynamicImage::ImageRgb8(small);
        turned.apply_orientation(orientation);
        small = turned.into_rgb8();
    }

    let mut out = Zeroizing::new(Vec::new());
    let encoded = JpegEncoder::new_with_quality(&mut *out, JPEG_QUALITY).encode_image(&small);
    small.into_raw().zeroize();
    encoded.ok()?;
    Some(out)
}

#[cfg(test)]
pub(crate) mod tests {
    use super::*;
    use image::{ImageFormat, Rgb, RgbImage};

    /// A test PNG of the given size.
    pub(crate) fn png(width: u32, height: u32) -> Vec<u8> {
        let img = RgbImage::from_fn(width, height, |x, y| {
            Rgb([(x % 256) as u8, (y % 256) as u8, 128])
        });
        let mut out = Vec::new();
        img.write_to(&mut Cursor::new(&mut out), ImageFormat::Png)
            .expect("png");
        out
    }

    #[test]
    fn scales_to_fit_and_outputs_jpeg() {
        let thumb = make_thumbnail(&png(1000, 500)).expect("thumbnail");
        assert_eq!(&thumb[..2], &[0xFF, 0xD8]); // JPEG SOI
        let decoded = image::load_from_memory(&thumb).expect("decode");
        assert_eq!((decoded.width(), decoded.height()), (256, 128));
    }

    #[test]
    fn small_images_are_not_upscaled() {
        let decoded =
            image::load_from_memory(&make_thumbnail(&png(40, 30)).expect("thumb")).expect("decode");
        assert_eq!((decoded.width(), decoded.height()), (40, 30));
    }

    #[test]
    fn exif_rotation_is_applied() {
        let mut jpeg = Vec::new();
        JpegEncoder::new(&mut jpeg)
            .encode_image(&RgbImage::new(400, 200))
            .expect("jpeg");
        // An APP1 segment right after SOI: big-endian TIFF, one entry,
        // orientation (0x0112, SHORT) = 6: rotate 90 degrees clockwise.
        let exif = b"\xFF\xE1\x00\x22Exif\0\0MM\0\x2A\0\0\0\x08\0\x01\x01\x12\0\x03\0\0\0\x01\0\x06\0\0\0\0\0\0";
        jpeg.splice(2..2, exif.iter().copied());
        let thumb = image::load_from_memory(&make_thumbnail(&jpeg).expect("thumb")).expect("dec");
        assert_eq!((thumb.width(), thumb.height()), (128, 256));
    }

    #[test]
    fn non_images_give_none() {
        assert!(make_thumbnail(b"not an image").is_none());
        assert!(make_thumbnail(&[]).is_none());
        let mut truncated = png(64, 64);
        truncated.truncate(truncated.len() / 2);
        assert!(make_thumbnail(&truncated).is_none());
    }
}
