//! Everybody here is made up. "Utopia" and Anna Maria Eriksson are the
//! specimens of ICAO Doc 9303.

use super::*;

const TD3: [&str; 2] = [
    "P<UTOERIKSSON<<ANNA<MARIA<<<<<<<<<<<<<<<<<<<",
    "L898902C36UTO7408122F1204159ZE184226B<<<<<10",
];
const TD1: [&str; 3] = [
    "I<UTOD231458907<<<<<<<<<<<<<<<",
    "7408122F1204159UTO<<<<<<<<<<<6",
    "ERIKSSON<<ANNA<MARIA<<<<<<<<<<",
];

fn day(year: i32, month: u32, day: u32) -> Option<Day> {
    Some(Day::new(year, month, day).expect("day"))
}

/// Finds it in lines of text, each in a row of its own.
fn read(lines: &[&str]) -> Option<Mrz> {
    let page: Vec<TextLine> = lines
        .iter()
        .enumerate()
        .map(|(row, text)| TextLine {
            text: (*text).into(),
            corners: [(0.0, 0.0); 4],
            row,
        })
        .collect();
    find(&page, Day::new(2026, 12, 22).expect("day"))
}

/// The check digit, worked out apart from the code under test.
fn check(text: &str) -> String {
    let mut sum = 0;
    for (i, c) in text.bytes().enumerate() {
        let value = match c {
            b'0'..=b'9' => c - b'0',
            b'A'..=b'Z' => c - b'A' + 10,
            _ => 0,
        };
        sum += u32::from(value) * [7, 3, 1][i % 3];
    }
    (sum % 10).to_string()
}

/// A second passport line that is right in itself.
fn td3_line(number: &str, birth: &str, expiry: &str, personal: &str) -> String {
    let number = format!("{number:<<9}");
    let number = number.clone() + &check(&number);
    let birth = birth.to_string() + &check(birth);
    let expiry = expiry.to_string() + &check(expiry);
    let personal = format!("{personal:<<14}");
    let personal = personal.clone() + &check(&personal);
    let all = check(&format!("{number}{birth}{expiry}{personal}"));
    format!("{number}UTO{birth}F{expiry}{personal}{all}")
}

/// The first two lines of a card that are right in themselves. `number` is
/// everything from the document number on.
fn td1_lines(code: &str, number: &str, birth: &str, expiry: &str) -> [String; 2] {
    let number = format!("{number:<<25}");
    let birth = birth.to_string() + &check(birth);
    let expiry = expiry.to_string() + &check(expiry);
    let all = check(&format!("{number}{birth}{expiry}<<<<<<<<<<<"));
    [
        format!("{code}UTO{number}"),
        format!("{birth}M{expiry}UTO<<<<<<<<<<<{all}"),
    ]
}

#[test]
fn passport_specimen() {
    let mrz = read(&TD3).expect("found");
    assert_eq!(mrz.kind, DocumentKind::Passport);
    assert_eq!(mrz.surname, "ERIKSSON");
    assert_eq!(mrz.given_names, "ANNA MARIA");
    assert_eq!(mrz.number.as_deref(), Some("L898902C3"));
    assert_eq!(mrz.nationality.as_deref(), Some("UTO"));
    assert_eq!(mrz.birth, day(1974, 8, 12));
    assert_eq!(mrz.expiry, day(2012, 4, 15));
    assert!(mrz.complete);
    assert_eq!(format!("{mrz:?}"), "Mrz([REDACTED])");
}

#[test]
fn card_specimen() {
    let mrz = read(&TD1).expect("found");
    assert_eq!(mrz.kind, DocumentKind::NationalId);
    assert_eq!(
        (&*mrz.surname, &*mrz.given_names),
        ("ERIKSSON", "ANNA MARIA")
    );
    assert_eq!(mrz.number.as_deref(), Some("D23145890"));
    assert_eq!(mrz.nationality.as_deref(), Some("UTO"));
    assert_eq!(mrz.birth, day(1974, 8, 12));
    assert_eq!(mrz.expiry, day(2012, 4, 15));
    assert!(mrz.complete);
}

#[test]
fn older_card_and_visa_specimens() {
    let mrz = read(&[
        "I<UTOERIKSSON<<ANNA<MARIA<<<<<<<<<<<",
        "D231458907UTO7408122F1204159<<<<<<<6",
    ])
    .expect("TD2");
    assert_eq!(mrz.kind, DocumentKind::NationalId);
    assert_eq!(mrz.number.as_deref(), Some("D23145890"));
    assert_eq!(mrz.given_names, "ANNA MARIA");
    assert!(mrz.complete);

    for (first, second) in [
        (
            "V<UTOERIKSSON<<ANNA<MARIA<<<<<<<<<<<<<<<<<<<",
            "L8988901C4XXX4009078F96121096ZE184226B<<<<<<",
        ),
        (
            "V<UTOERIKSSON<<ANNA<MARIA<<<<<<<<<<<",
            "L8988901C4XXX4009078F9612109<<<<<<<<",
        ),
    ] {
        let mrz = read(&[first, second]).expect("visa");
        assert_eq!(mrz.kind, DocumentKind::ResidencePermit);
        assert_eq!(mrz.number.as_deref(), Some("L8988901C"));
        assert_eq!(mrz.birth, day(1940, 9, 7));
        assert_eq!(mrz.expiry, day(1996, 12, 10));
        // Visas have no check digit for everything.
        assert!(!mrz.complete);
    }
}

#[test]
fn card_with_a_number_longer_than_its_field() {
    let mrz = read(&[
        "I<UTOD23145890<7349<<<<<<<<<<<",
        "3407127M9507122UTO<<<<<<<<<<<2",
        "STEVENSON<<PETER<JOHN<<<<<<<<<",
    ])
    .expect("found");
    assert_eq!(mrz.number.as_deref(), Some("D23145890734"));
    assert_eq!(mrz.birth, day(1934, 7, 12));
    assert_eq!(mrz.expiry, day(1995, 7, 12));
    assert!(mrz.complete);

    // With a wrong check digit at its end.
    let [first, second] = td1_lines("I<", "D23145890<7348", "340712", "950712");
    let mrz = read(&[&first, &second, "STEVENSON<<PETER"]).expect("found");
    assert_eq!(mrz.number, None);

    // Marked as longer, but nothing follows.
    let [first, second] = td1_lines("I<", "D23145890<", "340712", "950712");
    let mrz = read(&[&first, &second, "STEVENSON<<PETER"]).expect("found");
    assert_eq!(mrz.number, None);
}

#[test]
fn residence_cards_are_told_apart_by_their_code() {
    for (code, kind) in [
        ("I<", DocumentKind::NationalId),
        ("ID", DocumentKind::NationalId),
        ("C<", DocumentKind::NationalId),
        ("IR", DocumentKind::ResidencePermit),
        ("AR", DocumentKind::ResidencePermit),
    ] {
        let number = "AB1234567".to_string() + &check("AB1234567");
        let [first, second] = td1_lines(code, &number, "900101", "300101");
        let mrz = read(&[&first, &second, "DOE<<ALEX<<<<<<<<<<<<<<<<<<<<<"]).expect("found");
        assert_eq!(mrz.kind, kind, "{code}");
    }
    // Not something that a document starts with.
    let [first, second] = td1_lines("X<", "AB12345672", "900101", "300101");
    assert_eq!(read(&[&first, &second, "DOE<<ALEX"]), None);
}

#[test]
fn each_field_needs_its_own_check_digit() {
    let wrong = |at: usize| {
        let mut line = TD3[1].to_string();
        let digit = line.as_bytes()[at] - b'0';
        line.replace_range(at..=at, &((digit + 1) % 10).to_string());
        read(&[TD3[0], &line])
    };
    let mrz = wrong(9).expect("number");
    assert_eq!(mrz.number, None);
    assert_eq!(
        (mrz.birth, mrz.expiry),
        (day(1974, 8, 12), day(2012, 4, 15))
    );
    assert!(!mrz.complete);
    let mrz = wrong(19).expect("birth");
    assert_eq!(mrz.birth, None);
    assert!(mrz.number.is_some() && mrz.expiry.is_some() && !mrz.complete);
    let mrz = wrong(27).expect("expiry");
    assert_eq!(mrz.expiry, None);
    assert!(mrz.number.is_some() && mrz.birth.is_some() && !mrz.complete);
    // Only the one over everything: each field is still confirmed.
    let mrz = wrong(43).expect("all");
    assert!(mrz.number.is_some() && mrz.birth.is_some() && mrz.expiry.is_some());
    assert!(!mrz.complete);

    // Two wrong ones, but the others and the one over everything fit.
    let mut line = TD3[1].to_string();
    line.replace_range(9..10, "7");
    line.replace_range(19..20, "3");
    let mrz = read(&[TD3[0], &line]);
    assert!(mrz.is_none_or(|m| m.number.is_none() && m.birth.is_none()));

    // Nothing fits: it only looks like one.
    let line = "L898902C37UTO7408123F1204150ZE184226B<<<<<11";
    assert_eq!(read(&[TD3[0], line]), None);
}

#[test]
fn a_changed_digit_is_noticed() {
    let mrz = read(&[TD3[0], &TD3[1].replace("740812", "740813")]).expect("found");
    assert_eq!(mrz.birth, None);
    let mrz = read(&[TD3[0], &TD3[1].replace("L898902C", "L898903C")]).expect("found");
    assert_eq!(mrz.number, None);
    // Two digits exchanged.
    let mrz = read(&[TD3[0], &TD3[1].replace("120415", "120451")]).expect("found");
    assert_eq!(mrz.expiry, None);
}

#[test]
fn unknown_birth_dates_and_cards_that_never_expire() {
    let line = td3_line("X4471882", "74<<<<", "320415", "");
    let mrz = read(&["P<UTODOE<<ALEX", &line]).expect("found");
    assert_eq!((mrz.birth, mrz.expiry), (None, day(2032, 4, 15)));
    assert_eq!(mrz.number.as_deref(), Some("X4471882"));
    assert!(mrz.complete);

    let line = td3_line("X4471882", "<<<<<<", "320415", "");
    let mrz = read(&["P<UTODOE<<ALEX", &line]).expect("found");
    assert_eq!(mrz.birth, None);

    for check_digit in ["0", "<"] {
        let number = "AB1234567".to_string() + &check("AB1234567");
        let [first, second] = td1_lines("I<", &number, "900101", "<<<<<<");
        let second = second.replace("<<<<<<0UTO", &format!("<<<<<<{check_digit}UTO"));
        let mrz = read(&[&first, &second, "DOE<<ALEX"]).expect("found");
        assert_eq!((mrz.birth, mrz.expiry), (day(1990, 1, 1), None));
        assert!(mrz.complete);
    }
}

#[test]
fn dates_that_do_not_exist_are_left_out() {
    let line = td3_line("X4471882", "740230", "321315", "");
    let mrz = read(&["P<UTODOE<<ALEX", &line]).expect("found");
    assert_eq!((mrz.birth, mrz.expiry), (None, None));
    // 2000 was a leap year, 2001 wasn't.
    let line = td3_line("X4471882", "000229", "320229", "");
    let mrz = read(&["P<UTODOE<<ALEX", &line]).expect("found");
    assert_eq!(
        (mrz.birth, mrz.expiry),
        (day(2000, 2, 29), day(2032, 2, 29))
    );
    let line = td3_line("X4471882", "010229", "320229", "");
    assert_eq!(read(&["P<UTODOE<<ALEX", &line]).expect("found").birth, None);
}

#[test]
fn centuries_follow_from_today() {
    // Today is 22 December 2026.
    for (birth, expiry, born, expires) in [
        ("261222", "261221", day(2026, 12, 22), day(2026, 12, 21)),
        ("261223", "361222", day(1926, 12, 23), day(2036, 12, 22)),
        ("991231", "991231", day(1999, 12, 31), day(1999, 12, 31)),
        ("300101", "750101", day(1930, 1, 1), day(2075, 1, 1)),
    ] {
        let line = td3_line("X4471882", birth, expiry, "");
        let mrz = read(&["P<UTODOE<<ALEX", &line]).expect("found");
        assert_eq!((mrz.birth, mrz.expiry), (born, expires));
    }
}

#[test]
fn personal_numbers_are_optional() {
    for personal in ["", "ZE184226B", "12345678901234"] {
        let line = td3_line("X4471882", "740812", "320415", personal);
        assert!(read(&["P<UTODOE<<ALEX", &line]).expect("found").complete);
    }
    // Without one, its check digit can be a filler.
    let mut line = td3_line("X4471882", "740812", "320415", "");
    line.replace_range(42..43, "<");
    assert!(read(&["P<UTODOE<<ALEX", &line]).expect("found").complete);
}

#[test]
fn letters_and_digits_that_look_alike_are_put_right() {
    // In dates and check digits.
    let mrz = read(&[TD3[0], "L898902C36UTO74O8I22FI2O4IS9ZE184226B<<<<<1O"]).expect("found");
    assert_eq!(
        (mrz.birth, mrz.expiry),
        (day(1974, 8, 12), day(2012, 4, 15))
    );
    assert!(mrz.complete);
    // In names and countries.
    let mrz = read(&[
        "P<UT0ER1K550N<<ANNA<MAR1A<<<<<<<<<<<<<<<<<<<",
        &TD3[1].replace("UTO", "UT0"),
    ])
    .expect("found");
    assert_eq!(
        (&*mrz.surname, &*mrz.given_names),
        ("ERIKSSON", "ANNA MARIA")
    );
    assert_eq!(mrz.nationality.as_deref(), Some("UTO"));
    // In the number, where the check digit tells which one it is.
    for (real, read_as) in [
        ("X4471882", "X447I882"),
        ("AB0120345", "ABO120345"),
        ("C01X00T47", "CO1XOOT47"),
        ("OK1234567", "0K1234567"),
    ] {
        let line = td3_line(real, "740812", "320415", "").replace(real, read_as);
        let mrz = read(&["P<UTODOE<<ALEX", &line]).expect("found");
        assert_eq!(mrz.number.as_deref(), Some(real));
        assert!(mrz.complete);
    }
    // Not where it could be either.
    let line = td3_line("AB5123456", "740812", "320415", "").replace("AB5", "ABS");
    let mrz = read(&["P<UTODOE<<ALEX", &line]).expect("found");
    assert_eq!(mrz.number, None);
}

#[test]
fn lines_with_too_many_or_too_few_fillers() {
    let [first, second] = [TD3[0], TD3[1]];
    for (a, b) in [
        // The end of the names is all fillers.
        ("P<UTOERIKSSON<<ANNA<MARIA", second.to_string()),
        (&format!("{first}<<<"), second.to_string()),
        (first, second.replace("<<<<<", "<<<")),
        (first, second.replace("<<<<<", "<<<<<<<")),
    ] {
        let mrz = read(&[a, &b]).expect("found");
        assert_eq!(
            (&*mrz.surname, &*mrz.given_names),
            ("ERIKSSON", "ANNA MARIA")
        );
        assert_eq!(mrz.number.as_deref(), Some("L898902C3"));
        assert!(mrz.complete);
    }
    let mrz = read(&[
        "I<UTOD231458907<<<<<<<<<<",
        &TD1[1].replace("<<<", "<<"),
        TD1[2],
    ]);
    assert!(mrz.expect("found").complete);
    let mrz = read(&["I<UTOD231458907", TD1[1], "ERIKSSON<<ANNA<MARIA"]);
    assert_eq!(mrz, None, "the first line is too short");

    // A character is missing where there are no fillers.
    let full = td3_line("L898902C3", "740812", "120415", "12345678901234");
    assert!(read(&[first, &full]).is_some());
    assert_eq!(read(&[first, &full[1..]]), None);
}

#[test]
fn names_in_all_shapes() {
    let line = td3_line("X4471882", "740812", "320415", "");
    let long = "NILAVADHANANANDA<<CHAYAPA<DEJTHAMRONG<KRASUANG";
    for (names, surname, given) in [
        ("ARKFREITH", "ARKFREITH", ""),
        (
            "VAN<DER<MUELLEN<<HENDRIK<PIETER",
            "VAN DER MUELLEN",
            "HENDRIK PIETER",
        ),
        ("OCONNOR<<ENYA<SIOBHAN", "OCONNOR", "ENYA SIOBHAN"),
        // Cut off at the end of the line.
        (&long[..39], "NILAVADHANANANDA", "CHAYAPA DEJTHAMRONG K"),
        // Dirt that was taken for a letter.
        ("DOE<<ALEX<<<<<<<<<<K<<<<<", "DOE", "ALEX"),
    ] {
        let first = format!("P<UTO{names:<<39}");
        assert_eq!(first.len(), 44);
        let mrz = read(&[&first, &line]).expect("found");
        assert_eq!((&*mrz.surname, &*mrz.given_names), (surname, given));
    }
}

#[test]
fn germany_has_a_single_letter() {
    let line = td3_line("C01X00T47", "740812", "320415", "").replace("UTO", "D<<");
    let mrz = read(&["P<D<<MUSTERMANN<<ERIKA", &line]).expect("found");
    assert_eq!(mrz.nationality.as_deref(), Some("DEU"));
    assert_eq!(mrz.surname, "MUSTERMANN");
    let line = line.replace("D<<", "<<<");
    let mrz = read(&["P<D<<MUSTERMANN<<ERIKA", &line]).expect("found");
    assert_eq!(mrz.nationality, None);
}

#[test]
fn found_among_other_text() {
    let spaced = "L898902C36UTO7408122F1204159 ZE184226B <<<<<10";
    let mrz = read(&[
        "UTOPIA PASSPORT",
        "Surname: ERIKSSON",
        "p<utoeriksson«anna<maria<<<<<<<<<<<<<<<<<<<",
        spaced,
        "12",
    ]);
    assert_eq!(mrz.expect("found").given_names, "ANNA MARIA");

    // Each line in two pieces, and something else beside it.
    let piece = |text: &str, row| TextLine {
        text: text.into(),
        corners: [(0.0, 0.0); 4],
        row,
    };
    let today = Day::new(2026, 12, 22).expect("day");
    let page = [
        piece(&TD3[0][..20], 0),
        piece(&TD3[0][20..], 0),
        piece(TD3[1], 1),
        piece("Page 2/3", 1),
    ];
    assert!(find(&page, today).expect("found").complete);
}

#[test]
fn other_text_is_not_a_machine_readable_zone() {
    assert_eq!(read(&[]), None);
    assert_eq!(
        read(&["P<UTOERIKSSON<<ANNA<MARIA<<<<<<<<<<<<<<<<<<<"]),
        None
    );
    assert_eq!(read(&["", "<<<<<<<<<<<<", "P<", "I<"]), None);
    let fillers = "<".repeat(44);
    assert_eq!(read(&[&fillers, &fillers, &fillers]), None);
    let first = "P".to_string() + &"<".repeat(43);
    assert_eq!(
        read(&[&first, &fillers]).and_then(|m| m.number.clone()),
        None
    );
    assert_eq!(
        read(&[
            "THEQUICKBROWNFOXJUMPSOVERTHELAZYDOG",
            "THEQUICKBROWNFOXJUMPSOVERTHELAZYDOG",
        ]),
        None
    );
    // The lines the wrong way round.
    assert_eq!(read(&[TD3[1], TD3[0]]), None);
    assert_eq!(read(&["é<ñ".repeat(20).as_str(), TD3[1]]), None);
}
