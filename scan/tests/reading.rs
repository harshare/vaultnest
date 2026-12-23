//! Reads `page.jpg`, a made-up passport page, with the real models.

use std::cell::Cell;

use vault_scan::{
    joined_text, render_page, safe_page, sensitive_areas, Area, Corners, Day, ScanError,
    SensitiveKind, TextReader,
};

const PAGE: &[u8] = include_bytes!("page.jpg");

#[test]
fn reads_a_page_with_accents_and_a_machine_readable_line() {
    let reader = TextReader::new().expect("models");
    let lines = reader.read(PAGE, &|| false).expect("read");
    let text = joined_text(&lines);
    let (words, machine_readable) = text.rsplit_once('\n').expect("rows");
    assert_eq!(
        words,
        "UTOPIA PASSPORT\n\
         Given names: Zoë François\n\
         Surname: MÜLLER-ŁUKASZ\n\
         Expires 15 APR 2032 No. X4471882"
    );
    // O and 0 look the same in this typeface. Whoever parses the line knows
    // which one belongs where.
    assert_eq!(
        machine_readable.replace('0', "O"),
        "P<UTOMULLER<LUKASZ<<ZOE<FRANCOIS<<<<<<<<<<<<"
    );
    // Where it says so: "No." is on the right, in the row of "Expires".
    let number = lines
        .iter()
        .find(|l| l.text.starts_with("No."))
        .expect("number");
    let (x, y) = number.corners[0];
    assert!((0.58..0.63).contains(&x) && (0.35..0.42).contains(&y));

    // Nothing of it in debug output.
    assert_eq!(format!("{number:?}"), "TextLine([REDACTED])");
}

#[test]
fn reads_a_page_on_its_side_once_turned() {
    let reader = TextReader::new().expect("models");
    let sideways = render_page(PAGE, Corners::FULL, 1, 1000).expect("turn");
    let upright = render_page(&sideways, Corners::FULL, 3, 1000).expect("turn back");
    let text = joined_text(&reader.read(&upright, &|| false).expect("read"));
    assert!(text.contains("Expires 15 APR 2032"));
}

#[test]
fn stops_when_told_to_and_reads_nothing_from_an_empty_page() {
    let reader = TextReader::new().expect("models");
    let asked = Cell::new(0);
    let stop = || {
        asked.set(asked.get() + 1);
        asked.get() > 2
    };
    assert_eq!(reader.read(PAGE, &stop), Err(ScanError::Stopped));
    assert_eq!(asked.get(), 3);

    // The empty lower right corner.
    let corners = Corners([(0.6, 0.8), (1.0, 0.8), (1.0, 1.0), (0.6, 1.0)]);
    let empty = render_page(PAGE, corners, 0, 1000).expect("cut");
    assert_eq!(reader.read(&empty, &|| false), Ok(vec![]));
    assert_eq!(reader.read(b"no image", &|| false), Err(ScanError::Image));
}

#[test]
fn what_was_blacked_out_cannot_be_read_any_more() {
    let reader = TextReader::new().expect("models");
    let lines = reader.read(PAGE, &|| false).expect("read");
    let today = Day::new(2026, 12, 22).expect("day");
    let found = sensitive_areas(&[lines], Some("X4471882"), &[], today);
    let kinds: Vec<_> = found.iter().map(|f| f.kind).collect();
    assert_eq!(
        kinds,
        [SensitiveKind::Number, SensitiveKind::MachineReadable]
    );
    let areas: Vec<Area> = found.iter().map(|f| f.area).collect();
    let copy = safe_page(PAGE, &areas, None).expect("copy");
    let text = joined_text(&reader.read(&copy, &|| false).expect("read"));
    assert!(!text.contains("4471") && !text.contains('<'));
    for kept in ["Given names: Zoë François", "Expires 15 APR 2032"] {
        assert!(text.contains(kept), "{kept}");
    }
}
