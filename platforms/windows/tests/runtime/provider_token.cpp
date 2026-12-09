#include "ProviderToken.h"

#include "../../settings/VoiceSettings.h"

#include <iostream>
#include <stdexcept>

namespace {
[[noreturn]] void fail(int line) {
  throw std::runtime_error("provider token test failed at line " +
                           std::to_string(line));
}
#define require(value) do { if (!(value)) fail(__LINE__); } while (false)
} // namespace

int main() {
  try {
    const auto input = nlohmann::json{
        {"asr_tokens", {{"openai", "slot-key"}, {"groq", "other-key"}}},
        {"asr_token", "flat-key"}};
    require(msime::windows::provider_token(input, "asr_tokens", "asr_token",
                                           "OPENAI") == "slot-key");
    require(msime::windows::provider_token(input, "asr_tokens", "asr_token",
                                           "Groq") == "other-key");
    require(msime::windows::provider_token(input, "asr_tokens", "asr_token",
                                           "siliconflow") == "flat-key");
    const auto placeholders = nlohmann::json{
        {"asr_tokens", {{"openai", "<YOUR_ASR_TOKEN_OPENAI>"}}},
        {"asr_token", "FAKESECRET_fallback"}};
    require(msime::windows::provider_token(placeholders, "asr_tokens",
                                           "asr_token", "openai").empty());
    require(msime::windows::provider_token(placeholders, "asr_tokens",
                                           "asr_token", "groq").empty());
    // 多个大小写别名按原始键排序，非字符串跳过；设置页清理别名后只剩规格键 tencent。
    const auto multi_alias = nlohmann::json{
        {"asr_tokens",
         {{"tencent", "synthetic-lower"},
          {"Tencent", "synthetic-capital"},
          {"TENCENT", 7},
          {"openai", "synthetic-openai"}}},
        {"asr_token", "synthetic-flat"}};
    require(msime::windows::provider_token(multi_alias, "asr_tokens", "asr_token",
                                           "Tencent") == "synthetic-capital");
    auto lower_only = multi_alias;
    lower_only["asr_tokens"].erase("TENCENT");
    lower_only["asr_tokens"].erase("Tencent");
    require(msime::windows::provider_token(lower_only, "asr_tokens", "asr_token",
                                           "tencent") == "synthetic-lower");
    auto bad_type_only = lower_only;
    bad_type_only["asr_tokens"].erase("tencent");
    require(msime::windows::provider_token(bad_type_only, "asr_tokens", "asr_token",
                                           "tencent") == "synthetic-flat");
    // 腾讯云的 SecretKey 先写分槽、后写平坦值时，Server 只看旧分槽；设置页把两处一起收敛后才一致。
    auto tencent = nlohmann::json{
        {"asr_tokens", {{"tencent", "synthetic-old-slot"}}},
        {"asr_token", "synthetic-old-flat"}};
    require(msime::windows::provider_token(tencent, "asr_tokens", "asr_token",
                                           "TENCENT") == "synthetic-old-slot");
    tencent["asr_token"] = "synthetic-new-flat";
    require(msime::windows::provider_token(tencent, "asr_tokens", "asr_token",
                                           "tencent") == "synthetic-old-slot");
    tencent["asr_tokens"]["tencent"] = "synthetic-new-flat";
    require(msime::windows::provider_token(tencent, "asr_tokens", "asr_token",
                                           "tencent") == "synthetic-new-flat");
    tencent["asr_tokens"].erase("tencent");
    tencent["asr_token"] = "";
    require(msime::windows::provider_token(tencent, "asr_tokens", "asr_token",
                                           "tencent").empty());
    // 切走再回来：各服务只读自己的分槽，腾讯的令牌不会串到别的服务。
    tencent["asr_tokens"]["openai"] = "synthetic-openai";
    require(msime::windows::provider_token(tencent, "asr_tokens", "asr_token",
                                           "openai") == "synthetic-openai");
    tencent["asr_tokens"]["tencent"] = "synthetic-tencent";
    require(msime::windows::provider_token(tencent, "asr_tokens", "asr_token",
                                           "tencent") == "synthetic-tencent");
    require(msime::windows::provider_token(tencent, "asr_tokens", "asr_token",
                                           "openai") == "synthetic-openai");
    const auto disabled_slot = nlohmann::json{
        {"asr_tokens", {{"tencent", "<YOUR_ASR_TOKEN_TENCENT>"}}},
        {"asr_token", "synthetic-flat"}};
    require(msime::windows::provider_token(disabled_slot, "asr_tokens", "asr_token",
                                           "tencent").empty());
    // 换一次服务会在 asr_tokens 里留下旧槽位；设置页编辑令牌后，Server 读到的必须是同一个新值。
    // 只写平坦值时这里会读到 synthetic-old——设置页显示、状态和「测试」都是新值，录音却用旧值。
    {
      const auto narrow = [](std::wstring_view value) {
        std::string text;
        for (wchar_t ch : value)
          text.push_back(static_cast<char>(ch));
        return text;
      };
      const std::vector<msime::settings::voice::AsrTokenSlotEntry> slots{
          {L"openai", L"synthetic-old", true}};
      auto document = nlohmann::json{{"asr_tokens", {{"openai", "synthetic-old"}}},
                                      {"asr_token", "synthetic-old"}};
      const auto edit = msime::settings::voice::asr_token_edit(L"openai", L"synthetic-new", slots);
      // 设置页按 AsrTokenEdit 落盘：平坦值、删掉的别名、写回的规范键。
      document["asr_token"] = narrow(edit.flat);
      for (auto const &key : edit.remove_slots)
        document["asr_tokens"].erase(narrow(key));
      if (edit.write_slot)
        document["asr_tokens"][narrow(L"openai")] = narrow(edit.flat);
      require(msime::windows::provider_token(document, "asr_tokens", "asr_token", "openai") ==
              "synthetic-new");
    }
    // Win7 表单与 WinUI 共用同一套策略：存成 "Tencent" 时按大小写不敏感找分槽，编辑写回原始键并清掉别名，
    // 清空则删掉全部别名——Server 大小写不敏感读取，两处必须看到同一份新值。
    {
      const auto narrow = [](std::wstring_view value) {
        std::string text;
        for (wchar_t ch : value)
          text.push_back(static_cast<char>(ch));
        return text;
      };
      const auto slot = [](const std::string &key, const std::string &value) {
        return msime::settings::voice::AsrTokenSlotEntry{
            std::wstring(key.begin(), key.end()), std::wstring(value.begin(), value.end()), true};
      };
      const std::vector<msime::settings::voice::AsrTokenSlotEntry> slots{
          slot("TENCENT", "synthetic-upper"), slot("Tencent", "synthetic-mixed"),
          msime::settings::voice::AsrTokenSlotEntry{L"tencent", L"", false}};
      auto document = nlohmann::json{
          {"asr_tokens",
           {{"TENCENT", "synthetic-upper"}, {"Tencent", "synthetic-mixed"}, {"tencent", 7}}},
          {"asr_token", "synthetic-flat"}};
      require(msime::windows::provider_token(document, "asr_tokens", "asr_token", "tencent") ==
              "synthetic-upper");
      // 编辑：写回规范键（原始 provider 字符串）、删掉两个大小写别名，Server 读到新值。
      const auto edit =
          msime::settings::voice::asr_token_edit(L"Tencent", L"synthetic-replaced", slots);
      document["asr_token"] = narrow(edit.flat);
      for (const auto &key : edit.remove_slots)
        document["asr_tokens"].erase(narrow(key));
      if (edit.write_slot)
        document["asr_tokens"]["Tencent"] = narrow(edit.flat);
      require(document["asr_tokens"].size() == 1 &&
              document["asr_tokens"].contains("Tencent") &&
              msime::windows::provider_token(document, "asr_tokens", "asr_token", "TENCENT") ==
                  "synthetic-replaced");
      // 清空：平坦值为空、所有别名都删掉，Server 不再读到旧密钥。
      const auto cleared =
          msime::settings::voice::asr_token_edit(L"Tencent", L"", slots);
      document["asr_token"] = narrow(cleared.flat);
      for (const auto &key : cleared.remove_slots)
        document["asr_tokens"].erase(narrow(key));
      require(document["asr_tokens"].empty() &&
              msime::windows::provider_token(document, "asr_tokens", "asr_token", "tencent").empty());
    }
    std::cout << "Provider token lookup is case insensitive\n";
  } catch (const std::exception &error) {
    std::cerr << error.what() << '\n';
    return 1;
  }
}
