//! Reads text with two models from PaddleOCR (see `models/README.md`): one
//! marks where text is, the other reads one line at a time.
//!
//! They are part of the program, so nothing is ever downloaded.

use image::{GrayImage, Luma, RgbImage};
use imageproc::contours::{find_contours, BorderType};
use imageproc::distance_transform::Norm;
use imageproc::geometric_transformations::{warp_into, Border, Interpolation, Projection};
use imageproc::geometry::min_area_rect;
use imageproc::morphology::dilate;
use rten::{Model, Value};
use rten_tensor::prelude::*;
use rten_tensor::Tensor;
use zeroize::{Zeroize, ZeroizeOnDrop};

use crate::pixels::{decode, resized, shrink_factor, Rgb, Wiped};
use crate::{Result, ScanError};

static DETECTION: &[u8] = include_bytes!("../models/detection.onnx");
static RECOGNITION: &[u8] = include_bytes!("../models/recognition.onnx");
static CHARACTERS: &str = include_str!("../models/characters.txt");

/// Longest side of the picture in which text is looked for.
const DETECTION_SIDE: u32 = 1280;
/// The detection model needs sides that are multiples of this.
const DETECTION_STEP: u32 = 32;
/// From this probability on, a pixel is text.
const PIXEL_THRESHOLD: f32 = 0.3;
/// From this mean probability on, an area is text.
const AREA_THRESHOLD: f32 = 0.5;
/// The model marks only the core of a line. This is how far to go out again.
const UNCLIP: f32 = 1.6;
/// Lines beyond this are noise, such as a photo of a carpet.
const MAX_LINES: usize = 600;

const LINE_HEIGHT: u32 = 48;
const MAX_LINE_WIDTH: u32 = 3200;
/// Lines the model is less sure of than this are left out.
const MIN_CONFIDENCE: f32 = 0.5;

type Point = (f32, f32);

/// A line of text on a page. Zeroized on drop.
#[derive(Clone, PartialEq, Zeroize, ZeroizeOnDrop)]
pub struct TextLine {
    /// What it says.
    pub text: String,
    /// Its corners, clockwise from where the text starts, from 0 to 1 of the
    /// page's width and height.
    pub corners: [(f32, f32); 4],
    /// Which row it is in, from the top. Lines side by side share one.
    pub row: usize,
}

impl core::fmt::Debug for TextLine {
    fn fmt(&self, f: &mut core::fmt::Formatter<'_>) -> core::fmt::Result {
        f.write_str("TextLine([REDACTED])")
    }
}

/// The text of a page, one row per line.
pub fn joined_text(lines: &[TextLine]) -> String {
    // The exact size, so that growing leaves no copies behind.
    let mut out = String::with_capacity(lines.iter().map(|l| l.text.len() + 1).sum());
    for (i, line) in lines.iter().enumerate() {
        if i > 0 {
            out.push(if lines[i - 1].row == line.row {
                ' '
            } else {
                '\n'
            });
        }
        out.push_str(&line.text);
    }
    out
}

/// Reads text in pictures. Takes tens of megabytes of memory, so drop it when
/// done.
pub struct TextReader {
    detection: Model,
    recognition: Model,
    characters: Vec<char>,
}

impl core::fmt::Debug for TextReader {
    fn fmt(&self, f: &mut core::fmt::Formatter<'_>) -> core::fmt::Result {
        f.write_str("TextReader")
    }
}

impl TextReader {
    /// Loads the models.
    pub fn new() -> Result<Self> {
        let load = |data| Model::load_static_slice(data).map_err(|_| ScanError::Model);
        Ok(Self {
            detection: load(DETECTION)?,
            recognition: load(RECOGNITION)?,
            characters: CHARACTERS.chars().collect(),
        })
    }

    /// Reads a page (JPEG or PNG), top to bottom. Between steps it asks
    /// `stop` whether to give up, and then fails with
    /// [`ScanError::Stopped`].
    pub fn read(&self, page: &[u8], stop: &dyn Fn() -> bool) -> Result<Vec<TextLine>> {
        let go_on = || {
            if stop() {
                Err(ScanError::Stopped)
            } else {
                Ok(())
            }
        };
        let page = decode(page)?;
        go_on()?;
        let areas = self.find_lines(&page)?;
        let (w, h) = (page.width() as f32, page.height() as f32);
        let mut lines = Vec::new();
        for (row, corners) in in_reading_order(areas) {
            go_on()?;
            let Some(picture) = cut_out(&page, corners) else {
                continue;
            };
            if let Some(text) = self.read_line(&picture)? {
                lines.push(TextLine {
                    text,
                    corners: corners.map(|(x, y)| (x / w, y / h)),
                    row,
                });
            }
        }
        Ok(lines)
    }

    /// The corners of every line of text, in pixels.
    fn find_lines(&self, page: &RgbImage) -> Result<Vec<[Point; 4]>> {
        let factor = shrink_factor(page.width(), page.height(), DETECTION_SIDE);
        let side = |side: u32| {
            let steps = (side as f32 * factor / DETECTION_STEP as f32).round() as u32;
            steps.max(1) * DETECTION_STEP
        };
        let small = resized(page, side(page.width()), side(page.height()));
        let mut map = run(&self.detection, to_input(&small))?;
        let (width, height) = small.dimensions();
        if map.shape() != [1, 1, height as usize, width as usize] {
            return Err(ScanError::Model);
        }
        let probability = map.data_mut().ok_or(ScanError::Model)?;

        let marked = GrayImage::from_fn(width, height, |x, y| {
            let p = probability[(y * width + x) as usize];
            Luma([if p > PIXEL_THRESHOLD { 255 } else { 0 }])
        });
        let marked = Wiped(dilate(&marked, Norm::LInf, 1));
        let (sx, sy) = (
            page.width() as f32 / width as f32,
            page.height() as f32 / height as f32,
        );
        let mut lines = Vec::new();
        for contour in find_contours::<i32>(&marked) {
            if contour.border_type == BorderType::Hole || contour.points.len() < 4 {
                continue;
            }
            let rect = min_area_rect(&contour.points).map(|p| (p.x as f32, p.y as f32));
            if mean_inside(probability, width, height, &rect) < AREA_THRESHOLD {
                continue;
            }
            if let Some(rect) = grow(rect) {
                lines.push(rect.map(|(x, y)| (x * sx, y * sy)));
                if lines.len() == MAX_LINES {
                    break;
                }
            }
        }
        probability.zeroize();
        Ok(lines)
    }

    /// Reads one line, or `None` if it holds nothing readable.
    fn read_line(&self, line: &RgbImage) -> Result<Option<String>> {
        let width = (line.width() as f32 * LINE_HEIGHT as f32 / line.height() as f32).ceil();
        let width = (width as u32).clamp(LINE_HEIGHT, MAX_LINE_WIDTH);
        let line = resized(line, width, LINE_HEIGHT);
        let mut scores = run(&self.recognition, to_input(&line))?;
        let classes = self.characters.len() + 1;
        let &[1, _, found] = scores.shape() else {
            return Err(ScanError::Model);
        };
        if found != classes {
            return Err(ScanError::Model);
        }
        let scores = scores.data_mut().ok_or(ScanError::Model)?;

        // Every few pixels the model says which character it sees, or none
        // (class 0). The same one twice in a row is one character.
        let mut text = String::with_capacity(scores.len() / classes * 2);
        let (mut sum, mut count, mut last) = (0.0, 0, 0);
        for step in scores.chunks_exact(classes) {
            let (class, score) = step.iter().enumerate().fold((0, f32::MIN), |best, (i, p)| {
                if *p > best.1 {
                    (i, *p)
                } else {
                    best
                }
            });
            if class != 0 && class != last {
                text.push(self.characters[class - 1]);
                sum += score;
                count += 1;
            }
            last = class;
        }
        scores.zeroize();
        if count == 0 || sum / (count as f32) < MIN_CONFIDENCE || text.trim().is_empty() {
            text.zeroize();
            return Ok(None);
        }
        Ok(Some(text))
    }
}

fn run(model: &Model, input: Tensor<f32>) -> Result<Tensor<f32>> {
    let output = model
        .run_one(Value::from(input).into(), None)
        .map_err(|_| ScanError::Model)?;
    Tensor::<f32>::try_from(output).map_err(|_| ScanError::Model)
}

/// Blue, green, red planes from -1 to 1, as the models were trained.
fn to_input(image: &RgbImage) -> Tensor<f32> {
    let (width, height) = (image.width() as usize, image.height() as usize);
    let mut data = Vec::with_capacity(3 * width * height);
    for channel in [2, 1, 0] {
        data.extend(
            image
                .pixels()
                .map(|p| f32::from(p.0[channel]) / 127.5 - 1.0),
        );
    }
    Tensor::from_data(&[1, 3, height, width], data)
}

fn distance(a: Point, b: Point) -> f32 {
    (a.0 - b.0).hypot(a.1 - b.1)
}

/// The mean probability of the pixels in a rectangle.
fn mean_inside(probability: &[f32], width: u32, height: u32, rect: &[Point; 4]) -> f32 {
    let bound = |value: f32, side: u32| value.clamp(0.0, (side - 1) as f32) as u32;
    let min = |f: fn(&Point) -> f32| rect.iter().map(f).fold(f32::MAX, f32::min);
    let max = |f: fn(&Point) -> f32| rect.iter().map(f).fold(f32::MIN, f32::max);
    let (left, right) = (bound(min(|p| p.0), width), bound(max(|p| p.0), width));
    let (top, bottom) = (bound(min(|p| p.1), height), bound(max(|p| p.1), height));
    let inside = |x: f32, y: f32| {
        let side = |i: usize| {
            let (a, b) = (rect[i], rect[(i + 1) % 4]);
            (b.0 - a.0) * (y - a.1) - (b.1 - a.1) * (x - a.0)
        };
        let sides = [side(0), side(1), side(2), side(3)];
        sides.iter().all(|s| *s >= -0.5) || sides.iter().all(|s| *s <= 0.5)
    };
    let (mut sum, mut count) = (0.0, 0u32);
    for y in top..=bottom {
        for x in left..=right {
            if inside(x as f32, y as f32) {
                sum += probability[(y * width + x) as usize];
                count += 1;
            }
        }
    }
    if count == 0 {
        0.0
    } else {
        sum / count as f32
    }
}

/// Widens a rectangle around the core of a line to the whole line, and puts
/// its corners in order: clockwise from the start of the text. `None` if it
/// is too small to read.
fn grow(rect: [Point; 4]) -> Option<[Point; 4]> {
    let (a, b) = (distance(rect[0], rect[1]), distance(rect[1], rect[2]));
    if a.min(b) < 2.0 {
        return None;
    }
    let by = a * b * UNCLIP / (2.0 * (a + b));
    let center = (
        rect.iter().map(|p| p.0).sum::<f32>() / 4.0,
        rect.iter().map(|p| p.1).sum::<f32>() / 4.0,
    );
    let unit = |from: Point, to: Point, len: f32| ((to.0 - from.0) / len, (to.1 - from.1) / len);
    // Along the text and across it. Text runs along the longer side, unless
    // that stands upright and isn't much longer (a single character).
    let (mut along, mut across) = (unit(rect[0], rect[1], a), unit(rect[1], rect[2], b));
    let (mut length, mut thickness) = (a, b);
    if along.0.abs() < across.0.abs() {
        std::mem::swap(&mut along, &mut across);
        std::mem::swap(&mut length, &mut thickness);
    }
    if thickness > length * 1.5 {
        // Upright text, read from top to bottom.
        std::mem::swap(&mut along, &mut across);
        std::mem::swap(&mut length, &mut thickness);
        if along.1 < 0.0 {
            along = (-along.0, -along.1);
        }
    } else if along.0 < 0.0 {
        along = (-along.0, -along.1);
    }
    // A quarter turn clockwise from the text's direction.
    let down = (-along.1, along.0);
    let (l, t) = (length / 2.0 + by, thickness / 2.0 + by);
    let corner = |x: f32, y: f32| {
        (
            center.0 + along.0 * x * l + down.0 * y * t,
            center.1 + along.1 * x * l + down.1 * y * t,
        )
    };
    Some([
        corner(-1.0, -1.0),
        corner(1.0, -1.0),
        corner(1.0, 1.0),
        corner(-1.0, 1.0),
    ])
}

/// Rows from top to bottom, and each from left to right.
fn in_reading_order(mut lines: Vec<[Point; 4]>) -> Vec<(usize, [Point; 4])> {
    let middle = |line: &[Point; 4]| line.iter().map(|p| p.1).sum::<f32>() / 4.0;
    let left = |line: &[Point; 4]| line.iter().map(|p| p.0).fold(f32::MAX, f32::min);
    lines.sort_by(|a, b| middle(a).total_cmp(&middle(b)));
    let mut rows: Vec<Vec<[Point; 4]>> = Vec::new();
    for line in lines {
        let height = distance(line[0], line[3]);
        match rows.last_mut() {
            Some(row)
                if row.last().is_some_and(|last| {
                    let limit = height.min(distance(last[0], last[3])) / 2.0;
                    middle(&line) - middle(last) < limit
                }) =>
            {
                row.push(line);
            }
            _ => rows.push(vec![line]),
        }
    }
    rows.into_iter()
        .enumerate()
        .flat_map(|(i, mut row)| {
            row.sort_by(|a, b| left(a).total_cmp(&left(b)));
            row.into_iter().map(move |line| (i, line))
        })
        .collect()
}

fn cut_out(page: &RgbImage, corners: [Point; 4]) -> Option<Rgb> {
    let width = distance(corners[0], corners[1]).round().max(1.0);
    let height = distance(corners[0], corners[3]).round().max(1.0);
    let to = [(0.0, 0.0), (width, 0.0), (width, height), (0.0, height)];
    let projection = Projection::from_control_points(corners, to)?;
    let mut out = Wiped(RgbImage::new(width as u32, height as u32));
    warp_into(
        page,
        projection,
        Interpolation::Bilinear,
        Border::Replicate,
        &mut out,
    );
    Some(out)
}
