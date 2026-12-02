use super::*;
use std::{
    fs,
    io::Cursor,
    path::PathBuf,
    sync::atomic::{AtomicUsize, Ordering},
};
use tiff::decoder::{Decoder, DecodingResult};
use x3f_render::{Pixels, RenderedImage};

struct Scratch(PathBuf);
impl Scratch {
    fn new() -> Self {
        static NEXT: AtomicUsize = AtomicUsize::new(0);
        loop {
            let path = std::env::temp_dir().join(format!(
                "x3f-codec-{}-{}",
                std::process::id(),
                NEXT.fetch_add(1, Ordering::Relaxed)
            ));
            match fs::create_dir(&path) {
                Ok(()) => return Self(path),
                Err(e) if e.kind() == io::ErrorKind::AlreadyExists => continue,
                Err(e) => panic!("{e}"),
            }
        }
    }
}
impl Drop for Scratch {
    fn drop(&mut self) {
        let _ = fs::remove_dir_all(&self.0);
    }
}

fn data(w: u32, h: u32) -> Vec<u16> {
    (0..u64::from(w) * u64::from(h) * 3)
        .map(|i| (i * i * 7919 + i * 8887 + 317) as u16)
        .collect()
}
const BUDGET: usize = 8 << 20;

#[test]
fn exact_file_parity_every_profile_filter_and_codec() {
    let dir = Scratch::new();
    let (w, h) = (101, 83);
    let data = data(w, h);
    let raw = dir.0.join("rgb16");
    let temp = dir.0.join("output");
    fs::write(&raw, bytemuck::cast_slice(&data)).unwrap();
    let mut input = File::open(raw).unwrap();
    let cancel = AtomicBool::new(false);
    for profile in [
        ColorProfile::Srgb,
        ColorProfile::AdobeRgb,
        ColorProfile::ProPhotoRgb,
    ] {
        let image = || RenderedImage {
            width: w,
            height: h,
            data: Pixels::Rgb16(data.clone()),
            color_profile: profile,
            full_width: w,
            full_height: h,
            region: None,
        };
        for (mw, mh, method) in [
            (200, 200, Method::Area),
            (57, 50, Method::Nearest),
            (57, 50, Method::Bilinear),
            (57, 50, Method::Bicubic),
            (57, 50, Method::Area),
            (57, 50, Method::Lanczos3),
            (1, 1, Method::Lanczos3),
            (2, 2, Method::Area),
        ] {
            let resize = ExportResize {
                max_width: mw,
                max_height: mh,
                method,
            };
            let expected = image().resize_for_export(resize, &cancel).unwrap();
            for format in [
                Format::Tiff { compress: false },
                Format::Tiff { compress: true },
                Format::Jpeg { quality: 56 },
                Format::Jpeg { quality: 99 },
            ] {
                encode(
                    &mut input,
                    w,
                    h,
                    profile,
                    Some(resize),
                    format,
                    &temp,
                    BUDGET,
                    &cancel,
                )
                .unwrap();
                match format {
                    Format::Jpeg { quality } => assert_eq!(
                        fs::read(&temp).unwrap(),
                        expected.jpeg(quality).unwrap(),
                        "{method:?} {profile:?}"
                    ),
                    Format::Tiff { compress } => {
                        let mut decoder = Decoder::new(File::open(&temp).unwrap()).unwrap();
                        assert_eq!(
                            decoder.dimensions().unwrap(),
                            (expected.width, expected.height)
                        );
                        assert_eq!(decoder.colortype().unwrap(), tiff::ColorType::RGB(16));
                        for (tag, want) in [
                            (Tag::Compression, if compress { 8u32 } else { 1 }),
                            (Tag::Predictor, if compress { 2 } else { 1 }),
                            (Tag::Orientation, 1),
                        ] {
                            assert_eq!(decoder.get_tag_unsigned::<u32>(tag).unwrap(), want);
                        }
                        assert_eq!(
                            decoder.get_tag_u8_vec(Tag::Unknown(34675)).unwrap(),
                            profile.export_icc()
                        );
                        let DecodingResult::U16(actual) = decoder.read_image().unwrap() else {
                            panic!("not RGB16")
                        };
                        assert!(
                            actual == expected.rgb16().unwrap(),
                            "{method:?} {profile:?} {mw}x{mh}, first mismatch {:?}",
                            actual
                                .iter()
                                .zip(expected.rgb16().unwrap())
                                .position(|(a, b)| a != b)
                        );
                    }
                }
                fs::remove_file(&temp).unwrap();
            }
        }
    }
}

#[test]
fn malformed_input_budget_and_existing_output_are_rejected() {
    let dir = Scratch::new();
    let path = dir.0.join("input");
    fs::write(&path, [0; 12]).unwrap();
    let mut f = File::open(&path).unwrap();
    let out = dir.0.join("output");
    let cancel = AtomicBool::new(false);
    let mut encode_size = |w, h, budget| {
        encode(
            &mut f,
            w,
            h,
            ColorProfile::Srgb,
            None,
            Format::Jpeg { quality: 99 },
            &out,
            budget,
            &cancel,
        )
    };
    assert_eq!(
        encode_size(1, 1, BUDGET).unwrap_err().0,
        crate::X3F_ERR_INVALID
    );
    assert_eq!(
        encode_size(3, 1, BUDGET).unwrap_err().0,
        crate::X3F_ERR_INVALID
    );
    assert_eq!(
        encode_size(2, 1, 128).unwrap_err().0,
        crate::X3F_ERR_RESOURCE
    );
    assert!(!out.exists());
    fs::write(&out, "previous").unwrap();
    assert!(encode_size(2, 1, BUDGET).is_err());
    assert_eq!(fs::read(out).unwrap(), b"previous");
    assert_eq!(fs::read(path).unwrap(), [0; 12]);
}

/// Host-only stress check; writes a ~600 MB uncompressed TIFF. Keep normal unit tests small.
#[test]
#[ignore]
fn panorama_100mp_with_three_mib_budget() {
    let dir = Scratch::new();
    let (w, h) = (20_000u32, 5_000u32);
    let raw = dir.0.join("panorama.rgb16");
    let out = dir.0.join("output");
    let mut spool = File::create_new(&raw).unwrap();
    let row = data(w, 1);
    let stride = u64::from(w) * 6;
    spool.set_len(stride * u64::from(h)).unwrap();
    let marked = [0, 31, 32, 2049, h - 1];
    for y in marked {
        spool.seek(SeekFrom::Start(u64::from(y) * stride)).unwrap();
        spool.write_all(bytemuck::cast_slice(&row)).unwrap();
    }
    let mut input = File::open(raw).unwrap();
    for format in [
        Format::Tiff { compress: false },
        Format::Tiff { compress: true },
        Format::Jpeg { quality: 94 },
    ] {
        encode(
            &mut input,
            w,
            h,
            ColorProfile::Srgb,
            None,
            format,
            &out,
            3 << 20,
            &AtomicBool::new(false),
        )
        .unwrap();
        match format {
            Format::Tiff { .. } => {
                let mut dec = Decoder::new(File::open(&out).unwrap()).unwrap();
                assert_eq!(dec.dimensions().unwrap(), (w, h));
                let mut y = 0;
                for i in 0..dec.strip_count().unwrap() {
                    let DecodingResult::U16(strip) = dec.read_chunk(i).unwrap() else {
                        panic!("not RGB16")
                    };
                    for line in strip.chunks_exact(w as usize * 3) {
                        if marked.contains(&y) {
                            assert_eq!(line, row);
                        } else {
                            assert!(line.iter().all(|&v| v == 0));
                        }
                        y += 1;
                    }
                }
                assert_eq!(y, h);
            }
            Format::Jpeg { .. } => {
                let jpg = image::ImageReader::open(&out)
                    .unwrap()
                    .with_guessed_format()
                    .unwrap();
                assert_eq!(jpg.into_dimensions().unwrap(), (w, h));
            }
        }
        fs::remove_file(&out).unwrap();
    }
}

struct StopRead<'a> {
    bytes: Cursor<Vec<u8>>,
    cancel: Option<&'a AtomicBool>,
    stop: u64,
}
impl Seek for StopRead<'_> {
    fn seek(&mut self, f: SeekFrom) -> io::Result<u64> {
        self.bytes.seek(f)
    }
}
impl Read for StopRead<'_> {
    fn read(&mut self, b: &mut [u8]) -> io::Result<usize> {
        if self.bytes.position() >= self.stop {
            if let Some(c) = self.cancel {
                c.store(true, Ordering::SeqCst);
            } else {
                return Ok(0);
            }
        }
        // Positive short reads should not corrupt any row.
        let n = b.len().min(13);
        self.bytes.read(&mut b[..n])
    }
}

struct ShortWriter {
    bytes: Cursor<Vec<u8>>,
    remaining: usize,
    enospc: bool,
}
impl Write for ShortWriter {
    fn write(&mut self, b: &[u8]) -> io::Result<usize> {
        if self.enospc && self.remaining == 0 && !b.is_empty() {
            return Err(io::Error::from_raw_os_error(libc::ENOSPC));
        }
        let n = b.len().min(self.remaining).min(7);
        self.remaining -= n;
        self.bytes.write(&b[..n])
    }
    fn flush(&mut self) -> io::Result<()> {
        Ok(())
    }
}
impl Seek for ShortWriter {
    fn seek(&mut self, f: SeekFrom) -> io::Result<u64> {
        self.bytes.seek(f)
    }
}

#[test]
fn short_reads_writes_and_mid_encode_cancel_are_fallible() {
    let size = (29, 41);
    let samples = data(size.0, size.1);
    for format in [
        Format::Jpeg { quality: 94 },
        Format::Tiff { compress: false },
        Format::Tiff { compress: true },
    ] {
        for (expected, zero_write) in [
            (None, false),
            (Some(crate::X3F_ERR_IO), false),
            (Some(crate::X3F_ERR_IO), true),
            (Some(crate::X3F_ERR_CANCELLED), false),
            (Some(crate::X3F_ERR_STORAGE), false),
        ] {
            let stop = expected == Some(crate::X3F_ERR_CANCELLED);
            let fail_read = expected == Some(crate::X3F_ERR_IO) && !zero_write;
            let full = expected == Some(crate::X3F_ERR_STORAGE);
            let mut budget = Budget(BUDGET);
            let cancel = AtomicBool::new(false);
            let mut input = StopRead {
                bytes: Cursor::new(bytemuck::cast_slice(&samples).to_vec()),
                cancel: stop.then_some(&cancel),
                stop: if fail_read || stop {
                    19 * 29 * 6 + 7
                } else {
                    u64::MAX
                },
            };
            let mut output = ShortWriter {
                bytes: Cursor::new(Vec::new()),
                remaining: if full || zero_write { 600 } else { usize::MAX },
                enospc: full,
            };
            let mut rows = Rows::new(
                &mut input,
                size,
                size,
                ColorProfile::Srgb,
                None,
                &mut budget,
                BUDGET,
                &cancel,
            )
            .unwrap();
            let result = match format {
                Format::Jpeg { quality } => jpeg(&mut rows, &mut budget, &mut output, quality),
                Format::Tiff { compress } => tiff(&mut rows, &mut budget, &mut output, compress),
            };
            if let Some(code) = expected {
                assert_eq!(result.unwrap_err().0, code);
            } else {
                result.unwrap();
                output.bytes.rewind().unwrap();
                match format {
                    Format::Tiff { .. } => {
                        let DecodingResult::U16(actual) =
                            Decoder::new(output.bytes).unwrap().read_image().unwrap()
                        else {
                            panic!()
                        };
                        assert_eq!(actual, samples);
                    }
                    Format::Jpeg { .. } => assert_eq!(
                        image::load_from_memory(output.bytes.get_ref())
                            .unwrap()
                            .dimensions(),
                        size
                    ),
                }
            }
        }
    }
}
