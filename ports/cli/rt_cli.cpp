// =====================================================================
// rt_cli.cpp — コマンドラインのレンダラ (動作確認・一括レンダリング用)
// Command-line renderer:
//   rt_cli scene.json out.png [--time 1.5] [--quality preview|medium|full] [--spp N] [--size WxH] [--threads N]
//   rt_cli scene.json frames_dir --animation      (PNG 連番 / numbered PNG frames)
//   rt_cli scene.json movie.mp4 --animation       (MP4 / H.264)
// =====================================================================
#include <chrono>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <string>
#include "rt_core.h"
#include "rt_video.h"
#include <memory>

int main(int argc, char** argv) {
    if (argc < 3) {
        std::printf("usage: rt_cli scene.json out.png [--time T] [--quality preview|medium|full] [--spp N] [--size WxH] [--threads N] [--no-denoise] [--no-adaptive]\n"
                    "       rt_cli scene.json out_dir|movie.mp4 --animation [--quality ...]\n");
        return 1;
    }
    std::string scenePath = argv[1], out = argv[2];
    rt::RenderRequest req;
    bool animation = false;
    for (int i = 3; i < argc; ++i) {
        std::string a = argv[i];
        auto next = [&]() { return i + 1 < argc ? std::string(argv[++i]) : std::string(); };
        if (a == "--time") req.time = std::atof(next().c_str());
        else if (a == "--spp") req.samplesPerPixel = std::atoi(next().c_str());
        else if (a == "--threads") req.threads = std::atoi(next().c_str());
        else if (a == "--size") { std::string s = next(); std::sscanf(s.c_str(), "%dx%d", &req.width, &req.height); }
        else if (a == "--quality") { std::string q = next(); req.quality = q == "preview" ? rt::Quality::Preview : (q == "medium" ? rt::Quality::Medium : rt::Quality::Full); }
        else if (a == "--animation") animation = true;
        else if (a == "--no-denoise") req.denoise = false;
        else if (a == "--no-adaptive") req.adaptive = false;
    }
    std::string err;
    auto scene = rt::Scene::loadFile(scenePath, &err);
    if (!scene) { std::fprintf(stderr, "error: %s\n", err.c_str()); return 2; }
    std::printf("scene: %zu objects, %zu lights, %zu materials\n", scene->objectCount(), scene->lightCount(), scene->materialCount());
    rt::Renderer r;
    auto renderOne = [&](double t, const std::string& path) {
        auto t0 = std::chrono::steady_clock::now();
        rt::RenderRequest q = req; q.time = t;
        rt::Image img = r.render(*scene, q, [](double p, const rt::Image*) { std::fprintf(stderr, "\r%5.1f%%", p * 100); }, nullptr);
        double sec = std::chrono::duration<double>(std::chrono::steady_clock::now() - t0).count();
        bool ok = rt::writePNG(path, img.width, img.height, rt::toRGBA8(img, scene->settings()));
        std::printf("\r%s %dx%d  %.2f s%s\n", path.c_str(), img.width, img.height, sec, ok ? "" : "  (write failed)");
        return ok;
    };
    if (!animation) return renderOne(req.time, out) ? 0 : 3;
    rt::AnimationInfo a = scene->animation();
    if (a.duration <= 0) { std::fprintf(stderr, "the scene has no animation\n"); return 4; }
    int frames = std::max(1, (int)(a.duration * a.fps + 0.5));
    if (out.size() > 4 && out.compare(out.size() - 4, 4, ".mp4") == 0) {   // MP4 に書き出す
        std::unique_ptr<rt::VideoWriter> vw;
        std::string used;
        for (int f = 0; f < frames; ++f) {
            rt::RenderRequest q = req; q.time = f / a.fps;
            rt::Image img = r.render(*scene, q, nullptr, nullptr);
            if (!vw) {
                vw = rt::VideoWriter::open(out, img.width, img.height, a.fps, 0, &err, &used);
                if (!vw) { std::fprintf(stderr, "MP4: %s\n", err.c_str()); return 5; }
            }
            if (!vw->addFrame(rt::toRGBA8(img, scene->settings()).data())) { std::fprintf(stderr, "MP4: write failed\n"); return 5; }
            std::printf("\rframe %d / %d", f + 1, frames); std::fflush(stdout);
        }
        bool ok = vw->finish();
        std::printf("\n%s (%s)%s\n", out.c_str(), used.c_str(), ok ? "" : "  (finish failed)");
        return ok ? 0 : 5;
    }
    for (int f = 0; f < frames; ++f) {
        char name[64]; std::snprintf(name, sizeof name, "/frame_%04d.png", f);
        if (!renderOne(f / a.fps, out + name)) return 3;
    }
    return 0;
}
