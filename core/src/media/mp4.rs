//! Writes an MP4 from encoded video and audio, front to back.
//!
//! The usual writers go back at the end to fill in the size of the media
//! data, so they need a file they can seek in. The vault encrypts a file in
//! order and can't. This writer never goes back: the media data is split
//! into many `mdat` boxes, each written once its size is known, and the
//! index (`moov`) comes last. The result is an ordinary MP4 that players can
//! seek in, unlike a fragmented one.
//!
//! H.264 video and AAC audio only, which is what Android phones record.

use std::io::{self, Write};

use zeroize::Zeroizing;

/// Media data is written out once this much is waiting.
const BATCH: usize = 256 * 1024;
const VIDEO_TIMESCALE: u32 = 90_000;
const MOVIE_TIMESCALE: u32 = 1_000;
/// Seconds from 1904, where MP4 dates start, to 1970.
const EPOCH_1904: i64 = 2_082_844_800;

/// What the whole recording needs in its index.
pub struct Mp4Info {
    /// Unix seconds.
    pub created_at: i64,
    /// Clockwise degrees to turn the picture for viewing: 0, 90, 180 or 270.
    pub rotation: u16,
    /// ISO 6709, such as `+51.5007-000.1246/`.
    pub location: Option<Zeroizing<String>>,
    /// The picture.
    pub video: VideoTrack,
    /// The sound, if any.
    pub audio: Option<AudioTrack>,
}

impl core::fmt::Debug for Mp4Info {
    fn fmt(&self, f: &mut core::fmt::Formatter<'_>) -> core::fmt::Result {
        f.write_str("Mp4Info([REDACTED])")
    }
}

/// An H.264 track.
#[derive(Debug, Clone)]
pub struct VideoTrack {
    /// Coded width in pixels.
    pub width: u16,
    /// Coded height in pixels.
    pub height: u16,
    /// Sequence parameter set, with or without a start code.
    pub sps: Vec<u8>,
    /// Picture parameter set, with or without a start code.
    pub pps: Vec<u8>,
}

/// An AAC track.
#[derive(Debug, Clone)]
pub struct AudioTrack {
    /// Samples per second.
    pub sample_rate: u32,
    /// Number of channels.
    pub channels: u16,
    /// The AAC `AudioSpecificConfig`.
    pub config: Vec<u8>,
}

/// Which track a sample belongs to.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum TrackKind {
    /// The picture.
    Video,
    /// The sound.
    Audio,
}

/// One track's part of the index.
#[derive(Default)]
struct Samples {
    /// Presentation times in microseconds, never decreasing.
    times: Vec<i64>,
    sizes: Vec<u32>,
    /// Numbers (from 1) of the samples a player can start at.
    keyframes: Vec<u32>,
    /// Offset of each run of samples in the file, and how many it holds.
    chunks: Vec<(u64, u32)>,
}

/// Writes one recording. Call [`Mp4Writer::finish`] at the end; without it
/// the output has no index and can't be played.
///
/// Holds at most 256 KiB of media plus one sample, zeroized once written.
pub struct Mp4Writer<W> {
    output: W,
    position: u64,
    info: Mp4Info,
    video: Samples,
    audio: Samples,
    batch: Zeroizing<Vec<u8>>,
    /// Which track the batch's last sample was from, if it has any.
    last: Option<TrackKind>,
}

impl<W> core::fmt::Debug for Mp4Writer<W> {
    fn fmt(&self, f: &mut core::fmt::Formatter<'_>) -> core::fmt::Result {
        f.write_str("Mp4Writer([REDACTED])")
    }
}

fn invalid() -> io::Error {
    io::ErrorKind::InvalidInput.into()
}

impl<W: Write> Mp4Writer<W> {
    /// Writes the start of the file. Fails with
    /// [`io::ErrorKind::InvalidInput`] if a track can't be described.
    pub fn new(mut output: W, mut info: Mp4Info) -> io::Result<Self> {
        info.video.sps = first_unit(&info.video.sps)?;
        info.video.pps = first_unit(&info.video.pps)?;
        let sps_ok = (4..=0xFFFF).contains(&info.video.sps.len());
        let audio_ok = info.audio.as_ref().is_none_or(|a| {
            // Both have to fit their fields.
            (1..=100).contains(&a.config.len()) && (1..=0xFFFF).contains(&a.sample_rate)
        });
        if !sps_ok || info.video.pps.len() > 0xFFFF || !audio_ok || info.rotation % 90 != 0 {
            return Err(invalid());
        }
        let mut start = Vec::new();
        boxed(&mut start, b"ftyp", |b| {
            b.extend(b"mp42\0\0\0\0isommp42");
        });
        output.write_all(&start)?;
        Ok(Self {
            output,
            position: start.len() as u64,
            info,
            video: Samples::default(),
            audio: Samples::default(),
            batch: Zeroizing::new(Vec::with_capacity(2 * BATCH)),
            last: None,
        })
    }

    /// Adds one encoded frame, in the order the encoder made them. Video
    /// comes as Annex B (with start codes), as Android's encoders give it.
    /// `time` is in microseconds from any starting point the tracks share.
    pub fn write_sample(
        &mut self,
        track: TrackKind,
        data: &[u8],
        time: i64,
        keyframe: bool,
    ) -> io::Result<()> {
        if track == TrackKind::Audio && self.info.audio.is_none() {
            return Err(invalid());
        }
        // Each start code (3 or 4 bytes) becomes a 4-byte length.
        let need = match track {
            TrackKind::Video => nal_units(data).map(|nal| nal.len() + 4).sum(),
            TrackKind::Audio => data.len(),
        };
        if need == 0 {
            return Ok(());
        }
        if !self.batch.is_empty() && self.batch.len() + need > BATCH {
            self.flush_batch()?;
        }
        if self.batch.capacity() < need {
            // Empty here, so nothing is left behind by moving it.
            self.batch = Zeroizing::new(Vec::with_capacity(need));
        }

        // The batch goes after an 8-byte box header.
        let offset = self.position + 8 + self.batch.len() as u64;
        let samples = match track {
            TrackKind::Video => &mut self.video,
            TrackKind::Audio => &mut self.audio,
        };
        match samples.chunks.last_mut() {
            Some((_, count)) if self.last == Some(track) => *count += 1,
            _ => samples.chunks.push((offset, 1)),
        }
        let previous = samples.times.last().copied().unwrap_or(i64::MIN);
        samples.times.push(time.max(previous));
        samples
            .sizes
            .push(u32::try_from(need).map_err(|_| invalid())?);
        if keyframe {
            let number = u32::try_from(samples.sizes.len()).map_err(|_| invalid())?;
            samples.keyframes.push(number);
        }
        self.last = Some(track);

        match track {
            TrackKind::Video => {
                for nal in nal_units(data) {
                    let len = u32::try_from(nal.len()).map_err(|_| invalid())?;
                    self.batch.extend(len.to_be_bytes());
                    self.batch.extend_from_slice(nal);
                }
            }
            TrackKind::Audio => self.batch.extend_from_slice(data),
        }
        Ok(())
    }

    /// Writes what is waiting and the index, and returns the output. Fails
    /// with [`io::ErrorKind::InvalidInput`] if there was no video.
    pub fn finish(mut self) -> io::Result<W> {
        self.flush_batch()?;
        if self.video.times.is_empty() {
            return Err(invalid());
        }
        let moov = Zeroizing::new(self.index()?);
        self.output.write_all(&moov)?;
        self.output.flush()?;
        Ok(self.output)
    }

    fn flush_batch(&mut self) -> io::Result<()> {
        if self.batch.is_empty() {
            return Ok(());
        }
        let len = u32::try_from(self.batch.len() + 8).map_err(|_| invalid())?;
        self.output.write_all(&len.to_be_bytes())?;
        self.output.write_all(b"mdat")?;
        self.output.write_all(&self.batch)?;
        self.position += u64::from(len);
        self.batch.fill(0);
        self.batch.clear();
        self.last = None;
        Ok(())
    }

    fn index(&self) -> io::Result<Vec<u8>> {
        let start = [&self.video, &self.audio]
            .iter()
            .filter_map(|s| s.times.first().copied())
            .min()
            .ok_or_else(invalid)?;
        let video = Timing::new(&self.video, start, VIDEO_TIMESCALE)?;
        let audio = match &self.info.audio {
            Some(track) if !self.audio.times.is_empty() => {
                Some((track, Timing::new(&self.audio, start, track.sample_rate)?))
            }
            _ => None,
        };
        let duration = audio
            .as_ref()
            .map_or(0, |(_, timing)| timing.movie_end)
            .max(video.movie_end);
        let created = u32::try_from(self.info.created_at.saturating_add(EPOCH_1904)).unwrap_or(0);

        let mut out = Vec::new();
        boxed(&mut out, b"moov", |b| {
            boxed(b, b"mvhd", |b| {
                put32(b, &[0, created, created, MOVIE_TIMESCALE, duration]);
                put32(b, &[0x0001_0000, 0x0100_0000, 0, 0]); // speed, volume
                put32(b, &matrix(0));
                put32(b, &[0; 6]);
                put32(b, &[3]); // next free track id
            });
            let v = &self.info.video;
            track(
                b,
                1,
                created,
                &video,
                &self.video,
                &Media {
                    handler: b"vide",
                    volume: 0,
                    matrix: matrix(self.info.rotation),
                    size: [u32::from(v.width) << 16, u32::from(v.height) << 16],
                    header: &|b| boxed(b, b"vmhd", |b| put32(b, &[1, 0, 0])),
                    format: &|b| video_format(b, v),
                },
            );
            if let Some((track_info, timing)) = &audio {
                track(
                    b,
                    2,
                    created,
                    timing,
                    &self.audio,
                    &Media {
                        handler: b"soun",
                        volume: 0x0100_0000,
                        matrix: matrix(0),
                        size: [0, 0],
                        header: &|b| boxed(b, b"smhd", |b| put32(b, &[0, 0])),
                        format: &|b| audio_format(b, track_info),
                    },
                );
            }
            if let Some(location) = &self.info.location {
                boxed(b, b"udta", |b| {
                    boxed(b, b"\xA9xyz", |b| {
                        b.extend((location.len() as u16).to_be_bytes());
                        b.extend([0x15, 0xC7]); // language, as Android writes it
                        b.extend_from_slice(location.as_bytes());
                    });
                });
            }
        });
        Ok(out)
    }
}

/// When a track's samples are shown, in the units the index uses.
struct Timing {
    timescale: u32,
    /// How long after the start of the movie the track begins.
    delay: u32,
    /// Runs of samples with the same duration.
    durations: Vec<(u32, u32)>,
    total: u32,
    movie_end: u32,
}

impl Timing {
    fn new(samples: &Samples, start: i64, timescale: u32) -> io::Result<Self> {
        // Rounding each time, not each duration, so that errors don't add up.
        let scaled = |us: i64, scale: u32| -> io::Result<u32> {
            let value = i128::from(us) * i128::from(scale);
            u32::try_from((value + 500_000) / 1_000_000).map_err(|_| invalid())
        };
        let first = *samples.times.first().ok_or_else(invalid)?;
        let mut durations: Vec<(u32, u32)> = Vec::new();
        let mut total = 0;
        let mut add = |duration: u32| {
            match durations.last_mut() {
                Some((count, last)) if *last == duration => *count += 1,
                _ => durations.push((1, duration)),
            }
            total += duration;
        };
        let mut last = 0;
        for pair in samples.times.windows(2) {
            last = scaled(pair[1] - first, timescale)? - scaled(pair[0] - first, timescale)?;
            add(last);
        }
        // The last one's length isn't known; the one before is a good guess.
        add(last);
        let delay = scaled(first - start, MOVIE_TIMESCALE)?;
        let length = scaled(
            i64::from(total) * 1_000_000 / i64::from(timescale),
            MOVIE_TIMESCALE,
        )?;
        Ok(Self {
            timescale,
            delay,
            durations,
            total,
            movie_end: delay.checked_add(length).ok_or_else(invalid)?,
        })
    }
}

/// What differs between the picture's and the sound's index entries.
struct Media<'a> {
    handler: &'a [u8; 4],
    volume: u32,
    matrix: [u32; 9],
    size: [u32; 2],
    header: &'a dyn Fn(&mut Vec<u8>),
    format: &'a dyn Fn(&mut Vec<u8>),
}

fn track(
    b: &mut Vec<u8>,
    id: u32,
    created: u32,
    timing: &Timing,
    samples: &Samples,
    media: &Media<'_>,
) {
    let length = timing.movie_end - timing.delay;
    boxed(b, b"trak", |b| {
        boxed(b, b"tkhd", |b| {
            // Enabled, and part of the movie.
            put32(b, &[3, created, created, id, 0, timing.movie_end, 0, 0]);
            put32(b, &[0, media.volume]);
            put32(b, &media.matrix);
            put32(b, &media.size);
        });
        if timing.delay > 0 {
            boxed(b, b"edts", |b| {
                boxed(b, b"elst", |b| {
                    put32(b, &[0, 2]);
                    put32(b, &[timing.delay, u32::MAX, 0x0001_0000]); // nothing
                    put32(b, &[length, 0, 0x0001_0000]); // then all of it
                });
            });
        }
        boxed(b, b"mdia", |b| {
            boxed(b, b"mdhd", |b| {
                put32(b, &[0, created, created, timing.timescale, timing.total]);
                b.extend([0x55, 0xC4, 0, 0]); // language: undetermined
            });
            boxed(b, b"hdlr", |b| {
                put32(b, &[0, 0]);
                b.extend(media.handler);
                b.extend([0; 13]);
            });
            boxed(b, b"minf", |b| {
                (media.header)(b);
                boxed(b, b"dinf", |b| {
                    boxed(b, b"dref", |b| {
                        put32(b, &[0, 1]);
                        boxed(b, b"url ", |b| put32(b, &[1])); // in this file
                    });
                });
                boxed(b, b"stbl", |b| sample_table(b, timing, samples, media));
            });
        });
    });
}

fn sample_table(b: &mut Vec<u8>, timing: &Timing, samples: &Samples, media: &Media<'_>) {
    boxed(b, b"stsd", |b| {
        put32(b, &[0, 1]);
        (media.format)(b);
    });
    boxed(b, b"stts", |b| {
        put32(b, &[0, timing.durations.len() as u32]);
        for &(count, duration) in &timing.durations {
            put32(b, &[count, duration]);
        }
    });
    if media.handler == b"vide" {
        boxed(b, b"stss", |b| {
            put32(b, &[0, samples.keyframes.len() as u32]);
            put32(b, &samples.keyframes);
        });
    }
    boxed(b, b"stsc", |b| {
        // Only the chunks whose length differs from the one before.
        let mut runs: Vec<[u32; 3]> = Vec::new();
        for (i, &(_, count)) in samples.chunks.iter().enumerate() {
            if runs.last().is_none_or(|run| run[1] != count) {
                runs.push([i as u32 + 1, count, 1]);
            }
        }
        put32(b, &[0, runs.len() as u32]);
        for run in runs {
            put32(b, &run);
        }
    });
    boxed(b, b"stsz", |b| {
        put32(b, &[0, 0, samples.sizes.len() as u32]);
        put32(b, &samples.sizes);
    });
    boxed(b, b"co64", |b| {
        put32(b, &[0, samples.chunks.len() as u32]);
        for (offset, _) in &samples.chunks {
            b.extend(offset.to_be_bytes());
        }
    });
}

fn video_format(b: &mut Vec<u8>, v: &VideoTrack) {
    boxed(b, b"avc1", |b| {
        b.extend([0, 0, 0, 0, 0, 0, 0, 1]);
        put32(b, &[0; 4]);
        b.extend(v.width.to_be_bytes());
        b.extend(v.height.to_be_bytes());
        put32(b, &[0x0048_0000, 0x0048_0000, 0]); // 72 dpi
        b.extend([0, 1]); // frames per sample
        b.extend([0; 32]); // no encoder name
        b.extend([0, 0x18, 0xFF, 0xFF]); // 24-bit colour
        boxed(b, b"avcC", |b| {
            b.extend([1, v.sps[1], v.sps[2], v.sps[3], 0xFF, 0xE1]);
            b.extend((v.sps.len() as u16).to_be_bytes());
            b.extend(&v.sps);
            b.push(1);
            b.extend((v.pps.len() as u16).to_be_bytes());
            b.extend(&v.pps);
            if v.sps[1] == 100 {
                // High profile also states its format: 8-bit 4:2:0.
                b.extend([0xFD, 0xF8, 0xF8, 0]);
            }
        });
    });
}

fn audio_format(b: &mut Vec<u8>, a: &AudioTrack) {
    boxed(b, b"mp4a", |b| {
        b.extend([0, 0, 0, 0, 0, 0, 0, 1]);
        put32(b, &[0, 0]);
        b.extend(a.channels.to_be_bytes());
        b.extend([0, 16, 0, 0, 0, 0]); // bits per sample
        put32(b, &[a.sample_rate << 16]);
        boxed(b, b"esds", |b| {
            // Descriptors: tag, length, content. Lengths are below 128.
            let config = a.config.len() as u8;
            put32(b, &[0]);
            b.extend([3, 3 + 2 + 13 + 2 + config + 3, 0, 0, 0]);
            b.extend([4, 13 + 2 + config, 0x40, 0x15, 0, 0, 0]);
            put32(b, &[0, 0]); // bit rates: not stated
            b.extend([5, config]);
            b.extend(&a.config);
            b.extend([6, 1, 2]);
        });
    });
}

/// The transform for a clockwise rotation, as Android writes it.
fn matrix(rotation: u16) -> [u32; 9] {
    const ONE: u32 = 0x0001_0000;
    const MINUS: u32 = 0xFFFF_0000;
    let [a, b, c, d] = match rotation % 360 {
        90 => [0, ONE, MINUS, 0],
        180 => [MINUS, 0, 0, MINUS],
        270 => [0, MINUS, ONE, 0],
        _ => [ONE, 0, 0, ONE],
    };
    [a, b, 0, c, d, 0, 0, 0, 0x4000_0000]
}

/// Appends a box: its length, its name and what `content` writes.
fn boxed(out: &mut Vec<u8>, name: &[u8; 4], content: impl FnOnce(&mut Vec<u8>)) {
    let start = out.len();
    out.extend([0; 4]);
    out.extend(name);
    content(out);
    let len = (out.len() - start) as u32;
    out[start..start + 4].copy_from_slice(&len.to_be_bytes());
}

fn put32(out: &mut Vec<u8>, values: &[u32]) {
    for value in values {
        out.extend(value.to_be_bytes());
    }
}

/// The parts of an Annex B sample, without the start codes between them.
fn nal_units(data: &[u8]) -> impl Iterator<Item = &[u8]> {
    let mut rest = Some(match find_start_code(data) {
        // Nothing comes before the first start code but zeros.
        Some(at) if data[..at].iter().all(|&b| b == 0) => &data[at + 3..],
        _ => data,
    });
    std::iter::from_fn(move || {
        let current = rest?;
        let (unit, next) = match find_start_code(current) {
            Some(at) => (&current[..at], Some(&current[at + 3..])),
            None => (current, None),
        };
        rest = next;
        // Zeros before a start code belong to it, not to the unit.
        let end = unit.iter().rposition(|&b| b != 0).map_or(0, |i| i + 1);
        Some(&unit[..end])
    })
    .filter(|unit| !unit.is_empty())
}

fn first_unit(data: &[u8]) -> io::Result<Vec<u8>> {
    let unit = nal_units(data).next().ok_or_else(invalid)?;
    Ok(unit.to_vec())
}

fn find_start_code(data: &[u8]) -> Option<usize> {
    data.windows(3).position(|w| w == [0, 0, 1])
}

#[cfg(test)]
mod tests {
    use super::*;

    const SPS: &[u8] = &[0, 0, 0, 1, 0x67, 0x42, 0xC0, 0x1E, 0xAB];
    const PPS: &[u8] = &[0, 0, 0, 1, 0x68, 0xCE, 0x3C];

    fn info(audio: bool) -> Mp4Info {
        Mp4Info {
            created_at: 1_700_000_000,
            rotation: 90,
            location: None,
            video: VideoTrack {
                width: 640,
                height: 480,
                sps: SPS.to_vec(),
                pps: PPS.to_vec(),
            },
            audio: audio.then(|| AudioTrack {
                sample_rate: 48_000,
                channels: 1,
                config: vec![0x11, 0x88],
            }),
        }
    }

    /// The content of the box at `path`, taking the first of each name.
    fn find<'a>(mut data: &'a [u8], path: &[&[u8; 4]]) -> Option<&'a [u8]> {
        for name in path {
            data = boxes(data).into_iter().find(|(n, _)| n == *name)?.1;
        }
        Some(data)
    }

    fn boxes(mut data: &[u8]) -> Vec<([u8; 4], &[u8])> {
        let mut out = Vec::new();
        while !data.is_empty() {
            let len = u32::from_be_bytes(data[..4].try_into().expect("4")) as usize;
            out.push((data[4..8].try_into().expect("4"), &data[8..len]));
            data = &data[len..];
        }
        out
    }

    fn words(data: &[u8]) -> Vec<u32> {
        data.chunks_exact(4)
            .map(|w| u32::from_be_bytes(w.try_into().expect("4")))
            .collect()
    }

    fn tracks(file: &[u8]) -> Vec<&[u8]> {
        boxes(find(file, &[b"moov"]).expect("moov"))
            .into_iter()
            .filter(|(name, _)| name == b"trak")
            .map(|(_, content)| content)
            .collect()
    }

    /// Reads a track's samples back through its index, as a player does.
    fn samples<'a>(file: &'a [u8], trak: &[u8]) -> Vec<&'a [u8]> {
        let table = |name| words(find(trak, &[b"mdia", b"minf", b"stbl", name]).expect("table"));
        let sizes = &table(b"stsz")[3..];
        let runs = &table(b"stsc")[2..];
        let offsets = &table(b"co64")[2..];
        let mut out = Vec::new();
        for (i, offset) in offsets.chunks_exact(2).enumerate() {
            let mut at = ((offset[0] as usize) << 32) | offset[1] as usize;
            let run = runs
                .chunks_exact(3)
                .rfind(|run| run[0] as usize <= i + 1)
                .expect("run");
            for _ in 0..run[1] {
                let len = sizes[out.len()] as usize;
                out.push(&file[at..at + len]);
                at += len;
            }
        }
        assert_eq!(out.len(), sizes.len());
        out
    }

    fn frame(fill: u8, len: usize) -> Vec<u8> {
        let mut data = vec![0, 0, 0, 1, 0x65];
        data.extend(vec![fill; len]);
        data
    }

    #[test]
    fn every_sample_can_be_found_again() {
        let mut writer = Mp4Writer::new(Vec::new(), info(true)).expect("new");
        // Big enough for several batches, one of them a single huge frame.
        let lens = [1000, 200_000, 100_000, 700_000, 5, 90_000];
        for (i, len) in lens.into_iter().enumerate() {
            let time = 5_000_000 + i as i64 * 33_333;
            let fill = i as u8 + 1;
            writer
                .write_sample(TrackKind::Video, &frame(fill, len), time, i % 3 == 0)
                .expect("video");
            for part in 0..2 {
                writer
                    .write_sample(TrackKind::Audio, &[fill, part], time + 21_333, true)
                    .expect("audio");
            }
        }
        let file = writer.finish().expect("finish");

        let names: Vec<_> = boxes(&file).iter().map(|(name, _)| *name).collect();
        assert_eq!(names[0], *b"ftyp");
        assert_eq!(names[names.len() - 1], *b"moov");
        assert!(names[1..names.len() - 1].iter().all(|n| n == b"mdat"));
        assert!(names.len() > 4);

        let tracks = tracks(&file);
        let video = samples(&file, tracks[0]);
        assert_eq!(video.len(), lens.len());
        for (i, sample) in video.iter().enumerate() {
            let unit = &frame(i as u8 + 1, lens[i])[4..];
            assert_eq!(sample[..4], (unit.len() as u32).to_be_bytes());
            assert!(sample[4..] == *unit);
        }
        let audio = samples(&file, tracks[1]);
        assert_eq!(audio.len(), 2 * lens.len());
        assert_eq!(audio[3], [2, 1]);
        let stss = find(tracks[0], &[b"mdia", b"minf", b"stbl", b"stss"]).expect("stss");
        assert_eq!(words(stss), [0, 2, 1, 4]);
    }

    #[test]
    fn times_do_not_drift_and_a_late_track_is_delayed() {
        let mut writer = Mp4Writer::new(Vec::new(), info(true)).expect("new");
        for i in 0..3000 {
            writer
                .write_sample(TrackKind::Video, &frame(1, 1), i * 1_000_000 / 30, i == 0)
                .expect("video");
        }
        writer
            .write_sample(TrackKind::Audio, &[1], 250_000, true)
            .expect("audio");
        let file = writer.finish().expect("finish");
        let mvhd = words(find(&file, &[b"moov", b"mvhd"]).expect("mvhd"));
        assert_eq!(mvhd[4], 100_000); // 3000 frames at 30 fps, in ms
        let elst = words(find(tracks(&file)[1], &[b"edts", b"elst"]).expect("elst"));
        assert_eq!(elst[2..4], [250, u32::MAX]);
        assert!(find(tracks(&file)[0], &[b"edts"]).is_none());
    }

    #[test]
    fn time_never_goes_backwards() {
        let mut writer = Mp4Writer::new(Vec::new(), info(false)).expect("new");
        for time in [100_000, 50_000, 200_000] {
            writer
                .write_sample(TrackKind::Video, &frame(1, 1), time, true)
                .expect("video");
        }
        let file = writer.finish().expect("finish");
        let stts = find(tracks(&file)[0], &[b"mdia", b"minf", b"stbl", b"stts"]).expect("stts");
        assert_eq!(words(stts), [0, 2, 1, 0, 2, 9000]);
    }

    #[test]
    fn location_only_when_given() {
        let write = |location: Option<&str>| {
            let mut info = info(false);
            info.location = location.map(|l| Zeroizing::new(l.to_owned()));
            let mut writer = Mp4Writer::new(Vec::new(), info).expect("new");
            writer
                .write_sample(TrackKind::Video, &frame(1, 1), 0, true)
                .expect("video");
            writer.finish().expect("finish")
        };
        let file = write(Some("+51.5007-000.1246/"));
        let place = find(&file, &[b"moov", b"udta", b"\xA9xyz"]).expect("location");
        assert_eq!(&place[4..], b"+51.5007-000.1246/");
        assert!(find(&write(None), &[b"moov", b"udta"]).is_none());
    }

    #[test]
    fn splits_annex_b() {
        let units = |data: &'static [u8]| nal_units(data).collect::<Vec<_>>();
        assert_eq!(
            units(&[0, 0, 0, 1, 9, 16, 0, 0, 1, 6, 5, 0, 0, 0, 1, 0x65, 7]),
            [&[9, 16][..], &[6, 5], &[0x65, 7]]
        );
        assert_eq!(units(&[0x67, 1]), [&[0x67, 1]]);
        assert!(units(&[]).is_empty());
        assert!(units(&[0, 0, 0, 1]).is_empty());
    }

    #[test]
    fn rejects_what_it_cannot_describe() {
        let kind = |info| {
            Mp4Writer::new(Vec::new(), info)
                .map(|_| ())
                .expect_err("invalid")
                .kind()
        };
        let mut no_sps = info(false);
        no_sps.video.sps.clear();
        assert_eq!(kind(no_sps), io::ErrorKind::InvalidInput);
        let mut fast = info(true);
        fast.audio.as_mut().expect("audio").sample_rate = 96_000;
        assert_eq!(kind(fast), io::ErrorKind::InvalidInput);

        let mut silent = Mp4Writer::new(Vec::new(), info(false)).expect("new");
        assert!(silent
            .write_sample(TrackKind::Audio, &[1], 0, true)
            .is_err());
        assert!(silent.finish().is_err()); // no video either
    }
}
