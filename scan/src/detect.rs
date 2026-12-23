//! Finds the page in a photo.
//!
//! Two simple methods, because each fails where the other works: outlines
//! (a page on a similar background, but with a visible edge), and brightness
//! (a light page on something darker, even with a blurred edge). The user
//! sees the result and can move the corners.

use image::{GrayImage, Luma, RgbImage};
use imageproc::contours::find_contours;
use imageproc::contrast::{otsu_level, threshold, ThresholdType};
use imageproc::distance_transform::Norm;
use imageproc::edges::canny;
use imageproc::filter::gaussian_blur_f32;
use imageproc::geometry::{contour_area, convex_hull};
use imageproc::morphology::{close, dilate};
use imageproc::point::Point;

use crate::page::Corners;
use crate::pixels::{scaled, shrink_factor, to_gray, Wiped};

/// Enough to see edges, and small enough to ignore text and texture.
const WORK_SIDE: u32 = 500;
/// Closes gaps in outlines.
const OUTLINE_WIDENING: u8 = 2;
/// Smallest part of the photo that counts as the page.
const MIN_AREA: f64 = 0.12;
/// How much of its outline's hull a page fills. A page has straight sides.
const MIN_FILL: f64 = 0.9;

/// The corners of the largest thing in the photo that looks like a page, or
/// `None`.
pub fn find_page(photo: &RgbImage) -> Option<Corners> {
    let factor = shrink_factor(photo.width(), photo.height(), WORK_SIDE);
    let small = scaled(photo, factor);
    if small.width() < 32 || small.height() < 32 {
        return None;
    }
    let gray = to_gray(&small);
    let calm = Wiped(gaussian_blur_f32(&gray, 1.6));

    let level = otsu_level(&calm);
    // The gradient that separates edges from noise depends on the contrast.
    let high = (f32::from(level) * 0.6).clamp(25.0, 90.0);
    let outlines = Wiped(dilate(
        &canny(&calm, high * 0.4, high),
        Norm::LInf,
        OUTLINE_WIDENING,
    ));
    let bright = threshold(&calm, level, ThresholdType::Binary);
    // Closes the gaps that text leaves.
    let bright = Wiped(close(&bright, Norm::LInf, 4));

    let area = f64::from(small.width()) * f64::from(small.height());
    // Widening the outlines moved them outwards.
    let best = [(&*outlines, OUTLINE_WIDENING), (&*bright, 0)]
        .into_iter()
        .filter_map(|(mask, inset)| largest_page(mask, area, f32::from(inset)))
        .max_by(|a, b| a.1.total_cmp(&b.1))?;
    let (w, h) = (small.width() as f32, small.height() as f32);
    let corners = Corners(best.0.map(|(x, y)| {
        // The middle of the pixel, as a fraction of the photo.
        (
            ((x + 0.5) / w).clamp(0.0, 1.0),
            ((y + 0.5) / h).clamp(0.0, 1.0),
        )
    }));
    corners.is_valid().then_some(corners)
}

type Quad = [(f32, f32); 4];

fn largest_page(mask: &GrayImage, area: f64, inset: f32) -> Option<(Quad, f64)> {
    // A border, so that a page that runs off the photo still has an outline.
    let mut framed = Wiped(GrayImage::from_pixel(
        mask.width() + 2,
        mask.height() + 2,
        Luma([0]),
    ));
    image::imageops::replace(&mut *framed, mask, 1, 1);
    find_contours::<i32>(&framed)
        .into_iter()
        .filter_map(|contour| {
            if contour.points.len() < 4 {
                return None;
            }
            let hull = convex_hull(&contour.points[..]);
            let hull_area = contour_area(&hull);
            // What fills the whole photo is the background.
            if hull_area < area * MIN_AREA || hull_area > area * 0.98 {
                return None;
            }
            let quad = to_quad(&hull)?;
            let fill = hull_area / contour_area(&quad.map(|(x, y)| Point::new(x, y)));
            if !(MIN_FILL..=1.0 / MIN_FILL).contains(&fill) {
                return None;
            }
            let quad = sharpen(quad, &contour.points, inset);
            // Large, and with straight sides.
            let score = hull_area / (1.0 + f64::from(roughness(&quad, &contour.points)));
            // Take the frame off again.
            Some((quad.map(|(x, y)| (x - 1.0, y - 1.0)), score))
        })
        .max_by(|a, b| a.1.total_cmp(&b.1))
}

/// The four corners of a convex outline: leaves out the point that changes
/// the shape least, again and again.
fn to_quad(hull: &[Point<i32>]) -> Option<Quad> {
    let mut shape = hull.to_vec();
    while shape.len() > 4 {
        let n = shape.len();
        let bend = |i: usize| contour_area(&[shape[(i + n - 1) % n], shape[i], shape[(i + 1) % n]]);
        let flattest = (0..n).min_by(|a, b| bend(*a).total_cmp(&bend(*b)))?;
        shape.remove(flattest);
    }
    let quad: [Point<i32>; 4] = shape.try_into().ok()?;
    Some(in_order(quad.map(|p| (p.x as f32, p.y as f32))))
}

/// Blurring rounds the corners off, so finds them again: puts a line through
/// the middle part of each side, moves it in by `inset`, and takes the points
/// where the lines cross.
fn sharpen(quad: Quad, outline: &[Point<i32>], inset: f32) -> Quad {
    let sides = [0, 1, 2, 3].map(|i| {
        let (a, b) = (quad[i], quad[(i + 1) % 4]);
        let length = (b.0 - a.0).hypot(b.1 - a.1).max(1.0);
        let along = ((b.0 - a.0) / length, (b.1 - a.1) / length);
        let near: Vec<(f32, f32)> = outline
            .iter()
            .map(|p| (p.x as f32, p.y as f32))
            .filter(|p| {
                let (dx, dy) = (p.0 - a.0, p.1 - a.1);
                let along_it = (dx * along.0 + dy * along.1) / length;
                let off_it = (dx * along.1 - dy * along.0).abs();
                (0.1..0.9).contains(&along_it) && off_it < length * 0.03
            })
            .collect();
        let (middle, along) = fit_side(near, along).unwrap_or((a, along));
        // The inside is to the right, going clockwise.
        let middle = (middle.0 - along.1 * inset, middle.1 + along.0 * inset);
        (middle, along)
    });
    [0, 1, 2, 3].map(|i| cross(sides[(i + 3) % 4], sides[i]).unwrap_or(quad[i]))
}

/// A point and a direction.
type Line = ((f32, f32), (f32, f32));

/// The mean distance of the outline from the quad's sides.
fn roughness(quad: &Quad, outline: &[Point<i32>]) -> f32 {
    let off = |p: &Point<i32>| {
        (0..4)
            .map(|i| {
                let (a, b) = (quad[i], quad[(i + 1) % 4]);
                let length = (b.0 - a.0).hypot(b.1 - a.1).max(1.0);
                off_line(
                    (p.x as f32, p.y as f32),
                    (a, ((b.0 - a.0) / length, (b.1 - a.1) / length)),
                )
            })
            .fold(f32::MAX, f32::min)
    };
    outline.iter().map(off).sum::<f32>() / outline.len().max(1) as f32
}

fn off_line(p: (f32, f32), (middle, along): Line) -> f32 {
    ((p.0 - middle.0) * along.1 - (p.1 - middle.1) * along.0).abs()
}

/// Fits a line, then leaves out the half that is further off, such as where
/// the edge has a gap or something touches the page, and fits it again.
fn fit_side(mut points: Vec<(f32, f32)>, along: (f32, f32)) -> Option<Line> {
    for _ in 0..2 {
        let line = fit_line(&points, along)?;
        points.sort_by(|a, b| off_line(*a, line).total_cmp(&off_line(*b, line)));
        points.truncate(points.len().div_ceil(2));
    }
    fit_line(&points, along)
}

/// The line with the least squared distance from the points, in about the
/// direction of `along`.
fn fit_line(points: &[(f32, f32)], along: (f32, f32)) -> Option<Line> {
    if points.len() < 8 {
        return None;
    }
    let n = points.len() as f32;
    let mean = points
        .iter()
        .fold((0.0, 0.0), |m, p| (m.0 + p.0 / n, m.1 + p.1 / n));
    let (mut xx, mut xy, mut yy) = (0.0, 0.0, 0.0);
    for p in points {
        let (dx, dy) = (p.0 - mean.0, p.1 - mean.1);
        xx += dx * dx;
        xy += dx * dy;
        yy += dy * dy;
    }
    let angle = (2.0 * xy).atan2(xx - yy) / 2.0;
    let (y, x) = angle.sin_cos();
    let same_way = x * along.0 + y * along.1 >= 0.0;
    Some((mean, if same_way { (x, y) } else { (-x, -y) }))
}

/// Where two lines cross, unless they are nearly parallel.
fn cross(a: Line, b: Line) -> Option<(f32, f32)> {
    let ((p, d), (q, e)) = (a, b);
    let slant = d.0 * e.1 - d.1 * e.0;
    if slant.abs() < 0.2 {
        return None;
    }
    let t = ((q.0 - p.0) * e.1 - (q.1 - p.1) * e.0) / slant;
    Some((p.0 + d.0 * t, p.1 + d.1 * t))
}

/// Clockwise from the top left corner.
fn in_order(quad: Quad) -> Quad {
    let center = quad
        .iter()
        .fold((0.0, 0.0), |c, p| (c.0 + p.0 / 4.0, c.1 + p.1 / 4.0));
    let mut quad = quad;
    // The y axis points down, so growing angles go clockwise.
    let angle = |p: &(f32, f32)| (p.1 - center.1).atan2(p.0 - center.0);
    quad.sort_by(|a, b| angle(a).total_cmp(&angle(b)));
    let first = (0..4)
        .min_by(|a, b| (quad[*a].0 + quad[*a].1).total_cmp(&(quad[*b].0 + quad[*b].1)))
        .unwrap_or(0);
    quad.rotate_left(first);
    quad
}

#[cfg(test)]
mod tests {
    use image::Rgb;
    use imageproc::drawing::{draw_filled_rect_mut, draw_polygon_mut};
    use imageproc::noise::gaussian_noise;
    use imageproc::rect::Rect;

    use super::*;

    const W: f32 = 1200.0;
    const H: f32 = 1600.0;

    /// A photo of a page with lines of text, uneven light and noise.
    fn photo(page: [(f32, f32); 4], paper: [u8; 3], table: [u8; 3]) -> RgbImage {
        let mut photo = RgbImage::from_pixel(W as u32, H as u32, Rgb(table));
        let points = page.map(|(x, y)| Point::new((x * W) as i32, (y * H) as i32));
        draw_polygon_mut(&mut photo, &points, Rgb(paper));
        for line in 0..12 {
            let y = 0.35 + line as f32 * 0.025;
            let rect = Rect::at((0.35 * W) as i32, (y * H) as i32).of_size(330, 12);
            draw_filled_rect_mut(&mut photo, rect, Rgb([40, 40, 40]));
        }
        for (x, _, pixel) in photo.enumerate_pixels_mut() {
            let light = 1.0 - 0.25 * x as f32 / W;
            pixel.0 = pixel.0.map(|c| (f32::from(c) * light) as u8);
        }
        gaussian_noise(&photo, 0.0, 6.0, 7)
    }

    fn check(page: [(f32, f32); 4], paper: [u8; 3], table: [u8; 3]) {
        let found = find_page(&photo(page, paper, table)).expect("a page");
        for (found, real) in found.0.iter().zip(page) {
            let off = (found.0 - real.0).hypot(found.1 - real.1);
            assert!(off < 0.01, "{found:?} is not {real:?}");
        }
    }

    const STRAIGHT: [(f32, f32); 4] = [(0.15, 0.1), (0.85, 0.1), (0.85, 0.9), (0.15, 0.9)];
    const SLANTED: [(f32, f32); 4] = [(0.25, 0.12), (0.82, 0.18), (0.92, 0.88), (0.1, 0.8)];
    const TURNED: [(f32, f32); 4] = [(0.4, 0.1), (0.95, 0.35), (0.6, 0.9), (0.06, 0.65)];

    #[test]
    fn finds_a_page_on_a_dark_table() {
        for page in [STRAIGHT, SLANTED, TURNED] {
            check(page, [240, 240, 235], [70, 50, 40]);
        }
    }

    #[test]
    fn finds_a_page_on_a_light_table() {
        for page in [STRAIGHT, SLANTED] {
            check(page, [245, 245, 245], [185, 175, 160]);
        }
    }

    #[test]
    fn finds_a_dark_booklet_on_a_light_table() {
        for page in [STRAIGHT, SLANTED] {
            check(page, [90, 30, 40], [225, 225, 220]);
        }
    }

    #[test]
    fn finds_nothing_in_an_empty_photo() {
        let plain = RgbImage::from_pixel(800, 600, Rgb([200, 200, 200]));
        assert_eq!(find_page(&plain), None);
        assert_eq!(find_page(&gaussian_noise(&plain, 0.0, 10.0, 1)), None);
        assert_eq!(find_page(&RgbImage::new(3, 3)), None);
    }
}
