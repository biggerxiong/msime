# Agent Note: 腾讯云识别放进「识别服务」下拉框

Status: implemented

## Problem

腾讯云混元已经能在 Android、Windows 和 iOS 的设置页里，从「识别服务」下拉框选中，并在同一页填写 AppID、SecretID 和 SecretKey。macOS 却把入口放在输入法菜单的「腾讯云语音识别…」，HarmonyOS 放在设置页顶部的「腾讯云语音」按钮，Linux 的共享设置页只读、不能从下拉框写入 `voice-provider.json`。用户要在每个端用同一种方式找到这项服务。

协议、签名和凭据字段仍以 [2026-11-26 接入笔记](2026-11-26-tencent-hy-asr.md) 为准。这篇只改入口。

## Decision

六个端的腾讯云混元都从设置页「识别服务」下拉框进入，标题仍是「腾讯云 · 混元」。选中后在同一页填写凭据，不另开输入法菜单项或设置页顶部按钮。出厂默认识别服务仍是 `local`。

- 共享 React（macOS、Linux、HarmonyOS 的设置页）把 `tencent` 放进语音目录 JSON，下拉框可以选它。`ASR_SERVICE_PROVIDER_IDS` 仍不含它：那份列表只服务「一个 API Token 的 HTTP 识别」，腾讯云是三项凭据加现签的 WebSocket。进入腾讯云时写入官方地址 `wss://asr.cloud.tencent.com/asr/v2` 和目录默认模型，离开时写入目标服务的默认地址和模型。SecretKey 同时写入 `asr_token` 和 `asr_tokens.tencent`。
- macOS 和 HarmonyOS 的三项凭据、模型、「数字格式化」和「保留句末句号」写进共享 `voice_input`。macOS 输入法菜单不再有「腾讯云语音识别…」。缺凭据的提示指向设置页的「语音输入」。冻结的 AppKit 回退页仍不增加输入框：已选腾讯时只留一个禁用的当前项，并说明凭据在设置应用里填写。
- HarmonyOS 设置页顶部不再放「腾讯云语音」按钮。「测试腾讯云识别配置」把 `voice.asr` 且 `provider` 为 `tencent` 的请求交给共享层 `testApiCredential`，不走页面上的 HTTP 探测。
- Linux 的三项凭据继续只放在 `voice-provider.json` 的 `app_id`、`secret_id` 和 `token`。设置页在选中腾讯云时展示这三个输入框，保存和清除都允许作用于腾讯条目；留空的字段保留文件里已有的值，新建条目必须三项都有。不把上一个服务的地址写进腾讯条目。模型和两个开关仍在偏好里。翻译用的 `tencent-provider.json` 不在这条路径上。
- Windows（WinUI 与 Windows 7）和 iOS 本来就在原生「识别服务」里，这次不改它们的页面。

## Alternatives considered

- **保留 macOS 菜单和 Harmony 顶部按钮，只在 React 下拉框里再加一项** — 已经装好的用户不用改操作路径。但同一项服务会有两个入口，菜单和按钮里保存的字段和下拉框里的字段会分叉，用户也会继续在菜单里找。入口只留设置页这一处。
- **在冻结的 AppKit 回退页里做一套腾讯输入框** — 设置应用打不开时仍能在回退页填写。回退页已经冻结，不再加设置；凭据以设置应用为准，回退页只说明去哪里填。
- **Linux 把三项凭据写进 `preferences.json`** — 和 macOS 同一套字段，设置页不用分平台。语音服务只从 `voice-provider.json` 读签名材料，写进偏好不会被录音用到，还会把 SecretKey 放进会同步的偏好文档。

## Consequences

- 已经用菜单或顶部面板保存过的 macOS、Harmony 偏好不用迁移：字段名没变，下拉框选中腾讯云后读的是同一组 `tencent_app_id`、`tencent_secret_id` 和 `asr_tokens.tencent`。
- 已经手写过 Linux `voice-provider.json` 的人不用改文件。设置页第一次保存腾讯条目时，空白输入保留原值。
- `TencentVoiceSettingsWindow` 和 `TencentVoicePanel` 仍在工程里，但设置页和输入法菜单都不再打开它们。
