//! Recovery key: 256 random bits shown to the user once as a 24-word BIP39
//! phrase (English wordlist, 8-bit checksum).
//!
//! The 256-bit entropy is uniformly random, so it is used directly as the
//! key-encryption key for the recovery slot; no KDF stretching is needed.

use bip39::{Language, Mnemonic};
use zeroize::{Zeroize, Zeroizing};

use crate::aead::{random_array, SecretKey, KEY_LEN};
use crate::error::{CoreError, Result};

/// Number of words in a recovery phrase.
pub const RECOVERY_WORDS: usize = 24;

/// A 24-word recovery phrase. Zeroized on drop; `Debug` is redacted.
pub struct RecoveryPhrase(Mnemonic);

impl RecoveryPhrase {
    pub(crate) fn generate() -> Result<Self> {
        let mut entropy = random_array::<KEY_LEN>();
        let mnemonic = Mnemonic::from_entropy_in(Language::English, &entropy);
        entropy.zeroize();
        mnemonic
            .map(Self)
            .map_err(|_| CoreError::InvalidRecoveryPhrase)
    }

    /// Parses a phrase typed by the user. Case and extra whitespace are
    /// ignored. Fails with [`CoreError::InvalidRecoveryPhrase`] unless it is
    /// exactly 24 words from the English list with a valid checksum.
    pub fn parse(phrase: &str) -> Result<Self> {
        // Large enough not to grow, which would leave copies behind.
        let mut normalized = Zeroizing::new(String::with_capacity(2 * phrase.len()));
        for word in phrase.split_whitespace() {
            if !normalized.is_empty() {
                normalized.push(' ');
            }
            normalized.extend(word.chars().flat_map(char::to_lowercase));
        }
        let mnemonic = Mnemonic::parse_in_normalized(Language::English, &normalized)
            .map_err(|_| CoreError::InvalidRecoveryPhrase)?;
        if mnemonic.word_count() != RECOVERY_WORDS {
            return Err(CoreError::InvalidRecoveryPhrase);
        }
        Ok(Self(mnemonic))
    }

    /// Which of the typed words are not on the English list, counted from 0.
    /// Only positions, so that the result says nothing about the words.
    /// Splits and ignores case like [`RecoveryPhrase::parse`].
    pub fn unknown_words(phrase: &str) -> Vec<usize> {
        phrase
            .split_whitespace()
            .enumerate()
            .filter(|(_, typed)| {
                let mut word = Zeroizing::new(String::with_capacity(2 * typed.len()));
                word.extend(typed.chars().flat_map(char::to_lowercase));
                Language::English.find_word(&word).is_none()
            })
            .map(|(i, _)| i)
            .collect()
    }

    /// Another copy, also zeroized on drop.
    pub(crate) fn duplicate(&self) -> Self {
        Self(self.0.clone())
    }

    /// The phrase as space-separated words, for showing to the user once.
    pub fn to_words(&self) -> Zeroizing<String> {
        let mut out = Zeroizing::new(String::new());
        for (i, word) in self.0.words().enumerate() {
            if i > 0 {
                out.push(' ');
            }
            out.push_str(word);
        }
        out
    }

    /// The key-encryption key for the recovery slot.
    pub(crate) fn kek(&self) -> Result<SecretKey> {
        let (mut entropy, len) = self.0.to_entropy_array();
        let result = if len == KEY_LEN {
            let mut key = [0u8; KEY_LEN];
            key.copy_from_slice(&entropy[..KEY_LEN]);
            let secret = SecretKey::from_bytes(key);
            key.zeroize();
            Ok(secret)
        } else {
            Err(CoreError::InvalidRecoveryPhrase)
        };
        entropy.zeroize();
        result
    }
}

impl core::fmt::Debug for RecoveryPhrase {
    fn fmt(&self, f: &mut core::fmt::Formatter<'_>) -> core::fmt::Result {
        f.write_str("RecoveryPhrase([REDACTED])")
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn generates_24_words_that_parse_back() {
        let phrase = RecoveryPhrase::generate().expect("generate");
        let words = phrase.to_words();
        assert_eq!(words.split(' ').count(), RECOVERY_WORDS);
        let parsed = RecoveryPhrase::parse(&words).expect("parse");
        assert_eq!(
            parsed.kek().expect("kek").as_bytes(),
            phrase.kek().expect("kek").as_bytes()
        );
    }

    #[test]
    fn parse_ignores_case_and_whitespace() {
        let phrase = RecoveryPhrase::generate().expect("generate");
        let messy = format!(
            "  {}\n",
            phrase.to_words().to_uppercase().replace(' ', "  \t")
        );
        let parsed = RecoveryPhrase::parse(&messy).expect("parse");
        assert_eq!(parsed.to_words().as_str(), phrase.to_words().as_str());
    }

    #[test]
    fn rejects_bad_checksum_unknown_word_and_wrong_length() {
        let words = RecoveryPhrase::generate().expect("generate").to_words();
        let list: Vec<&str> = words.split(' ').collect();

        // Swapping two different words almost always breaks the checksum;
        // pick a pair that differs and verify.
        let mut swapped = list.clone();
        let j = (1..list.len())
            .find(|&j| list[j] != list[0])
            .expect("distinct word");
        swapped.swap(0, j);
        let swapped = swapped.join(" ");
        if let Ok(p) = RecoveryPhrase::parse(&swapped) {
            // Rare valid checksum: it must still be a different key.
            let original = RecoveryPhrase::parse(&words).expect("parse");
            assert_ne!(
                p.kek().expect("kek").as_bytes(),
                original.kek().expect("kek").as_bytes()
            );
        }

        let mut unknown = list.clone();
        unknown[5] = "notaword";
        assert_eq!(
            RecoveryPhrase::parse(&unknown.join(" ")).unwrap_err(),
            CoreError::InvalidRecoveryPhrase
        );
        assert_eq!(
            RecoveryPhrase::parse(&list[..23].join(" ")).unwrap_err(),
            CoreError::InvalidRecoveryPhrase
        );
        assert_eq!(
            RecoveryPhrase::parse("").unwrap_err(),
            CoreError::InvalidRecoveryPhrase
        );
    }

    #[test]
    fn rejects_valid_12_word_phrase() {
        let twelve = Mnemonic::from_entropy_in(Language::English, &[7u8; 16]).expect("mnemonic");
        assert_eq!(
            RecoveryPhrase::parse(&twelve.to_string()).unwrap_err(),
            CoreError::InvalidRecoveryPhrase
        );
    }

    #[test]
    fn unknown_words_gives_every_position() {
        let words = RecoveryPhrase::generate().expect("generate").to_words();
        assert!(RecoveryPhrase::unknown_words(&words).is_empty());
        assert!(RecoveryPhrase::unknown_words(&words.to_uppercase()).is_empty());
        assert!(RecoveryPhrase::unknown_words("").is_empty());

        let mut list: Vec<&str> = words.split(' ').collect();
        list[0] = "abandonn";
        list[7] = "zoo.";
        list[23] = "\u{130}ce";
        assert_eq!(RecoveryPhrase::unknown_words(&list.join(" \n")), [0, 7, 23]);
        // Any number of words.
        assert_eq!(RecoveryPhrase::unknown_words("abandon nope zoo"), [1]);
    }

    #[test]
    fn debug_is_redacted() {
        let phrase = RecoveryPhrase::generate().expect("generate");
        assert_eq!(format!("{phrase:?}"), "RecoveryPhrase([REDACTED])");
    }
}
