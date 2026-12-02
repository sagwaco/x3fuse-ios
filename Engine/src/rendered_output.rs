//! Configurable rendered JPEG and TIFF exports. Legacy C entry points remain unchanged.
use super::{
    check, exists, ffi, invalid, publish, session, text, token, Result, X3fCancel, X3fSession,
};
use serde::Deserialize;
use std::{ffi::c_char, path::Path, sync::atomic::AtomicBool};
use x3f_render::{ColorProfile, ExportResize, RenderOptions};

#[derive(Deserialize)]
#[serde(rename_all = "lowercase")]
pub(super) enum Format {
    Jpeg,
    Tiff,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub(super) struct Options {
    pub format: Format,
    pub jpeg_quality: u8,
    pub compress: bool,
    pub color_profile: ColorProfile,
    pub resize: Option<ExportResize>,
}

impl Options {
    pub(super) fn parse(options: &str) -> Result<Self> {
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
        Ok(options)
    }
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
        let options = Options::parse(options)?;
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
            Some(resize) => {
                #[cfg(all(target_os = "ios", not(target_abi = "sim")))]
                if resize.dimensions(image.width, image.height)? != (image.width, image.height) {
                    // imageops can retain an f32 intermediate, filtered frame, weights and
                    // quantized output together. The rendered RGB16 frame is already resident.
                    let pixels = u64::from(image.width) * u64::from(image.height);
                    if super::sfd::available() < pixels.saturating_mul(48).saturating_add(192 << 20)
                    {
                        super::x3f_renderer_release_caches();
                        return Err(super::Error(
                            super::X3F_ERR_RESOURCE,
                            "Full-frame resize no longer fits in memory".into(),
                        ));
                    }
                }
                image.resize_for_export(resize, cancel)?
            }
            None => image,
        };
        check(cancel)?;
        publish(&target, replace, cancel, |temp| -> Result<()> {
            let encoded = match options.format {
                Format::Jpeg => image.write_jpeg(temp, options.jpeg_quality),
                Format::Tiff => image.write_tiff(temp, options.compress, cancel),
            };
            check(cancel)?;
            encoded?;
            std::fs::File::open(temp)?.sync_all()?;
            session.verify_revision(cancel)
        })
    })
}
