//! Admission estimate for *cold*, native Sigma middle-exposure preparation.
//! Not an SFD merge budget, a renderer budget, or a reason to evict a resident scene.
use super::{check, ffi, invalid, text, token, Error, Result, X3fCancel, X3F_ERR_RESOURCE};
use std::{
    ffi::c_char,
    fs::{File, OpenOptions},
    os::unix::fs::{FileExt, OpenOptionsExt},
    path::Path,
    sync::atomic::AtomicBool,
};

const MIB: u64 = 1 << 20;
const RESERVE: u64 = 256 * MIB;

#[derive(Clone, Copy)]
struct Window<'a> {
    file: &'a File,
    start: u64,
    len: u64,
}

fn bad() -> Error {
    invalid("Invalid Sigma container or section dimensions")
}

impl Window<'_> {
    fn words<const N: usize>(self, at: u64) -> Result<[u32; N]> {
        if at > self.len || self.len - at < (4 * N) as u64 {
            return Err(bad());
        }
        let mut words = [0u32; N];
        self.file
            .read_exact_at(bytemuck::cast_slice_mut(&mut words), self.start + at)?;
        Ok(words.map(u32::from_le))
    }

    fn entries(
        self,
        signature: &[u8; 4],
        cancel: &AtomicBool,
        mut visit: impl FnMut([u8; 4], Self) -> Result<()>,
    ) -> Result<()> {
        let [offset] = self.words(self.len.checked_sub(4).ok_or_else(bad)?)?;
        let dir = u64::from(offset);
        let [magic, _, n] = self.words(dir)?;
        // Camera directories are small. Bound both nested scans, not just each read.
        if magic.to_le_bytes() != *signature
            || !(1..=64).contains(&n)
            || dir + 16 + u64::from(n) * 12 > self.len
        {
            return Err(bad());
        }
        for i in 0..n {
            check(cancel)?;
            let [offset, length, kind] = self.words(dir + 12 + u64::from(i) * 12)?;
            let (offset, len) = (u64::from(offset), u64::from(length));
            if offset < 8 || len < 8 || offset + len > dir {
                return Err(bad());
            }
            visit(
                kind.to_le_bytes(),
                Self {
                    file: self.file,
                    start: self.start + offset,
                    len,
                },
            )?;
        }
        Ok(())
    }

    fn frame(self, cancel: &AtomicBool) -> Result<u64> {
        if self.words::<1>(0)?[0].to_le_bytes() != *b"FOVb" {
            return Err(bad());
        }
        let (mut raw_pixels, mut raw_bytes, mut metadata) = (0u64, 0u64, 0u64);
        self.entries(b"SECd", cancel, |_, s| {
            // As in x3f-sys, dispatch on the section's own ID (not its directory label).
            match &s.words::<1>(0)?[0].to_le_bytes() {
                b"SECi" => {
                    let [kind, format, w, h, _stride] = s.words(8)?;
                    match (kind, format) {
                        (1, 30 | 35 | 37 | 39) | (3, 5 | 6 | 30) => (),
                        _ => return Ok(()), // thumbnail or a format not decoded by x3f-core 0.4
                    }
                    if w == 0 || h == 0 {
                        return Err(bad());
                    }
                    let mut pixels = u64::from(w) * u64::from(h);
                    if kind == 1 && matches!(format, 35 | 37 | 39) {
                        // Quattro SECi dimensions can be narrower than the allocated top plane.
                        for plane in s.words::<3>(28)? {
                            let (pw, ph) = (plane & 0xffff, plane >> 16);
                            if pw == 0 || ph == 0 {
                                return Err(bad());
                            }
                            pixels = pixels.max(u64::from(pw) * u64::from(ph));
                        }
                    }
                    raw_pixels = raw_pixels.max(pixels);
                    raw_bytes = raw_bytes.max(s.len);
                }
                b"SECc" => {
                    let [kind, decoded] = s.words(8)?;
                    metadata += s.len
                        + if matches!(kind, 4 | 5) {
                            u64::from(decoded)
                        } else {
                            s.len
                        };
                }
                b"SECp" => {
                    metadata += s.len;
                }
                _ => (),
            }
            Ok(())
        })?;
        if raw_pixels == 0 {
            return Err(bad());
        }
        // Budget native workspaces per padded pixel, RAW copies, metadata expansion
        // and reserve. The *total* exceeds stage4/5 iPad and docs/SFD.md middle
        // peaks on those layouts. It is an estimate, not a memory reservation.
        raw_pixels
            .checked_mul(72)
            .and_then(|p| p.checked_add(2 * raw_bytes + 4 * metadata + RESERVE))
            .ok_or_else(bad)
    }
}

fn required(path: &Path, cancel: &AtomicBool) -> Result<u64> {
    check(cancel)?;
    let file = OpenOptions::new()
        .read(true)
        .custom_flags(libc::O_NOFOLLOW | libc::O_NONBLOCK)
        .open(path)?;
    let m = file.metadata()?;
    if !m.is_file() {
        return Err(bad());
    }
    let w = Window {
        file: &file,
        start: 0,
        len: m.len(),
    };
    match &w.words::<1>(0)?[0].to_le_bytes() {
        b"FOVb" => w.frame(cancel),
        b"FOVi" => {
            // The decoder selects median *shutter*, not the middle directory slot.
            // Bound any candidate without decoding CAMF or retaining seven scenes.
            let mut largest = 0;
            w.entries(b"SECf", cancel, |kind, frame| {
                if &kind == b"FRAM" {
                    largest = largest.max(frame.frame(cancel)?);
                }
                Ok(())
            })?;
            if largest == 0 {
                Err(bad())
            } else {
                Ok(largest)
            }
        }
        _ => Err(bad()),
    }
}

fn admit(required: u64, available: u64) -> Result<()> {
    #[cfg(all(target_os = "ios", not(target_abi = "sim")))]
    let available = available.min(crate::sfd::available());
    if available < required {
        return Err(Error(
            X3F_ERR_RESOURCE,
            format!("Native Sigma preparation needs an estimated {} MiB of available app memory; {} MiB available. Resume when more memory is available.", required.div_ceil(MIB), available / MIB),
        ));
    }
    Ok(())
}

pub(super) fn preflight(path: &Path, available: u64, cancel: &AtomicBool) -> Result<()> {
    let bytes = required(path, cancel)?;
    check(cancel)?;
    admit(bytes, available)
}

/// # Safety
/// `path` must be a valid NUL-terminated string; optional token and error pointers
/// must remain valid for the call. No image payload is loaded or decoded here.
#[no_mangle]
pub unsafe extern "C" fn x3f_sigma_export_preflight(
    path: *const c_char,
    available: u64,
    cancel: *const X3fCancel,
    error: *mut *mut c_char,
) -> i32 {
    ffi(error, || {
        let path = Path::new(unsafe { text(path, "path")? });
        let none = AtomicBool::new(false);
        let cancel = token(cancel, &none);
        preflight(path, available, cancel)
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::{fs, io::Write, path::PathBuf};

    fn tag(t: &[u8; 4]) -> u32 {
        u32::from_le_bytes(*t)
    }
    fn container(magic: &[u8; 4], dir: &[u8; 4], sections: Vec<(&[u8; 4], Vec<u8>)>) -> Vec<u8> {
        let mut bytes = vec![0; 64];
        bytes[..4].copy_from_slice(magic);
        let mut table = vec![tag(dir), 0x20000, sections.len() as u32];
        for (kind, payload) in sections {
            table.extend([bytes.len() as u32, payload.len() as u32, tag(kind)]);
            bytes.extend(payload);
        }
        table.push(bytes.len() as u32);
        bytes.extend(table.into_iter().flat_map(u32::to_le_bytes));
        bytes
    }
    fn frame(top: u32) -> Vec<u8> {
        let mut raw = vec![tag(b"SECi"), 0x20000, 1, 35, 5888, 3672, 0];
        raw.extend([1836 << 16 | 2944, 1836 << 16 | 2944, 3672 << 16 | top]);
        container(
            b"FOVb",
            b"SECd",
            vec![(
                b"IMA2",
                raw.into_iter().flat_map(u32::to_le_bytes).collect(),
            )],
        )
    }

    #[test]
    fn x3i_admits_worst_candidate_including_padding_and_not_sum_of_frames() {
        let small = frame(5888);
        let large = frame(6272);
        let mut frames = container(b"FOVi", b"SECf", vec![(b"FRAM", small), (b"FRAM", large)]);
        let path = std::env::temp_dir().join(format!("sigma-preflight-{}", std::process::id()));
        let mut out = File::create_new(&path).unwrap();
        out.write_all(&frames).unwrap();
        let c = AtomicBool::new(false);
        let need = 72 * 6272 * 3672 + 2 * 40 + RESERVE;
        assert_eq!(required(&path, &c).unwrap(), need);
        for cap in [0, 1, need - 1] {
            assert_eq!(preflight(&path, cap, &c).unwrap_err().0, X3F_ERR_RESOURCE);
        }
        assert!(preflight(&path, need, &c).is_ok());
        assert_eq!(
            preflight(&path, need, &AtomicBool::new(true))
                .unwrap_err()
                .0,
            crate::X3F_ERR_CANCELLED
        );
        // A truncated directory never resolves to an invented frame size.
        frames.pop();
        fs::write(&path, frames).unwrap();
        assert!(required(&path, &c).is_err());
        fs::remove_file(path).unwrap();
    }

    /// Run the test executable under /usr/bin/time -l once per path, with no preview or export.
    #[test]
    #[ignore = "set X3F_FIXTURE on a high-memory measurement host"]
    fn measure_real_cold_prepare_without_render() {
        let path = PathBuf::from(std::env::var_os("X3F_FIXTURE").expect("set X3F_FIXTURE"));
        let cancel = AtomicBool::new(false);
        let estimate = required(&path, &cancel).unwrap();
        let session = crate::Session::open(&path, &cancel).unwrap();
        assert!(session.prepared.is_some());
        eprintln!("{}: estimated {estimate} bytes", path.display());
    }

    #[test]
    #[ignore = "set X3F_SIGMA_PREFLIGHT_FIXTURES to colon-separated real Sigma paths"]
    fn real_sigma_layouts_without_loading_pixels() {
        let paths = std::env::var_os("X3F_SIGMA_PREFLIGHT_FIXTURES").expect("set fixture list");
        let paths: Vec<PathBuf> = std::env::split_paths(&paths).collect();
        assert!(!paths.is_empty());
        for path in paths {
            let c = AtomicBool::new(false);
            let need = required(&path, &c).unwrap();
            assert!(need > RESERVE);
            assert_eq!(preflight(&path, MIB, &c).unwrap_err().0, X3F_ERR_RESOURCE);
            assert!(preflight(&path, need, &c).is_ok());
            eprintln!(
                "{}: {need} bytes",
                path.file_name().unwrap().to_string_lossy()
            );
        }
    }
}
