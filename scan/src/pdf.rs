//! A PDF with one JPEG per page and nothing else: no metadata, no dates, no
//! ids and no text layer.

use zeroize::Zeroizing;

use crate::{Result, ScanError};

/// Longest side of a page in points: that of A4. A photo doesn't say how
/// large the paper is.
const LONG_SIDE: f32 = 841.89;

/// Writes the pages, in order, as a PDF. They must be colour JPEGs, as
/// [`render_page`](crate::render_page) makes them.
pub fn write_pdf<P: AsRef<[u8]>>(pages: &[P]) -> Result<Zeroizing<Vec<u8>>> {
    if pages.is_empty() {
        return Err(ScanError::NoPages);
    }
    let content: usize = pages.iter().map(|p| p.as_ref().len() + 1024).sum();
    let mut pdf = Writer {
        out: Zeroizing::new(Vec::with_capacity(content + 1024)),
        offsets: Vec::new(),
    };
    // The second line tells tools that the file isn't text.
    pdf.out.extend_from_slice(b"%PDF-1.4\n%\xE2\xE3\xCF\xD3\n");
    pdf.object("<< /Type /Catalog /Pages 2 0 R >>");
    let kids: Vec<String> = (0..pages.len())
        .map(|i| format!("{} 0 R", 3 + 3 * i))
        .collect();
    pdf.object(&format!(
        "<< /Type /Pages /Count {} /Kids [{}] >>",
        pages.len(),
        kids.join(" ")
    ));
    for (i, page) in pages.iter().enumerate() {
        let jpeg = page.as_ref();
        let (width, height) = jpeg_size(jpeg).ok_or(ScanError::Image)?;
        let scale = LONG_SIDE / width.max(height) as f32;
        let (w, h) = (width as f32 * scale, height as f32 * scale);
        let id = 3 + 3 * i;
        pdf.object(&format!(
            "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 {w:.2} {h:.2}] \
             /Contents {} 0 R /Resources << /XObject << /P {} 0 R >> >> >>",
            id + 1,
            id + 2
        ));
        pdf.stream("", format!("q {w:.2} 0 0 {h:.2} 0 0 cm /P Do Q").as_bytes());
        pdf.stream(
            &format!(
                "/Type /XObject /Subtype /Image /Width {width} /Height {height} \
                 /ColorSpace /DeviceRGB /BitsPerComponent 8 /Filter /DCTDecode "
            ),
            jpeg,
        );
    }
    Ok(pdf.finish())
}

struct Writer {
    out: Zeroizing<Vec<u8>>,
    /// Where each object starts. The first one is number 1.
    offsets: Vec<usize>,
}

impl Writer {
    fn start(&mut self) {
        self.offsets.push(self.out.len());
        let id = self.offsets.len();
        self.out
            .extend_from_slice(format!("{id} 0 obj\n").as_bytes());
    }

    fn object(&mut self, dictionary: &str) {
        self.start();
        self.out.extend_from_slice(dictionary.as_bytes());
        self.out.extend_from_slice(b"\nendobj\n");
    }

    fn stream(&mut self, entries: &str, data: &[u8]) {
        self.start();
        let len = data.len();
        self.out
            .extend_from_slice(format!("<< {entries}/Length {len} >>\nstream\n").as_bytes());
        self.out.extend_from_slice(data);
        self.out.extend_from_slice(b"\nendstream\nendobj\n");
    }

    fn finish(mut self) -> Zeroizing<Vec<u8>> {
        let start = self.out.len();
        let count = self.offsets.len() + 1;
        let mut end = format!("xref\n0 {count}\n0000000000 65535 f \n");
        for offset in &self.offsets {
            end.push_str(&format!("{offset:010} 00000 n \n"));
        }
        end.push_str(&format!(
            "trailer\n<< /Size {count} /Root 1 0 R >>\nstartxref\n{start}\n%%EOF\n"
        ));
        self.out.extend_from_slice(end.as_bytes());
        self.out
    }
}

/// Width and height of a three-colour JPEG, from its frame header.
fn jpeg_size(jpeg: &[u8]) -> Option<(u32, u32)> {
    if !jpeg.starts_with(&[0xFF, 0xD8]) {
        return None;
    }
    let mut at = 2;
    loop {
        let [0xFF, marker, high, low] = *jpeg.get(at..at + 4)? else {
            return None;
        };
        // SOF0 to SOF15, except the three in between that are other things.
        if (0xC0..=0xCF).contains(&marker) && !matches!(marker, 0xC4 | 0xC8 | 0xCC) {
            let frame = jpeg.get(at + 4..at + 10)?;
            let number = |i: usize| u32::from(u16::from_be_bytes([frame[i], frame[i + 1]]));
            let (height, width) = (number(1), number(3));
            return (frame[5] == 3 && width > 0 && height > 0).then_some((width, height));
        }
        at += 2 + usize::from(u16::from_be_bytes([high, low]));
    }
}

#[cfg(test)]
mod tests {
    use image::RgbImage;

    use super::*;
    use crate::pixels::encode;

    #[test]
    fn every_offset_points_to_its_object() {
        let pages = [
            encode(&RgbImage::new(300, 400), 80).expect("jpeg"),
            encode(&RgbImage::new(500, 200), 80).expect("jpeg"),
        ];
        let pdf = write_pdf(&pages).expect("pdf");
        for page in &pages {
            assert!(pdf.windows(page.len()).any(|w| w == page.as_slice()));
        }
        // Lossy, so an offset in the text isn't one in the file: look there.
        let tail = String::from_utf8_lossy(&pdf[pdf.len() - 400..]).into_owned();
        let start: usize = tail
            .split("startxref\n")
            .nth(1)
            .and_then(|s| s.lines().next())
            .and_then(|s| s.parse().ok())
            .expect("startxref");
        let table = std::str::from_utf8(&pdf[start..]).expect("ascii");
        let mut lines = table.lines();
        assert_eq!(lines.next(), Some("xref"));
        assert_eq!(lines.next(), Some("0 9"));
        lines.next();
        for id in 1..=8 {
            let offset: usize = lines.next().expect("entry")[..10].parse().expect("offset");
            assert!(pdf[offset..].starts_with(format!("{id} 0 obj\n").as_bytes()));
        }
        assert!(table.contains("/Root 1 0 R"));
        for metadata in [&b"/Info"[..], b"/ID", b"Date", b"/Producer"] {
            assert!(!pdf.windows(metadata.len()).any(|w| w == metadata));
        }
    }

    #[test]
    fn refuses_no_pages_and_no_jpegs() {
        assert_eq!(write_pdf::<Vec<u8>>(&[]).err(), Some(ScanError::NoPages));
        let jpeg = encode(&RgbImage::new(30, 40), 80).expect("jpeg");
        for bad in [&b"\x89PNG"[..], b"\xFF\xD8", &jpeg[..20]] {
            assert_eq!(write_pdf(&[bad]).err(), Some(ScanError::Image));
        }
    }
}
