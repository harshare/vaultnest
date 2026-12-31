//! Files API for Dart: what Word, PowerPoint and Excel files say.

use std::io::Write;

use vault_scan::{read_office, OfficeBlock, OfficePart};
use zeroize::Zeroizing;

use crate::api::vault::{parse_item, redacted_debug, VaultApi, VaultError};

/// Largest file that is read. It has to be in memory as a whole.
const MAX_OFFICE_FILE: u64 = 100 * 1024 * 1024;

redacted_debug!(OfficeText, OfficeSection, OfficeLine);

/// What sort of file it is.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum OfficeKind {
    /// Word.
    Text,
    /// PowerPoint. Each slide is a section.
    Slides,
    /// Excel. Each sheet is a section.
    Sheets,
}

/// What a line is.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum OfficeLineKind {
    Heading,
    Paragraph,
    /// A row of a table.
    Row,
}

/// A heading or paragraph, which has one cell, or a row of a table.
#[derive(Clone, PartialEq, Eq)]
pub struct OfficeLine {
    pub kind: OfficeLineKind,
    pub cells: Vec<String>,
}

/// A slide, a sheet, or a whole Word document.
#[derive(Clone, PartialEq, Eq)]
pub struct OfficeSection {
    /// A sheet's name.
    pub name: Option<String>,
    pub lines: Vec<OfficeLine>,
}

/// What a file says, without its layout and pictures.
#[derive(Clone, PartialEq, Eq)]
pub struct OfficeText {
    pub kind: OfficeKind,
    pub sections: Vec<OfficeSection>,
    /// Whether it says more than this.
    pub truncated: bool,
}

impl From<OfficePart> for OfficeSection {
    fn from(part: OfficePart) -> Self {
        let line = |block| {
            let (kind, cells) = match block {
                OfficeBlock::Heading(text) => (OfficeLineKind::Heading, vec![text]),
                OfficeBlock::Paragraph(text) => (OfficeLineKind::Paragraph, vec![text]),
                OfficeBlock::Row(cells) => (OfficeLineKind::Row, cells),
            };
            OfficeLine { kind, cells }
        };
        Self {
            name: part.name,
            lines: part.blocks.into_iter().map(line).collect(),
        }
    }
}

impl VaultApi {
    /// Reads a Word, PowerPoint or Excel file in the vault. Fails with
    /// [`VaultError::InvalidInput`] if it isn't one, or is damaged or too
    /// large.
    pub fn read_office(&self, id: String) -> Result<OfficeText, VaultError> {
        let id = parse_item(&id)?;
        let size = self.store.read()?.get(id)?.size;
        if size > MAX_OFFICE_FILE {
            return Err(VaultError::InvalidInput);
        }
        // With room for all of it, so that it isn't moved and left behind.
        let mut file = Zeroizing::new(Vec::with_capacity(size as usize));
        self.store.read_to(id, &mut *file as &mut dyn Write)?;
        // Without holding up a lock.
        let text = read_office(&file)?;
        // It was locked meanwhile.
        self.store.read()?.get(id)?;
        Ok(OfficeText {
            kind: match text.kind {
                vault_scan::OfficeKind::Text => OfficeKind::Text,
                vault_scan::OfficeKind::Slides => OfficeKind::Slides,
                vault_scan::OfficeKind::Sheets => OfficeKind::Sheets,
            },
            sections: text.parts.into_iter().map(Into::into).collect(),
            truncated: text.truncated,
        })
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::api::vault::{ImportOptions, ItemKind};
    use crate::platform::only_vault;

    #[test]
    fn reads_only_what_it_can_from_an_open_vault() {
        let _only = only_vault();
        let root = tempfile::tempdir().expect("tempdir");
        let api = VaultApi::open(root.path().to_string_lossy().into_owned()).expect("open");
        api.create_vault(b"secret".to_vec()).expect("create");
        api.unlock(b"secret".to_vec()).expect("unlock");
        let options = ImportOptions {
            name: "notes.docx".into(),
            kind: ItemKind::File,
            created_at: 0,
            album_id: None,
            ocr_text: None,
            thumbnail: None,
        };
        // Over a chunk of the file format.
        let data: Vec<u8> = (0..100_000u32).map(|i| i as u8).collect();
        let id = api.import_bytes(data.clone(), options).expect("import").id;

        assert!(api.read_start(id.clone(), 10) == Ok(data[..10].to_vec()));
        assert!(api.read_start(id.clone(), 70_000) == Ok(data[..70_000].to_vec()));
        assert!(api.read_start(id.clone(), u32::MAX) == Ok(data));
        assert!(api.read_office(id.clone()) == Err(VaultError::InvalidInput));

        api.lock().expect("lock");
        assert!(api.read_start(id.clone(), 10) == Err(VaultError::Locked));
        assert!(api.read_office(id) == Err(VaultError::Locked));
    }
}
