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
use zeroize::Zeroize;

use super::model::{ItemId, ItemMeta};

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
                .collect::<String>()
        })
        .filter(|t| !t.is_empty())
}

fn item_tokens(item: &ItemMeta) -> BTreeSet<String> {
    let mut out: BTreeSet<String> = tokenize(&item.name).collect();
    if let Some(ocr) = &item.ocr_text {
        out.extend(tokenize(ocr));
    }
    for page in &item.pages {
        out.extend(page.text.iter().flat_map(|text| tokenize(text)));
    }
    if let Some(doc) = &item.document {
        out.extend(tokenize(&doc.doc_type));
        // Not the number: lists and the index only know it masked.
        out.extend(doc.holder.iter().flat_map(|holder| tokenize(holder)));
    }
    out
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
