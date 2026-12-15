#pragma once
#include <stdint.h>

// OpenGL calls (including destruction of GL scalers) require the creating OpenGL context current.
void* mm_create(int inputWidth, int inputHeight, int outputWidth, int outputHeight);
bool mm_scale(void* handle, unsigned sourceTexture, unsigned destinationTexture,
              int displayWidth = 0, int displayHeight = 0, bool smooth = true, bool edgeSmoothing = false);

// Direct Metal / MoltenVK calls take unretained id<MTLDevice>, id<MTLCommandQueue>, and id<MTLTexture> pointers.
void* mm_create_metal(void* devicePtr, void* queuePtr, int inputWidth, int inputHeight, int outputWidth, int outputHeight);
bool mm_scale_metal(void* handle, void* sourceTexturePtr, void* destinationTexturePtr,
                    int displayWidth = 0, int displayHeight = 0, bool smooth = true, bool edgeSmoothing = false);

void mm_destroy(void* handle);
const char* mm_error();
