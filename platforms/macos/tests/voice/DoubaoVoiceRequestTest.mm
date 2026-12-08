#import "../../src/voice/DoubaoVoiceRequest.h"
#import "../../src/voice/TencentVoiceProtocol.h"
#include <cassert>
#include <limits>
#include <string>
#include <vector>

static void Until(BOOL (^done)(void), NSTimeInterval timeout = 5) {
    NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:timeout];
    while (!done() && deadline.timeIntervalSinceNow > 0)
        [NSRunLoop.currentRunLoop runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.01]];
    assert(done());
}
static NSData *PCM(NSUInteger count) {
    std::vector<float> samples(count, 0.25f);
    return [NSData dataWithBytes:samples.data() length:samples.size() * sizeof(float)];
}
int main(int argc, const char *argv[]) {
    @autoreleasepool {
        assert(argc == 2);
        NSString *base = @(argv[1]);
        const unichar surrogate = 0xd800;
        NSString *invalidUTF8 = [NSString stringWithCharacters:&surrogate length:1];
        NSDictionary *(^options)(NSString *) = ^(NSString *path) {
            return @{@"asr_endpoint":[base stringByAppendingString:path], @"asr_token":@"fixture-token",
                @"doubao_auth_mode":@"api_key", @"asr_app_key":@"stale-fixture-app",
                @"doubao_enable_itn":@NO, @"doubao_enable_punc":@NO, @"doubao_enable_ddc":@YES,
                @"doubao_boosting_table_id":@"fixture-table"};
        };
        // 腾讯分支：共享签名只生成官方地址，不依赖旧 asr_endpoint 或豆包字段。
        {
            msime::voice::TencentASRProtocol protocol;
            NSString *reason = nil;
            assert(protocol.begin(@"1259220000", @"AKIDsyntheticSecretId", @"syntheticSecretKey",
                                  @"", YES, YES, &reason));
            assert(protocol.url().rfind("wss://asr.cloud.tencent.com/asr/v2/1259220000?", 0) == 0);
            assert(protocol.url().find("signature=") != std::string::npos);
            assert(protocol.url().find("syntheticSecretKey") == std::string::npos);
            assert(!protocol.begin(@"", @"AKIDsyntheticSecretId", @"syntheticSecretKey",
                                   @"", YES, YES, &reason) && reason.length);
            msime::voice::TencentASRMessage decoded;
            reason = nil;
            assert(!protocol.decode(@"{invalid", &decoded, &reason) && reason.length);
        }
        // 握手、按句拼接、稳态覆盖、错误码与坏消息的离线契约。
        {
            msime::voice::TencentASRProtocol protocol;
            NSString *reason = nil;
            msime::voice::TencentASRMessage decoded;
            assert(protocol.decode(@"{ \"code\": 0, \"message\": \"success\" }", &decoded, &reason));
            assert(decoded.handshake && !decoded.last && !decoded.has_error_code && decoded.text.empty());
            assert(protocol.decode(@"{ \"code\": 0, \"result\": { \"index\": 0, \"slice_type\": 1, \"voice_text_str\": \"synthetic partial\" } }",
                                   &decoded, &reason));
            assert(!decoded.handshake && !decoded.last && decoded.text == "synthetic partial");
            assert(decoded.segments.size() == 1 && !decoded.segments[0].stable);
            assert(protocol.decode(@"{ \"code\": 0, \"result\": { \"index\": 0, \"slice_type\": 2, \"voice_text_str\": \"synthetic final\" } }",
                                   &decoded, &reason));
            assert(decoded.text == "synthetic final" && decoded.segments.size() == 1 &&
                   decoded.segments[0].stable);
            // 稳态句不再被迟到的中间结果覆盖。
            assert(protocol.decode(@"{ \"code\": 0, \"result\": { \"index\": 0, \"slice_type\": 1, \"voice_text_str\": \"synthetic late\" } }",
                                   &decoded, &reason));
            assert(decoded.text == "synthetic final" && decoded.segments.size() == 1);
            assert(protocol.decode(@"{ \"code\": 0, \"final\": 1, \"result\": { \"index\": 1, \"slice_type\": 2, \"voice_text_str\": \" tail\" } }",
                                   &decoded, &reason));
            assert(decoded.last && decoded.text == "synthetic final tail" && decoded.segments.size() == 2);
            assert(protocol.decode(@"{ \"code\": 4002, \"message\": \"synthetic diagnostic\" }",
                                   &decoded, &reason));
            assert(decoded.has_error_code && decoded.error_code == 4002 && decoded.text.empty() &&
                   decoded.segments.empty());
            NSString *serviceError = msime::voice::MSIMETencentServiceErrorText(4002);
            assert([serviceError containsString:@"4002"] &&
                   [serviceError rangeOfString:@"synthetic"].location == NSNotFound);
            reason = nil;
            assert(!protocol.decode(@"{ \"code\": 0, \"result\": { \"index\": 0, \"slice_type\": 3, \"voice_text_str\": \"x\" } }",
                                    &decoded, &reason) && reason.length);
        }
        {
            NSDictionary *tencentOptions = @{
                @"asr_provider" : @"tencent",
                @"tencent_app_id" : @"1259220000",
                @"tencent_secret_id" : @"AKIDsyntheticSecretId",
                @"asr_token" : @"syntheticSecretKey",
                @"asr_model" : @"",
                // 旧服务的地址和豆包热词不参与腾讯请求。
                @"asr_endpoint" : @"wss://fixture.invalid/stale",
                @"asr_app_key" : @42,
                @"doubao_enable_ddc" : @YES,
                @"doubao_boosting_table_id" : @"stale-table",
                @"doubao_enable_itn" : @NO,
                @"doubao_enable_punc" : @NO,
            };
            MSIMEDoubaoVoiceRequest *tencent = [[MSIMEDoubaoVoiceRequest alloc] initWithOptions:tencentOptions error:nil];
            assert(tencent && !tencent.recordingLimitReached);
            [tencent cancel];
            NSMutableDictionary *uppercase = [tencentOptions mutableCopy];
            uppercase[@"asr_provider"] = @"Tencent";
            MSIMEDoubaoVoiceRequest *caseInsensitive = [[MSIMEDoubaoVoiceRequest alloc] initWithOptions:uppercase error:nil];
            assert(caseInsensitive);
            [caseInsensitive cancel];
            for (NSDictionary *replacement in @[
                @{@"tencent_app_id" : @""},
                @{@"tencent_app_id" : @"12ab"},
                @{@"tencent_app_id" : @42},
                @{@"tencent_secret_id" : @""},
                @{@"tencent_secret_id" : @"bad id"},
                @{@"asr_token" : @""},
                @{@"asr_token" : @"密钥"},
                @{@"asr_token" : @"controlled\n"},
                @{@"doubao_enable_itn" : @1},
            ]) {
                NSMutableDictionary *invalid = [tencentOptions mutableCopy];
                for (NSString *key in replacement) invalid[key] = replacement[key];
                NSError *error = nil;
                assert(![[MSIMEDoubaoVoiceRequest alloc] initWithOptions:invalid error:&error] && error);
            }
        }
#ifdef MSIME_TENCENT_VOICE_TESTING
        // 腾讯走真实 URLSession 的本机回环：先等业务握手，再发 6400 字节裸 PCM、38 字节偶数
        // 末包和文本 end，最后才接受 final。这里只替换已经通过官方主机校验的签名地址。
        NSDictionary *(^tencentOptions)(void) = ^NSDictionary *{
            return @{@"asr_provider" : @"tencent", @"tencent_app_id" : @"1259220000",
                @"tencent_secret_id" : @"AKIDsyntheticSecretId",
                @"asr_token" : @"syntheticSecretKey", @"asr_model" : @"",
                @"doubao_enable_itn" : @NO, @"doubao_enable_punc" : @NO};
        };
        {
            MSIMESetTencentVoiceTestEndpoint(
                [NSURL URLWithString:[base stringByAppendingString:@"/tencent"]]);
            // final 会在 end 的发送完成回调之前到达；延迟这个回调，钉住“先等发送确认再提交”。
            MSIMESetTencentVoiceTestEndSendDelay(0.5);
            MSIMEDoubaoVoiceRequest *stream =
                [[MSIMEDoubaoVoiceRequest alloc] initWithOptions:tencentOptions() error:nil];
            assert(stream);
            __block NSMutableArray<NSString *> *partials = [NSMutableArray array];
            __block NSString *finalText = nil;
            __block NSError *finalError = nil;
            __block BOOL finished = NO;
            assert([stream startWithResult:^(NSString *text, BOOL final, NSError *error) {
                assert(NSThread.isMainThread);
                if (final) {
                    finished = YES;
                    finalText = text;
                    finalError = error;
                } else {
                    assert(!error && text.length);
                    [partials addObject:text];
                }
            } error:nil]);
            assert([stream appendPCM:PCM(3200) error:nil]); // 发到线上是 6400 字节裸 PCM。
            assert([stream appendPCM:PCM(19) error:nil]);   // 38 字节偶数末包。
            assert([stream finishWithError:nil]);
            [NSRunLoop.currentRunLoop runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.2]];
            assert(!finished && "final 不能在 end 的发送确认前提交");
            Until(^BOOL { return finished; });
            assert([finalText isEqual:@"synthetic final"] && !finalError);
            assert([partials isEqual:@[@"synthetic partial"]]);
            MSIMESetTencentVoiceTestEndSendDelay(0);
        }
        // 握手前提前 final、把结果帧当握手、end 后不回 final、end 后立刻断开都必须失败，
        // 不能把此前的 partial 当最终文字提交。
        for (NSString *path in @[ @"/tencent-premature-final", @"/tencent-premature-handshake",
                                  @"/tencent-timeout", @"/tencent-end-close" ]) {
            MSIMESetTencentVoiceTestEndpoint(
                [NSURL URLWithString:[base stringByAppendingString:path]]);
            MSIMEDoubaoVoiceRequest *request =
                [[MSIMEDoubaoVoiceRequest alloc] initWithOptions:tencentOptions() error:nil];
            assert(request);
            __block BOOL failed = NO;
            __block NSString *failedText = nil;
            assert([request startWithResult:^(NSString *text, BOOL final, NSError *error) {
                if (!final) {
                    assert(!error && text.length);
                    return;
                }
                assert(error && !text);
                failed = YES;
                failedText = text;
            } error:nil]);
            if (![path isEqual:@"/tencent-premature-handshake"]) {
                assert([request appendPCM:PCM(3200) error:nil]);
                assert([request appendPCM:PCM(19) error:nil]);
                assert([request finishWithError:nil]);
            }
            Until(^BOOL { return failed; });
            assert(failedText == nil);
        }
        // 取消后不再交付 final 或 partial。
        MSIMESetTencentVoiceTestEndpoint(
            [NSURL URLWithString:[base stringByAppendingString:@"/tencent-cancel"]]);
        MSIMEDoubaoVoiceRequest *cancelledTencent =
            [[MSIMEDoubaoVoiceRequest alloc] initWithOptions:tencentOptions() error:nil];
        assert(cancelledTencent);
        __block BOOL tencentPartial = NO;
        __block NSUInteger tencentCalls = 0;
        assert([cancelledTencent startWithResult:^(NSString *text, BOOL final, NSError *error) {
            assert(!final && !error && text.length);
            tencentPartial = YES;
            ++tencentCalls;
        } error:nil]);
        assert([cancelledTencent appendPCM:PCM(3200) error:nil]);
        Until(^BOOL { return tencentPartial; });
        [cancelledTencent cancel];
        [cancelledTencent cancel];
        [NSRunLoop.currentRunLoop runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.2]];
        assert(tencentCalls == 1);
        MSIMESetTencentVoiceTestEndpoint(nil);
#endif
        for (NSDictionary *invalid in @[
            @{@"asr_endpoint":@"ws://example.invalid/asr", @"asr_token":@"fixture-token"},
            @{@"asr_endpoint":@"https://example.invalid/asr", @"asr_token":@"fixture-token"},
            @{@"asr_endpoint":@"wss://user@example.invalid/asr", @"asr_token":@"fixture-token"},
            @{@"asr_endpoint":@"wss://example.invalid/asr#fragment", @"asr_token":@"fixture-token"},
            @{@"asr_token":@"fixture\r\nheader"}, @{@"asr_token":@""}, @{@"asr_token":@42},
            @{@"asr_token":@"fixture-token", @"doubao_auth_mode":@"other"},
            @{@"asr_token":@"fixture-token", @"doubao_auth_mode":@"legacy"},
            @{@"asr_token":@"<stored>"}, @{@"asr_token":@"***"}, @{@"asr_token":@"   "},
            @{@"asr_token":@"fixture-token", @"asr_resource_id":@"<stored>"},
            @{@"asr_token":@"fixture-token", @"asr_resource_id":@"***"},
            @{@"asr_token":@"fixture-token", @"doubao_auth_mode":@"legacy", @"asr_app_key":@"<stored>"},
            @{@"asr_token":@"fixture-token", @"doubao_auth_mode":@"legacy", @"asr_app_key":@"***"},
            @{@"asr_token":@"fixture-token", @"doubao_boosting_table_id":invalidUTF8},
            @{@"asr_token":@"fixture-token", @"doubao_enable_itn":@1}
        ]) {
            NSError *error = nil;
            assert(![[MSIMEDoubaoVoiceRequest alloc] initWithOptions:invalid error:&error] && error);
        }
        // An unset mode is the API key route even with an App ID stored.
        for (NSString *path in @[@"/api", @"/legacy", @"/unset", @"/masked-app", @"/trimmed", @"/trimmed-legacy"]) {
            NSMutableDictionary *snapshot = [options(path) mutableCopy];
            if ([path isEqual:@"/legacy"]) snapshot[@"doubao_auth_mode"] = @"legacy";
            if ([path isEqual:@"/unset"]) [snapshot removeObjectForKey:@"doubao_auth_mode"];
            if ([path isEqual:@"/masked-app"]) snapshot[@"asr_app_key"] = @"<stored>";
            if ([path hasPrefix:@"/trimmed"]) {
                snapshot[@"doubao_auth_mode"] = [path isEqual:@"/trimmed-legacy"] ? @" legacy " : @" api_key ";
                snapshot[@"asr_token"] = @" fixture-token ";
                snapshot[@"asr_app_key"] = @" stale-fixture-app ";
                snapshot[@"asr_resource_id"] = @" volc.bigasr.sauc.duration ";
            }
            MSIMEDoubaoVoiceRequest *request = [[MSIMEDoubaoVoiceRequest alloc] initWithOptions:snapshot error:nil];
            assert(request);
            snapshot[@"asr_token"] = @"changed-after-snapshot";
            __block BOOL partial = NO, final = NO;
            __block NSUInteger calls = 0;
            assert([request startWithResult:^(NSString *text, BOOL last, NSError *error) {
                assert(NSThread.isMainThread && !error);
                ++calls;
                assert([text isEqual:last ? @"synthetic final" : @"synthetic partial"]);
                if (last) final = YES; else partial = YES;
            } error:nil]);
            assert(![request startWithResult:^(NSString *, BOOL, NSError *) {} error:nil]);
            assert([request appendPCM:PCM(3219) error:nil]);
            Until(^BOOL { return partial; });
            assert(!final && calls == 1); // A real response arrives before recording finishes.
            assert([request finishWithError:nil]);
            assert(![request finishWithError:nil] && ![request appendPCM:PCM(1) error:nil]);
            Until(^BOOL { return final; });
            assert(calls == 2);
        }
        // The failures MSIME-Windows names carry its sentence, with the credential hint for the console in use; the rest keep only the generic description. None carries the token.
        NSMutableDictionary *refusedLegacy = [options(@"/refused") mutableCopy];
        refusedLegacy[@"asr_endpoint"] = @"ws://127.0.0.1:1/refused";
        refusedLegacy[@"doubao_auth_mode"] = @"legacy";
        NSArray *failures = @[
            @[options(@"/malformed"), NSNull.null], @[options(@"/oversized"), NSNull.null],
            @[options(@"/server-error"), @"豆包语音识别失败（code 45000001）。请检查 Access Token。"],
            @[options(@"/redirect"), @"无法连接豆包语音识别。请检查 API Key 和接口地址。"],
            @[refusedLegacy, @"无法连接豆包语音识别。请检查 App ID、Access Token 和接口地址。"]];
        for (NSArray *failure in failures) {
            MSIMEDoubaoVoiceRequest *request = [[MSIMEDoubaoVoiceRequest alloc] initWithOptions:failure[0] error:nil];
            id expected = failure[1];
            __block BOOL failed = NO;
            assert([request startWithResult:^(NSString *text, BOOL final, NSError *error) {
                assert(NSThread.isMainThread && final && error && !text);
                assert([error.domain isEqual:@"app.msime.client.voice.doubao"]);
                if (expected == NSNull.null) assert(error.userInfo.count == 1);
                else assert(error.userInfo.count == 2 && [error.userInfo[NSLocalizedFailureReasonErrorKey] isEqual:expected]);
                assert(![error.userInfo.description containsString:@"fixture-token"]);
                failed = YES;
            } error:nil]);
            Until(^BOOL { return failed; });
        }
        // Streaming has no length cap: 61 s of audio, one second past the old limit, is all sent and recognised.
        MSIMEDoubaoVoiceRequest *longStream = [[MSIMEDoubaoVoiceRequest alloc] initWithOptions:options(@"/long") error:nil];
        __block NSString *longFinal = nil;
        assert([longStream startWithResult:^(NSString *text, BOOL final, NSError *error) {
            assert(!error); if (final) longFinal = text;
        } error:nil]);
        for (NSUInteger chunk = 0; chunk < 61 * 5; ++chunk) assert([longStream appendPCM:PCM(3200) error:nil]);
        assert([longStream finishWithError:nil]);
        Until(^BOOL { return longFinal != nil; }, 10);
        assert([longFinal isEqual:@"synthetic long 976000"]);
        MSIMEDoubaoVoiceRequest *cancelled = [[MSIMEDoubaoVoiceRequest alloc] initWithOptions:options(@"/cancel") error:nil];
        __block BOOL heard = NO;
        __block NSUInteger calls = 0;
        assert([cancelled startWithResult:^(NSString *, BOOL final, NSError *error) {
            assert(!final && !error); heard = YES; ++calls;
        } error:nil]);
        assert([cancelled appendPCM:PCM(3200) error:nil]);
        Until(^BOOL { return heard; });
        [cancelled cancel]; [cancelled cancel];
        assert(![cancelled finishWithError:nil] && ![cancelled appendPCM:PCM(1) error:nil]);
        [NSRunLoop.currentRunLoop runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.2]];
        assert(calls == 1);
        __weak MSIMEDoubaoVoiceRequest *released;
        __block BOOL dropPartial = NO;
        @autoreleasepool {
            MSIMEDoubaoVoiceRequest *drop = [[MSIMEDoubaoVoiceRequest alloc] initWithOptions:options(@"/drop") error:nil];
            released = drop;
            assert([drop startWithResult:^(NSString *, BOOL final, NSError *error) {
                assert(!final && !error); dropPartial = YES;
            } error:nil]);
            assert([drop appendPCM:PCM(3200) error:nil]);
            Until(^BOOL { return dropPartial; });
            drop = nil;
        }
        Until(^BOOL { return released == nil; });
        MSIMEDoubaoVoiceRequest *invalidPCM = [[MSIMEDoubaoVoiceRequest alloc] initWithOptions:options(@"/invalid-pcm") error:nil];
        __block BOOL rejected = NO;
        assert([invalidPCM startWithResult:^(NSString *text, BOOL final, NSError *error) {
            assert(!text && final && error); rejected = YES;
        } error:nil]);
        float nan = std::numeric_limits<float>::quiet_NaN();
        assert(![invalidPCM appendPCM:[NSData dataWithBytes:&nan length:sizeof(nan)] error:nil]);
        Until(^BOOL { return rejected; });
        MSIMEDoubaoVoiceRequest *silent = [[MSIMEDoubaoVoiceRequest alloc] initWithOptions:options(@"/silent") error:nil];
        __block BOOL timedOut = NO;
        assert([silent startWithResult:^(NSString *text, BOOL final, NSError *error) {
            assert(!text && final && error); timedOut = YES;
        } error:nil]);
        assert([silent finishWithError:nil]);
        Until(^BOOL { return timedOut; }, 35);
    }
}
