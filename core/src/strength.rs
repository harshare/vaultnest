//! Strength checks for a new PIN, passphrase or unlock pattern.
//!
//! Passphrases are scored with `zxcvbn`, which estimates how many guesses an
//! attacker who knows common passwords, words, names, dates and keyboard
//! patterns would need. A PIN has too few combinations for that scale to
//! mean much, so it gets a length rule and a check for obvious patterns. So
//! does an unlock pattern, which has even fewer.
//!
//! A pattern reaches the vault as an ordinary passphrase of the form
//! `pattern5:bfgmlqr`: the prefix, then the dots of a 5x5 grid in drawing
//! order, lettered `a` to `y` from the top left, row by row. The prefix keeps
//! it distinct from a passphrase of the same letters.
//!
//! Until December 2026 the grid had 3x3 dots, and a pattern had the form
//! `pattern:1652840` with dots numbered 0 to 8. Vaults may still have one,
//! but no new ones are accepted. Neither form may change, or vaults with a
//! pattern could no longer be opened that way.
//!
//! This is advice at creation time, not a security boundary: `zxcvbn` keeps
//! its own temporary copies of the input, which are freed but not zeroized.

/// Fewest digits accepted in a PIN.
pub const MIN_PIN_LEN: usize = 6;
/// Fewest characters accepted in a passphrase.
pub const MIN_PASSPHRASE_LEN: usize = 8;

/// Fewest dots accepted in an unlock pattern.
pub const MIN_PATTERN_DOTS: usize = 6;

const PATTERN_PREFIX: &str = "pattern5:";
/// Dots along one side of the grid.
const PATTERN_SIDE: i8 = 5;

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
    match zxcvbn::zxcvbn(passphrase, &["vault", "vaultberry", "vaultnest"]).score() {
        zxcvbn::Score::Four => Strength::Strong,
        zxcvbn::Score::Three => Strength::Good,
        _ => Strength::Weak,
    }
}

/// Rates a new unlock pattern in the form described in the module docs. A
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
        // There are millions of just 6 dots, but people draw
        // only a small part of them.
        Strength::Fair
    }
}

/// Row and column of a dot, or `None` if it is not on the grid.
fn place(dot: u8) -> Option<(i8, i8)> {
    let at = i8::try_from(dot.checked_sub(b'a')?).ok()?;
    (at < PATTERN_SIDE * PATTERN_SIDE).then_some((at / PATTERN_SIDE, at % PATTERN_SIDE))
}

/// Every dot is on the grid, used once, and no line jumps over an unused dot.
fn is_drawable(dots: &[u8]) -> bool {
    dots.iter().enumerate().all(|(i, &dot)| {
        let used = &dots[..i];
        place(dot).is_some()
            && !used.contains(&dot)
            && used.last().is_none_or(|&from| {
                (b'a'..=b'y').all(|d| !is_between(d, from, dot) || used.contains(&d))
            })
    })
}

/// Whether the straight line between two dots passes over `dot`.
fn is_between(dot: u8, from: u8, to: u8) -> bool {
    let (Some(dot), Some(from), Some(to)) = (place(dot), place(from), place(to)) else {
        return false;
    };
    let (a, b) = (
        (dot.0 - from.0, dot.1 - from.1),
        (to.0 - dot.0, to.1 - dot.1),
    );
    // The two halves point the same way, and neither is empty.
    a.0 * b.1 == a.1 * b.0 && a.0 * b.0 + a.1 * b.1 > 0
}

/// Fewest strokes in a pattern that is not a simple shape. A stroke goes on
/// until the line turns, so V, L, Z, N and U have at most three.
const MIN_STROKES: usize = 4;

/// Way a stroke goes: down or up (1 or -1), then right or left.
type Way = (i8, i8);

const UP: Way = (-1, 0);
const DOWN: Way = (1, 0);
const LEFT: Way = (0, -1);
const RIGHT: Way = (0, 1);
const UP_LEFT: Way = (-1, -1);
const UP_RIGHT: Way = (-1, 1);
const DOWN_LEFT: Way = (1, -1);
const DOWN_RIGHT: Way = (1, 1);

/// The strokes of figures people draw most, at any size. Any part of one with
/// [`MIN_STROKES`] or more is caught, also rotated, mirrored or backwards.
const COMMON_SHAPES: &[&[Way]] = &[
    // Square, spiral, and the letters P, G and O.
    &[
        RIGHT, DOWN, LEFT, UP, RIGHT, DOWN, LEFT, UP, RIGHT, DOWN, LEFT, UP,
    ],
    // Snake and the letter S.
    &[
        RIGHT, DOWN, LEFT, DOWN, RIGHT, DOWN, LEFT, DOWN, RIGHT, DOWN, LEFT, DOWN,
    ],
    // Diamond.
    &[
        DOWN_RIGHT, DOWN_LEFT, UP_LEFT, UP_RIGHT, DOWN_RIGHT, DOWN_LEFT,
    ],
    // M and W.
    &[UP, DOWN_RIGHT, UP_RIGHT, DOWN],
    // R.
    &[UP, RIGHT, DOWN, LEFT, DOWN_RIGHT],
];

fn is_common_shape(dots: &[u8]) -> bool {
    let mut strokes = zeroize::Zeroizing::new(Vec::with_capacity(dots.len()));
    for pair in dots.windows(2) {
        let (Some(from), Some(to)) = (place(pair[0]), place(pair[1])) else {
            continue;
        };
        let way = ((to.0 - from.0).signum(), (to.1 - from.1).signum());
        if strokes.last() != Some(&way) {
            strokes.push(way);
        }
    }
    strokes.len() < MIN_STROKES
        || COMMON_SHAPES.iter().any(|shape| {
            shape.windows(strokes.len()).any(|part| {
                (0..8).any(|symmetry| {
                    let turned = || part.iter().map(move |&way| transform(way, symmetry));
                    // Drawn backwards, each way is also the opposite one, but
                    // that is one of the symmetries.
                    turned().eq(strokes.iter().copied())
                        || turned().rev().eq(strokes.iter().copied())
                })
            })
        })
}

/// Applies one of the 8 rotations and reflections of the grid.
fn transform((mut down, mut right): Way, symmetry: u8) -> Way {
    if symmetry & 1 != 0 {
        down = -down;
    }
    if symmetry & 2 != 0 {
        right = -right;
    }
    if symmetry & 4 != 0 {
        (down, right) = (right, down);
    }
    (down, right)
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
            "vaultberry",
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
            "pattern5:",
            "pattern5:bfgml",   // five dots
            "bfgmlqr",          // no prefix
            "pattern5:bfgmlqz", // not on the grid
            "pattern5:bfgmlqb", // a dot twice
            "pattern5:cagmlqr", // jumps over b
            "pattern5:eagmlqr", // jumps over b, c and d
            "pattern5:yagmlqr", // jumps along the diagonal
            "pattern5:bfg lqr",
            "Pattern5:bfgmlqr",
            "pattern:1652840", // the old 3x3 form is not for new patterns
        ] {
            assert_eq!(check_pattern(bad), Strength::TooShort);
        }
        assert_eq!(check_pattern("pattern5:bfgmlqr"), Strength::Fair);
        // Passing over dots is fine once they are used.
        assert_eq!(check_pattern("pattern5:dcbaejimr"), Strength::Fair);
    }

    #[test]
    fn common_pattern_shapes_are_weak_at_any_size_and_in_every_direction() {
        for weak in [
            "abcdef",                    // rows, as in reading
            "abcdeimquvwxy",             // Z
            "abcgklm",                   // small Z
            "yxwvuqmiedcba",             // Z backwards
            "afkpuvwxytoje",             // U
            "ghimqrs",                   // small Z in the middle
            "upkfagmsytoje",             // N
            "upkfagmiejoty",             // M
            "afkpuqmsytoje",             // W
            "edcbafklmnotyxwvu",         // S
            "abcdejihgfklmnotsrqpuvwxy", // snake
            "abcdejotyxwvupkfghinsrqlm", // spiral
            "abchmlk",                   // hook
            "ghinsrql",                  // small square
            "cimqkg",                    // diamond
            "upkfabchml",                // P
            "upkfabchmlr",               // R
        ] {
            assert_eq!(
                check_pattern(&format!("pattern5:{weak}")),
                Strength::Weak,
                "{weak}"
            );
        }
        for fair in ["bfgmlqr", "gcimhnrqk", "snhglmiw"] {
            assert_eq!(
                check_pattern(&format!("pattern5:{fair}")),
                Strength::Fair,
                "{fair}"
            );
        }
    }

    /// Counts 4-dot patterns with `is_drawable` against a count that marks
    /// the dots each line passes over in another way.
    #[test]
    fn drawable_patterns_match_an_independent_count() {
        fn count(dots: &mut Vec<u8>, length: usize, allowed: &dyn Fn(&[u8]) -> bool) -> usize {
            if dots.len() == length {
                return 1;
            }
            let mut total = 0;
            for dot in b'a'..=b'y' {
                dots.push(dot);
                if allowed(dots) {
                    total += count(dots, length, allowed);
                }
                dots.pop();
            }
            total
        }
        /// Walks from the second last dot to the last in the smallest steps
        /// that stay on the grid.
        fn walk(dots: &[u8]) -> bool {
            let (&to, used) = dots.split_last().expect("not empty");
            if used.contains(&to) {
                return false;
            }
            let Some(&from) = used.last() else {
                return true;
            };
            let (from, to) = (i32::from(from - b'a'), i32::from(to - b'a'));
            let (rows, columns) = (to / 5 - from / 5, to % 5 - from % 5);
            let steps = (1..=4)
                .rev()
                .find(|n| rows % n == 0 && columns % n == 0)
                .expect("1 divides both");
            (1..steps).all(|i| {
                let at = from + (rows * 5 + columns) / steps * i;
                used.iter().any(|&d| i32::from(d - b'a') == at)
            })
        }
        let mine = count(&mut Vec::new(), 4, &is_drawable);
        assert_eq!(mine, count(&mut Vec::new(), 4, &walk));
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
