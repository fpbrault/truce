/**
 * AU v2 Cocoa UI view factory.
 *
 * Defines the `AUCocoaUIBase` class the host instantiates after
 * reading our `kAudioUnitProperty_CocoaUI`. The class is compiled
 * into every truce plugin dylib so it appears in `__objc_classlist`,
 * which `[NSBundle classNamed:]`-based hosts (REAPER) require.
 *
 * The class name MUST be unique per plugin. AppKit/AudioUnit hosts
 * load every installed `.component` into one process; if two plugins
 * publish a class with the same name, `libobjc` keeps the first one
 * and `[NSBundle classNamed:name]` on the loser's bundle returns nil
 * - the host then thinks the plugin has no GUI. Uniqueness comes
 * from the `TRUCE_AU_PLUGIN_ID` env var that `cargo-truce` sets at
 * build time; the build.rs sanitises and passes it as a `-D` define.
 * Without that env (plain `cargo build` for unit tests), the class
 * falls back to a default name - fine for isolated tests, not for
 * multi-plugin hosting.
 */

@import AppKit;
@import AudioToolbox;
#import <AudioUnit/AUCocoaUIView.h>

#include "au_shim_types.h"

// Liveness registry in au_v2_shim.c (same dylib).
extern uint64_t truce_au_v2_ctx_token(void *ctx);
extern int truce_au_v2_ctx_alive(void *ctx, uint64_t token);

// Private properties exposed by `au_v2_shim.c`:
//   64000: AuPlugin context pointer (rustCtx)
//   64001: pointer to the AU's AuCallbacks table (g_callbacks of the
//          dylib that owns this AudioUnit). Reading both via the AU
//          dispatch table keeps the methods plugin-agnostic - per-
//          dylib globals reached are always the right ones.
#define kTrucePrivateProperty_RustContext  64000
#define kTrucePrivateProperty_AuCallbacks  64001

#ifndef TRUCE_AU_VIEW_FACTORY_NAME
// Default name when `TRUCE_AU_PLUGIN_ID` is unset - keeps `cargo build`
// of the workspace cdylibs working for unit tests.
#define TRUCE_AU_VIEW_FACTORY_NAME TruceAUCocoaViewProxy
#endif
#ifndef TRUCE_AU_FIXED_CONTAINER_NAME
#define TRUCE_AU_FIXED_CONTAINER_NAME TruceAuFixedContainer
#endif
#ifndef TRUCE_AU_RESIZE_HANDLE_NAME
#define TRUCE_AU_RESIZE_HANDLE_NAME TruceAuResizeHandle
#endif

static const CGFloat kTruceResizeHandleSize = 18.0;
static const CGFloat kTruceResizeHandleInset = 3.0;

@class TRUCE_AU_FIXED_CONTAINER_NAME;

@interface TRUCE_AU_RESIZE_HANDLE_NAME : NSView
@property(nonatomic, weak) TRUCE_AU_FIXED_CONTAINER_NAME *container;
@property(nonatomic, assign) NSPoint dragStartPoint;
@property(nonatomic, assign) NSSize dragStartSize;
@end

/// Container the host parents the editor into. AU v2 has no
/// standardised host-driven resize protocol, so resizable editors use an
/// AppKit corner handle that changes this NSView's frame. Hosts observe
/// the frame change through normal Cocoa layout notifications.
@interface TRUCE_AU_FIXED_CONTAINER_NAME : NSView
@property(nonatomic, assign) void *rustCtx;
/// Registration token of `rustCtx` (see `truce_au_v2_ctx_token`).
@property(nonatomic, assign) uint64_t ctxToken;
@property(nonatomic, assign) const AuCallbacks *callbacks;
@property(nonatomic, strong) NSTimer *idleTimer;
/// Whether `gui_open` has run: the editor opens the first time the view
/// is in a window (see `viewDidMoveToWindow`).
@property(nonatomic, assign) BOOL editorOpened;
@property(nonatomic, strong) TRUCE_AU_RESIZE_HANDLE_NAME *resizeHandle;
- (void)syncResizeHandleVisibility;
- (void)bringResizeHandleToFront;
- (void)resizeFromHandleWithDelta:(NSSize)delta;
@end

@implementation TRUCE_AU_RESIZE_HANDLE_NAME

- (BOOL)isFlipped {
    return YES;
}

- (void)drawRect:(NSRect)dirtyRect {
    [super drawRect:dirtyRect];

    [[NSColor colorWithCalibratedWhite:0.72 alpha:0.75] setStroke];
    NSBezierPath *path = [NSBezierPath bezierPath];
    [path setLineWidth:1.0];

    CGFloat maxX = NSMaxX(self.bounds) - kTruceResizeHandleInset;
    CGFloat maxY = NSMaxY(self.bounds) - kTruceResizeHandleInset;
    for (NSInteger i = 0; i < 3; i++) {
        CGFloat offset = 5.0 + (CGFloat)i * 5.0;
        [path moveToPoint:NSMakePoint(maxX - offset, maxY)];
        [path lineToPoint:NSMakePoint(maxX, maxY - offset)];
    }
    [path stroke];
}

- (void)resetCursorRects {
    [self addCursorRect:self.bounds cursor:[NSCursor arrowCursor]];
}

- (void)mouseDown:(NSEvent *)event {
    self.dragStartPoint = [self.window convertPointToScreen:event.locationInWindow];
    self.dragStartSize = self.container.frame.size;
}

- (void)mouseDragged:(NSEvent *)event {
    NSPoint currentPoint = [self.window convertPointToScreen:event.locationInWindow];
    NSSize delta = NSMakeSize(
        currentPoint.x - self.dragStartPoint.x,
        self.dragStartPoint.y - currentPoint.y);
    [self.container resizeFromHandleWithDelta:delta];
}

@end

@implementation TRUCE_AU_FIXED_CONTAINER_NAME
// Whether `rustCtx` is still the live instance this view was made for.
// `au_v2_close` frees the instance without telling the view, and a host
// may dispose the AU before removing (or while still showing) its view;
// the view outlives it, so every call into Rust checks first. Once dead,
// drop the pointer and stop the idle timer for good.
- (BOOL)ctxLive {
    if (self.rustCtx == NULL || self.callbacks == NULL) return NO;
    if (truce_au_v2_ctx_alive(self.rustCtx, self.ctxToken)) return YES;
    self.rustCtx = NULL;
    [self.idleTimer invalidate];
    self.idleTimer = nil;
    return NO;
}


- (instancetype)initWithFrame:(NSRect)frameRect {
    self = [super initWithFrame:frameRect];
    if (self) {
        self.autoresizesSubviews = YES;
        _resizeHandle = [[TRUCE_AU_RESIZE_HANDLE_NAME alloc]
            initWithFrame:NSMakeRect(NSWidth(frameRect) - kTruceResizeHandleSize,
                          0,
                          kTruceResizeHandleSize,
                          kTruceResizeHandleSize)];
        _resizeHandle.container = self;
        _resizeHandle.autoresizingMask = NSViewMinXMargin | NSViewMaxYMargin;
        _resizeHandle.hidden = YES;
        [self addSubview:_resizeHandle];
    }
    return self;
}

- (BOOL)isResizable {
    return [self ctxLive] &&
        self.callbacks->gui_can_resize(self.rustCtx) != 0;
}

- (NSSize)currentEditorSize {
    uint32_t w = 0, h = 0;
    if ([self ctxLive]) {
        self.callbacks->gui_get_size(self.rustCtx, &w, &h);
    }
    if (w > 0 && h > 0) {
        return NSMakeSize((CGFloat)w, (CGFloat)h);
    }
    return self.frame.size;
}

- (void)syncResizeHandleVisibility {
    self.resizeHandle.hidden = ![self isResizable];
    [self bringResizeHandleToFront];
}

- (void)bringResizeHandleToFront {
    if (self.resizeHandle.superview == self && !self.resizeHandle.hidden) {
        [self addSubview:self.resizeHandle positioned:NSWindowAbove relativeTo:nil];
        [self.resizeHandle setNeedsDisplay:YES];
    }
}

- (NSSize)applyEditorSize:(NSSize)requestedSize {
    if (![self ctxLive]) {
        return requestedSize;
    }

    if (![self isResizable]) {
        return [self currentEditorSize];
    }

    uint32_t requestedW = (uint32_t)MAX(1.0, requestedSize.width);
    uint32_t requestedH = (uint32_t)MAX(1.0, requestedSize.height);
    self.callbacks->gui_set_size(self.rustCtx, requestedW, requestedH);
    return [self currentEditorSize];
}

- (void)setFrameSize:(NSSize)newSize {
    NSSize acceptedSize = [self applyEditorSize:newSize];
    [super setFrameSize:acceptedSize];
    [self syncResizeHandleVisibility];
}

- (void)resizeFromHandleWithDelta:(NSSize)delta {
    NSSize requestedSize = NSMakeSize(
        self.resizeHandle.dragStartSize.width + delta.width,
        self.resizeHandle.dragStartSize.height + delta.height);
    NSSize acceptedSize = [self applyEditorSize:requestedSize];

    NSRect frame = self.frame;
    frame.origin.y -= acceptedSize.height - frame.size.height;
    frame.size = acceptedSize;
    [super setFrame:frame];
    [self syncResizeHandleVisibility];
    [self bringResizeHandleToFront];
}

// Drive `Editor::idle` ~60fps on the UI thread while the view is on screen
// (started when it gains a window, stopped when it loses one). Common
// run-loop modes so the tick survives menu / resize tracking. The block
// holds a weak ref, so the timer never keeps the view alive; the view
// owns the timer and invalidates it on removal / dealloc.
- (void)viewDidMoveToWindow {
    [super viewDidMoveToWindow];
    if (self.window) {
        // Open the editor the first time the view is in a window, not
        // when the host asks for the view: hosts add it to their window
        // only after `uiViewForAudioUnit` returns, and an editor that
        // builds native children needing the window (a WKWebView reads
        // its backing scale from it) can't do that in a windowless view.
        if (!self.editorOpened && [self ctxLive]) {
            self.editorOpened = YES;
            self.callbacks->gui_open(self.rustCtx, (__bridge void *)self);
            [self syncResizeHandleVisibility];
        }
        // `gui_idle` is a v6 (append-only) callback; guard the pointer in
        // case a host ever pairs this view with an older core build. An
        // editor whose `idle` no-ops (v8 `gui_wants_idle` == 0: baseview
        // repaints it) gets no 60 Hz timer at all.
        BOOL wantsIdle = YES;
        uint32_t abi = self.callbacks->abi_version;
        if ((abi & TRUCE_AU_ABI_MAGIC_MASK) == TRUCE_AU_ABI_MAGIC && (abi & 0xFFu) >= 8u &&
            self.callbacks->gui_wants_idle && [self ctxLive]) {
            wantsIdle = self.callbacks->gui_wants_idle(self.rustCtx) != 0;
        }
        if (!self.idleTimer && wantsIdle && [self ctxLive] && self.callbacks->gui_idle) {
            __weak TRUCE_AU_FIXED_CONTAINER_NAME *weakSelf = self;
            NSTimer *t = [NSTimer timerWithTimeInterval:1.0 / 60.0
                                                repeats:YES
                                                  block:^(NSTimer *timer) {
                                                    TRUCE_AU_FIXED_CONTAINER_NAME *s = weakSelf;
                                                    if (!s) {
                                                        [timer invalidate];
                                                        return;
                                                    }
                                                    if ([s ctxLive] &&
                                                        s.callbacks->gui_idle) {
                                                        s.callbacks->gui_idle(s.rustCtx);
                                                    }
                                                  }];
            [[NSRunLoop mainRunLoop] addTimer:t forMode:NSRunLoopCommonModes];
            self.idleTimer = t;
        }
    } else {
        [self.idleTimer invalidate];
        self.idleTimer = nil;
    }
}

- (void)dealloc {
    [self.idleTimer invalidate];
}
@end

@interface TRUCE_AU_VIEW_FACTORY_NAME : NSObject <AUCocoaUIBase>
@end

@implementation TRUCE_AU_VIEW_FACTORY_NAME

- (unsigned)interfaceVersion {
    return 0;
}

- (NSView *)uiViewForAudioUnit:(AudioUnit)au withSize:(NSSize)preferredSize {
    void *ctx = NULL;
    UInt32 ctxSize = sizeof(ctx);
    if (AudioUnitGetProperty(au, kTrucePrivateProperty_RustContext,
            kAudioUnitScope_Global, 0, &ctx, &ctxSize) != noErr || !ctx) {
        return nil;
    }

    const AuCallbacks *cb = NULL;
    UInt32 cbSize = sizeof(cb);
    if (AudioUnitGetProperty(au, kTrucePrivateProperty_AuCallbacks,
            kAudioUnitScope_Global, 0, &cb, &cbSize) != noErr || !cb) {
        return nil;
    }

    if (!cb->gui_has_editor(ctx)) return nil;

    uint32_t w = 0, h = 0;
    cb->gui_get_size(ctx, &w, &h);
    if (w == 0 || h == 0) return nil;
    (void)preferredSize;

    NSRect frame = NSMakeRect(0, 0, w, h);
    TRUCE_AU_FIXED_CONTAINER_NAME *container =
        [[TRUCE_AU_FIXED_CONTAINER_NAME alloc] initWithFrame:frame];
    container.rustCtx = ctx;
    container.ctxToken = truce_au_v2_ctx_token(ctx);
    container.callbacks = cb;
    [container syncResizeHandleVisibility];
    // `gui_open` runs once the host puts the view in a window
    // (`viewDidMoveToWindow`).
    return container;
}

@end

// Stringify the class name for the v2 shim's `kAudioUnitProperty_CocoaUI`
// response. Two-step macro so the argument is expanded before stringification.
#define _TRUCE_STRINGIFY(x) #x
#define TRUCE_STRINGIFY(x) _TRUCE_STRINGIFY(x)

const char *truce_au_view_factory_class_name(void) {
    return TRUCE_STRINGIFY(TRUCE_AU_VIEW_FACTORY_NAME);
}
