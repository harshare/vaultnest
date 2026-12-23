//! Images that are zeroized when dropped, and decoding and encoding them.

use std::io::Cursor;
use std::ops::{Deref, DerefMut};

use image::codecs::jpeg::JpegEncoder;
use image::{
    DynamicImage, GrayImage, ImageBuffer, ImageDecoder, ImageReader, Limits, Pixel, RgbImage,
};
use zeroize::{Zeroize, Zeroizing};

use crate::{Result, ScanError};

/// Decoder limits, against decompression bombs.
const MAX_SOURCE_SIDE: u32 = 16_384;
const MAX_DECODE_BYTES: u64 = 512 * 1024 * 1024;

/// An image whose pixels are zeroized on drop.
pub(crate) struct Wiped<P: Pixel<Subpixel = u8>>(pub(crate) ImageBuffer<P, Vec<u8>>);

pub(crate) type Rgb = Wiped<image::Rgb<u8>>;
pub(crate) type Gray = Wiped<image::Luma<u8>>;

impl<P: Pixel<Subpixel = u8>> Drop for Wiped<P> {
    fn drop(&mut self) {
        let samples: &mut [u8] = &mut self.0;
        samples.zeroize();
    }
}

impl<P: Pixel<Subpixel = u8>> Deref for Wiped<P> {
    type Target = ImageBuffer<P, Vec<u8>>;

    fn deref(&self) -> &Self::Target {
        &self.0
    }
}

impl<P: Pixel<Subpixel = u8>> DerefMut for Wiped<P> {
    fn deref_mut(&mut self) -> &mut Self::Target {
        &mut self.0
    }
}

/// Decodes a JPEG or PNG, turned upright as its Exif data says.
pub(crate) fn decode(bytes: &[u8]) -> Result<Rgb> {
    let read = || -> image::ImageResult<Rgb> {
        let mut reader = ImageReader::new(Cursor::new(bytes)).with_guessed_format()?;
        let mut limits = Limits::default();
        limits.max_image_width = Some(MAX_SOURCE_SIDE);
        limits.max_image_height = Some(MAX_SOURCE_SIDE);
        limits.max_alloc = Some(MAX_DECODE_BYTES);
        reader.limits(limits);
        let mut decoder = reader.into_decoder()?;
        let orientation = decoder.orientation()?;
        let mut decoded = DynamicImage::from_decoder(decoder)?;
        decoded.apply_orientation(orientation);
        Ok(match decoded {
            DynamicImage::ImageRgb8(rgb) => Wiped(rgb),
            other => {
                let rgb = other.to_rgb8();
                other.into_bytes().zeroize();
                Wiped(rgb)
            }
        })
    };
    let image = read().map_err(|_| ScanError::Image)?;
    if image.width() == 0 || image.height() == 0 {
        return Err(ScanError::Image);
    }
    Ok(image)
}

/// Encodes as JPEG, with no metadata.
pub(crate) fn encode(image: &RgbImage, quality: u8) -> Result<Zeroizing<Vec<u8>>> {
    // Enough for most pages, so that growing doesn't leave copies behind.
    let mut out = Zeroizing::new(Vec::with_capacity(image.len() / 3));
    JpegEncoder::new_with_quality(&mut *out, quality)
        .encode_image(image)
        .map_err(|_| ScanError::Image)?;
    Ok(out)
}

/// The factor, at most 1, that makes the longer side at most `max_side`.
pub(crate) fn shrink_factor(width: u32, height: u32, max_side: u32) -> f32 {
    (max_side as f32 / width.max(height) as f32).min(1.0)
}

/// A copy scaled by `factor`, at least 1x1.
pub(crate) fn scaled(image: &RgbImage, factor: f32) -> Rgb {
    let side = |side: u32| ((side as f32 * factor).round() as u32).max(1);
    resized(image, side(image.width()), side(image.height()))
}

/// A copy of exactly this size.
pub(crate) fn resized(image: &RgbImage, width: u32, height: u32) -> Rgb {
    use image::imageops::{resize, thumbnail, FilterType};
    // `thumbnail` averages, which is fast and right for shrinking a lot.
    Wiped(
        if width * 2 <= image.width() && height * 2 <= image.height() {
            thumbnail(image, width, height)
        } else {
            resize(image, width, height, FilterType::Triangle)
        },
    )
}

pub(crate) fn to_gray(image: &RgbImage) -> Gray {
    Wiped(GrayImage::from_fn(image.width(), image.height(), |x, y| {
        image.get_pixel(x, y).to_luma()
    }))
}
