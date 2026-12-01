//! Configurable rendered JPEG and TIFF exports. Legacy C entry points remain unchanged.
use super::{
    check, exists, ffi, fs, invalid, publish, session, text, token, Result, X3fCancel, X3fSession,
};
use serde::Deserialize;
use std::{ffi::c_char, path::Path, sync::atomic::AtomicBool};
use x3f_render::{ColorProfile, ExportResize, RenderOptions};

#[derive(Deserialize)]
#[serde(rename_all = "lowercase")]
enum Format {
    Jpeg,
    Tiff,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
struct Options {
    format: Format,
    jpeg_quality: u8,
    compress: bool,
    color_profile: ColorProfile,
    resize: Option<ExportResize>,
}

/// # Safety
/// See x3fuse_engine.h. Strings must remain valid for the duration of the call.
#[no_mangle]
pub unsafe extern "C" fn x3f_session_export_rendered(
    s: *mut X3fSession,
    recipe_json: *const c_char,
    out_path: *const c_char,
    options_json: *const c_char,
    replace: bool,
    cancel: *const X3fCancel,
    error: *mut *mut c_char,
) -> i32 {
    ffi(error, || {
        // SAFETY: the caller passes NUL-terminated strings or NULL.
        let (recipe, out, options) = unsafe {
            (
                text(recipe_json, "recipe_json")?,
                text(out_path, "out_path")?,
                text(options_json, "options_json")?,
            )
        };
        if options.len() > 4096 {
            return Err(invalid("Export options are too large"));
        }
        let options: Options =
            serde_json::from_str(options).map_err(|e| invalid(format!("Export options: {e}")))?;
        if !(1..=100).contains(&options.jpeg_quality) {
            return Err(invalid("JPEG quality must be 1..100"));
        }
        if let Some(resize) = options.resize {
            resize.validate().map_err(invalid)?;
        }
        let none = AtomicBool::new(false);
        let cancel = token(cancel, &none);
        let mut session = session(s)?;
        session.check_full_resolution()?;
        let target = session.target(Path::new(out))?;
        exists(&target, replace)?;
        check(cancel)?;
        let image = session.render_with(
            recipe,
            RenderOptions {
                color_profile: options.color_profile,
                ..Default::default()
            },
            cancel,
        )?;
        let image = match options.resize {
            Some(resize) => image.resize_for_export(resize, cancel)?,
            None => image,
        };
        check(cancel)?;
        publish(&target, replace, cancel, |temp| -> Result<()> {
            match options.format {
                Format::Jpeg => fs::write(temp, image.jpeg(options.jpeg_quality)?)?,
                Format::Tiff => image.write_tiff(temp, options.compress, cancel)?,
            }
            Ok(())
        })
    })
}
