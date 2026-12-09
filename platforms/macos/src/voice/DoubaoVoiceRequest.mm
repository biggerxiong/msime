#import "DoubaoVoiceRequest.h"
#import "VoiceFailureMessages.h"
#import "TencentVoiceProtocol.h"
#include "msime_client.h"
#include "../../../common/HostApiString.h"
#include <algorithm>
#include <chrono>
#include <cmath>
#include <cstring>
#include <stdexcept>
#include <vector>

// 帧格式（头部、gzip、序号）归 client-providers 管，经 host-api 的豆包 ABI 调用，iOS 和 Android 也走这套 ABI。本文件负责套接字、PCM 分块，以及从解码后的载荷里读出转写文本。
namespace {
constexpr std::size_t kDoubaoChunkSamples = 3200; // 200 ms at 16 kHz.
constexpr NSUInteger kDoubaoResponseLimit = 1024 * 1024;
constexpr NSUInteger kDoubaoQueuedBytesLimit = 320000;
// 腾讯云握手最长 10 秒，握手期间不发送；队列留出覆盖握手期限的余量，不能和期限刚好一样。
constexpr NSUInteger kTencentQueuedBytesLimit = 16000 * 2 * 16; // 16 秒 PCM

// 发送背压不是录音格式问题：队列满说明上行太慢，不能报成“录音格式无效”。
struct TencentBackpressure : std::exception {
    const char *what() const noexcept override { return "tencent backpressure"; }
};
#ifdef MSIME_TENCENT_VOICE_TESTING
// 回环夹具在本机立即应答；缩短两个等待，超时用例不用拖 30 秒。
constexpr NSTimeInterval kTencentHandshakeSeconds = 3;
constexpr NSTimeInterval kTencentFinalSeconds = 3;
static NSURL *MSIMETencentVoiceTestEndpoint = nil;
static NSTimeInterval MSIMETencentVoiceTestEndSendDelay = 0;
#else
constexpr NSTimeInterval kTencentHandshakeSeconds = 10;
constexpr NSTimeInterval kTencentFinalSeconds = 30;
#endif
NSError *DoubaoFailure(NSString *detail = nil) {
    NSMutableDictionary *info = [@{NSLocalizedDescriptionKey:@"豆包语音请求失败，请检查服务设置或重试"} mutableCopy];
    if (detail.length) info[MSIMEVoiceFailureDetailKey] = detail;
    return [NSError errorWithDomain:@"app.msime.client.voice.doubao" code:1 userInfo:info];
}
// 腾讯云的错误只带本宿主拼好的固定原因或数字错误码，绝不把 URLSession 的 NSError、地址、
// 请求头或服务端原文交给上屏层。
NSError *TencentFailure(NSString *detail = nil) {
    NSMutableDictionary *info = [@{NSLocalizedDescriptionKey:@"腾讯云语音识别请求失败，请检查服务设置或重试"} mutableCopy];
    if (detail.length) info[MSIMEVoiceFailureDetailKey] = detail;
    return [NSError errorWithDomain:@"app.msime.client.voice.tencent" code:1 userInfo:info];
}
// 腾讯只发裸 PCM：有限、单声道、16 kHz float 样本转成 little-endian signed 16-bit。
NSData *TencentPCM(const float *samples, std::size_t count) {
    if (!samples && count) return nil;
    NSMutableData *pcm = [NSMutableData dataWithLength:count * 2];
    auto *bytes = static_cast<uint8_t *>(pcm.mutableBytes);
    for (std::size_t index = 0; index < count; ++index) {
        if (!std::isfinite(samples[index]) || std::fabs(samples[index]) > 1) return nil;
        const auto value = static_cast<uint16_t>(static_cast<int16_t>(samples[index] * 32767.0f));
        bytes[2 * index] = static_cast<uint8_t>(value);
        bytes[2 * index + 1] = static_cast<uint8_t>(value >> 8);
    }
    return pcm;
}
NSUInteger MessageLength(NSURLSessionWebSocketMessage *message) {
    return message.type == NSURLSessionWebSocketMessageTypeData
        ? message.data.length : [message.string lengthOfBytesUsingEncoding:NSUTF8StringEncoding];
}
// The full client request, sequence 1. Nil when the options cannot be encoded.
NSData *StartFrame(bool enableITN, bool enablePunctuation, bool enableDDC, NSString *boostingTable) {
    NSData *table = [boostingTable dataUsingEncoding:NSUTF8StringEncoding] ?: NSData.data;
    const auto *tableBytes = static_cast<const uint8_t *>(table.bytes);
    size_t length = 0;
    // A null, zero-capacity output only asks for the size.
    msime_client_doubao_start_frame(enableITN, enablePunctuation, enableDDC, tableBytes, table.length, nullptr, 0, &length);
    if (!length) return nil;
    NSMutableData *frame = [NSMutableData dataWithLength:length];
    if (!msime_client_doubao_start_frame(enableITN, enablePunctuation, enableDDC, tableBytes, table.length,
            static_cast<uint8_t *>(frame.mutableBytes), frame.length, &length) || length != frame.length)
        return nil;
    return frame;
}
// One audio packet: finite mono float PCM in [-1, 1], sent as little-endian signed 16-bit. At most one 200 ms chunk, only the final packet may be empty, and audio sequence numbers start at 2. Nil for anything else.
NSData *AudioFrame(const float *samples, std::size_t count, int32_t sequence, bool last) {
    if (sequence < 2 || count > kDoubaoChunkSamples || (!samples && count) || (!last && !count)) return nil;
    std::vector<uint8_t> pcm(count * 2);
    for (std::size_t i = 0; i < count; ++i) {
        if (!std::isfinite(samples[i]) || std::fabs(samples[i]) > 1) return nil;
        const auto value = static_cast<uint16_t>(static_cast<int16_t>(samples[i] * 32767.0f));
        pcm[2 * i] = static_cast<uint8_t>(value);
        pcm[2 * i + 1] = static_cast<uint8_t>(value >> 8);
    }
    size_t length = 0;
    msime_client_doubao_audio_frame(sequence, pcm.data(), pcm.size(), last, nullptr, 0, &length);
    if (!length) return nil;
    NSMutableData *frame = [NSMutableData dataWithLength:length];
    if (!msime_client_doubao_audio_frame(sequence, pcm.data(), pcm.size(), last,
            static_cast<uint8_t *>(frame.mutableBytes), frame.length, &length) || length != frame.length)
        return nil;
    return frame;
}
// The text of one `result`: an object with `text` (bigmodel_async), or a list of such segments joined in order (bigmodel_nostream). A body without `result` has no text; `text` that is present but not a string makes the whole message invalid.
BOOL Transcript(id body, NSString **text) {
    *text = @"";
    if (![body isKindOfClass:NSDictionary.class] || !body[@"result"]) return YES;
    id result = body[@"result"];
    NSArray *segments = [result isKindOfClass:NSDictionary.class] ? @[result] : result;
    if (![segments isKindOfClass:NSArray.class]) return NO;
    NSMutableString *joined = [NSMutableString string];
    for (id segment in segments) {
        if (![segment isKindOfClass:NSDictionary.class] || !segment[@"text"]) continue;
        if (![segment[@"text"] isKindOfClass:NSString.class]) return NO;
        [joined appendString:segment[@"text"]];
    }
    *text = joined;
    return YES;
}
struct DoubaoResponse {
    BOOL last = NO;
    int32_t code = 0;
    NSString *text = @"";
};
static BOOL MSIMEStrictBoolean(id value) {
    if (![value isKindOfClass:NSNumber.class] ||
        CFGetTypeID((__bridge CFTypeRef)value) != CFBooleanGetTypeID()) return NO;
    return CFBooleanGetValue((CFBooleanRef)(__bridge CFTypeRef)value);
}
// One complete WebSocket binary message. NO when it is not a valid Doubao response; an error frame's code is reported and its body never becomes text.
BOOL ParseResponse(NSData *message, DoubaoResponse *response) {
    if (!message.length || message.length > kDoubaoResponseLimit) return NO;
    auto raw = msime::host_api::own_string(
        msime_client_doubao_decode_frame(static_cast<const uint8_t *>(message.bytes), message.length));
    if (!raw) return NO;
    id envelope = [NSJSONSerialization JSONObjectWithData:[NSData dataWithBytes:raw.get() length:std::strlen(raw.get())]
                                                  options:0 error:nil];
    if (![envelope isKindOfClass:NSDictionary.class] || !MSIMEStrictBoolean(envelope[@"ok"]) ||
        ![envelope[@"value"] isKindOfClass:NSDictionary.class])
        return NO;
    NSDictionary *value = envelope[@"value"];
    if (value[@"error_code"]) {
        if (![value[@"error_code"] isKindOfClass:NSNumber.class] || ![value[@"error_code"] intValue]) return NO;
        response->last = YES;
        response->code = [value[@"error_code"] intValue];
        return YES;
    }
    id last = value[@"last"];
    if (![last isKindOfClass:NSNumber.class] ||
        CFGetTypeID((__bridge CFTypeRef)last) != CFBooleanGetTypeID() ||
        ![value[@"payload"] isKindOfClass:NSString.class]) return NO;
    response->last = MSIMEStrictBoolean(last);
    NSData *payload = [value[@"payload"] dataUsingEncoding:NSUTF8StringEncoding];
    id body = payload ? [NSJSONSerialization JSONObjectWithData:payload options:0 error:nil] : nil;
    if (![body isKindOfClass:NSDictionary.class]) return NO;
    NSString *text = nil;
    if (!Transcript(body, &text)) return NO;
    if (!text.length && body[@"payload_msg"] && !Transcript(body[@"payload_msg"], &text)) return NO;
    response->text = text;
    return YES;
}
}
#ifdef MSIME_TENCENT_VOICE_TESTING
// 测试目标用回环夹具替换已校验的官方签名地址；生产编译没有这个函数和变量。
void MSIMESetTencentVoiceTestEndpoint(NSURL *url) { MSIMETencentVoiceTestEndpoint = [url copy]; }
void MSIMESetTencentVoiceTestEndSendDelay(NSTimeInterval seconds) { MSIMETencentVoiceTestEndSendDelay = seconds; }
#endif
// Never follow a redirect with custom authentication headers. This separate
// delegate does not retain the request owner, so dropping it cancels the socket.
@interface MSIMEDoubaoSocketPolicy : NSObject <NSURLSessionTaskDelegate>
@end
@implementation MSIMEDoubaoSocketPolicy
- (void)URLSession:(NSURLSession *)session task:(NSURLSessionTask *)task
    willPerformHTTPRedirection:(NSHTTPURLResponse *)response newRequest:(NSURLRequest *)request
    completionHandler:(void (^)(NSURLRequest *))completionHandler {
    (void)session; (void)task; (void)response; (void)request;
    completionHandler(nil);
}
@end

@implementation MSIMEDoubaoVoiceRequest {
    NSURLRequest *_request;
    NSData *_initialPacket;
    NSURLSessionWebSocketMessage *_initialMessage;
    NSURLSession *_session;
    NSURLSessionWebSocketTask *_socket;
    NSMutableArray<NSURLSessionWebSocketMessage *> *_outbox;
    std::vector<float> _pending;
    NSUInteger _queuedBytes;
    int32_t _sequence;
    BOOL _started, _finishing, _done, _cancelled, _sending, _finalDispatched, _legacyAuth, _opened;
    BOOL _tencent, _handshakeReceived, _tencentEndSent, _tencentEndSending, _tencentFinalPending;
    BOOL _tencentPacingStarted, _tencentPumpScheduled, _recordingLimitReached;
    NSUInteger _tencentSamples;
    std::chrono::steady_clock::time_point _tencentNextSend;
    NSURLSessionWebSocketMessage *_tencentEndMessage;
    NSString *_tencentPendingFinalText;
    msime::voice::TencentASRProtocol _tencentProtocol;
    NSString *_lastText;
    MSIMEDoubaoResult _result;
}
- (instancetype)initWithOptions:(NSDictionary *)options error:(NSError **)error {
    self = [super init];
    if (!self) return nil;
    if (![options isKindOfClass:NSDictionary.class]) { if (error) *error = DoubaoFailure(); return nil; }
    id provider = options[@"asr_provider"];
    if ([provider isKindOfClass:NSString.class] && [[provider lowercaseString] isEqual:@"tencent"]) {
        _tencent = YES;
        // 腾讯只读自己的字段；旧 asr_endpoint、豆包 App ID/资源包和 DDC 热词都不参与，
        // 签名地址也不来自用户配置。
        NSDictionary *limits = @{@"tencent_app_id":@64, @"tencent_secret_id":@256,
                                 @"asr_token":@8192, @"asr_model":@256};
        for (NSString *key in limits) {
            id value = options[key];
            if (value && (![value isKindOfClass:NSString.class] ||
                [value length] > [limits[key] unsignedIntegerValue] ||
                [value rangeOfCharacterFromSet:NSCharacterSet.controlCharacterSet].location != NSNotFound)) {
                if (error) *error = TencentFailure(@"腾讯云语音识别配置无效，请检查 AppID、SecretID 与 SecretKey。");
                return nil;
            }
        }
        const auto trimmed = ^NSString *(NSString *value) {
            return [value stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet] ?: @"";
        };
        NSString *appID = trimmed(options[@"tencent_app_id"] ?: @"");
        NSString *secretID = trimmed(options[@"tencent_secret_id"] ?: @"");
        NSString *secretKey = trimmed(options[@"asr_token"] ?: @"");
        NSString *model = trimmed(options[@"asr_model"] ?: @"");
        if (!appID.length || !secretID.length || !secretKey.length) {
            if (error) *error = TencentFailure(@"腾讯云语音识别缺少 AppID、SecretID 或 SecretKey，请先在设置的「语音输入」里把「识别服务」选为「腾讯云 · 混元」并填写。");
            return nil;
        }
        bool flags[] = {true, true};
        NSArray *keys = @[@"doubao_enable_itn", @"doubao_enable_punc"];
        for (NSUInteger index = 0; index < keys.count; ++index) {
            id value = options[keys[index]];
            if (value && (![value isKindOfClass:NSNumber.class] ||
                CFGetTypeID((__bridge CFTypeRef)value) != CFBooleanGetTypeID())) {
                if (error) *error = TencentFailure(@"腾讯云语音识别配置无效，请检查 AppID、SecretID 与 SecretKey。");
                return nil;
            }
            if (value) flags[index] = [value boolValue];
        }
        NSString *reason = nil;
        if (!_tencentProtocol.begin(appID, secretID, secretKey, model, flags[0], flags[1], &reason)) {
            if (error) *error = TencentFailure(reason ?: @"腾讯云语音识别配置无效，请检查 AppID、SecretID 与 SecretKey。");
            return nil;
        }
        NSString *url = [[NSString alloc] initWithBytes:_tencentProtocol.url().data()
                                                  length:_tencentProtocol.url().size()
                                                encoding:NSUTF8StringEncoding];
        NSURLComponents *components = [NSURLComponents componentsWithString:url];
        if (![components.scheme.lowercaseString isEqual:@"wss"] ||
            ![components.host.lowercaseString isEqual:@"asr.cloud.tencent.com"] ||
            components.user || components.password || components.fragment ||
            ![components.path hasPrefix:@"/asr/v2/"] ||
            (components.port && components.port.integerValue != 443)) {
            if (error) *error = TencentFailure(@"腾讯云语音识别配置无效，请检查 AppID、SecretID 与 SecretKey。");
            return nil;
        }
        NSURL *requestURL = components.URL;
#ifdef MSIME_TENCENT_VOICE_TESTING
        // 官方签名地址已经校验通过；只有测试编译才允许把它换成 127.0.0.1 的 ws 回环地址。
        if (MSIMETencentVoiceTestEndpoint) {
            NSURLComponents *loopback = [NSURLComponents componentsWithURL:MSIMETencentVoiceTestEndpoint
                                                    resolvingAgainstBaseURL:NO];
            if (![loopback.scheme.lowercaseString isEqual:@"ws"] || !loopback.port ||
                ![@[@"127.0.0.1", @"localhost", @"::1"] containsObject:loopback.host.lowercaseString] ||
                loopback.user || loopback.password || loopback.fragment) {
                if (error) *error = TencentFailure(@"腾讯云语音识别配置无效，请检查 AppID、SecretID 与 SecretKey。");
                return nil;
            }
            requestURL = loopback.URL;
        }
#endif
        NSMutableURLRequest *request = [NSMutableURLRequest requestWithURL:requestURL];
        request.timeoutInterval = 30;
        request.cachePolicy = NSURLRequestReloadIgnoringLocalCacheData;
        _request = [request copy];
        _outbox = [NSMutableArray array];
        return self;
    }
    NSMutableDictionary *snapshot = [NSMutableDictionary dictionary];
    for (NSString *key in @[@"asr_endpoint", @"asr_token", @"asr_app_key", @"asr_resource_id",
        @"doubao_auth_mode", @"doubao_boosting_table_id"]) {
        id value = options[key];
        if (value && (![value isKindOfClass:NSString.class] || [value length] > 8192 ||
            ![value UTF8String])) {
            if (error) *error = DoubaoFailure(); return nil;
        }
        if (([key isEqual:@"asr_endpoint"] || [key isEqual:@"doubao_boosting_table_id"]) && value &&
            [value rangeOfCharacterFromSet:NSCharacterSet.controlCharacterSet].location != NSNotFound) {
            if (error) *error = DoubaoFailure(); return nil;
        }
        if (value) snapshot[key] = [value copy];
    }
    NSString *endpoint = [snapshot[@"asr_endpoint"] length] ? snapshot[@"asr_endpoint"] : @"wss://openspeech.bytedance.com/api/v3/sauc/bigmodel_async";
    NSURLComponents *url = [NSURLComponents componentsWithString:endpoint];
    BOOL local = [@[@"127.0.0.1", @"localhost", @"::1"] containsObject:url.host.lowercaseString];
    if (!url.URL || !url.host.length || url.user || url.password || url.fragment ||
        (![url.scheme.lowercaseString isEqual:@"wss"] && !(local && [url.scheme.lowercaseString isEqual:@"ws"]))) {
        if (error) *error = DoubaoFailure(); return nil;
    }
    NSMutableURLRequest *request = [NSMutableURLRequest requestWithURL:url.URL];
    request.timeoutInterval = 10;
    request.cachePolicy = NSURLRequestReloadIgnoringLocalCacheData;
    // 所有宿主上的探测鉴权和录音鉴权都由同一套 client-providers 策略负责。这个适配层只把敏感的 ABI 结果转换成 `NSURLRequest`。
    // 资源 ID 为空时用的默认值与 client-providers（voice/provider.rs）、设置页和 Windows 一致：volc.seedasr.sauc.duration。以前这里回退到 volc.bigasr.sauc.duration，设置页的「测试」用前者通过、实际录音却用后者，只开通了前者的 Key 会测试通过而录音失败。
    NSData *authInput = [NSJSONSerialization dataWithJSONObject:@{
        @"auth_mode":snapshot[@"doubao_auth_mode"] ?: @"", @"app_id":snapshot[@"asr_app_key"] ?: @"",
        @"token":snapshot[@"asr_token"] ?: @"", @"resource_id":[snapshot[@"asr_resource_id"] length]
            ? snapshot[@"asr_resource_id"] : @"volc.seedasr.sauc.duration"} options:0 error:nil];
    auto authRaw = msime::host_api::own_string(
        msime_client_doubao_auth_headers(static_cast<const uint8_t *>(authInput.bytes), authInput.length));
    id auth = authRaw ? [NSJSONSerialization JSONObjectWithData:[NSData dataWithBytes:authRaw.get()
        length:std::strlen(authRaw.get())] options:0 error:nil] : nil;
    if (![auth isKindOfClass:NSDictionary.class] || ![auth[@"ok"] isEqual:@YES] ||
        ![auth[@"value"] isKindOfClass:NSDictionary.class] ||
        ![auth[@"value"][@"headers"] isKindOfClass:NSArray.class] || ![auth[@"value"][@"headers"] count]) {
        if (error) *error = DoubaoFailure(); return nil;
    }
    for (id header in auth[@"value"][@"headers"]) {
        if (![header isKindOfClass:NSArray.class] || [header count] != 2 ||
            ![header[0] isKindOfClass:NSString.class] || ![header[1] isKindOfClass:NSString.class]) {
            if (error) *error = DoubaoFailure(); return nil;
        }
        [request setValue:header[1] forHTTPHeaderField:header[0]];
        // Which console the credentials belong to decides which of them a failure message asks the user to check; the shared policy has already resolved it, so read it back from the headers rather than inferring it again.
        if ([header[0] caseInsensitiveCompare:@"x-api-app-key"] == NSOrderedSame) _legacyAuth = YES;
    }
    bool flags[] = {true, true, false};
    NSArray *keys = @[@"doubao_enable_itn", @"doubao_enable_punc", @"doubao_enable_ddc"];
    for (NSUInteger i = 0; i < keys.count; ++i) {
        id value = options[keys[i]];
        if (value && (![value isKindOfClass:NSNumber.class] || CFGetTypeID((__bridge CFTypeRef)value) != CFBooleanGetTypeID())) {
            if (error) *error = DoubaoFailure(); return nil;
        }
        if (value) flags[i] = [value boolValue];
    }
    _initialPacket = StartFrame(flags[0], flags[1], flags[2], snapshot[@"doubao_boosting_table_id"]);
    if (!_initialPacket) { if (error) *error = DoubaoFailure(); return nil; }
    _request = [request copy];
    _outbox = [NSMutableArray array];
    _sequence = 2;
    return self;
}
- (void)deliver:(NSString *)text final:(BOOL)final error:(NSError *)error {
    MSIMEDoubaoResult result = _result;
    if (final) {
        _done = YES;
        _result = nil;
        [_outbox removeAllObjects]; _pending.clear(); _queuedBytes = 0;
        _tencentEndMessage = nil; _request = nil;
        _tencentEndSending = NO; _tencentFinalPending = NO; _tencentPendingFinalText = nil;
        [_socket cancelWithCloseCode:NSURLSessionWebSocketCloseCodeNormalClosure reason:nil];
        [_session invalidateAndCancel]; _socket = nil; _session = nil;
    }
    __weak MSIMEDoubaoVoiceRequest *weakSelf = self;
    dispatch_async(dispatch_get_main_queue(), ^{
        MSIMEDoubaoVoiceRequest *owner = weakSelf;
        if (!owner) return;
        @synchronized(owner) { if (owner->_cancelled) return; }
        if (result) result(text, final, error);
    });
}
- (BOOL)recordingLimitReached {
    @synchronized(self) { return _recordingLimitReached; }
}
// Whether the websocket upgrade completed: a message has arrived, or the task holds the 101 answer. A refused connection has no response and a rejected upgrade (a wrong key is answered 401) has another status, and both are the connection failure Windows reports.
- (BOOL)socketOpened {
    if (_opened) return YES;
    NSHTTPURLResponse *response = (NSHTTPURLResponse *)_socket.response;
    return [response isKindOfClass:NSHTTPURLResponse.class] && response.statusCode == 101;
}
// 建连后必须在这个时间内读到业务握手；之后才允许发送任何音频。
- (void)tencentHandshakeDeadline {
    __weak MSIMEDoubaoVoiceRequest *weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(kTencentHandshakeSeconds * NSEC_PER_SEC)),
                   dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        MSIMEDoubaoVoiceRequest *owner = weakSelf;
        if (!owner) return;
        @synchronized(owner) {
            if (owner->_done || owner->_cancelled || !owner->_tencent || owner->_handshakeReceived) return;
            [owner deliver:nil final:YES
                     error:TencentFailure(@"腾讯云语音识别连接或握手超时，请重试。")];
        }
    });
}
- (void)handleTencentMessage:(NSURLSessionWebSocketMessage *)message {
    if (message.type != NSURLSessionWebSocketMessageTypeString) {
        [self deliver:nil final:YES error:TencentFailure(@"腾讯云语音识别返回了无法解析的数据。")];
        return;
    }
    msime::voice::TencentASRMessage decoded;
    NSString *reason = nil;
    if (!_tencentProtocol.decode(message.string, &decoded, &reason)) {
        [self deliver:nil final:YES
                 error:TencentFailure(reason ?: @"腾讯云语音识别返回了无法解析的数据。")];
        return;
    }
    if (decoded.has_error_code) {
        [self deliver:nil final:YES
                 error:TencentFailure(msime::voice::MSIMETencentServiceErrorText(decoded.error_code))];
        return;
    }
    if (!_handshakeReceived) {
        // 第一帧必须是 code=0 的业务握手；结果帧、final 或坏信封都不能让音频先发出去。
        if (!decoded.handshake || decoded.last) {
            [self deliver:nil final:YES
                     error:TencentFailure(@"腾讯云语音识别没有完成握手，请检查服务设置。")];
            return;
        }
        _handshakeReceived = YES;
        [self pump];
        [self receive];
        return;
    }
    if (decoded.handshake && !decoded.last) {
        [self receive];
        return;
    }
    if (decoded.last) {
        // 只有 end 已经交给服务端后收到的 final 才算正常结束；提前结束绝不把 partial 当最终结果。
        if (!_tencentEndSent) {
            [self deliver:nil final:YES
                     error:TencentFailure(@"腾讯云语音识别在收到结束标记前提前结束。")];
            return;
        }
        NSString *text = [[NSString alloc] initWithBytes:decoded.text.data()
                                                  length:decoded.text.size()
                                                encoding:NSUTF8StringEncoding] ?: @"";
        // end 已经交给 sendMessage，但发送完成回调可能还没回来。远端可以先回 final：先记下，
        // 等这次发送确认成功后再提交；发送报错时仍走失败路径，不能把 final 当成功。
        if (_tencentEndSending) {
            _tencentFinalPending = YES;
            _tencentPendingFinalText = [text copy];
            return;
        }
        [self deliver:text final:YES error:nil];
        return;
    }
    NSString *text = [[NSString alloc] initWithBytes:decoded.text.data()
                                              length:decoded.text.size()
                                            encoding:NSUTF8StringEncoding] ?: @"";
    if (text.length && ![text isEqual:_lastText]) {
        _lastText = text;
        [self deliver:text final:NO error:nil];
    }
    [self receive];
}
- (void)receive {
    __weak MSIMEDoubaoVoiceRequest *weakSelf = self;
    [_socket receiveMessageWithCompletionHandler:^(NSURLSessionWebSocketMessage *message, NSError *error) {
        MSIMEDoubaoVoiceRequest *owner = weakSelf;
        if (!owner) return;
        @synchronized(owner) {
            if (owner->_done || owner->_cancelled) return;
            if (error) {
                if (owner->_tencent) {
                    NSString *detail = owner->_handshakeReceived
                        ? @"腾讯云语音识别连接中断，请重试。"
                        : ([owner socketOpened]
                            ? @"腾讯云语音识别握手失败，请检查服务设置。"
                            : @"无法连接腾讯云语音识别。请检查网络和凭据。");
                    [owner deliver:nil final:YES error:TencentFailure(detail)];
                    return;
                }
                [owner deliver:nil final:YES error:[owner socketOpened] ? DoubaoFailure()
                    : DoubaoFailure(MSIMEDoubaoFailureMessage(MSIMEDoubaoFailureConnect, owner->_legacyAuth, 0))];
                return;
            }
            owner->_opened = YES;
            if (owner->_tencent) {
                [owner handleTencentMessage:message];
                return;
            }
            if (message.type != NSURLSessionWebSocketMessageTypeData) {
                [owner deliver:nil final:YES error:DoubaoFailure()]; return;
            }
            DoubaoResponse response;
            if (!ParseResponse(message.data, &response)) { [owner deliver:nil final:YES error:DoubaoFailure()]; return; }
            if (response.code) {
                [owner deliver:nil final:YES error:DoubaoFailure(MSIMEDoubaoFailureMessage(MSIMEDoubaoFailureServerCode,
                    owner->_legacyAuth, response.code))];
                return;
            }
            if (response.last && !owner->_finalDispatched) {
                [owner deliver:nil final:YES error:DoubaoFailure()]; return;
            }
            NSString *text = response.text;
            BOOL changed = text.length && ![text isEqual:owner->_lastText];
            if (text.length) owner->_lastText = text;
            if (response.last) {
                [owner deliver:owner->_lastText final:YES error:owner->_lastText.length ? nil : DoubaoFailure()]; return;
            }
            if (changed) [owner deliver:text final:NO error:nil];
            [owner receive];
        }
    }];
}
- (void)pump {
    if (_sending || _done || _cancelled || !_outbox.count) return;
    if (_tencent && !_handshakeReceived) return;
    NSURLSessionWebSocketMessage *message = _outbox.firstObject;
    // 腾讯的裸 PCM 按单调时钟不早于 200 ms 一帧发出；握手前积压的音频也按实时节奏排空，
    // 不会一次冲进服务端触发限流。结束文本不参与节拍，紧跟末包 PCM。
    if (_tencent && message.type == NSURLSessionWebSocketMessageTypeData) {
        const auto now = std::chrono::steady_clock::now();
        if (!_tencentPacingStarted) {
            _tencentPacingStarted = YES;
            _tencentNextSend = now;
        }
        if (now < _tencentNextSend) {
            if (_tencentPumpScheduled) return;
            _tencentPumpScheduled = YES;
            const auto delay = std::chrono::duration_cast<std::chrono::nanoseconds>(_tencentNextSend - now).count();
            __weak MSIMEDoubaoVoiceRequest *weakSelf = self;
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)delay),
                           dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
                MSIMEDoubaoVoiceRequest *owner = weakSelf;
                if (!owner) return;
                @synchronized(owner) {
                    if (owner->_done || owner->_cancelled) return;
                    owner->_tencentPumpScheduled = NO;
                    [owner pump];
                }
            });
            return;
        }
        // 下一包锚在上一包的应发时刻，而不是本次真正开始的时刻：定时器晚到只平移一次、
        // 不逐包累积；落后超过一包时从当前时刻重排，不连续补发。
        const auto following = _tencentNextSend + std::chrono::milliseconds(200);
        _tencentNextSend = following >= now - std::chrono::milliseconds(200)
            ? following : now + std::chrono::milliseconds(200);
    }
    [_outbox removeObjectAtIndex:0];
    _sending = YES;
    if (!_tencent && _finishing && !_outbox.count) _finalDispatched = YES;
    // 结束文本一旦交给 sendMessage，就允许服务端回 final；final 先到也要等这次发送的完成
    // 回调，发送失败仍会走错误路径。
    if (_tencent && message == _tencentEndMessage) {
        _tencentEndSent = YES;
        _tencentEndSending = YES;
    }
    __weak MSIMEDoubaoVoiceRequest *weakSelf = self;
    [_socket sendMessage:message completionHandler:^(NSError *error) {
        MSIMEDoubaoVoiceRequest *owner = weakSelf;
        if (!owner) return;
#ifdef MSIME_TENCENT_VOICE_TESTING
        if (owner->_tencent && message == owner->_tencentEndMessage &&
            MSIMETencentVoiceTestEndSendDelay > 0) {
            const NSTimeInterval delay = MSIMETencentVoiceTestEndSendDelay;
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delay * NSEC_PER_SEC)),
                           dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
                MSIMEDoubaoVoiceRequest *delayed = weakSelf;
                if (delayed) [delayed finishSendOfMessage:message error:error];
            });
            return;
        }
#endif
        [owner finishSendOfMessage:message error:error];
    }];
}
- (void)finishSendOfMessage:(NSURLSessionWebSocketMessage *)message error:(NSError *)error {
    @synchronized(self) {
        if (_done || _cancelled) return;
        _sending = NO;
        _queuedBytes -= MessageLength(message);
        if (_tencent && message == _tencentEndMessage) {
            _tencentEndSending = NO;
            if (error) {
                [self deliver:nil final:YES
                        error:TencentFailure(@"腾讯云语音识别连接中断，请重试。")];
                return;
            }
            if (_tencentFinalPending) {
                NSString *text = _tencentPendingFinalText;
                _tencentFinalPending = NO;
                _tencentPendingFinalText = nil;
                [self deliver:text final:YES error:nil];
                return;
            }
        }
        if (!error) { [self pump]; return; }
        // 与 Windows 一致：任何音频发出之前的两种失败（连接没建立、开头发送没写成功）单独措辞；
        // 之后的音频发送失败交给通用提示，Windows 没有自己的说法。
        NSString *detail = nil;
        if (_tencent) {
            detail = _handshakeReceived
                ? @"腾讯云语音识别连接中断，请重试。"
                : ([self socketOpened]
                    ? @"腾讯云语音识别握手失败，请检查服务设置。"
                    : @"无法连接腾讯云语音识别。请检查网络和凭据。");
            [self deliver:nil final:YES error:TencentFailure(detail)];
            return;
        }
        if (![self socketOpened]) detail = MSIMEDoubaoFailureMessage(MSIMEDoubaoFailureConnect, _legacyAuth, 0);
        else if (message == _initialMessage) detail = MSIMEDoubaoFailureMessage(MSIMEDoubaoFailureHandshake, _legacyAuth, 0);
        [self deliver:nil final:YES error:DoubaoFailure(detail)];
    }
}

- (BOOL)startWithResult:(MSIMEDoubaoResult)result error:(NSError **)error {
    @synchronized(self) {
        if (_started || _cancelled || !result) {
            if (error) *error = _tencent ? TencentFailure() : DoubaoFailure();
            return NO;
        }
        _started = YES; _result = [result copy];
        NSURLSessionConfiguration *configuration = NSURLSessionConfiguration.ephemeralSessionConfiguration;
        configuration.HTTPCookieStorage = nil; configuration.URLCredentialStorage = nil; configuration.URLCache = nil;
        // 不设整段会话预算：旧的 100 秒是按 60 秒录音定的，而 Windows 是录多久就流多久、只限制单次
        // 网络操作，固定会话长度会在用户还在说话时切断听写。腾讯云在静音期不下发任何帧，读超时不能
        // 按 30 秒算，这里放宽到覆盖 300 秒录音；握手和收尾各有自己的期限，豆包保持 30 秒。
        configuration.timeoutIntervalForRequest = _tencent ? 600 : 30;
        _session = [NSURLSession sessionWithConfiguration:configuration delegate:[MSIMEDoubaoSocketPolicy new] delegateQueue:nil];
        _socket = [_session webSocketTaskWithRequest:_request];
        _socket.maximumMessageSize = kDoubaoResponseLimit;
        [_socket resume];
        if (_tencent) {
            // 腾讯先等业务握手，握手前不发送任何开包、音频或结束标记。
            [self tencentHandshakeDeadline];
            [self receive];
            return YES;
        }
        _initialMessage = [[NSURLSessionWebSocketMessage alloc] initWithData:_initialPacket];
        [_outbox addObject:_initialMessage]; _queuedBytes = _initialPacket.length;
        [self receive]; [self pump];
        return YES;
    }
}
- (BOOL)appendPCM:(NSData *)pcm error:(NSError **)error {
    @synchronized(self) {
        if (!_started || _done || _cancelled || _finishing) {
            if (error) *error = _tencent ? TencentFailure() : DoubaoFailure();
            return NO;
        }
        if (_tencent) {
            if (!pcm.length || pcm.length % sizeof(float)) {
                if (error) *error = TencentFailure(@"腾讯云语音识别收到的录音格式无效。");
                [self deliver:nil final:YES error:TencentFailure(@"腾讯云语音识别收到的录音格式无效。")];
                return NO;
            }
            if (_tencentSamples >= msime::voice::kTencentASRMaximumSamples) {
                _recordingLimitReached = YES;
                return YES;
            }
            const std::size_t total = pcm.length / sizeof(float);
            const std::size_t remaining = msime::voice::kTencentASRMaximumSamples - _tencentSamples;
            const std::size_t accepted = std::min(total, remaining);
            if (!accepted) {
                _recordingLimitReached = YES;
                return YES;
            }
            try {
                const auto *input = static_cast<const float *>(pcm.bytes);
                std::vector<float> samples(accepted);
                for (std::size_t index = 0; index < accepted; ++index) {
                    if (!std::isfinite(input[index]) || std::fabs(input[index]) > 1)
                        throw std::invalid_argument("pcm");
                    samples[index] = input[index];
                }
                _pending.insert(_pending.end(), samples.begin(), samples.end());
                _tencentSamples += accepted;
                if (_tencentSamples >= msime::voice::kTencentASRMaximumSamples)
                    _recordingLimitReached = YES;
                std::size_t offset = 0;
                while (_pending.size() - offset >= msime::voice::kTencentASRChunkSamples) {
                    NSData *packet = TencentPCM(_pending.data() + offset,
                        msime::voice::kTencentASRChunkSamples);
                    if (!packet) throw std::invalid_argument("pcm");
                    _queuedBytes += packet.length;
                    if (_queuedBytes > kTencentQueuedBytesLimit) throw TencentBackpressure();
                    [_outbox addObject:[[NSURLSessionWebSocketMessage alloc] initWithData:packet]];
                    offset += msime::voice::kTencentASRChunkSamples;
                }
                _pending.erase(_pending.begin(), _pending.begin() + offset);
                [self pump];
                return YES;
            } catch (const TencentBackpressure &) {
                if (error) *error = TencentFailure(@"网络发送过慢，连接中断，请重试。");
                [self deliver:nil final:YES error:TencentFailure(@"网络发送过慢，连接中断，请重试。")];
                return NO;
            } catch (const std::exception &) {
                if (error) *error = TencentFailure(@"腾讯云语音识别收到的录音格式无效。");
                [self deliver:nil final:YES error:TencentFailure(@"腾讯云语音识别收到的录音格式无效。")];
                return NO;
            }
        }
        try {
            if (!pcm.length || pcm.length % sizeof(float))
                throw std::invalid_argument("size");
            std::vector<float> samples(pcm.length / sizeof(float));
            std::memcpy(samples.data(), pcm.bytes, pcm.length);
            for (float sample : samples) if (!std::isfinite(sample) || std::fabs(sample) > 1) throw std::invalid_argument("pcm");
            _pending.insert(_pending.end(), samples.begin(), samples.end());
            std::size_t offset = 0;
            while (_pending.size() - offset >= kDoubaoChunkSamples) {
                NSData *packet = AudioFrame(_pending.data() + offset, kDoubaoChunkSamples, _sequence++, false);
                if (!packet) throw std::invalid_argument("pcm");
                _queuedBytes += packet.length;
                // 豆包保持原有分类，TencentBackpressure 只属于腾讯分支。
                if (_queuedBytes > kDoubaoQueuedBytesLimit) throw std::invalid_argument("backpressure");
                [_outbox addObject:[[NSURLSessionWebSocketMessage alloc] initWithData:packet]];
                offset += kDoubaoChunkSamples;
            }
            _pending.erase(_pending.begin(), _pending.begin() + offset);
            [self pump]; return YES;
        } catch (const std::exception &) {
            if (error) *error = DoubaoFailure(); [self deliver:nil final:YES error:DoubaoFailure()]; return NO;
        }
    }
}
- (BOOL)finishWithError:(NSError **)error {
    @synchronized(self) {
        if (!_started || _done || _cancelled || _finishing) {
            if (error) *error = _tencent ? TencentFailure() : DoubaoFailure();
            return NO;
        }
        _finishing = YES;
        if (_tencent) {
            // 先把不足 200 ms 的末包排进队列，再追加文本结束帧；没有任何音频时只发结束帧。
            if (!_pending.empty()) {
                NSData *tail = TencentPCM(_pending.data(), _pending.size());
                if (!tail) {
                    if (error) *error = TencentFailure(@"腾讯云语音识别收到的录音格式无效。");
                    [self deliver:nil final:YES error:TencentFailure(@"腾讯云语音识别收到的录音格式无效。")];
                    return NO;
                }
                _queuedBytes += tail.length;
                if (_queuedBytes > kTencentQueuedBytesLimit) {
                    NSString *message = @"网络发送过慢，连接中断，请重试。";
                    if (error) *error = TencentFailure(message);
                    [self deliver:nil final:YES error:TencentFailure(message)];
                    return NO;
                }
                [_outbox addObject:[[NSURLSessionWebSocketMessage alloc] initWithData:tail]];
                _pending.clear();
            }
            NSString *end = [[NSString alloc] initWithBytes:msime::voice::kTencentASREndMessage.data()
                                                     length:msime::voice::kTencentASREndMessage.size()
                                                   encoding:NSUTF8StringEncoding];
            _tencentEndMessage = [[NSURLSessionWebSocketMessage alloc] initWithString:end];
            [_outbox addObject:_tencentEndMessage];
            _queuedBytes += MessageLength(_tencentEndMessage);
            [self pump];
            __weak MSIMEDoubaoVoiceRequest *weakSelf = self;
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(kTencentFinalSeconds * NSEC_PER_SEC)),
                           dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
                MSIMEDoubaoVoiceRequest *owner = weakSelf;
                if (!owner) return;
                @synchronized(owner) {
                    if (!owner->_done && !owner->_cancelled)
                        [owner deliver:nil final:YES
                                 error:TencentFailure(@"腾讯云语音识别等待最终结果超时，请重试。")];
                }
            });
            return YES;
        }
        NSData *packet = AudioFrame(_pending.data(), _pending.size(), _sequence, true);
        if (!packet) {
            if (error) *error = DoubaoFailure(); [self deliver:nil final:YES error:DoubaoFailure()]; return NO;
        }
        [_outbox addObject:[[NSURLSessionWebSocketMessage alloc] initWithData:packet]];
        _queuedBytes += packet.length; _pending.clear(); [self pump];
        __weak MSIMEDoubaoVoiceRequest *weakSelf = self;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 30 * NSEC_PER_SEC), dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
            MSIMEDoubaoVoiceRequest *owner = weakSelf;
            if (!owner) return;
            @synchronized(owner) { if (!owner->_done && !owner->_cancelled) [owner deliver:nil final:YES error:DoubaoFailure()]; }
        });
        return YES;
    }
}
- (void)cancel {
    @synchronized(self) {
        _cancelled = YES; _done = YES; _result = nil;
        [_socket cancelWithCloseCode:NSURLSessionWebSocketCloseCodeGoingAway reason:nil];
        [_session invalidateAndCancel]; _socket = nil; _session = nil;
        [_outbox removeAllObjects]; _pending.clear(); _queuedBytes = 0;
        _tencentEndMessage = nil; _request = nil;
        _tencentEndSending = NO; _tencentFinalPending = NO; _tencentPendingFinalText = nil;
    }
}
- (void)dealloc { [self cancel]; }
@end
