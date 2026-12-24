// Compile the production implementation into a separate test-only extension.
// Fault injection and GPU readback never become part of the public gem API.
#import <Cocoa/Cocoa.h>
#import <Metal/Metal.h>
#import <ruby.h>
#include <stdatomic.h>
#include <unistd.h>

typedef enum {
    NoFailure, NoDevice, CommandQueueFailure, TextureFailure, RenderPipelineFailure,
    ComputePipelineFailure, UniformFailure, CommandBufferFailure,
    ComputeEncoderFailure, RenderEncoderFailure, GPUFailure, SlowGPU, EventFailure, SlowDrawable
} TestFailure;
static TestFailure test_failure;
static atomic_bool gpu_waiting;
static id<MTLDevice> test_device(void);
static VALUE test_utf8_string(const char *bytes, long length);
// Tests must neither read nor replace what the user copied.
@interface NSPasteboard (MetacoTest)
@property (class, readonly) NSPasteboard *privatePasteboard;
@end
@implementation NSPasteboard (MetacoTest)
+ (NSPasteboard *)privatePasteboard {
    static NSPasteboard *pasteboard;
    if (!pasteboard) pasteboard = [NSPasteboard pasteboardWithUniqueName];
    return pasteboard;
}
@end
// Tests must not take the mouse away from the user either.
static BOOL pointer_locked;
static NSPoint pointer_location;
static CGPoint pointer_destination;
static CGError test_associate(boolean_t connected) { pointer_locked = !connected; return kCGErrorSuccess; }
static CGError test_warp(CGPoint destination) { pointer_destination = destination; return kCGErrorSuccess; }
// AppKit does not tell which types a window accepts.
static NSArray<NSPasteboardType> *accepted_drops;
@interface NSWindow (MetacoTest)
@property (readonly) NSPoint testPointerLocation;
- (void)testRegisterForDraggedTypes:(NSArray<NSPasteboardType> *)types;
@end
@implementation NSWindow (MetacoTest)
- (NSPoint)testPointerLocation { return pointer_location; }
- (void)testRegisterForDraggedTypes:(NSArray<NSPasteboardType> *)types {
    accepted_drops = types;
    [self registerForDraggedTypes:types];
}
@end
#define CGAssociateMouseAndMouseCursorPosition test_associate
#define CGWarpMouseCursorPosition test_warp
#define mouseLocationOutsideOfEventStream testPointerLocation
#define generalPasteboard privatePasteboard
#define registerForDraggedTypes testRegisterForDraggedTypes
#define MTLCreateSystemDefaultDevice test_device
#undef rb_utf8_str_new
#define rb_utf8_str_new test_utf8_string
#include "../../ext/metaco/metaco.m"
#undef CGAssociateMouseAndMouseCursorPosition
#undef CGWarpMouseCursorPosition
#undef mouseLocationOutsideOfEventStream
#undef generalPasteboard
#undef registerForDraggedTypes
#undef MTLCreateSystemDefaultDevice
#undef rb_utf8_str_new

@interface TestProxy : NSProxy
@property (strong) id target;
@end
@implementation TestProxy
- (NSMethodSignature *)methodSignatureForSelector:(SEL)selector {
    return [self.target methodSignatureForSelector:selector];
}
- (void)forwardInvocation:(NSInvocation *)invocation { [invocation invokeWithTarget:self.target]; }
@end

@interface TestDevice : TestProxy
@end
@implementation TestDevice
- (id<MTLCommandQueue>)newCommandQueue {
    return test_failure == CommandQueueFailure ? nil : [self.target newCommandQueue];
}
- (id<MTLTexture>)newTextureWithDescriptor:(MTLTextureDescriptor *)desc {
    return test_failure == TextureFailure ? nil : [self.target newTextureWithDescriptor:desc];
}
- (id<MTLRenderPipelineState>)newRenderPipelineStateWithDescriptor:(MTLRenderPipelineDescriptor *)desc error:(NSError **)error {
    return test_failure == RenderPipelineFailure ? nil : [self.target newRenderPipelineStateWithDescriptor:desc error:error];
}
- (id<MTLComputePipelineState>)newComputePipelineStateWithFunction:(id<MTLFunction>)function error:(NSError **)error {
    return test_failure == ComputePipelineFailure ? nil : [self.target newComputePipelineStateWithFunction:function error:error];
}
- (id<MTLBuffer>)newBufferWithLength:(NSUInteger)length options:(MTLResourceOptions)options {
    return test_failure == UniformFailure ? nil : [self.target newBufferWithLength:length options:options];
}
@end

@interface TestCommand : TestProxy
@end
@implementation TestCommand
- (id<MTLComputeCommandEncoder>)computeCommandEncoder {
    return test_failure == ComputeEncoderFailure ? nil : [self.target computeCommandEncoder];
}
- (id<MTLRenderCommandEncoder>)renderCommandEncoderWithDescriptor:(MTLRenderPassDescriptor *)desc {
    return test_failure == RenderEncoderFailure ? nil : [self.target renderCommandEncoderWithDescriptor:desc];
}
- (void)waitUntilCompleted {
    if (test_failure == SlowGPU) {
        atomic_store(&gpu_waiting, true);
        usleep(100000);
    }
    [self.target waitUntilCompleted];
    atomic_store(&gpu_waiting, false);
}
- (MTLCommandBufferStatus)status {
    return test_failure == GPUFailure ? MTLCommandBufferStatusError : [(id<MTLCommandBuffer>)self.target status];
}
- (NSError *)error {
    if (test_failure != GPUFailure) return [self.target error];
    return [NSError errorWithDomain:@"MetacoTest" code:1
                          userInfo:@{NSLocalizedDescriptionKey:
                              [@"Injected GPU failure: " stringByPaddingToLength:2048 withString:@"故障" startingAtIndex:0]}];
}
@end

@interface TestQueue : TestProxy
@end
@implementation TestQueue
- (id<MTLCommandBuffer>)commandBuffer {
    if (test_failure == CommandBufferFailure) return nil;
    TestCommand *command = [TestCommand alloc];
    command.target = [self.target commandBuffer];
    return (id<MTLCommandBuffer>)command;
}
@end

@interface TestLayer : TestProxy
@end
@implementation TestLayer
- (id<CAMetalDrawable>)nextDrawable {
    atomic_store(&gpu_waiting, true);
    usleep(100000);
    atomic_store(&gpu_waiting, false);
    return [self.target nextDrawable];
}
@end

static id<MTLDevice> test_device(void) {
    if (test_failure == NoDevice) return nil;
    id<MTLDevice> device = MTLCreateSystemDefaultDevice();
    if (test_failure == CommandQueueFailure || test_failure == TextureFailure || test_failure == RenderPipelineFailure) {
        TestDevice *proxy = [TestDevice alloc];
        proxy.target = device;
        return (id<MTLDevice>)proxy;
    }
    return device;
}

static VALUE test_utf8_string(const char *bytes, long length) {
    if (test_failure == EventFailure) rb_raise(rb_eRuntimeError, "Injected event conversion failure");
    return rb_utf8_str_new(bytes, length);
}

static VALUE set_failure(VALUE self, VALUE kind) {
    const char *name = StringValueCStr(kind);
    const char *names[] = {"none", "no_device", "queue", "texture", "render_pipeline",
        "compute_pipeline", "uniform", "command_buffer", "compute_encoder", "render_encoder",
        "gpu", "slow_gpu", "event", "slow_drawable"};
    for (size_t i = 0; i < sizeof(names) / sizeof(*names); i++) {
        if (strcmp(name, names[i]) == 0) { test_failure = (TestFailure)i; return Qnil; }
    }
    rb_raise(rb_eArgError, "Unknown test failure");
}

static VALUE inject_failure(VALUE self, VALUE value, VALUE kind) {
    set_failure(self, kind);
    MetacoHandle *handle = get_handle(value, NO);
    @autoreleasepool {
        MetacoWindow *window = (__bridge MetacoWindow *)handle->window;
        MetacoMetalView *view = window.metalView;
        id<MTLDevice> device = view.texture.device;
        TestDevice *proxy = [TestDevice alloc];
        proxy.target = device;
        view.device = test_failure == NoFailure ? device : (id<MTLDevice>)proxy;
        id<MTLCommandQueue> queue = [device newCommandQueue];
        TestQueue *queueProxy = [TestQueue alloc];
        queueProxy.target = queue;
        view.commandQueue = test_failure == NoFailure ? queue : (id<MTLCommandQueue>)queueProxy;
        TestLayer *layerProxy = [TestLayer alloc];
        layerProxy.target = view.layer;
        view.metalLayer = test_failure == SlowDrawable ? (CAMetalLayer *)layerProxy : (CAMetalLayer *)view.layer;
    }
    RB_GC_GUARD(value);
    return Qnil;
}

static VALUE read_pixels(VALUE self, VALUE value, VALUE compute, VALUE render) {
    MetacoHandle *handle = get_handle(value, NO);
    VALUE result = rb_str_new(NULL, handle->byte_length);
    char message[1024] = "";
    int state = 0;
    handle->busy = YES;
    @autoreleasepool {
        MetacoWindow *window = (__bridge MetacoWindow *)handle->window;
        if (!window.useMetal) {
            memcpy(RSTRING_PTR(result), window.bitmapRep.bitmapData, handle->byte_length);
        } else {
            MetacoMetalView *view = window.metalView;
            id<MTLTexture> source = RTEST(compute) ? view.outputTexture : view.texture;
            id<MTLCommandBuffer> command = [view.commandQueue commandBuffer];
            NSError *error = nil;
            if (RTEST(render)) {
                MTLTextureDescriptor *desc = [MTLTextureDescriptor
                    texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm
                    width:handle->width height:handle->height mipmapped:NO];
                desc.usage = MTLTextureUsageRenderTarget;
                desc.storageMode = MTLStorageModePrivate;
                id<MTLTexture> target = [view.device newTextureWithDescriptor:desc];
                [view renderTexture:source toTexture:target commandBuffer:command error:&error];
                source = target;
            }
            NSUInteger stride = ((NSUInteger)handle->width * 4 + 255) & ~(NSUInteger)255;
            id<MTLBuffer> buffer = [view.device newBufferWithLength:stride * handle->height options:MTLResourceStorageModeShared];
            id<MTLBlitCommandEncoder> blit = [command blitCommandEncoder];
            [blit copyFromTexture:source sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0)
                      sourceSize:MTLSizeMake(handle->width, handle->height, 1)
                        toBuffer:buffer destinationOffset:0 destinationBytesPerRow:stride
                destinationBytesPerImage:stride * handle->height];
            [blit endEncoding];
            finish_command(command, &state, &error);
            if (error) snprintf(message, sizeof(message), "%s", error.localizedDescription.UTF8String);
            if (!error && !state) {
                for (int row = 0; row < handle->height; row++) {
                    memcpy(RSTRING_PTR(result) + (size_t)row * handle->width * 4,
                           (uint8_t *)buffer.contents + row * stride, (size_t)handle->width * 4);
                }
            }
        }
    }
    handle->busy = NO;
    RB_GC_GUARD(value);
    if (state) rb_jump_tag(state);
    if (message[0]) rb_raise(rb_eRuntimeError, "%s", message);
    return result;
}

static __weak MetacoWindow *watched_window;
static VALUE watch_window(VALUE self, VALUE value) {
    MetacoHandle *handle = get_handle(value, NO);
    watched_window = (__bridge MetacoWindow *)handle->window;
    return Qnil;
}
static VALUE watched_resources_released(VALUE self) {
    MetacoWindow *window = watched_window;
    if (!window) return Qtrue;
    return !window.contentView && !window.metalView && !window.imageView &&
                   !window.bitmapRep && !window.pendingEvents ? Qtrue : Qfalse;
}
static VALUE watched_window_released(VALUE self) {
    BOOL released;
    @autoreleasepool { released = watched_window == nil; }
    return released ? Qtrue : Qfalse;
}
static VALUE waiting(VALUE self) { return atomic_load(&gpu_waiting) ? Qtrue : Qfalse; }

static VALUE resize_window(VALUE self, VALUE value, VALUE width, VALUE height) {
    MetacoHandle *handle = get_handle(value, NO);
    @autoreleasepool {
        MetacoWindow *window = (__bridge MetacoWindow *)handle->window;
        NSRect content = NSMakeRect(0, 0, NUM2DBL(width), NUM2DBL(height));
        [window setFrame:[window frameRectForContentRect:content] display:YES];
        [window displayIfNeeded];
    }
    RB_GC_GUARD(value);
    return Qnil;
}

static VALUE post_key(VALUE self, VALUE value, VALUE type, VALUE key_code, VALUE flags, VALUE repeat) {
    MetacoHandle *handle = get_handle(value, NO);
    @autoreleasepool {
        MetacoWindow *window = (__bridge MetacoWindow *)handle->window;
        NSEventType kind = (NSEventType)NUM2INT(type);
        NSString *characters = kind == NSEventTypeFlagsChanged ? @"" : NUM2INT(key_code) == 12 ? @"q" : @"a";
        NSEvent *event = [NSEvent keyEventWithType:kind location:NSZeroPoint
            modifierFlags:NUM2UINT(flags) timestamp:0 windowNumber:window.windowNumber context:nil
            characters:characters charactersIgnoringModifiers:characters isARepeat:RTEST(repeat) keyCode:NUM2INT(key_code)];
        // Only the key window receives posted key presses, so deliver them directly.
        if (kind == NSEventTypeKeyUp) [NSApp postEvent:event atStart:NO];
        else [window sendEvent:event];
    }
    RB_GC_GUARD(value);
    return Qnil;
}

static VALUE window_title(VALUE self, VALUE value) {
    MetacoHandle *handle = get_handle(value, NO);
    return rb_str_new_cstr(((__bridge MetacoWindow *)handle->window).title.UTF8String);
}

static VALUE frame_to_ruby(NSRect frame) {
    return rb_ary_new_from_args(4, DBL2NUM(frame.origin.x), DBL2NUM(frame.origin.y),
                                DBL2NUM(frame.size.width), DBL2NUM(frame.size.height));
}

static VALUE window_frame(VALUE self, VALUE value) {
    MetacoHandle *handle = get_handle(value, NO);
    return frame_to_ruby(((__bridge MetacoWindow *)handle->window).frame);
}

static VALUE screen_frame(VALUE self, VALUE value) {
    MetacoHandle *handle = get_handle(value, NO);
    return frame_to_ruby(((__bridge MetacoWindow *)handle->window).screen.frame);
}

// Reports the cursor that the application shows after the pointer enters the window.
static VALUE cursor_hidden(VALUE self, VALUE value) {
    MetacoHandle *handle = get_handle(value, NO);
    BOOL hidden;
    @autoreleasepool {
        [[NSCursor arrowCursor] set];
        MetacoWindow *window = (__bridge MetacoWindow *)handle->window;
        [window.contentView updateTrackingAreas];
        for (NSTrackingArea *area in window.contentView.trackingAreas) {
            if (area.options & NSTrackingCursorUpdate) [area.owner cursorUpdate:NSApp.currentEvent];
        }
        hidden = NSCursor.currentCursor == blank_cursor();
    }
    RB_GC_GUARD(value);
    return hidden ? Qtrue : Qfalse;
}

static VALUE arrow_cursor(VALUE self) {
    return NSCursor.currentCursor == NSCursor.arrowCursor ? Qtrue : Qfalse;
}

static VALUE pointer_is_locked(VALUE self) { return pointer_locked ? Qtrue : Qfalse; }

static VALUE set_pointer(VALUE self, VALUE x, VALUE y) {
    pointer_location = NSMakePoint(NUM2DBL(x), NUM2DBL(y));
    pointer_destination = CGPointMake(-1, -1);
    return Qnil;
}

// Reports where the pointer was moved to, from the bottom left corner of the window, or nil.
static VALUE pointer_jump(VALUE self, VALUE value) {
    MetacoHandle *handle = get_handle(value, NO);
    if (pointer_destination.x < 0) return Qnil;
    NSRect frame = ((__bridge MetacoWindow *)handle->window).frame;
    CGFloat top = CGDisplayBounds(CGMainDisplayID()).size.height;
    return rb_ary_new_from_args(2, DBL2NUM(pointer_destination.x - NSMinX(frame)),
                                DBL2NUM(top - pointer_destination.y - NSMinY(frame)));
}

static VALUE set_focus(VALUE self, VALUE value, VALUE focused) {
    MetacoHandle *handle = get_handle(value, NO);
    @autoreleasepool {
        MetacoWindow *window = (__bridge MetacoWindow *)handle->window;
        if (RTEST(focused)) {
            [window windowDidBecomeKey:[NSNotification notificationWithName:NSWindowDidBecomeKeyNotification object:window]];
        } else {
            [window windowDidResignKey:[NSNotification notificationWithName:NSWindowDidResignKeyNotification object:window]];
        }
    }
    RB_GC_GUARD(value);
    return Qnil;
}

static VALUE move_mouse(VALUE self, VALUE value, VALUE dx, VALUE dy) {
    MetacoHandle *handle = get_handle(value, NO);
    @autoreleasepool {
        CGEventRef event = CGEventCreateMouseEvent(NULL, kCGEventMouseMoved, CGPointMake(8, 8), kCGMouseButtonLeft);
        CGEventSetIntegerValueField(event, kCGMouseEventDeltaX, NUM2INT(dx));
        CGEventSetIntegerValueField(event, kCGMouseEventDeltaY, NUM2INT(dy));
        [(__bridge MetacoWindow *)handle->window mouseMoved:[NSEvent eventWithCGEvent:event]];
        CFRelease(event);
    }
    RB_GC_GUARD(value);
    return Qnil;
}

static VALUE copy_color(VALUE self) {
    @autoreleasepool {
        [NSPasteboard.privatePasteboard clearContents];
        [NSPasteboard.privatePasteboard writeObjects:@[NSColor.redColor]];
    }
    return Qnil;
}

@interface TestDrag : NSObject
@property (strong) NSPasteboard *draggingPasteboard;
@property NSPoint draggingLocation;
@property NSDragOperation draggingSourceOperationMask;
@end
@implementation TestDrag
@end

// Drops URLs on a window the way AppKit does, without the mouse or the drag pasteboard of the user.
static VALUE drop_urls(VALUE self, VALUE value, VALUE urls, VALUE x, VALUE y) {
    MetacoHandle *handle = get_handle(value, NO);
    BOOL accepted;
    @autoreleasepool {
        TestDrag *drag = [TestDrag new];
        drag.draggingPasteboard = [NSPasteboard pasteboardWithUniqueName];
        drag.draggingLocation = NSMakePoint(NUM2DBL(x), NUM2DBL(y));
        drag.draggingSourceOperationMask = NSDragOperationEvery;
        NSMutableArray<NSURL *> *objects = [NSMutableArray array];
        for (long i = 0; i < RARRAY_LEN(urls); i++) {
            VALUE url = rb_ary_entry(urls, i);
            [objects addObject:[NSURL URLWithString:@(StringValueCStr(url))]];
        }
        [drag.draggingPasteboard writeObjects:objects];
        MetacoWindow *window = (__bridge MetacoWindow *)handle->window;
        accepted = [accepted_drops containsObject:NSPasteboardTypeFileURL] &&
            window.contentView.registeredDraggedTypes.count == 0 &&
            [window draggingEntered:(id<NSDraggingInfo>)drag] == NSDragOperationCopy &&
            [window performDragOperation:(id<NSDraggingInfo>)drag];
        [drag.draggingPasteboard releaseGlobally];
    }
    RB_GC_GUARD(value);
    return accepted ? Qtrue : Qfalse;
}

static VALUE release_clipboard(VALUE self) {
    @autoreleasepool { [NSPasteboard.privatePasteboard releaseGlobally]; }
    return Qnil;
}

static VALUE post_events(VALUE self, VALUE value) {
    MetacoHandle *handle = get_handle(value, NO);
    @autoreleasepool {
        MetacoWindow *window = (__bridge MetacoWindow *)handle->window;
        const char text[] = "あ🎮a\0b";
        NSString *characters = [[NSString alloc] initWithBytes:text length:sizeof(text) - 1 encoding:NSUTF8StringEncoding];
        NSEvent *key = [NSEvent keyEventWithType:NSEventTypeKeyDown location:NSZeroPoint
            modifierFlags:NSEventModifierFlagShift | NSEventModifierFlagCommand
            timestamp:0 windowNumber:window.windowNumber context:nil characters:characters
            charactersIgnoringModifiers:characters isARepeat:NO keyCode:0];
        [window keyDown:key];
        CGEventRef scrollEvent = CGEventCreateScrollWheelEvent(NULL, kCGScrollEventUnitPixel, 2, -3, 2);
        CGEventSetFlags(scrollEvent, kCGEventFlagMaskShift);
        [window scrollWheel:[NSEvent eventWithCGEvent:scrollEvent]];
        CFRelease(scrollEvent);
        [window windowDidBecomeKey:[NSNotification notificationWithName:NSWindowDidBecomeKeyNotification object:window]];
        [window windowDidResignKey:[NSNotification notificationWithName:NSWindowDidResignKeyNotification object:window]];
        NSEventType types[] = {NSEventTypeLeftMouseDown, NSEventTypeLeftMouseUp,
            NSEventTypeRightMouseDown, NSEventTypeRightMouseUp, NSEventTypeOtherMouseDown,
            NSEventTypeOtherMouseUp, NSEventTypeMouseMoved, NSEventTypeLeftMouseDragged,
            NSEventTypeRightMouseDragged, NSEventTypeOtherMouseDragged};
        SEL handlers[] = {@selector(mouseDown:), @selector(mouseUp:),
            @selector(rightMouseDown:), @selector(rightMouseUp:), @selector(otherMouseDown:),
            @selector(otherMouseUp:), @selector(mouseMoved:), @selector(mouseDragged:),
            @selector(rightMouseDragged:), @selector(otherMouseDragged:)};
        for (size_t i = 0; i < sizeof(types) / sizeof(*types); i++) {
            CGMouseButton button = (types[i] == NSEventTypeRightMouseDown || types[i] == NSEventTypeRightMouseUp ||
                                    types[i] == NSEventTypeRightMouseDragged) ? kCGMouseButtonRight :
                                   (types[i] == NSEventTypeOtherMouseDown || types[i] == NSEventTypeOtherMouseUp ||
                                    types[i] == NSEventTypeOtherMouseDragged) ? kCGMouseButtonCenter : kCGMouseButtonLeft;
            CGEventRef cgEvent = CGEventCreateMouseEvent(NULL, (CGEventType)types[i], CGPointMake(8, 8), button);
            NSEvent *event = [NSEvent eventWithCGEvent:cgEvent];
            CFRelease(cgEvent);
            // Send to the public responder methods without depending on focus or screen position.
            void (*handler)(id, SEL, NSEvent *) = (void *)[window methodForSelector:handlers[i]];
            handler(window, handlers[i], event);
        }
    }
    RB_GC_GUARD(value);
    return Qnil;
}

void Init_metaco_test(void) {
    Init_metaco();
    VALUE support = rb_define_module("MetacoTest");
    rb_define_module_function(support, "failure=", set_failure, 1);
    rb_define_module_function(support, "inject_failure", inject_failure, 2);
    rb_define_module_function(support, "read_pixels", read_pixels, 3);
    rb_define_module_function(support, "watch_window", watch_window, 1);
    rb_define_module_function(support, "watched_resources_released?", watched_resources_released, 0);
    rb_define_module_function(support, "watched_window_released?", watched_window_released, 0);
    rb_define_module_function(support, "gpu_waiting?", waiting, 0);
    rb_define_module_function(support, "resize_window", resize_window, 3);
    rb_define_module_function(support, "post_events", post_events, 1);
    rb_define_module_function(support, "window_title", window_title, 1);
    rb_define_module_function(support, "window_frame", window_frame, 1);
    rb_define_module_function(support, "screen_frame", screen_frame, 1);
    rb_define_module_function(support, "cursor_hidden?", cursor_hidden, 1);
    rb_define_module_function(support, "arrow_cursor?", arrow_cursor, 0);
    rb_define_module_function(support, "pointer_locked?", pointer_is_locked, 0);
    rb_define_module_function(support, "set_pointer", set_pointer, 2);
    rb_define_module_function(support, "pointer_jump", pointer_jump, 1);
    rb_define_module_function(support, "set_focus", set_focus, 2);
    rb_define_module_function(support, "move_mouse", move_mouse, 3);
    rb_define_module_function(support, "post_key", post_key, 5);
    rb_define_module_function(support, "copy_color", copy_color, 0);
    rb_define_module_function(support, "drop_urls", drop_urls, 4);
    rb_define_module_function(support, "release_clipboard", release_clipboard, 0);
}
