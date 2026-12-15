#define GL_SILENCE_DEPRECATION
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#import <MetalFX/MetalFX.h>
#import <IOSurface/IOSurface.h>
#import <OpenGL/OpenGL.h>
#import <OpenGL/CGLIOSurface.h>
#import <OpenGL/gl3.h>
#include <string>
#include "bridge.h"
#include "edge_smoothing.h"
#ifndef METALMINER_SELFTEST
#include <jni.h>
#endif

static thread_local std::string lastError;
static bool fail(NSString* message) {
    lastError = message.UTF8String ?: "Unknown MetalFX error";
    return false;
}
const char* mm_error() { return lastError.c_str(); }

static const char* presentShaderSource = R"METAL(
#include <metal_stdlib>
using namespace metal;

struct VertexOut {
    float4 position [[position]];
    float2 uv;
};

vertex VertexOut present_vertex(uint id [[vertex_id]]) {
    float2 pos = float2((id & 1) ? 3.0 : -1.0, (id & 2) ? -3.0 : 1.0);
    VertexOut out;
    out.position = float4(pos, 0.0, 1.0);
    out.uv = float2((pos.x + 1.0) * 0.5, (1.0 - pos.y) * 0.5);
    return out;
}

fragment float4 present_fragment(VertexOut in [[stage_in]],
                                 texture2d<float> source [[texture(0)]],
                                 sampler samp [[sampler(0)]]) {
    return source.sample(samp, in.uv);
}
)METAL";

// Raw OpenGL calls must leave Minecraft's cached GL state valid.
struct GlState {
    GLint readFbo, drawFbo, rectangle;
    GLboolean scissor, srgb;
    GlState() {
        glGetIntegerv(GL_READ_FRAMEBUFFER_BINDING, &readFbo);
        glGetIntegerv(GL_DRAW_FRAMEBUFFER_BINDING, &drawFbo);
        glGetIntegerv(GL_TEXTURE_BINDING_RECTANGLE, &rectangle);
        scissor = glIsEnabled(GL_SCISSOR_TEST);
        srgb = glIsEnabled(GL_FRAMEBUFFER_SRGB);
        glDisable(GL_SCISSOR_TEST);
        glDisable(GL_FRAMEBUFFER_SRGB);
    }
    ~GlState() {
        glBindFramebuffer(GL_READ_FRAMEBUFFER, readFbo);
        glBindFramebuffer(GL_DRAW_FRAMEBUFFER, drawFbo);
        glBindTexture(GL_TEXTURE_RECTANGLE, rectangle);
        if (scissor) glEnable(GL_SCISSOR_TEST);
        if (srgb) glEnable(GL_FRAMEBUFFER_SRGB);
    }
};

struct Surface {
    IOSurfaceRef surface = nullptr;
    id<MTLTexture> texture = nil;
    GLuint glTexture = 0, fbo = 0;
    ~Surface() {
        if (fbo) glDeleteFramebuffers(1, &fbo);
        if (glTexture) glDeleteTextures(1, &glTexture);
        texture = nil;
        if (surface) CFRelease(surface);
    }
    bool create(id<MTLDevice> device, int width, int height, MTLTextureUsage usage) {
        size_t rowBytes = IOSurfaceAlignProperty(kIOSurfaceBytesPerRow, width * 4);
        NSDictionary* properties = @{
            (id)kIOSurfaceWidth: @(width), (id)kIOSurfaceHeight: @(height),
            (id)kIOSurfaceBytesPerElement: @4, (id)kIOSurfaceBytesPerRow: @(rowBytes),
            (id)kIOSurfaceAllocSize: @(rowBytes * height),
            (id)kIOSurfacePixelFormat: @((uint32_t)0x42475241) // BGRA
        };
        surface = IOSurfaceCreate((__bridge CFDictionaryRef)properties);
        if (!surface) return fail(@"Cannot allocate shared IOSurface");
        MTLTextureDescriptor* descriptor = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm width:width height:height mipmapped:NO];
        descriptor.storageMode = MTLStorageModeShared;
        descriptor.usage = usage | MTLTextureUsageRenderTarget;
        texture = [device newTextureWithDescriptor:descriptor iosurface:surface plane:0];
        if (!texture) return fail(@"Cannot create Metal texture from IOSurface");
        glGenTextures(1, &glTexture);
        glBindTexture(GL_TEXTURE_RECTANGLE, glTexture);
        glTexParameteri(GL_TEXTURE_RECTANGLE, GL_TEXTURE_MIN_FILTER, GL_NEAREST);
        glTexParameteri(GL_TEXTURE_RECTANGLE, GL_TEXTURE_MAG_FILTER, GL_NEAREST);
        glTexParameteri(GL_TEXTURE_RECTANGLE, GL_TEXTURE_WRAP_S, GL_CLAMP_TO_EDGE);
        glTexParameteri(GL_TEXTURE_RECTANGLE, GL_TEXTURE_WRAP_T, GL_CLAMP_TO_EDGE);
        CGLError result = CGLTexImageIOSurface2D(CGLGetCurrentContext(), GL_TEXTURE_RECTANGLE,
            GL_RGBA8, width, height, GL_BGRA, GL_UNSIGNED_INT_8_8_8_8_REV, surface, 0);
        if (result != kCGLNoError) return fail([NSString stringWithFormat:@"OpenGL/IOSurface sharing failed: %s", CGLErrorString(result)]);
        glGenFramebuffers(1, &fbo);
        glBindFramebuffer(GL_FRAMEBUFFER, fbo);
        glFramebufferTexture2D(GL_FRAMEBUFFER, GL_COLOR_ATTACHMENT0, GL_TEXTURE_RECTANGLE, glTexture, 0);
        glReadBuffer(GL_COLOR_ATTACHMENT0);
        glDrawBuffer(GL_COLOR_ATTACHMENT0);
        if (glCheckFramebufferStatus(GL_FRAMEBUFFER) != GL_FRAMEBUFFER_COMPLETE)
            return fail(@"Shared IOSurface framebuffer is incomplete");
        return true;
    }
};

// Shared MetalFX spatial scaler + optional edge smoothing state.
struct MetalCore {
    int iw, ih, ow, oh;
    MTLPixelFormat format = MTLPixelFormatInvalid;
    id<MTLDevice> device;
    id<MTLCommandQueue> queue;
    id<MTLFXSpatialScaler> effect;
    id<MTLTexture> inputTexture;
    id<MTLTexture> scaledTexture;
    id<MTLTexture> smoothedTexture;
    id<MTLComputePipelineState> smoothingPipeline;
    id<MTLRenderPipelineState> presentPipeline;
    MTLPixelFormat presentFormat = MTLPixelFormatInvalid;
    id<MTLSamplerState> linearSampler;
    id<MTLSamplerState> nearestSampler;

    MetalCore(int a, int b, int c, int d): iw(a), ih(b), ow(c), oh(d) {}

    bool initialize(id<MTLDevice> dev, id<MTLCommandQueue> q, MTLPixelFormat pixelFormat) {
        device = dev;
        queue = q;
        if (!device || ![MTLFXSpatialScalerDescriptor supportsDevice:device])
            return fail(@"MetalFX spatial upscaling is unavailable on this GPU");
        if (!device.hasUnifiedMemory) return fail(@"This build requires an Apple Silicon GPU");
        if ((NSUInteger)ow > 16384 || (NSUInteger)oh > 16384) return fail(@"Output exceeds supported dimensions");
        if (!queue) return fail(@"Cannot create Metal command queue");
        format = pixelFormat;
        inputTexture = nil;
        smoothedTexture = nil;
        MTLFXSpatialScalerDescriptor* descriptor = [MTLFXSpatialScalerDescriptor new];
        descriptor.inputWidth = iw; descriptor.inputHeight = ih;
        descriptor.outputWidth = ow; descriptor.outputHeight = oh;
        descriptor.colorTextureFormat = pixelFormat;
        descriptor.outputTextureFormat = pixelFormat;
        // The world image has already been tone-mapped and encoded.
        descriptor.colorProcessingMode = MTLFXSpatialScalerColorProcessingModePerceptual;
        effect = [descriptor newSpatialScalerWithDevice:device];
        if (!effect) return fail(@"MetalFX rejected these dimensions or formats");
        // MetalFX requires a private output texture.
        MTLTextureDescriptor* scaledDescriptor = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:pixelFormat width:ow height:oh mipmapped:NO];
        scaledDescriptor.storageMode = MTLStorageModePrivate;
        scaledDescriptor.usage = effect.outputTextureUsage | MTLTextureUsageShaderRead;
        scaledTexture = [device newTextureWithDescriptor:scaledDescriptor];
        if (!scaledTexture) return fail(@"Cannot allocate private MetalFX output");
        effect.outputTexture = scaledTexture;
        effect.inputContentWidth = iw; effect.inputContentHeight = ih;
        return true;
    }

    bool initializeSmoothing() {
        if (smoothingPipeline) return true;
        NSError* error = nil;
        id<MTLLibrary> library = [device newLibraryWithSource:[NSString stringWithUTF8String:edgeSmoothingSource] options:nil error:&error];
        if (!library) return fail(error.localizedDescription ?: @"Cannot compile edge smoothing");
        id<MTLFunction> function = [library newFunctionWithName:@"smooth_edges"];
        if (!function) return fail(@"Edge smoothing function is missing");
        smoothingPipeline = [device newComputePipelineStateWithFunction:function error:&error];
        return smoothingPipeline ? true : fail(error.localizedDescription ?: @"Cannot create edge smoothing pipeline");
    }

    bool ensureSmoothedTexture() {
        if (smoothedTexture) return true;
        MTLTextureDescriptor* descriptor = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:format width:ow height:oh mipmapped:NO];
        descriptor.storageMode = MTLStorageModePrivate;
        descriptor.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
        smoothedTexture = [device newTextureWithDescriptor:descriptor];
        return smoothedTexture ? true : fail(@"Cannot allocate edge smoothing output");
    }

    bool ensureInputTexture() {
        if (inputTexture) return true;
        MTLTextureDescriptor* descriptor = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:format width:iw height:ih mipmapped:NO];
        descriptor.storageMode = MTLStorageModePrivate;
        descriptor.usage = effect.colorTextureUsage | MTLTextureUsageShaderRead;
        inputTexture = [device newTextureWithDescriptor:descriptor];
        return inputTexture ? true : fail(@"Cannot allocate private MetalFX input");
    }

    bool ensurePresentPipeline(MTLPixelFormat destFormat) {
        if (presentPipeline && presentFormat == destFormat) return true;
        NSError* error = nil;
        id<MTLLibrary> library = [device newLibraryWithSource:[NSString stringWithUTF8String:presentShaderSource] options:nil error:&error];
        if (!library) return fail(error.localizedDescription ?: @"Cannot compile Metal present shader");
        id<MTLFunction> vert = [library newFunctionWithName:@"present_vertex"];
        id<MTLFunction> frag = [library newFunctionWithName:@"present_fragment"];
        if (!vert || !frag) return fail(@"Metal present shader functions are missing");
        MTLRenderPipelineDescriptor* desc = [MTLRenderPipelineDescriptor new];
        desc.vertexFunction = vert;
        desc.fragmentFunction = frag;
        desc.colorAttachments[0].pixelFormat = destFormat;
        presentPipeline = [device newRenderPipelineStateWithDescriptor:desc error:&error];
        if (!presentPipeline) return fail(error.localizedDescription ?: @"Cannot create Metal present pipeline");
        presentFormat = destFormat;
        if (!linearSampler) {
            MTLSamplerDescriptor* linearDesc = [MTLSamplerDescriptor new];
            linearDesc.minFilter = MTLSamplerMinMagFilterLinear;
            linearDesc.magFilter = MTLSamplerMinMagFilterLinear;
            linearDesc.sAddressMode = MTLSamplerAddressModeClampToEdge;
            linearDesc.tAddressMode = MTLSamplerAddressModeClampToEdge;
            linearSampler = [device newSamplerStateWithDescriptor:linearDesc];
        }
        if (!nearestSampler) {
            MTLSamplerDescriptor* nearestDesc = [MTLSamplerDescriptor new];
            nearestDesc.minFilter = MTLSamplerMinMagFilterNearest;
            nearestDesc.magFilter = MTLSamplerMinMagFilterNearest;
            nearestDesc.sAddressMode = MTLSamplerAddressModeClampToEdge;
            nearestDesc.tAddressMode = MTLSamplerAddressModeClampToEdge;
            nearestSampler = [device newSamplerStateWithDescriptor:nearestDesc];
        }
        return (linearSampler && nearestSampler) ? true : fail(@"Cannot create Metal samplers");
    }

    void encodeSmoothing(id<MTLCommandBuffer> command, id<MTLTexture> target) {
        id<MTLComputeCommandEncoder> filter = [command computeCommandEncoder];
        filter.label = @"Metal Miner post-upscale edge smoothing";
        [filter setComputePipelineState:smoothingPipeline];
        [filter setTexture:scaledTexture atIndex:0];
        [filter setTexture:target atIndex:1];
        [filter dispatchThreads:MTLSizeMake(ow, oh, 1) threadsPerThreadgroup:MTLSizeMake(16, 16, 1)];
        [filter endEncoding];
    }

    void encodeBlitCopy(id<MTLCommandBuffer> command, id<MTLTexture> src, id<MTLTexture> dst, int width, int height) {
        id<MTLBlitCommandEncoder> copy = [command blitCommandEncoder];
        [copy copyFromTexture:src sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0)
                   sourceSize:MTLSizeMake(width, height, 1) toTexture:dst destinationSlice:0
             destinationLevel:0 destinationOrigin:MTLOriginMake(0, 0, 0)];
        [copy endEncoding];
    }
};

struct ScalerHandle {
    virtual ~ScalerHandle() = default;
};

struct GlScaler final : ScalerHandle {
    CGLContextObj context;
    MetalCore core;
    Surface input, output;
    GLuint sourceFbo = 0, destinationFbo = 0;

    GlScaler(int a, int b, int c, int d): context(CGLGetCurrentContext()), core(a, b, c, d) {}
    ~GlScaler() override {
        if (sourceFbo) glDeleteFramebuffers(1, &sourceFbo);
        if (destinationFbo) glDeleteFramebuffers(1, &destinationFbo);
    }

    bool initialize() {
        id<MTLDevice> dev = MTLCreateSystemDefaultDevice();
        id<MTLCommandQueue> q = dev ? [dev newCommandQueue] : nil;
        if (!core.initialize(dev, q, MTLPixelFormatBGRA8Unorm)) return false;
        if (!input.create(core.device, core.iw, core.ih, core.effect.colorTextureUsage) ||
            !output.create(core.device, core.ow, core.oh, MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite)) return false;
        core.effect.colorTexture = input.texture;
        glGenFramebuffers(1, &sourceFbo);
        glGenFramebuffers(1, &destinationFbo);
        return true;
    }

    bool scale(GLuint source, GLuint destination, int displayWidth, int displayHeight, bool smooth, bool edgeSmoothing) {
        if (CGLGetCurrentContext() != context) return fail(@"MetalFX called from the wrong OpenGL context");
        if (displayWidth == 0) displayWidth = core.ow;
        if (displayHeight == 0) displayHeight = core.oh;
        if (displayWidth < core.ow || displayHeight < core.oh || displayWidth > 16384 || displayHeight > 16384)
            return fail(@"Invalid presentation dimensions");
        if (edgeSmoothing && !core.initializeSmoothing()) return false;
        GlState saved;
        glBindFramebuffer(GL_READ_FRAMEBUFFER, sourceFbo);
        glFramebufferTexture2D(GL_READ_FRAMEBUFFER, GL_COLOR_ATTACHMENT0, GL_TEXTURE_2D, source, 0);
        glReadBuffer(GL_COLOR_ATTACHMENT0);
        if (glCheckFramebufferStatus(GL_READ_FRAMEBUFFER) != GL_FRAMEBUFFER_COMPLETE) return fail(@"World framebuffer is incomplete");
        glBindFramebuffer(GL_DRAW_FRAMEBUFFER, input.fbo);
        glBlitFramebuffer(0, 0, core.iw, core.ih, 0, 0, core.iw, core.ih, GL_COLOR_BUFFER_BIT, GL_NEAREST);
        // Ownership crosses graphics APIs. These waits are intentional: no stale frames,
        // asynchronous overwrite, CPU pixel readback, or extra frame of latency.
        glFinish();
        id<MTLCommandBuffer> command = [core.queue commandBuffer];
        if (!command) return fail(@"Cannot allocate Metal command buffer");
        command.label = @"Metal Miner spatial upscale";
        [core.effect encodeToCommandBuffer:command];
        if (edgeSmoothing) {
            core.encodeSmoothing(command, output.texture);
        } else {
            core.encodeBlitCopy(command, core.scaledTexture, output.texture, core.ow, core.oh);
        }
        [command commit];
        [command waitUntilCompleted];
        if (command.status == MTLCommandBufferStatusError)
            return fail(command.error.localizedDescription ?: @"MetalFX GPU command failed");
        glBindFramebuffer(GL_READ_FRAMEBUFFER, output.fbo);
        glBindFramebuffer(GL_DRAW_FRAMEBUFFER, destinationFbo);
        glFramebufferTexture2D(GL_DRAW_FRAMEBUFFER, GL_COLOR_ATTACHMENT0, GL_TEXTURE_2D, destination, 0);
        glDrawBuffer(GL_COLOR_ATTACHMENT0);
        if (glCheckFramebufferStatus(GL_DRAW_FRAMEBUFFER) != GL_FRAMEBUFFER_COMPLETE) return fail(@"Native-resolution framebuffer is incomplete");
        glBlitFramebuffer(0, 0, core.ow, core.oh, 0, 0, displayWidth, displayHeight, GL_COLOR_BUFFER_BIT,
                          smooth ? GL_LINEAR : GL_NEAREST);
        return true;
    }
};

struct DirectMetalScaler final : ScalerHandle {
    MetalCore core;

    DirectMetalScaler(int a, int b, int c, int d): core(a, b, c, d) {}

    bool initialize(id<MTLDevice> dev, id<MTLCommandQueue> q) {
        return core.initialize(dev, q, MTLPixelFormatRGBA8Unorm);
    }

    bool scale(id<MTLTexture> source, id<MTLTexture> destination, int displayWidth, int displayHeight, bool smooth, bool edgeSmoothing) {
        if ((int)source.width != core.iw || (int)source.height != core.ih)
            return fail(@"Source Metal texture dimensions do not match scaler");
        if (displayWidth == 0) displayWidth = (int)destination.width;
        if (displayHeight == 0) displayHeight = (int)destination.height;
        if (displayWidth < core.ow || displayHeight < core.oh ||
            displayWidth > (int)destination.width || displayHeight > (int)destination.height ||
            displayWidth > 16384 || displayHeight > 16384)
            return fail(@"Invalid presentation dimensions");
        if (source.pixelFormat != core.format) {
            if (!core.initialize(core.device, core.queue, source.pixelFormat)) return false;
        }
        if (edgeSmoothing && (!core.initializeSmoothing() || !core.ensureSmoothedTexture())) return false;

        bool copyInput = (source.usage & core.effect.colorTextureUsage) != core.effect.colorTextureUsage;
        if (copyInput && !core.ensureInputTexture()) return false;

        bool directBlit = core.ow == displayWidth && core.oh == displayHeight && core.format == destination.pixelFormat;
        if (!directBlit) {
            if ((destination.usage & MTLTextureUsageRenderTarget) == 0)
                return fail(@"Destination Metal texture is not renderable");
            if (!core.ensurePresentPipeline(destination.pixelFormat)) return false;
        }

        id<MTLCommandBuffer> command = [core.queue commandBuffer];
        if (!command) return fail(@"Cannot allocate Metal command buffer");
        command.label = @"Metal Miner spatial upscale (Vulkan)";

        if (copyInput) {
            core.encodeBlitCopy(command, source, core.inputTexture, core.iw, core.ih);
            core.effect.colorTexture = core.inputTexture;
        } else {
            core.effect.colorTexture = source;
        }

        [core.effect encodeToCommandBuffer:command];

        id<MTLTexture> finalTexture = core.scaledTexture;
        if (edgeSmoothing) {
            core.encodeSmoothing(command, core.smoothedTexture);
            finalTexture = core.smoothedTexture;
        }

        if (directBlit) {
            core.encodeBlitCopy(command, finalTexture, destination, core.ow, core.oh);
        } else {
            MTLRenderPassDescriptor* passDesc = [MTLRenderPassDescriptor renderPassDescriptor];
            passDesc.colorAttachments[0].texture = destination;
            passDesc.colorAttachments[0].loadAction = MTLLoadActionDontCare;
            passDesc.colorAttachments[0].storeAction = MTLStoreActionStore;
            id<MTLRenderCommandEncoder> render = [command renderCommandEncoderWithDescriptor:passDesc];
            if (!render) {
                core.effect.colorTexture = nil;
                return fail(@"Cannot create Metal presentation render encoder");
            }
            render.label = @"Metal Miner final presentation";
            [render setViewport:(MTLViewport){0.0, 0.0, (double)displayWidth, (double)displayHeight, 0.0, 1.0}];
            [render setRenderPipelineState:core.presentPipeline];
            [render setFragmentTexture:finalTexture atIndex:0];
            [render setFragmentSamplerState:(smooth ? core.linearSampler : core.nearestSampler) atIndex:0];
            [render drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
            [render endEncoding];
        }

        [command commit];
        [command waitUntilCompleted];
        core.effect.colorTexture = nil;
        if (command.status == MTLCommandBufferStatusError)
            return fail(command.error.localizedDescription ?: @"MetalFX GPU command failed");
        return true;
    }
};

void* mm_create(int iw, int ih, int ow, int oh) {
    @autoreleasepool {
        lastError.clear();
        if (!CGLGetCurrentContext()) { fail(@"An active macOS OpenGL context is required"); return nullptr; }
        if (iw < 2 || ih < 2 || ow < iw || oh < ih || ow > 16384 || oh > 16384) {
            fail(@"Invalid upscale dimensions"); return nullptr;
        }
        GlState saved;
        GlScaler* scaler = new GlScaler(iw, ih, ow, oh);
        @try {
            if (scaler->initialize()) return static_cast<ScalerHandle*>(scaler);
        } @catch (NSException* e) { fail(e.reason); }
        delete scaler;
        return nullptr;
    }
}

bool mm_scale(void* handle, unsigned source, unsigned destination, int displayWidth, int displayHeight, bool smooth, bool edgeSmoothing) {
    @autoreleasepool {
        if (!handle || !source || !destination || source == destination) return fail(@"Invalid MetalFX texture handle");
        auto* scaler = dynamic_cast<GlScaler*>(static_cast<ScalerHandle*>(handle));
        if (!scaler) return fail(@"Invalid OpenGL scaler handle");
        @try { return scaler->scale(source, destination, displayWidth, displayHeight, smooth, edgeSmoothing); }
        @catch (NSException* e) { return fail(e.reason); }
    }
}

void* mm_create_metal(void* devicePtr, void* queuePtr, int iw, int ih, int ow, int oh) {
    @autoreleasepool {
        lastError.clear();
        if (!devicePtr || !queuePtr) { fail(@"Missing Metal device or command queue"); return nullptr; }
        if (iw < 2 || ih < 2 || ow < iw || oh < ih || ow > 16384 || oh > 16384) {
            fail(@"Invalid upscale dimensions"); return nullptr;
        }
        DirectMetalScaler* scaler = new DirectMetalScaler(iw, ih, ow, oh);
        @try {
            id<MTLDevice> dev = (__bridge id<MTLDevice>)devicePtr;
            id<MTLCommandQueue> q = (__bridge id<MTLCommandQueue>)queuePtr;
            if (scaler->initialize(dev, q)) return static_cast<ScalerHandle*>(scaler);
        } @catch (NSException* e) { fail(e.reason); }
        delete scaler;
        return nullptr;
    }
}

bool mm_scale_metal(void* handle, void* sourcePtr, void* destPtr, int displayWidth, int displayHeight, bool smooth, bool edgeSmoothing) {
    @autoreleasepool {
        if (!handle || !sourcePtr || !destPtr || sourcePtr == destPtr) return fail(@"Invalid Metal texture handle");
        auto* scaler = dynamic_cast<DirectMetalScaler*>(static_cast<ScalerHandle*>(handle));
        if (!scaler) return fail(@"Invalid Metal scaler handle");
        @try {
            id<MTLTexture> source = (__bridge id<MTLTexture>)sourcePtr;
            id<MTLTexture> destination = (__bridge id<MTLTexture>)destPtr;
            return scaler->scale(source, destination, displayWidth, displayHeight, smooth, edgeSmoothing);
        } @catch (NSException* e) { return fail(e.reason); }
    }
}

void mm_destroy(void* handle) {
    @autoreleasepool {
        if (!handle) return;
        auto* base = static_cast<ScalerHandle*>(handle);
        if (dynamic_cast<GlScaler*>(base)) {
            GlState saved;
            delete base;
        } else {
            delete base;
        }
    }
}

#ifndef METALMINER_SELFTEST
extern "C" JNIEXPORT jlong JNICALL Java_dev_metalminer_NativeBridge_create(JNIEnv*, jclass, jint iw, jint ih, jint ow, jint oh) {
    return reinterpret_cast<jlong>(mm_create(iw, ih, ow, oh));
}
extern "C" JNIEXPORT jboolean JNICALL Java_dev_metalminer_NativeBridge_scale(JNIEnv*, jclass, jlong handle, jint source, jint destination, jint displayWidth, jint displayHeight, jboolean smooth, jboolean edgeSmoothing) {
    return mm_scale(reinterpret_cast<void*>(handle), source, destination, displayWidth, displayHeight, smooth, edgeSmoothing);
}
extern "C" JNIEXPORT jlong JNICALL Java_dev_metalminer_NativeBridge_createMetal(JNIEnv*, jclass, jlong devicePtr, jlong queuePtr, jint iw, jint ih, jint ow, int oh) {
    return reinterpret_cast<jlong>(mm_create_metal(reinterpret_cast<void*>(devicePtr), reinterpret_cast<void*>(queuePtr), iw, ih, ow, oh));
}
extern "C" JNIEXPORT jboolean JNICALL Java_dev_metalminer_NativeBridge_scaleMetal(JNIEnv*, jclass, jlong handle, jlong sourcePtr, jlong destPtr, jint displayWidth, jint displayHeight, jboolean smooth, jboolean edgeSmoothing) {
    return mm_scale_metal(reinterpret_cast<void*>(handle), reinterpret_cast<void*>(sourcePtr), reinterpret_cast<void*>(destPtr), displayWidth, displayHeight, smooth, edgeSmoothing);
}
extern "C" JNIEXPORT void JNICALL Java_dev_metalminer_NativeBridge_destroy(JNIEnv*, jclass, jlong handle) {
    mm_destroy(reinterpret_cast<void*>(handle));
}
extern "C" JNIEXPORT jstring JNICALL Java_dev_metalminer_NativeBridge_error(JNIEnv* env, jclass) {
    return env->NewStringUTF(mm_error());
}
#endif
