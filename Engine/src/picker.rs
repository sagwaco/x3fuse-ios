//! A neutral pick samples prepared camera layers, not the tone-mapped display frame.
use super::*;

impl Session {
    fn picked_recipe(&self, json: &str, x: f32, y: f32, cancel: &AtomicBool) -> Result<String> {
        check(cancel)?;
        if self.decoder_identity.is_some() {
            return Err(Error(
                X3F_ERR_UNSUPPORTED,
                "Neutral sampling requires Sigma RAW".into(),
            ));
        }
        let mut recipe = self.recipe(json)?;
        self.check_source(cancel)?;
        let prepared = self
            .prepared
            .as_ref()
            .filter(|_| self.prepared_key == scene_key(&recipe))
            .ok_or_else(|| {
                Error(
                    X3F_ERR_CONFLICT,
                    "Preview preparation changed. Reopen the neutral picker.".into(),
                )
            })?;
        if recipe.raw_color.is_some() {
            let gains =
                x3f_render::pick_channel_gains(prepared.image(), &recipe, x, y).map_err(invalid)?;
            if let Some(raw) = &mut recipe.raw_color {
                raw.gains = gains;
            }
        } else {
            let (temperature, tint) =
                x3f_render::pick_white_balance(prepared.image(), &recipe, x, y).map_err(invalid)?;
            recipe.temperature = Some(temperature);
            recipe.tint = tint;
            recipe.white_balance_gains = None;
        }
        self.check_recipe(&recipe)?;
        check(cancel)?;
        Ok(edits::canonical(&recipe))
    }
}

/// # Safety
/// See `include/x3fuse_engine.h`. Outputs follow the owned string convention.
#[no_mangle]
pub unsafe extern "C" fn x3f_session_pick_wb(
    s: *const X3fSession,
    recipe_json: *const c_char,
    x: f32,
    y: f32,
    cancel: *const X3fCancel,
    out_json: *mut *mut c_char,
    error: *mut *mut c_char,
) -> i32 {
    clear(out_json);
    ffi(error, || {
        let json = unsafe { text(recipe_json, "recipe_json") }?;
        let none = AtomicBool::new(false);
        put(
            out_json,
            "out_json",
            session(s)?.picked_recipe(json, x, y, token(cancel, &none))?,
        )
    })
}
