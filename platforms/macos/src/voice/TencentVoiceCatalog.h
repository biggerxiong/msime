#pragma once
#import <Foundation/Foundation.h>
#include "msime_client.h"
#include "../../../common/HostApiString.h"
#include "../../../../shared/voice/VoiceProviderCatalog.h"

#include <cstring>
#include <string_view>

// 腾讯云混元在共享语音目录里的默认模型和可选模型。默认值也从目录读取，但目录不可用时只退回
// 同一份生成头文件里的静态预设；可选模型只来自 msime_client_voice_provider_catalog，不在宿主
// 再抄一份 16k_* 名单。设置窗口把已有自定义模型追加到列表里，不擅自把它改成目录默认值。
namespace msime::voice {

static inline NSString *MSIMETencentCatalogText(std::string_view value) {
    return [[NSString alloc] initWithBytes:value.data() length:value.size()
                                  encoding:NSUTF8StringEncoding] ?: @"";
}

// 生成目录里腾讯云预设的默认模型；目录缺失时才退回同一常量。设置页和请求初始化都从这里取，
// 不在宿主维护第二份默认值。
static inline NSString *MSIMETencentDefaultModel(void) {
    for (const auto &preset : kAsrProviders) {
        if (preset.id == "tencent")
            return MSIMETencentCatalogText(preset.model) ?: @"Hy-ASR-3.0-preview";
    }
    return @"Hy-ASR-3.0-preview";
}

static inline BOOL MSIMETencentCatalogBoolean(id value) {
    return [value isKindOfClass:NSNumber.class] &&
        CFGetTypeID((__bridge CFTypeRef)value) == CFBooleanGetTypeID();
}

static inline BOOL MSIMETencentCatalogModelText(id value) {
    if (![value isKindOfClass:NSString.class] || [(NSString *)value length] == 0 ||
        [(NSString *)value length] > 256)
        return NO;
    return [(NSString *)value rangeOfCharacterFromSet:NSCharacterSet.controlCharacterSet].location == NSNotFound;
}

// 共享 Rust 目录的腾讯预设：`model` 是默认值，`models` 是建议列表（不限制用户已有自定义值）。
// 任意一层信封不合法都返回 nil，调用方退回静态默认模型，不展示半份名单。
static inline NSDictionary<NSString *, id> *MSIMETencentCatalogPreset(void) {
    auto raw = msime::host_api::own_string(msime_client_voice_provider_catalog());
    id envelope = raw ? [NSJSONSerialization JSONObjectWithData:
        [NSData dataWithBytes:raw.get() length:std::strlen(raw.get())] options:0 error:nil] : nil;
    if (![envelope isKindOfClass:NSDictionary.class] ||
        !MSIMETencentCatalogBoolean(((NSDictionary *)envelope)[@"ok"]) ||
        !CFBooleanGetValue((CFBooleanRef)(__bridge CFTypeRef)((NSDictionary *)envelope)[@"ok"]))
        return nil;
    id value = ((NSDictionary *)envelope)[@"value"];
    id presets = [value isKindOfClass:NSDictionary.class] ? ((NSDictionary *)value)[@"asr"] : nil;
    if (![presets isKindOfClass:NSArray.class]) return nil;
    for (id item in (NSArray *)presets) {
        if (![item isKindOfClass:NSDictionary.class]) continue;
        NSDictionary *preset = item;
        if (![preset[@"id"] isEqual:@"tencent"]) continue;
        id model = preset[@"model"];
        if (!MSIMETencentCatalogModelText(model)) return nil;
        NSMutableArray<NSString *> *models = [NSMutableArray array];
        id catalogModels = preset[@"models"];
        if ([catalogModels isKindOfClass:NSArray.class]) {
            for (id candidate in (NSArray *)catalogModels) {
                if (!MSIMETencentCatalogModelText(candidate)) continue;
                NSString *text = candidate;
                if (![models containsObject:text]) [models addObject:text];
            }
        }
        if (![models containsObject:(NSString *)model]) [models insertObject:model atIndex:0];
        return @{@"model": model, @"models": [models copy]};
    }
    return nil;
}

} // 命名空间 msime::voice
