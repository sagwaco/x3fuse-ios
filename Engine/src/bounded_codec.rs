//! Encode a packed native-endian RGB16 spool. The caller owns the private output
//! directory and publishes only after a successful return (including flush).
use crate::{bounded_export::check_budget, check, invalid, Error, Result, X3F_ERR_RESOURCE};
use image::{GenericImageView, ImageEncoder, Rgb};
use std::{
    cell::{Cell, RefCell},
    fs::File,
    io::{self, BufWriter, Read, Seek, SeekFrom, Write},
    ops::Range,
    path::Path,
    sync::atomic::AtomicBool,
};
use tiff::{encoder::TiffEncoder, tags::Tag};
use x3f_render::{ColorProfile, ExportResize, ResamplingMethod as Method};

#[derive(Clone, Copy)]
pub(super) enum Format {
    Jpeg { quality: u8 },
    Tiff { compress: bool },
}

struct Budget(usize);

impl Budget {
    fn charge(&mut self, bytes: usize) -> Result<()> {
        self.0 = self.0.checked_sub(bytes).ok_or_else(memory_error)?;
        Ok(())
    }

    fn reserved<T>(&mut self, n: usize) -> Result<Vec<T>> {
        self.charge(n.checked_mul(size_of::<T>()).ok_or_else(memory_error)?)?;
        let mut v = Vec::new();
        v.try_reserve_exact(n).map_err(|_| memory_error())?;
        Ok(v)
    }

    fn zeroed<T: Default + Clone>(&mut self, n: usize) -> Result<Vec<T>> {
        let mut v = self.reserved(n)?;
        v.resize(n, T::default());
        Ok(v)
    }
}

fn memory_error() -> Error {
    Error(X3F_ERR_RESOURCE, "Not enough memory for export rows".into())
}

#[allow(clippy::too_many_arguments)]
pub(super) fn encode(
    input: &mut File,
    width: u32,
    height: u32,
    profile: ColorProfile,
    resize: Option<ExportResize>,
    format: Format,
    temp: &Path,
    budget_bytes: usize,
    cancel: &AtomicBool,
) -> Result<()> {
    check_budget(budget_bytes as u64, cancel)?;
    let length = (u64::from(width) * u64::from(height)).checked_mul(6);
    if width == 0 || height == 0 || length != Some(input.metadata()?.len()) {
        return Err(invalid("Invalid packed RGB16 spool size"));
    }
    let out = resize.map_or(Ok((width, height)), |r| r.dimensions(width, height))?;
    if let Format::Jpeg { quality } = format {
        if !(1..=100).contains(&quality) || out.0.max(out.1) > 65535 {
            return Err(invalid("Invalid JPEG dimensions or quality"));
        }
    }
    let mut budget = Budget(budget_bytes);
    // Reserve headroom for the codec's own small tables, ICC, buffering and zlib state.
    budget.charge(if matches!(format, Format::Tiff { compress: true }) {
        2 << 20
    } else {
        256 << 10
    })?;
    let method = resize.filter(|_| out != (width, height)).map(|r| r.method);
    let mut rows = Rows::new(
        input,
        (width, height),
        out,
        profile,
        method,
        &mut budget,
        budget_bytes,
        cancel,
    )?;
    let mut output = BufWriter::new(File::create_new(temp)?);
    match format {
        Format::Jpeg { quality } => jpeg(&mut rows, &mut budget, &mut output, quality)?,
        Format::Tiff { compress } => tiff(&mut rows, &mut budget, &mut output, compress)?,
    }
    output.flush()?;
    check(cancel)
}

// image 0.25 samples vertically then horizontally. Keep that exact f32 operation
// order (including normalization) without retaining the intermediate raster.
#[derive(Clone, Copy)]
struct Axis {
    source: u32,
    ratio: f32,
    method: Method,
}

impl Axis {
    fn new(source: u32, dest: u32, method: Method) -> Self {
        Self {
            source,
            ratio: source as f32 / dest as f32,
            method,
        }
    }

    fn taps(self, i: u32) -> (Range<u32>, impl Fn(u32) -> f32) {
        let scale = self.ratio.max(1.);
        let center = (i as f32 + 0.5) * self.ratio;
        let radius = scale
            * match self.method {
                Method::Bilinear => 1.,
                Method::Bicubic => 2.,
                Method::Lanczos3 => 3.,
                _ => unreachable!(),
            };
        let left = ((center - radius).floor() as u32).min(self.source - 1);
        let right = ((center + radius).ceil() as u32).clamp(left + 1, self.source);
        let weight = move |j| {
            let x: f32 = (j as f32 - (center - 0.5)) / scale;
            let a = x.abs();
            match self.method {
                Method::Bilinear if a < 1. => 1. - a,
                Method::Bicubic if a < 1. => (9. * a.powi(3) - 15. * a.powi(2) + 6.) / 6.,
                Method::Bicubic if a < 2. => {
                    (-3. * a.powi(3) + 15. * a.powi(2) - 24. * a + 12.) / 6.
                }
                Method::Lanczos3 if a < 3. => {
                    let sinc = |t: f32| {
                        let p = t * std::f32::consts::PI;
                        if t == 0. {
                            1.
                        } else {
                            p.sin() / p
                        }
                    };
                    sinc(x) * sinc(x / 3.)
                }
                _ => 0.,
            }
        };
        (left..right, weight)
    }
}

struct Rows<'a, R> {
    input: &'a mut R,
    size: (u32, u32),
    out: (u32, u32),
    profile: ColorProfile,
    method: Option<Method>,
    row: Vec<u16>,
    lut: Vec<f32>,
    area: Vec<[f64; 3]>,
    vertical: Vec<[f32; 3]>,
    // For each output column, its first input column and slice of horizontal weights.
    columns: Vec<(usize, Range<usize>)>,
    weights: Vec<f32>,
    budget_bytes: usize,
    cancel: &'a AtomicBool,
}

impl<'a, R: Read + Seek> Rows<'a, R> {
    #[allow(clippy::too_many_arguments)]
    fn new(
        input: &'a mut R,
        size: (u32, u32),
        out: (u32, u32),
        profile: ColorProfile,
        method: Option<Method>,
        budget: &mut Budget,
        budget_bytes: usize,
        cancel: &'a AtomicBool,
    ) -> Result<Self> {
        let mut rows = Self {
            input,
            size,
            out,
            profile,
            method,
            row: Vec::new(),
            lut: Vec::new(),
            area: Vec::new(),
            vertical: Vec::new(),
            columns: Vec::new(),
            weights: Vec::new(),
            budget_bytes,
            cancel,
        };
        if let Some(method) = method {
            rows.row = budget.zeroed(size.0 as usize * 3)?;
            if method != Method::Nearest {
                rows.lut = budget.reserved(65536)?;
                rows.lut
                    .extend((0..=u16::MAX).map(|v| profile.decode_sample(v)));
            }
            if method == Method::Area {
                rows.area = budget.zeroed(out.0 as usize)?;
            } else if method != Method::Nearest {
                rows.vertical = budget.zeroed(size.0 as usize)?;
                rows.columns = budget.reserved(out.0 as usize)?;
                let axis = Axis::new(size.0, out.0, method);
                let mut count = 0usize;
                for x in 0..out.0 {
                    let (r, _) = axis.taps(x);
                    let end = count.checked_add(r.len()).ok_or_else(memory_error)?;
                    rows.columns.push((r.start as usize, count..end));
                    count = end;
                }
                rows.weights = budget.reserved(count)?;
                for x in 0..out.0 {
                    if x % 256 == 0 {
                        check(cancel)?;
                    }
                    let (range, weight) = axis.taps(x);
                    let start = rows.weights.len();
                    rows.weights.extend(range.map(weight));
                    let ws = &mut rows.weights[start..];
                    let sum: f32 = ws.iter().sum();
                    for w in ws {
                        *w /= sum;
                    }
                }
            }
        }
        Ok(rows)
    }

    fn read(&mut self, y: u32, dest: &mut [u16]) -> Result<()> {
        check_budget(self.budget_bytes as u64, self.cancel)?;
        let (width, height) = self.size;
        let (ow, oh) = self.out;
        let Some(method) = self.method else {
            return read_row(self.input, y, width, dest);
        };
        if method == Method::Nearest {
            let index = |i: u32, src: u32, dst: u32| {
                (((i as f32 + 0.5) * (src as f32 / dst as f32)) as u32).min(src - 1)
            };
            read_row(self.input, index(y, height, oh), width, &mut self.row)?;
            for (x, pixel) in dest.chunks_exact_mut(3).enumerate() {
                let i = 3 * index(x as u32, width, ow) as usize;
                pixel.copy_from_slice(&self.row[i..i + 3]);
            }
        } else if method == Method::Area {
            self.area.fill([0.; 3]);
            let sx = f64::from(width) / f64::from(ow);
            let sy = f64::from(height) / f64::from(oh);
            let (top, bottom) = (f64::from(y) * sy, f64::from(y + 1) * sy);
            for iy in top.floor() as u32..(bottom.ceil() as u32).min(height) {
                self.source_row(iy)?;
                let wy = bottom.min(f64::from(iy + 1)) - top.max(f64::from(iy));
                for (x, sum) in self.area.iter_mut().enumerate() {
                    let (left, right) = (x as f64 * sx, (x + 1) as f64 * sx);
                    for ix in left.floor() as u32..(right.ceil() as u32).min(width) {
                        let wx = right.min(f64::from(ix + 1)) - left.max(f64::from(ix));
                        for (c, v) in sum.iter_mut().enumerate() {
                            *v += f64::from(self.lut[self.row[3 * ix as usize + c] as usize])
                                * wx
                                * wy;
                        }
                    }
                }
            }
            for (pixel, sum) in dest.chunks_exact_mut(3).zip(&self.area) {
                pixel.copy_from_slice(
                    &sum.map(|v| self.profile.encode_sample((v / (sx * sy)) as f32)),
                );
            }
        } else {
            self.vertical.fill([0.; 3]);
            let (rows, weight) = Axis::new(height, oh, method).taps(y);
            let total: f32 = rows.clone().map(&weight).sum();
            for iy in rows {
                self.source_row(iy)?;
                let w = weight(iy) / total;
                for (dst, src) in self.vertical.iter_mut().zip(self.row.chunks_exact(3)) {
                    for c in 0..3 {
                        dst[c] += self.lut[src[c] as usize] * w;
                    }
                }
            }
            for (dst, (start, ws)) in dest.chunks_exact_mut(3).zip(&self.columns) {
                let mut sum = [0.; 3];
                for (src, &w) in self.vertical[*start..]
                    .iter()
                    .zip(&self.weights[ws.clone()])
                {
                    for c in 0..3 {
                        sum[c] += src[c] * w;
                    }
                }
                dst.copy_from_slice(&sum.map(|v| self.profile.encode_sample(v)));
            }
        }
        Ok(())
    }

    fn source_row(&mut self, y: u32) -> Result<()> {
        if y % 32 == 0 {
            check_budget(self.budget_bytes as u64, self.cancel)?;
        } else {
            check(self.cancel)?;
        }
        read_row(self.input, y, self.size.0, &mut self.row)
    }
}

fn read_row(input: &mut (impl Read + Seek), y: u32, width: u32, dest: &mut [u16]) -> Result<()> {
    input.seek(SeekFrom::Start(u64::from(y) * u64::from(width) * 6))?;
    input.read_exact(bytemuck::cast_slice_mut(dest))?;
    Ok(())
}

// image's JPEG reader cannot return errors. Latch the first failure and stop the
// encoder at its next write. Never publish the synthetic pixel used to unwind it.
struct JpegView<'a, 'b, R> {
    size: (u32, u32),
    rows: RefCell<&'a mut Rows<'b, R>>,
    cache: RefCell<Vec<u16>>,
    start: Cell<Option<u32>>,
    error: RefCell<Option<Error>>,
}

impl<R: Read + Seek> GenericImageView for JpegView<'_, '_, R> {
    type Pixel = Rgb<u8>;
    fn dimensions(&self) -> (u32, u32) {
        self.size
    }
    fn get_pixel(&self, x: u32, y: u32) -> Rgb<u8> {
        let start = y / 8 * 8;
        let stride = self.size.0 as usize * 3;
        if self.start.get() != Some(start) {
            if self.error.borrow().is_some() {
                return Rgb([0; 3]);
            }
            let mut rows = self.rows.borrow_mut();
            let mut cache = self.cache.borrow_mut();
            for (iy, line) in
                (start..self.size.1.min(start + 8)).zip(cache.chunks_exact_mut(stride))
            {
                if let Err(e) = rows.read(iy, line) {
                    *self.error.borrow_mut() = Some(e);
                    return Rgb([0; 3]);
                }
            }
            self.start.set(Some(start));
        }
        let i = (y - start) as usize * stride + x as usize * 3;
        let cache = self.cache.borrow();
        Rgb(std::array::from_fn(|c| {
            ((u32::from(cache[i + c]) + 128) / 257) as u8
        }))
    }
}

struct JpegWriter<'a, W> {
    out: &'a mut W,
    error: &'a RefCell<Option<Error>>,
    cancel: &'a AtomicBool,
}
impl<W: Write> Write for JpegWriter<'_, W> {
    fn write(&mut self, bytes: &[u8]) -> io::Result<usize> {
        if self.error.borrow().is_some() || self.cancel.load(std::sync::atomic::Ordering::Relaxed) {
            // Interrupted would make write_all retry indefinitely.
            return Err(io::Error::other("JPEG input stopped"));
        }
        self.out.write(bytes)
    }
    fn flush(&mut self) -> io::Result<()> {
        self.out.flush()
    }
}

fn jpeg<R: Read + Seek>(
    rows: &mut Rows<'_, R>,
    budget: &mut Budget,
    out: &mut impl Write,
    quality: u8,
) -> Result<()> {
    let size = rows.out;
    let icc = rows.profile.export_icc();
    let cancel = rows.cancel;
    let cache = budget.zeroed(size.0 as usize * 3 * size.1.min(8) as usize)?;
    let view = JpegView {
        size,
        rows: RefCell::new(rows),
        cache: RefCell::new(cache),
        start: Cell::new(None),
        error: RefCell::new(None),
    };
    let writer = JpegWriter {
        out,
        error: &view.error,
        cancel,
    };
    let mut encoder = image::codecs::jpeg::JpegEncoder::new_with_quality(writer, quality);
    encoder
        .set_icc_profile(icc)
        .map_err(|e| invalid(e.to_string()))?;
    let result = encoder.encode_image(&view);
    if let Some(e) = view.error.take() {
        return Err(e);
    }
    check(cancel)?;
    result.map_err(|e| match e {
        image::ImageError::IoError(e) => e.into(),
        other => invalid(other.to_string()),
    })
}

fn tiff_error(e: tiff::TiffError) -> io::Error {
    match e {
        tiff::TiffError::IoError(e) => e,
        other => io::Error::other(other),
    }
}

// tiff 0.10's uncompressed write_bytes uses Write::write, not write_all.
struct CompleteWrites<W>(W);
impl<W: Write> Write for CompleteWrites<W> {
    fn write(&mut self, b: &[u8]) -> io::Result<usize> {
        self.0.write_all(b)?;
        Ok(b.len())
    }
    fn flush(&mut self) -> io::Result<()> {
        self.0.flush()
    }
}
impl<W: Seek> Seek for CompleteWrites<W> {
    fn seek(&mut self, from: SeekFrom) -> io::Result<u64> {
        self.0.seek(from)
    }
}

struct Strip<'a, 'b, W: Write + Seek>(
    &'a mut tiff::encoder::DirectoryEncoder<'b, W, tiff::encoder::TiffKindStandard>,
);
impl<W: Write + Seek> Write for Strip<'_, '_, W> {
    fn write(&mut self, bytes: &[u8]) -> io::Result<usize> {
        self.0.write_data(bytes).map_err(tiff_error)?;
        Ok(bytes.len())
    }
    fn flush(&mut self) -> io::Result<()> {
        Ok(())
    }
}

fn tiff<R: Read + Seek>(
    rows: &mut Rows<'_, R>,
    budget: &mut Budget,
    out: &mut (impl Write + Seek),
    compress: bool,
) -> Result<()> {
    let (width, height) = rows.out;
    let count = height.div_ceil(32) as usize;
    let mut offsets: Vec<u32> = budget.reserved(count)?;
    let mut sizes: Vec<u32> = budget.reserved(count)?;
    budget.charge(count * 4)?; // write_tag temporarily copies a strip table
    let mut row: Vec<u16> = budget.zeroed(width as usize * 3)?;
    let mut enc = TiffEncoder::new(CompleteWrites(out)).map_err(tiff_error)?;
    let mut dir = enc.image_directory().map_err(tiff_error)?;
    // write_strip would bypass tiff 0.10's compression setup. Give each ZIP strip
    // its own complete zlib stream and record only the bytes actually written.
    for first in (0..height).step_by(32) {
        let offset = dir.write_data(&[] as &[u8]).map_err(tiff_error)?;
        let mut write_rows = |sink: &mut dyn Write| -> Result<()> {
            for y in first..height.min(first.saturating_add(32)) {
                rows.read(y, &mut row)?;
                if compress {
                    for i in (3..row.len()).rev() {
                        row[i] = row[i].wrapping_sub(row[i - 3]);
                    }
                }
                sink.write_all(bytemuck::cast_slice(&row))?;
            }
            Ok(())
        };
        if compress {
            let mut zip =
                flate2::write::ZlibEncoder::new(Strip(&mut dir), flate2::Compression::default());
            write_rows(&mut zip)?;
            zip.finish()?;
        } else {
            write_rows(&mut Strip(&mut dir))?;
        }
        let end = dir.write_data(&[] as &[u8]).map_err(tiff_error)?;
        // Strip byte counts exclude TIFF's word alignment padding.
        if end % 2 != 0 {
            dir.write_data(0u8).map_err(tiff_error)?;
        }
        let offset_error = |_| invalid("Export exceeds classic TIFF offsets");
        offsets.push(u32::try_from(offset).map_err(offset_error)?);
        sizes.push(u32::try_from(end - offset).map_err(offset_error)?);
    }
    dir.write_tag(Tag::ImageWidth, width).map_err(tiff_error)?;
    dir.write_tag(Tag::ImageLength, height)
        .map_err(tiff_error)?;
    dir.write_tag(Tag::RowsPerStrip, 32u32)
        .map_err(tiff_error)?;
    dir.write_tag(Tag::StripOffsets, offsets.as_slice())
        .map_err(tiff_error)?;
    dir.write_tag(Tag::StripByteCounts, sizes.as_slice())
        .map_err(tiff_error)?;
    for (tag, value) in [
        (Tag::Orientation, 1u16),
        (Tag::PhotometricInterpretation, 2),
        (Tag::SamplesPerPixel, 3),
        (Tag::PlanarConfiguration, 1),
        (Tag::ResolutionUnit, 2),
        (Tag::Compression, if compress { 8 } else { 1 }),
        (Tag::Predictor, if compress { 2 } else { 1 }),
    ] {
        dir.write_tag(tag, value).map_err(tiff_error)?;
    }
    for tag in [Tag::XResolution, Tag::YResolution] {
        dir.write_tag(tag, tiff::encoder::Rational { n: 72, d: 1 })
            .map_err(tiff_error)?;
    }
    dir.write_tag(Tag::BitsPerSample, &[16u16; 3][..])
        .map_err(tiff_error)?;
    dir.write_tag(Tag::SampleFormat, &[1u16; 3][..])
        .map_err(tiff_error)?;
    dir.write_tag(Tag::Unknown(34675), rows.profile.export_icc().as_slice())
        .map_err(tiff_error)?;
    dir.finish().map_err(tiff_error)?;
    Ok(())
}

#[cfg(test)]
#[path = "../tests/codec_cases/mod.rs"]
mod tests;
