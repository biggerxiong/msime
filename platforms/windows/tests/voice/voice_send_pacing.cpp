#include "VoiceSendPacing.h"

#include <chrono>
#include <iostream>
#include <stdexcept>
#include <string>

using namespace msime::windows;
namespace {
void require(bool value, int line) {
  if (!value)
    throw std::runtime_error("voice send pacing failed at line " + std::to_string(line));
}
#define REQUIRE(value) require((value), __LINE__)
using Clock = std::chrono::steady_clock;
constexpr auto kInterval = std::chrono::milliseconds(200);
} // namespace

int main() {
  try {
    const auto scheduled = Clock::time_point{} + std::chrono::milliseconds(1000);
    // 完成晚 5 ms：下一包仍在计划时刻。
    REQUIRE(tencent_next_send(scheduled, scheduled + std::chrono::milliseconds(5), kInterval) ==
            scheduled + kInterval);
    // 连续每包完成晚 5 ms，计划时刻仍只按 200 ms 递增。
    const auto following = scheduled + kInterval;
    REQUIRE(tencent_next_send(following, following - kInterval + std::chrono::milliseconds(5), kInterval) ==
            scheduled + 2 * kInterval);
    // 完成正好晚一包：立即追平，但下一包仍按计划时刻。
    REQUIRE(tencent_next_send(scheduled, scheduled + kInterval, kInterval) == scheduled + kInterval);
    // 落后超过一包：从完成时刻重排，不连续补发。
    const auto late_completion = scheduled + 3 * kInterval;
    REQUIRE(tencent_next_send(scheduled, late_completion, kInterval) == late_completion + kInterval);
  } catch (const std::exception &error) {
    std::cerr << error.what() << '\n';
    return 1;
  }
  return 0;
}
