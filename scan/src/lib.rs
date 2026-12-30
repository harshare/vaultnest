//! `vault_scan`: turns photos of documents into straight pages, reads their
//! text and writes them as a PDF. Also reads the text of Office files.
//!
//! Everything happens in memory, on the device. This crate opens no files and
//! no connections, and does no crypto: `vault_core` encrypts what it returns.
//! `tests/no_network.rs` fails if a networking crate becomes a dependency.
//!
//! Security rules (see `CLAUDE.md`): never log pixels or recognised text, and
//! keep both out of errors. Pixel buffers are zeroized when dropped.

mod detect;
mod office;
mod page;
mod pdf;
mod pixels;
mod recognise;
mod redact;
mod text;

pub use detect::find_page;
pub use office::{read_office, OfficeBlock, OfficeFile, OfficeKind, OfficePart};
pub use page::{render_page, Corners, Source, MAX_SIDE};
pub use pdf::write_pdf;
pub use recognise::{
    recognise, sensitive_areas, Classifier, DateField, DateQuestion, Day, DocumentKind, Layout,
    Mrz, Recognised, Rules, SensitiveArea, SensitiveKind,
};
pub use redact::{safe_page, Area, Stamp};
pub use text::{joined_text, TextLine, TextReader};

use thiserror::Error;

/// Errors returned by `vault_scan`. They never describe the content.
#[derive(Debug, Error, Clone, Copy, PartialEq, Eq)]
pub enum ScanError {
    /// Not a JPEG or PNG, damaged, or too large.
    #[error("image can't be decoded")]
    Image,
    /// The corners don't form a page.
    #[error("corners don't form a page")]
    Corners,
    /// Something to black out isn't on the page.
    #[error("area isn't on the page")]
    Area,
    /// A PDF needs at least one page.
    #[error("no pages")]
    NoPages,
    /// The text models couldn't run, for example for lack of memory.
    #[error("text recognition failed")]
    Model,
    /// Not a Word, PowerPoint or Excel file, damaged, or too large.
    #[error("file can't be read")]
    Office,
    /// The caller asked to stop.
    #[error("stopped")]
    Stopped,
}

/// Result alias for `vault_scan`.
pub type Result<T> = std::result::Result<T, ScanError>;
