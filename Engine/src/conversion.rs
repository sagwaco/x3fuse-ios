//! Path-only Sigma conversions. No edit recipe, prepared scene or renderer.
use super::*;
use std::os::unix::fs::FileExt;
use x3f_core::{ColorMode, OutputFormat, ProcessOptions};

const MIB: u64 = 1 << 20;
const MAX_FRAME: u64 = 192 * MIB;
const MAX_PIXELS: u64 = 32_000_000;

// Core decodes from a file/window. Put mobile limits on the directory and
// image allocations before opening it, without reading any pixel payload.
fn memory_estimate(
    file: &fs::File,
    base: u64,
    size: u64,
    container: bool,
    jpeg: bool,
) -> Result<u64> {
    if size > if container { 1024 * MIB } else { MAX_FRAME } || size < 16 {
        return Err(invalid(
            "Sigma input exceeds supported frame or container size",
        ));
    }
    let read = |offset: u64, buf: &mut [u8]| -> Result<()> {
        if offset > size || buf.len() as u64 > size - offset {
            return Err(invalid("Sigma section is outside the file"));
        }
        Ok(file.read_exact_at(buf, base + offset)?)
    };
    let word = |b: &[u8]| u32::from_le_bytes(b[..4].try_into().unwrap()) as u64;
    let mut tail = [0; 4];
    read(size - 4, &mut tail)?;
    let dir = word(&tail);
    let mut entry = [0; 12];
    read(dir, &mut entry)?;
    let count = word(&entry[8..]);
    if entry[..4] != *if container { b"SECf" } else { b"SECd" }
        || count > if container { 32 } else { 128 }
    {
        return Err(invalid("Unsupported Sigma directory"));
    }
    let mut required = 0;
    for i in 0..count {
        read(dir + 12 + i * 12, &mut entry)?;
        let offset = word(&entry);
        let length = word(&entry[4..]);
        if offset + length > dir {
            return Err(invalid("Sigma section exceeds its frame"));
        }
        if container {
            if &entry[8..] == b"FRAM" {
                required = required.max(memory_estimate(file, base + offset, length, false, jpeg)?);
            }
        } else {
            let mut header = [0; 24];
            read(offset, &mut header[..4])?;
            if &header[..4] == b"SECi" {
                read(offset, &mut header)?;
                let pixels = word(&header[16..]) * word(&header[20..]);
                if pixels == 0 || pixels > MAX_PIXELS {
                    return Err(invalid("Sigma image exceeds the 32 MP conversion limit"));
                }
                if !jpeg {
                    required = required.max(pixels * 48);
                } else if word(&header[8..]) == 2 && word(&header[12..]) == 18 {
                    if length > 64 * MIB {
                        return Err(invalid("Embedded JPEG exceeds the 64 MiB limit"));
                    }
                    required = required.max(length);
                }
            }
        }
    }
    Ok(required)
}

#[cfg(any(target_os = "ios", test))]
fn admit_original(required: u64, available: u64) -> Result<()> {
    if available < required {
        return Err(Error(
            X3F_ERR_RESOURCE,
            format!("Original Sigma conversion needs {} MiB of available app memory; {} MiB available. Resume when more memory is available.", required.div_ceil(MIB), available / MIB),
        ));
    }
    Ok(())
}

#[derive(serde::Deserialize)]
#[serde(rename_all = "camelCase")]
enum Profile {
    Srgb,
    AdobeRgb,
    ProPhotoRgb,
    None,
}

#[derive(Default, serde::Deserialize)]
#[serde(default, rename_all = "camelCase", deny_unknown_fields)]
struct Settings {
    compress: Option<bool>,
    highlight_recovery: Option<bool>,
    color_profile: Option<Profile>,
    cineon: Option<bool>,
    color_mode: Option<String>,
    denoise_intensity: Option<u8>,
    denoise_options: Option<x3f_core::DenoiseOptions>,
}

impl Settings {
    fn parse(json: &str, format: OutputFormat) -> Result<ProcessOptions> {
        use x3f_core::ColorEncoding;
        if json.len() > 4096 {
            return Err(invalid("Original conversion options are too large"));
        }
        let s: Self = serde_json::from_str(json)
            .map_err(|e| invalid(format!("Original conversion options: {e}")))?;
        if format != OutputFormat::Tiff
            && (s.color_profile.is_some() || s.cineon.is_some() || s.color_mode.is_some())
        {
            return Err(invalid(
                "Color profile, Cineon and camera mode require original TIFF",
            ));
        }
        if format != OutputFormat::Dng && s.highlight_recovery.is_some() {
            return Err(invalid("Highlight recovery requires DNG"));
        }
        if format == OutputFormat::Jpeg
            && (s.compress.is_some()
                || s.denoise_intensity.is_some()
                || s.denoise_options.is_some())
        {
            return Err(invalid(
                "Embedded JPEG uses the camera bytes without processing",
            ));
        }
        let encoding = match s.color_profile.unwrap_or(Profile::Srgb) {
            Profile::Srgb => ColorEncoding::Srgb,
            Profile::AdobeRgb => ColorEncoding::AdobeRgb,
            Profile::ProPhotoRgb => ColorEncoding::ProPhotoRgb,
            Profile::None => ColorEncoding::None,
        };
        let cineon = s.cineon.unwrap_or(false);
        if cineon && encoding == ColorEncoding::None {
            return Err(invalid("Cineon requires an RGB profile"));
        }
        if s.color_mode.is_some() && (cineon || encoding == ColorEncoding::None) {
            return Err(invalid(
                "A camera mode requires an RGB profile without Cineon",
            ));
        }
        let color_mode = s
            .color_mode
            .map(|v| v.parse::<ColorMode>().map_err(|e| invalid(e.to_string())))
            .transpose()?;
        let denoise_intensity = s.denoise_intensity.unwrap_or(10);
        if denoise_intensity > 10 {
            return Err(invalid("Denoise intensity must be 0 through 10"));
        }
        let denoise_options = s.denoise_options.unwrap_or_default();
        denoise_options.validate().map_err(invalid)?;
        Ok(ProcessOptions {
            color_encoding: encoding,
            cineon,
            color_mode,
            denoise_intensity,
            denoise_options,
            ..standard_options(
                s.compress.unwrap_or(false),
                s.highlight_recovery.unwrap_or(false),
            )
        })
    }
}

fn standard_options(compress: bool, recovery: bool) -> ProcessOptions {
    ProcessOptions {
        compress,
        dng_highlight_recovery: recovery,
        x3i_source: X3iSource::MiddleExposure,
        ..Default::default()
    }
}

pub(super) fn convert(
    source: &Path,
    out: &Path,
    format: OutputFormat,
    compress: bool,
    recovery: bool,
    opcodes: Option<&Path>,
    replace: bool,
    cancel: &AtomicBool,
) -> Result<Vec<String>> {
    convert_with(
        source,
        out,
        format,
        standard_options(compress, recovery),
        opcodes,
        replace,
        cancel,
    )
}

fn convert_with(
    source: &Path,
    out: &Path,
    format: OutputFormat,
    mut options: ProcessOptions,
    opcodes: Option<&Path>,
    replace: bool,
    cancel: &AtomicBool,
) -> Result<Vec<String>> {
    check(cancel)?;
    let stamp = Stamp::read(source)?;
    let kind = source_kind(source)?;
    let target = export_target(source, out)?;
    exists(&target, replace)?;
    let jpeg = format == OutputFormat::Jpeg;
    let dng = format == OutputFormat::Dng;
    let recovery = options.dng_highlight_recovery;
    if (options.compress && jpeg) || (recovery && !dng) {
        return Err(invalid(
            "Compression requires TIFF or DNG; highlight recovery requires DNG",
        ));
    }
    if dng && !recovery && opcodes.is_none_or(|d| !d.is_dir()) {
        return Err(invalid(
            "DNG export needs the opcodes folder for lens correction",
        ));
    }
    let _estimate = memory_estimate(
        &fs::File::open(source)?,
        0,
        stamp.0,
        kind == Kind::X3i,
        jpeg,
    )?;
    #[cfg(target_os = "ios")]
    {
        let available = sfd::available();
        // Some simulators have no headroom measurement. On device, zero must pause the job.
        if available != 0 || !cfg!(target_abi = "sim") {
            admit_original(_estimate + (if jpeg { 64 } else { 128 }) * MIB, available)?;
        }
    }
    options.opcodes_dir = opcodes.filter(|_| dng && !recovery).map(Path::to_owned);
    if dng {
        options.color_mode = Some(ColorMode::AsShot);
    }
    let requested = options.color_mode;
    let mut reason = String::new();
    if let Some(mode) = requested {
        check(cancel)?;
        // Frame 0 holds the camera metadata of an X3I.
        let reader = if kind == Kind::X3i {
            x3f_core::X3iContainer::open(source).and_then(|c| c.open_frame(0))
        } else {
            x3f_core::Reader::open(source)
        };
        match reader.and_then(|mut r| r.available_color_modes()) {
            Ok(modes) if modes.contains(&ColorMode::Standard) => {
                if mode != ColorMode::AsShot && !modes.contains(&mode) {
                    options.color_mode = Some(ColorMode::Standard);
                    reason = "this camera does not have it".into();
                }
            }
            _ => {
                options.color_mode = None;
                if !dng {
                    reason = "no camera modes available".into();
                }
            }
        }
    }
    let mut warnings = Vec::new();
    publish(&target, replace, cancel, |temp| {
        let report = loop {
            match x3f_core::convert_file(source, temp, format, &options, cancel, |_| ()) {
                // Core reports unusable as-shot calibration as invalid data.
                Err(x3f_core::Error::InvalidData(error)) if options.color_mode.is_some() => {
                    options.color_mode = (options.color_mode != Some(ColorMode::Standard))
                        .then_some(ColorMode::Standard);
                    reason = error;
                }
                Err(x3f_core::Error::Io { source, .. }) => return Err(source.into()),
                result => break result?,
            }
        };
        if let Some(mode) = requested.filter(|_| !reason.is_empty()) {
            warnings.push(match options.color_mode {
                Some(used) => format!("Used the {used} color mode instead of {mode}: {reason}"),
                None => format!("Exported without the {mode} color mode: {reason}"),
            });
        }
        warnings.extend(report.warnings);
        if Stamp::read(source)? != stamp {
            return Err(Error(
                X3F_ERR_CONFLICT,
                "The source changed during conversion".into(),
            ));
        }
        Ok(())
    })?;
    Ok(warnings)
}

#[cfg(test)]
#[test]
fn original_memory_refusals_are_resumable() {
    for available in [0, 128 * MIB - 1] {
        assert!(matches!(
            admit_original(128 * MIB, available),
            Err(Error(X3F_ERR_RESOURCE, _))
        ));
    }
    assert!(admit_original(128 * MIB, 128 * MIB).is_ok());
}

#[cfg(test)]
#[test]
fn private_staging_never_sweeps_exports_or_other_jobs() {
    use std::os::unix::fs::{symlink, MetadataExt};
    let tmp = std::env::temp_dir().join(format!("x3fuse-private-staging-{}", std::process::id()));
    fs::create_dir(&tmp).unwrap();
    let exports = tmp.join("Exports");
    fs::create_dir(&exports).unwrap();
    let unknown = exports.join(".user.partial");
    fs::write(&unknown, b"preserve").unwrap();
    let private = tmp.join("X3FusePublish-v1");
    symlink(&exports, &private).unwrap();
    assert!(staging_dir(&exports, Some(&tmp)).is_err());
    fs::remove_file(&private).unwrap();
    fs::create_dir(&private).unwrap();
    let other_job = private.join(".another-job.partial");
    fs::write(&other_job, b"preserve").unwrap();
    let dest = exports.join("photo.tif");
    let cancel = AtomicBool::new(false);
    let publish_test = |stop: bool| {
        publish_staged(&dest, false, &cancel, Some(&tmp), |pending| {
            assert_eq!(pending.parent().unwrap().parent(), Some(private.as_path()));
            assert!(!dest.exists());
            fs::write(pending, b"finished")?;
            cancel.store(stop, Ordering::SeqCst);
            Ok(())
        })
    };
    assert!(matches!(
        publish_test(true),
        Err(Error(X3F_ERR_CANCELLED, _))
    ));
    assert!(!dest.exists());
    cancel.store(false, Ordering::SeqCst);
    publish_test(false).unwrap();
    assert_eq!(fs::read(&dest).unwrap(), b"finished");
    assert_eq!(fs::read(&unknown).unwrap(), b"preserve");
    assert_eq!(fs::read(&other_job).unwrap(), b"preserve");
    assert_eq!(fs::read_dir(&private).unwrap().count(), 1);
    assert_eq!(staging_dir(&exports, None).unwrap(), exports);
    // A different device must retain the in-parent atomic publish strategy.
    let dev = Path::new("/dev");
    if fs::metadata(dev).unwrap().dev() != fs::metadata(&tmp).unwrap().dev() {
        assert_eq!(staging_dir(dev, Some(&tmp)).unwrap(), dev);
    }
    fs::remove_dir_all(tmp).unwrap();
}

/// # Safety
/// See x3fuse_engine.h. All strings and the optional cancel token are borrowed.
#[no_mangle]
pub unsafe extern "C" fn x3f_original_convert(
    source_path: *const c_char,
    out_path: *const c_char,
    format: i32,
    compress: bool,
    highlight_recovery: bool,
    opcodes_dir: *const c_char,
    cancel: *const X3fCancel,
    warnings_json: *mut *mut c_char,
    error: *mut *mut c_char,
) -> i32 {
    unsafe {
        original_ffi(
            source_path,
            out_path,
            format,
            opcodes_dir,
            cancel,
            warnings_json,
            error,
            |_| Ok(standard_options(compress, highlight_recovery)),
        )
    }
}

/// # Safety
/// See x3fuse_engine.h. All pointers follow the original conversion ABI.
#[no_mangle]
pub unsafe extern "C" fn x3f_original_convert_options(
    source_path: *const c_char,
    out_path: *const c_char,
    format: i32,
    options_json: *const c_char,
    opcodes_dir: *const c_char,
    cancel: *const X3fCancel,
    warnings_json: *mut *mut c_char,
    error: *mut *mut c_char,
) -> i32 {
    unsafe {
        original_ffi(
            source_path,
            out_path,
            format,
            opcodes_dir,
            cancel,
            warnings_json,
            error,
            |format| Settings::parse(text(options_json, "options_json")?, format),
        )
    }
}

unsafe fn original_ffi(
    source_path: *const c_char,
    out_path: *const c_char,
    format: i32,
    opcodes_dir: *const c_char,
    cancel: *const X3fCancel,
    warnings_json: *mut *mut c_char,
    error: *mut *mut c_char,
    options: impl FnOnce(OutputFormat) -> Result<ProcessOptions>,
) -> i32 {
    clear(warnings_json);
    ffi(error, || {
        let format = match format {
            0 => OutputFormat::Dng,
            1 => OutputFormat::Tiff,
            2 => OutputFormat::Jpeg,
            _ => return Err(invalid("Unknown original conversion format")),
        };
        let none = AtomicBool::new(false);
        let warnings = convert_with(
            Path::new(unsafe { text(source_path, "source_path")? }),
            Path::new(unsafe { text(out_path, "out_path")? }),
            format,
            options(format)?,
            if opcodes_dir.is_null() {
                None
            } else {
                Some(Path::new(unsafe { text(opcodes_dir, "opcodes_dir")? }))
            },
            false,
            token(cancel, &none),
        )?;
        if !warnings_json.is_null() {
            put(warnings_json, "warnings_json", json!(warnings).to_string())?;
        }
        Ok(())
    })
}
