#pragma once
#import <Foundation/Foundation.h>
#import "../core/SharedVoicePreferences.h"
#include "TencentVoiceCatalog.h"

// 按持久化的 provider id 决定进程内用哪条识别通道。保持纯函数，免得设置页和控制器悄悄走偏：所有 HTTPS 整句预设（multipart，以及阿里云百炼的 chat_audio）都走整句请求路径，豆包、腾讯云混元和系统语音各有专用通道。有外部 provider socket 时，provider 路由全部交给它。
// `local` never takes this path: an installed on-device model directory runs in the helper (MSIMEVoiceUsesLocalModelHelper), and anything else the preference holds for it, such as a Whisper model file from before the model catalog, is refused before recording (MSIMEVoiceLocalModelMissing).
static inline BOOL MSIMEVoiceUsesNativeHTTPProvider(NSString *provider, BOOL providerSocketAvailable) {
    if (providerSocketAvailable) return NO;
    NSString *identifier = provider.lowercaseString ?: @"";
    return [@[@"openai", @"groq", @"siliconflow", @"everyapi", @"mistral", @"bailian",
              @"zhipu", @"minimax", @"custom"]
        containsObject:identifier];
}

// `local` with an installed model directory streams through the msime-voice-local helper process, never through a recognizer loaded into the input method, on the same controller path as Doubao so its partial text shows the same way. An external provider socket still owns all routing when present.
static inline BOOL MSIMEVoiceUsesLocalModelHelper(NSString *provider, BOOL providerSocketAvailable, BOOL modelDirectory) {
    return !providerSocketAvailable && modelDirectory && [provider.lowercaseString isEqual:@"local"];
}

// `local` without an installed model directory - no path, a Whisper model file saved before the model catalog, or a model deleted since - has nothing to run. Recording is refused before capture and the user is pointed at the voice settings, as Android's LocalAsrPolicy refuses a Whisper file, rather than the audio going to a recognizer the user did not pick. 未设置的服务按出厂默认 `local` 算（client-core 的 `VoiceInputPreferences::default`）。An external provider socket still owns all routing when present.
static inline BOOL MSIMEVoiceLocalModelMissing(NSString *provider, BOOL providerSocketAvailable, BOOL modelDirectory) {
    return !providerSocketAvailable && !modelDirectory &&
        (!provider || [provider.lowercaseString isEqual:@"local"]);
}

// 旧公开名保留给现有调用点，实际默认值只有 TencentVoiceCatalog.h 一份。
static inline NSString *MSIMEVoiceTencentDefaultModel(void) {
    return msime::voice::MSIMETencentDefaultModel();
}

// 腾讯云混元只走宿主自己的 WebSocket 流式通道，既不是 HTTPS 整句上传，也不是系统语音。
// 用户配置了外部 provider socket 时路由仍归它，腾讯凭据不参与。
static inline BOOL MSIMEVoiceUsesTencentStreaming(NSString *provider, BOOL providerSocketAvailable) {
    return !providerSocketAvailable && [provider.lowercaseString isEqual:@"tencent"];
}

// 腾讯云需要 AppID、SecretID 和 SecretKey 三项；缺任何一项都在录音前拒绝，不悄悄退回
// 系统识别或整句上传。外部 socket 自己持有凭据时不检查这里。
static inline BOOL MSIMEVoiceTencentCredentialsMissing(NSString *provider, NSString *appID,
                                                       NSString *secretID, NSString *secretKey,
                                                       BOOL providerSocketAvailable) {
    if (providerSocketAvailable || ![provider.lowercaseString isEqual:@"tencent"]) return NO;
    return appID.length == 0 || secretID.length == 0 || secretKey.length == 0;
}

// 外部 provider socket 有自己的凭据和路由。新的腾讯 AppID/SecretID 以及承载 SecretKey 的
// `asr_token` 不能随通用查询发给它；签名地址从未进入这份 options。
static inline NSDictionary *MSIMEVoiceProviderSocketOptions(NSDictionary *options) {
    if (![options isKindOfClass:NSDictionary.class]) return options;
    NSMutableDictionary *result = [options mutableCopy];
    [result removeObjectForKey:@"tencent_app_id"];
    [result removeObjectForKey:@"tencent_secret_id"];
    if ([[result[@"asr_provider"] lowercaseString] isEqual:@"tencent"])
        [result removeObjectForKey:@"asr_token"];
    return [result copy];
}

// MSIME-Windows StartRecording 在当前识别服务没有 API Token 时拒绝录音，并告诉用户去哪里填。这里覆盖本宿主自己带 Token 调用的服务——HTTPS 预设、豆包和腾讯云；本地模型（未设置时的出厂默认）、系统语音和外部 socket 都不从这项偏好取 Token，不在此列。腾讯云还要另查 AppID/SecretID，见 MSIMEVoiceTencentCredentialsMissing。
static inline BOOL MSIMEVoiceASRTokenMissing(NSString *provider, NSString *token, BOOL providerSocketAvailable) {
    if (providerSocketAvailable || token.length) return NO;
    return [provider.lowercaseString isEqual:@"doubao"] ||
        [provider.lowercaseString isEqual:@"tencent"] ||
        MSIMEVoiceUsesNativeHTTPProvider(provider, NO);
}

// Adapt native preferences to the provider contract. An unset Doubao authentication mode means the API key route. The boolean fallbacks match the shared macOS first-run defaults (`source_voice_default` in client-core).
static inline NSDictionary *MSIMEVoiceProviderOptions(NSDictionary *query, NSUserDefaults *defaults) {
    NSMutableDictionary *result = [query mutableCopy];
    id commitMode = [defaults objectForKey:@"MSIMEClientVoiceCommitMode"];
    result[@"commit_mode"] = [commitMode isKindOfClass:NSString.class] &&
        [@[@"tsf", @"sendinput", @"ctrl_v"] containsObject:commitMode] ? commitMode : @"tsf";
    id mode = [defaults objectForKey:@"MSIMEClientVoiceDoubaoAuthMode"];
    if ([mode isKindOfClass:NSString.class] && [@[@"api_key", @"legacy"] containsObject:mode])
        result[@"doubao_auth_mode"] = mode;
    else
        [result removeObjectForKey:@"doubao_auth_mode"];
    NSArray *options = @[
        @[@"polish_text", @"MSIMEClientVoicePolishText", @YES],
        @[@"doubao_enable_itn", @"MSIMEClientVoiceDoubaoEnableITN", @YES],
        @[@"doubao_enable_punc", @"MSIMEClientVoiceDoubaoEnablePunctuation", @YES],
        @[@"doubao_enable_ddc", @"MSIMEClientVoiceDoubaoEnableDDC", @YES]
    ];
    for (NSArray *option in options) {
        id value = [defaults objectForKey:option[1]];
        BOOL valid = [value isKindOfClass:NSNumber.class] &&
            CFGetTypeID((__bridge CFTypeRef)value) == CFBooleanGetTypeID();
        result[option[0]] = valid ? value : option[2];
    }
    // 腾讯只读自己的三项凭据和签名开关：Token 只从 `asr_tokens["tencent"]` 取，绝不借用
    // 其他服务的扁平值；模型为空时用生成目录的默认值，DDC 热词不参与。
    NSString *provider = [result[@"asr_provider"] isKindOfClass:NSString.class]
        ? [result[@"asr_provider"] lowercaseString] : @"";
    if ([provider isEqual:@"tencent"]) {
        NSString *slot = MSIMEVoiceTokenForProvider(defaults, @"MSIMEClientVoiceASRTokens",
                                                    @"tencent", @"");
        result[@"asr_token"] = slot ?: @"";
        NSString *model = [result[@"asr_model"] isKindOfClass:NSString.class]
            ? result[@"asr_model"] : @"";
        result[@"asr_model"] = model.length ? model : MSIMEVoiceTencentDefaultModel();
        result[@"tencent_app_id"] = [defaults stringForKey:@"MSIMEClientVoiceTencentAppID"] ?: @"";
        result[@"tencent_secret_id"] = [defaults stringForKey:@"MSIMEClientVoiceTencentSecretID"] ?: @"";
        for (NSString *key in @[@"asr_endpoint", @"asr_app_key", @"asr_resource_id",
                                 @"doubao_auth_mode", @"doubao_enable_ddc",
                                 @"doubao_boosting_table_id"])
            [result removeObjectForKey:key];
    } else {
        [result removeObjectForKey:@"tencent_app_id"];
        [result removeObjectForKey:@"tencent_secret_id"];
    }
    return [result copy];
}

// 全局与 IMK 入口共用同一份偏好映射，避免提供商凭据、润色和默认值分叉。
static inline NSDictionary *MSIMEVoiceQuery(NSUserDefaults *defaults, uint64_t generation, BOOL inlinePreedit) {
    NSString *language = [defaults stringForKey:@"MSIMEClientVoiceLanguage"] ?: @"zh-CN";
    NSDictionary *query = @{
        @"language": language.lowercaseString,
        @"generation": @(generation),
        @"stream": @(inlinePreedit && ([defaults objectForKey:@"MSIMEClientVoiceStreamInlinePreedit"] == nil || [defaults boolForKey:@"MSIMEClientVoiceStreamInlinePreedit"])),
        @"asr_provider": [defaults stringForKey:@"MSIMEClientVoiceASRProvider"] ?: @"local",
        @"asr_endpoint": [defaults stringForKey:@"MSIMEClientVoiceASREndpoint"] ?: @"",
        @"asr_model": [defaults stringForKey:@"MSIMEClientVoiceASRModel"] ?: @"",
        @"asr_model_path": [defaults stringForKey:@"MSIMEClientVoiceASRModelPath"] ?: @"",
        @"asr_token": [defaults stringForKey:@"MSIMEClientVoiceASRToken"] ?: @"",
        @"doubao_boosting_table_id": [defaults stringForKey:@"MSIMEClientVoiceDoubaoBoostingTableID"] ?: @"",
        @"asr_app_key": [defaults stringForKey:@"MSIMEClientVoiceDoubaoAppKey"] ?: @"",
        @"asr_resource_id": [defaults stringForKey:@"MSIMEClientVoiceDoubaoResourceID"] ?: @"",
        @"polish_enabled": @([defaults boolForKey:@"MSIMEClientVoicePolish"]),
        @"polish_prompt_id": [defaults stringForKey:@"MSIMEClientVoicePolishPromptID"] ?: @"cleanup",
        @"polish_provider": [defaults stringForKey:@"MSIMEClientVoicePolishProvider"] ?: MSIMEVoicePolishDefaultProvider,
        @"polish_model": [defaults stringForKey:@"MSIMEClientVoicePolishModel"] ?: @"",
        @"polish_endpoint": [defaults stringForKey:@"MSIMEClientVoicePolishEndpoint"] ?: @"",
        @"polish_token": [defaults stringForKey:@"MSIMEClientVoicePolishToken"] ?: @"",
        @"polish_thinking": [defaults stringForKey:@"MSIMEClientVoicePolishThinking"] ?: @"",
        @"polish_prompt_custom_1": [defaults stringForKey:@"MSIMEClientVoicePolishPromptCustom1"] ?: @"",
        @"polish_prompt_custom_2": [defaults stringForKey:@"MSIMEClientVoicePolishPromptCustom2"] ?: @"",
        @"polish_prompt_custom_3": [defaults stringForKey:@"MSIMEClientVoicePolishPromptCustom3"] ?: @""
    };
    return MSIMEVoiceProviderOptions(query, defaults);
}
