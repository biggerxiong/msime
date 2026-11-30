#import "../../src/core/SharedVoicePreferences.h"
#import "../../src/voice/VoiceProviderOptions.h"
#include <cassert>
#import "../settings/TestPreferenceSuite.h"

int main() {
    @autoreleasepool {
        NSString *suite = [@"app.msime.test.provider." stringByAppendingString:NSUUID.UUID.UUIDString];
        NSUserDefaults *defaults = [[NSUserDefaults alloc] initWithSuiteName:suite];
        // Every provider offered as an HTTPS multipart preset must use the batch request path.
        // Falling through starts macOS Speech and silently ignores the selected endpoint and token.
        for (NSString *provider in @[@"openai", @"groq", @"siliconflow", @"everyapi", @"mistral", @"bailian"])
            assert(MSIMEVoiceUsesNativeHTTPProvider(provider, NO));
        for (NSString *provider in @[@"doubao", @"system", @"unknown", @"", @"local", @"cloud", @"tencent"])
            assert(!MSIMEVoiceUsesNativeHTTPProvider(provider, NO));
        assert(!MSIMEVoiceUsesNativeHTTPProvider(@"everyapi", YES));
        // 腾讯云只走自己的原生流式通道；外部 socket 存在时路由仍归 socket。
        assert(MSIMEVoiceUsesTencentStreaming(@"tencent", NO));
        assert(MSIMEVoiceUsesTencentStreaming(@"Tencent", NO));
        assert(!MSIMEVoiceUsesTencentStreaming(@"tencent", YES));
        for (NSString *provider in @[@"doubao", @"local", @"openai", @""])
            assert(!MSIMEVoiceUsesTencentStreaming(provider, NO));
        // An installed model directory streams through the helper; any other local path, another provider or an external socket does not.
        assert(MSIMEVoiceUsesLocalModelHelper(@"local", NO, YES) && MSIMEVoiceUsesLocalModelHelper(@"Local", NO, YES));
        assert(!MSIMEVoiceUsesLocalModelHelper(@"local", NO, NO) && !MSIMEVoiceUsesLocalModelHelper(@"local", YES, YES));
        for (NSString *provider in @[@"doubao", @"system", @"openai", @"tencent", @""])
            assert(!MSIMEVoiceUsesLocalModelHelper(provider, NO, YES));
        // `local` naming no installed model directory (a Whisper .bin from before the model catalog, say) refuses to record instead of reaching a network or system recognizer; a model directory or an external socket does not.
        assert(MSIMEVoiceLocalModelMissing(@"local", NO, NO) && MSIMEVoiceLocalModelMissing(@"Local", NO, NO));
        // 未设置的服务就是出厂默认的本地模型，没有模型时同样拒绝录音。
        assert(MSIMEVoiceLocalModelMissing(nil, NO, NO) && !MSIMEVoiceLocalModelMissing(nil, NO, YES));
        assert(!MSIMEVoiceLocalModelMissing(@"local", NO, YES) && !MSIMEVoiceLocalModelMissing(@"local", YES, NO));
        for (NSString *provider in @[@"doubao", @"system", @"openai", @"tencent", @""])
            assert(!MSIMEVoiceLocalModelMissing(provider, NO, NO));
        assert(!MSIMEVoiceUsesNativeHTTPProvider(@"local", NO) && !MSIMEVoiceUsesLocalModelHelper(@"local", NO, NO));
        // 本宿主带 Token 调用的服务在录音前都要求先填 Token；未设置的服务是出厂默认的本地模型，不要 Token。
        for (NSString *provider in @[@"openai", @"groq", @"siliconflow", @"everyapi", @"mistral", @"bailian", @"doubao", @"Doubao", @"tencent", @"Tencent"]) {
            assert(MSIMEVoiceASRTokenMissing(provider, nil, NO) && MSIMEVoiceASRTokenMissing(provider, @"", NO));
            assert(!MSIMEVoiceASRTokenMissing(provider, @"synthetic-token", NO));
            assert(!MSIMEVoiceASRTokenMissing(provider, nil, YES));
        }
        // 腾讯三项凭据缺一不可；外部 socket 自己持有凭据时不检查。
        assert(MSIMEVoiceTencentCredentialsMissing(@"tencent", @"1259220000", @"AKIDsyntheticSecretId", nil, NO));
        assert(MSIMEVoiceTencentCredentialsMissing(@"Tencent", nil, @"AKIDsyntheticSecretId", @"key", NO));
        assert(MSIMEVoiceTencentCredentialsMissing(@"tencent", @"1259220000", @"", @"key", NO));
        assert(MSIMEVoiceTencentCredentialsMissing(@"tencent", @"1259220000", @"AKIDsyntheticSecretId", @"", NO));
        assert(!MSIMEVoiceTencentCredentialsMissing(@"tencent", @"1259220000", @"AKIDsyntheticSecretId", @"key", NO));
        assert(!MSIMEVoiceTencentCredentialsMissing(@"tencent", nil, nil, nil, YES));
        assert(!MSIMEVoiceTencentCredentialsMissing(@"local", nil, nil, nil, NO));
        assert(!MSIMEVoiceASRTokenMissing(nil, nil, NO));
        for (NSString *provider in @[@"local", @"system", @"", @"unknown"])
            assert(!MSIMEVoiceASRTokenMissing(provider, nil, NO));
        NSDictionary *base = @{@"generation": @42, @"language": @"en-us", @"asr_provider": @"doubao"};
        NSDictionary *query = MSIMEVoiceProviderOptions(base, defaults);
        assert([query[@"commit_mode"] isEqual:@"tsf"]);
        for (NSString *mode in @[@"tsf", @"sendinput", @"ctrl_v"]) {
            MSIMEApplySharedVoicePreferences(@{@"commit_mode": mode}, defaults);
            assert([MSIMEVoiceProviderOptions(base, defaults)[@"commit_mode"] isEqual:mode]);
        }
        for (id invalid in @[@"unknown", @42, @[]]) {
            [defaults setObject:invalid forKey:@"MSIMEClientVoiceCommitMode"];
            assert([MSIMEVoiceProviderOptions(base, defaults)[@"commit_mode"] isEqual:@"tsf"]);
        }
        assert([query[@"polish_text"] isEqual:@YES]);
        assert(!query[@"doubao_auth_mode"]);
        assert([query[@"doubao_enable_itn"] isEqual:@YES]);
        assert([query[@"doubao_enable_punc"] isEqual:@YES]);
        assert([query[@"doubao_enable_ddc"] isEqual:@YES]);
        assert(MSIMEVoiceMuteSystemAudioEnabled(defaults));
        MSIMEApplySharedVoicePreferences(@{@"mute_system_audio": @NO}, defaults);
        assert(!MSIMEVoiceMuteSystemAudioEnabled(defaults));
        // Test the actual shared-settings -> native preferences -> request path.
        MSIMEApplySharedVoicePreferences(@{@"doubao_auth_mode": @"api_key",
            @"doubao_enable_itn": @NO, @"doubao_enable_punc": @NO, @"doubao_enable_ddc": @NO}, defaults);
        query = MSIMEVoiceProviderOptions(base, defaults);
        assert([query[@"doubao_auth_mode"] isEqual:@"api_key"]);
        assert([query[@"doubao_enable_itn"] isEqual:@NO]);
        assert([query[@"doubao_enable_punc"] isEqual:@NO]);
        assert([query[@"doubao_enable_ddc"] isEqual:@NO]);
        for (NSString *key in base) assert([query[key] isEqual:base[key]]);
        assert(base.count == 3 && [NSJSONSerialization isValidJSONObject:query]);
        MSIMEApplySharedVoicePreferences(@{@"polish_text": @YES, @"polish_enabled": @NO}, defaults);
        assert([MSIMEVoiceProviderOptions(base, defaults)[@"polish_text"] isEqual:@YES]);
        MSIMEApplySharedVoicePreferences(@{@"polish_text": @NO}, defaults);
        assert([MSIMEVoiceProviderOptions(base, defaults)[@"polish_text"] isEqual:@NO]);
        MSIMEApplySharedVoicePreferences(@{@"doubao_auth_mode": @"legacy"}, defaults);
        assert([MSIMEVoiceProviderOptions(base, defaults)[@"doubao_auth_mode"] isEqual:@"legacy"]);
        for (id invalid in @[@"", @"unknown", @42, @[]]) {
            [defaults setObject:invalid forKey:@"MSIMEClientVoiceDoubaoAuthMode"];
            assert(!MSIMEVoiceProviderOptions(base, defaults)[@"doubao_auth_mode"]);
        }
        [defaults setObject:@"false" forKey:@"MSIMEClientVoiceDoubaoEnableITN"];
        [defaults setObject:@[] forKey:@"MSIMEClientVoiceDoubaoEnablePunctuation"];
        [defaults setObject:@"false" forKey:@"MSIMEClientVoiceDoubaoEnableDDC"];
        query = MSIMEVoiceProviderOptions(base, defaults);
        assert([query[@"doubao_enable_itn"] isEqual:@YES]);
        assert([query[@"doubao_enable_punc"] isEqual:@YES]);
        assert([query[@"doubao_enable_ddc"] isEqual:@YES]);

        // 腾讯只从自己的槽位取 SecretKey，模型为空时取生成目录的默认值；旧地址、豆包
        // App ID、DDC 和 boosting table 都不出现在本机请求字段里。
        MSIMEApplySharedVoicePreferences(@{@"asr_provider": @"tencent",
            @"asr_token": @"other-service-token",
            @"asr_tokens": @{@"openai": @"other-service-token", @"tencent": @"synthetic-secret-key"},
            @"tencent_app_id": @"1259220000", @"tencent_secret_id": @"AKIDsyntheticSecretId",
            @"asr_endpoint": @"wss://fixture.invalid/stale", @"asr_model": @"",
            @"doubao_boosting_table_id": @"stale-table", @"doubao_enable_ddc": @YES,
            @"doubao_enable_itn": @NO, @"doubao_enable_punc": @NO}, defaults);
        NSDictionary *tencentQuery = MSIMEVoiceQuery(defaults, 7, NO);
        assert([tencentQuery[@"asr_provider"] isEqual:@"tencent"]);
        assert([tencentQuery[@"tencent_app_id"] isEqual:@"1259220000"]);
        assert([tencentQuery[@"tencent_secret_id"] isEqual:@"AKIDsyntheticSecretId"]);
        assert([tencentQuery[@"asr_token"] isEqual:@"synthetic-secret-key"]);
        assert([tencentQuery[@"asr_model"] isEqual:MSIMEVoiceTencentDefaultModel()]);
        assert([tencentQuery[@"doubao_enable_itn"] isEqual:@NO]);
        assert([tencentQuery[@"doubao_enable_punc"] isEqual:@NO]);
        assert(!tencentQuery[@"asr_endpoint"] && !tencentQuery[@"asr_app_key"] &&
               !tencentQuery[@"asr_resource_id"] && !tencentQuery[@"doubao_auth_mode"] &&
               !tencentQuery[@"doubao_enable_ddc"] && !tencentQuery[@"doubao_boosting_table_id"]);
        NSDictionary *socketTencent = MSIMEVoiceProviderSocketOptions(tencentQuery);
        assert(!socketTencent[@"tencent_app_id"] && !socketTencent[@"tencent_secret_id"] &&
               !socketTencent[@"asr_token"]);
        assert([socketTencent[@"asr_provider"] isEqual:@"tencent"]);
        NSDictionary *socketOpenAI = MSIMEVoiceProviderSocketOptions(@{@"asr_provider": @"openai",
            @"asr_token": @"openai-key", @"tencent_app_id": @"fixture", @"tencent_secret_id": @"fixture"});
        assert([socketOpenAI[@"asr_token"] isEqual:@"openai-key"]);
        assert(!socketOpenAI[@"tencent_app_id"] && !socketOpenAI[@"tencent_secret_id"]);
        // 别的识别服务只拿自己的凭据，腾讯两个字段不随通用查询外流。
        MSIMEApplySharedVoicePreferences(@{@"asr_provider": @"openai", @"asr_token": @"openai-key",
            @"asr_tokens": @{@"openai": @"openai-key"},
            @"tencent_app_id": @"1259220000", @"tencent_secret_id": @"AKIDsyntheticSecretId"}, defaults);
        NSDictionary *openAIQuery = MSIMEVoiceQuery(defaults, 8, NO);
        assert([openAIQuery[@"asr_token"] isEqual:@"openai-key"]);
        assert(!openAIQuery[@"tencent_app_id"] && !openAIQuery[@"tencent_secret_id"]);
        MSIMERemoveTestPreferenceSuite(defaults, suite);
    }
}
