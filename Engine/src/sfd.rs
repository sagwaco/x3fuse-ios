//! Admission for the measured Quattro SFD layouts. See docs/SFD.md.
use super::{check, Error, Result, X3F_ERR_UNSUPPORTED};
use std::{
    fs::File,
    os::unix::fs::FileExt,
    path::Path,
    sync::{atomic::AtomicBool, Mutex, MutexGuard},
};

const MIB: u64 = 1 << 20;
pub(super) const RESERVE: u64 = 512 * MIB;
static MERGE: Mutex<()> = Mutex::new(());

fn unsupported() -> Error {
    Error(
        X3F_ERR_UNSUPPORTED,
        "SFD merge is unavailable for this X3I layout. Use the middle exposure.".into(),
    )
}

fn words<const N: usize>(file: &File, offset: u64) -> Result<[u32; N]> {
    let mut result = [0; N];
    for (i, word) in result.iter_mut().enumerate() {
        let mut bytes = [0; 4];
        file.read_exact_at(&mut bytes, offset + i as u64 * 4)?;
        *word = u32::from_le_bytes(bytes);
    }
    Ok(result)
}

fn tag(bytes: &[u8; 4]) -> u32 {
    u32::from_le_bytes(*bytes)
}

/// Outer active dimensions alone undercount the padded top-layer allocation.
/// Inspect bounded metadata only, never load a frame or a CAMF payload here.
pub(super) fn required_bytes(path: &Path) -> Result<u64> {
    // Core research overrides (notably post-merge denoise) are not budgeted.
    if std::env::vars_os().any(|(key, _)| key.as_encoded_bytes().starts_with(b"X3F_X3I_")) {
        return Err(unsupported());
    }
    let file = File::open(path)?;
    let length = file.metadata()?.len();
    if !(0x5b0..=1024 * MIB).contains(&length) || words::<1>(&file, 0)? != [tag(b"FOVi")] {
        return Err(unsupported());
    }
    let active = words::<2>(&file, 0x28)?;
    let (raw, top_width, format) = match active {
        [5424, 3616] => ([5888, 3672], 6272, 35),
        [6192, 4128] => ([6656, 4480], 6656, 39),
        _ => return Err(unsupported()),
    };
    let directory = u64::from(words::<1>(&file, length - 4)?[0]);
    let [magic, _, entries] = words(&file, directory)?;
    if magic != tag(b"SECf")
        || !(7..=8).contains(&entries)
        || directory < 0x5a0
        || directory + 16 + u64::from(entries) * 12 > length
    {
        return Err(unsupported());
    }
    let mut largest = 0;
    let mut frames = 0;
    for i in 0..entries {
        let [start, size, kind] = words(&file, directory + 12 + u64::from(i) * 12)?;
        let (start, size) = (u64::from(start), u64::from(size));
        if start < 0x5a0 || start + size > directory {
            return Err(unsupported());
        }
        if kind != tag(b"FRAM") {
            continue;
        }
        if !(64..=96 * MIB).contains(&size)
            || words::<1>(&file, start)? != [tag(b"FOVb")]
            || words::<2>(&file, start + 0x28)? != active
        {
            return Err(unsupported());
        }
        let inner = u64::from(words::<1>(&file, start + size - 4)?[0]);
        if inner + 52 > size || words::<3>(&file, start + inner)? != [tag(b"SECd"), 0x20000, 3] {
            return Err(unsupported());
        }
        let mut seen = [false; 3];
        for j in 0..3 {
            let [off, len, kind] = words(&file, start + inner + 12 + j * 12)?;
            let (off, len) = (u64::from(off), u64::from(len));
            if len < 40 || off + len > inner {
                return Err(unsupported());
            }
            let [magic, _, ty, fmt, width, height] = words(&file, start + off)?;
            let slot = if kind == tag(b"CAMF")
                && magic == tag(b"SECc")
                && ty == 5
                && u64::from(fmt) <= 8 * MIB
                && len <= 8 * MIB
            {
                0
            } else if kind == tag(b"IMA2")
                && magic == tag(b"SECi")
                && (ty, fmt) == (2, 18)
                && width <= active[0]
                && height <= active[1]
            {
                1
            } else if kind == tag(b"IMA2")
                && magic == tag(b"SECi")
                && (ty, fmt) == (1, format)
                && [width, height] == raw
            {
                let half = (height / 2) << 16 | (width / 2);
                if words::<3>(&file, start + off + 28)? != [half, half, height << 16 | top_width] {
                    return Err(unsupported());
                }
                2
            } else {
                return Err(unsupported());
            };
            seen[slot] = true;
        }
        if !seen.iter().all(|&v| v) {
            return Err(unsupported());
        }
        largest = largest.max(size);
        frames += 1;
    }
    if frames != 7 {
        return Err(unsupported());
    }
    let pixels = u64::from(top_width) * u64::from(raw[1]);
    Ok(pixels * (192 + 4 * frames) + 2 * largest + RESERVE)
}

pub(super) fn available() -> u64 {
    #[cfg(target_os = "ios")]
    {
        unsafe extern "C" {
            fn os_proc_available_memory() -> usize;
        }
        // No arguments; the system returns the process's current dirty-memory headroom.
        unsafe { os_proc_available_memory() as u64 }
    }
    #[cfg(not(target_os = "ios"))]
    {
        0
    } // No production macOS/CLI budget or simulator physical-RAM override.
}

fn admit(required: u64, live: u64, export_cap: Option<u64>) -> Result<()> {
    // The caller's cap can restrict, but never replace, the existing live SFD gate.
    let available = export_cap.map_or(live, |cap| live.min(cap));
    if available < required {
        let (code, advice) = if export_cap.is_some() {
            (
                super::X3F_ERR_RESOURCE,
                "Resume when more memory is available.",
            )
        } else {
            (X3F_ERR_UNSUPPORTED, "Choose the middle exposure.")
        };
        return Err(Error(
            code,
            format!(
                "SFD merge needs {} MiB of available app memory; {} MiB available. {advice}",
                required.div_ceil(MIB),
                available / MIB
            ),
        ));
    }
    Ok(())
}

pub(super) fn begin(
    path: &Path,
    cancel: &AtomicBool,
    export_cap: Option<u64>,
) -> Result<MutexGuard<'static, ()>> {
    check(cancel)?;
    let guard = MERGE.try_lock().map_err(|_| {
        Error(
            X3F_ERR_UNSUPPORTED,
            "Another SFD merge is active. Try again after it finishes.".into(),
        )
    })?;
    let required = required_bytes(path)?;
    check(cancel)?;
    admit(required, available(), export_cap)?;
    Ok(guard)
}

#[cfg(test)]
mod tests {
    use super::*;
    fn put(bytes: &mut [u8], offset: usize, words: &[u32]) {
        for (i, value) in words.iter().enumerate() {
            bytes[offset + 4 * i..offset + 4 * i + 4].copy_from_slice(&value.to_le_bytes());
        }
    }

    #[test]
    fn every_frames_padded_layers_must_match() {
        let mut frame = [0; 512];
        put(&mut frame, 0, &[tag(b"FOVb")]);
        put(&mut frame, 40, &[5424, 3616]);
        put(&mut frame, 96, &[tag(b"SECi"), 0x20000, 2, 18, 5424, 3616]);
        put(&mut frame, 160, &[tag(b"SECc"), 0x20000, 5, 100]);
        put(
            &mut frame,
            224,
            &[
                tag(b"SECi"),
                0x20000,
                1,
                35,
                5888,
                3672,
                0,
                1836 << 16 | 2944,
                1836 << 16 | 2944,
                3672 << 16 | 6272,
            ],
        );
        put(
            &mut frame,
            400,
            &[
                tag(b"SECd"),
                0x20000,
                3,
                96,
                64,
                tag(b"IMA2"),
                160,
                64,
                tag(b"CAMF"),
                224,
                64,
                tag(b"IMA2"),
            ],
        );
        put(&mut frame, 508, &[400]);
        let dir = 0x5a0 + 7 * frame.len();
        let mut bytes = vec![0; dir + 100];
        put(&mut bytes, 0, &[tag(b"FOVi")]);
        put(&mut bytes, 40, &[5424, 3616]);
        put(&mut bytes, dir, &[tag(b"SECf"), 0x100, 7]);
        for i in 0..7 {
            let offset = 0x5a0 + i * frame.len();
            bytes[offset..offset + frame.len()].copy_from_slice(&frame);
            put(
                &mut bytes,
                dir + 12 + i * 12,
                &[offset as u32, 512, tag(b"FRAM")],
            );
        }
        put(&mut bytes, dir + 96, &[dir as u32]);
        let path = std::env::temp_dir().join(format!("sfd-layout-{}", std::process::id()));
        let mut file = File::create_new(&path).unwrap();
        std::io::Write::write_all(&mut file, &bytes).unwrap();
        assert_eq!(
            required_bytes(&path).unwrap(),
            6272 * 3672 * 220 + 1024 + RESERVE
        );
        file.write_all_at(
            &u32::MAX.to_le_bytes(),
            (dir - frame.len() + 224 + 36) as u64,
        )
        .unwrap();
        assert!(required_bytes(&path).is_err());
        std::fs::remove_file(path).unwrap();
    }

    #[test]
    fn budget_is_fail_closed_at_boundary() {
        let need = 6 << 30;
        assert_eq!(admit(need, 0, None).unwrap_err().0, X3F_ERR_UNSUPPORTED);
        assert!(admit(need, need - 1, None).is_err());
        assert!(admit(need, need, None).is_ok());
        assert_eq!(
            admit(need, 0, Some(need)).unwrap_err().0,
            crate::X3F_ERR_RESOURCE
        );
        assert_eq!(
            admit(need, need, Some(need - 1)).unwrap_err().0,
            crate::X3F_ERR_RESOURCE
        );
        assert!(admit(need, need, Some(need)).is_ok());
    }
}
