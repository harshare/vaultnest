//! Where a page shows what people often want to hide in a copy.
//!
//! These are suggestions. The user sees them on the page and can draw more,
//! so finding too much is better than finding too little.

use zeroize::Zeroizing;

use super::dates::{self, DateField, Day, Reading};
use super::mrz;
use super::text::{plain, Searchable};
use crate::{Area, TextLine};

/// What a part of a page shows.
#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord)]
pub enum SensitiveKind {
    /// The document's number.
    Number,
    /// The machine-readable zone.
    MachineReadable,
    /// The holder's date of birth.
    Birth,
    /// Where the holder signed, going by the label.
    Signature,
}

/// Part of a page that shows something to hide.
#[derive(Debug, Clone, Copy, PartialEq)]
pub struct SensitiveArea {
    /// What it is.
    pub kind: SensitiveKind,
    /// On which page, from 0.
    pub page: usize,
    /// Where on it.
    pub area: Area,
}

/// Shorter numbers would be found in others by chance.
const SHORTEST_NUMBER: usize = 4;

const SIGNATURE: &[&str] = &[
    "signature",
    "unterschrift",
    "firma del titolare",
    "firma del titular",
    "handtekening",
    "assinatura",
    "podpis",
];
/// Longer lines only mention a signature.
const LONGEST_LABEL: usize = 45;

/// Finds every place on the pages of a document that shows its `number`, a
/// date that is one of `births`, its machine-readable zone, or a signature.
///
/// `births` can have more than one if it isn't clear which way round the
/// date is. `today` tells which century a year of two digits is in.
pub fn sensitive_areas(
    pages: &[Vec<TextLine>],
    number: Option<&str>,
    births: &[Day],
    today: Day,
) -> Vec<SensitiveArea> {
    let number = Wanted::new(number.unwrap_or_default());
    let coded: Vec<Wanted> = births
        .iter()
        .map(|day| Wanted::new(&day.to_six_digits()))
        .collect();
    let mut out = Vec::new();
    for (page, lines) in pages.iter().enumerate() {
        let mut add = |kind, areas: Vec<Area>| {
            out.extend(
                areas
                    .into_iter()
                    .map(|area| SensitiveArea { kind, page, area }),
            );
        };
        let zone = machine_readable(lines);
        let mut numbers = Vec::new();
        let mut dates = Vec::new();
        for row in lines.chunk_by(|a, b| a.row == b.row) {
            let letters = Letters::new(row);
            numbers.extend(letters.find(&number));
            let is_zone = zone.is_some_and(|zone| row.iter().any(|l| overlaps(&zone, &bounds(l))));
            if is_zone {
                dates.extend(coded.iter().flat_map(|day| letters.find(day)));
            }
        }
        for line in lines {
            dates.extend(births_in(line, births, today));
        }
        add(SensitiveKind::Number, numbers);
        add(SensitiveKind::MachineReadable, zone.into_iter().collect());
        add(SensitiveKind::Birth, dates);
        add(SensitiveKind::Signature, signatures(lines));
    }
    out.sort_by_key(|found| (found.kind, found.page));
    out
}

fn births_in(line: &TextLine, births: &[Day], today: Day) -> Vec<Area> {
    let chars: Zeroizing<Vec<char>> = Zeroizing::new(line.text.chars().collect());
    let is_birth = |reading: Reading| {
        let days = match reading {
            Reading::Clear(date, _) => [Some(date), None],
            Reading::Ambiguous(a, b) => [Some(a), Some(b)],
        };
        let mut days = days
            .into_iter()
            .flatten()
            .filter_map(|d| d.resolve(DateField::Birth, today));
        days.any(|day| births.contains(&day))
    };
    dates::find(&chars)
        .into_iter()
        .filter(|date| is_birth(date.reading))
        .map(|date| part(line, date.range.start, date.range.end, chars.len()))
        .collect()
}

/// A character in a form that it shares with those that look alike.
fn look(c: char) -> char {
    match c {
        'o' | 'q' => '0',
        'i' | 'l' => '1',
        'z' => '2',
        's' => '5',
        'g' => '6',
        'b' => '8',
        c => c,
    }
}

fn looks(text: impl Iterator<Item = char>) -> impl Iterator<Item = char> {
    text.filter(|c| c.is_alphanumeric())
        .flat_map(plain)
        .map(look)
}

/// Something to look for, whatever its case, signs and spaces.
struct Wanted(Zeroizing<Vec<char>>);

impl Wanted {
    fn new(text: &str) -> Self {
        let mut out = Zeroizing::new(Vec::with_capacity(text.len() * 2));
        out.extend(looks(text.chars()));
        Self(out)
    }
}

/// The letters and digits of a row, which may have been read in pieces.
struct Letters<'a> {
    row: &'a [TextLine],
    chars: Zeroizing<Vec<char>>,
    /// Which line of the row, and which character of it, each comes from.
    origin: Vec<(usize, usize)>,
}

impl<'a> Letters<'a> {
    fn new(row: &'a [TextLine]) -> Self {
        let length: usize = row.iter().map(|l| l.text.len()).sum();
        let mut chars = Zeroizing::new(Vec::with_capacity(length * 2));
        let mut origin = Vec::with_capacity(length * 2);
        for (line, text) in row.iter().enumerate() {
            for (i, c) in text.text.chars().enumerate() {
                for c in looks(std::iter::once(c)) {
                    chars.push(c);
                    origin.push((line, i));
                }
            }
        }
        Self { row, chars, origin }
    }

    /// Every place where it is, one area for each line it is on.
    fn find(&self, wanted: &Wanted) -> Vec<Area> {
        let length = wanted.0.len();
        if length < SHORTEST_NUMBER {
            return Vec::new();
        }
        let mut out = Vec::new();
        for (start, window) in self.chars.windows(length).enumerate() {
            if *window != **wanted.0 {
                continue;
            }
            let places = &self.origin[start..start + length];
            for piece in places.chunk_by(|a, b| a.0 == b.0) {
                let (Some((line, first)), Some((_, last))) = (piece.first(), piece.last()) else {
                    continue;
                };
                let line = &self.row[*line];
                out.push(part(line, *first, last + 1, line.text.chars().count()));
            }
        }
        out
    }
}

/// Upright bounds of points.
fn around(points: impl IntoIterator<Item = (f32, f32)>) -> Area {
    let start = Area {
        left: f32::MAX,
        top: f32::MAX,
        right: f32::MIN,
        bottom: f32::MIN,
    };
    points.into_iter().fold(start, |area, (x, y)| Area {
        left: area.left.min(x),
        top: area.top.min(y),
        right: area.right.max(x),
        bottom: area.bottom.max(y),
    })
}

fn bounds(line: &TextLine) -> Area {
    around(line.corners)
}

fn union(a: Area, b: Area) -> Area {
    around([
        (a.left, a.top),
        (a.right, a.bottom),
        (b.left, b.top),
        (b.right, b.bottom),
    ])
}

fn overlaps(a: &Area, b: &Area) -> bool {
    a.left < b.right && b.left < a.right && a.top < b.bottom && b.top < a.bottom
}

fn on_page(area: Area) -> Area {
    Area {
        left: area.left.clamp(0.0, 1.0),
        top: area.top.clamp(0.0, 1.0),
        right: area.right.clamp(0.0, 1.0),
        bottom: area.bottom.clamp(0.0, 1.0),
    }
}

/// Where the characters `from..to` of a line are. Only the whole line's place
/// is known, and characters differ in width, so this adds some on both sides.
fn part(line: &TextLine, from: usize, to: usize, length: usize) -> Area {
    let length = length.max(1) as f32;
    let spare = 0.04 + 1.0 / length;
    // The line's own ends are exact.
    let start = if from == 0 {
        0.0
    } else {
        (from as f32 / length - spare).max(0.0)
    };
    let end = if to as f32 >= length {
        1.0
    } else {
        (to as f32 / length + spare).min(1.0)
    };
    let [a, b, c, d] = line.corners;
    let between =
        |p: (f32, f32), q: (f32, f32), at: f32| (p.0 + (q.0 - p.0) * at, p.1 + (q.1 - p.1) * at);
    on_page(around([
        between(a, b, start),
        between(a, b, end),
        between(d, c, start),
        between(d, c, end),
    ]))
}

/// The machine-readable zone as one area.
fn machine_readable(lines: &[TextLine]) -> Option<Area> {
    let rows: Vec<&[TextLine]> = lines.chunk_by(|a, b| a.row == b.row).collect();
    let whole = |row: &[TextLine]| {
        let bounds = row.iter().map(bounds);
        bounds.reduce(union)
    };
    let found = rows.iter().flat_map(|row| {
        if mrz::is_like(row) {
            return vec![whole(row)];
        }
        let single = row.iter().filter(|l| mrz::is_like(std::slice::from_ref(l)));
        single.map(|l| Some(bounds(l))).collect()
    });
    let mut zone = found.flatten().reduce(union)?;
    // A line next to it that wasn't read well enough belongs to it too.
    let width = zone.right - zone.left;
    for line in rows.iter().filter_map(|row| whole(row)) {
        let height = line.bottom - line.top;
        let gap = (line.top - zone.bottom).max(zone.top - line.bottom);
        if line.right - line.left > 0.8 * width
            && gap < 1.5 * height
            && (line.left - zone.left).abs() < 0.1 * width
        {
            zone = union(zone, line);
        }
    }
    Some(on_page(zone))
}

/// The places next to labels such as "Holder's signature". What is there is
/// no text, so this takes the free space around the label.
fn signatures(lines: &[TextLine]) -> Vec<Area> {
    let is_label = |line: &TextLine| {
        let chars: Zeroizing<Vec<char>> = Zeroizing::new(line.text.chars().collect());
        let words = Searchable::new(&chars);
        chars.len() <= LONGEST_LABEL
            && (SIGNATURE.iter().any(|label| words.has(label))
                // On its own, because it also is "company" in German.
                || words.letters().iter().copied().eq("firma".chars()))
    };
    let (labels, others): (Vec<&TextLine>, Vec<&TextLine>) =
        lines.iter().partition(|line| is_label(line));
    let others: Vec<Area> = others.into_iter().map(bounds).collect();

    let mut places: Vec<Area> = Vec::new();
    for label in labels {
        let place = beside_label(label, &others);
        // The same label in two languages.
        match places.iter_mut().find(|other| overlaps(other, &place)) {
            Some(other) => *other = union(*other, place),
            None => places.push(place),
        }
    }
    places
}

fn beside_label(label: &TextLine, others: &[Area]) -> Area {
    const REACH: f32 = 4.5;
    let mut area = bounds(label);
    let height = area.bottom - area.top;
    let middle = (area.top + area.bottom) / 2.0;
    let character = (area.right - area.left) / label.text.chars().count().max(1) as f32;

    // A signature is wider than a short label.
    let next = others
        .iter()
        .filter(|o| o.top < middle && middle < o.bottom && o.left >= area.right)
        .map(|o| o.left)
        .fold(1.0, f32::min);
    area.right = area
        .right
        .max((area.left + 24.0 * character).min(next - character));

    let across = |o: &&Area| o.left < area.right && area.left < o.right;
    let below = others
        .iter()
        .filter(across)
        .filter(|o| (o.top + o.bottom) / 2.0 > area.bottom)
        .map(|o| o.top)
        .fold(area.bottom + REACH * height, f32::min);
    let above = others
        .iter()
        .filter(across)
        .filter(|o| (o.top + o.bottom) / 2.0 < area.top)
        .map(|o| o.bottom)
        .fold(area.top - REACH * height, f32::max);
    let is_free = |space: f32| space > 1.2 * height;
    let (free_below, free_above) = (is_free(below - area.bottom), is_free(area.top - above));
    if free_above {
        area.top = above;
    }
    if free_below {
        area.bottom = below;
    } else if !free_above {
        // The signature itself was probably taken for text.
        area.bottom += 3.0 * height;
    }
    on_page(area)
}

#[cfg(test)]
mod tests {
    use super::*;

    const TODAY: (i32, u32, u32) = (2026, 12, 22);

    fn day(year: i32, month: u32, day: u32) -> Day {
        Day::new(year, month, day).expect("day")
    }

    /// A line at a row and a column, in characters.
    fn line(row: usize, column: usize, text: &str) -> TextLine {
        let (left, top) = (column as f32 * 0.012, row as f32 * 0.03);
        let right = left + text.chars().count() as f32 * 0.012;
        TextLine {
            text: text.into(),
            corners: [
                (left, top),
                (right, top),
                (right, top + 0.02),
                (left, top + 0.02),
            ],
            row,
        }
    }

    fn find(lines: Vec<TextLine>, number: &str, births: &[Day]) -> Vec<SensitiveArea> {
        let today = day(TODAY.0, TODAY.1, TODAY.2);
        sensitive_areas(&[vec![], lines], Some(number), births, today)
    }

    fn of(found: &[SensitiveArea], kind: SensitiveKind) -> Vec<Area> {
        assert!(found.iter().all(|f| f.page == 1));
        let found = found.iter().filter(|f| f.kind == kind);
        found.map(|f| f.area).collect()
    }

    fn covers(area: &Area, inner: &Area) -> bool {
        let near = 1e-4;
        area.left <= inner.left + near
            && area.top <= inner.top + near
            && area.right + near >= inner.right
            && area.bottom + near >= inner.bottom
    }

    #[test]
    fn numbers_are_found_wherever_and_however_they_are_written() {
        let lines = vec![
            line(0, 2, "Passport No. X4471882 UTO"),
            // Misread, and in pieces.
            line(2, 0, "x447"),
            line(2, 10, "I88Z"),
            line(4, 0, "X4471883"),
        ];
        let found = find(lines, "X 447-1882", &[]);
        let numbers = of(&found, SensitiveKind::Number);
        assert_eq!(numbers.len(), 3);
        assert_eq!(found.len(), 3);
        assert!(covers(&numbers[0], &bounds(&line(0, 15, "X4471882"))));
        // Not the whole line.
        assert!(numbers[0].left > 0.1);
        assert!(covers(&numbers[1], &bounds(&line(2, 0, "x447"))));
        assert!(covers(&numbers[2], &bounds(&line(2, 10, "I88Z"))));
        assert!(find(vec![line(0, 0, "No. 123")], "123", &[]).is_empty());
    }

    #[test]
    fn the_machine_readable_zone_is_one_area_and_its_fields_are_found_in_it() {
        let lines = vec![
            line(0, 0, "Date of birth 12 AUG/AOÛT 74"),
            line(1, 0, "Issued 12 AUG 2024"),
            line(8, 0, "P<UTOMULLER<LUKASZ<<ZOE<FRANCOIS<<<<<<<<<<<<"),
            line(9, 0, "X4471882<9UTO7408122F3204153<<<<<<<<<<<<<<08"),
        ];
        let zone = union(bounds(&lines[2]), bounds(&lines[3]));
        let found = find(lines.clone(), "X4471882", &[day(1974, 8, 12)]);
        let zones = of(&found, SensitiveKind::MachineReadable);
        assert_eq!(zones.len(), 1);
        assert!(covers(&zones[0], &zone) && zones[0].top > 0.2);
        assert_eq!(of(&found, SensitiveKind::Number).len(), 1);
        let births = of(&found, SensitiveKind::Birth);
        assert_eq!(births.len(), 2);
        assert!(births
            .iter()
            .any(|b| covers(b, &bounds(&line(9, 13, "740812")))));
        assert!(births
            .iter()
            .any(|b| covers(b, &bounds(&line(0, 14, "12 AUG/AOÛT 74")))));

        // The second line wasn't read well.
        let mut lines = lines;
        lines[3] = line(9, 0, "X4471882(9UTO7408122F3204153((((((((((((08");
        let found = find(lines, "", &[]);
        assert!(covers(
            &of(&found, SensitiveKind::MachineReadable)[0],
            &zone
        ));
    }

    #[test]
    fn a_birth_date_that_could_be_two_days_is_found() {
        let lines = || vec![line(0, 0, "Born 03/04/1990"), line(1, 0, "Exp 05/04/2030")];
        let both = [day(1990, 4, 3), day(1990, 3, 4)];
        assert_eq!(find(lines(), "", &both).len(), 1);
        assert_eq!(find(lines(), "", &both[1..]).len(), 1);
        assert!(find(lines(), "", &[day(1991, 4, 3)]).is_empty());
        assert!(find(lines(), "", &[]).is_empty());
    }

    #[test]
    fn signatures_are_in_the_free_space_at_their_label() {
        let signature = |lines| {
            let found = find(lines, "", &[]);
            of(&found, SensitiveKind::Signature)
        };
        // Below, between two texts.
        let lines = vec![
            line(3, 0, "Authority"),
            line(4, 0, "Holder's signature"),
            line(5, 0, "Signature du titulaire"),
            line(9, 0, "Remarks"),
            line(5, 40, "Height"),
        ];
        let found = signature(lines);
        assert_eq!(found.len(), 1);
        assert!(covers(&found[0], &bounds(&line(7, 0, "0123456789"))));
        assert!(!overlaps(&found[0], &bounds(&line(3, 0, "Authority"))));
        assert!(!overlaps(&found[0], &bounds(&line(9, 0, "Remarks"))));
        assert!(!overlaps(&found[0], &bounds(&line(5, 40, "Height"))));
        // Above a line at the bottom.
        let lines = vec![
            line(20, 0, "Yours"),
            line(26, 0, "Signature"),
            line(27, 0, "Name"),
        ];
        let found = signature(lines);
        assert!(covers(
            &found[0],
            &bounds(&line(24, 0, "0123456789012345678"))
        ));
        // Read as text.
        let lines = vec![
            line(1, 0, "Name"),
            line(2, 0, "Unterschrift"),
            line(3, 0, "Alxe Dao"),
        ];
        let found = signature(lines);
        assert!(covers(&found[0], &bounds(&line(3, 0, "Alxe Dao"))));

        assert_eq!(signature(vec![line(0, 0, "FIRMA")]).len(), 1);
        let not = [
            "Firma Muster GmbH",
            "This card is not valid without the signature of its holder.",
        ];
        for text in not {
            assert!(signature(vec![line(0, 0, text)]).is_empty(), "{text}");
        }
    }

    #[test]
    fn slanted_and_upright_lines_are_covered() {
        // Reads from bottom to top.
        let upright = TextLine {
            text: "No. AB1234567".into(),
            corners: [(0.1, 0.9), (0.1, 0.5), (0.14, 0.5), (0.14, 0.9)],
            row: 0,
        };
        let found = find(vec![upright], "AB1234567", &[]);
        let area = found[0].area;
        assert!(area.top <= 0.5 && (0.75..0.87).contains(&area.bottom));
        assert!((area.left, area.right) == (0.1, 0.14));
    }
}
