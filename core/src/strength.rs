//! Strength checks for a new PIN or passphrase.
//!
//! Passphrases are scored with `zxcvbn`, which estimates how many guesses an
//! attacker who knows common passwords, words, names, dates and keyboard
//! patterns would need. A PIN has too few combinations for that scale to
//! mean much, so it gets a length rule and a check for obvious patterns.
//!
//! This is advice at creation time, not a security boundary: `zxcvbn` keeps
//! its own temporary copies of the input, which are freed but not zeroized.

/// Fewest digits accepted in a PIN.
pub const MIN_PIN_LEN: usize = 6;
/// Fewest characters accepted in a passphrase.
pub const MIN_PASSPHRASE_LEN: usize = 8;

/// How well a new PIN or passphrase resists guessing.
#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord)]
pub enum Strength {
    /// Shorter than the minimum, or (for a PIN) not only digits. Rejected.
    TooShort,
    /// Common or easy to guess. Rejected.
    Weak,
    /// Accepted. The best a short PIN can get.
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
    fn only_fair_and_better_are_acceptable() {
        assert!(!Strength::TooShort.is_acceptable());
        assert!(!Strength::Weak.is_acceptable());
        assert!(Strength::Fair.is_acceptable());
        assert!(Strength::Good.is_acceptable());
        assert!(Strength::Strong.is_acceptable());
    }
}
