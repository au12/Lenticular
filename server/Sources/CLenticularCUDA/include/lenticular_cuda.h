#pragma once
// The NVIDIA driver API and NVRTC, loaded with dlopen at run time: nothing from CUDA is needed to
// build Lenticular, and the same binary runs (on the CPU) where there is no NVIDIA GPU.

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

/// Kernel parameters. Every field is 32 bits, so the layout is the same in C, Swift and CUDA.
/// Keep in sync with the struct in the kernel source (CUDAKernel.swift).
typedef struct lc_params {
    uint32_t frameCount, mosaicWidth, mosaicHeight, proxyWidth, proxyHeight;
    uint32_t flowGridWidth, flowGridHeight, flowTile;
    uint32_t rectX, rectY, rectWidth, rectHeight;
    float scale, frameThreshold, referenceBoost;
    uint32_t hasDefects;
    uint32_t cfa[4];
    uint32_t gainGridWidth, gainGridHeight;
    float gainCell;
    uint32_t hasCA;
    float caCx, caCy, caRadius;
    float caRed[4];
    float caBlue[4];
} lc_params;

/// One frame's record.
typedef struct lc_frame {
    float h[9];             // reference proxy -> frame proxy
    float pt[4];            // precision transform
    float gain;
    uint32_t isRef;
    uint32_t mosaicLo;      // signed 64-bit element offset of the frame's row 0 in the mosaic buffer
    uint32_t mosaicHi;      // (rows outside [rowMin, rowMax) are not uploaded)
    uint32_t robustOffset;  // elements
    uint32_t flowOffset;    // cells (2 floats each)
    uint32_t gainOffset;    // elements
    uint32_t rowMin;
    uint32_t rowMax;
} lc_frame;

typedef struct lc_device {
    int ordinal;
    char name[256];
    int major;
    int minor;
    int multiprocessors;
    size_t total_memory;
} lc_device;

/// Loads libcuda and initialises the driver. 0 on success. -1: no driver library here (no NVIDIA
/// container runtime); -2: the library is there but the driver would not start. `err` says why.
int lc_driver_load(char *err, size_t errlen);
/// CUDA version the driver supports (e.g. 12040), 0 if unknown.
int lc_driver_version(void);
int lc_device_count(void);
int lc_device_get(int ordinal, lc_device *out);

/// Loads NVRTC (LENTICULAR_NVRTC may name the library file). 0 on success.
int lc_nvrtc_load(char *err, size_t errlen);
int lc_nvrtc_version(int *major, int *minor);
/// Writes the architectures NVRTC can compile for (e.g. 75, 86, 89); returns how many (0: unknown).
int lc_nvrtc_archs(int *archs, int max);
/// Compiles `source` for `arch` (86 = compute capability 8.6): machine code (CUBIN) when `cubin`
/// is set, PTX for the driver to compile otherwise. The result is malloc'd (free with lc_free).
/// On failure `log` holds the compiler's messages.
int lc_compile(const char *source, int arch, int cubin, void **image, size_t *size, char *log, size_t loglen);
void lc_free(void *p);

typedef struct lc_context lc_context;
/// The device's primary context with the compiled module and its merge kernel.
int lc_context_create(int ordinal, const void *image, const char *kernel, lc_context **out, char *err, size_t errlen);
void lc_context_destroy(lc_context *c);
int lc_mem_info(lc_context *c, size_t *free_bytes, size_t *total_bytes);
int lc_alloc(lc_context *c, size_t bytes, uint64_t *ptr);
int lc_dealloc(lc_context *c, uint64_t ptr);
int lc_upload(lc_context *c, uint64_t dst, const void *src, size_t bytes);
int lc_download(lc_context *c, void *dst, uint64_t src, size_t bytes);
/// Runs the merge kernel over `width` × `height` output pixels (16×16 blocks) and waits for it.
int lc_launch_merge(lc_context *c, uint32_t width, uint32_t height, const lc_params *params,
                    uint64_t mosaics, uint64_t robust, uint64_t flows, uint64_t frames,
                    uint64_t precision, uint64_t defects, uint64_t out, uint64_t gains);
/// Readable text for a driver or NVRTC error code.
const char *lc_error(int code);

#ifdef __cplusplus
}
#endif
