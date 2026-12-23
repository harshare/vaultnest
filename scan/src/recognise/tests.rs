//! Whole documents. All of them are made up.

use super::*;

const TODAY: (i32, u32, u32) = (2026, 12, 22);

fn day(year: i32, month: u32, day: u32) -> Option<Day> {
    Some(Day::new(year, month, day).expect("day"))
}

/// A line that starts at `x` percent of the width. `size` is how tall it is.
fn line(x: u32, row: usize, size: f32, text: &str) -> TextLine {
    let (left, top) = (x as f32 / 100.0, row as f32 * 0.03);
    let right = left + text.chars().count() as f32 * 0.012 * size;
    let bottom = top + 0.02 * size;
    TextLine {
        text: text.into(),
        corners: [(left, top), (right, top), (right, bottom), (left, bottom)],
        row,
    }
}

/// A page of rows. Each row has texts and where they start.
fn page(rows: &[&[(u32, &str)]]) -> Vec<TextLine> {
    let rows = rows.iter().enumerate();
    rows.flat_map(|(row, texts)| texts.iter().map(move |(x, t)| line(*x, row, 1.0, t)))
        .collect()
}

fn read(pages: &[Vec<TextLine>], chosen: Option<DocumentKind>) -> Recognised {
    let today = Day::new(TODAY.0, TODAY.1, TODAY.2).expect("day");
    recognise(pages, chosen, &Rules, today)
}

fn read_page(rows: &[&[(u32, &str)]]) -> Recognised {
    read(&[page(rows)], None)
}

fn passport() -> Vec<Vec<(u32, &'static str)>> {
    vec![
        vec![(5, "UTOPIA"), (50, "PASSPORT / PASSEPORT")],
        vec![
            (30, "Type"),
            (45, "Code"),
            (60, "Passport No./No. du passeport"),
        ],
        vec![(30, "P"), (45, "UTO"), (60, "X4471882")],
        vec![(30, "Surname/Nom")],
        vec![(30, "MÜLLER-ŁUKASZ")],
        vec![(30, "Given names/Prénoms")],
        vec![(30, "ZOË FRANÇOIS")],
        vec![(30, "Nationality/Nationalité")],
        vec![(30, "UTOPIAN")],
        vec![(30, "Date of birth"), (60, "Place of birth")],
        vec![(30, "12 AUG/AOÛT 74"), (60, "ATLANTIS")],
        vec![(30, "Date of issue"), (60, "Authority")],
        vec![(30, "16 APR/AVR 22"), (60, "PASSPORT OFFICE")],
        vec![(30, "Date of expiry/Date d'expiration")],
        vec![(30, "15 APR/AVR 32")],
        vec![],
        vec![(5, "P<UTOMULLER<LUKASZ<<ZOE<FRANCOIS<<<<<<<<<<<<")],
        vec![(5, "X4471882<9UTO7408122F3204153<<<<<<<<<<<<<<08")],
    ]
}

fn rows<'a>(lines: &'a [Vec<(u32, &'a str)>]) -> Vec<&'a [(u32, &'a str)]> {
    lines.iter().map(Vec::as_slice).collect()
}

fn assert_passport(found: &Recognised, nationality: &str) {
    assert_eq!(found.kind, DocumentKind::Passport);
    assert_eq!(found.holder.as_deref(), Some("Zoë François Müller-Łukasz"));
    assert_eq!(found.number.as_deref(), Some("X4471882"));
    assert_eq!(found.nationality.as_deref(), Some(nationality));
    assert_eq!(found.birth, day(1974, 8, 12));
    assert_eq!(found.issue, day(2022, 4, 16));
    assert_eq!(found.expiry, day(2032, 4, 15));
    assert_eq!(found.questions, []);
}

#[test]
fn a_passport_with_and_without_its_machine_readable_zone() {
    let lines = passport();
    let found = read_page(&rows(&lines));
    assert_passport(&found, "UTO");
    assert_eq!(format!("{found:?}"), "Recognised([REDACTED])");

    let without = read_page(&rows(&lines[..16]));
    assert_passport(&without, "Utopian");
}

#[test]
fn the_machine_readable_zone_wins_over_misread_labels() {
    let mut lines = passport();
    lines[2][2].1 = "X44718B2";
    lines[10][0].1 = "12 AUG/AOÛT 71";
    lines[14][0].1 = "15 APR/AVR 82";
    lines[4][0].1 = "MUELLR";
    let found = read_page(&rows(&lines));
    assert_eq!(found.number.as_deref(), Some("X4471882"));
    assert_eq!(found.birth, day(1974, 8, 12));
    assert_eq!(found.expiry, day(2032, 4, 15));
    // Without accents, as it is in there.
    assert_eq!(found.holder.as_deref(), Some("Zoe Francois Muller Lukasz"));

    // A number that its check digit doesn't confirm is taken from the page.
    let mut lines = passport();
    lines[17][0].1 = "X4477882<9UTO7408122F3204153<<<<<<<<<<<<<<08";
    let found = read_page(&rows(&lines));
    assert_eq!(found.number.as_deref(), Some("X4471882"));
}

#[test]
fn an_id_card_with_two_sides() {
    let front = page(&[
        &[(5, "UTOPIA"), (40, "IDENTITY CARD")],
        &[(40, "Surname"), (70, "Card number")],
        &[(40, "ERIKSSON"), (70, "D23145890")],
        &[(40, "Given names")],
        &[(40, "ANNA MARIA")],
        &[(40, "Date of issue"), (70, "Date of expiry")],
        &[(40, "15/04/2022"), (70, "15/04/2032")],
    ]);
    let back = page(&[
        &[(5, "Address")],
        &[(5, "1 High Street")],
        &[],
        &[(5, "I<UTOD231458907<<<<<<<<<<<<<<<")],
        &[(5, "7408122F3204153UTO<<<<<<<<<<<2")],
        &[(5, "ERIKSSON<<ANNA<MARIA<<<<<<<<<<")],
    ]);
    for pages in [[front.clone(), back.clone()], [back, front.clone()]] {
        let found = read(&pages, None);
        assert_eq!(found.kind, DocumentKind::NationalId);
        assert_eq!(found.holder.as_deref(), Some("Anna Maria Eriksson"));
        assert_eq!(found.number.as_deref(), Some("D23145890"));
        assert_eq!(found.birth, day(1974, 8, 12));
        assert_eq!(found.issue, day(2022, 4, 15));
        assert_eq!(found.expiry, day(2032, 4, 15));
    }
    // Only the front.
    let found = read(&[front], None);
    assert_eq!(found.kind, DocumentKind::NationalId);
    assert_eq!((found.birth, found.expiry), (None, day(2032, 4, 15)));
    assert_eq!(found.number.as_deref(), Some("D23145890"));
}

#[test]
fn a_european_driving_licence_by_its_numbered_fields() {
    let rows: &[&[(u32, &str)]] = &[
        &[(5, "UTO"), (30, "FÜHRERSCHEIN")],
        &[(30, "1. DOE")],
        &[(30, "2. ALEX")],
        &[(30, "3. 01.02.1990 ATLANTIS")],
        &[(30, "4a. 03.04.2020"), (60, "4c. OFFICE")],
        &[(30, "4b. 02.04.2035")],
        &[(30, "5. B072RRE2I55")],
        &[(30, "9. AM/B/L")],
    ];
    // The second time without its title.
    for rows in [rows, &rows[1..]] {
        let found = read_page(rows);
        assert_eq!(found.kind, DocumentKind::DrivingLicence);
        assert_eq!(found.holder.as_deref(), Some("Alex Doe"));
        assert_eq!(found.number.as_deref(), Some("B072RRE2I55"));
        assert_eq!(found.birth, day(1990, 2, 1));
        assert_eq!(found.issue, day(2020, 4, 3));
        assert_eq!(found.expiry, day(2035, 4, 2));
    }
}

#[test]
fn an_american_licence_has_the_month_first() {
    let found = read_page(&[
        &[(5, "UTOPIA"), (30, "DRIVER LICENSE")],
        &[(30, "DL Y1234567")],
        &[(30, "EXP 08/09/2029")],
        &[(30, "LN DOE")],
        &[(30, "DOB 08/31/1977"), (60, "ISS 07/06/2024")],
    ]);
    assert_eq!(found.kind, DocumentKind::DrivingLicence);
    assert_eq!(found.number.as_deref(), Some("Y1234567"));
    // The date of birth shows the order, so there is nothing to ask.
    assert_eq!(found.birth, day(1977, 8, 31));
    assert_eq!(found.expiry, day(2029, 8, 9));
    assert_eq!(found.issue, day(2024, 7, 6));
    assert_eq!(found.questions, []);
}

#[test]
fn residence_permits_and_visas() {
    let found = read_page(&[
        &[(30, "RESIDENCE PERMIT")],
        &[(30, "Name")],
        &[(30, "DOE ALEX")],
        &[(30, "Valid until")],
        &[(30, "31.12.2028")],
        &[(30, "Type of permit")],
        &[(30, "WORK"), (60, "Permit number"), (80, "RP1234567")],
    ]);
    assert_eq!(found.kind, DocumentKind::ResidencePermit);
    assert_eq!(found.holder.as_deref(), Some("Doe Alex"));
    assert_eq!(found.number.as_deref(), Some("RP1234567"));
    assert_eq!(found.expiry, day(2028, 12, 31));

    // The machine-readable zone says ID card, the title knows better.
    let card = [
        "I<UTOD231458907<<<<<<<<<<<<<<<",
        "7408122F3204153UTO<<<<<<<<<<<2",
        "ERIKSSON<<ANNA<MARIA<<<<<<<<<<",
    ];
    let title: &[(u32, &str)] = &[(30, "AUFENTHALTSTITEL")];
    let found = read_page(&[title, &[(5, card[0])], &[(5, card[1])], &[(5, card[2])]]);
    assert_eq!(found.kind, DocumentKind::ResidencePermit);

    let found = read_page(&[
        &[(30, "UTOPIA VISA")],
        &[(5, "Valid from 01-02-26 until 30-01-27")],
        &[
            (5, "Number of entries MULT"),
            (50, "Passport number X4471882"),
        ],
    ]);
    assert_eq!(found.kind, DocumentKind::ResidencePermit);
    assert_eq!(
        (found.issue, found.expiry),
        (day(2026, 2, 1), day(2027, 1, 30))
    );
}

#[test]
fn insurance_with_a_period() {
    let found = read_page(&[
        &[(5, "Certificate of Motor Insurance")],
        &[(5, "Policy number:"), (40, "PN 123 456 789")],
        &[(5, "Policyholder:"), (40, "Alex Doe")],
        &[(5, "Vehicle:"), (40, "AB12 CDE")],
        &[(5, "Period of insurance: 14/03/2026 to 13/03/2027")],
        &[(5, "Your premium is due on the first of each month.")],
    ]);
    assert_eq!(found.kind, DocumentKind::Insurance);
    assert_eq!(found.number.as_deref(), Some("PN 123 456 789"));
    assert_eq!(found.holder.as_deref(), Some("Alex Doe"));
    assert_eq!(
        (found.issue, found.expiry),
        (day(2026, 3, 14), day(2027, 3, 13))
    );
}

#[test]
fn vehicle_documents() {
    let found = read_page(&[
        &[(5, "Vehicle registration certificate")],
        &[(5, "Registration number"), (50, "AB12 CDE")],
        &[(5, "Date of first registration"), (50, "05/06/2015")],
        &[(5, "Registered keeper")],
        &[(5, "ALEX DOE")],
        &[(5, "VIN"), (50, "WVWZZZ1JZXW000001")],
        &[(5, "Date of issue"), (50, "20/06/2015")],
    ]);
    assert_eq!(found.kind, DocumentKind::Vehicle);
    assert_eq!(found.holder.as_deref(), Some("Alex Doe"));
    assert_eq!((found.issue, found.expiry), (day(2015, 6, 20), None));
    assert_eq!(found.questions, []);
    assert_eq!(found.number.as_deref(), Some("AB12 CDE"));
}

#[test]
fn receipts_and_warranties() {
    let found = read_page(&[
        &[(30, "ELECTRO SHOP")],
        &[(30, "RECEIPT")],
        &[(5, "Date: 24/11/2026 14:32")],
        &[(5, "Kettle"), (60, "39.99")],
        &[(5, "VISA **** 1234"), (60, "39.99")],
        &[(5, "Total"), (60, "39.99")],
        &[(5, "Receipt no: 0045-88213")],
        &[(5, "Warranty until 24/11/2028")],
    ]);
    assert_eq!(found.kind, DocumentKind::Receipt);
    assert_eq!(found.number.as_deref(), Some("0045-88213"));
    assert_eq!(
        (found.issue, found.expiry),
        (day(2026, 11, 24), day(2028, 11, 24))
    );
    assert_eq!(found.holder, None);
}

#[test]
fn anything_else_is_other() {
    let found = read_page(&[&[(5, "Dear Alex,")], &[(5, "see you on 24/12/2026!")]]);
    assert_eq!(found.kind, DocumentKind::Other);
    assert_eq!((found.issue, found.expiry, found.birth), (None, None, None));
    assert_eq!((&found.holder, &found.number), (&None, &None));
    for pages in [vec![], vec![vec![]], vec![vec![], vec![]]] {
        assert_eq!(read(&pages, None).kind, DocumentKind::Other);
    }
    // As much for one kind as for another.
    let found = read_page(&[&[(5, "passport insurance")]]);
    assert_eq!(found.kind, DocumentKind::Other);
}

#[test]
fn a_heading_counts_for_more() {
    let mut lines = page(&[
        &[],
        &[],
        &[(5, "Bring your passport, or an insurance card.")],
        &[(5, "Some more text")],
        &[(5, "Some more text")],
    ]);
    assert_eq!(read(&[lines.clone()], None).kind, DocumentKind::Other);
    lines.insert(0, line(5, 0, 2.0, "Insurance"));
    assert_eq!(read(&[lines], None).kind, DocumentKind::Insurance);
}

#[test]
fn the_users_choice_and_other_classifiers_are_followed() {
    let lines = passport();
    let pages = [page(&rows(&lines))];
    let found = read(&pages, Some(DocumentKind::Other));
    assert_eq!(found.kind, DocumentKind::Other);
    assert_eq!(found.number.as_deref(), Some("X4471882"));

    /// Stands for a model.
    struct Model;
    impl Classifier for Model {
        fn classify(&self, _: &Layout, mrz: Option<&Mrz>) -> Option<DocumentKind> {
            mrz.map(|_| DocumentKind::Vehicle)
        }
    }
    let today = Day::new(TODAY.0, TODAY.1, TODAY.2).expect("day");
    let found = recognise(&pages, None, &Model, today);
    assert_eq!(found.kind, DocumentKind::Vehicle);
}

#[test]
fn kinds_can_be_stored() {
    for kind in DocumentKind::ALL {
        assert_eq!(DocumentKind::from_stored(kind.stored()), Some(kind));
        assert!(!kind.label().is_empty());
    }
    assert_eq!(DocumentKind::from_stored(""), None);
}

#[test]
fn unclear_dates_become_questions() {
    let insurance: &[(u32, &str)] = &[(5, "Insurance certificate")];
    let found = read_page(&[
        insurance,
        &[(5, "Start date"), (40, "01/02/2026")],
        &[(5, "Expiry date"), (40, "03/04/2027")],
    ]);
    assert_eq!((found.issue, found.expiry), (None, None));
    let question = |field, (y, m, d), (y2, m2, d2)| DateQuestion {
        field,
        day_first: Day::new(y, m, d).expect("day"),
        month_first: Day::new(y2, m2, d2).expect("day"),
    };
    assert_eq!(
        found.questions,
        [
            question(DateField::Issue, (2026, 2, 1), (2026, 1, 2)),
            question(DateField::Expiry, (2027, 4, 3), (2027, 3, 4)),
        ]
    );
    assert_eq!(
        format!("{:?}", found.questions[0]),
        "DateQuestion([REDACTED])"
    );

    // Anything on the document that shows the order answers them.
    let answers: [(&str, u32, u32); 6] = [
        ("Printed on 25/12/2025", 4, 3),
        ("Printed on 12/25/2025", 3, 4),
        ("(DD/MM/YYYY)", 4, 3),
        ("(MM/DD/YYYY)", 3, 4),
        ("Printed on 25.12.2025", 4, 3),
        // Says nothing.
        ("Printed on 25 DEC 2025", 0, 0),
    ];
    for (text, month, day_of_month) in answers {
        let found = read_page(&[
            insurance,
            &[(5, "Expiry date"), (40, "03/04/2027")],
            &[(5, text)],
        ]);
        if month == 0 {
            assert_eq!(found.questions.len(), 1, "{text}");
        } else {
            assert_eq!(found.expiry, day(2027, month, day_of_month), "{text}");
            assert_eq!(found.questions, []);
        }
    }
    // Unless it contradicts itself.
    let found = read_page(&[
        insurance,
        &[(5, "Expiry date"), (40, "03/04/2027")],
        &[(5, "25/12/2025"), (40, "12/25/2025")],
    ]);
    assert_eq!(found.questions.len(), 1);
}

#[test]
fn impossible_orders_are_not_asked_about() {
    // Month first, it would expire before it was issued.
    let found = read_page(&[
        &[(5, "Insurance")],
        &[(5, "Start date"), (40, "05/01/2027")],
        &[(5, "Expiry date"), (40, "02/03/2027")],
    ]);
    assert_eq!(
        (found.issue, found.expiry),
        (day(2027, 1, 5), day(2027, 3, 2))
    );
    // Day first, its holder isn't born yet.
    let found = read_page(&[
        &[(5, "Insurance")],
        &[(5, "Date of birth"), (40, "12/11/2026")],
        &[(5, "Expiry date"), (40, "03/04/2027")],
    ]);
    assert_eq!(found.birth, None, "both are in the past");
    let found = read_page(&[
        &[(5, "Insurance")],
        &[(5, "Date of birth"), (40, "05/12/2026")],
        &[(5, "Expiry date"), (40, "03/04/2027")],
    ]);
    assert_eq!(found.questions.len(), 2);
}

#[test]
fn the_machine_readable_zone_answers_too() {
    let mut lines = passport();
    lines[10][0].1 = "05/03/1974";
    lines[12][0].1 = "04/03/2022";
    lines[14][0].1 = "03/03/2032";
    lines[16][0].1 = "P<UTODOE<<ALEX<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<";
    lines[17][0].1 = "X4471882<9UTO7403057F3203031<<<<<<<<<<<<<<02";
    let found = read_page(&rows(&lines));
    assert_eq!(found.birth, day(1974, 3, 5));
    assert_eq!(found.issue, day(2022, 3, 4));
    assert_eq!(found.expiry, day(2032, 3, 3));
    assert_eq!(found.questions, []);
}

#[test]
fn labels_find_their_values() {
    // Above, in columns that were read as one line each.
    let found = read_page(&[
        &[(5, "Insurance card")],
        &[(5, "Date of birth   Date of issue   Date of expiry")],
        &[(5, "01 JAN 1990     02 FEB 2020     03 MAR 2030")],
    ]);
    assert_eq!(found.birth, day(1990, 1, 1));
    assert_eq!(found.issue, day(2020, 2, 2));
    assert_eq!(found.expiry, day(2030, 3, 3));

    // Without spaces, as text recognition often reads small print.
    let found = read_page(&[
        &[(5, "Insurance")],
        &[(5, "Dateofissue:02FEB2020"), (50, "Dateofexpiry:03MAR2030")],
    ]);
    assert_eq!(
        (found.issue, found.expiry),
        (day(2020, 2, 2), day(2030, 3, 3))
    );

    // Not the date of something else, and not one that is far away.
    let found = read_page(&[
        &[(5, "Insurance")],
        &[(5, "Printed on"), (30, "01 JAN 2026")],
        &[(5, "Expiry date"), (30, "see page 2")],
        &[],
        &[],
        &[],
        &[],
        &[(5, "05 MAY 2027")],
    ]);
    assert_eq!((found.issue, found.expiry), (None, None));
    // The label is on another page.
    let found = read(
        &[
            page(&[&[(5, "Insurance")], &[(5, "Expiry date")]]),
            page(&[&[], &[], &[(5, "05 MAY 2027")]]),
        ],
        None,
    );
    assert_eq!(found.expiry, None);
}

#[test]
fn what_is_not_a_number_or_a_name() {
    let found = read_page(&[&[(5, "Insurance")], &[(5, "Policy no. X4471882 UTO Name")]]);
    assert_eq!(found.number.as_deref(), Some("X4471882"));
    for value in ["12 AUG 2030", "see overleaf", "12", "ABCDEFG", "#@!"] {
        let found = read_page(&[&[(5, "Insurance")], &[(5, "Policy number"), (40, value)]]);
        assert_eq!(found.number, None, "{value}");
    }
    for value in ["12 High Street", "Date of birth", "X", "+++"] {
        let found = read_page(&[&[(5, "Insurance")], &[(5, "Policyholder"), (40, value)]]);
        assert_eq!(found.holder, None, "{value}");
    }
}

#[test]
fn a_name_in_a_table_can_take_two_lines() {
    let holder = |rows: &[&[(u32, &str)]]| {
        let title: &[(u32, &str)] = &[(5, "Insurance")];
        read_page(&[&[title], rows].concat()).holder.clone()
    };
    let whole = Some("Marlowe Testperson".to_string());
    let label = (5, "Policyholder");
    assert_eq!(
        holder(&[&[label, (40, "Marlowe")], &[(40, "Testperson")]]),
        whole
    );
    assert_eq!(
        holder(&[&[(5, "Policyholder: MARLOWE")], &[(22, "TESTPERSON")]]),
        whole
    );
    assert_eq!(
        holder(&[&[label, (40, "Anna Maria")], &[(40, "Eriksson")]]).as_deref(),
        Some("Anna Maria Eriksson")
    );
    // The next line is something else.
    let next: [&[(u32, &str)]; 6] = [
        &[(5, "Occupation"), (40, "Tester")],
        &[(40, "12 High Street")],
        &[(40, "Date of birth")],
        &[(70, "Tester")],
        &[(5, "Tester")],
        &[],
    ];
    for next in next {
        let rows: [&[(u32, &str)]; 3] = [&[label, (40, "Marlowe")], next, &[(40, "Far")]];
        assert_eq!(holder(&rows).as_deref(), Some("Marlowe"));
    }
    let rows: [&[(u32, &str)]; 2] = [&[label, (40, "Alex Doe")], &[(40, "Rose Cottage")]];
    assert_eq!(holder(&rows).as_deref(), Some("Alex Doe"));
}
