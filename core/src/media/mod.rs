//! Media formats the in-vault camera needs, handled in memory: writing a
//! recording as MP4 ([`mp4`]) and removing the location from a photo
//! ([`location`]). No crypto here.

pub mod location;
pub mod mp4;
