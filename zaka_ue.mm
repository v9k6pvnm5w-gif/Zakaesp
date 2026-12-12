// zaka_ue.mm - UE4/UE5 (iOS arm64) generic reader: GObjects / FNamePool / camera / pawns
#include "zaka_ue.h"

#import <Foundation/Foundation.h>
#import <mach/mach.h>
#import <mach-o/dyld.h>
#import <mach-o/loader.h>
#include <cmath>
#include <cstdio>
#include <cctype>
#include <cstring>
#include <algorithm>
#include <mutex>
#include <vector>

namespace zaka {

// ---------------------------------------------------------------- statics
static uintptr_t gBase = 0;
static uintptr_t gEnd  = 0;

static uintptr_t gObjArrRoot = 0;  // address of FUObjectArray
static uintptr_t gObjArr = 0;      // TArray data pointer
static int32_t   gObjCount = 0;
static int32_t   gObjArrOff = 0x10;
static uintptr_t gNames = 0;

static int32_t gClassOff = 0x10;
static int32_t gSuperOff = 0x40;
static bool    gLayoutDone = false;

static int32_t gPcPcmOff = 0;
static int32_t gPovOff   = 0;
static int32_t gCtrlOff  = 0;
static int32_t gRootOff  = 0;
static int32_t gLocOff   = 0;

static uintptr_t gPC = 0;
static uintptr_t gPCM = 0;
static uintptr_t gLocalPawn = 0;

static bool   gReady = false;
static Config gCfg;

static std::mutex gMu;
static std::vector<uintptr_t> gPawns;
static double gLastScan = 0;

Config& cfg() { return gCfg; }
bool ready() { return gReady; }

static std::string hexStr(int32_t v) {
    char b[16];
    snprintf(b, sizeof b, "%X", (unsigned)v);
    return std::string(b);
}
static std::string hexAddr(uintptr_t v) {
    char b[24];
    snprintf(b, sizeof b, "%llX", (unsigned long long)v);
    return std::string(b);
}

// ---------------------------------------------------------------- memory
static inline bool rd(uintptr_t a, void* out, size_t n) {
    if (!a || a < 0x1000) return false;
    vm_size_t got = 0;
    kern_return_t kr = vm_read_overwrite(mach_task_self(), (vm_address_t)a, (vm_size_t)n,
                                         (vm_address_t)out, &got);
    return kr == KERN_SUCCESS && got == (vm_size_t)n;
}

template <class T> static inline bool rdv(uintptr_t a, T& v) { return rd(a, &v, sizeof(T)); }

static inline bool wr(uintptr_t a, const void* src, size_t n) {
    if (!a) return false;
    return vm_write(mach_task_self(), (vm_address_t)a, (vm_address_t)src,
                    (mach_msg_type_number_t)n) == KERN_SUCCESS;
}

static std::string strFromId(uint32_t id);

// ---------------------------------------------------------------- image
static void findImage() {
    for (uint32_t i = 0; i < _dyld_image_count(); i++) {
        const mach_header_64* h = (const mach_header_64*)_dyld_get_image_header(i);
        if (!h || h->magic != MH_MAGIC_64) continue;
        if (h->filetype != MH_EXECUTE) continue;
        const char* nm = _dyld_get_image_name(i);
        if (nm && strstr(nm, "/usr/lib/dyld")) continue;

        intptr_t slide = _dyld_get_image_vmaddr_slide(i);
        uintptr_t base = (uintptr_t)h;
        uintptr_t end  = base;
        const uint8_t* p = (const uint8_t*)(h + 1);
        for (uint32_t c = 0; c < h->ncmds; c++) {
            const load_command* lc = (const load_command*)p;
            if (lc->cmdsize == 0) break;
            if (lc->cmd == LC_SEGMENT_64) {
                const segment_command_64* sg = (const segment_command_64*)lc;
                uintptr_t e = (uintptr_t)(sg->vmaddr + sg->vmsize) + (uintptr_t)slide;
                if (e > end) end = e;
            }
            p += lc->cmdsize;
        }
        if (end > base + 0x100000) { gBase = base; gEnd = end; return; }
    }
}

struct Range { uintptr_t a, b; };

static std::vector<Range> dataRanges() {
    std::vector<Range> v;
    if (!gBase) return v;
    const mach_header_64* h = (const mach_header_64*)gBase;
    intptr_t slide = 0;
    for (uint32_t i = 0; i < _dyld_image_count(); i++)
        if ((uintptr_t)_dyld_get_image_header(i) == gBase) {
            slide = _dyld_get_image_vmaddr_slide(i);
            break;
        }

    const uint8_t* p = (const uint8_t*)(h + 1);
    for (uint32_t c = 0; c < h->ncmds; c++) {
        const load_command* lc = (const load_command*)p;
        if (lc->cmdsize == 0) break;
        if (lc->cmd == LC_SEGMENT_64) {
            const segment_command_64* sg = (const segment_command_64*)lc;
            if (strncmp(sg->segname, "__DATA", 6) == 0) {
                uintptr_t a = (uintptr_t)(sg->vmaddr + (uint64_t)slide);
                v.push_back({a, a + (uintptr_t)sg->vmsize});
            }
        }
        p += lc->cmdsize;
    }
    return v;
}

// ---------------------------------------------------------------- names
static std::string nameOf(uintptr_t obj) {
    if (!obj) return std::string();
    uint32_t id = 0;
    if (!rdv(obj + 0x18, id)) return std::string();
    return strFromId(id);
}

static bool isA(uintptr_t obj, const char* frag) {
    if (!obj) return false;
    uintptr_t c = 0;
    if (!rdv(obj + gClassOff, c) || !c) return false;
    uintptr_t seen[48];
    int nseen = 0;
    for (int i = 0; i < 48 && c; i++) {
        std::string n = nameOf(c);
        if (!n.empty() && n.find(frag) != std::string::npos) return true;
        for (int k = 0; k < nseen; k++)
            if (seen[k] == c) return false;
        if (nseen < 48) seen[nseen++] = c;
        uintptr_t up = 0;
        if (!rdv(c + gSuperOff, up) || !up) return false;
        c = up;
    }
    return false;
}

static std::string strFromId(uint32_t id) {
    std::string out;
    if (!gNames) return out;
    uint32_t block = id >> 16, off = id & 0xFFFF;
    if (block > 0x1FFF) return out;
    uintptr_t bp = 0;
    if (!rdv(gNames + 0x10 + (uintptr_t)block * 8, bp) || bp < 0x100000000ull) return out;
    uintptr_t e = bp + (uintptr_t)off * 2;
    uint16_t hdr = 0;
    if (!rdv(e, hdr)) return out;
    int len = hdr >> 1;
    bool wide = (hdr & 1) != 0;
    if (len <= 0 || len > 512) return out;
    out.resize((size_t)len);
    if (wide) {
        std::vector<uint16_t> buf((size_t)len + 1, 0);
        if (!rd(e + 2, buf.data(), (size_t)len * 2)) return std::string();
        for (int i = 0; i < len; i++) out[(size_t)i] = (char)(buf[(size_t)i] & 0x7F);
    } else {
        if (!rd(e + 2, &out[0], (size_t)len)) return std::string();
    }
    return out;
}

// ---------------------------------------------------------------- static scan
static bool checkFNamePool(uintptr_t p) {
    uint32_t cur = 0, cursor = 0;
    if (!rdv(p + 0x08, cur) || !rdv(p + 0x0C, cursor)) return false;
    if (cur > 0x2000 || cursor > 0x40000) return false;
    uintptr_t b0 = 0;
    if (!rdv(p + 0x10, b0) || b0 < 0x100000000ull) return false;
    uint16_t hdr = 0;
    if (!rdv(b0, hdr)) return false;
    if (hdr != 8) return false;
    char t[8] = {0};
    if (!rd(b0 + 2, t, 4)) return false;
    return memcmp(t, "None", 4) == 0;
}

static bool checkGObjects(uintptr_t p, int32_t& arrOffOut, uintptr_t& arrOut, int32_t& cntOut) {
    static const int32_t tries[] = {0x10, 0x08, 0x18, 0x00, 0x20};
    for (int t = 0; t < 5; t++) {
        int32_t off = tries[t];
        uintptr_t arr = 0;
        int32_t cnt = 0, mx = 0;
        if (!rdv(p + off, arr) || !rdv(p + off + 4, cnt) || !rdv(p + off + 8, mx)) continue;
        if (cnt < 1000 || cnt > 3000000) continue;
        if (mx < cnt || mx > 6000000) continue;
        if (arr < 0x100000000ull || (arr & 7)) continue;

        int good = 0;
        for (int i = 0; i < 8; i++) {
            uintptr_t item = 0, obj = 0, vt = 0;
            int32_t idx = (int32_t)((int64_t)i * (cnt - 1) / 8);
            if (!rdv(arr + (uintptr_t)idx * 8, item) || !item) continue;
            if (!rdv(item, obj) || obj < 0x100000000ull) continue;
            if (!rdv(obj, vt) || vt < gBase || vt >= gEnd) continue;
            good++;
        }
        if (good >= 4) { arrOffOut = off; arrOut = arr; cntOut = cnt; return true; }
    }
    return false;
}

static void scanForStatics() {
    std::vector<Range> ranges = dataRanges();
    const size_t CH = 1 << 20;
    std::vector<uint8_t> buf(CH);

    uintptr_t bestGO = 0, bestArr = 0;
    int32_t bestCnt = 0, bestOff = 0;
    uintptr_t bestNames = 0;

    for (size_t ri = 0; ri < ranges.size(); ri++) {
        Range r = ranges[ri];
        for (uintptr_t a = r.a; a < r.b; a += CH) {
            size_t n = (size_t)std::min<uintptr_t>(CH, r.b - a);
            if (n < 0x40) break;
            if (!rd(a, buf.data(), n)) continue;
            for (size_t o = 0; o + 0x30 <= n; o += 8) {
                uintptr_t addr = a + o;
                {
                    uint32_t cur = 0;
                    memcpy(&cur, buf.data() + o + 0x08, 4);
                    if (cur < 0x2000) {
                        uintptr_t b0 = 0;
                        memcpy(&b0, buf.data() + o + 0x10, 8);
                        if (b0 > 0x100000000ull && checkFNamePool(addr)) bestNames = addr;
                    }
                }
                {
                    uintptr_t arr = 0;
                    int32_t cnt = 0;
                    memcpy(&arr, buf.data() + o + 0x10, 8);
                    memcpy(&cnt, buf.data() + o + 0x14, 4);
                    if (arr > 0x100000000ull && cnt > 50000 && cnt < 3000000) {
                        int32_t aoff = 0, cc = 0;
                        uintptr_t ao = 0;
                        if (checkGObjects(addr, aoff, ao, cc) && cc > bestCnt) {
                            bestGO = addr; bestCnt = cc; bestOff = aoff; bestArr = ao;
                        }
                    }
                }
            }
        }
    }
    gObjArrRoot = bestGO; gObjArr = bestArr; gObjCount = bestCnt; gObjArrOff = bestOff;
    gNames = bestNames;
}

// ---------------------------------------------------------------- layout detect
static bool detectClassOff() {
    static const int32_t cands[] = {0x10, 0x18, 0x20, 0x28, 0x30};
    int32_t best = 0, bestScore = 0;
    for (int t = 0; t < 5; t++) {
        int32_t co = cands[t];
        int score = 0;
        for (int i = 0; i < 64; i++) {
            uintptr_t item = 0, obj = 0, cls = 0, meta = 0;
            int32_t idx = (int32_t)((int64_t)i * (gObjCount - 1) / 64);
            if (!rdv(gObjArr + (uintptr_t)idx * 8, item) || !item) continue;
            if (!rdv(item, obj) || !obj) continue;
            if (!rdv(obj + co, cls) || !cls) continue;
            if (!rdv(cls + co, meta) || !meta) continue;
            std::string mn = nameOf(meta);
            if (mn == "Class" || mn == "BlueprintGeneratedClass" ||
                mn == "WidgetBlueprintGeneratedClass") score++;
        }
        if (score > bestScore) { bestScore = score; best = co; }
    }
    if (bestScore < 6) return false;
    gClassOff = best;
    return true;
}

static bool detectSuperOff() {
    uintptr_t sample = 0;
    for (int i = 0; i < 4000 && !sample; i++) {
        uintptr_t item = 0, obj = 0, cls = 0;
        if (!rdv(gObjArr + (uintptr_t)i * 8, item) || !item) continue;
        if (!rdv(item, obj) || !obj) continue;
        if (!rdv(obj + gClassOff, cls) || !cls) continue;
        std::string n = nameOf(cls);
        if (n.find("Pawn") != std::string::npos) sample = cls;
    }
    if (!sample) return false;

    int32_t best = 0, bestScore = 0;
    for (int32_t off = 0x18; off <= 0x120; off += 8) {
        uintptr_t c = sample;
        int depth = 0;
        std::string last;
        uintptr_t seen[64];
        int ns = 0;
        bool loop = false;
        while (c && depth < 40) {
            for (int k = 0; k < ns; k++)
                if (seen[k] == c) { loop = true; break; }
            if (loop) break;
            if (ns < 64) seen[ns++] = c;
            last = nameOf(c);
            uintptr_t up = 0;
            if (!rdv(c + off, up) || !up) break;
            c = up;
            depth++;
        }
        if (last == "Object" && depth >= 3) {
            int score = depth;
            if (score > bestScore) { bestScore = score; best = off; }
        }
    }
    if (!best) return false;
    gSuperOff = best;
    return true;
}

// ---------------------------------------------------------------- graph walk
static bool findChild(uintptr_t obj, const char* frag, int32_t& offOut, uintptr_t& ptrOut,
                      int32_t lo = 0x00, int32_t hi = 0x800) {
    if (hi > 0x2000) hi = 0x2000;
    std::vector<uint8_t> buf((size_t)hi + 8, 0);
    if (!rd(obj, buf.data(), buf.size())) return false;
    for (int32_t o = lo; o + 8 <= hi; o += 8) {
        uintptr_t p = 0;
        memcpy(&p, buf.data() + o, 8);
        if (p < 0x100000000ull || (p & 7)) continue;
        if (isA(p, frag)) { offOut = o; ptrOut = p; return true; }
    }
    return false;
}

static bool findPOV(uintptr_t pcm) {
    const size_t n = 0xC00;
    std::vector<uint8_t> buf(n, 0);
    if (!rd(pcm, buf.data(), n)) return false;
    for (size_t o = 0; o + 0x1C <= n; o += 4) {
        float f[7];
        memcpy(f, buf.data() + o, sizeof(f));
        bool ok = true;
        for (int k = 0; k < 3; k++)
            if (!std::isfinite(f[k]) || std::fabs(f[k]) > 1.0e6f) ok = false;
        for (int k = 3; k < 6; k++)
            if (!std::isfinite(f[k]) || std::fabs(f[k]) > 720.0f) ok = false;
        if (!ok) continue;
        if (std::fabs(f[3]) > 89.0f) continue;
        if (!(f[6] > 15.0f && f[6] < 170.0f)) continue;
        if (std::fabs(f[0]) < 1.0f && std::fabs(f[1]) < 1.0f && std::fabs(f[2]) < 1.0f) continue;
        gPovOff = (int32_t)o;
        return true;
    }
    return false;
}

struct PawnCand { int32_t off; uintptr_t pawn; };

static bool readLoc(uintptr_t pawn, Vec3& v) {
    if (!gRootOff || !gLocOff) return false;
    uintptr_t comp = 0;
    if (!rdv(pawn + gRootOff, comp) || comp < 0x100000000ull) return false;
    return rd(comp + gLocOff, &v, sizeof(v));
}

static bool findLocalPawn(const Camera& cam) {
    std::vector<PawnCand> cands;
    const int32_t hi = 0x900;
    std::vector<uint8_t> buf((size_t)hi, 0);
    if (!rd(gPC, buf.data(), buf.size())) return false;
    for (int32_t o = 0; o + 8 <= hi; o += 8) {
        uintptr_t p = 0;
        memcpy(&p, buf.data() + o, 8);
        if (p < 0x100000000ull || (p & 7)) continue;
        if (isA(p, "Pawn")) cands.push_back({o, p});
        if (cands.size() > 6) break;
    }
    if (cands.empty()) return false;

    float bestErr = 1e9f;
    int32_t bestRoot = 0, bestLoc = 0;
    uintptr_t bestPawn = 0;

    for (size_t ci = 0; ci < cands.size(); ci++) {
        const int32_t rhi = 0x600;
        std::vector<uint8_t> pb((size_t)rhi, 0);
        if (!rd(cands[ci].pawn, pb.data(), pb.size())) continue;
        for (int32_t ro = 0x80; ro + 8 <= rhi; ro += 8) {
            uintptr_t comp = 0;
            memcpy(&comp, pb.data() + ro, 8);
            if (comp < 0x100000000ull || (comp & 7)) continue;
            if (!isA(comp, "SceneComponent")) continue;
            uint8_t cb[0x300];
            if (!rd(comp, cb, sizeof(cb))) continue;
            for (int32_t lo = 0x80; lo + 12 <= 0x300; lo += 4) {
                float f[3];
                memcpy(f, cb + lo, 12);
                if (!std::isfinite(f[0]) || !std::isfinite(f[1]) || !std::isfinite(f[2])) continue;
                if (std::fabs(f[0]) > 3.0e5f || std::fabs(f[1]) > 3.0e5f ||
                    std::fabs(f[2]) > 3.0e5f) continue;
                float dx = f[0] - cam.loc.x, dy = f[1] - cam.loc.y, dz = f[2] - cam.loc.z;
                float err = sqrtf(dx * dx + dy * dy + dz * dz);
                if (err < bestErr) {
                    bestErr = err; bestRoot = ro; bestLoc = lo; bestPawn = cands[ci].pawn;
                }
            }
        }
    }
    if (!bestPawn || bestErr > 400.0f) return false;
    gRootOff = bestRoot; gLocOff = bestLoc; gLocalPawn = bestPawn;
    return true;
}

static float normDeg(float a) {
    while (a > 180.0f) a -= 360.0f;
    while (a < -180.0f) a += 360.0f;
    return a;
}

static bool findControlRotation(const Camera& cam) {
    if (!gPC) return false;
    const int32_t n = 0xC00;
    std::vector<uint8_t> buf((size_t)n, 0);
    if (!rd(gPC, buf.data(), n)) return false;
    int32_t bestOff = 0;
    float bestErr = 1e9f;
    for (int32_t o = 0; o + 12 <= n; o += 4) {
        float f[3];
        memcpy(f, buf.data() + o, 12);
        if (!std::isfinite(f[0]) || !std::isfinite(f[1]) || !std::isfinite(f[2])) continue;
        if (std::fabs(f[0]) > 89.9f) continue;
        float ep = std::fabs(f[0] - cam.rot.pitch);
        float ey = std::fabs(normDeg(f[1] - cam.rot.yaw));
        if (ep > 4.0f || ey > 4.0f) continue;
        float err = ep + ey;
        if (err < bestErr) { bestErr = err; bestOff = o; }
    }
    if (!bestOff) return false;
    gCtrlOff = bestOff;
    return true;
}

// ---------------------------------------------------------------- public api
static Camera readCamera() {
    Camera c;
    c.loc.x = c.loc.y = c.loc.z = 0.0f;
    c.rot.pitch = c.rot.yaw = c.rot.roll = 0.0f;
    c.fov = gCfg.fov;
    c.ok = false;
    if (!gPCM || !gPovOff) return c;
    float f[7];
    if (!rd(gPCM + gPovOff, f, sizeof(f))) return c;
    c.loc.x = f[0]; c.loc.y = f[1]; c.loc.z = f[2];
    c.rot.pitch = f[3]; c.rot.yaw = f[4]; c.rot.roll = f[5];
    if (f[6] > 15.0f && f[6] < 170.0f) c.fov = f[6];
    c.ok = std::isfinite(c.loc.x) && std::isfinite(c.rot.yaw);
    return c;
}

Camera camera() { return readCamera(); }

static void refreshPawns() {
    std::vector<uintptr_t> out;
    out.reserve(64);
    for (int32_t i = 0; i < gObjCount; i++) {
        uintptr_t item = 0, obj = 0;
        if (!rdv(gObjArr + (uintptr_t)i * 8, item) || !item) continue;
        if (!rdv(item, obj) || obj < 0x100000000ull) continue;
        if (obj == gLocalPawn) continue;
        if (!isA(obj, "Pawn")) continue;
        std::string n = nameOf(obj);
        if (n.rfind("Default__", 0) == 0) continue;
        out.push_back(obj);
    }
    std::lock_guard<std::mutex> lk(gMu);
    gPawns.swap(out);
}

std::vector<Target> collect() {
    std::vector<Target> res;
    Camera c = readCamera();
    if (!c.ok) return res;

    double now = CFAbsoluteTimeGetCurrent();
    if (now - gLastScan > 2.0) {
        gLastScan = now + 30.0;
        refreshPawns();
        gLastScan = CFAbsoluteTimeGetCurrent();
    }

    std::vector<uintptr_t> copy;
    {
        std::lock_guard<std::mutex> lk(gMu);
        copy = gPawns;
    }
    const float unit = (float)(gCfg.unit > 0 ? gCfg.unit : 100);
    for (size_t i = 0; i < copy.size(); i++) {
        Vec3 loc;
        if (!readLoc(copy[i], loc)) continue;
        float dx = loc.x - c.loc.x, dy = loc.y - c.loc.y, dz = loc.z - c.loc.z;
        float d = sqrtf(dx * dx + dy * dy + dz * dz) / unit;
        if (!std::isfinite(d) || d < 0.5f || d > gCfg.maxDist) continue;
        Target t;
        t.pawn = copy[i];
        t.loc = loc;
        t.dist = d;
        res.push_back(t);
    }
    return res;
}

bool worldToScreen(const Vec3& w, const Camera& c, float sw, float sh, float& sx, float& sy) {
    if (!c.ok) return false;
    const float D2R = 3.14159265358979f / 180.0f;
    float sp = sinf(c.rot.pitch * D2R), cp = cosf(c.rot.pitch * D2R);
    float syw = sinf(c.rot.yaw * D2R), cy = cosf(c.rot.yaw * D2R);
    float sr = sinf(c.rot.roll * D2R), cr = cosf(c.rot.roll * D2R);

    float Xx = cp * cy,                  Xy = cp * syw,                  Xz = sp;
    float Yx = sr * sp * cy - cr * syw,  Yy = sr * sp * syw + cr * cy,   Yz = -sr * cp;
    float Zx = -(cr * sp * cy) - sr * syw, Zy = cy * sr - cr * sp * syw, Zz = cr * cp;

    float dx = w.x - c.loc.x, dy = w.y - c.loc.y, dz = w.z - c.loc.z;
    float tx = dx * Xx + dy * Xy + dz * Xz;
    float ty = dx * Yx + dy * Yy + dz * Yz;
    float tz = dx * Zx + dy * Zy + dz * Zz;

    if (tx < 1.0f) return false;

    float halfH = tanf(c.fov * 0.5f * D2R);
    if (halfH < 0.01f) halfH = 0.01f;
    float halfV = halfH * (sh / sw);

    float nx = ty / (tx * halfH);
    float ny = tz / (tx * halfV);
    sx = (sw * 0.5f) * (1.0f + nx);
    sy = (sh * 0.5f) * (1.0f - ny);
    return true;
}

bool aimStep(const Vec3& world) {
    if (!gPC || !gCtrlOff) return false;
    Camera c = readCamera();
    if (!c.ok) return false;

    float dx = world.x - c.loc.x, dy = world.y - c.loc.y, dz = world.z - c.loc.z;
    float horiz = sqrtf(dx * dx + dy * dy);
    if (horiz < 1.0f) return false;

    const float R2D = 180.0f / 3.14159265358979f;
    float wantYaw = atan2f(dy, dx) * R2D;
    float wantPitch = atan2f(dz, horiz) * R2D;

    float dyaw = normDeg(wantYaw - c.rot.yaw);
    float dpitch = wantPitch - c.rot.pitch;

    float s = gCfg.aimSmooth / 10.0f;
    if (s < 0.08f) s = 0.08f;
    if (s > 1.0f) s = 1.0f;

    float np = c.rot.pitch + dpitch * s;
    if (np > 89.0f) np = 89.0f;
    if (np < -89.0f) np = -89.0f;
    float ny = normDeg(c.rot.yaw + dyaw * s);

    float buf[3] = {np, ny, 0.0f};
    return wr(gPC + gCtrlOff, buf, sizeof(buf));
}

// ---------------------------------------------------------------- init
void reset() {
    gReady = false;
    gLayoutDone = false;
    gBase = gEnd = 0;
    gObjArr = 0; gObjCount = 0; gObjArrRoot = 0; gNames = 0;
    gClassOff = 0x10; gSuperOff = 0x40;
    gPcPcmOff = gPovOff = gCtrlOff = gRootOff = gLocOff = 0;
    gPC = gPCM = gLocalPawn = 0;
    std::lock_guard<std::mutex> lk(gMu);
    gPawns.clear();
}

bool init() {
    if (gReady) return true;

    if (!gBase) {
        findImage();
        if (!gBase) return false;
        scanForStatics();
        if (!gObjArr || !gNames) {
            logLine("init: GObjects/GNames not found");
            return false;
        }
        logLine("image base=0x" + hexAddr(gBase) + " size=0x" + hexAddr(gEnd - gBase) +
                " GObjects=0x" + hexAddr(gObjArrRoot) + " count=" + std::to_string(gObjCount) +
                " GNames=0x" + hexAddr(gNames));
    }

    if (!gLayoutDone) {
        if (!detectClassOff()) { logLine("init: classOffset not detected"); return false; }
        if (!detectSuperOff()) { logLine("init: superOffset not detected"); return false; }
        gLayoutDone = true;
        logLine("layout class=0x" + hexStr(gClassOff) + " super=0x" + hexStr(gSuperOff));
    }

    if (!gPC) {
        for (int32_t i = 0; i < gObjCount; i++) {
            uintptr_t item = 0, obj = 0;
            if (!rdv(gObjArr + (uintptr_t)i * 8, item) || !item) continue;
            if (!rdv(item, obj) || obj < 0x100000000ull) continue;
            std::string n = nameOf(obj);
            if (n.rfind("Default__", 0) == 0) continue;
            if (!isA(obj, "PlayerController")) continue;
            int32_t off = 0;
            uintptr_t pcm = 0;
            if (!findChild(obj, "PlayerCameraManager", off, pcm)) continue;
            gPC = obj; gPcPcmOff = off; gPCM = pcm;
            logLine("PC=0x" + hexAddr(gPC) + " pcmOff=0x" + hexStr(off) +
                    " PCM=0x" + hexAddr(pcm));
            break;
        }
        if (!gPC) { logLine("init: PlayerController not found"); return false; }
    }

    if (!gPovOff) {
        if (!findPOV(gPCM)) { logLine("init: camera POV not found"); return false; }
        logLine("camera povOff=0x" + hexStr(gPovOff));
    }

    Camera cam = readCamera();
    if (!cam.ok) return false;

    if (!gLocalPawn) {
        if (!findLocalPawn(cam)) { logLine("init: local pawn not found"); return false; }
        logLine("pawn local=0x" + hexAddr(gLocalPawn) + " rootOff=0x" + hexStr(gRootOff) +
                " locOff=0x" + hexStr(gLocOff));
    }

    if (!gCtrlOff) {
        if (!findControlRotation(cam)) logLine("init: ControlRotation not found (aim off)");
        else logLine("aim ctrlOff=0x" + hexStr(gCtrlOff));
    }

    refreshPawns();
    gReady = true;
    logLine("init: READY");
    return true;
}

// ---------------------------------------------------------------- report
std::string report() {
    std::string s;
    s += "== ZakaESP iOS report ==\n";
    s += "image   : 0x" + hexAddr(gBase) + "\n";
    s += "GObjects: 0x" + hexAddr(gObjArrRoot) + "  count=" + std::to_string(gObjCount) + "\n";
    s += "GNames  : 0x" + hexAddr(gNames) + "\n";
    s += "class   : 0x" + hexStr(gClassOff) + "  super: 0x" + hexStr(gSuperOff) + "\n";
    s += "PC      : 0x" + hexAddr(gPC) + "  PCM: 0x" + hexAddr(gPCM) + "\n";
    s += "pov     : 0x" + hexStr(gPovOff) + "  ctrl: 0x" + hexStr(gCtrlOff) + "\n";
    s += "pawn    : root 0x" + hexStr(gRootOff) + "  loc 0x" + hexStr(gLocOff) + "\n";
    Camera c = readCamera();
    if (c.ok) {
        char b[256];
        snprintf(b, sizeof b, "camera  : %.0f %.0f %.0f | %.1f %.1f %.1f | fov %.1f\n",
                 c.loc.x, c.loc.y, c.loc.z, c.rot.pitch, c.rot.yaw, c.rot.roll, c.fov);
        s += b;
    } else {
        s += "camera  : not readable\n";
    }
    size_t np = 0;
    {
        std::lock_guard<std::mutex> lk(gMu);
        np = gPawns.size();
    }
    s += "pawns   : " + std::to_string(np) + "\n";
    return s;
}

// ---------------------------------------------------------------- log / config
std::string logPath() {
    static std::string p;
    if (!p.empty()) return p;
    const char* jb = "/var/mobile/zakaesp.log";
    FILE* f = fopen(jb, "a");
    if (f) { fclose(f); p = jb; return p; }
    NSString* t = [NSTemporaryDirectory() stringByAppendingPathComponent:@"zakaesp.log"];
    if (t) p = std::string([t UTF8String]);
    return p;
}

void logLine(const std::string& s) {
    static bool first = true;
    FILE* f = fopen(logPath().c_str(), "a");
    if (!f) return;
    if (first) {
        first = false;
        fprintf(f, "\n===== ZakaESP boot =====\n");
    }
    fprintf(f, "[%s] %s\n", [[[NSDate date] description] UTF8String], s.c_str());
    fclose(f);
}

void loadConfig() {
    const char* jb = "/var/mobile/zakaesp.cfg";
    static char tmp[512];
    tmp[0] = 0;
    NSString* t = [NSTemporaryDirectory() stringByAppendingPathComponent:@"zakaesp.cfg"];
    if (t) strncpy(tmp, [t UTF8String], sizeof(tmp) - 1);

    FILE* f = fopen(jb, "r");
    if (!f && tmp[0]) f = fopen(tmp, "r");
    if (!f) return;

    char line[256];
    while (fgets(line, sizeof line, f)) {
        char* eq = strchr(line, '=');
        if (!eq) continue;
        *eq = 0;
        std::string k(line), v(eq + 1);
        k.erase(std::remove_if(k.begin(), k.end(), [](char c){ return std::isspace((unsigned char)c) != 0; }), k.end());
        v.erase(std::remove_if(v.begin(), v.end(), [](char c){ return std::isspace((unsigned char)c) != 0; }), v.end());
        if (k.empty() || v.empty()) continue;
        float fv = (float)atof(v.c_str());
        bool bv = (fv != 0.0f) || v == "true" || v == "on";
        if (k == "esp") gCfg.esp = bv;
        else if (k == "aim") gCfg.aim = bv;
        else if (k == "boxes") gCfg.boxes = bv;
        else if (k == "lines") gCfg.lines = bv;
        else if (k == "crosshair") gCfg.crosshair = bv;
        else if (k == "distText") gCfg.distText = bv;
        else if (k == "maxDist") gCfg.maxDist = fv;
        else if (k == "fov") gCfg.fov = fv;
        else if (k == "aimSmooth") gCfg.aimSmooth = fv;
        else if (k == "aimRadius") gCfg.aimRadius = fv;
        else if (k == "aimRange") gCfg.aimRange = fv;
        else if (k == "headHeight") gCfg.headHeight = fv;
        else if (k == "unit") gCfg.unit = (int)fv;
    }
    fclose(f);
}

} // namespace zaka
