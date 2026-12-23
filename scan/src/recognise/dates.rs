//! Days, and finding them in text: `15/04/2032`, `04/15/2032`, `2032-04-15`,
//! `15 APR 2032`, `April 15, 2032` and the like, with month names in English,
//! German, French, Spanish, Italian, Dutch and Portuguese.

use std::ops::Range;

use zeroize::{Zeroize, Zeroizing};

use super::text::plain;

/// A calendar day.
#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord, Zeroize)]
pub struct Day {
    year: i32,
    month: u32,
    day: u32,
}

impl Day {
    /// `None` if there is no such day, or it is too far off to be on a
    /// document.
    pub fn new(year: i32, month: u32, day: u32) -> Option<Self> {
        let leap = year % 4 == 0 && (year % 100 != 0 || year % 400 == 0);
        let length = match month {
            2 if leap => 29,
            2 => 28,
            4 | 6 | 9 | 11 => 30,
            1..=12 => 31,
            _ => return None,
        };
        let valid = (1900..2200).contains(&year) && (1..=length).contains(&day);
        valid.then_some(Self { year, month, day })
    }

    /// The day that a moment falls on, in UTC. Moments that no document
    /// mentions give the nearest day that one could.
    pub fn from_unix_seconds(seconds: i64) -> Self {
        // Days since 1 March of year 0, in cycles of 400 years; see
        // https://howardhinnant.github.io/date_algorithms.html
        let first = Self::FIRST.to_unix_seconds();
        let last = Self::LAST.to_unix_seconds();
        let days = seconds.clamp(first, last).div_euclid(86_400) + 719_468;
        let cycle = days.div_euclid(146_097);
        let in_cycle = days.rem_euclid(146_097);
        let year = (in_cycle - in_cycle / 1460 + in_cycle / 36_524 - in_cycle / 146_096) / 365;
        let in_year = in_cycle - (365 * year + year / 4 - year / 100);
        let month = (5 * in_year + 2) / 153;
        let day = in_year - (153 * month + 2) / 5 + 1;
        let month = if month < 10 { month + 3 } else { month - 9 };
        let year = year + cycle * 400 + i64::from(month <= 2);
        Self {
            year: year as i32,
            month: month as u32,
            day: day as u32,
        }
    }

    /// As a machine-readable zone has it: YYMMDD.
    pub(super) fn to_six_digits(self) -> String {
        format!("{:02}{:02}{:02}", self.year % 100, self.month, self.day)
    }

    const FIRST: Self = Self {
        year: 1900,
        month: 1,
        day: 1,
    };
    const LAST: Self = Self {
        year: 2199,
        month: 12,
        day: 31,
    };

    /// Unix seconds at midnight UTC.
    pub fn to_unix_seconds(self) -> i64 {
        let (month, day) = (i64::from(self.month), i64::from(self.day));
        let year = i64::from(self.year) - i64::from(month <= 2);
        let cycle = year.div_euclid(400);
        let year = year.rem_euclid(400);
        let month = if month > 2 { month - 3 } else { month + 9 };
        let in_year = (153 * month + 2) / 5 + day - 1;
        let in_cycle = year * 365 + year / 4 - year / 100 + in_year;
        (cycle * 146_097 + in_cycle - 719_468) * 86_400
    }
}

/// What a date on a document is about.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Zeroize)]
pub enum DateField {
    /// When its holder was born.
    Birth,
    /// When it was issued, or starts to be valid.
    Issue,
    /// Until when it is valid.
    Expiry,
}

/// A date as written, perhaps with a year of two digits.
#[derive(Clone, Copy, PartialEq, Eq)]
pub(super) struct RawDate {
    year: u32,
    is_short: bool,
    month: u32,
    day: u32,
}

impl RawDate {
    pub(super) fn short(year: u32, month: u32, day: u32) -> Self {
        Self {
            year,
            is_short: true,
            month,
            day,
        }
    }

    /// From a year of two or four digits.
    fn new(year: Piece, month: u32, day: u32) -> Option<Self> {
        let date = Self {
            year: year.value,
            is_short: match year.length {
                2 => true,
                4 => false,
                _ => return None,
            },
            month,
            day,
        };
        // 2000 was a leap year, so this only rules out what never exists.
        let year = if date.is_short {
            2000
        } else {
            date.year as i32
        };
        Day::new(year, month, day).map(|_| date)
    }

    /// The day it stands for. A short year is the last one that has been for
    /// births, and the nearest one for everything else.
    pub(super) fn resolve(self, field: DateField, today: Day) -> Option<Day> {
        let day = |century: u32| {
            let year = if self.is_short {
                century + self.year
            } else {
                self.year
            };
            Day::new(year as i32, self.month, self.day)
        };
        match field {
            DateField::Birth => day(2000).filter(|d| *d <= today).or_else(|| day(1900)),
            DateField::Issue | DateField::Expiry => [1900, 2000, 2100]
                .into_iter()
                .filter_map(day)
                .min_by_key(|d| (d.to_unix_seconds() - today.to_unix_seconds()).abs()),
        }
    }
}

/// How days and months are ordered where both are numbers.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(super) enum Order {
    DayFirst,
    MonthFirst,
}

/// What a date in the text says.
#[derive(Clone, Copy, PartialEq, Eq)]
pub(super) enum Reading {
    /// There is only one way to read it. If it shows how the document orders
    /// days and months, that is in here too.
    Clear(RawDate, Option<Order>),
    /// Day first, or month first.
    Ambiguous(RawDate, RawDate),
}

pub(super) struct FoundDate {
    /// Where it is, in characters.
    pub(super) range: Range<usize>,
    pub(super) reading: Reading,
}

#[derive(Clone, Copy)]
struct Piece {
    value: u32,
    /// Number of digits.
    length: usize,
}

enum Token {
    Number(Piece),
    Month(u32),
    /// Between parts of a date, such as "of" or "th".
    Joint,
    Word,
    Sign(char),
    Space,
}

/// All dates in a text, from left to right.
pub(super) fn find(text: &[char]) -> Vec<FoundDate> {
    let tokens = tokens(text);
    let mut found = Vec::new();
    let mut i = 0;
    while i < tokens.len() {
        match date_at(&tokens[i..]) {
            Some((length, reading)) => {
                let range = tokens[i].1.start..tokens[i + length - 1].1.end;
                found.push(FoundDate { range, reading });
                i += length;
            }
            None => i += 1,
        }
    }
    found
}

fn tokens(text: &[char]) -> Vec<(Token, Range<usize>)> {
    let mut out = Vec::new();
    let mut at = 0;
    let kind = |c: &char| (c.is_alphanumeric(), c.is_whitespace());
    let signs = |a: &char, b: &char| kind(a) == kind(b) && (a.is_alphanumeric() || a == b);
    for run in text.chunk_by(signs) {
        let range = at..at + run.len();
        at = range.end;
        if run[0].is_whitespace() {
            out.push((Token::Space, range));
        } else if !run[0].is_alphanumeric() {
            out.push((Token::Sign(run[0]), range));
        } else if let Some(number) = number(run) {
            out.push((Token::Number(number), range));
        } else {
            // Such as "15APR2032".
            let mut at = range.start;
            for part in run.chunk_by(|a, b| a.is_ascii_digit() == b.is_ascii_digit()) {
                let range = at..at + part.len();
                at = range.end;
                out.push((
                    number(part).map_or_else(|| word(part), Token::Number),
                    range,
                ));
            }
        }
    }
    out
}

/// A number, even if some of its digits were taken for letters.
fn number(run: &[char]) -> Option<Piece> {
    if run.len() > 4 || !run.iter().any(char::is_ascii_digit) {
        return None;
    }
    let mut value = 0;
    for c in run {
        value = value * 10
            + match c {
                'O' | 'o' => 0,
                'I' | 'l' => 1,
                c => c.to_digit(10)?,
            };
    }
    Some(Piece {
        value,
        length: run.len(),
    })
}

/// Month names without accents. Each list has the names of one month; three
/// or more letters of the first ones are enough.
const MONTHS: [&[&str]; 12] = [
    &[
        "january", "januar", "janvier", "enero", "gennaio", "januari", "janeiro", "janner", "gen",
    ],
    &[
        "february",
        "februar",
        "fevrier",
        "febrero",
        "febbraio",
        "februari",
        "fevereiro",
    ],
    &[
        "march", "marz", "mars", "marzo", "maart", "marco", "mrz", "maerz", "mrt",
    ],
    &["april", "avril", "abril", "aprile"],
    &["may", "mai", "mayo", "maggio", "mei", "maio"],
    &["june", "juni", "juin", "junio", "giugno", "junho"],
    &["july", "juli", "juillet", "julio", "luglio", "julho"],
    &["august", "aout", "agosto", "augustus"],
    &[
        "september",
        "septembre",
        "septiembre",
        "settembre",
        "setembro",
    ],
    &[
        "october", "oktober", "octobre", "octubre", "ottobre", "outubro",
    ],
    &["november", "novembre", "noviembre", "novembro"],
    &[
        "december",
        "dezember",
        "decembre",
        "diciembre",
        "dicembre",
        "dezembro",
    ],
];

fn word(run: &[char]) -> Token {
    let word = Zeroizing::new(run.iter().flat_map(|c| plain(*c)).collect::<String>());
    let word = word.as_str();
    if matches!(
        word,
        "st" | "nd" | "rd" | "th" | "er" | "of" | "de" | "del" | "den"
    ) {
        return Token::Joint;
    }
    // "jui" could be June or July.
    let is_month = |names: &&[&str]| {
        names
            .iter()
            .any(|n| *n == word || word.len() >= 3 && n.starts_with(word))
    };
    let mut months = (1..).zip(&MONTHS).filter(|(_, names)| is_month(names));
    match (months.next(), months.next()) {
        (Some((month, _)), None) => Token::Month(month),
        _ => Token::Word,
    }
}

/// Tokens of a possible date without what is between them.
struct Parts<'a> {
    tokens: &'a [(Token, Range<usize>)],
    at: usize,
}

impl Parts<'_> {
    fn number(&mut self) -> Option<Piece> {
        match self.tokens.get(self.at)?.0 {
            Token::Number(number) => {
                self.at += 1;
                Some(number)
            }
            _ => None,
        }
    }

    fn month(&mut self) -> Option<u32> {
        match self.tokens.get(self.at)?.0 {
            Token::Month(month) => {
                self.at += 1;
                Some(month)
            }
            _ => None,
        }
    }

    /// Skips the sign between two numbers, perhaps with spaces around it.
    /// Returns it, or a space.
    fn sign(&mut self) -> Option<char> {
        let before = self.at;
        self.space();
        let sign = match self.tokens.get(self.at)?.0 {
            Token::Sign(sign @ ('/' | '.' | '-' | '–')) => {
                self.at += 1;
                self.space();
                sign
            }
            _ => ' ',
        };
        (self.at > before).then_some(sign)
    }

    fn space(&mut self) {
        while matches!(self.tokens.get(self.at), Some((Token::Space, _))) {
            self.at += 1;
        }
    }

    /// Skips what can be between a number and a month's name.
    fn joints(&mut self) {
        while let Some((
            Token::Space | Token::Joint | Token::Sign('.' | ',' | '-' | '/' | '–'),
            _,
        )) = self.tokens.get(self.at)
        {
            self.at += 1;
        }
    }

    /// Whether a date can end here.
    fn is_end(&self) -> bool {
        let next = |i: usize| self.tokens.get(self.at + i).map(|(token, _)| token);
        match next(0) {
            None => true,
            // Neither a time nor a longer number.
            Some(Token::Sign(':')) => false,
            Some(Token::Sign('.' | '/' | '-')) => !matches!(next(1), Some(Token::Number(_))),
            Some(Token::Number(_)) => false,
            _ => true,
        }
    }
}

/// The date that starts with the first token, and how many it takes.
fn date_at(tokens: &[(Token, Range<usize>)]) -> Option<(usize, Reading)> {
    let ways = [in_numbers, day_and_name, name_and_day];
    ways.iter().find_map(|way| {
        let mut parts = Parts { tokens, at: 0 };
        let reading = way(&mut parts)?;
        parts.is_end().then_some((parts.at, reading))
    })
}

/// 15/04/2032, 04-15-32, 2032-04-15
fn in_numbers(parts: &mut Parts<'_>) -> Option<Reading> {
    let first = parts.number()?;
    let sign = parts.sign()?;
    let second = parts.number()?;
    if parts.sign()? != sign || second.length > 2 {
        return None;
    }
    let third = parts.number()?;
    if first.length == 4 {
        let date = RawDate::new(first, second.value, third.value)?;
        return (third.length <= 2).then_some(Reading::Clear(date, None));
    }
    // Two spaces are little evidence, so then the year must be a full one.
    if first.length > 2 || sign == ' ' && third.length != 4 {
        return None;
    }
    let day_first = RawDate::new(third, second.value, first.value);
    let month_first = RawDate::new(third, first.value, second.value);
    Some(match (day_first, month_first) {
        (Some(day_first), Some(month_first)) => {
            // Dots are only used where the day comes first.
            if sign == '.' || day_first == month_first {
                Reading::Clear(day_first, None)
            } else {
                Reading::Ambiguous(day_first, month_first)
            }
        }
        (Some(date), None) => Reading::Clear(date, Some(Order::DayFirst)),
        (None, Some(date)) => Reading::Clear(date, Some(Order::MonthFirst)),
        (None, None) => return None,
    })
}

/// 15 APR 2032, 15th of April 2032, 15 APR/AVR 32
fn day_and_name(parts: &mut Parts<'_>) -> Option<Reading> {
    let day = parts.number()?;
    parts.joints();
    let month = parts.month()?;
    parts.joints();
    // Many passports have it in two languages.
    if let Some(same) = parts.month() {
        if same != month {
            return None;
        }
        parts.joints();
    }
    let year = parts.number()?;
    let date = RawDate::new(year, month, day.value)?;
    (day.length <= 2).then_some(Reading::Clear(date, None))
}

/// April 15, 2032
fn name_and_day(parts: &mut Parts<'_>) -> Option<Reading> {
    let month = parts.month()?;
    parts.joints();
    let day = parts.number()?;
    parts.joints();
    let year = parts.number()?;
    let date = RawDate::new(year, month, day.value)?;
    (day.length <= 2 && year.length == 4).then_some(Reading::Clear(date, None))
}

#[cfg(test)]
mod tests;
