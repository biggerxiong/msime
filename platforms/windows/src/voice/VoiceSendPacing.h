#pragma once
// 腾讯云实时流式的发送档期。放在纯头文件里，由 DoubaoAsrClient 使用、tests/voice/voice_send_pacing.cpp
// 在便携门禁里直接验证，不需要 Windows 构建或真实网络。

#include <chrono>

namespace msime::windows {
// 一包发送完成后的下一包应发时刻。锚在上一包的应发时刻，发送耗时和轮询延迟只平移一次、
// 不逐包累积，平均发送速率正好 1 倍速；完成时刻落后超过一包（网络卡顿）时从当前时刻重排，
// 不把多包连在一起突发。与鸿蒙 TencentAsrPacer、Linux next_send_time 的语义一致。
constexpr std::chrono::steady_clock::time_point tencent_next_send(
    std::chrono::steady_clock::time_point scheduled,
    std::chrono::steady_clock::time_point completed,
    std::chrono::milliseconds interval) {
  const auto following = scheduled + interval;
  return following >= completed - interval ? following : completed + interval;
}
} // namespace msime::windows
