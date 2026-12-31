// A headless end-to-end judge of the Mac host (pkg/ui/mac/smoke_mac.m), linked against
// shell_mac.m and metal_mac.m and run by pkg/ui/mac_smoke_tests.blood:
//   smoke_mac --metal-startup (UI_METAL_TEST: compiled library, live reload and staging growth)
//   smoke_mac --headless-render out.png --frames 180
//   smoke_mac --headless-render out.png --large-glyphs (per-glyph ink and bounded cache pressure)
// It drives every blood_ui_* entry the way Window does: the generic input script through
// blood_ui_poll, a registered family and a font file, an uploaded, replaced and released RGBA
// image, a full-screen toggle, a hotkey registered, replaced and dropped (the headless script fires
// the one left once), animated strokes, quads and text runs at 120 Hz through
// blood_ui_present_frame, then blood_ui_close (which writes the PNG). Native glass knobs are set, and
// five external texture slots are bound: uploaded BGRA pixels, an id<MTLTexture>, an IOSurface, a
// CVPixelBuffer, and one cleared again, beside a lit glass quad and a QUAD_FROST overlay over fine
// stripes. It reads the PNG back and exits 0 only when the image, the text, the strokes, each
// external slot's colour, the glass rim and the blur all landed in it. A second host checks text in
// motion: a shifted run moves by whole and by fractional pixels (TextRun.shift, TextRun.loose).
#if !__has_feature(objc_arc)
#error "pkg/ui/mac requires -fobjc-arc"
#endif
#import <Foundation/Foundation.h>
#import <AppKit/NSAccessibility.h>
#import <AppKit/NSAccessibilityElement.h>
#import <AppKit/NSApplication.h>
#import <AppKit/NSCursor.h>
#import <AppKit/NSEvent.h>
#import <AppKit/NSMenu.h>
#import <AppKit/NSMenuItem.h>
#import <AppKit/NSPasteboard.h>
#import <AppKit/NSScrollView.h>
#import <AppKit/NSSecureTextField.h>
#import <AppKit/NSTextInputClient.h>
#import <AppKit/NSTextInputContext.h>
#import <AppKit/NSTextView.h>
#import <AppKit/NSUserInterfaceValidation.h>
#import <AppKit/NSView.h>
#import <AppKit/NSWindow.h>
#import <Carbon/Carbon.h>
#import <objc/message.h>
#import <objc/runtime.h>
#import <CoreGraphics/CoreGraphics.h>
#import <CoreVideo/CoreVideo.h>
#import <ImageIO/ImageIO.h>
#import <IOSurface/IOSurface.h>
#import <Metal/Metal.h>
#import <QuartzCore/QuartzCore.h>
#include <math.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
#include "ui_abi.h"
#ifdef UI_METAL_TEST
#include "shaders_msl.h"
#include "../ui_clips.h"
#endif

static uint64_t smoke_present_basic(
    uint64_t host,
    const QuadInst *quads, uint64_t quad_count,
    const TextRun *runs, uint64_t run_count,
    const uint8_t *text_bytes, uint64_t text_len,
    const StrokeInst *strokes, uint64_t stroke_count,
    const ImageInst *images, uint64_t image_count,
    uint64_t flags, uint64_t sidebar_w_milli
) {
    return blood_ui_present_frame(
        host, quads, quad_count, NULL, 0, NULL, 0,
        runs, run_count, text_bytes, text_len,
        strokes, stroke_count, images, image_count, NULL, 0,
        flags, sidebar_w_milli
    );
}

#define W_PT 480u
#define H_PT 320u

static QuadInst quad(float x, float y, float w, float h, float r, float g, float b) {
    QuadInst q;
    memset(&q, 0, sizeof(q));
    q.rect = (blood_f32x4){ x, y, w, h };
    q.radii = (blood_f16x4){ 8, 8, 8, 8 };
    q.fill = (blood_f16x4){ (_Float16)r, (_Float16)g, (_Float16)b, 1 };
    return q;
}

static TextRun run(float x, float y, float w, float h, uint32_t off, uint32_t len, uint16_t size_pt, uint8_t face) {
    TextRun t;
    memset(&t, 0, sizeof(t));
    t.rect = (blood_f32x4){ x, y, w, h };
    t.byte_off = off;
    t.byte_len = len;
    t.size_milli = (uint16_t)(size_pt * 16u);
    t.face = face;
    t.rgba[0] = 255; t.rgba[1] = 255; t.rgba[2] = 255; t.rgba[3] = 255;
    return t;
}

// A pulse window [s0, s1] sliding along a Bezier wire, and an arc turned by angle.
static StrokeInst wire(float s0, float s1) {
    StrokeInst s;
    memset(&s, 0, sizeof(s));
    s.ctrl = (blood_f32x4){ 24, 300, 200, 230 };
    s.end_w = (blood_f32x4){ 456, 300, 3, 450 };
    s.arc = (blood_f16x4){ (_Float16)s0, (_Float16)s1, 16, 0 };
    s.ink = (blood_f16x4){ 0.8f, 0.5f, 0.05f, 1 };
    s.meta = (blood_u32x4){ 0xFFFFFFFFu, 255, 1, 1 };
    return s;
}

static StrokeInst arc(float a0) {
    StrokeInst s;
    memset(&s, 0, sizeof(s));
    s.ctrl = (blood_f32x4){ 400, 180, a0, a0 + 2.0f };
    s.end_w = (blood_f32x4){ 30, 0, 3, 60 };
    s.arc = (blood_f16x4){ 0, 1, 0, 0 };
    s.ink = (blood_f16x4){ 0.8f, 0.5f, 0.05f, 1 };
    s.meta = (blood_u32x4){ 0xFFFFFFFFu, 255, 1, 2 };
    return s;
}

// A lit glass surface (QUAD_GLASS): a faint fill, a white rim, glow and sheen.
static QuadInst glass(float x, float y, float w, float h) {
    QuadInst q = quad(x, y, w, h, 0.03f, 0.03f, 0.04f);
    q.kind = 2u;
    q.fill = (blood_f16x4){ 0.02f, 0.02f, 0.03f, 0.6f };
    q.border = (blood_f16x4){ 1, 14, 0.08f, 0 };
    q.second_ink = (blood_f16x4){ 0.3f, 0.3f, 0.3f, 0.3f };
    q.shadow = (blood_f16x4){ 0.6f, 0.5f, 0.03f, 0 };
    return q;
}

// An external slot's image box.
static ImageInst ext_tile(uint32_t slot, float x) {
    ImageInst t;
    memset(&t, 0, sizeof(t));
    t.rect = (blood_f32x4){ x, 180, 32, 32 };
    t.uv = (blood_f32x4){ 0, 0, 1, 1 };
    t.tint = (blood_f16x4){ 1, 1, 1, 1 };
    t.image = UI_IMAGE_EXTERNAL | slot;
    return t;
}

// 8x8 BGRA texels of one colour into an IOSurface (or the one under a CVPixelBuffer).
static void fill_surface(IOSurfaceRef surf, uint8_t b, uint8_t g, uint8_t r) {
    IOSurfaceLock(surf, 0, NULL);
    uint8_t *base = IOSurfaceGetBaseAddress(surf);
    size_t row = IOSurfaceGetBytesPerRow(surf);
    for (size_t y = 0; y < 8; y++) for (size_t x = 0; x < 8; x++) {
        uint8_t *c = base + y * row + x * 4;
        c[0] = b; c[1] = g; c[2] = r; c[3] = 255;
    }
    IOSurfaceUnlock(surf, 0, NULL);
}

// Binds four slots by every route (pixels red, a Metal texture green, an IOSurface blue, a
// CVPixelBuffer yellow), binds and clears a fifth, and refuses the bad calls; 1 when all of it went right.
static bool bind_externals(uint64_t host) {
    static uint8_t red[8 * 40];
    for (uint32_t y = 0; y < 8; y++) for (uint32_t x = 0; x < 8; x++) {
        uint8_t *c = red + y * 40 + x * 4;
        c[0] = 0; c[1] = 0; c[2] = 255; c[3] = 255;
    }
    bool ok = blood_ui_upload_external_pixels(host, 1, red, sizeof(red), 8, 8, 40, PixelOrder_Bgra8) == 1;

    id<MTLDevice> dev = MTLCreateSystemDefaultDevice();
    MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm_sRGB width:8 height:8 mipmapped:NO];
    td.usage = MTLTextureUsageShaderRead;
    id<MTLTexture> green = [dev newTextureWithDescriptor:td];
    static uint8_t gpx[8 * 8 * 4];
    for (uint32_t i = 0; i < 64; i++) { gpx[i * 4] = 0; gpx[i * 4 + 1] = 255; gpx[i * 4 + 2] = 0; gpx[i * 4 + 3] = 255; }
    [green replaceRegion:MTLRegionMake2D(0, 0, 8, 8) mipmapLevel:0 withBytes:gpx bytesPerRow:32];
    ok = ok && green && blood_mac_set_external_texture(host, 2, ExternalSource_MetalTexture, (uint64_t)(uintptr_t)(__bridge void *)green, 0) == 1;

    NSDictionary *props = @{
        (id)kIOSurfaceWidth: @8, (id)kIOSurfaceHeight: @8, (id)kIOSurfaceBytesPerElement: @4,
        (id)kIOSurfacePixelFormat: @((uint32_t)kCVPixelFormatType_32BGRA),
    };
    IOSurfaceRef blue = IOSurfaceCreate((__bridge CFDictionaryRef)props);
    if (blue) fill_surface(blue, 255, 0, 0);
    ok = ok && blue && blood_mac_set_external_texture(host, 3, ExternalSource_Surface, (uint64_t)(uintptr_t)blue, 0) == 1;
    if (blue) CFRelease(blue);

    CVPixelBufferRef yellow = NULL;
    NSDictionary *pb_attrs = @{ (id)kCVPixelBufferIOSurfacePropertiesKey: @{} };
    CVPixelBufferCreate(NULL, 8, 8, kCVPixelFormatType_32BGRA, (__bridge CFDictionaryRef)pb_attrs, &yellow);
    IOSurfaceRef ysurf = yellow ? CVPixelBufferGetIOSurface(yellow) : NULL;
    if (ysurf) {
        CFRetain(ysurf);
        fill_surface(ysurf, 0, 255, 255);
    }
    ok = ok && yellow && blood_mac_set_external_texture(host, 4, ExternalSource_PixelBuffer, (uint64_t)(uintptr_t)yellow, 0) == 1;
    if (yellow) CVPixelBufferRelease(yellow);
    // Releasing the CVPixelBuffer right after bind must leave its IOSurface marked in-use so a
    // CVPixelBufferPool cannot recycle it while the slot or an in-flight command buffer samples it.
    ok = ok && ysurf && IOSurfaceIsInUse(ysurf);
    if (ysurf) CFRelease(ysurf);

    // Clearing a bound CVPixelBuffer slot before any frame samples it must release the owner and
    // decrement the IOSurface use-count back to idle.
    CVPixelBufferRef temp_pb = NULL;
    CVPixelBufferCreate(NULL, 8, 8, kCVPixelFormatType_32BGRA, (__bridge CFDictionaryRef)pb_attrs, &temp_pb);
    IOSurfaceRef tsurf = temp_pb ? CVPixelBufferGetIOSurface(temp_pb) : NULL;
    if (tsurf) CFRetain(tsurf);
    ok = ok && temp_pb && blood_mac_set_external_texture(host, 6, ExternalSource_PixelBuffer, (uint64_t)(uintptr_t)temp_pb, 0) == 1;
    if (temp_pb) CVPixelBufferRelease(temp_pb);
    ok = ok && tsurf && IOSurfaceIsInUse(tsurf);
    ok = ok && blood_ui_clear_external_texture(host, 6) == 1;
    ok = ok && tsurf && !IOSurfaceIsInUse(tsurf);
    if (tsurf) CFRelease(tsurf);

    ok = ok && blood_ui_upload_external_pixels(host, 5, red, sizeof(red), 8, 8, 40, PixelOrder_Bgra8) == 1;
    ok = ok && blood_ui_clear_external_texture(host, 5) == 1 && blood_ui_clear_external_texture(host, 5) == 0;

    NSString *not_texture = @"not a texture";
    ok = ok && blood_mac_set_external_texture(host, 6, ExternalSource_MetalTexture, (uint64_t)(uintptr_t)(__bridge void *)not_texture, 0) == 0;
    ok = ok && blood_mac_set_external_texture(host, 0, ExternalSource_MetalTexture, (uint64_t)(uintptr_t)(__bridge void *)green, 0) == 0;
    ok = ok && blood_ui_upload_external_pixels(host, UI_MAX_EXTERNAL + 1, red, sizeof(red), 8, 8, 40, PixelOrder_Rgba8) == 0;
    ok = ok && blood_ui_upload_external_pixels(host, 7, red, 16, 8, 8, 40, PixelOrder_Rgba8) == 0;
    ok = ok && blood_ui_upload_external_pixels(host, 7, red, sizeof(red), 8, 8, 40, 9) == 0;
    // Overflowing row_bytes ((h - 1) * row_bytes wraps 2^64 into <= sizeof(red)) must be rejected.
    uint64_t wrap_stride = (UINT64_MAX / 7u) + 8u;
    ok = ok && blood_ui_upload_external_pixels(host, 7, red, sizeof(red), 8, 8, wrap_stride, PixelOrder_Rgba8) == 0;
    ok = ok && blood_ui_upload_external_pixels(host, 7, red, UINT64_MAX, 8, 8, (1uLL << 28) + 4u, PixelOrder_Rgba8) == 0;
    ok = ok && blood_ui_upload_external_pixels(host, 7, red, sizeof(red), 8, 8, 28, PixelOrder_Rgba8) == 0;
    // Non-4-byte-aligned row_bytes must be rejected even when the buffer is large enough.
    ok = ok && blood_ui_upload_external_pixels(host, 7, red, sizeof(red), 8, 8, 8u * 4u + 1u, PixelOrder_Rgba8) == 0;
    ok = ok && blood_ui_upload_external_pixels(host, 7, red, sizeof(red), 8, 8, 8u * 4u + 2u, PixelOrder_Bgra8) == 0;
    ok = ok && blood_ui_upload_external_pixels(host, 7, red, sizeof(red), 8, 8, 8u * 4u + 3u, PixelOrder_Rgba8) == 0;
    return ok;
}

// Pixel (x, y) of the PNG, as straight 8-bit RGBA in the image's own space.
typedef struct { uint8_t *px; size_t w, h; } Png;

static bool load_png(const char *path, Png *out) {
    CFURLRef url = CFURLCreateFromFileSystemRepresentation(NULL, (const UInt8 *)path, (CFIndex)strlen(path), false);
    CGImageSourceRef src = url ? CGImageSourceCreateWithURL(url, NULL) : NULL;
    CGImageRef img = src ? CGImageSourceCreateImageAtIndex(src, 0, NULL) : NULL;
    bool ok = false;
    if (img) {
        out->w = CGImageGetWidth(img);
        out->h = CGImageGetHeight(img);
        out->px = calloc(out->w * out->h, 4);
        CGColorSpaceRef cs = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
        CGContextRef ctx = out->px ? CGBitmapContextCreate(out->px, out->w, out->h, 8, out->w * 4, cs, (CGBitmapInfo)kCGImageAlphaPremultipliedLast) : NULL;
        if (ctx) {
            CGContextDrawImage(ctx, CGRectMake(0, 0, (CGFloat)out->w, (CGFloat)out->h), img);
            CGContextRelease(ctx);
            ok = true;
        } else {
            free(out->px);
            out->px = NULL;
            out->w = 0;
            out->h = 0;
        }
        CGColorSpaceRelease(cs);
        CGImageRelease(img);
    }
    if (src) CFRelease(src);
    if (url) CFRelease(url);
    return ok;
}

// How many pixels of the point rect (x, y, w, h) at 2x have channel `hi` (0 r, 1 g, 2 b; 3 r and g)
// above 150 and the rest under 90.
static size_t tinted(const Png *p, float x, float y, float w, float h, int hi) {
    size_t n = 0;
    for (size_t py = (size_t)(y * 2); py < (size_t)((y + h) * 2) && py < p->h; py++) {
        for (size_t px = (size_t)(x * 2); px < (size_t)((x + w) * 2) && px < p->w; px++) {
            const uint8_t *c = p->px + (py * p->w + px) * 4;
            bool r = c[0] > 150, g = c[1] > 150, b = c[2] > 150;
            bool r0 = c[0] < 90, g0 = c[1] < 90, b0 = c[2] < 90;
            if ((hi == 0 && r && g0 && b0) || (hi == 1 && g && r0 && b0) || (hi == 2 && b && r0 && g0) || (hi == 3 && r && g && b0)) n++;
        }
    }
    return n;
}

// The spread (max - min) of the red channel along row y from x0 to x1, in points at 2x.
static int spread(const Png *p, float y, float x0, float x1) {
    int lo = 255, hi = 0;
    size_t py = (size_t)(y * 2);
    for (size_t px = (size_t)(x0 * 2); px < (size_t)(x1 * 2) && px < p->w && py < p->h; px++) {
        int v = p->px[(py * p->w + px) * 4];
        if (v < lo) lo = v;
        if (v > hi) hi = v;
    }
    return hi - lo;
}

// How many pixels of the point rect (x, y, w, h) are lit (any channel above 40), at 2x.
static size_t lit(const Png *p, float x, float y, float w, float h) {
    size_t n = 0;
    for (size_t py = (size_t)(y * 2); py < (size_t)((y + h) * 2) && py < p->h; py++) {
        for (size_t px = (size_t)(x * 2); px < (size_t)((x + w) * 2) && px < p->w; px++) {
            const uint8_t *c = p->px + (py * p->w + px) * 4;
            if (c[0] > 40 || c[1] > 40 || c[2] > 40) n++;
        }
    }
    return n;
}

#ifdef UI_METAL_TEST
extern uint64_t ui_metal_test_device_id(UiMetal *);
extern uint64_t ui_metal_test_glyph_uploads(UiMetal *);
extern uint32_t ui_metal_test_large_glyph_count(UiMetal *);
extern uint64_t ui_metal_test_instance_grows(UiMetal *);
extern bool ui_metal_test_used_metallib(UiMetal *);
extern uint32_t ui_metal_test_pipeline_count(UiMetal *);
extern uint64_t ui_metal_test_wrap_builds(UiMetal *);
extern uint64_t ui_metal_test_label_builds(UiMetal *);
extern uint64_t ui_metal_test_label_trunc_builds(UiMetal *);
extern uint32_t ui_metal_test_last_clip_count(UiMetal *);
extern void ui_metal_test_set_cp_fast_path(UiMetal *, bool);
extern uint64_t ui_metal_test_raster_grows(UiMetal *);
extern uint64_t ui_metal_test_cp_ctline_builds(UiMetal *);
extern uint32_t ui_metal_test_last_emitted_glyphs(UiMetal *);
extern void ui_metal_test_set_glyph_budget(UiMetal *, uint32_t min_per_frame, uint64_t budget_ns, bool force);
extern bool ui_metal_test_glyph_budget_short(UiMetal *);
extern uint64_t ui_metal_test_last_atlas_reset_ns(UiMetal *);
extern void ui_metal_test_mark_atlas_overflow(UiMetal *);
extern void ui_metal_test_mark_atlas_other(UiMetal *);
extern void ui_metal_test_schedule_atlas_wake(UiMetal *, uint64_t delay_ns);
extern bool ui_metal_test_atlas_wake_armed(UiMetal *);
extern uint64_t ui_metal_test_atlas_wake_gen(UiMetal *);
extern bool ui_metal_test_sim_onscreen_drop(UiMetal *, bool budget_short, bool overflow);
extern void ui_metal_test_set_drop_retry_base_ns(UiMetal *, uint64_t);
extern void ui_metal_test_mark_icon_atlas_full(UiMetal *);
extern bool ui_metal_test_icon_atlas_full(UiMetal *);
extern void ui_metal_test_mark_async_icon_grow_fail(UiMetal *);
extern void ui_metal_test_queue_ready_icon(UiMetal *, uint64_t key, bool urgent);
extern bool ui_metal_test_promote_ready_icon(UiMetal *, uint64_t key);
extern uint8_t ui_metal_test_drop_retry_shift(UiMetal *);
extern bool ui_metal_test_immediate_wake_needed(UiMetal *);
extern void ui_metal_test_set_frame_wait_ns(UiMetal *, uint64_t);
extern bool ui_metal_test_has_async_icon_grow_fail(UiMetal *);
extern bool ui_metal_test_take_inflight(UiMetal *);
extern void ui_metal_test_release_inflight(UiMetal *);
extern void ui_metal_test_reset_icon_atlas_idle(UiMetal *);
extern bool ui_metal_test_budget_active_for_live(UiMetal *);
extern void ui_metal_test_set_offscreen_size(UiMetal *, uint32_t pw, uint32_t ph);
extern bool ui_metal_test_atlas_state(UiMetal *, uint32_t *out_usage, uint32_t *out_storage, bool *out_needs_clear, uint64_t *out_nonzero);
extern uint64_t ui_metal_test_atlas_clear_passes(UiMetal *);
extern uint64_t ui_metal_test_mat_lib_loads(UiMetal *);
extern uint64_t ui_mac_a11y_test_layout_notifications(UiMacA11y *);
extern uint64_t ui_mac_a11y_test_selected_rows_notifications(UiMacA11y *);
extern bool ui_metal_test_embedded_metallib(const uint8_t **out_data, size_t *out_len);
extern bool ui_metal_test_cached_wrap_probe(UiMetal *, double *out_trunc_w);
extern uint32_t ui_metal_test_size_milli(float size_pt);
extern bool ui_metal_test_mono_postscript_name(UiMetal *m, float size_pt, char *out, size_t out_cap);
extern bool ui_metal_test_tabular_colon(UiMetal *m, float size_pt, float *colon_center, float *zero_center);
extern uint32_t ui_metal_test_overlay_state(UiMetal *m);
extern void ui_metal_test_reject_effects(UiMetal *m, bool reject);

static void signal_reload(void *ctx) {
    dispatch_semaphore_signal((__bridge dispatch_semaphore_t)ctx);
}

// One solid patch and a dark horizontal ramp. Constant columns of the ramp
// need dither, while a constant background must have exactly one colour.
static bool verify_shader_startup(void) {
    UiMetal *m = ui_metal_create(NULL, 64, 32, 1, true);
    if (!m) return false;
    QuadInst q[] = {quad(0, 0, 32, 32, 0.01, 0.01, 0.01), quad(32, 0, 32, 32, 0.01, 0.01, 0.01)};
    q[1].kind = 5;
    q[1].second_ink = (blood_f16x4){0.05, 0.05, 0.05, 1};
    uint8_t before[32][64][4] = {0}, after[32][64][4] = {0};
    bool ok = ui_metal_test_device_id(m) == MTLCreateSystemDefaultDevice().registryID &&
        ui_metal_test_used_metallib(m) && ui_metal_test_instance_grows(m) == 0 &&
        ui_metal_render(m, q, 2, NULL, 0, NULL, 0, NULL, 0, NULL, 0, false, 0) > 0 &&
        ui_metal_read_pixels(m, &before[0][0][0], sizeof(before)) == sizeof(before) &&
        ui_metal_test_pipeline_count(m) == 1;
    int lo = 255, hi = 0;
    for (int y = 4; y < 28; y++) {
        for (int x = 4; x < 28; x++) ok = ok && before[y][x][0] == before[16][16][0];
        // Column x=43 sits at a fractional sRGB code (x=42 sits at exact integer 42.0).
        int b = before[y][43][0];
        if (b < lo) lo = b;
        if (b > hi) hi = b;
    }
    // Every column of the dark ramp stays within 1-2 sRGB LSBs (no 12.92x linear amplification).
    int max_span = 0;
    for (int x = 36; x <= 58; x++) {
        int clo = 255, chi = 0;
        for (int y = 4; y < 28; y++) {
            int b = before[y][x][0];
            if (b < clo) clo = b;
            if (b > chi) chi = b;
        }
        if (chi - clo > max_span) max_span = chi - clo;
    }
    ok = ok && before[16][16][0] > 12 && hi > lo && max_span <= 2 && before[16][58][0] > hi;

    // A valid MSL library missing an unused stage must not replace the working set.
    char diag[512];
    NSString *bad = [NSString stringWithFormat:@"#define fs_blur missing_blur\n%s", ui_shaders_msl];
    ok = ok && !ui_metal_reload_shaders_from_source(m, bad.UTF8String, strlen(bad.UTF8String), diag, sizeof(diag)) &&
        strstr(diag, "entrypoint") && ui_metal_test_pipeline_count(m) == 1;

    // Replaying the last submission with the source-compiled shader must match
    // the embedded library. Then an actual edit must change the replay.
    ok = ok && ui_metal_reload_shaders_from_source(m, ui_shaders_msl, sizeof(ui_shaders_msl) - 1, diag, sizeof(diag)) &&
        ui_metal_test_pipeline_count(m) == 9 &&
        ui_metal_read_pixels(m, &after[0][0][0], sizeof(after)) == sizeof(after) &&
        memcmp(before, after, sizeof(before)) == 0;
    NSString *green = [NSString stringWithFormat:@"#define quad_fs old_quad_fs\n%s\n#undef quad_fs\n"
        "fragment QuadFOut quad_fs(QuadVOut in [[stage_in]]) { return quad_over(float4(0, 1, 0, 1)); }\n",
        ui_shaders_msl];
    __attribute__((objc_precise_lifetime)) dispatch_semaphore_t ready = dispatch_semaphore_create(0);
    ui_metal_set_shader_ready_cb(m, signal_reload, (__bridge void *)ready);
    ok = ok && ui_metal_reload_shaders_async(m, (const uint8_t *)green.UTF8String, strlen(green.UTF8String)) &&
        dispatch_semaphore_wait(ready, dispatch_time(DISPATCH_TIME_NOW, 30 * NSEC_PER_SEC)) == 0 &&
        ((ui_metal_shader_reload_status(m, NULL, 0) >> 32) & 15u) == 2 &&
        ui_metal_read_pixels(m, &after[0][0][0], sizeof(after)) == sizeof(after) &&
        after[16][16][1] == 255 && after[16][16][0] == 0;
    ui_metal_set_shader_ready_cb(m, NULL, NULL);
    ui_metal_destroy(m);
    return ok;
}

// Verify pixel-level shader fixes (#3 AA width, #13 frosted clip/radii, #14 dither,
// #20 single-mask bordered quad AA, #28 quadratic Bezier arc-length parameterization).
static bool verify_shader_fixes(void) {
    UiMetal *m = ui_metal_create(NULL, 128, 64, 1, true);
    if (!m) return false;
    uint8_t px[64][128][4] = {0};
    bool ok = true;

    // 1. #3 (1 px SDF AA) + #20 (single-mask bordered quad & gradient rim, zero fill bleed).
    {
        ClipRect cr = { .rect = { 10, 10, 40, 40 }, .radii = { 10, 10, 10, 10 } };
        QuadInst qs[4];
        memset(qs, 0, sizeof(qs));
        // Sharp white quad inside rounded clip: straight edge (10, 30) must be alpha 255 (not 213).
        qs[0] = quad(10, 10, 40, 40, 1, 1, 1);
        qs[0].radii = (blood_f16x4){ 0, 0, 0, 0 };
        qs[0].flags = 32u | (0u << 16u);
        // Rounded red-filled quad with 2px opaque blue border at (60, 10):
        // straight edge (60, 30) alpha 255; outer AA fringe (62, 13) has R == 0 (no red bleed).
        qs[1] = quad(60, 10, 40, 40, 1, 0, 0);
        qs[1].radii = (blood_f16x4){ 10, 10, 10, 10 };
        qs[1].border = (blood_f16x4){ 2, 0, 0, 0 };
        qs[1].second_ink = (blood_f16x4){ 0, 0, 1, 1 };
        // Rounded 1px opaque white border at (10, 52) height 10: straight edge peaks at alpha 255.
        qs[2] = quad(10, 52, 20, 10, 0, 0, 0);
        qs[2].fill = (blood_f16x4){ 0, 0, 0, 0 };
        qs[2].radii = (blood_f16x4){ 3, 3, 3, 3 };
        qs[2].border = (blood_f16x4){ 1, 0, 0, 0 };
        qs[2].second_ink = (blood_f16x4){ 1, 1, 1, 1 };
        // Gradient quad (kind 5) with pure red fill + opaque white 2px rim at (60, 10) -> check in next pass.
        ok = ok && ui_metal_render_frame(m, qs, 3, NULL, 0, NULL, 0, NULL, 0, NULL, 0, NULL, 0, NULL, 0, &cr, 1, 0, UI_METAL_FRAME_OFFSCREEN) > 0
                && ui_metal_read_pixels(m, &px[0][0][0], sizeof(px)) == sizeof(px);
        // BGRA byte order: [0]=B, [1]=G, [2]=R, [3]=A.
        bool aa_edge = px[30][10][3] == 255;
        bool aa_hair = px[52][20][3] == 255;
        bool b_edge = px[30][60][3] == 255 && px[30][60][2] == 0 && px[30][60][0] == 255;
        // (62.5, 13.5) is d = hypot(7.5, 6.5) - 10 = -0.0753 -> fill_cov = 0.5753 -> alpha ~147, R == 0.
        bool b_fringe = px[13][62][2] == 0 && px[13][62][0] > 180 && px[13][62][3] >= 140 && px[13][62][3] <= 155;
        if (!(aa_edge && aa_hair && b_edge && b_fringe)) {
            printf("shader_fixes aa/border fail: edge_a=%u hair_a=%u b_edge=(%u,%u,%u,%u) b_fringe=(%u,%u,%u,%u)\n",
                px[30][10][3], px[52][20][3],
                px[30][60][2], px[30][60][1], px[30][60][0], px[30][60][3],
                px[13][62][2], px[13][62][1], px[13][62][0], px[13][62][3]);
            ok = false;
        }
        // Kind 5 gradient (red -> red) with opaque white 2px rim: fringe must be neutral white.
        qs[3] = quad(10, 10, 40, 40, 1, 0, 0);
        qs[3].kind = 5;
        qs[3].radii = (blood_f16x4){ 10, 10, 10, 10 };
        qs[3].border = (blood_f16x4){ 2, 0, 0, 0 };
        qs[3].second_ink = (blood_f16x4){ 1, 0, 0, 1 };
        qs[3].shadow = (blood_f16x4){ 0, 1, 0, 0 };
        ok = ok && ui_metal_render_frame(m, &qs[3], 1, NULL, 0, NULL, 0, NULL, 0, NULL, 0, NULL, 0, NULL, 0, NULL, 0, 0, UI_METAL_FRAME_OFFSCREEN) > 0
                && ui_metal_read_pixels(m, &px[0][0][0], sizeof(px)) == sizeof(px);
        bool g_fringe = px[13][12][2] == px[13][12][0] && px[13][12][1] == px[13][12][0]
                     && px[13][12][3] >= 140 && px[13][12][3] <= 155;
        if (!g_fringe) {
            printf("shader_fixes grad_rim fail: (%u,%u,%u,%u)\n",
                px[13][12][2], px[13][12][1], px[13][12][0], px[13][12][3]);
            ok = false;
        }
    }

    // 2. #13 (frosted backdrop obeys inline AABB clip, rounded ClipRect, and asymmetric radii).
    {
        QuadInst qs[24];
        uint32_t qn = 0;
        QuadInst bg = quad(0, 0, 128, 64, 0, 0, 0);
        bg.radii = (blood_f16x4){ 0, 0, 0, 0 };
        qs[qn++] = bg;
        for (float sx = 0; sx < 128 && qn < 20; sx += 8) {
            QuadInst st = quad(sx, 0, 4, 64, 1, 1, 1);
            st.radii = (blood_f16x4){ 0, 0, 0, 0 };
            qs[qn++] = st;
        }
        // Frosted overlay (16, 8, 96, 48), asymmetric radii [20, 0, 20, 0] (TL/BR rounded, TR/BL sharp),
        // clipped inline to x in [16, 80).
        QuadInst fr = quad(16, 8, 96, 48, 0, 0, 0);
        fr.fill = (blood_f16x4){ 0, 0, 0, 0 };
        fr.radii = (blood_f16x4){ (_Float16)20, 0, (_Float16)20, 0 };
        fr.clip = (blood_f32x4){ 16, 8, 64, 48 };
        fr.flags = 4u | 16u;
        fr.border = (blood_f16x4){ 0, 0, 0, 1 };
        qs[qn++] = fr;
        ok = ok && ui_metal_render_frame(m, qs, qn, NULL, 0, NULL, 0, NULL, 0, NULL, 0, NULL, 0, NULL, 0, NULL, 0, 0, UI_METAL_FRAME_OFFSCREEN) > 0
                && ui_metal_read_pixels(m, &px[0][0][0], sizeof(px)) == sizeof(px);
        int in_lo = 255, in_hi = 0, out_lo = 255, out_hi = 0;
        for (int x = 32; x < 64; x++) {
            int v = px[32][x][0];
            if (v < in_lo) in_lo = v;
            if (v > in_hi) in_hi = v;
        }
        for (int x = 88; x < 108; x++) {
            int v = px[32][x][0];
            if (v < out_lo) out_lo = v;
            if (v > out_hi) out_hi = v;
        }
        // Outside rounded TL corner (20, 10) sits on black stripe -> stays 0; inside sharp BL (20, 52) -> blurred > 100.
        bool f_ok = (in_hi - in_lo) < 80 && (out_hi - out_lo) > 220 && px[10][20][0] == 0 && px[52][20][0] > 100;
        if (!f_ok) {
            printf("shader_fixes frost fail: in=[%d,%d] out=[%d,%d] tl=%u bl=%u\n",
                in_lo, in_hi, out_lo, out_hi, px[10][20][0], px[52][20][0]);
            ok = false;
        }
        // Indexed rounded ClipRect (TR r=24) clips a sharp frosted overlay corner at (108, 10) (black stripe).
        ClipRect fcr = { .rect = { 16, 8, 96, 48 }, .radii = { 0, 24, 0, 0 } };
        qs[qn - 1].radii = (blood_f16x4){ 0, 0, 0, 0 };
        qs[qn - 1].clip = (blood_f32x4){ 0, 0, 0, 0 };
        qs[qn - 1].flags = 4u | 16u | 32u | (0u << 16u);
        ok = ok && ui_metal_render_frame(m, qs, qn, NULL, 0, NULL, 0, NULL, 0, NULL, 0, NULL, 0, NULL, 0, &fcr, 1, 0, UI_METAL_FRAME_OFFSCREEN) > 0
                && ui_metal_read_pixels(m, &px[0][0][0], sizeof(px)) == sizeof(px);
        if (!(px[10][108][0] == 0 && px[52][108][0] > 100)) {
            printf("shader_fixes frost rclip fail: tr=%u br=%u\n", px[10][108][0], px[52][108][0]);
            ok = false;
        }
    }

    // 3. #14 (zero dither on constant-color dark triangle and unfeathered dark stroke) + #28 (Bezier arc length).
    {
        TriInst tri;
        memset(&tri, 0, sizeof(tri));
        tri.a = (blood_f32x2){ 0, 0 }; tri.b = (blood_f32x2){ 40, 0 }; tri.c = (blood_f32x2){ 0, 40 };
        blood_f16x4 dark = (blood_f16x4){ (_Float16)0.005f, (_Float16)0.005f, (_Float16)0.005f, 1 };
        tri.ink_a = dark; tri.ink_b = dark; tri.ink_c = dark;
        tri.meta = (blood_u32x4){ 0xFFFFFFFFu, 0, 0, 0 };

        StrokeInst st[2];
        memset(st, 0, sizeof(st));
        // Unfeathered dark straight stroke.
        st[0].ctrl = (blood_f32x4){ 50, 12, 85, 12 };
        st[0].end_w = (blood_f32x4){ 120, 12, 4, 70 };
        st[0].arc = (blood_f16x4){ 0, 1, 0, 0 };
        st[0].ink = dark;
        st[0].meta = (blood_u32x4){ 0xFFFFFFFFu, 255, 0, 0 };
        // Asymmetric quadratic Bezier p0=(10,50), p1=(15,50), p2=(110,50): B(0.5)=37.5, arc s=0.5 is x=60.
        st[1].ctrl = (blood_f32x4){ 10, 50, 15, 50 };
        st[1].end_w = (blood_f32x4){ 110, 50, 3, 100 };
        st[1].arc = (blood_f16x4){ 0, (_Float16)0.5f, 0, 0 };
        st[1].ink = (blood_f16x4){ 1, 1, 1, 1 };
        st[1].meta = (blood_u32x4){ 0xFFFFFFFFu, 255, 1, 1 };

        ok = ok && ui_metal_render_frame(m, NULL, 0, &tri, 1, NULL, 0, NULL, 0, NULL, 0, st, 2, NULL, 0, NULL, 0, 0, UI_METAL_FRAME_OFFSCREEN) > 0
                && ui_metal_read_pixels(m, &px[0][0][0], sizeof(px)) == sizeof(px);
        bool tri_flat = px[5][5][0] > 0;
        for (int y = 4; y < 14; y++) for (int x = 4; x < 14; x++) if (px[y][x][0] != px[5][5][0]) tri_flat = false;
        bool st_flat = px[12][60][0] > 0;
        for (int x = 54; x < 116; x++) if (px[12][x][0] != px[12][60][0]) st_flat = false;
        bool bez_ok = px[50][50][0] > 200 && px[50][66][0] == 0;
        if (!(tri_flat && st_flat && bez_ok)) {
            printf("shader_fixes flat/bez fail: tri_flat=%d(v=%u) st_flat=%d(v=%u) bez50=%u bez66=%u\n",
                tri_flat, px[5][5][0], st_flat, px[12][60][0], px[50][50][0], px[50][66][0]);
            ok = false;
        }
    }

    ui_metal_destroy(m);
    return ok;
}

// The same text bytes can be lent at a new address, overwritten in place,
// truncated to a new width or drawn with a different binding of the same face.
static bool label_pixels(UiMetal *m, const TextRun *t, const uint8_t *text, uint8_t *pixels, size_t bytes) {
    return ui_metal_render(m, NULL, 0, t, 1, text, t->byte_len, NULL, 0, NULL, 0, false, 0) > 0 &&
           ui_metal_read_pixels(m, pixels, bytes) == bytes;
}

typedef struct FontRaceArg {
    UiMetal *m;
    uint32_t kind;
    bool ok;
} FontRaceArg;

static void *font_race_worker(void *raw) {
    FontRaceArg *arg = (FontRaceArg *)raw;
    const uint8_t sample[] = "WWWiii Café 0123", mono[] = "Menlo", next[] = "Avenir Next";
    const uint64_t stops[5] = { 0, 3, 6, 12, sizeof(sample) - 1 };
    bool ok = true;
    @autoreleasepool {
        for (uint32_t it = 0; it < 320 && ok; it++) {
            float pt = 9.0f + (float)(it % 300) * 0.125f;
            uint32_t face = (it & 1u) ? 16u : 0u;
            if (arg->kind == 0) {
                const uint8_t *spec = (it & 1u) ? mono : next;
                uint64_t slen = (it & 1u) ? (sizeof(mono) - 1) : (sizeof(next) - 1);
                ok = ui_metal_register_face(arg->m, 16, spec, slen, it & 3u);
            } else if (arg->kind == 1) {
                float w = ui_metal_measure_text(arg->m, sample, sizeof(sample) - 1, pt, face, NULL, 0);
                ok = isfinite(w) && w > 4.0f;
            } else if (arg->kind == 2) {
                float fm[4] = { 0 };
                ok = ui_metal_font_metrics(arg->m, pt, face, fm) &&
                     isfinite(fm[0]) && fm[0] > 0.0f && isfinite(fm[1]) && fm[1] > 0.0f;
            } else if (arg->kind == 3) {
                float xs[5] = { 0 };
                ok = ui_metal_field_offsets(arg->m, sample, sizeof(sample) - 1, pt, face, stops, 5, xs, 5) == 5 &&
                     isfinite(xs[4]) && xs[4] > xs[0];
            } else {
                WrappedSpan lines[4] = { 0 };
                float widest = 0.0f;
                uint64_t n = ui_metal_wrap_text(arg->m, sample, sizeof(sample) - 1, pt, face, pt * 5.0f, 0, lines, 4, &widest, 1);
                ok = n >= 2 && n <= 4 && lines[0].byte_lo == 0 && lines[n - 1].byte_hi == sizeof(sample) - 1 &&
                     widest > 0.0f && widest <= pt * 5.0f;
            }
        }
    }
    arg->ok = ok;
    return NULL;
}

static bool verify_metal_trace(void) {
    const char *prev_env = getenv("BLOOD_UI_METAL_TRACE");
    char saved_env[64] = { 0 };
    bool had_env = prev_env != NULL;
    if (had_env) snprintf(saved_env, sizeof(saved_env), "%s", prev_env);

    static const char text[] = "SECRET_PIIOVERLAY_PII";
    TextRun runs[2] = {
        run(4, 4, 152, 18, 0, 10, 10, 0),
        run(4, 24, 152, 18, 10, 11, 10, 0),
    };
    runs[1].align = 0x80u;
    uint8_t mid[120], big[220];
    memset(mid, 'a', sizeof(mid));
    memset(big, 'b', sizeof(big));
    uint8_t px_off[160 * 48 * 4] = { 0 }, px_on[160 * 48 * 4] = { 0 };
    char log_off[4096] = { 0 }, log_on[4096] = { 0 };
    bool ok = true;

    for (int mode = 0; mode < 2 && ok; mode++) {
        FILE *cap = tmpfile();
        if (!cap) { ok = false; break; }
        fflush(stderr);
        int saved_fd = dup(STDERR_FILENO);
        if (saved_fd < 0 || dup2(fileno(cap), STDERR_FILENO) < 0) {
            if (saved_fd >= 0) close(saved_fd);
            fclose(cap);
            ok = false;
            break;
        }
        if (mode == 0) {
            unsetenv("BLOOD_UI_METAL_TRACE");
            UiMetal *m = ui_metal_create(NULL, 160, 48, 1.0f, true);
            ok = m && !ui_metal_trace_enabled(m);
            for (int f = 0; f < 2 && ok; f++) {
                ui_metal_render(m, NULL, 0, runs, 2, (const uint8_t *)text, sizeof(text) - 1, NULL, 0, NULL, 0, false, 0);
                ok = ui_metal_dropped_frames(m) == 0;
            }
            if (ok) ok = ui_metal_read_pixels(m, px_off, sizeof(px_off)) == sizeof(px_off);
            ui_metal_destroy(m);
            setenv("BLOOD_UI_METAL_TRACE", "0", 1);
            UiMetal *mz = ui_metal_create(NULL, 64, 32, 1.0f, true);
            ok = ok && mz && !ui_metal_trace_enabled(mz);
            ui_metal_destroy(mz);
        } else {
            setenv("BLOOD_UI_METAL_TRACE", "2", 1);
            UiMetal *m = ui_metal_create(NULL, 160, 48, 1.0f, true);
            ok = m && ui_metal_trace_enabled(m);
            if (ok) {
                float w = 0.0f;
                const uint8_t s[] = "abc", fam[] = "Menlo";
                ok = !ui_metal_measure_text_cached(m, s, 3, 12.0f, 0, &w);
                (void)ui_metal_measure_text(m, s, 3, 12.0f, 0, NULL, 0);
                ok = ok && ui_metal_measure_text_cached(m, s, 3, 12.0f, 0, &w);
                (void)ui_metal_measure_text(m, s, 3, 12.0f, 0, NULL, 0);
                (void)ui_metal_measure_text_cached(m, mid, sizeof(mid), 12.0f, 0, &w);
                (void)ui_metal_measure_text(m, mid, sizeof(mid), 12.0f, 0, NULL, 0);
                (void)ui_metal_measure_text(m, big, sizeof(big), 12.0f, 0, NULL, 0);
                (void)ui_metal_measure_text(m, s, 3, 12.0f, 0, fam, sizeof(fam) - 1);
                ui_metal_render(m, NULL, 0, runs, 2, (const uint8_t *)text, sizeof(text) - 1, NULL, 0, NULL, 0, false, 0);
                ui_metal_trace_sync_tx(m, 1u | 16u, true, 12000uLL);
                ui_metal_render(m, NULL, 0, runs, 2, (const uint8_t *)text, sizeof(text) - 1, NULL, 0, NULL, 0, false, 0);
                ok = ok && ui_metal_dropped_frames(m) == 0 &&
                     ui_metal_read_pixels(m, px_on, sizeof(px_on)) == sizeof(px_on);
            }
            ui_metal_destroy(m);
        }
        fflush(stderr);
        dup2(saved_fd, STDERR_FILENO);
        close(saved_fd);
        rewind(cap);
        char *dst = mode == 0 ? log_off : log_on;
        size_t got = fread(dst, 1, 4095, cap);
        dst[got] = '\0';
        fclose(cap);
    }

    if (had_env) setenv("BLOOD_UI_METAL_TRACE", saved_env, 1);
    else unsetenv("BLOOD_UI_METAL_TRACE");

    ok = ok && memcmp(px_off, px_on, sizeof(px_off)) == 0 &&
         strstr(log_off, "ui metal trace:") == NULL &&
         strstr(log_on, "ui metal trace:") != NULL &&
         strstr(log_on, "offscreen=1 n=2 drops=0 ") != NULL &&
         strstr(log_on, "present_us=") != NULL &&
         strstr(log_on, "permit_us=") != NULL &&
         strstr(log_on, "upload_us=") != NULL &&
         strstr(log_on, "icon_us=") != NULL &&
         strstr(log_on, "glyph_us=") != NULL &&
         strstr(log_on, "drawable_us=") != NULL &&
         strstr(log_on, "encode_commit_us=") != NULL &&
         strstr(log_on, "offscreen_us=") != NULL &&
         strstr(log_on, "base_cand=2 overlay_cand=2 base_runs=2 overlay_runs=2 ") != NULL &&
         strstr(log_on, "emitted_glyphs=0 ") == NULL &&
         strstr(log_on, "line_builds=2 wrap_builds=0 ") != NULL &&
         strstr(log_on, "sync_tx=1 sync_flush=1 sync_reasons=1/0/0/0/1 sync_tx_us=12/12/12/12 ") != NULL &&
         strstr(log_on, "width_hit=2 width_miss=1 width_bypass_len_97_192=1 width_bypass_len_193_plus=1 width_bypass_family=1") != NULL &&
         strstr(log_on, "SECRET_PII") == NULL &&
         strstr(log_on, "OVERLAY_PII") == NULL &&
         strstr(log_on, "Menlo") == NULL;
    if (ok) {
        char log_cap[4096] = { 0 };
        FILE *cap = tmpfile();
        if (!cap) return false;
        fflush(stderr);
        int saved_fd = dup(STDERR_FILENO);
        if (saved_fd < 0 || dup2(fileno(cap), STDERR_FILENO) < 0) {
            if (saved_fd >= 0) close(saved_fd);
            fclose(cap);
            return false;
        }
        setenv("BLOOD_UI_METAL_TRACE", "256", 1);
        UiMetal *m = ui_metal_create(NULL, 32, 32, 1.0f, true);
        if (m) {
            for (uint32_t f = 0; f < 256u; f++) {
                bool last = (f == 255u);
                ui_metal_render(m, NULL, 0, NULL, 0, NULL, 0, NULL, 0, NULL, 0, last, 0);
                if (last) ui_metal_trace_sync_tx(m, 8u, true, 5000uLL);
            }
            ui_metal_destroy(m);
        }
        fflush(stderr);
        dup2(saved_fd, STDERR_FILENO);
        close(saved_fd);
        rewind(cap);
        size_t got = fread(log_cap, 1, sizeof(log_cap) - 1, cap);
        log_cap[got] = '\0';
        fclose(cap);
        if (had_env) setenv("BLOOD_UI_METAL_TRACE", saved_env, 1);
        else unsetenv("BLOOD_UI_METAL_TRACE");
        ok = strstr(log_cap, "offscreen=1 n=256 drops=0 ") != NULL &&
             strstr(log_cap, "sync_tx=1 sync_flush=1 sync_reasons=0/0/0/1/0 ") != NULL &&
             strstr(log_cap, "n=0 drops=0 ") == NULL;
    }
    return ok;
}

static bool icon_ink_span(UiMetal *m, uint32_t fb_w, uint32_t fb_h, float slot_w, float slot_h, uint32_t *out_w, uint32_t *out_h) {
    const uint8_t name[] = "star.fill";
    IconRun ir = {
        .rect = { 0.0f, 0.0f, slot_w, slot_h },
        .clip = { 0.0f, 0.0f, slot_w, slot_h },
        .byte_off = 0u,
        .byte_len = (uint32_t)(sizeof(name) - 1u),
        .size_milli = 256u, // 16 pt
        .kind = UI_ICON_SYMBOL,
        .weight = 0u,
        .rgba = { 255u, 255u, 255u, 255u },
    };
    size_t bytes = (size_t)fb_w * (size_t)fb_h * 4u;
    uint8_t *px = (uint8_t *)calloc(1u, bytes);
    if (!px) return false;
    bool ok = ui_metal_render_frame(m, NULL, 0, NULL, 0, &ir, 1, NULL, 0, name, sizeof(name) - 1u, NULL, 0, NULL, 0, NULL, 0, 0.0f, UI_METAL_FRAME_OFFSCREEN) > 0 &&
              ui_metal_read_pixels(m, px, bytes) == bytes;
    uint32_t min_x = fb_w, max_x = 0, min_y = fb_h, max_y = 0;
    if (ok) {
        for (uint32_t y = 0; y < fb_h; y++) {
            for (uint32_t x = 0; x < fb_w; x++) {
                const uint8_t *p = px + ((size_t)y * fb_w + x) * 4u;
                if (p[0] > 32u || p[1] > 32u || p[2] > 32u || p[3] > 32u) {
                    if (x < min_x) min_x = x;
                    if (x > max_x) max_x = x;
                    if (y < min_y) min_y = y;
                    if (y > max_y) max_y = y;
                }
            }
        }
    }
    free(px);
    if (!ok || max_x < min_x || max_y < min_y) return false;
    *out_w = max_x - min_x + 1u;
    *out_h = max_y - min_y + 1u;
    return true;
}

static bool verify_clamped_symbol_scale(void) {
    // At 2x scale, 32x32 pt is 64x64 px (unclamped), while 128x128 pt (256x256 px) and
    // 128x64 pt (256x128 px) clamp to 128 px in the atlas; a 16 pt SF Symbol must keep its
    // rendered pixel size and aspect ratio instead of stretching with the clamped ratio.
    UiMetal *m = ui_metal_create(NULL, 128, 128, 2.0f, true);
    if (!m) return false;
    uint32_t w0 = 0, h0 = 0, w1 = 0, h1 = 0, w2 = 0, h2 = 0;
    bool ok = icon_ink_span(m, 256, 256, 32.0f, 32.0f, &w0, &h0) &&
              icon_ink_span(m, 256, 256, 128.0f, 128.0f, &w1, &h1) &&
              icon_ink_span(m, 256, 256, 128.0f, 64.0f, &w2, &h2);
    ui_metal_destroy(m);
    if (!ok) return false;
    int dw1 = (int)w1 - (int)w0, dh1 = (int)h1 - (int)h0;
    int dw2 = (int)w2 - (int)w0, dh2 = (int)h2 - (int)h0;
    return w0 >= 16u && h0 >= 16u &&
           dw1 >= -8 && dw1 <= 8 && dh1 >= -8 && dh1 <= 8 &&
           dw2 >= -8 && dw2 <= 8 && dh2 >= -8 && dh2 <= 8;
}

static bool verify_icon_clip_zero(void) {
    UiMetal *m = ui_metal_create(NULL, 64, 32, 1.0f, true);
    if (!m) return false;
    const uint8_t name[] = "star.fill";
    ClipRect clips[2] = {
        { .rect = { 0.0f, 0.0f, 0.0f, 0.0f }, .radii = { 0.0f, 0.0f, 0.0f, 0.0f } },
        { .rect = { 32.0f, 0.0f, 0.0f, 0.0f }, .radii = { 0.0f, 0.0f, 0.0f, 0.0f } },
    };
    IconRun icons[2] = { 0 };
    for (uint32_t i = 0; i < 2u; i++) {
        icons[i].rect = (blood_f32x4){ (float)(i * 32u), 0.0f, 32.0f, 32.0f };
        memcpy(&icons[i].clip, &i, sizeof(i));
        icons[i].byte_off = 0u;
        icons[i].byte_len = (uint32_t)(sizeof(name) - 1u);
        icons[i].size_milli = 256u;
        icons[i].kind = UI_ICON_SYMBOL | UI_ICON_CLIP_INDEX;
        icons[i].rgba[0] = 255u; icons[i].rgba[1] = 255u; icons[i].rgba[2] = 255u; icons[i].rgba[3] = 255u;
    }
    uint8_t px[64u * 32u * 4u] = { 0 };
    bool ok = ui_metal_render_frame(m, NULL, 0, NULL, 0, icons, 2, NULL, 0, name, sizeof(name) - 1u, NULL, 0, NULL, 0, clips, 2, 0.0f, UI_METAL_FRAME_OFFSCREEN) > 0 &&
              ui_metal_read_pixels(m, px, sizeof(px)) == sizeof(px);
    uint32_t left_lit = 0u, right_lit = 0u;
    for (uint32_t y = 0; y < 32u; y++) {
        for (uint32_t x = 0; x < 64u; x++) {
            const uint8_t *p = px + ((size_t)y * 64u + x) * 4u;
            if (p[0] > 32u || p[1] > 32u || p[2] > 32u || p[3] > 32u) {
                if (x < 32u) left_lit++; else right_lit++;
            }
        }
    }
    ui_metal_destroy(m);
    return ok && left_lit > 0u && right_lit == 0u;
}

static bool verify_font_concurrency(void) {
    UiMetal *m = ui_metal_create(NULL, 64, 32, 1, true);
    if (!m) return false;
    const uint8_t mono[] = "Menlo";
    if (!ui_metal_register_face(m, 16, mono, sizeof(mono) - 1, 0)) {
        ui_metal_destroy(m);
        return false;
    }
    pthread_t th[5];
    FontRaceArg args[5];
    for (uint32_t i = 0; i < 5; i++) {
        args[i] = (FontRaceArg){ .m = m, .kind = i, .ok = false };
        if (pthread_create(&th[i], NULL, font_race_worker, &args[i]) != 0) {
            for (uint32_t j = 0; j < i; j++) pthread_join(th[j], NULL);
            ui_metal_destroy(m);
            return false;
        }
    }
    bool ok = true;
    for (uint32_t i = 0; i < 5; i++) {
        pthread_join(th[i], NULL);
        ok = ok && args[i].ok;
    }
    ui_metal_destroy(m);
    return ok;
}

static bool verify_label_changes(void) {
    UiMetal *m = ui_metal_create(NULL, 240, 48, 1, true);
    if (!m) return false;
    const uint8_t original[] = "WWWiii Café", mono[] = "Menlo", next[] = "Avenir Next";
    uint8_t buffer[sizeof(original)], before[240 * 48 * 4], after[sizeof(before)];
    memcpy(buffer, original, sizeof(original));
    TextRun t = run(8, 4, 224, 40, 0, sizeof(buffer) - 1, 22, 16);
    bool ok = ui_metal_register_face(m, 16, mono, sizeof(mono) - 1, 0) &&
              label_pixels(m, &t, buffer, before, sizeof(before));
    memcpy(buffer, "iii", 3);
    ok = ok && label_pixels(m, &t, buffer, after, sizeof(after)) && memcmp(before, after, sizeof(before)) != 0;
    t.rect[2] = 56;
    ok = ok && label_pixels(m, &t, original, after, sizeof(after)) && memcmp(before, after, sizeof(before)) != 0;
    t.rect[2] = 224;
    ok = ok && label_pixels(m, &t, original, after, sizeof(after)) && memcmp(before, after, sizeof(before)) == 0;
    ok = ok && ui_metal_register_face(m, 16, next, sizeof(next) - 1, 0) &&
         label_pixels(m, &t, original, after, sizeof(after)) && memcmp(before, after, sizeof(before)) != 0;
    ok = ok && ui_metal_register_face(m, 16, mono, sizeof(mono) - 1, 0) &&
         label_pixels(m, &t, original, after, sizeof(after)) && memcmp(before, after, sizeof(before)) == 0;
    // Horizontally scrolled field run (shift.x < 0 with non-empty clip) must NOT pre-truncate to rect.w
    // before shifting; scrolling identical prefixes with different tails ("...WWWW" vs "...iiii") must render
    // distinct tail pixels inside the clipped viewport.
    const uint8_t tail_w[] = "0123456789WWWW", tail_i[] = "0123456789iiii";
    TextRun st_run = run(8, 4, 56, 40, 0, sizeof(tail_w) - 1, 22, 16);
    st_run.clip = (blood_f32x4){ 8, 4, 56, 40 };
    st_run.shift = (blood_f32x2){ -132.0f, 0.0f };
    ok = ok && label_pixels(m, &st_run, tail_w, before, sizeof(before)) &&
         label_pixels(m, &st_run, tail_i, after, sizeof(after)) &&
         memcmp(before, after, sizeof(before)) != 0;
    ui_metal_destroy(m);
    return ok;
}

static bool verify_exact_size(void) {
    return ui_metal_test_size_milli(20.3f) == 325u &&
           ui_metal_test_size_milli(13.0f) == 208u &&
           ui_metal_test_size_milli(0.01f) == 1u &&
           ui_metal_test_size_milli(4095.9375f) == 65535u &&
           ui_metal_test_size_milli(NAN) == 0u &&
           ui_metal_test_size_milli(-1.0f) == 0u;
}

static bool verify_system_mono(void) {
    UiMetal *m = ui_metal_create(NULL, 64, 32, 1, true);
    if (!m) return false;
    char name[128] = { 0 };
    bool named = ui_metal_test_mono_postscript_name(m, 14.0f, name, sizeof(name));
    const uint8_t narrow[] = "iiii", wide[] = "WWWW";
    const uint8_t modifiers[] = "\xE2\x87\xA7\xE2\x8F\x8E";
    float wi = ui_metal_measure_text(m, narrow, sizeof(narrow) - 1u, 14.0f, 4u, NULL, 0);
    float ww = ui_metal_measure_text(m, wide, sizeof(wide) - 1u, 14.0f, 4u, NULL, 0);
    float wm = ui_metal_measure_text(m, modifiers, sizeof(modifiers) - 1u, 14.0f, 4u, NULL, 0);
    bool sf_mono = named && (strcmp(name, ".AppleSystemUIFontMonospaced-Regular") == 0 || strcmp(name, "SFMono-Regular") == 0);
    bool ok = sf_mono &&
              isfinite(wi) && wi > 0.0f && fabsf(wi - ww) <= 0.01f &&
              isfinite(wm) && wm > 0.0f && fabsf(wm * 2.0f - wi) <= 0.01f;
    if (!ok) fprintf(stderr, "system_mono failed: name=%s iiii=%f WWWW=%f modifiers=%f\n", name, wi, ww, wm);
    ui_metal_destroy(m);
    return ok;
}

static bool verify_tabular_colon(void) {
    UiMetal *m = ui_metal_create(NULL, 64, 64, 1, true);
    if (!m) return false;
    float colon = 0, zero = 0;
    bool ok = ui_metal_test_tabular_colon(m, 32.0f, &colon, &zero);
    ui_metal_destroy(m);
    return ok && fabsf(colon - zero) <= 0.5f;
}

// 64 lines of text, measured and then drawn twice: they are broken once, and stay as they were
// after the caller scrubs and frees the buffer it lent. A larger glyph grows the persistent raster
// scratch once and never again for repeated frames.
static bool verify_text_caches(void) {
    UiMetal *m = ui_metal_create(NULL, 240, 2000, 1, true);
    if (!m) return false;
    char lines[144];
    memcpy(lines, "iiiiiiiiiiiiiiii\n", 17);
    for (uint32_t i = 0; i < 63; i++) {
        lines[17 + 2 * i] = 'H';
        lines[17 + 2 * i + 1] = i == 62 ? ' ' : '\n';
    }
    size_t text_n = 17 + 63 * 2;
    size_t px_n = 240u * 2000u * 4u;
    char *caller_buf = malloc(text_n);
    uint8_t *px_before = malloc(px_n);
    uint8_t *px_after = malloc(px_n);
    if (!caller_buf || !px_before || !px_after) {
        free(caller_buf); free(px_before); free(px_after);
        ui_metal_destroy(m);
        return false;
    }
    memcpy(caller_buf, lines, text_n);
    TextRun block = run(4, 4, 220, 1980, 0, (uint32_t)text_n, 10, 0);
    double trunc_before = 0.0, trunc_after = 0.0;
    float widest = 0.0f;
    bool ok = ui_metal_wrap_text(m, (const uint8_t *)caller_buf, text_n, 10, 0, 220, 0, NULL, 0, &widest, 1) == 64 &&
              widest > 0.0f && widest < 220.0f;
    uint64_t built1 = ui_metal_test_wrap_builds(m);
    ok = ok && ui_metal_render(m, NULL, 0, &block, 1, (const uint8_t *)caller_buf, text_n, NULL, 0, NULL, 0, false, 0) > 0 &&
         ui_metal_read_pixels(m, px_before, px_n) == px_n &&
         ui_metal_test_cached_wrap_probe(m, &trunc_before);
    // Scrub and free the caller buffer immediately after presentation returns.
    memset(caller_buf, 'W', text_n);
    free(caller_buf);
    ok = ok && built1 == 1 &&
         ui_metal_test_cached_wrap_probe(m, &trunc_after) &&
         trunc_before == trunc_after &&
         ui_metal_render(m, NULL, 0, &block, 1, (const uint8_t *)lines, text_n, NULL, 0, NULL, 0, false, 0) > 0 &&
         ui_metal_test_wrap_builds(m) == built1 &&
         ui_metal_read_pixels(m, px_after, px_n) == px_n &&
         memcmp(px_before, px_after, px_n) == 0;
    free(px_before);
    free(px_after);
    uint64_t raster1 = ui_metal_test_raster_grows(m);
    ok = ok && raster1 >= 1 && ui_metal_render(m, NULL, 0, &block, 1, (const uint8_t *)lines, sizeof(lines), NULL, 0, NULL, 0, false, 0) > 0 &&
         ui_metal_test_raster_grows(m) == raster1;
    static const uint8_t big[] = "W";
    TextRun large = run(4, 4, 220, 120, 0, 1, 96, 0);
    ok = ok && ui_metal_render(m, NULL, 0, &large, 1, big, 1, NULL, 0, NULL, 0, false, 0) > 0;
    uint64_t raster2 = ui_metal_test_raster_grows(m);
    ok = ok && ui_metal_render(m, NULL, 0, &large, 1, big, 1, NULL, 0, NULL, 0, false, 0) > 0 &&
         ui_metal_test_raster_grows(m) == raster2;
    ui_metal_destroy(m);
    return ok;
}

// A static 300-byte label truncated to its box shapes once: the second frame builds neither its
// CTLine nor its ellipsis cut, and draws the same pixels. A new width cuts again exactly once.
static bool verify_label_cache(void) {
    UiMetal *m = ui_metal_create(NULL, 240, 48, 1, true);
    if (!m) return false;
    uint8_t text[300];
    for (size_t i = 0; i < sizeof(text); i++) text[i] = (uint8_t)(i % 7 == 6 ? ' ' : 'a' + (i % 23));
    uint8_t before[240 * 48 * 4], after[sizeof(before)];
    // 30 pt tall at 16 pt stays a single-line label (text wraps in a box above 2.2x its size).
    TextRun t = run(8, 4, 200, 30, 0, sizeof(text), 16, 0);
    bool ok = label_pixels(m, &t, text, before, sizeof(before));
    uint64_t lines = ui_metal_test_label_builds(m), cuts = ui_metal_test_label_trunc_builds(m);
    ok = ok && lines == 1 && cuts == 1 &&
         label_pixels(m, &t, text, after, sizeof(after)) && memcmp(before, after, sizeof(before)) == 0 &&
         ui_metal_test_label_builds(m) == lines && ui_metal_test_label_trunc_builds(m) == cuts;
    t.rect[2] = 120;
    ok = ok && label_pixels(m, &t, text, after, sizeof(after)) && memcmp(before, after, sizeof(before)) != 0 &&
         label_pixels(m, &t, text, after, sizeof(after)) &&
         ui_metal_test_label_builds(m) == lines && ui_metal_test_label_trunc_builds(m) == cuts + 1;
    ui_metal_destroy(m);
    return ok;
}

// Single-codepoint + system-mono ASCII fast path matches CTLine pixels byte-for-byte without
// incrementing label_builds; complex runs still route to CTLine; clip elision and deduplication
// let >16,384 TextRuns render while preserving tight-clip cutoff.
static bool verify_fast_text_and_clip_dedup(void) {
    enum { W = 256, H = 256, N = W * H * 4 };
    uint8_t *px_fast = (uint8_t *)calloc(N, 1u);
    uint8_t *px_ref = (uint8_t *)calloc(N, 1u);
    if (!px_fast || !px_ref) { free(px_fast); free(px_ref); return false; }
    bool ok = true;

    UiMetal *mf = ui_metal_create(NULL, W, H, 1.0f, true);
    UiMetal *mr = ui_metal_create(NULL, W, H, 1.0f, true);
    if (!mf || !mr) { ok = false; goto done; }
    ui_metal_test_set_cp_fast_path(mr, false);

    // 1. Single-codepoint samples across scripts + shifted/loose run + system-mono ASCII run.
    const char *samples[] = {
        "A", "g", "@", "\xC3\xA9", "\xCE\xA9", "\xD0\x94",
        "\xE2\x94\x80", "\xE2\x94\xBC", "\xE6\xBC\xA2", "\xED\x95\x9C", "\xF0\x9D\x95\x8F",
        "fi fl -> != === Quick 0123",
    };
    const size_t n_samples = sizeof(samples) / sizeof(samples[0]);
    for (size_t i = 0; i < n_samples && ok; i++) {
        uint8_t face = (i + 1u == n_samples) ? 4u : ((i & 1u) ? 4u : 0u);
        uint8_t align = (uint8_t)(i % 3u);
        TextRun t = run(4.0f, 8.0f, 248.0f, 28.0f, 0u, (uint32_t)strlen(samples[i]), 14u, face);
        t.align = align;
        if (i == 1u) { t.shift = (blood_f32x2){ 0.35f, -0.25f }; t.loose = 0.5f; }
        ok = label_pixels(mf, &t, (const uint8_t *)samples[i], px_fast, N) &&
             label_pixels(mr, &t, (const uint8_t *)samples[i], px_ref, N) &&
             memcmp(px_fast, px_ref, N) == 0;
        if (!ok) fprintf(stderr, "fast_text parity failed at sample %zu\n", i);
    }
    if (ok && ui_metal_test_label_builds(mf) != 0u) {
        fprintf(stderr, "fast_text built unexpected CTLine count=%llu\n",
                (unsigned long long)ui_metal_test_label_builds(mf));
        ok = false;
    }

    // 2. Second pass over the first sample hits both cp_glyphs and glyph_map (0 new uploads/labels).
    uint64_t up_before = ui_metal_test_glyph_uploads(mf);
    {
        TextRun t = run(8.0f, 8.0f, 220.0f, 28.0f, 0u, 1u, 14u, 0u);
        ok = ok && label_pixels(mf, &t, (const uint8_t *)"A", px_fast, N) &&
             ui_metal_test_label_builds(mf) == 0u &&
             ui_metal_test_glyph_uploads(mf) == up_before;
    }

    // 3. Multi-char FACE_MONO truncation (tw > rect.w > 20) still falls back to CTLine cleanly.
    if (ok) {
        const char *long_s = "abcdefghijklmnopqrstuvwxyz0123456789";
        TextRun t = run(8.0f, 8.0f, 48.0f, 24.0f, 0u, (uint32_t)strlen(long_s), 14u, 4u);
        uint64_t lb0 = ui_metal_test_label_builds(mf);
        ok = label_pixels(mf, &t, (const uint8_t *)long_s, px_fast, N) &&
             label_pixels(mr, &t, (const uint8_t *)long_s, px_ref, N) &&
             memcmp(px_fast, px_ref, N) == 0 &&
             ui_metal_test_label_builds(mf) == lb0 + 1u;
        if (!ok) fprintf(stderr, "fast_text mono truncation failed\n");
    }

    // 4. Complex / combining / RTL / emoji / default-ignorable Hangul fillers / proportional / FACE_TABULAR_MONO route to CTLine.
    if (ok) {
        const char *complex[] = { "e\xCC\x81", "\xD7\xA9", "\xE2\x9A\xA1", "Hello", "\xE3\x85\xA4", "\xEF\xBE\xA0" };
        uint64_t lb0 = ui_metal_test_label_builds(mf);
        for (size_t i = 0; i < 6u && ok; i++) {
            TextRun t = run(8.0f, 8.0f, 160.0f, 28.0f, 0u, (uint32_t)strlen(complex[i]), 14u, 0u);
            ok = label_pixels(mf, &t, (const uint8_t *)complex[i], px_fast, N) &&
                 label_pixels(mr, &t, (const uint8_t *)complex[i], px_ref, N) &&
                 memcmp(px_fast, px_ref, N) == 0;
        }
        const char *tabular[] = { "0", "1", ":" };
        for (size_t i = 0; i < 3u && ok; i++) {
            TextRun t = run(8.0f, 8.0f, 120.0f, 56.0f, 0u, 1u, 32u, 6u); // FACE_TABULAR_MONO
            ok = label_pixels(mf, &t, (const uint8_t *)tabular[i], px_fast, N) &&
                 label_pixels(mr, &t, (const uint8_t *)tabular[i], px_ref, N) &&
                 memcmp(px_fast, px_ref, N) == 0;
        }
        ok = ok && ui_metal_test_label_builds(mf) == lb0 + 9u;
        if (!ok) fprintf(stderr, "fast_text complex/tabular fallback failed\n");
    }

    // 5. Face rebind clears cp_glyphs for FACE_USER without leaving stale glyph IDs.
    if (ok) {
        const uint8_t mono[] = "Menlo", next[] = "Avenir Next", ch[] = "g";
        TextRun t = run(8.0f, 8.0f, 64.0f, 36.0f, 0u, 1u, 22u, 16u);
        uint64_t lb0 = ui_metal_test_label_builds(mf);
        ok = ui_metal_register_face(mf, 16u, mono, sizeof(mono) - 1u, 0u) &&
             label_pixels(mf, &t, ch, px_fast, N) &&
             ui_metal_register_face(mf, 16u, next, sizeof(next) - 1u, 0u) &&
             label_pixels(mf, &t, ch, px_ref, N) &&
             memcmp(px_fast, px_ref, N) != 0 &&
             ui_metal_test_label_builds(mf) == lb0;
        if (!ok) fprintf(stderr, "fast_text face rebind failed\n");
    }

    // 5b. FACE_USER faces with default-on morx/GSUB rules resolve once through CTLine and reuse cp_glyphs.
    if (ok) {
        const uint8_t didot[] = "Didot";
        TextRun t = run(8.0f, 8.0f, 120.0f, 44.0f, 0u, 1u, 24u, 17u);
        uint64_t lb0 = ui_metal_test_label_builds(mf);
        uint64_t ct0 = ui_metal_test_cp_ctline_builds(mf);
        ok = ui_metal_register_face(mf, 17u, didot, sizeof(didot) - 1u, 0u) &&
             ui_metal_register_face(mr, 17u, didot, sizeof(didot) - 1u, 0u);
        for (uint32_t d = 0; d < 10u && ok; d++) {
            const uint8_t ch = (uint8_t)('0' + d);
            t.align = (uint8_t)(d % 3u);
            ok = label_pixels(mf, &t, &ch, px_fast, N) &&
                 label_pixels(mr, &t, &ch, px_ref, N) &&
                 memcmp(px_fast, px_ref, N) == 0;
        }
        ok = ok && ui_metal_test_label_builds(mf) == lb0 &&
             ui_metal_test_cp_ctline_builds(mf) == ct0 + 10u;
        if (!ok) fprintf(stderr, "fast_text FACE_USER Didot shaping failed\n");
        if (ok) {
            uint64_t up0 = ui_metal_test_glyph_uploads(mf);
            for (uint32_t d = 0; d < 10u && ok; d++) {
                const uint8_t ch = (uint8_t)('0' + d);
                t.align = (uint8_t)(d % 3u);
                ok = label_pixels(mf, &t, &ch, px_fast, N) &&
                     label_pixels(mr, &t, &ch, px_ref, N) &&
                     memcmp(px_fast, px_ref, N) == 0;
            }
            ok = ok && ui_metal_test_label_builds(mf) == lb0 &&
                 ui_metal_test_cp_ctline_builds(mf) == ct0 + 10u &&
                 ui_metal_test_glyph_uploads(mf) == up0;
            if (!ok) fprintf(stderr, "fast_text FACE_USER Didot cache reuse failed\n");
        }
    }
    if (ok) {
        const uint8_t chancery[] = "Apple Chancery";
        bool reg_f = ui_metal_register_face(mf, 18u, chancery, sizeof(chancery) - 1u, 0u);
        bool reg_r = ui_metal_register_face(mr, 18u, chancery, sizeof(chancery) - 1u, 0u);
        ok = (reg_f == reg_r);
        if (!ok) fprintf(stderr, "fast_text FACE_USER Apple Chancery registration mismatch\n");
        if (ok && reg_f) {
            const char *quotes[] = {
                "'", "\"", "\xE2\x80\x98", "\xE2\x80\x99", "\xE2\x80\x9C", "\xE2\x80\x9D",
            };
            for (size_t i = 0; i < sizeof(quotes) / sizeof(quotes[0]) && ok; i++) {
                uint32_t qlen = (uint32_t)strlen(quotes[i]);
                TextRun t = run(8.0f, 8.0f, 120.0f, 44.0f, 0u, qlen, 24u, 18u);
                for (uint8_t al = 0; al < 3u && ok; al++) {
                    t.align = al;
                    ok = label_pixels(mf, &t, (const uint8_t *)quotes[i], px_fast, N) &&
                         label_pixels(mr, &t, (const uint8_t *)quotes[i], px_ref, N) &&
                         memcmp(px_fast, px_ref, N) == 0;
                }
            }
            if (!ok) fprintf(stderr, "fast_text FACE_USER Apple Chancery quotes failed\n");
        }
    }
    if (ok) {
        const uint8_t rhotic[] = "\xCB\x9E";
        const uint8_t tnr[] = "Times New Roman", arial[] = "Arial";
        const uint8_t *rhotic_faces[2] = { tnr, arial };
        const uint64_t rhotic_specs[2] = { sizeof(tnr) - 1u, sizeof(arial) - 1u };
        const uint8_t rhotic_slots[2] = { 19u, 20u };
        TextRun t = run(8.0f, 8.0f, 120.0f, 44.0f, 0u, 2u, 20u, 0u);
        t.align = 1u;
        uint64_t lb0 = ui_metal_test_label_builds(mf);
        ok = label_pixels(mf, &t, rhotic, px_fast, N) &&
             label_pixels(mr, &t, rhotic, px_ref, N) &&
             memcmp(px_fast, px_ref, N) == 0 &&
             ui_metal_test_label_builds(mf) == lb0 + 1u;
        if (!ok) fprintf(stderr, "fast_text U+02DE system fallback failed\n");
        for (size_t i = 0; i < 2u && ok; i++) {
            uint64_t lb = ui_metal_test_label_builds(mf);
            t.face = rhotic_slots[i];
            ok = ui_metal_register_face(mf, rhotic_slots[i], rhotic_faces[i], rhotic_specs[i], 0u) &&
                 ui_metal_register_face(mr, rhotic_slots[i], rhotic_faces[i], rhotic_specs[i], 0u) &&
                 label_pixels(mf, &t, rhotic, px_fast, N) &&
                 label_pixels(mr, &t, rhotic, px_ref, N) &&
                 memcmp(px_fast, px_ref, N) == 0 &&
                 ui_metal_test_label_builds(mf) == lb + 1u;
        }
        if (!ok) fprintf(stderr, "fast_text U+02DE named-face fallback failed\n");
    }

    // 6. Clip elision: 20,000 fitting runs (> MAX_CLIPS=16384) consume 0 clip slots and draw #19999.
    if (ok) {
        const uint32_t MANY = 20000u;
        TextRun *runs = (TextRun *)calloc(MANY, sizeof(TextRun));
        if (!runs) { ok = false; } else {
            // 20,000 distinct rects (cannot be collapsed by dedup alone — proves elision works).
            for (uint32_t i = 0; i < MANY - 1u; i++) {
                runs[i] = run((float)(i % 160u), (float)((i / 160u) % 125u), 16.0f, 24.0f, 0u, 1u, 14u, 4u);
            }
            runs[MANY - 1u] = run(200.0f, 200.0f, 24.0f, 24.0f, 0u, 1u, 14u, 4u);
            const uint8_t a_ch[] = "A";
            bool ren_ok = ui_metal_render(mf, NULL, 0, runs, MANY, a_ch, 1u, NULL, 0, NULL, 0, false, 0) > 0;
            bool rd_ok = ren_ok && ui_metal_read_pixels(mf, px_fast, N) == N;
            size_t corner = 0;
            if (rd_ok) {
                for (uint32_t y = 200; y < 224; y++)
                    for (uint32_t x = 200; x < 224; x++)
                        if (px_fast[(y * W + x) * 4u + 2u] > 48u) corner++;
            }
            ok = rd_ok && ui_metal_test_last_clip_count(mf) == 0u && corner > 0u;
            if (!ok) fprintf(stderr, "clip_elision failed clips=%u corner=%zu\n", ui_metal_test_last_clip_count(mf), corner);

            // 7. Clip dedup: 19,999 overflowing runs at (10,10,10,24) + 1 at (120,120,10,24) -> 2 clip slots, tight cutoff kept.
            if (ok) {
                const uint8_t wide[] = "WWWWW";
                for (uint32_t i = 0; i < MANY - 1u; i++) runs[i] = run(10.0f, 10.0f, 10.0f, 24.0f, 0u, 5u, 14u, 4u);
                runs[MANY - 1u] = run(120.0f, 120.0f, 10.0f, 24.0f, 0u, 5u, 14u, 4u);
                ok = ui_metal_render(mf, NULL, 0, runs, MANY, wide, 5u, NULL, 0, NULL, 0, false, 0) > 0 &&
                     ui_metal_test_last_clip_count(mf) == 2u &&
                     ui_metal_read_pixels(mf, px_fast, N) == N;
                size_t inside = 0, spill = 0, tail = 0;
                if (ok) {
                    for (uint32_t y = 10; y < 34; y++) {
                        for (uint32_t x = 10; x < 20; x++) if (px_fast[(y * W + x) * 4u + 2u] > 48u) inside++;
                        for (uint32_t x = 22; x < 64; x++) if (px_fast[(y * W + x) * 4u + 2u] > 48u) spill++;
                    }
                    for (uint32_t y = 120; y < 144; y++)
                        for (uint32_t x = 120; x < 130; x++) if (px_fast[(y * W + x) * 4u + 2u] > 48u) tail++;
                    ok = inside > 0u && spill == 0u && tail > 0u;
                }
                if (!ok) fprintf(stderr, "clip_dedup failed clips=%u in=%zu spill=%zu tail=%zu\n",
                                 ui_metal_test_last_clip_count(mf), inside, spill, tail);
            }
            free(runs);
        }
    }

done:
    if (mf) ui_metal_destroy(mf);
    if (mr) ui_metal_destroy(mr);
    free(px_fast);
    free(px_ref);
    return ok;
}

// A 100-line paragraph draws every line: ink lands well past where a 64-line cap stopped.
static bool verify_long_paragraph(void) {
    enum { PW = 120, PH = 1600 };
    UiMetal *m = ui_metal_create(NULL, PW, PH, 1, true);
    if (!m) return false;
    uint8_t text[199];
    for (size_t i = 0; i < sizeof(text); i++) text[i] = (uint8_t)((i % 2) ? '\n' : 'H');
    size_t n = (size_t)PW * PH * 4u;
    uint8_t *px = malloc(n);
    TextRun t = run(4, 4, 100, 1590, 0, sizeof(text), 10, 0);
    bool ok = px && ui_metal_render(m, NULL, 0, &t, 1, text, sizeof(text), NULL, 0, NULL, 0, false, 0) > 0 &&
              ui_metal_read_pixels(m, px, n) == n;
    size_t inked = 0;
    if (ok) {
        const uint8_t *bg = px + ((size_t)(PH - 2) * PW + (PW - 2)) * 4u;
        for (size_t y = 900; y < 1300; y++) {
            for (size_t x = 0; x < PW; x++) {
                const uint8_t *q = px + (y * PW + x) * 4u;
                if (abs(q[0] - bg[0]) + abs(q[1] - bg[1]) + abs(q[2] - bg[2]) > 60) inked++;
            }
        }
    }
    free(px);
    ui_metal_destroy(m);
    return ok && inked > 50;
}

// Mark the start and end of a glyph stream that must grow while shaping. A
// final overlay stroke and quad expose truncation after the old static limits.
static bool verify_instance_growth(void) {
    enum { NQ = 20000, NS = 5000, NR = 66 };
    UiMetal *m = ui_metal_create(NULL, 200, 100, 1, true);
    QuadInst *qs = calloc(NQ, sizeof(*qs));
    StrokeInst *ss = calloc(NS, sizeof(*ss));
    bool ok = m && qs && ss;
    for (unsigned i = 0; ok && i < NQ; i++) {
        qs[i].rect = (blood_f32x4){i % 200, i / 200, 1, 1};
        qs[i].fill = (blood_f16x4){1, 0, 0, 1};
    }
    for (unsigned i = 0; ok && i < NS; i++) {
        ss[i].ctrl = (blood_f32x4){120, 8, 124, 8};
        ss[i].end_w = (blood_f32x4){128, 8, 1, 8};
        ss[i].arc = (blood_f16x4){0, 1, 0, 0};
        ss[i].ink = (blood_f16x4){0, 1, 0, 1};
        ss[i].meta = (blood_u32x4){UINT32_MAX, 255, 0, 1};
    }
    if (ok) {
        qs[NQ - 1].flags = 4;
        qs[NQ - 1].fill = (blood_f16x4){0, 0, 1, 1};
        ss[NS - 1].meta[2] = 4;
        ss[NS - 1].ctrl = (blood_f32x4){4, 8, 16, 8};
        ss[NS - 1].end_w = (blood_f32x4){28, 8, 2, 24};
    }
    uint8_t text[512];
    memset(text, 'H', sizeof(text));
    TextRun runs[NR];
    runs[0] = run(4, 20, 32, 20, 0, 1, 16, 0);
    for (unsigned i = 1; i < NR - 1; i++)
        runs[i] = run(64, 16 + (i % 7) * 10, 4096, 10, 0, sizeof(text), 7, 0);
    runs[NR - 1] = run(4, 56, 32, 20, 0, 1, 16, 0);
    runs[NR - 1].align = 0x80;
    uint64_t grows = 0;
    for (unsigned i = 0; ok && i < 6; i++) {
        ok = ui_metal_render(m, qs, NQ, runs, NR, text, sizeof(text), ss, NS, NULL, 0, false, 0) > 0;
        if (i == 2) grows = ui_metal_test_instance_grows(m);
    }
    uint8_t px[100][200][4];
    ok = ok && ui_metal_dropped_frames(m) == 0 && ui_metal_dropped_quads(m) == 0 &&
        ui_metal_test_pipeline_count(m) == 3 && grows > 0 && grows == ui_metal_test_instance_grows(m) &&
        ui_metal_read_pixels(m, &px[0][0][0], sizeof(px)) == sizeof(px) &&
        px[99][199][0] == 255 && px[8][16][1] > 240;
    unsigned front = 0, back = 0;
    for (int y = 20; ok && y < 40; y++) for (int x = 4; x < 36; x++) {
        front += px[y][x][1] > 128;
        back += px[y + 36][x][1] > 128;
    }
    free(qs);
    free(ss);
    ui_metal_destroy(m);
    return ok && front > 10 && front == back;
}

// Color emoji in TextRun render through the BGRA8 color-glyph atlas and dedicated oversized BGRA8
// textures with their own hues regardless of TextRun.rgba RGB, scale opacity with TextRun.rgba[3],
// and hit glyph_map with zero new uploads on steady frames and recolors.
static bool verify_color_emoji(void) {
    enum { W = 320, H = 140, PW = W * 2, PH = H * 2, N = PW * PH * 4 };
    uint8_t *px_white = (uint8_t *)calloc(N, 1u);
    uint8_t *px_orange = (uint8_t *)calloc(N, 1u);
    uint8_t *px_green = (uint8_t *)calloc(N, 1u);
    uint8_t *px_half = (uint8_t *)calloc(N, 1u);
    UiMetal *m = ui_metal_create(NULL, W, H, 2.0f, true);
    bool ok = px_white && px_orange && px_green && px_half && m;
    if (!ok) goto done;

    static const char s[] = "orange 😀 👍🏽 🇫🇷 🍎 text";
    const uint32_t slen = (uint32_t)(sizeof(s) - 1u);
    TextRun tr = run(10.0f, 16.0f, 300.0f, 32.0f, 0u, slen, 15u, 0u);

    // 1. White text: builds PIPE_GLYPH + PIPE_GLYPH_COLOR (plus startup PIPE_QUAD = 3).
    ok = ui_metal_render(m, NULL, 0, &tr, 1, (const uint8_t *)s, slen, NULL, 0, NULL, 0, false, 0) > 0 &&
         ui_metal_read_pixels(m, px_white, N) == N &&
         ui_metal_test_pipeline_count(m) == 3;
    uint64_t up1 = ui_metal_test_glyph_uploads(m);
    ok = ok && up1 >= 14u;

    // 2. Second identical frame hits glyph_map with 0 new uploads.
    ok = ok &&
         ui_metal_render(m, NULL, 0, &tr, 1, (const uint8_t *)s, slen, NULL, 0, NULL, 0, false, 0) > 0 &&
         ui_metal_test_glyph_uploads(m) == up1;

    // 3. Recolor the run to orange (#ff8800) and green (#00dc40): 0 new uploads, ASCII changes hue, emoji stay intact.
    tr.rgba[0] = 255u; tr.rgba[1] = 136u; tr.rgba[2] = 0u; tr.rgba[3] = 255u;
    ok = ok &&
         ui_metal_render(m, NULL, 0, &tr, 1, (const uint8_t *)s, slen, NULL, 0, NULL, 0, false, 0) > 0 &&
         ui_metal_read_pixels(m, px_orange, N) == N &&
         ui_metal_test_glyph_uploads(m) == up1;

    tr.rgba[0] = 0u; tr.rgba[1] = 220u; tr.rgba[2] = 64u; tr.rgba[3] = 255u;
    ok = ok &&
         ui_metal_render(m, NULL, 0, &tr, 1, (const uint8_t *)s, slen, NULL, 0, NULL, 0, false, 0) > 0 &&
         ui_metal_read_pixels(m, px_green, N) == N &&
         ui_metal_test_glyph_uploads(m) == up1;

    // 4. Half-opacity run (rgba[3] = 128): 0 new uploads, scales emoji alpha linearly.
    tr.rgba[0] = 255u; tr.rgba[1] = 136u; tr.rgba[2] = 0u; tr.rgba[3] = 128u;
    ok = ok &&
         ui_metal_render(m, NULL, 0, &tr, 1, (const uint8_t *)s, slen, NULL, 0, NULL, 0, false, 0) > 0 &&
         ui_metal_read_pixels(m, px_half, N) == N &&
         ui_metal_test_glyph_uploads(m) == up1;

    if (ok) {
        // Pixel X bands at 2x: [16, 116) = "orange", [122, 318) = "😀 👍🏽 🇫🇷 🍎", [322, 420) = "text".
        size_t white_l = 0, orange_l = 0, green_l = 0;
        size_t white_r = 0, orange_r = 0, green_r = 0;
        size_t high_chroma = 0, yellow_px = 0, blue_px = 0, red_px = 0;
        size_t opaque_emoji = 0, half_chroma = 0;
        bool emoji_rgb_invariant = true;
        bool emoji_alpha_scaled = true;

        for (uint32_t y = 20u; y < 104u; y++) {
            for (uint32_t x = 16u; x < 420u; x++) {
                const uint8_t *pw = px_white + ((size_t)y * PW + x) * 4u;
                const uint8_t *po = px_orange + ((size_t)y * PW + x) * 4u;
                const uint8_t *pg = px_green + ((size_t)y * PW + x) * 4u;
                const uint8_t *ph = px_half + ((size_t)y * PW + x) * 4u;
                if (x < 116u || x >= 322u) {
                    bool left = x < 116u;
                    if (pw[3] > 80u && abs((int)pw[2] - (int)pw[1]) <= 2 && abs((int)pw[1] - (int)pw[0]) <= 2) {
                        if (left) white_l++; else white_r++;
                    }
                    if (po[2] > 140u && po[1] > 50u && po[0] < 16u) {
                        if (left) orange_l++; else orange_r++;
                    }
                    if (pg[1] > 140u && pg[2] < 24u && pg[0] < 110u) {
                        if (left) green_l++; else green_r++;
                    }
                } else if (x >= 122u && x < 318u) {
                    if (memcmp(pw, po, 4u) != 0 || memcmp(pw, pg, 4u) != 0) emoji_rgb_invariant = false;
                    int b = pw[0], g = pw[1], r = pw[2], a = pw[3];
                    int hi = r > g ? (r > b ? r : b) : (g > b ? g : b);
                    int lo = r < g ? (r < b ? r : b) : (g < b ? g : b);
                    if (a > 128 && hi - lo > 40) high_chroma++;
                    if (a > 180 && r > 180 && g > 140 && b < 90) yellow_px++;
                    if (a > 180 && b > 130 && b > r + 40) blue_px++;
                    if (a > 180 && r > 160 && r > g + 50 && r > b + 50) red_px++;
                    if (a == 255) {
                        opaque_emoji++;
                        if (ph[3] < 127u || ph[3] > 129u) emoji_alpha_scaled = false;
                    }
                    if (abs((int)ph[3] * 255 - a * 128) > 510) emoji_alpha_scaled = false;
                    int hhi = ph[2] > ph[1] ? (ph[2] > ph[0] ? ph[2] : ph[0]) : (ph[1] > ph[0] ? ph[1] : ph[0]);
                    int hlo = ph[2] < ph[1] ? (ph[2] < ph[0] ? ph[2] : ph[0]) : (ph[1] < ph[0] ? ph[1] : ph[0]);
                    if (ph[3] > 64u && hhi - hlo > 25) half_chroma++;
                }
            }
        }
        if (!(white_l > 80u && orange_l > 80u && green_l > 80u &&
              white_r > 40u && orange_r > 40u && green_r > 40u &&
              emoji_rgb_invariant && high_chroma > 300u &&
              yellow_px > 40u && blue_px > 25u && red_px > 40u &&
              opaque_emoji > 200u && emoji_alpha_scaled && half_chroma > 200u)) {
            fprintf(stderr,
                "verify_color_emoji failed: wl=%zu/%zu/%zu wr=%zu/%zu/%zu inv=%d chroma=%zu y=%zu b=%zu r=%zu op=%zu ascale=%d hchroma=%zu\n",
                white_l, orange_l, green_l, white_r, orange_r, green_r,
                emoji_rgb_invariant, high_chroma, yellow_px, blue_px, red_px,
                opaque_emoji, emoji_alpha_scaled, half_chroma);
            ok = false;
        }
    }

    // 5. Oversized color emoji (>124 px at 2x) exercises the dedicated BGRA8 large_glyph_tex path.
    if (ok) {
        static const char flag_s[] = "🇫🇷";
        TextRun big = run(12.0f, 8.0f, 240.0f, 124.0f, 0u, (uint32_t)(sizeof(flag_s) - 1u), 96u, 0u);
        big.rgba[0] = 0u; big.rgba[1] = 220u; big.rgba[2] = 64u; big.rgba[3] = 255u;
        ok = ui_metal_render(m, NULL, 0, &big, 1, (const uint8_t *)flag_s, sizeof(flag_s) - 1u, NULL, 0, NULL, 0, false, 0) > 0 &&
             ui_metal_read_pixels(m, px_green, N) == N &&
             ui_metal_test_large_glyph_count(m) == 1u;
        uint64_t up_big = ui_metal_test_glyph_uploads(m);
        ok = ok && up_big == up1 + 1u &&
             ui_metal_render(m, NULL, 0, &big, 1, (const uint8_t *)flag_s, sizeof(flag_s) - 1u, NULL, 0, NULL, 0, false, 0) > 0 &&
             ui_metal_test_glyph_uploads(m) == up_big;
        size_t big_blue = 0, big_red = 0;
        for (size_t i = 0; ok && i < (size_t)N; i += 4u) {
            int b = px_green[i], g = px_green[i + 1u], r = px_green[i + 2u], a = px_green[i + 3u];
            if (a > 200 && b > 140 && b > r + 40) big_blue++;
            if (a > 200 && r > 160 && r > g + 50 && r > b + 50) big_red++;
        }
        if (ok && !(big_blue > 500u && big_red > 500u)) {
            fprintf(stderr, "verify_color_emoji oversized failed: blue=%zu red=%zu\n", big_blue, big_red);
            ok = false;
        }
    }

done:
    ui_metal_destroy(m);
    free(px_half);
    free(px_green);
    free(px_orange);
    free(px_white);
    return ok;
}

static void count_post_pass(
    void *ctx, void *mtl_device, void *mtl_cmd_buf, void *mtl_target_tex,
    uint32_t w_pt, uint32_t h_pt, float scale
) {
    (void)mtl_device; (void)mtl_cmd_buf; (void)mtl_target_tex;
    (void)w_pt; (void)h_pt; (void)scale;
    uint32_t *calls = (uint32_t *)ctx;
    if (calls) (*calls)++;
}

// Mutating or releasing an image/external slot referenced by last_frame must invalidate deferred
// offscreen replay without discarding an already-fresh offscreen_tex or eagerly replaying.
static bool verify_offscreen_image_invalidation(void) {
    UiMetal *m = ui_metal_create(NULL, 16, 16, 1.0f, true);
    if (!m) return false;
    uint32_t pp = 0u;
    ui_metal_set_post_pass(m, count_post_pass, &pp);

    uint8_t red[4 * 4 * 4], blue[4 * 4 * 4], green[4 * 4 * 4];
    for (uint32_t i = 0; i < 16; i++) {
        red[i * 4 + 0] = 255; red[i * 4 + 1] = 0; red[i * 4 + 2] = 0; red[i * 4 + 3] = 255;
        blue[i * 4 + 0] = 0; blue[i * 4 + 1] = 0; blue[i * 4 + 2] = 255; blue[i * 4 + 3] = 255;
        green[i * 4 + 0] = 0; green[i * 4 + 1] = 255; green[i * 4 + 2] = 0; green[i * 4 + 3] = 255;
    }
    uint8_t px[16 * 16 * 4];
    const size_t ctr = (8u * 16u + 8u) * 4u;
    uint32_t id1 = ui_metal_upload_image(m, 0u, red, sizeof(red), 4, 4);
    uint32_t id2 = ui_metal_upload_image(m, 0u, green, sizeof(green), 4, 4);
    ImageInst tile;
    memset(&tile, 0, sizeof(tile));
    tile.rect = (blood_f32x4){ 0, 0, 16, 16 };
    tile.uv = (blood_f32x4){ 0, 0, 1, 1 };
    tile.tint = (blood_f16x4){ 1, 1, 1, 1 };
    tile.image = id1;

    // 1. Fresh render draws red; unreferenced, empty, and failed image mutations leave replay valid.
    (void)ui_metal_render(m, NULL, 0, NULL, 0, NULL, 0, NULL, 0, &tile, 1, false, 0);
    bool ok = id1 != 0u && id2 != 0u && id1 != id2 && ui_metal_dropped_frames(m) == 0 && pp == 1u &&
        ui_metal_read_pixels(m, px, sizeof(px)) == sizeof(px) && px[ctr + 2] > 200 && px[ctr + 0] < 40;
    ok = ok && ui_metal_register_material(m, 1u, NULL, 0u, NULL, 0u, NULL, 0u);
    ok = ok && ui_metal_upload_image(m, id2, blue, sizeof(blue), 4, 4) == id2;
    ui_metal_release_image(m, id2);
    ui_metal_release_image(m, 99u);
    ok = ok && ui_metal_upload_image(m, id1, blue, 1u, 4, 4) == 0u;
    ok = ok && pp == 1u &&
        ui_metal_read_pixels(m, px, sizeof(px)) == sizeof(px) && pp == 2u &&
        px[ctr + 2] > 200 && px[ctr + 0] < 40;

    // 2. Replacing referenced image while stale invalidates replay (no eager replay or blue pixel).
    ok = ok && ui_metal_register_material(m, 1u, NULL, 0u, NULL, 0u, NULL, 0u);
    ok = ok && ui_metal_upload_image(m, id1, blue, sizeof(blue), 4, 4) == id1 && pp == 2u;
    ok = ok && ui_metal_read_pixels(m, NULL, 0u) == ((16uLL << 32) | 16uLL);
    ok = ok && ui_metal_read_pixels(m, px, sizeof(px)) == 0u && pp == 2u;

    // 3. Releasing referenced image while fresh keeps cached pixels until offscreen becomes stale.
    (void)ui_metal_render(m, NULL, 0, NULL, 0, NULL, 0, NULL, 0, &tile, 1, false, 0);
    ui_metal_release_image(m, id1);
    ok = ok && pp == 3u &&
        ui_metal_read_pixels(m, px, sizeof(px)) == sizeof(px) && pp == 3u &&
        px[ctr + 0] > 200 && px[ctr + 2] < 40;
    ok = ok && ui_metal_register_material(m, 1u, NULL, 0u, NULL, 0u, NULL, 0u);
    ok = ok && ui_metal_read_pixels(m, px, sizeof(px)) == 0u && pp == 3u;

    // 4. Binding a slot that was unbound when rendered invalidates replay too.
    (void)ui_metal_render(m, NULL, 0, NULL, 0, NULL, 0, NULL, 0, &tile, 1, false, 0);
    ok = ok && pp == 4u && ui_metal_read_pixels(m, px, sizeof(px)) == sizeof(px) && px[ctr + 3] == 0;
    ok = ok && ui_metal_register_material(m, 1u, NULL, 0u, NULL, 0u, NULL, 0u);
    ok = ok && ui_metal_upload_image(m, id1, red, sizeof(red), 4, 4) == id1 && pp == 4u;
    ok = ok && ui_metal_read_pixels(m, px, sizeof(px)) == 0u && pp == 4u;

    // 5. Overlay image instances are covered as well.
    tile.flags = 4u;
    (void)ui_metal_render(m, NULL, 0, NULL, 0, NULL, 0, NULL, 0, &tile, 1, false, 0);
    ok = ok && pp == 5u && ui_metal_register_material(m, 1u, NULL, 0u, NULL, 0u, NULL, 0u);
    ui_metal_release_image(m, id1);
    ok = ok && ui_metal_read_pixels(m, px, sizeof(px)) == 0u && pp == 5u;

    // 6. External slots: unreferenced/empty mutations preserve replay; upload/set/clear invalidate.
    tile.flags = 0u;
    tile.image = UI_IMAGE_EXTERNAL | 1u;
    ok = ok && ui_metal_upload_external(m, 1u, red, sizeof(red), 4, 4, 16, PixelOrder_Rgba8);
    (void)ui_metal_render(m, NULL, 0, NULL, 0, NULL, 0, NULL, 0, &tile, 1, false, 0);
    ok = ok && pp == 6u && ui_metal_register_material(m, 1u, NULL, 0u, NULL, 0u, NULL, 0u);
    ok = ok && !ui_metal_clear_external(m, 2u) &&
        ui_metal_upload_external(m, 2u, green, sizeof(green), 4, 4, 16, PixelOrder_Rgba8) &&
        ui_metal_clear_external(m, 2u) &&
        !ui_metal_upload_external(m, 1u, blue, 1u, 4, 4, 16, PixelOrder_Rgba8);
    ok = ok && pp == 6u && ui_metal_read_pixels(m, px, sizeof(px)) == sizeof(px) && pp == 7u &&
        px[ctr + 2] > 200 && px[ctr + 0] < 40;

    ok = ok && ui_metal_register_material(m, 1u, NULL, 0u, NULL, 0u, NULL, 0u) &&
        ui_metal_upload_external(m, 1u, blue, sizeof(blue), 4, 4, 16, PixelOrder_Rgba8) &&
        pp == 7u && ui_metal_read_pixels(m, px, sizeof(px)) == 0u;

    id<MTLDevice> dev = MTLCreateSystemDefaultDevice();
    MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm_sRGB width:4 height:4 mipmapped:NO];
    td.usage = MTLTextureUsageShaderRead;
    id<MTLTexture> ext_tex = dev ? [dev newTextureWithDescriptor:td] : nil;
    (void)ui_metal_render(m, NULL, 0, NULL, 0, NULL, 0, NULL, 0, &tile, 1, false, 0);
    ok = ok && ext_tex != nil && pp == 8u &&
        ui_metal_register_material(m, 1u, NULL, 0u, NULL, 0u, NULL, 0u) &&
        ui_metal_set_external(m, 1u, ExternalSource_MetalTexture, (__bridge void *)ext_tex, 0u) &&
        pp == 8u && ui_metal_read_pixels(m, px, sizeof(px)) == 0u;

    (void)ui_metal_render(m, NULL, 0, NULL, 0, NULL, 0, NULL, 0, &tile, 1, false, 0);
    ok = ok && pp == 9u && ui_metal_register_material(m, 1u, NULL, 0u, NULL, 0u, NULL, 0u) &&
        ui_metal_clear_external(m, 1u) && pp == 9u &&
        ui_metal_read_pixels(m, px, sizeof(px)) == 0u &&
        ui_metal_dropped_frames(m) == 0;

    ui_metal_set_post_pass(m, NULL, NULL);
    ui_metal_destroy(m);
    return ok;
}

// At fractional scale (2.5x), odd integer pt coordinates land on exact
// pixel centers (199.0 * 2.5 = 497.5). A clipped tall quad/glyph and a sharp overlay/gradient
// starting at the same y must agree on clip & rect coverage with no 1-device-pixel leak or
// double-blended seam, including heights where center +/- half rounds away from y in float32.
static bool verify_fractional_scale_clip_seam(void) {
    const uint32_t dims[2][2] = { { 1024u, 656u }, { 1025u, 657u } };
    const float scale = 2.5f;
    const uint32_t odd_ys[] = { 1u, 3u, 5u, 19u, 101u, 199u, 201u, 303u };
    const size_t odd_n = sizeof(odd_ys) / sizeof(odd_ys[0]);
    bool ok = true;

    for (size_t di = 0; di < 2u && ok; di++) {
        uint32_t w_pt = dims[di][0], h_pt = dims[di][1];
        uint32_t pw = (uint32_t)llround((double)w_pt * (double)scale);
        uint32_t ph = (uint32_t)llround((double)h_pt * (double)scale);
        UiMetal *m = ui_metal_create(NULL, w_pt, h_pt, scale, true);
        if (!m) return false;
        size_t nbytes = (size_t)pw * ph * 4u;
        uint8_t *px = malloc(nbytes);
        if (!px) { ui_metal_destroy(m); return false; }

        // Case 1: clipped tall white quad covered by a sharp black overlay (h=11.4f on the left)
        // and an opaque-top vertical gradient (h=11.52f on the right) across odd-pt seams, with
        // an uncovered white control at x=4 pt (10 px) proving the underlying quad actually drew.
        for (size_t yi = 0; yi < odd_n && ok; yi++) {
            float yf = (float)odd_ys[yi];
            uint32_t py = (odd_ys[yi] * 5u) / 2u;
            QuadInst qs[4];
            memset(qs, 0, sizeof(qs));
            qs[0] = quad(0.0f, 0.0f, (float)w_pt, (float)h_pt, 0.0f, 0.0f, 0.0f);
            qs[0].radii = (blood_f16x4){ 0, 0, 0, 0 };
            qs[1] = quad(0.0f, yf - 15.0f, 300.0f, 40.0f, 1.0f, 1.0f, 1.0f);
            qs[1].radii = (blood_f16x4){ 0, 0, 0, 0 };
            qs[1].clip = (blood_f32x4){ 0.0f, yf, 300.0f, 300.0f };
            qs[2] = quad(12.0f, yf, 112.0f, 11.4f, 0.0f, 0.0f, 0.0f);
            qs[2].radii = (blood_f16x4){ 0, 0, 0, 0 };
            qs[2].clip = (blood_f32x4){ 12.0f, yf, 112.0f, 300.0f };
            qs[3] = quad(124.0f, yf, 112.0f, 11.52f, 0.0f, 0.0f, 0.0f);
            qs[3].radii = (blood_f16x4){ 0, 0, 0, 0 };
            qs[3].kind = 5u;
            qs[3].second_ink = (blood_f16x4){ 0, 0, 0, (_Float16)0.52f };
            qs[3].shadow = (blood_f16x4){ 1, 0, 0, 0 };
            qs[3].clip = (blood_f32x4){ 124.0f, yf, 112.0f, 300.0f };
            if (ui_metal_render(m, qs, 4, NULL, 0, NULL, 0, NULL, 0, NULL, 0, false, 0) <= 0 ||
                ui_metal_read_pixels(m, px, nbytes) != nbytes) {
                ok = false;
                break;
            }
            const uint8_t *ctrl = px + ((size_t)(py + 2u) * pw + 10u) * 4u;
            if (ctrl[0] < 240u || ctrl[1] < 240u || ctrl[2] < 240u) {
                fprintf(stderr, "frac_clip case1 dim=%ux%u y=%u missing white ctrl: %u,%u,%u\n",
                        w_pt, h_pt, odd_ys[yi], ctrl[0], ctrl[1], ctrl[2]);
                ok = false;
                break;
            }
            for (uint32_t x = 40u; x < 560u; x++) {
                const uint8_t *p = px + ((size_t)py * pw + x) * 4u;
                if (p[0] > 4u || p[1] > 4u || p[2] > 4u) {
                    fprintf(stderr, "frac_clip case1 dim=%ux%u y=%u (%u,%u): bgra=%u,%u,%u,%u\n",
                            w_pt, h_pt, odd_ys[yi], x, py, p[0], p[1], p[2], p[3]);
                    ok = false;
                    break;
                }
            }
            // On rounded 1025x657, py sits strictly above yf; also confirm py+1 under opaque qs[2].
            if (ok && di == 1u) {
                for (uint32_t x = 40u; x < 280u; x++) {
                    const uint8_t *p = px + ((size_t)(py + 1u) * pw + x) * 4u;
                    if (p[0] > 4u || p[1] > 4u || p[2] > 4u) {
                        fprintf(stderr, "frac_clip case1b dim=%ux%u y=%u (%u,%u): bgra=%u,%u,%u,%u\n",
                                w_pt, h_pt, odd_ys[yi], x, py + 1u, p[0], p[1], p[2], p[3]);
                        ok = false;
                        break;
                    }
                }
            }
        }

        // Case 2: adjacent half-alpha sharp quads [187, 199) red and [199, 211) green.
        // Half-open [y0, y1) gives pure red at y=496 and pure green at y=497 (lower quad owns
        // exact 199.0 pt) with zero gap and zero double-blending across both viewports.
        if (ok) {
            QuadInst qs[3];
            memset(qs, 0, sizeof(qs));
            qs[0] = quad(0.0f, 0.0f, (float)w_pt, (float)h_pt, 0.0f, 0.0f, 0.0f);
            qs[0].radii = (blood_f16x4){ 0, 0, 0, 0 };
            qs[1] = quad(0.0f, 187.0f, 256.0f, 12.0f, 0.0f, 0.0f, 0.0f);
            qs[1].radii = (blood_f16x4){ 0, 0, 0, 0 };
            qs[1].fill = (blood_f16x4){ (_Float16)0.5f, 0, 0, (_Float16)0.5f };
            qs[2] = quad(0.0f, 199.0f, 256.0f, 12.0f, 0.0f, 0.0f, 0.0f);
            qs[2].radii = (blood_f16x4){ 0, 0, 0, 0 };
            qs[2].fill = (blood_f16x4){ 0, (_Float16)0.5f, 0, (_Float16)0.5f };
            if (ui_metal_render(m, qs, 3, NULL, 0, NULL, 0, NULL, 0, NULL, 0, false, 0) <= 0 ||
                ui_metal_read_pixels(m, px, nbytes) != nbytes) {
                ok = false;
            } else {
                uint8_t ref_r = px[(485u * pw + 100u) * 4u + 2u];
                for (uint32_t y = 495u; y <= 500u && ok; y++) {
                    for (uint32_t x = 8u; x < 632u; x += 4u) {
                        const uint8_t *p = px + ((size_t)y * pw + x) * 4u;
                        bool pure_r = abs((int)p[2] - (int)ref_r) <= 2 && p[1] == 0u;
                        bool pure_g = abs((int)p[1] - (int)ref_r) <= 2 && p[2] == 0u;
                        if (ref_r < 100u || (!pure_r && !pure_g)) {
                            fprintf(stderr, "frac_clip case2 dim=%ux%u (%u,%u): r=%u g=%u ref=%u\n",
                                    w_pt, h_pt, x, y, p[2], p[1], ref_r);
                            ok = false;
                            break;
                        }
                    }
                }
                if (ok && di == 0u) {
                    const uint8_t *above = px + (496u * pw + 100u) * 4u;
                    const uint8_t *on = px + (497u * pw + 100u) * 4u;
                    if (!(above[2] >= 100u && above[1] == 0u && on[1] >= 100u && on[2] == 0u)) {
                        fprintf(stderr, "frac_clip case2 owner: 496=(%u,%u) 497=(%u,%u)\n",
                                above[2], above[1], on[2], on[1]);
                        ok = false;
                    }
                }
            }
        }

        // Case 3 (exact viewport): half-open lower AND upper bounds for inline clip_reject
        // (bottom y1=199.0, right x1=101.0 -> px=252) and indexed TextRun clip_coverage.
        if (ok && di == 0u) {
            QuadInst qs[2];
            memset(qs, 0, sizeof(qs));
            qs[0] = quad(0.0f, 0.0f, (float)w_pt, (float)h_pt, 0.0f, 0.0f, 0.0f);
            qs[0].radii = (blood_f16x4){ 0, 0, 0, 0 };
            qs[1] = quad(0.0f, 180.0f, 150.0f, 40.0f, 1.0f, 1.0f, 1.0f);
            qs[1].radii = (blood_f16x4){ 0, 0, 0, 0 };
            qs[1].clip = (blood_f32x4){ 0.0f, 180.0f, 101.0f, 19.0f }; // [0, 101) x [180, 199)
            const uint8_t txt[] = "MMMMMMMM";
            TextRun trs[2];
            // Upper-bound clip_coverage: [120, 300) x [180, 199) -> row 496 inked, row 497 empty.
            trs[0] = run(124.0f, 190.0f, 160.0f, 24.0f, 0u, (uint32_t)(sizeof(txt) - 1u), 16u, 0u);
            trs[0].clip = (blood_f32x4){ 120.0f, 180.0f, 180.0f, 19.0f };
            // Lower-bound clip_coverage: [320, 500) x [199, 599) -> row 496 empty, row 497 inked.
            trs[1] = run(324.0f, 190.0f, 160.0f, 24.0f, 0u, (uint32_t)(sizeof(txt) - 1u), 16u, 0u);
            trs[1].clip = (blood_f32x4){ 320.0f, 199.0f, 180.0f, 400.0f };
            if (ui_metal_render(m, qs, 2, trs, 2, txt, sizeof(txt) - 1u, NULL, 0, NULL, 0, false, 0) <= 0 ||
                ui_metal_read_pixels(m, px, nbytes) != nbytes) {
                ok = false;
            } else {
                uint8_t q_in = px[(496u * pw + 251u) * 4u + 2u];
                uint8_t q_bot = px[(497u * pw + 251u) * 4u + 2u];
                uint8_t q_right = px[(496u * pw + 252u) * 4u + 2u];
                uint8_t tu_in = 0u, tu_out = 0u, tl_out = 0u, tl_in = 0u;
                for (uint32_t x = 305u; x < 740u; x++) {
                    if (px[(496u * pw + x) * 4u + 2u] > tu_in) tu_in = px[(496u * pw + x) * 4u + 2u];
                    if (px[(497u * pw + x) * 4u + 2u] > tu_out) tu_out = px[(497u * pw + x) * 4u + 2u];
                }
                for (uint32_t x = 805u; x < 1240u; x++) {
                    if (px[(496u * pw + x) * 4u + 2u] > tl_out) tl_out = px[(496u * pw + x) * 4u + 2u];
                    if (px[(497u * pw + x) * 4u + 2u] > tl_in) tl_in = px[(497u * pw + x) * 4u + 2u];
                }
                if (q_in < 240u || q_bot != 0u || q_right != 0u ||
                    tu_in < 200u || tu_out != 0u || tl_out != 0u || tl_in < 200u) {
                    fprintf(stderr, "frac_clip case3: q=(%u,%u,%u) tu=(%u,%u) tl=(%u,%u)\n",
                            q_in, q_bot, q_right, tu_in, tu_out, tl_out, tl_in);
                    ok = false;
                }
            }
        }

        free(px);
        ui_metal_destroy(m);
    }

    // Case 4: mismatched render-target pixel dimensions (simulating live sync_metal_scale where
    // panel drawableSize is 2 * round(602 * 1.25) = 1506 while round(602 * 2.5) = 1505) and
    // double-vs-float rounding (95 * 0.9f -> 85 in double vs 86 in float32). Rightmost column must
    // stay filled with no 1px clear slit.
    if (ok) {
        const struct { uint32_t w, h, ow, oh; float sc; } cases[2] = {
            { 602u, 128u, 1506u, 320u, 2.5f },
            { 95u,  32u,  0u,    0u,   0.9f },
        };
        for (size_t ci = 0; ci < 2u && ok; ci++) {
            UiMetal *m = ui_metal_create(NULL, cases[ci].w, cases[ci].h, cases[ci].sc, true);
            if (!m) { ok = false; break; }
            if (cases[ci].ow > 0u) ui_metal_test_set_offscreen_size(m, cases[ci].ow, cases[ci].oh);
            uint32_t pw = cases[ci].ow > 0u ? cases[ci].ow : (uint32_t)llround((double)cases[ci].w * (double)cases[ci].sc);
            uint32_t ph = cases[ci].oh > 0u ? cases[ci].oh : (uint32_t)llround((double)cases[ci].h * (double)cases[ci].sc);
            if (ui_metal_read_pixels(m, NULL, 0) != (((uint64_t)pw << 32) | (uint64_t)ph)) { ok = false; ui_metal_destroy(m); break; }
            size_t nb = (size_t)pw * ph * 4u;
            uint8_t *px = malloc(nb);
            QuadInst q = quad(0.0f, 0.0f, (float)cases[ci].w, (float)cases[ci].h, 1.0f, 1.0f, 1.0f);
            q.radii = (blood_f16x4){ 0, 0, 0, 0 };
            q.clip = (blood_f32x4){ 0.0f, 0.0f, (float)cases[ci].w, (float)cases[ci].h };
            if (!px || ui_metal_render(m, &q, 1, NULL, 0, NULL, 0, NULL, 0, NULL, 0, false, 0) <= 0 ||
                ui_metal_read_pixels(m, px, nb) != nb) {
                ok = false;
            } else {
                const uint8_t *edge = px + ((size_t)(ph / 2u) * pw + (pw - 1u)) * 4u;
                const uint8_t *bot = px + ((size_t)(ph - 1u) * pw + (pw / 2u)) * 4u;
                if (edge[2] < 245u || bot[2] < 245u) {
                    fprintf(stderr, "frac_clip case4[%zu] w=%u pw=%u: right=%u bot=%u\n",
                            ci, cases[ci].w, pw, edge[2], bot[2]);
                    ok = false;
                }
                if (ok && ci == 1u) {
                    // Distinguish target_px=85 (x=84 -> 94.44 pt) from float32 round=86 (93.34 pt).
                    QuadInst qs2[2];
                    memset(qs2, 0, sizeof(qs2));
                    qs2[0] = quad(0.0f, 0.0f, 95.0f, 32.0f, 0.0f, 0.0f, 0.0f);
                    qs2[0].radii = (blood_f16x4){ 0, 0, 0, 0 };
                    qs2[1] = quad(0.0f, 0.0f, 95.0f, 32.0f, 1.0f, 1.0f, 1.0f);
                    qs2[1].radii = (blood_f16x4){ 0, 0, 0, 0 };
                    qs2[1].clip = (blood_f32x4){ 0.0f, 0.0f, 94.0f, 32.0f };
                    if (ui_metal_render(m, qs2, 2, NULL, 0, NULL, 0, NULL, 0, NULL, 0, false, 0) <= 0 ||
                        ui_metal_read_pixels(m, px, nb) != nb) {
                        ok = false;
                    } else {
                        uint8_t c83 = px[((size_t)(ph / 2u) * pw + 83u) * 4u + 2u];
                        uint8_t c84 = px[((size_t)(ph / 2u) * pw + 84u) * 4u + 2u];
                        if (pw != 85u || c83 < 245u || c84 != 0u) {
                            fprintf(stderr, "frac_clip case4[1] clip94 pw=%u c83=%u c84=%u\n", pw, c83, c84);
                            ok = false;
                        }
                    }
                }
            }
            free(px);
            ui_metal_destroy(m);
        }
    }
    return ok;
}
static bool verify_glyph_atlas_clear(void) {
    UiMetal *m = ui_metal_create(NULL, 64, 32, 1.0f, true);
    if (!m) return false;
    uint32_t usage = 0u, storage = 0u;
    bool needs_clear = true;
    uint64_t nz = 1uLL;
    bool ok = !ui_metal_test_atlas_state(m, &usage, &storage, &needs_clear, &nz);

    TextRun tr;
    memset(&tr, 0, sizeof(tr));
    tr.rect = (blood_f32x4){ 2.0f, 2.0f, 60.0f, 28.0f };
    tr.size_milli = 13u * 16u;
    tr.rgba[0] = tr.rgba[1] = tr.rgba[2] = tr.rgba[3] = 255u;

    // First text frame with no rasterized glyphs still clears the newly created private atlas
    // (fresh MTLStorageModePrivate textures on Apple Silicon AGX read 0xFF until cleared).
    tr.byte_len = 1u;
    ok = ok && ui_metal_render(m, NULL, 0, &tr, 1, (const uint8_t *)" ", 1, NULL, 0, NULL, 0, false, 0) > 0;
    const uint32_t want_usage = (uint32_t)(MTLTextureUsageShaderRead | MTLTextureUsageRenderTarget);
    ok = ok && ui_metal_test_atlas_state(m, &usage, &storage, &needs_clear, &nz) &&
         (usage & want_usage) == want_usage &&
         storage == (uint32_t)MTLStorageModePrivate &&
         !needs_clear && nz == 0uLL &&
         ui_metal_test_atlas_clear_passes(m) == 1uLL;

    // Populate atlas texels, then trigger an atlas reset via backing-scale change.
    tr.byte_len = 5u;
    ok = ok && ui_metal_render(m, NULL, 0, &tr, 1, (const uint8_t *)"Hello", 5, NULL, 0, NULL, 0, false, 0) > 0;
    ok = ok && ui_metal_test_atlas_state(m, NULL, NULL, &needs_clear, &nz) && !needs_clear && nz > 0uLL;

    ui_metal_resize(m, 64, 32, 2.0f);
    ok = ok && ui_metal_render(m, NULL, 0, NULL, 0, NULL, 0, NULL, 0, NULL, 0, false, 0) > 0;
    ok = ok && ui_metal_test_atlas_state(m, NULL, NULL, &needs_clear, &nz) && !needs_clear && nz == 0uLL &&
         ui_metal_test_atlas_clear_passes(m) == 2uLL;

    // Re-populating after reset works without drops.
    tr.byte_len = 2u;
    ok = ok && ui_metal_render(m, NULL, 0, &tr, 1, (const uint8_t *)"Hi", 2, NULL, 0, NULL, 0, false, 0) > 0;
    ok = ok && ui_metal_test_atlas_state(m, NULL, NULL, &needs_clear, &nz) && !needs_clear && nz > 0uLL &&
         ui_metal_dropped_frames(m) == 0uLL;

    ui_metal_destroy(m);
    return ok;
}

static bool verify_material_metallib(void) {
    const uint8_t *ml_data = NULL;
    size_t ml_len = 0u;
    if (!ui_metal_test_embedded_metallib(&ml_data, &ml_len) || !ml_data || ml_len == 0u) return false;
    UiMetal *m = ui_metal_create(NULL, 64, 64, 1.0f, true);
    if (!m) return false;
    char diag[256] = { 0 };
    const char fn_quad[] = "quad_fs";
    const char fn_miss[] = "no_such_frag_fn";
    const uint8_t bad_ml[16] = { 'B', 'A', 'D', 'M', 0, 1, 2, 3 };
    bool ok = true;
    // Invalid slot, bad metallib bytes, and missing entrypoint fail closed without loading.
    ok = ok && !ui_metal_register_material_metallib(m, 0u, ml_data, ml_len, fn_quad, sizeof(fn_quad) - 1, diag, sizeof(diag));
    ok = ok && !ui_metal_register_material_metallib(m, UI_MAX_MATERIALS + 1u, ml_data, ml_len, fn_quad, sizeof(fn_quad) - 1, diag, sizeof(diag));
    ok = ok && !ui_metal_register_material_metallib(m, 1u, bad_ml, sizeof(bad_ml), fn_quad, sizeof(fn_quad) - 1, diag, sizeof(diag));
    ok = ok && ui_metal_test_mat_lib_loads(m) == 0uLL;
    // Registering two slots from the same precompiled .metallib loads the MTLLibrary only ONCE.
    ok = ok && ui_metal_register_material_metallib(m, 1u, ml_data, ml_len, fn_quad, sizeof(fn_quad) - 1, diag, sizeof(diag));
    ok = ok && ui_metal_register_material_metallib(m, 2u, ml_data, ml_len, fn_quad, sizeof(fn_quad) - 1, diag, sizeof(diag));
    ok = ok && ui_metal_test_mat_lib_loads(m) == 1uLL;
    // Missing entrypoint against cached library fails without reloading.
    ok = ok && !ui_metal_register_material_metallib(m, 3u, ml_data, ml_len, fn_miss, sizeof(fn_miss) - 1, diag, sizeof(diag));
    ok = ok && ui_metal_test_mat_lib_loads(m) == 1uLL;
    // Render a cyan quad through precompiled material slot 1 (UI_QUAD_MATERIAL_BASE + 1).
    QuadInst qs[2];
    qs[0] = quad(0, 0, 64, 64, 0.0f, 0.0f, 0.0f);
    qs[1] = quad(16, 16, 32, 32, 0.0f, 1.0f, 1.0f);
    qs[1].kind = UI_QUAD_MATERIAL_BASE + 1u;
    uint8_t px[64 * 64 * 4] = { 0 };
    size_t ctr = (32u * 64u + 32u) * 4u;
    ok = ok && ui_metal_render(m, qs, 2, NULL, 0, NULL, 0, NULL, 0, NULL, 0, false, 0) > 0
        && ui_metal_read_pixels(m, px, sizeof(px)) == sizeof(px)
        && px[ctr + 0] > 200 && px[ctr + 1] > 200 && px[ctr + 2] < 40;
    // Source-compiled material deduplicates identical MSL across two slots too.
    const char src[] =
        "fragment QuadFOut mat_a(QuadVOut in [[stage_in]], device const QuadInst *quads [[buffer(0)]]) {\n"
        "    (void)in; (void)quads; return quad_over(float4(1.0f, 0.0f, 1.0f, 1.0f));\n"
        "}\n"
        "fragment QuadFOut mat_b(QuadVOut in [[stage_in]], device const QuadInst *quads [[buffer(0)]]) {\n"
        "    (void)in; (void)quads; return quad_over(float4(1.0f, 1.0f, 0.0f, 1.0f));\n"
        "}\n";
    ok = ok && ui_metal_register_material(m, 3u, src, sizeof(src) - 1, "mat_a", 5u, diag, sizeof(diag));
    ok = ok && ui_metal_register_material(m, 4u, src, sizeof(src) - 1, "mat_b", 5u, diag, sizeof(diag));
    ok = ok && ui_metal_test_mat_lib_loads(m) == 2uLL;
    // Clearing all slots succeeds.
    for (uint32_t s = 1u; s <= 4u; s++) {
        ok = ok && ui_metal_register_material_metallib(m, s, NULL, 0u, NULL, 0u, NULL, 0u);
    }
    ui_metal_destroy(m);
    return ok;
}

@interface SmokeNilDrawableLayer : CAMetalLayer
@property (nonatomic, assign) BOOL allowDrawable;
@end

@implementation SmokeNilDrawableLayer
- (id<CAMetalDrawable>)nextDrawable {
    return self.allowDrawable ? [super nextDrawable] : nil;
}
@end

typedef struct {
    atomic_int count;
    __unsafe_unretained dispatch_semaphore_t sem;
} GlyphBudgetWakeProbe;

static void glyph_budget_wake_cb(void *ctx) {
    GlyphBudgetWakeProbe *probe = (GlyphBudgetWakeProbe *)ctx;
    atomic_fetch_add_explicit(&probe->count, 1, memory_order_acq_rel);
    if (probe->sem) dispatch_semaphore_signal(probe->sem);
}

static void promote_ready_post_pass(void *ctx, void *mtl_device, void *mtl_cmd_buf,
                                    void *mtl_target_tex, uint32_t w_pt, uint32_t h_pt, float scale) {
    (void)mtl_device; (void)mtl_cmd_buf; (void)mtl_target_tex; (void)w_pt; (void)h_pt; (void)scale;
    ui_metal_test_queue_ready_icon((UiMetal *)ctx, 99u, false);
    (void)ui_metal_test_promote_ready_icon((UiMetal *)ctx, 99u);
}

static bool verify_glyph_budget_and_atlas_wake(void) {
    bool ok = true;

    // 1-2. Non-overflow resets do not stamp last_atlas_reset_ns; overflow resets do.
    UiMetal *m = ui_metal_create(NULL, 64, 32, 1.0f, true);
    if (!m) return false;
    TextRun tr;
    memset(&tr, 0, sizeof(tr));
    tr.rect = (blood_f32x4){ 2.0f, 2.0f, 60.0f, 28.0f };
    tr.size_milli = 13u * 16u;
    tr.rgba[0] = tr.rgba[1] = tr.rgba[2] = tr.rgba[3] = 255u;
    tr.byte_len = 2u;
    const uint8_t hi[] = "Hi";
    ok = ok && ui_metal_render(m, NULL, 0, &tr, 1, hi, 2, NULL, 0, NULL, 0, false, 0) > 0 &&
         ui_metal_test_last_atlas_reset_ns(m) == 0uLL;
    ui_metal_resize(m, 64, 32, 2.0f);
    ok = ok && ui_metal_render(m, NULL, 0, &tr, 1, hi, 2, NULL, 0, NULL, 0, false, 0) > 0 &&
         ui_metal_test_last_atlas_reset_ns(m) == 0uLL;
    ui_metal_test_mark_atlas_overflow(m);
    ok = ok && ui_metal_render(m, NULL, 0, &tr, 1, hi, 2, NULL, 0, NULL, 0, false, 0) > 0 &&
         ui_metal_test_last_atlas_reset_ns(m) != 0uLL;

    // 3. Cold-glyph budget is gated on a live icon-ready callback; combined OTHER+OVERFLOW never stamps cooldown.
    ok = ok && !ui_metal_test_budget_active_for_live(m);
    {
        UiMetal *mc = ui_metal_create(NULL, 64, 32, 1.0f, true);
        if (!mc) { ui_metal_destroy(m); return false; }
        __attribute__((objc_precise_lifetime)) dispatch_semaphore_t cbsem = dispatch_semaphore_create(0);
        GlyphBudgetWakeProbe cbprobe;
        atomic_init(&cbprobe.count, 0);
        cbprobe.sem = cbsem;
        bool gate_ok = !ui_metal_test_budget_active_for_live(mc);
        ui_metal_set_icon_ready_cb(mc, glyph_budget_wake_cb, &cbprobe);
        gate_ok = gate_ok && ui_metal_test_budget_active_for_live(mc);
        ui_metal_set_icon_ready_cb(mc, NULL, NULL);
        gate_ok = gate_ok && !ui_metal_test_budget_active_for_live(mc);
        ui_metal_test_mark_atlas_overflow(mc);
        ui_metal_test_mark_atlas_other(mc);
        bool combined_ok = ui_metal_render(mc, NULL, 0, &tr, 1, hi, 2, NULL, 0, NULL, 0, false, 0) > 0 &&
                           ui_metal_test_last_atlas_reset_ns(mc) == 0uLL;
        ok = ok && gate_ok && combined_ok;
        if (!(gate_ok && combined_ok)) {
            fprintf(stderr, "glyph_budget failed: gate=%d combined=%d reset_ns=%llu\n",
                    gate_ok ? 1 : 0, combined_ok ? 1 : 0,
                    (unsigned long long)ui_metal_test_last_atlas_reset_ns(mc));
        }
        ui_metal_destroy(mc);
    }

    // 4. Two schedules coalesce into one armed one-shot timer (deterministic gen check).
    __attribute__((objc_precise_lifetime)) dispatch_semaphore_t sem = dispatch_semaphore_create(0);
    GlyphBudgetWakeProbe probe;
    atomic_init(&probe.count, 0);
    probe.sem = sem;
    ui_metal_set_icon_ready_cb(m, glyph_budget_wake_cb, &probe);
    ok = ok && ui_metal_test_budget_active_for_live(m);
    uint64_t gen0 = ui_metal_test_atlas_wake_gen(m);
    ui_metal_test_schedule_atlas_wake(m, 10000uLL * 1000000uLL);
    ui_metal_test_schedule_atlas_wake(m, 10000uLL * 1000000uLL);
    ok = ok && ui_metal_test_atlas_wake_armed(m) &&
         ui_metal_test_atlas_wake_gen(m) == gen0 + 1u;
    if (!(ui_metal_test_atlas_wake_armed(m) && ui_metal_test_atlas_wake_gen(m) == gen0 + 1u)) {
        fprintf(stderr, "glyph_budget failed: atlas wake schedule gen0=%llu gen=%llu\n",
                (unsigned long long)gen0, (unsigned long long)ui_metal_test_atlas_wake_gen(m));
    }

    // 5. A non-overflow reset cancels an armed wake timer without stamping last_atlas_reset_ns.
    {
        CAMetalLayer *layer = [CAMetalLayer layer];
        UiMetal *ml = ui_metal_create((__bridge void *)layer, 64, 32, 1.0f, false);
        if (!ml) { ui_metal_destroy(m); return false; }
        GlyphBudgetWakeProbe lprobe;
        atomic_init(&lprobe.count, 0);
        lprobe.sem = nil;
        ui_metal_set_icon_ready_cb(ml, glyph_budget_wake_cb, &lprobe);
        ui_metal_test_schedule_atlas_wake(ml, 10000uLL * 1000000uLL);
        uint64_t g_armed = ui_metal_test_atlas_wake_gen(ml);
        bool step5_armed = ui_metal_test_atlas_wake_armed(ml);
        uint64_t stamped = ui_metal_test_last_atlas_reset_ns(ml);
        ui_metal_resize(ml, 64, 32, 2.0f);
        bool step5_frame = ui_metal_render(ml, NULL, 0, &tr, 1, hi, 2, NULL, 0, NULL, 0, false, 0) > 0;
        // The onscreen commit cancels the armed wake once; the pre-commit reset must not bump gen.
        bool step5_ok = step5_armed && step5_frame &&
                        !ui_metal_test_atlas_wake_armed(ml) &&
                        atomic_load_explicit(&lprobe.count, memory_order_acquire) == 0 &&
                        ui_metal_test_last_atlas_reset_ns(ml) == stamped &&
                        ui_metal_test_atlas_wake_gen(ml) == g_armed + 1u;
        ok = ok && step5_ok;
        if (!step5_ok) {
            fprintf(stderr, "glyph_budget failed: non-overflow reset armed=%d frame=%d wake=%d count=%d stamped=%llu gen=%llu/%llu\n",
                    step5_armed ? 1 : 0, step5_frame ? 1 : 0,
                    ui_metal_test_atlas_wake_armed(ml) ? 1 : 0, atomic_load(&lprobe.count),
                    (unsigned long long)ui_metal_test_last_atlas_reset_ns(ml),
                    (unsigned long long)ui_metal_test_atlas_wake_gen(ml),
                    (unsigned long long)(g_armed + 1u));
        }
        ui_metal_set_icon_ready_cb(ml, NULL, NULL);
        ui_metal_destroy(ml);
    }

    // 6. A real one-shot wake fires the callback once and disarms.
    {
        ui_metal_set_icon_ready_cb(m, NULL, NULL);
        ui_metal_set_icon_ready_cb(m, glyph_budget_wake_cb, &probe);
        uint64_t g6 = ui_metal_test_atlas_wake_gen(m);
        ui_metal_test_schedule_atlas_wake(m, 20uLL * 1000000uLL);
        bool sched6 = ui_metal_test_atlas_wake_gen(m) != g6;
        ok = ok && sched6;
        bool step6_ok = false;
        if (sched6) {
            bool fired6 = dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2 * NSEC_PER_SEC))) == 0;
            bool dup6 = dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(50 * NSEC_PER_MSEC))) == 0;
            step6_ok = fired6 && !dup6 &&
                       atomic_load_explicit(&probe.count, memory_order_acquire) == 1 &&
                       !ui_metal_test_atlas_wake_armed(m);
            ok = ok && step6_ok;
        }
        if (!sched6 || !step6_ok) {
            fprintf(stderr, "glyph_budget failed: atlas wake fire sched=%d count=%d\n",
                    sched6 ? 1 : 0, atomic_load(&probe.count));
        }
    }

    // 7. Onscreen drops arm a 10 s retry wake with bounded backoff; coalesced or callback-free
    //    schedule attempts must not advance drop_retry_shift. urgent ready icons wake; prewarm ones do not.
    {
        UiMetal *mr = ui_metal_create(NULL, 64, 32, 1.0f, true);
        if (!mr) { ui_metal_destroy(m); return false; }
        GlyphBudgetWakeProbe rprobe;
        atomic_init(&rprobe.count, 0);
        rprobe.sem = nil;
        ui_metal_set_icon_ready_cb(mr, glyph_budget_wake_cb, &rprobe);
        ui_metal_test_set_drop_retry_base_ns(mr, 10000uLL * 1000000uLL);
        ui_metal_test_schedule_atlas_wake(mr, 30000uLL * 1000000uLL);
        uint64_t g_before = ui_metal_test_atlas_wake_gen(mr);
        bool first_armed = ui_metal_test_sim_onscreen_drop(mr, true, false);
        uint64_t g_first = ui_metal_test_atlas_wake_gen(mr);
        bool earlier = first_armed && g_first == g_before + 1u;
        // Four back-to-back coalesced drops while the 10 s wake is armed keep both gen and shift.
        bool burst_kept = true;
        for (int d = 0; d < 4; d++) {
            bool drop_armed = ui_metal_test_sim_onscreen_drop(mr, true, false);
            burst_kept = burst_kept && drop_armed &&
                         ui_metal_test_atlas_wake_gen(mr) == g_first &&
                         ui_metal_test_drop_retry_shift(mr) == 1u;
        }
        ui_metal_set_icon_ready_cb(mr, NULL, NULL);
        bool cancelled = !ui_metal_test_atlas_wake_armed(mr) &&
                         !ui_metal_test_budget_active_for_live(mr) &&
                         ui_metal_test_atlas_wake_gen(mr) == g_first + 1u;
        ui_metal_set_icon_ready_cb(mr, glyph_budget_wake_cb, &rprobe);
        // shift == 1 (20 s): a 15 s wake must not be replaced.
        ui_metal_test_schedule_atlas_wake(mr, 15000uLL * 1000000uLL);
        uint64_t g15 = ui_metal_test_atlas_wake_gen(mr);
        bool kept_15 = ui_metal_test_sim_onscreen_drop(mr, true, false) &&
                       ui_metal_test_atlas_wake_gen(mr) == g15;
        // shift == 1 (20 s): a 25 s wake must be replaced, proving the burst did not bump shift.
        ui_metal_set_icon_ready_cb(mr, NULL, NULL);
        ui_metal_set_icon_ready_cb(mr, glyph_budget_wake_cb, &rprobe);
        ui_metal_test_schedule_atlas_wake(mr, 25000uLL * 1000000uLL);
        uint64_t g25 = ui_metal_test_atlas_wake_gen(mr);
        bool replaced_25 = ui_metal_test_sim_onscreen_drop(mr, true, false) &&
                           ui_metal_test_atlas_wake_gen(mr) == g25 + 1u;
        ui_metal_set_icon_ready_cb(mr, NULL, NULL);
        // A drop without a callback never arms a wake and must not advance shift either.
        UiMetal *mx = ui_metal_create(NULL, 64, 32, 1.0f, true);
        bool no_cb_ok = false;
        if (mx) {
            ui_metal_test_set_drop_retry_base_ns(mx, 10000uLL * 1000000uLL);
            (void)ui_metal_test_sim_onscreen_drop(mx, true, false);
            (void)ui_metal_test_sim_onscreen_drop(mx, true, false);
            bool shift_zero = ui_metal_test_drop_retry_shift(mx) == 0u;
            ui_metal_set_icon_ready_cb(mx, glyph_budget_wake_cb, &rprobe);
            ui_metal_test_schedule_atlas_wake(mx, 15000uLL * 1000000uLL);
            uint64_t g_mx = ui_metal_test_atlas_wake_gen(mx);
            bool drop_10 = ui_metal_test_sim_onscreen_drop(mx, true, false) &&
                           ui_metal_test_atlas_wake_gen(mx) == g_mx + 1u &&
                           ui_metal_test_drop_retry_shift(mx) == 1u;
            no_cb_ok = shift_zero && drop_10;
            ui_metal_set_icon_ready_cb(mx, NULL, NULL);
            ui_metal_destroy(mx);
        }
        // Offscreen-only reset keeps the wake; the following onscreen reset cancels it.
        CAMetalLayer *layer = [CAMetalLayer layer];
        UiMetal *ml = ui_metal_create((__bridge void *)layer, 64, 32, 1.0f, false);
        bool offscreen_preserved = false;
        if (ml) {
            GlyphBudgetWakeProbe lprobe;
            atomic_init(&lprobe.count, 0);
            lprobe.sem = nil;
            ui_metal_set_icon_ready_cb(ml, glyph_budget_wake_cb, &lprobe);
            ui_metal_test_set_glyph_budget(ml, 2u, 1uLL, false);
            ui_metal_test_schedule_atlas_wake(ml, 30000uLL * 1000000uLL);
            ui_metal_test_mark_atlas_other(ml);
            uint64_t g_off = ui_metal_test_atlas_wake_gen(ml);
            bool off_frame = ui_metal_render_frame(ml, NULL, 0, NULL, 0, NULL, 0, &tr, 1,
                                                   (const uint8_t *)"Hi", 2, NULL, 0, NULL, 0, NULL, 0,
                                                   0.0f, UI_METAL_FRAME_OFFSCREEN) > 0;
            // Offscreen glyph-atlas reset wakes once while keeping the armed 30 s retry timer.
            bool off_kept = off_frame && ui_metal_test_atlas_wake_armed(ml) &&
                            ui_metal_test_atlas_wake_gen(ml) == g_off &&
                            ui_metal_test_immediate_wake_needed(ml) &&
                            atomic_load_explicit(&lprobe.count, memory_order_acquire) == 1;
            ui_metal_test_mark_atlas_other(ml);
            bool on_frame = ui_metal_render_frame(ml, NULL, 0, NULL, 0, NULL, 0, &tr, 1,
                                                  (const uint8_t *)"Hi", 2, NULL, 0, NULL, 0, NULL, 0,
                                                  0.0f, 0u) > 0;
            // The onscreen commit cancels the kept wake once; the wake count stays 1.
            offscreen_preserved = off_kept && on_frame &&
                                  !ui_metal_test_atlas_wake_armed(ml) &&
                                  ui_metal_test_atlas_wake_gen(ml) == g_off + 1u &&
                                  atomic_load_explicit(&lprobe.count, memory_order_acquire) == 1;
            ui_metal_set_icon_ready_cb(ml, NULL, NULL);
            ui_metal_destroy(ml);
        }
        // Prewarm-only ready icons do not wake on drop; an urgent ready icon does.
        UiMetal *mq = ui_metal_create(NULL, 64, 32, 1.0f, true);
        bool ready_ok = false;
        if (mq) {
            GlyphBudgetWakeProbe qprobe;
            atomic_init(&qprobe.count, 0);
            qprobe.sem = nil;
            ui_metal_set_icon_ready_cb(mq, glyph_budget_wake_cb, &qprobe);
            ui_metal_test_set_drop_retry_base_ns(mq, 10000uLL * 1000000uLL);
            ui_metal_test_queue_ready_icon(mq, 1u, false);
            bool prewarm_armed = ui_metal_test_sim_onscreen_drop(mq, false, false);
            bool prewarm_quiet = !prewarm_armed && !ui_metal_test_immediate_wake_needed(mq) &&
                                 ui_metal_test_drop_retry_shift(mq) == 0u;
            ui_metal_test_queue_ready_icon(mq, 2u, true);
            uint64_t gq = ui_metal_test_atlas_wake_gen(mq);
            bool urgent_armed = ui_metal_test_sim_onscreen_drop(mq, false, false);
            bool urgent_woke = urgent_armed &&
                               ui_metal_test_atlas_wake_gen(mq) == gq + 1u &&
                               ui_metal_test_immediate_wake_needed(mq) &&
                               ui_metal_test_drop_retry_shift(mq) == 1u;
            // Promoting an already-ready prewarm icon to urgent (an urgent re-ask of the same key)
            // marks urgent_ready_promoted and wakes a following drop.
            bool promoted_woke = false;
            UiMetal *mp = ui_metal_create(NULL, 64, 32, 1.0f, true);
            if (mp) {
                GlyphBudgetWakeProbe pprobe;
                atomic_init(&pprobe.count, 0);
                pprobe.sem = nil;
                ui_metal_set_icon_ready_cb(mp, glyph_budget_wake_cb, &pprobe);
                ui_metal_test_set_drop_retry_base_ns(mp, 10000uLL * 1000000uLL);
                ui_metal_test_queue_ready_icon(mp, 1u, false);
                bool quiet = !ui_metal_test_sim_onscreen_drop(mp, false, false);
                uint64_t gp = ui_metal_test_atlas_wake_gen(mp);
                bool promoted = ui_metal_test_promote_ready_icon(mp, 1u);
                promoted_woke = quiet && promoted &&
                                ui_metal_test_sim_onscreen_drop(mp, false, false) &&
                                ui_metal_test_atlas_wake_gen(mp) == gp + 1u &&
                                ui_metal_test_immediate_wake_needed(mp);
                ui_metal_set_icon_ready_cb(mp, NULL, NULL);
                ui_metal_destroy(mp);
            }
            ready_ok = prewarm_quiet && urgent_woke && promoted_woke;
            ui_metal_set_icon_ready_cb(mq, NULL, NULL);
            ui_metal_destroy(mq);
        }
        // An icon_atlas_full reset consumed by a frame that then drops still arms a retry wake.
        SmokeNilDrawableLayer *nil_layer = [SmokeNilDrawableLayer layer];
        UiMetal *mf = ui_metal_create((__bridge void *)nil_layer, 64, 32, 1.0f, false);
        bool full_reset_ok = false;
        if (mf) {
            GlyphBudgetWakeProbe fprobe;
            atomic_init(&fprobe.count, 0);
            fprobe.sem = nil;
            ui_metal_set_icon_ready_cb(mf, glyph_budget_wake_cb, &fprobe);
            ui_metal_test_set_drop_retry_base_ns(mf, 10000uLL * 1000000uLL);
            ui_metal_test_mark_icon_atlas_full(mf);
            uint64_t gf = ui_metal_test_atlas_wake_gen(mf);
            uint64_t dropped = ui_metal_render_frame(mf, NULL, 0, NULL, 0, NULL, 0, NULL, 0,
                                                     NULL, 0, NULL, 0, NULL, 0, NULL, 0,
                                                     0.0f, 0u);
            full_reset_ok = dropped == 0u &&
                            ui_metal_test_immediate_wake_needed(mf) &&
                            ui_metal_test_atlas_wake_armed(mf) &&
                            ui_metal_test_atlas_wake_gen(mf) == gf + 1u &&
                            ui_metal_test_drop_retry_shift(mf) == 1u;
            ui_metal_set_icon_ready_cb(mf, NULL, NULL);
            ui_metal_destroy(mf);
        }
        // A text drop burst through SmokeNilDrawableLayer leaves glyph_blit_n > 0, so every
        // dropped frame converts it to ATLAS_RESET_OTHER before nextDrawable returns nil.
        // The pre-commit reset must neither cancel the armed wake nor advance the backoff;
        // the later committing frame resets shift and cancels the wake once.
        bool burst_drop_ok = false;
        {
            SmokeNilDrawableLayer *burst_layer = [SmokeNilDrawableLayer layer];
            UiMetal *mb = ui_metal_create((__bridge void *)burst_layer, 128, 64, 1.0f, false);
            if (mb) {
                GlyphBudgetWakeProbe bprobe;
                atomic_init(&bprobe.count, 0);
                bprobe.sem = nil;
                ui_metal_set_icon_ready_cb(mb, glyph_budget_wake_cb, &bprobe);
                ui_metal_test_set_drop_retry_base_ns(mb, 10000uLL * 1000000uLL);
                TextRun btr;
                memset(&btr, 0, sizeof(btr));
                btr.rect = (blood_f32x4){ 2.0f, 2.0f, 120.0f, 48.0f };
                btr.size_milli = 16u * 16u;
                btr.rgba[0] = btr.rgba[1] = btr.rgba[2] = btr.rgba[3] = 255u;
                btr.byte_len = 2u;
                const uint8_t bh[] = "Hi";
                uint64_t gb0 = ui_metal_test_atlas_wake_gen(mb);
                bool first_drop = ui_metal_render_frame(mb, NULL, 0, NULL, 0, NULL, 0, &btr, 1,
                                                       bh, 2, NULL, 0, NULL, 0, NULL, 0,
                                                       0.0f, 0u) == 0u;
                bool first_ok = first_drop && ui_metal_test_atlas_wake_armed(mb) &&
                                ui_metal_test_atlas_wake_gen(mb) == gb0 + 1u &&
                                ui_metal_test_drop_retry_shift(mb) == 1u &&
                                ui_metal_test_immediate_wake_needed(mb);
                uint64_t gb_first = ui_metal_test_atlas_wake_gen(mb);
                bool burst_drops_ok = true;
                for (int d = 0; d < 4; d++) {
                    bool dropped_d = ui_metal_render_frame(mb, NULL, 0, NULL, 0, NULL, 0, &btr, 1,
                                                           bh, 2, NULL, 0, NULL, 0, NULL, 0,
                                                           0.0f, 0u) == 0u;
                    burst_drops_ok = burst_drops_ok && dropped_d &&
                                     ui_metal_test_atlas_wake_armed(mb) &&
                                     ui_metal_test_atlas_wake_gen(mb) == gb_first &&
                                     ui_metal_test_drop_retry_shift(mb) == 1u;
                }
                burst_layer.allowDrawable = YES;
                bool commit_frame = ui_metal_render_frame(mb, NULL, 0, NULL, 0, NULL, 0, &btr, 1,
                                                          bh, 2, NULL, 0, NULL, 0, NULL, 0,
                                                          0.0f, 0u) > 0u;
                bool commit_ok = commit_frame &&
                                 !ui_metal_test_atlas_wake_armed(mb) &&
                                 ui_metal_test_atlas_wake_gen(mb) == gb_first + 1u &&
                                 ui_metal_test_drop_retry_shift(mb) == 0u &&
                                 atomic_load_explicit(&bprobe.count, memory_order_acquire) == 0;
                burst_drop_ok = first_ok && burst_drops_ok && commit_ok;
                if (!burst_drop_ok) {
                    fprintf(stderr, "glyph_budget failed: burst drop first=%d/%d drops=%d commit=%d armed=%d shift=%u gen=%llu/%llu count=%d\n",
                            first_drop ? 1 : 0, first_ok ? 1 : 0, burst_drops_ok ? 1 : 0,
                            commit_ok ? 1 : 0, ui_metal_test_atlas_wake_armed(mb) ? 1 : 0,
                            (unsigned)ui_metal_test_drop_retry_shift(mb),
                            (unsigned long long)ui_metal_test_atlas_wake_gen(mb),
                            (unsigned long long)(gb_first + 1u),
                            atomic_load(&bprobe.count));
                }
                ui_metal_set_icon_ready_cb(mb, NULL, NULL);
                ui_metal_destroy(mb);
            }
        }
        // A committing frame that wakes immediately for deferred glyphs (with no overflow
        // cooldown) must still cancel an armed retry wake.
        bool wake_cancel_ok = false;
        {
            CAMetalLayer *wake_layer = [CAMetalLayer layer];
            UiMetal *mw = ui_metal_create((__bridge void *)wake_layer, 256, 64, 1.0f, false);
            if (mw) {
                GlyphBudgetWakeProbe wprobe;
                atomic_init(&wprobe.count, 0);
                wprobe.sem = nil;
                ui_metal_set_icon_ready_cb(mw, glyph_budget_wake_cb, &wprobe);
                ui_metal_test_set_glyph_budget(mw, 2u, 1uLL, false);
                TextRun wtr;
                memset(&wtr, 0, sizeof(wtr));
                wtr.rect = (blood_f32x4){ 2.0f, 2.0f, 240.0f, 48.0f };
                wtr.size_milli = 20u * 16u;
                wtr.rgba[0] = wtr.rgba[1] = wtr.rgba[2] = wtr.rgba[3] = 255u;
                wtr.byte_len = 6u;
                const uint8_t wl[] = "ABCDEF";
                ui_metal_test_schedule_atlas_wake(mw, 10000uLL * 1000000uLL);
                uint64_t gw = ui_metal_test_atlas_wake_gen(mw);
                bool wframe = ui_metal_render(mw, NULL, 0, &wtr, 1, wl, 6, NULL, 0, NULL, 0, false, 0) > 0;
                wake_cancel_ok = wframe && ui_metal_test_glyph_budget_short(mw) &&
                                 ui_metal_test_immediate_wake_needed(mw) &&
                                 !ui_metal_test_atlas_wake_armed(mw) &&
                                 ui_metal_test_atlas_wake_gen(mw) == gw + 1u &&
                                 atomic_load_explicit(&wprobe.count, memory_order_acquire) == 1;
                if (!wake_cancel_ok) {
                    fprintf(stderr, "glyph_budget failed: wake cancel frame=%d short=%d immediate=%d armed=%d gen=%llu/%llu count=%d\n",
                            wframe ? 1 : 0, ui_metal_test_glyph_budget_short(mw) ? 1 : 0,
                            ui_metal_test_immediate_wake_needed(mw) ? 1 : 0,
                            ui_metal_test_atlas_wake_armed(mw) ? 1 : 0,
                            (unsigned long long)ui_metal_test_atlas_wake_gen(mw),
                            (unsigned long long)(gw + 1u),
                            atomic_load(&wprobe.count));
                }
                ui_metal_set_icon_ready_cb(mw, NULL, NULL);
                ui_metal_destroy(mw);
            }
        }
        // An idle windowed offscreen reset clears the full atlas and delivers an icon-ready wake
        // while keeping the immediate-wake latch set until a clean onscreen commit clears it.
        // Headless resets stay silent, a missing callback leaves the latch set, and a windowed
        // UI_METAL_FRAME_OFFSCREEN reset wakes immediately without clearing the latch.
        bool idle_reset_ok = false;
        {
            CAMetalLayer *idle_layer = [CAMetalLayer layer];
            UiMetal *mn = ui_metal_create((__bridge void *)idle_layer, 64, 32, 1.0f, false);
            UiMetal *mh = ui_metal_create(NULL, 64, 32, 1.0f, true);
            if (mn && mh) {
                // A real idle offscreen reset with no callback clears the full atlas and leaves
                // the latch set; installing a callback lets a dropped frame arm the retry wake.
                bool before_n = !ui_metal_test_immediate_wake_needed(mn);
                ui_metal_test_mark_async_icon_grow_fail(mn);
                uint8_t null_px[64 * 32 * 4];
                (void)ui_metal_read_pixels(mn, null_px, sizeof(null_px));
                bool null_reset_ok = before_n &&
                                     !ui_metal_test_icon_atlas_full(mn) &&
                                     ui_metal_test_immediate_wake_needed(mn);
                GlyphBudgetWakeProbe nprobe;
                atomic_init(&nprobe.count, 0);
                nprobe.sem = nil;
                ui_metal_set_icon_ready_cb(mn, glyph_budget_wake_cb, &nprobe);
                ui_metal_test_set_drop_retry_base_ns(mn, 10000uLL * 1000000uLL);
                uint64_t g_null = ui_metal_test_atlas_wake_gen(mn);
                bool null_drop_retry = ui_metal_test_sim_onscreen_drop(mn, false, false) &&
                                       ui_metal_test_atlas_wake_armed(mn) &&
                                       ui_metal_test_atlas_wake_gen(mn) == g_null + 1u &&
                                       ui_metal_test_immediate_wake_needed(mn) &&
                                       atomic_load_explicit(&nprobe.count, memory_order_acquire) == 0;
                ui_metal_set_icon_ready_cb(mn, NULL, NULL);
                ui_metal_set_icon_ready_cb(mn, glyph_budget_wake_cb, &nprobe);
                bool null_cb_ok = null_reset_ok && null_drop_retry;

                bool frame_ok = ui_metal_render(mn, NULL, 0, NULL, 0, NULL, 0, NULL, 0,
                                               NULL, 0, false, 0.0f) > 0;
                ui_metal_test_mark_async_icon_grow_fail(mn);
                uint8_t idle_px[64 * 32 * 4];
                (void)ui_metal_read_pixels(mn, idle_px, sizeof(idle_px));
                bool latched_ok = frame_ok &&
                                  atomic_load_explicit(&nprobe.count, memory_order_acquire) == 1 &&
                                  !ui_metal_test_icon_atlas_full(mn) &&
                                  ui_metal_test_immediate_wake_needed(mn);
                bool clean_ok = ui_metal_render(mn, NULL, 0, NULL, 0, NULL, 0, NULL, 0,
                                                NULL, 0, false, 0.0f) > 0 &&
                                !ui_metal_test_immediate_wake_needed(mn) &&
                                atomic_load_explicit(&nprobe.count, memory_order_acquire) == 1;
                bool windowed_wake_ok = latched_ok && clean_ok;

                ui_metal_test_mark_icon_atlas_full(mn);
                bool off_frame = ui_metal_render_frame(mn, NULL, 0, NULL, 0, NULL, 0, NULL, 0,
                                                       NULL, 0, NULL, 0, NULL, 0, NULL, 0,
                                                       0.0f, UI_METAL_FRAME_OFFSCREEN) > 0;
                bool off_latched = off_frame &&
                                   atomic_load_explicit(&nprobe.count, memory_order_acquire) == 2 &&
                                   !ui_metal_test_icon_atlas_full(mn) &&
                                   ui_metal_test_immediate_wake_needed(mn);
                bool off_clean = ui_metal_render(mn, NULL, 0, NULL, 0, NULL, 0, NULL, 0,
                                                 NULL, 0, false, 0.0f) > 0 &&
                                 !ui_metal_test_immediate_wake_needed(mn) &&
                                 atomic_load_explicit(&nprobe.count, memory_order_acquire) == 2;
                bool offscreen_reset_wake_ok = off_latched && off_clean;

                // A windowed offscreen frame that resets the glyph atlas wakes the icon-ready
                // callback once; a clean onscreen commit clears the latch without a second wake.
                ui_metal_test_mark_atlas_other(mn);
                bool glyph_off_frame = ui_metal_render_frame(mn, NULL, 0, NULL, 0, NULL, 0, NULL, 0,
                                                             NULL, 0, NULL, 0, NULL, 0, NULL, 0,
                                                             0.0f, UI_METAL_FRAME_OFFSCREEN) > 0;
                bool glyph_off_latched = glyph_off_frame &&
                                         atomic_load_explicit(&nprobe.count, memory_order_acquire) == 3 &&
                                         ui_metal_test_immediate_wake_needed(mn);
                bool glyph_off_clean = ui_metal_render(mn, NULL, 0, NULL, 0, NULL, 0, NULL, 0,
                                                       NULL, 0, false, 0.0f) > 0 &&
                                       !ui_metal_test_immediate_wake_needed(mn) &&
                                       atomic_load_explicit(&nprobe.count, memory_order_acquire) == 3;
                bool glyph_reset_wake_ok = glyph_off_latched && glyph_off_clean;

                // A drain timeout restores UI_ASYNC_FAIL_ICON_GROW, latches the wake, and wakes once.
                ui_metal_test_set_frame_wait_ns(mn, 1000000uLL);
                ui_metal_test_mark_async_icon_grow_fail(mn);
                bool held_ok = ui_metal_test_take_inflight(mn);
                bool drain_frame = ui_metal_render_frame(mn, NULL, 0, NULL, 0, NULL, 0, NULL, 0,
                                                         NULL, 0, NULL, 0, NULL, 0, NULL, 0,
                                                         0.0f, UI_METAL_FRAME_OFFSCREEN) > 0;
                bool drain_timed_out = held_ok && !drain_frame &&
                                       ui_metal_test_has_async_icon_grow_fail(mn) &&
                                       ui_metal_test_icon_atlas_full(mn) &&
                                       ui_metal_test_immediate_wake_needed(mn) &&
                                       atomic_load_explicit(&nprobe.count, memory_order_acquire) == 4;
                ui_metal_test_release_inflight(mn);
                ui_metal_test_set_frame_wait_ns(mn, 0uLL);
                uint8_t drain_px[64 * 32 * 4];
                (void)ui_metal_read_pixels(mn, drain_px, sizeof(drain_px));
                bool drain_clean = ui_metal_render(mn, NULL, 0, NULL, 0, NULL, 0, NULL, 0,
                                                   NULL, 0, false, 0.0f) > 0 &&
                                   !ui_metal_test_icon_atlas_full(mn) &&
                                   !ui_metal_test_has_async_icon_grow_fail(mn) &&
                                   !ui_metal_test_immediate_wake_needed(mn);
                bool drain_recover_ok = drain_timed_out && drain_clean;
                ui_metal_set_icon_ready_cb(mn, NULL, NULL);

                GlyphBudgetWakeProbe hprobe;
                atomic_init(&hprobe.count, 0);
                hprobe.sem = nil;
                ui_metal_set_icon_ready_cb(mh, glyph_budget_wake_cb, &hprobe);
                ui_metal_test_mark_async_icon_grow_fail(mh);
                uint8_t headless_px[64 * 32 * 4];
                (void)ui_metal_read_pixels(mh, headless_px, sizeof(headless_px));
                bool headless_reset_ok = atomic_load_explicit(&hprobe.count, memory_order_acquire) == 0 &&
                                         !ui_metal_test_icon_atlas_full(mh) &&
                                         !ui_metal_test_immediate_wake_needed(mh);
                // Headless stays quiet on a glyph-atlas reset and on a drain timeout, while the
                // timeout still restores UI_ASYNC_FAIL_ICON_GROW for ensure_offscreen_rendered.
                ui_metal_test_mark_atlas_other(mh);
                bool headless_glyph_frame = ui_metal_render_frame(mh, NULL, 0, NULL, 0, NULL, 0, NULL, 0,
                                                                  NULL, 0, NULL, 0, NULL, 0, NULL, 0,
                                                                  0.0f, UI_METAL_FRAME_OFFSCREEN) > 0;
                ui_metal_test_set_frame_wait_ns(mh, 1000000uLL);
                ui_metal_test_mark_async_icon_grow_fail(mh);
                bool headless_held_ok = ui_metal_test_take_inflight(mh);
                bool headless_drain_frame = ui_metal_render_frame(mh, NULL, 0, NULL, 0, NULL, 0, NULL, 0,
                                                                  NULL, 0, NULL, 0, NULL, 0, NULL, 0,
                                                                  0.0f, UI_METAL_FRAME_OFFSCREEN) > 0;
                bool headless_timeout_ok = headless_glyph_frame && headless_held_ok && !headless_drain_frame &&
                                           ui_metal_test_has_async_icon_grow_fail(mh) &&
                                           ui_metal_test_icon_atlas_full(mh);
                ui_metal_test_release_inflight(mh);
                ui_metal_test_set_frame_wait_ns(mh, 0uLL);
                uint8_t headless_drain_px[64 * 32 * 4];
                (void)ui_metal_read_pixels(mh, headless_drain_px, sizeof(headless_drain_px));
                bool headless_flush = ui_metal_render(mh, NULL, 0, NULL, 0, NULL, 0, NULL, 0,
                                                      NULL, 0, false, 0.0f) > 0 &&
                                      !ui_metal_test_icon_atlas_full(mh) &&
                                      !ui_metal_test_has_async_icon_grow_fail(mh);
                bool headless_quiet_ok = headless_reset_ok && headless_timeout_ok && headless_flush &&
                                         atomic_load_explicit(&hprobe.count, memory_order_acquire) == 0 &&
                                         !ui_metal_test_immediate_wake_needed(mh);
                ui_metal_set_icon_ready_cb(mh, NULL, NULL);

                idle_reset_ok = null_cb_ok && windowed_wake_ok && offscreen_reset_wake_ok &&
                                glyph_reset_wake_ok && drain_recover_ok && headless_quiet_ok;
                if (!idle_reset_ok) {
                    fprintf(stderr, "glyph_budget failed: idle reset null=%d wake=%d off=%d glyph=%d drain=%d count=%d full=%d imm=%d quiet=%d hcount=%d htimeout=%d\n",
                            null_cb_ok ? 1 : 0, windowed_wake_ok ? 1 : 0,
                            offscreen_reset_wake_ok ? 1 : 0, glyph_reset_wake_ok ? 1 : 0,
                            drain_recover_ok ? 1 : 0,
                            atomic_load(&nprobe.count), ui_metal_test_icon_atlas_full(mn) ? 1 : 0,
                            ui_metal_test_immediate_wake_needed(mn) ? 1 : 0,
                            headless_quiet_ok ? 1 : 0, atomic_load(&hprobe.count),
                            headless_timeout_ok ? 1 : 0);
                }
            }
            SmokeNilDrawableLayer *idle_nil = [SmokeNilDrawableLayer layer];
            UiMetal *md = ui_metal_create((__bridge void *)idle_nil, 64, 32, 1.0f, false);
            bool null_drop_ok = false;
            if (md) {
                ui_metal_test_mark_async_icon_grow_fail(md);
                uint8_t drop_px[64 * 32 * 4];
                (void)ui_metal_read_pixels(md, drop_px, sizeof(drop_px));
                bool null_reset_ok = !ui_metal_test_icon_atlas_full(md) &&
                                     ui_metal_test_immediate_wake_needed(md);
                GlyphBudgetWakeProbe dprobe;
                atomic_init(&dprobe.count, 0);
                dprobe.sem = nil;
                ui_metal_set_icon_ready_cb(md, glyph_budget_wake_cb, &dprobe);
                ui_metal_test_set_drop_retry_base_ns(md, 10000uLL * 1000000uLL);
                uint64_t gd = ui_metal_test_atlas_wake_gen(md);
                bool dropped = ui_metal_render_frame(md, NULL, 0, NULL, 0, NULL, 0, NULL, 0,
                                                     NULL, 0, NULL, 0, NULL, 0, NULL, 0,
                                                     0.0f, 0u) == 0u;
                null_drop_ok = null_reset_ok && dropped &&
                               ui_metal_test_atlas_wake_armed(md) &&
                               ui_metal_test_atlas_wake_gen(md) == gd + 1u &&
                               atomic_load_explicit(&dprobe.count, memory_order_acquire) == 0;
                ui_metal_set_icon_ready_cb(md, NULL, NULL);
            }
            idle_reset_ok = idle_reset_ok && null_drop_ok;
            if (!null_drop_ok) {
                fprintf(stderr, "glyph_budget failed: idle null callback drop armed=%d gen=%llu\n",
                        md ? (ui_metal_test_atlas_wake_armed(md) ? 1 : 0) : -1,
                        md ? (unsigned long long)ui_metal_test_atlas_wake_gen(md) : 0uLL);
            }
            if (mn) ui_metal_destroy(mn);
            if (mh) ui_metal_destroy(mh);
            if (md) ui_metal_destroy(md);
        }
        bool drop_ok = earlier && burst_kept && cancelled && kept_15 && replaced_25 &&
                       no_cb_ok && offscreen_preserved && ready_ok && full_reset_ok &&
                       burst_drop_ok && wake_cancel_ok && idle_reset_ok;
        ok = ok && drop_ok;
        if (!drop_ok) {
            fprintf(stderr, "glyph_budget failed: drop backoff earlier=%d burst=%d cancelled=%d kept15=%d replaced25=%d nocb=%d offscreen=%d ready=%d full=%d burstdrop=%d wakecancel=%d idlereset=%d gen=%llu count=%d\n",
                    earlier ? 1 : 0, burst_kept ? 1 : 0, cancelled ? 1 : 0, kept_15 ? 1 : 0,
                    replaced_25 ? 1 : 0, no_cb_ok ? 1 : 0, offscreen_preserved ? 1 : 0,
                    ready_ok ? 1 : 0, full_reset_ok ? 1 : 0,
                    burst_drop_ok ? 1 : 0, wake_cancel_ok ? 1 : 0, idle_reset_ok ? 1 : 0,
                    (unsigned long long)ui_metal_test_atlas_wake_gen(mr),
                    atomic_load(&rprobe.count));
        }
        ui_metal_set_icon_ready_cb(mr, NULL, NULL);
        ui_metal_destroy(mr);
        ok = ok && atomic_load_explicit(&rprobe.count, memory_order_acquire) == 0;
    }

    // 8. Destroy cancels an armed wake timer promptly and runs no callback.
    ui_metal_test_schedule_atlas_wake(m, 10000uLL * 1000000uLL);
    ok = ok && ui_metal_test_atlas_wake_armed(m);
    ui_metal_destroy(m);
    ok = ok && atomic_load_explicit(&probe.count, memory_order_acquire) == 1;

    // 9. Per-frame cold-glyph raster budget: deferred glyphs stay blank for a frame (no tofu), then fill in.
    UiMetal *bg = ui_metal_create(NULL, 256, 64, 1.0f, true);
    if (!bg) return false;
    TextRun bt;
    memset(&bt, 0, sizeof(bt));
    bt.rect = (blood_f32x4){ 2.0f, 2.0f, 240.0f, 48.0f };
    bt.size_milli = 20u * 16u;
    bt.rgba[0] = bt.rgba[1] = bt.rgba[2] = bt.rgba[3] = 255u;
    bt.byte_len = 6u;
    const uint8_t letters[] = "ABCDEF";
    ui_metal_test_set_glyph_budget(bg, 2u, 1uLL, true);
    bool f1 = ui_metal_render(bg, NULL, 0, &bt, 1, letters, 6, NULL, 0, NULL, 0, false, 0) > 0;
    bool ok1 = ui_metal_test_glyph_uploads(bg) == 2u && ui_metal_test_glyph_budget_short(bg) &&
               ui_metal_test_last_emitted_glyphs(bg) == 2u;
    bool f2 = ui_metal_render(bg, NULL, 0, &bt, 1, letters, 6, NULL, 0, NULL, 0, false, 0) > 0;
    bool ok2 = ui_metal_test_glyph_uploads(bg) == 4u && ui_metal_test_glyph_budget_short(bg) &&
               ui_metal_test_last_emitted_glyphs(bg) == 4u;
    bool f3 = ui_metal_render(bg, NULL, 0, &bt, 1, letters, 6, NULL, 0, NULL, 0, false, 0) > 0;
    bool ok3 = ui_metal_test_glyph_uploads(bg) == 6u && !ui_metal_test_glyph_budget_short(bg) &&
               ui_metal_test_last_emitted_glyphs(bg) == 6u;
    bool f4 = ui_metal_render(bg, NULL, 0, &bt, 1, letters, 6, NULL, 0, NULL, 0, false, 0) > 0;
    bool ok4 = ui_metal_test_glyph_uploads(bg) == 6u && !ui_metal_test_glyph_budget_short(bg) &&
               ui_metal_test_last_emitted_glyphs(bg) == 6u;
    ok = ok && f1 && ok1 && f2 && ok2 && f3 && ok3 && f4 && ok4;
    if (!(f1 && ok1 && f2 && ok2 && f3 && ok3 && f4 && ok4)) {
        fprintf(stderr, "glyph_budget failed: frames=%d/%d/%d/%d uploads=%llu short=%d emitted=%u\n",
                f1, f2, f3, f4, (unsigned long long)ui_metal_test_glyph_uploads(bg),
                ui_metal_test_glyph_budget_short(bg) ? 1 : 0, ui_metal_test_last_emitted_glyphs(bg));
    }
    ui_metal_destroy(bg);

    UiMetal *bd = ui_metal_create(NULL, 256, 64, 1.0f, true);
    if (!bd) return false;
    bool fd = ui_metal_render(bd, NULL, 0, &bt, 1, letters, 6, NULL, 0, NULL, 0, false, 0) > 0;
    bool okd = ui_metal_test_glyph_uploads(bd) == 6u && !ui_metal_test_glyph_budget_short(bd) &&
               ui_metal_test_last_emitted_glyphs(bd) == 6u;
    ok = ok && fd && okd;
    if (!(fd && okd)) {
        fprintf(stderr, "glyph_budget default failed: uploads=%llu short=%d emitted=%u\n",
                (unsigned long long)ui_metal_test_glyph_uploads(bd),
                ui_metal_test_glyph_budget_short(bd) ? 1 : 0, ui_metal_test_last_emitted_glyphs(bd));
    }
    ui_metal_destroy(bd);

    // 10. On a real windowed renderer (headless = false), cold-glyph budgeting still runs only
    //     on async onscreen presents, and post-commit wakes/cancels match the present path.
    {
        CAMetalLayer *layer = [CAMetalLayer layer];
        UiMetal *live = ui_metal_create((__bridge void *)layer, 256, 64, 1.0f, false);
        if (!live) return false;
        GlyphBudgetWakeProbe lprobe;
        atomic_init(&lprobe.count, 0);
        lprobe.sem = nil;
        TextRun ltr;
        memset(&ltr, 0, sizeof(ltr));
        ltr.rect = (blood_f32x4){ 2.0f, 2.0f, 240.0f, 48.0f };
        ltr.size_milli = 20u * 16u;
        ltr.rgba[0] = ltr.rgba[1] = ltr.rgba[2] = ltr.rgba[3] = 255u;
        ltr.byte_len = 6u;
        const uint8_t abc[] = "ABCDEF";
        const uint8_t ghi[] = "GHIJKL";
        const uint8_t mno[] = "MNOPQR";
        const uint8_t stu[] = "STUVWX";
        ui_metal_test_set_glyph_budget(live, 2u, 1uLL, false);

        // (a) No icon-ready callback: the budget is off even on an async onscreen frame.
        bool live_a = ui_metal_render(live, NULL, 0, &ltr, 1, abc, 6, NULL, 0, NULL, 0, false, 0) > 0;
        bool live_a_ok = live_a && ui_metal_test_glyph_uploads(live) == 6u &&
                         ui_metal_test_last_emitted_glyphs(live) == 6u &&
                         !ui_metal_test_glyph_budget_short(live);

        // (b) With a callback, an offscreen-only present still emits every glyph.
        ui_metal_set_icon_ready_cb(live, glyph_budget_wake_cb, &lprobe);
        bool live_b = ui_metal_render_frame(live, NULL, 0, NULL, 0, NULL, 0, &ltr, 1, ghi, 6,
                                            NULL, 0, NULL, 0, NULL, 0, 0.0f,
                                            UI_METAL_FRAME_OFFSCREEN) > 0;
        bool live_b_ok = live_b && ui_metal_test_glyph_uploads(live) == 12u &&
                         ui_metal_test_last_emitted_glyphs(live) == 6u &&
                         !ui_metal_test_glyph_budget_short(live);

        // (c) A synchronous onscreen present must not defer cold glyphs either.
        bool live_c = ui_metal_render_frame(live, NULL, 0, NULL, 0, NULL, 0, &ltr, 1, mno, 6,
                                            NULL, 0, NULL, 0, NULL, 0, 0.0f,
                                            UI_METAL_FRAME_SYNC) > 0;
        bool live_c_ok = live_c && ui_metal_test_glyph_uploads(live) == 18u &&
                         ui_metal_test_last_emitted_glyphs(live) == 6u &&
                         !ui_metal_test_glyph_budget_short(live);

        // (c2) With a callback, NO_GLYPH_BUDGET alone (no sync, no offscreen) emits every glyph.
        const uint8_t yz[] = "YZabcd";
        bool live_c2 = ui_metal_render_frame(live, NULL, 0, NULL, 0, NULL, 0, &ltr, 1, yz, 6,
                                             NULL, 0, NULL, 0, NULL, 0, 0.0f,
                                             UI_METAL_FRAME_NO_GLYPH_BUDGET) > 0;
        bool live_c2_ok = live_c2 && ui_metal_test_glyph_uploads(live) == 24u &&
                          ui_metal_test_last_emitted_glyphs(live) == 6u &&
                          !ui_metal_test_glyph_budget_short(live);

        // (d) Seed a nonzero retry shift, then an async onscreen frame that defers glyphs resets
        //     the shift, arms immediate_wake_needed, and fires the wake once.
        ui_metal_test_set_drop_retry_base_ns(live, 10000uLL * 1000000uLL);
        (void)ui_metal_test_sim_onscreen_drop(live, true, false);
        bool seeded_shift = ui_metal_test_drop_retry_shift(live) > 0u;
        ui_metal_set_icon_ready_cb(live, NULL, NULL);
        ui_metal_set_icon_ready_cb(live, glyph_budget_wake_cb, &lprobe);
        int before_d1 = atomic_load_explicit(&lprobe.count, memory_order_acquire);
        bool live_d1 = ui_metal_render(live, NULL, 0, &ltr, 1, stu, 6, NULL, 0, NULL, 0, false, 0) > 0;
        bool live_d1_ok = live_d1 && seeded_shift &&
                          ui_metal_test_glyph_uploads(live) == 26u &&
                          ui_metal_test_last_emitted_glyphs(live) == 2u &&
                          ui_metal_test_glyph_budget_short(live) &&
                          ui_metal_test_drop_retry_shift(live) == 0u &&
                          ui_metal_test_immediate_wake_needed(live) &&
                          atomic_load_explicit(&lprobe.count, memory_order_acquire) == before_d1 + 1;
        bool live_d2 = ui_metal_render(live, NULL, 0, &ltr, 1, stu, 6, NULL, 0, NULL, 0, false, 0) > 0;
        bool live_d2_ok = live_d2 &&
                          ui_metal_test_glyph_uploads(live) == 28u &&
                          ui_metal_test_last_emitted_glyphs(live) == 4u &&
                          ui_metal_test_glyph_budget_short(live) &&
                          ui_metal_test_immediate_wake_needed(live);
        ui_metal_test_schedule_atlas_wake(live, 10000uLL * 1000000uLL);
        bool armed_before_clean = ui_metal_test_atlas_wake_armed(live);
        bool live_d3 = ui_metal_render(live, NULL, 0, &ltr, 1, stu, 6, NULL, 0, NULL, 0, false, 0) > 0;
        bool live_d3_ok = live_d3 && armed_before_clean &&
                          ui_metal_test_glyph_uploads(live) == 30u &&
                          ui_metal_test_last_emitted_glyphs(live) == 6u &&
                          !ui_metal_test_glyph_budget_short(live) &&
                          !ui_metal_test_immediate_wake_needed(live) &&
                          !ui_metal_test_atlas_wake_armed(live);

        // (e) Overflow cooldown schedules a wake instead of firing immediately; a non-overflow
        //     reset then cancels it without restamping the overflow timestamp.
        ui_metal_test_mark_atlas_overflow(live);
        (void)ui_metal_render(live, NULL, 0, NULL, 0, NULL, 0, NULL, 0, NULL, 0, false, 0);
        uint64_t overflow_stamp = ui_metal_test_last_atlas_reset_ns(live);
        int before_e = atomic_load_explicit(&lprobe.count, memory_order_acquire);
        ui_metal_test_mark_atlas_overflow(live);
        bool live_e1 = ui_metal_render(live, NULL, 0, NULL, 0, NULL, 0, NULL, 0, NULL, 0, false, 0) > 0;
        bool live_e1_ok = live_e1 && overflow_stamp != 0uLL &&
                          ui_metal_test_atlas_wake_armed(live) &&
                          atomic_load_explicit(&lprobe.count, memory_order_acquire) == before_e;
        ui_metal_test_mark_atlas_other(live);
        bool live_e2 = ui_metal_render(live, NULL, 0, NULL, 0, NULL, 0, NULL, 0, NULL, 0, false, 0) > 0;
        bool live_e2_ok = live_e2 && !ui_metal_test_atlas_wake_armed(live) &&
                          ui_metal_test_last_atlas_reset_ns(live) == overflow_stamp &&
                          atomic_load_explicit(&lprobe.count, memory_order_acquire) == before_e;

        // (f) A clean onscreen commit wakes when post-pass promotes a ready prewarm icon to urgent.
        ui_metal_set_post_pass(live, promote_ready_post_pass, live);
        int before_f = atomic_load_explicit(&lprobe.count, memory_order_acquire);
        bool live_f = ui_metal_render(live, NULL, 0, NULL, 0, NULL, 0, NULL, 0, NULL, 0, false, 0) > 0;
        ui_metal_set_post_pass(live, NULL, NULL);
        bool live_f_ok = live_f &&
                         atomic_load_explicit(&lprobe.count, memory_order_acquire) == before_f + 1 &&
                         ui_metal_test_immediate_wake_needed(live);

        bool live_ok = live_a_ok && live_b_ok && live_c_ok && live_c2_ok &&
                       live_d1_ok && live_d2_ok && live_d3_ok && live_e1_ok && live_e2_ok && live_f_ok;
        ok = ok && live_ok;
        if (!live_ok) {
            fprintf(stderr, "glyph_budget failed: live a=%d b=%d c=%d c2=%d d1=%d d2=%d d3=%d e1=%d e2=%d f=%d uploads=%llu emitted=%u short=%d shift=%u immediate=%d armed=%d count=%d\n",
                    live_a_ok ? 1 : 0, live_b_ok ? 1 : 0, live_c_ok ? 1 : 0, live_c2_ok ? 1 : 0,
                    live_d1_ok ? 1 : 0, live_d2_ok ? 1 : 0, live_d3_ok ? 1 : 0,
                    live_e1_ok ? 1 : 0, live_e2_ok ? 1 : 0, live_f_ok ? 1 : 0,
                    (unsigned long long)ui_metal_test_glyph_uploads(live),
                    ui_metal_test_last_emitted_glyphs(live),
                    ui_metal_test_glyph_budget_short(live) ? 1 : 0,
                    (unsigned)ui_metal_test_drop_retry_shift(live),
                    ui_metal_test_immediate_wake_needed(live) ? 1 : 0,
                    ui_metal_test_atlas_wake_armed(live) ? 1 : 0,
                    atomic_load(&lprobe.count));
        }
        ui_metal_set_icon_ready_cb(live, NULL, NULL);
        ui_metal_destroy(live);
    }
    return ok;
}
#endif

static bool glyph_frame(UiMetal *m, const TextRun *runs, uint32_t n, const uint8_t *text, size_t len, const char *png, Png *p) {
    ui_metal_render(m, NULL, 0, runs, n, text, len, NULL, 0, NULL, 0, false, 0);
    return ui_metal_save_png(m, png) && load_png(png, p);
}

// Each letter owns a cell: total ink alone would miss holes in a title. A tiny fallback box
// cannot satisfy these thresholds. Small-text pixels must also survive the first big upload.
static bool verify_large_glyphs(const char *png) {
    const uint8_t text[] = "How(jQ|)work";
    bool ok = true;
    for (uint32_t si = 0; si < 3; si++) {
        uint16_t size = (uint16_t[]){76, 200, 512}[si];
        uint32_t cell = size + 48, row = size + 96;
        UiMetal *m = ui_metal_create(NULL, cell * 4, row * 3 + 40, 2, true);
        if (!m) return false;
        TextRun runs[13];
        runs[0] = run(8.125f, 0, 300, 36, 0, sizeof(text) - 1, 16, 0);
        Png small = {0}, big = {0}, shifted = {0};
        bool drawn = glyph_frame(m, runs, 1, text, sizeof(text) - 1, png, &small);
        for (uint32_t i = 0; i < 12; i++) {
            runs[i + 1] = run((i % 4) * cell + 16, 40 + (i / 4) * row, cell - 32, row, i, 1, size, 0);
            if (i & 1) runs[i + 1].align = 0x80; // Exercise the overlay glyph draw as well.
        }
        drawn = glyph_frame(m, runs, 13, text, sizeof(text) - 1, png, &big) && drawn;
        bool ink = drawn;
        if (drawn) {
            for (uint32_t i = 0; i < 12; i++) {
                size_t pixels = lit(&big, (i % 4) * cell, 40 + (i / 4) * row, cell, row);
                if (pixels < (size_t)size * 4) {
                    fprintf(stderr, "large glyph %c at %u pt: only %zu ink pixels\n", text[i], size, pixels);
                    ink = false;
                }
            }
            ink = ink && memcmp(small.px, big.px, small.w * 80 * 4) == 0;
        }
#ifdef UI_METAL_TEST
        uint64_t uploads = ui_metal_test_glyph_uploads(m);
        uint32_t textures = ui_metal_test_large_glyph_count(m);
#endif
        // All these sizes exceed 128 pixels/em. A quarter-pixel move must hit the same bin and
        // still draw at the same integer origin, not add a quarter-pixel twice.
        for (uint32_t i = 1; i < 13; i++) runs[i].rect[0] += 0.125f;
        bool stable = glyph_frame(m, runs, 13, text, sizeof(text) - 1, png, &shifted);
        stable = stable && drawn && big.w == shifted.w && big.h == shifted.h &&
                 memcmp(big.px, shifted.px, big.w * big.h * 4) == 0;
#ifdef UI_METAL_TEST
        stable = stable && uploads == ui_metal_test_glyph_uploads(m) &&
                 textures == ui_metal_test_large_glyph_count(m);
#endif
        printf("large_glyphs: size=%u scale=2 every_glyph=%s small_pixels=%s single_bin=%s\n",
               size, ink ? "ok" : "FAILED", drawn && memcmp(small.px, big.px, small.w * 80 * 4) == 0 ? "ok" : "FAILED", stable ? "ok" : "FAILED");
        ok = ok && ink && stable;
        free(small.px); free(big.px); free(shifted.px);
        ui_metal_destroy(m);
    }

    // More distinct large glyphs than fit, all requested in one frame. The tail must draw a
    // visible box and repeating this overfull frame must neither rebuild nor upload again.
    UiMetal *m = ui_metal_create(NULL, 400, 500, 2, true);
    if (!m) return false;
    TextRun pressure[140];
    for (uint32_t i = 0; i < 140; i++) pressure[i] = run(0, 0, 400, 500, 0, 1, (uint16_t)(200 + i), 0);
    Png first = {0}, again = {0}, box = {0};
    const uint8_t q[] = "Q";
    bool stable = glyph_frame(m, pressure, 140, q, 1, png, &first);
#ifdef UI_METAL_TEST
    uint64_t uploads = ui_metal_test_glyph_uploads(m);
    stable = stable && ui_metal_test_large_glyph_count(m) == 128;
#endif
    for (uint32_t frame = 0; frame < 5; frame++) {
        free(again.px); again = (Png){0};
        bool rendered = glyph_frame(m, pressure, 140, q, 1, png, &again);
        stable = stable && rendered && first.w == again.w && first.h == again.h &&
                 memcmp(first.px, again.px, first.w * first.h * 4) == 0;
#ifdef UI_METAL_TEST
        stable = stable && uploads == ui_metal_test_glyph_uploads(m);
#endif
    }
    bool fallback = glyph_frame(m, &pressure[139], 1, q, 1, png, &box);
    size_t pixels = fallback ? lit(&box, 0, 0, 400, 500) : 0;
    fallback = fallback && pixels > 40 && pixels < 384;
    printf("large_glyphs: pressure=%s fallback=%s ink=%zu\n", stable ? "ok" : "FAILED", fallback ? "ok" : "FAILED", pixels);
    ok = ok && stable && fallback;
    free(first.px); free(again.px); free(box.px);
    ui_metal_destroy(m);

    // A raster taller than the supported path still produces a box, never an empty cache entry.
    // A narrow clip avoids allocating a giant target; width <= 20 disables line truncation.
    m = ui_metal_create(NULL, 80, 2400, 2, true);
    if (!m) return false;
    TextRun huge = run(8, 0, 20, 2400, 0, 1, 2000, 0);
    Png oversized = {0};
    bool visible = glyph_frame(m, &huge, 1, (const uint8_t *)"|", 1, png, &oversized);
    pixels = visible ? lit(&oversized, 0, 0, 80, 2400) : 0;
    visible = visible && pixels > 40 && pixels < 384;
    printf("large_glyphs: oversized=%s ink=%zu\n", visible ? "ok" : "FAILED", pixels);
    free(oversized.px);
    ui_metal_destroy(m);
    return ok && visible;
}

typedef struct {
    uint32_t calls;
    bool     args_ok;
} PostPassProbe;

static void smoke_post_pass(
    void *ctx,
    void *mtl_device,
    void *mtl_cmd_buf,
    void *mtl_target_tex,
    uint32_t w_pt,
    uint32_t h_pt,
    float scale
) {
    PostPassProbe *p = (PostPassProbe *)ctx;
    if (!p) return;
    p->calls++;
    if (!mtl_device || !mtl_cmd_buf || !mtl_target_tex || w_pt != W_PT || h_pt != H_PT || fabsf(scale - 2.0f) > 0.01f) {
        p->args_ok = false;
        return;
    }
    id<MTLDevice> dev = (__bridge id<MTLDevice>)mtl_device;
    id<MTLCommandBuffer> cb = (__bridge id<MTLCommandBuffer>)mtl_cmd_buf;
    id<MTLTexture> tex = (__bridge id<MTLTexture>)mtl_target_tex;
    // Blit a 32x32 px magenta patch at (800, 520) px = (400, 260) pt @ 2x onto the target texture.
    uint8_t patch[32 * 32 * 4];
    for (size_t i = 0; i < 32 * 32; i++) {
        patch[i * 4 + 0] = 240; // B
        patch[i * 4 + 1] = 20;  // G
        patch[i * 4 + 2] = 240; // R
        patch[i * 4 + 3] = 255; // A
    }
    id<MTLBuffer> stage = [dev newBufferWithBytes:patch length:sizeof(patch) options:MTLResourceStorageModeShared];
    id<MTLBlitCommandEncoder> blit = [cb blitCommandEncoder];
    if (stage && blit && tex.width >= 832 && tex.height >= 552) {
        [blit copyFromBuffer:stage
                sourceOffset:0
           sourceBytesPerRow:32 * 4
         sourceBytesPerImage:sizeof(patch)
                  sourceSize:MTLSizeMake(32, 32, 1)
                   toTexture:tex
            destinationSlice:0
            destinationLevel:0
           destinationOrigin:MTLOriginMake(800, 520, 0)];
    }
    [blit endEncoding];
}

typedef struct {
    uint64_t host;
    uint32_t calls;
    uint32_t max_depth;
    uint32_t cur_depth;
    bool     guard_ok;
    int32_t  last_a;
    int32_t  last_b;
} LiveResizeProbe;

static uint64_t smoke_on_live_resize(uint64_t target_host, const HostEvent *ev, uint64_t raw) {
    LiveResizeProbe *p = (LiveResizeProbe *)(uintptr_t)raw;
    if (!p || !ev) return 0u;
    p->calls++;
    p->cur_depth++;
    if (p->cur_depth > p->max_depth) p->max_depth = p->cur_depth;
    if (target_host != p->host || ev->kind != 2u) p->guard_ok = false;
    p->last_a = ev->a;
    p->last_b = ev->b;

    // Re-entrant poll / poll_live inside a live-resize callback must short-circuit to 0;
    // a nested EV_RESIZE post must queue for the next turn rather than re-entering synchronously.
    HostEvent nested[2];
    if (blood_ui_poll(target_host, 0, nested, 2) != 0u) p->guard_ok = false;
    if (blood_ui_poll_live(target_host, 0, nested, 2, smoke_on_live_resize, raw) != 0u) p->guard_ok = false;
    if (p->calls == 1u) {
        if (blood_ui_post_event(target_host, 2u, 0, 260 * 16, 150 * 16) != 1u) p->guard_ok = false;
        if (p->calls != 1u) p->guard_ok = false;
    }

    float w_pt = (float)ev->a / 16.0f;
    float h_pt = (float)ev->b / 16.0f;
    QuadInst qs[2];
    qs[0] = quad(0, 0, w_pt, h_pt, 0.01f, 0.01f, 0.01f);
    qs[0].radii = (blood_f16x4){ 0, 0, 0, 0 };
    // Capsule pill (80x28, r=14) with QUAD_SQUIRCLE (bit 0): sdf_rrect must render a true circular
    // capsule rather than a squared-off p=4.4 box.
    qs[1] = quad(20.0f, 20.0f, 80.0f, 28.0f, 0.1f, 0.9f, 0.3f);
    qs[1].flags = 1u;
    qs[1].radii = (blood_f16x4){ 14, 14, 14, 14 };
    smoke_present_basic(target_host, qs, 2, NULL, 0, NULL, 0, NULL, 0, NULL, 0, 2u | UI_PRESENT_OFFSCREEN, 0);

    p->cur_depth--;
    return 1u;
}

typedef struct {
    uint64_t host;
    bool     ok;
} PosterArg;

static void smoke_close_in_post_pass(
    void *ctx, void *mtl_device, void *mtl_cmd_buf, void *mtl_target_tex,
    uint32_t w_pt, uint32_t h_pt, float scale
) {
    (void)mtl_device; (void)mtl_cmd_buf; (void)mtl_target_tex;
    (void)w_pt; (void)h_pt; (void)scale;
    uint64_t *hp = (uint64_t *)ctx;
    if (hp && *hp != 0uLL) {
        uint64_t h = *hp;
        blood_ui_close(h);
        // Repeat close while deferred is idempotent and borrows reject immediately.
        blood_ui_close(h);
        if (blood_ui_post_event(h, 1u, 0, 0, 0) != 0uLL) *hp = 0uLL;
    }
}

static uint64_t smoke_close_in_live_cb(uint64_t target_host, const HostEvent *ev, uint64_t raw) {
    (void)ev;
    uint32_t *calls = (uint32_t *)(uintptr_t)raw;
    if (calls) (*calls)++;
    blood_ui_close(target_host);
    return 0u;
}

static UiA11yNode make_ax_node(
    uint64_t id, uint64_t parent, uint8_t role, uint8_t flags,
    uint32_t lat, uint32_t llen, uint32_t vat, uint32_t vlen,
    uint32_t pos, uint32_t sz
) {
    return (UiA11yNode){
        .id = id, .parent = parent,
        .x = 0.0f, .y = 0.0f, .w = 40.0f, .h = 20.0f,
        .label_at = lat, .label_len = llen,
        .value_at = vat, .value_len = vlen,
        .pos_in_set = pos, .set_size = sz,
        .role = role, .flags = flags,
    };
}

static bool ax_parent_chain_acyclic(id el, int max_steps) {
    id cur = el;
    for (int i = 0; i < max_steps && cur; i++) {
        cur = [(NSAccessibilityElement *)cur accessibilityParent];
    }
    return cur == nil;
}

typedef struct {
    uint32_t actions[8];
    uint64_t nodes[8];
    uint32_t count;
} SmokeAxActionLog;

static void smoke_ax_record_action(void *ctx, uint32_t action, uint64_t node_id) {
    SmokeAxActionLog *log = (SmokeAxActionLog *)ctx;
    if (log && log->count < 8u) {
        log->actions[log->count] = action;
        log->nodes[log->count] = node_id;
        log->count++;
    }
}

// Removing a row must preserve the identity and order of the other rows, even
// when its parent disappears for one partial update and then arrives late.
static bool verify_a11y_row_updates(void) {
    UiMacA11y *ax = ui_mac_a11y_create(NULL, NULL, NULL);
    if (!ax) return false;
    UiA11yNode tree[] = {
        {.id = 1, .role = UI_A11Y_ROLE_GROUP},
        {.id = 2, .parent = 1, .role = UI_A11Y_ROLE_LIST},
        {.id = 3, .parent = 2, .role = UI_A11Y_ROLE_LIST_ITEM},
        {.id = 4, .parent = 2, .role = UI_A11Y_ROLE_LIST_ITEM, .flags = UI_A11Y_FLAG_SELECTED},
        {.id = 5, .parent = 1, .role = UI_A11Y_ROLE_BUTTON},
        {.id = 6, .role = UI_A11Y_ROLE_GROUP}
    };
    bool ok = ui_mac_a11y_update(ax, tree, 6, NULL, 0, NULL, 0, 4, true);
    NSArray *roots = (__bridge NSArray *)ui_mac_a11y_root_children(ax);
    NSAccessibilityElement *group = roots.firstObject;
    NSArray *children = group.accessibilityChildren;
    NSAccessibilityElement *list = children.firstObject;
    NSAccessibilityElement *button = children.lastObject;
    NSAccessibilityElement *focused = (__bridge id)ui_mac_a11y_focused_element(ax);
    ok = ok && roots.count == 2 && children.count == 2 && list.accessibilityChildren.count == 2 &&
        focused && list.accessibilityChildren.lastObject == focused && focused.accessibilityParent == list;

    // Non-contiguous deletion, duplicate removal, missing id, plus a new row before focus.
    uint64_t gone[] = {6, 3, 3, 99};
    UiA11yNode next[] = {{.id = 7, .parent = 2, .role = UI_A11Y_ROLE_LIST_ITEM}, tree[3]};
    ok = ok && ui_mac_a11y_update(ax, next, 2, gone, 4, NULL, 0, 0, false);
    roots = (__bridge NSArray *)ui_mac_a11y_root_children(ax);
    ok = ok && roots.count == 1 && roots.firstObject == group && group.accessibilityChildren.lastObject == button &&
        list.accessibilityChildren.count == 2 && list.accessibilityChildren.lastObject == focused &&
        ui_mac_a11y_focused_element(ax) == (__bridge void *)focused;
    NSAccessibilityElement *first = list.accessibilityChildren.firstObject;

    uint64_t orphan = 2;
    ok = ok && ui_mac_a11y_update(ax, NULL, 0, &orphan, 1, NULL, 0, 0, false);
    roots = (__bridge NSArray *)ui_mac_a11y_root_children(ax);
    ok = ok && roots.count == 3 && roots[1] == first && roots[2] == focused && !focused.accessibilityParent &&
        list.accessibilityChildren.count == 0 && ![list accessibilityPerformPress];
    ok = ok && ui_mac_a11y_update(ax, &tree[1], 1, NULL, 0, NULL, 0, 0, false);
    roots = (__bridge NSArray *)ui_mac_a11y_root_children(ax);
    NSAccessibilityElement *late = focused.accessibilityParent;
    ok = ok && roots.count == 1 && late && late != list && late.accessibilityParent == group &&
        late.accessibilityChildren.count == 2 && late.accessibilityChildren.firstObject == first &&
        late.accessibilityChildren.lastObject == focused;

    // A complete reordered declaration restores preorder. No duplicate after fallback.
    UiA11yNode full[] = {tree[0], tree[1], tree[3], next[0], tree[4]};
    ok = ok && ui_mac_a11y_update(ax, full, 5, NULL, 0, NULL, 0, 0, false) &&
        group.accessibilityChildren.count == 2 && group.accessibilityChildren.firstObject == late &&
        late.accessibilityChildren.count == 2 && late.accessibilityChildren.firstObject == focused;
    // Replace the focused object with a new generation of the same id.
    uint64_t old = 4;
    ok = ok && [focused isAccessibilitySelected] && [focused isAccessibilityFocused] &&
        ui_mac_a11y_update(ax, full, 5, &old, 1, NULL, 0, 4, true);
    NSAccessibilityElement *replacement = (__bridge id)ui_mac_a11y_focused_element(ax);
    ok = ok && replacement && replacement != focused && [replacement isAccessibilityFocused] &&
        ![focused isAccessibilitySelected] && ![focused isAccessibilityFocused] &&
        ![focused accessibilityPerformPress] && !focused.accessibilityParent;
    uint64_t rest[] = {4, 5, 2, 1, 7};
    ok = ok && ui_mac_a11y_update(ax, NULL, 0, rest, 5, NULL, 0, 0, false) &&
        ui_mac_a11y_node_count(ax) == 0 && !ui_mac_a11y_focused_element(ax) &&
        [(__bridge NSArray *)ui_mac_a11y_root_children(ax) count] == 0 &&
        ![button accessibilityPerformPress] && ![replacement isAccessibilityFocused] &&
        ![replacement accessibilityPerformPress] && group.accessibilityChildren.count == 0 &&
        !ui_mac_a11y_announce(ax, (const uint8_t *)"Hi", 2, true);
    ui_mac_a11y_destroy(ax);
    return ok;
}

// Exercises a11y_mac.m strictly headless (hostView == NULL): declaration order (no hash sort),
// cycle parentId clearing, focus guard on deleted/unknown ids, row count, and single label speech.
static bool verify_a11y_headless(void) {
    @autoreleasepool {
        UiMacA11y *ax = ui_mac_a11y_create(NULL, NULL, NULL);
        if (!ax) return false;
        static const char txt[] = "Flag" "Hello" "Title" "Status" "Online" "Same" "Row";
        const uint8_t *tb = (const uint8_t *)txt;
        uint64_t tl = sizeof(txt) - 1u;

        // 1. Declaration order preserved despite non-monotonic hash-like node IDs.
        UiA11yNode init_nodes[3] = {
            make_ax_node(0x9000uLL, 0uLL, UI_A11Y_ROLE_BUTTON, 0u, 0u, 4u, 0u, 0u, 0u, 0u),
            make_ax_node(0x1000uLL, 0uLL, UI_A11Y_ROLE_LABEL,  0u, 4u, 5u, 0u, 0u, 0u, 0u),
            make_ax_node(0x5000uLL, 0uLL, UI_A11Y_ROLE_HEADING, 0u, 9u, 5u, 0u, 0u, 0u, 0u),
        };
        bool ok = ui_mac_a11y_update(ax, init_nodes, 3u, NULL, 0u, tb, tl, 0x9000uLL, true);
        NSArray<NSAccessibilityElement *> *roots = (__bridge NSArray *)ui_mac_a11y_root_children(ax);
        ok = ok && roots.count == 3
            && [[roots[0] accessibilityIdentifier] isEqualToString:@"0000000000009000"]
            && [[roots[0] accessibilityTitle] isEqualToString:@"Flag"]
            && [roots[0] accessibilityLabel] == nil
            && [roots[0] accessibilityValue] == nil
            && [[roots[1] accessibilityValue] isEqualToString:@"Hello"]
            && [roots[1] accessibilityLabel] == nil
            && [roots[1] accessibilityTitle] == nil
            && [[roots[2] accessibilityRole] isEqualToString:@"AXHeading"]
            && [[roots[2] accessibilityTitle] isEqualToString:@"Title"]
            && [roots[2] accessibilityLabel] == nil
            && [roots[2] accessibilityValue] == nil;

        // 2. Single-node property update preserves its declaration slot (middle stays middle).
        UiA11yNode upd_mid[1] = {
            make_ax_node(0x1000uLL, 0uLL, UI_A11Y_ROLE_LABEL, 0u, 14u, 6u, 20u, 6u, 0u, 0u),
        };
        ok = ok && ui_mac_a11y_update(ax, upd_mid, 1u, NULL, 0u, tb, tl, 0uLL, false);
        roots = (__bridge NSArray *)ui_mac_a11y_root_children(ax);
        ok = ok && roots.count == 3
            && [[roots[0] accessibilityTitle] isEqualToString:@"Flag"]
            && [[roots[1] accessibilityLabel] isEqualToString:@"Status"]
            && [[roots[1] accessibilityValue] isEqualToString:@"Online"]
            && [[roots[2] accessibilityTitle] isEqualToString:@"Title"];

        // 3. Matching label == value speaks only once (for LABEL and BUTTON).
        UiA11yNode dup_speech[3] = {
            make_ax_node(0x1000uLL, 0uLL, UI_A11Y_ROLE_LABEL, 0u, 26u, 4u, 26u, 4u, 0u, 0u),
            make_ax_node(0x9000uLL, 0uLL, UI_A11Y_ROLE_BUTTON, 0u, 0u, 4u, 0u, 4u, 0u, 0u),
            make_ax_node(0x2000uLL, 0uLL, UI_A11Y_ROLE_LIST_ITEM, 0u, 30u, 3u, 0u, 0u, 1u, 19u),
        };
        ok = ok && ui_mac_a11y_update(ax, dup_speech, 3u, NULL, 0u, tb, tl, 0uLL, false);
        roots = (__bridge NSArray *)ui_mac_a11y_root_children(ax);
        // Existing nodes 0x1000 and 0x9000 swapped into slots {0, 1}; 0x5000 stays at 2; new 0x2000 at 3.
        ok = ok && roots.count == 4
            && [roots[0] accessibilityLabel] == nil && [[roots[0] accessibilityValue] isEqualToString:@"Same"]
            && [[roots[1] accessibilityTitle] isEqualToString:@"Flag"] && [roots[1] accessibilityValue] == nil
            && [[roots[2] accessibilityTitle] isEqualToString:@"Title"]
            && [[roots[3] accessibilityLabel] isEqualToString:@"Row"] && [roots[3] accessibilityValue] == nil;

        // 4. Insert new node before existing node in same batch anchors it before that node.
        UiA11yNode ins_before[2] = {
            make_ax_node(0x7000uLL, 0uLL, UI_A11Y_ROLE_HEADING, 0u, 4u, 5u, 0u, 0u, 0u, 0u),
            make_ax_node(0x5000uLL, 0uLL, UI_A11Y_ROLE_HEADING, 0u, 9u, 5u, 0u, 0u, 0u, 0u),
        };
        ok = ok && ui_mac_a11y_update(ax, ins_before, 2u, NULL, 0u, tb, tl, 0uLL, false);
        roots = (__bridge NSArray *)ui_mac_a11y_root_children(ax);
        ok = ok && roots.count == 5
            && [[roots[2] accessibilityTitle] isEqualToString:@"Hello"]
            && [[roots[3] accessibilityTitle] isEqualToString:@"Title"];

        // 5. Focus guard: live focus returns element; unknown/removed focus clears to NULL.
        ok = ok && ui_mac_a11y_focused_element(ax) != NULL;
        ok = ok && ui_mac_a11y_update(ax, NULL, 0u, NULL, 0u, NULL, 0u, 0xDEADBEEFuLL, true);
        ok = ok && ui_mac_a11y_focused_element(ax) == NULL;
        ok = ok && ui_mac_a11y_update(ax, NULL, 0u, NULL, 0u, NULL, 0u, 0x7000uLL, true);
        ok = ok && ui_mac_a11y_focused_element(ax) != NULL;
        uint64_t rem_focus = 0x7000uLL;
        ok = ok && ui_mac_a11y_update(ax, NULL, 0u, &rem_focus, 1u, NULL, 0u, 0uLL, false);
        ok = ok && ui_mac_a11y_focused_element(ax) == NULL;

        // 6. List row count skips leading Heading (set_size == 0) and 64-bit hex IDs format lowercase.
        UiA11yNode list_nodes[4] = {
            make_ax_node(0xA000uLL, 0uLL, UI_A11Y_ROLE_LIST, 0u, 0u, 0u, 0u, 0u, 0u, 0u),
            make_ax_node(0xA001uLL, 0xA000uLL, UI_A11Y_ROLE_HEADING, 0u, 9u, 5u, 0u, 0u, 0u, 0u),
            make_ax_node(0xA002uLL, 0xA000uLL, UI_A11Y_ROLE_LIST_ITEM, 0u, 30u, 3u, 0u, 0u, 3u, 19u),
            make_ax_node(0xFEDCBA9876543210uLL, 0uLL, UI_A11Y_ROLE_BUTTON, 0u, 0u, 4u, 0u, 0u, 0u, 0u),
        };
        ok = ok && ui_mac_a11y_update(ax, list_nodes, 4u, NULL, 0u, tb, tl, 0uLL, false);
        roots = (__bridge NSArray *)ui_mac_a11y_root_children(ax);
        ok = ok && roots.count >= 2
            && [roots[roots.count - 2] accessibilityRowCount] == 19
            && [[roots.lastObject accessibilityIdentifier] isEqualToString:@"fedcba9876543210"];

        ui_mac_a11y_destroy(ax);

        // 7. Parent cycles (2-node, 3-node + lasso, self-loop) clear parentId so accessibilityParent terminates.
        UiMacA11y *cax = ui_mac_a11y_create(NULL, NULL, NULL);
        if (!cax) return false;
        UiA11yNode cyc[7] = {
            make_ax_node(3uLL, 5uLL, UI_A11Y_ROLE_GROUP, 0u, 0u, 0u, 0u, 0u, 0u, 0u),
            make_ax_node(5uLL, 3uLL, UI_A11Y_ROLE_GROUP, 0u, 0u, 0u, 0u, 0u, 0u, 0u),
            make_ax_node(40uLL, 10uLL, UI_A11Y_ROLE_GROUP, 0u, 0u, 0u, 0u, 0u, 0u, 0u),
            make_ax_node(10uLL, 20uLL, UI_A11Y_ROLE_GROUP, 0u, 0u, 0u, 0u, 0u, 0u, 0u),
            make_ax_node(20uLL, 30uLL, UI_A11Y_ROLE_GROUP, 0u, 0u, 0u, 0u, 0u, 0u, 0u),
            make_ax_node(30uLL, 10uLL, UI_A11Y_ROLE_GROUP, 0u, 0u, 0u, 0u, 0u, 0u, 0u),
            make_ax_node(7uLL, 7uLL, UI_A11Y_ROLE_GROUP, 0u, 0u, 0u, 0u, 0u, 0u, 0u),
        };
        ok = ok && ui_mac_a11y_update(cax, cyc, 7u, NULL, 0u, NULL, 0u, 0uLL, false);
        NSArray<NSAccessibilityElement *> *croots = (__bridge NSArray *)ui_mac_a11y_root_children(cax);
        // 3 disjoint cyclic components -> exactly 3 roots; traverse entire tree and verify parent chains end at nil.
        ok = ok && croots.count == 3;
        NSMutableArray<NSAccessibilityElement *> *stack = [croots mutableCopy];
        NSUInteger visited = 0;
        while (stack.count > 0 && visited <= 16) {
            NSAccessibilityElement *cur = stack.lastObject;
            [stack removeLastObject];
            visited++;
            if (!ax_parent_chain_acyclic(cur, 10)) ok = false;
            NSArray *kids = [cur accessibilityChildren];
            if (kids) [stack addObjectsFromArray:kids];
        }
        ok = ok && visited == 7;
        ui_mac_a11y_destroy(cax);

        // 8. Switch accessibilityValue reports @0 (off), @1 (on), and @2 (indeterminate "mixed").
        UiMacA11y *sax = ui_mac_a11y_create(NULL, NULL, NULL);
        if (!sax) return false;
        const uint8_t stb[] = "Allmixed";
        UiA11yNode sw[3] = {
            make_ax_node(1uLL, 0uLL, UI_A11Y_ROLE_SWITCH, 0u, 0u, 3u, 0u, 0u, 0u, 0u),
            make_ax_node(2uLL, 0uLL, UI_A11Y_ROLE_SWITCH, UI_A11Y_FLAG_CHECKED, 0u, 3u, 0u, 0u, 0u, 0u),
            make_ax_node(3uLL, 0uLL, UI_A11Y_ROLE_SWITCH, 0u, 0u, 3u, 3u, 5u, 0u, 0u),
        };
        ok = ok && ui_mac_a11y_update(sax, sw, 3u, NULL, 0u, stb, sizeof(stb) - 1u, 0uLL, false);
        NSArray<NSAccessibilityElement *> *sroots = (__bridge NSArray *)ui_mac_a11y_root_children(sax);
        ok = ok && sroots.count == 3
            && [[sroots[0] accessibilityValue] isEqual:@0]
            && [[sroots[1] accessibilityValue] isEqual:@1]
            && [[sroots[2] accessibilityValue] isEqual:@2];
        // Checked takes precedence if both CHECKED and "mixed" are ever set.
        sw[2].flags = UI_A11Y_FLAG_CHECKED;
        ok = ok && ui_mac_a11y_update(sax, sw, 3u, NULL, 0u, stb, sizeof(stb) - 1u, 0uLL, false);
        ok = ok && [[sroots[2] accessibilityValue] isEqual:@1];
        ui_mac_a11y_destroy(sax);

        // 9. Explicit AXIdentifier, empty AXGroup pruning, TEXT_FIELD label dedup fix,
        //    UI_A11Y_ACT_VOICE emission on focus, and AXCancel on Role.Dialog.
        SmokeAxActionLog log = { 0 };
        NSView *eview = [[NSView alloc] initWithFrame:NSMakeRect(0, 0, 480, 400)];
        UiMacA11y *eax = ui_mac_a11y_create((__bridge void *)eview, smoke_ax_record_action, &log);
        if (!eax) return false;
        // Bytes: [0..6)="Search" [6..16)="btn.launch" [16..27)="nav.sidebar" [27..34)="Sidebar" [34..41)="Confirm" [41..47)="Row 12"
        static const char etxt[] = "Search" "btn.launch" "nav.sidebar" "Sidebar" "Confirm" "Row 12";
        const uint8_t *etb = (const uint8_t *)etxt;
        uint64_t etl = sizeof(etxt) - 1u;

        UiA11yNode enodes[7] = {
            // [0] Empty unlabeled non-interactive AXGroup wrapper (should be ignored: isAccessibilityElement == NO).
            { .id = 0x101uLL, .parent = 0uLL, .x = 0, .y = 0, .w = 200, .h = 100, .role = UI_A11Y_ROLE_GROUP },
            // [1] Child button with explicit AXIdentifier "btn.launch" inside empty group.
            { .id = 0x102uLL, .parent = 0x101uLL, .x = 10, .y = 10, .w = 80, .h = 30,
              .label_at = 34u, .label_len = 7u, .role = UI_A11Y_ROLE_BUTTON, .id_len = 10u, .id_at = 6u },
            // [2] Landmark AXGroup with explicit id "nav.sidebar" and label "Sidebar" (exposed: YES).
            { .id = 0x103uLL, .parent = 0uLL, .x = 220, .y = 0, .w = 100, .h = 200,
              .label_at = 27u, .label_len = 7u, .role = UI_A11Y_ROLE_GROUP, .id_len = 11u, .id_at = 16u },
            // [3] TEXT_FIELD where typed valueText equals labelText ("Search" == "Search"): label MUST NOT be suppressed!
            { .id = 0x104uLL, .parent = 0x101uLL, .x = 10, .y = 50, .w = 140, .h = 28,
              .label_at = 0u, .label_len = 6u, .value_at = 0u, .value_len = 6u, .role = UI_A11Y_ROLE_TEXT_FIELD },
            // [4] Enabled Role.Dialog supporting AXCancel.
            { .id = 0x105uLL, .parent = 0uLL, .x = 0, .y = 220, .w = 160, .h = 100,
              .label_at = 34u, .label_len = 7u, .role = UI_A11Y_ROLE_DIALOG },
            // [5] Disabled Role.Dialog refusing AXCancel.
            { .id = 0x106uLL, .parent = 0uLL, .x = 200, .y = 220, .w = 160, .h = 100,
              .label_at = 34u, .label_len = 7u, .role = UI_A11Y_ROLE_DIALOG, .flags = UI_A11Y_FLAG_DISABLED },
            // [6] Virtualized ListItem row targeted by VoiceOver.
            { .id = 0x107uLL, .parent = 0uLL, .x = 0, .y = 350, .w = 180, .h = 24,
              .label_at = 41u, .label_len = 6u, .pos_in_set = 12u, .set_size = 500u, .role = UI_A11Y_ROLE_LIST_ITEM },
        };
        ok = ok && ui_mac_a11y_update(eax, enodes, 7u, NULL, 0u, etb, etl, 0uLL, false);
        NSArray<NSAccessibilityElement *> *eroots = (__bridge NSArray *)ui_mac_a11y_root_children(eax);
        ok = ok && eroots.count == 5;
        NSAccessibilityElement *empty_grp = eroots[0];
        NSAccessibilityElement *id_btn = [empty_grp accessibilityChildren][0];
        NSAccessibilityElement *tf_dup = [empty_grp accessibilityChildren][1];
        NSAccessibilityElement *landmark_grp = eroots[1];
        NSAccessibilityElement *dlg_ok = eroots[2];
        NSAccessibilityElement *dlg_dis = eroots[3];
        NSAccessibilityElement *row_item = eroots[4];

        // Explicit identifier + fallback to hex when unset.
        ok = ok && [[id_btn accessibilityIdentifier] isEqualToString:@"btn.launch"]
            && [[landmark_grp accessibilityIdentifier] isEqualToString:@"nav.sidebar"]
            && [[landmark_grp accessibilityLabel] isEqualToString:@"Sidebar"]
            && [[tf_dup accessibilityIdentifier] isEqualToString:@"0000000000000104"];

        // Empty AXGroup pruned (isAccessibilityElement == NO), hit-test skips empty group but hits its child button.
        ok = ok && ![empty_grp isAccessibilityElement]
            && [landmark_grp isAccessibilityElement]
            && [id_btn isAccessibilityElement]
            && ui_mac_a11y_hit_test(eax, 20.0f, 20.0f) == (__bridge void *)id_btn
            && ui_mac_a11y_hit_test(eax, 195.0f, 95.0f) == NULL;

        // Focused empty AXGroup becomes exposed while focused and posts AXLayoutChanged
        // on both NO->YES and YES->NO transitions; focus moves between already-exposed
        // elements do NOT post spurious AXLayoutChanged notifications.
#ifdef UI_METAL_TEST
        uint64_t ln0 = ui_mac_a11y_test_layout_notifications(eax);
#endif
        ok = ok && ui_mac_a11y_update(eax, NULL, 0u, NULL, 0u, NULL, 0u, 0x101uLL, true)
            && [empty_grp isAccessibilityElement];
#ifdef UI_METAL_TEST
        uint64_t ln1 = ui_mac_a11y_test_layout_notifications(eax);
        ok = ok && (ln1 == ln0 + 1uLL);
#endif
        ok = ok && ui_mac_a11y_update(eax, NULL, 0u, NULL, 0u, NULL, 0u, 0uLL, true)
            && ![empty_grp isAccessibilityElement];
#ifdef UI_METAL_TEST
        uint64_t ln2 = ui_mac_a11y_test_layout_notifications(eax);
        ok = ok && (ln2 == ln1 + 1uLL);
        ok = ok && ui_mac_a11y_update(eax, NULL, 0u, NULL, 0u, NULL, 0u, 0x102uLL, true)
            && ui_mac_a11y_update(eax, NULL, 0u, NULL, 0u, NULL, 0u, 0x103uLL, true)
            && ui_mac_a11y_update(eax, NULL, 0u, NULL, 0u, NULL, 0u, 0uLL, true)
            && ui_mac_a11y_test_layout_notifications(eax) == ln2;
#endif

        // TEXT_FIELD label is NOT suppressed when valueText equals labelText.
        ok = ok && [[tf_dup accessibilityLabel] isEqualToString:@"Search"]
            && [[tf_dup accessibilityValue] isEqualToString:@"Search"];

        // setAccessibilityFocused:YES emits UI_A11Y_ACT_VOICE (3u) + UI_A11Y_ACT_FOCUS (2u).
        [row_item setAccessibilityFocused:YES];
        ok = ok && log.count == 2u
            && log.actions[0] == UI_A11Y_ACT_VOICE && log.nodes[0] == 0x107uLL
            && log.actions[1] == UI_A11Y_ACT_FOCUS && log.nodes[1] == 0x107uLL;

        // accessibilityPerformCancel: allowed & succeeds ONLY on enabled Role.Dialog.
        ok = ok && [dlg_ok isAccessibilitySelectorAllowed:@selector(accessibilityPerformCancel)]
            && ![dlg_dis isAccessibilitySelectorAllowed:@selector(accessibilityPerformCancel)]
            && ![id_btn isAccessibilitySelectorAllowed:@selector(accessibilityPerformCancel)]
            && ![id_btn accessibilityPerformCancel]
            && ![dlg_dis accessibilityPerformCancel]
            && [dlg_ok accessibilityPerformCancel]
            && log.count == 3u
            && log.actions[2] == UI_A11Y_ACT_CANCEL && log.nodes[2] == 0x105uLL;

        // Clearing explicit id reverts accessibilityIdentifier to lowercase 16-hex fallback.
        enodes[1].id_len = 0u;
        enodes[1].id_at = 0u;
        ok = ok && ui_mac_a11y_update(eax, &enodes[1], 1u, NULL, 0u, etb, etl, 0uLL, false)
            && [[id_btn accessibilityIdentifier] isEqualToString:@"0000000000000102"];

        ui_mac_a11y_destroy(eax);

        // 10. Expanded VoiceOver roles (12..22), AXHeading + level, AXLandmark* subroles, AXTable/AXRow,
        //     AXSwitch vs AXCheckBox, and inline Embed children without contentView duplication.
        _Static_assert(sizeof(UiA11yNode) == 64, "UiA11yNode must remain 64 bytes");
        _Static_assert(UI_A11Y_ROLE_SLIDER == 12u && UI_A11Y_ROLE_SPLITTER == 13u &&
                       UI_A11Y_ROLE_LINK == 14u && UI_A11Y_ROLE_IMAGE == 15u &&
                       UI_A11Y_ROLE_CHECKBOX == 16u && UI_A11Y_ROLE_RADIO == 17u &&
                       UI_A11Y_ROLE_RADIO_GROUP == 18u && UI_A11Y_ROLE_MENU == 19u &&
                       UI_A11Y_ROLE_MENU_ITEM == 20u && UI_A11Y_ROLE_POPUP_BUTTON == 21u &&
                       UI_A11Y_ROLE_PROGRESS == 22u, "role constants 12..22");
        NSView *rview = [[NSView alloc] initWithFrame:NSMakeRect(0, 0, 480, 400)];
        UiMacA11y *rax = ui_mac_a11y_create((__bridge void *)rview, NULL, NULL);
        if (!rax) return false;
        // Bytes: [0..4)="Item" [4..7)="0.5" [7..12)="mixed" [12..19)="Heading" [19..24)="Row 3" [24..29)="0x1p0"
        static const char rtxt[] = "Item" "0.5" "mixed" "Heading" "Row 3" "0x1p0";
        const uint8_t *rtb = (const uint8_t *)rtxt;
        uint64_t rtl = sizeof(rtxt) - 1u;

        UiA11yNode rnodes[35] = {
            // [0..10] Roles 12..22 in exact order
            make_ax_node(0x201uLL, 0uLL, UI_A11Y_ROLE_SLIDER, 0u, 0u, 4u, 4u, 3u, 0u, 0u),
            make_ax_node(0x202uLL, 0uLL, UI_A11Y_ROLE_SPLITTER, 0u, 0u, 4u, 0u, 0u, 0u, 0u),
            make_ax_node(0x203uLL, 0uLL, UI_A11Y_ROLE_LINK, 0u, 0u, 4u, 0u, 0u, 0u, 0u),
            make_ax_node(0x204uLL, 0uLL, UI_A11Y_ROLE_IMAGE, 0u, 0u, 4u, 0u, 0u, 0u, 0u),
            make_ax_node(0x205uLL, 0uLL, UI_A11Y_ROLE_CHECKBOX, UI_A11Y_FLAG_CHECKED, 0u, 4u, 0u, 0u, 0u, 0u),
            make_ax_node(0x206uLL, 0uLL, UI_A11Y_ROLE_RADIO, UI_A11Y_FLAG_SELECTED, 0u, 4u, 0u, 0u, 0u, 0u),
            make_ax_node(0x207uLL, 0uLL, UI_A11Y_ROLE_RADIO_GROUP, 0u, 0u, 4u, 0u, 0u, 0u, 0u),
            make_ax_node(0x208uLL, 0uLL, UI_A11Y_ROLE_MENU, 0u, 0u, 4u, 0u, 0u, 0u, 0u),
            make_ax_node(0x209uLL, 0uLL, UI_A11Y_ROLE_MENU_ITEM, 0u, 0u, 4u, 0u, 0u, 0u, 0u),
            make_ax_node(0x20AuLL, 0uLL, UI_A11Y_ROLE_POPUP_BUTTON, 0u, 0u, 4u, 0u, 0u, 0u, 0u),
            make_ax_node(0x20BuLL, 0uLL, UI_A11Y_ROLE_PROGRESS, 0u, 0u, 4u, 4u, 3u, 0u, 0u),
            // [11] Switch with AXSwitch subrole vs [4] Checkbox with nil subrole
            make_ax_node(0x20CuLL, 0uLL, UI_A11Y_ROLE_SWITCH, UI_A11Y_FLAG_CHECKED, 0u, 4u, 0u, 0u, 0u, 0u),
            // [12..13] Headings: leveled (level 2) and unleveled (level 0)
            make_ax_node(0x20DuLL, 0uLL, UI_A11Y_ROLE_HEADING, 0u, 12u, 7u, 0u, 0u, 2u, 0u),
            make_ax_node(0x20EuLL, 0uLL, UI_A11Y_ROLE_HEADING, 0u, 12u, 7u, 0u, 0u, 0u, 0u),
            // [14..20] All 7 landmark subroles + [21] plain non-landmark group
            make_ax_node(0x20FuLL, 0uLL, UI_A11Y_ROLE_GROUP, 0u, 0u, 4u, 0u, 0u, UI_A11Y_LANDMARK_REGION, 0u),
            make_ax_node(0x210uLL, 0uLL, UI_A11Y_ROLE_GROUP, 0u, 0u, 4u, 0u, 0u, UI_A11Y_LANDMARK_NAVIGATION, 0u),
            make_ax_node(0x211uLL, 0uLL, UI_A11Y_ROLE_GROUP, 0u, 0u, 0u, 0u, 0u, UI_A11Y_LANDMARK_MAIN, 0u),
            make_ax_node(0x212uLL, 0uLL, UI_A11Y_ROLE_GROUP, 0u, 0u, 4u, 0u, 0u, UI_A11Y_LANDMARK_SEARCH, 0u),
            make_ax_node(0x213uLL, 0uLL, UI_A11Y_ROLE_GROUP, 0u, 0u, 4u, 0u, 0u, UI_A11Y_LANDMARK_COMPLEMENTARY, 0u),
            make_ax_node(0x214uLL, 0uLL, UI_A11Y_ROLE_GROUP, 0u, 0u, 4u, 0u, 0u, UI_A11Y_LANDMARK_CONTENT_INFO, 0u),
            make_ax_node(0x215uLL, 0uLL, UI_A11Y_ROLE_GROUP, 0u, 0u, 4u, 0u, 0u, UI_A11Y_LANDMARK_BANNER, 0u),
            make_ax_node(0x216uLL, 0uLL, UI_A11Y_ROLE_GROUP, 0u, 0u, 4u, 0u, 0u, UI_A11Y_LANDMARK_NONE, 0u),
            // [22..25] AXTable (List) with sticky Heading + 2 AXRow items (one selected)
            make_ax_node(0x217uLL, 0uLL, UI_A11Y_ROLE_LIST, 0u, 0u, 4u, 0u, 0u, 0u, 0u),
            make_ax_node(0x218uLL, 0x217uLL, UI_A11Y_ROLE_HEADING, 0u, 12u, 7u, 0u, 0u, 3u, 0u),
            make_ax_node(0x219uLL, 0x217uLL, UI_A11Y_ROLE_LIST_ITEM, 0u, 19u, 5u, 0u, 0u, 3u, 19u),
            make_ax_node(0x21AuLL, 0x217uLL, UI_A11Y_ROLE_LIST_ITEM, UI_A11Y_FLAG_SELECTED, 19u, 5u, 0u, 0u, 4u, 19u),
            // [26..31] Edge cases: unchecked/mixed Checkbox, unselected Radio, hex-float Slider,
            //          Heading with non-zero setSize (guard), title-bearing Link with duplicate value == label
            make_ax_node(0x21BuLL, 0uLL, UI_A11Y_ROLE_CHECKBOX, 0u, 0u, 4u, 0u, 0u, 0u, 0u),
            make_ax_node(0x21CuLL, 0uLL, UI_A11Y_ROLE_CHECKBOX, 0u, 0u, 4u, 7u, 5u, 0u, 0u),
            make_ax_node(0x21DuLL, 0uLL, UI_A11Y_ROLE_RADIO, 0u, 0u, 4u, 0u, 0u, 0u, 0u),
            make_ax_node(0x21EuLL, 0uLL, UI_A11Y_ROLE_SLIDER, 0u, 0u, 4u, 24u, 5u, 0u, 0u),
            make_ax_node(0x21FuLL, 0uLL, UI_A11Y_ROLE_HEADING, 0u, 12u, 7u, 0u, 0u, 2u, 5u),
            make_ax_node(0x220uLL, 0uLL, UI_A11Y_ROLE_LINK, 0u, 0u, 4u, 0u, 4u, 0u, 0u),
            // [32..34] AXTable with pos_in_set == 0 rows to verify fallback accessibilityIndex (0, 1)
            make_ax_node(0x221uLL, 0uLL, UI_A11Y_ROLE_LIST, 0u, 0u, 4u, 0u, 0u, 0u, 0u),
            make_ax_node(0x222uLL, 0x221uLL, UI_A11Y_ROLE_LIST_ITEM, 0u, 19u, 5u, 0u, 0u, 0u, 0u),
            make_ax_node(0x223uLL, 0x221uLL, UI_A11Y_ROLE_LIST_ITEM, 0u, 19u, 5u, 0u, 0u, 0u, 0u),
        };
        ok = ok && ui_mac_a11y_update(rax, rnodes, 35u, NULL, 0u, rtb, rtl, 0uLL, false);
        NSArray<NSAccessibilityElement *> *rroots = (__bridge NSArray *)ui_mac_a11y_root_children(rax);
        ok = ok && rroots.count == 30;
        NSAccessibilityRole expected_roles[11] = {
            NSAccessibilitySliderRole,
            NSAccessibilitySplitterRole,
            NSAccessibilityLinkRole,
            NSAccessibilityImageRole,
            NSAccessibilityCheckBoxRole,
            NSAccessibilityRadioButtonRole,
            NSAccessibilityRadioGroupRole,
            NSAccessibilityMenuRole,
            NSAccessibilityMenuItemRole,
            NSAccessibilityPopUpButtonRole,
            NSAccessibilityProgressIndicatorRole,
        };
        for (NSUInteger i = 0; i < 11; i++) {
            ok = ok && [[rroots[i] accessibilityRole] isEqualToString:expected_roles[i]];
        }
        // Slider/Progress numeric values, hex float rejection, Checkbox vs Switch, Radio states, dup title/value
        ok = ok && [[rroots[0] accessibilityValue] isEqual:@0.5]
            && [rroots[4] accessibilitySubrole] == nil
            && [[rroots[4] accessibilityTitle] isEqualToString:@"Item"]
            && [rroots[4] accessibilityLabel] == nil
            && [[rroots[4] accessibilityValue] isEqual:@1]
            && [[rroots[5] accessibilityTitle] isEqualToString:@"Item"]
            && [rroots[5] accessibilityLabel] == nil
            && [[rroots[5] accessibilityValue] isEqual:@1]
            && [[rroots[10] accessibilityValue] isEqual:@0.5]
            && [[rroots[11] accessibilityRole] isEqualToString:NSAccessibilityCheckBoxRole]
            && [[rroots[11] accessibilitySubrole] isEqualToString:NSAccessibilitySwitchSubrole]
            && [[rroots[11] accessibilityValue] isEqual:@1]
            && [[rroots[23] accessibilityValue] isEqual:@0]
            && [[rroots[24] accessibilityValue] isEqual:@2]
            && [[rroots[25] accessibilityValue] isEqual:@0]
            && [[rroots[26] accessibilityValue] isEqualToString:@"0x1p0"]
            && [rroots[27] accessibilityValue] == nil
            && [[rroots[28] accessibilityTitle] isEqualToString:@"Item"]
            && [rroots[28] accessibilityValue] == nil;
        // Headings rotor: AXHeading + AXTitle + NSNumber level value (only when setSize == 0)
        ok = ok && [[rroots[12] accessibilityRole] isEqualToString:@"AXHeading"]
            && [[rroots[12] accessibilityTitle] isEqualToString:@"Heading"]
            && [rroots[12] accessibilityLabel] == nil
            && [[rroots[12] accessibilityValue] isEqual:@2]
            && [[rroots[13] accessibilityRole] isEqualToString:@"AXHeading"]
            && [[rroots[13] accessibilityTitle] isEqualToString:@"Heading"]
            && [rroots[13] accessibilityValue] == nil;
        // Landmarks rotor: all 7 subroles + unlabeled landmark exposed + plain group nil subrole
        ok = ok && [[rroots[14] accessibilitySubrole] isEqualToString:@"AXLandmarkRegion"]
            && [[rroots[15] accessibilitySubrole] isEqualToString:@"AXLandmarkNavigation"]
            && [[rroots[16] accessibilitySubrole] isEqualToString:@"AXLandmarkMain"]
            && [rroots[16] isAccessibilityElement]
            && [[rroots[17] accessibilitySubrole] isEqualToString:@"AXLandmarkSearch"]
            && [[rroots[18] accessibilitySubrole] isEqualToString:@"AXLandmarkComplementary"]
            && [[rroots[19] accessibilitySubrole] isEqualToString:@"AXLandmarkContentInfo"]
            && [[rroots[20] accessibilitySubrole] isEqualToString:@"AXLandmarkBanner"]
            && [rroots[21] accessibilitySubrole] == nil;
        // List -> AXTable, ListItem -> AXRow with real & fallback accessibilityIndex and no "N of M" roleDescription override
        NSAccessibilityElement *tbl = rroots[22];
        NSArray *tbl_rows = [tbl accessibilityRows];
        NSArray *tbl_sel = [tbl accessibilitySelectedRows];
        NSAccessibilityElement *fb_tbl = rroots[29];
        NSArray *fb_rows = [fb_tbl accessibilityRows];
        ok = ok && [[tbl accessibilityRole] isEqualToString:NSAccessibilityTableRole]
            && [tbl accessibilityRowCount] == 19
            && tbl_rows.count == 2
            && tbl_sel.count == 1
            && tbl_sel[0] == tbl_rows[1]
            && [tbl isAccessibilitySelectorAllowed:@selector(accessibilityRows)]
            && ![rroots[2] isAccessibilitySelectorAllowed:@selector(accessibilityRows)]
            && [[tbl_rows[0] accessibilityRole] isEqualToString:NSAccessibilityRowRole]
            && [[tbl_rows[0] accessibilitySubrole] isEqualToString:NSAccessibilityTableRowSubrole]
            && [tbl_rows[0] accessibilityIndex] == 2
            && [tbl_rows[1] accessibilityIndex] == 3
            && ![[tbl_rows[0] accessibilityRoleDescription] isEqualToString:@"3 of 19"]
            && fb_rows.count == 2
            && [fb_rows[0] accessibilityIndex] == 0
            && [fb_rows[1] accessibilityIndex] == 1;
        // Toggling row selection posts NSAccessibilitySelectedRowsChangedNotification on parent AXTable,
        // and flipping set_size 0 <-> non-0 on a landmark AXGroup posts AXLayoutChanged.
#ifdef UI_METAL_TEST
        uint64_t sr0 = ui_mac_a11y_test_selected_rows_notifications(rax);
        uint64_t gln0 = ui_mac_a11y_test_layout_notifications(rax);
#endif
        NSAccessibilityElement *main_lm = rroots[16];
        UiA11yNode sel_flip[2] = { rnodes[16], rnodes[24] };
        sel_flip[0].set_size = 2u;
        sel_flip[1].flags = UI_A11Y_FLAG_SELECTED;
        ok = ok && ui_mac_a11y_update(rax, sel_flip, 2u, NULL, 0u, rtb, rtl, 0uLL, false)
            && [tbl accessibilitySelectedRows].count == 2
            && [main_lm accessibilitySubrole] == nil;
#ifdef UI_METAL_TEST
        ok = ok && ui_mac_a11y_test_selected_rows_notifications(rax) == sr0 + 1uLL
            && ui_mac_a11y_test_layout_notifications(rax) == gln0 + 1uLL;
#endif
        ui_mac_a11y_destroy(rax);

        // 11. Inline Embed reading order, real NSWindow hit-testing, parent-child AX symmetry,
        //     overlapping embed tie-breaking, and scroll-clipped embed retention.
        Class content_cls = NSClassFromString(@"UiContentView");
        Class metal_cls = NSClassFromString(@"UiMetalView");
        ok = ok && content_cls != Nil && metal_cls != Nil;
        if (ok) {
            NSWindow *win = [[NSWindow alloc] initWithContentRect:NSMakeRect(100, 100, 400, 300)
                                                        styleMask:NSWindowStyleMaskBorderless
                                                          backing:NSBackingStoreBuffered
                                                            defer:NO];
            NSView *content = [[content_cls alloc] initWithFrame:NSMakeRect(0, 0, 400, 300)];
            win.contentView = content;
            NSView *backing = [[NSView alloc] initWithFrame:NSMakeRect(0, 0, 400, 300)];
            NSView *mv = [[metal_cls alloc] initWithFrame:NSMakeRect(0, 0, 400, 300)];
            // Hosted secret field placed in unflipped contentView coords corresponding to
            // Blood rect (20, 40, 200, 32) vertically centered at height 18 -> y_blood=47..65 -> y_unflipped=235..253.
            NSSecureTextField *secret = [[NSSecureTextField alloc] initWithFrame:NSMakeRect(20, 300 - 65, 200, 18)];
            NSView *hidden_sub = [[NSView alloc] initWithFrame:NSMakeRect(20, 300 - 65, 200, 18)];
            hidden_sub.hidden = YES;
            NSScrollView *outside = [[NSScrollView alloc] initWithFrame:NSMakeRect(20, 300 - 260, 200, 40)];
            [content addSubview:backing];
            [content addSubview:mv];
            [content addSubview:secret];
            [content addSubview:hidden_sub];
            [content addSubview:outside];

            UiMacA11y *emax = ui_mac_a11y_create((__bridge void *)mv, NULL, NULL);
            // Embed at (20, 40, 200, 32) + sibling Blood button at (20, 110, 120, 30) outside Embed.
            static const char emtxt[] = "Submit";
            UiA11yNode em_nodes[2] = {
                { .id = 0x901uLL, .parent = 0uLL, .x = 20.0f, .y = 40.0f, .w = 200.0f, .h = 32.0f, .role = UI_A11Y_ROLE_EMBED },
                { .id = 0x902uLL, .parent = 0uLL, .x = 20.0f, .y = 110.0f, .w = 120.0f, .h = 30.0f,
                  .label_at = 0u, .label_len = 6u, .role = UI_A11Y_ROLE_BUTTON },
            };
            ok = ok && emax != NULL && ui_mac_a11y_update(emax, em_nodes, 2u, NULL, 0u, (const uint8_t *)emtxt, 6u, 0uLL, false);

            NSArray<NSAccessibilityElement *> *ero = (__bridge NSArray *)ui_mac_a11y_root_children(emax);
            NSAccessibilityElement *embed_el = ero.count == 2 ? ero[0] : nil;
            NSAccessibilityElement *sib_btn = ero.count == 2 ? ero[1] : nil;
            NSArray *embed_kids = embed_el ? [embed_el accessibilityChildren] : @[];
            NSArray *embed_unignored = NSAccessibilityUnignoredChildren(embed_kids);
            // Parent-child AX symmetry: secret & its cell report embed_el as accessibilityParent.
            ok = ok && embed_kids.count == 1 && embed_kids[0] == secret
                && embed_unignored.count == 1 && embed_unignored[0] == secret.cell
                && [secret accessibilityParent] == embed_el
                && [secret.cell accessibilityParent] == embed_el
                && ui_mac_a11y_claims_view(emax, (__bridge void *)secret)
                && !ui_mac_a11y_claims_view(emax, (__bridge void *)backing)
                && !ui_mac_a11y_claims_view(emax, (__bridge void *)hidden_sub)
                && !ui_mac_a11y_claims_view(emax, (__bridge void *)outside);

            // Real NSWindow screen-coordinate hit-testing:
            // - inside secret -> hits secret or secret.cell
            // - on sibling Blood button -> hits sib_btn (MUST NOT be hijacked by secret!)
            // - on empty space -> NULL (MUST NOT be hijacked by secret!)
            NSPoint pt_secret = [win convertPointToScreen:[mv convertPoint:NSMakePoint(50.0, 56.0) toView:nil]];
            NSPoint pt_btn = [win convertPointToScreen:[mv convertPoint:NSMakePoint(60.0, 125.0) toView:nil]];
            NSPoint pt_empty = [win convertPointToScreen:[mv convertPoint:NSMakePoint(350.0, 280.0) toView:nil]];
            id hit_secret = (__bridge id)ui_mac_a11y_hit_test(emax, (float)pt_secret.x, (float)pt_secret.y);
            id hit_btn = (__bridge id)ui_mac_a11y_hit_test(emax, (float)pt_btn.x, (float)pt_btn.y);
            id hit_empty = (__bridge id)ui_mac_a11y_hit_test(emax, (float)pt_empty.x, (float)pt_empty.y);
            ok = ok && (hit_secret == secret || hit_secret == secret.cell)
                && hit_btn == sib_btn
                && hit_empty == nil;

            // Overlapping embeds: smaller embed wins deterministically, larger does NOT duplicate secret.
            UiA11yNode overlap[2] = {
                { .id = 0x903uLL, .parent = 0uLL, .x = 0.0f, .y = 0.0f, .w = 300.0f, .h = 100.0f, .role = UI_A11Y_ROLE_EMBED },
                em_nodes[0],
            };
            ok = ok && ui_mac_a11y_update(emax, overlap, 2u, NULL, 0u, (const uint8_t *)emtxt, 6u, 0uLL, false);
            NSArray<NSAccessibilityElement *> *ero_ov = (__bridge NSArray *)ui_mac_a11y_root_children(emax);
            NSAccessibilityElement *big_em = nil, *small_em = nil;
            for (NSAccessibilityElement *e in ero_ov) {
                if ([[e accessibilityIdentifier] isEqualToString:@"0000000000000903"]) big_em = e;
                if ([[e accessibilityIdentifier] isEqualToString:@"0000000000000901"]) small_em = e;
            }
            ok = ok && big_em != nil && small_em != nil
                && [small_em accessibilityChildren].count == 1
                && [small_em accessibilityChildren][0] == secret
                && [big_em accessibilityChildren].count == 0
                && [secret accessibilityParent] == small_em;
            uint64_t rem_big = 0x903uLL;
            ok = ok && ui_mac_a11y_update(emax, NULL, 0u, &rem_big, 1u, NULL, 0u, 0uLL, false);

            // Tiny 100x100 centered embed overlapping ~8% of a full-window container must NOT claim it.
            NSScrollView *full_box = [[NSScrollView alloc] initWithFrame:NSMakeRect(0, 0, 400, 300)];
            [content addSubview:full_box];
            UiA11yNode tiny_em = { .id = 0x904uLL, .parent = 0uLL, .x = 150.0f, .y = 100.0f, .w = 100.0f, .h = 100.0f, .role = UI_A11Y_ROLE_EMBED };
            ok = ok && ui_mac_a11y_update(emax, &tiny_em, 1u, NULL, 0u, NULL, 0u, 0uLL, false)
                && !ui_mac_a11y_claims_view(emax, (__bridge void *)full_box);
            uint64_t rem_tiny = 0x904uLL;
            ok = ok && ui_mac_a11y_update(emax, NULL, 0u, &rem_tiny, 1u, NULL, 0u, 0uLL, false);
            [full_box removeFromSuperview];

            // Scroll-clipped embed (10 pt clipped off top: secret y=47..65, embed clipped to y=54..72 -> 11/18 = 61% overlap).
            UiA11yNode clipped_em = em_nodes[0];
            clipped_em.y = 54.0f;
            clipped_em.h = 18.0f;
            ok = ok && ui_mac_a11y_update(emax, &clipped_em, 1u, NULL, 0u, NULL, 0u, 0uLL, false)
                && ui_mac_a11y_claims_view(emax, (__bridge void *)secret)
                && [small_em accessibilityChildren].count == 1
                && [small_em accessibilityChildren][0] == secret;
            // Restore full embed rect.
            ok = ok && ui_mac_a11y_update(emax, &em_nodes[0], 1u, NULL, 0u, NULL, 0u, 0uLL, false);

#ifdef UI_METAL_TEST
            extern void ui_shell_test_set_cursor_view(uint64_t host, void *window_or_null, void *view_or_null, UiMacA11y *a11y_or_null);
            uint64_t sh = blood_ui_open(400, 300, (const uint8_t *)"embed", 5, UI_WINDOW_HEADLESS_DAEMON | UI_WINDOW_SCALE_1X);
            ok = ok && sh != 0uLL;
            if (sh) {
                [(id)content setValue:@(sh) forKey:@"shellHandle"];
                [(id)mv setValue:@(sh) forKey:@"shellHandle"];
                ui_shell_test_set_cursor_view(sh, (__bridge void *)win, (__bridge void *)mv, emax);
                NSArray *content_kids = [content accessibilityChildren];
                ok = ok && ![content_kids containsObject:secret]
                    && ![content_kids containsObject:secret.cell]
                    && [content_kids containsObject:embed_el]
                    && [content_kids containsObject:outside];

                // Removing Embed releases claim AND restores secret/cell accessibilityParent back to win.
                uint64_t rem_em = 0x901uLL;
                ok = ok && ui_mac_a11y_update(emax, NULL, 0u, &rem_em, 1u, NULL, 0u, 0uLL, false)
                    && !ui_mac_a11y_claims_view(emax, (__bridge void *)secret)
                    && [secret accessibilityParent] == win
                    && [secret.cell accessibilityParent] == win
                    && [[content accessibilityChildren] containsObject:secret.cell];

                // Re-add Embed, re-claim, then verify detach restores accessibilityParent back to win.
                ok = ok && ui_mac_a11y_update(emax, &em_nodes[0], 1u, NULL, 0u, NULL, 0u, 0uLL, false)
                    && ui_mac_a11y_claims_view(emax, (__bridge void *)secret)
                    && [secret accessibilityParent] != win;
                ui_mac_a11y_detach(emax);
                ok = ok && [secret accessibilityParent] == win
                    && [secret.cell accessibilityParent] == win;

                // Moving a previously claimed view to a second window refreshes accessibilityParent to win2.
                NSWindow *win2 = [[NSWindow alloc] initWithContentRect:NSMakeRect(200, 200, 300, 200)
                                                             styleMask:NSWindowStyleMaskBorderless
                                                               backing:NSBackingStoreBuffered
                                                                 defer:NO];
                NSView *content2 = [[content_cls alloc] initWithFrame:NSMakeRect(0, 0, 300, 200)];
                win2.contentView = content2;
                [secret removeFromSuperview];
                [content2 addSubview:secret];
                ok = ok && [secret accessibilityParent] == win2
                    && [secret.cell accessibilityParent] == win2;

                ui_shell_test_set_cursor_view(sh, NULL, NULL, NULL);
                blood_ui_close(sh);
            } else {
                ui_mac_a11y_destroy(emax);
            }
#else
            uint64_t rem_em = 0x901uLL;
            ok = ok && ui_mac_a11y_update(emax, NULL, 0u, &rem_em, 1u, NULL, 0u, 0uLL, false)
                && !ui_mac_a11y_claims_view(emax, (__bridge void *)secret)
                && [secret accessibilityParent] == win;
            ui_mac_a11y_destroy(emax);
#endif
        }
        return ok && verify_a11y_row_updates();
    }
}

static void *poster_thread(void *raw) {
    PosterArg *arg = (PosterArg *)raw;
    usleep(5000);
    bool ok = blood_ui_post_event(arg->host, UI_EV_FOCUS, 0, 0, 0) == 1;
    ok = ok && blood_ui_post_event(arg->host, UI_EV_BLUR, 0, 0, 0) == 1;
    ok = ok && blood_ui_post_event(arg->host, 200u, 5u, -42, 1234) == 1;
    ok = ok && blood_ui_post_event(arg->host, 10u, 0, 0, 0) == 1;
    arg->ok = ok;
    return NULL;
}

@protocol SmokeUiWinDelegate <NSWindowDelegate>
@property (nonatomic, assign) uint64_t shellHandle;
@end

@interface SmokeFakeWindow : NSObject
@property (nonatomic, assign) BOOL inLiveResize;
@property (nonatomic, assign) NSWindowStyleMask styleMask;
@end

@implementation SmokeFakeWindow
@end

#ifdef UI_METAL_TEST
extern void ui_shell_test_seed_flags(uint64_t host, uint8_t drag_owner, bool in_live_resize, bool sync_next, bool shadow_dirty);
extern uint32_t ui_shell_test_flags(uint64_t host);
extern uint32_t ui_shell_test_pack_wheel_mods(uint64_t flags, uint64_t phase, uint64_t momentum_phase, bool precise);
extern void ui_shell_test_set_cursor_view(uint64_t host, void *window_or_null, void *view_or_null, UiMacA11y *a11y_or_null);
extern uint32_t ui_shell_test_cursor_kind(uint64_t host);
extern void *ui_shell_test_nscursor(uint32_t kind);
extern bool ui_shell_test_async_wakes(void);
extern bool ui_shell_test_icon_ready_wake(void);
extern bool ui_shell_test_ime_repeat(void);
extern bool ui_shell_test_menu_key_repeat(void);
extern bool ui_shell_test_full_keyboard_access(void);
extern bool ui_shell_test_pointer_down_info(void);
extern bool ui_shell_test_secondary_click(void);
extern bool ui_shell_test_pointer_buttons(void);
extern bool ui_shell_test_selectable_context_menu(void);
extern bool ui_shell_test_wheel_phase(void);
extern bool ui_shell_test_wheel_scale(void);
extern bool ui_shell_test_modal_present_no_glyph_budget(void);
extern uint64_t ui_shell_test_a11y_selected_text_notifications(uint64_t host);
#endif

// Exercises UiWinDelegate's failed full-screen transition callbacks without touching WindowServer.
static bool verify_fullscreen_fail_delegate(void) {
    @autoreleasepool {
        Class cls = NSClassFromString(@"UiWinDelegate");
        if (!cls) return false;
        id<SmokeUiWinDelegate> del = [[cls alloc] init];
        if (![del respondsToSelector:@selector(windowDidFailToEnterFullScreen:)]) return false;
        if (![del respondsToSelector:@selector(windowDidFailToExitFullScreen:)]) return false;

        SmokeFakeWindow *fake = [[SmokeFakeWindow alloc] init];
        NSWindow *win = (NSWindow *)(id)fake;
        NSNotificationCenter *nc = [NSNotificationCenter defaultCenter];
        __block uint32_t enter_n = 0u;
        __block uint32_t exit_n = 0u;
        __block __unsafe_unretained id last_obj = nil;
        __block uint64_t close_on_enter = 0uLL;
        id enter_obs = [nc addObserverForName:@UI_MAC_WINDOW_DID_FAIL_TO_ENTER_FULLSCREEN_NOTIFICATION
                                       object:nil
                                        queue:nil
                                   usingBlock:^(NSNotification *note) {
            enter_n++;
            last_obj = note.object;
            if (close_on_enter != 0uLL) {
                uint64_t target = close_on_enter;
                close_on_enter = 0uLL;
                blood_ui_close(target);
            }
        }];
        id exit_obs = [nc addObserverForName:@UI_MAC_WINDOW_DID_FAIL_TO_EXIT_FULLSCREEN_NOTIFICATION
                                      object:nil
                                       queue:nil
                                  usingBlock:^(NSNotification *note) {
            exit_n++;
            last_obj = note.object;
        }];

        static const char title[] = "FsFail";
        uint64_t h = blood_ui_open(64u, 64u, (const uint8_t *)title, sizeof(title) - 1,
            UI_WINDOW_STANDARD | UI_WINDOW_HEADLESS_DAEMON);
        bool ok = (h != 0uLL);
        if (ok) {
            // Detached delegate (shellHandle == 0) ignores callbacks.
            del.shellHandle = 0uLL;
            [del windowDidFailToEnterFullScreen:win];
            [del windowDidFailToExitFullScreen:win];
            ok = ok && enter_n == 0u && exit_n == 0u;

            // nil window is a safe no-op even when attached.
            del.shellHandle = h;
            id nil_win = nil;
            [del windowDidFailToEnterFullScreen:nil_win];
            [del windowDidFailToExitFullScreen:nil_win];
            ok = ok && enter_n == 0u && exit_n == 0u;

            // Active live resize stays set while drag owner clears and sync/shadow mark dirty.
            fake.inLiveResize = YES;
            fake.styleMask = 0;
#ifdef UI_METAL_TEST
            ui_shell_test_seed_flags(h, 1u, true, false, false);
#endif
            [del windowDidFailToEnterFullScreen:win];
            ok = ok && enter_n == 1u && exit_n == 0u && last_obj == fake;
#ifdef UI_METAL_TEST
            ok = ok && ui_shell_test_flags(h) == (2u | 4u | 8u);
#endif

            // Stale live resize clears when the window is no longer in live resize.
            fake.inLiveResize = NO;
            fake.styleMask = 0;
            last_obj = nil;
#ifdef UI_METAL_TEST
            ui_shell_test_seed_flags(h, 2u, true, false, false);
#endif
            [del windowDidFailToEnterFullScreen:win];
            ok = ok && enter_n == 2u && exit_n == 0u && last_obj == fake;
#ifdef UI_METAL_TEST
            ok = ok && ui_shell_test_flags(h) == (4u | 8u);
#endif

            // Failed exit while still fullscreen clears drag/live-resize and skips shadow_dirty.
            fake.inLiveResize = NO;
            fake.styleMask = NSWindowStyleMaskFullScreen;
            last_obj = nil;
#ifdef UI_METAL_TEST
            ui_shell_test_seed_flags(h, 1u, true, false, false);
#endif
            [del windowDidFailToExitFullScreen:win];
            ok = ok && enter_n == 2u && exit_n == 1u && last_obj == fake;
#ifdef UI_METAL_TEST
            ok = ok && ui_shell_test_flags(h) == 4u;
#endif

            // Observer may close the shell synchronously without deferring or deadlocking.
            close_on_enter = h;
            [del windowDidFailToEnterFullScreen:win];
            ok = ok && enter_n == 3u && close_on_enter == 0uLL
                && blood_ui_post_event(h, 1u, 0, 0, 0) == 0uLL;
            h = 0uLL;

            // Closed shell handle no longer posts notifications.
            [del windowDidFailToExitFullScreen:win];
            ok = ok && exit_n == 1u;
        }
        del.shellHandle = 0uLL;
        if (h != 0uLL) blood_ui_close(h);
        [nc removeObserver:enter_obs];
        [nc removeObserver:exit_obs];
        return ok;
    }
}

// Exercises NSEventPhase -> UI_WHEEL_* bit packing, disjointness from UI_MOD_*, and inbox
// preservation (no coalescing or zero-delta drops across trackpad scroll phase transitions).
static bool verify_scroll_phase_encoding(void) {
    _Static_assert((UI_WHEEL_PHASE_MASK & UI_WHEEL_MOMENTUM_MASK) == 0u, "phase/momentum overlap");
    _Static_assert((UI_WHEEL_PHASE_MASK & UI_WHEEL_PRECISE) == 0u, "phase/precise overlap");
    _Static_assert((UI_WHEEL_MOMENTUM_MASK & UI_WHEEL_PRECISE) == 0u, "momentum/precise overlap");
    _Static_assert(((UI_WHEEL_PHASE_MASK | UI_WHEEL_MOMENTUM_MASK | UI_WHEEL_PRECISE)
        & (UI_MOD_CMD | UI_MOD_SHIFT | UI_MOD_OPT | UI_MOD_CTRL | UI_MOD_REPEAT)) == 0u, "wheel/mod overlap");

    bool ok = true;
#ifdef UI_METAL_TEST
    const NSEventPhase ns_phases[7] = {
        NSEventPhaseNone, NSEventPhaseMayBegin, NSEventPhaseBegan, NSEventPhaseChanged,
        NSEventPhaseStationary, NSEventPhaseEnded, NSEventPhaseCancelled,
    };
    const uint32_t wire_phases[7] = {
        UI_WHEEL_PHASE_NONE, UI_WHEEL_PHASE_MAY_BEGIN, UI_WHEEL_PHASE_BEGAN, UI_WHEEL_PHASE_CHANGED,
        UI_WHEEL_PHASE_STATIONARY, UI_WHEEL_PHASE_ENDED, UI_WHEEL_PHASE_CANCELLED,
    };
    const NSEventModifierFlags ns_mods[4] = {
        NSEventModifierFlagCommand, NSEventModifierFlagShift,
        NSEventModifierFlagOption, NSEventModifierFlagControl,
    };
    const uint32_t all_used = UI_MOD_CMD | UI_MOD_SHIFT | UI_MOD_OPT | UI_MOD_CTRL
        | UI_WHEEL_PHASE_MASK | UI_WHEEL_MOMENTUM_MASK | UI_WHEEL_PRECISE;
    for (int pi = 0; pi < 7 && ok; pi++) {
        for (int mi = 0; mi < 7 && ok; mi++) {
            for (int pr = 0; pr < 2 && ok; pr++) {
                for (uint32_t mb = 0u; mb < 16u && ok; mb++) {
                    NSEventModifierFlags flags = 0;
                    for (uint32_t b = 0u; b < 4u; b++) {
                        if ((mb & (1u << b)) != 0u) flags |= ns_mods[b];
                    }
                    uint32_t packed = ui_shell_test_pack_wheel_mods(
                        (uint64_t)flags, (uint64_t)ns_phases[pi], (uint64_t)ns_phases[mi], pr != 0
                    );
                    uint32_t want = mb
                        | (wire_phases[pi] << UI_WHEEL_PHASE_SHIFT)
                        | (wire_phases[mi] << UI_WHEEL_MOMENTUM_SHIFT)
                        | (pr != 0 ? UI_WHEEL_PRECISE : 0u);
                    ok = ok && packed == want && (packed & ~all_used) == 0u;
                }
            }
        }
    }
    // Unknown future phase bit maps to None; multi-bit NS_OPTIONS masks prefer terminal phases.
    ok = ok && ui_shell_test_pack_wheel_mods(0uLL, (1uLL << 12), (1uLL << 15), false) == 0u;
    ok = ok && ((ui_shell_test_pack_wheel_mods(0uLL, NSEventPhaseEnded | NSEventPhaseChanged, 0uLL, false)
        & UI_WHEEL_PHASE_MASK) >> UI_WHEEL_PHASE_SHIFT) == UI_WHEEL_PHASE_ENDED;
    ok = ok && ((ui_shell_test_pack_wheel_mods(0uLL, NSEventPhaseCancelled | NSEventPhaseEnded, 0uLL, false)
        & UI_WHEEL_PHASE_MASK) >> UI_WHEEL_PHASE_SHIFT) == UI_WHEEL_PHASE_CANCELLED;
#endif

    static const char stitle[] = "ScrollPhase";
    uint64_t hs = blood_ui_open(64u, 64u, (const uint8_t *)stitle, sizeof(stitle) - 1,
        UI_WINDOW_STANDARD | UI_WINDOW_HEADLESS_DAEMON);
    if (!hs) return false;
    const uint32_t mods_seq[7] = {
        (UI_WHEEL_PHASE_MAY_BEGIN << UI_WHEEL_PHASE_SHIFT) | UI_WHEEL_PRECISE,
        (UI_WHEEL_PHASE_BEGAN << UI_WHEEL_PHASE_SHIFT) | UI_WHEEL_PRECISE | UI_MOD_SHIFT,
        (UI_WHEEL_PHASE_CHANGED << UI_WHEEL_PHASE_SHIFT) | UI_WHEEL_PRECISE | UI_MOD_SHIFT,
        (UI_WHEEL_PHASE_CHANGED << UI_WHEEL_PHASE_SHIFT) | UI_WHEEL_PRECISE | UI_MOD_SHIFT,
        (UI_WHEEL_PHASE_ENDED << UI_WHEEL_PHASE_SHIFT) | UI_WHEEL_PRECISE,
        (UI_WHEEL_PHASE_BEGAN << UI_WHEEL_MOMENTUM_SHIFT) | UI_WHEEL_PRECISE | UI_MOD_CMD,
        (UI_WHEEL_PHASE_CANCELLED << UI_WHEEL_PHASE_SHIFT) | UI_WHEEL_PRECISE,
    };
    const int32_t dy_seq[7] = { 0, -16, -32, -8, 0, -24, 0 };
    for (int i = 0; i < 7 && ok; i++) {
        ok = ok && blood_ui_post_event(hs, 6u, mods_seq[i], 0, dy_seq[i]) == 1uLL;
    }
    HostEvent got[8] = { 0 };
    uint64_t n = blood_ui_poll(hs, 0, got, 8);
    ok = ok && n == 7uLL;
    for (int i = 0; i < 7 && ok; i++) {
        ok = ok && got[i].kind == 6u && got[i].mods == mods_seq[i] && got[i].a == 0 && got[i].b == dy_seq[i];
    }
    blood_ui_close(hs);
    return ok;
}

@interface SmokeFakeCursorWindow : NSObject
@property (nonatomic, assign) uint32_t invalidations;
@property (nonatomic, unsafe_unretained) id lastView;
- (void)invalidateCursorRectsForView:(NSView *)view;
@end

@implementation SmokeFakeCursorWindow
- (void)invalidateCursorRectsForView:(NSView *)view {
    self.invalidations++;
    self.lastView = view;
}
@end

@interface SmokeFakeCursorView : NSView
@property (nonatomic, strong) SmokeFakeCursorWindow *fakeWindow;
@property (nonatomic, assign) NSRect fakeVisibleRect;
@property (nonatomic, assign) uint32_t rectCount;
@property (nonatomic, assign) NSRect lastRect;
@property (nonatomic, unsafe_unretained) NSCursor *lastCursor;
- (void)clearRecordedRects;
@end

@implementation SmokeFakeCursorView
- (BOOL)isFlipped { return YES; }
- (NSWindow *)window { return (NSWindow *)(id)self.fakeWindow; }
- (NSRect)visibleRect { return self.fakeVisibleRect; }
- (void)clearRecordedRects {
    self.rectCount = 0u;
    self.lastRect = NSZeroRect;
    self.lastCursor = nil;
}
- (void)addCursorRect:(NSRect)rect cursor:(NSCursor *)object {
    self.rectCount++;
    self.lastRect = rect;
    self.lastCursor = object;
}
@end

#ifdef UI_METAL_TEST
typedef struct {
    __unsafe_unretained SmokeFakeCursorWindow *win;
    NSRect visible;
    uint32_t rect_count;
    NSRect last_rect;
    __unsafe_unretained NSCursor *last_cursor;
} SmokeMetalCursorProbe;

static SmokeMetalCursorProbe g_smoke_mv_probe;

static id smoke_mv_window(id self, SEL _cmd) {
    (void)self; (void)_cmd;
    return g_smoke_mv_probe.win;
}

static NSRect smoke_mv_visible_rect(id self, SEL _cmd) {
    (void)self; (void)_cmd;
    return g_smoke_mv_probe.visible;
}

static void smoke_mv_add_cursor_rect(id self, SEL _cmd, NSRect rect, NSCursor *cursor) {
    (void)self; (void)_cmd;
    g_smoke_mv_probe.rect_count++;
    g_smoke_mv_probe.last_rect = rect;
    g_smoke_mv_probe.last_cursor = cursor;
}

static void smoke_mv_discard_cursor_rects(id self, SEL _cmd) {
    (void)self; (void)_cmd;
}

@interface NSView (SmokeCursorMetalHandle)
@property (nonatomic, assign) uint64_t shellHandle;
@end

static Class smoke_cursor_metal_view_class(void) {
    static Class sub = Nil;
    if (sub) return sub;
    Class base = NSClassFromString(@"UiMetalView");
    if (!base) return Nil;
    Class cls = objc_allocateClassPair(base, "SmokeCursorMetalView", 0);
    if (!cls) return NSClassFromString(@"SmokeCursorMetalView");
    class_addMethod(cls, @selector(window), (IMP)smoke_mv_window, "@@:");
    class_addMethod(cls, @selector(visibleRect), (IMP)smoke_mv_visible_rect, "{CGRect={CGPoint=dd}{CGSize=dd}}@:");
    class_addMethod(cls, @selector(addCursorRect:cursor:), (IMP)smoke_mv_add_cursor_rect, "v@:{CGRect={CGPoint=dd}{CGSize=dd}}@");
    class_addMethod(cls, @selector(discardCursorRects), (IMP)smoke_mv_discard_cursor_rects, "v@:");
    objc_registerClassPair(cls);
    sub = cls;
    return sub;
}

typedef struct {
    uint64_t host;
    uint32_t kind;
    uint64_t rc;
} CursorThreadArg;

static void *cursor_setter_thread(void *raw) {
    CursorThreadArg *arg = (CursorThreadArg *)raw;
    arg->rc = blood_ui_set_cursor(arg->host, arg->kind);
    return NULL;
}

static Class smoke_cursor_overlay_view_class(void) {
    static Class sub = Nil;
    if (sub) return sub;
    Class base = NSClassFromString(@"UiOverlayMetalView");
    if (!base) return Nil;
    Class cls = objc_allocateClassPair(base, "SmokeCursorOverlayView", 0);
    if (!cls) return NSClassFromString(@"SmokeCursorOverlayView");
    class_addMethod(cls, @selector(addCursorRect:cursor:), (IMP)smoke_mv_add_cursor_rect, "v@:{CGRect={CGPoint=dd}{CGSize=dd}}@");
    class_addMethod(cls, @selector(discardCursorRects), (IMP)smoke_mv_discard_cursor_rects, "v@:");
    objc_registerClassPair(cls);
    sub = cls;
    return sub;
}

typedef struct {
    uint64_t host;
    ClipRect rect;
    uint64_t count;
    uint64_t blocking_len;
    uint64_t rc;
} OverlayThreadArg;

static void *overlay_setter_thread(void *raw) {
    OverlayThreadArg *arg = (OverlayThreadArg *)raw;
    arg->rc = blood_ui_set_overlay_hits(arg->host, arg->count > 0uLL ? &arg->rect : NULL, arg->count, arg->blocking_len);
    return NULL;
}

void ui_shell_test_set_overlay_view(uint64_t host, void *overlay_or_null);
uint32_t ui_shell_test_overlay_state(uint64_t host);
bool ui_shell_test_overlay_blocks_view(uint64_t host, bool overlay_active, void *view_or_null);
bool ui_shell_test_sync_overlay(uint64_t host, void *root_or_null, void *metal_view_or_null, bool want_ov, void **out_overlay);
#endif

static UiA11yNode make_ax_box(uint64_t id, uint64_t parent, uint8_t role, uint8_t flags,
                              float x, float y, float w, float h) {
    return (UiA11yNode){
        .id = id, .parent = parent,
        .x = x, .y = y, .w = w, .h = h,
        .role = role, .flags = flags,
    };
}

// Exercises pointer cursor mapping, idempotency, UiMetalView resetCursorRects/cursorUpdate:,
// and a11y_mac cursor-rect churn filtering without touching WindowServer.
static bool verify_pointer_cursor_and_a11y_rects(void) {
    @autoreleasepool {
        bool ok = true;

        // 1. a11y_mac quantized visible cursor-rect churn filtering.
        SmokeFakeCursorWindow *win = [[SmokeFakeCursorWindow alloc] init];
        SmokeFakeCursorView *view = [[SmokeFakeCursorView alloc] initWithFrame:NSMakeRect(0, 0, 200, 100)];
        view.fakeWindow = nil;
        view.fakeVisibleRect = NSMakeRect(0, 0, 200, 100);
        UiMacA11y *ax = ui_mac_a11y_create((__bridge void *)view, NULL, NULL);
        if (!ax) return false;

        // Detached (window == nil) never invalidates, and when a window attaches later it starts fresh.
        UiA11yNode field = make_ax_box(10, 0, UI_A11Y_ROLE_TEXT_FIELD, 0u, 10.0f, 20.0f, 80.0f, 24.0f);
        ok = ok && ui_mac_a11y_update(ax, &field, 1, NULL, 0, NULL, 0, 0, false);
        ok = ok && win.invalidations == 0u;
        uint64_t rem10 = 10;
        ok = ok && ui_mac_a11y_update(ax, NULL, 0, &rem10, 1, NULL, 0, 0, false);
        ok = ok && win.invalidations == 0u;

        view.fakeWindow = win;
        // Non-field, empty field, off-screen field, off-screen move, disabled field: 0 invalidations.
        UiA11yNode noise[] = {
            make_ax_box(1, 0, UI_A11Y_ROLE_GROUP, 0u, 0.0f, 0.0f, 200.0f, 100.0f),
            make_ax_box(2, 1, UI_A11Y_ROLE_BUTTON, 0u, 5.0f, 5.0f, 40.0f, 20.0f),
            make_ax_box(3, 1, UI_A11Y_ROLE_TEXT_FIELD, 0u, 10.0f, 10.0f, 0.0f, 20.0f),
            make_ax_box(4, 1, UI_A11Y_ROLE_TEXT_FIELD, 0u, 10.0f, -100.0f, 80.0f, 20.0f),
            make_ax_box(5, 1, UI_A11Y_ROLE_TEXT_FIELD, UI_A11Y_FLAG_DISABLED, 10.0f, 50.0f, 80.0f, 20.0f),
        };
        ok = ok && ui_mac_a11y_update(ax, noise, 5, NULL, 0, NULL, 0, 0, false);
        ok = ok && win.invalidations == 0u;

        UiA11yNode off_moved = make_ax_box(4, 1, UI_A11Y_ROLE_TEXT_FIELD, 0u, 10.0f, -200.0f, 80.0f, 20.0f);
        ok = ok && ui_mac_a11y_update(ax, &off_moved, 1, NULL, 0, NULL, 0, 0, false);
        ok = ok && win.invalidations == 0u;

        // Visible enabled field added: 1 invalidation.
        UiA11yNode vis = make_ax_box(6, 1, UI_A11Y_ROLE_TEXT_FIELD, 0u, 10.0f, 20.0f, 80.0f, 24.0f);
        ok = ok && ui_mac_a11y_update(ax, &vis, 1, NULL, 0, NULL, 0, 0, false);
        ok = ok && win.invalidations == 1u && win.lastView == view;

        // Repeat identical rect with label/flag (non-disabled) changes: still 1 invalidation.
        const uint8_t txt[] = "hello";
        UiA11yNode vis_meta = make_ax_box(6, 1, UI_A11Y_ROLE_TEXT_FIELD, UI_A11Y_FLAG_SELECTED | UI_A11Y_FLAG_CHECKED,
                                          10.0f, 20.0f, 80.0f, 24.0f);
        vis_meta.value_at = 0u;
        vis_meta.value_len = 5u;
        ok = ok && ui_mac_a11y_update(ax, &vis_meta, 1, NULL, 0, txt, 5, 0, false);
        ok = ok && win.invalidations == 1u;

        // Sub-pixel jitter snapping to the exact same integral rect (10, 20, 80, 24): still 1.
        UiA11yNode vis_jitter = make_ax_box(6, 1, UI_A11Y_ROLE_TEXT_FIELD, 0u, 10.1f, 20.2f, 80.0f, 23.9f);
        ok = ok && ui_mac_a11y_update(ax, &vis_jitter, 1, NULL, 0, NULL, 0, 0, false);
        ok = ok && win.invalidations == 1u;

        // Unrelated sibling button move: still 1.
        UiA11yNode btn_moved = make_ax_box(2, 1, UI_A11Y_ROLE_BUTTON, 0u, 12.0f, 5.0f, 40.0f, 20.0f);
        ok = ok && ui_mac_a11y_update(ax, &btn_moved, 1, NULL, 0, NULL, 0, 0, false);
        ok = ok && win.invalidations == 1u;

        // Visible move by 4pt: 2 invalidations.
        UiA11yNode vis_moved = make_ax_box(6, 1, UI_A11Y_ROLE_TEXT_FIELD, 0u, 14.0f, 20.0f, 80.0f, 24.0f);
        ok = ok && ui_mac_a11y_update(ax, &vis_moved, 1, NULL, 0, NULL, 0, 0, false);
        ok = ok && win.invalidations == 2u;

        // Explicit cursor override suppresses invalidations while fields move/are added.
        ui_mac_a11y_set_cursor_override(ax, true);
        UiA11yNode ov_nodes[] = {
            make_ax_box(6, 1, UI_A11Y_ROLE_TEXT_FIELD, 0u, 30.0f, 20.0f, 80.0f, 24.0f),
            make_ax_box(7, 1, UI_A11Y_ROLE_TEXT_FIELD, 0u, 30.0f, 60.0f, 60.0f, 20.0f),
        };
        ok = ok && ui_mac_a11y_update(ax, ov_nodes, 2, NULL, 0, NULL, 0, 0, false);
        ok = ok && win.invalidations == 2u;

        // Clearing override + syncing snapshots the new rects without bumping invalidations.
        ui_mac_a11y_set_cursor_override(ax, false);
        ui_mac_a11y_sync_cursor_rects(ax);
        ok = ok && win.invalidations == 2u;
        ok = ok && ui_mac_a11y_update(ax, ov_nodes, 2, NULL, 0, NULL, 0, 0, false);
        ok = ok && win.invalidations == 2u;

        [view clearRecordedRects];
        ui_mac_a11y_reset_cursor_rects(ax);
        ok = ok && view.rectCount == 2u && view.lastCursor == [NSCursor IBeamCursor]
            && NSEqualRects(view.lastRect, NSMakeRect(30, 60, 60, 20));

        // Parent group scroll shifts child fields visibly: 3 invalidations.
        UiA11yNode grp_moved = make_ax_box(1, 0, UI_A11Y_ROLE_GROUP, 0u, 0.0f, 10.0f, 200.0f, 100.0f);
        ok = ok && ui_mac_a11y_update(ax, &grp_moved, 1, NULL, 0, NULL, 0, 0, false);
        ok = ok && win.invalidations == 3u;

        // Disabling a visible field invalidates (4); removing the disabled field does not (still 4).
        UiA11yNode f7_dis = make_ax_box(7, 1, UI_A11Y_ROLE_TEXT_FIELD, UI_A11Y_FLAG_DISABLED, 30.0f, 60.0f, 60.0f, 20.0f);
        ok = ok && ui_mac_a11y_update(ax, &f7_dis, 1, NULL, 0, NULL, 0, 0, false);
        ok = ok && win.invalidations == 4u;
        uint64_t rem7 = 7;
        ok = ok && ui_mac_a11y_update(ax, NULL, 0, &rem7, 1, NULL, 0, 0, false);
        ok = ok && win.invalidations == 4u;

        // Removing the remaining visible field invalidates (5).
        uint64_t rem6 = 6;
        ok = ok && ui_mac_a11y_update(ax, NULL, 0, &rem6, 1, NULL, 0, 0, false);
        ok = ok && win.invalidations == 5u;

        ui_mac_a11y_destroy(ax);
        view.fakeWindow = nil;

#ifdef UI_METAL_TEST
        // 2. NSCursor mapping, invalid-value rejection/clamping, idempotency, and UiMetalView resetCursorRects.
        ok = ok && ui_shell_test_nscursor(UI_CURSOR_DEFAULT) == (__bridge void *)[NSCursor arrowCursor];
        ok = ok && ui_shell_test_nscursor(UI_CURSOR_POINTER) == (__bridge void *)[NSCursor pointingHandCursor];
        ok = ok && ui_shell_test_nscursor(UI_CURSOR_TEXT) == (__bridge void *)[NSCursor IBeamCursor];
        ok = ok && ui_shell_test_nscursor(UI_CURSOR_RESIZE_EW) == (__bridge void *)[NSCursor resizeLeftRightCursor];
        ok = ok && ui_shell_test_nscursor(UI_CURSOR_RESIZE_NS) == (__bridge void *)[NSCursor resizeUpDownCursor];
        ok = ok && ui_shell_test_nscursor(UI_CURSOR_CROSSHAIR) == (__bridge void *)[NSCursor crosshairCursor];
        ok = ok && ui_shell_test_nscursor(UI_CURSOR_MOVE) == (__bridge void *)[NSCursor openHandCursor];
        ok = ok && ui_shell_test_nscursor(UI_CURSOR_GRAB) == (__bridge void *)[NSCursor openHandCursor];
        ok = ok && ui_shell_test_nscursor(UI_CURSOR_GRABBING) == (__bridge void *)[NSCursor closedHandCursor];
        ok = ok && ui_shell_test_nscursor(UI_CURSOR_NOT_ALLOWED) == (__bridge void *)[NSCursor operationNotAllowedCursor];
        ok = ok && ui_shell_test_nscursor(UI_CURSOR_WAIT) != NULL
                && ui_shell_test_nscursor(UI_CURSOR_WAIT) != (__bridge void *)[NSCursor arrowCursor];
        ok = ok && ui_shell_test_nscursor(UI_CURSOR_RESIZE_NESW) != NULL;
        ok = ok && ui_shell_test_nscursor(UI_CURSOR_RESIZE_NWSE) != NULL;
        ok = ok && ui_shell_test_nscursor(UI_CURSOR_CELL) == (__bridge void *)[NSCursor crosshairCursor];
        ok = ok && ui_shell_test_nscursor(UI_CURSOR_MAX + 1u) == (__bridge void *)[NSCursor arrowCursor];
        ok = ok && ui_shell_test_nscursor(999u) == (__bridge void *)[NSCursor arrowCursor];

        static const char ctitle[] = "Cursor";
        uint64_t h = blood_ui_open(200u, 100u, (const uint8_t *)ctitle, sizeof(ctitle) - 1,
            UI_WINDOW_STANDARD | UI_WINDOW_HEADLESS_DAEMON | UI_WINDOW_SCALE_1X);
        Class mvCls = smoke_cursor_metal_view_class();
        ok = ok && h != 0uLL && mvCls != Nil;
        if (h != 0uLL && mvCls != Nil) {
            SmokeFakeCursorWindow *mwin = [[SmokeFakeCursorWindow alloc] init];
            g_smoke_mv_probe = (SmokeMetalCursorProbe){ 0 };
            NSView *mv = [[mvCls alloc] initWithFrame:NSMakeRect(0, 0, 200, 100)];
            g_smoke_mv_probe.win = mwin;
            g_smoke_mv_probe.visible = NSMakeRect(0, 0, 200, 100);
            mv.shellHandle = h;
            UiMacA11y *mv_ax = ui_mac_a11y_create((__bridge void *)mv, NULL, NULL);
            ui_shell_test_set_cursor_view(h, (__bridge void *)mwin, (__bridge void *)mv, mv_ax);

            UiA11yNode mf = make_ax_box(1, 0, UI_A11Y_ROLE_TEXT_FIELD, 0u, 12.0f, 16.0f, 70.0f, 22.0f);
            ok = ok && blood_ui_a11y_update(h, &mf, 1, NULL, 0, NULL, 0, 0, 0uLL) == 1uLL;
            ok = ok && mwin.invalidations == 1u;
            mwin.invalidations = 0u;

            // Default -> Default: no-op (0 invalidations); invalid handle / kind rejected without state change.
            ok = ok && blood_ui_set_cursor(0uLL, UI_CURSOR_POINTER) == 0uLL;
            ok = ok && blood_ui_set_cursor(h, UI_CURSOR_DEFAULT) == 1uLL && mwin.invalidations == 0u;
            ok = ok && blood_ui_set_cursor(h, UI_CURSOR_MAX + 1u) == 0uLL && ui_shell_test_cursor_kind(h) == UI_CURSOR_DEFAULT && mwin.invalidations == 0u;
            ok = ok && blood_ui_set_cursor(h, UINT32_MAX) == 0uLL && mwin.invalidations == 0u;

            // Default -> Pointer (1), repeated Pointer (still 1), invalid keeps Pointer (still 1).
            ok = ok && blood_ui_set_cursor(h, UI_CURSOR_POINTER) == 1uLL && mwin.invalidations == 1u;
            ok = ok && ui_shell_test_cursor_kind(h) == UI_CURSOR_POINTER;
            ok = ok && blood_ui_set_cursor(h, UI_CURSOR_POINTER) == 1uLL && mwin.invalidations == 1u;
            ok = ok && blood_ui_set_cursor(h, 77u) == 0uLL && ui_shell_test_cursor_kind(h) == UI_CURSOR_POINTER && mwin.invalidations == 1u;

            // While Pointer is active, moving the text field does NOT invalidate cursor rects.
            UiA11yNode mf2 = make_ax_box(1, 0, UI_A11Y_ROLE_TEXT_FIELD, 0u, 40.0f, 30.0f, 70.0f, 22.0f);
            ok = ok && blood_ui_a11y_update(h, &mf2, 1, NULL, 0, NULL, 0, 0, 0uLL) == 1uLL;
            ok = ok && mwin.invalidations == 1u;

            // resetCursorRects installs pointingHandCursor over bounds (not a11y IBeamCursor).
            g_smoke_mv_probe.rect_count = 0u;
            g_smoke_mv_probe.last_cursor = nil;
            [mv resetCursorRects];
            ok = ok && g_smoke_mv_probe.rect_count == 1u
                && g_smoke_mv_probe.last_cursor == [NSCursor pointingHandCursor]
                && NSEqualRects(g_smoke_mv_probe.last_rect, NSMakeRect(0, 0, 200, 100));

            // cursorUpdate: applies pointingHandCursor without crashing headless.
            id nil_ev = nil;
            [mv cursorUpdate:nil_ev];

            // ResizeEW -> ResizeNS -> Default.
            ok = ok && blood_ui_set_cursor(h, UI_CURSOR_RESIZE_EW) == 1uLL && mwin.invalidations == 2u;
            g_smoke_mv_probe.rect_count = 0u;
            [mv resetCursorRects];
            ok = ok && g_smoke_mv_probe.rect_count == 1u
                && g_smoke_mv_probe.last_cursor == [NSCursor resizeLeftRightCursor];

            ok = ok && blood_ui_set_cursor(h, UI_CURSOR_RESIZE_NS) == 1uLL && mwin.invalidations == 3u;
            ok = ok && blood_ui_set_cursor(h, UI_CURSOR_DEFAULT) == 1uLL && mwin.invalidations == 4u;

            // Back at Default: a11y rect already synced to mf2 (no spurious invalidation on repeat)
            // and resetCursorRects delegates to a11y IBeamCursor at mf2.
            ok = ok && blood_ui_a11y_update(h, &mf2, 1, NULL, 0, NULL, 0, 0, 0uLL) == 1uLL;
            ok = ok && mwin.invalidations == 4u;
            g_smoke_mv_probe.rect_count = 0u;
            [mv resetCursorRects];
            ok = ok && g_smoke_mv_probe.rect_count == 1u
                && g_smoke_mv_probe.last_cursor == [NSCursor IBeamCursor]
                && NSEqualRects(g_smoke_mv_probe.last_rect, NSMakeRect(40, 30, 70, 22));

            // 3. UiOverlayMetalView hitTest: and resetCursorRects respect explicit overlay hits,
            // unflipped superview coordinates, ui_scale, and cursor-rect invalidation dedupe.
            Class ovCls = smoke_cursor_overlay_view_class();
            ok = ok && ovCls != Nil;
            if (ovCls != Nil) {
                NSView *parent = [[NSView alloc] initWithFrame:NSMakeRect(0, 0, 200, 100)];
                NSView *base_ref = [[ovCls alloc] initWithFrame:NSMakeRect(0, 0, 200, 100)]; // flipped reference metal_view
                NSView *sib_far = [[NSView alloc] initWithFrame:NSMakeRect(80, 30, 80, 60)];  // logical [80, 10, 80, 60]
                NSView *sib_in = [[NSView alloc] initWithFrame:NSMakeRect(25, 75, 20, 10)];   // logical [25, 15, 20, 10]
                NSView *ov = [[ovCls alloc] initWithFrame:NSMakeRect(0, 0, 200, 100)];
                ov.shellHandle = h;
                [parent addSubview:base_ref];
                [parent addSubview:sib_far];
                [parent addSubview:sib_in];
                [parent addSubview:ov];
                ui_shell_test_set_cursor_view(h, (__bridge void *)mwin, (__bridge void *)base_ref, NULL);
                ui_shell_test_set_overlay_view(h, (__bridge void *)ov);

                // Validation rejects bad handle, blocking_len > rects_len, NULL with non-zero count, and oversized count.
                ClipRect bad = { .rect = { 10.0f, 10.0f, 20.0f, 20.0f } };
                ok = ok && blood_ui_set_overlay_hits(0uLL, &bad, 1uLL, 0uLL) == 0uLL;
                ok = ok && blood_ui_set_overlay_hits(h, &bad, 1uLL, 2uLL) == 0uLL;
                ok = ok && blood_ui_set_overlay_hits(h, NULL, 1uLL, 0uLL) == 0uLL;
                ok = ok && blood_ui_set_overlay_hits(h, &bad, (uint64_t)UI_OVERLAY_HIT_CAP + 1uLL, 0uLL) == 0uLL;
                ok = ok && ui_shell_test_overlay_state(h) == 0u;

                // Legacy mode (no set_overlay_hits call yet): full-frame hitTest, full-bounds cursor rect, blocks siblings when visible.
                ok = ok && [ov hitTest:NSMakePoint(10, 10)] == ov;
                ok = ok && [ov hitTest:NSMakePoint(190, 90)] == ov;
                ok = ok && ui_shell_test_overlay_blocks_view(h, true, (__bridge void *)sib_far);
                ok = ok && !ui_shell_test_overlay_blocks_view(h, false, (__bridge void *)sib_far);
                ok = ok && blood_ui_set_cursor(h, UI_CURSOR_POINTER) == 1uLL;
                uint32_t inv0 = mwin.invalidations;
                g_smoke_mv_probe.rect_count = 0u;
                [ov resetCursorRects];
                ok = ok && g_smoke_mv_probe.rect_count == 1u
                    && NSEqualRects(g_smoke_mv_probe.last_rect, NSMakeRect(0, 0, 200, 100));
                id nil_ev = nil;
                [ov cursorUpdate:nil_ev]; // legacy mode accepts nil without crash

                // Explicit empty (decorative blocks_input: false overlay): passes all hits, adds 0 cursor rects, never blocks.
                ok = ok && blood_ui_set_overlay_hits(h, NULL, 0uLL, 0uLL) == 1uLL;
                ok = ok && ui_shell_test_overlay_state(h) == 1u;
                ok = ok && mwin.invalidations == inv0 + 1u;
                ok = ok && blood_ui_set_overlay_hits(h, NULL, 0uLL, 0uLL) == 1uLL && mwin.invalidations == inv0 + 1u;
                ok = ok && [ov hitTest:NSMakePoint(10, 10)] == nil;
                ok = ok && !ui_shell_test_overlay_blocks_view(h, true, (__bridge void *)sib_far);
                g_smoke_mv_probe.rect_count = 0u;
                [ov resetCursorRects];
                ok = ok && g_smoke_mv_probe.rect_count == 0u;
                [ov cursorUpdate:nil_ev]; // explicit mode ignores nil without crash

                // Non-finite / empty blocking rects are filtered (valid_blocking_n == 0); logical [20, 10, 40, 20]
                // in unflipped parent (h=100) covers parent y in (70, 90] (since local.y = 100 - parent.y).
                ClipRect mixed[3] = {
                    { .rect = { NAN, 0.0f, 10.0f, 10.0f } },
                    { .rect = { 0.0f, 0.0f, 0.0f, 10.0f } },
                    { .rect = { 20.0f, 10.0f, 40.0f, 20.0f } },
                };
                ok = ok && blood_ui_set_overlay_hits(h, mixed, 3uLL, 2uLL) == 1uLL;
                ok = ok && ui_shell_test_overlay_state(h) == (1u | 4u | (1u << 16u));
                ok = ok && mwin.invalidations == inv0 + 2u;
                ok = ok && [ov hitTest:NSMakePoint(20, 90)] == ov;
                ok = ok && [ov hitTest:NSMakePoint(59, 71)] == ov;
                ok = ok && [ov hitTest:NSMakePoint(60, 80)] == nil; // right edge excluded
                ok = ok && [ov hitTest:NSMakePoint(30, 70)] == nil; // bottom edge excluded (local.y = 30)
                ok = ok && [ov hitTest:NSMakePoint(30, 20)] == nil; // would hit only if Y flip was missing
                ok = ok && !ui_shell_test_overlay_blocks_view(h, true, (__bridge void *)sib_in); // non-blocking rect
                g_smoke_mv_probe.rect_count = 0u;
                [ov resetCursorRects];
                ok = ok && g_smoke_mv_probe.rect_count == 1u
                    && NSEqualRects(g_smoke_mv_probe.last_rect, NSMakeRect(20, 10, 40, 20));

                // Partial-window blocking popover [20, 10, 40, 20] (blocking_len=1): no spurious cursor invalidation,
                // blocks covered sib_in, does NOT block uncovered sib_far, and respects overlay_active=false.
                ok = ok && blood_ui_set_overlay_hits(h, &mixed[2], 1uLL, 1uLL) == 1uLL;
                ok = ok && ui_shell_test_overlay_state(h) == (1u | 2u | 4u | (1u << 8u) | (1u << 16u));
                ok = ok && mwin.invalidations == inv0 + 2u;
                ok = ok && ui_shell_test_overlay_blocks_view(h, true, (__bridge void *)sib_in);
                ok = ok && !ui_shell_test_overlay_blocks_view(h, true, (__bridge void *)sib_far);
                ok = ok && !ui_shell_test_overlay_blocks_view(h, false, (__bridge void *)sib_in);

                // Full-window modal backdrop hits inclusive bottom edge y == 0 of unflipped superview and blocks sib_far.
                ClipRect full = { .rect = { 0.0f, 0.0f, 200.0f, 100.0f } };
                ok = ok && blood_ui_set_overlay_hits(h, &full, 1uLL, 1uLL) == 1uLL;
                ok = ok && [ov hitTest:NSMakePoint(50, 0)] == ov;
                ok = ok && ui_shell_test_overlay_blocks_view(h, true, (__bridge void *)sib_far);

                // Hidden overlay yields nil and adds 0 cursor rects even with a full-window rect.
                ov.hidden = YES;
                ok = ok && [ov hitTest:NSMakePoint(50, 50)] == nil;
                g_smoke_mv_probe.rect_count = 0u;
                [ov resetCursorRects];
                ok = ok && g_smoke_mv_probe.rect_count == 0u;
                ov.hidden = NO;

                // ui_scale = 1.5 scales cursor rects and tolerates 1/16 pt EV_RESIZE quantization & bottom edge.
                ok = ok && blood_ui_set_ui_scale(h, 1500uLL) == 1uLL;
                ok = ok && blood_ui_set_overlay_hits(h, &mixed[2], 1uLL, 0uLL) == 1uLL;
                g_smoke_mv_probe.rect_count = 0u;
                [ov resetCursorRects];
                ok = ok && g_smoke_mv_probe.rect_count == 1u
                    && NSEqualRects(g_smoke_mv_probe.last_rect, NSMakeRect(30, 15, 60, 30));
                NSView *sib_edge = [[NSView alloc] initWithFrame:NSMakeRect(100, 0, 100, 100)]; // flush bottom-right
                [parent addSubview:sib_edge positioned:NSWindowBelow relativeTo:ov];
                ClipRect qfull_15 = { .rect = { 0.0f, 0.0f, 133.3125f, 66.625f } }; // floor-quantized 200/1.5, 100/1.5 at 1/16 pt
                ok = ok && blood_ui_set_overlay_hits(h, &qfull_15, 1uLL, 1uLL) == 1uLL;
                ok = ok && ui_shell_test_overlay_blocks_view(h, true, (__bridge void *)sib_edge);
                ok = ok && [ov hitTest:NSMakePoint(50, 0)] == ov;      // inclusive bottom edge at 1.5x
                ok = ok && [ov hitTest:NSMakePoint(50, 0.05)] == ov;   // quantized bottom strip at 1.5x
                ok = ok && [ov hitTest:NSMakePoint(199.98, 50)] == ov; // quantized right strip at 1.5x
                ok = ok && [ov hitTest:NSMakePoint(199.98, 0)] == ov;  // quantized bottom-right corner at 1.5x
                // Near-edge rect ending strictly past eps (~0.396 pt at 1.5x) must NOT extend to the edge.
                ClipRect near_15 = { .rect = { 0.0f, 0.0f, 132.0f, 66.0f } };
                ok = ok && blood_ui_set_overlay_hits(h, &near_15, 1uLL, 1uLL) == 1uLL;
                ok = ok && [ov hitTest:NSMakePoint(199.98, 50)] == nil;
                ok = ok && [ov hitTest:NSMakePoint(50, 0.05)] == nil;
                ok = ok && !ui_shell_test_overlay_blocks_view(h, true, NULL);
                // ui_scale = 1.1 quantized viewport (200/1.1 = 181.818... -> 181.8125) also blocks flush sibling.
                ok = ok && blood_ui_set_ui_scale(h, 1100uLL) == 1uLL;
                ClipRect qfull_11 = { .rect = { 0.0f, 0.0f, 181.8125f, 90.875f } };
                ok = ok && blood_ui_set_overlay_hits(h, &qfull_11, 1uLL, 1uLL) == 1uLL;
                ok = ok && ui_shell_test_overlay_blocks_view(h, true, (__bridge void *)sib_edge);
                // ui_scale = 1.45 exact division edge (no 1-ulp inverse-multiply miss).
                ClipRect edge = { .rect = { 100.0f, 10.0f, 20.0f, 20.0f } };
                ok = ok && blood_ui_set_overlay_hits(h, &edge, 1uLL, 0uLL) == 1uLL;
                ok = ok && blood_ui_set_ui_scale(h, 1450uLL) == 1uLL;
                ok = ok && [ov hitTest:NSMakePoint(100.0 * (double)1.45f, 80.0)] == ov;
                ok = ok && blood_ui_set_ui_scale(h, 1000uLL) == 1uLL;
                ClipRect overhang = { .rect = { 180.0f, 80.0f, 50.0f, 50.0f } };
                ok = ok && blood_ui_set_overlay_hits(h, &overhang, 1uLL, 0uLL) == 1uLL;
                g_smoke_mv_probe.rect_count = 0u;
                [ov resetCursorRects];
                ok = ok && g_smoke_mv_probe.rect_count == 1u
                    && NSEqualRects(g_smoke_mv_probe.last_rect, NSMakeRect(180, 80, 20, 20));

                // Heap spillover (40), heap-to-heap replacement (36), filtered spillover (40 -> 1), and clear.
                ClipRect many[40];
                for (int i = 0; i < 40; i++) {
                    many[i] = (ClipRect){ .rect = { (float)(i * 4), 2.0f, 3.0f, 10.0f } };
                }
                ok = ok && blood_ui_set_overlay_hits(h, many, 40uLL, 0uLL) == 1uLL;
                ok = ok && ui_shell_test_overlay_state(h) == (1u | 4u | (40u << 16u));
                ok = ok && [ov hitTest:NSMakePoint(39 * 4 + 1, 95)] == ov;
                ok = ok && blood_ui_set_overlay_hits(h, many, 36uLL, 1uLL) == 1uLL;
                ok = ok && ui_shell_test_overlay_state(h) == (1u | 2u | 4u | (1u << 8u) | (36u << 16u));
                for (int i = 1; i < 40; i++) many[i].rect[2] = 0.0f;
                ok = ok && blood_ui_set_overlay_hits(h, many, 40uLL, 0uLL) == 1uLL;
                ok = ok && ui_shell_test_overlay_state(h) == (1u | 4u | (1u << 16u));

                // Off-main-thread update on windowed probe shell dispatches cursor invalidation to main queue.
                uint32_t inv_bg = mwin.invalidations;
                OverlayThreadArg harg = { .host = h, .count = 0uLL, .blocking_len = 0uLL, .rc = 0uLL };
                pthread_t hth;
                if (pthread_create(&hth, NULL, overlay_setter_thread, &harg) == 0) {
                    pthread_join(hth, NULL);
                    CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0.02, false);
                    ok = ok && harg.rc == 1uLL && ui_shell_test_overlay_state(h) == 1u && mwin.invalidations == inv_bg + 1u;
                } else {
                    ok = false;
                }

                ov.shellHandle = 0uLL;
                ui_shell_test_set_overlay_view(h, NULL);
                ui_shell_test_set_cursor_view(h, (__bridge void *)mwin, (__bridge void *)mv, NULL);
            }

            mv.shellHandle = 0uLL;
            ui_shell_test_set_cursor_view(h, NULL, NULL, NULL);
            g_smoke_mv_probe = (SmokeMetalCursorProbe){ 0 };
        }
        if (h != 0uLL) blood_ui_close(h);

        // Off-main-thread call on a windowless headless shell updates cursor safely.
        uint64_t hbg = blood_ui_open(64u, 64u, (const uint8_t *)ctitle, sizeof(ctitle) - 1,
            UI_WINDOW_STANDARD | UI_WINDOW_HEADLESS_DAEMON | UI_WINDOW_SCALE_1X);
        if (hbg != 0uLL) {
            CursorThreadArg arg = { .host = hbg, .kind = UI_CURSOR_TEXT, .rc = 0uLL };
            pthread_t th;
            if (pthread_create(&th, NULL, cursor_setter_thread, &arg) == 0) {
                pthread_join(th, NULL);
                ok = ok && arg.rc == 1uLL && ui_shell_test_cursor_kind(hbg) == UI_CURSOR_TEXT;
            } else {
                ok = false;
            }
            OverlayThreadArg oarg = {
                .host = hbg,
                .rect = { .rect = { 4.0f, 6.0f, 12.0f, 8.0f } },
                .count = 1uLL,
                .blocking_len = 1uLL,
                .rc = 0uLL,
            };
            pthread_t oth;
            if (pthread_create(&oth, NULL, overlay_setter_thread, &oarg) == 0) {
                pthread_join(oth, NULL);
                ok = ok && oarg.rc == 1uLL && ui_shell_test_overlay_state(hbg) == (1u | 2u | 4u | (1u << 8u) | (1u << 16u));
            } else {
                ok = false;
            }
            blood_ui_close(hbg);
        } else {
            ok = false;
        }
#endif
        return ok;
    }
}

// Exercises custom headless inbox override, cross-thread blood_ui_post_event coalescing,
// blood_mac_nswindow (NULL when headless), UI_WINDOW_START_HIDDEN, and blood_mac_set_post_pass.
static bool verify_hooks_headless(const char *png, int frames_arg) {
    const char *prev_script = getenv("BLOOD_UI_HEADLESS_SCRIPT");
    char saved_script[32] = { 0 };
    bool had_script = false;
    if (prev_script) {
        had_script = true;
        (void)snprintf(saved_script, sizeof(saved_script), "%s", prev_script);
        unsetenv("BLOOD_UI_HEADLESS_SCRIPT");
    }
    static const char htitle[] = "Hooks";
    uint64_t h = blood_ui_open(W_PT, H_PT, (const uint8_t *)htitle, sizeof(htitle) - 1, UI_WINDOW_FLOATING_PANEL | UI_WINDOW_START_HIDDEN);
    uint64_t hs = 0;
    if (frames_arg > 0) {
        hs = blood_ui_open(W_PT, H_PT, (const uint8_t *)htitle, sizeof(htitle) - 1, UI_WINDOW_FLOATING_PANEL | UI_WINDOW_START_HIDDEN);
    }
    if (had_script) setenv("BLOOD_UI_HEADLESS_SCRIPT", saved_script, 1);
    if (!h) { if (hs) blood_ui_close(hs); return false; }
    bool ok = blood_mac_nswindow(h) == NULL && blood_mac_nswindow(0) == NULL;
    if (frames_arg > 0) {
        ok = ok && hs != 0;
        if (hs) {
            HostEvent sev[4];
            int limit = frames_arg > 100000 ? 100000 : frames_arg;
            for (int f = 0; f < limit && ok; f++) {
                ok = ok && blood_ui_poll(hs, 0, sev, 4) == 0;
            }
            uint64_t qn = blood_ui_poll(hs, 0, sev, 4);
            ok = ok && qn == 1 && sev[0].kind == 10u;
            blood_ui_close(hs);
        }
    }
    // Headless defaults to silent/inbox-only without BLOOD_UI_HEADLESS_SCRIPT=1 (no canned events).
    HostEvent pre_ev[4];
    ok = ok && blood_ui_poll(h, 0, pre_ev, 4) == 0;
    // Headless keeps its own UTF-8 clipboard, up to 16 MiB, and never a partial read.
    static const uint8_t clip_msg[] = "headless-clip";
    const uint64_t clip_len = sizeof(clip_msg) - 1u;
    uint8_t clip_buf[32] = { 0 };
    ok = ok && blood_ui_clipboard_read(h, NULL, 0) == 0uLL;
    ok = ok && blood_ui_clipboard_write(h, NULL, 4uLL) == 0uLL;
    ok = ok && blood_ui_clipboard_write(0uLL, clip_msg, clip_len) == 0uLL;
    ok = ok && blood_ui_clipboard_write(h, clip_msg, clip_len) == 1uLL;
    ok = ok && blood_ui_clipboard_read(h, NULL, 0) == clip_len;
    ok = ok && blood_ui_clipboard_read(h, clip_buf, 4uLL) == 0uLL && clip_buf[0] == 0u;
    ok = ok && blood_ui_clipboard_read(h, clip_buf, sizeof(clip_buf)) == clip_len;
    ok = ok && memcmp(clip_buf, clip_msg, (size_t)clip_len) == 0;
    // The OS appearance is light or dark, and stays the OS's when the app picks its own.
    uint64_t os_dark = blood_ui_system_dark();
    ok = ok && (os_dark == 1uLL || os_dark == 2uLL);
    if (NSApp) {
        NSAppearance *app_look = NSApp.appearance;
        NSApp.appearance = [NSAppearance appearanceNamed:os_dark == 2uLL ? NSAppearanceNameAqua : NSAppearanceNameDarkAqua];
        ok = ok && blood_ui_system_dark() == os_dark;
        NSApp.appearance = app_look;
    }
    const uint64_t clip_max = 16uLL * 1024uLL * 1024uLL;
    uint8_t *clip_big = (uint8_t *)calloc((size_t)clip_max + 1u, 1u);
    ok = ok && clip_big && blood_ui_clipboard_write(h, clip_big, clip_max + 1uLL) == 0uLL;
    ok = ok && blood_ui_clipboard_read(h, NULL, 0) == clip_len;
    ok = ok && blood_ui_clipboard_write(h, clip_big, clip_max) == 1uLL && blood_ui_clipboard_read(h, NULL, 0) == clip_max;
    free(clip_big);
    ok = ok && blood_ui_clipboard_write(h, NULL, 0uLL) == 1uLL;
    ok = ok && blood_ui_clipboard_read(h, NULL, 0) == 0uLL;
    ok = ok && blood_ui_post_event(0, 1u, 0, 0, 0) == 0;

    // Three identical EV_TICKs coalesce to one; consecutive trailing EV_MOVEs with matching mods
    // coalesce to the latest position; EV_MOVEs across another event or different mods stay separate.
    ok = ok && blood_ui_post_event(h, 1u, 0, 0, 0) == 1;
    ok = ok && blood_ui_post_event(h, 1u, 0, 0, 0) == 1;
    ok = ok && blood_ui_post_event(h, 1u, 0, 0, 0) == 1;
    ok = ok && blood_ui_post_event(h, 3u, 0, -16, -16) == 1;
    ok = ok && blood_ui_post_event(h, 3u, 0, -16, -16) == 1;
    ok = ok && blood_ui_post_event(h, 3u, 0, 64, 96) == 1;
    ok = ok && blood_ui_post_event(h, 3u, 1, 16, 16) == 1;
    ok = ok && blood_ui_post_event(h, 7u, 0, 13, 36) == 1;
    ok = ok && blood_ui_post_event(h, 3u, 0, 128, 32) == 1;

    HostEvent ev[8];
    uint64_t n = blood_ui_poll(h, 0, ev, 8);
    ok = ok && n == 5
        && ev[0].kind == 1u && ev[0].t_ns > 0
        && ev[1].kind == 3u && ev[1].mods == 0u && ev[1].a == 64 && ev[1].b == 96
        && ev[2].kind == 3u && ev[2].mods == 1u && ev[2].a == 16 && ev[2].b == 16
        && ev[3].kind == 7u && ev[3].a == 13
        && ev[4].kind == 3u && ev[4].mods == 0u && ev[4].a == 128 && ev[4].b == 32;
    // Flooding >256 distinct EV_MOVEs must coalesce without overflowing or dropping EV_QUIT.
    for (int i = 0; i < 300; i++) {
        ok = ok && blood_ui_post_event(h, 3u, 0, (int64_t)i * 16, (int64_t)i * 8) == 1;
    }
    ok = ok && blood_ui_post_event(h, 10u, 0, 0, 0) == 1;
    uint64_t fn = blood_ui_poll(h, 0, ev, 8);
    ok = ok && fn == 2
        && ev[0].kind == 3u && ev[0].a == 299 * 16 && ev[0].b == 299 * 8
        && ev[1].kind == 10u;
    // Empty custom headless inbox returns 0 immediately rather than falling back to canned script.
    ok = ok && blood_ui_poll(h, 0, ev, 8) == 0;

    // Cross-thread wake + drain on blocking poll.
    PosterArg parg = { .host = h, .ok = false };
    pthread_t th;
    if (pthread_create(&th, NULL, poster_thread, &parg) != 0) {
        blood_ui_close(h);
        return false;
    }
    uint32_t seen = 0;
    HostEvent got[8];
    for (int tries = 0; tries < 16 && seen < 4; tries++) {
        uint64_t m = blood_ui_poll(h, 250, ev, 8);
        for (uint64_t i = 0; i < m && seen < 8; i++) got[seen++] = ev[i];
    }
    pthread_join(th, NULL);
    ok = ok && parg.ok && seen == 4
        && got[0].kind == UI_EV_FOCUS
        && got[1].kind == UI_EV_BLUR
        && got[2].kind == 200u && got[2].mods == 5u && got[2].a == -42 && got[2].b == 1234
        && got[3].kind == 10u;

    // Post-pass hook: NULL is a no-op; non-NULL runs right before commit on headless offscreen_tex.
    PostPassProbe pp = { .calls = 0, .args_ok = true };
    QuadInst bg = quad(0, 0, W_PT, H_PT, 0.02f, 0.02f, 0.03f);
    blood_mac_set_post_pass(h, NULL, &pp);
    smoke_present_basic(h, &bg, 1, NULL, 0, NULL, 0, NULL, 0, NULL, 0, 2u, 0);
    ok = ok && pp.calls == 0;

    blood_mac_set_post_pass(h, smoke_post_pass, &pp);
    smoke_present_basic(h, &bg, 1, NULL, 0, NULL, 0, NULL, 0, NULL, 0, 2u, 0);
    ok = ok && pp.calls == 1 && pp.args_ok;
    ok = ok && blood_ui_screenshot(0, (const uint8_t *)png, strlen(png)) == 0;
    ok = ok && blood_ui_screenshot(h, NULL, 0) == 0;
    ok = ok && blood_ui_screenshot(h, (const uint8_t *)png, strlen(png)) == 1;
    blood_ui_close(h);

    // UI_WINDOW_HEADLESS_DAEMON starts directly on the custom inbox (never firing canned demo steps).
    uint64_t hd = blood_ui_open(W_PT, H_PT, (const uint8_t *)htitle, sizeof(htitle) - 1, UI_WINDOW_FLOATING_PANEL | UI_WINDOW_HEADLESS_DAEMON);
    ok = ok && hd != 0 && blood_mac_nswindow(hd) == NULL && blood_ui_poll(hd, 0, ev, 8) == 0;
    // Before any frame is presented, screenshot must fail rather than saving an unrendered texture.
    ok = ok && blood_ui_screenshot(hd, (const uint8_t *)png, strlen(png)) == 0;
    // Minimum content size + EV_RESIZE coalescing + blood_ui_poll_live synchronous callback + re-entrancy guard.
    ok = ok && blood_ui_set_min_size(0, 200.0f, 120.0f) == 0;
    ok = ok && blood_ui_set_min_size(hd, NAN, 120.0f) == 0;
    ok = ok && blood_ui_set_min_size(hd, 200.0f, 120.0f) == 1;
    ok = ok && blood_ui_post_event(hd, 2u, 0, 140 * 16, 80 * 16) == 1;
    ok = ok && blood_ui_post_event(hd, 2u, 0, 160 * 16, 90 * 16) == 1;
    ok = ok && blood_ui_post_event(hd, 7u, 0, 13, 36) == 1;
    LiveResizeProbe lrp = { .host = hd, .guard_ok = true };
    uint64_t ln = blood_ui_poll_live(hd, 0, ev, 8, smoke_on_live_resize, (uint64_t)(uintptr_t)&lrp);
    // Coalesced EV_RESIZE clamped to (200, 120) pt was handled synchronously; EV_KEY stayed in ev[0];
    // nested EV_RESIZE (260, 150) queued during callback drains on the next turn without re-entry.
    ok = ok && ln == 1 && ev[0].kind == 7u && ev[0].a == 13
        && lrp.calls == 1u && lrp.max_depth == 1u && lrp.guard_ok
        && lrp.last_a == 200 * 16 && lrp.last_b == 120 * 16;
    char pill_png[512];
    snprintf(pill_png, sizeof(pill_png), "%s.pill.png", png);
    Png pill = { 0 };
    bool pill_saved = blood_ui_screenshot(hd, (const uint8_t *)pill_png, strlen(pill_png)) == 1 && load_png(pill_png, &pill);
    unlink(pill_png);
    bool pill_ok = pill_saved && pill.w == 400 && pill.h == 240;
    if (pill_ok) {
        // Pill at (20, 20, 80, 28) pt @ 2x: (22.5, 22.5) pt = (45, 45) px lies outside a circular r=14
        // capsule (+2.26 pt) where old p=4.4 squircle was inside (-0.52 pt); (26, 26) pt = (52, 52) px is inside.
        const uint8_t *out_px = pill.px + (45u * pill.w + 45u) * 4u;
        const uint8_t *in_px  = pill.px + (52u * pill.w + 52u) * 4u;
        pill_ok = out_px[1] < 30 && in_px[1] > 180;
    }
    free(pill.px);
    ok = ok && pill_ok;
    uint64_t ln2 = blood_ui_poll_live(hd, 0, ev, 8, smoke_on_live_resize, (uint64_t)(uintptr_t)&lrp);
    ok = ok && ln2 == 0 && lrp.calls == 2u && lrp.max_depth == 1u && lrp.guard_ok
        && lrp.last_a == 260 * 16 && lrp.last_b == 150 * 16;
    if (hd) blood_ui_close(hd);

    // Re-entrant close inside post_pass_fn (held BORROW_SHELL) must defer instead of self-deadlocking.
    uint64_t hpp = blood_ui_open(64u, 64u, (const uint8_t *)htitle, sizeof(htitle) - 1, UI_WINDOW_STANDARD | UI_WINDOW_HEADLESS_DAEMON);
    ok = ok && hpp != 0uLL;
    if (hpp != 0uLL) {
        blood_mac_set_post_pass(hpp, smoke_close_in_post_pass, &hpp);
        QuadInst q1 = quad(0, 0, 64, 64, 0.1f, 0.1f, 0.1f);
        smoke_present_basic(hpp, &q1, 1, NULL, 0, NULL, 0, NULL, 0, NULL, 0, 2u | UI_PRESENT_OFFSCREEN, 0);
        ok = ok && hpp != 0uLL && blood_ui_post_event(hpp, 1u, 0, 0, 0) == 0uLL;
    }

    // Re-entrant close inside blood_ui_poll_live callback must not UAF when callback returns 0.
    uint64_t hlv = blood_ui_open(64u, 64u, (const uint8_t *)htitle, sizeof(htitle) - 1, UI_WINDOW_STANDARD | UI_WINDOW_HEADLESS_DAEMON);
    ok = ok && hlv != 0uLL;
    if (hlv != 0uLL) {
        uint32_t close_calls = 0u;
        ok = ok && blood_ui_post_event(hlv, 2u, 0, 120 * 16, 80 * 16) == 1uLL;
        ok = ok && blood_ui_post_event(hlv, 7u, 0, 13, 36) == 1uLL;
        (void)blood_ui_poll_live(hlv, 0, ev, 8, smoke_close_in_live_cb, (uint64_t)(uintptr_t)&close_calls);
        ok = ok && close_calls == 1u && blood_ui_post_event(hlv, 1u, 0, 0, 0) == 0uLL;
    }

    ok = ok && verify_a11y_headless();
    ok = ok && verify_fullscreen_fail_delegate();
    ok = ok && verify_scroll_phase_encoding();
    ok = ok && verify_pointer_cursor_and_a11y_rects();

    // Custom material slot registration, rendering, and clearing + document vs panel ui_scale clamp.
    uint64_t hmat = blood_ui_open(64u, 64u, (const uint8_t *)htitle, sizeof(htitle) - 1,
        UI_WINDOW_STANDARD | UI_WINDOW_HEADLESS_DAEMON | UI_WINDOW_SCALE_1X);
    uint64_t hpan = blood_ui_open(64u, 64u, (const uint8_t *)htitle, sizeof(htitle) - 1,
        UI_WINDOW_FLOATING_PANEL | UI_WINDOW_HEADLESS_DAEMON | UI_WINDOW_SCALE_1X);
    if (hmat != 0uLL && hpan != 0uLL) {
        ok = ok && blood_ui_set_ui_scale(hmat, 2500uLL) == 1uLL && fabsf(blood_ui_ui_scale(hmat) - 2.0f) < 0.001f;
        ok = ok && blood_ui_set_ui_scale(hmat, 1000uLL) == 1uLL && fabsf(blood_ui_ui_scale(hmat) - 1.0f) < 0.001f;
        ok = ok && blood_ui_set_ui_scale(hpan, 2500uLL) == 1uLL && fabsf(blood_ui_ui_scale(hpan) - 1.6f) < 0.001f;
        const char mat_src[] =
            "fragment QuadFOut smoke_cyan_mat(QuadVOut in [[stage_in]], device const QuadInst *quads [[buffer(0)]]) {\n"
            "    (void)in; (void)quads;\n"
            "    return quad_over(float4(0.0f, 1.0f, 1.0f, 1.0f));\n"
            "}\n";
        const char mat_fn[] = "smoke_cyan_mat";
        ok = ok && blood_mac_register_material(hmat, 0u, mat_src, sizeof(mat_src) - 1, mat_fn, sizeof(mat_fn) - 1) == 0u;
        ok = ok && blood_mac_register_material(hmat, UI_MAX_MATERIALS + 1u, mat_src, sizeof(mat_src) - 1, mat_fn, sizeof(mat_fn) - 1) == 0u;
        ok = ok && blood_mac_register_material(hmat, 1u, mat_src, sizeof(mat_src) - 1, mat_fn, sizeof(mat_fn) - 1) == 1u;
        QuadInst mqs[2];
        mqs[0] = quad(0, 0, 64, 64, 0.0f, 0.0f, 0.0f);
        mqs[1] = quad(16, 16, 32, 32, 1.0f, 0.0f, 0.0f);
        mqs[1].kind = UI_QUAD_MATERIAL_BASE + 1u;
        smoke_present_basic(hmat, mqs, 2, NULL, 0, NULL, 0, NULL, 0, NULL, 0, 2u | UI_PRESENT_OFFSCREEN, 0);
        uint8_t mpx[64 * 64 * 4];
        memset(mpx, 0, sizeof(mpx));
        uint64_t mread = blood_ui_read_pixels(hmat, mpx, sizeof(mpx));
        size_t center_off = (32u * 64u + 32u) * 4u;
        // BGRA8: cyan is B>200, G>200, R<40.
        ok = ok && mread == sizeof(mpx) && mpx[center_off + 0] > 200 && mpx[center_off + 1] > 200 && mpx[center_off + 2] < 40;
        ok = ok && blood_mac_register_material(hmat, 1u, NULL, 0uLL, NULL, 0uLL) == 1u;
#ifdef UI_METAL_TEST
        const uint8_t *emb_ml = NULL;
        size_t emb_len = 0u;
        ok = ok && ui_metal_test_embedded_metallib(&emb_ml, &emb_len) && emb_ml && emb_len > 0u;
        ok = ok && blood_mac_register_material_metallib(hmat, 0u, emb_ml, emb_len, "quad_fs", 7u) == 0u;
        ok = ok && blood_mac_register_material_metallib(hmat, 2u, emb_ml, emb_len, "quad_fs", 7u) == 2u;
        mqs[1] = quad(16, 16, 32, 32, 0.0f, 1.0f, 1.0f);
        mqs[1].kind = UI_QUAD_MATERIAL_BASE + 2u;
        smoke_present_basic(hmat, mqs, 2, NULL, 0, NULL, 0, NULL, 0, NULL, 0, 2u | UI_PRESENT_OFFSCREEN, 0);
        memset(mpx, 0, sizeof(mpx));
        mread = blood_ui_read_pixels(hmat, mpx, sizeof(mpx));
        ok = ok && mread == sizeof(mpx) && mpx[center_off + 0] > 200 && mpx[center_off + 1] > 200 && mpx[center_off + 2] < 40;
        ok = ok && blood_mac_register_material_metallib(hmat, 2u, NULL, 0u, NULL, 0u) == 2u;
#endif
    } else {
        ok = false;
    }
    if (hpan != 0uLL) blood_ui_close(hpan);
    if (hmat != 0uLL) blood_ui_close(hmat);

    Png hp = { 0 };
    bool hloaded = load_png(png, &hp);
    size_t magenta = 0;
    if (hloaded) {
        for (size_t py = 520; py < 552 && py < hp.h; py++) {
            for (size_t px = 800; px < 832 && px < hp.w; px++) {
                const uint8_t *c = hp.px + (py * hp.w + px) * 4;
                if (c[0] > 180 && c[1] < 80 && c[2] > 180) magenta++;
            }
        }
    }
    free(hp.px);
    return ok && hloaded && magenta > 900;
}

// One white run of text on the cleared frame, drawn dx, dy points from its rest (TextRun.shift)
// holding `loose` of the rest's pixel rounding loosely (TextRun.loose), and read back.
static bool shifted_text(uint64_t h, const char *png, float y, float dx, float dy, float loose, Png *out) {
    static const char text[] = "Shift 0.25 px";
    TextRun t = run(60, y, 320, 40, 0, sizeof(text) - 1, 24, 0);
    t.shift = (blood_f32x2){ dx, dy };
    t.loose = loose;
    smoke_present_basic(h, NULL, 0, &t, 1, (const uint8_t *)text, sizeof(text) - 1, NULL, 0, NULL, 0, 2u, 0);
    return blood_ui_screenshot(h, (const uint8_t *)png, strlen(png)) == 1 && load_png(png, out);
}

static double undo_white_text_cov(double b) {
    if (b <= 0.002) return 0.0;
    const double bg_srgb = 0.06;
    const double bg_lin = 0.004776953480693729;
    double l = bg_lin + b * (1.0 - bg_lin);
    double s = (l <= 0.0031308) ? (12.92 * l) : (1.055 * pow(l, 1.0 / 2.4) - 0.055);
    double a = (s - bg_srgb) / (1.0 - bg_srgb);
    return a > 1.0 ? 1.0 : (a > 0.0 ? a : 0.0);
}

// Where the frame's text is: the centre of its coverage, in pixels, and how much there is. On a
// frame with nothing else in it a pixel's alpha is its glyph coverage after glyph_fs's sRGB-blend
// inverse transfer; undone, it is the coverage a glyph moved between pixels shares out linearly,
// so the centre moves by exactly the distance the glyph did.
static double ink_centre(const Png *p, double *cx, double *cy) {
    double sum = 0, sx = 0, sy = 0;
    for (size_t y = 0; y < p->h; y++) for (size_t x = 0; x < p->w; x++) {
        double cov = undo_white_text_cov(p->px[(y * p->w + x) * 4 + 3] / 255.0);
        sum += cov; sx += cov * ((double)x + 0.5); sy += cov * ((double)y + 0.5);
    }
    *cx = sum > 0 ? sx / sum : 0;
    *cy = sum > 0 ? sy / sum : 0;
    return sum;
}

// Text in motion: a run shifted by whole pixels is its rest moved, pixel for pixel; shifted by a
// fraction of a pixel, across or down, its ink moves by that fraction; and a fully loose run sits
// where its rect says rather than on the pixel its rest rounds to.
static bool verify_text_shift(const char *png) {
    static const char title[] = "Shift";
    uint64_t h = blood_ui_open(W_PT, H_PT, (const uint8_t *)title, sizeof(title) - 1, UI_WINDOW_FLOATING_PANEL | UI_WINDOW_START_HIDDEN);
    if (!h) return false;
    Png rest = { 0 }, at = { 0 };
    double rx = 0, ry = 0, x = 0, y = 0;
    bool ok = shifted_text(h, png, 100.3f, 0, 0, 0, &rest);
    double rink = ok ? ink_centre(&rest, &rx, &ry) : 0;
    ok = ok && rink > 500;

    // 1.5 points right and 1 up is 3 pixels and 2: the same pixels, 3 right and 2 up.
    ok = ok && shifted_text(h, png, 100.3f, 1.5f, -1.0f, 0, &at) && at.w == rest.w && at.h == rest.h;
    size_t moved = 0, wrong = 0;
    for (size_t py = 2; ok && py < rest.h; py++) for (size_t px = 0; px + 3 < rest.w; px++) {
        const uint8_t *a = rest.px + (py * rest.w + px) * 4, *b = at.px + ((py - 2) * at.w + px + 3) * 4;
        if (a[3] != 0) moved++;
        if (a[0] != b[0] || a[1] != b[1] || a[2] != b[2] || a[3] != b[3]) wrong++;
    }
    ok = ok && moved > 500 && wrong == 0;
    free(at.px); at.px = NULL;

    static const float steps[8][2] = { { 0.125f, 0 }, { 0.25f, 0 }, { 0.4f, 0 }, { 0, 0.125f }, { 0, 0.3f }, { 0.3f, 0.2f }, { -0.3f, -0.45f }, { 2.3f, 1.7f } };
    for (int i = 0; ok && i < 8; i++) {
        ok = shifted_text(h, png, 100.3f, steps[i][0], steps[i][1], 0, &at);
        double ink = ok ? ink_centre(&at, &x, &y) : 0;
        ok = ok && fabs(x - rx - 2.0 * steps[i][0]) < 0.03 && fabs(y - ry - 2.0 * steps[i][1]) < 0.03 && fabs(ink - rink) < 0.01 * rink;
        free(at.px); at.px = NULL;
    }

    // Loose, the run is within the rest's rounding of it (a quarter pixel across, half down), and
    // follows its rect by an eighth and a quarter of a pixel, which no rest does.
    double lx = 0, ly = 0;
    ok = ok && shifted_text(h, png, 100.3f, 0, 0, 1, &at);
    ok = ok && ink_centre(&at, &lx, &ly) > 500 && fabs(lx - rx) < 0.30 && fabs(ly - ry) < 0.55;
    free(at.px); at.px = NULL;
    ok = ok && shifted_text(h, png, 100.3f + 0.125f, 0.0625f, 0, 1, &at);
    ok = ok && ink_centre(&at, &x, &y) > 500 && fabs(x - lx - 0.125) < 0.05 && fabs(y - ly - 0.25) < 0.03;
    free(at.px);
    free(rest.px);
    blood_ui_close(h);
    return ok;
}

#ifdef UI_METAL_TEST
@interface SmokeTrackingMetalLayer : CAMetalLayer
@property (nonatomic, assign) uint32_t nilContentsCount;
@end

@implementation SmokeTrackingMetalLayer
- (void)setContents:(id)contents {
    if (contents == nil) self.nilContentsCount++;
    [super setContents:contents];
}
@end

static bool verify_overlay_layer_lifecycle(int *out_allocated) {
    bool ok = true;
    if (out_allocated) *out_allocated = 0;

    // 1. ui_metal_set_overlay_layer must never assign contents = nil (detaches CAImageQueue),
    //    must mark an attached/reattached layer dirty so an empty first frame clears stale pixels,
    //    and must clear dirty back to false once a no-overlay frame acquires and clears a drawable.
    CAMetalLayer *base = [CAMetalLayer layer];
    SmokeTrackingMetalLayer *ov = [SmokeTrackingMetalLayer layer];
    UiMetal *m = ui_metal_create((__bridge void *)base, 32, 32, 1.0f, false);
    if (!m) return false;
    ov.nilContentsCount = 0u;
    ok = ok && base.maximumDrawableCount == 2u && ui_metal_test_overlay_state(m) == 0u;

    ui_metal_set_overlay_layer(m, (__bridge void *)ov);
    ok = ok && ov.nilContentsCount == 0u
        && ui_metal_test_overlay_state(m) == (1u | 2u)
        && ov.drawableSize.width == 32.0 && ov.drawableSize.height == 32.0;

    // Same-layer attach is a no-op and must not touch contents.
    ui_metal_set_overlay_layer(m, (__bridge void *)ov);
    ok = ok && ov.nilContentsCount == 0u && ui_metal_test_overlay_state(m) == (1u | 2u);

    QuadInst ov_q = quad(0, 0, 16, 16, 1.0f, 0.0f, 0.0f);
    ov_q.flags = 4u;
    (void)ui_metal_render(m, &ov_q, 1, NULL, 0, NULL, 0, NULL, 0, NULL, 0, false, 0.0f);
    bool allocated = (ui_metal_test_overlay_state(m) & 4u) != 0u;
    if (out_allocated) *out_allocated = allocated ? 1 : 0;
    if (allocated) ok = ok && ui_metal_test_overlay_state(m) == (1u | 2u | 4u);

    ui_metal_set_overlay_layer(m, NULL);
    ok = ok && ov.nilContentsCount == 0u && ui_metal_test_overlay_state(m) == 0u;
    if (allocated) ok = ok && ov.drawableSize.width == 1.0 && ov.drawableSize.height == 1.0;

    // Reattaching the same CAMetalLayer must restore dirty = true and drawableSize without clearing contents.
    ui_metal_set_overlay_layer(m, (__bridge void *)ov);
    ok = ok && ov.nilContentsCount == 0u
        && ui_metal_test_overlay_state(m) == (1u | 2u)
        && ov.drawableSize.width == 32.0 && ov.drawableSize.height == 32.0;

    if (allocated) {
        (void)ui_metal_render(m, NULL, 0, NULL, 0, NULL, 0, NULL, 0, NULL, 0, false, 0.0f);
        if ((ui_metal_test_overlay_state(m) & 4u) != 0u) {
            ok = ok && ui_metal_test_overlay_state(m) == (1u | 4u);
            // Re-attaching the same layer while clean must keep overlay_dirty == false.
            ui_metal_set_overlay_layer(m, (__bridge void *)ov);
            ok = ok && ui_metal_test_overlay_state(m) == (1u | 4u);
        }
    }
    ok = ok && ov.nilContentsCount == 0u;
    ui_metal_set_overlay_layer(m, NULL);
    ui_metal_destroy(m);

    // 2. sync_overlay_metal_view tears down UiOverlayMetalView on dismiss and allocates a fresh view on reopen.
    const char *title = "ov-sync";
    uint64_t h = blood_ui_open(120, 80, (const uint8_t *)title, strlen(title), UI_WINDOW_HEADLESS_DAEMON | UI_WINDOW_SCALE_1X);
    if (!h) return false;
    NSView *root = [[NSView alloc] initWithFrame:NSMakeRect(0, 0, 120, 80)];
    NSView *mv = [[NSView alloc] initWithFrame:NSMakeRect(0, 0, 120, 80)];
    NSView *sib = [[NSView alloc] initWithFrame:NSMakeRect(0, 0, 120, 80)];
    [root addSubview:mv];
    void *p = NULL;
    ok = ok && !ui_shell_test_sync_overlay(h, (__bridge void *)root, (__bridge void *)mv, false, &p) && p == NULL;
    ok = ok && ui_shell_test_sync_overlay(h, (__bridge void *)root, (__bridge void *)mv, true, &p) && p != NULL;
    NSView *first = (__bridge NSView *)p; // Keep alive so reopen cannot reuse the same pointer address.
    ok = ok && first.superview == root && root.subviews.lastObject == first
        && first.shellHandle == h && [first.layer isKindOfClass:[CAMetalLayer class]];
    ok = ok && !ui_shell_test_sync_overlay(h, (__bridge void *)root, (__bridge void *)mv, true, &p)
        && (__bridge NSView *)p == first;
    [root addSubview:sib positioned:NSWindowAbove relativeTo:first];
    ok = ok && !ui_shell_test_sync_overlay(h, (__bridge void *)root, (__bridge void *)mv, true, &p)
        && root.subviews.lastObject == first;
    ok = ok && ui_shell_test_sync_overlay(h, (__bridge void *)root, (__bridge void *)mv, false, &p) && p == NULL;
    ok = ok && first.superview == nil && first.shellHandle == 0uLL;
    ok = ok && !ui_shell_test_sync_overlay(h, (__bridge void *)root, (__bridge void *)mv, false, &p) && p == NULL;
    ok = ok && ui_shell_test_sync_overlay(h, (__bridge void *)root, (__bridge void *)mv, true, &p) && p != NULL;
    NSView *second = (__bridge NSView *)p;
    ok = ok && second != first && second.layer != first.layer && second.superview == root
        && root.subviews.lastObject == second && second.shellHandle == h;
    bool dismissed = ui_shell_test_sync_overlay(h, (__bridge void *)root, (__bridge void *)mv, false, &p);
    ok = ok && dismissed && p == NULL;
    blood_ui_close(h);
    return ok;
}

// A layer that keeps the last texture it handed out, to read back what a frame put on screen.
@interface SmokeCaptureMetalLayer : CAMetalLayer
@property (nonatomic, strong) id<MTLTexture> last;
@end

@implementation SmokeCaptureMetalLayer
- (id<CAMetalDrawable>)nextDrawable {
    id<CAMetalDrawable> drawable = [super nextDrawable];
    self.last = drawable.texture;
    return drawable;
}
@end

enum { FX_W = 192, FX_H = 128, FX_BYTES = FX_W * FX_H * 4 };

// The texels of a layer's texture that nothing draws to any more.
static bool fx_read(id<MTLTexture> t, uint8_t *out) {
    if (!t || t.framebufferOnly || t.width != FX_W || t.height != FX_H) return false;
    id<MTLBuffer> buf = [t.device newBufferWithLength:FX_BYTES options:MTLResourceStorageModeShared];
    id<MTLCommandBuffer> cb = [[t.device newCommandQueue] commandBuffer];
    id<MTLBlitCommandEncoder> blit = [cb blitCommandEncoder];
    [blit copyFromTexture:t sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0)
               sourceSize:MTLSizeMake(FX_W, FX_H, 1) toBuffer:buf destinationOffset:0
        destinationBytesPerRow:FX_W * 4 destinationBytesPerImage:FX_BYTES];
    [blit endEncoding];
    [cb commit];
    [cb waitUntilCompleted];
    if (cb.status != MTLCommandBufferStatusCompleted) return false;
    memcpy(out, buf.contents, FX_BYTES);
    return true;
}

static UiMetal *fx_open(CAMetalLayer *layer) {
    return ui_metal_create((__bridge void *)layer, FX_W / 2, FX_H / 2, 2.0f, layer == nil);
}

static bool fx_draw(UiMetal *m, const QuadInst *q, uint32_t qn, const StrokeInst *s, uint32_t sn) {
    return ui_metal_render_frame(m, q, qn, NULL, 0, NULL, 0, NULL, 0, NULL, 0, s, sn, NULL, 0, NULL, 0, 0, 0) != 0u;
}

// What an offscreen frame holds, through the effect shaders or, with reject, as if they did not build.
static bool fx_shot(const QuadInst *q, uint32_t qn, const StrokeInst *s, uint32_t sn, bool reject, uint8_t *out) {
    UiMetal *m = fx_open(nil);
    if (!m) return false;
    ui_metal_test_reject_effects(m, reject);
    bool ok = fx_draw(m, q, qn, s, sn) && ui_metal_read_pixels(m, out, FX_BYTES) == FX_BYTES;
    ui_metal_destroy(m);
    return ok;
}

// Liquid glass and sRGB strokes, on either layer, reach a window's drawables exactly as they reach an
// offscreen frame. Where they cannot be drawn, the same quads and strokes show as plain ones.
// `out_live` counts the layers read back: four windows' own and one overlay, less any that had no
// drawable to show for the frame.
static bool verify_effect_layers(int *out_live) {
    static uint8_t got[FX_BYTES], want[FX_BYTES], bare[FX_BYTES];
    QuadInst q[3] = { quad(0, 0, 96, 64, 0.1f, 0.2f, 0.4f), quad(20, 28, 60, 8, 0.9f, 0.1f, 0.1f), quad(24, 14, 48, 36, 0, 0, 0) };
    q[2].fill = (blood_f16x4){ 0.02f, 0.06f, 0.02f, 0.3f };
    q[2].border = (blood_f16x4){ 1, 1, 0, 0.5f };
    q[2].second_ink = (blood_f16x4){ 0.2f, 0.2f, 0.2f, 0.2f };
    StrokeInst s[2] = { wire(0, 1), wire(0, 1) };
    for (int i = 0; i < 2; i++) {
        s[i].ctrl = (blood_f32x4){ 10, i ? 54 : 10, 48, 32 };
        s[i].end_w = (blood_f32x4){ 86, i ? 10 : 54, 1.5f, 88 };
        s[i].arc = (blood_f16x4){ 0, 1, 0, 0 };
        s[i].meta[3] = 0u;
    }
    const uint32_t liquid = 2u | 8u | 16u, srgb = 32u, overlay = 4u;
    bool ok = fx_shot(q, 2, NULL, 0, false, bare);
    *out_live = 0;
    for (uint32_t i = 0; i < 4 && ok; i++) {
        uint32_t layer_flag = i >= 2 ? overlay : 0u, qn = (i & 1u) ? 3u : 2u, sn = (i & 1u) ? 0u : 2u;
        q[2].flags = liquid | layer_flag;
        s[0].meta[2] = s[1].meta[2] = 1u | srgb | layer_flag;
        ok = fx_shot(q, qn, s, sn, false, want) && memcmp(want, bare, FX_BYTES) != 0;
        SmokeCaptureMetalLayer *layer = [SmokeCaptureMetalLayer layer];
        UiMetal *m = fx_open(layer);
        if (!m) return false;
        // Until a frame has an effect, drawables stay display-only, which is cheaper.
        (void)fx_draw(m, q, 2, NULL, 0);
        bool cheap = layer.last.framebufferOnly;
        (void)fx_draw(m, q, qn, s, sn);
        ui_metal_destroy(m); // Waits for the frame.
        // A machine without a display hands out no drawables.
        if (!layer.last) continue;
        *out_live += 1;
        ok = ok && cheap && fx_read(layer.last, got) && memcmp(got, want, FX_BYTES) == 0;
        if (!ok) fprintf(stderr, "effect_layers failed: scene %u display-only first=%d then=%d\n", i, cheap, layer.last.framebufferOnly);
    }

    // Without the shaders: the glass in its own fill and border, the strokes blended as plain ones.
    q[2].flags = liquid;
    s[0].meta[2] = s[1].meta[2] = 1u | srgb;
    bool plain = fx_shot(q, 3, s, 2, true, got);
    q[2].flags = 0u;
    s[0].meta[2] = s[1].meta[2] = 1u;
    plain = plain && fx_shot(q, 3, s, 2, false, want) && memcmp(got, want, FX_BYTES) == 0;
    if (!plain) fprintf(stderr, "effect_layers failed: fallback\n");

    // A second layer for the overlay has no pixels under it to blur: glass shows its own paint there.
    SmokeCaptureMetalLayer *base = [SmokeCaptureMetalLayer layer], *over = [SmokeCaptureMetalLayer layer];
    UiMetal *m = fx_open(base);
    if (!m) return false;
    ui_metal_set_overlay_layer(m, (__bridge void *)over);
    q[2].flags = liquid | overlay;
    s[0].meta[2] = s[1].meta[2] = 1u | srgb | overlay;
    (void)fx_draw(m, q, 3, s, 2);
    ui_metal_destroy(m);
    if (over.last) {
        *out_live += 1;
        q[2].flags = overlay;
        bool split = fx_shot(q + 2, 1, s, 2, false, want) && fx_read(over.last, got) && memcmp(got, want, FX_BYTES) == 0;
        if (!split) fprintf(stderr, "effect_layers failed: overlay layer display-only=%d\n", over.last.framebufferOnly);
        ok = ok && split;
    }
    return ok && plain;
}

static uint32_t smoke_drain_ev_keys(uint64_t h, HostEvent *first_out) {
    uint32_t count = 0u;
    HostEvent evs[16];
    for (int pass = 0; pass < 8; pass++) {
        uint64_t n = blood_ui_poll(h, 0, evs, 16);
        for (uint64_t i = 0; i < n; i++) {
            if (evs[i].kind == 7u) {
                if (count == 0u && first_out) *first_out = evs[i];
                count++;
            }
        }
        if (n == 0u) break;
    }
    return count;
}

static void smoke_drain_all_events(uint64_t h) {
    HostEvent evs[16];
    for (int pass = 0; pass < 16; pass++) {
        if (blood_ui_poll(h, 0, evs, 16) == 0u) break;
    }
}

static bool smoke_check_edit_validation(
    NSView *mv,
    NSArray<NSMenuItem *> *items,
    const bool *want,
    const char *label
) {
    id<NSMenuItemValidation> menu_val = (id<NSMenuItemValidation>)mv;
    id<NSUserInterfaceValidations> ui_val = (id<NSUserInterfaceValidations>)mv;
    for (NSUInteger i = 0; i < items.count; i++) {
        NSMenuItem *it = items[i];
        BOOL got_menu = [menu_val validateMenuItem:it];
        BOOL got_ui = [ui_val validateUserInterfaceItem:it];
        BOOL exp = want[i] ? YES : NO;
        if (got_menu != exp || got_ui != exp) {
            fprintf(stderr, "edit_responder failed (%s): item=%s want=%d menu=%d ui=%d\n",
                    label, it.title.UTF8String, exp ? 1 : 0, got_menu ? 1 : 0, got_ui ? 1 : 0);
            return false;
        }
    }
    return true;
}

static unsigned short smoke_keycode_for_char(NSWindow *win, unichar target, unsigned short fallback_kc, bool *matched_out) {
    if (matched_out) *matched_out = false;
    for (unsigned short kc = 0; kc < 128; kc++) {
        NSEvent *probe = [NSEvent keyEventWithType:NSEventTypeKeyDown
                                          location:NSZeroPoint
                                     modifierFlags:0
                                         timestamp:0.0
                                      windowNumber:win.windowNumber
                                           context:nil
                                        characters:@""
                       charactersIgnoringModifiers:@""
                                         isARepeat:NO
                                           keyCode:kc];
        if (!probe) continue;
        NSString *base = [probe charactersByApplyingModifiers:0];
        if (base.length == 1) {
            unichar c = [base characterAtIndex:0];
            if (c >= 'A' && c <= 'Z') c += 32;
            if (c == target) {
                if (matched_out) *matched_out = true;
                return kc;
            }
        }
    }
    return fallback_kc;
}

static bool smoke_post_cmd_key(
    NSWindow *win, NSEventModifierFlags mods, NSString *chars, unsigned short kc, BOOL is_repeat
) {
    NSEvent *e = [NSEvent keyEventWithType:NSEventTypeKeyDown
                                  location:NSZeroPoint
                             modifierFlags:mods
                                 timestamp:0.0
                              windowNumber:win.windowNumber
                                   context:nil
                                characters:chars
               charactersIgnoringModifiers:chars
                                 isARepeat:is_repeat
                                   keyCode:kc];
    if (!e) return false;
    [NSApp postEvent:e atStart:NO];
    return true;
}

static NSArray<NSString *> *subview_classes(NSView *root) {
    NSMutableArray<NSString *> *names = [NSMutableArray array];
    for (NSView *v in root.subviews) [names addObject:NSStringFromClass(v.class)];
    return names;
}

static uint64_t webview_sync(uint64_t h, uint64_t view_id, const char *url, NSRect r, bool visible) {
    return blood_ui_embed_webview_sync(h, view_id, (const uint8_t *)url, strlen(url),
        (float)r.origin.x, (float)r.origin.y, (float)r.size.width, (float)r.size.height, visible ? 1uLL : 0uLL);
}

static bool webview_url_is(uint64_t h, uint64_t view_id, const char *want) {
    uint8_t buf[64] = { 0 };
    uint64_t len = strlen(want);
    return blood_ui_embed_webview_url(h, view_id, NULL, 0uLL) == len
        && (len == 0uLL || blood_ui_embed_webview_url(h, view_id, buf, len - 1uLL) == 0uLL)
        && blood_ui_embed_webview_url(h, view_id, buf, sizeof(buf)) == len
        && memcmp(buf, want, (size_t)len) == 0;
}

@interface UiSmokeNavAction : NSObject
@property (nonatomic, copy) NSURLRequest *request;
@end

@implementation UiSmokeNavAction
@end

static NSInteger smoke_embed_nav_policy(id nav_del, NSView *web, const char *url_cstr) {
    UiSmokeNavAction *act = [[UiSmokeNavAction alloc] init];
    if (url_cstr) {
        NSURL *u = [NSURL URLWithString:[NSString stringWithUTF8String:url_cstr]];
        act.request = u ? [NSURLRequest requestWithURL:u] : nil;
    }
    __block NSInteger decided = -1;
    SEL sel = @selector(webView:decidePolicyForNavigationAction:decisionHandler:);
    ((void (*)(id, SEL, id, id, void (^)(NSInteger)))objc_msgSend)(nav_del, sel, web, act, ^(NSInteger policy) {
        decided = policy;
    });
    return decided;
}

// A refused URL returns 0 before a web view exists, and leaves a mounted one as it was. A mounted
// one sits under overlays, follows sync, enforces navigation policy, and goes away on close and adopt.
static bool verify_embed_webview(void) {
    if (![NSThread isMainThread]) return false;
    @autoreleasepool {
        [NSApplication sharedApplication];
        const char title[] = "embed-webview";
        uint64_t h = blood_ui_open(400, 300, (const uint8_t *)title, sizeof(title) - 1u,
            UI_WINDOW_STANDARD | UI_WINDOW_START_HIDDEN | UI_WINDOW_SCALE_1X);
        NSView *root = h ? ((__bridge NSWindow *)blood_mac_nswindow(h)).contentView : nil;
        if (!root) {
            if (h) blood_ui_close(h);
            fprintf(stderr, "embed_webview failed: open\n");
            return false;
        }
        const char *step = NULL;
#define CHECK_STEP(name, cond) do { if (!step && !(cond)) step = (name); } while (0)
        const NSRect at = NSMakeRect(10.0, 20.0, 200.0, 100.0);
        NSArray<NSString *> *bare = subview_classes(root);

        const char *refused[] = {
            "javascript:alert(1)", "JavaScript:alert(1)", " javascript:alert(1)", "file:///etc/hosts", "data:text/html,x",
            "blob:https://example.com/x", "example.com", "https://", "http:example.com", "https://[", "\xff\xfe",
        };
        for (size_t i = 0u; i < sizeof(refused) / sizeof(refused[0]); i++) {
            CHECK_STEP(refused[i], webview_sync(h, 7uLL, refused[i], at, true) == 0uLL);
            CHECK_STEP(refused[i], [subview_classes(root) isEqualToArray:bare] && webview_url_is(h, 7uLL, ""));
            CHECK_STEP(refused[i], blood_ui_embed_webview_close(h, 7uLL) == 0uLL);
        }
        const uint8_t nul_url[] = "https://a.example\0b";
        CHECK_STEP("nul", blood_ui_embed_webview_sync(h, 7uLL, nul_url, sizeof(nul_url) - 1u, 0.0f, 0.0f, 9.0f, 9.0f, 1uLL) == 0uLL);
        CHECK_STEP("null url", blood_ui_embed_webview_sync(h, 7uLL, NULL, 4uLL, 0.0f, 0.0f, 9.0f, 9.0f, 1uLL) == 0uLL);
        CHECK_STEP("zero id", webview_sync(h, 0uLL, "about:blank", at, true) == 0uLL);
        CHECK_STEP("nan", webview_sync(h, 7uLL, "about:blank", NSMakeRect(NAN, 0.0, 9.0, 9.0), true) == 0uLL);
        CHECK_STEP("still bare", [subview_classes(root) isEqualToArray:bare]);

        CHECK_STEP("mount", webview_sync(h, 7uLL, "about:blank", at, true) == 1uLL);
        NSView *web = root.subviews.lastObject;
        CHECK_STEP("class", [NSStringFromClass(web.class) isEqualToString:@"WKWebView"] && root.subviews.count == bare.count + 1u);
        id nav_del = ((id (*)(id, SEL))objc_msgSend)(web, @selector(navigationDelegate));
        CHECK_STEP("nav delegate", nav_del != nil
            && [nav_del respondsToSelector:@selector(webView:decidePolicyForNavigationAction:decisionHandler:)]);
        if (nav_del) {
            CHECK_STEP("nav allow https", smoke_embed_nav_policy(nav_del, web, "https://example.com/a") == 1);
            CHECK_STEP("nav allow http", smoke_embed_nav_policy(nav_del, web, "http://localhost:8080/") == 1);
            CHECK_STEP("nav allow about", smoke_embed_nav_policy(nav_del, web, "about:blank") == 1);
            CHECK_STEP("nav cancel app scheme", smoke_embed_nav_policy(nav_del, web, "myapp://launch") == 0);
            CHECK_STEP("nav cancel ssh", smoke_embed_nav_policy(nav_del, web, "ssh://example.com") == 0);
            CHECK_STEP("nav cancel file", smoke_embed_nav_policy(nav_del, web, "file:///etc/hosts") == 0);
            CHECK_STEP("nav cancel js", smoke_embed_nav_policy(nav_del, web, "javascript:alert(1)") == 0);
            CHECK_STEP("nav cancel data", smoke_embed_nav_policy(nav_del, web, "data:text/html,x") == 0);
            CHECK_STEP("nav cancel hostless", smoke_embed_nav_policy(nav_del, web, "https://") == 0);
            CHECK_STEP("nav cancel nil", smoke_embed_nav_policy(nav_del, web, NULL) == 0);
        }
        CGFloat top = root.isFlipped ? 20.0 : root.bounds.size.height - 120.0;
        CHECK_STEP("frame", !web.isHidden && NSEqualRects(web.frame, NSMakeRect(10.0, top, 200.0, 100.0)));
        CHECK_STEP("url", webview_url_is(h, 7uLL, "about:blank"));

        CHECK_STEP("refuse mounted", webview_sync(h, 7uLL, "file:///etc/hosts", NSMakeRect(0.0, 0.0, 50.0, 50.0), false) == 0uLL);
        CHECK_STEP("unchanged", !web.isHidden && NSEqualRects(web.frame, NSMakeRect(10.0, top, 200.0, 100.0))
            && webview_url_is(h, 7uLL, "about:blank"));

        ClipRect over = { .rect = (blood_f32x4){ 50.0f, 50.0f, 120.0f, 80.0f } };
        CHECK_STEP("overlay hits", blood_ui_set_overlay_hits(h, &over, 1uLL, 1uLL) == 1uLL);
        (void)blood_ui_present_frame(h, NULL, 0, NULL, 0, NULL, 0, NULL, 0, NULL, 0, NULL, 0, NULL, 0, NULL, 0, 0, 0);
        CHECK_STEP("second", webview_sync(h, 8uLL, "about:blank", at, true) == 1uLL);
        NSArray<NSString *> *order = subview_classes(root);
        CHECK_STEP("under overlay", order.count == bare.count + 3u && [order.lastObject isEqualToString:@"UiOverlayMetalView"]);

        CHECK_STEP("hide", webview_sync(h, 7uLL, "", NSMakeRect(30.0, 40.0, 150.0, 80.0), false) == 1uLL && web.isHidden);
        CHECK_STEP("kept page", webview_url_is(h, 7uLL, "about:blank") && web.frame.size.width == 150.0);
        CHECK_STEP("empty rect", webview_sync(h, 7uLL, "", NSMakeRect(30.0, 40.0, 0.0, 80.0), true) == 1uLL && web.isHidden);

        CHECK_STEP("reload", blood_ui_embed_webview_nav(h, 7uLL, UI_WEBVIEW_NAV_RELOAD) == 1uLL);
        CHECK_STEP("stop", blood_ui_embed_webview_nav(h, 7uLL, UI_WEBVIEW_NAV_STOP) == 1uLL);
        CHECK_STEP("no history", blood_ui_embed_webview_nav(h, 7uLL, UI_WEBVIEW_NAV_BACK) == 0uLL
            && blood_ui_embed_webview_nav(h, 7uLL, UI_WEBVIEW_NAV_FORWARD) == 0uLL);
        CHECK_STEP("bad op", blood_ui_embed_webview_nav(h, 7uLL, 4u) == 0uLL);

        for (uint64_t id = 20uLL; id < 34uLL; id++) CHECK_STEP("fill", webview_sync(h, id, "", at, false) == 1uLL);
        CHECK_STEP("full", webview_sync(h, 40uLL, "", at, false) == 0uLL && root.subviews.count == bare.count + 17u);

        CHECK_STEP("close one", blood_ui_embed_webview_close(h, 7uLL) == 1uLL && web.superview == nil
            && ((id (*)(id, SEL))objc_msgSend)(web, @selector(navigationDelegate)) == nil);
        CHECK_STEP("gone", blood_ui_embed_webview_nav(h, 7uLL, UI_WEBVIEW_NAV_STOP) == 0uLL && webview_url_is(h, 7uLL, ""));
        CHECK_STEP("close all", blood_ui_embed_webview_close(h, 0uLL) == 1uLL && ![subview_classes(root) containsObject:@"WKWebView"]);

        CHECK_STEP("remount", webview_sync(h, 9uLL, "about:blank", at, true) == 1uLL);
        uint64_t adopted = blood_ui_adopt(h);
        if (adopted) h = adopted;
        CHECK_STEP("adopt", adopted != 0uLL && ![subview_classes(root) containsObject:@"WKWebView"]);
        CHECK_STEP("remount for close", webview_sync(h, 9uLL, "about:blank", at, true) == 1uLL);
        blood_ui_close(h);
        CHECK_STEP("window close", ![subview_classes(root) containsObject:@"WKWebView"]);
#undef CHECK_STEP
        if (step) fprintf(stderr, "embed_webview failed: %s\n", step);
        return step == NULL;
    }
}

static bool verify_edit_responder(void) {
    if (![NSThread isMainThread]) {
        fprintf(stderr, "edit_responder failed: not on main thread\n");
        return false;
    }
    @autoreleasepool {
        [NSApplication sharedApplication];
        if (!NSApp) {
            fprintf(stderr, "edit_responder failed: no NSApp\n");
            return false;
        }
        const char title[] = "edit-responder";
        uint64_t h = blood_ui_open(240, 120, (const uint8_t *)title, sizeof(title) - 1,
            UI_WINDOW_STANDARD | UI_WINDOW_START_HIDDEN | UI_WINDOW_SCALE_1X);
        if (!h) {
            fprintf(stderr, "edit_responder failed: open\n");
            return false;
        }
        NSWindow *win = (__bridge NSWindow *)blood_mac_nswindow(h);
        Class mvCls = NSClassFromString(@"UiMetalView");
        NSView *mv = nil;
        if (win && mvCls) {
            for (NSView *sub in win.contentView.subviews) {
                if ([sub isKindOfClass:mvCls]) {
                    mv = sub;
                    break;
                }
            }
        }
        if (!win || !mv) {
            fprintf(stderr, "edit_responder failed: missing window or UiMetalView\n");
            blood_ui_close(h);
            return false;
        }
        smoke_drain_all_events(h);

        typedef struct {
            const char *name;
            SEL sel;
            uint32_t mods;
            int32_t key;
            int32_t hw_kc;
        } EditActionCase;

        const EditActionCase actions[7] = {
            { "Undo",       @selector(undo:),      UI_MOD_CMD,                'z',              0                 },
            { "Redo",       @selector(redo:),      UI_MOD_CMD | UI_MOD_SHIFT, 'z',              0                 },
            { "Cut",        @selector(cut:),       UI_MOD_CMD,                'x',              0                 },
            { "Copy",       @selector(copy:),      UI_MOD_CMD,                'c',              0                 },
            { "Paste",      @selector(paste:),     UI_MOD_CMD,                'v',              0                 },
            { "Select All", @selector(selectAll:), UI_MOD_CMD,                'a',              0                 },
            { "Delete",     @selector(delete:),    0u,                        UI_KEY_BACKSPACE, (int32_t)kVK_Delete },
        };

        // 1. Selector response and validation protocol conformance.
        for (size_t i = 0; i < 7; i++) {
            if (![mv respondsToSelector:actions[i].sel]) {
                fprintf(stderr, "edit_responder failed: UiMetalView does not respond to %s\n", actions[i].name);
                blood_ui_close(h);
                return false;
            }
        }
        if (![mv respondsToSelector:@selector(validateMenuItem:)] ||
            ![mv respondsToSelector:@selector(validateUserInterfaceItem:)] ||
            ![mv conformsToProtocol:@protocol(NSMenuItemValidation)] ||
            ![mv conformsToProtocol:@protocol(NSUserInterfaceValidations)]) {
            fprintf(stderr, "edit_responder failed: missing validation methods or protocol conformance\n");
            blood_ui_close(h);
            return false;
        }

        // Locate real Edit submenu built by build_native_menus.
        NSMenu *editMenu = nil;
        for (NSMenuItem *top in [NSApp mainMenu].itemArray) {
            if (top.submenu && [top.submenu.title isEqualToString:@"Edit"]) {
                editMenu = top.submenu;
                break;
            }
        }
        if (!editMenu) {
            fprintf(stderr, "edit_responder failed: missing Edit menu in mainMenu\n");
            blood_ui_close(h);
            return false;
        }
        NSMutableArray<NSMenuItem *> *testItems = [NSMutableArray arrayWithCapacity:7];
        for (size_t i = 0; i < 7; i++) {
            NSMenuItem *found = nil;
            for (NSMenuItem *it in editMenu.itemArray) {
                if (it.action == actions[i].sel) {
                    found = it;
                    break;
                }
            }
            if (i < 6 && !found) {
                fprintf(stderr, "edit_responder failed: Edit menu missing %s\n", actions[i].name);
                blood_ui_close(h);
                return false;
            }
            if (!found) {
                found = [[NSMenuItem alloc] initWithTitle:[NSString stringWithUTF8String:actions[i].name]
                                                   action:actions[i].sel
                                            keyEquivalent:@""];
            }
            [testItems addObject:found];
        }

        const bool want_none[7]          = { false, false, false, false, false, false, false };
        const bool want_unfocused[7]     = { false, false, false, true,  false, false, false };
        const bool want_caret_only[7]    = { true,  true,  true,  true,  true,  true,  false };
        const bool want_selected[7]      = { true,  true,  true,  true,  true,  true,  true  };

        UiImeCursor on_cur  = { .x = 12.0f, .y = 14.0f, .w = 2.0f, .h = 16.0f, .sel_start = 2u, .sel_end = 2u, .active = 1u };
        UiImeCursor sel_cur = { .x = 12.0f, .y = 14.0f, .w = 2.0f, .h = 16.0f, .sel_start = 1u, .sel_end = 4u, .active = 1u };
        UiImeCursor off_cur = { .x = 0.0f,  .y = 0.0f,  .w = 0.0f, .h = 0.0f,  .sel_start = 0u, .sel_end = 0u, .active = 0u };

        bool ok = true;
        // 1a. Not first responder: all Edit items disabled (even copy: and even with active selected IME cursor).
        (void)[win makeFirstResponder:nil];
        ok = ok && smoke_check_edit_validation(mv, testItems, want_none, "not_fr_unfocused");
        ok = ok && blood_ui_set_ime_cursor(h, &sel_cur, 1u) == 1u;
        ok = ok && smoke_check_edit_validation(mv, testItems, want_none, "not_fr_focused");
        ok = ok && blood_ui_set_ime_cursor(h, &off_cur, 1u) == 1u;

        // 1b. First responder, no field focused: copy: YES, others NO.
        ok = ok && [win makeFirstResponder:mv];
        ok = ok && smoke_check_edit_validation(mv, testItems, want_unfocused, "fr_unfocused");
        id<NSMenuItemValidation> mv_mval = (id<NSMenuItemValidation>)mv;
        id<NSUserInterfaceValidations> mv_uval = (id<NSUserInterfaceValidations>)mv;
        NSMenuItem *unknownItem = [[NSMenuItem alloc] initWithTitle:@"Unknown"
                                                             action:NSSelectorFromString(@"bloodUnknownEditAction:")
                                                      keyEquivalent:@""];
        NSMenuItem *nullActionItem = [[NSMenuItem alloc] initWithTitle:@"Null" action:NULL keyEquivalent:@""];
        id nil_item = nil;
        if ([mv_mval validateMenuItem:unknownItem] || [mv_uval validateUserInterfaceItem:unknownItem] ||
            [mv_mval validateMenuItem:nullActionItem] || [mv_uval validateUserInterfaceItem:nullActionItem] ||
            [mv_uval validateUserInterfaceItem:nil_item]) {
            fprintf(stderr, "edit_responder failed: unknown/null/nil item unexpectedly validated YES\n");
            ok = false;
        }

        // 1c. Delete state (a): focused field with caret only (sel_start == sel_end) ->
        //     Undo..Select All YES, Delete NO, and direct/tryToPerform delete: pushes 0 events.
        ok = ok && blood_ui_set_ime_cursor(h, &on_cur, 1u) == 1u;
        ok = ok && smoke_check_edit_validation(mv, testItems, want_caret_only, "fr_caret_only");
        if (ok) {
            smoke_drain_all_events(h);
            ((void (*)(id, SEL, id))objc_msgSend)(mv, @selector(delete:), testItems[6]);
            (void)[win.firstResponder tryToPerform:@selector(delete:) with:testItems[6]];
            if (smoke_drain_ev_keys(h, NULL) != 0u) {
                fprintf(stderr, "edit_responder failed: caret-only delete: unexpectedly pushed EV_KEY\n");
                ok = false;
            }
        }
        if ([mv_mval validateMenuItem:unknownItem]) {
            fprintf(stderr, "edit_responder failed: unknown item validated YES while focused\n");
            ok = false;
        }

        // 1d. Delete state (b): IME composing (ime_preedit_len > 0) even with non-empty selection ->
        //     Delete NO, and direct/tryToPerform delete: pushes 0 events.
        ok = ok && blood_ui_set_ime_cursor(h, &sel_cur, 1u) == 1u;
        if (ok) {
            id<NSTextInputClient> ime_client = (id<NSTextInputClient>)mv;
            [ime_client setMarkedText:@"ka"
                        selectedRange:NSMakeRange(2, 0)
                     replacementRange:NSMakeRange(NSNotFound, 0)];
            smoke_drain_all_events(h);
            ok = ok && smoke_check_edit_validation(mv, testItems, want_caret_only, "fr_ime_composing");
            ((void (*)(id, SEL, id))objc_msgSend)(mv, @selector(delete:), testItems[6]);
            (void)[win.firstResponder tryToPerform:@selector(delete:) with:testItems[6]];
            if (smoke_drain_ev_keys(h, NULL) != 0u) {
                fprintf(stderr, "edit_responder failed: composing delete: unexpectedly pushed EV_KEY\n");
                ok = false;
            }
            [ime_client unmarkText];
            smoke_drain_all_events(h);
        }

        // 1e. Delete state (c): non-empty selection (sel_start != sel_end) and not composing ->
        //     all 7 Edit items YES (including Delete).
        ok = ok && smoke_check_edit_validation(mv, testItems, want_selected, "fr_selected");

        // 2. Calling each responder action directly AND via win.firstResponder tryToPerform:with:
        //    pushes exactly 1 expected EV_KEY chord (with sel_cur active so Delete is enabled).
        for (size_t i = 0; i < 7 && ok; i++) {
            smoke_drain_all_events(h);
            ((void (*)(id, SEL, id))objc_msgSend)(mv, actions[i].sel, testItems[i]);
            HostEvent ev = { 0 };
            uint32_t cnt = smoke_drain_ev_keys(h, &ev);
            if (cnt != 1u || ev.mods != actions[i].mods || ev.a != actions[i].key ||
                ev.b != actions[i].hw_kc || ev.t_ns == 0uLL) {
                fprintf(stderr, "edit_responder failed: direct %s cnt=%u mods=%u a=%d b=%d\n",
                        actions[i].name, cnt, ev.mods, ev.a, ev.b);
                ok = false;
                break;
            }
            if (i == 6) {
                // Rapid second delete: before next cursor update must not push a second Backspace.
                if ([mv_mval validateMenuItem:testItems[6]]) {
                    fprintf(stderr, "edit_responder failed: rapid second delete: still validated YES\n");
                    ok = false;
                    break;
                }
                ((void (*)(id, SEL, id))objc_msgSend)(mv, @selector(delete:), testItems[6]);
                if (smoke_drain_ev_keys(h, NULL) != 0u) {
                    fprintf(stderr, "edit_responder failed: rapid second delete: pushed second Backspace\n");
                    ok = false;
                    break;
                }
                if (blood_ui_set_ime_cursor(h, &sel_cur, 1u) != 1u) {
                    ok = false;
                    break;
                }
            }
            if (win.firstResponder != mv || ![win.firstResponder tryToPerform:actions[i].sel with:testItems[i]]) {
                fprintf(stderr, "edit_responder failed: firstResponder tryToPerform %s returned NO\n", actions[i].name);
                ok = false;
                break;
            }
            ev = (HostEvent){ 0 };
            cnt = smoke_drain_ev_keys(h, &ev);
            if (cnt != 1u || ev.mods != actions[i].mods || ev.a != actions[i].key ||
                ev.b != actions[i].hw_kc || ev.t_ns == 0uLL) {
                fprintf(stderr, "edit_responder failed: tryToPerform %s cnt=%u mods=%u a=%d b=%d\n",
                        actions[i].name, cnt, ev.mods, ev.a, ev.b);
                ok = false;
                break;
            }
        }

        // 2b. Hosted native sibling (NSTextView) as first responder: UiMetalView validates NO for
        //     all Edit items and responder-chain actions run on NSTextView (never touching the real
        //     system pasteboard and never leaking into Blood's inbox).
        if (ok) {
            ok = ok && blood_ui_set_ime_cursor(h, &sel_cur, 1u) == 1u;
            NSTextView *nativeText = [[NSTextView alloc] initWithFrame:NSMakeRect(0, 0, 120, 40)];
            nativeText.string = @"native";
            [nativeText setSelectedRange:NSMakeRange(0, 6)];
            [win.contentView addSubview:nativeText];
            ok = ok && [win makeFirstResponder:nativeText];
            ok = ok && smoke_check_edit_validation(mv, testItems, want_none, "hosted_sibling_fr");
            smoke_drain_all_events(h);
            SEL sib_sels[3] = { @selector(selectAll:), @selector(delete:), @selector(undo:) };
            for (size_t i = 0; i < 3 && ok; i++) {
                (void)[win.firstResponder tryToPerform:sib_sels[i] with:nil];
                if (i == 1 && [nativeText.string length] != 0u) {
                    fprintf(stderr, "edit_responder failed: hosted sibling delete: did not clear NSTextView (len=%lu)\n",
                            (unsigned long)[nativeText.string length]);
                    ok = false;
                }
            }
            if (smoke_drain_ev_keys(h, NULL) != 0u) {
                fprintf(stderr, "edit_responder failed: hosted sibling edit action leaked into Blood inbox\n");
                ok = false;
            }
            [nativeText removeFromSuperview];
            ok = ok && [win makeFirstResponder:mv];
        }

        // 2c. Deactivating field (even with non-empty stale sel_start != sel_end) returns to
        //     copy:-only and direct delete: pushes 0 events.
        UiImeCursor off_sel_cur = { .x = 0.0f, .y = 0.0f, .w = 0.0f, .h = 0.0f, .sel_start = 1u, .sel_end = 4u, .active = 0u };
        ok = ok && blood_ui_set_ime_cursor(h, &off_sel_cur, 1u) == 1u;
        ok = ok && smoke_check_edit_validation(mv, testItems, want_unfocused, "fr_inactive_with_sel");
        if (ok) {
            smoke_drain_all_events(h);
            ((void (*)(id, SEL, id))objc_msgSend)(mv, @selector(delete:), testItems[6]);
            if (smoke_drain_ev_keys(h, NULL) != 0u) {
                fprintf(stderr, "edit_responder failed: inactive-with-sel delete: unexpectedly pushed EV_KEY\n");
                ok = false;
            }
        }
        ok = ok && blood_ui_set_ime_cursor(h, &off_cur, 1u) == 1u;
        ok = ok && smoke_check_edit_validation(mv, testItems, want_unfocused, "fr_unfocused_again");

        // 3. Real keyboard key equivalents must NOT double-fire (unfocused and field-focused).
        typedef struct {
            const char *name;
            NSEventModifierFlags ns_mods;
            NSString *chars;
            unsigned short fallback_kc;
            uint32_t want_mods;
            int32_t want_a;
        } ChordCase;

        const ChordCase chords[6] = {
            { "Cmd+C",       NSEventModifierFlagCommand,                           @"c", kVK_ANSI_C, UI_MOD_CMD,                'c' },
            { "Cmd+V",       NSEventModifierFlagCommand,                           @"v", kVK_ANSI_V, UI_MOD_CMD,                'v' },
            { "Cmd+X",       NSEventModifierFlagCommand,                           @"x", kVK_ANSI_X, UI_MOD_CMD,                'x' },
            { "Cmd+Z",       NSEventModifierFlagCommand,                           @"z", kVK_ANSI_Z, UI_MOD_CMD,                'z' },
            { "Shift+Cmd+Z", NSEventModifierFlagCommand | NSEventModifierFlagShift, @"Z", kVK_ANSI_Z, UI_MOD_CMD | UI_MOD_SHIFT, 'z' },
            { "Cmd+A",       NSEventModifierFlagCommand,                           @"a", kVK_ANSI_A, UI_MOD_CMD,                'a' },
        };
        unsigned short chord_kcs[6];
        bool chord_exact[6];
        for (size_t i = 0; i < 6; i++) {
            chord_kcs[i] = smoke_keycode_for_char(win, (unichar)chords[i].want_a, chords[i].fallback_kc, &chord_exact[i]);
        }

        for (int focused = 0; focused < 2 && ok; focused++) {
            UiImeCursor c = focused ? on_cur : off_cur;
            ok = ok && blood_ui_set_ime_cursor(h, &c, 1u) == 1u;
            for (size_t i = 0; i < 6 && ok; i++) {
                smoke_drain_all_events(h);
                if (!smoke_post_cmd_key(win, chords[i].ns_mods, chords[i].chars, chord_kcs[i], NO)) {
                    ok = false;
                    break;
                }
                HostEvent ev = { 0 };
                uint32_t cnt = smoke_drain_ev_keys(h, &ev);
                if (cnt != 1u || ev.mods != chords[i].want_mods ||
                    (chord_exact[i] && ev.a != chords[i].want_a) ||
                    ev.b != (int32_t)chord_kcs[i]) {
                    fprintf(stderr, "edit_responder failed: key %s focused=%d cnt=%u mods=%u a=%d b=%d\n",
                            chords[i].name, focused, cnt, ev.mods, ev.a, ev.b);
                    ok = false;
                }
            }
        }

        // 3b. Repeated Cmd+V while field-focused still delivers exactly 1 EV_KEY with UI_MOD_REPEAT.
        if (ok) {
            smoke_drain_all_events(h);
            if (!smoke_post_cmd_key(win, NSEventModifierFlagCommand, @"v", chord_kcs[1], YES)) {
                ok = false;
            } else {
                HostEvent ev = { 0 };
                uint32_t cnt = smoke_drain_ev_keys(h, &ev);
                if (cnt != 1u || ev.mods != (UI_MOD_CMD | UI_MOD_REPEAT) ||
                    (chord_exact[1] && ev.a != 'v') ||
                    ev.b != (int32_t)chord_kcs[1]) {
                    fprintf(stderr, "edit_responder failed: repeat Cmd+V cnt=%u mods=%u a=%d b=%d\n",
                            cnt, ev.mods, ev.a, ev.b);
                    ok = false;
                }
            }
        }

        // 3c. Direct [win performKeyEquivalent:] for Cmd+C does not double-fire or push a stray event.
        if (ok) {
            smoke_drain_all_events(h);
            NSEvent *cmdC = [NSEvent keyEventWithType:NSEventTypeKeyDown
                                             location:NSZeroPoint
                                        modifierFlags:NSEventModifierFlagCommand
                                            timestamp:0.0
                                         windowNumber:win.windowNumber
                                              context:nil
                                           characters:@"c"
                          charactersIgnoringModifiers:@"c"
                                            isARepeat:NO
                                              keyCode:chord_kcs[0]];
            if (!cmdC || [win performKeyEquivalent:cmdC] || smoke_drain_ev_keys(h, NULL) != 0u) {
                fprintf(stderr, "edit_responder failed: win performKeyEquivalent: Cmd+C unexpectedly fired\n");
                ok = false;
            }
        }

        // 3d. Even if an app installs a custom submenu (not g_edit_menu) binding Cmd+C / Cmd+V to mv,
        //     menu_bar_perform_key + blood_ui_poll still emit exactly 1 EV_KEY (never 2).
        if (ok) {
            NSMenu *bar = [NSApp mainMenu];
            NSMenuItem *customTop = [[NSMenuItem alloc] initWithTitle:@"CustomEditTest" action:NULL keyEquivalent:@""];
            NSMenu *customSub = [[NSMenu alloc] initWithTitle:@"CustomEditTest"];
            NSMenuItem *cCopy = [customSub addItemWithTitle:@"Copy" action:@selector(copy:) keyEquivalent:@"c"];
            cCopy.target = mv;
            NSMenuItem *cPaste = [customSub addItemWithTitle:@"Paste" action:@selector(paste:) keyEquivalent:@"v"];
            cPaste.target = mv;
            customTop.submenu = customSub;
            [bar addItem:customTop];

            // Unfocused: Copy validates YES and fires once via custom menu (1 EV_KEY, no double-fire);
            // Paste validates NO so AppKit's performKeyEquivalent: swallows the disabled item (0 EV_KEY).
            ok = ok && blood_ui_set_ime_cursor(h, &off_cur, 1u) == 1u;
            smoke_drain_all_events(h);
            if (ok) {
                if (!smoke_post_cmd_key(win, NSEventModifierFlagCommand, @"c", chord_kcs[0], NO)) {
                    ok = false;
                } else {
                    HostEvent ev = { 0 };
                    uint32_t cnt = smoke_drain_ev_keys(h, &ev);
                    if (cnt != 1u || ev.mods != UI_MOD_CMD || ev.a != 'c') {
                        fprintf(stderr, "edit_responder failed: custom menu Cmd+C cnt=%u mods=%u a=%d\n", cnt, ev.mods, ev.a);
                        ok = false;
                    }
                }
            }
            if (ok) {
                if (!smoke_post_cmd_key(win, NSEventModifierFlagCommand, @"v", chord_kcs[1], NO)) {
                    ok = false;
                } else {
                    HostEvent ev = { 0 };
                    uint32_t cnt = smoke_drain_ev_keys(h, &ev);
                    if (cnt != 0u) {
                        fprintf(stderr, "edit_responder failed: custom menu unfocused Cmd+V cnt=%u mods=%u a=%d\n", cnt, ev.mods, ev.a);
                        ok = false;
                    }
                }
            }
            // Focused: Paste handled by custom menu (1 EV_KEY, no double-fire).
            ok = ok && blood_ui_set_ime_cursor(h, &on_cur, 1u) == 1u;
            if (ok) {
                if (!smoke_post_cmd_key(win, NSEventModifierFlagCommand, @"v", chord_kcs[1], NO)) {
                    ok = false;
                } else {
                    HostEvent ev = { 0 };
                    uint32_t cnt = smoke_drain_ev_keys(h, &ev);
                    if (cnt != 1u || ev.mods != UI_MOD_CMD || ev.a != 'v') {
                        fprintf(stderr, "edit_responder failed: custom menu focused Cmd+V cnt=%u mods=%u a=%d\n", cnt, ev.mods, ev.a);
                        ok = false;
                    }
                }
            }
            [bar removeItem:customTop];
        }

        // 4. Headless windowless UiMetalView and detached shellHandle == 0 safety.
        if (ok) {
            uint64_t hd = blood_ui_open(120, 80, (const uint8_t *)title, sizeof(title) - 1,
                UI_WINDOW_STANDARD | UI_WINDOW_HEADLESS_DAEMON | UI_WINDOW_SCALE_1X);
            if (!hd) {
                ok = false;
            } else {
                NSView *hv = [[mvCls alloc] initWithFrame:NSMakeRect(0, 0, 120, 80)];
                hv.shellHandle = hd;
                ok = ok && smoke_check_edit_validation(hv, testItems, want_unfocused, "headless_unfocused");
                ok = ok && blood_ui_set_ime_cursor(hd, &on_cur, 1u) == 1u;
                ok = ok && smoke_check_edit_validation(hv, testItems, want_caret_only, "headless_caret_only");
                ok = ok && blood_ui_set_ime_cursor(hd, &sel_cur, 1u) == 1u;
                ok = ok && smoke_check_edit_validation(hv, testItems, want_selected, "headless_selected");
                hv.shellHandle = 0uLL;
                ok = ok && smoke_check_edit_validation(hv, testItems, want_none, "headless_detached");
                ((void (*)(id, SEL, id))objc_msgSend)(hv, @selector(copy:), nil);
                ok = ok && smoke_drain_ev_keys(hd, NULL) == 0u;
                blood_ui_close(hd);
            }
        }

        blood_ui_close(h);
        return ok;
    }
}

static bool verify_text_context(void) {
    @autoreleasepool {
        static const char title[] = "text-context-test";
        uint64_t h = blood_ui_open(320, 180, (const uint8_t *)title, sizeof(title) - 1,
            UI_WINDOW_STANDARD | UI_WINDOW_START_HIDDEN);
        if (!h) {
            fprintf(stderr, "text_context failed: blood_ui_open returned 0\n");
            return false;
        }
        NSWindow *win = (__bridge NSWindow *)blood_mac_nswindow(h);
        Class mvCls = NSClassFromString(@"UiMetalView");
        NSView<NSTextInputClient> *mv = nil;
        if (win && mvCls) {
            for (NSView *sub in win.contentView.subviews) {
                if ([sub isKindOfClass:mvCls]) { mv = (NSView<NSTextInputClient> *)sub; break; }
            }
        }
        if (!win || !mv) {
            fprintf(stderr, "text_context failed: missing NSWindow or UiMetalView\n");
            blood_ui_close(h);
            return false;
        }
        (void)[win makeFirstResponder:mv];
        smoke_drain_all_events(h);

        bool ok = true;

        // 1. Input validation, >1 MiB rejection, and UTF-8 scalar boundary snapping on blood_ui_set_text_context.
        UiTextContext bad = { .id = 1uLL };
        ok = ok && blood_ui_set_text_context(0uLL, &bad, 1u, (const uint8_t *)"a", 1u) == 0uLL;
        ok = ok && blood_ui_set_text_context(h, NULL, 1u, (const uint8_t *)"a", 1u) == 0uLL;
        ok = ok && blood_ui_set_text_context(h, &bad, 1u, NULL, 1u) == 0uLL;
        ok = ok && blood_ui_set_text_context(h, NULL, 0u, NULL, 0u) == 1uLL;
        ok = ok && blood_ui_set_text_context(h, &bad, 1u, (const uint8_t *)"a", (1uLL << 20) + 1uLL) == 0uLL;
        ok = ok && [mv selectedRange].location == NSNotFound;
        if (!ok) {
            fprintf(stderr, "text_context failed: argument validation\n");
            blood_ui_close(h);
            return false;
        }

        // 2. Press-and-hold accent: "e" followed by insertText:@"é" replacementRange:{0, 1}
        //    queues UI_EV_SELECT(0, 1, rev_lo) right before guarded UI_EV_COMMIT("é").
        const uint8_t e_bytes[] = "e";
        UiTextContext ctx_e = {
            .id = 101uLL, .rev = 7uLL,
            .x = 20.0f, .y = 14.0f, .h = 18.0f, .size_pt = 14.0f,
            .sel_start = 1u, .sel_end = 1u, .face = 0u,
            .flags = UI_TEXT_CTX_EDITABLE,
        };
        ok = ok && blood_ui_set_text_context(h, &ctx_e, 1u, e_bytes, 1u) == 1uLL;
        smoke_drain_all_events(h);
        [mv insertText:@"\u00E9" replacementRange:NSMakeRange(0, 1)];
        HostEvent evs[16] = { 0 };
        uint64_t n = blood_ui_poll(h, 0, evs, 16);
        uint8_t com[1024] = { 0 };
        uint64_t clen = blood_ui_ime_commit(h, com, sizeof(com));
        if (!(n == 2uLL &&
              evs[0].kind == UI_EV_SELECT && evs[0].a == 0 && evs[0].b == 1 && evs[0].mods == 7u &&
              evs[1].kind == UI_EV_COMMIT && evs[1].mods == UI_COMMIT_GUARDED &&
              clen == 2uLL && memcmp(com, "\xC3\xA9", 2) == 0)) {
            fprintf(stderr, "text_context failed: accent replacementRange n=%llu k0=%u(%d..%d,m=%u) k1=%u(m=%u) clen=%llu\n",
                    (unsigned long long)n, evs[0].kind, evs[0].a, evs[0].b, evs[0].mods,
                    evs[1].kind, evs[1].mods, (unsigned long long)clen);
            ok = false;
        }

        // 2b. Back-to-back "e" then "é" {0,1} in ONE tick (no Blood poll between calls) resolves
        //     via optimistic host sync to [COMMIT("e"), SELECT(0,1,rev+1), COMMIT("é", GUARDED)].
        if (ok) {
            UiTextContext ctx_empty = {
                .id = 101uLL, .rev = 10uLL,
                .x = 20.0f, .y = 14.0f, .h = 18.0f, .size_pt = 14.0f,
                .sel_start = 0u, .sel_end = 0u, .face = 0u,
                .flags = UI_TEXT_CTX_EDITABLE,
            };
            ok = ok && blood_ui_set_text_context(h, &ctx_empty, 1u, (const uint8_t *)"", 0u) == 1uLL;
            smoke_drain_all_events(h);
            [mv insertText:@"e" replacementRange:NSMakeRange(NSNotFound, 0)];
            [mv insertText:@"\u00E9" replacementRange:NSMakeRange(0, 1)];
            n = blood_ui_poll(h, 0, evs, 16);
            uint8_t c0[16] = { 0 }, c1[16] = { 0 };
            uint64_t l0 = blood_ui_ime_commit(h, c0, sizeof(c0));
            uint64_t l1 = blood_ui_ime_commit(h, c1, sizeof(c1));
            NSAttributedString *opt_e = [mv attributedSubstringForProposedRange:NSMakeRange(0, 1) actualRange:NULL];
            if (!(n == 3uLL &&
                  evs[0].kind == UI_EV_COMMIT && evs[0].mods == 0u && l0 == 1uLL && c0[0] == 'e' &&
                  evs[1].kind == UI_EV_SELECT && evs[1].a == 0 && evs[1].b == 1 && evs[1].mods == 11u &&
                  evs[2].kind == UI_EV_COMMIT && evs[2].mods == UI_COMMIT_GUARDED &&
                  l1 == 2uLL && memcmp(c1, "\xC3\xA9", 2) == 0 &&
                  opt_e && [opt_e.string isEqualToString:@"\u00E9"])) {
                fprintf(stderr, "text_context failed: back-to-back one-tick accent n=%llu k0=%u k1=%u(m=%u) k2=%u\n",
                        (unsigned long long)n, evs[0].kind, evs[1].kind, evs[1].mods, evs[2].kind);
                ok = false;
            }
        }

        // 2c. Combining mark "ae\u0301" and Devanagari "कि" mid-grapheme outward expansion:
        //     replacing 'e' {1,1} with 'o' selects [1..4) and commits "o\u0301" -> "ao\u0301".
        if (ok) {
            const uint8_t comb_bytes[] = "ae\xCC\x81";
            UiTextContext ctx_comb = {
                .id = 105uLL, .rev = 3uLL,
                .x = 20.0f, .y = 14.0f, .h = 18.0f, .size_pt = 14.0f,
                .sel_start = 4u, .sel_end = 4u, .face = 0u,
                .flags = UI_TEXT_CTX_EDITABLE,
            };
            ok = ok && blood_ui_set_text_context(h, &ctx_comb, 1u, comb_bytes, 4u) == 1uLL;
            smoke_drain_all_events(h);
            [mv insertText:@"o" replacementRange:NSMakeRange(1, 1)];
            n = blood_ui_poll(h, 0, evs, 16);
            clen = blood_ui_ime_commit(h, com, sizeof(com));
            NSAttributedString *opt_comb = [mv attributedSubstringForProposedRange:NSMakeRange(0, 3) actualRange:NULL];
            if (!(n == 2uLL &&
                  evs[0].kind == UI_EV_SELECT && evs[0].a == 1 && evs[0].b == 4 && evs[0].mods == 3u &&
                  evs[1].kind == UI_EV_COMMIT && evs[1].mods == UI_COMMIT_GUARDED &&
                  clen == 3uLL && memcmp(com, "o\xCC\x81", 3) == 0 &&
                  opt_comb && [opt_comb.string isEqualToString:@"ao\u0301"])) {
                fprintf(stderr, "text_context failed: combining mark expansion n=%llu sel=%d..%d clen=%llu\n",
                        (unsigned long long)n, evs[0].a, evs[0].b, (unsigned long long)clen);
                ok = false;
            }

            // Devanagari "कि" (\xE0\xA4\x95 + \xE0\xA4\xBF): replacing vowel sign {1,1} with U+0940 preserves base "क".
            const uint8_t dev_bytes[] = "\xE0\xA4\x95\xE0\xA4\xBF";
            UiTextContext ctx_dev = ctx_comb;
            ctx_dev.id = 106uLL; ctx_dev.rev = 5uLL; ctx_dev.sel_start = 6u; ctx_dev.sel_end = 6u;
            ok = ok && blood_ui_set_text_context(h, &ctx_dev, 1u, dev_bytes, 6u) == 1uLL;
            smoke_drain_all_events(h);
            [mv insertText:@"\u0940" replacementRange:NSMakeRange(1, 1)];
            n = blood_ui_poll(h, 0, evs, 16);
            clen = blood_ui_ime_commit(h, com, sizeof(com));
            if (!(n == 2uLL &&
                  evs[0].kind == UI_EV_SELECT && evs[0].a == 0 && evs[0].b == 6 && evs[0].mods == 5u &&
                  evs[1].kind == UI_EV_COMMIT && evs[1].mods == UI_COMMIT_GUARDED &&
                  clen == 6uLL && memcmp(com, "\xE0\xA4\x95\xE0\xA5\x80", 6) == 0)) {
                fprintf(stderr, "text_context failed: Devanagari expansion n=%llu sel=%d..%d clen=%llu\n",
                        (unsigned long long)n, evs[0].a, evs[0].b, (unsigned long long)clen);
                ok = false;
            }

            // Thai "กำ" (U+0E01 + U+0E33) and Lao "ກຳ" (U+0E81 + U+0EB3): replacing sara am / am preserves base consonant.
            const uint8_t thai_bytes[] = "\xE0\xB8\x81\xE0\xB8\xB3";
            UiTextContext ctx_thai = ctx_dev;
            ctx_thai.id = 109uLL; ctx_thai.rev = 6uLL; ctx_thai.sel_start = 6u; ctx_thai.sel_end = 6u;
            ok = ok && blood_ui_set_text_context(h, &ctx_thai, 1u, thai_bytes, 6u) == 1uLL;
            smoke_drain_all_events(h);
            [mv insertText:@"\u0E32" replacementRange:NSMakeRange(1, 1)];
            n = blood_ui_poll(h, 0, evs, 16);
            clen = blood_ui_ime_commit(h, com, sizeof(com));
            if (!(n == 2uLL &&
                  evs[0].kind == UI_EV_SELECT && evs[0].a == 0 && evs[0].b == 6 && evs[0].mods == 6u &&
                  evs[1].kind == UI_EV_COMMIT && evs[1].mods == UI_COMMIT_GUARDED &&
                  clen == 6uLL && memcmp(com, "\xE0\xB8\x81\xE0\xB8\xB2", 6) == 0)) {
                fprintf(stderr, "text_context failed: Thai expansion n=%llu sel=%d..%d clen=%llu\n",
                        (unsigned long long)n, evs[0].a, evs[0].b, (unsigned long long)clen);
                ok = false;
            }

            const uint8_t lao_bytes[] = "\xE0\xBA\x81\xE0\xBA\xB3";
            UiTextContext ctx_lao = ctx_dev;
            ctx_lao.id = 110uLL; ctx_lao.rev = 7uLL; ctx_lao.sel_start = 6u; ctx_lao.sel_end = 6u;
            ok = ok && blood_ui_set_text_context(h, &ctx_lao, 1u, lao_bytes, 6u) == 1uLL;
            smoke_drain_all_events(h);
            [mv insertText:@"\u0EB2" replacementRange:NSMakeRange(1, 1)];
            n = blood_ui_poll(h, 0, evs, 16);
            clen = blood_ui_ime_commit(h, com, sizeof(com));
            if (!(n == 2uLL &&
                  evs[0].kind == UI_EV_SELECT && evs[0].a == 0 && evs[0].b == 6 && evs[0].mods == 7u &&
                  evs[1].kind == UI_EV_COMMIT && evs[1].mods == UI_COMMIT_GUARDED &&
                  clen == 6uLL && memcmp(com, "\xE0\xBA\x81\xE0\xBA\xB2", 6) == 0)) {
                fprintf(stderr, "text_context failed: Lao expansion n=%llu sel=%d..%d clen=%llu\n",
                        (unsigned long long)n, evs[0].a, evs[0].b, (unsigned long long)clen);
                ok = false;
            }

            // ZWNJ (U+200C) and Prepend (U+0600) align with UAX #29 clusters.
            const uint8_t zwnj_bytes[] = "a\xE2\x80\x8C" "b";
            UiTextContext ctx_zwnj = ctx_dev;
            ctx_zwnj.id = 111uLL; ctx_zwnj.rev = 8uLL; ctx_zwnj.sel_start = 5u; ctx_zwnj.sel_end = 5u;
            ok = ok && blood_ui_set_text_context(h, &ctx_zwnj, 1u, zwnj_bytes, 5u) == 1uLL;
            smoke_drain_all_events(h);
            [mv insertText:@"x" replacementRange:NSMakeRange(1, 1)];
            n = blood_ui_poll(h, 0, evs, 16);
            clen = blood_ui_ime_commit(h, com, sizeof(com));
            if (!(n == 2uLL &&
                  evs[0].kind == UI_EV_SELECT && evs[0].a == 0 && evs[0].b == 4 && evs[0].mods == 8u &&
                  evs[1].kind == UI_EV_COMMIT && clen == 2uLL && memcmp(com, "ax", 2) == 0)) {
                fprintf(stderr, "text_context failed: ZWNJ expansion n=%llu sel=%d..%d clen=%llu\n",
                        (unsigned long long)n, evs[0].a, evs[0].b, (unsigned long long)clen);
                ok = false;
            }

            const uint8_t prep_bytes[] = "\xD8\x80" "1";
            UiTextContext ctx_prep = ctx_dev;
            ctx_prep.id = 112uLL; ctx_prep.rev = 9uLL; ctx_prep.sel_start = 3u; ctx_prep.sel_end = 3u;
            ok = ok && blood_ui_set_text_context(h, &ctx_prep, 1u, prep_bytes, 3u) == 1uLL;
            smoke_drain_all_events(h);
            [mv insertText:@"2" replacementRange:NSMakeRange(1, 1)];
            n = blood_ui_poll(h, 0, evs, 16);
            clen = blood_ui_ime_commit(h, com, sizeof(com));
            if (!(n == 2uLL &&
                  evs[0].kind == UI_EV_SELECT && evs[0].a == 0 && evs[0].b == 3 && evs[0].mods == 9u &&
                  evs[1].kind == UI_EV_COMMIT && clen == 3uLL && memcmp(com, "\xD8\x80" "2", 3) == 0)) {
                fprintf(stderr, "text_context failed: Prepend expansion n=%llu sel=%d..%d clen=%llu\n",
                        (unsigned long long)n, evs[0].a, evs[0].b, (unsigned long long)clen);
                ok = false;
            }
        }

        // 2d. >1,023-byte replacement splits across guarded UTF-8 chunks without destroying text;
        //     >16 KiB oversized replacement fails closed before pushing UI_EV_SELECT.
        if (ok) {
            UiTextContext ctx_big_rep = {
                .id = 107uLL, .rev = 20uLL,
                .x = 20.0f, .y = 14.0f, .h = 18.0f, .size_pt = 14.0f,
                .sel_start = 5u, .sel_end = 5u, .face = 0u,
                .flags = UI_TEXT_CTX_EDITABLE,
            };
            ok = ok && blood_ui_set_text_context(h, &ctx_big_rep, 1u, (const uint8_t *)"hello", 5u) == 1uLL;
            smoke_drain_all_events(h);
            NSMutableString *s1500 = [NSMutableString stringWithCapacity:1500];
            for (int i = 0; i < 1500; i++) [s1500 appendString:@"x"];
            [mv insertText:s1500 replacementRange:NSMakeRange(0, 5)];
            n = blood_ui_poll(h, 0, evs, 16);
            uint8_t ch0[1024] = { 0 }, ch1[1024] = { 0 };
            uint64_t cl0 = blood_ui_ime_commit(h, ch0, sizeof(ch0));
            uint64_t cl1 = blood_ui_ime_commit(h, ch1, sizeof(ch1));
            if (!(n == 3uLL &&
                  evs[0].kind == UI_EV_SELECT && evs[0].a == 0 && evs[0].b == 5 && evs[0].mods == 20u &&
                  evs[1].kind == UI_EV_COMMIT && evs[1].mods == UI_COMMIT_GUARDED && cl0 == 1023uLL &&
                  evs[2].kind == UI_EV_COMMIT && evs[2].mods == UI_COMMIT_GUARDED && cl1 == 477uLL &&
                  [mv selectedRange].location == 1500u)) {
                fprintf(stderr, "text_context failed: 1500-byte chunked replacement n=%llu cl0=%llu cl1=%llu\n",
                        (unsigned long long)n, (unsigned long long)cl0, (unsigned long long)cl1);
                ok = false;
            }
            // Oversized 20,000-byte replacement fails closed without pushing UI_EV_SELECT.
            ok = ok && blood_ui_set_text_context(h, &ctx_big_rep, 1u, (const uint8_t *)"hello", 5u) == 1uLL;
            smoke_drain_all_events(h);
            NSMutableString *s20k = [NSMutableString stringWithCapacity:20000];
            for (int i = 0; i < 20000; i++) [s20k appendString:@"z"];
            [mv insertText:s20k replacementRange:NSMakeRange(0, 5)];
            n = blood_ui_poll(h, 0, evs, 16);
            NSAttributedString *still_hello = [mv attributedSubstringForProposedRange:NSMakeRange(0, 5) actualRange:NULL];
            if (!(n == 0uLL && still_hello && [still_hello.string isEqualToString:@"hello"])) {
                fprintf(stderr, "text_context failed: 20k replacement did not fail closed n=%llu\n", (unsigned long long)n);
                ok = false;
            }
        }

        // 2e. Empty-string range deletion (Dictation "delete that") queues SELECT + 0-byte guarded COMMIT,
        //     read-only field ignores insertText/setMarkedText, inbox_pop_paired never splits [SELECT, COMMIT],
        //     and switching ctx.id drops stale queued SELECT + guarded COMMIT without desyncing ime_commits.
        if (ok) {
            UiTextContext ctx_del = {
                .id = 108uLL, .rev = 30uLL,
                .x = 20.0f, .y = 14.0f, .h = 18.0f, .size_pt = 14.0f,
                .sel_start = 10u, .sel_end = 10u, .face = 0u,
                .flags = UI_TEXT_CTX_EDITABLE,
            };
            ok = ok && blood_ui_set_text_context(h, &ctx_del, 1u, (const uint8_t *)"hello wrld", 10u) == 1uLL;
            smoke_drain_all_events(h);
            [mv insertText:@"" replacementRange:NSMakeRange(6, 4)];
            n = blood_ui_poll(h, 0, evs, 16);
            NSAttributedString *after_del = [mv attributedSubstringForProposedRange:NSMakeRange(0, 6) actualRange:NULL];
            if (!(n == 2uLL &&
                  evs[0].kind == UI_EV_SELECT && evs[0].a == 6 && evs[0].b == 10 && evs[0].mods == 30u &&
                  evs[1].kind == UI_EV_COMMIT && evs[1].mods == UI_COMMIT_GUARDED && evs[1].a == 0 &&
                  after_del && [after_del.string isEqualToString:@"hello "])) {
                fprintf(stderr, "text_context failed: empty-string range deletion n=%llu a1=%d\n",
                        (unsigned long long)n, evs[1].a);
                ok = false;
            }

            // Read-only field ignores insertText & setMarkedText.
            UiTextContext ctx_ro = ctx_del;
            ctx_ro.flags = 0u;
            ok = ok && blood_ui_set_text_context(h, &ctx_ro, 1u, (const uint8_t *)"locked", 6u) == 1uLL;
            smoke_drain_all_events(h);
            [mv insertText:@"x" replacementRange:NSMakeRange(0, 1)];
            [mv setMarkedText:@"y" selectedRange:NSMakeRange(1, 0) replacementRange:NSMakeRange(0, 1)];
            if (blood_ui_poll(h, 0, evs, 16) != 0uLL) {
                fprintf(stderr, "text_context failed: read-only field accepted IME edit\n");
                ok = false;
            }

            // Atomic inbox pairing: [EV_MOVE, SELECT, COMMIT(GUARDED)] polled with ev_cap=2 never splits [SELECT, COMMIT],
            // and [EV_MOVE, PREEDIT(0), SELECT, COMMIT(COMPOSED|GUARDED)] polled with ev_cap=3 keeps all 3 together.
            ok = ok && blood_ui_set_text_context(h, &ctx_e, 1u, e_bytes, 1u) == 1uLL;
            smoke_drain_all_events(h);
            ok = ok && blood_ui_post_event(h, 3u, 0u, 16, 16) == 1uLL;
            [mv insertText:@"\u00E9" replacementRange:NSMakeRange(0, 1)];
            HostEvent pair_buf[3] = { 0 };
            uint64_t p1 = blood_ui_poll(h, 0, pair_buf, 2);
            uint64_t p2 = blood_ui_poll(h, 0, pair_buf, 2);
            clen = blood_ui_ime_commit(h, com, sizeof(com));
            if (!(p1 == 1uLL && p2 == 2uLL &&
                  pair_buf[0].kind == UI_EV_SELECT && pair_buf[1].kind == UI_EV_COMMIT &&
                  clen == 2uLL)) {
                fprintf(stderr, "text_context failed: atomic poll pairing p1=%llu p2=%llu k0=%u k1=%u\n",
                        (unsigned long long)p1, (unsigned long long)p2, pair_buf[0].kind, pair_buf[1].kind);
                ok = false;
            }
            ok = ok && blood_ui_set_text_context(h, &ctx_e, 1u, e_bytes, 1u) == 1uLL;
            [mv setMarkedText:@"a" selectedRange:NSMakeRange(1, 0) replacementRange:NSMakeRange(NSNotFound, 0)];
            smoke_drain_all_events(h);
            ok = ok && blood_ui_post_event(h, 3u, 0u, 16, 16) == 1uLL;
            [mv insertText:@"\u00E9" replacementRange:NSMakeRange(0, 1)];
            uint64_t q1 = blood_ui_poll(h, 0, pair_buf, 3);
            uint64_t q2 = blood_ui_poll(h, 0, pair_buf, 3);
            clen = blood_ui_ime_commit(h, com, sizeof(com));
            if (!(q1 == 1uLL && q2 == 3uLL &&
                  pair_buf[0].kind == UI_EV_PREEDIT && pair_buf[0].mods == 0u &&
                  pair_buf[1].kind == UI_EV_SELECT &&
                  pair_buf[2].kind == UI_EV_COMMIT && (pair_buf[2].mods & (UI_COMMIT_COMPOSED | UI_COMMIT_GUARDED)) == (UI_COMMIT_COMPOSED | UI_COMMIT_GUARDED) &&
                  clen == 2uLL)) {
                fprintf(stderr, "text_context failed: atomic 3-event pairing q1=%llu q2=%llu k=%u,%u,%u\n",
                        (unsigned long long)q1, (unsigned long long)q2, pair_buf[0].kind, pair_buf[1].kind, pair_buf[2].kind);
                ok = false;
            }

            // Switching ctx.id drops queued SELECT + guarded COMMIT without desyncing unguarded ime_commits,
            // EVEN when an earlier unguarded commit was already polled from inbox and awaits blood_ui_ime_commit.
            ok = ok && blood_ui_set_text_context(h, &ctx_e, 1u, e_bytes, 1u) == 1uLL;
            smoke_drain_all_events(h);
            [mv insertText:@"u" replacementRange:NSMakeRange(NSNotFound, 0)];
            [mv insertText:@"g" replacementRange:NSMakeRange(0, 1)];
            UiTextContext ctx_other = ctx_e;
            ctx_other.id = 999uLL;
            ok = ok && blood_ui_set_text_context(h, &ctx_other, 1u, (const uint8_t *)"other", 5u) == 1uLL;
            n = blood_ui_poll(h, 0, evs, 16);
            clen = blood_ui_ime_commit(h, com, sizeof(com));
            uint64_t extra = blood_ui_ime_commit(h, com, sizeof(com));
            if (!(n == 1uLL && evs[0].kind == UI_EV_COMMIT && evs[0].mods == 0u &&
                  clen == 1uLL && com[0] == 'u' && extra == 0uLL)) {
                fprintf(stderr, "text_context failed: ctx.id switch purge n=%llu clen=%llu extra=%llu\n",
                        (unsigned long long)n, (unsigned long long)clen, (unsigned long long)extra);
                ok = false;
            }
            // Mid-poll case: "first" is already polled (NOT yet popped from ime_commits), then guarded
            // "second" is queued and purged on ctx.id switch -> "first" MUST survive in ime_commits!
            ok = ok && blood_ui_set_text_context(h, &ctx_e, 1u, e_bytes, 1u) == 1uLL;
            smoke_drain_all_events(h);
            [mv insertText:@"first" replacementRange:NSMakeRange(NSNotFound, 0)];
            HostEvent polled_first[2] = { 0 };
            uint64_t pf_n = blood_ui_poll(h, 0, polled_first, 2);
            [mv insertText:@"second" replacementRange:NSMakeRange(0, 1)];
            ctx_other.id = 1000uLL;
            ok = ok && blood_ui_set_text_context(h, &ctx_other, 1u, (const uint8_t *)"other", 5u) == 1uLL;
            uint64_t after_purge_n = blood_ui_poll(h, 0, evs, 16);
            clen = blood_ui_ime_commit(h, com, sizeof(com));
            extra = blood_ui_ime_commit(h, com, sizeof(com));
            if (!(pf_n == 1uLL && polled_first[0].kind == UI_EV_COMMIT && after_purge_n == 0uLL &&
                  clen == 5uLL && memcmp(com, "first", 5) == 0 && extra == 0uLL)) {
                fprintf(stderr, "text_context failed: mid-poll purge corrupted polled commit pf=%llu after=%llu clen=%llu\n",
                        (unsigned long long)pf_n, (unsigned long long)after_purge_n, (unsigned long long)clen);
                ok = false;
            }
        }

        // 3. Emoji / UTF-16 surrogate pairs: "a😀b" (UTF-8 len 6, UTF-16 len 4),
        //    mid-scalar sel_start/sel_end snap outward, and replacementRange:{1, 2} -> UI_EV_SELECT(1, 5, rev_lo).
        const uint8_t emoji_bytes[] = "a\xF0\x9F\x98\x80" "b";
        UiTextContext ctx_em = {
            .id = 102uLL, .rev = 0x10000000BuLL,
            .x = 20.0f, .y = 14.0f, .h = 20.0f, .size_pt = 14.0f,
            .sel_start = 2u, .sel_end = 3u, .face = 0u,
            .flags = UI_TEXT_CTX_EDITABLE | UI_TEXT_CTX_CAN_UNDO,
        };
        ok = ok && blood_ui_set_text_context(h, &ctx_em, 1u, emoji_bytes, 6u) == 1uLL;
        NSRange sel_em = [mv selectedRange];
        if (!(sel_em.location == 1u && sel_em.length == 2u)) {
            fprintf(stderr, "text_context failed: emoji selectedRange=(%lu,%lu)\n",
                    (unsigned long)sel_em.location, (unsigned long)sel_em.length);
            ok = false;
        }
        smoke_drain_all_events(h);
        [mv insertText:@"\U0001F389" replacementRange:NSMakeRange(1, 2)];
        n = blood_ui_poll(h, 0, evs, 16);
        clen = blood_ui_ime_commit(h, com, sizeof(com));
        NSAttributedString *opt_em = [mv attributedSubstringForProposedRange:NSMakeRange(0, 4) actualRange:NULL];
        if (!(n == 2uLL &&
              evs[0].kind == UI_EV_SELECT && evs[0].a == 1 && evs[0].b == 5 && evs[0].mods == 11u &&
              evs[1].kind == UI_EV_COMMIT && evs[1].mods == UI_COMMIT_GUARDED &&
              clen == 4uLL && memcmp(com, "\xF0\x9F\x8E\x89", 4) == 0 &&
              opt_em && [opt_em.string isEqualToString:@"a\U0001F389b"])) {
            fprintf(stderr, "text_context failed: emoji replacementRange n=%llu a=%d b=%d mods=%u clen=%llu\n",
                    (unsigned long long)n, evs[0].a, evs[0].b, evs[0].mods, (unsigned long long)clen);
            ok = false;
        }

        // Restore "a😀b" for substring & geometry queries.
        ctx_em.sel_start = 1u; ctx_em.sel_end = 5u;
        ok = ok && blood_ui_set_text_context(h, &ctx_em, 1u, emoji_bytes, 6u) == 1uLL;

        // 4. attributedSubstringForProposedRange:actualRange: on "a😀b" including clamping, mid-surrogate, & zero-len low surrogate.
        NSRange actual = NSMakeRange(NSNotFound, 0);
        NSAttributedString *s_em = [mv attributedSubstringForProposedRange:NSMakeRange(1, 2) actualRange:&actual];
        if (!s_em || ![s_em.string isEqualToString:@"\U0001F600"] || actual.location != 1u || actual.length != 2u) {
            fprintf(stderr, "text_context failed: attributedSubstring emoji\n");
            ok = false;
        }
        NSAttributedString *s_mid = [mv attributedSubstringForProposedRange:NSMakeRange(1, 1) actualRange:&actual];
        if (!s_mid || ![s_mid.string isEqualToString:@"\U0001F600"] || actual.location != 1u || actual.length != 2u) {
            fprintf(stderr, "text_context failed: attributedSubstring mid-surrogate\n");
            ok = false;
        }
        NSAttributedString *s_zlow = [mv attributedSubstringForProposedRange:NSMakeRange(2, 0) actualRange:&actual];
        if (!s_zlow || s_zlow.length != 0u || actual.location != 1u || actual.length != 0u) {
            fprintf(stderr, "text_context failed: attributedSubstring zero-len low surrogate actual=(%lu,%lu)\n",
                    (unsigned long)actual.location, (unsigned long)actual.length);
            ok = false;
        }
        NSAttributedString *s_clamp = [mv attributedSubstringForProposedRange:NSMakeRange(0, 99) actualRange:&actual];
        if (!s_clamp || ![s_clamp.string isEqualToString:@"a\U0001F600b"] || actual.location != 0u || actual.length != 4u) {
            fprintf(stderr, "text_context failed: attributedSubstring clamped\n");
            ok = false;
        }
        NSAttributedString *s_oob = [mv attributedSubstringForProposedRange:NSMakeRange(10, 2) actualRange:&actual];
        if (s_oob != nil || actual.location != NSNotFound) {
            fprintf(stderr, "text_context failed: attributedSubstring oob\n");
            ok = false;
        }

        // 5. firstRectForCharacterRange:actualRange: and characterIndexForPoint: round-trip
        //    in real screen coordinates (ASCII, emoji, OOB X/empty field, RTL b0==0, and scroll clipping).
        if (ok) {
            NSRect r_a = [mv firstRectForCharacterRange:NSMakeRange(0, 1) actualRange:NULL];
            NSRect r_em = [mv firstRectForCharacterRange:NSMakeRange(1, 2) actualRange:&actual];
            NSRect r_b = [mv firstRectForCharacterRange:NSMakeRange(3, 1) actualRange:NULL];
            if (!(actual.location == 1u && actual.length == 2u &&
                  r_a.size.width > 2.0 && r_em.size.width > 4.0 && r_b.size.width > 2.0 &&
                  r_em.origin.x > r_a.origin.x + 1.0 && r_b.origin.x > r_em.origin.x + 2.0 &&
                  fabs(r_a.size.height - 20.0) < 0.01)) {
                fprintf(stderr, "text_context failed: emoji firstRect ra=(%.2f,%.2f) rem=(%.2f,%.2f) rb=(%.2f,%.2f)\n",
                        r_a.origin.x, r_a.size.width, r_em.origin.x, r_em.size.width, r_b.origin.x, r_b.size.width);
                ok = false;
            }
            NSUInteger idx_a = [mv characterIndexForPoint:NSMakePoint(NSMidX(r_a), NSMidY(r_a))];
            NSUInteger idx_em = [mv characterIndexForPoint:NSMakePoint(NSMidX(r_em), NSMidY(r_em))];
            NSUInteger idx_b = [mv characterIndexForPoint:NSMakePoint(NSMidX(r_b), NSMidY(r_b))];
            NSUInteger idx_far_y = [mv characterIndexForPoint:NSMakePoint(NSMidX(r_a), NSMidY(r_a) + 120.0)];
            NSUInteger idx_far_l = [mv characterIndexForPoint:NSMakePoint(NSMinX(r_a) - 10.0, NSMidY(r_a))];
            NSUInteger idx_far_r = [mv characterIndexForPoint:NSMakePoint(NSMaxX(r_b) + 10.0, NSMidY(r_a))];
            if (!(idx_a == 0u && idx_em == 1u && idx_b == 3u &&
                  idx_far_y == NSNotFound && idx_far_l == NSNotFound && idx_far_r == NSNotFound)) {
                fprintf(stderr, "text_context failed: characterIndexForPoint got=%lu,%lu,%lu far=%lu,%lu,%lu\n",
                        (unsigned long)idx_a, (unsigned long)idx_em, (unsigned long)idx_b,
                        (unsigned long)idx_far_y, (unsigned long)idx_far_l, (unsigned long)idx_far_r);
                ok = false;
            }
            // Empty field returns NSNotFound for characterIndexForPoint:.
            UiTextContext ctx_zero = ctx_em;
            ctx_zero.sel_start = 0u; ctx_zero.sel_end = 0u;
            ok = ok && blood_ui_set_text_context(h, &ctx_zero, 1u, (const uint8_t *)"", 0u) == 1uLL;
            if ([mv characterIndexForPoint:NSMakePoint(NSMidX(r_a), NSMidY(r_a))] != NSNotFound) {
                fprintf(stderr, "text_context failed: empty field characterIndexForPoint did not return NSNotFound\n");
                ok = false;
            }
            // RTL byte 0 (b0 == b1 == 0) queries CoreText right edge rather than assuming x == 0.
            const uint8_t rtl_bytes[] = "\xD9\x85\xD8\xB1\xD8\xAD\xD8\xA8\xD8\xA7"; // "مرحبا"
            UiTextContext ctx_rtl = ctx_em;
            ctx_rtl.sel_start = 0u; ctx_rtl.sel_end = 0u;
            ok = ok && blood_ui_set_text_context(h, &ctx_rtl, 1u, rtl_bytes, sizeof(rtl_bytes) - 1u) == 1uLL;
            NSRect r_rtl0 = [mv firstRectForCharacterRange:NSMakeRange(0, 0) actualRange:NULL];
            NSRect r_rtl_end = [mv firstRectForCharacterRange:NSMakeRange(5, 0) actualRange:NULL];
            if (!(r_rtl0.origin.x > r_rtl_end.origin.x + 5.0)) {
                fprintf(stderr, "text_context failed: RTL b0==0 rect x0=%.2f xend=%.2f\n",
                        r_rtl0.origin.x, r_rtl_end.origin.x);
                ok = false;
            }
            // Scrolled-offscreen ctx.x clips inside view/window bounds.
            UiTextContext ctx_off = ctx_em;
            ctx_off.x = -500.0f;
            ok = ok && blood_ui_set_text_context(h, &ctx_off, 1u, emoji_bytes, 6u) == 1uLL;
            NSRect r_off_scr = [mv firstRectForCharacterRange:NSMakeRange(0, 1) actualRange:NULL];
            NSRect r_off_win = [win convertRectFromScreen:r_off_scr];
            NSRect r_off_v = [mv convertRect:r_off_win fromView:nil];
            if (!(r_off_v.origin.x >= NSMinX(mv.bounds) - 0.01 && r_off_v.origin.x <= NSMaxX(mv.bounds) + 0.01)) {
                fprintf(stderr, "text_context failed: offscreen firstRect not clipped x=%.2f\n", r_off_v.origin.x);
                ok = false;
            }
            // Font size_pt and face affect firstRectForCharacterRange CoreText advance.
            UiTextContext ctx_big = ctx_em;
            ctx_big.size_pt = 28.0f;
            ok = ok && blood_ui_set_text_context(h, &ctx_big, 1u, emoji_bytes, 6u) == 1uLL;
            NSRect r_a_big = [mv firstRectForCharacterRange:NSMakeRange(0, 1) actualRange:NULL];
            if (!(r_a_big.size.width > r_a.size.width * 1.6)) {
                fprintf(stderr, "text_context failed: size_pt scaling w14=%.2f w28=%.2f\n",
                        r_a.size.width, r_a_big.size.width);
                ok = false;
            }
            UiTextContext ctx_mono = ctx_em;
            ctx_mono.face = 4u;
            ok = ok && blood_ui_set_text_context(h, &ctx_mono, 1u, (const uint8_t *)"iW", 2u) == 1uLL;
            NSRect r_mi = [mv firstRectForCharacterRange:NSMakeRange(0, 1) actualRange:NULL];
            NSRect r_mw = [mv firstRectForCharacterRange:NSMakeRange(1, 1) actualRange:NULL];
            if (!(r_mi.size.width > 3.0 && fabs(r_mi.size.width - r_mw.size.width) < 0.25)) {
                fprintf(stderr, "text_context failed: mono face advance wi=%.2f ww=%.2f\n",
                        r_mi.size.width, r_mw.size.width);
                ok = false;
            }
        }

        // 6. Dictation / setMarkedText:selectedRange:replacementRange: on "hello wrld", plus
        //    committing marked text with replacementRange == markedRange must not eat trailing text.
        if (ok) {
            const uint8_t dict_bytes[] = "hello wrld";
            UiTextContext ctx_d = {
                .id = 103uLL, .rev = 42uLL,
                .x = 20.0f, .y = 14.0f, .h = 18.0f, .size_pt = 14.0f,
                .sel_start = 10u, .sel_end = 10u, .face = 0u,
                .flags = UI_TEXT_CTX_EDITABLE,
            };
            ok = ok && blood_ui_set_text_context(h, &ctx_d, 1u, dict_bytes, 10u) == 1uLL;
            smoke_drain_all_events(h);
            [mv setMarkedText:@"world" selectedRange:NSMakeRange(5, 0) replacementRange:NSMakeRange(6, 4)];
            n = blood_ui_poll(h, 0, evs, 16);
            uint8_t pre[64] = { 0 };
            uint64_t plen = blood_ui_ime_preedit(h, pre, sizeof(pre));
            NSRange mr = [mv markedRange];
            NSRange sr = [mv selectedRange];
            NSAttributedString *sub_w = [mv attributedSubstringForProposedRange:NSMakeRange(6, 5) actualRange:NULL];
            if (!(n == 2uLL &&
                  evs[0].kind == UI_EV_SELECT && evs[0].a == 6 && evs[0].b == 10 && evs[0].mods == 42u &&
                  evs[1].kind == UI_EV_PREEDIT && evs[1].mods == (5u | UI_PREEDIT_GUARDED) &&
                  plen == 5uLL && memcmp(pre, "world", 5) == 0 &&
                  mr.location == 6u && mr.length == 5u &&
                  sr.location == 11u && sr.length == 0u &&
                  sub_w && [sub_w.string isEqualToString:@"world"])) {
                fprintf(stderr, "text_context failed: setMarkedText replacementRange n=%llu m1=%u mr=(%lu,%lu) sr=(%lu,%lu)\n",
                        (unsigned long long)n, evs[1].mods, (unsigned long)mr.location, (unsigned long)mr.length,
                        (unsigned long)sr.location, (unsigned long)sr.length);
                ok = false;
            }
            [mv unmarkText];
            smoke_drain_all_events(h);

            // 6b. setMarkedText:replacementRange: + intervening EV_MOVE + unmarkText discards
            //     the paired UI_EV_SELECT and restores pre-marked selection {10, 0}.
            ok = ok && blood_ui_set_text_context(h, &ctx_d, 1u, dict_bytes, 10u) == 1uLL;
            smoke_drain_all_events(h);
            [mv setMarkedText:@"world" selectedRange:NSMakeRange(5, 0) replacementRange:NSMakeRange(6, 4)];
            ok = ok && blood_ui_post_event(h, 3u, 0u, 32, 32) == 1uLL;
            [mv unmarkText];
            NSRange restored_sr = [mv selectedRange];
            n = blood_ui_poll(h, 0, evs, 16);
            if (!(restored_sr.location == 10u && restored_sr.length == 0u &&
                  n == 2uLL && evs[0].kind == 3u && evs[1].kind == UI_EV_PREEDIT && evs[1].mods == 0u)) {
                fprintf(stderr, "text_context failed: unmarkText restore sr=(%lu,%lu) n=%llu k0=%u k1=%u\n",
                        (unsigned long)restored_sr.location, (unsigned long)restored_sr.length,
                        (unsigned long long)n, evs[0].kind, evs[1].kind);
                ok = false;
            }

            // 6c. setMarkedText:replacementRange: + intervening EV_MOVE + insertText:replacementRange:{NSNotFound, 0}
            //     relocates [PREEDIT(0), SELECT, COMMIT(COMPOSED|GUARDED)] contiguously at the tail (never
            //     putting PREEDIT(0) between SELECT and COMMIT), and keeps all 3 atomic under ev_cap=3.
            ok = ok && blood_ui_set_text_context(h, &ctx_d, 1u, dict_bytes, 10u) == 1uLL;
            smoke_drain_all_events(h);
            [mv setMarkedText:@"world" selectedRange:NSMakeRange(5, 0) replacementRange:NSMakeRange(6, 4)];
            ok = ok && blood_ui_post_event(h, 3u, 0u, 48, 48) == 1uLL;
            [mv insertText:@"world" replacementRange:NSMakeRange(NSNotFound, 0)];
            HostEvent c3_buf[3] = { 0 };
            uint64_t r1 = blood_ui_poll(h, 0, c3_buf, 3);
            uint64_t r2 = blood_ui_poll(h, 0, c3_buf, 3);
            clen = blood_ui_ime_commit(h, com, sizeof(com));
            NSAttributedString *after_mc = [mv attributedSubstringForProposedRange:NSMakeRange(0, 11) actualRange:NULL];
            if (!(r1 == 1uLL && r2 == 3uLL &&
                  c3_buf[0].kind == UI_EV_PREEDIT && c3_buf[0].mods == 0u &&
                  c3_buf[1].kind == UI_EV_SELECT && c3_buf[1].a == 6 && c3_buf[1].b == 10 && c3_buf[1].mods == 42u &&
                  c3_buf[2].kind == UI_EV_COMMIT && (c3_buf[2].mods & (UI_COMMIT_COMPOSED | UI_COMMIT_GUARDED)) == (UI_COMMIT_COMPOSED | UI_COMMIT_GUARDED) &&
                  clen == 5uLL && memcmp(com, "world", 5) == 0 &&
                  after_mc && [after_mc.string isEqualToString:@"hello world"])) {
                fprintf(stderr, "text_context failed: marked+NSNotFound commit order r1=%llu r2=%llu k=%u,%u,%u\n",
                        (unsigned long long)r1, (unsigned long long)r2, c3_buf[0].kind, c3_buf[1].kind, c3_buf[2].kind);
                ok = false;
            }

            // 6d. setMarkedText:replacementRange: + EV_MOVE + setMarkedText:@"worlds" {NSNotFound,0}
            //     relocates [SELECT, PREEDIT(6|GUARDED)] contiguously, then setMarkedText:@"" restores selection.
            ok = ok && blood_ui_set_text_context(h, &ctx_d, 1u, dict_bytes, 10u) == 1uLL;
            smoke_drain_all_events(h);
            [mv setMarkedText:@"world" selectedRange:NSMakeRange(5, 0) replacementRange:NSMakeRange(6, 4)];
            ok = ok && blood_ui_post_event(h, 3u, 0u, 64, 64) == 1uLL;
            [mv setMarkedText:@"worlds" selectedRange:NSMakeRange(6, 0) replacementRange:NSMakeRange(NSNotFound, 0)];
            n = blood_ui_poll(h, 0, evs, 16);
            if (!(n == 3uLL && evs[0].kind == 3u &&
                  evs[1].kind == UI_EV_SELECT && evs[1].a == 6 && evs[1].b == 10 && evs[1].mods == 42u &&
                  evs[2].kind == UI_EV_PREEDIT && evs[2].mods == (6u | UI_PREEDIT_GUARDED))) {
                fprintf(stderr, "text_context failed: marked+NSNotFound preedit relocate n=%llu k=%u,%u,%u m2=%u\n",
                        (unsigned long long)n, evs[0].kind, evs[1].kind, evs[2].kind, evs[2].mods);
                ok = false;
            }
            [mv setMarkedText:@"" selectedRange:NSMakeRange(0, 0) replacementRange:NSMakeRange(NSNotFound, 0)];
            NSRange restored_sr2 = [mv selectedRange];
            if (!(restored_sr2.location == 10u && restored_sr2.length == 0u)) {
                fprintf(stderr, "text_context failed: setMarkedText:@\"\" restore sr=(%lu,%lu)\n",
                        (unsigned long)restored_sr2.location, (unsigned long)restored_sr2.length);
                ok = false;
            }
            smoke_drain_all_events(h);

            // Marked text at [1, 1] inside "ab" followed by insertText with replacementRange == markedRange {1, 5}.
            const uint8_t ab_bytes[] = "ab";
            UiTextContext ctx_ab = {
                .id = 104uLL, .rev = 9uLL,
                .x = 20.0f, .y = 14.0f, .h = 18.0f, .size_pt = 14.0f,
                .sel_start = 1u, .sel_end = 1u, .face = 0u,
                .flags = UI_TEXT_CTX_EDITABLE,
            };
            ok = ok && blood_ui_set_text_context(h, &ctx_ab, 1u, ab_bytes, 2u) == 1uLL;
            [mv setMarkedText:@"nihon" selectedRange:NSMakeRange(5, 0) replacementRange:NSMakeRange(NSNotFound, 0)];
            smoke_drain_all_events(h);
            [mv insertText:@"\u65E5\u672C" replacementRange:NSMakeRange(1, 5)];
            n = blood_ui_poll(h, 0, evs, 16);
            bool found_sel = false;
            for (uint64_t i = 0; i < n; i++) {
                if (evs[i].kind == UI_EV_SELECT) {
                    found_sel = (evs[i].a == 1 && evs[i].b == 1 && evs[i].mods == 9u);
                }
            }
            if (!found_sel) {
                fprintf(stderr, "text_context failed: marked replacementRange ate suffix\n");
                ok = false;
            }
            smoke_drain_all_events(h);
        }

        // 7. validateMenuItem: & delete: honor TextContext flags, selection, and active preedit.
        if (ok) {
            const SEL editSels[7] = {
                @selector(undo:), @selector(redo:), @selector(cut:), @selector(copy:),
                @selector(paste:), @selector(selectAll:), @selector(delete:),
            };
            NSMutableArray<NSMenuItem *> *items = [NSMutableArray arrayWithCapacity:7];
            for (int i = 0; i < 7; i++) {
                [items addObject:[[NSMenuItem alloc] initWithTitle:@"Item" action:editSels[i] keyEquivalent:@""]];
            }
            // 7a. Editable, empty sel, no undo/redo: paste & selectAll ONLY (delete: is NO on empty sel).
            UiTextContext c1 = { .id = 200uLL, .rev = 1uLL, .x = 10.0f, .y = 10.0f, .h = 18.0f, .size_pt = 13.0f, .sel_start = 2u, .sel_end = 2u, .flags = UI_TEXT_CTX_EDITABLE };
            ok = ok && blood_ui_set_text_context(h, &c1, 1u, (const uint8_t *)"hello", 5u) == 1uLL;
            const bool w1[7] = { false, false, false, false, true, true, false };
            ok = ok && smoke_check_edit_validation(mv, items, w1, "tc_editable_nosel");
            smoke_drain_all_events(h);
            ((void (*)(id, SEL, id))objc_msgSend)(mv, @selector(delete:), items[6]);
            if (smoke_drain_ev_keys(h, NULL) != 0u) {
                fprintf(stderr, "text_context failed: delete: on empty sel pushed EV_KEY\n");
                ok = false;
            }

            // 7b. Editable + can_undo + non-empty sel: undo, cut, copy, paste, selectAll, delete;
            //     delete: pushes 1 Backspace(kVK_Delete) and collapses sel_end so second delete: is a no-op.
            UiTextContext c2 = c1;
            c2.sel_start = 1u; c2.sel_end = 4u;
            c2.flags = UI_TEXT_CTX_EDITABLE | UI_TEXT_CTX_CAN_UNDO;
            ok = ok && blood_ui_set_text_context(h, &c2, 1u, (const uint8_t *)"hello", 5u) == 1uLL;
            const bool w2[7] = { true, false, true, true, true, true, true };
            ok = ok && smoke_check_edit_validation(mv, items, w2, "tc_undo_sel");
            smoke_drain_all_events(h);
            ((void (*)(id, SEL, id))objc_msgSend)(mv, @selector(delete:), items[6]);
            HostEvent del_ev = { 0 };
            uint32_t del_cnt = smoke_drain_ev_keys(h, &del_ev);
            if (!(del_cnt == 1u && del_ev.a == UI_KEY_BACKSPACE && del_ev.b == (int32_t)kVK_Delete)) {
                fprintf(stderr, "text_context failed: delete: on selection cnt=%u a=%d b=%d\n", del_cnt, del_ev.a, del_ev.b);
                ok = false;
            }
            ((void (*)(id, SEL, id))objc_msgSend)(mv, @selector(delete:), items[6]);
            if (smoke_drain_ev_keys(h, NULL) != 0u) {
                fprintf(stderr, "text_context failed: second delete: did not observe collapsed selection\n");
                ok = false;
            }

            // 7c. Editable + can_redo + empty sel: redo, paste, selectAll ONLY (delete: is NO).
            UiTextContext c3 = c1;
            c3.flags = UI_TEXT_CTX_EDITABLE | UI_TEXT_CTX_CAN_REDO;
            ok = ok && blood_ui_set_text_context(h, &c3, 1u, (const uint8_t *)"hello", 5u) == 1uLL;
            const bool w3[7] = { false, true, false, false, true, true, false };
            ok = ok && smoke_check_edit_validation(mv, items, w3, "tc_redo_nosel");

            // 7d. Read-only + non-empty sel: copy ONLY (selectAll: and delete: disabled on non-editable).
            UiTextContext c4 = c2;
            c4.flags = 0u;
            ok = ok && blood_ui_set_text_context(h, &c4, 1u, (const uint8_t *)"hello", 5u) == 1uLL;
            const bool w4[7] = { false, false, false, true, false, false, false };
            ok = ok && smoke_check_edit_validation(mv, items, w4, "tc_readonly_sel");
            smoke_drain_all_events(h);
            ((void (*)(id, SEL, id))objc_msgSend)(mv, @selector(delete:), items[6]);
            if (smoke_drain_ev_keys(h, NULL) != 0u) {
                fprintf(stderr, "text_context failed: delete: on read-only sel pushed EV_KEY\n");
                ok = false;
            }

            // 7e. Active preedit disables cut:/copy:/delete: even when underlying text_ctx had selection.
            ok = ok && blood_ui_set_text_context(h, &c2, 1u, (const uint8_t *)"hello", 5u) == 1uLL;
            [mv setMarkedText:@"a" selectedRange:NSMakeRange(1, 0) replacementRange:NSMakeRange(NSNotFound, 0)];
            const bool w_pre[7] = { true, false, false, false, true, true, false };
            ok = ok && smoke_check_edit_validation(mv, items, w_pre, "tc_preedit_active");
            smoke_drain_all_events(h);
            ((void (*)(id, SEL, id))objc_msgSend)(mv, @selector(delete:), items[6]);
            if (smoke_drain_ev_keys(h, NULL) != 0u) {
                fprintf(stderr, "text_context failed: delete: during active preedit pushed EV_KEY\n");
                ok = false;
            }
            [mv unmarkText];
            smoke_drain_all_events(h);

            // 8. macOS Services: validRequestorForSendType:returnType: & writeSelectionToPasteboard:types:
            //    honors firstResponder, active preedit, and selection.
            UiTextContext c_svc = {
                .id = 201uLL, .rev = 2uLL, .x = 10.0f, .y = 10.0f, .h = 18.0f, .size_pt = 13.0f,
                .sel_start = 1u, .sel_end = 6u, .flags = UI_TEXT_CTX_EDITABLE,
            };
            ok = ok && blood_ui_set_text_context(h, &c_svc, 1u, emoji_bytes, 6u) == 1uLL;
            id req_ok = [mv validRequestorForSendType:NSPasteboardTypeString returnType:nil];
            id req_ret = [mv validRequestorForSendType:NSPasteboardTypeString returnType:NSPasteboardTypeString];
            id req_png = [mv validRequestorForSendType:NSPasteboardTypePNG returnType:nil];
            if (req_ok != mv || req_ret != nil || req_png != nil) {
                fprintf(stderr, "text_context failed: validRequestorForSendType\n");
                ok = false;
            }
            NSPasteboard *pb = [NSPasteboard pasteboardWithUniqueName];
            BOOL wrote = [(id<NSServicesMenuRequestor>)mv writeSelectionToPasteboard:pb types:@[NSPasteboardTypeString]];
            NSString *got_pb = [pb stringForType:NSPasteboardTypeString];
            if (!wrote || ![got_pb isEqualToString:@"\U0001F600b"]) {
                fprintf(stderr, "text_context failed: writeSelectionToPasteboard wrote=%d got=%s\n",
                        wrote ? 1 : 0, got_pb ? got_pb.UTF8String : "nil");
                ok = false;
            }

            // Services rejects during active preedit.
            [mv setMarkedText:@"z" selectedRange:NSMakeRange(1, 0) replacementRange:NSMakeRange(NSNotFound, 0)];
            if ([mv validRequestorForSendType:NSPasteboardTypeString returnType:nil] != nil ||
                [(id<NSServicesMenuRequestor>)mv writeSelectionToPasteboard:pb types:@[NSPasteboardTypeString]]) {
                fprintf(stderr, "text_context failed: active preedit offered Services\n");
                ok = false;
            }
            [mv unmarkText];
            smoke_drain_all_events(h);

            // Services rejects when mv is NOT first responder.
            (void)[win makeFirstResponder:win];
            if ([mv validRequestorForSendType:NSPasteboardTypeString returnType:nil] != nil ||
                [(id<NSServicesMenuRequestor>)mv writeSelectionToPasteboard:pb types:@[NSPasteboardTypeString]]) {
                fprintf(stderr, "text_context failed: non-first-responder offered Services\n");
                ok = false;
            }
            (void)[win makeFirstResponder:mv];
            [pb releaseGlobally];

            // Empty selection rejects Services.
            c_svc.sel_start = 1u; c_svc.sel_end = 1u;
            ok = ok && blood_ui_set_text_context(h, &c_svc, 1u, emoji_bytes, 6u) == 1uLL;
            if ([mv validRequestorForSendType:NSPasteboardTypeString returnType:nil] != nil) {
                fprintf(stderr, "text_context failed: empty sel offered Services\n");
                ok = false;
            }

            // 9. Clearing TextContext (empty ctx slice) restores unfocused state.
            ok = ok && blood_ui_set_text_context(h, NULL, 0u, NULL, 0u) == 1uLL;
            const bool w_unfocused[7] = { false, false, false, true, false, false, false };
            ok = ok && smoke_check_edit_validation(mv, items, w_unfocused, "tc_cleared");
            if ([mv selectedRange].location != NSNotFound ||
                [mv attributedSubstringForProposedRange:NSMakeRange(0, 1) actualRange:NULL] != nil ||
                [mv characterIndexForPoint:NSMakePoint(20.0, 20.0)] != NSNotFound) {
                fprintf(stderr, "text_context failed: cleared context still answered queries\n");
                ok = false;
            }
        }

        // 10. blood_ui_adopt clears cached TextContext.
        if (ok) {
            ok = ok && blood_ui_set_text_context(h, &ctx_e, 1u, e_bytes, 1u) == 1uLL;
            ok = ok && blood_ui_adopt(h) == h;
            if ([mv selectedRange].location != NSNotFound) {
                fprintf(stderr, "text_context failed: adopt left stale TextContext\n");
                ok = false;
            }
        }

        blood_ui_close(h);
        return ok;
    }
}

typedef void (*SmokeDiscardImp)(id, SEL);
static SmokeDiscardImp g_smoke_orig_discard_imp = NULL;
static __unsafe_unretained NSTextInputContext *g_smoke_watch_input_ctx = nil;
static uint32_t g_smoke_discard_hits = 0u;

static void smoke_spy_discard_marked_text(id self, SEL _cmd) {
    if (self == g_smoke_watch_input_ctx) g_smoke_discard_hits++;
    if (g_smoke_orig_discard_imp) g_smoke_orig_discard_imp(self, _cmd);
}

static bool smoke_rect_valid_inside(NSRect r, NSRect container) {
    if (!isfinite(r.origin.x) || !isfinite(r.origin.y) ||
        !isfinite(r.size.width) || !isfinite(r.size.height)) return false;
    if (!(r.size.width > 0.0 && r.size.height > 0.0)) return false;
    return r.origin.x >= container.origin.x - 0.01 &&
           r.origin.y >= container.origin.y - 0.01 &&
           (r.origin.x + r.size.width) <= (container.origin.x + container.size.width) + 0.01 &&
           (r.origin.y + r.size.height) <= (container.origin.y + container.size.height) + 0.01;
}

static bool verify_a11y_text(void) {
    @autoreleasepool {
        static const char title[] = "a11y-text-test";
        uint64_t h = blood_ui_open(320, 180, (const uint8_t *)title, sizeof(title) - 1,
            UI_WINDOW_STANDARD | UI_WINDOW_START_HIDDEN);
        if (!h) {
            fprintf(stderr, "a11y_text failed: blood_ui_open returned 0\n");
            return false;
        }
        NSWindow *win = (__bridge NSWindow *)blood_mac_nswindow(h);
        Class mvCls = NSClassFromString(@"UiMetalView");
        NSView<NSTextInputClient> *mv = nil;
        if (win && mvCls) {
            for (NSView *sub in win.contentView.subviews) {
                if ([sub isKindOfClass:mvCls]) { mv = (NSView<NSTextInputClient> *)sub; break; }
            }
        }
        if (!win || !mv) {
            fprintf(stderr, "a11y_text failed: missing NSWindow or UiMetalView\n");
            blood_ui_close(h);
            return false;
        }
        (void)[win makeFirstResponder:mv];
        NSTextInputContext *mv_ic = mv.inputContext;
        Method discard_m = class_getInstanceMethod([NSTextInputContext class], @selector(discardMarkedText));
        if (!mv_ic || !discard_m) {
            fprintf(stderr, "a11y_text failed: missing NSTextInputContext/discardMarkedText\n");
            blood_ui_close(h);
            return false;
        }
        g_smoke_watch_input_ctx = mv_ic;
        g_smoke_discard_hits = 0u;
        g_smoke_orig_discard_imp = (SmokeDiscardImp)method_setImplementation(discard_m, (IMP)smoke_spy_discard_marked_text);

        // String pool offsets:
        // [0..5)="Input" [5..10)="stale" [10..15)="Other" [15..27)="other😀val" (5+4+3=12)
        // [27..33)="Locked" [33..41)="readonly" [41..47)="Dimmed" [47..55)="disabled"
        // [55..68)="hi\na😀b\nend" (3+6+4=13) [68..78)="Title 😀" (6+4=10)
        // [78..82)="Save" [82..86)="Icon" [86..89)="Box" [89..94)="a\r\nb\n"
        static const char pool[] =
            "Input" "stale" "Other" "other\xF0\x9F\x98\x80val"
            "Locked" "readonly" "Dimmed" "disabled"
            "hi\na\xF0\x9F\x98\x80" "b\nend"
            "Title \xF0\x9F\x98\x80"
            "Save" "Icon" "Box" "a\r\nb\n";
        const uint8_t *pb = (const uint8_t *)pool;
        uint64_t plen = sizeof(pool) - 1u;

        UiA11yNode nodes[10] = {
            { .id = 0x501uLL, .parent = 0uLL, .x = 20.0f, .y = 14.0f, .w = 200.0f, .h = 24.0f,
              .label_at = 0u, .label_len = 5u, .value_at = 5u, .value_len = 5u, .role = UI_A11Y_ROLE_TEXT_FIELD },
            { .id = 0x502uLL, .parent = 0uLL, .x = 20.0f, .y = 44.0f, .w = 200.0f, .h = 24.0f,
              .label_at = 10u, .label_len = 5u, .value_at = 15u, .value_len = 12u, .role = UI_A11Y_ROLE_TEXT_FIELD },
            { .id = 0x503uLL, .parent = 0uLL, .x = 20.0f, .y = 74.0f, .w = 200.0f, .h = 24.0f,
              .label_at = 27u, .label_len = 6u, .value_at = 33u, .value_len = 8u,
              .role = UI_A11Y_ROLE_TEXT_FIELD, .flags = UI_A11Y_FLAG_READ_ONLY },
            { .id = 0x504uLL, .parent = 0uLL, .x = 20.0f, .y = 104.0f, .w = 200.0f, .h = 24.0f,
              .label_at = 41u, .label_len = 6u, .value_at = 47u, .value_len = 8u,
              .role = UI_A11Y_ROLE_TEXT_FIELD, .flags = UI_A11Y_FLAG_DISABLED },
            { .id = 0x505uLL, .parent = 0uLL, .x = 20.0f, .y = 134.0f, .w = 140.0f, .h = 24.0f,
              .label_at = 55u, .label_len = 13u, .role = UI_A11Y_ROLE_LABEL },
            { .id = 0x506uLL, .parent = 0uLL, .x = 170.0f, .y = 134.0f, .w = 120.0f, .h = 24.0f,
              .label_at = 68u, .label_len = 10u, .pos_in_set = 2u, .role = UI_A11Y_ROLE_HEADING },
            { .id = 0x507uLL, .parent = 0uLL, .x = 230.0f, .y = 14.0f, .w = 70.0f, .h = 24.0f,
              .label_at = 78u, .label_len = 4u, .role = UI_A11Y_ROLE_BUTTON },
            { .id = 0x508uLL, .parent = 0uLL, .x = 230.0f, .y = 44.0f, .w = 40.0f, .h = 40.0f,
              .label_at = 82u, .label_len = 4u, .role = UI_A11Y_ROLE_IMAGE },
            { .id = 0x509uLL, .parent = 0uLL, .x = 230.0f, .y = 90.0f, .w = 70.0f, .h = 30.0f,
              .label_at = 86u, .label_len = 3u, .role = UI_A11Y_ROLE_GROUP },
            { .id = 0x50AuLL, .parent = 0uLL, .x = 20.0f, .y = 158.0f, .w = 140.0f, .h = 20.0f,
              .label_at = 89u, .label_len = 5u, .role = UI_A11Y_ROLE_LABEL },
        };
        bool ok = blood_ui_a11y_update(h, nodes, 10u, NULL, 0u, pb, plen, 0x501uLL, 1u) == 1uLL;
        NSArray<NSAccessibilityElement *> *roots = [mv accessibilityChildren];
        if (!ok || roots.count != 10u) {
            fprintf(stderr, "a11y_text failed: setup roots=%lu\n", (unsigned long)roots.count);
            g_smoke_watch_input_ctx = nil;
            if (g_smoke_orig_discard_imp) {
                (void)method_setImplementation(discard_m, (IMP)g_smoke_orig_discard_imp);
                g_smoke_orig_discard_imp = NULL;
            }
            blood_ui_close(h);
            return false;
        }
        NSAccessibilityElement *tf = roots[0];
        NSAccessibilityElement *tf_other = roots[1];
        NSAccessibilityElement *tf_ro = roots[2];
        NSAccessibilityElement *tf_dis = roots[3];
        NSAccessibilityElement *lbl = roots[4];
        NSAccessibilityElement *hdg = roots[5];
        NSAccessibilityElement *btn = roots[6];
        NSAccessibilityElement *img = roots[7];
        NSAccessibilityElement *grp = roots[8];
        NSAccessibilityElement *lbl_crlf = roots[9];

        // Sync live TextContext for focused field 0x501: "a😀b" (UTF-8 len 6, UTF-16 len 4), sel = "😀" [1..5).
        const uint8_t emoji_bytes[] = "a\xF0\x9F\x98\x80" "b";
        UiTextContext ctx = {
            .id = 0x501uLL, .rev = 17uLL,
            .x = 20.0f, .y = 14.0f, .h = 20.0f, .size_pt = 14.0f,
            .sel_start = 1u, .sel_end = 5u, .face = 0u,
            .flags = UI_TEXT_CTX_EDITABLE,
        };
        ok = ok && blood_ui_set_text_context(h, &ctx, 1u, emoji_bytes, 6u) == 1uLL;
        smoke_drain_all_events(h);

        // (a) Role gating & range text queries (live TextContext, emoji surrogate safety, clamping,
        //     location+length overflow, \r\n + trailing \n lines).
        const SEL readSels[8] = {
            @selector(accessibilityNumberOfCharacters),
            @selector(accessibilityVisibleCharacterRange),
            @selector(accessibilityStringForRange:),
            @selector(accessibilityFrameForRange:),
            @selector(accessibilitySelectedTextRange),
            @selector(accessibilitySelectedText),
            @selector(accessibilityRangeForLine:),
            @selector(accessibilityLineForIndex:),
        };
        NSArray<NSAccessibilityElement *> *textEls = @[tf, tf_other, tf_ro, tf_dis, lbl, hdg, lbl_crlf];
        NSArray<NSAccessibilityElement *> *nonTextEls = @[btn, img, grp];
        for (NSAccessibilityElement *el in textEls) {
            for (int i = 0; i < 8; i++) {
                if (![el isAccessibilitySelectorAllowed:readSels[i]]) {
                    fprintf(stderr, "a11y_text failed: text el %s disallowed read sel %s\n",
                            el.accessibilityIdentifier.UTF8String, sel_getName(readSels[i]));
                    ok = false;
                }
            }
        }
        for (NSAccessibilityElement *el in nonTextEls) {
            for (int i = 0; i < 8; i++) {
                if ([el isAccessibilitySelectorAllowed:readSels[i]]) {
                    fprintf(stderr, "a11y_text failed: non-text el %s allowed read sel %s\n",
                            el.accessibilityIdentifier.UTF8String, sel_getName(readSels[i]));
                    ok = false;
                }
            }
        }

        if (ok) {
            NSRange vis_tf = [tf accessibilityVisibleCharacterRange];
            NSString *s_a = [tf accessibilityStringForRange:NSMakeRange(0, 1)];
            NSString *s_em = [tf accessibilityStringForRange:NSMakeRange(1, 2)];
            NSString *s_mid_hi = [tf accessibilityStringForRange:NSMakeRange(1, 1)];
            NSString *s_mid_lo = [tf accessibilityStringForRange:NSMakeRange(2, 1)];
            NSString *s_ovf = [tf accessibilityStringForRange:NSMakeRange(0, 99)];
            NSString *s_max = [tf accessibilityStringForRange:NSMakeRange(2, NSUIntegerMax)];
            NSString *s_end0 = [tf accessibilityStringForRange:NSMakeRange(4, 0)];
            NSString *s_oob = [tf accessibilityStringForRange:NSMakeRange(5, 1)];
            NSString *s_nf = [tf accessibilityStringForRange:NSMakeRange(NSNotFound, 0)];
            NSRange l0 = [tf accessibilityRangeForLine:0];
            NSRange l1 = [tf accessibilityRangeForLine:1];
            NSRange ln = [tf accessibilityRangeForLine:-1];
            if (!([tf accessibilityNumberOfCharacters] == 4 &&
                  vis_tf.location == 0u && vis_tf.length == 4u &&
                  [s_a isEqualToString:@"a"] &&
                  [s_em isEqualToString:@"\U0001F600"] &&
                  [s_mid_hi isEqualToString:@"\U0001F600"] &&
                  [s_mid_lo isEqualToString:@"\U0001F600"] &&
                  [s_ovf isEqualToString:@"a\U0001F600b"] &&
                  [s_max isEqualToString:@"\U0001F600b"] &&
                  [s_end0 isEqualToString:@""] &&
                  s_oob == nil && s_nf == nil &&
                  l0.location == 0u && l0.length == 4u &&
                  l1.location == NSNotFound && ln.location == NSNotFound &&
                  [tf accessibilityLineForIndex:0] == 0 &&
                  [tf accessibilityLineForIndex:4] == 0 &&
                  [tf accessibilityLineForIndex:-1] == NSNotFound &&
                  [tf accessibilityLineForIndex:5] == NSNotFound)) {
                fprintf(stderr, "a11y_text failed: focused field range/line queries n=%ld\n",
                        (long)[tf accessibilityNumberOfCharacters]);
                ok = false;
            }
        }

        // Multiline static label ("hi\na😀b\nend"), CRLF + trailing LF ("a\r\nb\n"), heading, unfocused field, button.
        if (ok) {
            NSRange ll0 = [lbl accessibilityRangeForLine:0];
            NSRange ll1 = [lbl accessibilityRangeForLine:1];
            NSRange ll2 = [lbl accessibilityRangeForLine:2];
            NSRange ll3 = [lbl accessibilityRangeForLine:3];
            NSRange cr0 = [lbl_crlf accessibilityRangeForLine:0];
            NSRange cr1 = [lbl_crlf accessibilityRangeForLine:1];
            NSRange cr2 = [lbl_crlf accessibilityRangeForLine:2];
            NSRange cr3 = [lbl_crlf accessibilityRangeForLine:3];
            if (!([lbl accessibilityNumberOfCharacters] == 11 &&
                  [lbl accessibilityVisibleCharacterRange].length == 11u &&
                  [[lbl accessibilityStringForRange:NSMakeRange(3, 4)] isEqualToString:@"a\U0001F600b"] &&
                  ll0.location == 0u && ll0.length == 3u &&
                  ll1.location == 3u && ll1.length == 5u &&
                  ll2.location == 8u && ll2.length == 3u &&
                  ll3.location == NSNotFound &&
                  [lbl accessibilityLineForIndex:0] == 0 &&
                  [lbl accessibilityLineForIndex:2] == 0 &&
                  [lbl accessibilityLineForIndex:3] == 1 &&
                  [lbl accessibilityLineForIndex:7] == 1 &&
                  [lbl accessibilityLineForIndex:8] == 2 &&
                  [lbl accessibilityLineForIndex:11] == 2 &&
                  [lbl accessibilityLineForIndex:12] == NSNotFound &&
                  [lbl_crlf accessibilityNumberOfCharacters] == 5 &&
                  cr0.location == 0u && cr0.length == 3u &&
                  cr1.location == 3u && cr1.length == 2u &&
                  cr2.location == 5u && cr2.length == 0u &&
                  cr3.location == NSNotFound &&
                  [lbl_crlf accessibilityLineForIndex:0] == 0 &&
                  [lbl_crlf accessibilityLineForIndex:2] == 0 &&
                  [lbl_crlf accessibilityLineForIndex:3] == 1 &&
                  [lbl_crlf accessibilityLineForIndex:4] == 1 &&
                  [lbl_crlf accessibilityLineForIndex:5] == 2 &&
                  [lbl_crlf accessibilityLineForIndex:6] == NSNotFound &&
                  [hdg accessibilityNumberOfCharacters] == 8 &&
                  [[hdg accessibilityStringForRange:NSMakeRange(6, 2)] isEqualToString:@"\U0001F600"] &&
                  [tf_other accessibilityNumberOfCharacters] == 10 &&
                  [[tf_other accessibilityStringForRange:NSMakeRange(5, 2)] isEqualToString:@"\U0001F600"] &&
                  [btn accessibilityNumberOfCharacters] == 0 &&
                  [btn accessibilityStringForRange:NSMakeRange(0, 1)] == nil &&
                  [btn accessibilitySelectedText] == nil &&
                  [btn accessibilitySelectedTextRange].location == NSNotFound)) {
                fprintf(stderr, "a11y_text failed: label/crlf/heading/unfocused/button queries\n");
                ok = false;
            }
        }

        // (b) accessibilityFrameForRange: matches CoreText firstRectForCharacterRange: on focused field
        //     (including EOF caret & NSUIntegerMax length), rejects NSNotFound/OOB/scrolled-offscreen
        //     with NSZeroRect, and returns whole element frame on unfocused field & static label/heading.
        if (ok) {
            NSRect ax_a = [tf accessibilityFrameForRange:NSMakeRange(0, 1)];
            NSRect ax_em = [tf accessibilityFrameForRange:NSMakeRange(1, 2)];
            NSRect ax_b = [tf accessibilityFrameForRange:NSMakeRange(3, 1)];
            NSRect ax_eof = [tf accessibilityFrameForRange:NSMakeRange(4, 0)];
            NSRect ax_max = [tf accessibilityFrameForRange:NSMakeRange(2, NSUIntegerMax)];
            NSRect ct_a = [mv firstRectForCharacterRange:NSMakeRange(0, 1) actualRange:NULL];
            NSRect ct_em = [mv firstRectForCharacterRange:NSMakeRange(1, 2) actualRange:NULL];
            NSRect ct_b = [mv firstRectForCharacterRange:NSMakeRange(3, 1) actualRange:NULL];
            NSRect ct_eof = [mv firstRectForCharacterRange:NSMakeRange(4, 0) actualRange:NULL];
            if (!(fabs(ax_a.origin.x - ct_a.origin.x) < 0.01 && fabs(ax_a.origin.y - ct_a.origin.y) < 0.01 &&
                  fabs(ax_a.size.width - ct_a.size.width) < 0.01 && fabs(ax_a.size.height - ct_a.size.height) < 0.01 &&
                  fabs(ax_em.origin.x - ct_em.origin.x) < 0.01 && fabs(ax_em.size.width - ct_em.size.width) < 0.01 &&
                  fabs(ax_b.origin.x - ct_b.origin.x) < 0.01 && fabs(ax_b.size.width - ct_b.size.width) < 0.01 &&
                  fabs(ax_eof.origin.x - ct_eof.origin.x) < 0.01 && fabs(ax_eof.size.height - ct_eof.size.height) < 0.01 &&
                  smoke_rect_valid_inside(ax_max, [tf accessibilityFrame]) &&
                  ax_em.origin.x > ax_a.origin.x + 1.0 && ax_b.origin.x > ax_em.origin.x + 2.0 &&
                  NSIsEmptyRect([tf accessibilityFrameForRange:NSMakeRange(NSNotFound, 0)]) &&
                  NSIsEmptyRect([tf accessibilityFrameForRange:NSMakeRange(5, 1)]))) {
                fprintf(stderr, "a11y_text failed: focused accessibilityFrameForRange mismatch/OOB\n");
                ok = false;
            }
            // Partially scrolled text inside visible field clamps inside tf's accessibilityFrame.
            UiTextContext ctx_scr = ctx;
            ctx_scr.x = -200.0f;
            ok = ok && blood_ui_set_text_context(h, &ctx_scr, 1u, emoji_bytes, 6u) == 1uLL;
            NSRect ax_clipped = [tf accessibilityFrameForRange:NSMakeRange(0, 1)];
            if (!smoke_rect_valid_inside(ax_clipped, [tf accessibilityFrame])) {
                fprintf(stderr, "a11y_text failed: scrolled focused frame escaped field bounds\n");
                ok = false;
            }
            ok = ok && blood_ui_set_text_context(h, &ctx, 1u, emoji_bytes, 6u) == 1uLL;

            // Focused field scrolled completely offscreen returns NSZeroRect (does not fall back to view.bounds).
            UiA11yNode off_tf = nodes[0];
            off_tf.x = -300.0f;
            ok = ok && blood_ui_a11y_update(h, &off_tf, 1u, NULL, 0u, pb, plen, 0x501uLL, 0u) == 1uLL;
            if (!NSIsEmptyRect([tf accessibilityFrameForRange:NSMakeRange(0, 1)])) {
                fprintf(stderr, "a11y_text failed: completely offscreen focused field returned non-empty frame\n");
                ok = false;
            }
            ok = ok && blood_ui_a11y_update(h, &nodes[0], 1u, NULL, 0u, pb, plen, 0x501uLL, 0u) == 1uLL;

            // Unfocused field, static label, heading return exact whole element frame (NSZeroRect on NSNotFound/OOB).
            NSRect r_unfoc = [tf_other accessibilityFrameForRange:NSMakeRange(0, 3)];
            NSRect r_unfoc_eof = [tf_other accessibilityFrameForRange:NSMakeRange(10, 0)];
            NSRect r_lbl = [lbl accessibilityFrameForRange:NSMakeRange(3, 4)];
            NSRect r_hdg = [hdg accessibilityFrameForRange:NSMakeRange(0, 5)];
            NSRect r_btn = [btn accessibilityFrameForRange:NSMakeRange(0, 1)];
            if (!(NSEqualRects(r_unfoc, [tf_other accessibilityFrame]) &&
                  NSEqualRects(r_unfoc_eof, [tf_other accessibilityFrame]) &&
                  NSEqualRects(r_lbl, [lbl accessibilityFrame]) &&
                  NSEqualRects(r_hdg, [hdg accessibilityFrame]) &&
                  NSIsEmptyRect([lbl accessibilityFrameForRange:NSMakeRange(NSNotFound, 0)]) &&
                  NSIsEmptyRect([lbl accessibilityFrameForRange:NSMakeRange(12, 1)]) &&
                  NSIsEmptyRect(r_btn))) {
                fprintf(stderr, "a11y_text failed: unfocused/static accessibilityFrameForRange\n");
                ok = false;
            }
        }

        // (c) accessibilitySelectedTextRange & accessibilitySelectedText match -[UiMetalView selectedRange]
        //     (live emoji, active composition, UiImeCursor fallback, and multi-line NSNotFound/nil).
        if (ok) {
            NSRange sr = [tf accessibilitySelectedTextRange];
            NSString *st = [tf accessibilitySelectedText];
            if (!(sr.location == 1u && sr.length == 2u && [st isEqualToString:@"\U0001F600"])) {
                fprintf(stderr, "a11y_text failed: live emoji selection (%lu,%lu)\n",
                        (unsigned long)sr.location, (unsigned long)sr.length);
                ok = false;
            }
            // Active IME preedit on "ab" (sel [1,1]) + "wxyz": matches -[UiMetalView selectedRange] ({4, 0}, not {0, 0}!).
            UiTextContext ctx_comp = ctx;
            ctx_comp.sel_start = 1u; ctx_comp.sel_end = 1u; ctx_comp.rev = 40uLL;
            ok = ok && blood_ui_set_text_context(h, &ctx_comp, 1u, (const uint8_t *)"ab", 2u) == 1uLL;
            [mv setMarkedText:@"wxyz" selectedRange:NSMakeRange(3, 0) replacementRange:NSMakeRange(NSNotFound, 0)];
            NSRange pre_sr = [tf accessibilitySelectedTextRange];
            NSRange mv_sr = [mv selectedRange];
            NSString *pre_st = [tf accessibilitySelectedText];
            NSString *pre_str = [tf accessibilityStringForRange:NSMakeRange(0, 6)];
            if (!([tf accessibilityNumberOfCharacters] == 6 &&
                  [pre_str isEqualToString:@"awxyzb"] &&
                  NSEqualRanges(pre_sr, mv_sr) &&
                  pre_sr.location == 4u && pre_sr.length == 0u &&
                  pre_st != nil && [pre_st isEqualToString:@""])) {
                fprintf(stderr, "a11y_text failed: composing selection (%lu,%lu) vs mv (%lu,%lu)\n",
                        (unsigned long)pre_sr.location, (unsigned long)pre_sr.length,
                        (unsigned long)mv_sr.location, (unsigned long)mv_sr.length);
                ok = false;
            }
            // Non-empty selection inside preedit ("xy" at {2, 2}).
            [mv setMarkedText:@"wxyz" selectedRange:NSMakeRange(1, 2) replacementRange:NSMakeRange(NSNotFound, 0)];
            NSRange pre_sr2 = [tf accessibilitySelectedTextRange];
            NSString *pre_st2 = [tf accessibilitySelectedText];
            if (!(pre_sr2.location == 2u && pre_sr2.length == 2u && [pre_st2 isEqualToString:@"xy"])) {
                fprintf(stderr, "a11y_text failed: composing non-empty selection (%lu,%lu)\n",
                        (unsigned long)pre_sr2.location, (unsigned long)pre_sr2.length);
                ok = false;
            }
            [mv unmarkText];
            smoke_drain_all_events(h);

            // Focused field without TextContext (multi-line or >1 MiB): refuses writable setters,
            // returns NSNotFound/nil when ime_cursor is inactive, and uses ime_cursor fallback when active.
            ok = ok && blood_ui_set_text_context(h, NULL, 0u, NULL, 0u) == 1uLL;
            UiImeCursor ic_off = { 0 };
            ok = ok && blood_ui_set_ime_cursor(h, &ic_off, 1u) == 1uLL;
            smoke_drain_all_events(h);
            if (!([tf accessibilitySelectedTextRange].location == NSNotFound &&
                  [tf accessibilitySelectedText] == nil &&
                  ![tf isAccessibilitySelectorAllowed:@selector(setAccessibilityValue:)] &&
                  ![tf isAccessibilitySelectorAllowed:@selector(setAccessibilitySelectedTextRange:)] &&
                  ![tf isAccessibilitySelectorAllowed:@selector(setAccessibilitySelectedText:)])) {
                fprintf(stderr, "a11y_text failed: focused multi-line without TextContext\n");
                ok = false;
            }
            [tf setAccessibilityValue:@"nope"];
            [tf setAccessibilitySelectedTextRange:NSMakeRange(0, 1)];
            [tf setAccessibilitySelectedText:@"nope"];
            HostEvent ev_check[8] = { 0 };
            if (blood_ui_poll(h, 0, ev_check, 8) != 0uLL) {
                fprintf(stderr, "a11y_text failed: focused field without TextContext queued write events\n");
                ok = false;
            }
            UiImeCursor ic_on = { .x = 20.0f, .y = 14.0f, .w = 2.0f, .h = 20.0f, .sel_start = 1u, .sel_end = 4u, .active = 1u };
            ok = ok && blood_ui_set_ime_cursor(h, &ic_on, 1u) == 1uLL;
            NSRange ic_sr = [tf accessibilitySelectedTextRange];
            NSString *ic_st = [tf accessibilitySelectedText];
            if (!(ic_sr.location == 1u && ic_sr.length == 3u && [ic_st isEqualToString:@"tal"])) {
                fprintf(stderr, "a11y_text failed: UiImeCursor fallback (%lu,%lu) %s\n",
                        (unsigned long)ic_sr.location, (unsigned long)ic_sr.length, ic_st ? ic_st.UTF8String : "nil");
                ok = false;
            }
            ok = ok && blood_ui_set_ime_cursor(h, &ic_off, 1u) == 1uLL;

            // Unfocused field & static label report {0, 0} and @"".
            NSRange u_sr = [tf_other accessibilitySelectedTextRange];
            NSString *u_st = [tf_other accessibilitySelectedText];
            NSRange l_sr = [lbl accessibilitySelectedTextRange];
            NSString *l_st = [lbl accessibilitySelectedText];
            if (!(u_sr.location == 0u && u_sr.length == 0u && [u_st isEqualToString:@""] &&
                  l_sr.location == 0u && l_sr.length == 0u && [l_st isEqualToString:@""])) {
                fprintf(stderr, "a11y_text failed: unfocused/label selected text defaults\n");
                ok = false;
            }
        }

        // (c2) NSAccessibilitySelectedTextChangedNotification fires ONLY when engine-published
        //      selection changes for same id — including after optimistic insertText: and all 3
        //      accessibility setters echoed back by the engine!
        if (ok) {
            ctx.id = 0x501uLL; ctx.rev = 17uLL; ctx.sel_start = 0u; ctx.sel_end = 0u;
            ok = ok && blood_ui_set_text_context(h, &ctx, 1u, emoji_bytes, 6u) == 1uLL;
            uint64_t sn0 = ui_shell_test_a11y_selected_text_notifications(h);
            // Same id, same selection -> no notification.
            ok = ok && blood_ui_set_text_context(h, &ctx, 1u, emoji_bytes, 6u) == 1uLL;
            uint64_t sn1 = ui_shell_test_a11y_selected_text_notifications(h);
            // Same id, changed selection -> +1 notification.
            ctx.sel_start = 1u; ctx.sel_end = 5u;
            ok = ok && blood_ui_set_text_context(h, &ctx, 1u, emoji_bytes, 6u) == 1uLL;
            uint64_t sn2 = ui_shell_test_a11y_selected_text_notifications(h);
            // Optimistic insertText: followed by engine echo -> +1 notification!
            UiTextContext ctx_echo = ctx;
            ctx_echo.sel_start = 1u; ctx_echo.sel_end = 1u; ctx_echo.rev = 70uLL;
            ok = ok && blood_ui_set_text_context(h, &ctx_echo, 1u, (const uint8_t *)"a", 1u) == 1uLL;
            uint64_t sn_before_ins = ui_shell_test_a11y_selected_text_notifications(h);
            [mv insertText:@"b" replacementRange:NSMakeRange(NSNotFound, 0)];
            smoke_drain_all_events(h);
            ctx_echo.sel_start = 2u; ctx_echo.sel_end = 2u; ctx_echo.rev = 71uLL;
            ok = ok && blood_ui_set_text_context(h, &ctx_echo, 1u, (const uint8_t *)"ab", 2u) == 1uLL;
            uint64_t sn_after_ins = ui_shell_test_a11y_selected_text_notifications(h);
            // Optimistic setAccessibilitySelectedTextRange: + engine echo -> +1 notification!
            [tf setAccessibilitySelectedTextRange:NSMakeRange(0, 2)];
            smoke_drain_all_events(h);
            ctx_echo.sel_start = 0u; ctx_echo.sel_end = 2u;
            ok = ok && blood_ui_set_text_context(h, &ctx_echo, 1u, (const uint8_t *)"ab", 2u) == 1uLL;
            uint64_t sn_after_sr = ui_shell_test_a11y_selected_text_notifications(h);
            // Optimistic setAccessibilitySelectedText: + engine echo -> +1 notification!
            [tf setAccessibilitySelectedText:@"xyz"];
            smoke_drain_all_events(h);
            ctx_echo.sel_start = 3u; ctx_echo.sel_end = 3u; ctx_echo.rev = 72uLL;
            ok = ok && blood_ui_set_text_context(h, &ctx_echo, 1u, (const uint8_t *)"xyz", 3u) == 1uLL;
            uint64_t sn_after_st = ui_shell_test_a11y_selected_text_notifications(h);
            // Optimistic setAccessibilityValue: + engine echo -> +1 notification!
            [tf setAccessibilityValue:@"hello"];
            smoke_drain_all_events(h);
            uint8_t c2_drain[64] = { 0 };
            while (blood_ui_ime_commit(h, c2_drain, sizeof(c2_drain)) > 0uLL) {}
            ctx_echo.sel_start = 5u; ctx_echo.sel_end = 5u; ctx_echo.rev = 73uLL;
            ok = ok && blood_ui_set_text_context(h, &ctx_echo, 1u, (const uint8_t *)"hello", 5u) == 1uLL;
            uint64_t sn_after_val = ui_shell_test_a11y_selected_text_notifications(h);
            // Clear (ctx_len == 0) resets engine-published selection so refocusing posts 0 spurious notifications.
            ok = ok && blood_ui_set_text_context(h, NULL, 0u, NULL, 0u) == 1uLL;
            ctx_echo.sel_start = 1u; ctx_echo.sel_end = 1u;
            ok = ok && blood_ui_set_text_context(h, &ctx_echo, 1u, (const uint8_t *)"hello", 5u) == 1uLL;
            uint64_t sn_after_refocus = ui_shell_test_a11y_selected_text_notifications(h);
            // Different id -> no selected-text notification (focus change notifies separately).
            UiTextContext ctx_other_id = ctx;
            ctx_other_id.id = 0x502uLL; ctx_other_id.sel_start = 0u; ctx_other_id.sel_end = 1u;
            ok = ok && blood_ui_set_text_context(h, &ctx_other_id, 1u, (const uint8_t *)"x", 1u) == 1uLL;
            uint64_t sn3 = ui_shell_test_a11y_selected_text_notifications(h);
            if (!(sn1 == sn0 && sn2 == sn0 + 1uLL &&
                  sn_after_ins == sn_before_ins + 1uLL &&
                  sn_after_sr == sn_after_ins + 1uLL &&
                  sn_after_st == sn_after_sr + 1uLL &&
                  sn_after_val == sn_after_st + 1uLL &&
                  sn_after_refocus == sn_after_val &&
                  sn3 == sn_after_val)) {
                fprintf(stderr, "a11y_text failed: selected text notification counts %llu,%llu,%llu ins=%llu->%llu sr=%llu st=%llu val=%llu ref=%llu oth=%llu\n",
                        (unsigned long long)sn0, (unsigned long long)sn1, (unsigned long long)sn2,
                        (unsigned long long)sn_before_ins, (unsigned long long)sn_after_ins,
                        (unsigned long long)sn_after_sr, (unsigned long long)sn_after_st,
                        (unsigned long long)sn_after_val, (unsigned long long)sn_after_refocus,
                        (unsigned long long)sn3);
                ok = false;
            }
        }

        // (d) setAccessibilitySelectedTextRange: queues UI_EV_SELECT with exact UTF-8 byte offsets
        //     (emoji, mid-surrogate, EOF caret, NSUIntegerMax length), rejects NSNotFound and OOB {99, 1},
        //     maps effective composition ranges ("ab"+"wxyz" {5,1} -> "b" [1,2)), discards marked text,
        //     and fails closed on a full non-evictable inbox without mutating preedit.
        HostEvent evs[32] = { 0 };
        uint8_t com[1024] = { 0 };
        if (ok) {
            ctx.id = 0x501uLL; ctx.sel_start = 0u; ctx.sel_end = 0u; ctx.rev = 17uLL;
            ok = ok && blood_ui_set_text_context(h, &ctx, 1u, emoji_bytes, 6u) == 1uLL;
            smoke_drain_all_events(h);
            [tf setAccessibilitySelectedTextRange:NSMakeRange(1, 2)];
            uint64_t n = blood_ui_poll(h, 0, evs, 32);
            NSRange opt_sel = [tf accessibilitySelectedTextRange];
            if (!(n == 1uLL && evs[0].kind == UI_EV_SELECT && evs[0].a == 1 && evs[0].b == 5 && evs[0].mods == 17u &&
                  opt_sel.location == 1u && opt_sel.length == 2u)) {
                fprintf(stderr, "a11y_text failed: setAccessibilitySelectedTextRange emoji n=%llu (%d..%d,m=%u)\n",
                        (unsigned long long)n, evs[0].a, evs[0].b, evs[0].mods);
                ok = false;
            }
            // Mid-surrogate {1, 1} snaps outward cleanly to bytes [1, 5); overflow length {2, NSUIntegerMax} -> [1, 6);
            // EOF caret {4, 0} -> [6, 6); NSNotFound and OOB {99, 1} are ignored with 0 events.
            [tf setAccessibilitySelectedTextRange:NSMakeRange(1, 1)];
            n = blood_ui_poll(h, 0, evs, 32);
            if (!(n == 1uLL && evs[0].kind == UI_EV_SELECT && evs[0].a == 1 && evs[0].b == 5 && evs[0].mods == 17u)) {
                fprintf(stderr, "a11y_text failed: setAccessibilitySelectedTextRange mid-surrogate\n");
                ok = false;
            }
            [tf setAccessibilitySelectedTextRange:NSMakeRange(2, NSUIntegerMax)];
            n = blood_ui_poll(h, 0, evs, 32);
            if (!(n == 1uLL && evs[0].kind == UI_EV_SELECT && evs[0].a == 1 && evs[0].b == 6 && evs[0].mods == 17u)) {
                fprintf(stderr, "a11y_text failed: setAccessibilitySelectedTextRange overflow length\n");
                ok = false;
            }
            [tf setAccessibilitySelectedTextRange:NSMakeRange(4, 0)];
            n = blood_ui_poll(h, 0, evs, 32);
            if (!(n == 1uLL && evs[0].kind == UI_EV_SELECT && evs[0].a == 6 && evs[0].b == 6 && evs[0].mods == 17u)) {
                fprintf(stderr, "a11y_text failed: setAccessibilitySelectedTextRange EOF caret\n");
                ok = false;
            }
            ctx.sel_start = 1u; ctx.sel_end = 1u;
            ok = ok && blood_ui_set_text_context(h, &ctx, 1u, emoji_bytes, 6u) == 1uLL;
            smoke_drain_all_events(h);
            [tf setAccessibilitySelectedTextRange:NSMakeRange(NSNotFound, 0)];
            [tf setAccessibilitySelectedTextRange:NSMakeRange(99, 1)];
            if (!(blood_ui_poll(h, 0, evs, 32) == 0uLL &&
                  [tf accessibilitySelectedTextRange].location == 1u &&
                  [tf accessibilitySelectedTextRange].length == 0u)) {
                fprintf(stderr, "a11y_text failed: NSNotFound/OOB selection range mutated state\n");
                ok = false;
            }

            // Active IME composition: "ab" (sel [1,1]) + "wxyz" -> effective "awxyzb";
            // {5, 1} maps to "b" (bytes 1..2), queues [PREEDIT(0), SELECT(1, 2, rev)], and invokes discardMarkedText.
            UiTextContext ctx_ab = ctx;
            ctx_ab.sel_start = 1u; ctx_ab.sel_end = 1u; ctx_ab.rev = 40uLL;
            ok = ok && blood_ui_set_text_context(h, &ctx_ab, 1u, (const uint8_t *)"ab", 2u) == 1uLL;
            [mv setMarkedText:@"wxyz" selectedRange:NSMakeRange(3, 0) replacementRange:NSMakeRange(NSNotFound, 0)];
            smoke_drain_all_events(h);
            uint32_t d0 = g_smoke_discard_hits;
            [tf setAccessibilitySelectedTextRange:NSMakeRange(5, 1)];
            n = blood_ui_poll(h, 0, evs, 32);
            if (!(n == 2uLL &&
                  evs[0].kind == UI_EV_PREEDIT && evs[0].mods == 0u &&
                  evs[1].kind == UI_EV_SELECT && evs[1].a == 1 && evs[1].b == 2 && evs[1].mods == 40u &&
                  ![mv hasMarkedText] &&
                  g_smoke_discard_hits == d0 + 1u &&
                  [tf accessibilitySelectedTextRange].location == 1u &&
                  [tf accessibilitySelectedTextRange].length == 1u &&
                  [[tf accessibilitySelectedText] isEqualToString:@"b"])) {
                fprintf(stderr, "a11y_text failed: setSelectedRange during composition n=%llu k=%u,%u sel=%d..%d disc=%u->%u\n",
                        (unsigned long long)n, evs[0].kind, evs[1].kind, evs[1].a, evs[1].b, d0, g_smoke_discard_hits);
                ok = false;
            }

            // Guard B: saturated inbox with queued UI_EV_PREEDIT STILL in slot 0 + 254 protected EV_UPs:
            // setAccessibilitySelectedTextRange: must fail closed and preserve BOTH the queued preedit event
            // and host ime_preedit intact without invoking discardMarkedText!
            ok = ok && blood_ui_set_text_context(h, &ctx_ab, 1u, (const uint8_t *)"ab", 2u) == 1uLL;
            smoke_drain_all_events(h);
            [mv setMarkedText:@"wxyz" selectedRange:NSMakeRange(3, 0) replacementRange:NSMakeRange(NSNotFound, 0)];
            for (int i = 0; i < 254; i++) {
                (void)blood_ui_post_event(h, 5u, 0u, i, 0); // EV_UP is rank 0 (protected/non-evictable)
            }
            uint32_t d_sat = g_smoke_discard_hits;
            [tf setAccessibilitySelectedTextRange:NSMakeRange(5, 1)];
            HostEvent full_evs[260] = { 0 };
            uint64_t full_n = blood_ui_poll(h, 0, full_evs, 260);
            uint8_t pre_chk[32] = { 0 };
            uint64_t pre_len = blood_ui_ime_preedit(h, pre_chk, sizeof(pre_chk));
            if (!([mv hasMarkedText] && g_smoke_discard_hits == d_sat &&
                  full_n == 255uLL &&
                  full_evs[0].kind == UI_EV_PREEDIT && full_evs[0].mods == 4u &&
                  pre_len == 4uLL && memcmp(pre_chk, "wxyz", 4) == 0)) {
                fprintf(stderr, "a11y_text failed: Guard B saturated inbox mutated queued preedit n=%llu k0=%u m0=%u pre=%llu\n",
                        (unsigned long long)full_n, full_evs[0].kind, full_evs[0].mods, (unsigned long long)pre_len);
                ok = false;
            }
            [mv unmarkText];
            smoke_drain_all_events(h);
        }

        // (e) setAccessibilitySelectedText: queues atomic [UI_EV_SELECT, UI_EV_COMMIT(GUARDED)] replacing selection,
        //     handles empty deletion, and clears active IME preedit in [PREEDIT(0), SELECT, COMMIT(COMPOSED|GUARDED)] order.
        if (ok) {
            ctx.sel_start = 1u; ctx.sel_end = 5u; ctx.rev = 17uLL;
            ok = ok && blood_ui_set_text_context(h, &ctx, 1u, emoji_bytes, 6u) == 1uLL;
            smoke_drain_all_events(h);
            [tf setAccessibilitySelectedText:@"\U0001F389"];
            uint64_t n = blood_ui_poll(h, 0, evs, 32);
            uint64_t clen = blood_ui_ime_commit(h, com, sizeof(com));
            if (!(n == 2uLL &&
                  evs[0].kind == UI_EV_SELECT && evs[0].a == 1 && evs[0].b == 5 && evs[0].mods == 17u &&
                  evs[1].kind == UI_EV_COMMIT && evs[1].mods == UI_COMMIT_GUARDED &&
                  clen == 4uLL && memcmp(com, "\xF0\x9F\x8E\x89", 4) == 0 &&
                  [[tf accessibilityStringForRange:NSMakeRange(0, 4)] isEqualToString:@"a\U0001F389b"])) {
                fprintf(stderr, "a11y_text failed: setAccessibilitySelectedText replace n=%llu clen=%llu\n",
                        (unsigned long long)n, (unsigned long long)clen);
                ok = false;
            }
            // Empty string deletion of selected range [1, 5).
            ctx.sel_start = 1u; ctx.sel_end = 5u; ctx.rev = 18uLL;
            ok = ok && blood_ui_set_text_context(h, &ctx, 1u, emoji_bytes, 6u) == 1uLL;
            smoke_drain_all_events(h);
            [tf setAccessibilitySelectedText:@""];
            n = blood_ui_poll(h, 0, evs, 32);
            if (!(n == 2uLL &&
                  evs[0].kind == UI_EV_SELECT && evs[0].a == 1 && evs[0].b == 5 && evs[0].mods == 18u &&
                  evs[1].kind == UI_EV_COMMIT && evs[1].mods == UI_COMMIT_GUARDED && evs[1].a == 0 &&
                  [[tf accessibilityStringForRange:NSMakeRange(0, 2)] isEqualToString:@"ab"])) {
                fprintf(stderr, "a11y_text failed: setAccessibilitySelectedText empty delete n=%llu\n",
                        (unsigned long long)n);
                ok = false;
            }
            // During active IME composition: emits [PREEDIT(0), SELECT, COMMIT(COMPOSED|GUARDED)] and invokes discardMarkedText.
            UiTextContext ctx_comp_rep = ctx;
            ctx_comp_rep.sel_start = 1u; ctx_comp_rep.sel_end = 1u; ctx_comp_rep.rev = 41uLL;
            ok = ok && blood_ui_set_text_context(h, &ctx_comp_rep, 1u, (const uint8_t *)"ab", 2u) == 1uLL;
            [mv setMarkedText:@"wxyz" selectedRange:NSMakeRange(4, 0) replacementRange:NSMakeRange(NSNotFound, 0)];
            smoke_drain_all_events(h);
            uint32_t d_rep = g_smoke_discard_hits;
            [tf setAccessibilitySelectedText:@"Q"];
            n = blood_ui_poll(h, 0, evs, 32);
            clen = blood_ui_ime_commit(h, com, sizeof(com));
            if (!(n == 3uLL &&
                  evs[0].kind == UI_EV_PREEDIT && evs[0].mods == 0u &&
                  evs[1].kind == UI_EV_SELECT && evs[1].a == 1 && evs[1].b == 1 && evs[1].mods == 41u &&
                  evs[2].kind == UI_EV_COMMIT && (evs[2].mods & (UI_COMMIT_COMPOSED | UI_COMMIT_GUARDED)) == (UI_COMMIT_COMPOSED | UI_COMMIT_GUARDED) &&
                  clen == 1uLL && com[0] == 'Q' &&
                  ![mv hasMarkedText] &&
                  g_smoke_discard_hits == d_rep + 1u &&
                  [[tf accessibilityValue] isEqualToString:@"aQb"])) {
                fprintf(stderr, "a11y_text failed: setAccessibilitySelectedText during composition n=%llu disc=%u->%u\n",
                        (unsigned long long)n, d_rep, g_smoke_discard_hits);
                ok = false;
            }

            // Empty setAccessibilitySelectedText:@"" on collapsed caret during active preedit (normal + already-cleared tail + saturated inbox).
            ok = ok && blood_ui_set_text_context(h, &ctx_comp_rep, 1u, (const uint8_t *)"ab", 2u) == 1uLL;
            [mv setMarkedText:@"wxyz" selectedRange:NSMakeRange(4, 0) replacementRange:NSMakeRange(NSNotFound, 0)];
            smoke_drain_all_events(h);
            d_rep = g_smoke_discard_hits;
            [tf setAccessibilitySelectedText:@""];
            n = blood_ui_poll(h, 0, evs, 32);
            if (!(n == 1uLL && evs[0].kind == UI_EV_PREEDIT && evs[0].mods == 0u &&
                  ![mv hasMarkedText] && g_smoke_discard_hits == d_rep + 1u)) {
                fprintf(stderr, "a11y_text failed: setAccessibilitySelectedText:@\"\" collapsed during preedit n=%llu disc=%u->%u\n",
                        (unsigned long long)n, d_rep, g_smoke_discard_hits);
                ok = false;
            }
            // Tail already ends in UI_EV_PREEDIT(0): cleared_preedit MUST still clear host preedit & invoke discardMarkedText!
            ok = ok && blood_ui_set_text_context(h, &ctx_comp_rep, 1u, (const uint8_t *)"ab", 2u) == 1uLL;
            smoke_drain_all_events(h);
            [mv setMarkedText:@"wxyz" selectedRange:NSMakeRange(4, 0) replacementRange:NSMakeRange(NSNotFound, 0)];
            ok = ok && blood_ui_post_event(h, UI_EV_PREEDIT, 0u, 0, 0) == 1uLL;
            d_rep = g_smoke_discard_hits;
            [tf setAccessibilitySelectedText:@""];
            n = blood_ui_poll(h, 0, evs, 32);
            if (!(n == 1uLL && evs[0].kind == UI_EV_PREEDIT && evs[0].mods == 0u &&
                  ![mv hasMarkedText] && g_smoke_discard_hits == d_rep + 1u)) {
                fprintf(stderr, "a11y_text failed: cleared_preedit skipped discardMarkedText when tail was PREEDIT(0) n=%llu disc=%u->%u\n",
                        (unsigned long long)n, d_rep, g_smoke_discard_hits);
                ok = false;
            }
            // Saturated inbox on collapsed-caret empty setAccessibilitySelectedText:@"" fails closed without clearing preedit!
            ok = ok && blood_ui_set_text_context(h, &ctx_comp_rep, 1u, (const uint8_t *)"ab", 2u) == 1uLL;
            [mv setMarkedText:@"wxyz" selectedRange:NSMakeRange(4, 0) replacementRange:NSMakeRange(NSNotFound, 0)];
            smoke_drain_all_events(h);
            for (int i = 0; i < 255; i++) (void)blood_ui_post_event(h, 5u, 0u, i, 0);
            d_rep = g_smoke_discard_hits;
            [tf setAccessibilitySelectedText:@""];
            HostEvent sat_evs[260] = { 0 };
            uint64_t sat_n = blood_ui_poll(h, 0, sat_evs, 260);
            uint8_t pre_chk2[32] = { 0 };
            uint64_t pre_len2 = blood_ui_ime_preedit(h, pre_chk2, sizeof(pre_chk2));
            if (!([mv hasMarkedText] && g_smoke_discard_hits == d_rep &&
                  sat_n == 255uLL && sat_evs[0].kind == 5u &&
                  pre_len2 == 4uLL && memcmp(pre_chk2, "wxyz", 4) == 0)) {
                fprintf(stderr, "a11y_text failed: saturated empty setAccessibilitySelectedText cleared preedit n=%llu\n",
                        (unsigned long long)sat_n);
                ok = false;
            }
            [mv unmarkText];
            smoke_drain_all_events(h);

            // Guard C: saturated inbox with queued UI_EV_PREEDIT STILL in slot 0 + 254 protected EV_UPs:
            // setAccessibilitySelectedText:@"Q" and setAccessibilityValue:@"done" fail closed, keeping
            // the queued UI_EV_PREEDIT event, host preedit, commit queue, and text_ctx completely intact!
            ok = ok && blood_ui_set_text_context(h, &ctx_comp_rep, 1u, (const uint8_t *)"ab", 2u) == 1uLL;
            smoke_drain_all_events(h);
            [mv setMarkedText:@"wxyz" selectedRange:NSMakeRange(4, 0) replacementRange:NSMakeRange(NSNotFound, 0)];
            for (int i = 0; i < 254; i++) (void)blood_ui_post_event(h, 5u, 0u, i, 0);
            d_rep = g_smoke_discard_hits;
            [tf setAccessibilitySelectedText:@"Q"];
            [tf setAccessibilityValue:@"done"];
            sat_n = blood_ui_poll(h, 0, sat_evs, 260);
            pre_len2 = blood_ui_ime_preedit(h, pre_chk2, sizeof(pre_chk2));
            if (!([mv hasMarkedText] && g_smoke_discard_hits == d_rep &&
                  sat_n == 255uLL &&
                  sat_evs[0].kind == UI_EV_PREEDIT && sat_evs[0].mods == 4u &&
                  pre_len2 == 4uLL && memcmp(pre_chk2, "wxyz", 4) == 0 &&
                  blood_ui_ime_commit(h, com, sizeof(com)) == 0uLL)) {
                fprintf(stderr, "a11y_text failed: Guard C saturated commit mutated queued preedit n=%llu k0=%u m0=%u\n",
                        (unsigned long long)sat_n, sat_evs[0].kind, sat_evs[0].mods);
                ok = false;
            }
            [mv unmarkText];
            smoke_drain_all_events(h);

            // Non-NSString / nil ignored with 0 events.
            [tf setAccessibilitySelectedText:nil];
            [tf setAccessibilitySelectedText:(id)@123];
            if (blood_ui_poll(h, 0, evs, 32) != 0uLL) {
                fprintf(stderr, "a11y_text failed: setAccessibilitySelectedText accepted non-NSString\n");
                ok = false;
            }
        }

        // (f) setAccessibilityValue: replaces full text ("hello"->"world"), empty clear, active preedit clear,
        //     >1,023 B chunked, and >16 KiB ASCII + multi-byte CJK / emoji fail-closed boundaries.
        if (ok) {
            ctx.sel_start = 2u; ctx.sel_end = 2u; ctx.rev = 20uLL;
            ok = ok && blood_ui_set_text_context(h, &ctx, 1u, (const uint8_t *)"hello", 5u) == 1uLL;
            smoke_drain_all_events(h);
            [tf setAccessibilityValue:@"world"];
            uint64_t n = blood_ui_poll(h, 0, evs, 32);
            uint64_t clen = blood_ui_ime_commit(h, com, sizeof(com));
            if (!(n == 2uLL &&
                  evs[0].kind == UI_EV_SELECT && evs[0].a == 0 && evs[0].b == 5 && evs[0].mods == 20u &&
                  evs[1].kind == UI_EV_COMMIT && evs[1].mods == UI_COMMIT_GUARDED &&
                  clen == 5uLL && memcmp(com, "world", 5) == 0 &&
                  [[tf accessibilityValue] isEqualToString:@"world"])) {
                fprintf(stderr, "a11y_text failed: setAccessibilityValue world n=%llu\n", (unsigned long long)n);
                ok = false;
            }
            // Clear whole field with "".
            [tf setAccessibilityValue:@""];
            n = blood_ui_poll(h, 0, evs, 32);
            if (!(n == 2uLL &&
                  evs[0].kind == UI_EV_SELECT && evs[0].a == 0 && evs[0].b == 5 && evs[0].mods == 21u &&
                  evs[1].kind == UI_EV_COMMIT && evs[1].mods == UI_COMMIT_GUARDED && evs[1].a == 0 &&
                  [tf accessibilityNumberOfCharacters] == 0)) {
                fprintf(stderr, "a11y_text failed: setAccessibilityValue clear n=%llu\n", (unsigned long long)n);
                ok = false;
            }
            // Active IME composition: setAccessibilityValue emits [PREEDIT(0), SELECT, COMMIT(COMPOSED|GUARDED)] and invokes discardMarkedText.
            ctx.sel_start = 1u; ctx.sel_end = 1u; ctx.rev = 42uLL;
            ok = ok && blood_ui_set_text_context(h, &ctx, 1u, (const uint8_t *)"ab", 2u) == 1uLL;
            [mv setMarkedText:@"wxyz" selectedRange:NSMakeRange(4, 0) replacementRange:NSMakeRange(NSNotFound, 0)];
            smoke_drain_all_events(h);
            uint32_t d_val = g_smoke_discard_hits;
            [tf setAccessibilityValue:@"done"];
            n = blood_ui_poll(h, 0, evs, 32);
            clen = blood_ui_ime_commit(h, com, sizeof(com));
            if (!(n == 3uLL &&
                  evs[0].kind == UI_EV_PREEDIT && evs[0].mods == 0u &&
                  evs[1].kind == UI_EV_SELECT && evs[1].a == 0 && evs[1].b == 2 && evs[1].mods == 42u &&
                  evs[2].kind == UI_EV_COMMIT && (evs[2].mods & (UI_COMMIT_COMPOSED | UI_COMMIT_GUARDED)) == (UI_COMMIT_COMPOSED | UI_COMMIT_GUARDED) &&
                  clen == 4uLL && memcmp(com, "done", 4) == 0 &&
                  ![mv hasMarkedText] &&
                  g_smoke_discard_hits == d_val + 1u &&
                  [[tf accessibilityValue] isEqualToString:@"done"])) {
                fprintf(stderr, "a11y_text failed: setAccessibilityValue during composition n=%llu disc=%u->%u\n",
                        (unsigned long long)n, d_val, g_smoke_discard_hits);
                ok = false;
            }
            // Empty setAccessibilityValue:@"" on empty field "" during active preedit (normal + saturated inbox).
            ctx.sel_start = 0u; ctx.sel_end = 0u; ctx.rev = 43uLL;
            ok = ok && blood_ui_set_text_context(h, &ctx, 1u, (const uint8_t *)"", 0u) == 1uLL;
            [mv setMarkedText:@"wxyz" selectedRange:NSMakeRange(4, 0) replacementRange:NSMakeRange(NSNotFound, 0)];
            smoke_drain_all_events(h);
            d_val = g_smoke_discard_hits;
            [tf setAccessibilityValue:@""];
            n = blood_ui_poll(h, 0, evs, 32);
            if (!(n == 1uLL && evs[0].kind == UI_EV_PREEDIT && evs[0].mods == 0u &&
                  ![mv hasMarkedText] && g_smoke_discard_hits == d_val + 1u)) {
                fprintf(stderr, "a11y_text failed: setAccessibilityValue:@\"\" empty field during preedit n=%llu disc=%u->%u\n",
                        (unsigned long long)n, d_val, g_smoke_discard_hits);
                ok = false;
            }
            ok = ok && blood_ui_set_text_context(h, &ctx, 1u, (const uint8_t *)"", 0u) == 1uLL;
            [mv setMarkedText:@"wxyz" selectedRange:NSMakeRange(4, 0) replacementRange:NSMakeRange(NSNotFound, 0)];
            smoke_drain_all_events(h);
            for (int i = 0; i < 255; i++) (void)blood_ui_post_event(h, 5u, 0u, i, 0);
            d_val = g_smoke_discard_hits;
            [tf setAccessibilityValue:@""];
            HostEvent sat_val_evs[260] = { 0 };
            uint64_t sat_val_n = blood_ui_poll(h, 0, sat_val_evs, 260);
            if (!([mv hasMarkedText] && g_smoke_discard_hits == d_val &&
                  sat_val_n == 255uLL && sat_val_evs[0].kind == 5u)) {
                fprintf(stderr, "a11y_text failed: saturated setAccessibilityValue:@\"\" cleared preedit\n");
                ok = false;
            }
            [mv unmarkText];
            smoke_drain_all_events(h);
            // >1,023 B multi-chunk with 4-byte emoji straddling byte 1023 boundary (1021 'a' + "😀" + 300 'b' = 1325 bytes).
            ctx.sel_start = 0u; ctx.sel_end = 0u; ctx.rev = 25uLL;
            ok = ok && blood_ui_set_text_context(h, &ctx, 1u, (const uint8_t *)"hello", 5u) == 1uLL;
            smoke_drain_all_events(h);
            NSMutableString *big = [NSMutableString stringWithCapacity:1330];
            for (int i = 0; i < 1021; i++) [big appendString:@"a"];
            [big appendString:@"\U0001F600"];
            for (int i = 0; i < 300; i++) [big appendString:@"b"];
            [tf setAccessibilityValue:big];
            n = blood_ui_poll(h, 0, evs, 32);
            uint8_t c0[1024] = { 0 }, c1[1024] = { 0 };
            uint64_t l0 = blood_ui_ime_commit(h, c0, sizeof(c0));
            uint64_t l1 = blood_ui_ime_commit(h, c1, sizeof(c1));
            if (!(n == 3uLL &&
                  evs[0].kind == UI_EV_SELECT && evs[0].a == 0 && evs[0].b == 5 && evs[0].mods == 25u &&
                  evs[1].kind == UI_EV_COMMIT && evs[1].mods == UI_COMMIT_GUARDED && l0 == 1021uLL &&
                  evs[2].kind == UI_EV_COMMIT && evs[2].mods == UI_COMMIT_GUARDED && l1 == 304uLL &&
                  memcmp(c1, "\xF0\x9F\x98\x80", 4) == 0 &&
                  [tf accessibilityNumberOfCharacters] == 1323)) {
                fprintf(stderr, "a11y_text failed: setAccessibilityValue chunked n=%llu l0=%llu l1=%llu\n",
                        (unsigned long long)n, (unsigned long long)l0, (unsigned long long)l1);
                ok = false;
            }
            // >16 KiB fails closed without queuing destructive EV_SELECT:
            //   1) 20,000 ASCII bytes;
            //   2) 6,000 3-byte CJK chars (UTF-16 len 6,000 <= 16,368, UTF-8 len 18,000 > 16,368);
            //   3) 4,090 4-byte emoji (UTF-8 len 16,360 <= 16,368, but 17 scalar-safe chunks > UI_IME_COMMIT_MAX=16).
            ctx.rev = 28uLL;
            ok = ok && blood_ui_set_text_context(h, &ctx, 1u, (const uint8_t *)"hello", 5u) == 1uLL;
            smoke_drain_all_events(h);
            NSMutableString *huge = [NSMutableString stringWithCapacity:20000];
            for (int i = 0; i < 20000; i++) [huge appendString:@"z"];
            NSMutableString *huge_cjk = [NSMutableString stringWithCapacity:6000];
            for (int i = 0; i < 6000; i++) [huge_cjk appendString:@"\u4E2D"];
            NSMutableString *huge_emoji = [NSMutableString stringWithCapacity:8180];
            for (int i = 0; i < 4090; i++) [huge_emoji appendString:@"\U0001F600"];
            [tf setAccessibilityValue:huge];
            [tf setAccessibilityValue:huge_cjk];
            [tf setAccessibilityValue:huge_emoji];
            [tf setAccessibilityValue:nil];
            [tf setAccessibilityValue:@99];
            if (!(blood_ui_poll(h, 0, evs, 32) == 0uLL &&
                  [[tf accessibilityValue] isEqualToString:@"hello"])) {
                fprintf(stderr, "a11y_text failed: setAccessibilityValue >16KiB ASCII/CJK/emoji did not fail closed\n");
                ok = false;
            }
        }

        // (g) Strict refusal: read-only TEXT_FIELD, disabled TEXT_FIELD, LABEL, HEADING, BUTTON
        //     all return NO from isAccessibilitySelectorAllowed: for all 3 setters AND push 0 events.
        if (ok) {
            const SEL writeSels[3] = {
                @selector(setAccessibilityValue:),
                @selector(setAccessibilitySelectedTextRange:),
                @selector(setAccessibilitySelectedText:),
            };
            for (int i = 0; i < 3; i++) {
                if (![tf isAccessibilitySelectorAllowed:writeSels[i]]) {
                    fprintf(stderr, "a11y_text failed: editable tf disallowed %s\n", sel_getName(writeSels[i]));
                    ok = false;
                }
            }
            NSArray<NSAccessibilityElement *> *refused = @[tf_ro, tf_dis, lbl, hdg, btn];
            smoke_drain_all_events(h);
            for (NSAccessibilityElement *el in refused) {
                for (int i = 0; i < 3; i++) {
                    if ([el isAccessibilitySelectorAllowed:writeSels[i]]) {
                        fprintf(stderr, "a11y_text failed: refused el %s allowed %s\n",
                                el.accessibilityIdentifier.UTF8String, sel_getName(writeSels[i]));
                        ok = false;
                    }
                }
                [el setAccessibilityValue:@"bad"];
                [el setAccessibilitySelectedTextRange:NSMakeRange(0, 1)];
                [el setAccessibilitySelectedText:@"bad"];
            }
            if (blood_ui_poll(h, 0, evs, 32) != 0uLL) {
                fprintf(stderr, "a11y_text failed: refused elements queued events\n");
                ok = false;
            }
            // Defense-in-depth: TextContext without UI_TEXT_CTX_EDITABLE refuses BOTH selector-allowed and direct writes.
            UiTextContext ctx_ro = ctx;
            ctx_ro.flags = 0u;
            ok = ok && blood_ui_set_text_context(h, &ctx_ro, 1u, (const uint8_t *)"locked", 6u) == 1uLL;
            smoke_drain_all_events(h);
            for (int i = 0; i < 3; i++) {
                if ([tf isAccessibilitySelectorAllowed:writeSels[i]]) {
                    fprintf(stderr, "a11y_text failed: non-editable TextContext allowed %s\n", sel_getName(writeSels[i]));
                    ok = false;
                }
            }
            [tf setAccessibilityValue:@"hack"];
            [tf setAccessibilitySelectedTextRange:NSMakeRange(0, 2)];
            [tf setAccessibilitySelectedText:@"hack"];
            if (blood_ui_poll(h, 0, evs, 32) != 0uLL) {
                fprintf(stderr, "a11y_text failed: non-editable TextContext accepted a11y write\n");
                ok = false;
            }
        }

        // (h) Cross-field safety: unfocused editable tf_other while tf owns text_ctx reports
        //     isAccessibilitySelectorAllowed: == NO for all 3 setters, queues 0 events on direct calls,
        //     leaves tf's text_ctx untouched, and still supports setAccessibilityFocused:YES.
        if (ok) {
            ctx.id = 0x501uLL; ctx.rev = 33uLL; ctx.sel_start = 0u; ctx.sel_end = 5u;
            ctx.flags = UI_TEXT_CTX_EDITABLE;
            ok = ok && blood_ui_set_text_context(h, &ctx, 1u, (const uint8_t *)"alpha", 5u) == 1uLL;
            smoke_drain_all_events(h);
            if ([tf_other isAccessibilitySelectorAllowed:@selector(setAccessibilityValue:)] ||
                [tf_other isAccessibilitySelectorAllowed:@selector(setAccessibilitySelectedTextRange:)] ||
                [tf_other isAccessibilitySelectorAllowed:@selector(setAccessibilitySelectedText:)]) {
                fprintf(stderr, "a11y_text failed: unfocused field advertised writable setters\n");
                ok = false;
            }
            [tf_other setAccessibilitySelectedTextRange:NSMakeRange(0, 2)];
            [tf_other setAccessibilitySelectedText:@"X"];
            [tf_other setAccessibilityValue:@"gamma"];
            uint64_t n = blood_ui_poll(h, 0, evs, 32);
            NSRange still_sel = [tf accessibilitySelectedTextRange];
            if (n != 0uLL ||
                ![[tf accessibilityValue] isEqualToString:@"alpha"] ||
                still_sel.location != 0u || still_sel.length != 5u) {
                fprintf(stderr, "a11y_text failed: unfocused field write queued n=%llu or mutated tf\n",
                        (unsigned long long)n);
                ok = false;
            }
            [tf_other setAccessibilityFocused:YES];
            n = blood_ui_poll(h, 0, evs, 32);
            bool saw_focus = false;
            for (uint64_t i = 0; i < n; i++) {
                if (evs[i].kind == UI_EV_A11Y_ACTION && evs[i].mods == UI_A11Y_ACT_FOCUS) {
                    uint64_t nid = ((uint64_t)(uint32_t)evs[i].b << 32) | (uint64_t)(uint32_t)evs[i].a;
                    if (nid == 0x502uLL) saw_focus = true;
                }
            }
            if (!saw_focus) {
                fprintf(stderr, "a11y_text failed: unfocused field setAccessibilityFocused:YES did not emit focus\n");
                ok = false;
            }
        }

        // (i) Post-adopt and post-close stale element safety: retained elements stay inert while
        //     fresh post-adopt elements work cleanly.
        NSAccessibilityElement *stale_tf = tf;
        NSAccessibilityElement *closed_tf = nil;
        if (ok) {
            ok = ok && blood_ui_adopt(h) == h;
            smoke_drain_all_events(h);
            if ([stale_tf isAccessibilitySelectorAllowed:@selector(accessibilityNumberOfCharacters)] ||
                [stale_tf isAccessibilitySelectorAllowed:@selector(setAccessibilityValue:)] ||
                [stale_tf accessibilityNumberOfCharacters] != 0 ||
                [stale_tf accessibilityStringForRange:NSMakeRange(0, 1)] != nil ||
                !NSIsEmptyRect([stale_tf accessibilityFrameForRange:NSMakeRange(0, 1)]) ||
                [stale_tf accessibilitySelectedTextRange].location != NSNotFound ||
                [stale_tf accessibilitySelectedText] != nil) {
                fprintf(stderr, "a11y_text failed: post-adopt stale element was not inert\n");
                ok = false;
            }
            [stale_tf setAccessibilityValue:@"stale"];
            [stale_tf setAccessibilitySelectedTextRange:NSMakeRange(0, 1)];
            [stale_tf setAccessibilitySelectedText:@"stale"];
            if (blood_ui_poll(h, 0, evs, 32) != 0uLL) {
                fprintf(stderr, "a11y_text failed: post-adopt stale element queued events\n");
                ok = false;
            }
            // Fresh tree + TextContext on adopted host works cleanly.
            ok = ok && blood_ui_a11y_update(h, &nodes[0], 1u, NULL, 0u, pb, plen, 0x501uLL, 1u) == 1uLL;
            ctx.id = 0x501uLL; ctx.rev = 50uLL; ctx.sel_start = 0u; ctx.sel_end = 2u; ctx.flags = UI_TEXT_CTX_EDITABLE;
            ok = ok && blood_ui_set_text_context(h, &ctx, 1u, (const uint8_t *)"ok", 2u) == 1uLL;
            NSArray<NSAccessibilityElement *> *fresh_roots = [mv accessibilityChildren];
            closed_tf = fresh_roots.count == 1u ? fresh_roots[0] : nil;
            smoke_drain_all_events(h);
            if (!closed_tf ||
                ![closed_tf isAccessibilitySelectorAllowed:@selector(setAccessibilityValue:)] ||
                [closed_tf accessibilityNumberOfCharacters] != 2) {
                fprintf(stderr, "a11y_text failed: post-adopt fresh element broken\n");
                ok = false;
            } else {
                [closed_tf setAccessibilityValue:@"yes"];
                uint64_t n = blood_ui_poll(h, 0, evs, 32);
                uint64_t clen = blood_ui_ime_commit(h, com, sizeof(com));
                if (!(n == 2uLL && evs[0].kind == UI_EV_SELECT && evs[1].kind == UI_EV_COMMIT &&
                      clen == 3uLL && memcmp(com, "yes", 3) == 0)) {
                    fprintf(stderr, "a11y_text failed: post-adopt fresh element write failed\n");
                    ok = false;
                }
            }
        }

        g_smoke_watch_input_ctx = nil;
        if (g_smoke_orig_discard_imp) {
            (void)method_setImplementation(discard_m, (IMP)g_smoke_orig_discard_imp);
            g_smoke_orig_discard_imp = NULL;
        }
        blood_ui_close(h);
        if (ok && closed_tf) {
            if ([closed_tf isAccessibilitySelectorAllowed:@selector(accessibilityNumberOfCharacters)] ||
                [closed_tf isAccessibilitySelectorAllowed:@selector(setAccessibilityValue:)] ||
                [closed_tf accessibilityNumberOfCharacters] != 0 ||
                [closed_tf accessibilityStringForRange:NSMakeRange(0, 1)] != nil ||
                !NSIsEmptyRect([closed_tf accessibilityFrameForRange:NSMakeRange(0, 1)]) ||
                [closed_tf accessibilitySelectedTextRange].location != NSNotFound ||
                [closed_tf accessibilitySelectedText] != nil) {
                fprintf(stderr, "a11y_text failed: post-close stale element was not inert\n");
                ok = false;
            }
            [closed_tf setAccessibilityValue:@"closed"];
            [closed_tf setAccessibilitySelectedTextRange:NSMakeRange(0, 1)];
            [closed_tf setAccessibilitySelectedText:@"closed"];
        }
        return ok;
    }
}
#endif

int main(int argc, char **argv) {
#ifdef UI_METAL_TEST
    if (argc == 2 && strcmp(argv[1], "--metal-startup") == 0) {
        @autoreleasepool {
            bool shaders = verify_shader_startup() && verify_shader_fixes();
            bool growth = verify_instance_growth();
            bool system_mono = verify_system_mono();
            printf("metallib_reload=%s instance_growth=%s system_mono=%s\n", shaders ? "ok" : "FAILED", growth ? "ok" : "FAILED", system_mono ? "ok" : "FAILED");
            bool labels = verify_label_changes();
            bool fonts_mt = verify_font_concurrency();
            bool trace = verify_metal_trace();
            bool sym_scale = verify_clamped_symbol_scale();
            bool icon_clip = verify_icon_clip_zero();
            bool img_replay = verify_offscreen_image_invalidation();
            bool atlas_clear = verify_glyph_atlas_clear();
            bool mat_metallib = verify_material_metallib();
            bool glyph_budget = verify_glyph_budget_and_atlas_wake();
            int ov_alloc = 0;
            bool overlay = verify_overlay_layer_lifecycle(&ov_alloc);
            int fx_live = 0;
            bool effects = verify_effect_layers(&fx_live);
            bool frac_clip = verify_fractional_scale_clip_seam();
            bool async_wakes = ui_shell_test_async_wakes();
            bool icon_wake = ui_shell_test_icon_ready_wake();
            bool ime_repeat = ui_shell_test_ime_repeat();
            bool menu_key_repeat = ui_shell_test_menu_key_repeat();
            bool full_keyboard_access = ui_shell_test_full_keyboard_access();
            bool pointer_down_info = ui_shell_test_pointer_down_info();
            bool secondary_click = ui_shell_test_secondary_click();
            bool pointer_buttons = ui_shell_test_pointer_buttons();
            bool selectable_menu = ui_shell_test_selectable_context_menu();
            bool wheel_phase = ui_shell_test_wheel_phase();
            bool wheel_scale = ui_shell_test_wheel_scale();
            bool modal_budget = ui_shell_test_modal_present_no_glyph_budget();
            bool embed_webview = verify_embed_webview();
            bool edit_responder = verify_edit_responder();
            bool text_context = verify_text_context();
            bool a11y_text = verify_a11y_text();
            bool color_emoji = verify_color_emoji();
            printf("label_changes=%s font_concurrency=%s\n", labels ? "ok" : "FAILED", fonts_mt ? "ok" : "FAILED");
            printf("metal_trace=%s sym_scale=%s icon_clip=%s img_replay=%s atlas_clear=%s mat_metallib=%s overlay_lifecycle=%s ov_alloc=%d effect_layers=%s fx_live=%d frac_clip=%s async_wakes=%s glyph_budget=%s icon_wake=%s ime_repeat=%s menu_key_repeat=%s full_keyboard_access=%s pointer_down_info=%s secondary_click=%s pointer_buttons=%s selectable_menu=%s wheel_phase=%s wheel_scale=%s modal_budget=%s embed_webview=%s edit_responder=%s text_context=%s a11y_text=%s color_emoji=%s\n",
                   trace ? "ok" : "FAILED", sym_scale ? "ok" : "FAILED",
                   icon_clip ? "ok" : "FAILED", img_replay ? "ok" : "FAILED",
                   atlas_clear ? "ok" : "FAILED", mat_metallib ? "ok" : "FAILED",
                   overlay ? "ok" : "FAILED", ov_alloc,
                   effects ? "ok" : "FAILED", fx_live,
                   frac_clip ? "ok" : "FAILED", async_wakes ? "ok" : "FAILED",
                   glyph_budget ? "ok" : "FAILED", icon_wake ? "ok" : "FAILED",
                   ime_repeat ? "ok" : "FAILED", menu_key_repeat ? "ok" : "FAILED",
                   full_keyboard_access ? "ok" : "FAILED",
                   pointer_down_info ? "ok" : "FAILED",
                   secondary_click ? "ok" : "FAILED",
                   pointer_buttons ? "ok" : "FAILED",
                   selectable_menu ? "ok" : "FAILED",
                   wheel_phase ? "ok" : "FAILED",
                   wheel_scale ? "ok" : "FAILED",
                   modal_budget ? "ok" : "FAILED",
                   embed_webview ? "ok" : "FAILED",
                   edit_responder ? "ok" : "FAILED",
                   text_context ? "ok" : "FAILED",
                   a11y_text ? "ok" : "FAILED",
                   color_emoji ? "ok" : "FAILED");
            return shaders && growth && system_mono && labels && fonts_mt && trace && sym_scale && icon_clip && img_replay && atlas_clear && mat_metallib && glyph_budget && overlay && effects && frac_clip && async_wakes && icon_wake && ime_repeat && menu_key_repeat && full_keyboard_access && pointer_down_info && secondary_click && pointer_buttons && selectable_menu && wheel_phase && wheel_scale && modal_budget && embed_webview && edit_responder && text_context && a11y_text && color_emoji ? 0 : 1;
        }
    }
#endif
    const char *png = NULL;
    int frames_arg = 0;
    for (int i = 1; i + 1 < argc; i++) {
        if (strcmp(argv[i], "--headless-render") == 0) png = argv[i + 1];
        else if (strcmp(argv[i], "--frames") == 0) {
            int n = atoi(argv[i + 1]);
            frames_arg = n < 1 ? 1 : (n > 100000 ? 100000 : n);
        }
    }
    if (!png) { fprintf(stderr, "usage: smoke_mac --headless-render out.png [--frames N]\n"); return 2; }
    for (int i = 1; i < argc; i++) if (strcmp(argv[i], "--large-glyphs") == 0)
        return verify_large_glyphs(png) ? 0 : 1;
    bool hooks_ok = verify_hooks_headless(png, frames_arg);
    bool shift_ok = verify_text_shift(png);
    setenv("BLOOD_UI_HEADLESS_SCRIPT", "1", 1);
    static const char title[] = "UI Smoke";
    uint64_t host = blood_ui_open(W_PT, H_PT, (const uint8_t *)title, sizeof(title) - 1, UI_WINDOW_STANDARD);
    if (!host) { fprintf(stderr, "smoke_mac: no host\n"); return 2; }

    static const char family[] = "Avenir Next";
    static const char file[] = "/System/Library/Fonts/Supplemental/Chalkduster.ttf";
    static const char missing[] = "No Such Family Anywhere";
    uint64_t fam_ok = blood_ui_font(host, 16, (const uint8_t *)family, sizeof(family) - 1, 2);
    uint64_t file_ok = blood_ui_font(host, 17, (const uint8_t *)file, sizeof(file) - 1, 0);
    uint64_t miss_ok = blood_ui_font(host, 18, (const uint8_t *)missing, sizeof(missing) - 1, 0);

    // A 64x64 checker of blue and green, opaque.
    static uint8_t rgba[64 * 64 * 4];
    for (uint32_t y = 0; y < 64; y++) for (uint32_t x = 0; x < 64; x++) {
        uint8_t *c = rgba + (y * 64 + x) * 4;
        bool on = ((x / 8) + (y / 8)) % 2 == 0;
        c[0] = on ? 30 : 20; c[1] = on ? 90 : 200; c[2] = on ? 230 : 60; c[3] = 255;
    }
    uint64_t image = blood_ui_image(host, 0, rgba, sizeof(rgba), 64, 64);
    uint64_t again = blood_ui_image(host, image, rgba, sizeof(rgba), 64, 64);
    uint64_t spare = blood_ui_image(host, 0, rgba, sizeof(rgba), 64, 64);
    uint64_t freed = blood_ui_image_release(host, spare);
    uint64_t short_ok = blood_ui_image(host, 0, rgba, 16, 64, 64);
    uint64_t full = blood_ui_toggle_fullscreen(host);
    uint64_t shown = blood_ui_set_visible(host, 1);
    uint64_t hk_add = blood_ui_register_hotkey(host, 7, 49, UI_MOD_CTRL | UI_MOD_OPT);
    uint64_t hk_swap = blood_ui_register_hotkey(host, 7, 40, UI_MOD_CMD);
    uint64_t hk_two = blood_ui_register_hotkey(host, 9, 49, UI_MOD_CMD);
    uint64_t hk_drop = blood_ui_unregister_hotkey(host, 9);
    uint64_t hk_gone = blood_ui_unregister_hotkey(host, 9);
    bool hk_ok = shown == 1 && hk_add == 1 && hk_swap == 1 && hk_two == 1 && hk_drop == 1 && hk_gone == 0;
    GlassKnobs knobs = { .glass_opacity = 1.0f, .frost_opacity = 0.4f, .tint_alpha = 0.2f, .corner_radius = 16.0f,
                         .tint_rgb = 0x203040u, .style = GlassStyle_Clear, .appearance = GlassAppearance_Dark };
    bool glass_ok = blood_ui_set_glass(host, &knobs, 1) == 1 && blood_ui_set_glass(host, NULL, 1) == 0 && blood_ui_set_glass(host, &knobs, 0) == 0;
    bool ext_ok = bind_externals(host);

    // Chrome helpers: CoreText measurement (proportional, scaled, mono, custom family/file), haptics,
    // screen-share privacy, and Dock icon visibility.
    static const char m_sample[] = "Blood UI";
    static const char m_narrow[] = "iiiiiiii";
    static const char m_wide[]   = "WWWWWWWW";
    static const char m_menlo[]  = "Menlo";
    float w16 = blood_ui_measure_text(host, (const uint8_t *)m_sample, sizeof(m_sample) - 1, 16.0f, 0, NULL, 0);
    float w32 = blood_ui_measure_text(host, (const uint8_t *)m_sample, sizeof(m_sample) - 1, 32.0f, 0, NULL, 0);
    float wi_prop = blood_ui_measure_text(host, (const uint8_t *)m_narrow, sizeof(m_narrow) - 1, 16.0f, 0, NULL, 0);
    float ww_prop = blood_ui_measure_text(host, (const uint8_t *)m_wide, sizeof(m_wide) - 1, 16.0f, 0, NULL, 0);
    float wi_mono = blood_ui_measure_text(host, (const uint8_t *)m_narrow, sizeof(m_narrow) - 1, 16.0f, 4, NULL, 0);
    float ww_mono = blood_ui_measure_text(host, (const uint8_t *)m_wide, sizeof(m_wide) - 1, 16.0f, 4, NULL, 0);
    float w_fam   = blood_ui_measure_text(host, (const uint8_t *)m_sample, sizeof(m_sample) - 1, 16.0f, 1, (const uint8_t *)m_menlo, sizeof(m_menlo) - 1);
    float w_file  = blood_ui_measure_text(host, (const uint8_t *)m_sample, sizeof(m_sample) - 1, 16.0f, 0, (const uint8_t *)file, sizeof(file) - 1);
    float w_zero  = blood_ui_measure_text(host, (const uint8_t *)m_sample, 0, 16.0f, 0, NULL, 0)
                  + blood_ui_measure_text(0, (const uint8_t *)m_sample, sizeof(m_sample) - 1, 16.0f, 0, NULL, 0);
    bool measure_ok = w16 > 25.0f && w32 > w16 * 1.7f && ww_prop > wi_prop * 1.8f
        && fabsf(ww_mono - wi_mono) < 0.25f && w_fam > 25.0f && w_file > 25.0f && w_zero == 0.0f;
    float fm13[4] = {0}, fm26[4] = {0}, fm256[4] = {0}, fm_bad[4] = {0};
    uint64_t fm13_n = blood_ui_font_metrics(host, 13.0f, 0, fm13, 4);
    uint64_t fm26_n = blood_ui_font_metrics(host, 26.0f, 0, fm26, 4);
    uint64_t fm256_n = blood_ui_font_metrics(host, 13.0f, 256, fm256, 4);
    uint64_t fm_bad_n = blood_ui_font_metrics(host, NAN, 0, fm_bad, 4)
                      + blood_ui_font_metrics(host, 0.0f, 0, fm_bad, 4)
                      + blood_ui_font_metrics(host, 13.0f, 0, fm_bad, 3);
    bool metrics_ok = fm13_n == 4 && fm26_n == 4 && fm_bad_n == 0 &&
        fm256_n == 4 && fm256[0] == fm13[0] &&
        fm13[0] > 0 && fm13[1] > 0 && fm13[3] < fm13[0] &&
        fm26[0] > 0 && fm26[1] > 0 && fm26[3] < fm26[0] &&
        fabsf(fm26[0] / fm13[0] - 2.0f) <= 0.2f &&
        fabsf(fm26[1] / fm13[1] - 2.0f) <= 0.2f &&
        fabsf(fm26[3] / fm13[3] - 2.0f) <= 0.2f;
#ifdef UI_METAL_TEST
    bool exact_size_ok = verify_exact_size();
    bool colon_ok = verify_tabular_colon();
    bool text_cache_ok = verify_text_caches();
    bool label_cache_ok = verify_label_cache() && verify_long_paragraph() && verify_fast_text_and_clip_dedup();
#else
    bool exact_size_ok = true, colon_ok = true, text_cache_ok = true, label_cache_ok = true;
#endif
    bool chrome_ok = measure_ok
        && blood_ui_haptic(host, UI_HAPTIC_ALIGNMENT) == 1
        && blood_ui_haptic(host, UI_HAPTIC_LEVEL_CHANGE) == 1
        && blood_ui_haptic(host, UI_HAPTIC_GENERIC) == 1
        && blood_ui_haptic(host, 99) == 0 && blood_ui_haptic(0, 0) == 0
        && blood_ui_set_screen_share_private(host, 1) == 1
        && blood_ui_set_screen_share_private(host, 0) == 1
        && blood_ui_set_screen_share_private(host, 2) == 0
        && blood_ui_set_dock_icon_visible(host, 0) == 1
        && blood_ui_set_dock_icon_visible(host, 1) == 1
        && blood_ui_set_dock_icon_visible(host, 2) == 0;

    // Text table: [0..17) "Blood UI on macOS", [17..22) "chalk", [22..31) "let x = 1",
    // [31..40) "star.fill", [40..46) "folder", [46..50) U+1F525 fire emoji, [50..53) "txt".
    static const char text[] = "Blood UI on macOS" "chalk" "let x = 1" "star.fill" "folder" "\xF0\x9F\x94\xA5" "txt";
    uint64_t evicted_prewarm = 0, evicted_miss = 99;
    uint32_t keys = 0, frames = 0, ticks = 0, hotkeys = 0;
    bool quit = false;
    HostEvent ev[8];
    while (!quit && frames < 100000) {
        uint64_t n = blood_ui_poll(host, 0, ev, 8);
        uint64_t t_ns = 0;
        for (uint64_t i = 0; i < n; i++) {
            if (ev[i].kind == 7 || ev[i].kind == 8) keys++;
            if (ev[i].kind == 1) ticks++;
            if (ev[i].kind == UI_EV_HOTKEY) hotkeys += ev[i].a == 7 ? 1u : 100u;
            if (ev[i].kind == 10) quit = true;
            t_ns = ev[i].t_ns;
        }
        if (quit) break;
        float phase = (float)(t_ns % 1000000000uLL) / 1e9f;
        // The backdrop, a glass surface, white stripes 4 pt wide every 8 pt, and over the right half
        // of the stripes a frosted overlay that draws nothing of its own.
        QuadInst quads[32];
        uint32_t qn = 0;
        quads[qn++] = quad(0, 0, W_PT, H_PT, 0.012f, 0.012f, 0.016f);
        quads[qn++] = glass(24, 100, 320, 60);
        for (float sx = 300; sx < 476 && qn < 31; sx += 8) {
            QuadInst st = quad(sx, 20, 4, 40, 1, 1, 1);
            st.radii = (blood_f16x4){ 0, 0, 0, 0 };
            quads[qn++] = st;
        }
        QuadInst frost = quad(384, 16, 84, 48, 0, 0, 0);
        frost.fill = (blood_f16x4){ 0, 0, 0, 0 };
        frost.flags = 1u | 4u | 16u;
        frost.border = (blood_f16x4){ 0, 0, 0, 1 };
        quads[qn++] = frost;
        QuadInst glow = quad(390, 96, 56, 56, 0.9f, 0.55f, 0.1f);
        glow.kind = 4u;
        glow.shadow = (blood_f16x4){ (_Float16)0.4f, 0, 0, 0 };
        if (qn < 32) quads[qn++] = glow;
        TriInst tris[1] = {{
            .a = { 356.0f, 100.0f }, .b = { 384.0f, 100.0f }, .c = { 370.0f, 144.0f },
            .ink_a = { (_Float16)0.9f, (_Float16)0.2f, (_Float16)0.3f, (_Float16)1.0f },
            .ink_b = { (_Float16)0.2f, (_Float16)0.9f, (_Float16)0.4f, (_Float16)1.0f },
            .ink_c = { (_Float16)0.2f, (_Float16)0.4f, (_Float16)1.0f, (_Float16)1.0f },
            .meta = { 0xFFFFFFFFu, 0u, 0u, 0u },
        }};
        TextRun runs[3] = { run(24, 20, 400, 40, 0, 17, 28, 16), run(24, 64, 300, 30, 17, 5, 20, 17), run(36, 110, 300, 40, 22, 9, 16, 4) };
        StrokeInst strokes[2] = { wire(phase * 1.25f - 0.25f, phase * 1.25f), arc(phase * 6.2831855f) };
        ImageInst img;
        memset(&img, 0, sizeof(img));
        img.rect = (blood_f32x4){ 24, 170, 128, 100 };
        img.uv = (blood_f32x4){ 0, 0, 1, 1 };
        img.tint = (blood_f16x4){ 1, 1, 1, 1 };
        img.image = (uint32_t)image;
        ImageInst imgs[6] = { img, ext_tile(1, 164), ext_tile(2, 200), ext_tile(3, 236), ext_tile(4, 272), ext_tile(5, 308) };
        IconRun icons[4];
        memset(icons, 0, sizeof(icons));
        icons[0].rect = (blood_f32x4){ 180, 64, 28, 28 };
        icons[0].byte_off = 31; icons[0].byte_len = 9;
        icons[0].size_milli = (uint16_t)(20u * 16u);
        icons[0].kind = UI_ICON_SYMBOL; icons[0].weight = 2;
        icons[0].rgba[0] = 40; icons[0].rgba[1] = 220; icons[0].rgba[2] = 255; icons[0].rgba[3] = 255;

        icons[1].rect = (blood_f32x4){ 220, 64, 28, 28 };
        icons[1].byte_off = 40; icons[1].byte_len = 6;
        icons[1].kind = UI_ICON_FILE; icons[1].rgba[3] = 255;

        icons[2].rect = (blood_f32x4){ 260, 64, 28, 28 };
        icons[2].byte_off = 46; icons[2].byte_len = 4;
        icons[2].kind = UI_ICON_EMOJI; icons[2].rgba[3] = 255;

        icons[3].byte_off = 50; icons[3].byte_len = 3;
        icons[3].kind = UI_ICON_PREWARM;

        if (frames == 0) {
            smoke_present_basic(host, quads, qn, runs, 3, (const uint8_t *)text, sizeof(text) - 1, strokes, 2, imgs, 6, 2u, 0);
        } else {
            blood_ui_present_frame(host, quads, qn, tris, 1, icons, 4, runs, 3, (const uint8_t *)text, sizeof(text) - 1, strokes, 2, imgs, 6, NULL, 0, 2u, 0);
        }
        if (frames == 10) {
            evicted_prewarm = blood_ui_evict_icon(host, (const uint8_t *)"txt", 3);
            evicted_miss = blood_ui_evict_icon(host, (const uint8_t *)"no_such_icon_key", 16);
        }
        frames++;
    }
    blood_ui_close(host);

    Png p = { 0 };
    bool loaded = load_png(png, &p);
    size_t pic = loaded ? lit(&p, 30, 176, 116, 88) : 0;
    size_t words = loaded ? lit(&p, 24, 20, 260, 40) : 0;
    size_t chalk = loaded ? lit(&p, 24, 64, 120, 30) : 0;
    size_t lines = loaded ? lit(&p, 360, 140, 80, 80) + lit(&p, 0, 228, 480, 80) : 0;
    // The checker is blue and green: its pixels must not be grey.
    size_t coloured = 0;
    if (loaded) {
        for (size_t py = 352; py < 528 && py < p.h; py++) for (size_t px = 60; px < 292 && px < p.w; px++) {
            const uint8_t *c = p.px + (py * p.w + px) * 4;
            int hi = c[0] > c[1] ? (c[0] > c[2] ? c[0] : c[2]) : (c[1] > c[2] ? c[1] : c[2]);
            int lo = c[0] < c[1] ? (c[0] < c[2] ? c[0] : c[2]) : (c[1] < c[2] ? c[1] : c[2]);
            if (hi - lo > 60) coloured++;
        }
    }
    // Each bound slot shows its colour across its tile's middle (16x16 pt, 1024 px); the cleared one nothing.
    size_t ext_r = loaded ? tinted(&p, 172, 188, 16, 16, 0) : 0;
    size_t ext_g = loaded ? tinted(&p, 208, 188, 16, 16, 1) : 0;
    size_t ext_b = loaded ? tinted(&p, 244, 188, 16, 16, 2) : 0;
    size_t ext_y = loaded ? tinted(&p, 280, 188, 16, 16, 3) : 0;
    size_t ext_gone = loaded ? lit(&p, 308, 180, 32, 32) : 1;
    bool slots_ok = ext_ok && ext_r > 1000 && ext_g > 1000 && ext_b > 1000 && ext_y > 1000 && ext_gone == 0;
    // The bare stripes keep their full contrast; under the frost they blur nearly flat.
    int sharp = loaded ? spread(&p, 40, 304, 376) : 0;
    int soft = loaded ? spread(&p, 40, 396, 452) : 255;
    bool frost_ok = sharp > 180 && soft < 100;
    size_t rim = loaded ? lit(&p, 60, 99.5f, 220, 2) : 0;

    // Verify BGRA8 icon atlas runs: cyan SF Symbol (180,64), colored folder icon (220,64), and warm
    // full-color AppleColorEmoji (260,64).
    size_t sym_px = 0, file_px = 0, emoji_px = 0;
    if (loaded) {
        for (size_t py = 128; py < 184 && py < p.h; py++) {
            for (size_t px = 360; px < 416 && px < p.w; px++) {
                const uint8_t *c = p.px + (py * p.w + px) * 4;
                if (c[2] > 140 && c[1] > 110 && c[0] < 90) sym_px++;
            }
            for (size_t px = 440; px < 496 && px < p.w; px++) {
                const uint8_t *c = p.px + (py * p.w + px) * 4;
                int hi = c[0] > c[1] ? (c[0] > c[2] ? c[0] : c[2]) : (c[1] > c[2] ? c[1] : c[2]);
                int lo = c[0] < c[1] ? (c[0] < c[2] ? c[0] : c[2]) : (c[1] < c[2] ? c[1] : c[2]);
                if (hi > 80 && hi - lo > 35) file_px++;
            }
            for (size_t px = 520; px < 576 && px < p.w; px++) {
                const uint8_t *c = p.px + (py * p.w + px) * 4;
                if (c[0] > 150 && c[0] > c[2] + 50) emoji_px++;
            }
        }
    }
    size_t tri_px = loaded ? lit(&p, 358, 102, 24, 38) : 0;
    size_t glow_px = loaded ? lit(&p, 404, 110, 28, 28) : 0;
    bool icons_ok = sym_px > 120 && file_px > 120 && emoji_px > 120 && evicted_prewarm >= 1 && evicted_miss == 0 && tri_px > 100 && glow_px > 100;
    free(p.px);
    bool ok = hooks_ok && shift_ok && fam_ok == 1 && file_ok == 1 && miss_ok == 0 && image == 1 && again == 1 && spare == 2 && freed == 1
        && short_ok == 0 && full == 0 && keys == 6 && hk_ok && hotkeys == 1 && ticks > 100 && frames > 100 && loaded
        && pic > 30000 && coloured > 30000 && words > 500 && chalk > 200 && lines > 500
        && glass_ok && slots_ok && frost_ok && rim > 200 && chrome_ok && icons_ok &&
        metrics_ok && exact_size_ok && colon_ok && text_cache_ok && label_cache_ok;
    printf("text_phase1: font_metrics=%s exact_size=%s tabular_colon=%s wrap_cache=%s raster_scratch=%s label_cache=%s\n",
           metrics_ok ? "ok" : "FAILED", exact_size_ok ? "ok" : "FAILED", colon_ok ? "ok" : "FAILED",
           text_cache_ok ? "ok" : "FAILED", text_cache_ok ? "ok" : "FAILED", label_cache_ok ? "ok" : "FAILED");
    printf("smoke_mac: family=%llu file=%llu missing=%llu image=%llu replace=%llu spare=%llu freed=%llu short=%llu fullscreen=%llu hotkey_lifecycle=%s hotkeys=%u keys=%u ticks=%u frames=%u png=%zux%zu image_px=%zu coloured=%zu title_px=%zu chalk_px=%zu stroke_px=%zu glass_knobs=%s ext_slots=%s ext_px=%zu/%zu/%zu/%zu cleared_px=%zu frost=%s stripes=%d frosted=%d glass_rim_px=%zu chrome=%s icons=%s icon_px=%zu/%zu/%zu hooks=%s text_shift=%s evicted=%llu -> %s\n",
           fam_ok, file_ok, miss_ok, image, again, spare, freed, short_ok, full, hk_ok ? "ok" : "FAILED", hotkeys, keys, ticks, frames, p.w, p.h, pic, coloured, words, chalk, lines,
           glass_ok ? "ok" : "FAILED", slots_ok ? "ok" : "FAILED", ext_r, ext_g, ext_b, ext_y, ext_gone, frost_ok ? "ok" : "FAILED", sharp, soft, rim,
           chrome_ok ? "ok" : "FAILED", icons_ok ? "ok" : "FAILED", sym_px, file_px, emoji_px, hooks_ok ? "ok" : "FAILED", shift_ok ? "ok" : "FAILED", evicted_prewarm, ok ? "ok" : "FAILED");
    return ok ? 0 : 1;
}
