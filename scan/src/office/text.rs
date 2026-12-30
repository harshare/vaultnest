//! Word documents and PowerPoint slides. Both keep text in paragraphs (`p`)
//! made of runs (`r`) and tables (`tbl`), under the same names.

use std::collections::HashSet;

use super::{attribute, walk, Node, OfficeBlock, Output, Package};
use crate::Result;

pub(super) fn read_document(package: &mut Package, main: &str, output: &mut Output) -> Result<()> {
    let relations = package.relations(main)?;
    let headings = match package.related(&relations, "styles") {
        Some(styles) => heading_styles(&styles)?,
        None => HashSet::new(),
    };
    output.start_part(None);
    read_text(&package.part(main)?, &headings, output)
}

pub(super) fn read_slides(package: &mut Package, main: &str, output: &mut Output) -> Result<()> {
    let relations = package.relations(main)?;
    let mut order = Vec::new();
    walk(&package.part(main)?, |node| {
        if let Node::Start("sldId", element) = node {
            // It also has an `id` of its own, which is a number.
            let link = element
                .attributes()
                .filter_map(std::result::Result::ok)
                .find(|a| a.key.prefix().is_some() && a.key.local_name().as_ref() == "id");
            order.extend(link.map(|a| a.value.into_owned()));
        }
        true
    })?;
    for id in order {
        if output.truncated {
            break;
        }
        output.start_part(None);
        // A slide that is missing leaves an empty one, so the others keep
        // their numbers.
        if let Some(slide) = relations.iter().find(|r| r.id == id) {
            if package.has(&slide.target) {
                read_text(&package.part(&slide.target)?, &HashSet::new(), output)?;
            }
        }
    }
    Ok(())
}

/// The ids of the styles that are for titles. The ids are in the language of
/// whoever made the file, the names aren't.
fn heading_styles(styles: &str) -> Result<HashSet<String>> {
    let mut found = HashSet::new();
    let mut current = None;
    walk(styles, |node| {
        match node {
            Node::Start("style", element) => current = attribute(element, "styleId"),
            Node::Start("name", element) => {
                let name = attribute(element, "val").unwrap_or_default().to_lowercase();
                if name == "title" || name.starts_with("heading") {
                    found.extend(current.take());
                }
            }
            _ => {}
        }
        true
    })?;
    Ok(found)
}

/// Text that isn't shown: what was deleted while changes were tracked, the
/// code behind fields, and the second version of a drawing for old programs.
const HIDDEN: [&str; 5] = ["del", "moveFrom", "instrText", "delText", "Fallback"];

#[derive(Default)]
struct Paragraph {
    text: String,
    heading: bool,
    item: bool,
}

#[derive(Default)]
struct Table {
    row: Vec<String>,
    cell: String,
}

fn read_text(xml: &str, headings: &HashSet<String>, output: &mut Output) -> Result<()> {
    // A text box is a paragraph in a paragraph, and tables can be in tables.
    let mut paragraphs: Vec<Paragraph> = Vec::new();
    let mut tables: Vec<Table> = Vec::new();
    let mut hidden = 0;
    let mut runs = 0;
    let mut in_text = false;
    // On a slide: what the text box is for.
    let mut title = false;
    let mut skipped = false;
    walk(xml, |node| {
        match node {
            Node::Start(name, _) if HIDDEN.contains(&name) => hidden += 1,
            Node::End(name) if HIDDEN.contains(&name) => hidden -= 1,
            _ if hidden > 0 => {}
            Node::Start(name, element) => match name {
                "p" => paragraphs.push(Paragraph {
                    heading: title,
                    ..Paragraph::default()
                }),
                "r" | "fld" => runs += 1,
                "t" => in_text = true,
                "pStyle" => {
                    let style = attribute(element, "val").unwrap_or_default();
                    if let Some(p) = paragraphs.last_mut() {
                        p.heading |= headings.contains(&style);
                    }
                }
                "numPr" => {
                    if let Some(p) = paragraphs.last_mut() {
                        p.item = true;
                    }
                }
                // Also the name of a tab stop, outside of a run.
                "tab" if runs > 0 => push(&mut paragraphs, "\t"),
                "br" | "cr" => push(&mut paragraphs, "\n"),
                "noBreakHyphen" => push(&mut paragraphs, "-"),
                "tbl" => tables.push(Table::default()),
                "tr" => {
                    if let Some(table) = tables.last_mut() {
                        table.row.clear();
                    }
                }
                "tc" => {
                    if let Some(table) = tables.last_mut() {
                        table.cell.clear();
                    }
                }
                "sp" => (title, skipped) = (false, false),
                "ph" => {
                    let kind = attribute(element, "type").unwrap_or_default();
                    title = matches!(kind.as_str(), "title" | "ctrTitle");
                    skipped = matches!(kind.as_str(), "sldNum" | "dt" | "ftr");
                }
                _ => {}
            },
            Node::Text(text) => {
                if in_text {
                    push(&mut paragraphs, text);
                }
            }
            Node::End(name) => match name {
                "p" => {
                    if let Some(paragraph) = paragraphs.pop() {
                        if !skipped {
                            return end_paragraph(paragraph, &mut tables, output);
                        }
                    }
                }
                "r" | "fld" => runs -= 1,
                "t" => in_text = false,
                "tc" => {
                    if let Some(table) = tables.last_mut() {
                        table.row.push(std::mem::take(&mut table.cell));
                    }
                }
                "tr" => {
                    let row = tables.last_mut().map(|t| std::mem::take(&mut t.row));
                    return end_row(row.unwrap_or_default(), &mut tables, output);
                }
                "tbl" => {
                    tables.pop();
                }
                "sp" => (title, skipped) = (false, false),
                _ => {}
            },
        }
        true
    })
}

fn push(paragraphs: &mut [Paragraph], text: &str) {
    if let Some(paragraph) = paragraphs.last_mut() {
        paragraph.text.push_str(text);
    }
}

fn add_to_cell(cell: &mut String, text: &str) {
    if !cell.is_empty() {
        cell.push('\n');
    }
    cell.push_str(text);
}

fn end_paragraph(paragraph: Paragraph, tables: &mut [Table], output: &mut Output) -> bool {
    let text = paragraph.text.trim_end();
    if text.trim().is_empty() {
        return true;
    }
    let text = if paragraph.item {
        format!("\u{2022} {text}")
    } else {
        text.to_string()
    };
    if let Some(table) = tables.last_mut() {
        add_to_cell(&mut table.cell, &text);
        return true;
    }
    output.add(if paragraph.heading {
        OfficeBlock::Heading(text)
    } else {
        OfficeBlock::Paragraph(text)
    })
}

/// The row of a table in a table becomes a line of the cell it is in.
fn end_row(row: Vec<String>, tables: &mut [Table], output: &mut Output) -> bool {
    if row.iter().all(String::is_empty) {
        return true;
    }
    if let [.., outer, _] = tables {
        add_to_cell(&mut outer.cell, &row.join("\t"));
        return true;
    }
    output.add(OfficeBlock::Row(row))
}
