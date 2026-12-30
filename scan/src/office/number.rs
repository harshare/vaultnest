//! How Excel writes numbers and dates, as far as it matters for reading them.

const MONTHS: [&str; 12] = [
    "Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec",
];
const DAY: f64 = 86_400.0;
/// The last second of 9999, where Excel's dates end too.
const LAST_DATE: f64 = 2_958_466.0;

/// The part of a cell's number format that is followed here. Colours,
/// currencies and other text in it are left out.
#[derive(Debug, Clone, PartialEq)]
pub(super) enum Format {
    General,
    Fixed {
        decimals: usize,
        thousands: bool,
        percent: bool,
    },
    Date {
        date: bool,
        time: bool,
    },
    /// Hours that go on after 24.
    Elapsed,
}

impl Format {
    /// The formats that Excel only has a number for.
    pub(super) fn built_in(id: u32) -> Self {
        Self::parse(match id {
            1 => "0",
            2 => "0.00",
            3 | 37 | 38 => "#,##0",
            4 | 39 | 40 => "#,##0.00",
            9 => "0%",
            10 => "0.00%",
            14..=17 | 27..=31 | 36 | 50..=58 => "yyyy-mm-dd",
            18..=21 | 32..=35 | 45 | 47 => "h:mm",
            22 => "yyyy-mm-dd h:mm",
            46 => "[h]:mm:ss",
            _ => "General",
        })
    }

    pub(super) fn parse(code: &str) -> Self {
        // The first section is for positive numbers.
        let mut plain = String::new();
        let mut elapsed = false;
        let mut chars = code.chars();
        while let Some(c) = chars.next() {
            match c {
                ';' => break,
                '"' => while chars.next().is_some_and(|c| c != '"') {},
                // The next character is meant literally, or as a gap.
                '\\' | '_' | '*' => {
                    chars.next();
                }
                '[' => {
                    let inside: String = chars.by_ref().take_while(|c| *c != ']').collect();
                    let inside = inside.to_ascii_lowercase();
                    elapsed |= !inside.is_empty()
                        && ["h", "m", "s"]
                            .iter()
                            .any(|unit| inside.trim_matches(|c| unit.contains(c)).is_empty());
                }
                c => plain.push(c.to_ascii_lowercase()),
            }
        }
        if elapsed {
            return Self::Elapsed;
        }
        if plain.contains("general") {
            return Self::General;
        }
        let plain = plain.replace("am/pm", "").replace("a/p", "");
        let time = plain.contains(['h', 's']);
        // An `m` is a month, or minutes next to hours or seconds.
        let date = plain.contains(['y', 'd']) || (plain.contains('m') && !time);
        if date || time {
            return Self::Date { date, time };
        }
        // Scientific, fractions, or only text.
        if plain.contains(['e', '/', '@']) || !plain.contains(['0', '#']) {
            return Self::General;
        }
        let (whole, fraction) = plain.split_once('.').unwrap_or((&plain, ""));
        Self::Fixed {
            decimals: fraction.chars().filter(|c| "0#?".contains(*c)).count(),
            // At the end, a comma divides by a thousand instead.
            thousands: whole.trim_end_matches(',').contains(','),
            percent: plain.contains('%'),
        }
    }

    pub(super) fn write(&self, value: f64, from_1904: bool) -> String {
        match self {
            Self::Fixed {
                decimals,
                thousands,
                percent,
            } => {
                let value = if *percent { value * 100.0 } else { value };
                // More digits than a number has would be made up.
                let mut text = format!("{value:.*}", (*decimals).min(15));
                if *thousands {
                    text = with_commas(&text);
                }
                if *percent {
                    text.push('%');
                }
                text
            }
            Self::Date { date, time } => {
                let day = if from_1904 { value + 1462.0 } else { value };
                if (0.0..LAST_DATE).contains(&day) {
                    write_date(day, *date, *time)
                } else {
                    general(value)
                }
            }
            Self::Elapsed if (0.0..LAST_DATE).contains(&value) => {
                let seconds = (value * DAY).round() as u64;
                format!(
                    "{}:{:02}:{:02}",
                    seconds / 3600,
                    seconds / 60 % 60,
                    seconds % 60
                )
            }
            Self::Elapsed | Self::General => general(value),
        }
    }
}

/// With up to 15 digits, as Excel has them: 0.3, not 0.30000000000000004.
fn general(value: f64) -> String {
    if value == 0.0 || !value.is_finite() {
        return "0".to_string();
    }
    let digits = value.abs().log10().floor() as i32 + 1;
    if !(-8..=20).contains(&digits) {
        return format!("{value:E}");
    }
    let decimals = (15 - digits).max(0) as usize;
    let text = format!("{value:.decimals$}");
    if text.contains('.') {
        text.trim_end_matches('0').trim_end_matches('.').to_string()
    } else {
        text
    }
}

fn with_commas(number: &str) -> String {
    let (sign, number) = match number.strip_prefix('-') {
        Some(number) => ("-", number),
        None => ("", number),
    };
    let (whole, fraction) = match number.find('.') {
        Some(point) => number.split_at(point),
        None => (number, ""),
    };
    let mut text = sign.to_string();
    for (i, digit) in whole.chars().enumerate() {
        if i > 0 && (whole.len() - i).is_multiple_of(3) {
            text.push(',');
        }
        text.push(digit);
    }
    text + fraction
}

/// `day` counts from the last day of 1899. The month is a word, because the
/// order of day and month differs between countries.
fn write_date(day: f64, date: bool, time: bool) -> String {
    let seconds = (day * DAY).round() as i64;
    let (days, second) = (seconds.div_euclid(86_400), seconds.rem_euclid(86_400));
    // Excel thinks that 1900 had a 29th of February, which is day 60.
    let days = if days < 60 { days + 1 } else { days };
    let mut parts = Vec::new();
    if date {
        let (year, month, day) = civil(days - 25_569);
        parts.push(format!("{day} {} {year}", MONTHS[month - 1]));
    }
    if time {
        let mut text = format!("{:02}:{:02}", second / 3600, second / 60 % 60);
        if second % 60 != 0 {
            text += &format!(":{:02}", second % 60);
        }
        parts.push(text);
    }
    parts.join(" ")
}

/// Year, month and day of a number of days since 1970
/// (<https://howardhinnant.github.io/date_algorithms.html#civil_from_days>).
fn civil(days: i64) -> (i64, usize, i64) {
    let z = days + 719_468;
    let era = z.div_euclid(146_097);
    let doe = z.rem_euclid(146_097);
    let yoe = (doe - doe / 1460 + doe / 36_524 - doe / 146_096) / 365;
    let doy = doe - (365 * yoe + yoe / 4 - yoe / 100);
    let mp = (5 * doy + 2) / 153;
    let month = if mp < 10 { mp + 3 } else { mp - 9 };
    let year = yoe + era * 400 + i64::from(month <= 2);
    (year, month as usize, doy - (153 * mp + 2) / 5 + 1)
}
