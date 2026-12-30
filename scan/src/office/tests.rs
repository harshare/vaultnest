use std::io::Write;

use zip::write::SimpleFileOptions;
use zip::ZipWriter;

use super::number::Format;
use super::*;

const RELS: &str = "http://schemas.openxmlformats.org/officeDocument/2006/relationships";

fn pack(parts: &[(&str, &str)]) -> Vec<u8> {
    let mut zip = ZipWriter::new(Cursor::new(Vec::new()));
    for (path, text) in parts {
        zip.start_file(*path, SimpleFileOptions::default())
            .expect("start");
        zip.write_all(text.as_bytes()).expect("write");
    }
    zip.finish().expect("finish").into_inner()
}

fn rels(links: &[(&str, &str, &str)]) -> String {
    let links: String = links
        .iter()
        .map(|(id, kind, target)| {
            format!(r#"<Relationship Id="{id}" Type="{RELS}/{kind}" Target="{target}"/>"#)
        })
        .collect();
    format!("<Relationships>{links}</Relationships>")
}

fn word(body: &str) -> Vec<u8> {
    pack(&[
        (
            "_rels/.rels",
            &rels(&[("rId1", "officeDocument", "word/document.xml")]),
        ),
        (
            "word/_rels/document.xml.rels",
            &rels(&[("rId1", "styles", "styles.xml")]),
        ),
        (
            "word/styles.xml",
            r#"<w:styles xmlns:w="w"><w:style w:styleId="berschrift1"><w:name w:val="heading 1"/></w:style>
               <w:style w:styleId="Standard"><w:name w:val="Normal"/></w:style></w:styles>"#,
        ),
        (
            "word/document.xml",
            &format!(r#"<w:document xmlns:w="w"><w:body>{body}</w:body></w:document>"#),
        ),
    ])
}

/// One line for each block: `# ` a heading, `|` between cells.
fn lines(part: &OfficePart) -> Vec<String> {
    part.blocks
        .iter()
        .map(|block| match block {
            OfficeBlock::Heading(text) => format!("# {text}"),
            OfficeBlock::Paragraph(text) => text.clone(),
            OfficeBlock::Row(cells) => format!("|{}|", cells.join("|")),
        })
        .collect()
}

fn read(file: &[u8]) -> OfficeFile {
    read_office(file).unwrap_or_else(|e| panic!("{e}"))
}

fn error(file: &[u8]) -> Option<ScanError> {
    read_office(file).err()
}

#[test]
fn a_word_document() {
    let file = read(&word(
        r#"<w:p><w:pPr><w:pStyle w:val="berschrift1"/><w:tabs><w:tab w:val="left"/></w:tabs></w:pPr>
             <w:r><w:t>Plan &amp; co&#233;</w:t></w:r></w:p>
           <w:p><w:r><w:t xml:space="preserve">One </w:t></w:r><w:del><w:r><w:delText>old</w:delText></w:r></w:del>
             <w:r><w:t>two</w:t><w:tab/><w:t>three</w:t><w:br/><w:t>four</w:t></w:r></w:p>
           <w:p/>
           <w:p><w:pPr><w:numPr/></w:pPr><w:r><w:t>item</w:t></w:r></w:p>
           <w:tbl><w:tr><w:tc><w:p><w:r><w:t>a</w:t></w:r></w:p><w:p><w:r><w:t>b</w:t></w:r></w:p></w:tc>
             <w:tc><w:tbl><w:tr><w:tc><w:p><w:r><w:t>x</w:t></w:r></w:p></w:tc>
               <w:tc><w:p><w:r><w:t>y</w:t></w:r></w:p></w:tc></w:tr></w:tbl><w:p/></w:tc></w:tr></w:tbl>
           <w:p><w:r><w:t>end</w:t></w:r></w:p>"#,
    ));
    assert!(file.kind == OfficeKind::Text && !file.truncated);
    assert_eq!(
        lines(&file.parts[0]),
        [
            "# Plan & co\u{e9}",
            "One two\tthree\nfour",
            "\u{2022} item",
            "|a\nb|x\ty|",
            "end"
        ]
    );
}

#[test]
fn a_text_box_is_read_once() {
    let text = |t: &str| format!("<w:p><w:r><w:t>{t}</w:t></w:r></w:p>");
    let file = read(&word(&format!(
        "<w:p><w:r><w:t>out</w:t><mc:AlternateContent><mc:Choice>{}</mc:Choice>\
         <mc:Fallback>{}</mc:Fallback></mc:AlternateContent><w:t>side</w:t></w:r></w:p>",
        text("box"),
        text("box")
    )));
    assert_eq!(lines(&file.parts[0]), ["box", "outside"]);
}

#[test]
fn slides_in_their_order() {
    let slide = |title: &str, text: &str| {
        format!(
            r#"<p:sld><p:sp><p:nvPr><p:ph type="title"/></p:nvPr><a:p><a:r><a:t>{title}</a:t></a:r></a:p></p:sp>
               <p:sp><a:p><a:r><a:t>{text}</a:t></a:r></a:p></p:sp>
               <p:sp><p:nvPr><p:ph type="sldNum"/></p:nvPr><a:p><a:fld><a:t>7</a:t></a:fld></a:p></p:sp></p:sld>"#
        )
    };
    let file = read(&pack(&[
        (
            "_rels/.rels",
            &rels(&[("r", "officeDocument", "/ppt/presentation.xml")]),
        ),
        (
            "ppt/presentation.xml",
            r#"<p:presentation><p:sldIdLst><p:sldId id="256" r:id="b"/><p:sldId id="257" r:id="gone"/>
               <p:sldId id="258" r:id="a"/></p:sldIdLst></p:presentation>"#,
        ),
        (
            "ppt/_rels/presentation.xml.rels",
            &rels(&[
                ("a", "slide", "slides/slide1.xml"),
                ("b", "slide", "../ppt/slides/slide2.xml"),
            ]),
        ),
        ("ppt/slides/slide1.xml", &slide("Last", "bye")),
        ("ppt/slides/slide2.xml", &slide("First", "hello")),
    ]));
    assert!(file.kind == OfficeKind::Slides);
    let parts: Vec<_> = file.parts.iter().map(lines).collect();
    assert_eq!(parts[0], ["# First", "hello"]);
    assert!(parts[1].is_empty());
    assert_eq!(parts[2], ["# Last", "bye"]);
}

fn workbook(rows: &str) -> Vec<u8> {
    pack(&[
        (
            "_rels/.rels",
            &rels(&[("r", "officeDocument", "xl/workbook.xml")]),
        ),
        (
            "xl/workbook.xml",
            r#"<workbook><sheets><sheet name="Costs" sheetId="1" r:id="s"/>
               <sheet name="Chart" sheetId="2" r:id="c"/></sheets></workbook>"#,
        ),
        (
            "xl/_rels/workbook.xml.rels",
            &rels(&[
                ("s", "worksheet", "worksheets/sheet1.xml"),
                ("c", "chartsheet", "chartsheets/sheet1.xml"),
                ("t", "sharedStrings", "sharedStrings.xml"),
                ("f", "styles", "styles.xml"),
            ]),
        ),
        (
            "xl/sharedStrings.xml",
            "<sst><si><t>Rent</t></si><si><r><t>Two </t></r><r><t>runs</t></r><rPh><t>no</t></rPh></si></sst>",
        ),
        (
            "xl/styles.xml",
            r#"<styleSheet><numFmts><numFmt numFmtId="164" formatCode="[$£-809]#,##0.00"/></numFmts>
               <cellStyleXfs><xf numFmtId="9"/></cellStyleXfs>
               <cellXfs><xf numFmtId="0"/><xf numFmtId="14"/><xf numFmtId="164"/></cellXfs></styleSheet>"#,
        ),
        (
            "xl/worksheets/sheet1.xml",
            &format!("<worksheet><sheetData>{rows}</sheetData></worksheet>"),
        ),
    ])
}

#[test]
fn a_workbook() {
    let file = read(&workbook(
        r#"<row r="1"><c r="A1" t="s"><v>0</v></c><c r="C1" t="s"><v>1</v></c></row>
           <row r="2"><c r="A2" s="1"><v>48579</v></c><c r="B2" s="2"><v>1234.5</v></c><c r="C2"><v>0.30000000000000004</v></c></row>
           <row r="9"><c r="A9" t="b"><v>1</v></c><c r="B9" t="e"><v>#N/A</v></c><c r="C9" t="inlineStr"><is><t>in</t></is></c>
             <c r="D9" t="str"><f>A1&amp;"x"</f><v>made</v></c></row>"#,
    ));
    assert!(file.kind == OfficeKind::Sheets && !file.truncated);
    assert_eq!(file.parts.len(), 1);
    assert_eq!(file.parts[0].name.as_deref(), Some("Costs"));
    assert_eq!(
        lines(&file.parts[0]),
        [
            "|Rent||Two runs|",
            "|31 Dec 2032|1,234.50|0.3|",
            "||",
            "|TRUE|#N/A|in|made|"
        ]
    );
}

#[test]
fn a_cell_far_away_takes_no_memory() {
    let file = read(&workbook(
        r#"<row r="1048576"><c r="A1"><v>1</v></c><c r="XFD1048576"><v>1</v></c></row>"#,
    ));
    assert!(file.truncated);
    assert_eq!(lines(&file.parts[0]), ["|1|"]);
}

#[test]
fn more_than_is_shown() {
    let rows = r#"<row><c><v>1</v></c></row>"#.repeat(MAX_BLOCKS + 5);
    let file = read(&workbook(&rows));
    assert!(file.truncated);
    assert_eq!(file.parts[0].blocks.len(), MAX_BLOCKS);
}

#[test]
fn a_file_that_unpacks_to_too_much_is_refused() {
    let body = " ".repeat(MAX_PART as usize + 1);
    let file = word(&body);
    assert!(file.len() < 1024 * 1024);
    assert_eq!(error(&file), Some(ScanError::Office));
}

#[test]
fn entities_of_the_file_are_not_expanded() {
    let file = pack(&[
        (
            "_rels/.rels",
            &rels(&[("r", "officeDocument", "word/document.xml")]),
        ),
        (
            "word/document.xml",
            r#"<!DOCTYPE d [<!ENTITY a SYSTEM "file:///etc/hosts"><!ENTITY b "big">]>
               <w:document><w:p><w:r><w:t>x&a;&b;y</w:t></w:r></w:p></w:document>"#,
        ),
    ]);
    assert_eq!(lines(&read(&file).parts[0]), ["xy"]);
}

#[test]
fn damaged_and_other_files_are_refused() {
    let whole = word("<w:p><w:r><w:t>text</w:t></w:r></w:p>");
    for end in [0, 1, 30, whole.len() / 2, whole.len() - 1] {
        assert_eq!(error(&whole[..end]), Some(ScanError::Office), "{end}");
    }
    assert_eq!(error(b"%PDF-1.7"), Some(ScanError::Office));
    assert_eq!(error(&pack(&[("a.txt", "a")])), Some(ScanError::Office));
    assert_eq!(error(&word("<w:p></w:x>")), Some(ScanError::Office));
    // Any single wrong byte: an error or a text, but no panic.
    for i in 0..whole.len() {
        let mut damaged = whole.clone();
        damaged[i] ^= 0x55;
        let _ = read_office(&damaged);
    }
}

#[test]
fn number_formats() {
    let write = |code: &str, value: f64| Format::parse(code).write(value, false);
    assert_eq!(write("General", 1234567.0), "1234567");
    assert_eq!(write("General", -0.5), "-0.5");
    assert_eq!(write("0%", 0.256), "26%");
    assert_eq!(
        write("#,##0.00_);[Red](#,##0.00)", -1234567.891),
        "-1,234,567.89"
    );
    assert_eq!(write("\"due\" 0.0", 2.25), "2.2");
    assert_eq!(write("dd/mm/yyyy", 1.0), "1 Jan 1900");
    assert_eq!(write("dd/mm/yyyy", 61.0), "1 Mar 1900");
    assert_eq!(write("d mmm yy h:mm AM/PM", 45351.75), "29 Feb 2024 18:00");
    assert_eq!(write("mm:ss", 0.5), "12:00");
    assert_eq!(write("[h]:mm", 1.5), "36:00:00");
    assert_eq!(write("yyyy", -5.0), "-5");
    assert_eq!(write("yyyy", f64::MAX), "1.7976931348623157E308");
    let from_1904 = Format::parse("yyyy-mm-dd").write(0.0, true);
    assert_eq!(from_1904, "1 Jan 1904");
}
