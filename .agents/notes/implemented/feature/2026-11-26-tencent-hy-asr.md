# Agent Note: 腾讯云混元流式语音识别接入

Status: implemented

## Problem

用户希望接入腾讯云混元语音识别大模型 `Hy-ASR-3.0-preview`（中英+20种方言混合引擎，官方文档 `cloud.tencent.com/document/product/1093/135476` 与 `1093/48982`）。该模型目前仅提供实时语音识别（WebSocket）接口，没有一句话或整句上传的 HTTP 接口，不能复用 [百炼请求格式](2026-10-09-bailian-asr-request-format.md) 或 OpenAI multipart 的录完上传通道。同时，腾讯云实时识别与现有豆包 WebSocket 有三处本质差异：

1. **三项凭据与单次连接 URL 签名**：调用需要 `AppID`、`SecretID` 和 `SecretKey` 三项凭据，而现有 `VoiceInputPreferences` 只有 `asr_app_key` 与 `asr_token`（含按服务分槽的 `asr_tokens`）两个槽位；每次建立 WebSocket 连接都必须生成新的 `voice_id`（UUID）、秒级 `timestamp`、`expired` 和正整数 `nonce`，将除 `signature` 外的查询参数按字典序排列后拼在 `asr.cloud.tencent.com/asr/v2/<appid>?` 后面，用 `SecretKey` 计算 HMAC-SHA1 并 Base64 编码，再做完整百分号编码追加为 `&signature=...`。
2. **裸 PCM 二进制帧与文本结束帧**：握手成功后直接发送 16 kHz 单声道 16 位 PCM 二进制消息（建议每 200 ms 发 6400 字节），结束时发送文本消息 `{"type":"end"}`，不使用豆包的 12 字节自定义二进制头与 gzip 压缩。
3. **按句递增序号的纯文本 JSON 回包**：豆包每帧返回整段话的当前全文，而腾讯云的 `result.voice_text_str` 只返回当前第 `index` 句的文字（`slice_type` 为 `0/1` 表示该句识别中、为 `2` 表示该句稳态定稿，下一句 `index` 递增），收到顶层 `"final": 1` 表示整段流结束。

## Decision

- 共享层新增识别服务 `tencent`（标题「腾讯云 · 混元」，默认接口 `wss://asr.cloud.tencent.com/asr/v2`，默认模型 `Hy-ASR-3.0-preview`，候选模型含 `Hy-ASR-3.0-preview`、`16k_zh_en`、`16k_zh`），加入 `client-core::preferences::ASR_PROVIDERS` 与 `client-providers::voice::provider_catalog::ASR_PROVIDERS`，并由 `export_voice_provider_catalog --write` 同步静态目录。出厂默认识别服务仍是 `local`，已有配置里的 `asr_provider` 原样沿用，不新增默认开启的联网行为。共享 React 设置页的目录 JSON 由同一导出工具滤掉 `tencent`，不新增凭据输入；共享 Rust、Linux Python 和 C++ 目录保留完整项。
- `VoiceInputPreferences` 新增 `tencent_app_id` 与 `tencent_secret_id` 两个显式字段（空值不写进文档）；SecretKey 使用私有槽 `asr_token` / `asr_tokens["tencent"]`。三项都列入 `Preferences::credential_slots()` 与 `restored_to_defaults_for()`，诊断快照脱敏、设置文件导出排除和恢复默认设置与其他凭据一致。校验先 `trim`：AppID 是最多 64 字节的 ASCII 数字，SecretID 是最多 256 字节的 ASCII 字母数字、下划线或短横线，SecretKey 是有界、单行、非掩码占位的 ASCII 文本；偏好允许空值逐项保存，签名要求三项非空。`msime_client_tencent_asr_configuration_issue` 只按同一组规则做纯语法校验（含模型名），不联网、不签名、不判断账号是否开通模型；失败固定返回同一句错误，不回显输入。
- `voice::provider::asr_request_format("tencent")` 返回 `ASR_REQUEST_TENCENT_WEBSOCKET`（`"tencent_websocket"`）。签名和分句解析集中在 `client-providers::voice::tencent_asr`，复用锁里已有的 `hmac 0.13.0` 与 `sha1 0.11.0`，不手写哈希。签名器只接受空或官方基地址（末尾 `/` 可选），主机和路径固定为 `asr.cloud.tencent.com/asr/v2/<AppID>`，其他主机、路径、端口、查询、用户信息或片段一律拒绝；每次开始识别用新的 UUID 和最多 10 位 `nonce` 生成一条 5 分钟有效的地址，`expired` 用 `checked_add`，一次会话一条、不复用。签名地址、原始请求和转写全文都是敏感数据，宿主不得记录、缓存、导出或落盘。
- `mobile_voice_provider_configuration` 对 `tencent` 走早分支，只读自己的字段：旧的 `asr_endpoint`、豆包热词和 DDC 都不参与；模型为空时回退 `Hy-ASR-3.0-preview`，每次调用现取签名地址。返回 `request_format=tencent_websocket`、官方签名地址和空 `token`/`headers`。`MobileVoiceProviderConfiguration` 的手写 `Debug` 不输出地址、请求头、令牌或热词表；`host-api` 的 `msime_client_tencent_asr_websocket_url` 与 `msime_client_tencent_asr_decode_message` 把地址、原始请求和转写标为敏感数据。
- 握手参数保持最小：`needvad=1` 固定开启，`convert_num_mode` 按 `doubao_enable_itn` 传 `1` 或 `0`，`filter_punc` 按 `doubao_enable_punc` 传 `0`（保留标点）或 `1`（过滤句末句号），`voice_format=1`（PCM），`engine_model_type` 取解析后的模型名；首版不传 `hotword_list`，也不把用户词库或前文带进握手。
- 流式协议按腾讯云的要求：宿主先等 `code=0` 的业务握手，确认后才发送 16 kHz、单声道、16 位裸 PCM（约 200 ms 或 6400 字节一帧）；结束时先排空剩余偶数字节，再发文字帧 `{"type":"end"}`。分句数组使用 `Segment { text, stable }`：共享层校验 `code == 0`，只接受 `slice_type` 0/1/2，晚到的 0/1 不覆盖稳态句，空的 0/1 不抹掉已有文字，2 重复帧幂等；`final=1` 允许不带结果，带结果时先更新再结束。宿主只认结束帧之后的最终结果，提前 final、错误帧、断开、取消和空最终都不上屏，也不退回中间转写。单次录音最多 300 秒；iOS 保留现有 60 秒听写上限，其他宿主更低的既有上限继续生效。
- 凭据测试（`credential::tencent_asr`）接入 `credential::test_service` 的 `voice.asr` 分支：先等 `code=0` 的业务握手（握手另有超时，Ping/Pong 沿用整个会话的帧数、字节数和总超时），确认后才发送一帧 200 ms（6400 字节）合成静音与结束文本帧，读到有效 `final` 才判有效；错误、断开或提前 final 都不发音频，也不打开麦克风。错误提示按腾讯云错误码（`4002` 鉴权失败、`4003` 未开通、`4004/4005` 欠费或资源耗尽、`4006` 并发或限流）和 HTTP 401/403/429/5xx 分类，只含固定文字和数字码。
- 设置页换服务补丁对腾讯云单独处理：用 FillDefaults 进入时强制官方端点与预设模型，离开时把目标服务的默认端点与模型写回（目标没有默认值时清空），Clear 仍只是明确清空；其他服务的切换语义不变。腾讯的 SecretKey 换走时留在 `asr_tokens.tencent`，不会跟着目标服务走。各平台只在原生入口接入，不复制签名或分句实现。
- 模型留空仍表示运行时用目录默认模型，设置页不因此改写偏好。显示上，空的腾讯云模型画出目录里的 `model`（目录没有名字时画出 `Hy-ASR-3.0-preview`）：鸿蒙 `Select` 用 `.value(selectedModel())` 把当前名字画在按钮上；Android 模型行和对话框说明用 `TencentAsrCodec.displayedModel` 与 `VoiceProviderCatalog.defaultModel`；WinUI 下拉只在腾讯这一行把空值显示成该名字，选中后才写入；Win7 用输入框提示文字，不把名字填进编辑框。已经保存的自定义名字原样显示。其他服务的空模型仍是空白或「自定义…」。macOS 与 iOS 本来就显示目录默认名。共享 React 不编辑腾讯模型。

各平台的接入边界：

| 平台 | 实际入口 | 边界 |
| --- | --- | --- |
| Windows | 原生语音设置（`platforms/windows/settings/main.cpp`、`settings/win7/VoiceForm.h`，规则在 `settings/VoiceSettings.h`） | 三项凭据；地址只读；模型留空时 WinUI 下拉和 Win7 输入框提示显示目录默认名，不改已保存的空值；SecretKey 同一次写平坦值与 `tencent` 分槽；开始前缺 AppID/SecretID 明确拒绝；单次 300 秒。 |
| macOS | 输入法菜单「腾讯云语音识别…」的独立原生窗口（`platforms/macos/src/voice/TencentVoiceSettingsWindow.mm`） | 通用语音页只保存润色与录音设备；独立窗口编辑三项凭据和识别模型并读写同一偏好目录；流式请求复用现有语音通道；300 秒。不提供 ITN 与「保留句末句号」开关（按默认开启），与 iOS/Android/Harmony/Windows 的差异是已知边界，待 macOS 原生设置迁移时补齐。 |
| Linux | 私有 `voice-provider.json`（`asr.provider:"tencent"` 与 `app_id`/`secret_id`/`token`），服务在 `platforms/linux/scripts/msime-linux-voice-provider` 与 `msime_voice_tencent.py` | Tauri 设置页只读识别并保留已有条目；IBus/Fcitx5 没有最终结果不上屏；缺 host API 固定提示；300 秒。 |
| Android | 原生语音设置 `platforms/android/java/app/msime/android/home/VoicePage.java` 与 `TencentVoiceSettingsRows.java` | 三项凭据；模型留空时行上和对话框显示目录默认名；流式会话在 `TencentAsrCodec`/`DoubaoStreamSession`；JNI 外层序列化壳与 1 MiB 原始消息分开；300 秒。 |
| iOS | 原生「语音」设置（`platforms/ios/App/Sources/settings/FeatureSettingsViews.swift`、`App/Services/CustomService.swift`）与 `TencentVoiceClient.swift` | SecretKey 存钥匙串腾讯专有 scope；只走流式，不能退成整段上传；保留现有 60 秒听写上限。 |
| HarmonyOS | 设置应用顶部「腾讯云语音」ArkUI 面板（`platforms/harmony/entry/src/main/ets/pages/TencentVoicePanel.ets`）与键盘 `HarmonyTencentRecognizer.ets` | 只配置三项凭据、模型和两个开关，不新增 WebView 桥接；模型下拉按钮显示当前模型名；采集与握手并行、本机有界缓存、未握手不发；300 秒；`.ets` 未在本机 DevEco SDK 构建，TS 回归不等于 HAP。 |
| 共享 React | `packages/ui/src/voice/voice-provider-catalog.json` | 导出时跳过 `tencent`，已选时只显示一个禁用的当前项；不新增面板或设置。 |

### 有效值与只读边界

WinUI（`platforms/windows/settings/main.cpp`）的令牌输入框显示 Server 实际会用的值：**每个服务**在 `voice_input.asr_tokens` / `polish_tokens` 里的同名分槽优先（服务 id 大小写不敏感），分槽存在时即使为空也按它算，分槽不是字符串或不存在时才回退平坦的 `asr_token` / `polish_token`；一次编辑同时写平坦值和该服务的规范分槽、清掉大小写别名，清空时两处一起删，重新打开页面不会从旧分槽把值复活。设置页的「测试配置」和 Server 都按这个优先级取有效令牌（`current_voice_token` / `provider_token`），看到的值、发出的测试请求和真正录音用的密钥是同一份。这条规则不能只给腾讯：换一次服务，共享层 `provider_update` 就把当时那个服务的令牌写进分槽，若编辑非腾讯服务时只写扁平值，Server 读槽位、设置页和「测试」读扁平值，结果是测试通过而录音鉴权失败。

macOS 的通用语音页在已选腾讯时只拥有润色与录音设备：读设置时不从钥匙串取 ASR 凭据，保存时只合并它拥有的润色与设备字段（`polishEnabled`、润色地址/模型/令牌/方案和 `captureDevice`），不写 `provider`、`endpoint`、`model`、`modelPath` 或 ASR 令牌，也不迁移、删除 ASR 钥匙串项。因此改麦克风或润色不会把旧 ASR 快照写回，也不会覆盖独立窗口的腾讯配置；三项凭据和模型在输入法菜单的独立原生窗口里读写同一偏好目录，保存用比较并交换重算补丁，模型为空时回落到共享目录的 `Hy-ASR-3.0-preview`。

共享 React 页面把腾讯当作“已选但不在 Web UI 编辑”的服务：目录导出和通用服务列表都不含它，当前值是腾讯时下拉框只补一个禁用的当前项用于显示服务名，说明文字指向原生入口，不画地址、模型、令牌或通用「测试配置」。切到别的服务由 `asrProviderUpdate` 写目标服务的默认地址和模型（目标没有默认值时清空），腾讯的 SecretKey 留在 `asr_tokens.tencent`，不混进目标服务；没有新增任何 Web UI 设置。

Linux 的 Tauri 设置页把 `voice-provider.json` 里的腾讯条目当只读：能识别主槽和 `asr_profiles.tencent`，按三项凭据、官方地址和模型校验，展示状态时不带出私有字段；通用表单不能创建或改写腾讯条目，保存其他识别或润色服务时保留腾讯条目的三项凭据和手写附加字段。分槽条目落盘时按既有布局不写 `provider`（`place_voice_entries` 会删掉，读取时再补回），主槽条目逐字保留。

### 流式失败与收尾

Linux 的语音服务在录音期间长时间没有识别回文字只当正常停顿，不结束会话；业务握手之后的读超时不会把会话判成断线。缺 `libmsime_host_api.so` 时腾讯请求返回 `voice_dependency_missing:host_api`，IBus 与 Fcitx5 显示固定的「腾讯云语音识别组件缺失，请重新安装输入法」，其他识别服务照常可用。发送线程记录 end 写入成功；收到有效 final 后，即使连接关闭握手失败，只要 end 已确认、final 已到且没有取消或先前失败，收尾异常不把结果改判为空。

Harmony 的腾讯会话让采集与建连、握手并行：握手前 PCM 只进本机 `TencentAsrAudioQueue`（最多 10 秒，且只保留完整 16 位采样），业务握手到达后才允许取包上传，未握手不会向网络发一帧音频。松手时没有有效 PCM 就走 `finishEmpty` 普通收尾，不发 end；有 PCM 但还没握手时最多等到本次会话原有的握手期限；已握手则按 200 ms 节奏排空尾包再发 `{"type":"end"}`。发送节拍锚在上一包的**应发时刻**（`TencentAsrPacer.sent` 用 `nextSendAt + 200 ms`，落后一个包内允许立即追平、超过一个包从当前时刻重排），不是从发送完成时刻起算：完成耗时和 50 ms 轮询延迟只平移一次、不会每包累积，平均发送速率正好 1 倍速，采集端恒为实时，本机队列不会越填越满（按完成时刻起算会让长录音在几十秒到几分钟后触发「音频队列已满」并丢掉整段结果）。end 写成功前收到的 final 先扣住，写成功后才交出；end 写失败即使 final 已到也不上屏；完整 final 已收到后再断开或关闭不改变结果。

### 传输与长度边界

Windows 7 的 `windows7-websocket-runtime` 由现有 CTest 经 `tests/tools/run_windows7_websocket_fixture.py` 启动：驱动生成临时 CA、私钥和动态端口，测试程序带 URL/CA 与本机合成 TLS 服务做真实往返，覆盖空头文字握手、分片 UTF-8 拼接以及文字帧与二进制帧互不认。只核对测试源码和夹具不能说明已经在 Windows 7 上跑通。

长度边界分两层：共享解码器只接受不超过 1 MiB 的单条原始线消息；`msime_client_tencent_asr_decode_message` 的外层请求还要装 JSON 转义后的消息与历史分句，另有 `2 * 1 MiB + 256 KiB` 的上限，给转义约两倍留空间。Android JNI 的序列化外壳把两层分开：外壳按 `2 * 1 MiB + 256 KiB` 接收，解出的 `message` 仍由共享解码器按 1 MiB 拒绝；不能用 1 MiB 同时限制两层。

这些修复只改变页面归属、取值来源、失败分类和收尾方式；出厂默认识别服务、已有 `asr_provider`、凭据与隐私边界都不变。

### 第二轮 review：静音、槽位与诊断

Windows 的腾讯读线程不再把「一段时间没有新帧」当成断线：WinHTTP 的 `ERROR_WINHTTP_TIMEOUT` 与 Windows 7 curl 传输的 30 秒读截止都经由 `Windows7WebSocket::receive` / `ReceiveMessage` 的 `idle` 出参区分出来，读线程再等一轮；真正的断线仍由错误、关闭帧或发送失败判定。腾讯云在静音期不下发任何帧，按原来的写法按住不出声 30 秒就会报「连接中断（错误码 9）」。重试只在发 end 之前：已开始收尾时读超时就退出，否则发送线程等 15 秒 final 后的 `join` 会一直阻塞；取消（`tencent_abort_`）后的收尾延迟仍不超过一次 30 秒读截止。豆包的读循环仍照旧，静音 30 秒在 Windows 上仍有同一个风险，本轮没改。WinHTTP 是否在 WebSocket 升级后仍执行 `WinHttpSetTimeouts` 的接收超时无法离线确认，所以按「可能执行」处理：两种行为下都不会再误判。

Windows 的令牌分槽从「只给腾讯」改成按服务通用（见「有效值与只读边界」）；`asr_token_edit` / `ordered_provider_slots` 按 provider 大小写不敏感筛槽位、排序仍按原始键，`is_tencent_asr` 也改成大小写不敏感，否则存成 `Tencent` 会绕到非腾讯分支、正好落进这个坑。`tests/runtime/provider_token.cpp` 里跑真实的「切走 → 切回 → 编辑」三步，断言设置页写入后 Server 读到的就是新值。

macOS 的通用语音页保存时以磁盘上现在的 `MSIMEClientVoiceASRTokens` 为基底、只更新当前服务一格，不再整份回写窗口打开时的快照。腾讯窗口在回退页开着时保存的新 SecretKey 不会被旧快照盖掉；`VoiceProviderSettingsKeysTest.mm` 用两个窗口交替写入的序列钉住这一点。

鸿蒙的系统返回键不再直接关腾讯面板，而是同面板自己的「返回」一样先问未保存的修改（`tencentBackRequest` 计数 + `@Watch`），误触返回不会静默丢掉密码框里的三项凭据。

Linux 保留腾讯服务端返回的数字错误码：`4002`/`4003`/`4004`/`4005`/`4006` 和 `5xxx` 各有一句固定说明写进服务日志（只含数字和固定文字，不带服务端正文），同时记录在流的 `error_code` 上。宿主提示仍是通用文案：Linux 的流式错误通道只传 `voice_dependency_missing:<detail>`，要把码显示给用户得改 `input-runtime` 的错误类型、`host-api` 的 FFI 返回和两个宿主的映射，属于单独的改动。`asr_model` 残留导致 `select_profile` 返回 `None` 时也把设置与私有配置两边的 provider/model 写进日志，用户不必从一句通用失败里猜。

Windows 缺 SecretKey 时改报「填写腾讯云的 SecretKey」，不再说成通用的 API Token。iOS 的签名地址校验补齐端口、`/asr/v2/` 路径、用户信息和片段（与 macOS 一致），`.tooLong` 文案改成 60 秒——iOS 的听写上限就是 60 秒，300 秒只是共享层的硬边界，原来说的「超过 300 秒」永远不会触发。

Android 运行时经 `msime_client_mobile_voice_configuration` 使用同一个 Rust 签名器取地址，其余宿主直接经 `msime_client_tencent_asr_websocket_url` 取地址；所有宿主都经 `msime_client_tencent_asr_decode_message` 解码，不在平台重写 HMAC、查询串或按 `index` 拼接。宿主的建连目标固定为腾讯云官方 `asr.cloud.tencent.com`；鸿蒙没有可证明禁止重定向的连接选项，实际重定向行为仍未验证。不保存或打印签名地址、原始请求和转写。平台细节和验证入口见各平台 README，这里不复制。

## Alternatives considered

- **在六个平台宿主各自实现腾讯云 HMAC-SHA1 签名与分句拼接** — 不需要新增 `host-api` C ABI 函数。但腾讯云签名对参数字典序、路径拼接（去掉 `wss://` 保留主机与路径）和 Base64 后 `+`、`/`、`=` 的百分号编码要求严格，分句拼接又要处理同一 `index` 多次非稳态更新与稳态覆盖，在 C++、Objective-C++、Swift、Java、ArkTS、Python 里各写一套极易产生边界分歧。收进 `client-providers` 后只维护一份实现。
- **只在收到 `slice_type == 2` 时把句子追加到已确认文本末尾** — 状态只需存一个字符串。但若服务端对同一 `index` 重发稳态帧会造成重复拼接，若录音结束时最后一句停在 `slice_type == 1` 就直接返回 `final: 1` 则会丢掉最后一句。按 `index` 槽位幂等覆盖再按序拼接能同时避免重复与丢尾。
- **连接时自动把用户拼音词库前 100 个高权重词拼进 `hotword_list` 查询参数** — 能利用混元 ASR 的临时热词能力。但 100 个中文热词经 URL 编码并纳入 HMAC-SHA1 原文后会让每次握手的查询串膨胀数千字节，且内测版对含特殊字符或超长热词会直接以 `4001` 拒绝整次连接；首版先保持握手参数最小化，后续按需单独评估。

## Consequences

- **收益**：六个平台都有原生入口，签名、分句和凭据探测只维护一份共享实现；用户手动选择腾讯云后即可使用普通话、英语和 20 种方言的流式识别，出厂默认和已有选择不变。
- **代价与限制**：腾讯云要求三项凭据；`Hy-ASR-3.0-preview` 只提供 5 分钟以内的 16 kHz 单声道 PCM 流式接口，超过 1:1 实时率的突发发送会回 `4000` 断开；iOS 受现有听写上限 60 秒，其他平台最多 300 秒；没有整段上传退路，取消不能撤回已发送音频。签名地址、原始请求和转写不能记录、缓存或落盘。六端装机、真实账号和麦克风、目标应用截图均未验收；Android、iOS、HarmonyOS 和 Windows 未跑的编译、运行与设备范围见 Verification。

## Verification

首轮记录（review 修复前，只作对照，不是本轮结果）：共享 `msime-client-providers --lib tencent` 18 项、Linux `tencent_stream.py` 16 项；其余首轮记录包括 client-core credential 18、export `--check`、`cargo fmt`、Android 旧 JVM 冒烟、Harmony 旧 TS、iOS 旧 typecheck、macOS 旧语法检查、Windows 旧便携检查和 Win7 源码核对。

上一轮 review 修复后的结果：

- **Web**：Vitest 定向 8 个文件、91 项通过。只使用已安装的第三方依赖，没有安装或更新依赖；测试的源码根和 alias 已确认指向当前分支。
- **Linux**：`tencent_stream.py` 18 项、目录 2 项与请求格式 6 项通过；IBus/Fcitx5 的通用 `voice_worker` 可移植测试、Fcitx5 源契约和 Rust `voice_provider_names_only_known_missing_dependencies` 通过。Tauri Linux 模块的 Rust 测试未在 Linux 运行。
- **共享 Rust / C ABI**：`msime-client-providers --lib tencent` 19 项、真实 `msime-host-api --lib tencent_asr_ffi` 1 项通过；用实际静态 `.a` 链接的 C++ 检查覆盖 1 MiB 原始消息、序列化外壳和配置校验；`export_voice_provider_catalog -- --check` 与 `cargo fmt` 通过。
- **macOS**：`DoubaoVoiceRequestTest.mm` 定义 `MSIME_TENCENT_VOICE_TESTING` 并链接真实 Rust 静态库，运行本机 Python WebSocket `doubao_voice_fixture.py` 通过，覆盖握手前禁发、末包→end、final/超时/取消；设置/路由的独立原生用例通过。最终夹具用 `useKeychain:NO` 完全隔离：测试不能读写用户钥匙串，否则结果会依赖本机登录状态并可能留下私有数据；这组测试没有记录任何用户钥匙串数据或私有状态。未做完整安装和 UI。
- **Android**：SDK 35 / JDK 17 定向构建后，JVM `DoubaoStreamSessionSmoke`、`VoiceFailurePolicySmoke` 通过；设备回归源码完成编译并包含真实 JNI 调用，但没有 NDK/.so，也没有 adb 设备执行。
- **iOS**：短超时替身测试里的真实生产 client harness 通过；Swift Simulator SDK typecheck、项目格式检查通过。没有跑 XCTest 或 iOS 运行时。**注意：这条首轮记录有误**，当时 App target 的 `KeyboardVoicePublisher` switch 没覆盖新增的 `.tencent`，真实源码 typecheck 实际会失败；修复轮的第三段记录补了修复、重跑和新的 C ABI 信封测试。
- **HarmonyOS**：两项定向 TS 测试、`test-harmony-arkts-subset.py`（74 个文件）通过。没有跑真实 DevEco HAP。
- **Windows**：便携设置测试通过；Windows 本机（不是 Windows 7 真机）用 Python 合成 TLS 夹具和 `windows7-websocket-runtime` 测试客户端通过启动、空头文字握手和文本分片。仍未运行 Windows 7 真二进制/WSS 或 WinUI 完整编译。

这些是定向测试、本机夹具或编译级覆盖。没有使用真实腾讯云账号，也没有六个平台的实际装机、麦克风或目标应用验收；真实腾讯账号的权限与限流、各平台安装包和输入法宿主行为不能从上面的结果推出。验证段到此完整；未覆盖范围就是下面列出的边界。

第二轮（静音、槽位与诊断）修复后的结果：

- **Windows 便携测试**：`scripts/test-windows-native-run.py` 160 项通过（本机编译并运行；`ui/voice_settings.cpp` 新增的槽位写入回归在内）。`tests/runtime/provider_token.cpp` 在本机用 nlohmann-json 3.11.3 单独编译运行通过（它需要 nlohmann，便携 runner 没装这个头时会跳过它），覆盖设置页与 Server 读到同一个令牌。`tests/voice/voice_session_policy.cpp` 在本机用真实 `shared/voice/VoiceProviders.cpp` 加本地桩运行通过（该测试本身需要 cppcodec 与宿主库，便携 runner 会把它归入需要 Windows 构建的一组）。
- **macOS**：`VoiceProviderSettingsKeysTest.mm` 编译运行通过；把基底改回 `self.tokenSlots` 后同一用例失败，确认它钉住了静音槽位覆盖。
- **Linux**：`tencent_stream.py` 20 项、`local_stream.py` 16 项、`provider_catalog.py` 2 项通过。
- **HarmonyOS**：`test-harmony-arkts-subset.py` 74 个宿主源通过。
- **iOS**：`swiftc -parse` 对客户端与测试源通过；签名地址校验的规则用同一份 Swift 条件在本机逐条跑过（拒绝错误主机、端口、路径、用户信息、片段，接受带查询的官方地址）。

未跑：Windows 的 `DoubaoAsrClient.cpp`、`Windows7WebSocket.h`、设置页 `main.cpp` 都没有编译（前者需要 vcpkg 的 curl/nlohmann 与 Win7 目标，后者是 WinUI）；`windows7-websocket-runtime` 与 `windows-voice-settings` 的 Windows 构建、iOS XCTest、HarmonyOS HAP 都未运行；腾讯静音 30 秒是否真的不再断线需真实账号与麦克风验证。

未覆盖：iOS XCTest 与 iOS 运行时；Android 设备测试、完整 APK 与 Gradle `VoicePage`；Windows 7 真二进制/WSS 与 WinUI 完整编译；HarmonyOS HAP；macOS 完整安装与 UI；Tauri Linux 模块的 Rust 测试；真实腾讯云账号和六平台实际装机、麦克风、目标应用截图。

### 第三轮修复（code review 后）

review 发现了首轮验证没有覆盖的问题，本轮按平台修复，仍未把“定向测试/本机夹具”当成真机验收：

- **iOS**：`KeyboardVoicePublisher` 与 `KeyboardVoicePublisherTests` 的 switch 补上 `.tencent`（腾讯只能 App 内流式，不发布给键盘直录）；用真实 `CustomService.swift`、`TencentVoiceClient.swift`、`KeyboardVoicePublisher.swift` 和 iOS 17 Simulator SDK 重跑 `swiftc -typecheck`，通过。另补三条链接真实 `libmsime_host_api` 的 C ABI 信封测试（签名 URL、decode、凭据测试），不只测替身 codec。仍未跑 Xcode 构建与 XCTest。
- **HarmonyOS**：面板「测试连接」先解共享 C ABI 的 `{ok,value:{ok,message}}` 外层信封再读凭据结论（此前只读外层，任何失败都显示成功）；重复的「尚未保存」只保留 `dirty` 那一行；外链跳转不再绕过未保存确认；文本帧也按 1 MiB 拒绝。新增 `tests/tencent-voice-panel-adapter.test.ts`，节点下 68 个 TS 测试通过、`test-harmony-*.py` 58 个通过（Python 3.12）。HAP 仍未构建。
- **Windows**：Win7 `VoiceForm` 的令牌读写改用与 Server/WinUI 相同的策略（分槽优先、大小写不敏感、清空删所有别名），provider 判断也大小写不敏感；`tencent_end_sent_` 改为 end 写成功后才置位，并新增“写期间到达的 final 先扣住、写失败丢弃”的状态；Win7 腾讯两行接进条件行机制、WinUI 的 AppID/SecretID 加行内校验。`test-windows-native-run.py` 160 项通过，`voice_settings.cpp`、`provider_token.cpp`、`voice_session_policy.cpp`、`routing.cpp` 本机通过；WinUI/Win7 代码仍未编译，Win7 真机/WSS 未验收。
- **Android**：设置页的润色状态改回共享解析（此前 Java 只读平坦 `polish_endpoint/model/token`，会误报“配置不完整”；腾讯分支会本地现签一条地址后立即丢弃，不联网、不显示、不缓存，也不写文件）；腾讯 4000 单独归为 `PACKET` 并给“音频发送异常，请重试”，不再复用“请缩短录音”；模型行加共享同款校验；腾讯云改为业务握手后才启动 `AudioRecord`，避免握手期缓冲积压和松手丢尾。JVM 冒烟在临时桩上编译并运行 `DoubaoStreamSessionSmoke`、`VoiceFailurePolicySmoke`（含突变验证）通过；`home/`、Gradle 与设备仍未跑。
- **Linux**：README 的 partial/缺失依赖摘要与腾讯例外、`host_api` 对齐；`clear_voice_in` 与 `save_voice_in` 一样拒绝腾讯条目；新增对应 Rust 测试；涉及的新增/修改注释改为中文。`tencent_stream.py` 20 项、`local_stream.py` 16 项、`provider_catalog.py` 2 项、`provider_request_format.py` 6 项等本机通过；Tauri Linux 模块和 ctest 未在本机运行。
- **共享 Rust**：`Preferences::validate` 在选中腾讯时校验 SecretKey（平坦值与 `asr_tokens.tencent`）和模型语法，三处共用 `client-core` 的同一组规则；HMAC-SHA1 补 RFC 2202 已知答案，文档示例测试改名为“脱敏回归向量”，不再暗示它验证了线上签名原文。`cargo fmt --check`、`msime-client-providers` 全量 lib 测试、腾讯定向测试、`voice_provider_settings`、`host-api` 信封测试、`input-runtime` detail 测试与 `export_voice_provider_catalog -- --check` 通过。

仍未验证：iOS Xcode 构建/XCTest、Android Gradle/`android-device-pr`/模拟器、HarmonyOS HAP、Windows WinUI/Win7 完整编译与真机、macOS CMake/CTest/安装 UI、Web Vitest、完整 `verify-local.sh --quick`、真实腾讯云账号与麦克风。界面改动仍没有改前/改后截图；这些必须在 PR 级门禁和真机验收里补齐，不能由本段替代。

### 第四轮（合并前 review 修复）

review 发现两处未编译/未运行范围里的确定问题，以及一处鸿蒙时序缺陷；本轮修复并补了测试：

- **Win7 设置页编译错误**：`settings/win7/VoiceForm.h` 的令牌框把 `std::wstring` 传给了只接受 `std::string_view` 的 `control_text::wide`，Win7 兼容设置宿主编译不过。改为直接 `effective_token(...).c_str()`；本机用 MinGW `-fsyntax-only` 复核 `SettingsWindow.cpp` 与 `tests/ui/windows7_voice.cpp` 通过。
- **Linux 设置应用新测试必失败**：`saving_other_voice_entries_keeps_tencent_private_fields_in_place` 断言分槽里的腾讯条目保存后逐字不变，但 `place_voice_entries` 按既有布局会删掉分槽条目的 `provider`（读取时再补回），断言改为比较去掉 `provider` 的期望；本笔记的措辞同步写明「三项凭据与手写附加字段保留，分槽条目的 `provider` 按布局规范化」（Linux README 原文写的是「原样保留三项凭据和私有字段」，已经准确，未改）。
- **鸿蒙长录音会整段失败**：`TencentAsrPacer` 原来从发送完成时刻起算下一包（`now + 200 ms`），而采集恒为 1 倍速，发送平均慢于实时，积压单调增长；发满 10 秒上限就 `fail` 掉整个会话。改为锚在上一包的应发时刻，落后一个包内允许追平、超过一个包从当前时刻重排（最多提前一包，不突发）；握手到达时再 `pacer.reset(now)` 一次，避免把积压和第一包挤在一起；`tencent-asr.test.ts` 用假时钟钉住「完成延迟不累积」「晚于应发时刻立即追平」「落后超过一个包不补发」。
- **鸿蒙面板外链跳转丢失**：腾讯面板打开期间到达的页面跳转原来只触发未保存确认、跳转本身永久丢失；改为先记下 `pendingLink`，面板关闭（确认放弃或本来没有改动）时补上，`tencent-voice-panel-adapter.test.ts` 增加对应用例。
- **Windows WinUI 保存回滚**：AppID/SecretID 已有就地校验，但腾讯 SecretKey（令牌框）和模型（自定义模型框）没有；这两项非法时共享层会拒绝整份保存，页面重读回滚会把刚粘贴的值丢掉。`VoiceSettings.h` 新增与共享层同规则的 `tencent_secret_key_saveable` / `tencent_model_saveable` 并接到令牌框与模型框（Win7 的保存前检查也补上模型）；这四个腾讯校验器的裁剪改用与 Rust `str::trim` 相同的 Unicode White_Space 集合（JS 的 trim 含 BOM、不含 U+0085，会让 BOM 通过设置页校验却被共享层拒绝，重新打开回滚丢内容的路径），`tests/ui/voice_settings.cpp` 增加断言，含 BOM 与 U+0085。
- **规范**：本轮改动过的英文注释改成中文（`VoicePolish.swift`、`FeatureSettingsViews.swift`、`ProviderPickerView.swift`、`DoubaoVoiceRequest.mm`）；删掉 macOS 回退页里只写不读的 `_tencentRetained`；鸿蒙适配测试里两处按当前工作目录读源码的路径改成 `__dirname` 相对路径。

本轮验证：Harmony `tsc` + 68 个 TS 测试全过（含新增的节拍与外链用例）、`test-harmony-arkts-subset.py` 74 个宿主源通过、Windows 便携测试 160 项通过（含新增的就地校验断言）、Win7 兼容设置同源源码 MinGW 语法检查通过、`cargo fmt --check` 与 `export_voice_provider_catalog -- --check` 通过。仍未验证：Linux `cargo test -p msime-desktop` 与 ctest 容器、WinUI MSVC 编译、HAP、真实腾讯云账号与麦克风、六端装机与界面截图。

第二轮 review 补充：节拍修复只保证「平均 1 倍速」，不等于慢网络也能用——单包 `socket.send` 耗时稳定在 200 ms 以内、握手不超过约 10 秒时才不会撞上 10 秒本机队列上限；单包超过约 250 ms 或反复卡顿仍会以「音频队列已满（错误码 10）」结束，这类失败文案像服务端错误，已记为已知边界。握手期间积累的音频在 1 倍速下不会排空（最多被 10 秒上限兜住），识别结果会永久滞后握手时长。这些都需要在真实账号下按长录音验收后再决定是否调整上限或失败文案。

## 第五轮（合并前独立 review 修复）

独立 review 发现两处确定会让 PR 门禁变红的缺陷，以及节拍、校验、文档等跨平台不一致。本轮修复：

- **macOS 测试目标**：`voice-provider-options-test` 经 `TencentVoiceCatalog.h` 引用 `msime_client.h`，却没有 host-api include 目录，CMake 全量构建会失败。给该目标补 `target_include_directories(... ../../crates/host-api/include)`。
- **Windows 兼容设置 CTest**：`windows7-voice` 对未显示的窗口断言 `IsWindowVisible`，而 `create()` 不显示窗口（只有 `run()` 显示）。测试先 `ShowWindow(SW_SHOWNOACTIVATE)`；腾讯两行的可见性与收起后行位移断言才真正生效。
- **发送节拍统一**：鸿蒙、macOS 已锚应发时刻，Android、Windows、Linux、iOS 仍按完成时刻起算，长录音会积压（Android 的 AudioRecord 缓冲丢音、其余撞 10 秒队列）。四处改成应发时刻 + 落后一包内追平/超过一包重排；新增 Android `TencentAsrPacer`、Windows `VoiceSendPacing.h`、Linux `next_send_time()`、iOS `send(...scheduledAt:state:)`，各加纯逻辑测试；iOS 另补单帧发送超时。
- **iOS 校验**：保存腾讯配置时补模型名校验（与共享 `valid_tencent_model` 同规则）；trim 改用 Rust 的 Unicode White_Space 集合（Foundation 的 `whitespacesAndNewlines` 多含 U+200B），保存前归一化，避免「保存成功、签名永远失败」。
- **macOS**：模型规则改为共享规则；trim 同上；关闭窗口时**重新读一次磁盘上的 provider**，只有当前服务就是腾讯才提交校验通过的未保存编辑，保存失败或校验不通过要么留在窗口、要么先明确「放弃修改」；当前是别的服务时关闭不落盘，避免「看一眼窗口」或另一个窗口刚切走服务后又被切回、覆盖原服务的模型。发送背压单独报「网络发送过慢」（含末包路径），腾讯请求读超时放宽到覆盖 300 秒录音，静音不再按 30 秒断线（握手和收尾各有期限）；握手期队列从 10 秒提到 16 秒，发送节拍锚应发时刻。
- **共享 Rust**：空文本的 `slice_type=2` 稳态帧不再抹掉已定稿句；腾讯四项校验只在选中腾讯时执行，别的宿主留下的坏值不会让整份偏好读写失败；读路径用 `PreferencesStore` 测，不再只测 serde 反序列化。
- **Linux**：私有文件里腾讯条目写错（含类型写成数字/布尔）只记一行 `ignoring invalid Tencent ASR entry` 并忽略该条，不再让服务以状态 2 退出；README 改成设置页不展示腾讯条目、状态看服务日志；发送节拍锚应发时刻；腾讯字段（含 endpoint）trim 改用 Rust 的 Unicode White_Space 集合（Tauri 状态校验同步），不再与运行期分叉。腾讯条目仍复用自己的凭据校验，不再套通用 Token 的可见字符白名单。
- **Android**：快按快松/没有 PCM 时按空结果收尾且不发空 `end`；握手等待响应松手，不再白等 5 秒；节拍改用应发时刻（`TencentAsrPacer`），并用慢发送的假连接断言接线，不再只测纯公式。
- **鸿蒙**：握手前队列从 10 秒提到 16 秒，避免 15 秒握手期限先撞队列上限；`voice-result-lifecycle.test.ts` 改 `__dirname` 相对路径。
- **文档**：CHANGELOG 补 Windows 令牌分槽修复；PRIVACY 限定「测试连接」的平台；旧笔记（百炼请求格式、共享语音目录）就地补充 tencent。

本轮验证：`cargo fmt --check`、`cargo test -p msime-client-core`（885）、`-p msime-client-providers`（372，2 ignored）、`-p msime-input-runtime`（493）、`-p msime-host-api`（1280 项通过、6 项 ignored；本机有 1 项剪贴板 provider socket 用例失败，单独运行同样失败，与本次改动无关；腾讯相关 5 项单独跑通过；翻译相关用例并行跑偶发 1 项失败、单跑通过）、`export_voice_provider_catalog -- --check`；Windows 便携 161（新增 `windows-voice-send-pacing` 在便携门禁里真正执行）；Android 616 个客户端源和 398 个测试源编译、394 个 JVM 冒烟通过（含慢发送接线断言）；Harmony 68 个 TS 测试与 ArkTS 子集 74 个宿主源通过；iOS 生产源码与测试 `swiftc -typecheck`（新增慢发送与发送超时用例，XCTest 未运行）；macOS 改动文件 `clang++ -fsyntax-only -Wall -Wextra -Werror`；Linux `tencent_stream` 25、`provider_catalog` 2、`local_stream` 16、`provider_request_format` 6；Tauri Linux 的 Rust 测试因本机无法读取 crates 缓存未运行。

仍未验证：macOS CMake 全量构建/CTest（本机缺 Sparkle）、Windows WinUI 与兼容设置的实际编译/运行（本机缺 nlohmann/curl，只做静态修改）、iOS XCTest、Harmony HAP、Android Gradle 与设备、真实腾讯云账号与六端装机；PR 级 `verify-local.sh --quick` 与界面截图仍未提供。已知未修：各宿主仍各有一份腾讯错误码文案（集中化要新增 C ABI），腾讯凭据/模型的 trim 与语法校验也仍各平台一份（共享 `msime_client_tencent_asr_configuration_issue` 尚未接进所有原生设置页）；Windows 读超时重试丢半帧的边界（结果帧很小，未在真机复现）；Linux 凭据探测文案白名单仍按固定句匹配；`platforms/windows/settings/main.cpp` 仍有约 60 行令牌读写接线。

## 第六轮（iOS 半速发送、Android 握手丢音）

第五轮把 iOS 的发送改成锚应发时刻，但 `send(_:scheduledAt:)` 在入口又把传入时刻加了 200 ms，而调用方把返回值原样当作下一帧的应发时刻。稳态下两帧间隔变成 400 ms，60 秒的话要再等约 60 秒才发 end。入口改为 `scheduledAt ?? now`，200 ms 只加在返回的下一帧时刻上；两帧测试补了上界，400 ms 不再能靠「间隔至少 180 ms」蒙混过去。

Android 第三轮起握手期间不 `startRecording`，是怕 AudioRecord 内部缓冲只能按 1 倍速排空、尾音被 stop 丢掉。其余平台已经改成握手期先把 PCM 放进本机队列。Android 对齐这一条：连接完成就录音，采集线程单独把样本放进「握手期限 + 1 秒」的队列，业务握手成功后才按原来的节拍上传。快按快松、一个样点都没有时仍然马上按空结果结束，不发空 end，也不干等握手。松手时已经有 PCM 则等到握手期限，成功再上传，超时或服务端报错则一帧都不发。队列满按音频包失败（`PACKET`），不新增失败枚举，也不提交半截结果。继续不在握手期录音被否掉：系统缓冲不是唯一能放 PCM 的地方，有界队列既能保住开头，也不会在 stop 时把尾音留在读不走的缓冲里。

本轮验证：Android `DoubaoStreamSessionSmoke` 用 JDK 21、`javac --release 17 -Xlint:all -Werror` 编译后整份通过，覆盖握手前录音、松手后补上的握手、有音频时的握手超时、空采集、队列满和原有慢发送节拍。iOS 本机没有 `swiftc` 和 Xcode，XCTest 未运行。Windows 读超时丢半帧仍不在本轮。

## 第七轮（默认模型名显示）

模型留空仍表示用目录默认模型，设置页不改写偏好。空的腾讯云模型在界面上画出目录里的名字：鸿蒙 `Select` 同时设 `.value(selectedModel())`；Android 模型行和对话框用 `displayedModel` 与 `defaultModel`；WinUI 只在腾讯这一行把空值显示成该名字；Win7 用输入框提示，不把名字填进编辑框。其他服务的空模型仍是空白或「自定义…」。

本轮验证：`g++ -std=c++20 -Wall -Wextra -Werror` 编译并运行 `windows-voice-settings`（含 `tencent_model_display`）；Android 客户端源（不含 `home/` 与 AndroidX）以 `-Xlint:all -Werror` 编译后，`VoiceProviderCatalogSmoke` 与 `DoubaoStreamSessionSmoke` 通过（classpath 把真实 `org.json` 放在 `android.jar` 桩之前）；Harmony `tsc` 后 `tencent-voice-panel-adapter.test.ts` 通过。仍未验证：WinUI 与 Win7 的实际编译和界面、Android `home/` 的 Gradle 编译与设备冒烟、Harmony HAP、六端截图。
