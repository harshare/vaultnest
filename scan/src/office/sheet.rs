//! Excel workbooks. Cells are shown as Excel shows them where that changes
//! what they say: a date is stored as a number of days (`number`).

use super::number::Format;
use super::{attribute, walk, Node, OfficeBlock, Output, Package};
use crate::Result;

/// Columns that are shown. A cell far to the right would make every row huge.
const MAX_COLUMNS: usize = 200;

pub(super) fn read_workbook(package: &mut Package, main: &str, output: &mut Output) -> Result<()> {
    let relations = package.relations(main)?;
    let texts = match package.related(&relations, "sharedStrings") {
        Some(xml) => shared_texts(&xml)?,
        None => Vec::new(),
    };
    let formats = match package.related(&relations, "styles") {
        Some(xml) => formats(&xml)?,
        None => Vec::new(),
    };
    let mut from_1904 = false;
    let mut sheets = Vec::new();
    walk(&package.part(main)?, |node| {
        match node {
            Node::Start("workbookPr", element) => {
                let value = attribute(element, "date1904").unwrap_or_default();
                from_1904 = matches!(value.as_str(), "1" | "true");
            }
            Node::Start("sheet", element) => {
                sheets.push((attribute(element, "name"), attribute(element, "id")));
            }
            _ => {}
        }
        true
    })?;
    for (name, id) in sheets {
        if output.truncated {
            break;
        }
        let sheet = relations.iter().find(|r| Some(&r.id) == id.as_ref());
        // Not the sheets that are only a chart.
        let Some(sheet) = sheet.filter(|r| r.kind == "worksheet") else {
            continue;
        };
        output.start_part(name);
        read_sheet(
            &package.part(&sheet.target)?,
            &Workbook {
                texts: &texts,
                formats: &formats,
                from_1904,
            },
            output,
        )?;
    }
    Ok(())
}

/// The texts that cells refer to by number.
fn shared_texts(xml: &str) -> Result<Vec<String>> {
    let mut texts: Vec<String> = Vec::new();
    let mut in_text = false;
    // How a Japanese word is pronounced, which is written above it.
    let mut in_reading = false;
    walk(xml, |node| {
        match node {
            Node::Start("si", _) => texts.push(String::new()),
            Node::Start("rPh", _) => in_reading = true,
            Node::End("rPh") => in_reading = false,
            Node::Start("t", _) => in_text = !in_reading,
            Node::End("t") => in_text = false,
            Node::Text(text) if in_text => {
                if let Some(last) = texts.last_mut() {
                    last.push_str(text);
                }
            }
            _ => {}
        }
        true
    })?;
    Ok(texts)
}

/// How the numbers of each cell style are written.
fn formats(xml: &str) -> Result<Vec<Format>> {
    let mut own = Vec::new();
    let mut formats = Vec::new();
    let mut in_cell_styles = false;
    walk(xml, |node| {
        match node {
            Node::Start("numFmt", element) => own.push((
                attribute(element, "numFmtId").unwrap_or_default(),
                attribute(element, "formatCode").unwrap_or_default(),
            )),
            Node::Start("cellXfs", _) => in_cell_styles = true,
            Node::End("cellXfs") => in_cell_styles = false,
            Node::Start("xf", element) if in_cell_styles => {
                let id = attribute(element, "numFmtId").unwrap_or_default();
                formats.push(match own.iter().find(|(own, _)| *own == id) {
                    Some((_, code)) => Format::parse(code),
                    None => Format::built_in(id.parse().unwrap_or(0)),
                });
            }
            _ => {}
        }
        true
    })?;
    Ok(formats)
}

struct Workbook<'a> {
    texts: &'a [String],
    formats: &'a [Format],
    from_1904: bool,
}

#[derive(Default)]
struct Cell {
    column: usize,
    kind: String,
    style: usize,
    value: String,
}

fn read_sheet(xml: &str, workbook: &Workbook, output: &mut Output) -> Result<()> {
    let mut row: Vec<String> = Vec::new();
    let mut number = 0;
    let mut last = 0;
    let mut next_column = 0;
    let mut cell = Cell::default();
    let mut in_value = false;
    let mut too_wide = false;
    walk(xml, |node| {
        match node {
            Node::Start("row", element) => {
                row.clear();
                next_column = 0;
                number = attribute(element, "r")
                    .and_then(|r| r.parse::<u32>().ok())
                    .unwrap_or(number + 1);
            }
            Node::Start("c", element) => {
                let column = attribute(element, "r").and_then(|r| column(&r));
                cell = Cell {
                    column: column.unwrap_or(next_column),
                    kind: attribute(element, "t").unwrap_or_default(),
                    style: attribute(element, "s")
                        .and_then(|s| s.parse().ok())
                        .unwrap_or(0),
                    value: String::new(),
                };
                next_column = cell.column + 1;
            }
            // `t` is a text that is in the sheet itself.
            Node::Start("v" | "t", _) => in_value = true,
            Node::End("v" | "t") => in_value = false,
            Node::Text(text) if in_value => cell.value.push_str(text),
            Node::End("c") => {
                let text = workbook.text(&cell);
                if text.is_empty() {
                } else if cell.column >= MAX_COLUMNS {
                    too_wide = true;
                } else {
                    if row.len() <= cell.column {
                        row.resize(cell.column + 1, String::new());
                    }
                    row[cell.column] = text;
                }
            }
            Node::End("row") if !row.is_empty() => {
                // One empty row stands for any number of them.
                if last > 0 && number > last + 1 {
                    output.add(OfficeBlock::Row(Vec::new()));
                }
                last = number;
                return output.add(OfficeBlock::Row(std::mem::take(&mut row)));
            }
            _ => {}
        }
        true
    })?;
    output.truncated |= too_wide;
    Ok(())
}

impl Workbook<'_> {
    fn text(&self, cell: &Cell) -> String {
        match cell.kind.as_str() {
            "s" => {
                let index = cell.value.trim().parse::<usize>().ok();
                index.and_then(|i| self.texts.get(i)).cloned()
            }
            "b" => Some(if cell.value == "1" { "TRUE" } else { "FALSE" }.to_string()),
            "" | "n" => cell.value.trim().parse::<f64>().ok().map(|value| {
                self.formats
                    .get(cell.style)
                    .unwrap_or(&Format::General)
                    .write(value, self.from_1904)
            }),
            _ => None,
        }
        // Texts, errors such as #N/A, and what wasn't understood.
        .unwrap_or_else(|| cell.value.clone())
    }
}

/// The column of a cell such as `AB12`, counted from 0.
fn column(cell: &str) -> Option<usize> {
    let letters = cell.bytes().take_while(u8::is_ascii_alphabetic);
    let column = letters.take(4).fold(0, |n, letter| {
        n * 26 + usize::from(letter.to_ascii_uppercase() - b'A') + 1
    });
    column.checked_sub(1)
}
