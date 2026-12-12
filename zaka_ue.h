#pragma once
#include <stdint.h>
#include <string>
#include <vector>

namespace zaka {

struct Vec3 { float x, y, z; };
struct Rot  { float pitch, yaw, roll; };

struct Target {
    uintptr_t pawn;
    Vec3      loc;
    float     dist;   // meters
};

struct Camera {
    Vec3  loc;
    Rot   rot;
    float fov;
    bool  ok;
};

struct Config {
    bool  esp        = true;
    bool  aim        = false;
    bool  boxes      = true;
    bool  distText   = true;
    bool  lines      = false;
    bool  crosshair  = true;

    float maxDist    = 300.0f;  // meters
    float fov        = 80.0f;   // fallback if FOV not found
    float aimSmooth  = 4.0f;    // 1 = slow / 10 = hard
    float aimRadius  = 140.0f;  // px around crosshair
    float aimRange   = 200.0f;  // meters
    float headHeight = 165.0f;  // uu, for box top
    int   unit       = 100;     // uu per meter
};

Config& cfg();

bool  init();          // detect everything (idempotent)
void  reset();
bool  ready();

Camera camera();
std::vector<Target> collect();
bool  worldToScreen(const Vec3& w, const Camera& c, float sw, float sh, float& sx, float& sy);
bool  aimStep(const Vec3& world);

std::string report();
std::string logPath();
void  logLine(const std::string& s);
void  loadConfig();

} // namespace zaka
