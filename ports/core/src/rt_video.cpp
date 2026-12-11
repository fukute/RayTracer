// =====================================================================
// rt_video.cpp — MP4 (H.264) の書き出し: Windows は Media Foundation、それ以外は ffmpeg コマンド
// MP4 writer: Media Foundation on Windows, the ffmpeg command elsewhere (and as a fallback).
// =====================================================================
#include "rt_video.h"
#include <algorithm>
#include <cstdio>
#include <cstdlib>
#include <cstring>

#ifdef _WIN32
#ifndef NOMINMAX
#define NOMINMAX
#endif
#include <windows.h>
#include <mfapi.h>
#include <mferror.h>
#include <mfidl.h>
#include <mfreadwrite.h>
#pragma comment(lib, "mfplat.lib")
#pragma comment(lib, "mfreadwrite.lib")
#pragma comment(lib, "mfuuid.lib")
#pragma comment(lib, "ole32.lib")
#define popen _popen
#define pclose _pclose
#endif

namespace rt {

// ---------------------------------------------------------------- ffmpeg コマンドに生の画素を流す
class FfmpegWriter : public VideoWriter {
public:
    FILE* pipe = nullptr;
    int w = 0, h = 0, srcW = 0;
    std::vector<unsigned char> row;

    static std::string quote(const std::string& s) {
#ifdef _WIN32
        return "\"" + s + "\"";
#else
        std::string o = "'";
        for (char c : s) { if (c == '\'') o += "'\\''"; else o.push_back(c); }
        return o + "'";
#endif
    }
    static const char* exe() {
        const char* e = std::getenv("RT_FFMPEG");
        return e && *e ? e : "ffmpeg";
    }
    static bool found() {
#ifdef _WIN32
        std::string cmd = std::string(exe()) + " -hide_banner -version >NUL 2>&1";
#else
        std::string cmd = std::string(exe()) + " -hide_banner -version >/dev/null 2>&1";
#endif
        return std::system(cmd.c_str()) == 0;
    }
    bool open(const std::string& path, int width, int height, int fullW, double fps, int kbps, std::string* err) {
        w = width; h = height; srcW = fullW;
        char opts[512];
        std::snprintf(opts, sizeof opts,
                      " -hide_banner -loglevel error -y -f rawvideo -pix_fmt rgba -s %dx%d -r %.6f -i - "
                      "-c:v libx264 -preset medium -b:v %dk -maxrate %dk -bufsize %dk -pix_fmt yuv420p -movflags +faststart ",
                      w, h, fps, kbps, kbps * 2, kbps * 4);
        std::string cmd = std::string(exe()) + opts + quote(path);
#ifdef _WIN32
        cmd = "\"" + cmd + "\"";        // cmd.exe の引用符の決まり
        pipe = popen(cmd.c_str(), "wb");
#else
        pipe = popen(cmd.c_str(), "w");
#endif
        if (!pipe) { if (err) *err = "cannot start ffmpeg"; return false; }
        return true;
    }
    bool addFrame(const unsigned char* rgba) override {
        if (!pipe) return false;
        for (int y = 0; y < h; ++y)
            if (std::fwrite(rgba + (size_t)y * srcW * 4, 1, (size_t)w * 4, pipe) != (size_t)w * 4) return false;
        return true;
    }
    bool finish() override {
        if (!pipe) return false;
        int rc = pclose(pipe);
        pipe = nullptr;
        return rc == 0;
    }
    ~FfmpegWriter() override { if (pipe) pclose(pipe); }
};

#ifdef _WIN32
// ---------------------------------------------------------------- Windows: Media Foundation の Sink Writer
class MFWriter : public VideoWriter {
public:
    IMFSinkWriter* writer = nullptr;
    DWORD stream = 0;
    int w = 0, h = 0, srcW = 0;
    LONGLONG frameDur = 0, t = 0;
    bool comInit = false, mfInit = false;

    static std::wstring widen(const std::string& s) {
        int n = MultiByteToWideChar(CP_UTF8, 0, s.c_str(), -1, nullptr, 0);
        std::wstring w(n > 0 ? n : 0, L'\0');
        if (n > 0) MultiByteToWideChar(CP_UTF8, 0, s.c_str(), -1, &w[0], n);
        if (!w.empty() && w.back() == L'\0') w.pop_back();
        return w;
    }

    bool open(const std::string& path, int width, int height, int fullW, double fps, int kbps, std::string* err) {
        w = width; h = height; srcW = fullW;
        auto fail = [&](const char* what, HRESULT hr) {
            if (err) { char b[160]; std::snprintf(b, sizeof b, "Media Foundation: %s (0x%08lX)", what, (unsigned long)hr); *err = b; }
            return false;
        };
        HRESULT hr = CoInitializeEx(nullptr, COINIT_MULTITHREADED);
        comInit = SUCCEEDED(hr);
        hr = MFStartup(MF_VERSION);
        if (FAILED(hr)) return fail("MFStartup", hr);
        mfInit = true;
        IMFAttributes* attr = nullptr;
        MFCreateAttributes(&attr, 2);
        if (attr) {
            attr->SetUINT32(MF_READWRITE_ENABLE_HARDWARE_TRANSFORMS, TRUE);
            attr->SetGUID(MF_TRANSCODE_CONTAINERTYPE, MFTranscodeContainerType_MPEG4);
        }
        std::wstring wp = widen(path);
        hr = MFCreateSinkWriterFromURL(wp.c_str(), nullptr, attr, &writer);
        if (attr) attr->Release();
        if (FAILED(hr)) return fail("cannot create the file", hr);

        const UINT32 fpsNum = (UINT32)(fps * 1000 + 0.5), fpsDen = 1000;
        frameDur = (LONGLONG)(10000000.0 / fps + 0.5);
        IMFMediaType* out = nullptr;
        MFCreateMediaType(&out);
        out->SetGUID(MF_MT_MAJOR_TYPE, MFMediaType_Video);
        out->SetGUID(MF_MT_SUBTYPE, MFVideoFormat_H264);
        out->SetUINT32(MF_MT_AVG_BITRATE, (UINT32)kbps * 1000);
        out->SetUINT32(MF_MT_INTERLACE_MODE, MFVideoInterlace_Progressive);
        MFSetAttributeSize(out, MF_MT_FRAME_SIZE, (UINT32)w, (UINT32)h);
        MFSetAttributeRatio(out, MF_MT_FRAME_RATE, fpsNum, fpsDen);
        MFSetAttributeRatio(out, MF_MT_PIXEL_ASPECT_RATIO, 1, 1);
        hr = writer->AddStream(out, &stream);
        out->Release();
        if (FAILED(hr)) return fail("H.264 encoder not available", hr);

        IMFMediaType* in = nullptr;
        MFCreateMediaType(&in);
        in->SetGUID(MF_MT_MAJOR_TYPE, MFMediaType_Video);
        in->SetGUID(MF_MT_SUBTYPE, MFVideoFormat_RGB32);
        in->SetUINT32(MF_MT_INTERLACE_MODE, MFVideoInterlace_Progressive);
        in->SetUINT32(MF_MT_DEFAULT_STRIDE, (UINT32)(w * 4));     // 正 = 上の行から
        MFSetAttributeSize(in, MF_MT_FRAME_SIZE, (UINT32)w, (UINT32)h);
        MFSetAttributeRatio(in, MF_MT_FRAME_RATE, fpsNum, fpsDen);
        MFSetAttributeRatio(in, MF_MT_PIXEL_ASPECT_RATIO, 1, 1);
        hr = writer->SetInputMediaType(stream, in, nullptr);
        in->Release();
        if (FAILED(hr)) return fail("input format not accepted", hr);
        hr = writer->BeginWriting();
        if (FAILED(hr)) return fail("BeginWriting", hr);
        return true;
    }

    bool addFrame(const unsigned char* rgba) override {
        if (!writer) return false;
        const DWORD bytes = (DWORD)(w * h * 4);
        IMFMediaBuffer* buf = nullptr;
        if (FAILED(MFCreateMemoryBuffer(bytes, &buf))) return false;
        BYTE* p = nullptr;
        buf->Lock(&p, nullptr, nullptr);
        for (int y = 0; y < h; ++y) {          // RGBA → BGRA (RGB32)
            const unsigned char* s = rgba + (size_t)y * srcW * 4;
            BYTE* d = p + (size_t)y * w * 4;
            for (int x = 0; x < w; ++x) { d[4 * x] = s[4 * x + 2]; d[4 * x + 1] = s[4 * x + 1]; d[4 * x + 2] = s[4 * x]; d[4 * x + 3] = 255; }
        }
        buf->Unlock();
        buf->SetCurrentLength(bytes);
        IMFSample* smp = nullptr;
        MFCreateSample(&smp);
        smp->AddBuffer(buf);
        smp->SetSampleTime(t);
        smp->SetSampleDuration(frameDur);
        HRESULT hr = writer->WriteSample(stream, smp);
        smp->Release();
        buf->Release();
        t += frameDur;
        return SUCCEEDED(hr);
    }

    bool finish() override {
        if (!writer) return false;
        HRESULT hr = writer->Finalize();
        writer->Release();
        writer = nullptr;
        return SUCCEEDED(hr);
    }

    ~MFWriter() override {
        if (writer) { writer->Finalize(); writer->Release(); }
        if (mfInit) MFShutdown();
        if (comInit) CoUninitialize();
    }
};
#endif

bool VideoWriter::available(std::string* info) {
#ifdef _WIN32
    if (info) *info = "Media Foundation";
    return true;
#else
    bool ok = FfmpegWriter::found();
    if (info) *info = ok ? "ffmpeg" : "ffmpeg not found (install ffmpeg to export MP4)";
    return ok;
#endif
}

std::unique_ptr<VideoWriter> VideoWriter::open(const std::string& path, int width, int height, double fps,
                                               int kbps, std::string* error, std::string* used) {
    int w = width & ~1, h = height & ~1;
    if (w < 2 || h < 2 || fps <= 0) { if (error) *error = "invalid size or frame rate"; return nullptr; }
    if (kbps <= 0) kbps = std::max(2000, (int)((double)w * h * fps * 0.12 / 1000));   // 目安: 1080p30 で約 7.5 Mbps
    std::string err1;
#ifdef _WIN32
    {
        auto mf = std::make_unique<MFWriter>();
        if (mf->open(path, w, h, width, fps, kbps, &err1)) { if (used) *used = "Media Foundation"; return mf; }
    }
#endif
    if (FfmpegWriter::found()) {
        auto ff = std::make_unique<FfmpegWriter>();
        std::string err2;
        if (ff->open(path, w, h, width, fps, kbps, &err2)) { if (used) *used = "ffmpeg"; return ff; }
        if (error) *error = err1.empty() ? err2 : err1 + " / " + err2;
        return nullptr;
    }
    if (error) *error = err1.empty() ? "ffmpeg not found (install ffmpeg to export MP4)" : err1;
    return nullptr;
}

}  // namespace rt
