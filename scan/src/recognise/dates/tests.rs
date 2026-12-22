use super::*;

const TODAY: (i32, u32, u32) = (2026, 12, 22);

fn day(date: (i32, u32, u32)) -> Day {
    Day::new(date.0, date.1, date.2).expect("day")
}

/// What a text says, as if it were an expiry date: the days it can stand for.
fn read(text: &str) -> Vec<Vec<Day>> {
    let chars: Vec<char> = text.chars().collect();
    let days = |date: RawDate| date.resolve(DateField::Expiry, day(TODAY));
    find(&chars)
        .into_iter()
        .map(|found| match found.reading {
            Reading::Clear(date, _) => days(date).into_iter().collect(),
            Reading::Ambiguous(a, b) => [days(a), days(b)].into_iter().flatten().collect(),
        })
        .collect()
}

#[test]
fn days_that_exist() {
    assert!(Day::new(2024, 2, 29).is_some());
    assert!(Day::new(2000, 2, 29).is_some());
    for (year, month, day) in [
        (2023, 2, 29),
        (2100, 2, 29),
        (2023, 4, 31),
        (2023, 0, 1),
        (2023, 13, 1),
        (2023, 1, 0),
        (2023, 1, 32),
        (1899, 1, 1),
        (2200, 1, 1),
    ] {
        assert_eq!(Day::new(year, month, day), None);
    }
}

#[test]
fn seconds_and_back() {
    for (date, seconds) in [
        ((1970, 1, 1), 0),
        ((1969, 12, 31), -86_400),
        ((2000, 2, 29), 951_782_400),
        ((2026, 12, 22), 1_797_897_600),
        ((1900, 1, 1), -2_208_988_800),
    ] {
        assert_eq!(day(date).to_unix_seconds(), seconds);
        assert_eq!(Day::from_unix_seconds(seconds), day(date));
        assert_eq!(Day::from_unix_seconds(seconds + 86_399), day(date));
    }
    let mut last = Day::FIRST;
    for seconds in (Day::FIRST.to_unix_seconds()..=Day::LAST.to_unix_seconds()).step_by(86_400) {
        let next = Day::from_unix_seconds(seconds);
        assert_eq!(Day::new(next.year, next.month, next.day), Some(next));
        assert_eq!(next.to_unix_seconds(), seconds);
        assert!(next >= last);
        last = next;
    }
    assert_eq!(last, Day::LAST);
    assert_eq!(Day::from_unix_seconds(i64::MIN), Day::FIRST);
    assert_eq!(Day::from_unix_seconds(i64::MAX), Day::LAST);
}

#[test]
fn dates_with_one_meaning() {
    for text in [
        "15/04/2032",
        "04/15/2032",
        "15-04-2032",
        "15.04.2032",
        "15. 04. 2032",
        "15 04 2032",
        "15/4/32",
        "2032-04-15",
        "2032/04/15",
        "15 APR 2032",
        "15 Apr 32",
        "15APR2032",
        "15-Apr-2032",
        "15th of April, 2032",
        "April 15, 2032",
        "Apr 15th 2032",
        "15 APR/AVR 2032",
        "15 APR / AVR 32",
        "15. April 2032",
        "15 avril 2032",
        "15 de abril de 2032",
        "15 aprile 2032",
        "I5/O4/2O32",
        "Expires 15/04/2032.",
        "(15/04/2032)",
        "15/04/2032 10:30",
    ] {
        assert_eq!(read(text), [[day((2032, 4, 15))]], "{text}");
    }
    // The same either way, and dots mean that the day comes first.
    assert_eq!(read("04/04/2032"), [[day((2032, 4, 4))]]);
    assert_eq!(read("03.04.2032"), [[day((2032, 4, 3))]]);
}

#[test]
fn months_in_every_language() {
    for (number, names) in (1..).zip([
        "January Januar Janvier Enero Gennaio Januari Janeiro JAN ENE GEN",
        "February Februar Février Febrero Febbraio Februari Fevereiro FEB FEV",
        "March März Mars Marzo Maart Março MAR MRZ MRT",
        "April Avril Abril Aprile APR AVR ABR",
        "May Mai Mayo Maggio Mei Maio MAG",
        "June Juni Juin Junio Giugno Junho JUN GIU",
        "July Juli Juillet Julio Luglio Julho JUL LUG",
        "August Août Agosto Augustus AUG AGO",
        "September Septembre Septiembre Settembre Setembro SEP SEPT SET",
        "October Oktober Octobre Octubre Ottobre Outubro OCT OKT OTT OUT",
        "November Novembre Noviembre Novembro NOV",
        "December Dezember Décembre Diciembre Dicembre Dezembro DEC DEZ DIC",
    ]) {
        for name in names.split(' ') {
            let text = format!("9 {name} 2032");
            assert_eq!(read(&text), [[day((2032, number, 9))]], "{text}");
        }
    }
}

#[test]
fn dates_with_two_meanings() {
    let both = [day((2032, 4, 3)), day((2032, 3, 4))];
    for text in ["03/04/2032", "3/4/32", "03-04-2032", "03 04 2032"] {
        assert_eq!(read(text), [both], "{text}");
    }
}

#[test]
fn what_is_not_a_date() {
    for text in [
        "",
        "31/02/2032",
        "32/01/2032",
        "13/13/2032",
        "00/01/2032",
        "15/04",
        "04/2032",
        "15/04-2032",
        "1.2.3.4",
        "15/04/203",
        "15/04/20321",
        "12 04 32",
        "15 Apr 10:30",
        "15 APR/MAI 2032",
        "31 April 2032",
        "15 Word 2032",
        "15 jui 2032",
        "+44 20 7946 0958",
        "1234 5678 9012",
        "mayor 15 2032",
    ] {
        assert!(find(&text.chars().collect::<Vec<_>>()).is_empty(), "{text}");
    }
}

#[test]
fn several_in_one_line() {
    let text: Vec<char> = "von 01.02.2024 bis 31.01.2025".chars().collect();
    let found = find(&text);
    let ranges: Vec<_> = found.iter().map(|d| d.range.clone()).collect();
    assert_eq!(ranges, [4..14, 19..29]);
}

#[test]
fn short_years() {
    let today = day(TODAY);
    let year = |short, field| {
        let date = RawDate::short(short, 6, 1).resolve(field, today);
        date.expect("day").year
    };
    assert_eq!(year(26, DateField::Birth), 2026);
    assert_eq!(year(27, DateField::Birth), 1927);
    assert_eq!(year(27, DateField::Issue), 2027);
    assert_eq!(year(98, DateField::Issue), 1998);
    assert_eq!(year(70, DateField::Expiry), 2070);
    assert_eq!(year(98, DateField::Expiry), 1998);
}
