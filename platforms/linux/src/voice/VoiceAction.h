#pragma once
#include <functional>
#include <string>
#include <string_view>
#include <utility>

inline bool msime_voice_overlay_light_theme(std::string_view surface_theme,
                                            std::string_view global_theme,
                                            bool system_dark) {
  if (surface_theme == "light")
    return true;
  if (surface_theme == "dark")
    return false;
  if (global_theme == "light")
    return true;
  if (global_theme == "system")
    return !system_dark;
  return false;
}

// 流式 provider 的中间转写可以暂存在组字里：豆包、腾讯混元云端和本地识别都会在说话时报告当前转写。
inline bool msime_voice_stream_inline_enabled(bool configured,
                                              std::string_view provider,
                                              std::string_view commit_mode = "tsf") {
  return configured && (provider == "doubao" || provider == "tencent" || provider == "local") &&
         (commit_mode.empty() || commit_mode == "tsf");
}

// 腾讯混元的中间结果只是预览；没有显式最终结果时不能拿半句上屏。
inline bool msime_voice_requires_final_result(std::string_view provider) {
  return provider == "tencent";
}

inline std::string msime_voice_bound_result(std::string value,
                                            std::size_t limit = 4096) {
  if (value.size() <= limit)
    return value;
  value.resize(limit);
  while (!value.empty()) {
    size_t start = value.size() - 1;
    while (start > 0 &&
           (static_cast<unsigned char>(value[start]) & 0xc0) == 0x80)
      --start;
    const auto lead = static_cast<unsigned char>(value[start]);
    const size_t expected = (lead & 0x80) == 0 ? 1 :
                            (lead & 0xe0) == 0xc0 ? 2 :
                            (lead & 0xf0) == 0xe0 ? 3 :
                            (lead & 0xf8) == 0xf0 ? 4 : 0;
    if (expected != 0 && value.size() - start >= expected)
      break;
    value.resize(start);
  }
  return value;
}

// 流式 provider 可能已经显示过有用的文字，而最终响应丢失。普通 provider 保留这份文字供宿主最终提交：最终响应总是优先，预编辑是最后兜底。腾讯混元这类要求显式最终结果的 provider 传 allow_partial=false：空最终仍是空结果，绝不退回落成中间转写。
inline std::string msime_voice_result_or_transcript(std::string result,
                                                    std::string transcript,
                                                    std::string preedit,
                                                    bool allow_partial = true) {
  if (!result.empty())
    return msime_voice_bound_result(std::move(result));
  if (!allow_partial)
    return std::string{};
  if (!transcript.empty())
    return msime_voice_bound_result(std::move(transcript));
  return msime_voice_bound_result(std::move(preedit));
}

// 语音服务结束录音却没有文字时的提示。`error` 是流式调用的信封错误（空表示没有结果）：已知的缺失依赖给出固定的安装提示，其他情况给通用错误；provider 返回的正文永远不会到达用户。`tencent` 只表示本次录音启动时的 provider 快照是腾讯混元，用来选择同一条 websockets 缺失提示的措辞。
inline const char *msime_voice_provider_failure_notice(std::string_view error,
                                                       bool tencent = false) {
  if (error == "voice_dependency_missing:websockets") {
    if (tencent)
      return "腾讯云语音需要 websockets 15 或更高版本，请安装 python3-websockets";
    return "豆包语音需要 websockets 15 或更高版本，请安装 python3-websockets";
  }
  if (error == "voice_dependency_missing:recorder")
    return "未找到录音工具，请安装 pulseaudio-utils、pipewire-bin 或 alsa-utils";
  if (error == "voice_dependency_missing:local_asr")
    return "本地语音识别组件无法加载，请重新安装输入法";
  if (error == "voice_dependency_missing:host_api")
    return "腾讯云语音识别组件缺失，请重新安装输入法";
  return "语音输入失败，请检查语音服务、麦克风及提供商配置后重试";
}

// Platform adapter contract: implementations run capture/provider work off
// the IBus thread and deliver only bounded UTF-8 results back to the host.
struct MsimeVoiceAction {
  using Submit = std::function<void(std::string)>;
  virtual ~MsimeVoiceAction() = default;
  virtual bool start(Submit result) = 0;
  virtual void cancel() = 0;
};
