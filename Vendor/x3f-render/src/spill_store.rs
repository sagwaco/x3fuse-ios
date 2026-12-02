//! Pass intermediates for one outer block. A slot is readable only after its
//! current producer has covered the entire declared rectangle in raster order.
use crate::{cancelled, RenderError};
use std::{
    fs::{self, File, OpenOptions},
    io,
    os::unix::fs::{FileExt, MetadataExt, OpenOptionsExt},
    path::Path,
    sync::atomic::{AtomicBool, AtomicU64, Ordering},
};

type Result<T> = std::result::Result<T, RenderError>;
const PIXEL: u64 = 16; // Native RGBA32F, including the shader's fourth channel.
const MAX_SLOTS: usize = 64;

#[cfg(test)]
thread_local! {
    /// Test observation: passes split into more than one inner tile on this thread.
    pub(crate) static SPLIT_PASSES: std::cell::Cell<u64> = const { std::cell::Cell::new(0) };
}

fn invalid() -> io::Error {
    io::Error::new(
        io::ErrorKind::InvalidInput,
        "Invalid spill extent, slot, or pass coverage",
    )
}

fn anonymous(dir: &Path) -> io::Result<File> {
    let parent = fs::symlink_metadata(dir)?;
    if !parent.is_dir() || parent.mode() & 0o077 != 0 {
        return Err(io::Error::new(
            io::ErrorKind::PermissionDenied,
            "Expected private job directory",
        ));
    }
    let dir = dir.canonicalize()?;
    static NEXT: AtomicU64 = AtomicU64::new(0);
    for _ in 0..64 {
        let id = NEXT.fetch_add(1, Ordering::Relaxed);
        let path = dir.join(format!(".x3fuse-spill-{}-{id}", std::process::id()));
        // create_new excludes symlinks and leftovers from an interrupted process.
        let file = match OpenOptions::new()
            .read(true)
            .write(true)
            .create_new(true)
            .mode(0o600)
            .open(&path)
        {
            Ok(file) => file,
            Err(e) if e.kind() == io::ErrorKind::AlreadyExists => continue,
            Err(e) => return Err(e),
        };
        let fd = file.metadata()?;
        let entry = fs::symlink_metadata(&path)?;
        let now = fs::symlink_metadata(&dir)?;
        if (now.dev(), now.ino()) != (parent.dev(), parent.ino())
            || fd.uid() != parent.uid()
            || !entry.is_file()
            || (entry.dev(), entry.ino()) != (fd.dev(), fd.ino())
            || fd.nlink() != 1
        {
            return Err(io::Error::new(
                io::ErrorKind::PermissionDenied,
                "Spill path changed",
            ));
        }
        // The caller exclusively controls the private directory. Never sweep names,
        // including on errors; ordinary close/restart reclaims the unlinked inode.
        fs::remove_file(path)?;
        return Ok(file);
    }
    Err(io::Error::new(
        io::ErrorKind::AlreadyExists,
        "Cannot reserve private spill file",
    ))
}

#[derive(Clone, Copy)]
struct Rect {
    x: u32,
    y: u32,
    right: u32,
    bottom: u32,
}
impl Rect {
    fn new(x: u32, y: u32, w: u32, h: u32) -> io::Result<Self> {
        if w == 0 || h == 0 {
            return Err(invalid());
        }
        Ok(Self {
            x,
            y,
            right: x.checked_add(w).ok_or_else(invalid)?,
            bottom: y.checked_add(h).ok_or_else(invalid)?,
        })
    }
    fn contains(self, other: Self) -> bool {
        self.x <= other.x
            && self.y <= other.y
            && self.right >= other.right
            && self.bottom >= other.bottom
    }
}

#[derive(Clone, Copy)]
struct Pass {
    domain: Rect,
    x: u32,
    y: u32,
    band_h: u32,
}

pub(super) struct SpillStore {
    file: File,
    size: Rect,
    slots: Vec<Option<Pass>>,
}

impl SpillStore {
    pub(super) fn bytes(width: u32, height: u32, slots: usize) -> io::Result<u64> {
        if width == 0 || height == 0 || !(1..=MAX_SLOTS).contains(&slots) {
            return Err(invalid());
        }
        (u64::from(width) * u64::from(height))
            .checked_mul(PIXEL * slots as u64)
            .filter(|&n| n <= i64::MAX as u64)
            .ok_or_else(invalid)
    }

    pub(super) fn new(dir: &Path, width: u32, height: u32, slots: usize) -> Result<Self> {
        Self::bytes(width, height, slots)?;
        Ok(Self {
            file: anonymous(dir)?,
            size: Rect::new(0, 0, width, height)?,
            slots: vec![None; slots],
        })
    }

    pub(super) fn begin_write(
        &mut self,
        slot: usize,
        x: u32,
        y: u32,
        w: u32,
        h: u32,
    ) -> Result<()> {
        let domain = Rect::new(x, y, w, h)?;
        if !self.size.contains(domain) {
            return Err(invalid().into());
        }
        *self.slots.get_mut(slot).ok_or_else(invalid)? = Some(Pass {
            domain,
            x,
            y,
            band_h: 0,
        });
        Ok(())
    }

    fn checked(
        &self,
        slot: usize,
        x: u32,
        y: u32,
        w: u32,
        h: u32,
        len: usize,
    ) -> io::Result<(Rect, Pass)> {
        let r = Rect::new(x, y, w, h)?;
        let pass = self
            .slots
            .get(slot)
            .copied()
            .flatten()
            .ok_or_else(invalid)?;
        if !pass.domain.contains(r) || len as u64 != u64::from(w) * u64::from(h) {
            return Err(invalid());
        }
        Ok((r, pass))
    }

    fn offset(&self, slot: usize, x: u32, y: u32) -> u64 {
        // Constructor bounded the entire slot array by off_t::MAX; checked() bounds each rect.
        ((slot as u64 * u64::from(self.size.bottom) + u64::from(y)) * u64::from(self.size.right)
            + u64::from(x))
            * PIXEL
    }

    #[cfg(test)]
    pub(super) fn file_mut(&mut self)->&mut File { &mut self.file }

    #[allow(clippy::too_many_arguments)]
    pub(super) fn write(
        &mut self,
        slot: usize,
        x: u32,
        y: u32,
        w: u32,
        h: u32,
        src: &[[f32; 4]],
        cancel: &AtomicBool,
    ) -> Result<()> {
        let (r, mut pass) = self.checked(slot, x, y, w, h, src.len())?;
        if (x, y) != (pass.x, pass.y) || (pass.band_h != 0 && h != pass.band_h) {
            return Err(invalid().into());
        }
        for (row, data) in (y..r.bottom).zip(src.chunks_exact(w as usize)) {
            cancelled(cancel)?;
            self.file
                .write_all_at(bytemuck::cast_slice(data), self.offset(slot, x, row))?;
        }
        // Commit coverage only after every positional write succeeded. On error the
        // caller can repeat this tile; no partial producer can be mistaken for input.
        if r.right == pass.domain.right {
            pass.x = pass.domain.x;
            pass.y = r.bottom;
            pass.band_h = 0;
        } else {
            pass.x = r.right;
            pass.band_h = h;
        }
        self.slots[slot] = Some(pass);
        Ok(())
    }

    #[allow(clippy::too_many_arguments)]
    pub(super) fn read(
        &mut self,
        slot: usize,
        x: u32,
        y: u32,
        w: u32,
        h: u32,
        out: &mut [[f32; 4]],
        cancel: &AtomicBool,
    ) -> Result<()> {
        let (r, pass) = self.checked(slot, x, y, w, h, out.len())?;
        if pass.y != pass.domain.bottom {
            return Err(
                io::Error::new(io::ErrorKind::UnexpectedEof, "Incomplete spill pass").into(),
            );
        }
        for (row, data) in (y..r.bottom).zip(out.chunks_exact_mut(w as usize)) {
            cancelled(cancel)?;
            self.file
                .read_exact_at(bytemuck::cast_slice_mut(data), self.offset(slot, x, row))?;
        }
        Ok(())
    }
}
