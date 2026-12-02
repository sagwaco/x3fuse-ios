/*
 * X3Fuse engine C ABI.
 *
 * Rules:
 * - Functions that return X3fStatus write *error only on failure. The error is
 *   an owned UTF-8 string. Free it with x3f_string_free. Pass NULL for error to
 *   ignore it. Owned JSON outputs are also freed with x3f_string_free.
 * - open, info, render and export block. Never call them on the main thread.
 *   Call them from one serial worker.
 * - Keep one live session at a time on iOS. Free the old session before you
 *   open the next one. All sessions share one GPU device.
 * - Free a session only after every call on it has returned.
 * - Use a new X3fCancel for each job. x3f_cancel_set is safe from any thread.
 *   The engine only reads the token and does not keep it after a call returns.
 * - x3f_frame_free and x3f_string_free are safe from any thread.
 * - Strings in and out are UTF-8 and NUL terminated.
 *
 * Recipes:
 * - A recipe is the desktop EditRecipe JSON object. A missing key takes the
 *   EditRecipe default, as on the desktop: "film" missing means film ON with
 *   default settings, "cameraProfile" missing means none, "sharpen" missing
 *   means 0. It is not the session defaultRecipe.
 * - Start from defaultRecipe (x3f_session_info), a sidecar recipe, or the
 *   output of x3f_recipe_normalize, x3f_recipe_patch or x3f_recipe_apply_look.
 *   Store the canonical JSON the engine returns. Do not rebuild a recipe from
 *   a subset of fields.
 * - Unknown keys are rejected everywhere.
 */
#ifndef X3FUSE_ENGINE_H
#define X3FUSE_ENGINE_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef enum {
    X3F_OK = 0,
    X3F_ERR_INVALID = 1,     /* Bad argument, recipe or document JSON, range. */
    X3F_ERR_UNSUPPORTED = 2, /* Unsupported source, SFD layout/memory budget,
                                or incompatible edit decoder/version. */
    X3F_ERR_CANCELLED = 3,
    X3F_ERR_GPU = 4,         /* No GPU, device lost, or app in background. */
    X3F_ERR_IO = 5,
    X3F_ERR_INTERNAL = 6,    /* Engine panic, caught at the boundary. */
    X3F_ERR_EXISTS = 7,      /* Export target exists and replace is false. */
    X3F_ERR_CONFLICT = 8,    /* Edit document for other source contents, a
                                newer revision, an equal revision with a
                                different recipe, or an unreadable existing
                                document that the engine keeps. */
    X3F_ERR_RESOURCE = 9,    /* Recoverable allocation/budget/headroom failure. */
    X3F_ERR_STORAGE = 10,    /* Insufficient disk space or quota. */
} X3fStatus;

typedef enum {
    X3F_PROFILE_SRGB = 0,
    X3F_PROFILE_ADOBE_RGB = 1,
    X3F_PROFILE_PROPHOTO_RGB = 2,
} X3fColorProfile;

typedef struct X3fSession X3fSession;
typedef struct X3fCancel X3fCancel;

/* Rows top-down. Each pixel is R, G, B, A (A = 255), sRGB. */
typedef struct {
    const uint8_t *bytes; /* stride * height bytes. */
    size_t len;
    uint32_t width;
    uint32_t height;
    uint32_t stride;      /* Bytes per row, width * 4. */
    void *owner;          /* Engine use only. */
} X3fFrame;

/* Renderer output version. Use it only in preview cache keys. */
uint32_t x3f_render_version(void);
/* Serial worker: after releasing preview sessions, discard the shared GPU device. */
void x3f_renderer_release_caches(void);
/* Worker-only. Checks the Apple bridge pixel count and actual GPU texture-array
 * capacity before decoding width x height. May create the shared GPU device;
 * does not reserve memory or guarantee enough is available. */
X3fStatus x3f_renderer_validate_source_size(uint32_t width, uint32_t height, char **error);

/* Fast-path admission estimate: bytes in the full padded source texture array.
 * Zeroes out_bytes on failure. Does not allocate or upload a source texture. */
X3fStatus x3f_renderer_source_texture_bytes(uint32_t width, uint32_t height,
                                           uint64_t *out_bytes, char **error);

X3fCancel *x3f_cancel_new(void);
/* Requests cancel. A cancelled call returns X3F_ERR_CANCELLED. */
void x3f_cancel_set(const X3fCancel *cancel);
void x3f_cancel_free(X3fCancel *cancel);
/* Returns false for NULL. Safe to call while another thread requests cancel. */
bool x3f_cancel_is_set(const X3fCancel *cancel);

/*
 * Opens externally decoded Apple RAW (DNG or camera RAW) or an ImageIO photo.
 * Borrow rgba until this call returns.
 * It contains exactly width * height * 4 initialized, aligned floats, tightly
 * packed, top-down, extended-linear sRGB. RGB must be finite; alpha must be 1.
 * Keep negative and above-one RGB. Force decode orientation up; pass the source
 * EXIF orientation separately. Pixels cover the native default-cropped RAW frame
 * with the declared WB and file BaselineExposure applied exactly once, or the full
 * primary ImageIO photo (not an embedded thumbnail), alpha flattened on black
 * in linear sRGB. Swift validates source type/geometry and decoder settings;
 * DNG additionally requires validated crop, scale and active area.
 * metadata_json requires: width:u32, height:u32, orientation:1..8,
 * sourceRevision:lowercase file SHA256, decoderIdentity one of:
 * apple-raw-v1:<OS/build>:<decoder> (DNG), apple-imageio-v1:<source UTI>
 * or apple-camera-raw-v1:<OS/build>:<source UTI>:<decoderVersion>,
 * baselineExposure:finite number (evidence only), asShotTemperature:positive f32.
 * Optional asShotTint:finite f32 (default 0) describes the camera neutral.
 * RAW-only preparedWhiteBalance:{temperature:2000..50000, tint:-150..150}
 * identifies the absolute Core Image WB already in rgba; omit it for as-shot.
 * Identity is printable ASCII without spaces, at most 256 bytes. RAW identities
 * include a nonempty OS/build and decoder; encode OS spaces as underscores.
 * DNG appends :default-crop-v1 for default-crop or implicit geometry. Optional
 * defaultUserCrop:[top,left,bottom,right] describes normalized, un-oriented DNG
 * DefaultUserCrop edges relative to that default-cropped frame, not a baked crop.
 * Non-full user crops append :user-crop-v1 and seed the oriented default recipe.
 * Absent/full user crops and WB adjustments leave existing identities unchanged.
 * Optional paired originalWidth/originalHeight:u32 give the unscaled, un-oriented
 * default-cropped frame size, not the sensor active frame size;
 * omit both for full buffers. Source size must cover the decoded dimensions
 * and be at most 100,000,000 pixels, including full-resolution decoded buffers.
 * Reduced buffers cover the same default-cropped frame. Identity must not include scale.
 * Session info width/height give oriented original size; isProxy marks reduction.
 * JPEG/TIFF export from reduced buffers is unsupported. Reopen full pixels first.
 * No unknown keys. The engine copies RGB, checks the
 * source hash and stable stamp, and does not retain rgba. out is NULL on error.
 * Apple-decoded sessions require denoise=0, default denoiseOptions and no
 * Foveon controls, channel gains or explicit dngDemosaic. RAW render/export
 * requires pixels prepared with the recipe's WB; the engine does not apply it
 * again. ImageIO photos do not allow RAW WB. Sigma DNG export is unavailable.
 * Apple-decoded documents use native-only version 3 with decoderIdentity. Desktop version
 * 1/2 documents are incompatible. Do not offer desktop sidecar exchange.
 */
X3fStatus x3f_session_open_apple_raw(const char *source_path, const float *rgba,
                                    size_t float_count, const char *metadata_json,
                                    const X3fCancel *cancel, X3fSession **out,
                                    char **error);

/* Same decoder metadata/validation as above, with full dimensions only.
 * No pixel buffer or GPU allocation. Use the existing info/recipe/document
 * validation calls on this handle. Ordinary pixel operations are unavailable. */
X3fStatus x3f_session_open_apple_metadata(const char *source_path, const char *metadata_json,
                                          const X3fCancel *cancel, X3fSession **out,
                                          char **error);

/*
 * Opens and prepares the RAW at path: X3F, or the middle exposure of X3I.
 * Only an explicit merge recipe requests SFD for later rendering; original
 * conversion always uses the middle exposure.
 * Other formats (DNG, JPEG, PNG, TIFF) return X3F_ERR_UNSUPPORTED. Open one
 * session per source. cancel can be NULL.
 */
X3fStatus x3f_session_open(const char *path, const X3fCancel *cancel,
                           X3fSession **out, char **error);

/* Cold Sigma preparation gate for export only; checks original native dimensions
 * against available bytes without decoding or changing the selected SFD mode.
 * RESOURCE means preparation should wait. Zero does not mean unlimited. */
X3fStatus x3f_sigma_export_preflight(const char *path, uint64_t available,
                                    const X3fCancel *cancel, char **error);

/* Serial worker, before bounded Sigma export. Reuse an exact matching native
 * scene; otherwise drop the stale scene and admit native preparation under
 * available_bytes, an upper bound. On device, measure actual headroom after
 * dropping the stale scene; the stricter SFD layout/live memory gate still applies.
 * Discards the cached GPU source, not a matching native scene. Never substitutes a denoise setting, frame or SFD mode. RESOURCE means wait.
 * May leave no prepared scene after failed admission, preparation or cancellation. */
X3fStatus x3f_session_prepare_sigma_export(X3fSession *session, const char *recipe_json,
                                          uint64_t available_bytes, const X3fCancel *cancel,
                                          char **error);

/*
 * Writes owned JSON to *out_json:
 * {"sourceRevision": "<sha256 hex of the file>", "renderVersion": 20,
 *  "kind": "x3f" | "x3i" | "dng" | "photo" | "cameraRaw",
 *  "decoderIdentity": null | <Apple decoder identity, above>,
 *  "width": u32, "height": u32,          oriented, before crop
 *  "isProxy": bool,
 *  "sfdRequiredBytes": u64 | null,   estimated memory required for a supported X3I merge
 *  "asShotTemperature": f32, "asShotTint": f32,
 *  "asShotGains": [f32, f32, f32] | null,   R/G/B gains for a prepared Sigma scene
 *  "cameraProfiles": [{"id": "Standard", "name": "Standard"}, ...],
 *  "asShotProfile": "Standard",
 *  "defaultRecipe": { canonical EditRecipe, the camera defaults }}
 */
X3fStatus x3f_session_info(X3fSession *session, char **out_json, char **error);

/*
 * ---- Recipes and documents. ----
 * They do not touch the GPU. Without a session they run on any thread. With a
 * session they wait while that session renders, so call them on the worker.
 */

/*
 * Parses recipe_json with desktop defaults, validates it, and writes the
 * canonical JSON. With a session, it rejects explicit dngDemosaic and
 * permits x3iSource=merge only for a supported X3I layout (sfdRequiredBytes
 * non-null). Render admission also checks live memory. session can be NULL.
 */
X3fStatus x3f_recipe_normalize(const X3fSession *session,
                               const char *recipe_json, char **out_json,
                               char **error);

/*
 * Sample a neutral patch at normalized top-left coordinates (x,y in 0..1)
 * of the complete, edited Sigma preview. Pass the recipe used for that preview.
 * Requires its prepared scene. Returns an owned, validated recipe; changes no files.
 * Calibrated color updates temperature/tint. Full spectrum updates rawColor.gains.
 */
X3fStatus x3f_session_pick_wb(const X3fSession *session, const char *recipe_json,
                              float x, float y, const X3fCancel *cancel,
                              char **out_json, char **error);

/*
 * Applies patch_json to the canonical form of recipe_json and writes the
 * canonical result. An object in the patch merges into the object at the
 * same key, key by key. Any other value, also null and arrays, replaces it.
 * Example: {"film": {"film": 5}} changes the stock and keeps other film
 * settings. {"film": null} turns film off.
 */
X3fStatus x3f_recipe_patch(const char *recipe_json, const char *patch_json,
                           char **out_json, char **error);

/*
 * Applies a look as the desktop look picker does and writes the canonical
 * recipe. look_id is a camera profile id from session info cameraProfiles
 * (film off, the camera look) or a film stock key from the catalog (film on,
 * with that stock's paper, grain, halation and boost defaults). Other fields
 * are kept.
 */
X3fStatus x3f_recipe_apply_look(const char *recipe_json, const char *look_id,
                                char **out_json, char **error);

/*
 * True in *edited when recipe_json differs from the session camera defaults,
 * as the desktop decides (a zero-strength wheel hue is not an edit).
 */
X3fStatus x3f_recipe_edited(const X3fSession *session, const char *recipe_json,
                            bool *edited, char **error);

/*
 * Writes the film catalog:
 * {"films": [{"index", "key", "name", "family": "negativeFilm" | "slideFilm"
 *             | "cinemaFilm" | "bwFilm", "isPositive", "monochrome",
 *             "antihalation", "use", "paper": paper index}],  desktop order
 *  "papers": [{"index", "key", "name", "monochrome"}],
 *  "defaultFilm": { canonical FilmSettings }}
 */
X3fStatus x3f_film_catalog(char **out_json, char **error);

/* ---- Desktop edit documents (<original name>.x3fuse.json). ---- */

/*
 * A document is {"version", "sourceRevision", "revision", "updatedMs",
 * "recipe"}, as the desktop writes it. The engine accepts versions 1 and 2,
 * up to 1 MiB. Apple sources use native-only version 3 with decoderIdentity; the session
 * requires the same decoder identity. Version 1/2 documents are Sigma-only.
 *
 * Validates document_json for the session source and writes a version 2 (Sigma)
 * or version 3 (Apple source)
 * document to *out_json and its canonical recipe to *out_recipe_json (can be
 * NULL; store these bytes, do not re-encode the recipe). *edited (can be NULL) is
 * false when the recipe is the camera defaults. A version 1 document that
 * holds the old default film look also counts as unedited; its recipe is
 * then the camera defaults, as on the desktop.
 * Errors: X3F_ERR_INVALID (bad JSON, unknown key, bad recipe or revision),
 * X3F_ERR_UNSUPPORTED (newer version), X3F_ERR_CONFLICT (other source).
 */
X3fStatus x3f_document_validate(const X3fSession *session,
                                const char *document_json, char **out_json,
                                char **out_recipe_json, bool *edited,
                                char **error);

/*
 * The desktop save check: X3F_OK when incoming can replace previous.
 * X3F_ERR_CONFLICT when the sourceRevision values differ, previous has a
 * newer revision, or the revisions are equal with different recipes.
 * Both are documents; recipes are compared as parsed values.
 */
X3fStatus x3f_document_check_previous(const char *previous_json,
                                      const char *incoming_json, char **error);

/*
 * Reads and validates the document at path, as x3f_document_validate.
 * A missing file gives X3F_OK with *out_json NULL. Never changes the file.
 */
X3fStatus x3f_sidecar_read(const X3fSession *session, const char *path,
                           char **out_json, char **out_recipe_json,
                           bool *edited, char **error);

/*
 * Writes a version 2 document for recipe_json and revision (1..2^53-1) to
 * path, pretty printed as the desktop does, through a temporary file and a
 * rename. updatedMs is max(now, previous updatedMs + 1).
 * Before it writes, the engine checks that the source file still has the
 * session sourceRevision, and runs the save check against the document at
 * path and against previous_json (can be NULL; pass your current document so
 * that an import cannot erase a newer edit). An existing file at path that
 * cannot be read as a document is kept (X3F_ERR_CONFLICT).
 * path can never be the source RAW. Writes the document to *out_json (can be
 * NULL).
 * Known limit: a writer that changes path between the check and the rename is
 * overwritten. Use one serial worker and a folder only this app writes.
 */
X3fStatus x3f_sidecar_write(const X3fSession *session, const char *path,
                            const char *recipe_json, uint64_t revision,
                            const char *previous_json, char **out_json,
                            char **error);

/* ---- Rendering and export. ---- */

/* Renders recipe_json as an RGBA8 preview. max_edge is 1..4096. */
X3fStatus x3f_session_render(X3fSession *session, const char *recipe_json,
                             uint32_t max_edge, const X3fCancel *cancel,
                             X3fFrame *out, char **error);

typedef struct { float x, y, width, height; } X3fRegion;

/* Renders a rectangle of the EDITED output (after recipe crop/rotation), not a
 * replacement recipe crop. Coordinates are normalized, top-left, finite, with
 * positive size and both edges inside [0,1]. max_edge (1..4096) applies to the
 * region, not the entire photo; outward pixel snapping can add up to two pixels
 * per axis. Proxies use logical geometry but never upscale prepared samples.
 * Both outputs are required, zero on error. placement gives the snapped bounds
 * to display; release out with x3f_frame_free, as for x3f_session_render. */
X3fStatus x3f_session_render_region(X3fSession *session, const char *recipe_json,
                                    X3fRegion region, uint32_t max_edge,
                                    const X3fCancel *cancel, X3fFrame *out,
                                    X3fRegion *placement, char **error);

/*
 * Export rules for all formats:
 * - The engine writes and syncs a private file, then atomically publishes it.
 *   On iOS, same-volume outputs stage under <app temporary>/X3FusePublish-v1,
 *   so crash leftovers are purgeable. Other volumes and hosts stage alongside
 *   out_path. Only this call's temporary files are removed on return.
 * - With replace false, an existing out_path is kept and the call returns
 *   X3F_ERR_EXISTS. Pass true only after the user approved the replacement.
 * - out_path can never be the source RAW (X3F_ERR_INVALID).
 */

/*
 * Renders at full resolution in 16 bits, then writes an sRGB JPEG with an
 * ICC profile and no EXIF. The orientation is in the pixels. quality 1..100.
 */
X3fStatus x3f_session_export_jpeg(X3fSession *session, const char *recipe_json,
                                  const char *out_path, uint8_t quality,
                                  bool replace, const X3fCancel *cancel,
                                  char **error);

/*
 * Renders at full resolution and writes a 16-bit RGB TIFF with the ICC
 * profile of color_profile. compress uses lossless compression. No EXIF.
 */
X3fStatus x3f_session_export_tiff(X3fSession *session, const char *recipe_json,
                                  const char *out_path,
                                  X3fColorProfile color_profile, bool compress,
                                  bool replace, const X3fCancel *cancel,
                                  char **error);

/*
 * Configurable rendered output. options_json is UTF-8 JSON, for example:
 * {"format":"jpeg","jpegQuality":95,"compress":true,"colorProfile":"srgb",
 *  "resize":{"maxWidth":2048,"maxHeight":2048,"method":"lanczos3"}}
 * format: jpeg (8-bit) or tiff (16-bit); jpegQuality: 1..100; compress:
 * lossless TIFF compression; colorProfile: srgb, adobeRgb or proPhotoRgb.
 * ICC matches the rendered pixels; orientation is baked in. Omit resize
 * or pass null for full size. Otherwise both limits are 1..65535; method:
 * nearest, bilinear, area, bicubic or lanczos3. Downsize only, after edits.
 * Requires full-resolution source pixels even when resizing.
 */
X3fStatus x3f_session_export_rendered(X3fSession *session, const char *recipe_json,
                                      const char *out_path, const char *options_json,
                                      bool replace, const X3fCancel *cancel,
                                      char **error);

/* Check a fresh job before decoding its first source band; makes no files/GPU
 * allocations. Includes remaining_source_bytes (0 for prepared Sigma), exact
 * edited RGB16 dimensions and a conservative estimate of the resized output.
 * Resumed jobs use export_bounded's verified per-phase residual checks instead.
 * Caller provides an existing scratch directory and output parent. */
X3fStatus x3f_session_bounded_preflight(X3fSession *session, const char *recipe_json,
                                        const char *options_json, const char *scratch_dir,
                                        const char *out_path, uint64_t remaining_source_bytes,
                                        const X3fCancel *cancel, char **error);

/* Synchronous on the export worker thread; never retained. Do not reenter
 * the session from the callback. x3f_cancel_set is allowed. total_rows > 0.
 * Rows below total mark the initial/resumed render position or a newly synced
 * band. rows == total marks the start of encoding, including encode-only resume. */
typedef void (*X3fExportProgress)(void *context, uint32_t developed_rows, uint32_t total_rows);

/*
 * Full-resolution disk-backed development and encoding, never replaces out_path.
 * Apple: open_apple_metadata handle + source_spool_path, exactly width*height*12
 * bytes, native-endian finite RGB32F in the same geometry/WB/decoder as declared.
 * Caller must prove full native decode/coverage, bind spool to the immutable job
 * and source revision, and prevent concurrent mutation of inputs/scratch.
 * Sigma: pass NULL spool and a full prepared session matching recipe preparation
 * settings; this does not prepare RAW, switch frames or change SFD modes.
 * scratch_dir is an existing private directory exclusively owned by this job,
 * never another job or user directory. Keep it on interruption; remove only on
 * explicit discard/success. Completed, synced RGB16 bands are verified on resume.
 * Use the same options_json as export_rendered. budget_bytes is an upper bound
 * for active render/codec working buffers, not including Sigma's resident scene,
 * system/driver memory or other sessions. Zero is never unlimited. CANCELLED,
 * RESOURCE and STORAGE are distinct. Do not share a file until success.
 */
X3fStatus x3f_session_export_bounded(X3fSession *session, const char *recipe_json,
                                     const char *source_spool_path, const char *scratch_dir,
                                     const char *out_path, const char *options_json,
                                     uint64_t budget_bytes, const X3fCancel *cancel,
                                     X3fExportProgress progress, void *progress_context,
                                     char **error);

/*
 * Converts the original RAW to DNG with x3f-core, as the desktop batch does:
 * all camera Color Mode profiles with as shot as the default, metadata from
 * x3f-core only (no ExifTool tags). Recipes do not apply. X3I uses the middle
 * exposure.
 * - highlight_recovery false: the engine embeds the flat-field lens
 *   correction from opcodes_dir (the bundled opcodes folder). opcodes_dir
 *   must not be NULL. This is the desktop default. Bodies without a correction file (Quattro, for
 *   example) are converted without it, as on the desktop; a Merrill body
 *   without its file gives a warning.
 * - highlight_recovery true: recovers highlights and embeds no opcodes, as
 *   the desktop does. The desktop offers it for Merrill and Quattro bodies
 *   only. The engine does not know the body, so it does not check this.
 * *warnings_json (can be NULL) gets an owned JSON array of strings.
 */
X3fStatus x3f_session_export_dng(X3fSession *session, const char *out_path,
                                 const char *opcodes_dir,
                                 bool highlight_recovery, bool replace,
                                 const X3fCancel *cancel, char **warnings_json,
                                 char **error);

typedef enum {
    X3F_ORIGINAL_DNG = 0,
    X3F_ORIGINAL_TIFF = 1,
    X3F_EMBEDDED_JPEG = 2,
} X3fOriginalFormat;

/* Blocking, path-only Sigma conversion. No session or edit recipe required.
 * Use on a serial worker. Reads X3F or X3I middle exposure, never merges.
 * TIFF is core's 16-bit sRGB conversion, DNG as above, JPEG is a byte copy
 * of the embedded JPEG (no RAW decode, fails if absent). Lossless compression
 * is available for TIFF/DNG only. Recovery and opcodes are DNG-only; pass
 * NULL for opcodes unless exporting a DNG without recovery. No overwrite.
 * Limits: 32 MP sensor sections, 192 MiB per frame, 1 GiB per X3I, 64 MiB
 * embedded JPEG for extraction. Insufficient device headroom returns RESOURCE for retry.
 * Cancellation before publication leaves no output.
 * The optional warnings_json receives an owned JSON array on success. */
X3fStatus x3f_original_convert(const char *source_path, const char *out_path,
                               X3fOriginalFormat format, bool compress,
                               bool highlight_recovery, const char *opcodes_dir,
                               const X3fCancel *cancel, char **warnings_json,
                               char **error);

/* Configurable original conversion; same cancel, path and no-overwrite rules.
 * options_json: UTF-8 object <= 4096 bytes. {} keeps the standard defaults.
 * TIFF/DNG: compress(bool, false), denoiseIntensity(0..10, 10), denoiseOptions
 * {algorithm:"nlm"|"bm3d",luminance:bool,chroma:bool,strength:0.1..3,
 *  nlm:{lumaPatch,chromaPatch:odd 1..9,lumaSearch,chromaSearch:odd 1..31}}.
 * DNG only: highlightRecovery(bool, false); same bundled-opcodes rules as above.
 * TIFF only: colorProfile("srgb"|"adobeRgb"|"proPhotoRgb"|"none"), cineon(bool),
 * colorMode(null, "as-shot" or named Sigma camera mode). Cineon needs an RGB
 * profile; camera modes need an RGB profile without Cineon. Unsupported named
 * modes fall back to Standard or no mode with a warning. Embedded JPEG takes {}.
 * Unknown keys/invalid modes are rejected. No edit recipe is used. */
X3fStatus x3f_original_convert_options(const char *source_path, const char *out_path,
                                       X3fOriginalFormat format, const char *options_json,
                                       const char *opcodes_dir, const X3fCancel *cancel,
                                       char **warnings_json, char **error);

/* Frees the pixels and sets the frame to zero. NULL and a zero frame are safe. */
void x3f_frame_free(X3fFrame *frame);
/* Frees GPU and RAW memory. Do not use the session after this. NULL is safe. */
void x3f_session_free(X3fSession *session);
void x3f_string_free(char *string);

#ifdef __cplusplus
}
#endif

#endif /* X3FUSE_ENGINE_H */
