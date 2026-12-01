//! Exercise real render, resize and encoders through the configurable C ABI.
use serde_json::{json, Value};
use sha2::{Digest, Sha256};
use std::{
    ffi::{CStr, CString},
    fs,
    path::{Path, PathBuf},
    ptr,
};
use x3f_core::{color_icc_profile, ColorEncoding};
use x3fuse_engine::{rendered_output::x3f_session_export_rendered, *};

struct Fixture {
    dir: PathBuf,
    session: *mut X3fSession,
    recipe: CString,
}

impl Fixture {
    fn new(name: &str, proxy: bool) -> Self {
        let dir = std::env::temp_dir().join(format!("rendered-{name}-{}", std::process::id()));
        fs::create_dir(&dir).unwrap();
        let path = dir.join("input.dng");
        let source = [
            73, 73, 42, 0, 8, 0, 0, 0, 1, 0, 18, 198, 1, 0, 4, 0, 0, 0, 1, 4, 0, 0, 0, 0, 0, 0,
        ];
        fs::write(&path, source).unwrap();
        let mut meta = json!({"width":8,"height":4,"orientation":6,
            "sourceRevision":format!("{:x}", Sha256::digest(source)),
            "decoderIdentity":"apple-raw-v1:27.0-build:8.dng", "baselineExposure":0, "asShotTemperature":6500});
        if proxy {
            meta["originalWidth"] = json!(8000);
            meta["originalHeight"] = json!(4000);
        }
        let rgba: Vec<_> = (0..32)
            .flat_map(|i| [0.05 + i as f32 * 0.02, 0.28, 0.11, 1.0])
            .collect();
        let mut session = ptr::null_mut();
        let recipe = unsafe {
            assert_eq!(
                x3f_session_open_apple_raw(
                    CString::new(path.to_str().unwrap()).unwrap().as_ptr(),
                    rgba.as_ptr(),
                    rgba.len(),
                    CString::new(meta.to_string()).unwrap().as_ptr(),
                    ptr::null(),
                    &mut session,
                    ptr::null_mut()
                ),
                X3F_OK
            );
            let mut info = ptr::null_mut();
            assert_eq!(
                x3f_session_info(session, &mut info, ptr::null_mut()),
                X3F_OK
            );
            let info_json: Value = serde_json::from_slice(CStr::from_ptr(info).to_bytes()).unwrap();
            x3f_string_free(info);
            let mut recipe = info_json["defaultRecipe"].clone();
            recipe["sharpen"] = json!(0);
            CString::new(recipe.to_string()).unwrap()
        };
        Self {
            dir,
            session,
            recipe,
        }
    }

    fn export(&self, path: &Path, options: &Value) -> i32 {
        unsafe {
            x3f_session_export_rendered(
                self.session,
                self.recipe.as_ptr(),
                CString::new(path.to_str().unwrap()).unwrap().as_ptr(),
                CString::new(options.to_string()).unwrap().as_ptr(),
                false,
                ptr::null(),
                ptr::null_mut(),
            )
        }
    }
}
impl Drop for Fixture {
    fn drop(&mut self) {
        unsafe { x3f_session_free(self.session) };
        fs::remove_dir_all(&self.dir).unwrap();
    }
}

fn options() -> Value {
    json!({"format":"jpeg", "jpegQuality":95, "compress":true, "colorProfile":"srgb", "resize":{"maxWidth":3,"maxHeight":4,"method":"area"}})
}

// The shared TIFF encoder writes classic TIFF in native endianness. Read its IFD0.
fn tag(data: &[u8], id: u16) -> u32 {
    let offset = u32::from_ne_bytes(data[4..8].try_into().unwrap()) as usize;
    let count = u16::from_ne_bytes(data[offset..offset + 2].try_into().unwrap()) as usize;
    let Some(entry) = data[offset + 2..]
        .chunks_exact(12)
        .take(count)
        .find(|e| u16::from_ne_bytes(e[..2].try_into().unwrap()) == id)
    else {
        assert_eq!(id, 274, "Missing TIFF tag {id}");
        return 1; // The TIFF default for absent Orientation is top-left.
    };
    if entry[2..4] == 3u16.to_ne_bytes() && entry[4..8] == 1u32.to_ne_bytes() {
        u16::from_ne_bytes(entry[8..10].try_into().unwrap()).into()
    } else {
        u32::from_ne_bytes(entry[8..12].try_into().unwrap())
    }
}

#[test]
fn encoded_dimensions_depth_profile_and_orientation() {
    let f = Fixture::new("profiles", false);
    let mut red_samples = vec![];
    for (name, encoding) in [
        ("srgb", ColorEncoding::Srgb),
        ("adobeRgb", ColorEncoding::AdobeRgb),
        ("proPhotoRgb", ColorEncoding::ProPhotoRgb),
    ] {
        let mut opts = options();
        opts["colorProfile"] = json!(name);
        let icc = color_icc_profile(encoding).unwrap();
        let jpeg = f.dir.join(format!("{name}.jpg"));
        assert_eq!(f.export(&jpeg, &opts), X3F_OK);
        let bytes = fs::read(&jpeg).unwrap();
        // JPEG baseline SOF0: length 17, 8-bit, oriented size 2 wide by 4 tall, RGB.
        assert!(bytes
            .windows(10)
            .any(|s| s == [255, 192, 0, 17, 8, 0, 4, 0, 2, 3]));
        let app2 = bytes
            .windows(12)
            .position(|s| s == b"ICC_PROFILE\0")
            .unwrap()
            + 14;
        assert_eq!(&bytes[app2..app2 + icc.len()], icc.as_slice());
        opts["jpegQuality"] = json!(20);
        let low = f.dir.join(format!("{name}-low.jpg"));
        assert_eq!(f.export(&low, &opts), X3F_OK);
        assert_ne!(bytes, fs::read(low).unwrap());

        opts["format"] = json!("tiff");
        // Bounds larger than the native image must not upscale, even after rotation.
        opts["resize"] = json!({"maxWidth":64,"maxHeight":64,"method":"lanczos3"});
        for compress in [false, true] {
            opts["compress"] = json!(compress);
            let path = f.dir.join(format!("{name}-{compress}.tif"));
            assert_eq!(f.export(&path, &opts), X3F_OK);
            let data = fs::read(path).unwrap();
            assert_eq!((tag(&data, 256), tag(&data, 257)), (4, 8));
            let bits = tag(&data, 258) as usize;
            assert_eq!(&data[bits..bits + 6], &16u16.to_ne_bytes().repeat(3));
            assert_eq!(tag(&data, 259), if compress { 8 } else { 1 });
            assert_eq!(tag(&data, 274), 1); // rotated pixels, no second rotation in the viewer
            let profile = tag(&data, 34675) as usize;
            assert_eq!(&data[profile..profile + icc.len()], icc.as_slice());
            if !compress {
                let offset = tag(&data, 273) as usize;
                let red = |i| {
                    u16::from_ne_bytes(data[offset + i * 6..offset + i * 6 + 2].try_into().unwrap())
                };
                assert!(
                    red(0usize) > red(3) && red(28) > red(0),
                    "orientation 6 must rotate clockwise"
                );
                red_samples.push(red(0));
            }
        }
    }
    red_samples.sort_unstable();
    red_samples.dedup();
    assert_eq!(
        red_samples.len(),
        3,
        "color conversion must change the pixels, not just the tag"
    );
}

#[test]
fn rejects_invalid_options_proxy_and_existing_target() {
    let f = Fixture::new("guards", false);
    let path = f.dir.join("photo.jpg");
    for (key, value) in [
        ("jpegQuality", json!(0)),
        ("jpegQuality", json!(101)),
        ("format", json!("dng")),
        ("colorProfile", json!("unknown")),
        (
            "resize",
            json!({"maxWidth":0,"maxHeight":20,"method":"area"}),
        ),
        (
            "resize",
            json!({"maxWidth":2,"maxHeight":65536,"method":"area"}),
        ),
        (
            "resize",
            json!({"maxWidth":2,"maxHeight":5,"method":"unknown"}),
        ),
    ] {
        let mut opts = options();
        opts[key] = value;
        assert_eq!(f.export(&path, &opts), X3F_ERR_INVALID);
        assert!(!path.exists());
    }
    let source = f.dir.join("input.dng");
    assert_eq!(f.export(&source, &options()), X3F_ERR_INVALID);
    fs::write(&path, b"existing").unwrap();
    assert_eq!(f.export(&path, &options()), X3F_ERR_EXISTS);
    assert_eq!(fs::read(&path).unwrap(), b"existing");
    let proxy = Fixture::new("proxy", true);
    let output = proxy.dir.join("small.jpg");
    assert_eq!(proxy.export(&output, &options()), X3F_ERR_UNSUPPORTED);
    assert!(!output.exists());
}
