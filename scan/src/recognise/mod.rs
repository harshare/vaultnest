//! Recognises documents by their text: what kind it is, whose, its number and
//! dates.
//!
//! It only looks at [`TextLine`]s, so it doesn't matter what read them.
//! Nothing here is certain except what check digits confirm, so the user is
//! shown what was found and can change it.

mod dates;
mod fields;
mod kind;
mod layout;
mod mrz;
mod sensitive;
mod text;

pub use dates::{DateField, Day};
pub use kind::{Classifier, DocumentKind, Rules};
pub use layout::Layout;
pub use mrz::Mrz;
pub use sensitive::{sensitive_areas, SensitiveArea, SensitiveKind};

use zeroize::{Zeroize, ZeroizeOnDrop};

use crate::TextLine;

/// What a document says. Zeroized on drop.
#[derive(Clone, PartialEq, Eq, Zeroize, ZeroizeOnDrop)]
pub struct Recognised {
    /// What it is. [`DocumentKind::Other`] if that isn't clear.
    #[zeroize(skip)]
    pub kind: DocumentKind,
    /// Whose it is.
    pub holder: Option<String>,
    /// Its number.
    pub number: Option<String>,
    /// The holder's nationality: a three-letter code if it comes from the
    /// machine-readable zone, else as printed.
    pub nationality: Option<String>,
    /// The holder's date of birth.
    pub birth: Option<Day>,
    /// When it was issued or starts to be valid.
    pub issue: Option<Day>,
    /// When it expires.
    pub expiry: Option<Day>,
    /// Dates that only the user can decide. Those fields are `None`.
    pub questions: Vec<DateQuestion>,
}

impl core::fmt::Debug for Recognised {
    fn fmt(&self, f: &mut core::fmt::Formatter<'_>) -> core::fmt::Result {
        f.write_str("Recognised([REDACTED])")
    }
}

/// A date such as 03/04/2032, which is in April or in March.
#[derive(Clone, PartialEq, Eq, Zeroize)]
pub struct DateQuestion {
    /// What it is about.
    pub field: DateField,
    /// The date if the day comes first.
    pub day_first: Day,
    /// The date if the month comes first.
    pub month_first: Day,
}

impl core::fmt::Debug for DateQuestion {
    fn fmt(&self, f: &mut core::fmt::Formatter<'_>) -> core::fmt::Result {
        f.write_str("DateQuestion([REDACTED])")
    }
}

/// Recognises a document by the text on its pages. If `chosen` says what it
/// is, `classifier` isn't asked. `today` tells which century a year of two
/// digits is in.
pub fn recognise(
    pages: &[Vec<TextLine>],
    chosen: Option<DocumentKind>,
    classifier: &dyn Classifier,
    today: Day,
) -> Recognised {
    let layout = Layout::new(pages);
    let mrz = pages.iter().find_map(|page| mrz::find(page, today));
    let mrz = mrz.as_ref();
    let kind = chosen
        .or_else(|| classifier.classify(&layout, mrz))
        .unwrap_or(DocumentKind::Other);
    let dates = fields::dates(&layout, kind, mrz, today);
    let number = mrz.and_then(|m| m.number.clone());
    let nationality = mrz.and_then(|m| m.nationality.clone());
    Recognised {
        kind,
        holder: fields::holder(&layout, kind, mrz),
        number: number.or_else(|| fields::number(&layout, kind)),
        nationality: nationality.or_else(|| fields::nationality(&layout)),
        birth: dates.birth,
        issue: dates.issue,
        expiry: dates.expiry,
        questions: dates.questions,
    }
}

#[cfg(test)]
mod tests;
