//! Disk-backed development. Only the committed, synced and rehashed prefix is reusable.
use super::*;
use crate::rendered_output::{Format, Options};
use serde::{Deserialize, Serialize};
use std::{
    fs::{File, OpenOptions},
    io::{self, Cursor, Seek, Write},
    os::{
        fd::AsRawFd,
        unix::fs::{FileExt, MetadataExt, OpenOptionsExt},
    },
    sync::atomic::AtomicU64,
};
use x3f_core::SceneLinearImage;

const MARKER: &str = ".bounded-developed-v1.json";
const DATA_PREFIX: &str = ".bounded-rgb16-";
const CONTROL_BYTES: u64 = 128 << 10;
const MAX_BUDGET: u64 = 256 << 20;
#[cfg(all(target_os = "ios", not(target_abi = "sim")))]
const RESERVE: u64 = 192 << 20;

fn resource() -> Error {
    Error(
        X3F_ERR_RESOURCE,
        "Not enough memory for the next export band. Resume when more memory is available.".into(),
    )
}

pub(super) fn check_budget(budget: u64, cancel: &AtomicBool) -> Result<()> {
    check(cancel)?;
    if budget == 0 {
        return Err(resource());
    }
    #[cfg(all(target_os = "ios", not(target_abi = "sim")))]
    if sfd::available() <= RESERVE {
        return Err(resource());
    }
    Ok(())
}

fn phase_budget(budget: u64, cancel: &AtomicBool) -> Result<u64> {
    check_budget(budget, cancel)?;
    let budget = budget.min(MAX_BUDGET);
    #[cfg(all(target_os = "ios", not(target_abi = "sim")))]
    let budget = budget.min(sfd::available().saturating_sub(RESERVE));
    budget
        .checked_sub(CONTROL_BYTES)
        .filter(|&n| n != 0)
        .ok_or_else(resource)
}

fn scratch_name(name: &str) -> bool {
    name == MARKER || name.starts_with(DATA_PREFIX) || name == "X3FusePublish-v1"
}

fn conflict(message: &str) -> Error {
    Error(X3F_ERR_CONFLICT, message.into())
}

fn regular(path: &Path, writable: bool) -> Result<File> {
    // Never follow a substituted symlink or block opening a FIFO supplied as a spool.
    let file = OpenOptions::new()
        .read(true)
        .write(writable)
        .custom_flags(libc::O_NOFOLLOW | libc::O_NONBLOCK)
        .open(path)?;
    let m = file.metadata()?;
    if !m.is_file() || (writable && m.nlink() != 1) {
        return Err(invalid("Expected an unaliased regular scratch file"));
    }
    Ok(file)
}

fn hash_range(
    file: &File,
    mut from: u64,
    end: u64,
    hash: &mut Sha256,
    floats: bool,
    cancel: &AtomicBool,
) -> Result<()> {
    let mut bytes = [0; 32 * 1024];
    while from < end {
        check(cancel)?;
        let n = (end - from).min(bytes.len() as u64) as usize;
        let bytes = &mut bytes[..n];
        file.read_exact_at(bytes, from)?;
        if floats
            && bytes
                .as_chunks::<4>()
                .0
                .iter()
                .any(|b| !f32::from_ne_bytes(*b).is_finite())
        {
            return Err(invalid("RGB32F spool contains nonfinite pixels"));
        }
        hash.update(bytes);
        from += n as u64;
    }
    Ok(())
}

fn ensure_stable(file: &File, path: &Path, stamp: &Stamp) -> Result<()> {
    if &Stamp::from_metadata(&file.metadata()?) != stamp || &Stamp::read(path)? != stamp {
        return Err(conflict("Export input was changed while it was in use"));
    }
    Ok(())
}

#[derive(Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
struct Prefix {
    key: String,
    name: String,
    dev: u64,
    ino: u64,
    rows: u32,
    sha256: String,
}

impl Prefix {
    fn save(&self, dir: &Path, replace: bool, cancel: &AtomicBool) -> Result<()> {
        let json = serde_json::to_vec(self).map_err(|e| invalid(e.to_string()))?;
        publish_staged(&dir.join(MARKER), replace, cancel, None, |path| {
            File::create_new(path)?.write_all(&json)?;
            Ok(())
        })?;
        File::open(dir)?.sync_all()?;
        Ok(())
    }
}

struct Developed {
    prefix: Prefix,
    data: File,
    digest: Sha256,
    dir: PathBuf,
    width: u32,
    height: u32,
    next_x: u32,
    tile_height: u32,
}

impl Developed {
    fn open(dir: &Path, key: String, width: u32, height: u32, cancel: &AtomicBool) -> Result<Self> {
        static NEXT: AtomicU64 = AtomicU64::new(0);
        let marker = dir.join(MARKER);
        let mut digest = Sha256::new();
        let (prefix, data) = match fs::symlink_metadata(&marker) {
            Ok(_) => {
                let file = regular(&marker, false)?;
                let prefix: Prefix = serde_json::from_reader(file.take(4097))
                    .map_err(|_| conflict("Invalid developed checkpoint; file preserved"))?;
                if fs::metadata(&marker)?.len() > 4096
                    || prefix.key != key
                    || prefix.rows > height
                    || !prefix.name.strip_prefix(DATA_PREFIX).is_some_and(|s| {
                        !s.is_empty()
                            && s.len() <= 64
                            && s.bytes().all(|b| b == b'-' || b.is_ascii_digit())
                    })
                {
                    return Err(conflict("Developed checkpoint does not match this export"));
                }
                let data = regular(&dir.join(&prefix.name), true)?;
                let m = data.metadata()?;
                let committed = u64::from(width) * 6 * u64::from(prefix.rows);
                if (m.dev(), m.ino()) != (prefix.dev, prefix.ino)
                    || m.len() < committed
                    || m.len() > u64::from(width) * 6 * u64::from(height)
                {
                    return Err(conflict(
                        "Changed developed checkpoint geometry or file identity",
                    ));
                }
                hash_range(&data, 0, committed, &mut digest, false, cancel)?;
                if format!("{:x}", digest.clone().finalize()) != prefix.sha256 {
                    return Err(conflict("Developed checkpoint checksum mismatch"));
                }
                // Ignore the last uncommitted band from a killed process. Truncation is
                // deferred until the caller has checked the fd against every input.
                (prefix, data)
            }
            Err(e) if e.kind() == io::ErrorKind::NotFound => {
                let (name, data) = loop {
                    check(cancel)?;
                    let name = format!(
                        "{DATA_PREFIX}{}-{}",
                        std::process::id(),
                        NEXT.fetch_add(1, Ordering::Relaxed)
                    );
                    match OpenOptions::new()
                        .read(true)
                        .write(true)
                        .create_new(true)
                        .mode(0o600)
                        .open(dir.join(&name))
                    {
                        Ok(file) => break (name, file),
                        Err(e) if e.kind() == io::ErrorKind::AlreadyExists => continue,
                        Err(e) => return Err(e.into()),
                    }
                };
                let m = data.metadata()?;
                let prefix = Prefix {
                    key,
                    name,
                    dev: m.dev(),
                    ino: m.ino(),
                    rows: 0,
                    sha256: format!("{:x}", digest.clone().finalize()),
                };
                data.sync_all()?;
                prefix.save(dir, false, cancel)?;
                (prefix, data)
            }
            Err(e) => return Err(e.into()),
        };
        Ok(Self {
            prefix,
            data,
            digest,
            dir: dir.into(),
            width,
            height,
            next_x: 0,
            tile_height: 0,
        })
    }

    fn committed(&self) -> u64 {
        u64::from(self.width) * 6 * u64::from(self.prefix.rows)
    }

    fn tile(
        &mut self,
        x: u32,
        y: u32,
        w: u32,
        h: u32,
        rgb: &[u16],
        cancel: &AtomicBool,
    ) -> Result<()> {
        if w == 0
            || h == 0
            || x != self.next_x
            || y != self.prefix.rows
            || x.checked_add(w).is_none_or(|n| n > self.width)
            || y.checked_add(h).is_none_or(|n| n > self.height)
            || (x != 0 && h != self.tile_height)
            || u64::from(w) * u64::from(h) * 3 != rgb.len() as u64
        {
            return Err(invalid(
                "Renderer returned incomplete or overlapping export tiles",
            ));
        }
        let stride = u64::from(self.width) * 6;
        for (row, pixels) in rgb.chunks_exact(w as usize * 3).enumerate() {
            check(cancel)?;
            self.data.write_all_at(
                bytemuck::cast_slice(pixels),
                stride * (u64::from(y) + row as u64) + u64::from(x) * 6,
            )?;
        }
        self.tile_height = h;
        self.next_x = x + w;
        if self.next_x == self.width {
            let end = stride * u64::from(y + h);
            self.data.sync_data()?;
            hash_range(
                &self.data,
                self.committed(),
                end,
                &mut self.digest,
                false,
                cancel,
            )?;
            self.prefix.sha256 = format!("{:x}", self.digest.clone().finalize());
            self.prefix.rows = y + h;
            self.prefix.save(&self.dir, true, cancel)?;
            self.next_x = 0;
        }
        Ok(())
    }
}

fn free_bytes(dir: &Path) -> Result<(u64, u64)> {
    let dir = File::open(dir)?;
    let mut stats = std::mem::MaybeUninit::uninit();
    // SAFETY: fd stays open and libc initializes the structure on success.
    if unsafe { libc::fstatvfs(dir.as_raw_fd(), stats.as_mut_ptr()) } != 0 {
        return Err(io::Error::last_os_error().into());
    }
    let stats = unsafe { stats.assume_init() };
    #[allow(clippy::unnecessary_cast)]
    Ok((
        dir.metadata()?.dev(),
        (stats.f_bavail as u64).saturating_mul(stats.f_frsize as u64),
    ))
}

fn space_shortfall(work: u64, output: u64, work_free: u64, other_free: Option<u64>) -> u64 {
    match other_free {
        Some(free) => work
            .saturating_sub(work_free)
            .saturating_add(output.saturating_sub(free)),
        None => work.saturating_add(output).saturating_sub(work_free),
    }
}

fn disk_preflight(scratch: &Path, out_dir: &Path, developed: u64, encoded: u64) -> Result<()> {
    let (dev, spare) = free_bytes(scratch)?;
    let (out_dev, out_spare) = free_bytes(out_dir)?;
    let need = space_shortfall(
        developed,
        encoded,
        spare,
        (dev != out_dev).then_some(out_spare),
    );
    if need > 0 {
        return Err(Error(
            X3F_ERR_STORAGE,
            format!(
                "Export needs at least {} MiB more free storage",
                need.div_ceil(1 << 20)
            ),
        ));
    }
    Ok(())
}

// A quota or another process can exhaust space after preflight. Recheck after
// private writers unwind; if the space is back, report the remaining phase estimate.
fn storage_failure(error: Error, scratch: &Path, output: &Path, work: u64, encoded: u64) -> Error {
    if error.0 != X3F_ERR_STORAGE {
        return error;
    }
    if let Err(shortfall @ Error(X3F_ERR_STORAGE, _)) =
        disk_preflight(scratch, output, work, encoded)
    {
        return shortfall;
    }
    Error(X3F_ERR_STORAGE, format!("Export storage or quota was exhausted. Allow approximately {} MiB for remaining job files plus {} MiB for the output, then resume.",work.div_ceil(1<<20),encoded.div_ceil(1<<20)))
}

fn apple_scene(s: &Session) -> Option<SceneLinearImage> {
    let orientation = s.apple_orientation?;
    let (width, height) = if (5..=8).contains(&orientation) {
        (s.size.1, s.size.0)
    } else {
        s.size
    };
    Some(SceneLinearImage {
        width,
        height,
        orientation,
        white_balance: apple_raw::calibration(),
        color_mode_calibration: None,
        data: Vec::new(),
    })
}

struct Plan {
    width: u32,
    height: u32,
    developed_bytes: u64,
    encoded: u64,
    format: bounded_codec::Format,
}
impl Plan {
    fn new(scene: &SceneLinearImage, recipe: &EditRecipe, options: &Options) -> Result<Self> {
        let (width, height) = x3f_render::output_dimensions(scene, recipe)?;
        let developed_bytes = u64::from(width)
            .checked_mul(u64::from(height))
            .and_then(|n| n.checked_mul(6))
            .ok_or_else(|| invalid("Export dimensions overflow"))?;
        let (ow, oh) = options
            .resize
            .map_or(Ok((width, height)), |r| r.dimensions(width, height))?;
        let format = match options.format {
            Format::Jpeg if ow.max(oh) > 65535 => {
                return Err(invalid("JPEG dimensions must be 1..65535"))
            }
            Format::Jpeg => bounded_codec::Format::Jpeg {
                quality: options.jpeg_quality,
            },
            Format::Tiff => bounded_codec::Format::Tiff {
                compress: options.compress,
            },
        };
        // Reserve 16-bit RGB plus strip/codec overhead even for JPEG. Actual writes
        // can still hit a quota, so every write/flush/sync propagates STORAGE.
        let encoded = u64::from(ow)
            .saturating_mul(u64::from(oh))
            .saturating_mul(6)
            .saturating_add(u64::from(oh).saturating_mul(32))
            .saturating_add(2 << 20);
        Ok(Self {
            width,
            height,
            developed_bytes,
            encoded,
            format,
        })
    }
}

pub type X3fExportProgress = Option<unsafe extern "C" fn(*mut c_void, u32, u32)>;

struct Job<'a> {
    session: &'a Session,
    recipe: EditRecipe,
    options: Options,
    scratch: PathBuf,
    target: PathBuf,
    budget: u64,
    cancel: &'a AtomicBool,
    progress: X3fExportProgress,
    progress_context: *mut c_void,
}

impl Job<'_> {
    fn report(&self, rows: u32, total: u32) -> Result<()> {
        check(self.cancel)?;
        if let Some(callback) = self.progress {
            // SAFETY: the C caller lends this callback and context until export returns.
            unsafe { callback(self.progress_context, rows, total) };
            check(self.cancel)?;
        }
        Ok(())
    }

    fn run(&self, source_spool: Option<&Path>) -> Result<()> {
        let s = self.session;
        // A caller may place the private output in the job directory but never the original or input under a checkpoint name.
        let reserved = |path: &Path| -> Result<bool> {
            let path = path.canonicalize()?;
            Ok(path.parent() == Some(self.scratch.as_path())
                && path
                    .file_name()
                    .and_then(|n| n.to_str())
                    .is_some_and(scratch_name))
        };
        if reserved(&s.path)? || source_spool.map(reserved).transpose()?.unwrap_or(false) {
            return Err(invalid("Input path is reserved for export scratch"));
        }
        s.check_full_resolution()?;
        s.verify_revision(self.cancel)?;
        if let Some(scene) = apple_scene(s) {
            if s.prepared.is_some() {
                return Err(invalid(
                    "Bounded Apple export requires a metadata-only session",
                ));
            }
            let path = source_spool.ok_or_else(|| invalid("Missing packed RGB32F spool"))?;
            // Validate both source and output aliases before obtaining any writable descriptor.
            export_target(&s.path, path)?;
            export_target(path, &self.target)?;
            let mut file = regular(path, false)?;
            let m = file.metadata()?;
            let stamp = Stamp::from_metadata(&m);
            let (width, height) = (scene.width, scene.height);
            if m.len() != u64::from(width) * u64::from(height) * 12 {
                return Err(invalid("Invalid packed RGB32F spool size"));
            }
            let mut hash = Sha256::new();
            hash_range(&file, 0, m.len(), &mut hash, true, self.cancel)?;
            // This clone references the same inode (not a reopened path) during render.
            let witness = file.try_clone()?;
            let stable = || ensure_stable(&witness, path, &stamp);
            stable()?;
            self.render_encode(
                &scene,
                &mut file,
                Some(format!("{:x}", hash.finalize())),
                Some((m.dev(), m.ino())),
                stable,
            )
        } else {
            if source_spool.is_some() {
                return Err(invalid("Sigma export uses its prepared sensor scene"));
            }
            let prepared = s.prepared.as_ref().filter(|_| scene_key(&self.recipe) == s.prepared_key)
                .ok_or_else(|| Error(X3F_ERR_RESOURCE,"This Sigma recipe needs a fresh native preparation. Resume when the full preparation fits.".into()))?;
            prepared.release_gpu()?;
            let scene = prepared.image();
            let mut reader = Cursor::new(bytemuck::cast_slice::<f32, u8>(&scene.data));
            self.render_encode(scene, &mut reader, None, None, || Ok(()))
        }
    }

    fn render_encode(
        &self,
        scene: &SceneLinearImage,
        reader: &mut (impl Read + Seek),
        spool_hash: Option<String>,
        spool_id: Option<(u64, u64)>,
        stable: impl Fn() -> Result<()>,
    ) -> Result<()> {
        let s = self.session;
        let Plan {
            width,
            height,
            developed_bytes,
            encoded,
            format,
        } = Plan::new(scene, &self.recipe, &self.options)?;
        let key = serde_json::to_vec(&(
            "x3f-developed-v1",
            RENDER_VERSION,
            &s.revision,
            &s.decoder_identity,
            scene.width,
            scene.height,
            scene.orientation,
            s.prepared_apple_wb,
            &s.prepared_key,
            spool_hash,
            &self.recipe,
            self.options.color_profile,
        ))
        .map_err(|e| invalid(e.to_string()))?;
        let key = format!("{:x}", Sha256::digest(key));
        let mut dev = Developed::open(&self.scratch, key, width, height, self.cancel)?;
        let id = (dev.prefix.dev, dev.prefix.ino);
        let original = fs::metadata(&s.path)?;
        if id == (original.dev(), original.ino()) || Some(id) == spool_id {
            return Err(invalid("Scratch file aliases export input"));
        }
        let committed = dev.committed();
        // Only verified, still-linked job data may be truncated. The uncommitted
        // suffix is never counted toward available space or reused as output.
        if dev.data.metadata()?.len() != committed {
            dev.data.set_len(committed)?;
        }
        let out_dir = self.target.parent().unwrap();
        disk_preflight(&self.scratch, out_dir, developed_bytes - committed, encoded)?;
        let mut cap = self.budget;
        let mut first_resource = None;
        while dev.prefix.rows < height {
            let budget = phase_budget(cap, self.cancel)?;
            let renderer = renderer()?;
            let mut sink_error = None;
            let mut spill_error = None;
            let mut spill_bytes = 0;
            let remaining = developed_bytes - dev.committed();
            let start = dev.prefix.rows;
            if first_resource.is_none() {
                self.report(start, height)?;
            }
            let result = renderer.render_spooled_with_scratch(
                scene,
                reader,
                &s.profiles,
                s.decoder_identity.as_ref().map(|_| false),
                &self.recipe,
                RenderOptions {
                    color_profile: self.options.color_profile,
                    ..Default::default()
                },
                budget,
                start,
                &self.scratch,
                |additional| {
                    // Called before the first store, only for plans which actually spill.
                    spill_bytes = additional;
                    disk_preflight(
                        &self.scratch,
                        out_dir,
                        remaining.saturating_add(additional),
                        encoded,
                    )
                    .map_err(|e| {
                        spill_error = Some(e);
                        RenderError::Cancelled
                    })
                },
                self.cancel,
                |x, y, w, h, rgb| {
                    let result = (|| {
                        check_budget(budget, self.cancel)?;
                        stable()?;
                        dev.tile(x, y, w, h, rgb, self.cancel)?;
                        if dev.prefix.rows > y && dev.prefix.rows < height {
                            self.report(dev.prefix.rows, height)?;
                        }
                        Ok(())
                    })();
                    result.map_err(|e| {
                        sink_error = Some(e);
                        RenderError::Cancelled
                    })
                },
            );
            // Do not keep spectral tables or a warmed GPU device resident during encoding.
            x3f_renderer_release_caches();
            if let Some(e) = spill_error {
                return Err(e);
            }
            let work = (developed_bytes - dev.committed()).saturating_add(spill_bytes);
            if let Some(e) = sink_error {
                return Err(storage_failure(e, &self.scratch, out_dir, work, encoded));
            }
            if let Err(RenderError::Resource(reason)) = result {
                // The final, smaller trial is not the user's original budget.
                let reason = first_resource.take().unwrap_or(reason);
                if budget < 8 << 20 {
                    return Err(Error(X3F_ERR_RESOURCE, reason));
                }
                first_resource = Some(reason);
                // A real allocation can fail below the estimated peak. The renderer has
                // drained its queue. Retry only uncommitted rows with a smaller window.
                cap = budget / 2;
                dev.data.set_len(dev.committed())?;
                dev.next_x = 0;
                continue;
            }
            result.map_err(|e| storage_failure(e.into(), &self.scratch, out_dir, work, encoded))?;
            break;
        }
        if dev.prefix.rows != height
            || dev.next_x != 0
            || dev.data.metadata()?.len() != developed_bytes
        {
            return Err(invalid(
                "Renderer did not produce every full-resolution row",
            ));
        }
        stable()?;
        disk_preflight(&self.scratch, out_dir, 0, encoded)?;
        let budget = phase_budget(self.budget, self.cancel)?;
        let stamp = Stamp::from_metadata(&dev.data.metadata()?);
        let data_path = self.scratch.join(&dev.prefix.name);
        publish_staged(
            &self.target,
            false,
            self.cancel,
            Some(&self.scratch),
            |temp| {
                dev.data.rewind()?;
                self.report(height, height)?;
                bounded_codec::encode(
                    &mut dev.data,
                    width,
                    height,
                    self.options.color_profile,
                    self.options.resize,
                    format,
                    temp,
                    budget as usize,
                    self.cancel,
                )?;
                // Finish expensive output I/O before the final evidence check and no-clobber link.
                File::open(temp)?.sync_all()?;
                ensure_stable(&dev.data, &data_path, &stamp)?;
                stable()?;
                s.verify_revision(self.cancel)
            },
        )
        .map_err(|e| storage_failure(e, &self.scratch, out_dir, 0, encoded))
    }
}

/// # Safety
/// See the C header. Reads metadata and available disk space; creates no files.
#[no_mangle]
pub unsafe extern "C" fn x3f_session_bounded_preflight(
    s: *mut X3fSession,
    recipe_json: *const c_char,
    options_json: *const c_char,
    scratch_dir: *const c_char,
    out_path: *const c_char,
    remaining_source_bytes: u64,
    cancel: *const X3fCancel,
    error: *mut *mut c_char,
) -> i32 {
    ffi(error, || {
        let none = AtomicBool::new(false);
        let cancel = token(cancel, &none);
        check(cancel)?;
        let s = session(s)?;
        s.check_full_resolution()?;
        let recipe = s.render_recipe(unsafe { text(recipe_json, "recipe_json") }?)?;
        let options = Options::parse(unsafe { text(options_json, "options_json") }?)?;
        let scratch = Path::new(unsafe { text(scratch_dir, "scratch_dir") }?);
        let target = s.target(Path::new(unsafe { text(out_path, "out_path") }?))?;
        exists(&target, false)?;
        let shape = apple_scene(&s);
        let scene = shape
            .as_ref()
            .or_else(|| s.prepared.as_ref().map(|p| p.image()))
            .ok_or_else(|| invalid("Missing native geometry"))?;
        let source_limit = if shape.is_some() {
            u64::from(scene.width) * u64::from(scene.height) * 12
        } else {
            0
        };
        if remaining_source_bytes > source_limit {
            return Err(invalid("Remaining spool bytes exceed source size"));
        }
        let plan = Plan::new(scene, &recipe, &options)?;
        disk_preflight(
            scratch,
            target.parent().unwrap(),
            remaining_source_bytes.saturating_add(plan.developed_bytes),
            plan.encoded,
        )
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn reserve_source_and_developed_on_scratch_and_output_once_on_its_volume() {
        let work = 1200 + 600;
        assert_eq!(space_shortfall(work, 600, 2300, None), 100);
        assert_eq!(space_shortfall(work, 600, 1800, Some(500)), 100);
        assert_eq!(space_shortfall(work, 600, 900, Some(550)), 950);
        assert_eq!(space_shortfall(work, 600, 2400, None), 0);
    }
}

/// # Safety
/// All strings, session and optional cancellation token must remain valid for this synchronous call.
#[no_mangle]
pub unsafe extern "C" fn x3f_session_export_bounded(
    s: *mut X3fSession,
    recipe_json: *const c_char,
    source_spool_path: *const c_char,
    scratch_dir: *const c_char,
    out_path: *const c_char,
    options_json: *const c_char,
    budget_bytes: u64,
    cancel: *const X3fCancel,
    progress: X3fExportProgress,
    progress_context: *mut c_void,
    error: *mut *mut c_char,
) -> i32 {
    ffi(error, || {
        let none = AtomicBool::new(false);
        let cancel = token(cancel, &none);
        phase_budget(budget_bytes, cancel)?;
        let session = session(s)?;
        let recipe = session.render_recipe(unsafe { text(recipe_json, "recipe_json")? })?;
        let options = Options::parse(unsafe { text(options_json, "options_json")? })?;
        let spool = if source_spool_path.is_null() {
            None
        } else {
            Some(Path::new(unsafe {
                text(source_spool_path, "source_spool_path")?
            }))
        };
        let scratch = Path::new(unsafe { text(scratch_dir, "scratch_dir")? }).canonicalize()?;
        if !fs::metadata(&scratch)?.is_dir() {
            return Err(invalid("Expected private job directory"));
        }
        let target = session.target(Path::new(unsafe { text(out_path, "out_path")? }))?;
        if target.parent() == Some(&scratch)
            && target
                .file_name()
                .and_then(|n| n.to_str())
                .is_some_and(scratch_name)
        {
            return Err(invalid("Output path is reserved for export scratch"));
        }
        if let Some(path) = spool {
            export_target(path, &target)?;
        }
        exists(&target, false)?;
        Job {
            session: &session,
            recipe,
            options,
            scratch,
            target,
            budget: budget_bytes,
            cancel,
            progress,
            progress_context,
        }
        .run(spool)
    })
}
