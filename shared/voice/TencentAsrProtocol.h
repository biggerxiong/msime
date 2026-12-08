#pragma once
// 腾讯云混元流式语音识别的宿主侧薄适配。签名与消息解码都在共享 Rust 层，
// 这里只把 C ABI 的 JSON 信封换成 C++ 值，并保存本次会话已经解出的分句。
// 签名地址、原始消息和转写全文都属于敏感数据：本文件不记录、不缓存到会话之外，
// 错误文字也不回显服务商原文。

#include "msime_client.h"
#include "../../platforms/common/HostApiString.h"

#include <nlohmann/json.hpp>

#include <cstddef>
#include <cstdint>
#include <optional>
#include <stdexcept>
#include <string>
#include <string_view>
#include <utility>
#include <vector>

namespace msime::voice {

// 服务器允许的最长一次录音：300 秒、16 kHz 单声道。宿主按它截断采集。
inline constexpr std::size_t tencent_asr_maximum_samples = 16000u * 300u;
// 说完后发给腾讯云的结束标记；它不是豆包的序号结束帧。
inline constexpr std::string_view tencent_asr_end_message = R"({"type":"end"})";

struct TencentAsrSegment {
  std::string text;
  bool stable = false;
};

struct TencentAsrDecoded {
  bool handshake = false;
  bool last = false;
  std::optional<std::int64_t> error_code;
  std::vector<TencentAsrSegment> segments;
  // 已按 index 拼接的全部文字；错误帧或解析失败时为空，绝不把中间结果当最终结果。
  std::string text;
  // 本地信封解析失败（不是服务端的数字错误码）。
  bool failed = false;
};

class TencentAsrProtocol {
public:
  using Segment = TencentAsrSegment;

  TencentAsrProtocol() = default;

  // 为本次会话现取一条五分钟有效的签名地址。地址只留在本对象里，由会话消费；
  // 不传用户配置的地址，基地址固定为腾讯云官方地址。失败时返回 false，error() 有界。
  bool begin(std::string_view app_id, std::string_view secret_id,
             std::string_view secret_key, std::string_view model,
             bool enable_itn, bool enable_punc) {
    url_.clear();
    segments_.clear();
    clear_error();
    nlohmann::json request = {
        {"app_id", std::string(app_id)},
        {"secret_id", std::string(secret_id)},
        {"secret_key", std::string(secret_key)},
        {"model", std::string(model)},
        {"enable_itn", enable_itn},
        {"enable_punc", enable_punc},
    };
    const auto body = request.dump(-1, ' ', false,
                                   nlohmann::json::error_handler_t::replace);
    const auto value = call(msime_client_tencent_asr_websocket_url, body);
    if (!value)
      return fail(2, "腾讯云语音识别配置无效（错误码 2）。");
    const auto url = value->find("url");
    if (url == value->end() || !url->is_string() ||
        url->get_ref<const std::string &>().empty())
      return fail(2, "腾讯云语音识别配置无效（错误码 2）。");
    url_ = url->get<std::string>();
    return true;
  }

  // 解码一帧文字消息。同一 index 的稳态句不会被迟到的中间结果覆盖；
  // 解码失败或服务端错误帧都不返回任何文字，也不修改调用方可见的上屏文本。
  TencentAsrDecoded decode(std::string_view message) {
    TencentAsrDecoded decoded;
    clear_error();
    nlohmann::json segments = nlohmann::json::array();
    for (const auto &segment : segments_)
      segments.push_back({{"text", segment.text}, {"stable", segment.stable}});
    const auto request =
        nlohmann::json{{"segments", std::move(segments)},
                       {"message", std::string(message)}};
    const auto body = request.dump(-1, ' ', false,
                                   nlohmann::json::error_handler_t::replace);
    const auto value = call(msime_client_tencent_asr_decode_message, body);
    if (!value) {
      fail(1, "腾讯云语音识别返回了无法解析的数据（错误码 1）。");
      decoded.failed = true;
      return decoded;
    }
    const auto handshake = value->find("handshake");
    const auto last = value->find("last");
    const auto error_code = value->find("error_code");
    const auto text = value->find("text");
    const auto returned = value->find("segments");
    if (handshake == value->end() || !handshake->is_boolean() ||
        last == value->end() || !last->is_boolean() ||
        text == value->end() || !text->is_string() ||
        returned == value->end() || !returned->is_array()) {
      fail(1, "腾讯云语音识别返回了无法解析的数据（错误码 1）。");
      decoded.failed = true;
      return decoded;
    }
    decoded.handshake = handshake->get<bool>();
    decoded.last = last->get<bool>();
    if (error_code != value->end() && !error_code->is_null()) {
      if (!error_code->is_number_integer()) {
        fail(1, "腾讯云语音识别返回了无法解析的数据（错误码 1）。");
        decoded.failed = true;
        return decoded;
      }
      const auto code = error_code->get<std::int64_t>();
      decoded.error_code = code;
      // 服务端错误不携带历史转写；本会话也不保留不再可信的分句。
      segments_.clear();
      fail(code, service_error(code));
      return decoded;
    }
    std::vector<TencentAsrSegment> next;
    try {
      next.reserve(returned->size());
      std::size_t total = 0;
      for (const auto &item : *returned) {
        if (!item.is_object() || !item.contains("text") ||
            !item.at("text").is_string() || !item.contains("stable") ||
            !item.at("stable").is_boolean())
          throw std::runtime_error("invalid segment");
        TencentAsrSegment segment{item.at("text").get<std::string>(),
                                  item.at("stable").get<bool>()};
        if (segment.text.find('\0') != std::string::npos)
          throw std::runtime_error("invalid segment");
        total += segment.text.size();
        // 与共享层 10000 个字符的上限同一量级，按 UTF-8 字节再留一倍余量。
        if (next.size() >= 1024 || total > 64u * 1024u)
          throw std::runtime_error("oversized segments");
        next.push_back(std::move(segment));
      }
    } catch (const std::exception &) {
      fail(1, "腾讯云语音识别返回了无法解析的数据（错误码 1）。");
      decoded.failed = true;
      return decoded;
    }
    const auto text_value = text->get<std::string>();
    if (text_value.find('\0') != std::string::npos ||
        text_value.size() > 64u * 1024u) {
      fail(1, "腾讯云语音识别返回了无法解析的数据（错误码 1）。");
      decoded.failed = true;
      return decoded;
    }
    segments_ = std::move(next);
    decoded.segments = segments_;
    decoded.text = text_value;
    return decoded;
  }

  const std::string &url() const noexcept { return url_; }
  const std::vector<TencentAsrSegment> &segments() const noexcept {
    return segments_;
  }
  const std::string &error() const noexcept { return error_; }
  std::int64_t failure_code() const noexcept { return failure_code_; }

  static constexpr std::string_view end_message() noexcept {
    return tencent_asr_end_message;
  }
  static constexpr std::size_t maximum_samples() noexcept {
    return tencent_asr_maximum_samples;
  }

private:
  using Call = char *(*)(const std::uint8_t *, std::size_t);

  static std::optional<nlohmann::json> call(Call function,
                                            const std::string &body) {
    const auto owned = msime::host_api::own_string(function(
        reinterpret_cast<const std::uint8_t *>(body.data()), body.size()));
    if (!owned)
      return std::nullopt;
    auto envelope = nlohmann::json::parse(owned.get(), nullptr, false);
    if (!envelope.is_object() || !envelope.value("ok", false) ||
        !envelope.contains("value"))
      return std::nullopt;
    return std::move(envelope.at("value"));
  }

  bool fail(std::int64_t code, std::string message) {
    failure_code_ = code;
    error_ = std::move(message);
    return false;
  }

  void clear_error() {
    failure_code_ = 0;
    error_.clear();
  }

  static std::string service_error(std::int64_t code) {
    switch (code) {
    case 4002:
      return "腾讯云认证失败（错误码 4002），请确认 AppID、SecretID 与 SecretKey。";
    case 4003:
      return "腾讯云语音识别服务未开通（错误码 4003）。";
    case 4004:
    case 4005:
      return "腾讯云语音识别资源包耗尽或账号欠费（错误码 " +
             std::to_string(code) + "）。";
    case 4006:
      return "腾讯云语音识别并发或请求过多（错误码 4006），请稍后重试。";
    default:
      return "腾讯云语音识别失败（错误码 " + std::to_string(code) + "）。";
    }
  }

  std::string url_;
  std::vector<TencentAsrSegment> segments_;
  std::string error_;
  std::int64_t failure_code_ = 0;
};

using TencentAsrSession = TencentAsrProtocol;

} // namespace msime::voice
