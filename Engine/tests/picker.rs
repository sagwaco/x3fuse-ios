//! Run the calibrated reference comparison with X3F_FIXTURE set to a real color X3F.
use serde_json::{json, Value};
use std::{
    ffi::{CStr, CString},
    path::PathBuf,
    ptr,
    sync::atomic::AtomicBool,
};
use x3fuse_engine::*;

fn pick(
    session: *mut X3fSession,
    recipe: &Value,
    x: f32,
    y: f32,
    token: *const X3fCancel,
) -> std::result::Result<Value, i32> {
    let recipe = CString::new(recipe.to_string()).unwrap();
    let mut out = ptr::null_mut();
    let rc = unsafe {
        x3f_session_pick_wb(
            session,
            recipe.as_ptr(),
            x,
            y,
            token,
            &mut out,
            ptr::null_mut(),
        )
    };
    if rc != X3F_OK {
        assert!(out.is_null());
        return Err(rc);
    }
    unsafe {
        let result = serde_json::from_slice(CStr::from_ptr(out).to_bytes()).unwrap();
        x3f_string_free(out);
        Ok(result)
    }
}

#[test]
fn real_cropped_rotated_pick_matches_reference_camera_layers() {
    let Some(path) = std::env::var_os("X3F_FIXTURE").map(PathBuf::from) else {
        eprintln!("skipped: set X3F_FIXTURE to compare a real Sigma RAW");
        return;
    };
    let cpath = CString::new(path.to_str().unwrap()).unwrap();
    let mut session = ptr::null_mut();
    let base = unsafe {
        assert_eq!(
            x3f_session_open(cpath.as_ptr(), ptr::null(), &mut session, ptr::null_mut()),
            X3F_OK
        );
        let mut info = ptr::null_mut();
        assert_eq!(
            x3f_session_info(session, &mut info, ptr::null_mut()),
            X3F_OK
        );
        let info_json: Value = serde_json::from_slice(CStr::from_ptr(info).to_bytes()).unwrap();
        x3f_string_free(info);
        info_json["defaultRecipe"].clone()
    };
    // At 90 degrees clockwise (u,v) becomes (v,1-u), then crop maps into the oriented, uncropped scene.
    let (u, v) = (0.33, 0.58);
    let mut cropped = base.clone();
    cropped["crop"] = json!({"x":0.125,"y":0.25,"width":0.5,"height":0.5});
    cropped["rotation"] = json!(1);
    cropped["whiteBalanceGains"] = json!([1.8, 1, 1.25]);
    let normal = pick(session, &cropped, u, v, ptr::null()).unwrap();
    assert!(normal["whiteBalanceGains"].is_null());
    let mut infrared = cropped.clone();
    infrared["cameraProfile"] = Value::Null;
    infrared["monochrome"] = Value::Null;
    infrared["rawColor"] = json!({"gains":[2,1,1.25], "matrix":[0,0,1,0,1,0,1,0,0]});
    let raw = pick(session, &infrared, u, v, ptr::null()).unwrap();
    assert_eq!(
        raw["rawColor"]["matrix"],
        json!([0., 0., 1., 0., 1., 0., 1., 0., 0.])
    );
    for key in ["seed", "exposure", "rotation", "crop", "film"] {
        assert_eq!(raw[key], normal[key]);
    }
    assert_eq!(
        pick(session, &cropped, -0.01, v, ptr::null()),
        Err(X3F_ERR_INVALID)
    );
    let mut stale = cropped.clone();
    stale["denoise"] = json!(0);
    assert_eq!(
        pick(session, &stale, u, v, ptr::null()),
        Err(X3F_ERR_CONFLICT)
    );
    unsafe {
        let cancel = x3f_cancel_new();
        x3f_cancel_set(cancel);
        assert_eq!(
            pick(session, &cropped, u, v, cancel),
            Err(X3F_ERR_CANCELLED)
        );
        x3f_cancel_free(cancel);
        x3f_session_free(session);
    }
    let mut reference: x3f_render::EditRecipe = serde_json::from_value(base).unwrap();
    reference.crop = None;
    let options = x3f_core::SceneLinearOptions {
        denoise_intensity: reference.denoise,
        denoise_options: reference.denoise_options,
        highlight_recovery: true,
        x3i_source: reference.x3i_source,
        ..Default::default()
    };
    let scene =
        x3f_core::prepare_scene_linear(&path, &options, &AtomicBool::new(false), |_| ()).unwrap();
    let x = 0.125 + 0.5 * v;
    let y = 0.25 + 0.5 * (1. - u);
    let (k, tint) = x3f_render::pick_white_balance(&scene, &reference, x, y).unwrap();
    let gains = x3f_render::pick_channel_gains(&scene, &reference, x, y).unwrap();
    assert!((normal["temperature"].as_f64().unwrap() - f64::from(k)).abs() < 1.);
    assert!((normal["tint"].as_f64().unwrap() - f64::from(tint)).abs() < 0.1);
    for (i, expected) in gains.into_iter().enumerate() {
        assert!(
            (raw["rawColor"]["gains"][i].as_f64().unwrap() - f64::from(expected)).abs() < 0.001
        );
    }
    eprintln!(
        "{}: {:.0} K, tint {:.2}, layer gains {:?}",
        path.display(),
        k,
        tint,
        gains
    );
}
