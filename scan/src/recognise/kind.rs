//! What kind of document it is.

use super::layout::Layout;
use super::mrz::Mrz;

/// Kinds of documents.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum DocumentKind {
    /// A passport.
    Passport,
    /// A national identity card.
    NationalId,
    /// A driving licence.
    DrivingLicence,
    /// A residence permit or visa.
    ResidencePermit,
    /// An insurance policy or card.
    Insurance,
    /// A document about a vehicle, such as its registration.
    Vehicle,
    /// A warranty, receipt or invoice.
    Receipt,
    /// None of these.
    Other,
}

impl DocumentKind {
    /// All of them.
    pub const ALL: [Self; 8] = [
        Self::Passport,
        Self::NationalId,
        Self::DrivingLicence,
        Self::ResidencePermit,
        Self::Insurance,
        Self::Vehicle,
        Self::Receipt,
        Self::Other,
    ];

    /// How it is stored in the vault. Must be the same as in
    /// `app/lib/src/features/documents/document_type.dart`, and never change.
    pub fn stored(self) -> &'static str {
        match self {
            Self::Passport => "passport",
            Self::NationalId => "national id",
            Self::DrivingLicence => "driving licence",
            Self::ResidencePermit => "residence permit visa",
            Self::Insurance => "insurance",
            Self::Vehicle => "vehicle",
            Self::Receipt => "warranty receipt",
            Self::Other => "other",
        }
    }

    /// The opposite of [`Self::stored`].
    pub fn from_stored(stored: &str) -> Option<Self> {
        Self::ALL.into_iter().find(|kind| kind.stored() == stored)
    }

    /// For people. Also the same as in `document_type.dart`.
    pub fn label(self) -> &'static str {
        match self {
            Self::Passport => "Passport",
            Self::NationalId => "National ID",
            Self::DrivingLicence => "Driving licence",
            Self::ResidencePermit => "Residence permit or visa",
            Self::Insurance => "Insurance",
            Self::Vehicle => "Vehicle document",
            Self::Receipt => "Warranty or receipt",
            Self::Other => "Other",
        }
    }
}

/// Decides what kind of document it is.
///
/// [`Rules`] is the only one so far. A model that runs on the phone can take
/// its place: implement this and hand it to [`super::recognise`].
pub trait Classifier {
    /// The kind of document, or `None` if it can't tell.
    fn classify(&self, document: &Layout, mrz: Option<&Mrz>) -> Option<DocumentKind>;
}

/// Goes by the machine-readable zone, words that are typical for each kind,
/// how large they are printed, and the numbered fields of driving licences.
#[derive(Debug, Clone, Copy, Default)]
pub struct Rules;

/// Less than this is too little to go by.
const ENOUGH: u32 = 3;

impl Classifier for Rules {
    fn classify(&self, document: &Layout, mrz: Option<&Mrz>) -> Option<DocumentKind> {
        let score = |kind| score(document, kind);
        match mrz.map(|m| m.kind) {
            // Some residence permits have the letters of an ID card.
            Some(DocumentKind::NationalId)
                if score(DocumentKind::ResidencePermit) > score(DocumentKind::NationalId) =>
            {
                return Some(DocumentKind::ResidencePermit)
            }
            Some(kind) => return Some(kind),
            None => {}
        }
        let mut scores = DocumentKind::ALL.map(|kind| (score(kind), kind));
        scores.sort_by_key(|(score, _)| std::cmp::Reverse(*score));
        let [(best, kind), (second, _), ..] = scores;
        (best >= ENOUGH && best > second).then_some(kind)
    }
}

/// How much speaks for a kind. A phrase counts once, and double if it is
/// printed large.
fn score(document: &Layout, kind: DocumentKind) -> u32 {
    let words: u32 = phrases(kind)
        .iter()
        .flat_map(|(weight, phrases)| phrases.iter().map(move |phrase| (weight, *phrase)))
        .map(|(weight, phrase)| {
            let mut found = document.lines_with(phrase).peekable();
            match (found.peek().is_some(), found.any(|line| line.is_large)) {
                (false, _) => 0,
                (true, false) => *weight,
                (true, true) => weight * 2,
            }
        })
        .sum();
    // Licences in Europe number their fields, whatever the language.
    let numbered = kind == DocumentKind::DrivingLicence
        && ["4a", "4b"]
            .iter()
            .all(|code| document.lines_with(code).next().is_some());
    words + if numbered { 4 } else { 0 }
}

/// Typical phrases, and how much each speaks for the kind.
fn phrases(kind: DocumentKind) -> &'static [(u32, &'static [&'static str])] {
    match kind {
        DocumentKind::Passport => &[
            (
                3,
                &[
                    "passport",
                    "reisepass",
                    "passeport",
                    "pasaporte",
                    "passaporto",
                    "paspoort",
                    "passaporte",
                ],
            ),
            (1, &["place of birth", "authority", "type p"]),
        ],
        DocumentKind::NationalId => &[
            (
                4,
                &[
                    "identity card",
                    "national id",
                    "national identity",
                    "identification card",
                    "personalausweis",
                    "carte nationale d identite",
                    "carte d identite",
                    "documento nacional de identidad",
                    "carta d identita",
                    "identiteitskaart",
                    "cartao de cidadao",
                    "unique identification authority",
                    "aadhaar",
                ],
            ),
            (1, &["place of birth", "nationality"]),
        ],
        DocumentKind::DrivingLicence => &[
            (
                5,
                &[
                    "driving licence",
                    "driving license",
                    "driver licence",
                    "driver license",
                    "drivers licence",
                    "drivers license",
                    "fuhrerschein",
                    "permis de conduire",
                    "permiso de conduccion",
                    "licencia de conducir",
                    "patente di guida",
                    "rijbewijs",
                    "carta de conducao",
                ],
            ),
            (1, &["class", "restrictions", "endorsements", "dvla"]),
        ],
        DocumentKind::ResidencePermit => &[
            (
                5,
                &[
                    "residence permit",
                    "resident permit",
                    "permanent resident",
                    "residence card",
                    "leave to remain",
                    "entry clearance",
                    "aufenthaltstitel",
                    "niederlassungserlaubnis",
                    "titre de sejour",
                    "permiso de residencia",
                    "permesso di soggiorno",
                    "verblijfstitel",
                    "autorizacao de residencia",
                    "titulo de residencia",
                ],
            ),
            // Alone it could be a payment card.
            (2, &["visa", "visum", "visado", "visto"]),
            (
                2,
                &[
                    "schengen",
                    "number of entries",
                    "duration of stay",
                    "type of permit",
                ],
            ),
        ],
        DocumentKind::Insurance => &[
            (
                3,
                &[
                    "insurance",
                    "versicherung",
                    "assurance",
                    "seguro",
                    "assicurazione",
                    "verzekering",
                    "certificate of motor insurance",
                ],
            ),
            (
                2,
                &[
                    "policy number",
                    "policy no",
                    "policyholder",
                    "policy holder",
                    "sum insured",
                    "insured",
                    "insurer",
                    "premium",
                    "period of cover",
                    "period of insurance",
                    "krankenkasse",
                    "mutuelle",
                    "poliza",
                    "polizza",
                ],
            ),
        ],
        DocumentKind::Vehicle => &[
            (
                5,
                &[
                    "vehicle registration",
                    "registration certificate",
                    "certificate of title",
                    "v5c",
                    "mot test",
                    "vehicle inspection",
                    "zulassungsbescheinigung",
                    "certificat d immatriculation",
                    "carte grise",
                    "permiso de circulacion",
                    "carta di circolazione",
                    "kentekenbewijs",
                    "certificado de matricula",
                ],
            ),
            (
                2,
                &[
                    "vehicle identification number",
                    "vin",
                    "chassis",
                    "engine number",
                    "engine no",
                    "registration mark",
                    "registered keeper",
                    "odometer",
                    "mileage",
                    "fahrzeug",
                ],
            ),
        ],
        DocumentKind::Receipt => &[
            (
                4,
                &[
                    "warranty",
                    "guarantee",
                    "receipt",
                    "invoice",
                    "garantie",
                    "quittung",
                    "kassenbon",
                    "rechnung",
                    "facture",
                    "ticket de caisse",
                    "factura",
                    "recibo",
                    "fattura",
                    "ricevuta",
                    "scontrino",
                    "garantia",
                    "garanzia",
                    "kassabon",
                    "fatura",
                ],
            ),
            (
                1,
                &[
                    "total",
                    "subtotal",
                    "vat",
                    "tax",
                    "mwst",
                    "tva",
                    "iva",
                    "amount due",
                    "change",
                    "cash",
                    "card",
                    "order number",
                    "serial number",
                    "date of purchase",
                    "purchase date",
                    "quantity",
                    "qty",
                ],
            ),
        ],
        DocumentKind::Other => &[],
    }
}
