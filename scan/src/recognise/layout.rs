//! Where words are on the pages, and what belongs to a label: the text after
//! it, to the right of it, or below it.

use std::ops::Range;

use zeroize::Zeroizing;

use super::text::Searchable;
use crate::TextLine;

/// Lines this much taller than usual are headings.
const LARGE: f32 = 1.5;
/// How far below its label a value can be, in lines. Labels in two languages
/// take two.
const BELOW: f32 = 3.5;

/// How far below a line the next one of the same text is.
const NEXT_LINE: Range<f32> = 0.8..1.9;

/// The pages of a document, prepared for looking things up.
pub struct Layout {
    pub(super) lines: Vec<Line>,
}

impl core::fmt::Debug for Layout {
    fn fmt(&self, f: &mut core::fmt::Formatter<'_>) -> core::fmt::Result {
        f.write_str("Layout([REDACTED])")
    }
}

/// A line of text on one of the pages.
pub(super) struct Line {
    pub(super) page: usize,
    pub(super) chars: Zeroizing<Vec<char>>,
    pub(super) words: Searchable,
    /// Whether it is printed larger than most.
    pub(super) is_large: bool,
    area: Area,
}

/// An upright rectangle, from 0 to 1 of the page.
#[derive(Clone, Copy)]
struct Area {
    left: f32,
    right: f32,
    middle: f32,
    height: f32,
}

impl Area {
    fn new(line: &TextLine) -> Self {
        let [a, b, c, d] = line.corners;
        let bounds = |values: [f32; 4]| {
            let min = values.into_iter().fold(f32::MAX, f32::min);
            (min, values.into_iter().fold(f32::MIN, f32::max))
        };
        let (left, right) = bounds([a.0, b.0, c.0, d.0]);
        Self {
            left,
            right,
            middle: (a.1 + b.1 + c.1 + d.1) / 4.0,
            // Not the bounds, which are too tall for a line that is askew.
            height: ((d.1 - a.1).abs() + (c.1 - b.1).abs()) / 2.0,
        }
    }
}

/// Part of a line.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(super) struct Span {
    pub(super) line: usize,
    pub(super) chars: Range<usize>,
}

/// How one span lies from another. Smaller is closer; the same row comes
/// before the rows below.
#[derive(Debug, Clone, Copy, PartialEq, PartialOrd)]
pub(super) enum Distance {
    Right(f32),
    Below(f32),
}

impl Layout {
    /// From the lines of each page.
    pub fn new(pages: &[Vec<TextLine>]) -> Self {
        let mut lines = Vec::new();
        for (page, texts) in pages.iter().enumerate() {
            let mut heights: Vec<f32> = texts.iter().map(|l| Area::new(l).height).collect();
            heights.sort_by(f32::total_cmp);
            let usual = heights.get(heights.len() / 2).copied().unwrap_or(0.0);
            lines.extend(texts.iter().map(|line| {
                let chars: Zeroizing<Vec<char>> = Zeroizing::new(line.text.chars().collect());
                let area = Area::new(line);
                Line {
                    page,
                    words: Searchable::new(&chars),
                    chars,
                    is_large: area.height > usual * LARGE,
                    area,
                }
            }));
        }
        Self { lines }
    }

    /// Lines with this phrase; see [`Searchable::find`].
    pub(super) fn lines_with<'a>(&'a self, phrase: &'a str) -> impl Iterator<Item = &'a Line> {
        self.lines.iter().filter(move |line| line.words.has(phrase))
    }

    /// Where this phrase is.
    pub(super) fn find<'a>(&'a self, phrase: &'a str) -> impl Iterator<Item = Span> + 'a {
        self.lines.iter().enumerate().flat_map(move |(i, line)| {
            let found = line.words.find(phrase);
            found.into_iter().map(move |chars| Span { line: i, chars })
        })
    }

    pub(super) fn chars(&self, span: &Span) -> &[char] {
        &self.lines[span.line].chars[span.chars.clone()]
    }

    /// The rest of a line after a span.
    pub(super) fn after(&self, span: &Span) -> Span {
        Span {
            line: span.line,
            chars: span.chars.end..self.lines[span.line].chars.len(),
        }
    }

    /// Whole lines that a label could belong to, closest first: to the right
    /// of it or below it.
    pub(super) fn near(&self, label: &Span) -> Vec<Span> {
        let mut found: Vec<_> = (0..self.lines.len())
            .filter(|i| *i != label.line)
            .filter_map(|line| {
                let chars = 0..self.lines[line].chars.len();
                let span = Span { line, chars };
                Some((self.distance(label, &span)?, span))
            })
            .collect();
        found.sort_by(|(a, _), (b, _)| a.partial_cmp(b).unwrap_or(std::cmp::Ordering::Equal));
        found.into_iter().map(|(_, span)| span).collect()
    }

    /// The line in which a value to the right of its label goes on: right
    /// below it, with nothing in front of it.
    pub(super) fn continued(&self, label: &Span, value: &Span) -> Option<Span> {
        if !matches!(self.distance(label, value)?, Distance::Right(_)) {
            return None;
        }
        let from = self.area(value);
        let page = self.lines[value.line].page;
        let rows =
            |a: &Area, b: &Area| (b.middle - a.middle) / a.height.max(b.height).max(f32::EPSILON);
        let is_next = |line: &Line| {
            let width = (line.area.right - line.area.left) / line.chars.len().max(1) as f32;
            line.page == page
                && NEXT_LINE.contains(&rows(&from, &line.area))
                && (line.area.left - from.left).abs() < 3.0 * width
        };
        let next = self.lines.iter().position(is_next)?;
        let area = &self.lines[next].area;
        // A label may be centred beside both lines.
        let is_in_front = |(i, line): (usize, &Line)| {
            i != label.line
                && line.page == page
                && rows(area, &line.area).abs() < 0.6
                && line.area.right <= area.left
        };
        let is_free = !self.lines.iter().enumerate().any(is_in_front);
        is_free.then(|| Span {
            line: next,
            chars: 0..self.lines[next].chars.len(),
        })
    }

    /// How far a value is from a label, or `None` if it is neither to the
    /// right of it nor below it.
    pub(super) fn distance(&self, label: &Span, value: &Span) -> Option<Distance> {
        if self.lines[label.line].page != self.lines[value.line].page {
            return None;
        }
        let (from, to) = (self.area(label), self.area(value));
        let height = from.height.max(to.height).max(f32::EPSILON);
        let rows = (to.middle - from.middle) / height;
        // How wide a character is, roughly.
        let width = (to.right - to.left) / value.chars.len().max(1) as f32;
        if label.line == value.line || rows.abs() < 0.6 {
            let gap = to.left - from.right;
            return (gap > -width).then_some(Distance::Right(gap.max(0.0)));
        }
        let shift = (to.left - from.left).abs();
        let overlaps = to.left < from.right && from.left < to.right;
        let is_below = (0.6..BELOW).contains(&rows) && (overlaps || shift < 3.0 * width);
        is_below.then_some(Distance::Below(rows + shift))
    }

    /// Where a span is, as if all characters were equally wide.
    fn area(&self, span: &Span) -> Area {
        let line = &self.lines[span.line];
        let width = line.area.right - line.area.left;
        let at = |i: usize| line.area.left + width * i as f32 / line.chars.len().max(1) as f32;
        Area {
            left: at(span.chars.start),
            right: at(span.chars.end),
            ..line.area
        }
    }
}
