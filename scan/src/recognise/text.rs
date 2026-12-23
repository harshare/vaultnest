//! Comparing recognised text with words that are known.

use std::ops::Range;

use unicode_normalization::char::{decompose_canonical, is_combining_mark};
use zeroize::Zeroizing;

/// A character in lower case and without accents.
pub(super) fn plain(c: char) -> impl Iterator<Item = char> {
    let mut out = ['\0'; 4];
    let mut length = 0;
    let mut push = |c: char| {
        if length < out.len() {
            out[length] = c;
            length += 1;
        }
    };
    decompose_canonical(c, |c| {
        for c in c.to_lowercase().filter(|c| !is_combining_mark(*c)) {
            match c {
                'ł' => push('l'),
                'ø' => push('o'),
                'đ' | 'ð' => push('d'),
                'ħ' => push('h'),
                'ŧ' => push('t'),
                'ı' => push('i'),
                'ß' => ['s', 's'].into_iter().for_each(&mut push),
                'æ' => ['a', 'e'].into_iter().for_each(&mut push),
                'œ' => ['o', 'e'].into_iter().for_each(&mut push),
                'þ' => ['t', 'h'].into_iter().for_each(&mut push),
                c => push(c),
            }
        }
    });
    out.into_iter().take(length)
}

/// Phrases this long are found inside other words too, because text
/// recognition often leaves out spaces.
const DISTINCTIVE: usize = 9;

/// Text in which phrases can be found whatever its case, accents, signs and
/// spaces.
pub(super) struct Searchable {
    /// Only letters and digits.
    chars: Zeroizing<Vec<char>>,
    /// Which character of the text each one comes from.
    origin: Vec<usize>,
    /// Whether a word, or a number, starts there.
    starts: Vec<bool>,
}

impl Searchable {
    pub(super) fn new(text: &[char]) -> Self {
        let mut out = Self {
            chars: Zeroizing::new(Vec::with_capacity(text.len() * 2)),
            origin: Vec::with_capacity(text.len() * 2),
            starts: Vec::with_capacity(text.len() * 2),
        };
        let mut last: Option<char> = None;
        for (i, c) in text.iter().enumerate() {
            if is_combining_mark(*c) {
                continue;
            }
            if !c.is_alphanumeric() {
                last = None;
                continue;
            }
            let start = last.is_none_or(|l| l.is_numeric() != c.is_numeric());
            for (j, c) in plain(*c).enumerate() {
                out.chars.push(c);
                out.origin.push(i);
                out.starts.push(start && j == 0);
            }
            last = Some(*c);
        }
        out
    }

    /// Where `phrase` is in the text, every time. It must be written in lower
    /// case, without accents and signs.
    pub(super) fn find(&self, phrase: &str) -> Vec<Range<usize>> {
        let wanted: Vec<char> = phrase.chars().filter(|c| *c != ' ').collect();
        let anywhere = wanted.len() >= DISTINCTIVE;
        let border = |i: usize| anywhere || self.starts.get(i).copied().unwrap_or(true);
        self.chars
            .windows(wanted.len())
            .enumerate()
            .filter(|(i, window)| *window == wanted && border(*i) && border(i + wanted.len()))
            .map(|(i, _)| self.origin[i]..self.origin[i + wanted.len() - 1] + 1)
            .collect()
    }

    pub(super) fn has(&self, phrase: &str) -> bool {
        !self.find(phrase).is_empty()
    }

    /// Only the letters and digits.
    pub(super) fn letters(&self) -> &[char] {
        &self.chars
    }
}

/// A name with capitals only at the start of its words, unless it already has
/// small letters.
pub(super) fn capitalized(name: &str) -> String {
    if name.chars().any(char::is_lowercase) {
        return name.to_string();
    }
    let mut start = true;
    let mut out = String::with_capacity(name.len() + 8);
    for c in name.chars() {
        if start {
            out.push(c);
        } else {
            out.extend(c.to_lowercase());
        }
        start = !c.is_alphanumeric();
    }
    out
}

#[cfg(test)]
mod tests {
    use super::*;

    fn searchable(text: &str) -> Searchable {
        Searchable::new(&text.chars().collect::<Vec<_>>())
    }

    #[test]
    fn phrases_are_found_whatever_case_accents_and_spaces() {
        let text = searchable("Date of Expiry / Date d'expiration: 15");
        assert_eq!(text.find("date of expiry"), vec![0..14; 1]);
        assert_eq!(text.find("date d expiration"), vec![17..34; 1]);
        assert!(searchable("Dateofexpiry15APR2032").has("date of expiry"));
        assert!(searchable("DÉLIVRÉ LE").has("delivre le"));
        assert!(searchable("Führerschein").has("fuhrerschein"));
        assert_eq!(searchable("Straße Łódź").letters().len(), 11);
    }

    #[test]
    fn short_phrases_must_be_whole_words() {
        assert!(searchable("VISA").has("visa"));
        assert!(!searchable("Visage, advisable").has("visa"));
        assert!(searchable("Exp15/04/2032").has("exp"));
        assert!(searchable("4b.01.01.2030").has("4b"));
        assert!(!searchable("14b").has("4b"));
    }

    #[test]
    fn names_get_capitals_where_they_belong() {
        assert_eq!(capitalized("MÜLLER-ŁUKASZ"), "Müller-Łukasz");
        assert_eq!(capitalized("ANNA MARIA O'NEIL"), "Anna Maria O'Neil");
        assert_eq!(capitalized("Zoë van Dam"), "Zoë van Dam");
    }
}
