/*
 * Metaco - Native macOS window support with Metal acceleration
 */

#import <Cocoa/Cocoa.h>
#import <Metal/Metal.h>
#import <QuartzCore/CAMetalLayer.h>
#import <ruby.h>
#import <ruby/thread.h>
#include <limits.h>
#include <math.h>
#include <pthread.h>
#include <stdint.h>
#include <unistd.h>

static void native_error(NSError **error, NSString *message) {
    if (error) *error = [NSError errorWithDomain:@"Metaco" code:1
                                      userInfo:@{NSLocalizedDescriptionKey: message}];
}

@interface MetacoMetalView : NSView
@property (nonatomic, strong) CAMetalLayer *metalLayer;
@property (nonatomic, strong) id<MTLDevice> device;
@property (nonatomic, strong) id<MTLCommandQueue> commandQueue;
@property (nonatomic, strong) id<MTLTexture> texture;
@property (nonatomic, strong) id<MTLRenderPipelineState> renderPipeline;
@property (nonatomic, assign) int texWidth;
@property (nonatomic, assign) int texHeight;
@property (nonatomic, strong) id<MTLComputePipelineState> computePipeline;
@property (nonatomic, strong) NSMutableDictionary<NSString *, id<MTLComputePipelineState>> *compiledPipelines;
@property (nonatomic, strong) id<MTLBuffer> uniformBuffer;
@property (nonatomic, strong) id<MTLTexture> outputTexture;
@property (nonatomic, strong) NSMutableDictionary<NSNumber *, id<MTLTexture>> *computeTextures;
@property (nonatomic, strong) id<MTLCommandBuffer> lastCommandBuffer;
@property (nonatomic, readonly) BOOL hasComputeShader;
- (BOOL)resizeToWidth:(int)width height:(int)height error:(NSError **)error;
- (void)waitForLastCommand;
- (void)releaseResources;
@end

@implementation MetacoMetalView

- (BOOL)hasComputeShader { return self.computePipeline != nil; }

- (id<MTLTexture>)newTextureWithWidth:(int)width height:(int)height
                                usage:(MTLTextureUsage)usage storageMode:(MTLStorageMode)storageMode {
    MTLTextureDescriptor *desc = [MTLTextureDescriptor
        texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm
                                     width:width height:height mipmapped:NO];
    desc.usage = usage;
    desc.storageMode = storageMode;
    if (@available(macOS 10.15, *)) {
        if (storageMode == MTLStorageModeManaged && self.device.hasUnifiedMemory) {
            desc.storageMode = MTLStorageModeShared;
        }
    }
    return [self.device newTextureWithDescriptor:desc];
}

- (instancetype)initWithFrame:(NSRect)frame device:(id<MTLDevice>)device width:(int)w height:(int)h {
    self = [super initWithFrame:frame];
    if (self) {
        self.device = device;
        self.texWidth = w;
        self.texHeight = h;
        self.commandQueue = [device newCommandQueue];
        if (!self.commandQueue) return nil;
        self.computeTextures = [NSMutableDictionary dictionary];

        // A render pass preserves RGBA channel meaning when writing a BGRA drawable.
        NSString *source = @"#include <metal_stdlib>\n"
            "using namespace metal;\n"
            "vertex float4 metaco_vertex(uint i [[vertex_id]]) {\n"
            "  const float2 p[] = {float2(-1,-1), float2(3,-1), float2(-1,3)};\n"
            "  return float4(p[i], 0, 1);\n"
            "}\n"
            "fragment float4 metaco_fragment(float4 p [[position]],\n"
            "  texture2d<float> input [[texture(0)]]) { return input.read(uint2(p.xy)); }\n";
        id<MTLLibrary> library = [device newLibraryWithSource:source options:nil error:nil];
        if (!library) return nil;
        MTLRenderPipelineDescriptor *pipeline = [MTLRenderPipelineDescriptor new];
        pipeline.vertexFunction = [library newFunctionWithName:@"metaco_vertex"];
        pipeline.fragmentFunction = [library newFunctionWithName:@"metaco_fragment"];
        pipeline.colorAttachments[0].pixelFormat = MTLPixelFormatBGRA8Unorm;
        if (!pipeline.vertexFunction || !pipeline.fragmentFunction) return nil;
        self.renderPipeline = [device newRenderPipelineStateWithDescriptor:pipeline error:nil];
        if (!self.renderPipeline) return nil;

        MTLTextureDescriptor *desc = [MTLTextureDescriptor
            texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm width:w height:h mipmapped:NO];
        desc.usage = MTLTextureUsageShaderRead;
        desc.storageMode = MTLStorageModeManaged;
        if (@available(macOS 10.15, *)) {
            if (device.hasUnifiedMemory) desc.storageMode = MTLStorageModeShared;
        }
        self.texture = [device newTextureWithDescriptor:desc];
        if (!self.texture) return nil;

        self.wantsLayer = YES;
        self.metalLayer = [CAMetalLayer layer];
        if (!self.metalLayer) return nil;
        self.metalLayer.device = device;
        self.metalLayer.pixelFormat = MTLPixelFormatBGRA8Unorm;
        self.metalLayer.framebufferOnly = YES;
        self.metalLayer.displaySyncEnabled = NO;
        self.metalLayer.frame = frame;
        self.metalLayer.drawableSize = CGSizeMake(w, h);
        self.layer = self.metalLayer;
    }
    return self;
}

- (void)updatePixels:(const uint8_t *)data {
    [self.texture replaceRegion:MTLRegionMake2D(0, 0, self.texWidth, self.texHeight)
                    mipmapLevel:0 withBytes:data bytesPerRow:(size_t)self.texWidth * 4];
}

- (BOOL)renderTexture:(id<MTLTexture>)source toTexture:(id<MTLTexture>)target
       commandBuffer:(id<MTLCommandBuffer>)commandBuffer error:(NSError **)error {
    MTLRenderPassDescriptor *pass = [MTLRenderPassDescriptor renderPassDescriptor];
    pass.colorAttachments[0].texture = target;
    pass.colorAttachments[0].loadAction = MTLLoadActionDontCare;
    pass.colorAttachments[0].storeAction = MTLStoreActionStore;
    id<MTLRenderCommandEncoder> encoder = [commandBuffer renderCommandEncoderWithDescriptor:pass];
    if (!encoder) {
        native_error(error, @"Failed to create render encoder");
        return NO;
    }
    [encoder setRenderPipelineState:self.renderPipeline];
    [encoder setFragmentTexture:source atIndex:0];
    [encoder drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
    [encoder endEncoding];
    return YES;
}

- (id<MTLCommandBuffer>)presentTexture:(id<MTLTexture>)texture drawable:(id<CAMetalDrawable>)drawable
                                 error:(NSError **)error {
    id<MTLCommandBuffer> commandBuffer = [self.commandQueue commandBuffer];
    if (!commandBuffer) {
        native_error(error, @"Failed to create render command buffer");
        return nil;
    }
    if (![self renderTexture:texture toTexture:drawable.texture commandBuffer:commandBuffer error:error]) return nil;
    [commandBuffer presentDrawable:drawable];
    return commandBuffer;
}

- (id<MTLComputePipelineState>)pipelineForSource:(NSString *)mslSource error:(NSError **)error {
    id<MTLComputePipelineState> compiled = self.compiledPipelines[mslSource];
    if (compiled) return compiled;

    id<MTLLibrary> library = [self.device newLibraryWithSource:mslSource options:nil error:error];
    if (!library) return nil;
    id<MTLFunction> function = [library newFunctionWithName:@"compute_shader"];
    if (!function) {
        native_error(error, @"compute_shader function not found");
        return nil;
    }
    compiled = [self.device newComputePipelineStateWithFunction:function error:error];
    if (!compiled) return nil;

    // A program that edits its shader compiles many sources, and draws with few of them.
    if (!self.compiledPipelines || self.compiledPipelines.count >= 32) self.compiledPipelines = [NSMutableDictionary dictionary];
    self.compiledPipelines[mslSource] = compiled;
    return compiled;
}

- (BOOL)compileComputeShader:(NSString *)mslSource error:(NSError **)error {
    id<MTLComputePipelineState> pipeline = [self pipelineForSource:mslSource error:error];
    if (!pipeline) return NO;
    if (self.hasComputeShader) {
        self.computePipeline = pipeline;
        return YES;
    }

    id<MTLTexture> output = [self newTextureWithWidth:self.texWidth height:self.texHeight
                                                usage:MTLTextureUsageShaderWrite | MTLTextureUsageShaderRead
                                          storageMode:MTLStorageModePrivate];
    id<MTLBuffer> uniforms = [self.device newBufferWithLength:256 options:MTLResourceStorageModeShared];
    if (!output || !uniforms || !uniforms.contents) {
        native_error(error, @"Failed to allocate compute resources");
        return NO;
    }

    // Publish the new state only after every resource has been created.
    self.computePipeline = pipeline;
    self.outputTexture = output;
    self.uniformBuffer = uniforms;
    return YES;
}

- (BOOL)resizeToWidth:(int)width height:(int)height error:(NSError **)error {
    if (width == self.texWidth && height == self.texHeight) return YES;

    id<MTLTexture> input = [self newTextureWithWidth:width height:height
                                                usage:MTLTextureUsageShaderRead
                                          storageMode:MTLStorageModeManaged];
    id<MTLTexture> output = nil;
    if (self.hasComputeShader) {
        output = [self newTextureWithWidth:width height:height
                                     usage:MTLTextureUsageShaderWrite | MTLTextureUsageShaderRead
                               storageMode:MTLStorageModePrivate];
    }
    if (!input || (self.hasComputeShader && !output)) {
        native_error(error, @"Failed to resize Metal textures");
        return NO;
    }

    self.texture = input;
    self.outputTexture = output;
    self.texWidth = width;
    self.texHeight = height;
    self.metalLayer.drawableSize = CGSizeMake(width, height);
    return YES;
}

- (void)releaseResources {
    [self waitForLastCommand];
    self.metalLayer.delegate = nil;
    [self.metalLayer removeFromSuperlayer];
    self.layer = nil;
    self.metalLayer = nil;
    self.computeTextures = nil;
    self.outputTexture = nil;
    self.uniformBuffer = nil;
    self.computePipeline = nil;
    self.compiledPipelines = nil;
    self.renderPipeline = nil;
    self.texture = nil;
    self.commandQueue = nil;
    self.device = nil;
}

- (void)waitForLastCommand {
    [self.lastCommandBuffer waitUntilCompleted];
    self.lastCommandBuffer = nil;
}

- (id<MTLCommandBuffer>)dispatchComputeWithUniforms:(const void *)data length:(NSUInteger)length
                                            error:(NSError **)error {
    if (!self.hasComputeShader || length > 256) {
        native_error(error, @"Invalid compute state or uniform size");
        return nil;
    }
    memset(self.uniformBuffer.contents, 0, 256);
    memcpy(self.uniformBuffer.contents, data, length);
    id<MTLCommandBuffer> commandBuffer = [self.commandQueue commandBuffer];
    id<MTLComputeCommandEncoder> encoder = [commandBuffer computeCommandEncoder];
    if (!commandBuffer || !encoder) {
        native_error(error, @"Failed to create compute command buffer or encoder");
        return nil;
    }
    [encoder setComputePipelineState:self.computePipeline];
    [encoder setTexture:self.outputTexture atIndex:0];
    for (NSNumber *index in self.computeTextures) {
        [encoder setTexture:self.computeTextures[index] atIndex:1 + index.unsignedIntegerValue];
    }
    [encoder setBuffer:self.uniformBuffer offset:0 atIndex:0];

    NSUInteger limit = MIN(self.computePipeline.maxTotalThreadsPerThreadgroup,
                           self.device.maxThreadsPerThreadgroup.width);
    if (!limit) {
        [encoder endEncoding];
        native_error(error, @"Compute pipeline has no supported threadgroup size");
        return nil;
    }
    NSUInteger width = MAX((NSUInteger)1, MIN(self.computePipeline.threadExecutionWidth, limit));
    // Use complete rows that divide the image, so even older GPUs dispatch no extra pixels.
    while ((NSUInteger)self.texWidth % width != 0) width--;
    [encoder dispatchThreadgroups:MTLSizeMake(self.texWidth / width, self.texHeight, 1)
           threadsPerThreadgroup:MTLSizeMake(width, 1, 1)];
    [encoder endEncoding];
    return commandBuffer;
}

@end

static NSArray<NSString *> *event_modifiers(NSEvent *event) {
    NSEventModifierFlags flags = event.modifierFlags;
    NSMutableArray<NSString *> *result = [NSMutableArray array];
    if (flags & NSEventModifierFlagShift) [result addObject:@"shift"];
    if (flags & NSEventModifierFlagControl) [result addObject:@"control"];
    if (flags & NSEventModifierFlagOption) [result addObject:@"option"];
    if (flags & NSEventModifierFlagCommand) [result addObject:@"command"];
    return result;
}

static NSCursor *blank_cursor(void) {
    static NSCursor *cursor;
    if (!cursor) {
        NSBitmapImageRep *pixels = [[NSBitmapImageRep alloc]
            initWithBitmapDataPlanes:NULL pixelsWide:16 pixelsHigh:16 bitsPerSample:8 samplesPerPixel:4
                            hasAlpha:YES isPlanar:NO colorSpaceName:NSDeviceRGBColorSpace
                         bytesPerRow:16 * 4 bitsPerPixel:32];
        memset(pixels.bitmapData, 0, 16 * 16 * 4);
        NSImage *image = [[NSImage alloc] initWithSize:NSMakeSize(16, 16)];
        [image addRepresentation:pixels];
        cursor = [[NSCursor alloc] initWithImage:image hotSpot:NSZeroPoint];
    }
    return cursor;
}

static void end_event_wait(void) {
    @autoreleasepool {
        [NSApp postEvent:[NSEvent otherEventWithType:NSEventTypeApplicationDefined
                                            location:NSZeroPoint
                                       modifierFlags:0
                                           timestamp:0
                                        windowNumber:0
                                             context:nil
                                             subtype:0
                                               data1:0
                                               data2:0]
                 atStart:YES];
    }
}

@interface MetacoWindow : NSWindow <NSWindowDelegate>
@property (nonatomic, assign) BOOL shouldClose;
@property (nonatomic, strong) NSMutableArray *pendingEvents;
@property (nonatomic, strong) MetacoMetalView *metalView;
@property (nonatomic, assign) BOOL useMetal;
@property (nonatomic, assign) BOOL highDPI;
@property (nonatomic, assign) int initialWidth;
@property (nonatomic, assign) int initialHeight;
@property (nonatomic, assign) BOOL initializing;
@property (nonatomic, assign) BOOL hasResized;
@property (nonatomic, assign) BOOL cursorHidden;
@property (nonatomic, assign) BOOL mouseCaptured;
@property (nonatomic, assign) BOOL pointerLocked; // Only a captured window with focus locks the pointer.
@property (nonatomic, assign) BOOL skipsMovement;
@property (nonatomic, strong) NSTrackingArea *hiddenCursorArea;
@property (nonatomic, assign) BOOL borderlessFullscreen;
@property (nonatomic, assign) BOOL nativeFullscreen; // Entered with the green title bar button.
@property (nonatomic, assign) BOOL changingFullscreen;
@property (nonatomic, assign) NSRect windowedFrame;
@property (nonatomic, assign) NSWindowStyleMask windowedStyle;
// Fallback for non-Metal
@property (nonatomic, strong) NSBitmapImageRep *bitmapRep;
@property (nonatomic, strong) NSImageView *imageView;
@end

@implementation MetacoWindow

- (instancetype)initWithWidth:(int)width height:(int)height title:(NSString *)title
                     resizable:(BOOL)resizable highDPI:(BOOL)highDPI visible:(BOOL)visible {
    NSRect frame = NSMakeRect(100, 100, width, height);
    NSUInteger style = NSWindowStyleMaskTitled | NSWindowStyleMaskClosable | NSWindowStyleMaskMiniaturizable;
    if (resizable) style |= NSWindowStyleMaskResizable;
    self = [super initWithContentRect:frame
                            styleMask:style
                              backing:NSBackingStoreBuffered
                                defer:NO];
    if (self) {
        self.releasedWhenClosed = NO; // ARC owns the window, so close must not release it too.
        self.shouldClose = NO;
        self.pendingEvents = [NSMutableArray array];
        self.highDPI = highDPI;
        self.initialWidth = width;
        self.initialHeight = height;
        self.initializing = YES;
        self.hasResized = NO;
        [self setTitle:title];
        [self setDelegate:self];

        // Try to use Metal
        id<MTLDevice> device = MTLCreateSystemDefaultDevice();
        if (device) {
            self.metalView = [[MetacoMetalView alloc] initWithFrame:NSMakeRect(0, 0, width, height)
                                                           device:device
                                                            width:width
                                                           height:height];
        }
        self.useMetal = self.metalView != nil;
        if (self.useMetal) {
            [self setContentView:self.metalView];
            self.metalView.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
        } else {
            // Device or rendering resource creation failed: use the bitmap path.
            self.bitmapRep = [[NSBitmapImageRep alloc]
                initWithBitmapDataPlanes:NULL
                              pixelsWide:width
                              pixelsHigh:height
                           bitsPerSample:8
                         samplesPerPixel:4
                                hasAlpha:YES
                                isPlanar:NO
                          colorSpaceName:NSDeviceRGBColorSpace
                            bitmapFormat:NSBitmapFormatAlphaNonpremultiplied
                             bytesPerRow:(size_t)width * 4
                            bitsPerPixel:32];

            if (!self.bitmapRep || !self.bitmapRep.bitmapData) {
                [self close];
                return nil;
            }
            NSImage *image = [[NSImage alloc] initWithSize:NSMakeSize(width, height)];
            [image addRepresentation:self.bitmapRep];

            self.imageView = [[NSImageView alloc] initWithFrame:NSMakeRect(0, 0, width, height)];
            if (!image || !self.imageView) {
                [self close];
                return nil;
            }
            [self.imageView setImage:image];
            [self.imageView setImageScaling:NSImageScaleAxesIndependently];
            self.imageView.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
            [self setContentView:self.imageView];
        }

        [self setContentSize:NSMakeSize(width, height)];
        [self setAcceptsMouseMovedEvents:YES];
        [self.imageView unregisterDraggedTypes]; // It would take pictures away from the window.
        [self registerForDraggedTypes:@[NSPasteboardTypeFileURL]];
        self.initializing = NO;
        if (visible) [self makeKeyAndOrderFront:nil];
    }
    return self;
}

- (BOOL)windowShouldClose:(id)sender {
    self.shouldClose = YES;
    return NO;
}

- (void)windowDidBecomeKey:(NSNotification *)notification {
    [self updateFullscreenLevel];
    [self lockPointer:self.mouseCaptured];
    [self updateCursor];
    [self.pendingEvents addObject:@{@"type": @"focus"}];
}

- (void)windowDidResignKey:(NSNotification *)notification {
    [self updateFullscreenLevel];
    [self lockPointer:NO];
    [self.pendingEvents addObject:@{@"type": @"blur"}];
}

- (void)setCursorHidden:(BOOL)hidden {
    _cursorHidden = hidden;
    [self updateCursorArea];
}

- (void)setMouseCaptured:(BOOL)captured {
    _mouseCaptured = captured;
    [self lockPointer:captured && self.isKeyWindow];
    [self updateCursorArea];
}

// macOS reports the movement of the mouse without a limit while the pointer stays in place.
- (void)lockPointer:(BOOL)locked {
    if (locked == self.pointerLocked) return;
    self.pointerLocked = locked;
    [self keepPointerInside];
    CGAssociateMouseAndMouseCursorPosition(!locked);
}

// Clicks go to whatever is below the pointer, so a locked one has to be over the window.
- (void)keepPointerInside {
    if (!self.pointerLocked ||
        NSPointInRect(self.mouseLocationOutsideOfEventStream, self.contentView.frame)) return;
    NSRect content = [self convertRectToScreen:self.contentView.frame];
    // Core Graphics counts from the top of the primary screen.
    CGFloat top = NSMaxY(NSScreen.screens.firstObject.frame);
    CGWarpMouseCursorPosition(CGPointMake(NSMidX(content), top - NSMidY(content)));
    self.skipsMovement = YES;
}

- (void)updateCursorArea {
    BOOL hidden = self.cursorHidden || self.mouseCaptured;
    if (hidden == (self.hiddenCursorArea != nil)) return;
    if (hidden) {
        self.hiddenCursorArea = [[NSTrackingArea alloc]
            initWithRect:NSZeroRect
                 options:NSTrackingCursorUpdate | NSTrackingActiveInKeyWindow | NSTrackingInVisibleRect
                   owner:self
                userInfo:nil];
        [self.contentView addTrackingArea:self.hiddenCursorArea];
    } else {
        [self.contentView removeTrackingArea:self.hiddenCursorArea];
        self.hiddenCursorArea = nil;
        if (NSCursor.currentCursor == blank_cursor()) [[NSCursor arrowCursor] set];
    }
    [self updateCursor];
}

- (void)updateCursor {
    if (self.hiddenCursorArea && self.isKeyWindow &&
        (self.pointerLocked || NSPointInRect(self.mouseLocationOutsideOfEventStream, self.contentView.frame))) {
        [blank_cursor() set];
    }
}

- (void)cursorUpdate:(NSEvent *)event {
    if (self.hiddenCursorArea) [blank_cursor() set];
    else [super cursorUpdate:event];
}

- (BOOL)isFullscreen { return self.borderlessFullscreen || self.nativeFullscreen; }

- (void)windowWillEnterFullScreen:(NSNotification *)notification { self.nativeFullscreen = YES; }
- (void)windowDidFailToEnterFullScreen:(NSWindow *)window { self.nativeFullscreen = NO; }
- (void)windowDidExitFullScreen:(NSNotification *)notification {
    self.nativeFullscreen = NO;
    [self keepPointerInside];
}

// A raised window covers the menu bar and the Dock without changing them for the
// whole application. Without focus it must not cover the windows of other applications.
- (void)updateFullscreenLevel {
    NSInteger level = self.borderlessFullscreen && self.isKeyWindow ? NSMainMenuWindowLevel + 1 : NSNormalWindowLevel;
    if (self.level != level) self.level = level;
}

- (BOOL)setFullscreen:(BOOL)fullscreen {
    if (fullscreen == self.isFullscreen) return YES;
    if (self.nativeFullscreen) {
        [self toggleFullScreen:nil];
        return YES;
    }
    NSScreen *screen = self.screen ?: NSScreen.mainScreen;
    if (fullscreen && !screen) return NO;

    if (fullscreen) {
        self.windowedFrame = self.frame;
        self.windowedStyle = self.styleMask;
    }
    self.changingFullscreen = YES;
    self.borderlessFullscreen = fullscreen;
    self.styleMask = fullscreen ? NSWindowStyleMaskBorderless : self.windowedStyle;
    [self updateFullscreenLevel];
    [self setFrame:fullscreen ? screen.frame : self.windowedFrame display:YES];
    self.changingFullscreen = NO;
    [self windowDidResize:[NSNotification notificationWithName:NSWindowDidResizeNotification object:self]];
    [self keepPointerInside];
    [self updateCursor];
    return YES;
}

// Keeps the title bar in place. A window in full screen gets the size when it leaves it.
- (void)resizeContent:(NSSize)size {
    if (self.nativeFullscreen) return;
    NSRect frame = self.borderlessFullscreen ? self.windowedFrame : self.frame;
    NSRect resized = [NSWindow frameRectForContentRect:NSMakeRect(0, 0, size.width, size.height)
                                             styleMask:self.borderlessFullscreen ? self.windowedStyle : self.styleMask];
    resized.origin = NSMakePoint(NSMinX(frame), NSMaxY(frame) - NSHeight(resized));
    if (self.borderlessFullscreen) {
        self.windowedFrame = resized;
    } else {
        [self setFrame:resized display:YES];
        [self keepPointerInside];
    }
}

- (void)windowDidResize:(NSNotification *)notification {
    if (self.initializing || self.changingFullscreen) return;
    NSRect content = [self contentRectForFrameRect:self.frame];
    if (!self.hasResized && content.size.width <= 1.0 && content.size.height <= 1.0 &&
        (self.initialWidth > 1 || self.initialHeight > 1)) return;
    self.hasResized = YES;
    NSRect backing = [self convertRectToBacking:content];
    int width = MAX(1, (int)llround(content.size.width));
    int height = MAX(1, (int)llround(content.size.height));
    int framebufferWidth = self.highDPI ? MAX(1, (int)llround(backing.size.width)) : width;
    int framebufferHeight = self.highDPI ? MAX(1, (int)llround(backing.size.height)) : height;
    [self.pendingEvents addObject:@{
        @"type": @"resize",
        @"width": @(width),
        @"height": @(height),
        @"framebuffer_width": @(framebufferWidth),
        @"framebuffer_height": @(framebufferHeight)
    }];
}

- (void)windowDidChangeBackingProperties:(NSNotification *)notification {
    [self windowDidResize:notification];
}

- (void)keyDown:(NSEvent *)event {
    NSDictionary *eventDict = @{
        @"type": @"key_press",
        @"key": @([event keyCode]),
        @"char": [event characters] ?: @"",
        @"repeat": @(event.isARepeat),
        @"modifiers": event_modifiers(event)
    };
    [self.pendingEvents addObject:eventDict];

    // An application without a menu bar has no Quit item to handle Command-Q.
    if (event.modifierFlags & NSEventModifierFlagCommand &&
        [event.charactersIgnoringModifiers isEqualToString:@"q"]) {
        for (NSWindow *window in NSApp.windows) {
            if ([window isKindOfClass:[MetacoWindow class]]) ((MetacoWindow *)window).shouldClose = YES;
        }
    }
}

- (void)keyUp:(NSEvent *)event {
    NSDictionary *eventDict = @{
        @"type": @"key_release",
        @"key": @([event keyCode]),
        @"modifiers": event_modifiers(event)
    };
    [self.pendingEvents addObject:eventDict];
}

// Cocoa reports modifier keys only as a change of flags. The device-dependent
// bits tell the left key from the right one while both are held.
- (void)flagsChanged:(NSEvent *)event {
    NSEventModifierFlags mask;
    switch (event.keyCode) {
        case 54: mask = 0x10; break;      // right Command
        case 55: mask = 0x08; break;      // left Command
        case 56: mask = 0x02; break;      // left Shift
        case 57: mask = NSEventModifierFlagCapsLock; break;
        case 58: mask = 0x20; break;      // left Option
        case 59: mask = 0x01; break;      // left Control
        case 60: mask = 0x04; break;      // right Shift
        case 61: mask = 0x40; break;      // right Option
        case 62: mask = 0x2000; break;    // right Control
        default: return;
    }
    if (event.modifierFlags & mask) {
        [self.pendingEvents addObject:@{
            @"type": @"key_press", @"key": @(event.keyCode), @"char": @"",
            @"repeat": @NO, @"modifiers": event_modifiers(event)
        }];
    } else {
        [self.pendingEvents addObject:@{
            @"type": @"key_release", @"key": @(event.keyCode), @"modifiers": event_modifiers(event)
        }];
    }
}

- (void)mouseDown:(NSEvent *)event {
    NSPoint loc = [event locationInWindow];
    NSDictionary *eventDict = @{
        @"type": @"mouse_press",
        @"x": @(loc.x),
        @"y": @(loc.y),
        @"button": @([event buttonNumber]),
        @"modifiers": event_modifiers(event)
    };
    [self.pendingEvents addObject:eventDict];
}

- (void)mouseUp:(NSEvent *)event {
    NSPoint loc = [event locationInWindow];
    NSDictionary *eventDict = @{
        @"type": @"mouse_release",
        @"x": @(loc.x),
        @"y": @(loc.y),
        @"button": @([event buttonNumber]),
        @"modifiers": event_modifiers(event)
    };
    [self.pendingEvents addObject:eventDict];
}

- (void)mouseMoved:(NSEvent *)event {
    NSPoint loc = [event locationInWindow];
    // The first event after the pointer jumped to the window can include the jump.
    BOOL jumped = self.skipsMovement;
    self.skipsMovement = NO;
    NSDictionary *eventDict = @{
        @"type": @"mouse_move",
        @"x": @(loc.x),
        @"y": @(loc.y),
        @"dx": @(jumped ? 0.0 : event.deltaX),
        @"dy": @(jumped ? 0.0 : 0.0 - event.deltaY), // Cocoa counts this one downward.
        @"modifiers": event_modifiers(event)
    };
    [self.pendingEvents addObject:eventDict];
}

- (void)scrollWheel:(NSEvent *)event {
    // Cocoa reports wheel ticks for non-precise devices; expose both as pixels.
    double scale = event.hasPreciseScrollingDeltas ? 1.0 : 10.0;
    [self.pendingEvents addObject:@{
        @"type": @"scroll",
        @"dx": @(event.scrollingDeltaX * scale),
        @"dy": @(event.scrollingDeltaY * scale),
        @"modifiers": event_modifiers(event)
    }];
}

- (NSDragOperation)draggingEntered:(id<NSDraggingInfo>)sender {
    return sender.draggingSourceOperationMask & NSDragOperationCopy;
}

- (BOOL)performDragOperation:(id<NSDraggingInfo>)sender {
    NSMutableArray<NSString *> *paths = [NSMutableArray array];
    for (NSURL *url in [sender.draggingPasteboard readObjectsForClasses:@[[NSURL class]]
                                                                options:@{NSPasteboardURLReadingFileURLsOnlyKey: @YES}]) {
        // Finder may pass a reference to the file instead of its path.
        NSString *path = url.filePathURL.path;
        if (path) [paths addObject:path];
    }
    if (!paths.count) return NO;

    NSPoint location = sender.draggingLocation;
    [self.pendingEvents addObject:@{
        @"type": @"file_drop",
        @"paths": paths,
        @"x": @(location.x),
        @"y": @(location.y)
    }];
    end_event_wait(); // A drop is not an NSEvent.
    return YES;
}

- (void)rightMouseDown:(NSEvent *)event { [self mouseDown:event]; }
- (void)rightMouseUp:(NSEvent *)event { [self mouseUp:event]; }
- (void)otherMouseDown:(NSEvent *)event { [self mouseDown:event]; }
- (void)otherMouseUp:(NSEvent *)event { [self mouseUp:event]; }
- (void)mouseDragged:(NSEvent *)event { [self mouseMoved:event]; }
- (void)rightMouseDragged:(NSEvent *)event { [self mouseMoved:event]; }
- (void)otherMouseDragged:(NSEvent *)event { [self mouseMoved:event]; }

- (BOOL)canBecomeKeyWindow { return YES; }
- (BOOL)acceptsFirstResponder { return YES; }
@end

typedef struct {
    void *window;
    int width;
    int height;
    int logical_width;
    int logical_height;
    size_t byte_length;
    BOOL busy;
    pid_t process;
} MetacoHandle;

typedef struct {
    void *texture;
    VALUE owner;
    int width;
    int height;
    size_t byte_length;
    pid_t process;
} MetacoTextureHandle;

static VALUE cMetacoWindow;
static VALUE cMetacoTexture;

static void require_main_thread(void) {
    if (!pthread_main_np()) rb_raise(rb_eThreadError, "Metaco must be called on the main thread");
}

// Metal aborts the process for a larger texture.
static const int MAX_PIXELS = 16384;

static size_t pixel_byte_length(int width, int height) {
    if (width <= 0 || height <= 0 || width > MAX_PIXELS || height > MAX_PIXELS) {
        rb_raise(rb_eArgError, "Width and height must be between 1 and 16384");
    }
    if ((size_t)width > SIZE_MAX / 4 / (size_t)height ||
        (size_t)width * 4 * (size_t)height > LONG_MAX) {
        rb_raise(rb_eArgError, "Pixel buffer size is too large");
    }
    return (size_t)width * (size_t)height * 4;
}

static void window_dimensions(MetacoWindow *window, int *logical_width, int *logical_height,
                              int *framebuffer_width, int *framebuffer_height) {
    NSRect content = [window contentRectForFrameRect:window.frame];
    NSRect backing = [window convertRectToBacking:content];
    *logical_width = MAX(1, (int)llround(content.size.width));
    *logical_height = MAX(1, (int)llround(content.size.height));
    if (!window.hasResized) {
        *logical_width = window.initialWidth;
        *logical_height = window.initialHeight;
    }
    if (window.highDPI) {
        *framebuffer_width = MAX(*logical_width, (int)llround(backing.size.width));
        *framebuffer_height = MAX(*logical_height, (int)llround(backing.size.height));
    } else {
        *framebuffer_width = *logical_width;
        *framebuffer_height = *logical_height;
    }
}

static BOOL resize_bitmap(MetacoWindow *window, int width, int height, NSError **error) {
    NSBitmapImageRep *bitmap = [[NSBitmapImageRep alloc]
        initWithBitmapDataPlanes:NULL
                      pixelsWide:width
                      pixelsHigh:height
                   bitsPerSample:8
                 samplesPerPixel:4
                        hasAlpha:YES
                        isPlanar:NO
                  colorSpaceName:NSDeviceRGBColorSpace
                    bitmapFormat:NSBitmapFormatAlphaNonpremultiplied
                 bytesPerRow:(size_t)width * 4
                bitsPerPixel:32];
    NSImage *image = [[NSImage alloc] initWithSize:NSMakeSize(width, height)];
    if (!bitmap || !bitmap.bitmapData || !image) {
        native_error(error, @"Failed to resize bitmap resources");
        return NO;
    }
    [image addRepresentation:bitmap];
    window.bitmapRep = bitmap;
    [window.imageView setFrame:window.contentView.bounds];
    [window.imageView setImage:image];
    return YES;
}

static BOOL sync_handle_dimensions(MetacoHandle *handle, NSError **error) {
    int logical_width, logical_height, framebuffer_width, framebuffer_height;
    BOOL resized = YES;
    NSError *resize_error = nil;
    // Ruby's main thread has no autorelease pool, so AppKit would keep the window until exit.
    @autoreleasepool {
        MetacoWindow *window = (__bridge MetacoWindow *)handle->window;
        window_dimensions(window, &logical_width, &logical_height, &framebuffer_width, &framebuffer_height);
        if (framebuffer_width > MAX_PIXELS || framebuffer_height > MAX_PIXELS) {
            native_error(&resize_error, @"A window has at most 16384 pixels on a side, and two for each point with high_dpi: true");
            resized = NO;
        } else if (framebuffer_width != handle->width || framebuffer_height != handle->height) {
            resized = window.useMetal
                ? [window.metalView resizeToWidth:framebuffer_width height:framebuffer_height error:&resize_error]
                : resize_bitmap(window, framebuffer_width, framebuffer_height, &resize_error);
        }
    }
    if (!resized) {
        *error = resize_error;
        return NO;
    }
    handle->width = framebuffer_width;
    handle->height = framebuffer_height;
    handle->byte_length = pixel_byte_length(framebuffer_width, framebuffer_height);
    handle->logical_width = logical_width;
    handle->logical_height = logical_height;
    return YES;
}

// AppKit leaves the application without a key window when the current one closes.
static void focus_next_window(void) {
    for (NSWindow *window in NSApp.orderedWindows) {
        if (window.isVisible && [window isKindOfClass:[MetacoWindow class]]) {
            [window makeKeyWindow];
            return;
        }
    }
}

static void require_own_process(pid_t process) {
    if (process != getpid()) rb_raise(rb_eRuntimeError, "Windows and textures do not work in a forked process; create them there");
}

static void release_window(void *ptr) {
    @autoreleasepool {
        MetacoWindow *window = (__bridge_transfer MetacoWindow *)ptr;
        BOOL wasKey = window.isKeyWindow;
        window.delegate = nil;
        [window setCursorHidden:NO];
        [window setMouseCaptured:NO];
        [window orderOut:nil];
        [window setContentView:nil];
        [window.metalView releaseResources];
        window.metalView = nil;
        window.imageView = nil;
        window.bitmapRep = nil;
        window.pendingEvents = nil;
        [window close];
        if (wasKey) focus_next_window();
    }
}

static void handle_free(void *ptr) {
    MetacoHandle *handle = ptr;
    // AppKit and Metal crash in a forked process, which got a copy of the objects of its parent.
    if (handle->window && handle->process == getpid()) {
        if (pthread_main_np()) release_window(handle->window);
        else dispatch_async_f(dispatch_get_main_queue(), handle->window, release_window);
    }
    ruby_xfree(handle);
}

static size_t handle_size(const void *ptr) { return sizeof(MetacoHandle); }

static const rb_data_type_t handle_type = {
    .wrap_struct_name = "Metaco::Window",
    .function = {.dfree = handle_free, .dsize = handle_size},
    .flags = RUBY_TYPED_FREE_IMMEDIATELY
};

static MetacoHandle *get_handle(VALUE value, BOOL allow_closed) {
    require_main_thread();
    MetacoHandle *handle;
    TypedData_Get_Struct(value, MetacoHandle, &handle_type, handle);
    require_own_process(handle->process);
    if (!allow_closed && !handle->window) rb_raise(rb_eArgError, "Window is closed");
    if (handle->busy) rb_raise(rb_eRuntimeError, "Window is busy");
    return handle;
}

static void texture_mark(void *ptr) {
    MetacoTextureHandle *texture = ptr;
    if (texture) rb_gc_mark(texture->owner);
}

static void release_texture(MetacoTextureHandle *texture) {
    if (!texture->texture) return;
    CFRelease((CFTypeRef)texture->texture);
    texture->texture = NULL;
    rb_gc_adjust_memory_usage(-(ssize_t)texture->byte_length);
}

static void texture_free(void *ptr) {
    MetacoTextureHandle *texture = ptr;
    if (!texture) return;
    if (texture->process == getpid()) release_texture(texture);
    ruby_xfree(texture);
}

static size_t texture_size(const void *ptr) { return sizeof(MetacoTextureHandle); }

static const rb_data_type_t texture_type = {
    .wrap_struct_name = "Metaco::Texture",
    .function = {.dmark = texture_mark, .dfree = texture_free, .dsize = texture_size},
    .flags = RUBY_TYPED_FREE_IMMEDIATELY
};

static MetacoTextureHandle *get_texture(VALUE value, BOOL allow_destroyed) {
    require_main_thread();
    MetacoTextureHandle *texture;
    TypedData_Get_Struct(value, MetacoTextureHandle, &texture_type, texture);
    require_own_process(texture->process);
    if (!allow_destroyed && !texture->texture) rb_raise(rb_eArgError, "Texture is destroyed");
    return texture;
}

static VALUE cocoa_init(int argc, VALUE *argv, VALUE self) {
    require_main_thread();
    VALUE keywords;
    VALUE activate = Qundef;
    rb_scan_args(argc, argv, "0:", &keywords);
    if (!NIL_P(keywords)) {
        ID name = rb_intern("activate");
        rb_get_kwargs(keywords, &name, 0, 1, &activate);
    }
    @autoreleasepool {
        [NSApplication sharedApplication];
        if (activate != Qundef && !RTEST(activate)) return Qnil;
        [NSApp setActivationPolicy:NSApplicationActivationPolicyRegular];
        [NSApp activateIgnoringOtherApps:YES];
    }
    return Qnil;
}

static VALUE cocoa_window_create_native(VALUE self, VALUE width, VALUE height, VALUE title,
                                        VALUE resizable, VALUE high_dpi, VALUE visible) {
    require_main_thread();
    int w = NUM2INT(width);
    int h = NUM2INT(height);
    size_t length = pixel_byte_length(w, h);
    Check_Type(title, T_STRING);
    if (!NSApp) rb_raise(rb_eRuntimeError, "Call Metaco.init before creating a window");

    MetacoHandle *handle;
    VALUE result = TypedData_Make_Struct(cMetacoWindow, MetacoHandle, &handle_type, handle);
    handle->process = getpid();
    handle->window = NULL;
    handle->width = w;
    handle->height = h;
    handle->logical_width = w;
    handle->logical_height = h;
    handle->byte_length = length;
    BOOL valid_title;
    @autoreleasepool {
        NSString *text = [[NSString alloc] initWithBytes:RSTRING_PTR(title)
                                                length:RSTRING_LEN(title)
                                              encoding:NSUTF8StringEncoding];
        valid_title = text != nil;
        if (valid_title) {
            MetacoWindow *window = [[MetacoWindow alloc] initWithWidth:w height:h title:text
                                                              resizable:RTEST(resizable)
                                                               highDPI:RTEST(high_dpi)
                                                               visible:RTEST(visible)];
            handle->window = (__bridge_retained void *)window;
        }
    }
    RB_GC_GUARD(title);
    if (!valid_title) rb_raise(rb_eArgError, "Title must contain valid UTF-8");
    if (!handle->window) rb_raise(rb_eRuntimeError, "Failed to create window resources");
    NSError *error = nil;
    if (!sync_handle_dimensions(handle, &error)) {
        void *ptr = handle->window;
        handle->window = NULL;
        if (ptr) release_window(ptr);
        rb_raise(rb_eRuntimeError, "%s", error.localizedDescription.UTF8String);
    }
    return result;
}

static VALUE cocoa_window_create(int argc, VALUE *argv, VALUE self) {
    VALUE width, height, title, keywords;
    rb_scan_args(argc, argv, "3:", &width, &height, &title, &keywords);
    VALUE resizable = Qfalse;
    VALUE high_dpi = Qfalse;
    VALUE visible = Qtrue;
    if (!NIL_P(keywords)) {
        ID names[] = {rb_intern("resizable"), rb_intern("high_dpi"), rb_intern("visible")};
        VALUE values[] = {Qfalse, Qfalse, Qtrue};
        rb_get_kwargs(keywords, names, 0, 3, values);
        resizable = values[0] == Qundef ? Qfalse : values[0];
        high_dpi = values[1] == Qundef ? Qfalse : values[1];
        visible = values[2] == Qundef ? Qtrue : values[2];
    }
    return cocoa_window_create_native(self, width, height, title, resizable, high_dpi, visible);
}

static VALUE cocoa_window_set_title(VALUE self, VALUE value, VALUE title) {
    MetacoHandle *handle = get_handle(value, NO);
    Check_Type(title, T_STRING);
    BOOL valid_title;
    @autoreleasepool {
        NSString *text = [[NSString alloc] initWithBytes:RSTRING_PTR(title)
                                                length:RSTRING_LEN(title)
                                              encoding:NSUTF8StringEncoding];
        valid_title = text != nil;
        if (valid_title) ((__bridge MetacoWindow *)handle->window).title = text;
    }
    RB_GC_GUARD(title);
    RB_GC_GUARD(value);
    if (!valid_title) rb_raise(rb_eArgError, "Title must contain valid UTF-8");
    return Qnil;
}

static VALUE cocoa_window_set_size(VALUE self, VALUE value, VALUE width_value, VALUE height_value) {
    MetacoHandle *handle = get_handle(value, NO);
    int width = NUM2INT(width_value);
    int height = NUM2INT(height_value);
    pixel_byte_length(width, height);
    // The conversion of the numbers may run Ruby code that closes the window.
    handle = get_handle(value, NO);
    BOOL fits;
    @autoreleasepool {
        MetacoWindow *window = (__bridge MetacoWindow *)handle->window;
        CGFloat scale = window.highDPI ? window.backingScaleFactor : 1.0;
        fits = MAX(width, height) * scale <= MAX_PIXELS;
        if (fits) [window resizeContent:NSMakeSize(width, height)];
    }
    if (!fits) rb_raise(rb_eArgError, "The window would have more than 16384 pixels on a side");
    RB_GC_GUARD(value);
    return Qnil;
}

static VALUE cocoa_window_set_cursor_visible(VALUE self, VALUE value, VALUE visible) {
    MetacoHandle *handle = get_handle(value, NO);
    @autoreleasepool {
        [(__bridge MetacoWindow *)handle->window setCursorHidden:!RTEST(visible)];
    }
    RB_GC_GUARD(value);
    return Qnil;
}

static VALUE cocoa_window_set_mouse_captured(VALUE self, VALUE value, VALUE captured) {
    MetacoHandle *handle = get_handle(value, NO);
    @autoreleasepool {
        [(__bridge MetacoWindow *)handle->window setMouseCaptured:RTEST(captured)];
    }
    RB_GC_GUARD(value);
    return Qnil;
}

static VALUE cocoa_window_set_fullscreen(VALUE self, VALUE value, VALUE fullscreen) {
    MetacoHandle *handle = get_handle(value, NO);
    BOOL changed;
    @autoreleasepool {
        changed = [(__bridge MetacoWindow *)handle->window setFullscreen:RTEST(fullscreen)];
    }
    RB_GC_GUARD(value);
    if (!changed) rb_raise(rb_eRuntimeError, "No screen is available");
    return Qnil;
}

static VALUE cocoa_window_fullscreen(VALUE self, VALUE value) {
    MetacoHandle *handle = get_handle(value, NO);
    BOOL result;
    @autoreleasepool {
        result = ((__bridge MetacoWindow *)handle->window).isFullscreen;
    }
    RB_GC_GUARD(value);
    return result ? Qtrue : Qfalse;
}

static VALUE cocoa_window_destroy(VALUE self, VALUE value) {
    MetacoHandle *handle = get_handle(value, YES);
    void *ptr = handle->window;
    handle->window = NULL;
    if (ptr) release_window(ptr);
    RB_GC_GUARD(value);
    return Qnil;
}

static VALUE cocoa_set_pixels(VALUE self, VALUE value, VALUE buffer, VALUE width, VALUE height) {
    require_main_thread();
    int w = NUM2INT(width);
    int h = NUM2INT(height);
    size_t length = pixel_byte_length(w, h);
    Check_Type(buffer, T_STRING);
    MetacoHandle *handle = get_handle(value, NO);
    NSError *resize_error = nil;
    if (!sync_handle_dimensions(handle, &resize_error)) {
        rb_raise(rb_eRuntimeError, "%s", resize_error.localizedDescription.UTF8String);
    }
    if (w != handle->width || h != handle->height) {
        rb_raise(rb_eArgError, "Pixel dimensions must match framebuffer_size: expected %dx%d, got %dx%d",
                 handle->width, handle->height, w, h);
    }
    if ((size_t)RSTRING_LEN(buffer) < length) rb_raise(rb_eArgError, "Buffer too small");

    @autoreleasepool {
        MetacoWindow *window = (__bridge MetacoWindow *)handle->window;
        if (window.useMetal) {
            [window.metalView updatePixels:(const uint8_t *)RSTRING_PTR(buffer)];
        } else {
            memcpy(window.bitmapRep.bitmapData, RSTRING_PTR(buffer), handle->byte_length);
        }
    }
    RB_GC_GUARD(buffer);
    RB_GC_GUARD(value);
    return Qnil;
}

static void *submit_command(void *ptr) {
    @autoreleasepool {
        id<MTLCommandBuffer> command = (__bridge id<MTLCommandBuffer>)ptr;
        [command commit];
        [command waitUntilCompleted];
    }
    return NULL;
}

static VALUE submit_without_gvl(VALUE ptr) {
    rb_thread_call_without_gvl(submit_command, (void *)ptr, NULL, NULL);
    return Qnil;
}

typedef struct {
    void *layer;
    void *drawable;
} DrawableRequest;

static void *wait_for_drawable(void *ptr) {
    DrawableRequest *request = ptr;
    @autoreleasepool {
        CAMetalLayer *layer = (__bridge CAMetalLayer *)request->layer;
        request->drawable = (__bridge_retained void *)[layer nextDrawable];
    }
    return NULL;
}

static VALUE wait_for_drawable_without_gvl(VALUE ptr) {
    rb_thread_call_without_gvl(wait_for_drawable, (void *)ptr, NULL, NULL);
    return Qnil;
}

// nextDrawable blocks until the compositor returns a drawable, for up to a second.
static id<CAMetalDrawable> next_drawable(CAMetalLayer *layer, int *state) {
    DrawableRequest request = {(__bridge void *)layer, NULL};
    rb_protect(wait_for_drawable_without_gvl, (VALUE)&request, state);
    return (__bridge_transfer id<CAMetalDrawable>)request.drawable;
}

static void finish_command(id<MTLCommandBuffer> command, int *state, NSError **error) {
    if (!command) return;
    // ponytail: one frame in flight; add buffering only if synchronous presentation limits throughput.
    // rb_protect also catches interrupts while the GVL is released/reacquired.
    rb_protect(submit_without_gvl, (VALUE)(__bridge void *)command, state);
    if (!*state && command.status != MTLCommandBufferStatusCompleted) {
        if (command.error) *error = command.error;
        else native_error(error, @"GPU command failed");
    }
}

// Only call inside rb_protect (directly or through events_to_ruby).
static VALUE string_to_ruby(VALUE ptr) {
    __unsafe_unretained NSString *text = (__bridge NSString *)(void *)ptr;
    return rb_utf8_str_new(text.UTF8String, [text lengthOfBytesUsingEncoding:NSUTF8StringEncoding]);
}

static VALUE cocoa_present_frame(VALUE value, BOOL compute) {
    MetacoHandle *handle = get_handle(value, NO);
    NSError *resize_error = nil;
    if (!sync_handle_dimensions(handle, &resize_error)) {
        rb_raise(rb_eRuntimeError, "%s", resize_error.localizedDescription.UTF8String);
    }
    VALUE message = Qnil;
    int state = 0;
    handle->busy = YES;
    @autoreleasepool {
        MetacoWindow *window = (__bridge MetacoWindow *)handle->window;
        NSError *error = nil;
        if (compute && (!window.useMetal || !window.metalView.hasComputeShader)) {
            native_error(&error, @"Compute shader not compiled");
        } else if (window.useMetal) {
            id<MTLTexture> texture = compute ? window.metalView.outputTexture : window.metalView.texture;
            id<CAMetalDrawable> drawable = next_drawable(window.metalView.metalLayer, &state);
            // An occluded window can temporarily have no drawable.
            if (drawable && !state) {
                id<MTLCommandBuffer> command = [window.metalView presentTexture:texture drawable:drawable error:&error];
                window.metalView.lastCommandBuffer = command;
                finish_command(command, &state, &error);
                if (!state) window.metalView.lastCommandBuffer = nil;
            }
        } else {
            [window.imageView setNeedsDisplay:YES];
            [window displayIfNeeded];
        }
        if (error && !state) {
            message = rb_protect(string_to_ruby, (VALUE)(__bridge void *)error.localizedDescription, &state);
        }
    }
    handle->busy = NO;
    RB_GC_GUARD(value);
    if (state) rb_jump_tag(state);
    if (!NIL_P(message)) rb_exc_raise(rb_exc_new_str(rb_eRuntimeError, message));
    return Qnil;
}

static VALUE cocoa_present(VALUE self, VALUE value) { return cocoa_present_frame(value, NO); }
static VALUE cocoa_present_compute(VALUE self, VALUE value) { return cocoa_present_frame(value, YES); }

// Called only via rb_protect: no owning Objective-C locals or autorelease pools
// may live in a frame that Ruby's longjmp can bypass.
static VALUE events_to_ruby(VALUE ptr) {
    __unsafe_unretained NSArray *pending = (__bridge NSArray *)(void *)ptr;
    VALUE events = rb_ary_new();
    for (NSUInteger i = 0; i < pending.count; i++) {
        __unsafe_unretained NSDictionary *dict = pending[i];
        VALUE hash = rb_hash_new();
        rb_hash_aset(hash, ID2SYM(rb_intern("type")),
                     ID2SYM(rb_intern([dict[@"type"] UTF8String])));
        if (dict[@"key"]) {
            rb_hash_aset(hash, ID2SYM(rb_intern("key")), INT2NUM([dict[@"key"] intValue]));
        }
        if (dict[@"char"]) {
            __unsafe_unretained NSString *characters = dict[@"char"];
            rb_hash_aset(hash, ID2SYM(rb_intern("char")),
                         string_to_ruby((VALUE)(__bridge void *)characters));
        }
        if (dict[@"repeat"]) {
            rb_hash_aset(hash, ID2SYM(rb_intern("repeat")), [dict[@"repeat"] boolValue] ? Qtrue : Qfalse);
        }
        if (dict[@"x"]) {
            rb_hash_aset(hash, ID2SYM(rb_intern("x")), DBL2NUM([dict[@"x"] doubleValue]));
        }
        if (dict[@"y"]) {
            rb_hash_aset(hash, ID2SYM(rb_intern("y")), DBL2NUM([dict[@"y"] doubleValue]));
        }
        if (dict[@"button"]) {
            rb_hash_aset(hash, ID2SYM(rb_intern("button")), INT2NUM([dict[@"button"] intValue]));
        }
        if (dict[@"dx"]) rb_hash_aset(hash, ID2SYM(rb_intern("dx")), DBL2NUM([dict[@"dx"] doubleValue]));
        if (dict[@"dy"]) rb_hash_aset(hash, ID2SYM(rb_intern("dy")), DBL2NUM([dict[@"dy"] doubleValue]));
        if (dict[@"width"]) rb_hash_aset(hash, ID2SYM(rb_intern("width")), INT2NUM([dict[@"width"] intValue]));
        if (dict[@"height"]) rb_hash_aset(hash, ID2SYM(rb_intern("height")), INT2NUM([dict[@"height"] intValue]));
        if (dict[@"framebuffer_width"]) {
            rb_hash_aset(hash, ID2SYM(rb_intern("framebuffer_width")),
                         INT2NUM([dict[@"framebuffer_width"] intValue]));
        }
        if (dict[@"framebuffer_height"]) {
            rb_hash_aset(hash, ID2SYM(rb_intern("framebuffer_height")),
                         INT2NUM([dict[@"framebuffer_height"] intValue]));
        }
        if (dict[@"paths"]) {
            VALUE paths = rb_ary_new();
            for (__unsafe_unretained NSString *path in dict[@"paths"]) {
                rb_ary_push(paths, string_to_ruby((VALUE)(__bridge void *)path));
            }
            rb_hash_aset(hash, ID2SYM(rb_intern("paths")), paths);
        }
        if (dict[@"modifiers"]) {
            VALUE modifiers = rb_ary_new();
            for (__unsafe_unretained NSString *modifier in dict[@"modifiers"]) {
                rb_ary_push(modifiers, ID2SYM(rb_intern(modifier.UTF8String)));
            }
            rb_hash_aset(hash, ID2SYM(rb_intern("modifiers")), modifiers);
        }
        rb_ary_push(events, hash);
    }
    return events;
}

static void *wait_for_event(void *ptr) {
    double timeout = *(double *)ptr;
    @autoreleasepool {
        // NSDate cannot hold an infinite interval, and a longer wait than 30 years makes no difference.
        NSDate *deadline = timeout < 1e9 ? [NSDate dateWithTimeIntervalSinceNow:timeout] : NSDate.distantFuture;
        [NSApp nextEventMatchingMask:NSEventMaskAny
                           untilDate:deadline
                              inMode:NSDefaultRunLoopMode
                             dequeue:NO];
    }
    return NULL;
}

// Ruby calls this from another thread to deliver a signal such as Control-C.
static void stop_waiting_for_event(void *ptr) { end_event_wait(); }

static VALUE wait_for_event_without_gvl(VALUE ptr) {
    rb_thread_call_without_gvl(wait_for_event, (void *)ptr, stop_waiting_for_event, NULL);
    return Qnil;
}

static VALUE cocoa_poll_events(int argc, VALUE *argv, VALUE self) {
    VALUE value, keywords;
    rb_scan_args(argc, argv, "1:", &value, &keywords);
    double timeout = 0.001;
    if (!NIL_P(keywords)) {
        ID name = rb_intern("timeout");
        VALUE given = Qundef;
        rb_get_kwargs(keywords, &name, 0, 1, &given);
        if (given != Qundef) timeout = NIL_P(given) ? HUGE_VAL : NUM2DBL(given);
        if (!(timeout >= 0)) rb_raise(rb_eArgError, "timeout must not be negative");
    }
    MetacoHandle *handle = get_handle(value, NO);
    int state = 0;
    VALUE events = Qnil;
    handle->busy = YES;
    @autoreleasepool {
        MetacoWindow *window = (__bridge MetacoWindow *)handle->window;
        if (timeout > 0 && window.pendingEvents.count == 0 && !window.shouldClose) {
            rb_protect(wait_for_event_without_gvl, (VALUE)&timeout, &state);
        }
        NSEvent *event;
        while (!state && (event = [NSApp nextEventMatchingMask:NSEventMaskAny
                                           untilDate:nil
                                                  inMode:NSDefaultRunLoopMode
                                                 dequeue:YES])) {
            // NSApplication discards key releases while Command is held.
            if (event.type == NSEventTypeKeyUp && event.modifierFlags & NSEventModifierFlagCommand) {
                [event.window sendEvent:event];
            } else {
                [NSApp sendEvent:event];
            }
        }
        [[NSRunLoop currentRunLoop] runMode:NSDefaultRunLoopMode
                                 beforeDate:NSDate.distantPast];
        [NSApp updateWindows];
        if (!state) events = rb_protect(events_to_ruby, (VALUE)(__bridge void *)window.pendingEvents, &state);
        if (!state) [window.pendingEvents removeAllObjects];
    }
    handle->busy = NO;
    RB_GC_GUARD(value);
    if (state) rb_jump_tag(state);
    return events;
}

static VALUE cocoa_should_close(VALUE self, VALUE value) {
    MetacoHandle *handle = get_handle(value, NO);
    BOOL result;
    @autoreleasepool {
        MetacoWindow *window = (__bridge MetacoWindow *)handle->window;
        result = window.shouldClose;
    }
    RB_GC_GUARD(value);
    return result ? Qtrue : Qfalse;
}

static VALUE cocoa_clipboard_text(VALUE self) {
    require_main_thread();
    VALUE result = Qnil;
    int state = 0;
    @autoreleasepool {
        NSString *text = [NSPasteboard.generalPasteboard stringForType:NSPasteboardTypeString];
        if (text) result = rb_protect(string_to_ruby, (VALUE)(__bridge void *)text, &state);
    }
    if (state) rb_jump_tag(state);
    return result;
}

static VALUE cocoa_set_clipboard_text(VALUE self, VALUE value) {
    require_main_thread();
    Check_Type(value, T_STRING);
    BOOL valid_text, written = NO;
    @autoreleasepool {
        NSString *text = [[NSString alloc] initWithBytes:RSTRING_PTR(value)
                                                length:RSTRING_LEN(value)
                                              encoding:NSUTF8StringEncoding];
        valid_text = text != nil;
        if (valid_text) {
            NSPasteboard *pasteboard = NSPasteboard.generalPasteboard;
            [pasteboard clearContents];
            written = [pasteboard setString:text forType:NSPasteboardTypeString];
        }
    }
    RB_GC_GUARD(value);
    if (!valid_text) rb_raise(rb_eArgError, "Clipboard text must contain valid UTF-8");
    if (!written) rb_raise(rb_eRuntimeError, "Failed to write to the clipboard");
    return Qnil;
}

static VALUE cocoa_metal_compute_available(VALUE self, VALUE value) {
    MetacoHandle *handle = get_handle(value, NO);
    BOOL result;
    @autoreleasepool {
        MetacoWindow *window = (__bridge MetacoWindow *)handle->window;
        result = window.useMetal;
    }
    RB_GC_GUARD(value);
    return result ? Qtrue : Qfalse;
}

static VALUE cocoa_compile_compute_shader(VALUE self, VALUE value, VALUE msl_source) {
    Check_Type(msl_source, T_STRING);
    MetacoHandle *handle = get_handle(value, NO);
    NSError *resize_error = nil;
    if (!sync_handle_dimensions(handle, &resize_error)) {
        rb_raise(rb_eRuntimeError, "%s", resize_error.localizedDescription.UTF8String);
    }
    VALUE message = Qnil;
    int state = 0;
    handle->busy = YES;
    @autoreleasepool {
        MetacoWindow *window = (__bridge MetacoWindow *)handle->window;
        NSString *source = [[NSString alloc] initWithBytes:RSTRING_PTR(msl_source)
                                                  length:RSTRING_LEN(msl_source)
                                                encoding:NSUTF8StringEncoding];
        NSError *error = nil;
        if (!window.useMetal) {
            native_error(&error, @"Metal not available");
        } else if (!source) {
            native_error(&error, @"Shader source must contain valid UTF-8");
        } else if (![window.metalView compileComputeShader:source error:&error] && !error) {
            native_error(&error, @"Failed to compile shader");
        }
        if (error) {
            message = rb_protect(string_to_ruby, (VALUE)(__bridge void *)error.localizedDescription, &state);
        }
    }
    handle->busy = NO;
    RB_GC_GUARD(msl_source);
    RB_GC_GUARD(value);
    if (state) rb_jump_tag(state);
    if (!NIL_P(message)) rb_exc_raise(rb_exc_new_str(rb_eRuntimeError, message));
    return Qtrue;
}

static VALUE cocoa_dispatch_compute(VALUE self, VALUE value, VALUE uniform_data) {
    Check_Type(uniform_data, T_STRING);
    if (RSTRING_LEN(uniform_data) > 256) rb_raise(rb_eArgError, "Uniform data must be at most 256 bytes");
    MetacoHandle *handle = get_handle(value, NO);
    NSError *resize_error = nil;
    if (!sync_handle_dimensions(handle, &resize_error)) {
        rb_raise(rb_eRuntimeError, "%s", resize_error.localizedDescription.UTF8String);
    }
    VALUE message = Qnil;
    int state = 0;
    handle->busy = YES;
    @autoreleasepool {
        MetacoWindow *window = (__bridge MetacoWindow *)handle->window;
        NSError *error = nil;
        if (!window.useMetal || !window.metalView.hasComputeShader) {
            native_error(&error, @"Compute shader not compiled");
        } else {
            id<MTLCommandBuffer> command = [window.metalView dispatchComputeWithUniforms:RSTRING_PTR(uniform_data)
                                                                                length:RSTRING_LEN(uniform_data)
                                                                                 error:&error];
            window.metalView.lastCommandBuffer = command;
            finish_command(command, &state, &error);
            if (!state) window.metalView.lastCommandBuffer = nil;
        }
        if (error && !state) {
            message = rb_protect(string_to_ruby, (VALUE)(__bridge void *)error.localizedDescription, &state);
        }
    }
    handle->busy = NO;
    RB_GC_GUARD(uniform_data);
    RB_GC_GUARD(value);
    if (state) rb_jump_tag(state);
    if (!NIL_P(message)) rb_exc_raise(rb_exc_new_str(rb_eRuntimeError, message));
    return Qnil;
}

static VALUE cocoa_has_compute_shader(VALUE self, VALUE value) {
    MetacoHandle *handle = get_handle(value, NO);
    BOOL result;
    @autoreleasepool {
        MetacoWindow *window = (__bridge MetacoWindow *)handle->window;
        result = window.useMetal && window.metalView.hasComputeShader;
    }
    RB_GC_GUARD(value);
    return result ? Qtrue : Qfalse;
}

static VALUE cocoa_window_size(VALUE self, VALUE value) {
    MetacoHandle *handle = get_handle(value, NO);
    NSError *resize_error = nil;
    if (!sync_handle_dimensions(handle, &resize_error)) {
        rb_raise(rb_eRuntimeError, "%s", resize_error.localizedDescription.UTF8String);
    }
    VALUE dimensions = rb_ary_new_from_args(2, INT2NUM(handle->logical_width), INT2NUM(handle->logical_height));
    RB_GC_GUARD(value);
    return dimensions;
}

static VALUE cocoa_framebuffer_size(VALUE self, VALUE value) {
    MetacoHandle *handle = get_handle(value, NO);
    NSError *resize_error = nil;
    if (!sync_handle_dimensions(handle, &resize_error)) {
        rb_raise(rb_eRuntimeError, "%s", resize_error.localizedDescription.UTF8String);
    }
    VALUE dimensions = rb_ary_new_from_args(2, INT2NUM(handle->width), INT2NUM(handle->height));
    RB_GC_GUARD(value);
    return dimensions;
}

static VALUE cocoa_texture_create_native(VALUE self, VALUE value, VALUE width, VALUE height, VALUE bytes) {
    int w = NUM2INT(width);
    int h = NUM2INT(height);
    size_t length = pixel_byte_length(w, h);
    Check_Type(bytes, T_STRING);
    if ((size_t)RSTRING_LEN(bytes) != length) rb_raise(rb_eArgError, "Texture buffer size mismatch");
    MetacoHandle *owner = get_handle(value, NO);
    MetacoWindow *window = (__bridge MetacoWindow *)owner->window;
    if (!window.useMetal) rb_raise(rb_eRuntimeError, "Metal is not available");
    MetacoTextureHandle *texture;
    VALUE result = TypedData_Make_Struct(cMetacoTexture, MetacoTextureHandle, &texture_type, texture);
    texture->process = getpid();
    texture->owner = value;
    texture->width = w;
    texture->height = h;
    texture->byte_length = length;
    @autoreleasepool {
        MTLTextureDescriptor *desc = [MTLTextureDescriptor
            texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm width:w height:h mipmapped:NO];
        desc.usage = MTLTextureUsageShaderRead;
        desc.storageMode = MTLStorageModeManaged;
        if (@available(macOS 10.15, *)) {
            if (window.metalView.device.hasUnifiedMemory) desc.storageMode = MTLStorageModeShared;
        }
        id<MTLTexture> metalTexture = [window.metalView.device newTextureWithDescriptor:desc];
        if (metalTexture) {
            [metalTexture replaceRegion:MTLRegionMake2D(0, 0, w, h) mipmapLevel:0
                             withBytes:RSTRING_PTR(bytes) bytesPerRow:(size_t)w * 4];
            texture->texture = (__bridge_retained void *)metalTexture;
        }
    }
    RB_GC_GUARD(bytes);
    RB_GC_GUARD(value);
    if (!texture->texture) rb_raise(rb_eRuntimeError, "Failed to allocate Metal texture");
    rb_gc_adjust_memory_usage((ssize_t)length); // Lets GC see memory held by the GPU.
    return result;
}

static VALUE cocoa_texture_update(VALUE self, VALUE value, VALUE bytes) {
    MetacoTextureHandle *texture = get_texture(value, NO);
    get_handle(texture->owner, NO);
    Check_Type(bytes, T_STRING);
    if ((size_t)RSTRING_LEN(bytes) != texture->byte_length) rb_raise(rb_eArgError, "Texture buffer size mismatch");
    @autoreleasepool {
        id<MTLTexture> metalTexture = (__bridge id<MTLTexture>)texture->texture;
        [metalTexture replaceRegion:MTLRegionMake2D(0, 0, texture->width, texture->height)
                         mipmapLevel:0 withBytes:RSTRING_PTR(bytes)
                       bytesPerRow:(size_t)texture->width * 4];
    }
    RB_GC_GUARD(bytes);
    RB_GC_GUARD(value);
    return Qnil;
}

static VALUE cocoa_texture_destroy(VALUE self, VALUE value) {
    MetacoTextureHandle *texture = get_texture(value, YES);
    if (!texture->texture) return Qnil;
    MetacoHandle *owner;
    TypedData_Get_Struct(texture->owner, MetacoHandle, &handle_type, owner);
    @autoreleasepool {
        id<MTLTexture> metalTexture = (__bridge id<MTLTexture>)texture->texture;
        if (owner->window) {
            MetacoWindow *window = (__bridge MetacoWindow *)owner->window;
            NSArray *keys = [window.metalView.computeTextures allKeysForObject:metalTexture];
            [window.metalView.computeTextures removeObjectsForKeys:keys];
        }
        release_texture(texture);
    }
    RB_GC_GUARD(value);
    return Qnil;
}

static VALUE cocoa_bind_compute_texture(VALUE self, VALUE value, VALUE index, VALUE texture_value) {
    MetacoHandle *handle = get_handle(value, NO);
    int slot = NUM2INT(index);
    if (slot < 0 || slot > 15) rb_raise(rb_eArgError, "Texture index must be between 0 and 15");
    MetacoTextureHandle *texture = get_texture(texture_value, NO);
    if (texture->owner != value) rb_raise(rb_eArgError, "Texture belongs to another window");
    MetacoWindow *window = (__bridge MetacoWindow *)handle->window;
    if (!window.useMetal) rb_raise(rb_eRuntimeError, "Metal is not available");
    @autoreleasepool {
        window.metalView.computeTextures[@(slot)] = (__bridge id<MTLTexture>)texture->texture;
    }
    RB_GC_GUARD(value);
    RB_GC_GUARD(texture_value);
    return Qnil;
}

static VALUE cocoa_read_pixels_native(VALUE self, VALUE value, VALUE source) {
    if (!SYMBOL_P(source)) rb_raise(rb_eTypeError, "source must be a Symbol");
    ID source_id = SYM2ID(source);
    BOOL compute = source_id == rb_intern("compute");
    if (!compute && source_id != rb_intern("set_pixels")) {
        rb_raise(rb_eArgError, "source must be :compute or :set_pixels");
    }
    MetacoHandle *handle = get_handle(value, NO);
    NSError *resize_error = nil;
    if (!sync_handle_dimensions(handle, &resize_error)) {
        rb_raise(rb_eRuntimeError, "%s", resize_error.localizedDescription.UTF8String);
    }
    VALUE output = rb_str_new(NULL, handle->byte_length);
    VALUE message = Qnil;
    int state = 0;
    handle->busy = YES;
    @autoreleasepool {
        MetacoWindow *window = (__bridge MetacoWindow *)handle->window;
        NSError *error = nil;
        if (!window.useMetal) {
            if (compute) native_error(&error, @"Metal compute is not available");
            else memcpy(RSTRING_PTR(output), window.bitmapRep.bitmapData, handle->byte_length);
        } else {
            id<MTLTexture> sourceTexture = compute ? window.metalView.outputTexture : window.metalView.texture;
            if (!sourceTexture) {
                native_error(&error, @"Pixel source is not available");
            } else if (!compute) {
                // Only the CPU writes this texture, so its CPU copy is current.
                [sourceTexture getBytes:RSTRING_PTR(output) bytesPerRow:(size_t)handle->width * 4
                             fromRegion:MTLRegionMake2D(0, 0, handle->width, handle->height)
                            mipmapLevel:0];
            } else {
                MTLTextureDescriptor *desc = [MTLTextureDescriptor
                    texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm
                                             width:handle->width height:handle->height mipmapped:NO];
                desc.storageMode = MTLStorageModeManaged;
                if (@available(macOS 10.15, *)) {
                    if (window.metalView.device.hasUnifiedMemory) desc.storageMode = MTLStorageModeShared;
                }
                desc.usage = MTLTextureUsageShaderRead;
                id<MTLTexture> staging = [window.metalView.device newTextureWithDescriptor:desc];
                id<MTLCommandBuffer> command = [window.metalView.commandQueue commandBuffer];
                id<MTLBlitCommandEncoder> blit = [command blitCommandEncoder];
                if (!staging || !command || !blit) {
                    native_error(&error, @"Failed to allocate readback resources");
                } else {
                    [blit copyFromTexture:sourceTexture sourceSlice:0 sourceLevel:0
                            sourceOrigin:MTLOriginMake(0, 0, 0)
                              sourceSize:MTLSizeMake(handle->width, handle->height, 1)
                               toTexture:staging destinationSlice:0 destinationLevel:0
                       destinationOrigin:MTLOriginMake(0, 0, 0)];
                    if (desc.storageMode == MTLStorageModeManaged) [blit synchronizeResource:staging];
                    [blit endEncoding];
                    finish_command(command, &state, &error);
                    if (!state && !error) {
                        [staging getBytes:RSTRING_PTR(output) bytesPerRow:(size_t)handle->width * 4
                               fromRegion:MTLRegionMake2D(0, 0, handle->width, handle->height)
                              mipmapLevel:0];
                    }
                }
            }
        }
        if (error && !state) {
            message = rb_protect(string_to_ruby, (VALUE)(__bridge void *)error.localizedDescription, &state);
        }
    }
    handle->busy = NO;
    RB_GC_GUARD(value);
    if (state) rb_jump_tag(state);
    if (!NIL_P(message)) rb_exc_raise(rb_exc_new_str(rb_eRuntimeError, message));
    return output;
}

void Init_metaco(void) {
    VALUE mMetaco = rb_define_module("Metaco");
    cMetacoWindow = rb_define_class_under(mMetaco, "Window", rb_cObject);
    rb_global_variable(&cMetacoWindow);
    rb_undef_alloc_func(cMetacoWindow);
    cMetacoTexture = rb_define_class_under(mMetaco, "Texture", rb_cObject);
    rb_global_variable(&cMetacoTexture);
    rb_undef_alloc_func(cMetacoTexture);

    rb_define_module_function(mMetaco, "init", cocoa_init, -1);
    rb_define_module_function(mMetaco, "window_create", cocoa_window_create, -1);
    rb_define_module_function(mMetaco, "window_destroy", cocoa_window_destroy, 1);
    rb_define_module_function(mMetaco, "window_set_title", cocoa_window_set_title, 2);
    rb_define_module_function(mMetaco, "window_set_size", cocoa_window_set_size, 3);
    rb_define_module_function(mMetaco, "window_set_cursor_visible", cocoa_window_set_cursor_visible, 2);
    rb_define_module_function(mMetaco, "window_set_mouse_captured", cocoa_window_set_mouse_captured, 2);
    rb_define_module_function(mMetaco, "window_set_fullscreen", cocoa_window_set_fullscreen, 2);
    rb_define_module_function(mMetaco, "window_fullscreen?", cocoa_window_fullscreen, 1);
    rb_define_module_function(mMetaco, "set_pixels", cocoa_set_pixels, 4);
    rb_define_module_function(mMetaco, "present", cocoa_present, 1);
    rb_define_module_function(mMetaco, "poll_events", cocoa_poll_events, -1);
    rb_define_module_function(mMetaco, "should_close?", cocoa_should_close, 1);
    rb_define_module_function(mMetaco, "clipboard_text", cocoa_clipboard_text, 0);
    rb_define_module_function(mMetaco, "clipboard_text=", cocoa_set_clipboard_text, 1);

    // Compute shader functions
    rb_define_module_function(mMetaco, "metal_compute_available?", cocoa_metal_compute_available, 1);
    rb_define_module_function(mMetaco, "compile_compute_shader", cocoa_compile_compute_shader, 2);
    rb_define_module_function(mMetaco, "dispatch_compute", cocoa_dispatch_compute, 2);
    rb_define_module_function(mMetaco, "present_compute", cocoa_present_compute, 1);
    rb_define_module_function(mMetaco, "has_compute_shader?", cocoa_has_compute_shader, 1);
    rb_define_module_function(mMetaco, "window_size", cocoa_window_size, 1);
    rb_define_module_function(mMetaco, "framebuffer_size", cocoa_framebuffer_size, 1);
    rb_define_module_function(mMetaco, "read_pixels_native", cocoa_read_pixels_native, 2);
    rb_define_module_function(mMetaco, "texture_create_native", cocoa_texture_create_native, 4);
    rb_define_module_function(mMetaco, "texture_update", cocoa_texture_update, 2);
    rb_define_module_function(mMetaco, "texture_destroy", cocoa_texture_destroy, 1);
    rb_define_module_function(mMetaco, "bind_compute_texture", cocoa_bind_compute_texture, 3);
}
