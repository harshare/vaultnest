//! Finds the fields of a document by the labels printed next to them.

use zeroize::Zeroizing;

use super::dates::{self, DateField, Day, FoundDate, Order, RawDate, Reading};
use super::layout::{Distance, Layout, Span};
use super::mrz::Mrz;
use super::text::capitalized;
use super::{DateQuestion, DocumentKind};

const BIRTH: &[&str] = &[
    "date of birth",
    "birth date",
    "birthdate",
    "dob",
    "born",
    "geburtsdatum",
    "geburtstag",
    "geboren am",
    "date de naissance",
    "ne le",
    "nee le",
    "fecha de nacimiento",
    "data di nascita",
    "nato il",
    "nata il",
    "geboortedatum",
    "data de nascimento",
];

const ISSUE: &[&str] = &[
    "date of issue",
    "issue date",
    "issued on",
    "issued",
    "iss",
    "valid from",
    "start date",
    "effective date",
    "effective from",
    "date of purchase",
    "purchase date",
    "purchased on",
    "invoice date",
    "order date",
    "ausstellungsdatum",
    "ausgestellt am",
    "gultig ab",
    "gultig von",
    "kaufdatum",
    "rechnungsdatum",
    "date de delivrance",
    "delivre le",
    "delivree le",
    "date d emission",
    "valable du",
    "date d achat",
    "date de facture",
    "fecha de expedicion",
    "fecha de emision",
    "valido desde",
    "fecha de compra",
    "data di rilascio",
    "rilasciato il",
    "rilasciata il",
    "valido dal",
    "datum van afgifte",
    "afgegeven op",
    "geldig vanaf",
    "data de emissao",
];

const EXPIRY: &[&str] = &[
    "date of expiry",
    "date of expiration",
    "expiry date",
    "expiration date",
    "expires on",
    "expires",
    "expiry",
    "exp",
    "valid until",
    "valid to",
    "valid till",
    "valid thru",
    "good thru",
    "end date",
    "renewal date",
    "warranty until",
    "gultig bis",
    "ablaufdatum",
    "garantie bis",
    "date d expiration",
    "date d expiry",
    "valable jusqu au",
    "expire le",
    "fecha de caducidad",
    "fecha de vencimiento",
    "fecha de validez",
    "valido hasta",
    "caduca",
    "vencimiento",
    "data di scadenza",
    "scadenza",
    "valido fino al",
    "geldig tot",
    "vervaldatum",
    "data de validade",
    "valido ate",
];

/// Dates that aren't any of the three. Without these, a label close by would
/// claim them.
const UNRELATED: &[&str] = &[
    "first registration",
    "date of registration",
    "date of printing",
    "printed on",
    "printed",
    "date of test",
    "due date",
    "payment due",
    "delivery date",
    "holder since",
    "member since",
    "erstzulassung",
];

/// What can be between the two dates of a period.
const UP_TO: &[&str] = &[
    "-", "–", "—", "to", "until", "till", "through", "bis", "au", "al", "a", "tot", "ate",
];

const SURNAME: &[&str] = &[
    "surname",
    "last name",
    "family name",
    "nachname",
    "familienname",
    "nom de famille",
    "nom",
    "apellidos",
    "cognome",
    "achternaam",
    "apelido",
    "apelidos",
];

const GIVEN_NAMES: &[&str] = &[
    "given names",
    "given name",
    "first names",
    "first name",
    "forenames",
    "forename",
    "vornamen",
    "vorname",
    "prenoms",
    "prenom",
    "nombres",
    "nombre",
    "nome",
    "voornamen",
    "voornaam",
];

const WHOLE_NAME: &[&str] = &[
    "full name",
    "name of holder",
    "holder s name",
    "card holder",
    "cardholder",
    "policyholder",
    "policy holder",
    "name of insured",
    "insured person",
    "insured",
    "registered keeper",
    "versicherungsnehmer",
    "titulaire",
    "titular",
    "contraente",
    "holder",
    "name",
];

const NATIONALITY: &[&str] = &[
    "nationality",
    "nationalite",
    "staatsangehorigkeit",
    "nacionalidad",
    "cittadinanza",
    "nationaliteit",
    "nacionalidade",
];

/// Labels of a document's number, best first.
fn number_labels(kind: DocumentKind) -> &'static [&'static str] {
    match kind {
        DocumentKind::Passport => &[
            "passport no",
            "passport number",
            "passport nr",
            "reisepass nr",
            "pass nr",
            "passeport no",
            "passeport n",
            "pasaporte no",
            "pasaporte n",
            "passaporto n",
            "paspoortnummer",
        ],
        DocumentKind::NationalId => &[
            "identity card number",
            "identity card no",
            "id number",
            "id no",
            "card number",
            "card no",
            "ausweisnummer",
            "personalnummer",
            "dni",
        ],
        DocumentKind::DrivingLicence => &[
            "driving licence number",
            "driver number",
            "licence number",
            "license number",
            "licence no",
            "license no",
            "dl no",
            "dln",
            "dl",
        ],
        DocumentKind::ResidencePermit => &[
            "permit number",
            "permit no",
            "visa number",
            "visa no",
            "card number",
            "card no",
        ],
        DocumentKind::Insurance => &[
            "policy number",
            "policy no",
            "certificate number",
            "certificate no",
            "member number",
            "membership number",
            "member id",
            "versicherungsnummer",
            "versichertennummer",
            "versicherungsschein nr",
            "numero de police",
            "numero de poliza",
            "poliza n",
            "polizza n",
            "polisnummer",
        ],
        DocumentKind::Vehicle => &[
            "registration number",
            "registration mark",
            "registration no",
            "vehicle registration",
            "licence plate",
            "license plate",
            "kennzeichen",
            "numero d immatriculation",
            "matricula",
            "targa",
            "kenteken",
            "vehicle identification number",
            "vin",
        ],
        DocumentKind::Receipt => &[
            "serial number",
            "serial no",
            "warranty number",
            "warranty no",
            "invoice number",
            "invoice no",
            "receipt number",
            "receipt no",
            "order number",
            "order no",
            "rechnungsnummer",
            "rechnung nr",
            "facture n",
            "factura n",
            "fattura n",
            "factuurnummer",
        ],
        DocumentKind::Other => &[],
    }
}

/// For every kind, after its own.
const ANY_NUMBER: &[&str] = &[
    "document number",
    "document no",
    "document nr",
    "reference number",
    "dokumentennummer",
    "numero de document",
    "numero de documento",
    "documentnummer",
];

/// Labels that only say "number". They count at the start of a line, since
/// they could be about anything in the middle of one.
const NUMBER: &[&str] = &["no", "nr", "number", "nummer", "numero"];

/// The fields in order, for the three dates.
#[derive(Default)]
pub(super) struct Dates {
    pub(super) birth: Option<Day>,
    pub(super) issue: Option<Day>,
    pub(super) expiry: Option<Day>,
    pub(super) questions: Vec<DateQuestion>,
}

impl Dates {
    fn set(&mut self, field: DateField, day: Option<Day>) {
        match field {
            DateField::Birth => self.birth = day,
            DateField::Issue => self.issue = day,
            DateField::Expiry => self.expiry = day,
        }
    }
}

const FIELDS: [DateField; 3] = [DateField::Birth, DateField::Issue, DateField::Expiry];

struct Date {
    span: Span,
    reading: Reading,
}

/// The dates of a document. Where day and month could be either way round and
/// nothing on it tells, there is a question instead.
pub(super) fn dates(layout: &Layout, kind: DocumentKind, mrz: Option<&Mrz>, today: Day) -> Dates {
    let dates: Vec<Date> = (0..layout.lines.len())
        .flat_map(|line| {
            let found = dates::find(&layout.lines[line].chars).into_iter();
            found.map(move |FoundDate { range, reading }| Date {
                span: Span { line, chars: range },
                reading,
            })
        })
        .collect();
    let picked = pick(layout, kind, &dates);
    let order = order(layout, &dates, &picked, mrz, today);

    let mut out = Dates::default();
    for (field, reading) in FIELDS.into_iter().zip(picked) {
        let day = |raw: RawDate| raw.resolve(field, today);
        match (reading, order) {
            (None, _) => {}
            (Some(Reading::Clear(date, _)), _)
            | (Some(Reading::Ambiguous(date, _)), Some(Order::DayFirst))
            | (Some(Reading::Ambiguous(_, date)), Some(Order::MonthFirst)) => {
                out.set(field, day(date));
            }
            (Some(Reading::Ambiguous(day_first, month_first)), None) => {
                if let (Some(day_first), Some(month_first)) = (day(day_first), day(month_first)) {
                    out.questions.push(DateQuestion {
                        field,
                        day_first,
                        month_first,
                    });
                }
            }
        }
    }
    // Its check digits make it more reliable than anything else.
    if let Some(mrz) = mrz {
        for (field, day) in [
            (DateField::Birth, mrz.birth),
            (DateField::Expiry, mrz.expiry),
        ] {
            if day.is_some() {
                out.set(field, day);
                out.questions.retain(|q| q.field != field);
            }
        }
    }
    out
}

/// What the labels say about which date is which.
fn pick(layout: &Layout, kind: DocumentKind, dates: &[Date]) -> [Option<Reading>; 3] {
    let labels = date_labels(layout, kind);
    // A label with a date next to it has nothing to do with those below.
    let distance = |label: &Span, date: &Span| {
        let distance = layout.distance(label, date)?;
        let is_used = || {
            dates
                .iter()
                .any(|d| matches!(layout.distance(label, &d.span), Some(Distance::Right(_))))
        };
        (matches!(distance, Distance::Right(_)) || !is_used()).then_some(distance)
    };
    let mut closest: Vec<Option<(Distance, Option<DateField>)>> = dates
        .iter()
        .map(|date| {
            let found = labels.iter().filter_map(|(span, field)| {
                let to_label = distance(span, &date.span)?;
                // Not past another date.
                let is_first = dates.iter().all(|other| {
                    other.span == date.span
                        || layout
                            .distance(span, &other.span)
                            .is_none_or(|d| d >= to_label)
                        || matches!(to_label, Distance::Below(_))
                });
                is_first.then_some((to_label, *field))
            });
            found.min_by(|(a, _), (b, _)| a.partial_cmp(b).unwrap_or(std::cmp::Ordering::Equal))
        })
        .collect();

    // "From ... to ...": the second one is where it ends.
    for i in 1..dates.len() {
        let (first, second) = (&dates[i - 1].span, &dates[i].span);
        if first.line != second.line || closest[i].is_some() {
            continue;
        }
        let between = Span {
            line: first.line,
            chars: first.chars.end..second.chars.start,
        };
        let between: Zeroizing<String> =
            Zeroizing::new(layout.chars(&between).iter().collect::<String>());
        let is_period = UP_TO.contains(&between.trim().to_lowercase().as_str());
        let starts = closest[i - 1].map(|(_, field)| field);
        if is_period && matches!(starts, None | Some(Some(DateField::Issue))) {
            let near = closest[i - 1].map_or(Distance::Right(0.0), |(distance, _)| distance);
            closest[i - 1] = Some((near, Some(DateField::Issue)));
            closest[i] = Some((near, Some(DateField::Expiry)));
        }
    }

    FIELDS.map(|field| {
        let candidates = dates.iter().zip(&closest).filter_map(|(date, closest)| {
            let (distance, of) = (*closest)?;
            let page = layout.lines[date.span.line].page;
            (of == Some(field)).then_some((page, distance, date.reading))
        });
        candidates
            .min_by(|(page, near, _), (other_page, other_near, _)| {
                let by_distance = near.partial_cmp(other_near);
                page.cmp(other_page)
                    .then(by_distance.unwrap_or(std::cmp::Ordering::Equal))
            })
            .map(|(_, _, reading)| reading)
    })
}

/// Every label of a date. `None` stands for dates that aren't kept.
fn date_labels(layout: &Layout, kind: DocumentKind) -> Vec<(Span, Option<DateField>)> {
    let mut labels: Vec<(Span, Option<DateField>)> = Vec::new();
    let mut add = |phrases: &[&str], field| {
        for phrase in phrases {
            labels.extend(layout.find(phrase).map(|span| (span, field)));
        }
    };
    add(BIRTH, Some(DateField::Birth));
    add(ISSUE, Some(DateField::Issue));
    add(EXPIRY, Some(DateField::Expiry));
    add(UNRELATED, None);
    match kind {
        DocumentKind::DrivingLicence => {
            add(&["4a"], Some(DateField::Issue));
            add(&["4b"], Some(DateField::Expiry));
            let birth = layout.find("3").filter(|s| s.chars.start == 0);
            labels.extend(birth.map(|span| (span, Some(DateField::Birth))));
        }
        DocumentKind::Receipt => add(&["date", "datum", "fecha", "data"], Some(DateField::Issue)),
        _ => {}
    }
    // "Date" is part of "expiry date".
    let spans: Vec<Span> = labels.iter().map(|(span, _)| span.clone()).collect();
    labels.retain(|(span, _)| !spans.iter().any(|other| is_part_of(span, other)));
    labels
}

fn is_part_of(span: &Span, other: &Span) -> bool {
    span != other
        && span.line == other.line
        && other.chars.start <= span.chars.start
        && span.chars.end <= other.chars.end
}

/// How this document orders days and months, if anything on it shows that.
fn order(
    layout: &Layout,
    dates: &[Date],
    picked: &[Option<Reading>; 3],
    mrz: Option<&Mrz>,
    today: Day,
) -> Option<Order> {
    // It says so, next to a field.
    let printed = |phrases: [&str; 2]| {
        phrases
            .iter()
            .any(|p| layout.lines_with(p).next().is_some())
    };
    let evidence = [
        (printed(["dd mm yyyy", "dd mm yy"]), Order::DayFirst),
        (printed(["mm dd yyyy", "mm dd yy"]), Order::MonthFirst),
    ];
    let mut found: Vec<Order> = evidence
        .into_iter()
        .filter_map(|(is_there, order)| is_there.then_some(order))
        .collect();
    // Another date can only be read one way.
    found.extend(dates.iter().filter_map(|date| match date.reading {
        Reading::Clear(_, order) => order,
        Reading::Ambiguous(..) => None,
    }));

    let days = |order: Order| {
        let mut days = FIELDS.into_iter().zip(picked).map(|(field, reading)| {
            let raw = match (reading.as_ref()?, order) {
                (Reading::Clear(date, _), _)
                | (Reading::Ambiguous(date, _), Order::DayFirst)
                | (Reading::Ambiguous(_, date), Order::MonthFirst) => date,
            };
            raw.resolve(field, today)
        });
        [days.next(), days.next(), days.next()].map(Option::flatten)
    };
    // The machine-readable zone has the same dates.
    let same = |order| {
        let [birth, _, expiry] = days(order);
        let pairs = mrz.map(|m| [(m.birth, birth), (m.expiry, expiry)]);
        let mut pairs = pairs
            .into_iter()
            .flatten()
            .filter_map(|(a, b)| Some((a?, b?)))
            .peekable();
        pairs.peek().is_some() && pairs.all(|(a, b)| a == b)
    };
    // The other way round it would expire before it was issued, or belong to
    // someone who isn't born yet.
    let is_possible = |order| {
        let [birth, issue, expiry] = days(order);
        birth.is_none_or(|b| b <= today)
            && !matches!((issue, expiry), (Some(issue), Some(expiry)) if expiry < issue)
            && !matches!((birth, issue), (Some(birth), Some(issue)) if issue < birth)
    };
    for test in [&same as &dyn Fn(Order) -> bool, &is_possible] {
        match (test(Order::DayFirst), test(Order::MonthFirst)) {
            (true, false) => found.push(Order::DayFirst),
            (false, true) => found.push(Order::MonthFirst),
            _ => {}
        }
    }
    let first = *found.first()?;
    found.iter().all(|order| *order == first).then_some(first)
}

/// The document's number.
pub(super) fn number(layout: &Layout, kind: DocumentKind) -> Option<String> {
    let value = |text: &[char]| number_in(text);
    let labels = number_labels(kind).iter().chain(ANY_NUMBER);
    labels
        .flat_map(|label| layout.find(label))
        .chain(
            NUMBER
                .iter()
                .flat_map(|label| layout.find(label))
                .filter(|span| span.chars.start == 0),
        )
        .find_map(|label| value_of(layout, &label, value))
        .or_else(|| {
            let code = (kind == DocumentKind::DrivingLicence).then_some("5")?;
            numbered(layout, code, value)
        })
}

/// Fewer letters and digits than this are no document's number.
const SHORTEST: usize = 5;

/// The number that a text starts with. It can have spaces, as in
/// "AB 12 34 56 C".
fn number_in(text: &[char]) -> Option<String> {
    let start = text.iter().position(|c| c.is_alphanumeric())?;
    let text = &text[start..];
    if dates::find(text)
        .first()
        .is_some_and(|d| d.range.start == 0)
    {
        return None;
    }
    let is_letters = |word: &[char]| word.iter().all(|c| c.is_ascii_uppercase());
    let mut words: Vec<&[char]> = text
        .split(|c| c.is_whitespace())
        .filter(|word| !word.is_empty())
        .take_while(|word| {
            word.iter().any(char::is_ascii_digit) || word.len() <= 3 && is_letters(word)
        })
        .collect();
    // More likely the next field than part of the number, unless little is
    // left without it, as in "AB12 CDE".
    while let Some((last, rest)) = words.split_last() {
        let left: usize = rest.iter().map(|word| word.len()).sum();
        if !is_letters(last) || last.len() == 1 || left < SHORTEST {
            break;
        }
        words.pop();
    }
    let number = words.join(&' ');
    let end = number.iter().rposition(|c| c.is_alphanumeric())? + 1;
    let number = &number[..end];
    let count = |test: fn(&char) -> bool| number.iter().filter(|c| test(c)).count();
    let is_plausible = number
        .iter()
        .all(|c| c.is_ascii_alphanumeric() || " -/.".contains(*c))
        && (SHORTEST..=30).contains(&count(char::is_ascii_alphanumeric))
        && count(char::is_ascii_digit) >= 2;
    is_plausible.then(|| number.iter().collect())
}

/// Whose document it is.
pub(super) fn holder(layout: &Layout, kind: DocumentKind, mrz: Option<&Mrz>) -> Option<String> {
    if kind == DocumentKind::Receipt {
        return None;
    }
    let value = |text: &[char]| name_in(text);
    let find = |labels: &[&str]| {
        let mut labels = labels.iter().flat_map(|label| layout.find(label));
        labels.find_map(|label| name_of(layout, &label))
    };
    let code = |code| {
        let is_licence = kind == DocumentKind::DrivingLicence;
        is_licence.then(|| numbered(layout, code, value)).flatten()
    };
    let given = find(GIVEN_NAMES).or_else(|| code("2"));
    let surname = find(SURNAME).or_else(|| code("1"));
    let whole = || find(WHOLE_NAME);
    let printed = match (given, surname) {
        (Some(given), Some(surname)) => Some(join(&given, &surname)),
        // Where given names have their own label, "name" is the surname.
        (Some(given), None) => whole().map(|surname| join(&given, &surname)),
        (None, Some(surname)) => Some(surname),
        (None, None) => whole(),
    };
    let Some(mrz) = mrz else { return printed };
    let coded = join(&capitalized(&mrz.given_names), &capitalized(&mrz.surname));
    // It has no accents. The printed name does, if it is the same one.
    let is_same = printed
        .as_ref()
        .is_some_and(|name| skeleton(name) == skeleton(&coded));
    if is_same || coded.is_empty() {
        printed
    } else {
        Some(coded)
    }
}

/// The holder's nationality, as printed.
pub(super) fn nationality(layout: &Layout) -> Option<String> {
    let mut labels = NATIONALITY.iter().flat_map(|label| layout.find(label));
    labels.find_map(|label| value_of(layout, &label, name_in))
}

fn join(given: &str, surname: &str) -> String {
    format!("{given} {surname}").trim().to_string()
}

/// A name's letters without what differs between passports: "Müller" is
/// MULLER in some and MUELLER in others.
fn skeleton(name: &str) -> Zeroizing<String> {
    let chars: Zeroizing<Vec<char>> = Zeroizing::new(name.chars().collect());
    let words = super::text::Searchable::new(&chars);
    let letters: Zeroizing<String> = Zeroizing::new(words.letters().iter().collect());
    let shorter = letters.replace("ae", "a").replace("oe", "o");
    Zeroizing::new(shorter.replace("ue", "u"))
}

/// The name that a text starts with.
fn name_in(text: &[char]) -> Option<String> {
    let start = text.iter().position(|c| c.is_alphanumeric())?;
    let is_part = |c: &char| c.is_alphabetic() || " -'’.".contains(*c);
    let end = text[start..].iter().position(|c| !is_part(c));
    let end = end.map_or(text.len(), |end| start + end);
    // Not "Doe 12 High Street" or "Name / Nom".
    if text[end..].iter().any(|c| c.is_ascii_digit() || *c == '/') {
        return None;
    }
    let name = &text[start..end];
    let words = super::text::Searchable::new(name);
    let labels = [
        SURNAME,
        GIVEN_NAMES,
        WHOLE_NAME,
        NATIONALITY,
        BIRTH,
        ISSUE,
        EXPIRY,
        NUMBER,
    ];
    let is_label = labels
        .iter()
        .any(|labels| labels.iter().any(|l| words.has(l)))
        || ["sex", "address", "date", "place of birth", "authority"]
            .iter()
            .any(|l| words.has(l));
    let letters = words.letters().len();
    let name: Zeroizing<String> = Zeroizing::new(name.iter().collect());
    let name = name.trim().trim_end_matches(['-', '\'']);
    ((2..=60).contains(&letters) && !is_label).then(|| capitalized(name))
}

/// What a label is about: the first text near it that `read` accepts.
fn value_of(
    layout: &Layout,
    label: &Span,
    read: impl Fn(&[char]) -> Option<String>,
) -> Option<String> {
    let rest = std::iter::once(layout.after(label));
    rest.chain(layout.near(label))
        .find_map(|span| read(layout.chars(&span)))
}

/// The name that a label is about. In a table it may take two lines.
fn name_of(layout: &Layout, label: &Span) -> Option<String> {
    let rest = std::iter::once(layout.after(label));
    let mut spans = rest.chain(layout.near(label));
    let (span, name) = spans.find_map(|span| {
        let name = name_in(layout.chars(&span))?;
        Some((span, name))
    })?;
    let more = layout
        .continued(label, &span)
        .and_then(|next| name_in(layout.chars(&next)))
        // Two whole names, or a name and an address, are more likely.
        .filter(|more| !name.contains(' ') || !more.contains(' '));
    Some(match more {
        Some(more) => join(&name, &more),
        None => name,
    })
}

/// A numbered field of a driving licence, such as "5. DOE99901015AB9".
fn numbered(
    layout: &Layout,
    code: &str,
    read: impl Fn(&[char]) -> Option<String>,
) -> Option<String> {
    let mut labels = layout.find(code).filter(|span| span.chars.start == 0);
    labels.find_map(|label| {
        let rest = layout.after(&label);
        let is_code = matches!(layout.chars(&rest).first(), None | Some('.' | ' '));
        is_code.then(|| value_of(layout, &label, &read)).flatten()
    })
}
