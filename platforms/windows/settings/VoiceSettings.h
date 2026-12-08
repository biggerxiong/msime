#pragma once
#include "ModelErrorMessages.h"
#include "TranslationServiceSettings.h"
#include "../../../shared/voice/PolishPromptWideCatalog.h"
#include "../../../shared/voice/VoiceLanguageCatalog.h"
#include "../../../shared/voice/VoiceHoldKeyCatalog.h"
#include <algorithm>
#include <array>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <cstdio>
#include <cwchar>
#include <iterator>
#include <map>
#include <optional>
#include <string>
#include <string_view>
#include <vector>

// 「语音输入」页识别服务与润色的展示规则，平台固定为 Windows：共享 Rust 目录的持有模型，豆包流式接口的匹配，识别语言的建议（`voice-language-options.tsx`），内置润色方案（共享 Rust 静态目录），「测试配置」何时可用（`voice-credential-test-config.ts`）和本地模型列表的文字（`local-model-helpers.ts`）。不依赖 Windows 和 WinRT 头文件，方便单独测试。
namespace msime::settings::voice {

struct Choice {
  std::wstring_view value;
  std::wstring_view label;
};

// Rust 的语音服务目录快照。持有字符串，避免 C 接口的 JSON 缓冲区释放后留下悬空视图。
struct ProviderDefaults {
  std::wstring id;
  std::wstring endpoint;
  std::wstring model;
  std::vector<std::wstring> models;
  std::wstring documentation;
  std::wstring title;
};

// 服务顺序和名称来自共享目录；宿主在读取后追加系统识别与本地模型。
inline std::vector<Choice> asr_provider_choices(std::vector<ProviderDefaults> const &table) {
  std::vector<Choice> choices;
  for (auto const &entry : table)
    choices.push_back({entry.id, entry.title});
  return choices;
}

// 系统识别和本地模型不用云服务凭据，其余服务以共享目录为准。
inline bool is_asr_service_provider(std::vector<ProviderDefaults> const &table,
                                    std::wstring_view provider) {
  return provider != L"system" && provider != L"local" &&
         std::any_of(table.begin(), table.end(),
                     [provider](ProviderDefaults const &entry) { return entry.id == provider; });
}

inline ProviderDefaults const *find_defaults(std::vector<ProviderDefaults> const &table,
                                             std::wstring_view provider) {
  for (auto const &entry : table)
    if (entry.id == provider)
      return &entry;
  return nullptr;
}

// 共享页 providerSettingValue：去掉首尾空白后的值，空时取这个服务的默认值，没有默认值时为空。
inline std::wstring provider_setting_value(std::wstring_view value, std::wstring_view provider,
                                           std::vector<ProviderDefaults> const &table,
                                           bool endpoint) {
  const auto trimmed = js_trim(value);
  if (!trimmed.empty())
    return std::wstring(trimmed);
  const auto *defaults = find_defaults(table, provider);
  if (!defaults)
    return {};
  return std::wstring(endpoint ? defaults->endpoint : defaults->model);
}

// 共享 Rust 目录的流式接口快照，同样持有字符串。
struct StreamEndpoint {
  std::wstring id;
  std::wstring endpoint;
  std::wstring title;
};

// 空地址按共享服务默认地址匹配；目录没有该地址时显示「自定义地址」。
inline std::wstring_view doubao_stream_endpoint_id(std::vector<StreamEndpoint> const &table,
                                                   std::wstring_view endpoint,
                                                   std::wstring_view default_endpoint) {
  const auto trimmed = js_trim(endpoint);
  const auto effective = trimmed.empty() ? default_endpoint : trimmed;
  for (auto const &option : table)
    if (option.endpoint == effective)
      return option.id;
  return L"custom";
}

// 豆包资源 ID 的出厂值（defaultVoiceInput.asr_resource_id）。
inline constexpr std::wstring_view doubao_default_resource_id = L"volc.seedasr.sauc.duration";

// 腾讯云混元流式识别的官方基地址。宿主和设置页都不能编辑它，签名在每次开始识别时现取。
inline constexpr std::wstring_view tencent_default_endpoint =
    L"wss://asr.cloud.tencent.com/asr/v2";

// 目录没有给出默认模型时，设置页仍显示这一项。与共享目录的 `Hy-ASR-3.0-preview` 相同。
inline constexpr std::wstring_view tencent_default_model = L"Hy-ASR-3.0-preview";

inline wchar_t ascii_fold(wchar_t value) {
  return value >= L'A' && value <= L'Z'
             ? static_cast<wchar_t>(value + (L'a' - L'A'))
             : value;
}

// 服务 id 与 Server 的 provider_token 一样按大小写不敏感比较：存成 "Tencent" 也走腾讯分支。
inline bool same_provider_id(std::wstring_view left, std::wstring_view right) {
  if (left.size() != right.size())
    return false;
  for (size_t index = 0; index < left.size(); ++index)
    if (ascii_fold(left[index]) != ascii_fold(right[index]))
      return false;
  return true;
}

inline bool is_tencent_asr(std::wstring_view provider) {
  return same_provider_id(provider, L"tencent");
}

// 共享 Rust `str::trim` 使用的 Unicode White_Space 集合。腾讯凭据的共享校验按它裁剪，
// 设置页必须用同一组字符：JS 的 `trim` 含 BOM、不含 U+0085，用它会放过 BOM 之类，
// 让共享层拒绝整份保存、页面重读回滚，把刚粘贴的值丢掉。
inline bool shared_whitespace(wchar_t character) {
  return (character >= 0x09 && character <= 0x0D) || character == 0x20 || character == 0x85 ||
         character == 0xA0 || character == 0x1680 || (character >= 0x2000 && character <= 0x200A) ||
         character == 0x2028 || character == 0x2029 || character == 0x202F || character == 0x205F ||
         character == 0x3000;
}

inline std::wstring_view shared_trim(std::wstring_view value) {
  std::size_t first = 0;
  std::size_t last = value.size();
  while (first < last && shared_whitespace(value[first]))
    ++first;
  while (last > first && shared_whitespace(value[last - 1]))
    --last;
  return value.substr(first, last - first);
}

// 腾讯云 AppID 的可保存性：与共享层 `valid_tencent_app_id` 相同，先 `trim`，空值允许逐项保存，
// 非空时是最多 64 字节的 ASCII 数字。设置页用它就地拦住非法输入，免得整份设置保存被偏好库拒绝后回滚。
inline bool tencent_app_id_saveable(std::wstring_view value) {
  const auto trimmed = shared_trim(value);
  if (trimmed.empty())
    return true;
  if (trimmed.size() > 64)
    return false;
  for (const wchar_t character : trimmed)
    if (character < L'0' || character > L'9')
      return false;
  return true;
}

// 腾讯云 SecretID 的可保存性：与共享层 `valid_tencent_secret_id` 相同，先 `trim`，空值允许逐项保存，
// 非空时是最多 256 字节的 ASCII 字母数字、下划线或短横线。
inline bool tencent_secret_id_saveable(std::wstring_view value) {
  const auto trimmed = shared_trim(value);
  if (trimmed.empty())
    return true;
  if (trimmed.size() > 256)
    return false;
  for (const wchar_t character : trimmed) {
    const bool allowed = (character >= L'0' && character <= L'9') ||
                         (character >= L'A' && character <= L'Z') ||
                         (character >= L'a' && character <= L'z') ||
                         character == L'_' || character == L'-';
    if (!allowed)
      return false;
  }
  return true;
}

// 腾讯云使用固定地址，设置页不画可编辑的地址；其他服务仍照旧显示。
inline bool asr_address_editable(std::wstring_view provider) {
  return !is_tencent_asr(provider);
}

// 腾讯云 SecretKey 的可保存性：与共享层 `valid_tencent_secret_key` 相同，先 `trim`，空值允许逐项保存，
// 非空时是有界、单行、ASCII 文本，且不是 `<…>` 或全 `*` 的掩码占位。设置页用它就地拦住非法输入，
// 否则一次非法粘贴会让整份设置保存被偏好库拒绝、页面重读回滚，把刚填的密钥丢掉。
inline bool tencent_secret_key_saveable(std::wstring_view value) {
  const auto trimmed = shared_trim(value);
  if (trimmed.empty())
    return true;
  if (utf8_length(trimmed) > 8192)
    return false;
  bool only_stars = true;
  for (const wchar_t character : trimmed) {
    if (character < 0x20 || character > 0x7E)
      return false;
    if (character != L'*')
      only_stars = false;
  }
  return trimmed.front() != L'<' && !only_stars;
}

// 腾讯云模型名的可保存性：与共享层 `valid_tencent_model` 相同，先 `trim`，空值回退默认模型，
// 非空时最多 128 个 ASCII 字节，只允许字母、数字、点、下划线和短横线。模型存错会让整条腾讯云识别不可用。
inline bool tencent_model_saveable(std::wstring_view value) {
  const auto trimmed = shared_trim(value);
  if (trimmed.empty())
    return true;
  if (trimmed.size() > 128)
    return false;
  for (const wchar_t character : trimmed) {
    const bool allowed = (character >= L'0' && character <= L'9') ||
                         (character >= L'A' && character <= L'Z') ||
                         (character >= L'a' && character <= L'z') ||
                         character == L'-' || character == L'_' || character == L'.';
    if (!allowed)
      return false;
  }
  return true;
}

// 腾讯云留空的识别模型在设置页显示目录里的默认模型名；已经保存的名字原样显示，这里不写回偏好。
// 其他服务的空模型仍保持空白，不把它们的下拉从「自定义」改成预置项。
inline std::wstring tencent_model_display(std::wstring_view stored, std::wstring_view provider,
                                          std::wstring_view default_model) {
  const auto trimmed = std::wstring(shared_trim(stored));
  if (!trimmed.empty() || !is_tencent_asr(provider))
    return trimmed;
  const auto fallback = std::wstring(shared_trim(default_model));
  return fallback.empty() ? std::wstring(tencent_default_model) : fallback;
}

// 「测试配置」实际发给共享层的地址：腾讯云只用目录里的固定基地址，绝不使用之前保存的其他服务地址。
inline std::wstring asr_test_endpoint(std::wstring_view provider, std::wstring_view stored,
                                      std::vector<ProviderDefaults> const &table) {
  if (is_tencent_asr(provider)) {
    const auto *defaults = find_defaults(table, provider);
    return defaults && !defaults->endpoint.empty() ? defaults->endpoint
                                                   : std::wstring(tencent_default_endpoint);
  }
  return provider_setting_value(stored, provider, table, true);
}

// 「测试豆包识别配置」发出的资源 ID：去掉首尾空白，留空（缺省或用户清空后存下的 ""）时用出厂值，与 Server 录音时的 `doubao_resource_id` 和共享页的 `asrServiceCredentialTestConfig` 一致，免得检查报配置无效、录音却照常进行。
inline std::wstring doubao_test_resource_id(std::wstring_view stored) {
  const auto trimmed = js_trim(stored);
  return std::wstring(trimmed.empty() ? doubao_default_resource_id : trimmed);
}

// 「服务配置」子视图里「识别服务」的「更多选项」打开页面时就展开（advancedChanged）：用户改过接口地址（不为空，也不是这个服务的默认地址），或豆包的资源 ID 不是出厂值，免得改过的值藏起来看不见。
inline bool asr_advanced_changed(std::vector<ProviderDefaults> const &table,
                                 std::wstring_view provider, std::wstring_view endpoint,
                                 std::wstring_view resource_id) {
  const auto *defaults = find_defaults(table, provider);
  const auto stored_endpoint = js_trim(endpoint);
  const auto stored_resource = js_trim(resource_id);
  // 腾讯云地址固定，旧服务留下的地址不展开「更多选项」，也不参与运行时。
  if (is_tencent_asr(provider))
    return false;
  return (!stored_endpoint.empty() &&
          stored_endpoint != (defaults ? std::wstring_view(defaults->endpoint) : std::wstring_view())) ||
         (provider == L"doubao" && !stored_resource.empty() &&
          stored_resource != doubao_default_resource_id);
}

// ---- 语音快捷键（voice-hotkeys.ts） ----

// 组合键顺序、名称和缺键默认值直接读取共享 Rust 目录的静态投影。
using HoldKey = msime::voice::VoiceHoldKeyCatalogEntry;
inline constexpr auto hold_keys = msime::voice::kVoiceHoldKeys;

// 「不使用」在下拉里的值；三个组合键的值是各自的偏好名。
inline constexpr std::wstring_view no_hold_key = L"none";

// 当前选中的组合键（selectedHoldKey）：存储里打开的第一个，缺的键按 HoldKey::fallback 算；三个都关时为「不使用」。以前可以同时打开几个，这样的配置在用户改动之前照旧显示第一个，打开页面时不改写存储。`stored` 只放存储里有的键。
inline std::wstring_view selected_hold_key(std::map<std::wstring_view, bool> const &stored) {
  for (auto const &hold : hold_keys) {
    const auto found = stored.find(hold.key);
    if (found == stored.end() ? hold.fallback : found->second)
      return hold.key;
  }
  return no_hold_key;
}

// 选中 `key`（「不使用」或不认识的值时三个都关）时要写入的值（holdKeyPatch）：三个一起写，选中的那个为开，其余为关。
inline std::array<std::pair<std::wstring_view, bool>, hold_keys.size()> hold_key_patch(std::wstring_view key) {
  std::array<std::pair<std::wstring_view, bool>, hold_keys.size()> patch{};
  for (size_t index = 0; index < hold_keys.size(); ++index)
    patch[index] = {hold_keys[index].key, hold_keys[index].key == key};
  return patch;
}

// 豆包鉴权方式：没有存或存空时是新版 API Key。
inline std::wstring_view doubao_auth_mode(std::wstring_view stored) {
  return stored.empty() ? std::wstring_view(L"api_key") : stored;
}

// 共享页 voiceAsrTokenLabel。腾讯云的 SecretKey 复用 asr_token/asr_tokens 槽位，但标签必须说清是 SecretKey。
inline std::wstring_view asr_token_label(std::wstring_view provider, std::wstring_view auth_mode) {
  if (is_tencent_asr(provider))
    return L"SecretKey";
  return provider == L"doubao" && auth_mode != L"legacy" ? L"Doubao API Key" : L"识别 API Token";
}

// Server 的 provider_token 只接受真正可用的令牌：空值、`<...>` 占位和 `FAKESECRET_` 测试值都不算，
// 分槽命中后也不再回退平坦值。设置页显示、状态和测试按同一份有效值判断。
inline bool usable_asr_token(std::wstring_view token) {
  return !token.empty() &&
         !(token.size() >= 2 && token.front() == L'<' && token.back() == L'>') &&
         token.rfind(L"FAKESECRET_", 0) != 0;
}

struct AsrTokenSlotEntry {
  std::wstring key;
  std::wstring value;
  bool string_value = false;
};

// Server 的 nlohmann 对象按原始键排序；只留下当前服务的大小写别名，按同一顺序供选择和清理。
inline std::vector<AsrTokenSlotEntry> ordered_provider_slots(
    std::wstring_view provider, std::vector<AsrTokenSlotEntry> slots) {
  slots.erase(std::remove_if(slots.begin(), slots.end(), [provider](AsrTokenSlotEntry const &slot) {
    return !same_provider_id(slot.key, provider);
  }), slots.end());
  std::sort(slots.begin(), slots.end(), [](AsrTokenSlotEntry const &left,
                                           AsrTokenSlotEntry const &right) {
    return left.key < right.key;
  });
  return slots;
}

// Server 先按原始键顺序读当前服务的分槽，跳过非字符串；命中第一个字符串后（即使是空串）不再看平坦值。
// 换一次语音服务就会把当前服务写进分槽（共享层 provider_update），所以每个服务都可能有一格，
// 设置页显示、状态和「测试」都必须按同一规则取值，否则测试通过而录音用另一份令牌。
inline std::wstring effective_asr_token(std::wstring_view provider, std::wstring_view flat,
                                        std::vector<AsrTokenSlotEntry> const &slots) {
  for (auto const &slot : ordered_provider_slots(provider, slots))
    if (slot.string_value)
      return usable_asr_token(slot.value) ? std::wstring(slot.value) : std::wstring();
  return usable_asr_token(flat) ? std::wstring(flat) : std::wstring();
}

// 原生语音令牌编辑的写入目标：同时写平坦值和当前服务的规范分槽，并把大小写别名收敛成一个规范键；
// 空值清空平坦值并删掉全部别名。与 Server 的读取优先级对齐，编辑后不会留下旧的分槽。
struct AsrTokenEdit {
  std::wstring flat;
  std::vector<std::wstring> remove_slots;
  bool write_slot = false;
};

inline AsrTokenEdit asr_token_edit(std::wstring_view provider, std::wstring_view value,
                                   std::vector<AsrTokenSlotEntry> const &slots = {}) {
  AsrTokenEdit edit;
  edit.flat = value;
  if (provider.empty())
    return edit;
  const auto ordered = ordered_provider_slots(provider, slots);
  if (value.empty()) {
    for (auto const &slot : ordered)
      edit.remove_slots.push_back(slot.key);
    return edit;
  }
  const std::wstring canonical_key(provider);
  bool canonical = false;
  for (auto const &slot : ordered) {
    if (slot.key == canonical_key) {
      canonical = true;
      if (!slot.string_value || slot.value != value)
        edit.write_slot = true;
    } else {
      edit.remove_slots.push_back(slot.key);
    }
  }
  if (!canonical)
    edit.write_slot = true;
  return edit;
}

// 「测试豆包识别配置」「测试语音识别配置」不可用：没有令牌，豆包旧版鉴权没有 App Key，
// 或腾讯云缺 AppID / SecretID（asrServiceCredentialTestDisabled）。
inline bool asr_test_disabled(std::wstring_view provider, std::wstring_view auth_mode,
                              std::wstring_view token, std::wstring_view app_key,
                              std::wstring_view tencent_app_id = {},
                              std::wstring_view tencent_secret_id = {}) {
  if (is_tencent_asr(provider))
    return js_trim(token).empty() || js_trim(tencent_app_id).empty() ||
           js_trim(tencent_secret_id).empty();
  return js_trim(token).empty() ||
         (provider == L"doubao" && auth_mode == L"legacy" && js_trim(app_key).empty());
}

// 「测试语音润色配置」不可用：没有令牌（polishServiceCredentialTestDisabled）。
inline bool polish_test_disabled(std::wstring_view token) { return js_trim(token).empty(); }

// 「识别」组里「服务配置 ›」一行右侧的状态，照共享页 `desktopVoiceServiceStatus` 的 Windows 分支：Windows 的豆包没填密钥时拒绝录音，不会改用系统识别，所以照实说没填。本地识别看有没有选模型；网络服务看当前框里的令牌，空时看按服务记下的那一份（`voice_input.asr_tokens[服务]`）；豆包旧版鉴权还要 App Key。系统识别不用配置，返回空，这一行只有箭头。
inline std::wstring_view service_status(std::wstring_view provider, bool service_voice,
                                        bool local_voice, std::wstring_view model_path,
                                        std::wstring_view token, std::wstring_view saved_token,
                                        std::wstring_view app_key, std::wstring_view auth_mode,
                                        std::wstring_view tencent_app_id = {},
                                        std::wstring_view tencent_secret_id = {}) {
  if (local_voice)
    return model_path.empty() ? L"未选模型" : L"已选模型";
  if (!service_voice)
    return {};
  const bool has_token = !js_trim(token).empty() || !js_trim(saved_token).empty();
  if (is_tencent_asr(provider))
    return has_token && !js_trim(tencent_app_id).empty() &&
                   !js_trim(tencent_secret_id).empty()
               ? L"已填写"
               : L"未填写";
  if (provider != L"doubao")
    return has_token ? L"已填写" : L"未填写";
  const bool has_app_key = !js_trim(app_key).empty();
  const bool legacy = auth_mode == L"legacy";
  if (!has_token && (!legacy || !has_app_key))
    return L"未填写";
  if (!has_token || (legacy && !has_app_key))
    return L"未填写完整";
  return L"已填写";
}

// 识别语言的建议（VoiceLanguageOptions）：系统识别用 zh-CN 这样的区域代码，也不能自动识别；其他识别器用短代码。
inline std::vector<Choice> language_choices(bool system_voice) {
  std::vector<Choice> choices;
  for (auto const &language : msime::voice::kLanguages) {
    const auto value = system_voice ? language.system_value : language.provider_value;
    const auto title = system_voice ? language.system_title : language.provider_title;
    if (!value.empty()) choices.push_back({value, title});
  }
  return choices;
}

// 内置名称与正文读取共享 Rust 目录的宽字符串导出，保留静态字符串视图。
using PolishPreset = msime::windows::PolishPromptWideCatalogEntry;
inline constexpr auto &polish_presets = msime::windows::kPolishPromptPresetsWide;

inline constexpr std::array<Choice, 3> polish_custom_slots{{
    {L"custom_1", L"自定义一"},
    {L"custom_2", L"自定义二"},
    {L"custom_3", L"自定义三"},
}};

// 选中的方案：没有存时是「精炼整理」（PolishPromptSection 的 `promptId || "cleanup"`）。
inline std::wstring_view polish_prompt_slot(std::wstring_view stored) {
  return stored.empty() ? std::wstring_view(L"cleanup") : stored;
}

inline bool is_polish_custom_slot(std::wstring_view slot) {
  return std::any_of(polish_custom_slots.begin(), polish_custom_slots.end(),
                     [slot](Choice const &choice) { return choice.value == slot; });
}

// 内置方案的提示词；自定义方案和不认识的 id 为空。
inline std::wstring_view polish_preset_prompt(std::wstring_view slot) {
  for (auto const &preset : polish_presets)
    if (preset.id == slot)
      return preset.prompt;
  return {};
}

// 「录音后端」：Windows 上空值是「系统默认」，然后是 voiceCaptureBackendOptions 给 Windows 的两项。设置页不再画这个下拉（Windows 只有一种录音方式，只给「麦克风」下拉），这张表留作判断存着的后端是不是这台主机的。
inline constexpr std::array<Choice, 3> capture_backend_choices{{
    {L"", L"系统默认"},
    {L"auto", L"自动选择"},
    {L"windows", L"Windows Audio"},
}};

// 存着的录音后端是不是这台主机的：与宿主的 VoiceCaptureSelection 一样不分大小写。不是时宿主不理会它和它的设备、用系统默认设备录音，「麦克风」下拉也照实显示成系统默认设备。
inline bool capture_backend_supported(std::wstring_view backend) {
  std::wstring lowered(backend);
  for (auto &ch : lowered)
    if (ch >= L'A' && ch <= L'Z')
      ch = static_cast<wchar_t>(ch - L'A' + L'a');
  return std::any_of(capture_backend_choices.begin(), capture_backend_choices.end(),
                     [&lowered](Choice const &choice) { return choice.value == lowered; });
}

// ---- 本地识别模型（local-model-helpers.ts） ----

// JavaScript 的 Math.round：.5 向正无穷取整。
inline double js_round(double value) { return std::floor(value + 0.5); }

// formatModelBytes。GB 保留一位小数时与 toFixed(1) 一样，正好在一半时进位（printf 在一半时取偶数）。
inline std::wstring format_model_bytes(double bytes) {
  if (!std::isfinite(bytes) || bytes <= 0)
    return L"未知";
  wchar_t buffer[64] = {};
  if (bytes >= 1e9)
    std::swprintf(buffer, 64, L"%.1f GB", js_round(bytes / 1e9 * 10) / 10);
  else if (bytes >= 1e6)
    std::swprintf(buffer, 64, L"%.0f MB", js_round(bytes / 1e6));
  else
    std::swprintf(buffer, 64, L"%.0f KB", std::max(1.0, js_round(bytes / 1e3)));
  return buffer;
}

// localModelLanguages：认识的语言代码换成中文名，用顿号连起来。
inline std::wstring local_model_languages(std::vector<std::wstring> const &languages) {
  static constexpr std::array<Choice, 5> names{{
      {L"zh", L"中文"}, {L"en", L"英语"}, {L"ja", L"日语"}, {L"ko", L"韩语"}, {L"yue", L"粤语"}}};
  std::wstring joined;
  for (std::size_t index = 0; index < languages.size(); ++index) {
    if (index > 0)
      joined += L"、";
    std::wstring_view shown = languages[index];
    for (auto const &name : names)
      if (name.value == languages[index])
        shown = name.label;
    joined += shown;
  }
  return joined;
}

// localModelInUse：去掉首尾空白和末尾的斜杠后，模型目录就是 asr_model_path。
inline bool local_model_in_use(std::wstring_view model_path, std::wstring_view asr_model_path) {
  auto normalize = [](std::wstring_view path) {
    path = js_trim(path);
    while (!path.empty() && (path.back() == L'\\' || path.back() == L'/'))
      path.remove_suffix(1);
    return path;
  };
  const auto path = normalize(asr_model_path);
  return !path.empty() && path == normalize(model_path);
}

// localModelProgressPercent。
inline int local_model_progress_percent(std::wstring_view stage, double downloaded, double total) {
  if (!(total > 0))
    return 0;
  if (stage == L"done")
    return 100;
  return static_cast<int>(std::clamp(std::floor(downloaded / total * 100), 0.0, 100.0));
}

// localModelStageLabel。
inline std::wstring_view local_model_stage_label(std::wstring_view stage) {
  if (stage == L"download")
    return L"下载中";
  if (stage == L"import")
    return L"导入中";
  if (stage == L"verify")
    return L"校验中";
  if (stage == L"extract")
    return L"解压中";
  if (stage == L"done")
    return L"完成";
  return L"准备中";
}

// 「不联网安装」要用户自己下载的一个文件：宿主列表（`msime_client_voice_local_models` 的模型、`msime_client_resource_packs` 的资源包）里 `import_files` 的一项，`url` 是上游下载地址。
struct LocalModelFile {
  std::wstring name;
  std::wstring url;
  double size = 0;
};

// 一段文字；`url` 不为空时画成链接。
struct TextSpan {
  std::wstring text;
  std::wstring url;
};

// 语音模型卡片和整句模型行共用的「不联网安装」一句：每个文件名连同大小链到它的上游地址，再说明怎么导入。没有文件时返回空，调用方不画这一句。
inline std::vector<TextSpan> offline_install_spans(std::vector<LocalModelFile> const &files) {
  std::vector<TextSpan> spans;
  if (files.empty())
    return spans;
  spans.push_back({L"不联网安装：先下载 ", {}});
  for (std::size_t index = 0; index < files.size(); ++index) {
    if (index > 0)
      spans.push_back({L"、", {}});
    spans.push_back({files[index].name + L"（" + format_model_bytes(files[index].size) + L"）",
                     files[index].url});
  }
  spans.push_back({L"，再点“从文件导入”一起选中。文件改过名也能认出。", {}});
  return spans;
}

// 「从文件导入」的打开对话框没给出可用的文件时的说明（共享页没有这一步，Tauri 的对话框在宿主里）。`failure` 是对话框的 HRESULT，用户关掉对话框时调用方传 0，不算失败；`no_paths` 是选了文件却一个本机路径也读不到。都没有时返回空。错误码按十六进制写出，便于对照报告。
inline std::optional<std::wstring> local_model_picker_error_message(std::int32_t failure,
                                                                    bool no_paths) {
  if (failure < 0) {
    wchar_t code[16];
    std::swprintf(code, std::size(code), L"0x%08lX",
                  static_cast<unsigned long>(static_cast<std::uint32_t>(failure)));
    return L"无法打开或读取文件选择对话框（错误 " + std::wstring(code) + L"），请重试。";
  }
  if (no_paths)
    return L"读不到所选文件在本机上的路径，请先把模型文件保存到本机磁盘上的文件夹，再重新选择。";
  return std::nullopt;
}

// localModelImportErrorMessage：文件对不上的几种换成针对导入的说法，其余和下载相同。
inline std::optional<std::wstring> local_model_import_error_message(std::wstring_view code) {
  if (code == L"local_model_import_missing")
    return L"所选文件里缺少这个模型需要的文件，请对照上面列出的文件全部下载后一起选中。";
  if (code == L"local_model_import_unreadable")
    return L"读取所选文件失败，请确认文件仍在原处、已完整下载到本机后重新选择。";
  if (code == L"local_model_checksum_mismatch")
    return L"所选文件和模型目录里的校验值不符，可能没下载完整或版本不对，请重新下载后再导入。";
  if (code == L"local_model_invalid_archive")
    return L"所选的模型压缩包内容不完整或不安全，已丢弃。请重新下载后再导入。";
  if (code == L"busy")
    return L"该模型正在安装，请等待完成或先取消。";
  return models::error_message(code);
}

} // namespace msime::settings::voice
