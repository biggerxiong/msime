#include "../../settings/VoiceSettings.h"
#include <cstdio>
#include <string>

using namespace msime::settings::voice;
namespace {
int failures = 0;
void check(bool condition, const char *what) {
  if (!condition) {
    std::fprintf(stderr, "FAIL: %s\n", what);
    ++failures;
  }
}
// 目录由 Rust 提供；这里用固定输入验证原生控件规则，不在测试程序里调用宿主 DLL。
const std::vector<ProviderDefaults> &asr_provider_defaults() {
  static const std::vector<ProviderDefaults> table{
      {L"doubao", L"wss://openspeech.bytedance.com/api/v3/sauc/bigmodel_async", L"", {}, L"", L"豆包"},
      {L"siliconflow", L"https://api.siliconflow.cn/v1/audio/transcriptions", L"FunAudioLLM/SenseVoiceSmall", {}, L"", L"SiliconFlow"},
      {L"openai", L"https://api.openai.com/v1/audio/transcriptions", L"whisper-1", {}, L"", L"OpenAI"},
      {L"groq", L"https://api.groq.com/openai/v1/audio/transcriptions", L"whisper-large-v3-turbo", {}, L"", L"Groq"},
      {L"everyapi", L"https://api.everyapi.ai/v1/audio/transcriptions", L"volc.seedasr.sauc.duration", {}, L"", L"EveryAPI"},
      {L"mistral", L"https://api.mistral.ai/v1/audio/transcriptions", L"voxtral-mini-latest", {}, L"", L"Mistral · Voxtral"},
      {L"bailian", L"https://dashscope.aliyuncs.com/compatible-mode/v1/chat/completions", L"qwen3-asr-flash", {}, L"", L"阿里云百炼 · 千问"},
      {L"tencent", L"wss://asr.cloud.tencent.com/asr/v2", L"Hy-ASR-3.0-preview", {L"Hy-ASR-3.0-preview", L"16k_zh_en", L"16k_zh"}, L"", L"腾讯云 · 混元"},
      {L"system", L"", L"", {}, L"", L"Windows 系统识别"},
      {L"local", L"", L"", {}, L"", L"本地模型（离线）"},
  };
  return table;
}
const std::vector<ProviderDefaults> &polish_provider_defaults() {
  static const std::vector<ProviderDefaults> table{
      {L"siliconflow", L"https://api.siliconflow.cn/v1/chat/completions", L"Qwen/Qwen3-8B", {}, L"", L"SiliconFlow"},
      {L"openai", L"https://api.openai.com/v1/chat/completions", L"gpt-4o-mini", {}, L"", L"OpenAI"},
      {L"deepseek", L"https://api.deepseek.com/chat/completions", L"deepseek-v4-flash", {}, L"", L"DeepSeek"},
      {L"groq", L"https://api.groq.com/openai/v1/chat/completions", L"llama-3.3-70b-versatile", {}, L"", L"Groq"},
  };
  return table;
}
std::wstring_view asr_default(std::wstring_view provider, bool endpoint) {
  const auto *defaults = find_defaults(asr_provider_defaults(), provider);
  return defaults ? (endpoint ? defaults->endpoint : defaults->model) : std::wstring_view();
}
} // namespace

int main() {
  // 共享页的服务列表：云端服务（含腾讯云混元），Windows 再加系统识别和本地模型。
  const auto choices = asr_provider_choices(asr_provider_defaults());
  check(choices.size() == 10 && choices.front().value == L"doubao" &&
            choices[6].value == L"bailian" && choices[7].value == L"tencent" &&
            choices[8].value == L"system" &&
            choices[8].label == L"Windows 系统识别" && choices[9].value == L"local",
        "the Windows recognition list");
  check(is_asr_service_provider(asr_provider_defaults(), L"bailian") && is_asr_service_provider(asr_provider_defaults(), L"doubao") &&
            is_asr_service_provider(asr_provider_defaults(), L"tencent") &&
            !is_asr_service_provider(asr_provider_defaults(), L"system") && !is_asr_service_provider(asr_provider_defaults(), L"local"),
        "service providers are the cloud ones");

  // 新目录的值直接影响选项和回退，不依赖编译进界面的服务名单。
  const std::vector<ProviderDefaults> catalog{
      {L"synthetic", L"https://example.invalid/new", L"fixture-model", {L"fixture-model"},
       L"https://example.invalid/docs", L"合成服务"}};
  check(asr_provider_choices(catalog)[0].label == L"合成服务" &&
            is_asr_service_provider(catalog, L"synthetic"), "injected catalog controls choices");
  // providerSettingValue：编辑过的值去掉空白，空时退回默认值，不认识的服务为空。
  check(provider_setting_value(L"  https://asr.internal.example/v1  ", L"openai",
                               asr_provider_defaults(), true) == L"https://asr.internal.example/v1",
        "an edited endpoint is trimmed");
  check(provider_setting_value(L"  ", L"openai", asr_provider_defaults(), false) == L"whisper-1",
        "a blank model falls back to the default");
  check(provider_setting_value(L"", L"unknown", polish_provider_defaults(), false).empty(),
        "an unknown provider has no default");

  // 换服务的补丁规则由共享 Rust 及 C ABI 测试验证。

  // 合成目录改变数量、顺序、标识与默认地址，原生规则必须照目录匹配。
  const std::vector<StreamEndpoint> streams{
      {L"third", L"wss://example.invalid/third", L"第三种接口"},
      {L"first", L"wss://example.invalid/first", L"第一种接口"},
      {L"second", L"wss://example.invalid/second", L"第二种接口"}};
  const auto default_endpoint = streams[2].endpoint;
  check(doubao_stream_endpoint_id(streams, L"", default_endpoint) == L"second" &&
            doubao_stream_endpoint_id(streams, L" \t\u3000", default_endpoint) == L"second",
        "blank endpoints follow the catalog default");
  check(doubao_stream_endpoint_id(streams, L" wss://example.invalid/first\u3000", default_endpoint) == L"first" &&
            doubao_stream_endpoint_id(streams, streams[0].endpoint, default_endpoint) == L"third",
        "all catalog entries match after JavaScript trimming");
  check(doubao_stream_endpoint_id(streams, L"", streams[0].endpoint) == L"third",
        "changing the catalog default changes the blank selection");
  check(doubao_stream_endpoint_id(streams, L"wss://example.invalid/custom", default_endpoint) == L"custom" &&
            doubao_stream_endpoint_id(streams, L"", L"wss://example.invalid/unlisted") == L"custom" &&
            doubao_stream_endpoint_id({}, L"", default_endpoint) == L"custom",
        "unknown or absent presets remain custom");
  auto owned_streams = streams;
  owned_streams[0].id = L"owned";
  owned_streams[0].endpoint = L"wss://example.invalid/owned";
  owned_streams[0].title = L"独立快照";
  check(streams[0].id == L"third" && streams[0].title == L"第三种接口" &&
            doubao_stream_endpoint_id(owned_streams, owned_streams[0].endpoint, default_endpoint) == L"owned",
        "stream catalog snapshots own their strings");

  // 「更多选项」在用户改过接口地址或资源 ID 时打开就展开。
  check(!asr_advanced_changed(asr_provider_defaults(), L"doubao", L"", L"") &&
            !asr_advanced_changed(asr_provider_defaults(), L"doubao", asr_default(L"doubao", true), L"volc.seedasr.sauc.duration"),
        "factory Doubao settings stay folded");
  check(asr_advanced_changed(asr_provider_defaults(), L"doubao", L"wss://example.invalid", L""), "a custom address unfolds");
  check(asr_advanced_changed(asr_provider_defaults(), L"doubao", L"", L"volc.bigasr.sauc.duration"),
        "a changed resource ID unfolds");
  check(!asr_advanced_changed(asr_provider_defaults(), L"openai", L"", L"volc.bigasr.sauc.duration") &&
            !asr_advanced_changed(asr_provider_defaults(), L"openai", asr_default(L"openai", true), L"") &&
            asr_advanced_changed(asr_provider_defaults(), L"openai", L"https://example.invalid/v1", L""),
        "only Doubao reads the resource ID; other services compare their own default address");
  // 腾讯云地址固定，旧服务留下的地址不展开「更多选项」，也不能被设置页或测试当成腾讯的接口。
  check(!asr_advanced_changed(asr_provider_defaults(), L"tencent", L"https://api.openai.com/v1/audio/transcriptions", L"") &&
            !asr_address_editable(L"tencent") && asr_address_editable(L"openai") &&
            asr_test_endpoint(L"tencent", L"https://api.openai.com/v1/audio/transcriptions",
                              asr_provider_defaults()) == L"wss://asr.cloud.tencent.com/asr/v2" &&
            asr_test_endpoint(L"tencent", L"", {}) == L"wss://asr.cloud.tencent.com/asr/v2" &&
            asr_test_endpoint(L"openai", L"https://example.invalid/v1", asr_provider_defaults()) ==
                L"https://example.invalid/v1",
        "Tencent keeps the official endpoint and never reuses another service's address");

  // 「测试豆包识别配置」的资源 ID 与 Server 录音时一样回退到出厂值。
  check(doubao_test_resource_id(L"") == L"volc.seedasr.sauc.duration" &&
            doubao_test_resource_id(L" \t") == L"volc.seedasr.sauc.duration",
        "an empty resource ID is checked as the seedasr default");
  check(doubao_test_resource_id(L" volc.bigasr.sauc.duration ") == L"volc.bigasr.sauc.duration",
        "a stored resource ID is checked trimmed");

  // 长按录音：三个组合键合成一个选择。
  check(selected_hold_key({}) == L"hotkey_ralt", "nothing stored is the factory right Alt");
  check(selected_hold_key({{L"hotkey_ralt", false}}) == no_hold_key,
        "right Alt off with the others missing is 不使用, since the others default to off");
  check(selected_hold_key({{L"hotkey_ralt", true}, {L"hotkey_ctrl_win", true}}) == L"hotkey_ralt",
        "several on show the first, without rewriting the others");
  check(selected_hold_key({{L"hotkey_ralt", false}, {L"hotkey_rctrl_ralt", false},
                           {L"hotkey_ctrl_win", true}}) == L"hotkey_ctrl_win",
        "Ctrl+Win alone");
  const auto patch = hold_key_patch(L"hotkey_rctrl_ralt");
  check(patch[0] == std::pair<std::wstring_view, bool>{L"hotkey_ralt", false} &&
            patch[1] == std::pair<std::wstring_view, bool>{L"hotkey_rctrl_ralt", true} &&
            patch[2] == std::pair<std::wstring_view, bool>{L"hotkey_ctrl_win", false},
        "choosing a chord writes all three keys");
  const auto none = hold_key_patch(no_hold_key);
  check(!none[0].second && !none[1].second && !none[2].second, "不使用 turns all three off");

  // 缺键、显式关闭和开启的 27 种组合沿用同一优先级；查询不修改旧文档。
  const std::array<std::wstring_view, 3> hold_names{{L"hotkey_ralt", L"hotkey_rctrl_ralt", L"hotkey_ctrl_win"}};
  for (int profile = 0; profile < 27; ++profile) {
    auto remaining = profile;
    std::map<std::wstring_view, bool> stored;
    auto expected = no_hold_key;
    for (size_t index = 0; index < hold_names.size(); ++index) {
      const auto state = remaining % 3;
      remaining /= 3;
      if (state) stored[hold_names[index]] = state == 2;
      const auto enabled = state ? state == 2 : index == 0;
      if (expected == no_hold_key && enabled) expected = hold_names[index];
    }
    const auto before = stored;
    check(selected_hold_key(stored) == expected && stored == before,
          "every missing and explicit hold key profile preserves priority without writes");
  }
  check(hold_keys[0].label == L"右 Alt" && hold_keys[1].label == L"右 Ctrl+右 Alt" &&
            hold_keys[2].label == L"Ctrl+Win", "hold choices preserve Windows labels");

  // 「麦克风」下拉：空、auto、windows 是这台主机的后端，不分大小写；别的平台的后端显示成系统默认设备。
  check(capture_backend_supported(L"") && capture_backend_supported(L"auto") &&
            capture_backend_supported(L"Windows") && capture_backend_supported(L"AUTO"),
        "this host's backends ignore case");
  check(!capture_backend_supported(L"pulse") && !capture_backend_supported(L"macos") &&
            !capture_backend_supported(L"harmony"),
        "foreign backends are not this host's");

  // 令牌标签与测试按钮。
  check(asr_token_label(L"doubao", doubao_auth_mode(L"")) == L"Doubao API Key" &&
            asr_token_label(L"doubao", L"legacy") == L"识别 API Token" &&
            asr_token_label(L"openai", L"api_key") == L"识别 API Token" &&
            asr_token_label(L"tencent", L"api_key") == L"SecretKey",
        "token labels");
  // 腾讯云的 SecretKey 与 Server 读取同一优先级：按原始键顺序看分槽，跳过非字符串；首个字符串（即使空串）优先于平坦值。
  check(usable_asr_token(L"synthetic-key") && !usable_asr_token(L"") &&
            !usable_asr_token(L"<YOUR_ASR_TOKEN_TENCENT>") &&
            !usable_asr_token(L"FAKESECRET_synthetic"),
        "only real tokens count");
  // 大小写别名按 Server 的原始 ASCII 键排序：TENCENT 是非字符串时跳过，随后 Tencent 的字符串生效；openai 槽不参与。
  const std::vector<AsrTokenSlotEntry> aliases{
      {L"tencent", L"synthetic-lower", true},
      {L"Tencent", L"synthetic-capital", true},
      {L"TENCENT", L"", false},
      {L"openai", L"synthetic-openai-slot", true},
  };
  // 服务 id 和 Server 一样按大小写不敏感比较：存成 Tencent 也走腾讯分支。
  check(is_tencent_asr(L"tencent") && is_tencent_asr(L"Tencent") && !is_tencent_asr(L"openai"),
        "provider ids compare case-insensitively");
  const auto ordered = ordered_provider_slots(L"tencent", aliases);
  check(ordered.size() == 3 && ordered[0].key == L"TENCENT" &&
            ordered[1].key == L"Tencent" && ordered[2].key == L"tencent",
        "Tencent aliases follow Server's raw key order");
  check(effective_asr_token(L"tencent", L"synthetic-flat", aliases) == L"synthetic-capital",
        "a non-string alias is skipped and the next string alias wins");
  const std::vector<AsrTokenSlotEntry> non_string_alias{{L"TENCENT", L"", false}};
  check(effective_asr_token(L"tencent", L"synthetic-flat", non_string_alias) ==
            L"synthetic-flat",
        "all non-string aliases fall back to the flat token");
  const std::vector<AsrTokenSlotEntry> empty_alias{
      {L"Tencent", L"", true}, {L"tencent", L"synthetic-lower", true}};
  check(effective_asr_token(L"tencent", L"synthetic-flat", empty_alias).empty() &&
            effective_asr_token(L"tencent", L"synthetic-flat",
                                {{L"tencent", L"<placeholder>", true}}).empty() &&
            !effective_asr_token(L"tencent", L"synthetic-flat", {}).empty(),
        "the first string alias decides, even when empty or a placeholder");
  // 每个服务都只读自己的分槽，不看腾讯的。
  check(effective_asr_token(L"openai", L"synthetic-flat", aliases) ==
            L"synthetic-openai-slot",
        "a service reads its own slot before the flat token");
  // 编辑时写平坦值和该服务的规范分槽、清掉全部大小写别名；清空则删掉全部别名。
  const auto existing = asr_token_edit(L"tencent", L"synthetic-existing");
  check(existing.flat == L"synthetic-existing" && existing.write_slot &&
            existing.remove_slots.empty(),
        "editing Tencent writes the flat token and the canonical slot");
  const auto same_canonical = asr_token_edit(L"tencent", L"synthetic-lower", aliases);
  check(same_canonical.flat == L"synthetic-lower" && !same_canonical.write_slot &&
            same_canonical.remove_slots ==
                std::vector<std::wstring>{L"TENCENT", L"Tencent"},
        "an unchanged canonical slot only clears the case aliases");
  const auto replaced = asr_token_edit(L"tencent", L"synthetic-replaced", aliases);
  check(replaced.flat == L"synthetic-replaced" && replaced.write_slot &&
            replaced.remove_slots == std::vector<std::wstring>{L"TENCENT", L"Tencent"},
        "replacing Tencent writes the canonical slot and clears every alias");
  const auto cleared = asr_token_edit(L"tencent", L"", aliases);
  check(cleared.flat.empty() && !cleared.write_slot &&
            cleared.remove_slots ==
                std::vector<std::wstring>{L"TENCENT", L"Tencent", L"tencent"},
        "clearing Tencent empties the flat token and removes every alias");
  const auto other = asr_token_edit(L"openai", L"synthetic-openai", aliases);
  check(other.flat == L"synthetic-openai" && other.write_slot &&
            other.remove_slots.empty(),
        "editing any service updates its own canonical slot");
  // 切走时按当前服务自己的槽位取值；切回时回填平坦值，两个服务各自的令牌不串。
  check(effective_asr_token(L"openai", L"synthetic-openai", aliases) ==
            L"synthetic-openai-slot" &&
            effective_asr_token(L"tencent", L"synthetic-openai", aliases) ==
                L"synthetic-capital",
        "switching away and back keeps each service's own token");
  // 回归：换一次服务会在 asr_tokens 里留下当前服务的旧令牌；编辑令牌只写平坦值时，
  // 设置页显示、状态和「测试」看新值，Server 仍读槽位里的旧值——测试通过而录音鉴权失败。
  // 这里跑真实的「切走 → 切回 → 编辑」三步，断言平坦值和该服务的槽位一起换成新令牌。
  {
    std::wstring flat = L"synthetic-old";
    std::vector<AsrTokenSlotEntry> slots;
    // 切到别的服务：共享层 provider_update 把当前服务的令牌写进分槽。
    slots.push_back({L"openai", flat, true});
    flat.clear();
    // 切回：分槽回填平坦值，此时两处相等，看不出问题。
    flat = effective_asr_token(L"openai", flat, slots);
    check(flat == L"synthetic-old", "switching back restores the slot into the flat token");
    const auto edit = asr_token_edit(L"openai", L"synthetic-new", slots);
    check(edit.write_slot && edit.remove_slots.empty(),
          "editing after a switch rewrites the service's own slot");
    flat = edit.flat;
    if (edit.write_slot) {
      bool replaced = false;
      for (auto &slot : slots)
        if (slot.key == L"openai") {
          slot.value = edit.flat;
          slot.string_value = true;
          replaced = true;
        }
      if (!replaced)
        slots.push_back({L"openai", edit.flat, true});
    }
    std::size_t openai_slots = 0;
    bool slot_has_new = false;
    for (auto const &slot : slots)
      if (slot.key == L"openai") {
        ++openai_slots;
        slot_has_new = slot.string_value && slot.value == L"synthetic-new";
      }
    check(flat == L"synthetic-new" && openai_slots == 1 && slot_has_new &&
              effective_asr_token(L"openai", flat, slots) == L"synthetic-new",
          "the flat token and the slot the server reads both take the new value");
  }
  check(asr_test_disabled(L"openai", L"api_key", L"  ", L""), "no token, no test");
  check(!asr_test_disabled(L"openai", L"api_key", L"t", L""), "a token is enough");
  check(asr_test_disabled(L"doubao", L"legacy", L"t", L" "), "legacy Doubao needs an App Key");
  check(!asr_test_disabled(L"doubao", L"api_key", L"t", L""), "the new Doubao key is enough");
  // 腾讯云必须同时有 SecretKey、AppID 和 SecretID；豆包的凭据不算腾讯的。
  check(asr_test_disabled(L"tencent", L"api_key", L"", L"", L"1259220000", L"AKID") &&
            asr_test_disabled(L"tencent", L"api_key", L"key", L"", L"", L"AKID") &&
            asr_test_disabled(L"tencent", L"api_key", L"key", L"", L"1259220000", L"") &&
            !asr_test_disabled(L"tencent", L"api_key", L"key", L"", L"1259220000", L"AKID"),
        "Tencent needs its own AppID, SecretID and SecretKey");
  check(asr_test_disabled(L"tencent", L"api_key", L"doubao-key", L"doubao-app-key"),
        "a Doubao key does not stand in for Tencent credentials");
  // 腾讯 AppID / SecretID 的就地校验与共享层 valid_tencent_app_id / valid_tencent_secret_id 相同：
  // trim 后为空允许逐项保存，非空时按字符集和长度限制；WinUI 与 Win7 的设置页都用它。
  check(tencent_app_id_saveable(L"") && tencent_app_id_saveable(L"1259220000") &&
            tencent_app_id_saveable(L" 1259220000 ") &&
            !tencent_app_id_saveable(L"AKID1259220000") && !tencent_app_id_saveable(L"12x") &&
            !tencent_app_id_saveable(L"\uFF11\uFF12") &&
            !tencent_app_id_saveable(L"1" + std::wstring(64, L'2')) &&
            !tencent_app_id_saveable(L"\uFEFF1259220000") &&
            tencent_app_id_saveable(L"1259220000\u0085"),
        "the Tencent AppID rule matches the shared save validation");
  check(tencent_secret_id_saveable(L"") && tencent_secret_id_saveable(L"AKIDsynthetic_Secret-ID") &&
            !tencent_secret_id_saveable(L"AKID secret") && !tencent_secret_id_saveable(L"AKID密钥") &&
            !tencent_secret_id_saveable(L"A" + std::wstring(256, L'K')) &&
            !tencent_secret_id_saveable(L"\uFEFFAKIDsynthetic") &&
            tencent_secret_id_saveable(L"AKIDsynthetic\u0085"),
        "the Tencent SecretID rule matches the shared save validation");
  // 腾讯 SecretKey / 模型：共享层保存整份偏好时也会校验，设置页先就地拦住，免得保存失败后回滚。
  check(tencent_secret_key_saveable(L"") && tencent_secret_key_saveable(L"  ") &&
            tencent_secret_key_saveable(L"synthetic-secret-key") &&
            tencent_secret_key_saveable(L" synthetic secret ") &&
            !tencent_secret_key_saveable(L"密钥") && !tencent_secret_key_saveable(L"key\nvalue") &&
            !tencent_secret_key_saveable(L"***") && !tencent_secret_key_saveable(L"<placeholder>") &&
            !tencent_secret_key_saveable(std::wstring(8193, L'k')) &&
            // 与共享层 `str::trim` 同集合：BOM 不裁掉（共享层会以非 ASCII 拒绝），U+0085 裁掉。
            !tencent_secret_key_saveable(L"\uFEFFsynthetic") &&
            tencent_secret_key_saveable(L"synthetic\u0085"),
        "the Tencent SecretKey rule matches the shared save validation");
  check(tencent_model_saveable(L"") && tencent_model_saveable(L"  ") &&
            tencent_model_saveable(L"Hy-ASR-3.0-preview") && tencent_model_saveable(L"16k_zh_en") &&
            !tencent_model_saveable(L"bad model") && !tencent_model_saveable(L"模型") &&
            !tencent_model_saveable(L"bad/model") &&
            !tencent_model_saveable(L"m" + std::wstring(128, L'x')) &&
            !tencent_model_saveable(L"\uFEFFHy-ASR-3.0-preview") &&
            tencent_model_saveable(L"16k_zh\u0085"),
        "the Tencent model rule matches the shared save validation");
  check(tencent_model_display(L"", L"tencent", L"Hy-ASR-3.0-preview") == L"Hy-ASR-3.0-preview" &&
            tencent_model_display(L"  16k_zh  ", L"tencent", L"Hy-ASR-3.0-preview") == L"16k_zh" &&
            tencent_model_display(L"", L"Tencent", L" Hy-ASR-3.0-preview ") == L"Hy-ASR-3.0-preview" &&
            tencent_model_display(L"", L"tencent", L"") == std::wstring(tencent_default_model) &&
            tencent_model_display(L"", L"openai", L"whisper-1").empty() &&
            tencent_model_display(L" whisper-1 ", L"openai", L"") == L"whisper-1",
        "empty Tencent model shows the catalog name; other providers stay blank");
  check(polish_test_disabled(L"\u3000") && !polish_test_disabled(L"t"), "polish token");

  // 识别语言建议与润色方案。
  check(language_choices(true).size() == 3 && language_choices(true)[0].value == L"zh-CN",
        "system recognition takes locales");
  check(language_choices(false).size() == 4 && language_choices(false)[3].value == L"auto",
        "providers take short codes and auto");
  check(polish_prompt_slot(L"") == L"cleanup" && polish_prompt_slot(L"custom_2") == L"custom_2",
        "the default polish preset");
  check(is_polish_custom_slot(L"custom_3") && !is_polish_custom_slot(L"cleanup"), "custom slots");
  check(polish_preset_prompt(L"zh2en").substr(0, 4) == L"你是中文" &&
            polish_preset_prompt(L"custom_1").empty(),
        "preset prompts");

  // 本地模型。
  check(format_model_bytes(0) == L"未知" && format_model_bytes(1.25e9) == L"1.3 GB" &&
            format_model_bytes(239.5e6) == L"240 MB" && format_model_bytes(200) == L"1 KB" &&
            format_model_bytes(1500) == L"2 KB",
        "model sizes");
  // 「不联网安装」一句：语音模型卡片和整句模型行（#10622）共用。文件名和地址是合成的。
  check(offline_install_spans({}).empty(), "no offline line without files");
  {
    const auto spans = offline_install_spans(
        {{L"model-a.tar.bz2", L"https://example.com/a", 239.5e6}, {L"tokens.txt", L"https://example.com/t", 1500}});
    std::wstring shown;
    for (auto const &span : spans)
      shown += span.text;
    check(shown == L"不联网安装：先下载 model-a.tar.bz2（240 MB）、tokens.txt（2 KB），再点“从文件导入”一起选中。文件改过名也能认出。",
          "offline line text");
    check(spans.size() == 5 && spans[0].url.empty() && spans[1].url == L"https://example.com/a" &&
              spans[2].url.empty() && spans[3].url == L"https://example.com/t" && spans[4].url.empty(),
          "only file names link to their download");
  }
  check(local_model_languages({L"zh", L"en", L"xx"}) == L"中文、英语、xx", "model languages");
  check(local_model_in_use(L"C:\\m\\a", L" C:\\m\\a\\ ") && !local_model_in_use(L"C:\\m\\a", L"") &&
            !local_model_in_use(L"C:\\m\\a", L"C:\\m\\b"),
        "the model in use");
  check(local_model_progress_percent(L"download", 50, 200) == 25 &&
            local_model_progress_percent(L"done", 0, 10) == 100 &&
            local_model_progress_percent(L"download", 5, 0) == 0 &&
            local_model_progress_percent(L"extract", 300, 200) == 100,
        "progress");
  check(local_model_stage_label(L"verify") == L"校验中" && local_model_stage_label(L"x") == L"准备中",
        "stage labels");
  check(local_model_import_error_message(L"busy") == std::wstring(L"该模型正在安装，请等待完成或先取消。") &&
            local_model_import_error_message(L"local_model_io") ==
                std::wstring(L"无法写入模型文件，请确认磁盘空间充足。"),
        "import error messages");
  check(local_model_import_error_message(msime::settings::models::error_code(
            L"local_model_size_mismatch: selected-model.bin")) ==
            std::wstring(L"所选文件和模型目录里的校验值不符，可能没下载完整或版本不对，请重新下载后再导入。"),
        "导入保留专属校验提示");
  check(local_model_import_error_message(msime::settings::models::error_code(
            L"local_model_format_mismatch: selected-model.bin")) ==
            std::wstring(L"所选文件和模型目录里的校验值不符，可能没下载完整或版本不对，请重新下载后再导入。"),
        "格式错误归一化后保留导入专属校验提示");
  // 内嵌资源不符是新码：用户的文件按长度认出、整份校验、解压全过之后才可能走到这里，
  // 对不上的是应用包里编进去的数据，指向更新输入法，不让用户反复重下。
  check(local_model_import_error_message(msime::settings::models::error_code(
            L"local_model_embedded_mismatch: x-asr-zh-en-bpe.vocab")) ==
            std::wstring(L"应用内置的模型数据不完整，请更新输入法后重试。") &&
            local_model_import_error_message(L"local_model_embedded_mismatch") ==
                std::wstring(L"应用内置的模型数据不完整，请更新输入法后重试。"),
        "内嵌资源不符指向应用包而不是用户文件");
  check(!local_model_import_error_message(msime::settings::models::error_code(
            L"local_model_cancelled: file selection")) &&
            local_model_import_error_message(L"new_model_error") ==
                std::wstring(L"操作失败，请重试。"),
        "导入复用取消与未知错误的公共处理");

  // #10633：对话框打不开或读不到所选文件时要有说明，用户自己关掉对话框不算失败。
  check(!local_model_picker_error_message(0, false) &&
            local_model_picker_error_message(static_cast<std::int32_t>(0x80004005U), false) ==
                std::wstring(L"无法打开或读取文件选择对话框（错误 0x80004005），请重试。") &&
            local_model_picker_error_message(0, true) ==
                std::wstring(L"读不到所选文件在本机上的路径，请先把模型文件保存到本机磁盘上的文件夹，再重新选择。"),
        "导入对话框失败的说明");

  // 「服务配置 ›」的状态（desktopVoiceServiceStatus 的 Windows 分支）：豆包没填时照实说没填，不说「暂用系统识别」。
  check(service_status(L"local", false, true, L"", L"", L"", L"", L"api_key") == L"未选模型" &&
            service_status(L"local", false, true, L"C:\\models\\a", L"", L"", L"", L"api_key") ==
                L"已选模型",
        "local recognition reports the chosen model");
  check(service_status(L"system", false, false, L"", L"t", L"", L"", L"api_key").empty(),
        "system recognition has no status");
  check(service_status(L"openai", true, false, L"", L"", L"", L"", L"api_key") == L"未填写" &&
            service_status(L"openai", true, false, L"", L" \t", L"", L"", L"api_key") == L"未填写" &&
            service_status(L"openai", true, false, L"", L"", L"saved", L"", L"api_key") == L"已填写" &&
            service_status(L"openai", true, false, L"", L"t", L"", L"", L"api_key") == L"已填写",
        "network services look at the current or the saved token");
  check(service_status(L"doubao", true, false, L"", L"", L"", L"", L"api_key") == L"未填写" &&
            service_status(L"doubao", true, false, L"", L"", L"", L"key", L"api_key") == L"未填写" &&
            service_status(L"doubao", true, false, L"", L"t", L"", L"", L"api_key") == L"已填写",
        "doubao with an API key");
  check(service_status(L"tencent", true, false, L"", L"", L"", L"", L"api_key", L"", L"") == L"未填写" &&
            service_status(L"tencent", true, false, L"", L"k", L"", L"", L"api_key", L"1259220000", L"AKID") ==
                L"已填写" &&
            service_status(L"tencent", true, false, L"", L"", L"k", L"", L"api_key", L"1259220000", L"") ==
                L"未填写",
        "Tencent status needs all three credentials");
  check(service_status(L"doubao", true, false, L"", L"", L"", L"", L"legacy") == L"未填写" &&
            service_status(L"doubao", true, false, L"", L"t", L"", L"", L"legacy") == L"未填写完整" &&
            service_status(L"doubao", true, false, L"", L"", L"", L"key", L"legacy") ==
                L"未填写完整" &&
            service_status(L"doubao", true, false, L"", L"t", L"", L"key", L"legacy") == L"已填写",
        "doubao legacy needs both the token and the app key");

  if (failures)
    return 1;
  std::puts("voice settings: ok");
  return 0;
}
