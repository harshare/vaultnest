//! In-memory full-text index over item names and OCR text.
//!
//! Built from the decrypted metadata records by the first search after an
//! unlock, and wiped when the vault is locked. Nothing about it is ever written to disk, so the
//! index itself never needs to be encrypted, and searching never decrypts
//! file content.
//!
//! Tokens are maximal runs of letters and digits, lower-cased and without
//! accents, because people leave them out and text recognition misses some. A query
//! matches an item when every query token is a prefix of some token of that
//! item ("pass 2031" finds "Passport_2031.pdf").

use std::collections::{BTreeMap, BTreeSet};

use unicode_normalization::char::is_combining_mark;
use unicode_normalization::UnicodeNormalization;
use zeroize::{Zeroize, Zeroizing};

use super::model::{ItemId, ItemMeta, MASKED_TAIL};

#[derive(Default)]
pub(crate) struct SearchIndex {
    tokens: BTreeMap<String, BTreeSet<ItemId>>,
}

pub(crate) fn tokenize(text: &str) -> impl Iterator<Item = String> + '_ {
    text.split(|c: char| !c.is_alphanumeric() && !is_combining_mark(c))
        .map(|t| {
            t.nfd()
                .filter(|c| !is_combining_mark(*c))
                .flat_map(char::to_lowercase)
                .flat_map(plain)
                .collect::<String>()
        })
        .filter(|t| !t.is_empty())
}

/// Letters that people type without their stroke or as two letters, but that
/// Unicode doesn't take apart. The same as in `scan/src/recognise/text.rs`.
fn plain(c: char) -> impl Iterator<Item = char> {
    let (first, second) = match c {
        'ł' => ('l', None),
        'ø' => ('o', None),
        'đ' | 'ð' => ('d', None),
        'ħ' => ('h', None),
        'ŧ' => ('t', None),
        'ı' => ('i', None),
        'ß' => ('s', Some('s')),
        'æ' => ('a', Some('e')),
        'œ' => ('o', Some('e')),
        'þ' => ('t', Some('h')),
        c => (c, None),
    };
    std::iter::once(first).chain(second)
}

fn item_tokens(item: &ItemMeta) -> BTreeSet<String> {
    let mut out: BTreeSet<String> = tokenize(&item.name).collect();
    let document = item.document.as_ref();
    let number = document.and_then(|d| d.number.as_deref());
    let pages = item.pages.iter().filter_map(|page| page.text.as_ref());
    for text in item.ocr_text.iter().chain(pages) {
        let text = without_number(text, number);
        out.extend(tokenize(&text));
    }
    if let Some(doc) = document {
        out.extend(tokenize(&doc.doc_type));
        let texts = [&doc.holder, &doc.nationality, &doc.masked_number];
        out.extend(texts.into_iter().flatten().flat_map(|text| tokenize(text)));
    }
    out
}

/// The text of a page without the document's number, of which the index only
/// knows the last 4 characters.
///
/// It is found with any signs in between, and with letters and digits mixed up
/// that look alike. Machine-readable lines are left out completely: they hold
/// the number too, and nothing that anyone would search for.
fn without_number(text: &str, number: Option<&str>) -> Zeroizing<String> {
    let mut out = Zeroizing::new(String::with_capacity(text.len()));
    let is_machine_readable = |word: &str| word.contains(['<', '«']);
    for word in text.split_inclusive(char::is_whitespace) {
        if is_machine_readable(word) {
            out.push(' ');
        } else {
            out.push_str(word);
        }
    }
    let number: Zeroizing<Vec<char>> = Zeroizing::new(
        number
            .unwrap_or_default()
            .chars()
            .filter_map(look)
            .collect(),
    );
    if number.is_empty() {
        return out;
    }
    let mut chars: Zeroizing<Vec<char>> = Zeroizing::new(out.chars().collect());
    let looks: Vec<(usize, char)> = chars
        .iter()
        .enumerate()
        .filter_map(|(i, c)| Some((i, look(*c)?)))
        .collect();
    let looks = Zeroizing::new(looks);
    let is_edge = |i: Option<usize>| {
        let c = i.and_then(|i| chars.get(i));
        c.is_none_or(|c| !c.is_alphanumeric())
    };
    let mut hidden = Vec::new();
    for window in looks.windows(number.len()) {
        if !window.iter().map(|(_, c)| c).eq(number.iter()) {
            continue;
        }
        let (first, last) = (window[0].0, window[window.len() - 1].0);
        // Something as short as "12" is only the number if it stands alone.
        let is_long = number.len() > MASKED_TAIL;
        if is_long || is_edge(first.checked_sub(1)) && is_edge(Some(last + 1)) {
            hidden.push(first..=last);
        }
    }
    for i in hidden.into_iter().flatten() {
        chars[i] = ' ';
    }
    out.zeroize();
    out.extend(chars.iter());
    out
}

/// What a letter or digit looks like to text recognition. `None` for signs.
fn look(c: char) -> Option<char> {
    let c = c.nfd().next()?.to_lowercase().flat_map(plain).next()?;
    c.is_alphanumeric().then_some(match c {
        'o' | 'q' => '0',
        'i' | 'l' => '1',
        'z' => '2',
        's' => '5',
        'g' => '6',
        'b' => '8',
        c => c,
    })
}

impl SearchIndex {
    pub(crate) fn new<'a>(items: impl Iterator<Item = &'a ItemMeta>) -> Self {
        let mut index = Self::default();
        for item in items {
            index.insert(item);
        }
        index
    }

    pub(crate) fn insert(&mut self, item: &ItemMeta) {
        for token in item_tokens(item) {
            self.tokens.entry(token).or_default().insert(item.id);
        }
    }

    pub(crate) fn remove(&mut self, item: &ItemMeta) {
        for mut token in item_tokens(item) {
            if let Some(ids) = self.tokens.get_mut(&token) {
                ids.remove(&item.id);
                if ids.is_empty() {
                    if let Some((mut key, _)) = self.tokens.remove_entry(&token) {
                        key.zeroize();
                    }
                }
            }
            token.zeroize();
        }
    }

    /// Items matching every token of `query` by prefix. An empty query
    /// matches nothing.
    pub(crate) fn search(&self, query: &str) -> BTreeSet<ItemId> {
        let mut result: Option<BTreeSet<ItemId>> = None;
        for mut term in tokenize(query) {
            let mut matches = BTreeSet::new();
            for (token, ids) in self.tokens.range(term.clone()..) {
                if !token.starts_with(term.as_str()) {
                    break;
                }
                matches.extend(ids.iter().copied());
            }
            term.zeroize();
            result = Some(match result {
                None => matches,
                Some(previous) => previous.intersection(&matches).copied().collect(),
            });
        }
        result.unwrap_or_default()
    }
}

impl Drop for SearchIndex {
    fn drop(&mut self) {
        for (mut token, _) in std::mem::take(&mut self.tokens) {
            token.zeroize();
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::store::model::{BlobId, ItemType};

    fn item(name: &str, ocr: Option<&str>) -> ItemMeta {
        ItemMeta {
            id: ItemId::random(),
            item_type: ItemType::Document,
            name: name.into(),
            album: None,
            created_at: 0,
            size: 0,
            content_blob: BlobId::random(),
            thumbnail_blob: None,
            thumbnail_size: None,
            document: None,
            ocr_text: ocr.map(Into::into),
            pages: Vec::new(),
        }
    }

    #[test]
    fn tokens_are_lower_case_without_accents_or_signs() {
        let t: Vec<String> = tokenize("IMG_2041.jpg — Café Ünïcode").collect();
        assert_eq!(t, ["img", "2041", "jpg", "cafe", "unicode"]);
    }

    #[test]
    fn prefix_and_all_terms_must_match() {
        let mut index = SearchIndex::default();
        let passport = item("Passport_2031.pdf", Some("REPUBLIC OF EXAMPLE"));
        let photo = item("beach.jpg", None);
        index.insert(&passport);
        index.insert(&photo);

        assert_eq!(index.search("pass"), BTreeSet::from([passport.id]));
        assert_eq!(index.search("PASS 2031"), BTreeSet::from([passport.id]));
        assert_eq!(index.search("republic"), BTreeSet::from([passport.id]));
        assert!(index.search("pass beach").is_empty());
        assert_eq!(index.search("jpg"), BTreeSet::from([photo.id]));
        assert!(index.search("").is_empty());
        assert!(index.search("  ..  ").is_empty());
    }

    #[test]
    fn finds_words_with_and_without_accents() {
        let mut index = SearchIndex::default();
        let letter = item("letter", Some("Jürgen Müßig, 34000 Montpellier"));
        index.insert(&letter);
        // Typed as one character or as a letter and an accent.
        for query in ["Müßig", "mußig", "JURGEN", "Ju\u{308}rgen"] {
            assert_eq!(index.search(query), BTreeSet::from([letter.id]), "{query}");
        }
        index.remove(&letter);
        assert!(index.tokens.is_empty());
    }

    #[test]
    fn letters_with_strokes_and_double_letters_are_found_either_way() {
        let mut index = SearchIndex::default();
        let text = "Łukasz Bjørn Đorđe Strauß Ægir Œuvre Þóra Guðrún Ħal IŞIK ışık";
        let page = item("page", Some(text));
        index.insert(&page);
        for query in [
            "lukasz", "ŁUKASZ", "łuk", "bjorn", "Bjørn", "dorde", "strauss", "STRAUẞ", "strauß",
            "aegir", "ægir", "oeuvre", "thora", "gudrun", "hal", "isik",
        ] {
            assert_eq!(index.search(query), BTreeSet::from([page.id]), "{query}");
        }
        index.remove(&page);
        assert!(index.tokens.is_empty());
    }

    #[test]
    fn numbers_are_taken_out_however_they_are_written() {
        let hidden = |text: &str, number: &str| {
            let text = without_number(text, Some(number));
            text.split_whitespace().collect::<Vec<_>>().join(" ")
        };
        assert_eq!(hidden("No. AB 12-34.56 C!", "ab123456c"), "No. !");
        assert_eq!(hidden("No. AB123456C", "AB 12 34 56 C"), "No.");
        // Misread, or corrected by the user.
        assert_eq!(hidden("A8I2345GC end", "AB123456C"), "end");
        assert_eq!(hidden("É1234567", "E1234567"), "");
        // Twice, and with something stuck to it.
        assert_eq!(hidden("X4471882 x4471882UTO", "X4471882"), "UTO");
        assert_eq!(hidden("X4471883", "X4471882"), "X4471883");
        // Short ones only if they stand alone.
        assert_eq!(hidden("12 of 2012, 12", "12"), "of 2012,");
        assert_eq!(hidden("a b", " - "), "a b");
        assert_eq!(hidden("a<b «c d", ""), "d");
    }

    #[test]
    fn remove_drops_item_and_empty_tokens() {
        let mut index = SearchIndex::default();
        let a = item("tax return", None);
        let b = item("tax receipt", None);
        index.insert(&a);
        index.insert(&b);
        index.remove(&a);
        assert_eq!(index.search("tax"), BTreeSet::from([b.id]));
        assert!(index.search("return").is_empty());
        assert!(!index.tokens.contains_key("return"));
    }
}
