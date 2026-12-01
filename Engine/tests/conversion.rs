//! Session-free conversions. X3F_ORIGINAL_FIXTURE enables real Merrill DNG/TIFF
//! checks; X3I_ORIGINAL_FIXTURE enables the reference exposure JPEG check.
use std::{
    ffi::{CStr, CString},
    fs,
    os::unix::fs::FileExt,
    path::{Path, PathBuf},
    ptr,
};
use x3fuse_engine::{
    conversion::{x3f_original_convert, x3f_original_convert_options},
    *,
};

struct Scratch(PathBuf);
impl Scratch {
    fn new(name: &str) -> Self {
        let path =
            std::env::temp_dir().join(format!("x3fuse-convert-{name}-{}", std::process::id()));
        fs::create_dir(&path).unwrap();
        Self(path)
    }
}
impl Drop for Scratch {
    fn drop(&mut self) {
        let _ = fs::remove_dir_all(&self.0);
    }
}

fn call(
    source: &Path,
    out: &Path,
    format: i32,
    compress: bool,
    recover: bool,
    cancel: *const X3fCancel,
) -> (i32, String) {
    let cpath = |path: &Path| CString::new(path.to_str().unwrap()).unwrap();
    let opcodes = cpath(&Path::new(env!("CARGO_MANIFEST_DIR")).join("resources/opcodes"));
    let (mut warnings, mut error) = (ptr::null_mut(), ptr::null_mut());
    unsafe {
        let status = x3f_original_convert(
            cpath(source).as_ptr(),
            cpath(out).as_ptr(),
            format,
            compress,
            recover,
            if format == 0 && !recover {
                opcodes.as_ptr()
            } else {
                ptr::null()
            },
            cancel,
            &mut warnings,
            &mut error,
        );
        let result = if status == X3F_OK {
            assert!(error.is_null());
            assert!(!warnings.is_null());
            warnings
        } else {
            assert!(warnings.is_null());
            assert!(!error.is_null());
            error
        };
        let message = CStr::from_ptr(result).to_str().unwrap().to_owned();
        x3f_string_free(result);
        (status, message)
    }
}

fn configured(source: &Path, out: &Path, format: i32, json: &str) -> (i32, String) {
    let path = |p: &Path| CString::new(p.to_str().unwrap()).unwrap();
    let opcodes = path(&Path::new(env!("CARGO_MANIFEST_DIR")).join("resources/opcodes"));
    let (mut warnings, mut error) = (ptr::null_mut(), ptr::null_mut());
    unsafe {
        let status = x3f_original_convert_options(
            path(source).as_ptr(),
            path(out).as_ptr(),
            format,
            CString::new(json).unwrap().as_ptr(),
            if format == 0 {
                opcodes.as_ptr()
            } else {
                ptr::null()
            },
            ptr::null(),
            &mut warnings,
            &mut error,
        );
        assert_eq!(warnings.is_null(), status != X3F_OK);
        assert_eq!(error.is_null(), status == X3F_OK);
        let p = if status == X3F_OK { warnings } else { error };
        let message = CStr::from_ptr(p).to_str().unwrap().to_owned();
        x3f_string_free(p);
        (status, message)
    }
}

fn fixture() -> Vec<u8> {
    let mut b = b"FOVb".to_vec();
    b.extend_from_slice(&0x20000u32.to_le_bytes());
    b.resize(40, 0);
    b.extend_from_slice(b"SECi");
    for n in [0x20000u32, 2, 18, 1, 1, 0] {
        b.extend_from_slice(&n.to_le_bytes());
    }
    b.extend_from_slice(b"\xff\xd8\xff\xd9");
    b.extend_from_slice(b"SECd");
    for n in [0x20000u32, 1, 40, 32, 0, 72] {
        b.extend_from_slice(&n.to_le_bytes());
    }
    b
}

#[test]
fn jpeg_has_no_raw_dependency_and_publish_is_exclusive() {
    let scratch = Scratch::new("exclusive");
    let out = scratch.0.join("photo.jpg");
    // This legal source name collided with the previous predictable partial.
    let source = scratch
        .0
        .join(format!(".photo.jpg.{}.partial", std::process::id()));
    fs::write(&source, fixture()).unwrap();
    std::thread::scope(|scope| {
        let jobs: Vec<_> = (0..8)
            .map(|_| scope.spawn(|| call(&source, &out, 2, false, false, ptr::null())))
            .collect();
        let mut wins = 0;
        for job in jobs {
            let (code, msg) = job.join().unwrap();
            match code {
                X3F_OK => {
                    assert_eq!(msg, "[]");
                    wins += 1;
                }
                X3F_ERR_EXISTS => (),
                _ => panic!("{code}: {msg}"),
            }
        }
        assert_eq!(wins, 1);
    });
    assert_eq!(fs::read(&out).unwrap(), b"\xff\xd8\xff\xd9");
    assert_eq!(fs::read(&source).unwrap(), fixture());
    assert_eq!(fs::read_dir(&scratch.0).unwrap().count(), 2);
}

#[test]
fn rejects_invalid_cancelled_and_alias_targets_without_partials() {
    let scratch = Scratch::new("reject");
    let source = scratch.0.join("photo.x3f");
    let out = scratch.0.join("out");
    fs::write(&source, fixture()).unwrap();
    unsafe {
        let cancel = x3f_cancel_new();
        x3f_cancel_set(cancel);
        assert_eq!(
            call(&source, &out, 2, false, false, cancel).0,
            X3F_ERR_CANCELLED
        );
        x3f_cancel_free(cancel);
    }
    for (format, compress, recovery) in [
        (1, false, true),
        (2, true, false),
        (9, false, false),
        (0, false, false),
    ] {
        assert_ne!(
            call(&source, &out, format, compress, recovery, ptr::null()).0,
            X3F_OK
        );
    }
    fs::hard_link(&source, &out).unwrap();
    assert_eq!(
        call(&source, &out, 2, false, false, ptr::null()).0,
        X3F_ERR_INVALID
    );
    fs::remove_file(&out).unwrap();
    assert_eq!(fs::read(&source).unwrap(), fixture());
    let mut oversized = fixture();
    oversized[56..60].copy_from_slice(&32_000_001u32.to_le_bytes());
    fs::write(&source, oversized).unwrap();
    assert_eq!(
        call(&source, &out, 1, false, false, ptr::null()).0,
        X3F_ERR_INVALID
    );
    fs::write(&source, b"II*\0not a Sigma source").unwrap();
    assert_eq!(
        call(&source, &out, 2, false, false, ptr::null()).0,
        X3F_ERR_UNSUPPORTED
    );
    assert_eq!(fs::read_dir(&scratch.0).unwrap().count(), 1);
}

#[test]
fn configured_formats_enforce_processing_boundaries() {
    let scratch = Scratch::new("options");
    let source = scratch.0.join("source");
    let out = scratch.0.join("out");
    fs::write(&source, fixture()).unwrap();
    for (format, json) in [
        (0, r#"{"cineon":true}"#),
        (0, r#"{"colorMode":"Standard"}"#),
        (1, r#"{"highlightRecovery":true}"#),
        (1, r#"{"colorMode":"Not a camera mode"}"#),
        (1, r#"{"colorProfile":"jpeg"}"#),
        (1, r#"{"cineon":true,"colorMode":"Vivid"}"#),
        (1, r#"{"cineon":true,"colorProfile":"none"}"#),
        (0, r#"{"denoiseIntensity":11}"#),
        (1, r#"{"denoiseOptions":{"nlm":{"chromaSearch":4}}}"#),
        (1, r#"{"denoiseOptions":{"algorithm":"invented"}}"#),
        (1, r#"{"denoiseOptions":{"strength":4}}"#),
        (2, r#"{"denoiseIntensity":0}"#),
        (2, r#"{"compress":false}"#),
        (1, r#"{"denoiseBackend":"gpu"}"#),
    ] {
        let (code, msg) = configured(&source, &out, format, json);
        assert_eq!(code, X3F_ERR_INVALID, "{json}: {msg}");
    }
    assert!(!out.exists());
    assert_eq!(
        configured(&source, &out, 2, "{}"),
        (X3F_OK, "[]".to_owned())
    );
    assert_eq!(fs::read(out).unwrap(), b"\xff\xd8\xff\xd9");
    assert_eq!(fs::read(source).unwrap(), fixture());
}

#[test]
fn real_x3i_matches_the_middle_frame_reader() {
    let Some(path) = std::env::var_os("X3I_ORIGINAL_FIXTURE").map(PathBuf::from) else {
        return;
    };
    let scratch = Scratch::new("x3i");
    let container = x3f_core::X3iContainer::open(&path).unwrap();
    let middle = container.middle_exposure_frame().unwrap();
    let mut reader = container.open_frame(middle).unwrap();
    reader.load_thumbnail_jpeg().unwrap();
    let expected = scratch.0.join("expected");
    reader.dump_jpeg(&expected).unwrap();
    let out = scratch.0.join("actual");
    let (code, warnings) = call(&path, &out, 2, false, false, ptr::null());
    assert_eq!(code, X3F_OK, "{warnings}");
    assert!(warnings.contains(&format!("frame {middle} ")));
    assert_eq!(fs::read(out).unwrap(), fs::read(expected).unwrap());
}

// Read only IFD tag values (all compared fields fit in the inline value).
fn tiff_tags(path: &Path) -> std::collections::HashMap<u16, u32> {
    let f = fs::File::open(path).unwrap();
    let mut buf = [0; 12];
    f.read_exact_at(&mut buf[..8], 0).unwrap();
    assert_eq!(&buf[..4], b"II*\0");
    let mut offset = u32::from_le_bytes(buf[4..8].try_into().unwrap());
    loop {
        let mut tags = std::collections::HashMap::new();
        f.read_exact_at(&mut buf[..2], u64::from(offset)).unwrap();
        let count = u16::from_le_bytes(buf[..2].try_into().unwrap());
        for i in 0..count {
            f.read_exact_at(&mut buf, u64::from(offset) + 2 + u64::from(i) * 12)
                .unwrap();
            tags.insert(
                u16::from_le_bytes(buf[..2].try_into().unwrap()),
                u32::from_le_bytes(buf[8..].try_into().unwrap()),
            );
        }
        if let Some(&raw) = tags.get(&330) {
            offset = raw;
        } else {
            return tags;
        }
    }
}

// Compare uncompressed samples, not file hashes (ICC or metadata alone can differ).
fn sample(path: &Path, tags: &std::collections::HashMap<u16, u32>) -> Vec<u8> {
    let f = fs::File::open(path).unwrap();
    let mut bits = [0; 6];
    f.read_exact_at(&mut bits, u64::from(tags[&258])).unwrap();
    assert_eq!(bits, [16, 0, 16, 0, 16, 0]);
    assert_eq!(tags[&259], 1);
    // Offset to the middle strip in the LONG StripOffsets array.
    let strips = tags[&257].div_ceil(tags[&278]);
    assert!(strips > 1);
    let mut offset = [0; 4];
    f.read_exact_at(
        &mut offset,
        u64::from(tags[&273]) + 4 * u64::from(strips / 2),
    )
    .unwrap();
    let mut samples = vec![0; 16384];
    f.read_exact_at(&mut samples, u64::from(u32::from_le_bytes(offset)))
        .unwrap();
    samples
}

#[test]
fn real_merrill_original_options_change_profile_and_samples() {
    use sha2::{Digest, Sha256};
    let Some(source) = std::env::var_os("X3F_ORIGINAL_OPTIONS_FIXTURE").map(PathBuf::from) else {
        return;
    };
    let scratch = Scratch::new("merrill-options");
    let out = scratch.0.join("output");
    let hash = || {
        let mut h = Sha256::new();
        std::io::copy(&mut fs::File::open(&source).unwrap(), &mut h).unwrap();
        h.finalize()
    };
    let before = hash();
    let run = |format, json, desc: Option<&[u8]>| {
        let (code, warnings) = configured(&source, &out, format, json);
        assert_eq!(code, X3F_OK, "{json}: {warnings}");
        let tags = tiff_tags(&out);
        if let Some(desc) = desc {
            let f = fs::File::open(&out).unwrap();
            let offset = u64::from(tags[&34675]);
            let mut size = [0; 4];
            f.read_exact_at(&mut size, offset).unwrap();
            let n = u32::from_be_bytes(size);
            assert!((128..=65536).contains(&n));
            let mut icc = vec![0; n as usize];
            f.read_exact_at(&mut icc, offset).unwrap();
            assert!(
                icc.windows(desc.len()).any(|b| b == desc),
                "ICC does not name requested profile"
            );
        } else if format == 1 {
            assert!(!tags.contains_key(&34675));
        }
        let pixels = sample(&out, &tags);
        fs::remove_file(&out).unwrap();
        (pixels, warnings)
    };
    let adobe = Some(b"x3f Adobe RGB (1998)".as_slice());
    let (plain, _) = run(
        1,
        r#"{"colorProfile":"adobeRgb","denoiseIntensity":0}"#,
        adobe,
    );
    let (log, _) = run(
        1,
        r#"{"colorProfile":"adobeRgb","cineon":true,"denoiseIntensity":0}"#,
        Some(b"x3f Cineon-Log Adobe RGB (1998)"),
    );
    let (denoised, _) = run(
        1,
        r#"{"colorProfile":"adobeRgb","denoiseIntensity":10,"denoiseOptions":{"strength":1.5}}"#,
        adobe,
    );
    assert_ne!(plain, log, "Cineon must change samples");
    assert_ne!(plain, denoised, "sensor denoise must change samples");
    let (_, fallback) = run(
        1,
        r#"{"colorProfile":"proPhotoRgb","colorMode":"Cinema","denoiseIntensity":0}"#,
        Some(b"x3f ProPhoto RGB"),
    );
    assert!(
        fallback.contains("Cinema") && fallback.contains("Standard"),
        "{fallback}"
    );
    run(1, r#"{"colorProfile":"none","denoiseIntensity":0}"#, None);
    let (raw, _) = run(0, r#"{"denoiseIntensity":0}"#, None);
    let (clean, _) = run(0, r#"{"denoiseIntensity":10}"#, None);
    assert_ne!(raw, clean, "DNG sensor denoise must change raw samples");
    assert_eq!(hash(), before, "original changed");
}

#[test]
fn real_merrill_dng_and_tiff_options_reach_the_writer() {
    let Some(source) = std::env::var_os("X3F_ORIGINAL_FIXTURE").map(PathBuf::from) else {
        return;
    };
    let scratch = Scratch::new("merrill");
    let out = scratch.0.join("output");
    for (format, compress, recovery, expected) in [
        (0, false, false, 1),
        (0, true, true, 7),
        (1, false, false, 1),
        (1, true, false, 8),
    ] {
        let (code, msg) = call(&source, &out, format, compress, recovery, ptr::null());
        assert_eq!(code, X3F_OK, "{msg}");
        let tags = tiff_tags(&out);
        assert_eq!(tags[&259], expected);
        assert_eq!(
            tags.contains_key(&51022),
            format == 0 && !recovery,
            "Merrill flat-field opcodes"
        );
        fs::remove_file(&out).unwrap();
    }
    assert_eq!(fs::read_dir(&scratch.0).unwrap().count(), 0);
}
