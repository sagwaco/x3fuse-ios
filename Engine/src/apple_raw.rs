//! Linear sRGB from Apple's decoders. Swift validates the source type and full-area geometry.
use super::*;
use serde::Deserialize;
use std::io::{Seek, SeekFrom};
use x3f_core::{SceneLinearImage, WhiteBalanceCalibration};

#[derive(Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
struct Metadata {
    width: u32,
    height: u32,
    #[serde(default)]
    original_width: Option<u32>,
    #[serde(default)]
    original_height: Option<u32>,
    default_user_crop: Option<[f64; 4]>,
    orientation: u16,
    source_revision: String,
    decoder_identity: String,
    baseline_exposure: f64,
    as_shot_temperature: f32,
    #[serde(default)]
    as_shot_tint: f32,
    prepared_white_balance: Option<WhiteBalance>,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct WhiteBalance {
    temperature: f32,
    tint: f32,
}

pub(super) fn valid_white_balance(temperature: f32, tint: f32) -> bool {
    (2000.0..=50000.0).contains(&temperature) && (-150.0..=150.0).contains(&tint)
}

// DNG edges are relative to DefaultCrop in sensor order. The recipe uses the
// EXIF-oriented, top-left frame; its own rotation is applied after the crop.
fn user_crop(edges: Option<[f64; 4]>, orientation: u16, kind: Kind) -> Result<Option<Crop>> {
    let Some([t, l, b, r]) = edges else {
        return Ok(None);
    };
    if kind != Kind::Dng || ![t, l, b, r].iter().all(|v| (0.0..=1.).contains(v)) || t >= b || l >= r
    {
        return Err(invalid("Invalid DNG default user crop"));
    }
    if [t, l, b, r] == [0., 0., 1., 1.] {
        return Ok(None);
    }
    let (w, h) = (r - l, b - t);
    let (x, y, width, height) = match orientation {
        1 => (l, t, w, h),
        2 => (1. - r, t, w, h),
        3 => (1. - r, 1. - b, w, h),
        4 => (l, 1. - b, w, h),
        5 => (t, l, h, w),
        6 => (1. - b, l, h, w),
        7 => (1. - b, 1. - r, h, w),
        8 => (t, 1. - r, h, w),
        _ => return Err(invalid("Invalid DNG orientation")),
    };
    let crop = Crop {
        x: x as f32,
        y: y as f32,
        width: width as f32,
        height: height as f32,
    };
    crop.validate().map_err(invalid)?;
    Ok(Some(crop))
}

pub(crate) fn valid_identity(value: &str) -> bool {
    decoder_kind(value).is_some()
}

fn decoder_kind(value: &str) -> Option<Kind> {
    if value.len() > 256 || !value.bytes().all(|c| c.is_ascii_graphic()) {
        return None;
    }
    let (family, rest) = value.split_once(':')?;
    if family == "apple-imageio-v1" {
        return matches!(
            rest,
            "public.jpeg" | "public.png" | "public.tiff" | "public.heif" | "public.heic"
        )
        .then_some(Kind::Photo);
    }
    let (os, decoder) = rest.split_once(':')?;
    if os.is_empty() || decoder.is_empty() {
        return None;
    }
    match family {
        "apple-raw-v1" => Some(Kind::Dng),
        "apple-camera-raw-v1" => {
            let (uti, version) = decoder.split_once(':')?;
            (!uti.is_empty()
                && uti != "com.adobe.raw-image"
                && !version.is_empty()
                && !version.ends_with(".dng"))
            .then_some(Kind::CameraRaw)
        }
        _ => None,
    }
}

// The pixels use RGB coordinates, so the camera matrix is identity. XYZ maps to
// linear sRGB; [1,1,1] leaves the decoder's applied white balance unchanged.
pub(super) fn calibration() -> WhiteBalanceCalibration {
    WhiteBalanceCalibration {
        camera_to_rgb: [1., 0., 0., 0., 1., 0., 0., 0., 1.],
        xyz_to_camera: [
            3.2404542, -1.5371385, -0.4985314, -0.9692660, 1.8760108, 0.0415560, 0.0556434,
            -0.2040259, 1.0572252,
        ],
        as_shot_neutral: [1.; 3],
    }
}

/// Check the TIFF signature and the IFD0 DNGVersion without decoding RAW data.
fn check_source_format(
    path: &Path,
    kind: Kind,
    identity: &str,
    original: (u32, u32),
) -> Result<()> {
    let mut file = fs::File::open(path)?;
    let mut header = [0; 8];
    file.read_exact(&mut header)?;
    let tiff = matches!(&header[..4], b"II\x2a\0" | b"MM\0\x2a");
    let jpeg = header.starts_with(b"\xff\xd8\xff");
    let png = &header == b"\x89PNG\r\n\x1a\n";
    if kind != Kind::Dng {
        let ext = path
            .extension()
            .and_then(|s| s.to_str())
            .unwrap_or_default()
            .to_ascii_lowercase();
        let valid = match kind {
            Kind::Photo => match identity.rsplit(':').next() {
                Some("public.jpeg") => jpeg,
                Some("public.png") => png,
                Some("public.tiff") => tiff || matches!(&header[..4], b"II\x2b\0" | b"MM\0\x2b"),
                Some("public.heic" | "public.heif") => &header[4..8] == b"ftyp",
                _ => false,
            },
            // Swift proves the camera-specific UTI and obtains pixels only through CIRAWFilter.
            Kind::CameraRaw => !jpeg && !png && !matches!(&header[..4], b"FOVb" | b"FOVi"),
            _ => false,
        };
        if !valid || ext.is_empty() || matches!(ext.as_str(), "dng" | "x3f" | "x3i") {
            return Err(invalid("Decoder does not match the source format"));
        }
        if !tiff {
            return Ok(());
        }
    }
    let little = match &header[..4] {
        b"II\x2a\0" => true,
        b"MM\0\x2a" => false,
        _ => return Err(invalid("Apple RAW source must be a classic TIFF DNG")),
    };
    let u16_at = |b: [u8; 2]| {
        if little {
            u16::from_le_bytes(b)
        } else {
            u16::from_be_bytes(b)
        }
    };
    let u32_at = |b: [u8; 4]| {
        if little {
            u32::from_le_bytes(b)
        } else {
            u32::from_be_bytes(b)
        }
    };
    let offset = u64::from(u32_at(header[4..8].try_into().unwrap()));
    if offset < 8 || offset > file.metadata()?.len().saturating_sub(2) {
        return Err(invalid("Invalid DNG directory"));
    }
    file.seek(SeekFrom::Start(offset))?;
    let mut count = [0; 2];
    file.read_exact(&mut count)?;
    let count = u64::from(u16_at(count));
    if offset + 2 + count * 12 + 4 > file.metadata()?.len() {
        return Err(invalid("Truncated DNG directory"));
    }
    let mut found = false;
    let mut dimensions = (0, 0);
    let mut not_full_photo = false;
    for _ in 0..count {
        let mut entry = [0; 12];
        file.read_exact(&mut entry)?;
        let tag = u16_at(entry[..2].try_into().unwrap());
        if kind == Kind::Photo
            && matches!(tag, 254..=257 | 262)
            && u32_at(entry[4..8].try_into().unwrap()) == 1
        {
            let value = match u16_at(entry[2..4].try_into().unwrap()) {
                3 => u32::from(u16_at(entry[8..10].try_into().unwrap())),
                4 => u32_at(entry[8..12].try_into().unwrap()),
                _ => continue,
            };
            match tag {
                256 => dimensions.0 = value,
                257 => dimensions.1 = value,
                254 if value & 1 != 0 => not_full_photo = true, // NewSubfileType: reduced image
                255 if value == 2 => not_full_photo = true,     // legacy SubfileType
                262 if matches!(value, 32803 | 34892) => not_full_photo = true, // CFA or LinearRaw
                _ => (),
            }
        }
        if tag == 50706 {
            if kind != Kind::Dng
                || found
                || u16_at(entry[2..4].try_into().unwrap()) != 1
                || u32_at(entry[4..8].try_into().unwrap()) != 4
                || entry[8] != 1
                || entry[9] > 7
            {
                return Err(invalid("Unsupported DNGVersion"));
            }
            found = true;
        }
    }
    // ImageIO omits SubfileType from its properties. Do not label a reduced IFD0 as the original.
    if not_full_photo && dimensions == original {
        return Err(invalid(
            "The selected TIFF image is a preview or sensor plane, not a full photo",
        ));
    }
    if kind == Kind::Dng && !found {
        return Err(invalid("Source has no DNGVersion"));
    }
    Ok(())
}

pub(super) fn apple_pixel_count(width: u32, height: u32) -> Result<usize> {
    (width as usize)
        .checked_mul(height as usize)
        .filter(|&n| (1..=100_000_000).contains(&n))
        .ok_or_else(|| invalid("Apple image dimensions must be 1..100,000,000 pixels"))
}

fn metadata_session(
    path: &Path,
    json: &str,
    cancel: &AtomicBool,
) -> Result<(Session, SceneLinearImage)> {
    if json.len() > 4096 {
        return Err(invalid("Apple RAW metadata is too large"));
    }
    let m: Metadata = serde_json::from_str(json).map_err(|e| invalid(format!("Apple RAW: {e}")))?;
    apple_pixel_count(m.width, m.height)?;
    let original = match (m.original_width, m.original_height) {
        (None, None) => (m.width, m.height),
        (Some(w), Some(h)) if w >= m.width && h >= m.height => {
            apple_pixel_count(w, h)?;
            (w, h)
        }
        _ => return Err(invalid("Invalid Apple RAW original dimensions")),
    };
    let kind = decoder_kind(&m.decoder_identity)
        .ok_or_else(|| invalid("Unknown image decoder identity"))?;
    if !(1..=8).contains(&m.orientation)
        || !m.baseline_exposure.is_finite()
        || !m.as_shot_temperature.is_finite()
        || m.as_shot_temperature <= 0.
        || !m.as_shot_tint.is_finite()
        || m.prepared_white_balance
            .as_ref()
            .is_some_and(|wb| kind == Kind::Photo || !valid_white_balance(wb.temperature, wb.tint))
        || m.source_revision.len() != 64
        || !m
            .source_revision
            .bytes()
            .all(|b| b.is_ascii_digit() || (b'a'..=b'f').contains(&b))
    {
        return Err(invalid("Invalid Apple RAW metadata"));
    }
    let crop = user_crop(m.default_user_crop, m.orientation, kind)?;
    if crop.is_some() != m.decoder_identity.ends_with(":user-crop-v1") {
        return Err(invalid("DNG user crop does not match the decoder identity"));
    }
    if !fs::metadata(path)?.is_file() {
        return Err(invalid("Apple RAW source must be a regular file"));
    }
    let stamp = Stamp::read(path)?;
    check_source_format(path, kind, &m.decoder_identity, original)?;
    if sha256(path, cancel)? != m.source_revision || Stamp::read(path)? != stamp {
        return Err(Error(
            X3F_ERR_CONFLICT,
            "Apple RAW source changed during decode".into(),
        ));
    }
    let default = EditRecipe {
        crop,
        film: None,
        denoise: 0,
        sharpen: 50.,
        seed: u32::from_str_radix(&m.source_revision[..8], 16).unwrap_or(0),
        ..Default::default()
    };
    let size = if (5..=8).contains(&m.orientation) {
        (original.1, original.0)
    } else {
        original
    };
    let logical_dimensions = (original != (m.width, m.height)).then_some(original);
    let session = Session {
        path: path.into(),
        sfd_required_bytes: None,
        kind,
        revision: m.source_revision,
        profiles: Default::default(),
        prepared_key: scene_key(&default),
        default,
        size,
        as_shot: (m.as_shot_temperature, m.as_shot_tint),
        prepared_apple_wb: m.prepared_white_balance.map(|wb| (wb.temperature, wb.tint)),
        prepared: None,
        apple_orientation: Some(m.orientation),
        stamp,
        decoder_identity: Some(m.decoder_identity),
        logical_dimensions,
    };
    session.check_recipe(&session.default)?;
    let scene = SceneLinearImage {
        data: Vec::new(),
        width: m.width,
        height: m.height,
        orientation: m.orientation,
        white_balance: calibration(),
        color_mode_calibration: None,
    };
    Ok((session, scene))
}

/// # Safety
/// See the public header. No pixel storage or GPU device is created.
#[no_mangle]
pub unsafe extern "C" fn x3f_session_open_apple_metadata(
    source_path: *const c_char,
    metadata_json: *const c_char,
    cancel: *const X3fCancel,
    out: *mut *mut X3fSession,
    error: *mut *mut c_char,
) -> i32 {
    ffi(error, || {
        if out.is_null() {
            return Err(invalid("out is NULL"));
        }
        // SAFETY: the caller provides a writable output.
        unsafe {
            *out = ptr::null_mut();
        }
        let none = AtomicBool::new(false);
        let cancel = token(cancel, &none);
        check(cancel)?;
        // SAFETY: the caller provides NUL-terminated strings or NULL.
        let path = Path::new(unsafe { text(source_path, "source_path") }?);
        let json = unsafe { text(metadata_json, "metadata_json") }?;
        let (session, _) = metadata_session(path, json, cancel)?;
        session.check_full_resolution()?;
        // SAFETY: out was checked and owns the new session after return.
        unsafe {
            *out = Box::into_raw(Box::new(X3fSession(Mutex::new(session))));
        }
        Ok(())
    })
}

/// # Safety
/// See the public header. The buffer is borrowed only for this call.
#[no_mangle]
pub unsafe extern "C" fn x3f_session_open_apple_raw(
    source_path: *const c_char,
    rgba: *const f32,
    float_count: usize,
    metadata_json: *const c_char,
    cancel: *const X3fCancel,
    out: *mut *mut X3fSession,
    error: *mut *mut c_char,
) -> i32 {
    ffi(error, || {
        if out.is_null() {
            return Err(invalid("out is NULL"));
        }
        // SAFETY: the caller provides a writable output.
        unsafe {
            *out = ptr::null_mut();
        }
        let none = AtomicBool::new(false);
        let cancel = token(cancel, &none);
        check(cancel)?;
        // SAFETY: the caller provides NUL-terminated strings or NULL.
        let path = Path::new(unsafe { text(source_path, "source_path") }?);
        let json = unsafe { text(metadata_json, "metadata_json") }?;
        let (mut session, mut scene) = metadata_session(path, json, cancel)?;
        let pixels = apple_pixel_count(scene.width, scene.height)?;
        if float_count
            != pixels
                .checked_mul(4)
                .ok_or_else(|| invalid("RGBA size overflow"))?
            || float_count > isize::MAX as usize / std::mem::size_of::<f32>()
            || rgba.is_null()
            || !(rgba as usize).is_multiple_of(std::mem::align_of::<f32>())
        {
            return Err(invalid("Invalid Apple RAW metadata or RGBA buffer"));
        }
        let mut data = Vec::new();
        data.try_reserve_exact(pixels * 3).map_err(|_| {
            Error(
                X3F_ERR_RESOURCE,
                "Cannot allocate Apple RAW RGB buffer".into(),
            )
        })?;
        // SAFETY: count, alignment and size are checked. The caller guarantees
        // that this many initialized floats remain readable for this call.
        let rgba = unsafe { std::slice::from_raw_parts(rgba, float_count) };
        for chunk in rgba.chunks(4 * 4096) {
            check(cancel)?;
            for p in chunk.as_chunks::<4>().0 {
                if p[3] != 1. || p[..3].iter().any(|c| !c.is_finite()) {
                    return Err(invalid("Apple RAW pixels must be finite with alpha one"));
                }
                data.extend_from_slice(&p[..3]);
            }
        }
        scene.data = data;
        session.prepared = Some(PreparedImage::new(scene, cancel)?.with_dng_source(false));
        check(cancel)?;
        session.verify_revision(cancel)?;
        // SAFETY: out was checked and owns the new session after return.
        unsafe {
            *out = Box::into_raw(Box::new(X3fSession(Mutex::new(session))));
        }
        Ok(())
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::{json, Value};

    struct Fixture(PathBuf);
    impl Fixture {
        fn new(name: &str) -> Self {
            let path =
                std::env::temp_dir().join(format!("apple-raw-{}-{name}.dng", std::process::id()));
            // A TIFF IFD0 with the required four-byte DNGVersion.
            fs::write(
                &path,
                [
                    b'I', b'I', 42, 0, 8, 0, 0, 0, 1, 0, 0x12, 0xc6, 1, 0, 4, 0, 0, 0, 1, 4, 0, 0,
                    0, 0, 0, 0,
                ],
            )
            .unwrap();
            Self(path)
        }
        fn metadata(&self) -> Value {
            json!({"width":2,"height":2,"orientation":1,
                "sourceRevision":sha256(&self.0,&AtomicBool::new(false)).unwrap(),
                "decoderIdentity":"apple-raw-v1:27.0-build:8.dng",
                "baselineExposure":0.,"asShotTemperature":6500.})
        }
        fn open(&self, pixels: &[f32], metadata: Value) -> std::result::Result<Session, i32> {
            let path = CString::new(self.0.to_str().unwrap()).unwrap();
            let meta = CString::new(metadata.to_string()).unwrap();
            let mut out = ptr::null_mut();
            let mut error = ptr::null_mut();
            let status = unsafe {
                x3f_session_open_apple_raw(
                    path.as_ptr(),
                    pixels.as_ptr(),
                    pixels.len(),
                    meta.as_ptr(),
                    ptr::null(),
                    &mut out,
                    &mut error,
                )
            };
            if status != X3F_OK {
                assert!(out.is_null());
                unsafe {
                    x3f_string_free(error);
                }
                return Err(status);
            }
            Ok(unsafe { Box::from_raw(out) }.0.into_inner().unwrap())
        }
    }
    impl Drop for Fixture {
        fn drop(&mut self) {
            let _ = fs::remove_file(&self.0);
        }
    }
    fn rgba() -> Vec<f32> {
        [0.1, 0.2, 0.4, 1.].repeat(4)
    }

    #[test]
    fn dng_user_crop_is_editable_in_oriented_logical_coordinates() {
        let f = Fixture::new("user-crop");
        let mut meta = f.metadata();
        meta["width"] = json!(8);
        meta["height"] = json!(16);
        meta["defaultUserCrop"] = json!([0.125, 0.25, 0.625, 0.5]);
        meta["decoderIdentity"] = json!("apple-raw-v1:test:8.dng:user-crop-v1");
        let pixels = [0.1, 0.2, 0.4, 1.].repeat(8 * 16);
        for (index, (x, y)) in [
            (0.25, 0.125),
            (0.5, 0.125),
            (0.5, 0.375),
            (0.25, 0.375),
            (0.125, 0.25),
            (0.375, 0.25),
            (0.375, 0.5),
            (0.125, 0.5),
        ]
        .into_iter()
        .enumerate()
        {
            meta["orientation"] = json!(index + 1);
            let mut session = f.open(&pixels, meta.clone()).unwrap();
            let (width, height) = if index < 4 { (0.25, 0.5) } else { (0.5, 0.25) };
            assert_eq!(
                session.default.crop,
                Some(Crop {
                    x,
                    y,
                    width,
                    height
                })
            );
            let full = if index < 4 { (8, 16) } else { (16, 8) };
            let cropped = if index < 4 { (2, 8) } else { (8, 2) };
            assert_eq!(session.size, full);
            let mut recipe = session.default.clone();
            for (crop, rotation, expected) in [
                (recipe.crop, 0, cropped),
                (recipe.crop, 1, (cropped.1, cropped.0)),
                (None, 0, full),
            ] {
                recipe.crop = crop;
                recipe.rotation = rotation;
                let (_, w, h) = session
                    .render(&edits::canonical(&recipe), 32, &AtomicBool::new(false))
                    .unwrap();
                assert_eq!((w, h), expected);
                assert_eq!(session.edited(&recipe), crop.is_none() || rotation != 0);
            }
            let mut proxy = meta.clone();
            proxy["width"] = json!(4);
            proxy["height"] = json!(8);
            proxy["originalWidth"] = json!(8);
            proxy["originalHeight"] = json!(16);
            let proxy = f.open(&pixels[..4 * 8 * 4], proxy).unwrap();
            assert_eq!(proxy.size, full);
            assert_eq!(proxy.default, session.default);
        }
    }

    #[test]
    fn dng_user_crop_rejects_invalid_edges_and_preserves_uncropped_defaults() {
        let f = Fixture::new("user-crop-bounds");
        let mut m = f.metadata();
        let old = f.open(&rgba(), m.clone()).unwrap();
        m["defaultUserCrop"] = json!([0., 0., 1., 1.]);
        let full = f.open(&rgba(), m.clone()).unwrap();
        assert!(full.default.crop.is_none());
        assert_eq!(full.default, old.default);
        assert_eq!(full.decoder_identity, old.decoder_identity);
        m["decoderIdentity"] = json!("apple-raw-v1:test:8.dng:user-crop-v1");
        for edges in [
            json!([0., 0., 1., 1.]),
            json!([0., 0., 1.]),
            json!([0., 1., 1., 0.]),
            json!([0.2, 0., 0.2, 1.]),
            json!([0., -0.1, 1., 1.]),
            json!([0., 0., 1.1, 1.]),
        ] {
            m["defaultUserCrop"] = edges;
            assert_eq!(f.open(&rgba(), m.clone()).err(), Some(X3F_ERR_INVALID));
        }
        assert!(user_crop(Some([0., 0., 0.25, 1.]), 1, Kind::CameraRaw).is_err());
        assert!(user_crop(Some([0., 0., 0.25, 1.]), 1, Kind::Photo).is_err());
    }

    #[test]
    fn full_and_reduced_render_keep_effect_geometry() {
        let f = Fixture::new("effects");
        let mut meta = f.metadata();
        meta["width"] = json!(63);
        meta["height"] = json!(47);
        meta["orientation"] = json!(6);
        let mut full = f
            .open(&[0.1, 0.2, 0.4, 1.].repeat(63 * 47), meta.clone())
            .unwrap();
        meta["originalWidth"] = json!(63);
        meta["originalHeight"] = json!(47);
        meta["width"] = json!(32);
        meta["height"] = json!(24);
        let mut proxy = f.open(&[0.1, 0.2, 0.4, 1.].repeat(32 * 24), meta).unwrap();
        let recipe = EditRecipe {
            rotation: 1,
            straighten: 7.,
            pitch: 9.,
            yaw: -4.,
            crop: Some(Crop {
                x: 0.13,
                y: 0.21,
                width: 0.67,
                height: 0.53,
            }),
            effects: Some(x3f_render::EffectsSettings {
                grain: true,
                halation: true,
                ..Default::default()
            }),
            ..full.default.clone()
        };
        let json = edits::canonical(&recipe);
        let options = RenderOptions {
            max_dimension: Some(12),
            rgba8: true,
            ..Default::default()
        };
        let cancel = AtomicBool::new(false);
        let a = full.render_with(&json, options, &cancel).unwrap();
        let b = proxy.render_with(&json, options, &cancel).unwrap();
        let baseline = full
            .render_with(
                &edits::canonical(&EditRecipe {
                    effects: None,
                    ..recipe.clone()
                }),
                options,
                &cancel,
            )
            .unwrap();
        assert_ne!(a.data, baseline.data);
        assert_eq!(
            (a.width, a.height, a.full_width, a.full_height),
            (b.width, b.height, b.full_width, b.full_height)
        );
        let (Pixels::Rgba8(a), Pixels::Rgba8(b)) = (a.data, b.data) else {
            panic!("Expected previews")
        };
        assert_eq!(&a[..FRAME_HEADER], &b[..FRAME_HEADER]);
        assert!(a[FRAME_HEADER..]
            .iter()
            .zip(&b[FRAME_HEADER..])
            .all(|(a, b)| a.abs_diff(*b) <= 1));
    }

    #[test]
    fn proxy_metadata_documents_and_export_contract() {
        let f = Fixture::new("proxy");
        let full = f.open(&rgba(), f.metadata()).unwrap();
        let doc = edits::new_document(&full.revision, full.default.clone(), 1, 0).unwrap();
        let mut doc = doc;
        doc.version = 3;
        doc.decoder_identity = full.decoder_identity.clone();
        assert!(full.logical_dimensions.is_none());
        for orientation in 1..=8 {
            let mut meta = f.metadata();
            meta["originalWidth"] = json!(9503);
            meta["originalHeight"] = json!(6337);
            meta["orientation"] = json!(orientation);
            let mut proxy = f.open(&rgba(), meta).unwrap();
            assert_eq!(proxy.decoder_identity, full.decoder_identity);
            assert!(proxy.document(&doc.to_json()).is_ok());
            let info: Value = serde_json::from_str(&proxy.info().unwrap()).unwrap();
            let expected = if orientation < 5 {
                (9503, 6337)
            } else {
                (6337, 9503)
            };
            assert_eq!(
                (
                    info["width"].as_u64().unwrap(),
                    info["height"].as_u64().unwrap()
                ),
                expected
            );
            assert_eq!(info["isProxy"], true);
            let path = std::env::temp_dir()
                .join(format!("apple-proxy-{}-{orientation}", std::process::id()));
            let cancel = AtomicBool::new(false);
            assert_eq!(
                proxy
                    .export_jpeg("{}", &path, 90, true, &cancel)
                    .unwrap_err()
                    .0,
                X3F_ERR_UNSUPPORTED
            );
            assert_eq!(
                proxy
                    .export_tiff("{}", &path, Default::default(), false, true, &cancel)
                    .unwrap_err()
                    .0,
                X3F_ERR_UNSUPPORTED
            );
            assert!(!path.exists());
            fs::write(&path, b"preserve").unwrap();
            assert!(proxy.export_jpeg("{}", &path, 90, true, &cancel).is_err());
            assert!(proxy
                .export_tiff("{}", &path, Default::default(), false, true, &cancel)
                .is_err());
            assert_eq!(fs::read(&path).unwrap(), b"preserve");
            fs::remove_file(path).unwrap();
        }
        for (w, h) in [
            (Some(4), None),
            (None, Some(4)),
            (Some(1), Some(4)),
            (Some(10001), Some(10000)),
            (Some(0), Some(0)),
        ] {
            let mut meta = f.metadata();
            if let Some(w) = w {
                meta["originalWidth"] = json!(w);
            }
            if let Some(h) = h {
                meta["originalHeight"] = json!(h);
            }
            assert_eq!(f.open(&rgba(), meta).err(), Some(X3F_ERR_INVALID));
        }
        let mut meta = f.metadata();
        meta["originalWidth"] = json!(2);
        meta["originalHeight"] = json!(2);
        let full = f.open(&rgba(), meta).unwrap();
        assert!(full.check_full_resolution().is_ok());
    }

    #[test]
    fn reduced_tiff_primary_is_not_a_full_photo() {
        let mut f = Fixture::new("reduced-ifd");
        let tif = f.0.with_extension("tiff");
        fs::rename(&f.0, &tif).unwrap();
        f.0 = tif;
        for (tag, value, rejected) in [
            (254u16, 1u32, true),
            (255, 2, true),
            (262, 32803, true),
            (254, 2, false),
        ] {
            let mut bytes = b"II*\0\x08\0\0\0\x03\0".to_vec();
            for (key, val) in [(tag, value), (256, 2), (257, 2)] {
                bytes.extend(key.to_le_bytes());
                bytes.extend_from_slice(b"\x04\0\x01\0\0\0");
                bytes.extend(val.to_le_bytes());
            }
            bytes.extend_from_slice(&[0; 4]);
            fs::write(&f.0, bytes).unwrap();
            assert_eq!(
                check_source_format(&f.0, Kind::Photo, "apple-imageio-v1:public.tiff", (2, 2))
                    .is_err(),
                rejected
            );
            // Another full-sized page selected by ImageIO doesn't inherit IFD0's reduced flag.
            assert!(check_source_format(
                &f.0,
                Kind::Photo,
                "apple-imageio-v1:public.tiff",
                (640, 480)
            )
            .is_ok());
        }
    }

    #[test]
    fn platform_decoders_keep_format_identity_and_never_export_dng() {
        let photo = "apple-imageio-v1:public.tiff";
        let camera = "apple-camera-raw-v1:test:com.sony.arw-raw-image:8";
        for (ext, identity, kind) in [("tif", photo, "photo"), ("arw", camera, "cameraRaw")] {
            let mut f = Fixture::new(ext);
            let renamed = f.0.with_extension(ext);
            fs::rename(&f.0, &renamed).unwrap();
            f.0 = renamed;
            let mut m = f.metadata();
            m["decoderIdentity"] = json!(identity);
            // A TIFF-based DNG must not bypass its own checks by changing suffix or identity.
            assert!(f.open(&rgba(), m).is_err());
            // Minimal non-DNG IFD. Swift separately validates actual decoder output and geometry.
            fs::write(&f.0, b"II\x2a\0\x08\0\0\0\0\0\0\0\0\0").unwrap();
            let mut m = f.metadata();
            assert!(f.open(&rgba(), m.clone()).is_err());
            m["decoderIdentity"] = json!(identity);
            let mut prepared = m.clone();
            prepared["preparedWhiteBalance"] = json!({"temperature":4800., "tint":-8.});
            assert_eq!(f.open(&rgba(), prepared).is_ok(), kind == "cameraRaw");
            let mut s = f.open(&rgba(), m).unwrap();
            let custom = edits::canonical(&EditRecipe {
                temperature: Some(4800.),
                tint: -8.,
                ..s.default.clone()
            });
            assert_eq!(s.recipe(&custom).is_ok(), kind == "cameraRaw");
            assert!(s.render(&custom, 2, &AtomicBool::new(false)).is_err());
            let info: Value = serde_json::from_str(&s.info().unwrap()).unwrap();
            assert_eq!(info["kind"], kind);
            assert!(info["asShotGains"].is_null());
            assert_eq!(info["decoderIdentity"], identity);
            let mut doc = edits::new_document(&s.revision, s.default.clone(), 1, 0).unwrap();
            doc.version = 3;
            doc.decoder_identity = Some(identity.into());
            assert!(s.document(&doc.to_json()).is_ok());
            doc.decoder_identity = Some("apple-raw-v1:test:8.dng".into());
            assert!(s.document(&doc.to_json()).is_err());
            assert_eq!(
                s.export_dng(
                    &f.0.with_extension("output.dng"),
                    None,
                    false,
                    false,
                    &AtomicBool::new(false)
                )
                .unwrap_err()
                .0,
                X3F_ERR_UNSUPPORTED
            );
        }
        assert!(valid_identity("apple-imageio-v1:public.jpeg"));
        assert!(!valid_identity("apple-imageio-v1:old_OS:public.jpeg"));
        assert!(!valid_identity("apple-imageio-v1:public.camera-raw-image"));
        assert!(!valid_identity(
            "apple-camera-raw-v1:test:com.adobe.raw-image:8.dng"
        ));
    }

    #[test]
    fn admits_full_apple_pixels_through_100_mp() {
        assert_eq!(apple_pixel_count(9504, 6336).unwrap(), 60_217_344);
        assert_eq!(apple_pixel_count(10000, 10000).unwrap(), 100_000_000);
        for (w, h) in [(1, 100_000_001), (u32::MAX, u32::MAX), (0, 10000)] {
            assert!(apple_pixel_count(w, h).is_err());
        }
    }

    #[test]
    fn invalid_bridge_inputs_and_cancel() {
        let f = Fixture::new("invalid");
        let m = f.metadata();
        for (key, value) in [
            ("width", json!(0)),
            ("height", json!(50_000_001)),
            ("orientation", json!(9)),
            ("sourceRevision", json!("bad")),
            ("decoderIdentity", json!("apple-raw-v1:")),
            ("extra", json!(1)),
            (
                "preparedWhiteBalance",
                json!({"temperature":1999.,"tint":0.}),
            ),
            (
                "preparedWhiteBalance",
                json!({"temperature":5500.,"tint":151.}),
            ),
            ("preparedWhiteBalance", json!({"temperature":5500.})),
        ] {
            let mut bad = m.clone();
            bad[key] = value;
            assert_eq!(f.open(&rgba(), bad).err(), Some(X3F_ERR_INVALID), "{key}");
        }
        let mut bad = m.clone();
        bad["sourceRevision"] = json!("a".repeat(64));
        assert_eq!(f.open(&rgba(), bad).err(), Some(X3F_ERR_CONFLICT));
        for (i, v) in [
            (0, f32::NAN),
            (1, f32::INFINITY),
            (2, f32::NEG_INFINITY),
            (3, 0.5),
        ] {
            let mut p = rgba();
            p[i] = v;
            assert_eq!(f.open(&p, m.clone()).err(), Some(X3F_ERR_INVALID));
        }
        assert_eq!(
            f.open(&rgba()[..15], m.clone()).err(),
            Some(X3F_ERR_INVALID)
        );
        let path = CString::new(f.0.to_str().unwrap()).unwrap();
        let meta = CString::new(m.to_string()).unwrap();
        let mut out = ptr::null_mut();
        for p in [ptr::null(), ptr::dangling::<u8>().cast::<f32>()] {
            assert_eq!(
                unsafe {
                    x3f_session_open_apple_raw(
                        path.as_ptr(),
                        p,
                        16,
                        meta.as_ptr(),
                        ptr::null(),
                        &mut out,
                        ptr::null_mut(),
                    )
                },
                X3F_ERR_INVALID
            );
        }
        let cancel = x3f_cancel_new();
        unsafe {
            x3f_cancel_set(cancel);
        }
        assert!(unsafe { x3f_cancel_is_set(cancel) });
        assert!(!unsafe { x3f_cancel_is_set(ptr::null()) });
        assert_eq!(
            unsafe {
                x3f_session_open_apple_raw(
                    path.as_ptr(),
                    rgba().as_ptr(),
                    16,
                    meta.as_ptr(),
                    cancel,
                    &mut out,
                    ptr::null_mut(),
                )
            },
            X3F_ERR_CANCELLED
        );
        unsafe {
            x3f_cancel_free(cancel);
        }
        fs::write(&f.0, b"II*\0\0\0\0\0").unwrap();
        assert!(f.open(&rgba(), f.metadata()).is_err());
    }

    #[test]
    fn dng_recipe_document_and_source_contract() {
        let f = Fixture::new("contract");
        let mut p = rgba();
        p[0] = -0.25;
        p[1] = 2.;
        let s = f.open(&p, f.metadata()).unwrap();
        assert_eq!(
            &s.prepared.as_ref().unwrap().image().data[..3],
            &[-0.25, 2., 0.4]
        );
        let info: Value = serde_json::from_str(&s.info().unwrap()).unwrap();
        assert_eq!(info["kind"], "dng");
        assert_eq!(info["cameraProfiles"], json!([]));
        let base = serde_json::to_value(&s.default).unwrap();
        let mut changes = vec![
            ("temperature", json!(1500)),
            ("tint", json!(1)),
            ("whiteBalanceGains", json!([1, 1, 1])),
            ("cameraProfile", json!("Standard")),
            ("denoise", json!(1)),
            ("fillLight", json!(1)),
            ("x3iSource", json!("merge")),
            (
                "rawColor",
                json!({"gains":[1,1,1],"matrix":[1,0,0,0,1,0,0,0,1]}),
            ),
        ];
        for mode in [
            "default", "amaze", "dcb", "ahd", "eahd", "hphd", "igv", "lmmse", "vng", "ppg",
            "linear", "mono",
        ] {
            changes.push(("dngDemosaic", json!(mode)));
        }
        let mut options = base["denoiseOptions"].clone();
        let object = options.as_object_mut().unwrap();
        let key = object.keys().next().unwrap().clone();
        let old = object[&key].clone();
        object.insert(
            key,
            if old.is_boolean() {
                json!(!old.as_bool().unwrap())
            } else {
                json!(999)
            },
        );
        changes.push(("denoiseOptions", options));
        for (key, val) in changes {
            let mut bad = base.clone();
            bad[key] = val;
            assert!(s.recipe(&bad.to_string()).is_err(), "{key}");
        }
        let dir = std::env::temp_dir();
        let path = dir.join(format!("apple-raw-{}.json", std::process::id()));
        let document = s.write_sidecar(&path, &base.to_string(), 1, None).unwrap();
        assert_eq!(document.version, 3);
        assert_eq!(document.decoder_identity, s.decoder_identity);
        assert!(s.document(&document.to_json()).is_ok());
        let mut bad = serde_json::to_value(&document).unwrap();
        bad["decoderIdentity"] = json!("apple-raw-v1:other:8.dng");
        assert!(s.document(&bad.to_string()).is_err());
        fs::write(&path, bad.to_string()).unwrap();
        assert!(s.write_sidecar(&path, &base.to_string(), 2, None).is_err());
        assert_eq!(fs::read_to_string(&path).unwrap(), bad.to_string());
        let mut unsupported = serde_json::to_value(&document).unwrap();
        unsupported["recipe"]["denoise"] = json!(10);
        fs::write(&path, unsupported.to_string()).unwrap();
        assert!(s.document(&unsupported.to_string()).is_err());
        assert!(s.write_sidecar(&path, &base.to_string(), 2, None).is_err());
        assert_eq!(fs::read_to_string(&path).unwrap(), unsupported.to_string());
        let mut desktop = serde_json::to_value(&document).unwrap();
        desktop["version"] = json!(2);
        desktop.as_object_mut().unwrap().remove("decoderIdentity");
        assert!(s.document(&desktop.to_string()).is_err());
        assert_eq!(
            s.export_dng(
                &dir.join("never.dng"),
                None,
                false,
                false,
                &AtomicBool::new(false)
            )
            .unwrap_err()
            .0,
            X3F_ERR_UNSUPPORTED
        );
        fs::write(&f.0, b"changed").unwrap();
        assert_eq!(
            s.check_source(&AtomicBool::new(false)).unwrap_err().0,
            X3F_ERR_CONFLICT
        );
        fs::remove_file(path).unwrap();
    }

    #[test]
    fn prepared_white_balance_must_match_pixels_not_document_validation() {
        let f = Fixture::new("wb");
        let mut m = f.metadata();
        m["asShotTint"] = json!(7.25);
        let mut as_shot = f.open(&rgba(), m.clone()).unwrap();
        m["preparedWhiteBalance"] = json!({"temperature":4300.5,"tint":-17.5});
        let mut adjusted = f.open(&rgba(), m).unwrap();
        let info: Value = serde_json::from_str(&adjusted.info().unwrap()).unwrap();
        assert_eq!(info["asShotTemperature"], 6500.);
        assert_eq!(info["asShotTint"], 7.25);
        assert_eq!(as_shot.default, adjusted.default);
        let mut custom = adjusted.default.clone();
        custom.temperature = Some(4300.5);
        custom.tint = -17.5;
        let mut doc = edits::new_document(&as_shot.revision, custom.clone(), 1, 0).unwrap();
        doc.version = 3;
        doc.decoder_identity = as_shot.decoder_identity.clone();
        assert_eq!(as_shot.document(&doc.to_json()).unwrap().0.recipe, custom);

        let cancel = AtomicBool::new(false);
        let original = edits::canonical(&as_shot.default);
        let manual = edits::canonical(&custom);
        let reference = as_shot.render(&original, 2, &cancel).unwrap();
        // The bridge supplied the same linear RGB. A second WB matrix would change it.
        assert_eq!(adjusted.render(&manual, 2, &cancel).unwrap(), reference);
        let camera_pair = EditRecipe {
            temperature: Some(6500.),
            tint: 7.25,
            ..as_shot.default.clone()
        };
        assert_eq!(
            as_shot
                .render(&edits::canonical(&camera_pair), 2, &cancel)
                .unwrap(),
            reference
        );
        for (s, wrong) in [(&mut as_shot, &manual), (&mut adjusted, &original)] {
            assert!(s.render(wrong, 2, &cancel).is_err());
            let target = f.0.with_extension("out");
            assert!(s.export_jpeg(wrong, &target, 90, false, &cancel).is_err());
            assert!(s
                .export_tiff(wrong, &target, Default::default(), false, false, &cancel)
                .is_err());
            assert!(!target.exists());
        }
        let mut session = X3fSession(Mutex::new(as_shot));
        let target = f.0.with_extension("configured.jpg");
        // The configurable export used by batch and quick export must reject stale pixels too.
        let status = unsafe {
            rendered_output::x3f_session_export_rendered(
                &mut session,
                CString::new(manual).unwrap().as_ptr(),
                CString::new(target.to_str().unwrap()).unwrap().as_ptr(),
                c"{\"format\":\"jpeg\",\"jpegQuality\":90,\"compress\":true,\"colorProfile\":\"srgb\"}".as_ptr(),
                false,
                ptr::null(),
                ptr::null_mut(),
            )
        };
        assert_eq!(status, X3F_ERR_INVALID);
        assert!(!target.exists());
    }

    #[test]
    fn render_preserves_as_shot_rgb_and_orientation() {
        let f = Fixture::new("render");
        // Distinct colors expose channel swaps, orientation, repeated EV and WB.
        let p: Vec<f32> = [0.1, 0.2, 0.3, 0.4, 0.5, 0.7]
            .into_iter()
            .flat_map(|v| [v, v * 0.7, v * 0.4, 1.])
            .collect();
        let encode = |v: f32| ((1.055 * v.powf(1. / 2.4) - 0.055) * 255.).round() as u8;
        for orientation in 1..=8 {
            let mut meta = f.metadata();
            meta["orientation"] = json!(orientation);
            meta["height"] = json!(3);
            meta["baselineExposure"] = json!(2.);
            let mut s = f.open(&p, meta).unwrap();
            let r = EditRecipe {
                sharpen: 0.,
                ..s.default.clone()
            };
            let wb = x3f_render::recipe_white_balance(&calibration(), &r).unwrap();
            assert_eq!(wb.gains, [1.; 3]);
            let (frame, w, h) = s
                .render(&edits::canonical(&r), 3, &AtomicBool::new(false))
                .unwrap();
            assert_eq!((w, h), if orientation < 5 { (2, 3) } else { (3, 2) });
            let order = match orientation {
                1 => [0, 1, 2, 3, 4, 5],
                2 => [1, 0, 3, 2, 5, 4],
                3 => [5, 4, 3, 2, 1, 0],
                4 => [4, 5, 2, 3, 0, 1],
                5 => [0, 2, 4, 1, 3, 5],
                6 => [4, 2, 0, 5, 3, 1],
                7 => [5, 3, 1, 4, 2, 0],
                8 => [1, 3, 5, 0, 2, 4],
                _ => unreachable!(),
            };
            for (actual, i) in frame[FRAME_HEADER..].as_chunks::<4>().0.iter().zip(order) {
                let expected = [encode(p[i * 4]), encode(p[i * 4 + 1]), encode(p[i * 4 + 2])];
                assert!(
                    actual[..3]
                        .iter()
                        .zip(expected)
                        .all(|(v, e)| v.abs_diff(e) <= 1),
                    "orientation {orientation}: {actual:?} expected {expected:?}"
                );
                assert_eq!(actual[3], 255);
            }
        }
    }
}
