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
        Self::sized(name, proxy, 8, 4)
    }

    fn sized(name: &str, proxy: bool, width: u32, height: u32) -> Self {
        let dir = std::env::temp_dir().join(format!("rendered-{name}-{}", std::process::id()));
        fs::create_dir(&dir).unwrap();
        let path = dir.join("input.dng");
        let source = [
            73, 73, 42, 0, 8, 0, 0, 0, 1, 0, 18, 198, 1, 0, 4, 0, 0, 0, 1, 4, 0, 0, 0, 0, 0, 0,
        ];
        fs::write(&path, source).unwrap();
        let mut meta = json!({"width":width,"height":height,"orientation":6,
            "sourceRevision":format!("{:x}", Sha256::digest(source)),
            "decoderIdentity":"apple-raw-v1:27.0-build:8.dng", "baselineExposure":0, "asShotTemperature":6500});
        if proxy {
            meta["originalWidth"] = json!(8000);
            meta["originalHeight"] = json!(4000);
        }
        let rgba: Vec<_> = (0..width * height)
            .flat_map(|i| {
                let pattern = (i % width + 8 * (i / width)) % 32;
                [0.05 + pattern as f32 * 0.02, 0.28, 0.11, 1.0]
            })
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
fn region_matches_snapped_pixels_of_edited_full_and_proxy_previews() {
    for proxy in [false, true] {
        let f = Fixture::new(if proxy { "proxy-region" } else { "region" }, proxy);
        let mut recipe: Value = serde_json::from_slice(f.recipe.as_bytes()).unwrap();
        recipe["crop"] = json!({"x":0.25,"y":0.125,"width":0.75,"height":0.75});
        recipe["rotation"] = json!(3);
        recipe["exposure"] = json!(0.3);
        recipe["straighten"] = json!(4.0);
        let recipe = CString::new(recipe.to_string()).unwrap();
        let request = X3fRegion {
            x: 0.18,
            y: 0.2,
            width: 0.45,
            height: 0.6,
        };
        unsafe {
            let mut full = std::mem::zeroed::<X3fFrame>();
            assert_eq!(
                x3f_session_render(
                    f.session,
                    recipe.as_ptr(),
                    32,
                    ptr::null(),
                    &mut full,
                    ptr::null_mut()
                ),
                X3F_OK
            );
            assert_eq!((full.width, full.height), (6, 3));
            let mut frame = std::mem::zeroed::<X3fFrame>();
            let mut rect = X3fRegion::default();
            // Three is sufficient for the region at native sample density, but not for the whole image.
            assert_eq!(
                x3f_session_render_region(
                    f.session,
                    recipe.as_ptr(),
                    request,
                    3,
                    ptr::null(),
                    &mut frame,
                    &mut rect,
                    ptr::null_mut()
                ),
                X3F_OK
            );
            assert_eq!((frame.width, frame.height), (3, 3));
            assert_eq!(
                (rect.x, rect.y, rect.width, rect.height),
                (1. / 6., 0., 0.5, 1.)
            );
            let all = std::slice::from_raw_parts(full.bytes, full.len);
            let pixels = std::slice::from_raw_parts(frame.bytes, frame.len);
            for (row, expected) in pixels.chunks_exact(12).zip(all.chunks_exact(24)) {
                assert_eq!(row, &expected[4..16]);
            }
            x3f_frame_free(&mut frame);
            let tiny = X3fRegion {
                x: 0.5,
                width: f32::MIN_POSITIVE,
                y: 0.,
                height: f32::MIN_POSITIVE,
            };
            assert_eq!(
                x3f_session_render_region(
                    f.session,
                    recipe.as_ptr(),
                    tiny,
                    1,
                    ptr::null(),
                    &mut frame,
                    &mut rect,
                    ptr::null_mut()
                ),
                X3F_OK
            );
            assert_eq!((frame.width, frame.height), (1, 1));
            x3f_frame_free(&mut frame);
            x3f_frame_free(&mut full);
        }
    }
}

#[test]
fn region_rejects_invalid_bounds_size_and_cancellation_without_a_frame() {
    let f = Fixture::new("region-guards", false);
    let valid = X3fRegion {
        x: 0.,
        y: 0.,
        width: 1.,
        height: 1.,
    };
    unsafe {
        let cancel = x3f_cancel_new();
        x3f_cancel_set(cancel);
        for (rect, edge, token, expected) in [
            (valid, 0, ptr::null(), X3F_ERR_INVALID),
            (valid, 4097, ptr::null(), X3F_ERR_INVALID),
            (
                X3fRegion {
                    x: f32::NAN,
                    ..valid
                },
                16,
                ptr::null(),
                X3F_ERR_INVALID,
            ),
            (
                X3fRegion {
                    height: f32::INFINITY,
                    ..valid
                },
                16,
                ptr::null(),
                X3F_ERR_INVALID,
            ),
            (
                X3fRegion { width: 0., ..valid },
                16,
                ptr::null(),
                X3F_ERR_INVALID,
            ),
            (
                X3fRegion { y: -0.1, ..valid },
                16,
                ptr::null(),
                X3F_ERR_INVALID,
            ),
            (
                X3fRegion { x: 0.01, ..valid },
                16,
                ptr::null(),
                X3F_ERR_INVALID,
            ),
            (valid, 16, cancel.cast_const(), X3F_ERR_CANCELLED),
        ] {
            let mut out = std::mem::zeroed::<X3fFrame>();
            out.width = 99;
            let mut placement = valid;
            assert_eq!(
                x3f_session_render_region(
                    f.session,
                    f.recipe.as_ptr(),
                    rect,
                    edge,
                    token,
                    &mut out,
                    &mut placement,
                    ptr::null_mut()
                ),
                expected
            );
            assert!(
                out.owner.is_null()
                    && out.bytes.is_null()
                    && out.width == 0
                    && placement.width == 0.
            );
        }
        x3f_cancel_free(cancel);
    }
}

#[test]
fn long_thin_sources_match_single_texture_pixels_across_both_page_axes() {
    unsafe {
        let reference = Fixture::sized("single-layer", false, 32, 32);
        let mut pattern = std::mem::zeroed::<X3fFrame>();
        assert_eq!(
            x3f_session_render(
                reference.session,
                reference.recipe.as_ptr(),
                32,
                ptr::null(),
                &mut pattern,
                ptr::null_mut()
            ),
            X3F_OK
        );
        let expected = std::slice::from_raw_parts(pattern.bytes, pattern.len);
        for (w, h, name) in [(32800, 32, "x-pages"), (32, 32800, "y-pages")] {
            assert_eq!(
                x3f_renderer_validate_source_size(w, h, ptr::null_mut()),
                X3F_OK
            );
            let f = Fixture::sized(name, false, w, h);
            // EXIF 6 exchanges the axes. Sixteen native-density strips cover every GPU seam.
            for i in 0..16 {
                let mut r = X3fRegion {
                    x: 0.,
                    y: 0.,
                    width: 1.,
                    height: 1.,
                };
                let start = i as f32 / 16.;
                if w > h {
                    r.y = start;
                    r.height = 1. / 16.;
                } else {
                    r.x = start;
                    r.width = 1. / 16.;
                }
                let mut out = std::mem::zeroed::<X3fFrame>();
                let mut placed = X3fRegion::default();
                assert_eq!(
                    x3f_session_render_region(
                        f.session,
                        f.recipe.as_ptr(),
                        r,
                        4096,
                        ptr::null(),
                        &mut out,
                        &mut placed,
                        ptr::null_mut()
                    ),
                    X3F_OK
                );
                let origin = (
                    (placed.x * h as f32).round() as usize,
                    (placed.y * w as f32).round() as usize,
                );
                assert_eq!(
                    (out.width, out.height),
                    if w > h { (32, 2050) } else { (2050, 32) }
                );
                for (index, pixel) in std::slice::from_raw_parts(out.bytes, out.len)
                    .chunks_exact(4)
                    .enumerate()
                {
                    let x = (origin.0 + index % out.width as usize) % 32;
                    let y = (origin.1 + index / out.width as usize) % 32;
                    let at = 4 * (y * 32 + x);
                    assert_eq!(
                        pixel,
                        &expected[at..at + 4],
                        "{name} strip {i}, pixel {index}"
                    );
                }
                x3f_frame_free(&mut out);
            }
        }
        x3f_frame_free(&mut pattern);
        assert_eq!(
            x3f_renderer_validate_source_size(10000, 10001, ptr::null_mut()),
            X3F_ERR_INVALID
        );
        assert_eq!(
            x3f_renderer_validate_source_size(0, 1, ptr::null_mut()),
            X3F_ERR_INVALID
        );
    }
}

#[test]
#[ignore = "full 100 MP Apple bridge upload and two exports; requires a high-memory GPU host"]
fn full_100_mp_export_above_default_texture_limit() {
    // Also exceeds a host Metal adapter's 16K single-texture limit.
    assert_eq!(
        unsafe { x3f_renderer_validate_source_size(40000, 2500, ptr::null_mut()) },
        X3F_OK
    );
    let f = Fixture::sized("100mp", false, 40000, 2500);
    let mut opts = options();
    opts["resize"] = Value::Null;
    let jpeg = f.dir.join("full.jpg");
    assert_eq!(f.export(&jpeg, &opts), X3F_OK);
    let jpg = fs::read(jpeg).unwrap();
    assert!(jpg
        .windows(10)
        .any(|s| s == [255, 192, 0, 17, 8, 0x9c, 0x40, 0x09, 0xc4, 3]));
    drop(jpg);
    opts["format"] = json!("tiff");
    let tiff = f.dir.join("full.tif");
    assert_eq!(f.export(&tiff, &opts), X3F_OK);
    let data = fs::read(tiff).unwrap();
    assert_eq!((tag(&data, 256), tag(&data, 257)), (2500, 40000));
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
