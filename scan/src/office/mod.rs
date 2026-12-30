//! Reads what Word, PowerPoint and Excel files say: their text and tables,
//! without layout and pictures. The new formats only (`.docx`, `.pptx`,
//! `.xlsx` and their relatives), which are XML in a ZIP file.
//!
//! These files come from strangers. Nothing in them is run or looked up:
//! macros, links to other files and entities are ignored. How much a small
//! file can unpack to is limited.

mod number;
mod sheet;
#[cfg(test)]
mod tests;
mod text;

use std::io::{Cursor, Read};

use quick_xml::events::{BytesRef, BytesStart, Event};
use quick_xml::{Reader, XmlVersion};
use zeroize::Zeroizing;
use zip::ZipArchive;

use crate::{Result, ScanError};

/// Largest part of a file that is unpacked, and all of them together.
const MAX_PART: u64 = 64 * 1024 * 1024;
const MAX_UNPACKED: u64 = 160 * 1024 * 1024;
/// How much is shown. Beyond it, [`OfficeFile::truncated`] is set.
const MAX_BLOCKS: usize = 50_000;
const MAX_TEXT: usize = 4 * 1024 * 1024;

/// What sort of file it is.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum OfficeKind {
    /// Word.
    Text,
    /// PowerPoint. Each slide is a part.
    Slides,
    /// Excel. Each sheet is a part, and has only rows.
    Sheets,
}

/// A piece of text.
#[derive(Clone, PartialEq, Eq)]
pub enum OfficeBlock {
    /// A title.
    Heading(String),
    /// Anything else outside of a table.
    Paragraph(String),
    /// One row of a table.
    Row(Vec<String>),
}

/// A slide, a sheet, or a whole text document.
#[derive(Clone, Default, PartialEq, Eq)]
pub struct OfficePart {
    /// A sheet's name.
    pub name: Option<String>,
    /// What it says, from top to bottom.
    pub blocks: Vec<OfficeBlock>,
}

/// What a file says.
#[derive(Clone, PartialEq, Eq)]
pub struct OfficeFile {
    /// What sort of file it is.
    pub kind: OfficeKind,
    /// In order. A text document has one.
    pub parts: Vec<OfficePart>,
    /// Whether it says more than this.
    pub truncated: bool,
}

/// Reads a Word, PowerPoint or Excel file. Fails with [`ScanError::Office`]
/// if it is damaged, protected by a password or something else.
pub fn read_office(file: &[u8]) -> Result<OfficeFile> {
    let mut package = Package::open(file)?;
    let main = package
        .relations("")?
        .into_iter()
        .find(|r| r.kind == "officeDocument")
        .ok_or(ScanError::Office)?
        .target;
    let mut output = Output::default();
    // The main part is what its first element says it is.
    let kind = match root(&package.part(&main)?)?.as_str() {
        "document" => {
            text::read_document(&mut package, &main, &mut output)?;
            OfficeKind::Text
        }
        "presentation" => {
            text::read_slides(&mut package, &main, &mut output)?;
            OfficeKind::Slides
        }
        "workbook" => {
            sheet::read_workbook(&mut package, &main, &mut output)?;
            OfficeKind::Sheets
        }
        _ => return Err(ScanError::Office),
    };
    Ok(OfficeFile {
        kind,
        parts: output.parts,
        truncated: output.truncated,
    })
}

/// Collects what was read, up to the limits.
#[derive(Default)]
struct Output {
    parts: Vec<OfficePart>,
    blocks: usize,
    text: usize,
    truncated: bool,
}

impl Output {
    fn start_part(&mut self, name: Option<String>) {
        self.parts.push(OfficePart {
            name,
            blocks: Vec::new(),
        });
    }

    /// Returns false once there is no room for more.
    fn add(&mut self, block: OfficeBlock) -> bool {
        self.blocks += 1;
        self.text += match &block {
            OfficeBlock::Heading(text) | OfficeBlock::Paragraph(text) => text.len(),
            OfficeBlock::Row(cells) => cells.iter().map(|c| c.len() + 1).sum(),
        };
        if self.blocks > MAX_BLOCKS || self.text > MAX_TEXT {
            self.truncated = true;
        }
        if !self.truncated {
            if let Some(part) = self.parts.last_mut() {
                part.blocks.push(block);
            }
        }
        !self.truncated
    }
}

/// A link from one part of a file to another.
struct Relation {
    id: String,
    /// The last word of its type, such as `styles`.
    kind: String,
    /// The path of the other part.
    target: String,
}

struct Package<'a> {
    zip: ZipArchive<Cursor<&'a [u8]>>,
    unpacked: u64,
}

impl<'a> Package<'a> {
    fn open(file: &'a [u8]) -> Result<Self> {
        let zip = ZipArchive::new(Cursor::new(file)).map_err(|_| ScanError::Office)?;
        Ok(Self { zip, unpacked: 0 })
    }

    /// Unpacks one part. What the file says about its size isn't trusted.
    fn part(&mut self, path: &str) -> Result<Zeroizing<String>> {
        let limit = MAX_PART.min(MAX_UNPACKED - self.unpacked);
        let entry = self.zip.by_name(path).map_err(|_| ScanError::Office)?;
        let mut bytes = Zeroizing::new(Vec::new());
        entry
            .take(limit + 1)
            .read_to_end(&mut bytes)
            .map_err(|_| ScanError::Office)?;
        if bytes.len() as u64 > limit {
            return Err(ScanError::Office);
        }
        self.unpacked += bytes.len() as u64;
        decode(&bytes)
    }

    fn has(&self, path: &str) -> bool {
        self.zip.index_for_name(path).is_some()
    }

    /// The links of a part, or those of the whole file for "".
    fn relations(&mut self, of: &str) -> Result<Vec<Relation>> {
        let (folder, name) = of.rsplit_once('/').unwrap_or(("", of));
        let path = if folder.is_empty() {
            format!("_rels/{name}.rels")
        } else {
            format!("{folder}/_rels/{name}.rels")
        };
        let mut relations = Vec::new();
        if !self.has(&path) {
            return Ok(relations);
        }
        walk(&self.part(&path)?, |node| {
            if let Node::Start("Relationship", element) = node {
                let outside = attribute(element, "TargetMode").as_deref() == Some("External");
                if let (Some(id), Some(kind), Some(target), false) = (
                    attribute(element, "Id"),
                    attribute(element, "Type"),
                    attribute(element, "Target"),
                    outside,
                ) {
                    relations.push(Relation {
                        id,
                        kind: kind.rsplit('/').next().unwrap_or_default().to_string(),
                        target: resolve(folder, &target),
                    });
                }
            }
            true
        })?;
        Ok(relations)
    }

    /// The part of this kind that `of` links to, unpacked, if there is one.
    fn related(&mut self, relations: &[Relation], kind: &str) -> Option<Zeroizing<String>> {
        let target = &relations.iter().find(|r| r.kind == kind)?.target;
        self.part(target).ok()
    }
}

/// XML is UTF-8 unless it starts with a byte order mark.
fn decode(bytes: &[u8]) -> Result<Zeroizing<String>> {
    let utf16 = |read: fn([u8; 2]) -> u16| {
        let units = bytes[2..].as_chunks().0.iter().map(|unit| read(*unit));
        char::decode_utf16(units).collect::<std::result::Result<String, _>>()
    };
    let text = match bytes {
        [0xff, 0xfe, ..] => utf16(u16::from_le_bytes).map_err(|_| ScanError::Office)?,
        [0xfe, 0xff, ..] => utf16(u16::from_be_bytes).map_err(|_| ScanError::Office)?,
        [0xef, 0xbb, 0xbf, rest @ ..] => String::from_utf8_lossy(rest).into_owned(),
        _ => String::from_utf8_lossy(bytes).into_owned(),
    };
    Ok(Zeroizing::new(text))
}

/// The path that `target` means, seen from `folder`.
fn resolve(folder: &str, target: &str) -> String {
    let base = if target.starts_with('/') { "" } else { folder };
    let mut path: Vec<&str> = Vec::new();
    for step in base.split('/').chain(target.split('/')) {
        match step {
            "" | "." => {}
            ".." => {
                path.pop();
            }
            step => path.push(step),
        }
    }
    path.join("/")
}

/// A step through an XML file. Names are without their namespace, which
/// differs between the two versions of these formats.
enum Node<'a> {
    Start(&'a str, &'a BytesStart<'a>),
    Text(&'a str),
    End(&'a str),
}

/// Calls `visit` with every step until it returns false.
fn walk(xml: &str, mut visit: impl FnMut(Node) -> bool) -> Result<()> {
    let mut reader = Reader::from_str(xml);
    loop {
        let go_on = match reader.read_event().map_err(|_| ScanError::Office)? {
            Event::Start(e) => visit(Node::Start(e.local_name().as_ref(), &e)),
            Event::Empty(e) => {
                visit(Node::Start(e.local_name().as_ref(), &e))
                    && visit(Node::End(e.local_name().as_ref()))
            }
            Event::End(e) => visit(Node::End(e.local_name().as_ref())),
            Event::Text(e) => visit(Node::Text(&e.xml10_content())),
            Event::CData(e) => visit(Node::Text(&e.xml10_content())),
            Event::GeneralRef(e) => match character(&e) {
                Some(c) => visit(Node::Text(c.encode_utf8(&mut [0; 4]))),
                None => true,
            },
            Event::Eof => return Ok(()),
            _ => true,
        };
        if !go_on {
            return Ok(());
        }
    }
}

/// Only what XML itself defines. Others could make a small file huge.
fn character(reference: &BytesRef) -> Option<char> {
    match &**reference {
        "amp" => Some('&'),
        "lt" => Some('<'),
        "gt" => Some('>'),
        "quot" => Some('"'),
        "apos" => Some('\''),
        _ => reference.resolve_char_ref().ok().flatten(),
    }
}

fn attribute(element: &BytesStart, name: &str) -> Option<String> {
    element
        .attributes()
        .filter_map(std::result::Result::ok)
        .find(|a| a.key.local_name().as_ref() == name)
        .and_then(|a| a.normalized_value(XmlVersion::Implicit1_0).ok())
        .map(|value| value.into_owned())
}

/// The name of the first element.
fn root(xml: &str) -> Result<String> {
    let mut name = None;
    walk(xml, |node| {
        if let Node::Start(element, _) = node {
            name = Some(element.to_string());
        }
        name.is_none()
    })?;
    name.ok_or(ScanError::Office)
}
