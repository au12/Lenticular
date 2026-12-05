#define _GNU_SOURCE
#include "lenticular_cuda.h"

#include <dlfcn.h>
#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

_Static_assert(sizeof(lc_params) == 35 * 4, "lc_params must be 35 32-bit words");
_Static_assert(sizeof(lc_frame) == 22 * 4, "lc_frame must be 22 32-bit words");

// ---------------------------------------------------------------- driver API (the parts we use)

typedef int CUresult;
typedef int CUdevice;
typedef void *CUcontext;
typedef void *CUmodule;
typedef void *CUfunction;
typedef void *CUstream;
typedef unsigned long long CUdeviceptr;

enum {
    CU_DEVICE_ATTRIBUTE_MULTIPROCESSOR_COUNT = 16,
    CU_DEVICE_ATTRIBUTE_COMPUTE_CAPABILITY_MAJOR = 75,
    CU_DEVICE_ATTRIBUTE_COMPUTE_CAPABILITY_MINOR = 76,
};

static struct {
    void *lib;
    int loaded;
    int driver_version;
    CUresult (*cuInit)(unsigned);
    CUresult (*cuDriverGetVersion)(int *);
    CUresult (*cuDeviceGetCount)(int *);
    CUresult (*cuDeviceGet)(CUdevice *, int);
    CUresult (*cuDeviceGetName)(char *, int, CUdevice);
    CUresult (*cuDeviceGetAttribute)(int *, int, CUdevice);
    CUresult (*cuDeviceTotalMem)(size_t *, CUdevice);
    CUresult (*cuDevicePrimaryCtxRetain)(CUcontext *, CUdevice);
    CUresult (*cuDevicePrimaryCtxRelease)(CUdevice);
    CUresult (*cuCtxSetCurrent)(CUcontext);
    CUresult (*cuCtxSynchronize)(void);
    CUresult (*cuModuleLoadData)(CUmodule *, const void *);
    CUresult (*cuModuleUnload)(CUmodule);
    CUresult (*cuModuleGetFunction)(CUfunction *, CUmodule, const char *);
    CUresult (*cuMemAlloc)(CUdeviceptr *, size_t);
    CUresult (*cuMemFree)(CUdeviceptr);
    CUresult (*cuMemcpyHtoD)(CUdeviceptr, const void *, size_t);
    CUresult (*cuMemcpyDtoH)(void *, CUdeviceptr, size_t);
    CUresult (*cuMemGetInfo)(size_t *, size_t *);
    CUresult (*cuLaunchKernel)(CUfunction, unsigned, unsigned, unsigned, unsigned, unsigned, unsigned,
                               unsigned, CUstream, void **, void **);
    CUresult (*cuGetErrorString)(CUresult, const char **);
} cu;

// ---------------------------------------------------------------- NVRTC

typedef void *nvrtcProgram;

static struct {
    void *lib;
    int loaded;
    const char *(*nvrtcGetErrorString)(int);
    int (*nvrtcVersion)(int *, int *);
    int (*nvrtcGetNumSupportedArchs)(int *);
    int (*nvrtcGetSupportedArchs)(int *);
    int (*nvrtcCreateProgram)(nvrtcProgram *, const char *, const char *, int, const char *const *, const char *const *);
    int (*nvrtcCompileProgram)(nvrtcProgram, int, const char *const *);
    int (*nvrtcGetProgramLogSize)(nvrtcProgram, size_t *);
    int (*nvrtcGetProgramLog)(nvrtcProgram, char *);
    int (*nvrtcGetCUBINSize)(nvrtcProgram, size_t *);
    int (*nvrtcGetCUBIN)(nvrtcProgram, char *);
    int (*nvrtcGetPTXSize)(nvrtcProgram, size_t *);
    int (*nvrtcGetPTX)(nvrtcProgram, char *);
    int (*nvrtcDestroyProgram)(nvrtcProgram *);
} rtc;

static pthread_mutex_t lock = PTHREAD_MUTEX_INITIALIZER;

static void say(char *err, size_t errlen, const char *fmt, const char *a, const char *b) {
    if (err && errlen) snprintf(err, errlen, fmt, a ? a : "", b ? b : "");
}

static void *open_first(const char *const *names) {
    for (int i = 0; names[i]; i++) {
        void *h = dlopen(names[i], RTLD_NOW | RTLD_LOCAL);
        if (h) return h;
    }
    return NULL;
}

#define BIND(table, field, symbol)                                        \
    do {                                                                  \
        *(void **)(&table.field) = dlsym(table.lib, symbol);              \
        if (!table.field) { missing = symbol; goto fail; }                \
    } while (0)

int lc_driver_load(char *err, size_t errlen) {
    pthread_mutex_lock(&lock);
    if (cu.loaded) { pthread_mutex_unlock(&lock); return 0; }
    static const char *const names[] = {
        "libcuda.so.1", "libcuda.so", "/usr/lib/x86_64-linux-gnu/libcuda.so.1", "/usr/local/nvidia/lib64/libcuda.so.1",
        "/usr/lib64/libcuda.so.1", "/usr/lib/wsl/lib/libcuda.so.1", NULL,
    };
    const char *missing = NULL;
    cu.lib = open_first(names);
    if (!cu.lib) {
        say(err, errlen, "No NVIDIA driver in this container (libcuda.so.1 not found)%s%s", "", "");
        pthread_mutex_unlock(&lock);
        return -1;
    }
    BIND(cu, cuInit, "cuInit");
    BIND(cu, cuDriverGetVersion, "cuDriverGetVersion");
    BIND(cu, cuDeviceGetCount, "cuDeviceGetCount");
    BIND(cu, cuDeviceGet, "cuDeviceGet");
    BIND(cu, cuDeviceGetName, "cuDeviceGetName");
    BIND(cu, cuDeviceGetAttribute, "cuDeviceGetAttribute");
    BIND(cu, cuDeviceTotalMem, "cuDeviceTotalMem_v2");
    BIND(cu, cuDevicePrimaryCtxRetain, "cuDevicePrimaryCtxRetain");
    BIND(cu, cuDevicePrimaryCtxRelease, "cuDevicePrimaryCtxRelease_v2");
    BIND(cu, cuCtxSetCurrent, "cuCtxSetCurrent");
    BIND(cu, cuCtxSynchronize, "cuCtxSynchronize");
    BIND(cu, cuModuleLoadData, "cuModuleLoadData");
    BIND(cu, cuModuleUnload, "cuModuleUnload");
    BIND(cu, cuModuleGetFunction, "cuModuleGetFunction");
    BIND(cu, cuMemAlloc, "cuMemAlloc_v2");
    BIND(cu, cuMemFree, "cuMemFree_v2");
    BIND(cu, cuMemcpyHtoD, "cuMemcpyHtoD_v2");
    BIND(cu, cuMemcpyDtoH, "cuMemcpyDtoH_v2");
    BIND(cu, cuMemGetInfo, "cuMemGetInfo_v2");
    BIND(cu, cuLaunchKernel, "cuLaunchKernel");
    BIND(cu, cuGetErrorString, "cuGetErrorString");
    {
        CUresult r = cu.cuInit(0);
        if (r != 0) {
            const char *s = NULL;
            cu.cuGetErrorString(r, &s);
            say(err, errlen, "The NVIDIA driver would not start (%s)%s", s ? s : "unknown error", "");
            dlclose(cu.lib);
            memset(&cu, 0, sizeof cu);
            pthread_mutex_unlock(&lock);
            return -2;
        }
        int v = 0;
        if (cu.cuDriverGetVersion(&v) == 0) cu.driver_version = v;
    }
    cu.loaded = 1;
    pthread_mutex_unlock(&lock);
    return 0;
fail:
    say(err, errlen, "The NVIDIA driver library is too old (no %s)%s", missing, "");
    dlclose(cu.lib);
    memset(&cu, 0, sizeof cu);
    pthread_mutex_unlock(&lock);
    return -2;
}

int lc_driver_version(void) { return cu.loaded ? cu.driver_version : 0; }

int lc_device_count(void) {
    if (!cu.loaded) return 0;
    int n = 0;
    if (cu.cuDeviceGetCount(&n) != 0) return 0;
    return n;
}

int lc_device_get(int ordinal, lc_device *out) {
    if (!cu.loaded || !out) return -1;
    memset(out, 0, sizeof *out);
    CUdevice d;
    CUresult r = cu.cuDeviceGet(&d, ordinal);
    if (r) return r;
    out->ordinal = ordinal;
    if ((r = cu.cuDeviceGetName(out->name, (int)sizeof out->name - 1, d))) return r;
    if ((r = cu.cuDeviceGetAttribute(&out->major, CU_DEVICE_ATTRIBUTE_COMPUTE_CAPABILITY_MAJOR, d))) return r;
    if ((r = cu.cuDeviceGetAttribute(&out->minor, CU_DEVICE_ATTRIBUTE_COMPUTE_CAPABILITY_MINOR, d))) return r;
    if ((r = cu.cuDeviceGetAttribute(&out->multiprocessors, CU_DEVICE_ATTRIBUTE_MULTIPROCESSOR_COUNT, d))) return r;
    if ((r = cu.cuDeviceTotalMem(&out->total_memory, d))) return r;
    return 0;
}

int lc_nvrtc_load(char *err, size_t errlen) {
    pthread_mutex_lock(&lock);
    if (rtc.loaded) { pthread_mutex_unlock(&lock); return 0; }
    const char *explicit_path = getenv("LENTICULAR_NVRTC");
    if (explicit_path && *explicit_path) rtc.lib = dlopen(explicit_path, RTLD_NOW | RTLD_LOCAL);
    if (!rtc.lib) {
        static const char *const names[] = {
            "libnvrtc.so.12", "libnvrtc.so.13", "libnvrtc.so",
            "/usr/local/cuda/lib64/libnvrtc.so.12", "/usr/local/cuda/targets/x86_64-linux/lib/libnvrtc.so.12",
            "/usr/local/cuda/lib64/libnvrtc.so", NULL,
        };
        rtc.lib = open_first(names);
    }
    const char *missing = NULL;
    if (!rtc.lib) {
        say(err, errlen, "The CUDA compiler (NVRTC) is not installed in this image%s%s", "", "");
        pthread_mutex_unlock(&lock);
        return -1;
    }
    BIND(rtc, nvrtcGetErrorString, "nvrtcGetErrorString");
    BIND(rtc, nvrtcVersion, "nvrtcVersion");
    BIND(rtc, nvrtcCreateProgram, "nvrtcCreateProgram");
    BIND(rtc, nvrtcCompileProgram, "nvrtcCompileProgram");
    BIND(rtc, nvrtcGetProgramLogSize, "nvrtcGetProgramLogSize");
    BIND(rtc, nvrtcGetProgramLog, "nvrtcGetProgramLog");
    BIND(rtc, nvrtcGetPTXSize, "nvrtcGetPTXSize");
    BIND(rtc, nvrtcGetPTX, "nvrtcGetPTX");
    BIND(rtc, nvrtcDestroyProgram, "nvrtcDestroyProgram");
    // newer, optional
    *(void **)(&rtc.nvrtcGetNumSupportedArchs) = dlsym(rtc.lib, "nvrtcGetNumSupportedArchs");
    *(void **)(&rtc.nvrtcGetSupportedArchs) = dlsym(rtc.lib, "nvrtcGetSupportedArchs");
    *(void **)(&rtc.nvrtcGetCUBINSize) = dlsym(rtc.lib, "nvrtcGetCUBINSize");
    *(void **)(&rtc.nvrtcGetCUBIN) = dlsym(rtc.lib, "nvrtcGetCUBIN");
    rtc.loaded = 1;
    pthread_mutex_unlock(&lock);
    return 0;
fail:
    say(err, errlen, "The CUDA compiler (NVRTC) is too old (no %s)%s", missing, "");
    dlclose(rtc.lib);
    memset(&rtc, 0, sizeof rtc);
    pthread_mutex_unlock(&lock);
    return -2;
}

int lc_nvrtc_version(int *major, int *minor) {
    if (!rtc.loaded) return -1;
    return rtc.nvrtcVersion(major, minor);
}

int lc_nvrtc_archs(int *archs, int max) {
    if (!rtc.loaded || !rtc.nvrtcGetNumSupportedArchs || !rtc.nvrtcGetSupportedArchs) return 0;
    int n = 0;
    if (rtc.nvrtcGetNumSupportedArchs(&n) != 0 || n <= 0) return 0;
    int *all = calloc((size_t)n, sizeof(int));
    if (!all) return 0;
    if (rtc.nvrtcGetSupportedArchs(all) != 0) { free(all); return 0; }
    for (int i = 0; i < n && i < max; i++) archs[i] = all[i];
    free(all);
    return n < max ? n : max;
}

int lc_compile(const char *source, int arch, int cubin, void **image, size_t *size, char *log, size_t loglen) {
    if (log && loglen) log[0] = 0;
    if (!rtc.loaded || !source || !image || !size) return -1;
    if (cubin && (!rtc.nvrtcGetCUBINSize || !rtc.nvrtcGetCUBIN)) return -3;
    nvrtcProgram prog = NULL;
    int r = rtc.nvrtcCreateProgram(&prog, source, "lenticular_merge.cu", 0, NULL, NULL);
    if (r != 0) {
        say(log, loglen, "nvrtcCreateProgram: %s%s", rtc.nvrtcGetErrorString(r), "");
        return r;
    }
    char archopt[64];
    snprintf(archopt, sizeof archopt, "--gpu-architecture=%s_%d", cubin ? "sm" : "compute", arch);
    const char *opts[] = { archopt, "--fmad=false", "-DLC_NVRTC=1" };
    r = rtc.nvrtcCompileProgram(prog, 3, opts);
    size_t logsize = 0;
    if (rtc.nvrtcGetProgramLogSize(prog, &logsize) == 0 && logsize > 1 && log && loglen) {
        char *full = malloc(logsize);
        if (full && rtc.nvrtcGetProgramLog(prog, full) == 0) {
            snprintf(log, loglen, "%s", full);
        }
        free(full);
    }
    if (r != 0) {
        if (log && loglen && !log[0]) say(log, loglen, "%s%s", rtc.nvrtcGetErrorString(r), "");
        rtc.nvrtcDestroyProgram(&prog);
        return r;
    }
    size_t n = 0;
    r = cubin ? rtc.nvrtcGetCUBINSize(prog, &n) : rtc.nvrtcGetPTXSize(prog, &n);
    if (r != 0 || n == 0) { rtc.nvrtcDestroyProgram(&prog); return r ? r : -4; }
    char *buf = malloc(n);
    if (!buf) { rtc.nvrtcDestroyProgram(&prog); return -5; }
    r = cubin ? rtc.nvrtcGetCUBIN(prog, buf) : rtc.nvrtcGetPTX(prog, buf);
    rtc.nvrtcDestroyProgram(&prog);
    if (r != 0) { free(buf); return r; }
    *image = buf;
    *size = n;
    return 0;
}

void lc_free(void *p) { free(p); }

// ---------------------------------------------------------------- context, memory, launch

struct lc_context {
    CUdevice device;
    CUcontext ctx;
    CUmodule module;
    CUfunction kernel;
};

static void driver_error(char *err, size_t errlen, const char *what, CUresult r) {
    const char *s = NULL;
    if (cu.cuGetErrorString) cu.cuGetErrorString(r, &s);
    say(err, errlen, "%s: %s", what, s ? s : "unknown error");
}

int lc_context_create(int ordinal, const void *image, const char *kernel, lc_context **out, char *err, size_t errlen) {
    if (!cu.loaded || !image || !kernel || !out) return -1;
    lc_context *c = calloc(1, sizeof *c);
    if (!c) return -1;
    CUresult r;
    if ((r = cu.cuDeviceGet(&c->device, ordinal))) { driver_error(err, errlen, "device", r); free(c); return r; }
    if ((r = cu.cuDevicePrimaryCtxRetain(&c->ctx, c->device))) { driver_error(err, errlen, "context", r); free(c); return r; }
    if ((r = cu.cuCtxSetCurrent(c->ctx))) { driver_error(err, errlen, "context", r); goto fail; }
    if ((r = cu.cuModuleLoadData(&c->module, image))) { driver_error(err, errlen, "loading the kernel", r); goto fail; }
    if ((r = cu.cuModuleGetFunction(&c->kernel, c->module, kernel))) {
        driver_error(err, errlen, "finding the kernel", r);
        cu.cuModuleUnload(c->module);
        goto fail;
    }
    *out = c;
    return 0;
fail:
    cu.cuDevicePrimaryCtxRelease(c->device);
    free(c);
    return r;
}

void lc_context_destroy(lc_context *c) {
    if (!c) return;
    if (cu.loaded) {
        cu.cuCtxSetCurrent(c->ctx);
        cu.cuModuleUnload(c->module);
        cu.cuDevicePrimaryCtxRelease(c->device);
    }
    free(c);
}

#define CURRENT(c) do { if (!cu.loaded || !(c)) return -1; CUresult cr = cu.cuCtxSetCurrent((c)->ctx); if (cr) return cr; } while (0)

int lc_mem_info(lc_context *c, size_t *free_bytes, size_t *total_bytes) {
    CURRENT(c);
    return cu.cuMemGetInfo(free_bytes, total_bytes);
}

int lc_alloc(lc_context *c, size_t bytes, uint64_t *ptr) {
    CURRENT(c);
    CUdeviceptr p = 0;
    CUresult r = cu.cuMemAlloc(&p, bytes ? bytes : 16);
    if (r == 0) *ptr = (uint64_t)p;
    return r;
}

int lc_dealloc(lc_context *c, uint64_t ptr) {
    CURRENT(c);
    return ptr ? cu.cuMemFree((CUdeviceptr)ptr) : 0;
}

int lc_upload(lc_context *c, uint64_t dst, const void *src, size_t bytes) {
    CURRENT(c);
    return bytes ? cu.cuMemcpyHtoD((CUdeviceptr)dst, src, bytes) : 0;
}

int lc_download(lc_context *c, void *dst, uint64_t src, size_t bytes) {
    CURRENT(c);
    return bytes ? cu.cuMemcpyDtoH(dst, (CUdeviceptr)src, bytes) : 0;
}

int lc_launch_merge(lc_context *c, uint32_t width, uint32_t height, const lc_params *params,
                    uint64_t mosaics, uint64_t robust, uint64_t flows, uint64_t frames,
                    uint64_t precision, uint64_t defects, uint64_t out, uint64_t gains) {
    CURRENT(c);
    lc_params p = *params;
    CUdeviceptr m = mosaics, r = robust, fl = flows, fr = frames, pr = precision, d = defects, o = out, g = gains;
    void *args[] = { &p, &m, &r, &fl, &fr, &pr, &d, &o, &g };
    const unsigned block = 16;
    CUresult res = cu.cuLaunchKernel(c->kernel, (width + block - 1) / block, (height + block - 1) / block, 1,
                                     block, block, 1, 0, NULL, args, NULL);
    if (res) return res;
    return cu.cuCtxSynchronize();
}

const char *lc_error(int code) {
    const char *s = NULL;
    if (cu.loaded && cu.cuGetErrorString && cu.cuGetErrorString(code, &s) == 0 && s) return s;
    if (rtc.loaded && rtc.nvrtcGetErrorString) return rtc.nvrtcGetErrorString(code);
    return "unknown error";
}
