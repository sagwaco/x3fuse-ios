//! Exercise the shipped C boundary, including restart from a verified prefix on disk.
use serde_json::{json, Value};
use sha2::{Digest, Sha256};
use std::{
    ffi::{c_void, CStr, CString},
    fs,
    io::Write,
    path::{Path, PathBuf},
    ptr,
};
use tiff::decoder::{Decoder, DecodingResult};
use x3fuse_engine::{rendered_output::x3f_session_export_rendered, *};

fn c(s: &str) -> CString {
    CString::new(s).unwrap()
}
fn p(path: &Path) -> CString {
    c(path.to_str().unwrap())
}
const DNG: &[u8] = &[
    73, 73, 42, 0, 8, 0, 0, 0, 1, 0, 18, 198, 1, 0, 4, 0, 0, 0, 1, 4, 0, 0, 0, 0, 0, 0,
];
#[derive(Default)]
struct Progress {
    calls: Vec<(u32, u32)>,
    cancel_after_band: *const X3fCancel,
}

unsafe extern "C" fn progress(ctx: *mut c_void, rows: u32, total: u32) {
    let state = unsafe { &mut *ctx.cast::<Progress>() };
    state.calls.push((rows, total));
    if !state.cancel_after_band.is_null() && rows > 0 && rows < total {
        unsafe { x3f_cancel_set(state.cancel_after_band) };
    }
}

struct Job {
    root: PathBuf,
    source: PathBuf,
    spool: PathBuf,
    handle: *mut X3fSession,
    meta: Value,
    recipe: Value,
    rgb: Vec<f32>,
}
impl Job {
    fn new(label: &str, w: u32, h: u32) -> Self {
        let root = std::env::temp_dir().join(format!("bounded-{label}-{}", std::process::id()));
        fs::create_dir(&root).unwrap();
        let source = root.join("source.dng");
        let spool = root.join("source.rgb32f");
        fs::write(&source, DNG).unwrap();
        let meta = json!({"width":w,"height":h,"orientation":6,"sourceRevision":format!("{:x}",Sha256::digest(DNG)),"decoderIdentity":"apple-raw-v1:test:8.dng","asShotTemperature":5500,"asShotTint":1,"baselineExposure":0});
        let mut handle = ptr::null_mut();
        assert_eq!(
            unsafe {
                x3f_session_open_apple_metadata(
                    p(&source).as_ptr(),
                    c(&meta.to_string()).as_ptr(),
                    ptr::null(),
                    &mut handle,
                    ptr::null_mut(),
                )
            },
            X3F_OK
        );
        let mut info = ptr::null_mut();
        assert_eq!(
            unsafe { x3f_session_info(handle, &mut info, ptr::null_mut()) },
            X3F_OK
        );
        let info_json: Value =
            serde_json::from_slice(unsafe { CStr::from_ptr(info) }.to_bytes()).unwrap();
        unsafe { x3f_string_free(info) };
        assert_eq!(info_json["width"], h);
        assert_eq!(info_json["height"], w);
        assert_eq!(info_json["isProxy"], false);
        let recipe = info_json["defaultRecipe"].clone();
        let rgb: Vec<_> = (0..w * h)
            .flat_map(|i| {
                [
                    0.07 + (i % 17) as f32 / 400.,
                    0.08 + (i % 31) as f32 / 200.,
                    (i % 107) as f32 / 82. - 0.02,
                ]
            })
            .collect();
        fs::write(&spool, bytemuck::cast_slice(&rgb)).unwrap();
        Self {
            root,
            source,
            spool,
            handle,
            meta,
            recipe,
            rgb,
        }
    }
    fn export(
        &self,
        out: &Path,
        recipe: &Value,
        opts: &Value,
        budget: u64,
        cancel: *const X3fCancel,
    ) -> i32 {
        self.export_progress(out, recipe, opts, budget, cancel, None)
    }
    fn export_progress(
        &self,
        out: &Path,
        recipe: &Value,
        opts: &Value,
        budget: u64,
        cancel: *const X3fCancel,
        state: Option<&mut Progress>,
    ) -> i32 {
        let (callback, ctx): (bounded_export::X3fExportProgress, _) = match state {
            None => (None, ptr::null_mut()),
            Some(state) => (Some(progress), ptr::from_mut(state).cast()),
        };
        let mut error = ptr::null_mut();
        let code = unsafe {
            x3f_session_export_bounded(
                self.handle,
                c(&recipe.to_string()).as_ptr(),
                p(&self.spool).as_ptr(),
                p(&self.root).as_ptr(),
                p(out).as_ptr(),
                c(&opts.to_string()).as_ptr(),
                budget,
                cancel,
                callback,
                ctx,
                &mut error,
            )
        };
        if !error.is_null() {
            eprintln!(
                "{code}: {}",
                unsafe { CStr::from_ptr(error) }.to_string_lossy()
            );
            unsafe { x3f_string_free(error) };
        }
        code
    }
    fn reference(&self, out: &Path, recipe: &Value, opts: &Value) {
        let rgba: Vec<f32> = self
            .rgb
            .chunks_exact(3)
            .flat_map(|p| [p[0], p[1], p[2], 1.])
            .collect();
        unsafe {
            let mut full = ptr::null_mut();
            assert_eq!(
                x3f_session_open_apple_raw(
                    p(&self.source).as_ptr(),
                    rgba.as_ptr(),
                    rgba.len(),
                    c(&self.meta.to_string()).as_ptr(),
                    ptr::null(),
                    &mut full,
                    ptr::null_mut()
                ),
                X3F_OK
            );
            assert_eq!(
                x3f_session_export_rendered(
                    full,
                    c(&recipe.to_string()).as_ptr(),
                    p(out).as_ptr(),
                    c(&opts.to_string()).as_ptr(),
                    false,
                    ptr::null(),
                    ptr::null_mut()
                ),
                X3F_OK
            );
            x3f_session_free(full);
        }
    }
}
impl Drop for Job {
    fn drop(&mut self) {
        unsafe { x3f_session_free(self.handle) };
        fs::remove_dir_all(&self.root).unwrap();
    }
}
fn options() -> Value {
    json!({"format":"tiff","colorProfile":"adobeRgb","compress":false,"jpegQuality":86})
}
fn samples(path: &Path) -> ((u32, u32), Vec<u16>) {
    let mut dec = Decoder::new(fs::File::open(path).unwrap()).unwrap();
    let size = dec.dimensions().unwrap();
    let DecodingResult::U16(data) = dec.read_image().unwrap() else {
        panic!("not RGB16")
    };
    (size, data)
}
const BUDGET: u64 = 64 << 20;

#[test]
#[ignore = "requires X3F_FIXTURE and a GPU"]
fn prepared_sigma_tiff_matches_and_never_changes_preparation() {
    let fixture = PathBuf::from(std::env::var_os("X3F_FIXTURE").expect("set X3F_FIXTURE"));
    let root = std::env::temp_dir().join(format!("sigma-bounded-{}", std::process::id()));
    fs::create_dir(&root).unwrap();
    let out = root.join("bounded.tif");
    let reference = root.join("reference.tif");
    let options = c(&options().to_string());
    let mut session = ptr::null_mut();
    unsafe {
        assert_eq!(
            x3f_session_open(
                p(&fixture).as_ptr(),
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
        let value: Value = serde_json::from_slice(CStr::from_ptr(info).to_bytes()).unwrap();
        x3f_string_free(info);
        let mut recipe = value["defaultRecipe"].clone();
        recipe["fillLight"] = json!(0.25);
        let export = |recipe: &Value| {
            x3f_session_export_bounded(
                session,
                c(&recipe.to_string()).as_ptr(),
                ptr::null(),
                p(&root).as_ptr(),
                p(&out).as_ptr(),
                options.as_ptr(),
                BUDGET,
                ptr::null(),
                None,
                ptr::null_mut(),
                ptr::null_mut(),
            )
        };
        let mut changed = recipe.clone();
        changed["denoise"] = json!(if recipe["denoise"] == 0 { 1 } else { 0 });
        let prep = |r: &Value, cap| {
            x3f_session_prepare_sigma_export(
                session,
                c(&r.to_string()).as_ptr(),
                cap,
                ptr::null(),
                ptr::null_mut(),
            )
        };
        assert_eq!(
            prep(&recipe, 1 << 20),
            X3F_OK,
            "matching resident scene needs no cold admission"
        );
        assert_eq!(
            export(&changed),
            X3F_ERR_RESOURCE,
            "bounded output alone must never change preparation"
        );
        assert_eq!(prep(&changed, 0), X3F_ERR_RESOURCE);
        assert_eq!(prep(&changed, 1 << 20), X3F_ERR_RESOURCE);
        assert_eq!(export(&changed), X3F_ERR_RESOURCE);
        assert!(!out.exists());
        assert_eq!(prep(&changed, 8u64 << 30), X3F_OK);
        assert_eq!(export(&changed), X3F_OK);
        x3f_session_free(session);

        // Independent fast reference starts with a fresh, default-prepared scene.
        session = ptr::null_mut();
        assert_eq!(
            x3f_session_open(
                p(&fixture).as_ptr(),
                ptr::null(),
                &mut session,
                ptr::null_mut()
            ),
            X3F_OK
        );
        assert_eq!(
            x3f_session_export_rendered(
                session,
                c(&changed.to_string()).as_ptr(),
                p(&reference).as_ptr(),
                options.as_ptr(),
                false,
                ptr::null(),
                ptr::null_mut()
            ),
            X3F_OK
        );
        x3f_session_free(session);
    }
    let (ref_size, ref_samples) = samples(&reference);
    let (size, actual) = samples(&out);
    assert_eq!(size, ref_size);
    assert_eq!(ref_samples.len(), actual.len());
    assert_eq!(
        ref_samples
            .iter()
            .zip(actual.iter())
            .position(|(a, b)| a != b),
        None,
        "first differing Sigma sample"
    );
    fs::remove_dir_all(root).unwrap();
}

#[test]
fn inspect_and_reject_incompatible_or_incomplete_inputs_without_writing_output() {
    let j = Job::new("validation", 17, 9);
    assert_eq!(
        unsafe {
            x3f_session_prepare_sigma_export(
                j.handle,
                c(&j.recipe.to_string()).as_ptr(),
                BUDGET,
                ptr::null(),
                ptr::null_mut(),
            )
        },
        X3F_ERR_UNSUPPORTED
    );
    let out = j.root.join("result.tiff");
    let preflight = |bytes| unsafe {
        x3f_session_bounded_preflight(
            j.handle,
            c(&j.recipe.to_string()).as_ptr(),
            c(&options().to_string()).as_ptr(),
            p(&j.root).as_ptr(),
            p(&out).as_ptr(),
            bytes,
            ptr::null(),
            ptr::null_mut(),
        )
    };
    assert_eq!(preflight(17 * 9 * 12), X3F_OK);
    assert_eq!(preflight(17 * 9 * 12 + 1), X3F_ERR_INVALID);
    assert!(!j.root.join(".bounded-developed-v1.json").exists());
    let run = |recipe: &Value| j.export(&out, recipe, &options(), BUDGET, ptr::null());
    assert_eq!(
        unsafe {
            x3f_session_export_rendered(
                j.handle,
                c(&j.recipe.to_string()).as_ptr(),
                p(&out).as_ptr(),
                c(&options().to_string()).as_ptr(),
                false,
                ptr::null(),
                ptr::null_mut(),
            )
        },
        X3F_ERR_UNSUPPORTED
    );
    let mut reduced = j.meta.clone();
    reduced["originalWidth"] = json!(34);
    reduced["originalHeight"] = json!(18);
    let mut empty = ptr::null_mut();
    assert_eq!(
        unsafe {
            x3f_session_open_apple_metadata(
                p(&j.source).as_ptr(),
                c(&reduced.to_string()).as_ptr(),
                ptr::null(),
                &mut empty,
                ptr::null_mut(),
            )
        },
        X3F_ERR_UNSUPPORTED
    );
    assert!(empty.is_null());
    let mut wb = j.recipe.clone();
    wb["temperature"] = json!(6400);
    assert_eq!(run(&wb), X3F_ERR_INVALID);
    let mut unknown = j.recipe.clone();
    unknown["newRenderer"] = json!(true);
    assert_eq!(run(&unknown), X3F_ERR_INVALID);
    assert_eq!(
        j.export(&out, &j.recipe, &options(), 0, ptr::null()),
        X3F_ERR_RESOURCE
    );
    let cancelled = x3f_cancel_new();
    unsafe { x3f_cancel_set(cancelled) };
    assert_eq!(
        j.export(&out, &j.recipe, &options(), BUDGET, cancelled),
        X3F_ERR_CANCELLED
    );
    unsafe { x3f_cancel_free(cancelled) };
    let alias = j.root.join("alias");
    fs::hard_link(&j.spool, &alias).unwrap();
    assert_eq!(
        j.export(&alias, &j.recipe, &options(), BUDGET, ptr::null()),
        X3F_ERR_INVALID
    );
    assert_eq!(
        j.export(&j.source, &j.recipe, &options(), BUDGET, ptr::null()),
        X3F_ERR_INVALID
    );
    let mut invalid = j.rgb.clone();
    invalid[9] = f32::NAN;
    fs::write(&j.spool, bytemuck::cast_slice(&invalid)).unwrap();
    assert_eq!(run(&j.recipe), X3F_ERR_INVALID);
    fs::write(&j.spool, &[0; 24]).unwrap();
    assert_eq!(run(&j.recipe), X3F_ERR_INVALID);
    fs::write(&j.source, [DNG, &[1]].concat()).unwrap();
    assert_eq!(run(&j.recipe), X3F_ERR_CONFLICT);
    assert!(!out.exists());
}

#[test]
fn resumed_bands_match_full_export_and_finished_checkpoint_skips_gpu() {
    let j = Job::new("parity", 1107, 61);
    let mut recipe = j.recipe.clone();
    recipe["exposure"] = json!(0.3);
    let opts = options();
    let reference = j.root.join("reference.tif");
    j.reference(&reference, &recipe, &opts);
    let out = j.root.join("result.tif");
    let export = |out: &Path, budget| j.export(out, &recipe, &opts, budget, ptr::null());
    let expected = samples(&reference);
    let total = expected.0 .1;
    let token = x3f_cancel_new();
    let mut interrupted = Progress {
        calls: vec![],
        cancel_after_band: token,
    };
    assert_eq!(
        j.export_progress(&out, &recipe, &opts, BUDGET, token, Some(&mut interrupted)),
        X3F_ERR_CANCELLED
    );
    unsafe { x3f_cancel_free(token) };
    assert!(!out.exists());
    assert_eq!(interrupted.calls.len(), 2);
    assert_eq!(interrupted.calls[0], (0, total));
    let (rows, reported_total) = interrupted.calls[1];
    assert_eq!(reported_total, total);
    assert!(
        rows > 0 && rows < total,
        "cancelled render must not announce encoding"
    );
    let marker = j.root.join(".bounded-developed-v1.json");
    let m: Value = serde_json::from_slice(&fs::read(&marker).unwrap()).unwrap();
    assert_eq!(m["rows"], rows);
    let data = j.root.join(m["name"].as_str().unwrap());
    // A torn next band is never reported or included in the resumed prefix.
    fs::OpenOptions::new()
        .append(true)
        .open(&data)
        .unwrap()
        .write_all(&[0xdd; 55])
        .unwrap();
    let mut resumed = Progress::default();
    assert_eq!(
        j.export_progress(
            &out,
            &recipe,
            &opts,
            BUDGET,
            ptr::null(),
            Some(&mut resumed)
        ),
        X3F_OK
    );
    assert_eq!(resumed.calls.first(), Some(&(rows, total)));
    assert_eq!(resumed.calls.last(), Some(&(total, total)));
    assert!(resumed
        .calls
        .windows(2)
        .all(|p| p[0].0 < p[1].0 && p[1].1 == total));
    assert_eq!(expected, samples(&out));
    assert_eq!(export(&out, BUDGET), X3F_ERR_EXISTS);
    assert_eq!(export(&j.root.join("no-callback.tif"), 2 << 20), X3F_OK);
    // A small codec-only budget cannot initialize the renderer.
    let mut jpeg = opts.clone();
    jpeg["format"] = json!("jpeg");
    jpeg["resize"] = json!({"maxWidth":67,"maxHeight":41,"method":"lanczos3"});
    let jpg = j.root.join("resumed.jpg");
    let refjpg = j.root.join("reference.jpg");
    j.reference(&refjpg, &recipe, &jpeg);
    let mut encoding = Progress::default();
    assert_eq!(
        j.export_progress(
            &jpg,
            &recipe,
            &jpeg,
            2 << 20,
            ptr::null(),
            Some(&mut encoding)
        ),
        X3F_OK
    );
    assert_eq!(encoding.calls, [(total, total)]);
    assert_eq!(fs::read(&jpg).unwrap(), fs::read(refjpg).unwrap());
    // Corrupting committed bytes without changing the file length invalidates resume.
    let mut corrupt = fs::read(&data).unwrap();
    corrupt[5] ^= 0xff;
    fs::write(&data, corrupt).unwrap();
    let bad = j.root.join("bad.tif");
    assert_eq!(export(&bad, BUDGET), X3F_ERR_CONFLICT);
    assert!(!bad.exists());
}
