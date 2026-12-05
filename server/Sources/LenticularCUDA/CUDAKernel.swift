/// The merge kernel in CUDA C: a line-for-line port of CPUMerge.mergePixel (LenticularCore), as the
/// Metal kernel is. NVRTC compiles it at run time for the GPU that's there. The same source also
/// compiles as plain C++ (without LC_NVRTC), which is how the tests check it against the CPU merge
/// on machines without an NVIDIA GPU.
public enum CUDAKernel {
    public static let name = "lenticular_merge"

    public static let source = #"""
#ifdef LC_NVRTC
typedef unsigned int lc_u32;
typedef long long lc_i64;
typedef unsigned long long lc_u64;
#define LC_DEVICE __device__ __forceinline__
__device__ __forceinline__ float lc_half(unsigned short h) {
    float f;
    asm("cvt.f32.f16 %0, %1;" : "=f"(f) : "h"(h));
    return f;
}
#define LC_GLOBAL_X (blockIdx.x * blockDim.x + threadIdx.x)
#define LC_GLOBAL_Y (blockIdx.y * blockDim.y + threadIdx.y)
#endif

struct lc_params {
    lc_u32 frameCount, mosaicWidth, mosaicHeight, proxyWidth, proxyHeight;
    lc_u32 flowGridWidth, flowGridHeight, flowTile;
    lc_u32 rectX, rectY, rectWidth, rectHeight;
    float scale, frameThreshold, referenceBoost;
    lc_u32 hasDefects;
    lc_u32 cfa[4];
    lc_u32 gainGridWidth, gainGridHeight;
    float gainCell;
    lc_u32 hasCA;
    float caCx, caCy, caRadius;
    float caRed[4];
    float caBlue[4];
};

struct lc_frame {
    float h[9];
    float pt[4];
    float gain;
    lc_u32 isRef;
    lc_u32 mosaicLo, mosaicHi;
    lc_u32 robustOffset, flowOffset, gainOffset;
    lc_u32 rowMin, rowMax;
};

static_assert(sizeof(lc_params) == 35 * 4, "lc_params layout");
static_assert(sizeof(lc_frame) == 22 * 4, "lc_frame layout");

LC_DEVICE float lc_clamp(float v, float lo, float hi) { return fminf(fmaxf(v, lo), hi); }

LC_DEVICE float lc_gain_at(const float* g, const lc_params& p, float px, float py) {
    float gx = px / p.gainCell - 0.5f, gy = py / p.gainCell - 0.5f;
    float cx = lc_clamp(gx, 0.0f, (float)(p.gainGridWidth - 1)), cy = lc_clamp(gy, 0.0f, (float)(p.gainGridHeight - 1));
    int x0 = (int)cx, y0 = (int)cy;
    int x1 = min(x0 + 1, (int)p.gainGridWidth - 1), y1 = min(y0 + 1, (int)p.gainGridHeight - 1);
    float ax = cx - (float)x0, ay = cy - (float)y0;
    lc_u32 gw = p.gainGridWidth;
    float a = g[(lc_u32)y0 * gw + (lc_u32)x0], b = g[(lc_u32)y0 * gw + (lc_u32)x1];
    float c = g[(lc_u32)y1 * gw + (lc_u32)x0], d = g[(lc_u32)y1 * gw + (lc_u32)x1];
    return (a + (b - a) * ax) * (1.0f - ay) + (c + (d - c) * ax) * ay;
}

// where `channel`'s samples saw what green saw at raw (x, y): lateral chromatic aberration
LC_DEVICE void lc_ca_offset(const lc_params& p, lc_u32 channel, float x, float y, float* ox, float* oy) {
    *ox = 0.0f; *oy = 0.0f;
    if (p.hasCA == 0u || channel == 1u) return;
    float ux = x - p.caCx, uy = y - p.caCy;
    float r2 = (ux * ux + uy * uy) / (p.caRadius * p.caRadius);
    float tx, ty, s;
    if (channel == 0u) { tx = p.caRed[0]; ty = p.caRed[1]; s = p.caRed[2] + p.caRed[3] * r2; }
    else { tx = p.caBlue[0]; ty = p.caBlue[1]; s = p.caBlue[2] + p.caBlue[3] * r2; }
    *ox = tx + s * ux; *oy = ty + s * uy;
}

LC_DEVICE void lc_flow_at(const float* fl, const lc_params& p, float px, float py, float* dx, float* dy) {
    float gx = px / (float)p.flowTile - 0.5f, gy = py / (float)p.flowTile - 0.5f;
    float cx = lc_clamp(gx, 0.0f, (float)(p.flowGridWidth - 1)), cy = lc_clamp(gy, 0.0f, (float)(p.flowGridHeight - 1));
    int x0 = (int)cx, y0 = (int)cy;
    int x1 = min(x0 + 1, (int)p.flowGridWidth - 1), y1 = min(y0 + 1, (int)p.flowGridHeight - 1);
    float ax = cx - (float)x0, ay = cy - (float)y0;
    lc_u32 gw = p.flowGridWidth;
    lc_u32 i00 = (lc_u32)y0 * gw + (lc_u32)x0, i10 = (lc_u32)y0 * gw + (lc_u32)x1;
    lc_u32 i01 = (lc_u32)y1 * gw + (lc_u32)x0, i11 = (lc_u32)y1 * gw + (lc_u32)x1;
    *dx = (fl[2 * i00] * (1.0f - ax) + fl[2 * i10] * ax) * (1.0f - ay) + (fl[2 * i01] * (1.0f - ax) + fl[2 * i11] * ax) * ay;
    *dy = (fl[2 * i00 + 1] * (1.0f - ax) + fl[2 * i10 + 1] * ax) * (1.0f - ay) + (fl[2 * i01 + 1] * (1.0f - ax) + fl[2 * i11 + 1] * ax) * ay;
}

extern "C" __global__ void lenticular_merge(const lc_params p,
                                            const unsigned short* __restrict__ mosaics,
                                            const unsigned char* __restrict__ robust,
                                            const float* __restrict__ flows,
                                            const lc_frame* __restrict__ frames,
                                            const float* __restrict__ precision,
                                            const lc_u32* __restrict__ defects,
                                            float* __restrict__ out,
                                            const float* __restrict__ gains) {
    lc_u32 gidx = LC_GLOBAL_X, gidy = LC_GLOBAL_Y;
    if (gidx >= p.rectWidth || gidy >= p.rectHeight) return;
    float X = ((float)(gidx + p.rectX) + 0.5f) / p.scale;
    float Y = ((float)(gidy + p.rectY) + 0.5f) / p.scale;
    float Px = X * 0.5f, Py = Y * 0.5f;
    // kernel shape and trust read bilinearly from the proxy grid (cell centres at i + 0.5)
    float gpx = lc_clamp(Px - 0.5f, 0.0f, (float)(p.proxyWidth - 1)), gpy = lc_clamp(Py - 0.5f, 0.0f, (float)(p.proxyHeight - 1));
    lc_u32 x0 = (lc_u32)gpx, y0 = (lc_u32)gpy;
    lc_u32 x1 = min(x0 + 1u, p.proxyWidth - 1u), y1 = min(y0 + 1u, p.proxyHeight - 1u);
    float bx = gpx - (float)x0, by = gpy - (float)y0;
    lc_u32 i00 = y0 * p.proxyWidth + x0, i10 = y0 * p.proxyWidth + x1, i01 = y1 * p.proxyWidth + x0, i11 = y1 * p.proxyWidth + x1;
    float w00 = (1.0f - bx) * (1.0f - by), w10 = bx * (1.0f - by), w01 = (1.0f - bx) * by, w11 = bx * by;
    lc_u32 plane = p.proxyWidth * p.proxyHeight;
    float pxx = precision[i00] * w00 + precision[i10] * w10 + precision[i01] * w01 + precision[i11] * w11;
    float pyy = precision[plane + i00] * w00 + precision[plane + i10] * w10 + precision[plane + i01] * w01 + precision[plane + i11] * w11;
    float pxy = precision[2 * plane + i00] * w00 + precision[2 * plane + i10] * w10 + precision[2 * plane + i01] * w01 + precision[2 * plane + i11] * w11;
    float trust = 0.0f;
    for (lc_u32 k = 0; k < p.frameCount; k++) {
        lc_u32 o = frames[k].robustOffset;
        trust += ((float)robust[o + i00] * w00 + (float)robust[o + i10] * w10 + (float)robust[o + i01] * w01 + (float)robust[o + i11] * w11) / 255.0f;
    }
    float num0 = 0.0f, num1 = 0.0f, num2 = 0.0f, den0 = 0.0f, den1 = 0.0f, den2 = 0.0f;
    const int W = (int)p.mosaicWidth, H = (int)p.mosaicHeight;
    for (lc_u32 k = 0; k < p.frameCount; k++) {
        const lc_frame f = frames[k];
        lc_u32 ro = f.robustOffset;
        float r = ((float)robust[ro + i00] * w00 + (float)robust[ro + i10] * w10 + (float)robust[ro + i01] * w01 + (float)robust[ro + i11] * w11) / 255.0f;
        float boost = 1.0f;
        if (f.isRef != 0u && trust < p.frameThreshold) {
            r = fmaxf(r, 0.5f);
            float deficit = fminf(1.0f, fmaxf(0.0f, 1.0f - trust / p.frameThreshold));
            boost = 1.0f + (p.referenceBoost - 1.0f) * deficit;
        }
        if (r < 0.004f) continue;
        float ddx, ddy;
        lc_flow_at(flows + 2 * (lc_u64)f.flowOffset, p, Px, Py, &ddx, &ddy);
        float ax = Px + ddx, ay = Py + ddy;
        float w = f.h[6] * ax + f.h[7] * ay + f.h[8];
        float qx = (f.h[0] * ax + f.h[1] * ay + f.h[2]) / w;
        float qy = (f.h[3] * ax + f.h[4] * ay + f.h[5]) / w;
        float fx = 2.0f * qx, fy = 2.0f * qy;
        if (!(fx >= 0.0f) || !(fy >= 0.0f) || fx >= (float)W || fy >= (float)H) continue;
        float gain = f.gain * lc_gain_at(gains + f.gainOffset, p, Px, Py);
        float a = f.pt[0], b = f.pt[1], c = f.pt[2], dd = f.pt[3];
        float t11 = pxx * a + pxy * c, t12 = pxx * b + pxy * dd;
        float t21 = pxy * a + pyy * c, t22 = pxy * b + pyy * dd;
        float fxx = (a * t11 + c * t21) / boost;
        float fxy = (a * t12 + c * t22) / boost;
        float fyy = (b * t12 + dd * t22) / boost;
        int rad = boost > 2.0f ? 2 : 1;      // the widened fallback kernel needs a 5x5 neighbourhood
        lc_i64 base = (lc_i64)(((lc_u64)f.mosaicHi << 32) | (lc_u64)f.mosaicLo);
        int rowMin = (int)f.rowMin, rowMax = (int)f.rowMax;
        for (lc_u32 channel = 0u; channel < 3u; channel++) {
            float offx, offy;
            lc_ca_offset(p, channel, fx, fy, &offx, &offy);
            float px = fx + offx, py = fy + offy;
            int cx = (int)roundf(px - 0.5f), cy = (int)roundf(py - 0.5f);
            float n = 0.0f, dsum = 0.0f;
            for (int oy = -rad; oy <= rad; oy++) {
                int iy = cy + oy;
                if (iy < 0 || iy >= H || iy < rowMin || iy >= rowMax) continue;
                float dy = (float)iy + 0.5f - py;
                for (int ox = -rad; ox <= rad; ox++) {
                    int ix = cx + ox;
                    if (ix < 0 || ix >= W) continue;
                    if (p.cfa[((lc_u32)iy & 1u) * 2u + ((lc_u32)ix & 1u)] != channel) continue;
                    lc_u32 pix = (lc_u32)iy * (lc_u32)W + (lc_u32)ix;
                    if (p.hasDefects != 0u && (defects[pix >> 5] & (1u << (pix & 31u))) != 0u) continue;
                    float dx = (float)ix + 0.5f - px;
                    float dist2 = fmaxf(0.0f, fxx * dx * dx + 2.0f * fxy * dx * dy + fyy * dy * dy);
                    float wt = r * expf(-0.5f * dist2);
                    if (wt < 1e-7f) continue;
                    n += wt * lc_half(mosaics[base + (lc_i64)iy * W + ix]) * gain;
                    dsum += wt;
                }
            }
            if (channel == 0u) { num0 += n; den0 += dsum; }
            else if (channel == 1u) { num1 += n; den1 += dsum; }
            else { num2 += n; den2 += dsum; }
        }
    }
    lc_u64 o = ((lc_u64)gidy * p.rectWidth + gidx) * 3u;
    out[o] = den0 > 1e-9f ? num0 / den0 : 0.0f;
    out[o + 1] = den1 > 1e-9f ? num1 / den1 : 0.0f;
    out[o + 2] = den2 > 1e-9f ? num2 / den2 : 0.0f;
}
"""#

    /// What the same source needs to compile as ordinary C++ (tests on machines without CUDA).
    public static let hostPrelude = #"""
#include <math.h>
#include <stdint.h>
#include <algorithm>
typedef uint32_t lc_u32;
typedef int64_t lc_i64;
typedef uint64_t lc_u64;
using std::min;
struct lc_dim3 { unsigned x, y, z; };
static lc_dim3 blockIdx, threadIdx, blockDim;
#define LC_DEVICE static inline
#define __global__
#define __restrict__ __restrict
#define LC_GLOBAL_X (blockIdx.x * blockDim.x + threadIdx.x)
#define LC_GLOBAL_Y (blockIdx.y * blockDim.y + threadIdx.y)
static inline float lc_half(unsigned short h) {
    unsigned sign = (h >> 15) & 1u, e = (h >> 10) & 0x1fu, m = h & 0x3ffu;
    float v;
    if (e == 0) v = ldexpf((float)m, -24);
    else if (e == 31) v = m ? NAN : INFINITY;
    else v = ldexpf((float)(m | 0x400u), (int)e - 25);
    return sign ? -v : v;
}
"""#

    /// Runs the kernel over the whole grid on the CPU (appended after `source` for tests).
    public static let hostDriver = #"""
extern "C" void lenticular_merge_host(uint32_t width, uint32_t height, const void* params,
                                      uint64_t mosaics, uint64_t robust, uint64_t flows, uint64_t frames,
                                      uint64_t precision, uint64_t defects, uint64_t out, uint64_t gains) {
    const lc_params p = *(const lc_params*)params;
    blockDim = {16, 16, 1};
    unsigned gx = (width + 15) / 16, gy = (height + 15) / 16;
    for (unsigned by = 0; by < gy; by++) for (unsigned bx = 0; bx < gx; bx++) {
        blockIdx = {bx, by, 0};
        for (unsigned ty = 0; ty < 16; ty++) for (unsigned tx = 0; tx < 16; tx++) {
            threadIdx = {tx, ty, 0};
            lenticular_merge(p, (const unsigned short*)mosaics, (const unsigned char*)robust, (const float*)flows,
                             (const lc_frame*)frames, (const float*)precision, (const lc_u32*)defects,
                             (float*)out, (const float*)gains);
        }
    }
}
"""#
}
