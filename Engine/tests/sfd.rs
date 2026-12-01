//! Local-corpus measurements. Run each case in a separate process for peak RSS.
use sha2::{Digest, Sha256};
use std::{
    path::PathBuf,
    sync::atomic::{AtomicBool, Ordering},
};
use x3f_core::{prepare_scene_linear, ConversionStage, SceneLinearOptions, X3iSource};
use x3f_render::{EditRecipe, PreparedImage, RenderOptions, Renderer};

fn fixture() -> PathBuf {
    std::env::var_os("X3F_SFD_FIXTURE")
        .expect("set X3F_SFD_FIXTURE to a real X3I")
        .into()
}

fn measure(source: X3iSource) {
    let path = fixture();
    let container = x3f_core::X3iContainer::open(&path).unwrap();
    let recipe = EditRecipe {
        x3i_source: source,
        ..Default::default()
    };
    let cancel = AtomicBool::new(false);
    let scene = prepare_scene_linear(
        &path,
        &SceneLinearOptions {
            x3i_source: source,
            highlight_recovery: true,
            denoise_intensity: recipe.denoise,
            denoise_options: recipe.denoise_options,
            ..Default::default()
        },
        &cancel,
        |_| (),
    )
    .unwrap();
    eprintln!(
        "{source:?} sensor={:?} frames={} scene={}x{}",
        container.sensor_size(),
        container.frames().len(),
        scene.width,
        scene.height
    );
    let prepared = PreparedImage::new(scene, &cancel)
        .unwrap()
        .with_camera_profiles(x3f_render::read_camera_profiles(&path, &cancel).unwrap());
    let image = Renderer::new()
        .unwrap()
        .render_prepared(
            &prepared,
            &recipe,
            RenderOptions {
                max_dimension: Some(1024),
                rgba8: true,
                ..Default::default()
            },
            &cancel,
        )
        .unwrap();
    eprintln!(
        "{}x{} preview sha256={:x}",
        image.width,
        image.height,
        Sha256::digest(image.rgba8().unwrap())
    );
}

#[test]
#[ignore = "requires real camera X3I, Metal and multi-GB host memory"]
fn middle() {
    measure(X3iSource::MiddleExposure)
}
#[test]
#[ignore = "requires real camera X3I, Metal and multi-GB host memory"]
fn merged() {
    measure(X3iSource::Merge)
}

#[test]
#[ignore = "requires real camera X3I"]
fn cancel_merge() {
    let cancel = AtomicBool::new(false);
    let mut decodes = 0;
    let result = prepare_scene_linear(
        &fixture(),
        &SceneLinearOptions::default(),
        &cancel,
        |stage| {
            if matches!(stage, ConversionStage::Decode) {
                decodes += 1;
                if decodes == 2 {
                    cancel.store(true, Ordering::SeqCst);
                }
            }
        },
    );
    assert!(matches!(result, Err(x3f_core::Error::Cancelled)));
    assert_eq!(decodes, 2);
}

#[cfg(not(target_os = "ios"))]
#[test]
#[ignore = "requires real camera X3I and Metal"]
fn native_budget_rejection_and_middle_retry() {
    let cancel = AtomicBool::new(false);
    let mut session = x3fuse_engine::Session::open(&fixture(), &cancel).unwrap();
    let info: serde_json::Value = serde_json::from_str(&session.info().unwrap()).unwrap();
    let required = info["sfdRequiredBytes"].as_u64().unwrap();
    let middle = &info["defaultRecipe"];
    assert!(middle.get("x3iSource").is_none());
    let mut merged = middle.clone();
    merged["x3iSource"] = "merge".into();
    let merged = merged.to_string();
    assert!(session.edited(&session.recipe(&merged).unwrap()));
    let dir = std::env::temp_dir().join(format!("sfd-fallback-{}", std::process::id()));
    std::fs::create_dir(&dir).unwrap();
    let sidecar = dir.join("capture.json");
    let document = session.write_sidecar(&sidecar, &merged, 1, None).unwrap();
    let bytes = std::fs::read(&sidecar).unwrap();
    assert!(session.read_sidecar(&sidecar).unwrap().is_some());
    let before = session.render(&middle.to_string(), 256, &cancel).unwrap();
    let error = session.render(&merged, 256, &cancel).unwrap_err();
    assert!(format!("{error:?}").contains("0 MiB available"));
    assert_eq!(
        before,
        session.render(&middle.to_string(), 256, &cancel).unwrap()
    );
    assert_eq!(std::fs::read(&sidecar).unwrap(), bytes);
    let mut future: serde_json::Value = serde_json::from_str(&document.to_json()).unwrap();
    future["recipe"]["x3iSource"] = "unknown-exposure-mode".into();
    let bytes = future.to_string().into_bytes();
    std::fs::write(&sidecar, &bytes).unwrap();
    assert!(session
        .write_sidecar(&sidecar, &middle.to_string(), 2, None)
        .is_err());
    assert_eq!(std::fs::read(&sidecar).unwrap(), bytes);
    std::fs::remove_dir_all(dir).unwrap();
    eprintln!("required={required} bytes; refused CLI merge before allocation; default preview and sidecars unchanged");
}
