//! Strength checks for a new PIN, passphrase or unlock pattern.
//!
//! Passphrases are scored with `zxcvbn`, which estimates how many guesses an
//! attacker who knows common passwords, words, names, dates and keyboard
//! patterns would need. A PIN has too few combinations for that scale to
//! mean much, so it gets a length rule and a check for obvious patterns. So
//! does an unlock pattern, which has even fewer.
//!
//! A pattern reaches the vault as an ordinary passphrase of the form
//! `pattern:0124678`: the prefix, then the dots of a 3x3 grid in drawing
//! order, numbered 0 to 8 from the top left. The prefix keeps it distinct
//! from a PIN with the same digits. This form must not change, or vaults
//! with a pattern could no longer be opened that way.
//!
//! This is advice at creation time, not a security boundary: `zxcvbn` keeps
//! its own temporary copies of the input, which are freed but not zeroized.

/// Fewest digits accepted in a PIN.
pub const MIN_PIN_LEN: usize = 6;
/// Fewest characters accepted in a passphrase.
pub const MIN_PASSPHRASE_LEN: usize = 8;

/// Fewest dots accepted in an unlock pattern.
pub const MIN_PATTERN_DOTS: usize = 6;

const PATTERN_PREFIX: &str = "pattern:";

/// How well a new PIN or passphrase resists guessing.
#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord)]
pub enum Strength {
    /// Shorter than the minimum, or (for a PIN) not only digits. Rejected.
    TooShort,
    /// Common or easy to guess. Rejected.
    Weak,
    /// Accepted. The best a short PIN or a pattern can get.
    Fair,
    /// Accepted: a long PIN or a good passphrase.
    Good,
    /// Accepted: very hard to guess even with the vault's files in hand.
    /// Only a passphrase can reach this.
    Strong,
}

impl Strength {
    /// Whether a vault may be created with it.
    pub fn is_acceptable(self) -> bool {
        self >= Self::Fair
    }
}

/// Common 6+ digit PINs that the pattern checks below do not catch.
const COMMON_PINS: &[&str] = &[
    "112233",
    "123321",
    "123654",
    "147258",
    "147852",
    "159357",
    "159753",
    "102030",
    "142536",
    "258456",
    "321654",
    "332211",
    "445566",
    "456123",
    "654123",
    "741852",
    "753159",
    "789456",
    "852456",
    "963852",
    "987321",
    "11223344",
    "12344321",
    "14725836",
    "147258369",
    "12341234",
    "19283746",
];

/// Rates a PIN.
pub fn check_pin(pin: &str) -> Strength {
    let digits = pin.as_bytes();
    if digits.len() < MIN_PIN_LEN || !digits.iter().all(u8::is_ascii_digit) {
        return Strength::TooShort;
    }
    if repeats_a_block(digits) || is_run(digits) || COMMON_PINS.contains(&pin) {
        return Strength::Weak;
    }
    let mut distinct = digits.to_vec();
    distinct.sort_unstable();
    distinct.dedup();
    let few_digits = distinct.len() < 3;
    zeroize::Zeroize::zeroize(&mut distinct);
    if few_digits {
        Strength::Weak
    } else if digits.len() < 8 {
        Strength::Fair
    } else {
        Strength::Good
    }
}

/// Rates a passphrase.
pub fn check_passphrase(passphrase: &str) -> Strength {
    if passphrase.chars().count() < MIN_PASSPHRASE_LEN {
        return Strength::TooShort;
    }
    match zxcvbn::zxcvbn(passphrase, &["vault", "vaultnest"]).score() {
        zxcvbn::Score::Four => Strength::Strong,
        zxcvbn::Score::Three => Strength::Good,
        _ => Strength::Weak,
    }
}

/// Rates an unlock pattern in the form described in the module docs. A
/// pattern that cannot be drawn (repeated or skipped dots) or is not in that
/// form counts as [`Strength::TooShort`].
pub fn check_pattern(pattern: &str) -> Strength {
    let Some(dots) = pattern.strip_prefix(PATTERN_PREFIX).map(str::as_bytes) else {
        return Strength::TooShort;
    };
    if dots.len() < MIN_PATTERN_DOTS || !is_drawable(dots) {
        return Strength::TooShort;
    }
    if is_common_shape(dots) {
        Strength::Weak
    } else {
        // There are only 380,336 patterns of 6 or more dots.
        Strength::Fair
    }
}

/// Every dot is on the grid, used once, and no line jumps over an unused dot.
fn is_drawable(dots: &[u8]) -> bool {
    let mut used = [false; 9];
    let mut previous: Option<usize> = None;
    for &dot in dots {
        let at = usize::from(dot.wrapping_sub(b'0'));
        if at > 8 || used[at] {
            return false;
        }
        if let Some(from) = previous {
            let rows = (from / 3).abs_diff(at / 3);
            let columns = (from % 3).abs_diff(at % 3);
            if rows % 2 == 0 && columns % 2 == 0 && !used[(from + at) / 2] {
                return false;
            }
        }
        used[at] = true;
        previous = Some(at);
    }
    true
}

/// Letters and simple figures people draw most: Z, S, U, N, M, O, P, G, a
/// snake and a spiral. Each is also caught rotated, mirrored or backwards.
const COMMON_SHAPES: &[&[u8]] = &[
    b"0124678",
    b"210345876",
    b"0367852",
    b"6304852",
    b"6304258",
    b"6301258",
    b"01258763",
    b"012587634",
    b"6301254",
    b"63012543",
    b"210367854",
    b"012543678",
    b"012543",
    b"036785",
    b"012587",
];

fn is_common_shape(dots: &[u8]) -> bool {
    COMMON_SHAPES
        .iter()
        .filter(|shape| shape.len() == dots.len())
        .any(|shape| {
            (0..8).any(|symmetry| {
                let turned = || shape.iter().map(move |&dot| transform(dot, symmetry));
                turned().eq(dots.iter().copied()) || turned().rev().eq(dots.iter().copied())
            })
        })
}

/// One of the 8 rotations and reflections of the grid.
fn transform(dot: u8, symmetry: u8) -> u8 {
    let (mut row, mut column) = ((dot - b'0') / 3, (dot - b'0') % 3);
    if symmetry & 1 != 0 {
        row = 2 - row;
    }
    if symmetry & 2 != 0 {
        column = 2 - column;
    }
    if symmetry & 4 != 0 {
        (row, column) = (column, row);
    }
    b'0' + row * 3 + column
}

/// `000000`, `121212`, `123123`: one block of up to half the length, repeated.
fn repeats_a_block(digits: &[u8]) -> bool {
    (1..=digits.len() / 2)
        .any(|n| digits.len() % n == 0 && digits.chunks(n).all(|block| block == &digits[..n]))
}

/// `123456`, `987654`, `890123`: every step up by one, or every step down.
fn is_run(digits: &[u8]) -> bool {
    let step = |by: u8| {
        digits
            .windows(2)
            .all(|w| (w[0] - b'0' + by) % 10 == w[1] - b'0')
    };
    step(1) || step(9)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn pin_needs_six_digits() {
        for pin in ["", "12345", "83920", "83920a", "839 201", "８３９２０１"] {
            assert_eq!(check_pin(pin), Strength::TooShort);
        }
    }

    #[test]
    fn obvious_pins_are_weak() {
        for pin in [
            "000000", "111111", "121212", "123123", "123456", "654321", "890123", "210987",
            "112233", "147258", "12345678", "12341234", "100000", "112112",
        ] {
            assert_eq!(check_pin(pin), Strength::Weak);
        }
    }

    #[test]
    fn other_pins_pass_but_are_never_strong() {
        assert_eq!(check_pin("839201"), Strength::Fair);
        assert_eq!(check_pin("83920174"), Strength::Good);
        assert_eq!(check_pin("839201746352847362"), Strength::Good);
    }

    #[test]
    fn passphrases() {
        assert_eq!(check_passphrase("short"), Strength::TooShort);
        for weak in [
            "password",
            "password123",
            "qwertyuiop",
            "aaaaaaaaaaaa",
            "vaultnest",
        ] {
            assert_eq!(check_passphrase(weak), Strength::Weak);
        }
        assert_eq!(
            check_passphrase("correct horse battery staple violin"),
            Strength::Strong
        );
        // Longer than zxcvbn looks at.
        assert!(check_passphrase(&"kd8#mQ2x".repeat(40)) >= Strength::TooShort);
    }

    #[test]
    fn patterns_must_be_long_enough_and_drawable() {
        for bad in [
            "",
            "pattern:",
            "pattern:01258",
            "0124678",
            "pattern:0124679",
            "pattern:01246780",
            "pattern:0246135",
            "pattern:012 4678",
            "Pattern:0413675",
        ] {
            assert_eq!(check_pattern(bad), Strength::TooShort);
        }
        // Passing over a dot is fine once that dot is used.
        assert_eq!(check_pattern("pattern:1024678"), Strength::Fair);
    }

    #[test]
    fn common_pattern_shapes_are_weak_in_every_direction() {
        for weak in [
            "0124678",   // Z
            "8764210",   // Z backwards
            "0367852",   // U
            "2587630",   // U backwards
            "0125876",   // U on its side
            "6304852",   // N
            "210345876", // S
            "012587634", // spiral
            "678543012", // snake, upside down
        ] {
            assert_eq!(check_pattern(&format!("pattern:{weak}")), Strength::Weak);
        }
        assert_eq!(check_pattern("pattern:1652840"), Strength::Fair);
    }

    /// Counts what `is_drawable` allows against the known number of patterns.
    #[test]
    fn number_of_drawable_patterns_is_as_documented() {
        fn count(dots: &mut Vec<u8>) -> usize {
            let mut total = usize::from(dots.len() >= MIN_PATTERN_DOTS);
            for dot in b'0'..=b'8' {
                dots.push(dot);
                if is_drawable(dots) {
                    total += count(dots);
                }
                dots.pop();
            }
            total
        }
        assert_eq!(count(&mut Vec::new()), 380_336);
    }

    #[test]
    fn only_fair_and_better_are_acceptable() {
        assert!(!Strength::TooShort.is_acceptable());
        assert!(!Strength::Weak.is_acceptable());
        assert!(Strength::Fair.is_acceptable());
        assert!(Strength::Good.is_acceptable());
        assert!(Strength::Strong.is_acceptable());
    }
}
