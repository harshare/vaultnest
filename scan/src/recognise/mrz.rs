//! The machine-readable zone (MRZ) of passports, ID cards, residence permits
//! and visas, as defined in ICAO Doc 9303.
//!
//! | Format | Lines | On |
//! |---|---|---|
//! | TD3 | 2 x 44 | passports |
//! | TD1 | 3 x 30 | ID and residence cards |
//! | TD2 | 2 x 36 | older ID cards |
//! | MRV-A, MRV-B | 2 x 44, 2 x 36 | visas |
//!
//! Text recognition confuses letters and digits that look alike, and loses
//! count of the `<` that fill a line. Both are put right where the format
//! says what belongs there. A number or date is only used if its own check
//! digit confirms it.

use zeroize::{Zeroize, ZeroizeOnDrop, Zeroizing};

use super::dates::{DateField, Day, RawDate};
use super::DocumentKind;
use crate::TextLine;

/// What a machine-readable zone says. Zeroized on drop.
#[derive(Clone, PartialEq, Eq, Zeroize, ZeroizeOnDrop)]
pub struct Mrz {
    /// Which kind of document its first letters stand for.
    #[zeroize(skip)]
    pub kind: DocumentKind,
    /// The surname, or the whole name if it isn't divided.
    pub surname: String,
    /// Empty if there are none.
    pub given_names: String,
    /// `None` if its check digit doesn't confirm it.
    pub number: Option<String>,
    /// Three-letter code.
    pub nationality: Option<String>,
    /// `None` if its check digit doesn't confirm it, or it isn't known.
    pub birth: Option<Day>,
    /// As `birth`. Some cards never expire.
    pub expiry: Option<Day>,
    /// Whether the check digit over all fields fits too. Visas have none.
    pub complete: bool,
}

impl core::fmt::Debug for Mrz {
    fn fmt(&self, f: &mut core::fmt::Formatter<'_>) -> core::fmt::Result {
        f.write_str("Mrz([REDACTED])")
    }
}

type Line = Zeroizing<Vec<char>>;

const FILLER: char = '<';
/// How far a line's length may be off.
const MAX_MISCOUNT: usize = 6;
const LONGEST: usize = 44 + MAX_MISCOUNT;

/// Finds the machine-readable zone on a page.
pub(super) fn find(page: &[TextLine], today: Day) -> Option<Mrz> {
    let lines = candidates(page);
    let mut best: Option<(usize, Mrz)> = None;
    for i in 0..lines.len() {
        let rest = &lines[i..];
        let readings = [
            rest.get(..3).and_then(|l| card(l, today)),
            rest.get(..2).and_then(|l| two_lines(l, 44, today)),
            rest.get(..2).and_then(|l| two_lines(l, 36, today)),
        ];
        for (confirmed, mrz) in readings.into_iter().flatten() {
            if best.as_ref().is_none_or(|(most, _)| confirmed > *most) {
                best = Some((confirmed, mrz));
            }
        }
    }
    best.map(|(_, mrz)| mrz)
}

/// Rows that could be a line of it, without spaces.
fn candidates(page: &[TextLine]) -> Vec<Line> {
    let mut out = Vec::new();
    for row in page.chunk_by(|a, b| a.row == b.row) {
        // A line may have been read in pieces.
        let whole = row.iter().map(|l| l.text.as_str());
        if let Some(line) = candidate(whole) {
            out.push(line);
        } else if row.len() > 1 {
            let single = |l: &TextLine| candidate(std::iter::once(l.text.as_str()));
            out.extend(row.iter().filter_map(single));
        }
    }
    out
}

/// Whether a row, or a line on its own, looks like a line of a
/// machine-readable zone. Less strict than [`find`], since nothing has to be
/// understood.
pub(super) fn is_like(row: &[TextLine]) -> bool {
    candidate(row.iter().map(|l| l.text.as_str()))
        .is_some_and(|l| l.len() >= 25 && l.iter().filter(|c| **c == FILLER).count() >= 2)
}

fn candidate<'a>(pieces: impl Iterator<Item = &'a str>) -> Option<Line> {
    let mut line = Zeroizing::new(Vec::with_capacity(2 * LONGEST));
    for c in pieces.flat_map(str::chars).filter(|c| !c.is_whitespace()) {
        match c {
            '«' => line.extend([FILLER; 2]),
            '‹' => line.push(FILLER),
            c if c == FILLER || c.is_ascii_alphanumeric() => line.push(c.to_ascii_uppercase()),
            _ => return None,
        }
        if line.len() > LONGEST {
            return None;
        }
    }
    (line.len() >= 5 && line.contains(&FILLER) || line.len() >= 25).then_some(line)
}

/// TD1: number, dates and names each have a line.
fn card(lines: &[Line], today: Day) -> Option<(usize, Mrz)> {
    let first = fit(&lines[0], 30, true)?;
    let second = fit(&lines[1], 30, false)?;
    if !matches!(as_letter(first[0]), 'I' | 'A' | 'C') {
        return None;
    }
    let number = Number::read(&first[5..14], first[14], &first[15..30]);
    let birth = Date::read(&second[..7]);
    let expiry = Date::read(&second[8..15]);
    let mut all = Zeroizing::new(Vec::with_capacity(60));
    all.extend_from_slice(&number.field);
    all.extend_from_slice(&first[15..30]);
    for date in [&birth, &expiry] {
        all.extend_from_slice(&date.field);
    }
    all.extend_from_slice(&second[18..29]);
    let complete = is_check_digit(second[29], &all);
    build(
        &first,
        &lines[2],
        &second[15..18],
        number,
        [birth, expiry],
        Some(complete),
        today,
    )
}

/// TD3, TD2 and visas: the name above everything else.
fn two_lines(lines: &[Line], width: usize, today: Day) -> Option<(usize, Mrz)> {
    let first = &lines[0];
    let second = fit(&lines[1], width, false)?;
    let visa = as_letter(first[0]) == 'V';
    let passport = as_letter(first[0]) == 'P';
    if !(visa || passport || width == 36 && matches!(as_letter(first[0]), 'I' | 'A' | 'C')) {
        return None;
    }
    let optional = &second[28..width - 1];
    // Only TD2 continues a long number there.
    let more = if width == 36 && !visa { optional } else { &[] };
    let number = Number::read(&second[..9], second[9], more);
    let birth = Date::read(&second[13..20]);
    let expiry = Date::read(&second[21..28]);
    let complete = (!visa).then(|| {
        let mut all = Zeroizing::new(Vec::with_capacity(width));
        all.extend_from_slice(&number.field);
        for date in [&birth, &expiry] {
            all.extend_from_slice(&date.field);
        }
        all.extend_from_slice(optional);
        is_check_digit(second[width - 1], &all)
    });
    build(
        first,
        &first[5..],
        &second[10..13],
        number,
        [birth, expiry],
        complete,
        today,
    )
}

/// Puts the fields together, unless too few check digits fit for this to be
/// a machine-readable zone. Also returns how many did.
fn build(
    first: &[char],
    names: &[char],
    nationality: &[char],
    number: Number,
    [birth, expiry]: [Date; 2],
    complete: Option<bool>,
    today: Day,
) -> Option<(usize, Mrz)> {
    // An empty date fits without saying anything.
    let confirmed = [
        number.value.is_some(),
        birth.confirmed && !birth.is_empty,
        expiry.confirmed && !expiry.is_empty,
        complete == Some(true),
    ];
    let confirmed = confirmed.into_iter().filter(|c| *c).count();
    if confirmed < 2 {
        return None;
    }
    let (surname, given_names) = split_names(names);
    let kind = match (as_letter(first[0]), first[1]) {
        ('P', _) => DocumentKind::Passport,
        ('V', _) => DocumentKind::ResidencePermit,
        // IR, AR and CR are residence permits.
        (_, 'R') => DocumentKind::ResidencePermit,
        _ => DocumentKind::NationalId,
    };
    let mrz = Mrz {
        kind,
        surname,
        given_names,
        number: number.value.clone(),
        nationality: country(nationality),
        birth: birth.value.and_then(|d| d.resolve(DateField::Birth, today)),
        expiry: expiry
            .value
            .and_then(|d| d.resolve(DateField::Expiry, today)),
        complete: complete == Some(true),
    };
    Some((confirmed, mrz))
}

/// The line with `width` characters. Those that are missing or too many are
/// taken to be fillers, in the longest run of them.
fn fit(line: &[char], width: usize, pad_end: bool) -> Option<Line> {
    if line.len().abs_diff(width) > MAX_MISCOUNT {
        return None;
    }
    let mut out = Zeroizing::new(Vec::with_capacity(LONGEST));
    out.extend_from_slice(line);
    if line.len() == width {
        return Some(out);
    }
    let mut at = 0;
    let mut longest = (0, 0);
    for run in line.chunk_by(|a, b| a == b) {
        if run[0] == FILLER && run.len() > longest.1 {
            longest = (at, run.len());
        }
        at += run.len();
    }
    let (start, length) = longest;
    if line.len() > width {
        let excess = line.len() - width;
        if length <= excess {
            return None;
        }
        out.drain(start..start + excess);
    } else if length > 1 || pad_end {
        let at = if length > 1 { start } else { line.len() };
        let missing = width - line.len();
        out.splice(at..at, std::iter::repeat_n(FILLER, missing));
    } else {
        return None;
    }
    Some(out)
}

/// A date of six digits and its check digit.
struct Date {
    /// All seven, corrected.
    field: Line,
    confirmed: bool,
    is_empty: bool,
    value: Option<RawDate>,
}

impl Date {
    fn read(field: &[char]) -> Self {
        let field: Line = Zeroizing::new(field.iter().map(|c| as_digit(*c)).collect());
        let (date, check) = field.split_at(6);
        let is_empty = date.iter().all(|c| *c == FILLER);
        let confirmed = is_check_digit(check[0], date) || is_empty && check[0] == FILLER;
        let two = |i: usize| Some(date[i].to_digit(10)? * 10 + date[i + 1].to_digit(10)?);
        // Month and day can be unknown.
        let value = match (two(0), two(2), two(4)) {
            (Some(year), Some(month), Some(day)) if confirmed => {
                Some(RawDate::short(year, month, day))
            }
            _ => None,
        };
        Self {
            field,
            confirmed,
            is_empty,
            value,
        }
    }
}

struct Number {
    /// The nine characters and the check digit, corrected.
    field: Line,
    value: Option<String>,
}

impl Drop for Number {
    fn drop(&mut self) {
        self.value.zeroize();
    }
}

impl Number {
    /// `more` is where numbers of over nine characters go on: then `check`
    /// is a filler, and the check digit follows the rest of the number.
    fn read(field: &[char], check: char, more: &[char]) -> Self {
        let more = more.split(|c| *c == FILLER).next().unwrap_or_default();
        let mut whole = Zeroizing::new(Vec::with_capacity(LONGEST));
        whole.extend_from_slice(field);
        let mut digit = check;
        if let (FILLER, Some((last, rest))) = (check, more.split_last()) {
            whole.extend_from_slice(rest);
            digit = *last;
        }
        let empty = whole.iter().all(|c| *c == FILLER);
        let found = if empty { None } else { confirm(&whole, digit) };
        let value = found
            .as_ref()
            .map(|number| number.iter().filter(|c| **c != FILLER).collect());
        let mut corrected = Zeroizing::new(Vec::with_capacity(10));
        corrected.extend_from_slice(&found.as_ref().unwrap_or(&whole)[..9]);
        corrected.push(as_digit(check));
        Self {
            field: corrected,
            value,
        }
    }
}

/// The number that `check` confirms: as it was read, or put right where that
/// is likely.
///
/// One in ten wrong numbers has the right check digit by chance, so trying
/// everything that looks alike would often "confirm" a wrong one. `None` is
/// better, because the number is printed elsewhere on the page too.
fn confirm(number: &[char], check: char) -> Option<Line> {
    let fits = |variant: &Line| is_check_digit(check, variant);
    let as_read = Zeroizing::new(number.to_vec());
    // Most countries don't use the letter O because of this mix-up.
    let zero = |c: &char| if *c == 'O' { '0' } else { *c };
    let without_o = Zeroizing::new(number.iter().map(zero).collect());
    if let Some(number) = [as_read, without_o].into_iter().find(fits) {
        return Some(number);
    }
    let exchanged = |i: usize| {
        let mut variant = Zeroizing::new(number.to_vec());
        variant[i] = twin(number, i)?;
        Some(variant)
    };
    let mut fitting = (0..number.len()).filter_map(exchanged).filter(fits);
    let found = fitting.next()?;
    fitting.next().is_none().then_some(found)
}

/// The surname and the given names, which two fillers divide.
fn split_names(names: &[char]) -> (String, String) {
    let names: Zeroizing<String> = Zeroizing::new(names.iter().map(|c| as_letter(*c)).collect());
    let mut parts = names.trim_start_matches(FILLER).split("<<");
    let mut next = || {
        let words = parts.next().unwrap_or_default().split(FILLER);
        let words: Vec<&str> = words.filter(|w| !w.is_empty()).collect();
        words.join(" ")
    };
    (next(), next())
}

/// A country code. Germany's is a single letter here.
fn country(code: &[char]) -> Option<String> {
    let mut code: String = code.iter().map(|c| as_letter(*c)).collect();
    code.truncate(code.trim_end_matches(FILLER).len());
    match code.as_str() {
        "D" => Some("DEU".into()),
        c if c.len() == 3 && c.chars().all(|c| c.is_ascii_uppercase()) => Some(code),
        _ => None,
    }
}

/// Whether `check` is the check digit of `field`: the sum of all values,
/// weighted 7, 3, 1 over and over, modulo 10.
fn is_check_digit(check: char, field: &[char]) -> bool {
    let value = |c: char| c.to_digit(36).unwrap_or(0);
    let weights = [7, 3, 1].into_iter().cycle();
    let sum: u32 = field.iter().zip(weights).map(|(c, w)| value(*c) * w).sum();
    as_digit(check).to_digit(10) == Some(sum % 10)
}

/// What a character is where only digits can be.
fn as_digit(c: char) -> char {
    match c {
        'O' | 'Q' | 'D' => '0',
        'I' | 'L' => '1',
        'Z' => '2',
        'S' => '5',
        'G' => '6',
        'B' => '8',
        c => c,
    }
}

/// What a character is where only letters can be.
fn as_letter(c: char) -> char {
    match c {
        '0' => 'O',
        '1' => 'I',
        '2' => 'Z',
        '5' => 'S',
        '6' => 'G',
        '8' => 'B',
        c => c,
    }
}

/// What the character at `i` must be if it is of the same sort as those next
/// to it: a digit among digits, or a letter among letters. G and 6 aren't
/// here because they have the same check digit.
fn twin(number: &[char], i: usize) -> Option<char> {
    let twin = match number[i] {
        c @ ('O' | 'I' | 'Z' | 'S' | 'B') => as_digit(c),
        c @ ('0' | '1' | '2' | '5' | '8') => as_letter(c),
        _ => return None,
    };
    let neighbours = [i.checked_sub(1), Some(i + 1)];
    let mut neighbours = neighbours
        .into_iter()
        .filter_map(|i| number.get(i?))
        .filter(|c| **c != FILLER);
    neighbours
        .all(|c| c.is_ascii_digit() == twin.is_ascii_digit())
        .then_some(twin)
}

#[cfg(test)]
mod tests;
