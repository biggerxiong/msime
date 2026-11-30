#pragma once
#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN
// Single-use native transport. Hosts supply converted mono 16 kHz float PCM,
// own microphone/focus state, and validate their session before applying text.
// All lifecycle methods are serialized internally; callbacks run on main.
// 豆包和腾讯云混元共用同一条流式生命周期；腾讯分支在 options 里显式带
// `asr_provider=tencent` 时启用，只发裸 PCM 和文本结束帧。
typedef void (^MSIMEDoubaoResult)(NSString * _Nullable text, BOOL final, NSError * _Nullable error);
// The streaming shape the controller drives: partial text while the user speaks, one final after finish. Doubao's websocket and the on-device helper (LocalVoiceRequest.h) both provide it, so both share one controller path with its inline preedit, overlay transcript and polish.
@protocol MSIMEStreamingVoiceRequest <NSObject>
- (BOOL)startWithResult:(MSIMEDoubaoResult)result error:(NSError **)error;
- (BOOL)appendPCM:(NSData *)pcm error:(NSError **)error;
- (BOOL)finishWithError:(NSError **)error;
- (void)cancel;
@optional
// 腾讯流式达到 300 秒上限后置位。控制器在录音线程之外结束采集并排空末包；其他流式实现
// 不提供这个只读信号，原有录音上限不变。
@property(nonatomic, readonly) BOOL recordingLimitReached;
@end
@interface MSIMEDoubaoVoiceRequest : NSObject <MSIMEStreamingVoiceRequest>
- (nullable instancetype)initWithOptions:(NSDictionary *)options error:(NSError **)error;
@end
#ifdef MSIME_TENCENT_VOICE_TESTING
// 仅测试编译：把已由共享层签名并通过官方主机校验的腾讯地址换成回环夹具。生产目标不编译这个
// 入口，签名地址仍只能是官方 wss://，设置里也没有可编辑的测试地址。
FOUNDATION_EXPORT void MSIMESetTencentVoiceTestEndpoint(NSURL * _Nullable url);
// 仅测试编译：延迟 end 的发送完成回调，用来复现远端 final 先到、发送确认后到的竞态。
FOUNDATION_EXPORT void MSIMESetTencentVoiceTestEndSendDelay(NSTimeInterval seconds);
#endif
NS_ASSUME_NONNULL_END
