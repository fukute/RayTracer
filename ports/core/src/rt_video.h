// =====================================================================
// rt_video.h — 動画 (MP4 / H.264) の書き出し
// MP4 (H.264) writer. Windows: Media Foundation (built into Windows, nothing to install).
// Other platforms: the ffmpeg command if it is installed (frames are piped to it).
// =====================================================================
#pragma once
#include <memory>
#include <string>
#include <vector>

namespace rt {

class VideoWriter {
public:
    virtual ~VideoWriter() = default;
    /// 1 フレーム追加 (8 bit RGBA, 上の行から)。大きさは open のときと同じ
    virtual bool addFrame(const unsigned char* rgba) = 0;
    /// 書き終える (これを呼ばないとファイルが壊れる)
    virtual bool finish() = 0;

    /// 開く。幅・高さは H.264 の都合で偶数に切り詰める (余った 1 列・1 行は捨てる)。
    /// 失敗したら nullptr と理由。usedBackend に "Media Foundation" / "ffmpeg"
    static std::unique_ptr<VideoWriter> open(const std::string& path, int width, int height, double fps,
                                             int bitrateKbps, std::string* error, std::string* usedBackend = nullptr);
    /// MP4 を書けるか (Windows は常に。他は ffmpeg があるか)
    static bool available(std::string* info = nullptr);
};

}  // namespace rt
