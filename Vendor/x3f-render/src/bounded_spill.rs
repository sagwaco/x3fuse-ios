//! Pass-wise spill for filter halos that do not fit in render memory. Each outer
//! block runs one pass at a time over the rectangle that later passes need. Pass
//! results stay on disk as exact native RGBA32F, so GPU and CPU memory hold only
//! one inner tile. The shader code, parameters and blur edge clamps do not change.
use super::*;
use crate::spill_store::SpillStore;

/// A rectangle in local coordinates of the padded outer block.
#[derive(Clone, Copy, Debug, PartialEq)]
struct Rect {
    x: u32,
    y: u32,
    w: u32,
    h: u32,
}

impl Rect {
    fn union(self, o: Self) -> Self {
        let (x, y) = (self.x.min(o.x), self.y.min(o.y));
        Self {
            x,
            y,
            w: (self.x + self.w).max(o.x + o.w) - x,
            h: (self.y + self.h).max(o.y + o.h) - y,
        }
    }

    /// Grow along `axis` by `radius`, clipped to the padded outer block. The
    /// normal tile path clamps blur taps at these same block edges.
    fn grow(self, axis: usize, radius: u32, size: [u32; 2]) -> Self {
        let (mut at, mut len) = ([self.x, self.y], [self.w, self.h]);
        let end = (at[axis] + len[axis])
            .saturating_add(radius)
            .min(size[axis]);
        at[axis] = at[axis].saturating_sub(radius);
        len[axis] = end - at[axis];
        Self {
            x: at[0],
            y: at[1],
            w: len[0],
            h: len[1],
        }
    }

    fn pixels(self) -> u64 {
        u64::from(self.w) * u64::from(self.h)
    }
}

/// The axis and tap radius of a `blur` pass (`p.v[22].x` and `p.v[21].w`).
/// All other passes read only their own pixel.
fn blur(pass: &Pass) -> Option<(usize, u32)> {
    (pass.entry == "blur").then(|| {
        (
            usize::from(pass.params[22][0] > 0.5),
            pass.params[21][3] as u32,
        )
    })
}

/// The buffer rectangle that a pass reads to write `tile`.
fn input(tile: Rect, pass: &Pass, size: [u32; 2]) -> Rect {
    blur(pass).map_or(tile, |(axis, radius)| tile.grow(axis, radius, size))
}

/// The rectangle that each pass must write so the output pass covers `core`.
/// Back-propagate through buffer-slot liveness: a slot value is needed where
/// its consumers read it, until its producer. `None` marks a dead pass.
fn needed(
    plan: &Plan,
    slots: usize,
    core: Rect,
    size: [u32; 2],
) -> Result<Vec<Option<Rect>>, RenderError> {
    let mut need = vec![None::<Rect>; slots];
    need[plan.output] = Some(core);
    let mut rects = vec![None; plan.passes.len()];
    for (i, pass) in plan.passes.iter().enumerate().rev() {
        let [src, aux, dst] = pass.buffers;
        let Some(rect) = need[dst].take() else {
            continue;
        };
        rects[i] = Some(rect);
        // `sample` reads the source texture, never its scratch slot bindings.
        if pass.entry == "sample" {
            continue;
        }
        let read = input(rect, pass, size);
        for slot in if src == aux {
            vec![src]
        } else {
            vec![src, aux]
        } {
            need[slot] = Some(need[slot].map_or(read, |n| n.union(read)));
        }
    }
    if need.iter().any(Option::is_some) {
        return Err(RenderError::Invalid(
            "Spill pass reads a slot that no pass wrote".into(),
        ));
    }
    Ok(rects)
}

/// Inner tiles of `rect`, in the store's raster order: left to right in bands
/// of equal height, top to bottom.
fn inner(rect: Rect, dims: [u32; 2]) -> impl Iterator<Item = Rect> {
    let (right, bottom) = (rect.x + rect.w, rect.y + rect.h);
    (rect.y..bottom)
        .step_by(dims[1] as usize)
        .flat_map(move |y| {
            (rect.x..right)
                .step_by(dims[0] as usize)
                .map(move |x| Rect {
                    x,
                    y,
                    w: dims[0].min(right - x),
                    h: dims[1].min(bottom - y),
                })
        })
}

impl Renderer {
    /// Render `plan` with each outer block (`outer_edge` core plus halo) spilled
    /// pass by pass to an anonymous file in `dir`. Sink order and pixels are the
    /// same as the in-memory tile path. `room` excludes fixed tables and the map.
    #[allow(clippy::too_many_arguments)]
    pub(super) fn spilled_frame(
        &self,
        scene: &SceneLinearImage,
        source: &mut (impl Read + Seek),
        plan: &Plan,
        origin: [u32; 2],
        start_row: u32,
        room: u64,
        cells: u64,
        slots: usize,
        dir: &Path,
        disk: &mut DiskCheck<'_>,
        outer_edge: u32,
        cancel: &AtomicBool,
        write: &mut TileSink<'_>,
    ) -> Result<(), RenderError> {
        let margin = plan.margin;
        if plan.passes.last().map(|p| p.buffers[2]) != Some(plan.output) {
            return Err(RenderError::Invalid(
                "Spill plan does not end in its output pass".into(),
            ));
        }
        let limits = self.device.limits();
        // Shrink the outer core, not the job, when one RGB16 core and the
        // smallest inner tile do not fit together.
        let mut outer_edge = outer_edge.max(1);
        let (store_size, room, cap) = loop {
            let core = [
                outer_edge.min(plan.width),
                outer_edge.min(plan.height - start_row),
            ];
            let store_size = core.map(|c| c + 2 * margin);
            // One RGB16 core waits for its last inner tile, so the sink still receives
            // whole outer tiles in band order.
            let rgb_bytes = u64::from(core[0]) * u64::from(core[1]) * 6;
            let room = room.saturating_sub(rgb_bytes + 4);
            // Peak per tile: 3 pass buffers and a readback on the GPU, plus at most 4
            // input-sized CPU copies (store read and queue staging, source and auxiliary).
            let cap = (room / 8)
                .min(self.buffer_limit())
                .min(limits.max_buffer_size)
                .min(u64::from(store_size[0]) * u64::from(store_size[1]) * 16)
                / 16
                * 16;
            // The smallest inner tile is one pixel across the blur axis, its full tap span along it.
            let one = plan.passes.iter().map(|p| {
                blur(p).map_or(1, |(a, r)| {
                    r.saturating_mul(2).saturating_add(1).min(store_size[a])
                })
            });
            if cap >= 16 * u64::from(one.max().unwrap_or(1)) {
                break (store_size, room, cap);
            }
            if outer_edge == 1 {
                return Err(RenderError::Resource(format!(
                    "A {margin} px filter halo needs more render working memory than {room} bytes, even with a disk spill."
                )));
            }
            outer_edge /= 2;
        };
        // `sample` uploads a source window instead of reading two spilled inputs.
        let upload_room = room - 4 * cap;
        let device_edge = limits.max_texture_dimension_2d;
        let groups = limits.max_compute_workgroups_per_dimension;
        let can_upload = |w: Window| w.w.max(w.h) <= device_edge && w.upload_bytes() <= upload_room;

        // Fail before any source read, map or file creation if the disk is short.
        disk(SpillStore::bytes(store_size[0], store_size[1], slots)?)?;
        let mut store = SpillStore::new(dir, store_size[0], store_size[1], slots)?;

        let map_bytes = (1 + cells) * 8;
        check_device_memory(cells * 64 + 64 * 1024)?;
        let map = match plan.fill {
            Some(weights) => fill_map(source, scene, weights, cancel)?,
            None => vec![[0.; 2]],
        };
        cancelled(cancel)?;
        check_device_memory(4 * cap + 4 + map_bytes * 2 + 4 * MIB)?;
        let (mut workspace, readback, map_buffer) = self.try_gpu_alloc(|| {
            let workspace = self.workspace_with_usage(cap, 3, wgpu::BufferUsages::COPY_DST);
            let readback = self.device.create_buffer(&wgpu::BufferDescriptor {
                label: Some("Spilled pass and validation readback"),
                size: cap + 4,
                usage: wgpu::BufferUsages::COPY_DST | wgpu::BufferUsages::MAP_READ,
                mapped_at_creation: false,
            });
            (workspace, readback, self.fill_storage(map_bytes))
        })?;
        let render = (|| {
            self.try_gpu_alloc(|| {
                self.queue
                    .write_buffer(&map_buffer, 0, bytemuck::cast_slice(&map));
                self.upload_tables(&workspace, plan);
            })?;
            drop(map);
            // The frame peak is global: meter the whole source once, before any block.
            if let Some(params) = &plan.meter {
                let mut edge = MAX_EDGE.min(device_edge);
                let first = |e: u32| Window {
                    x: 0,
                    y: 0,
                    w: e.min(scene.width),
                    h: e.min(scene.height),
                };
                while !can_upload(first(edge)) {
                    if edge == 1 {
                        return Err(resource());
                    }
                    edge /= 2;
                }
                for y in (0..scene.height).step_by(edge as usize) {
                    for x in (0..scene.width).step_by(edge as usize) {
                        let window = Window {
                            x,
                            y,
                            w: edge.min(scene.width - x),
                            h: edge.min(scene.height - y),
                        };
                        check_device_memory(window.upload_bytes())?;
                        let gpu = self.upload_window(scene, source, window, &map_buffer, cancel)?;
                        self.meter(&gpu, &mut workspace, params, x == 0 && y == 0);
                        self.wait_for_queue(cancel)?;
                        drop(gpu);
                        let _ = self.device.poll(wgpu::PollType::Poll);
                    }
                }
            }
            for block in tiles(plan, origin, outer_edge, start_row) {
                cancelled(cancel)?;
                let size = [block.width + 2 * margin, block.height + 2 * margin];
                let core = Rect {
                    x: margin,
                    y: margin,
                    w: block.width,
                    h: block.height,
                };
                let rects = needed(plan, slots, core, size)?;
                check_device_memory(core.pixels() * 6)?;
                let mut rgb = Vec::<u16>::new();
                rgb.try_reserve_exact(core.pixels() as usize * 3)
                    .map_err(|_| resource())?;
                rgb.resize(core.pixels() as usize * 3, 0);
                for (i, pass) in plan.passes.iter().enumerate() {
                    let Some(rect) = rects[i] else { continue };
                    let last = i + 1 == plan.passes.len();
                    let sample = pass.entry == "sample";
                    // Padded `[width, height, global x, global y]` of a buffer rectangle.
                    let slot0 = |r: Rect| {
                        [
                            r.w as f32,
                            r.h as f32,
                            (block.origin[0] + r.x as i32) as f32,
                            (block.origin[1] + r.y as i32) as f32,
                        ]
                    };
                    let fits = |dims: [u32; 2]| {
                        let mut e = dims;
                        if let Some((axis, radius)) = blur(pass) {
                            e[axis] = e[axis]
                                .saturating_add(radius.saturating_mul(2))
                                .min(size[axis]);
                        }
                        u64::from(e[0]) * u64::from(e[1]) * 16 <= cap
                            && e[0].div_ceil(16) <= groups
                            && e[1].div_ceil(8) <= groups
                            && (!sample
                                || inner(rect, dims).all(|t| {
                                    // A cancel ends the scan; the loop below reports it.
                                    cancelled(cancel).is_ok()
                                        && can_upload(source_footprint(
                                            &pass.params,
                                            slot0(t),
                                            scene.width,
                                            scene.height,
                                        ))
                                }))
                    };
                    // Split across the blur axis first, so each tile reads its halo once.
                    let across = match blur(pass) {
                        Some((0, _)) | None => 1,
                        Some(_) => 0,
                    };
                    let mut dims = [rect.w, rect.h];
                    while !fits(dims) {
                        cancelled(cancel)?;
                        let k = if dims[across] > 1 {
                            across
                        } else if dims[1 - across] > 1 {
                            1 - across
                        } else {
                            return Err(RenderError::Resource(format!(
                                "A {margin} px filter halo needs more render working memory than {room} bytes for one {} pass pixel.",
                                pass.entry
                            )));
                        };
                        dims[k] = dims[k].div_ceil(2);
                    }
                    #[cfg(test)]
                    crate::spill_store::SPLIT_PASSES.with(|n| n.set(n.get() + u64::from(dims != [rect.w, rect.h])));
                    let [src, aux, dst] = pass.buffers;
                    if !last {
                        store.begin_write(dst, rect.x, rect.y, rect.w, rect.h)?;
                    }
                    for t in inner(rect, dims) {
                        cancelled(cancel)?;
                        let e = input(t, pass, size);
                        let mut params = pass.params;
                        params[0] = slot0(e);
                        let gpu = if sample {
                            let window = source_footprint(
                                &pass.params,
                                params[0],
                                scene.width,
                                scene.height,
                            );
                            check_device_memory(window.upload_bytes())?;
                            let gpu =
                                self.upload_window(scene, source, window, &map_buffer, cancel)?;
                            params[63][2..].copy_from_slice(&gpu.origin.map(f32::from_bits));
                            Some(gpu)
                        } else {
                            check_device_memory(4 * e.pixels() * 16)?;
                            for (binding, slot) in [(0, src), (1, aux)] {
                                if binding == 1 && aux == src {
                                    break;
                                }
                                let mut data = Vec::<[f32; 4]>::new();
                                data.try_reserve_exact(e.pixels() as usize)
                                    .map_err(|_| resource())?;
                                data.resize(e.pixels() as usize, [0.; 4]);
                                store.read(slot, e.x, e.y, e.w, e.h, &mut data, cancel)?;
                                self.try_gpu_alloc(|| {
                                    self.queue.write_buffer(
                                        &workspace.buffers[binding],
                                        0,
                                        bytemuck::cast_slice(&data),
                                    )
                                })?;
                            }
                            None
                        };
                        self.queue.write_buffer(
                            &workspace.uniform,
                            0,
                            bytemuck::cast_slice(&params),
                        );
                        let indices = [0, usize::from(!sample && aux != src), 2];
                        let mut encoder =
                            self.device
                                .create_command_encoder(&wgpu::CommandEncoderDescriptor {
                                    label: Some("Spilled pass tile"),
                                });
                        {
                            let bind = self.bind(&mut workspace, indices);
                            let mut compute =
                                encoder.begin_compute_pass(&wgpu::ComputePassDescriptor {
                                    label: Some(pass.entry),
                                    timestamp_writes: None,
                                });
                            compute.set_pipeline(&self.pipelines[pass.entry]);
                            compute.set_bind_group(0, bind, &[0]);
                            if let Some(gpu) = &gpu {
                                compute.set_bind_group(1, &gpu.bind, &[]);
                            }
                            compute.dispatch_workgroups(e.w.div_ceil(16), e.h.div_ceil(8), 1);
                        }
                        // Pack the tile rows of the input-shaped destination buffer.
                        let out = &workspace.buffers[2];
                        let row = u64::from(t.w) * 16;
                        let first =
                            (u64::from(t.y - e.y) * u64::from(e.w) + u64::from(t.x - e.x)) * 16;
                        let size_bytes = t.pixels() * 16;
                        if t.w == e.w {
                            encoder.copy_buffer_to_buffer(out, first, &readback, 0, size_bytes);
                        } else {
                            for y in 0..u64::from(t.h) {
                                encoder.copy_buffer_to_buffer(
                                    out,
                                    first + y * u64::from(e.w) * 16,
                                    &readback,
                                    y * row,
                                    row,
                                );
                            }
                        }
                        encoder.copy_buffer_to_buffer(&workspace.peak, 4, &readback, size_bytes, 4);
                        self.queue.submit(Some(encoder.finish()));
                        self.read(&readback, size_bytes + 4, cancel, |bytes| {
                            let (pixels, flag) = bytes.split_at(size_bytes as usize);
                            if flag != [0; 4] {
                                return Err(RenderError::Gpu(
                                    "Source window missed a required bilinear tap".into(),
                                ));
                            }
                            let pixels: &[[f32; 4]] = bytemuck::cast_slice(pixels);
                            if !last {
                                return store.write(dst, t.x, t.y, t.w, t.h, pixels, cancel);
                            }
                            for (y, line) in pixels.chunks_exact(t.w as usize).enumerate() {
                                cancelled(cancel)?;
                                let at = ((t.y - margin) as usize + y) * block.width as usize
                                    + (t.x - margin) as usize;
                                for (p, out) in line
                                    .iter()
                                    .zip(rgb[at * 3..(at + line.len()) * 3].as_chunks_mut::<3>().0)
                                {
                                    for (&v, o) in p[..3].iter().zip(out) {
                                        if !v.is_finite() {
                                            return Err(RenderError::Gpu(
                                                "GPU produced non-finite pixels".into(),
                                            ));
                                        }
                                        *o = quantize16(v);
                                    }
                                }
                            }
                            Ok(())
                        })?;
                        drop(gpu);
                        let _ = self.device.poll(wgpu::PollType::Poll);
                    }
                }
                write(block.x, block.y, block.width, block.height, &rgb)?;
            }
            cancelled(cancel)
        })();
        if render.is_err() {
            // Drain submitted work before the caller releases the workspace lock.
            self.queue.submit([]);
            self.wait_for_queue(&AtomicBool::new(false))?;
        }
        render
    }
}
