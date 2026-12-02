//! Full-resolution rendering with a seekable source and a synchronous tile sink.
use super::*;
use std::io::{Read, Seek, SeekFrom};
#[path = "bounded_spill.rs"]
mod spill;

type TileSink<'a> = dyn FnMut(u32, u32, u32, u32, &[u16]) -> Result<(), RenderError> + 'a;
type DiskCheck<'a> = dyn FnMut(u64) -> Result<(), RenderError> + 'a;

// Keep exact half-integer pixel centers (including the halo) in the shader's f32 geometry.
const COORD_LIMIT: u32 = 1 << 22;
const MAX_EDGE: u32 = 1024;
const MIB: u64 = 1 << 20;

#[derive(Clone, Copy)]
struct Window {
    x: u32,
    y: u32,
    w: u32,
    h: u32,
}

impl Window {
    fn upload_bytes(self) -> u64 {
        // RGBA32F texture (allow for tiled backing), packed RGBA CPU upload, aligned
        // write_texture staging, and one packed RGB32F source row. Exactly one layer.
        let (w, h) = (u64::from(self.w), u64::from(self.h));
        16 * w.next_multiple_of(64) * h.next_multiple_of(64)
            + 16 * w * h
            + (16 * w).next_multiple_of(256) * h
            + 12 * w
    }
}

/// A linear-fractional map without a pole has its extrema on rectangle corners.
/// Enclose the GPU's f32 dot/divide (including contraction) before rounding out
/// to *both* bilinear taps. If a pole is possible, require the entire source;
/// layout selection then subdivides rather than trusting a misleading corner box.
fn footprint(plan: &Plan, tile: &Tile, width: u32, height: u32) -> Window {
    source_footprint(&plan.passes[0].params, plan.slot0(tile), width, height)
}
fn source_footprint(p: &Parameters, slot0: [f32; 4], width: u32, height: u32) -> Window {
    let [w, h, ox, oy] = slot0.map(f64::from);
    let xs = [ox + 0.5, ox + w - 0.5];
    let ys = [oy + 0.5, oy + h - 0.5];
    let rows = [p[24], p[25], p[40]].map(|r| r.map(f64::from));
    let eps = f64::from(f32::EPSILON) * 8.;
    let error = rows.map(|r| {
        eps * (r[0].abs() * xs[0].abs().max(xs[1].abs())
            + r[1].abs() * ys[0].abs().max(ys[1].abs())
            + r[2].abs()
            + 1e-30)
    });
    let full = Window {
        x: 0,
        y: 0,
        w: width,
        h: height,
    };
    let mut lo = [f64::INFINITY; 2];
    let mut hi = [f64::NEG_INFINITY; 2];
    let mut sign = 0.;
    for x in xs {
        for y in ys {
            let q = rows.map(|r| r[0] * x + r[1] * y + r[2]);
            if q[2].abs() <= error[2] || (sign != 0. && q[2].signum() != sign) {
                return full;
            }
            sign = q[2].signum();
            for i in 0..2 {
                for n in [q[i] - error[i], q[i] + error[i]] {
                    for d in [q[2] - error[2], q[2] + error[2]] {
                        let v = n / d;
                        lo[i] = lo[i].min(v - eps * v.abs());
                        hi[i] = hi[i].max(v + eps * v.abs());
                    }
                }
            }
        }
    }
    let span = |i: usize, size: u32| {
        let start = (lo[i].floor() as u32).min(size - 1);
        let last = (hi[i].floor() as u32).saturating_add(1).min(size - 1);
        (start, last - start + 1)
    };
    let (x, w) = span(0, width);
    let (y, h) = span(1, height);
    Window { x, y, w, h }
}

fn tiles(plan: &Plan, origin: [u32; 2], edge: u32, start: u32) -> impl Iterator<Item = Tile> + '_ {
    (start..plan.height)
        .step_by(edge as usize)
        .flat_map(move |y| {
            (0..plan.width).step_by(edge as usize).map(move |x| {
                plan.tile(
                    origin,
                    x,
                    y,
                    edge.min(plan.width - x),
                    edge.min(plan.height - y),
                )
            })
        })
}

fn resource() -> RenderError {
    RenderError::Resource("Not enough render working memory for this effect footprint".into())
}

fn read_rgb(input: &mut impl Read, rgb: &mut [[f32; 3]]) -> Result<(), RenderError> {
    input.read_exact(bytemuck::cast_slice_mut(rgb))?;
    if !rgb.as_flattened().iter().all(|v| v.is_finite()) {
        return Err(RenderError::Invalid(
            "Non-finite scene-linear spool sample".into(),
        ));
    }
    Ok(())
}

fn fill_map(
    source: &mut (impl Read + Seek),
    scene: &SceneLinearImage,
    weights: [f32; 4],
    cancel: &AtomicBool,
) -> Result<Vec<[f32; 2]>, RenderError> {
    source.rewind()?;
    let mut grid = fill::GridSum::new(scene.width, scene.height);
    let mut row = vec![[0.; 3]; scene.width.min(4096) as usize];
    for y in 0..scene.height {
        for x in (0..scene.width).step_by(row.len()) {
            cancelled(cancel)?;
            let n = row.len().min((scene.width - x) as usize);
            read_rgb(source, &mut row[..n])?;
            grid.add(x, y, &row[..n]);
        }
    }
    Ok(fill::map(
        &grid.finish(),
        scene.width,
        scene.height,
        weights,
    ))
}

fn spool_map(source: &mut (impl Read + Seek), scene: &SceneLinearImage, fill: Option<[f32; 4]>, cells: u64, cancel: &AtomicBool) -> Result<Vec<[f32;2]>,RenderError> {
    check_device_memory(cells * 64 + 64 * 1024)?;
    match fill { Some(weights) => fill_map(source, scene, weights, cancel), None => Ok(vec![[0.; 2]]) }
}

fn copy_interior(encoder: &mut wgpu::CommandEncoder, out: &wgpu::Buffer, stride: u32, core: Window, readback: &wgpu::Buffer) -> u64 {
    let row_bytes = u64::from(core.w) * 16;
    let size = row_bytes * u64::from(core.h);
    let stride = u64::from(stride) * 16;
    let first = u64::from(core.y) * stride + u64::from(core.x) * 16;
    if stride == row_bytes {
        encoder.copy_buffer_to_buffer(out, first, readback, 0, size);
    } else {
        // Buffer copies need 4-byte, not texture-row, alignment, including odd last tiles.
        for y in 0..u64::from(core.h) {
            encoder.copy_buffer_to_buffer(out, first + y * stride, readback, y * row_bytes, row_bytes);
        }
    }
    size
}
fn checked_pixels(bytes: &[u8]) -> Result<&[[f32; 4]], RenderError> {
    let (pixels, flag) = bytes.split_at(bytes.len()-4);
    if flag != [0;4] { return Err(RenderError::Gpu("Source window missed a required bilinear tap".into())); }
    Ok(bytemuck::cast_slice(pixels))
}
fn rgb16(p: &[f32;4]) -> Result<[u16;3], RenderError> {
    if !p[..3].iter().all(|c| c.is_finite()) { return Err(RenderError::Gpu("GPU produced non-finite pixels".into())); }
    Ok([quantize16(p[0]),quantize16(p[1]),quantize16(p[2])])
}

impl Renderer {
    /// Render the same native pixels as `render_prepared`, reading packed native-endian
    /// RGB32F from byte zero of `source` instead of `scene.data` (normally empty).
    /// The budget is for renderer working memory, excluding decoder, caller-owned data
    /// and sink. Delivers nonoverlapping, packed RGB16 tiles, left-to-right in horizontal
    /// bands from `start_row` to the bottom. Coordinates are relative to `options.region`.
    /// Sync/checkpoint a band only after its rightmost tile. No GPU tile is in flight
    /// during `write`. An error never requests publication of a partial result.
    #[allow(clippy::too_many_arguments)]
    pub fn render_spooled(
        &self,
        scene: &SceneLinearImage,
        source: &mut (impl Read + Seek),
        profiles: &CameraProfiles,
        dng: Option<bool>,
        recipe: &EditRecipe,
        options: RenderOptions,
        budget_bytes: u64,
        start_row: u32,
        cancel: &AtomicBool,
        mut write: impl FnMut(u32, u32, u32, u32, &[u16]) -> Result<(), RenderError>,
    ) -> Result<(), RenderError> {
        self.spooled_impl(scene, source, profiles, dng, recipe, options, budget_bytes, start_row, None, cancel, &mut write)
    }

    /// As `render_spooled`, but large filter footprints can spill exact RGBA32F
    /// pass results in a private job directory. Before creating the first store,
    /// `preflight_spill` receives its maximum additional temporary disk usage.
    #[allow(clippy::too_many_arguments)]
    pub fn render_spooled_with_scratch(
        &self, scene: &SceneLinearImage, source: &mut (impl Read + Seek), profiles: &CameraProfiles,
        dng: Option<bool>, recipe: &EditRecipe, options: RenderOptions, budget_bytes: u64,
        start_row: u32, scratch: &Path, mut preflight_spill: impl FnMut(u64) -> Result<(), RenderError>,
        cancel: &AtomicBool, mut write: impl FnMut(u32,u32,u32,u32,&[u16]) -> Result<(), RenderError>,
    ) -> Result<(), RenderError> {
        self.spooled_impl(scene, source, profiles, dng, recipe, options, budget_bytes, start_row,
            Some((scratch, &mut preflight_spill, MAX_EDGE)), cancel, &mut write)
    }

    #[allow(clippy::too_many_arguments)]
    fn spooled_impl(
        &self, scene: &SceneLinearImage, source: &mut (impl Read + Seek), profiles: &CameraProfiles,
        dng: Option<bool>, recipe: &EditRecipe, options: RenderOptions, budget_bytes: u64, start_row: u32,
        scratch: Option<(&Path, &mut DiskCheck<'_>, u32)>, cancel: &AtomicBool, write: &mut TileSink<'_>,
    ) -> Result<(), RenderError> {
        cancelled(cancel)?;
        if options.rgba8
            || scene.width == 0
            || scene.height == 0
            || scene.width.max(scene.height) >= COORD_LIMIT
        {
            return Err(RenderError::Invalid(
                "Invalid RGB16 spool render dimensions or format".into(),
            ));
        }
        if source.seek(SeekFrom::End(0))? != u64::from(scene.width) * u64::from(scene.height) * 12 {
            return Err(RenderError::Invalid(
                "Scene-linear spool length does not match its dimensions".into(),
            ));
        }
        recipe.validate().map_err(RenderError::Invalid)?;
        if let Some(mono) = dng {
            recipe.validate_dng(mono).map_err(RenderError::Invalid)?;
        }
        let recipe = camera::effective_recipe(recipe);
        let look = Look::prepared(scene, profiles, &recipe, dng)?;

        // The lock serializes both render paths. Never carry a warmed fast-path frame
        // or working set into this budget. Previously submitted work must retire first.
        let mut cached = self
            .workspace
            .lock()
            .map_err(|_| RenderError::Gpu("Renderer unavailable".into()))?;
        *cached = None;
        self.queue.submit([]);
        self.wait_for_queue(cancel)?;
        let film =
            recipe.film.is_some() || recipe.effects.as_ref().is_some_and(EffectsSettings::active);
        if !film {
            *self
                .film
                .lock()
                .map_err(|_| RenderError::Gpu("Renderer unavailable".into()))? = None;
        }
        // Fixed allocations: uniforms, CPU/GPU curves and spectral tables, their queue
        // staging, source bindings, gamuts and GPU allocation granularity. Film preparation
        // additionally unpacks the 192x192x81 irradiance table and builds f64/f32 LUTs.
        let fixed = 4 * MIB + self.output_gamut.size() + if film { 24 * MIB } else { 0 };
        let room = budget_bytes.checked_sub(fixed).ok_or_else(|| RenderError::Resource(format!(
            "Render tables need {fixed} bytes before allocating pixels; this job's budget is {budget_bytes} bytes."
        )))?;
        check_device_memory(fixed)?;
        let (plan, origin) = self.frame_plan(scene, &recipe, options, look)?;
        if start_row > plan.height {
            return Err(RenderError::Invalid("Invalid RGB16 resume row".into()));
        }
        if start_row == plan.height {
            return Ok(());
        }
        if origin[0]
            .saturating_add(plan.width)
            .max(origin[1].saturating_add(plan.height))
            .saturating_add(plan.margin)
            >= COORD_LIMIT
            || plan.margin >= COORD_LIMIT
        {
            return Err(resource());
        }
        let cells = if plan.fill.is_some() {
            let (_, w, h) = fill::grid_size(scene.width, scene.height);
            u64::from(w) * u64::from(h)
        } else {
            0
        };
        // During the Retinex pyramid, grid, levels, upsample temporaries, and fields
        // overlap. They are all gone before allocating tile work or upload staging.
        if cells * 64 + 64 * 1024 > room {
            return Err(RenderError::Resource(format!(
                "Global render preparation needs {} bytes; this job's budget is {budget_bytes} bytes.",
                fixed + cells * 64 + 64 * 1024
            )));
        }
        let map_bytes = (1 + cells) * 8;
        // CPU map, GPU buffer and its pending queue upload can coexist at initialization.
        let room = room.checked_sub(map_bytes * 3).ok_or_else(resource)?;
        let count = 1 + plan.passes.iter().flat_map(|p| p.buffers).max().unwrap();
        let device_edge = self.device.limits().max_texture_dimension_2d;
        let mut edge = MAX_EDGE.min(device_edge);
        let (bytes, readback_bytes, working) = loop {
            let w = u64::from(edge.min(plan.width));
            let h = u64::from(edge.min(plan.height - start_row));
            let pad = 2 * u64::from(plan.margin);
            let bytes = (w + pad) * (h + pad) * 16;
            let readback = w * h * 16 + 4;
            let work = count as u64 * bytes + readback + 6 * w * h;
            // Check an actual interior tile first: source-edge clamping can make millions
            // of tiny border tiles appear to fit before a large halo reaches full size.
            let x = plan.width / 2 / edge * edge;
            let y = start_row + (plan.height - start_row) / 2 / edge * edge;
            let center = plan.tile(
                origin,
                x,
                y,
                edge.min(plan.width - x),
                edge.min(plan.height - y),
            );
            let mut window = footprint(&plan, &center, scene.width, scene.height);
            let upload_room = room.saturating_sub(work);
            let can_upload =
                |w: Window| w.w.max(w.h) <= device_edge && w.upload_bytes() <= upload_room;
            let mut fits = bytes <= self.buffer_limit()
                && readback <= self.device.limits().max_buffer_size
                && can_upload(window);
            if fits && plan.meter.is_some() {
                window = Window {
                    x: 0,
                    y: 0,
                    w: edge.min(scene.width),
                    h: edge.min(scene.height),
                };
                fits = can_upload(window);
            }
            if fits {
                for tile in tiles(&plan, origin, edge, start_row) {
                    cancelled(cancel)?;
                    window = footprint(&plan, &tile, scene.width, scene.height);
                    if !can_upload(window) {
                        fits = false;
                        break;
                    }
                }
            }
            // A core narrower than the halo reruns most of the full pass graph for
            // each neighbor. Spill its pass boundaries instead, without changing taps.
            if (!fits && (edge == 1 || edge / 2 < plan.margin)) || (fits && edge < plan.margin) {
                if let Some((dir, disk, outer_edge)) = scratch {
                    return self.spilled_frame(scene, source, &plan, origin, start_row, room, cells,
                        count, dir, disk, outer_edge, cancel, write);
                }
            }
            if fits {
                break (bytes, readback, work);
            }
            if edge == 1 {
                let needed = fixed + 3 * map_bytes + work + window.upload_bytes();
                let gpu_limit =
                    if bytes > self.buffer_limit() || window.w.max(window.h) > device_edge {
                        " It also exceeds a GPU buffer or texture limit."
                    } else {
                        ""
                    };
                return Err(RenderError::Resource(format!(
                    "Minimum render footprint: a {} px filter halo needs at least {} MiB ({needed} bytes) for one output pixel; this job's budget is {budget_bytes} bytes.{gpu_limit} A full-memory export may fit with more available memory.",
                    plan.margin, needed.div_ceil(MIB)
                )));
            }
            edge = (edge / 2).max(1);
        };
        // The map, spectral tables and curves are uploaded once per job, not per window.
        let map = spool_map(source, scene, plan.fill, cells, cancel)?;
        cancelled(cancel)?;
        check_device_memory(working + map_bytes * 2 + 4 * MIB)?;
        let (mut workspace, readback, map_buffer) = self.try_gpu_alloc(|| {
            let workspace = self.sized_workspace(bytes, count);
            let readback = self.device.create_buffer(&wgpu::BufferDescriptor {
                label: Some("Bounded RGB16 tile and validation readback"),
                size: readback_bytes,
                usage: wgpu::BufferUsages::COPY_DST | wgpu::BufferUsages::MAP_READ,
                mapped_at_creation: false,
            });
            (workspace, readback, self.fill_storage(map_bytes))
        })?;
        let render = (|| {
            self.prepare_spool(scene, source, &plan, &mut workspace, &map_buffer, map, edge, cancel)?;
            for tile in tiles(&plan, origin, edge, start_row) {
                let window = footprint(&plan, &tile, scene.width, scene.height);
                check_device_memory(
                    window.upload_bytes() + u64::from(tile.width) * u64::from(tile.height) * 6,
                )?;
                let gpu = self.upload_window(scene, source, window, &map_buffer, cancel)?;
                let mut encoder = self.encode(&gpu, &mut workspace, &plan, &tile, false);
                let core = Window { x: plan.margin, y: plan.margin, w: tile.width, h: tile.height };
                let size = copy_interior(&mut encoder, &workspace.buffers[plan.output], tile.width + 2 * plan.margin, core, &readback);
                // Check the shader's missing-tap flag in the same map as the RGB tile.
                encoder.copy_buffer_to_buffer(&workspace.peak, 4, &readback, size, 4);
                self.queue.submit(Some(encoder.finish()));
                let mut rgb = Vec::<u16>::new();
                rgb.try_reserve_exact((tile.width * tile.height * 3) as usize)
                    .map_err(|_| resource())?;
                self.read(&readback, size + 4, cancel, |bytes| {
                    let result = checked_pixels(bytes)?;
                    for row in result.chunks_exact(tile.width as usize) {
                        cancelled(cancel)?;
                        for p in row { rgb.extend_from_slice(&rgb16(p)?); }
                    }
                    Ok(())
                })?;
                drop(gpu);
                let _ = self.device.poll(wgpu::PollType::Poll);
                write(tile.x, tile.y, tile.width, tile.height, &rgb)?;
            }
            cancelled(cancel)
        })();
        self.drain_failed(render)
    }

    #[allow(clippy::too_many_arguments)]
    fn prepare_spool(&self, scene: &SceneLinearImage, source: &mut (impl Read + Seek), plan: &Plan, workspace: &mut Workspace, map_buffer: &wgpu::Buffer, map: Vec<[f32; 2]>, edge: u32, cancel: &AtomicBool) -> Result<(), RenderError> {
        self.try_gpu_alloc(|| {
            self.queue
                .write_buffer(map_buffer, 0, bytemuck::cast_slice(&map));
            self.upload_tables(workspace, plan);
        })?;
        drop(map);
        if let Some(params) = &plan.meter {
            for y in (0..scene.height).step_by(edge as usize) {
                for x in (0..scene.width).step_by(edge as usize) {
                    let window = Window {
                        x,
                        y,
                        w: edge.min(scene.width - x),
                        h: edge.min(scene.height - y),
                    };
                    check_device_memory(window.upload_bytes())?;
                    let gpu = self.upload_window(scene, source, window, map_buffer, cancel)?;
                    self.meter(&gpu, workspace, params, x == 0 && y == 0);
                    self.wait_for_queue(cancel)?;
                    drop(gpu);
                    let _ = self.device.poll(wgpu::PollType::Poll);
                }
            }
        }
        Ok(())
    }
    fn drain_failed(&self, render: Result<(), RenderError>) -> Result<(), RenderError> {
        if render.is_err() {
            // Cancellation may hit a submitted tile or queued upload. Drain before
            // releasing the workspace lock, so restart cannot double its residency.
            self.queue.submit([]);
            self.wait_for_queue(&AtomicBool::new(false))?;
        }
        render
    }

    pub(super) fn try_gpu_alloc<T>(&self, alloc: impl FnOnce() -> T) -> Result<T, RenderError> {
        self.device.push_error_scope(wgpu::ErrorFilter::OutOfMemory);
        let result = alloc();
        match pollster::block_on(self.device.pop_error_scope()) {
            Some(error) => Err(RenderError::Resource(error.to_string())),
            None => Ok(result),
        }
    }

    fn upload_window(
        &self,
        scene: &SceneLinearImage,
        input: &mut (impl Read + Seek),
        window: Window,
        map: &wgpu::Buffer,
        cancel: &AtomicBool,
    ) -> Result<GpuSource, RenderError> {
        cancelled(cancel)?;
        let mut rgb = vec![[0.; 3]; window.w as usize];
        let mut rgba = Vec::new();
        rgba.try_reserve_exact(window.w as usize * window.h as usize)
            .map_err(|_| resource())?;
        for y in window.y..window.y + window.h {
            cancelled(cancel)?;
            let offset = (u64::from(y) * u64::from(scene.width) + u64::from(window.x)) * 12;
            input.seek(SeekFrom::Start(offset))?;
            read_rgb(input, &mut rgb)?;
            rgba.extend(rgb.iter().map(texel));
        }
        let size = wgpu::Extent3d {
            width: window.w,
            height: window.h,
            depth_or_array_layers: 1,
        };
        let texture = self.try_gpu_alloc(|| {
            self.device.create_texture(&wgpu::TextureDescriptor {
                label: Some("Bounded native source window"),
                size,
                mip_level_count: 1,
                sample_count: 1,
                dimension: wgpu::TextureDimension::D2,
                format: wgpu::TextureFormat::Rgba32Float,
                usage: wgpu::TextureUsages::COPY_DST | wgpu::TextureUsages::TEXTURE_BINDING,
                view_formats: &[],
            })
        })?;
        self.try_gpu_alloc(|| {
            self.queue.write_texture(
                texture.as_image_copy(),
                bytemuck::cast_slice(&rgba),
                wgpu::TexelCopyBufferLayout {
                    offset: 0,
                    bytes_per_row: Some(window.w * 16),
                    rows_per_image: None,
                },
                size,
            );
            let view = texture.create_view(&wgpu::TextureViewDescriptor {
                dimension: Some(wgpu::TextureViewDimension::D2Array),
                ..Default::default()
            });
            let bind = self.bind_window(&view, map);
            GpuSource {
                origin: [window.x, window.y],
                device: self.device.clone(),
                view,
                bind,
                grid: None,
                fill: None,
            }
        })
    }
}

#[test]
#[ignore = "requires a supported GPU"]
fn gpu_spooled_peak_bits_and_missing_tap_flag() {
    use std::io::Cursor;
    let r = Renderer::new().unwrap();
    let cancel = AtomicBool::new(false);
    let mut scene = tests::image(49, 37);
    scene.data[3..6].fill(24.); // In the first window, never the last.
    let mut input = Cursor::new(bytemuck::cast_slice(&scene.data));
    let recipe = EditRecipe {
        fill_light: 0.8,
        film: Some(FilmSettings {
            grain: false,
            halation: true,
            halation_params: Some(HalationParams {
                boost_ev: 2.,
                ..Default::default()
            }),
            ..Default::default()
        }),
        ..Default::default()
    };
    let (mut plan, origin) = r
        .frame_plan(&scene, &recipe, Default::default(), Look::plain())
        .unwrap();
    let weights = plan.fill.unwrap();
    let mut whole = r.upload(&scene, &cancel).unwrap();
    r.bind_fill(&mut whole, &scene, weights);
    let map = r.fill_buffer(&fill_map(&mut input, &scene, weights, &cancel).unwrap());
    let mut workspace = r.new_workspace(16);
    r.upload_tables(&workspace, &plan);
    let readback = r.device.create_buffer(&wgpu::BufferDescriptor {
        label: None,
        size: 8,
        usage: wgpu::BufferUsages::MAP_READ | wgpu::BufferUsages::COPY_DST,
        mapped_at_creation: false,
    });
    let status = |ws: &Workspace| {
        let mut e = r.device.create_command_encoder(&Default::default());
        e.copy_buffer_to_buffer(&ws.peak, 0, &readback, 0, 8);
        r.queue.submit(Some(e.finish()));
        r.read(&readback, 8, &cancel, |bytes| {
            Ok(*bytemuck::from_bytes::<[u32; 2]>(bytes))
        })
        .unwrap()
    };
    let params = plan.meter.as_ref().unwrap();
    r.meter(&whole, &mut workspace, params, true);
    let expected = status(&workspace);
    assert!(f32::from_bits(expected[0]) > 0.);
    for y in (0..scene.height).step_by(13) {
        for x in (0..scene.width).step_by(17) {
            let win = Window {
                x,
                y,
                w: 17.min(scene.width - x),
                h: 13.min(scene.height - y),
            };
            let gpu = r
                .upload_window(&scene, &mut input, win, &map, &cancel)
                .unwrap();
            r.meter(&gpu, &mut workspace, params, x == 0 && y == 0);
            r.wait_for_queue(&cancel).unwrap();
        }
    }
    assert_eq!(
        status(&workspace),
        expected,
        "windowed global meter must be bit-identical"
    );
    let bad = r
        .upload_window(
            &scene,
            &mut input,
            Window {
                x: 31,
                y: 25,
                w: 1,
                h: 1,
            },
            &map,
            &cancel,
        )
        .unwrap();
    plan.margin = 0;
    plan.passes.truncate(1); // Only sample: ask this deliberately wrong window for (0,0).
    let encoder = r.encode(
        &bad,
        &mut workspace,
        &plan,
        &plan.tile(origin, 0, 0, 1, 1),
        false,
    );
    r.queue.submit(Some(encoder.finish()));
    assert_eq!(
        status(&workspace),
        [expected[0], 1],
        "never publish an OOB sample"
    );
}
