#import "../../src/voice/VoiceProviderSettings.h"
#import "../../src/voice/VoiceProviderSettingsKeys.h"
#import "../../src/voice/VoiceSettingsEntry.h"
#import "../../src/settings/PreferenceSnapshotMerge.h"
#import "../settings/TestPreferenceSuite.h"

#import <objc/runtime.h>

#include <cassert>
#include <cstdio>

@interface VoiceSettingsEntryFixture : NSObject
@property(class, readonly) VoiceSettingsEntryFixture *sharedController;
@property NSUInteger presentations;
- (void)showAndActivate;
@end
@implementation VoiceSettingsEntryFixture
+ (VoiceSettingsEntryFixture *)sharedController {
    static VoiceSettingsEntryFixture *fixture;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ fixture = [VoiceSettingsEntryFixture new]; });
    return fixture;
}
- (void)showAndActivate { ++self.presentations; }
@end

@interface VoiceSettingsEntryMissingPresentationFixture : NSObject
+ (id)sharedController;
@end
@implementation VoiceSettingsEntryMissingPresentationFixture
+ (id)sharedController { return [NSObject new]; }
@end

// 生产入口只替换默认值域并关闭钥匙串；保存、校验、通知和共享快照截取仍是同一份实现。
@interface MetasequoiaVoiceProviderSettings (TestSeam)
+ (instancetype)loadSettingsWithDefaults:(NSUserDefaults *)defaults useKeychain:(BOOL)useKeychain;
- (BOOL)saveWithDefaults:(NSUserDefaults *)defaults useKeychain:(BOOL)useKeychain error:(NSError **)error;
@end

// Every text field the window edits has to reach the default the input method reads. The window used to
// write its own dictionary alone, so provider, endpoint, model and model path were stored and then ignored
// by every recording. Ask the runtime what the class actually carries rather than repeating a list here:
// a property added to the window without a shared key fails this.
static void TestEveryEditableFieldHasASharedKey()
{
    NSDictionary<NSString *, NSString *> *keys = MSIMEVoiceProviderSharedKeys();
    unsigned int count = 0;
    objc_property_t *properties = class_copyPropertyList(MetasequoiaVoiceProviderSettings.class, &count);
    NSUInteger strings = 0;
    for (unsigned int index = 0; index < count; ++index) {
        NSString *name = @(property_getName(properties[index]));
        const char *attributes = property_getAttributes(properties[index]);
        // The switch is a BOOL and is saved on its own; everything else the window edits is text.
        if (!strstr(attributes, "T@\"NSString\"")) continue;
        ++strings;
        assert(keys[name].length && "a text field with no shared key never reaches a recording");
    }
    free(properties);
    assert(strings == keys.count);

    NSMutableSet *seen = [NSMutableSet set];
    for (NSString *field in keys) {
        assert([keys[field] hasPrefix:@"MSIMEClientVoice"]);
        // Two fields sharing one default would make the second silently overwrite the first.
        assert(![seen containsObject:keys[field]]);
        [seen addObject:keys[field]];
    }
}

static void TestSharedSettingReadsTheSharedStoreAndToleratesJunk()
{
    assert([MSIMEVoiceProviderSharedSetting(@"openai", @"doubao") isEqual:@"openai"]);
    // An empty shared value is not a choice; it is a default that was never written.
    assert([MSIMEVoiceProviderSharedSetting(@"", @"fallback") isEqual:@"fallback"]);
    assert([MSIMEVoiceProviderSharedSetting(nil, @"fallback") isEqual:@"fallback"]);
    // A number where a string belongs used to reach -length and take the input method down on the next Control+Option+V, so the value is checked rather than trusted.
    assert([MSIMEVoiceProviderSharedSetting(@7, @"doubao") isEqual:@"doubao"]);
}

static void TestProviderCredentialIsolation()
{
    NSArray *knownEndpoints = @[
        MSIMEVoiceASRProviderDefaultEndpoint(@"openai"),
        MSIMEVoiceASRProviderDefaultEndpoint(@"groq")
    ];
    assert([MSIMEVoiceProviderValueAfterSelection(@"", @"next-default", knownEndpoints)
        isEqual:@"next-default"]);
    assert([MSIMEVoiceProviderValueAfterSelection(knownEndpoints[0], @"next-default", knownEndpoints)
        isEqual:@"next-default"]);
    assert([MSIMEVoiceProviderValueAfterSelection(@"https://private.example/asr", @"next-default", knownEndpoints)
        isEqual:@"https://private.example/asr"]);

    NSDictionary *slots = MSIMEVoiceProviderTokenSlotsByUpdating(
        @{@"openai":@"openai-secret", @"groq":@"old-groq"}, @"groq", @"groq-secret", YES);
    assert([slots[@"openai"] isEqual:@"openai-secret"]);
    assert([slots[@"groq"] isEqual:@"groq-secret"]);
    slots = MSIMEVoiceProviderTokenSlotsByUpdating(slots, @"system", @"must-not-survive", NO);
    assert(!slots[@"system"] && [slots[@"openai"] isEqual:@"openai-secret"]);

    NSString *openAI = MSIMEVoiceProviderCredentialAccount(
        @"asr", @"openai", @"https://api.example.test/v1/audio");
    NSString *groq = MSIMEVoiceProviderCredentialAccount(
        @"asr", @"groq", @"https://api.example.test/v1/audio");
    NSString *openAISecondPath = MSIMEVoiceProviderCredentialAccount(
        @"asr", @"openai", @"https://api.example.test/v2/audio");
    assert(![openAI isEqual:groq]);
    assert([openAI isEqual:openAISecondPath]);
    assert(!MSIMEVoiceProviderShouldDeletePreviousCredential(
        @"openai", @"https://old.example/asr", @"groq", @"https://new.example/asr"));
    assert(MSIMEVoiceProviderShouldDeletePreviousCredential(
        @"openai", @"https://old.example/asr", @"openai", @"https://new.example/asr"));
    assert(!MSIMEVoiceProviderShouldDeletePreviousCredential(
        @"openai", @"https://same.example/v1", @"openai", @"https://same.example/v2"));
}

static void TestProviderWindowRestoresTheMatchingDraft()
{
    [NSApplication sharedApplication];
    MetasequoiaVoiceProviderSettingsWindow *window = [MetasequoiaVoiceProviderSettingsWindow new];
    // The controls belong to the form, which is also the 语音输入 page of the settings window.
    id form = [window valueForKey:@"form"];
    NSPopUpButton *provider = [form valueForKey:@"provider"];
    NSTextField *endpoint = [form valueForKey:@"endpoint"];
    NSTextField *model = [form valueForKey:@"model"];
    NSSecureTextField *token = [form valueForKey:@"token"];
    [form setValue:@"openai" forKey:@"loadedProvider"];
    [form setValue:[@{@"groq":@"", @"mistral":@""} mutableCopy] forKey:@"tokenDrafts"];
    endpoint.stringValue = MSIMEVoiceASRProviderDefaultEndpoint(@"openai");
    model.stringValue = MSIMEVoiceASRProviderDefaultModel(@"openai");
    token.stringValue = @"openai-secret";

    [provider selectItemAtIndex:[MSIMEVoiceASRProviderIDs() indexOfObject:@"groq"]];
    [NSApp sendAction:provider.action to:provider.target from:provider];
    assert([endpoint.stringValue isEqual:MSIMEVoiceASRProviderDefaultEndpoint(@"groq")]);
    token.stringValue = @"groq-secret";
    [provider selectItemAtIndex:[MSIMEVoiceASRProviderIDs() indexOfObject:@"openai"]];
    [NSApp sendAction:provider.action to:provider.target from:provider];
    assert([token.stringValue isEqual:@"openai-secret"]);
    assert([endpoint.stringValue isEqual:MSIMEVoiceASRProviderDefaultEndpoint(@"openai")]);

    endpoint.stringValue = @"https://private.example/asr";
    [provider selectItemAtIndex:[MSIMEVoiceASRProviderIDs() indexOfObject:@"mistral"]];
    [NSApp sendAction:provider.action to:provider.target from:provider];
    assert([endpoint.stringValue isEqual:@"https://private.example/asr"]);
    NSDictionary *drafts = [form valueForKey:@"tokenDrafts"];
    assert([drafts[@"openai"] isEqual:@"openai-secret"]);
    assert([drafts[@"groq"] isEqual:@"groq-secret"]);
    [window close];
}

static void TestLoadUsesTheSelectedProviderSlots()
{
    NSUserDefaults *defaults = NSUserDefaults.standardUserDefaults;
    NSDictionary *oldArguments = [defaults volatileDomainForName:NSArgumentDomain];
    [defaults setVolatileDomain:@{
        @"MSIMEClientVoiceASRProvider":@"groq",
        @"MSIMEClientVoiceASRTokens":@{@"openai":@"openai-secret", @"groq":@"groq-secret"},
        @"MSIMEClientVoiceASRToken":@"wrong-flat-secret",
        @"MSIMEClientVoicePolishProvider":@"deepseek",
        @"MSIMEClientVoicePolishTokens":@{@"deepseek":@"polish-secret"},
        @"MSIMEClientVoicePolishToken":@"wrong-flat-polish"
    } forName:NSArgumentDomain];
    MetasequoiaVoiceProviderSettings *settings = [MetasequoiaVoiceProviderSettings loadSettings];
    assert([settings.provider isEqual:@"groq"]);
    assert([settings.token isEqual:@"groq-secret"]);
    assert([settings.tokenSlots[@"openai"] isEqual:@"openai-secret"]);
    assert([settings.polishToken isEqual:@"polish-secret"]);

    [defaults setVolatileDomain:@{
        @"MSIMEClientVoiceASRProvider":@"system",
        @"MSIMEClientVoiceASRToken":@"stale-cloud-secret"
    } forName:NSArgumentDomain];
    settings = [MetasequoiaVoiceProviderSettings loadSettings];
    assert([settings.provider isEqual:@"system"]);
    assert(settings.token.length == 0);
    [defaults setVolatileDomain:oldArguments forName:NSArgumentDomain];
}

// With nothing chosen yet the window falls back to the shared macOS first-run polish service, which follows the source: DeepSeek with `deepseek-v4-flash`. The provider decides which token slot is read, so it is checked through the slot it selects.
static void TestUnsetPolishServiceFallsBackToTheSharedDefault()
{
    NSUserDefaults *defaults = NSUserDefaults.standardUserDefaults;
    NSDictionary *oldArguments = [defaults volatileDomainForName:NSArgumentDomain];
    // The argument domain cannot hide a persisted provider, and this test binary never persists one.
    assert([defaults objectForKey:@"MSIMEClientVoicePolishProvider"] == nil);
    // An empty shared value is treated as never written, so these stand in for unset keys.
    [defaults setVolatileDomain:@{
        @"voiceInput":@{},
        @"MSIMEClientVoicePolishEndpoint":@"",
        @"MSIMEClientVoicePolishModel":@"",
        @"MSIMEClientVoicePolishTokens":@{@"deepseek":@"deepseek-secret", @"siliconflow":@"siliconflow-secret"}
    } forName:NSArgumentDomain];
    MetasequoiaVoiceProviderSettings *settings = [MetasequoiaVoiceProviderSettings loadSettings];
    assert([settings.polishEndpoint isEqual:@"https://api.deepseek.com/chat/completions"]);
    assert([settings.polishModel isEqual:@"deepseek-v4-flash"]);
    assert([settings.polishToken isEqual:@"deepseek-secret"]);
    assert([MSIMEVoicePolishDefaultProvider isEqual:@"deepseek"]);
    [defaults setVolatileDomain:oldArguments forName:NSArgumentDomain];
}

// A foreign capture backend (a Linux `pulse` copied over) makes the host record from the system default device, so the window shows 自动 and picking a microphone there claims the backend for macOS; otherwise the picked UID would be ignored along with the foreign backend.
static void TestForeignCaptureBackendReadsAsAutomaticAndPickingClaimsIt()
{
    NSUserDefaults *defaults = NSUserDefaults.standardUserDefaults;
    NSDictionary *oldArguments = [defaults volatileDomainForName:NSArgumentDomain];
    [defaults setVolatileDomain:@{
        @"MSIMEClientVoiceCaptureBackend":@"pulse",
        @"MSIMEClientVoiceCaptureDevice":@"alsa_input.usb-mic"
    } forName:NSArgumentDomain];
    assert([MetasequoiaVoiceProviderSettings loadSettings].captureDevice.length == 0);
    [defaults setVolatileDomain:@{
        @"MSIMEClientVoiceCaptureBackend":@"MacOS",
        @"MSIMEClientVoiceCaptureDevice":@"BuiltInMicrophoneDevice"
    } forName:NSArgumentDomain];
    assert([[MetasequoiaVoiceProviderSettings loadSettings].captureDevice isEqual:@"BuiltInMicrophoneDevice"]);
    [defaults setVolatileDomain:oldArguments forName:NSArgumentDomain];

    BOOL writeDevice = NO;
    assert([MSIMEVoiceProviderCaptureBackendForSaving(@"pulse", @"AppleUSBAudioEngine:mic", &writeDevice) isEqual:@"macos"]);
    assert(writeDevice);
    writeDevice = YES;
    assert(MSIMEVoiceProviderCaptureBackendForSaving(@"pulse", @"", &writeDevice) == nil);
    assert(!writeDevice && "an untouched 自动 leaves the foreign backend and device as stored");
    for (id supported in @[ [NSNull null], @"", @"auto", @"macos" ]) {
        id backend = supported == [NSNull null] ? nil : supported;
        writeDevice = NO;
        assert(MSIMEVoiceProviderCaptureBackendForSaving(backend, @"AppleUSBAudioEngine:mic", &writeDevice) == nil);
        assert(writeDevice);
        writeDevice = NO;
        assert(MSIMEVoiceProviderCaptureBackendForSaving(backend, @"", &writeDevice) == nil);
        assert(writeDevice);
    }
}

static void TestEveryRuntimeProviderIsEditable()
{
    NSArray *providers = MSIMEVoiceASRProviderIDs();
    NSArray *expected = @[ @"doubao", @"openai", @"siliconflow", @"groq", @"everyapi", @"mistral",
                           @"bailian", @"zhipu", @"minimax", @"custom", @"system", @"local" ];
    assert([providers isEqual:expected]);
    assert(MSIMEVoiceASRProviderTitles().count == providers.count);
    NSDictionary *defaults = @{
        @"everyapi" : @[ @"https://api.everyapi.ai/v1/audio/transcriptions", @"volc.seedasr.sauc.duration" ],
        @"mistral" : @[ @"https://api.mistral.ai/v1/audio/transcriptions", @"voxtral-mini-latest" ],
        @"bailian" : @[ @"https://dashscope.aliyuncs.com/compatible-mode/v1/chat/completions", @"qwen3-asr-flash" ]
    };
    for (NSString *provider in defaults) {
        assert([MSIMEVoiceASRProviderDefaultEndpoint(provider) isEqual:defaults[provider][0]]);
        assert([MSIMEVoiceASRProviderDefaultModel(provider) isEqual:defaults[provider][1]]);
        MetasequoiaVoiceProviderSettings *settings = [MetasequoiaVoiceProviderSettings new];
        settings.provider = provider;
        settings.endpoint = defaults[provider][0];
        settings.model = defaults[provider][1];
        settings.token = @"synthetic-token";
        settings.modelPath = @"";
        settings.polishEnabled = NO;
        assert([settings validate:nil]);
    }
    MetasequoiaVoiceProviderSettings *doubao = [MetasequoiaVoiceProviderSettings new];
    doubao.provider = @"doubao";
    doubao.endpoint = MSIMEVoiceASRProviderDefaultEndpoint(@"doubao");
    doubao.model = @"";
    doubao.token = @"synthetic-token";
    doubao.modelPath = @"";
    doubao.polishEnabled = NO;
    assert([doubao validate:nil]);

    MetasequoiaVoiceProviderSettings *system = [MetasequoiaVoiceProviderSettings new];
    system.provider = @"system";
    system.endpoint = @"";
    system.model = @"";
    system.token = @"";
    system.modelPath = @"";
    system.polishEnabled = NO;
    assert([system validate:nil]);
    assert(!MSIMEVoiceASRProviderUsesService(@"system"));
    assert(!MSIMEVoiceASRProviderUsesService(@"local"));
}

// 已选腾讯云时回退页只保存润色和录音设备。ASR 地址、模型、token 槽位和两个腾讯 ID 必须
// 原样留在本机与共享快照里，独立腾讯窗口随后写入的值不能被这里的整组旧快照覆盖。
static void TestReadOnlyTencentSaveLeavesASRAndStillAllowsSwitching()
{
    NSString *suite = [@"app.msime.test.voice.tencent." stringByAppendingString:NSUUID.UUID.UUIDString];
    NSUserDefaults *defaults = [[NSUserDefaults alloc] initWithSuiteName:suite];
    NSDictionary *oldTokens = @{@"tencent":@"synthetic-tencent-key", @"openai":@"synthetic-openai-key"};
    NSDictionary *oldPolishTokens = @{@"deepseek":@"synthetic-old-polish-key"};
    NSDictionary *old = @{
        @"MSIMEClientVoiceASRProvider":@"tencent",
        @"MSIMEClientVoiceASREndpoint":@"wss://asr.cloud.tencent.com/asr/v2",
        @"MSIMEClientVoiceASRModel":@"Hy-ASR-3.0-preview",
        @"MSIMEClientVoiceASRModelPath":@"/Users/fixture/voice-model",
        @"MSIMEClientVoiceASRToken":@"synthetic-tencent-key",
        @"MSIMEClientVoiceASRTokens":oldTokens,
        @"MSIMEClientVoiceTencentAppID":@"1259220000",
        @"MSIMEClientVoiceTencentSecretID":@"AKIDsyntheticSecretId",
        @"MSIMEClientVoicePolish":@NO,
        @"MSIMEClientVoicePolishEndpoint":@"https://api.deepseek.com/chat/completions",
        @"MSIMEClientVoicePolishModel":@"deepseek-v4-flash",
        @"MSIMEClientVoicePolishToken":@"synthetic-old-polish-key",
        @"MSIMEClientVoicePolishTokens":oldPolishTokens,
        @"MSIMEClientVoicePolishPromptID":@"cleanup",
        @"MSIMEClientVoicePolishPromptCustom1":@"old prompt",
        @"MSIMEClientVoiceCaptureBackend":@"macos",
        @"MSIMEClientVoiceCaptureDevice":@"fixture-old-device",
        @"voiceInput":@{
            @"provider":@"tencent",
            @"endpoint":@"wss://asr.cloud.tencent.com/asr/v2",
            @"model":@"Hy-ASR-3.0-preview",
            @"modelPath":@"/Users/fixture/voice-model",
            @"polishEnabled":@NO,
            @"polishEndpoint":@"https://api.deepseek.com/chat/completions",
            @"polishModel":@"deepseek-v4-flash",
            @"captureDevice":@"fixture-old-device"
        }
    };
    for (NSString *key in old) [defaults setObject:old[key] forKey:key];

    MetasequoiaVoiceProviderSettings *settings =
        [MetasequoiaVoiceProviderSettings loadSettingsWithDefaults:defaults useKeychain:NO];
    assert([settings.provider isEqual:@"tencent"]);
    assert(settings.token.length == 0 && "腾讯只读保存不读 ASR 钥匙串");
    // 旧表单里即使留着无效识别值也不能挡住润色和设备保存。
    settings.endpoint = @"wss://stale.invalid/asr";
    settings.model = @"stale-model";
    settings.token = @"stale-token";
    settings.modelPath = @"/stale/path";
    assert([settings validate:nil]);
    settings.polishEnabled = YES;
    settings.polishEndpoint = @"https://polish.example/v1/chat/completions";
    settings.polishModel = @"fixture-polish";
    settings.polishToken = @"synthetic-new-polish-key";
    settings.polishPromptID = @"custom_1";
    settings.polishPromptCustom1 = @"new prompt";
    settings.captureDevice = @"fixture-new-device";

    __block NSDictionary *lastUserInfo = nil;
    id observer = [NSNotificationCenter.defaultCenter addObserverForName:
        MSIMEVoiceProviderSettingsDidChangeNotification object:nil queue:nil
        usingBlock:^(NSNotification *note) { lastUserInfo = note.userInfo; }];
    NSError *error = nil;
    assert([settings saveWithDefaults:defaults useKeychain:NO error:&error]);
    [NSNotificationCenter.defaultCenter removeObserver:observer];

    // ASR 与腾讯凭据一个字节都不动。
    assert([[defaults stringForKey:@"MSIMEClientVoiceASRProvider"] isEqual:@"tencent"]);
    assert([[defaults stringForKey:@"MSIMEClientVoiceASREndpoint"]
        isEqual:@"wss://asr.cloud.tencent.com/asr/v2"]);
    assert([[defaults stringForKey:@"MSIMEClientVoiceASRModel"] isEqual:@"Hy-ASR-3.0-preview"]);
    assert([[defaults stringForKey:@"MSIMEClientVoiceASRModelPath"] isEqual:@"/Users/fixture/voice-model"]);
    assert([[defaults stringForKey:@"MSIMEClientVoiceASRToken"] isEqual:@"synthetic-tencent-key"]);
    assert([[defaults objectForKey:@"MSIMEClientVoiceASRTokens"] isEqual:oldTokens]);
    assert([[defaults stringForKey:@"MSIMEClientVoiceTencentAppID"] isEqual:@"1259220000"]);
    assert([[defaults stringForKey:@"MSIMEClientVoiceTencentSecretID"] isEqual:@"AKIDsyntheticSecretId"]);

    // 润色与设备走本机默认值，且通知只声明这些字段。
    assert([defaults boolForKey:@"MSIMEClientVoicePolish"]);
    assert([[defaults stringForKey:@"MSIMEClientVoicePolishEndpoint"]
        isEqual:@"https://polish.example/v1/chat/completions"]);
    assert([[defaults stringForKey:@"MSIMEClientVoicePolishModel"] isEqual:@"fixture-polish"]);
    assert([[defaults stringForKey:@"MSIMEClientVoicePolishToken"] isEqual:@"synthetic-new-polish-key"]);
    assert([[defaults objectForKey:@"MSIMEClientVoicePolishTokens"][@"deepseek"]
        isEqual:@"synthetic-new-polish-key"]);
    assert([[defaults stringForKey:@"MSIMEClientVoicePolishPromptID"] isEqual:@"custom_1"]);
    assert([[defaults stringForKey:@"MSIMEClientVoicePolishPromptCustom1"] isEqual:@"new prompt"]);
    assert([[defaults stringForKey:@"MSIMEClientVoiceCaptureDevice"] isEqual:@"fixture-new-device"]);
    NSArray *owned = lastUserInfo[MSIMEVoiceProviderSettingsChangedFieldsKey];
    assert([owned isEqual:MSIMEVoiceReadOnlyTencentPreferenceFields()]);

    // 私有旧字典里的识别字段也保持原样，只更新润色与设备。
    NSDictionary *voiceInput = [defaults dictionaryForKey:@"voiceInput"];
    assert([voiceInput[@"provider"] isEqual:@"tencent"]);
    assert([voiceInput[@"endpoint"] isEqual:@"wss://asr.cloud.tencent.com/asr/v2"]);
    assert([voiceInput[@"model"] isEqual:@"Hy-ASR-3.0-preview"]);
    assert([voiceInput[@"modelPath"] isEqual:@"/Users/fixture/voice-model"]);
    assert([voiceInput[@"polishEndpoint"] isEqual:@"https://polish.example/v1/chat/completions"]);
    assert([voiceInput[@"captureDevice"] isEqual:@"fixture-new-device"]);

    // 局部快照不含任何 ASR/腾讯字段；合并到已有共享文档后旧 ASR 仍在。
    NSDictionary *partial = MSIMEVoicePreferencesFromDefaultsForFields(defaults, owned);
    for (NSString *field in @[@"asr_provider", @"asr_endpoint", @"asr_model", @"asr_model_path",
                              @"asr_token", @"asr_tokens", @"tencent_app_id", @"tencent_secret_id"])
        assert(partial[field] == nil);
    NSDictionary *baseline = @{@"voice_input" : @{
        @"asr_provider" : @"tencent",
        @"asr_endpoint" : @"wss://asr.cloud.tencent.com/asr/v2",
        @"asr_model" : @"Hy-ASR-3.0-preview",
        @"asr_model_path" : @"/Users/fixture/voice-model",
        @"asr_token" : @"synthetic-tencent-key",
        @"asr_tokens" : oldTokens,
        @"tencent_app_id" : @"1259220000",
        @"tencent_secret_id" : @"AKIDsyntheticSecretId",
        @"polish_endpoint" : @"https://old.example/polish",
        @"capture_device" : @"fixture-old-device"
    }};
    NSDictionary *merged = MSIMEMergePreferenceSnapshot(baseline, @{@"voice_input" : partial});
    assert(merged);
    NSDictionary *mergedVoice = merged[@"voice_input"];
    assert([mergedVoice[@"asr_endpoint"] isEqual:baseline[@"voice_input"][@"asr_endpoint"]]);
    assert([mergedVoice[@"asr_model"] isEqual:baseline[@"voice_input"][@"asr_model"]]);
    assert([mergedVoice[@"asr_token"] isEqual:@"synthetic-tencent-key"]);
    assert([mergedVoice[@"asr_tokens"] isEqual:oldTokens]);
    assert([mergedVoice[@"tencent_app_id"] isEqual:@"1259220000"]);
    assert([mergedVoice[@"tencent_secret_id"] isEqual:@"AKIDsyntheticSecretId"]);
    assert([mergedVoice[@"polish_endpoint"] isEqual:@"https://polish.example/v1/chat/completions"]);
    assert([mergedVoice[@"capture_device"] isEqual:@"fixture-new-device"]);

    // 用户主动切走仍保存自己的地址、模型和 token，不碰两个腾讯 ID。
    MetasequoiaVoiceProviderSettings *switched =
        [MetasequoiaVoiceProviderSettings loadSettingsWithDefaults:defaults useKeychain:NO];
    switched.provider = @"openai";
    switched.endpoint = @"https://api.openai.com/v1/audio/transcriptions";
    switched.model = @"whisper-1";
    switched.token = @"synthetic-openai-new-key";
    switched.modelPath = @"";
    lastUserInfo = nil;
    id switchedObserver = [NSNotificationCenter.defaultCenter addObserverForName:
        MSIMEVoiceProviderSettingsDidChangeNotification object:nil queue:nil
        usingBlock:^(NSNotification *note) { lastUserInfo = note.userInfo; }];
    assert([switched saveWithDefaults:defaults useKeychain:NO error:&error]);
    [NSNotificationCenter.defaultCenter removeObserver:switchedObserver];
    assert([[defaults stringForKey:@"MSIMEClientVoiceASRProvider"] isEqual:@"openai"]);
    assert([[defaults stringForKey:@"MSIMEClientVoiceASREndpoint"]
        isEqual:@"https://api.openai.com/v1/audio/transcriptions"]);
    assert([[defaults stringForKey:@"MSIMEClientVoiceASRModel"] isEqual:@"whisper-1"]);
    assert([[defaults stringForKey:@"MSIMEClientVoiceASRToken"] isEqual:@"synthetic-openai-new-key"]);
    NSDictionary *switchedTokens = [defaults objectForKey:@"MSIMEClientVoiceASRTokens"];
    assert([switchedTokens[@"openai"] isEqual:@"synthetic-openai-new-key"]);
    assert([switchedTokens[@"tencent"] isEqual:@"synthetic-tencent-key"]);
    assert([[defaults stringForKey:@"MSIMEClientVoiceTencentAppID"] isEqual:@"1259220000"]);
    assert([[defaults stringForKey:@"MSIMEClientVoiceTencentSecretID"] isEqual:@"AKIDsyntheticSecretId"]);
    assert(lastUserInfo == nil && "切走是完整语音保存，不标只读字段");

    MSIMERemoveTestPreferenceSuite(defaults, suite);
}

static void TestSwitchAwayKeepsTheTencentSlotSavedWhileTheFormWasOpen()
{
    NSString *suite = [@"app.msime.test.voice.staleSlots." stringByAppendingString:NSUUID.UUID.UUIDString];
    NSUserDefaults *defaults = [[NSUserDefaults alloc] initWithSuiteName:suite];
    NSDictionary *oldTokens = @{@"openai":@"synthetic-openai-key", @"tencent":@"synthetic-old-tencent-key"};
    NSDictionary *stored = @{
        @"MSIMEClientVoiceASRProvider":@"openai",
        @"MSIMEClientVoiceASREndpoint":@"https://api.openai.com/v1/audio/transcriptions",
        @"MSIMEClientVoiceASRModel":@"whisper-1",
        @"MSIMEClientVoiceASRToken":@"synthetic-openai-key",
        @"MSIMEClientVoiceASRTokens":oldTokens,
        @"voiceInput":@{
            @"provider":@"openai",
            @"endpoint":@"https://api.openai.com/v1/audio/transcriptions",
            @"model":@"whisper-1"
        }
    };
    for (NSString *key in stored) [defaults setObject:stored[key] forKey:key];

    MetasequoiaVoiceProviderSettings *settings =
        [MetasequoiaVoiceProviderSettings loadSettingsWithDefaults:defaults useKeychain:NO];
    assert([settings.tokenSlots[@"tencent"] isEqual:@"synthetic-old-tencent-key"] &&
           "回退页打开时手里是旧快照");

    // 回退页开着时，腾讯窗口在同一个域里保存了新的 SecretKey（TencentVoiceSettingsWindow 的写入）。
    NSMutableDictionary *fresh = [oldTokens mutableCopy];
    fresh[@"tencent"] = @"synthetic-new-tencent-key";
    [defaults setObject:fresh forKey:@"MSIMEClientVoiceASRTokens"];

    // 用户在回退页切到另一个服务并保存。
    settings.provider = @"groq";
    settings.endpoint = MSIMEVoiceASRProviderDefaultEndpoint(@"groq");
    settings.model = MSIMEVoiceASRProviderDefaultModel(@"groq");
    settings.token = @"synthetic-groq-key";
    settings.modelPath = @"";
    NSError *error = nil;
    assert([settings saveWithDefaults:defaults useKeychain:NO error:&error]);

    NSDictionary *saved = [defaults objectForKey:@"MSIMEClientVoiceASRTokens"];
    assert([saved[@"tencent"] isEqual:@"synthetic-new-tencent-key"] &&
           "回退页的旧快照不能盖掉腾讯窗口刚保存的 SecretKey");
    assert([saved[@"openai"] isEqual:@"synthetic-openai-key"]);
    assert([saved[@"groq"] isEqual:@"synthetic-groq-key"]);
    assert([[defaults stringForKey:@"MSIMEClientVoiceASRToken"] isEqual:@"synthetic-groq-key"]);

    MSIMERemoveTestPreferenceSuite(defaults, suite);
}

static void TestNativeSettingsEntryUsesTheProviderWindowContract()
{
    VoiceSettingsEntryFixture *fixture = VoiceSettingsEntryFixture.sharedController;
    assert(MSIMEShowVoiceSettingsWindow(VoiceSettingsEntryFixture.class));
    assert(fixture.presentations == 1);
    assert(!MSIMEShowVoiceSettingsWindow(Nil));
    assert(!MSIMEShowVoiceSettingsWindow(NSObject.class));
    assert(!MSIMEShowVoiceSettingsWindow(VoiceSettingsEntryMissingPresentationFixture.class));
}

int main()
{
    @autoreleasepool {
        TestEveryEditableFieldHasASharedKey();
        TestSharedSettingReadsTheSharedStoreAndToleratesJunk();
        TestProviderCredentialIsolation();
        TestProviderWindowRestoresTheMatchingDraft();
        TestLoadUsesTheSelectedProviderSlots();
        TestUnsetPolishServiceFallsBackToTheSharedDefault();
        TestForeignCaptureBackendReadsAsAutomaticAndPickingClaimsIt();
        TestEveryRuntimeProviderIsEditable();
        TestReadOnlyTencentSaveLeavesASRAndStillAllowsSwitching();
        TestSwitchAwayKeepsTheTencentSlotSavedWhileTheFormWasOpen();
        TestNativeSettingsEntryUsesTheProviderWindowContract();
    }
    std::puts("macOS voice provider settings keys passed.");
    return 0;
}
