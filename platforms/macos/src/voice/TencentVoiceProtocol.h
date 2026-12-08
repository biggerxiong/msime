#pragma once
#import <Foundation/Foundation.h>
#include "msime_client.h"
#include "../../../common/HostApiString.h"
#include "TencentVoiceCatalog.h"

#include <cstdint>
#include <cstring>
#include <string>
#include <string_view>
#include <utility>
#include <vector>

// 腾讯云混元流式识别的宿主侧薄适配。签名、URL 和分句拼接都在共享 Rust 层，这里只负责
// 把 C ABI 的 JSON 信封换成 Objective-C++ 值，并保存本次会话已经解出的分句。签名地址、
// 消息正文和转写全文都属于敏感数据：本文件不记录、不缓存到会话之外，错误文字也不回显
// 服务商原文或底层网络错误。
namespace msime::voice {

// 与共享层一致：200 ms 的 16 kHz 单声道音频是 3200 个样本、6400 字节；一次录音最多 300 秒。
inline constexpr std::size_t kTencentASRChunkSamples = 3200;
inline constexpr std::size_t kTencentASRMaximumSamples = 16000u * 300u;
inline constexpr std::size_t kTencentASRMaximumTextBytes = 64u * 1024u;
inline constexpr std::size_t kTencentASRMaximumSegments = 1024;
inline constexpr std::string_view kTencentASREndMessage = R"({"type":"end"})";

struct TencentASRSegment {
    std::string text;
    bool stable = false;
};

// 一帧解码结果。普通分句和错误帧都用它表示；错误帧的 segments/text 为空，调用方只能
// 读取 error_code，不能把此前的 partial 当成最终结果。
struct TencentASRMessage {
    bool handshake = false;
    bool last = false;
    bool has_error_code = false;
    std::int64_t error_code = 0;
    std::vector<TencentASRSegment> segments;
    std::string text;
};

static inline BOOL MSIMETencentStrictBoolean(id value) {
    return [value isKindOfClass:NSNumber.class] &&
        CFGetTypeID((__bridge CFTypeRef)value) == CFBooleanGetTypeID();
}

// 只接受 {ok:true,value:{...}} 这一种成功信封。调用方不需要、也不应该读取 error 原文。
static inline NSDictionary *MSIMETencentEnvelopeValue(id envelope) {
    if (![envelope isKindOfClass:NSDictionary.class]) return nil;
    id ok = ((NSDictionary *)envelope)[@"ok"];
    if (!MSIMETencentStrictBoolean(ok) ||
        !CFBooleanGetValue((CFBooleanRef)(__bridge CFTypeRef)ok)) return nil;
    id value = ((NSDictionary *)envelope)[@"value"];
    return [value isKindOfClass:NSDictionary.class] ? value : nil;
}

// 把 JSON 字符串限制在共享层的字节上限内，并拒绝 NUL 和无法 UTF-8 编码的字符串。
static inline BOOL MSIMETencentBoundedString(id value, std::size_t maximum, std::string *result) {
    if (![value isKindOfClass:NSString.class]) return NO;
    NSData *data = [(NSString *)value dataUsingEncoding:NSUTF8StringEncoding];
    if (!data || data.length > maximum) return NO;
    // 握手和静音结果里的空文本是合法值：不要对空 NSData 的 bytes 调 memchr 或 assign(null, 0)。
    if (data.length == 0) {
        if (result) result->clear();
        return YES;
    }
    if (std::memchr(data.bytes, 0, data.length)) return NO;
    if (result) result->assign(static_cast<const char *>(data.bytes), data.length);
    return YES;
}

// 设置页「测试连接」和服务端错误帧共用的原因。只给固定中文和数字错误码。
static inline NSString *MSIMETencentServiceErrorText(std::int64_t code) {
    switch (code) {
        case 4002:
            return @"腾讯云认证失败（错误码 4002），请确认 AppID、SecretID 与 SecretKey。";
        case 4003:
            return @"腾讯云语音识别服务未开通（错误码 4003）。";
        case 4004:
        case 4005:
            return [NSString stringWithFormat:@"腾讯云语音识别资源包耗尽或账号欠费（错误码 %lld）。", (long long)code];
        case 4006:
            return @"腾讯云语音识别并发或请求过多（错误码 4006），请稍后重试。";
        default:
            return [NSString stringWithFormat:@"腾讯云语音识别失败（错误码 %lld）。", (long long)code];
    }
}

// 为本次会话现取一条五分钟有效的签名地址。地址只留在本对象里，由一次 WSS 消费；不接收用户
// 配置的地址，也不写偏好或日志。失败时 error 是固定中文原因。
class TencentASRProtocol {
public:
    bool begin(NSString *appID, NSString *secretID, NSString *secretKey, NSString *model,
               BOOL enableITN, BOOL enablePunc, NSString **error = nullptr) {
        url_.clear();
        segments_.clear();
        if (![appID isKindOfClass:NSString.class] || ![secretID isKindOfClass:NSString.class] ||
            ![secretKey isKindOfClass:NSString.class] || ![model isKindOfClass:NSString.class])
            return fail(error, @"腾讯云语音识别配置无效，请检查 AppID、SecretID 与 SecretKey。");
        NSDictionary *request = @{
            @"app_id" : appID,
            @"secret_id" : secretID,
            @"secret_key" : secretKey,
            @"model" : model,
            @"enable_itn" : @(enableITN),
            @"enable_punc" : @(enablePunc),
        };
        NSData *body = [NSJSONSerialization dataWithJSONObject:request options:0 error:nil];
        if (!body || body.length > 32768)
            return fail(error, @"腾讯云语音识别配置无效，请检查 AppID、SecretID 与 SecretKey。");
        auto raw = msime::host_api::own_string(msime_client_tencent_asr_websocket_url(
            static_cast<const uint8_t *>(body.bytes), body.length));
        id envelope = raw ? [NSJSONSerialization JSONObjectWithData:
            [NSData dataWithBytes:raw.get() length:std::strlen(raw.get())] options:0 error:nil] : nil;
        NSDictionary *value = MSIMETencentEnvelopeValue(envelope);
        id url = value[@"url"];
        if (![url isKindOfClass:NSString.class] || [(NSString *)url length] == 0 ||
            [(NSString *)url length] > 8192)
            return fail(error, @"腾讯云语音识别配置无效，请检查 AppID、SecretID 与 SecretKey。");
        NSURLComponents *components = [NSURLComponents componentsWithString:url];
        // 地址由共享层签名，但宿主仍然核对一次：只允许官方 wss 主机和 v2 路径，绝不跟随到别处。
        if (![components.scheme.lowercaseString isEqual:@"wss"] ||
            ![components.host.lowercaseString isEqual:@"asr.cloud.tencent.com"] ||
            components.user || components.password || components.fragment ||
            ![components.path hasPrefix:@"/asr/v2/"] ||
            (components.port && components.port.integerValue != 443))
            return fail(error, @"腾讯云语音识别配置无效，请检查 AppID、SecretID 与 SecretKey。");
        const char *encoded = [(NSString *)url UTF8String];
        if (!encoded)
            return fail(error, @"腾讯云语音识别配置无效，请检查 AppID、SecretID 与 SecretKey。");
        url_ = encoded;
        return true;
    }

    // 解码一帧文字消息。历史分句只在整条信封和每个分句都合法后才替换；错误帧清空历史，
    // 让调用方没有机会把错误前的 partial 当成最终结果。
    bool decode(NSString *message, TencentASRMessage *decoded, NSString **error = nullptr) {
        if (decoded) *decoded = TencentASRMessage{};
        NSData *messageData = [message isKindOfClass:NSString.class]
            ? [message dataUsingEncoding:NSUTF8StringEncoding] : nil;
        if (!messageData || messageData.length > 1048576)
            return fail(error, @"腾讯云语音识别返回了无法解析的数据。");
        NSMutableArray *history = [NSMutableArray arrayWithCapacity:segments_.size()];
        for (const auto &segment : segments_) {
            NSString *text = [[NSString alloc] initWithBytes:segment.text.data()
                                                      length:segment.text.size()
                                                    encoding:NSUTF8StringEncoding];
            if (!text) return fail(error, @"腾讯云语音识别返回了无法解析的数据。");
            [history addObject:@{@"text" : text, @"stable" : @(segment.stable)}];
        }
        NSDictionary *request = @{@"segments" : history, @"message" : message};
        NSData *body = [NSJSONSerialization dataWithJSONObject:request options:0 error:nil];
        // 外层请求带历史分句，和共享 C ABI 的请求上限一致；单条 WebSocket 原始消息仍限 1 MiB。
        if (!body || body.length > MSIME_TENCENT_ASR_DECODE_REQUEST_MAX_BYTES)
            return fail(error, @"腾讯云语音识别返回了无法解析的数据。");
        auto raw = msime::host_api::own_string(msime_client_tencent_asr_decode_message(
            static_cast<const uint8_t *>(body.bytes), body.length));
        id envelope = raw ? [NSJSONSerialization JSONObjectWithData:
            [NSData dataWithBytes:raw.get() length:std::strlen(raw.get())] options:0 error:nil] : nil;
        NSDictionary *value = MSIMETencentEnvelopeValue(envelope);
        id handshake = value[@"handshake"];
        id last = value[@"last"];
        id text = value[@"text"];
        id returned = value[@"segments"];
        id errorCode = value[@"error_code"];
        if (!value || !MSIMETencentStrictBoolean(handshake) || !MSIMETencentStrictBoolean(last) ||
            ![text isKindOfClass:NSString.class] || ![returned isKindOfClass:NSArray.class])
            return fail(error, @"腾讯云语音识别返回了无法解析的数据。");
        const BOOL hasError = errorCode != nil && errorCode != NSNull.null;
        if (hasError) {
            if (![errorCode isKindOfClass:NSNumber.class] ||
                CFGetTypeID((__bridge CFTypeRef)errorCode) == CFBooleanGetTypeID() ||
                CFNumberIsFloatType((__bridge CFNumberRef)errorCode) ||
                [errorCode longLongValue] == 0)
                return fail(error, @"腾讯云语音识别返回了无法解析的数据。");
            segments_.clear();
            if (decoded) {
                decoded->handshake = MSIMETencentStrictBoolean(handshake) &&
                    CFBooleanGetValue((CFBooleanRef)(__bridge CFTypeRef)handshake) != 0;
                decoded->last = CFBooleanGetValue((CFBooleanRef)(__bridge CFTypeRef)last) != 0;
                decoded->has_error_code = true;
                decoded->error_code = [errorCode longLongValue];
            }
            return true;
        }
        std::vector<TencentASRSegment> next;
        next.reserve([returned count]);
        std::size_t total = 0;
        for (id item in (NSArray *)returned) {
            if (![item isKindOfClass:NSDictionary.class]) return fail(error, @"腾讯云语音识别返回了无法解析的数据。");
            id segmentText = ((NSDictionary *)item)[@"text"];
            id stable = ((NSDictionary *)item)[@"stable"];
            std::string valueText;
            if (!MSIMETencentStrictBoolean(stable) ||
                !MSIMETencentBoundedString(segmentText, kTencentASRMaximumTextBytes, &valueText))
                return fail(error, @"腾讯云语音识别返回了无法解析的数据。");
            total += valueText.size();
            if (next.size() >= kTencentASRMaximumSegments || total > kTencentASRMaximumTextBytes)
                return fail(error, @"腾讯云语音识别返回了无法解析的数据。");
            next.push_back({std::move(valueText),
                            CFBooleanGetValue((CFBooleanRef)(__bridge CFTypeRef)stable) != 0});
        }
        std::string fullText;
        if (!MSIMETencentBoundedString(text, kTencentASRMaximumTextBytes, &fullText))
            return fail(error, @"腾讯云语音识别返回了无法解析的数据。");
        segments_ = std::move(next);
        if (decoded) {
            decoded->handshake = CFBooleanGetValue((CFBooleanRef)(__bridge CFTypeRef)handshake) != 0;
            decoded->last = CFBooleanGetValue((CFBooleanRef)(__bridge CFTypeRef)last) != 0;
            decoded->segments = segments_;
            decoded->text = std::move(fullText);
        }
        return true;
    }

    const std::string &url() const noexcept { return url_; }
    const std::vector<TencentASRSegment> &segments() const noexcept { return segments_; }

private:
    static bool fail(NSString **error, NSString *message) {
        if (error) *error = message;
        return false;
    }

    std::string url_;
    std::vector<TencentASRSegment> segments_;
};

// 设置页「测试连接」的通用凭据探测适配。外层信封的成功与否和里面的 {ok,message} 都严格
// 检查；这里不录音，联网只由用户在设置页显式点按触发。调用方应在工作线程上执行。
static inline NSDictionary *MSIMETencentCredentialProbe(NSString *appID, NSString *secretID,
                                                        NSString *secretKey, NSString *model,
                                                        BOOL enableITN, BOOL enablePunc) {
    NSDictionary *config = @{
        @"provider" : @"tencent",
        @"app_id" : appID ?: @"",
        @"secret_id" : secretID ?: @"",
        @"token" : secretKey ?: @"",
        @"model" : model ?: @"",
        @"enable_itn" : @(enableITN),
        @"enable_punc" : @(enablePunc),
    };
    NSDictionary *request = @{@"service" : @"voice.asr", @"config" : config};
    NSData *body = [NSJSONSerialization dataWithJSONObject:request options:0 error:nil];
    if (!body || body.length > 65536)
        return @{@"ok" : @NO, @"message" : @"测试请求无效，请重试。"};
    auto raw = msime::host_api::own_string(msime_client_test_api_credential(
        static_cast<const uint8_t *>(body.bytes), body.length));
    id envelope = raw ? [NSJSONSerialization JSONObjectWithData:
        [NSData dataWithBytes:raw.get() length:std::strlen(raw.get())] options:0 error:nil] : nil;
    NSDictionary *value = MSIMETencentEnvelopeValue(envelope);
    id ok = value[@"ok"];
    id message = value[@"message"];
    if (!value || !MSIMETencentStrictBoolean(ok) || ![message isKindOfClass:NSString.class] ||
        [(NSString *)message length] > 1024)
        return @{@"ok" : @NO, @"message" : @"测试请求失败，请重试。"};
    return @{@"ok" : ok, @"message" : message};
}

} // namespace msime::voice
