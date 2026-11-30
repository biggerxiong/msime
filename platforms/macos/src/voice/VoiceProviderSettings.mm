#import "VoiceProviderSettings.h"
#import "VoiceProviderSettingsKeys.h"
#import "VoiceCaptureDevice.h"
#import "VoiceSettings.h"
#import "../settings/SettingsLayout.h"
NSNotificationName const MSIMEVoiceProviderSettingsDidChangeNotification = @"MSIMEClientVoiceProviderSettingsDidChange";
NSString *const MSIMEVoiceProviderSettingsChangedFieldsKey = @"MSIMEClientVoiceProviderSettingsChangedFields";
#import <Security/Security.h>
#import "../core/WindowPresentation.h"
#import "../core/EditionIdentity.h"
#include <sys/stat.h>
#include "../../../../shared/voice/VoiceProviderCatalog.h"

namespace
{
bool IsRegularDirectory(NSString *path)
{
    struct stat status = {};
    return lstat(path.fileSystemRepresentation, &status) == 0 && S_ISDIR(status.st_mode);
}

bool IsRegularFile(NSString *path)
{
    struct stat status = {};
    return lstat(path.fileSystemRepresentation, &status) == 0 && S_ISREG(status.st_mode);
}

NSArray<NSDictionary<NSString *, NSString *> *> *ProviderSpecs()
{
    static NSArray<NSDictionary<NSString *, NSString *> *> *specs;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        const auto text = [](std::string_view value) {
            return [[NSString alloc] initWithBytes:value.data() length:value.size() encoding:NSUTF8StringEncoding];
        };
        NSMutableDictionary<NSString *, NSDictionary<NSString *, NSString *> *> *remote = [NSMutableDictionary dictionary];
        for (const auto &preset : msime::voice::kAsrProviders) {
            NSString *identifier = text(preset.id);
            remote[identifier] = @{@"id": identifier, @"title": text(preset.title),
                                   @"endpoint": text(preset.endpoint), @"model": text(preset.model)};
        }
        // 只保留 macOS 的历史顺序，不在宿主复制共享服务的元数据。
        NSArray<NSString *> *priority = @[@"doubao", @"openai", @"siliconflow", @"groq",
                                          @"everyapi", @"mistral", @"bailian"];
        NSMutableArray<NSDictionary<NSString *, NSString *> *> *ordered = [NSMutableArray array];
        for (NSString *identifier in priority)
            if (remote[identifier]) [ordered addObject:remote[identifier]];
        for (const auto &preset : msime::voice::kAsrProviders) {
            NSString *identifier = text(preset.id);
            // 腾讯云要三项凭据和独立窗口，这个冻结的通用回退页不展示它；已选腾讯云时由
            // 视图保留一个禁用的当前项，不能改写成本地识别再保存。
            if (![priority containsObject:identifier] && ![identifier isEqual:@"tencent"])
                [ordered addObject:remote[identifier]];
        }
        [ordered addObjectsFromArray:@[
            @{@"id" : @"system", @"title" : @"macOS 系统识别", @"endpoint" : @"", @"model" : @""},
            @{@"id" : @"local", @"title" : @"本地模型", @"endpoint" : @"", @"model" : @""}
        ]];
        specs = [ordered copy];
    });
    return specs;
}

NSArray<NSString *> *ProviderValues(NSString *key)
{
    NSMutableArray<NSString *> *values = [NSMutableArray arrayWithCapacity:ProviderSpecs().count];
    for (NSDictionary<NSString *, NSString *> *spec in ProviderSpecs())
        [values addObject:spec[key]];
    return [values copy];
}

NSString *ProviderValue(NSString *provider, NSString *key)
{
    NSString *identifier = provider.lowercaseString ?: @"";
    for (NSDictionary<NSString *, NSString *> *spec in ProviderSpecs())
        if ([spec[@"id"] isEqual:identifier]) return spec[key];
    return @"";
}
} // namespace

NSArray<NSString *> *MSIMEVoiceASRProviderIDs(void)
{
    return ProviderValues(@"id");
}

NSArray<NSString *> *MSIMEVoiceASRProviderTitles(void)
{
    return ProviderValues(@"title");
}

NSString *MSIMEVoiceASRProviderDefaultEndpoint(NSString *provider)
{
    return ProviderValue(provider, @"endpoint");
}

NSString *MSIMEVoiceASRProviderDefaultModel(NSString *provider)
{
    return ProviderValue(provider, @"model");
}

BOOL MSIMEVoiceASRProviderUsesService(NSString *provider)
{
    NSString *identifier = provider.lowercaseString ?: @"";
    return [MSIMEVoiceASRProviderIDs() containsObject:identifier] &&
           ![@[ @"system", @"local" ] containsObject:identifier];
}

/// Which of the form's two cards a message is about. A message is only useful next to the field it is about, and this form has two groups of fields with two independent sets of failures — an unreachable recognition endpoint and an unconfigured polish service are separate problems and used to be reported by the same red line under both cards, so neither said which one it meant.
static NSErrorUserInfoKey const MSIMEVoiceProviderErrorScopeKey = @"MSIMEVoiceProviderErrorScope";
static NSString *const MSIMEVoiceProviderRecognitionScope = @"recognition";
static NSString *const MSIMEVoiceProviderPolishScope = @"polish";

namespace
{
// 错误域不随版本而变：VoiceFailureMessages 按 app.msime.client.voice 前缀认出语音错误。钥匙串服务名随版本而变，见 MSIMEVoiceProviderKeychainService。
NSString *const errorDomain = @"app.msime.client.voice.providers";
NSError *Error(NSString *message, NSString *scope)
{
    return [NSError errorWithDomain:errorDomain
                               code:1
                           userInfo:@{NSLocalizedDescriptionKey : message, MSIMEVoiceProviderErrorScopeKey : scope}];
}
NSDictionary *Key(NSString *kind, NSString *provider, NSString *endpoint)
{
    return @{
        (__bridge id)kSecClass : (__bridge id)kSecClassGenericPassword,
        (__bridge id)kSecAttrService : MSIMEVoiceProviderKeychainService(),
        (__bridge id)kSecAttrAccount : MSIMEVoiceProviderCredentialAccount(kind, provider, endpoint)
    };
}
NSString *ReadKey(NSDictionary *key)
{
    NSMutableDictionary *query = [key mutableCopy];
    query[(__bridge id)kSecReturnData] = @YES;
    CFTypeRef result = nullptr;
    OSStatus status = SecItemCopyMatching((__bridge CFDictionaryRef)query, &result);
    if (status != errSecSuccess)
        return @"";
    NSData *data = CFBridgingRelease(result);
    NSString *text = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
    return text ? text : @"";
}
NSString *ReadToken(NSString *kind, NSString *provider, NSString *endpoint)
{
    return ReadKey(Key(kind, provider, endpoint));
}
void DeleteKey(NSDictionary *key)
{
    SecItemDelete((__bridge CFDictionaryRef)key);
}
BOOL WriteToken(NSString *kind, NSString *provider, NSString *endpoint, NSString *token, NSError **error)
{
    NSDictionary *query = Key(kind, provider, endpoint);
    if (token.length == 0)
    {
        const OSStatus status = SecItemDelete((__bridge CFDictionaryRef)query);
        if (status == errSecSuccess || status == errSecItemNotFound)
            return YES;
    }
    else
    {
        NSDictionary *attributes = @{(__bridge id)kSecValueData : [token dataUsingEncoding:NSUTF8StringEncoding]};
        OSStatus status = SecItemUpdate((__bridge CFDictionaryRef)query, (__bridge CFDictionaryRef)attributes);
        if (status == errSecItemNotFound)
        {
            NSMutableDictionary *item = [query mutableCopy];
            [item addEntriesFromDictionary:attributes];
            status = SecItemAdd((__bridge CFDictionaryRef)item, nullptr);
        }
        if (status == errSecSuccess)
            return YES;
    }
    if (error)
        // The kind is the card: an ASR key belongs to the recognition card, a polish key to the text card.
        *error = Error(@"无法保存到系统钥匙串，请解锁钥匙串后重试。",
                       [kind isEqualToString:@"polish"] ? MSIMEVoiceProviderPolishScope
                                                        : MSIMEVoiceProviderRecognitionScope);
    return NO;
}
void DeleteToken(NSString *kind, NSString *provider, NSString *endpoint)
{
    DeleteKey(Key(kind, provider, endpoint));
}
BOOL IsEndpoint(NSString *value)
{
    NSURLComponents *url = [NSURLComponents componentsWithString:value];
    return [url.scheme.lowercaseString isEqualToString:@"https"] && url.host.length > 0 && !url.user && !url.password &&
           !url.fragment;
}
BOOL IsWebSocketEndpoint(NSString *value)
{
    NSURLComponents *url = [NSURLComponents componentsWithString:value];
    return [url.scheme.lowercaseString isEqualToString:@"wss"] && url.host.length > 0 && !url.user && !url.password &&
           !url.fragment;
}
} // namespace
@implementation MetasequoiaVoiceProviderSettings
// dictionaryForKey: type-checks the container and nothing inside it, and the NSString * properties
// enforce nothing at runtime, so a non-string leaf reached -length or -isEqualToString: and killed
// the input method with an unrecognized selector. The domain is only written here, so this needs an
// out-of-band edit (defaults write, a managed preference, a corrupt plist) — but the whole IME dies
// on the next Control+Option+V, and again on the one after that.
static NSString *StringSetting(NSDictionary *saved, NSString *key, NSString *fallback)
{
    id value = saved[key];
    return [value isKindOfClass:[NSString class]] ? (NSString *)value : fallback;
}

static NSString *SharedSetting(NSUserDefaults *defaults, NSString *key, NSString *fallback)
{
    NSString *sharedKey = MSIMEVoiceProviderSharedKeys()[key];
    return MSIMEVoiceProviderSharedSetting(
        sharedKey ? [defaults objectForKey:sharedKey] : nil, fallback);
}

// 测试入口只替换默认值域并关闭钥匙串；生产走同一套读取、校验和保存代码。回退页测试不碰真实
// 钥匙串，也不把合成凭据写进本机默认值。
+ (instancetype)loadSettingsWithDefaults:(NSUserDefaults *)defaults useKeychain:(BOOL)useKeychain
{
    MetasequoiaVoiceProviderSettings *value = [self new];
    NSDictionary *saved = [defaults dictionaryForKey:@"voiceInput"];
    if (!saved)
        saved = @{};
    NSString *rawProvider = SharedSetting(defaults, @"provider", @"local").lowercaseString;
    if (![MSIMEVoiceASRProviderIDs() containsObject:rawProvider] &&
        ![rawProvider isEqual:@"tencent"])
        rawProvider = @"local";
    const BOOL readOnlyTencent = [rawProvider isEqual:@"tencent"];
    value.provider = rawProvider;
    value.endpoint = SharedSetting(defaults, @"endpoint", @"");
    value.model = SharedSetting(defaults, @"model", @"");
    if (value.endpoint.length == 0)
        value.endpoint = MSIMEVoiceASRProviderDefaultEndpoint(rawProvider);
    if (value.model.length == 0)
        value.model = MSIMEVoiceASRProviderDefaultModel(rawProvider);
    value.modelPath = SharedSetting(defaults, @"modelPath", @"");
    id polishEnabled = saved[@"polishEnabled"];
    value.polishEnabled =
        [polishEnabled isKindOfClass:[NSNumber class]] || [polishEnabled isKindOfClass:[NSString class]]
            ? [polishEnabled boolValue]
            : NO;
    value.polishEndpoint = SharedSetting(defaults, @"polishEndpoint", MSIMEVoicePolishDefaultEndpoint);
    value.polishModel = SharedSetting(defaults, @"polishModel", MSIMEVoicePolishDefaultModel);
    value.polishPromptID = MSIMEPolishPromptIdentifierOrDefault(SharedSetting(defaults, @"polishPromptID", @""));
    value.polishPromptCustom1 = SharedSetting(defaults, @"polishPromptCustom1", @"");
    value.polishPromptCustom2 = SharedSetting(defaults, @"polishPromptCustom2", @"");
    value.polishPromptCustom3 = SharedSetting(defaults, @"polishPromptCustom3", @"");
    // 存着别的平台的录音后端时，宿主录音用系统默认设备（MSIMEVoiceCaptureDeviceUID），窗口照实显示「自动」。
    id sharedCaptureDevice = [defaults objectForKey:@"MSIMEClientVoiceCaptureDevice"];
    if (!MSIMEVoiceCaptureBackendSupported([defaults objectForKey:@"MSIMEClientVoiceCaptureBackend"]))
        value.captureDevice = @"";
    else
        value.captureDevice = [sharedCaptureDevice isKindOfClass:NSString.class]
            ? sharedCaptureDevice : StringSetting(saved, @"captureDevice", @"");
    value.tokenSlots = MSIMEValidVoiceTokenSlots([defaults objectForKey:@"MSIMEClientVoiceASRTokens"]) ?: @{};
    const BOOL serviceProvider = !readOnlyTencent && MSIMEVoiceASRProviderUsesService(rawProvider);
    // 已选腾讯云时 ASR 参数和 SecretKey 归独立窗口，冻结页不读钥匙串里的 ASR 凭据，更不能在
    // 保存润色或设备时把它写回；腾讯自己的 token 槽位仍留在本地映射里供运行时会话读取。
    NSString *sharedToken = serviceProvider
        ? MSIMEVoiceTokenForProvider(defaults, @"MSIMEClientVoiceASRTokens", rawProvider,
                                     [defaults stringForKey:@"MSIMEClientVoiceASRToken"])
        : @"";
    value.token = readOnlyTencent ? @"" : (sharedToken.length ? sharedToken
        : (serviceProvider && useKeychain ? ReadToken(@"asr", rawProvider, value.endpoint) : @""));
    if (serviceProvider && value.token.length) {
        NSMutableDictionary *slots = [value.tokenSlots mutableCopy];
        slots[rawProvider] = value.token;
        value.tokenSlots = slots;
    }
    NSString *polishProvider = [defaults stringForKey:@"MSIMEClientVoicePolishProvider"] ?: MSIMEVoicePolishDefaultProvider;
    NSString *sharedPolishToken = MSIMEVoiceTokenForProvider(
        defaults, @"MSIMEClientVoicePolishTokens", polishProvider,
        [defaults stringForKey:@"MSIMEClientVoicePolishToken"]);
    value.polishToken = sharedPolishToken.length || !useKeychain
        ? sharedPolishToken : ReadToken(@"polish", polishProvider, value.polishEndpoint);
    return value;
}

+ (instancetype)loadSettings
{
    return [self loadSettingsWithDefaults:NSUserDefaults.standardUserDefaults useKeychain:YES];
}

- (BOOL)validate:(NSError **)error
{
    NSString *message = nil, *scope = MSIMEVoiceProviderRecognitionScope;
    if ([self.provider isEqualToString:@"local"])
    {
        // An installed model directory, which the model installer marks complete by writing msime-model.json last and which runs in the msime-voice-local helper.
        NSString *manifest = [self.modelPath stringByAppendingPathComponent:@"msime-model.json"];
        if (!IsRegularDirectory(self.modelPath) || !IsRegularFile(manifest))
            message = @"请选择已下载的本地语音模型目录。";
    }
    else if ([self.provider isEqualToString:@"tencent"])
    {
        // 已选腾讯云时这个冻结的通用回退页只读识别参数；凭据和识别参数由独立窗口校验并保存。
        // 旧表单里的空地址、空模型不能挡住润色或录音设备的保存。
    }
    else if (![MSIMEVoiceASRProviderIDs() containsObject:self.provider])
        message = @"请选择识别方式。";
    else if ([self.provider isEqualToString:@"doubao"] &&
             (!IsWebSocketEndpoint(self.endpoint) || self.token.length == 0))
        message = @"请填写 WSS 识别地址和 API 密钥。";
    else if (![self.provider isEqualToString:@"doubao"] && MSIMEVoiceASRProviderUsesService(self.provider) &&
             (!IsEndpoint(self.endpoint) || self.model.length == 0 || self.token.length == 0))
        message = @"请填写 HTTPS 识别地址、模型名称和 API 密钥。";
    // The polish check comes last and wins, as it always has; what is new is that the message carries the card it belongs on, so a polish failure no longer prints under the recognition fields as well.
    if (self.polishEnabled &&
        (!IsEndpoint(self.polishEndpoint) || self.polishModel.length == 0 || self.polishToken.length == 0))
    {
        message = @"启用文本整理需要 HTTPS 服务地址、模型名称和 API 密钥。";
        scope = MSIMEVoiceProviderPolishScope;
    }
    if (message)
    {
        if (error)
            *error = Error(message, scope);
        return NO;
    }
    return YES;
}

- (BOOL)saveWithDefaults:(NSUserDefaults *)defaults useKeychain:(BOOL)useKeychain error:(NSError **)error
{
    if (![self validate:error])
        return NO;
    const BOOL readOnlyTencent = [self.provider.lowercaseString isEqual:@"tencent"];
    NSString *previousProvider = [defaults stringForKey:@"MSIMEClientVoiceASRProvider"] ?: @"";
    NSString *previousEndpoint = [defaults stringForKey:@"MSIMEClientVoiceASREndpoint"] ?: @"";
    NSString *polishProvider = [defaults stringForKey:@"MSIMEClientVoicePolishProvider"] ?: MSIMEVoicePolishDefaultProvider;
    NSString *previousPolishEndpoint = [defaults stringForKey:@"MSIMEClientVoicePolishEndpoint"] ?: @"";
    const BOOL serviceProvider = !readOnlyTencent && MSIMEVoiceASRProviderUsesService(self.provider);
    const BOOL changedProvider = previousProvider.length &&
        ![previousProvider.lowercaseString isEqual:self.provider.lowercaseString];
    NSString *previousToken = [self.tokenSlots[previousProvider] isKindOfClass:NSString.class]
        ? self.tokenSlots[previousProvider] : @"";
    const BOOL migratePrevious = !readOnlyTencent && changedProvider &&
        MSIMEVoiceASRProviderUsesService(previousProvider) && previousEndpoint.length && previousToken.length;
    // 腾讯只读识别状态下 ASR 凭据归独立窗口：不写、不迁移、也不按旧地址删除任何 ASR 钥匙串项，
    // 只保存润色密钥。用户主动切到别的服务时仍按原逻辑迁移和写入。
    if (useKeychain)
    {
        if (!readOnlyTencent &&
            ((migratePrevious && !WriteToken(@"asr", previousProvider, previousEndpoint, previousToken, error)) ||
             (serviceProvider && !WriteToken(@"asr", self.provider, self.endpoint, self.token, error))))
            return NO;
        if (!WriteToken(@"polish", polishProvider, self.polishEndpoint, self.polishToken, error))
            return NO;
    }
    // An endpoint edit for the same provider retires that provider's old
    // credential. Switching providers preserves the provider being left.
    if (useKeychain && !readOnlyTencent &&
        MSIMEVoiceProviderShouldDeletePreviousCredential(previousProvider, previousEndpoint,
                                                         self.provider, self.endpoint))
        DeleteToken(@"asr", previousProvider, previousEndpoint);
    if (useKeychain && previousPolishEndpoint.length &&
        ![MSIMEVoiceProviderCredentialAccount(@"polish", polishProvider, previousPolishEndpoint)
            isEqual:MSIMEVoiceProviderCredentialAccount(@"polish", polishProvider, self.polishEndpoint)])
        DeleteToken(@"polish", polishProvider, previousPolishEndpoint);
    NSMutableDictionary *savedInput = [[defaults dictionaryForKey:@"voiceInput"] mutableCopy];
    if (![savedInput isKindOfClass:NSMutableDictionary.class]) savedInput = [NSMutableDictionary dictionary];
    if (readOnlyTencent)
    {
        // 只合并这个页面拥有的润色与设备字段；provider、endpoint、model、modelPath 和 ASR token
        // 都由独立腾讯窗口维护，不能用这里的旧值覆盖。
        savedInput[@"polishEnabled"] = @(self.polishEnabled);
        savedInput[@"polishEndpoint"] = self.polishEndpoint;
        savedInput[@"polishModel"] = self.polishModel;
        savedInput[@"captureDevice"] = self.captureDevice ?: @"";
    }
    else
    {
        savedInput = [@{
            @"provider" : self.provider,
            @"endpoint" : self.endpoint,
            @"model" : self.model,
            @"modelPath" : self.modelPath,
            @"polishEnabled" : @(self.polishEnabled),
            @"polishEndpoint" : self.polishEndpoint,
            @"polishModel" : self.polishModel,
            @"captureDevice" : self.captureDevice ?: @""
        } mutableCopy];
    }
    [defaults setObject:savedInput forKey:@"voiceInput"];
    // What the input method actually reads on the next recording. Driven by the shared key table so a
    // field added to this window cannot be saved into the private dictionary alone.
    NSMutableDictionary *values = [@{
        @"polishEndpoint" : self.polishEndpoint,
        @"polishModel" : self.polishModel,
        @"polishToken" : self.polishToken,
        @"polishPromptID" : self.polishPromptID ?: MSIMEPolishPromptIdentifiers().firstObject,
        @"polishPromptCustom1" : self.polishPromptCustom1 ?: @"",
        @"polishPromptCustom2" : self.polishPromptCustom2 ?: @"",
        @"polishPromptCustom3" : self.polishPromptCustom3 ?: @"",
        @"captureDevice" : self.captureDevice ?: @""
    } mutableCopy];
    if (!readOnlyTencent)
    {
        values[@"provider"] = self.provider;
        values[@"endpoint"] = self.endpoint;
        values[@"model"] = self.model;
        values[@"modelPath"] = self.modelPath;
        values[@"token"] = self.token;
    }
    BOOL writeCaptureDevice = YES;
    NSString *captureBackend = MSIMEVoiceProviderCaptureBackendForSaving(
        [defaults objectForKey:@"MSIMEClientVoiceCaptureBackend"], self.captureDevice, &writeCaptureDevice);
    if (captureBackend)
        [defaults setObject:captureBackend forKey:@"MSIMEClientVoiceCaptureBackend"];
    if (!writeCaptureDevice)
        [values removeObjectForKey:@"captureDevice"];
    NSDictionary<NSString *, NSString *> *sharedKeys = MSIMEVoiceProviderSharedKeys();
    for (NSString *field in values)
        [defaults setObject:values[field] forKey:sharedKeys[field]];
    if (!readOnlyTencent)
        // 基底是磁盘上现在的分槽，不是窗口打开时拍下的 self.tokenSlots：腾讯窗口可能在回退页开着时
        // 写入新的 SecretKey，整份回写旧快照会把它盖掉。只更新当前服务这一格。
        [defaults setObject:MSIMEVoiceProviderTokenSlotsByUpdating(
                                [defaults objectForKey:@"MSIMEClientVoiceASRTokens"], self.provider,
                                self.token, serviceProvider)
                     forKey:@"MSIMEClientVoiceASRTokens"];
    [defaults setObject:MSIMEVoiceProviderTokenSlotsByUpdating(
                            [defaults objectForKey:@"MSIMEClientVoicePolishTokens"], polishProvider,
                            self.polishToken, YES)
                 forKey:@"MSIMEClientVoicePolishTokens"];
    [defaults setBool:self.polishEnabled forKey:@"MSIMEClientVoicePolish"];
    NSDictionary *userInfo = readOnlyTencent
        ? @{MSIMEVoiceProviderSettingsChangedFieldsKey: MSIMEVoiceReadOnlyTencentPreferenceFields()}
        : nil;
    [[NSNotificationCenter defaultCenter] postNotificationName:MSIMEVoiceProviderSettingsDidChangeNotification
                                                        object:self
                                                      userInfo:userInfo];
    return YES;
}

- (BOOL)save:(NSError **)error
{
    return [self saveWithDefaults:NSUserDefaults.standardUserDefaults useKeychain:YES error:error];
}

@end

// The form is a view rather than a window's contents: the same controls are the 语音输入 page of
// the settings window and the contents of the standalone window the input method's toolbar opens.
// Upstream laid it out in absolute coordinates inside a fixed 610x580 window, which is why it could
// only ever be a window.
@interface MetasequoiaVoiceProviderSettingsView () <NSTextFieldDelegate>
@end
@implementation MetasequoiaVoiceProviderSettingsView
{
    NSPopUpButton *_provider;
    NSPopUpButton *_captureDevice;
    NSTextField *_endpoint, *_model, *_modelPath, *_polishEndpoint, *_polishModel, *_polishPrompt;
    NSSecureTextField *_token, *_polishToken;
    NSPopUpButton *_polishPromptID;
    NSSwitch *_polish;
    /// The rows the recognition card shows only for the providers they belong to. A local model has no endpoint, no model name and no key, and a row that is present but grey still takes its height: 本地 Whisper left three dead fields occupying half the card above the one field it does use.
    NSView *_endpointRow, *_modelRow, *_tokenRow, *_modelPathRow;
    /// One message per card, on the card that owns the field it is about.
    NSTextField *_recognitionNotice, *_polishNotice;
    NSString *_loadedProvider;
    /// 回退页当前显示的服务列表。腾讯云只在已选中时作为一个禁用的保留项出现，不进入
    /// 共享目录导出的公开列表，也不能在这个页面保存。
    NSArray<NSString *> *_formProviderIDs;
    NSArray<NSString *> *_formProviderTitles;
    /// 当前存的是腾讯云时，页面保留它但禁止保存；用户换成别的服务后这个标记才解除。
    BOOL _tencentRetained;
    /// The endpoint each key on screen was entered for. A key is stored against the origin it was issued by, so moving the field to another origin leaves it behind, and that is when it has to go.
    NSString *_tokenEndpoint, *_polishTokenEndpoint;
    NSMutableDictionary<NSString *, NSString *> *_tokenDrafts;
    /// The three custom presets' wording, the preset the prompt field's text belongs to, and the override stored against a built-in preset. The field shows one preset at a time and the other two must survive being switched away from, exactly as the per-provider keys do in _tokenDrafts.
    NSMutableDictionary<NSString *, NSString *> *_polishPromptDrafts;
    NSString *_polishPromptSelection;
    /// Set while the controls are being filled from storage, so populating them saves nothing.
    BOOL _loading;
}

/// A message on the card it belongs to, or nothing at all. The window has no separate error style — MSIMEDetailLabel is the one quieter line under a row, and what distinguishes a failure from an aside is its colour.
static void ShowNotice(NSTextField *label, NSString *message, NSColor *color)
{
    label.stringValue = message ?: @"";
    label.textColor = color;
    label.hidden = message.length == 0;
}

- (NSTextField *)fieldLabelled:(NSString *)label secure:(BOOL)secure
{
    NSTextField *field = secure ? [NSSecureTextField new] : [NSTextField new];
    field.accessibilityLabel = label;
    field.delegate = self;
    field.translatesAutoresizingMaskIntoConstraints = NO;
    return field;
}

- (instancetype)initWithFrame:(NSRect)frameRect
{
    self = [super initWithFrame:frameRect];
    if (self == nil)
    {
        return nil;
    }
    self.translatesAutoresizingMaskIntoConstraints = NO;
    _tokenDrafts = [NSMutableDictionary dictionary];

    _provider = [[NSPopUpButton alloc] initWithFrame:NSZeroRect pullsDown:NO];
    _provider.accessibilityLabel = @"识别方式";
    [_provider addItemsWithTitles:MSIMEVoiceASRProviderTitles()];
    _provider.target = self;
    _provider.action = @selector(providerChanged:);
    _endpoint = [self fieldLabelled:@"识别服务地址" secure:NO];
    _model = [self fieldLabelled:@"识别模型" secure:NO];
    _token = (NSSecureTextField *)[self fieldLabelled:@"API 密钥" secure:YES];
    _modelPath = [self fieldLabelled:@"本地模型" secure:NO];
    NSButton *browse = [NSButton buttonWithTitle:@"选择…" target:self action:@selector(browse:)];
    NSStackView *modelPathRow = [NSStackView stackViewWithViews:@[ _modelPath, browse ]];
    modelPathRow.orientation = NSUserInterfaceLayoutOrientationHorizontal;
    modelPathRow.spacing = 8.0;
    _captureDevice = [[NSPopUpButton alloc] initWithFrame:NSZeroRect pullsDown:NO];
    _captureDevice.accessibilityLabel = @"录音设备";
    _captureDevice.target = self;
    _captureDevice.action = @selector(commit:);
    _polish = MSIMESettingSwitch(self, @selector(polishChanged:), @"识别后整理文本");
    _polishEndpoint = [self fieldLabelled:@"整理服务地址" secure:NO];
    _polishModel = [self fieldLabelled:@"整理模型" secure:NO];
    _polishToken = (NSSecureTextField *)[self fieldLabelled:@"整理 API 密钥" secure:YES];
    _polishPromptID = [[NSPopUpButton alloc] initWithFrame:NSZeroRect pullsDown:NO];
    _polishPromptID.accessibilityLabel = @"整理方案";
    [_polishPromptID addItemsWithTitles:MSIMEPolishPromptTitles()];
    _polishPromptID.target = self;
    _polishPromptID.action = @selector(polishPromptIDChanged:);
    _polishPrompt = [self fieldLabelled:@"整理提示词" secure:NO];

    _recognitionNotice = MSIMEDetailLabel(@"");
    _recognitionNotice.accessibilityLabel = @"语音设置状态";
    _recognitionNotice.hidden = YES;
    _polishNotice = MSIMEDetailLabel(@"");
    _polishNotice.accessibilityLabel = @"文本整理状态";
    _polishNotice.hidden = YES;

    _endpointRow = MSIMEPreferenceRow(@"服务地址", _endpoint);
    _modelRow = MSIMEPreferenceRow(@"识别模型", _model);
    _tokenRow = MSIMEPreferenceRow(@"API 密钥", _token);
    _modelPathRow = MSIMEPreferenceRow(@"本地模型", modelPathRow);
    NSBox *recognitionCard = MSIMECardWithViews(@[
        MSIMEPreferenceRow(@"识别方式", _provider),
        _endpointRow,
        _modelRow,
        _tokenRow,
        _modelPathRow,
        MSIMEPreferenceRow(@"录音设备", _captureDevice),
        _recognitionNotice,
    ], 0.0);
    recognitionCard.accessibilityLabel = @"语音识别卡片";
    NSBox *polishCard = MSIMECardWithViews(@[
        MSIMESwitchRow(@"识别后整理文本", _polish, @"会把本次转写的文本发送到下面的服务"),
        MSIMEPreferenceRow(@"服务地址", _polishEndpoint),
        MSIMEPreferenceRow(@"整理模型", _polishModel),
        MSIMEPreferenceRow(@"API 密钥", _polishToken),
        MSIMEPreferenceRow(@"整理方案", _polishPromptID),
        MSIMEPreferenceRowWithDetail(@"整理提示词", @"留空使用所选方案自带的提示词；选中自定义方案时，这里写的内容保存在该方案里。",
                                     _polishPrompt),
        _polishNotice,
    ], 0.0);
    polishCard.accessibilityLabel = @"文本整理卡片";

    NSTextField *hint = [NSTextField
        wrappingLabelWithString:@"Control+Option+V 开始/结束，Esc "
                                @"取消。云端识别会发送本次录音；本地识别使用所选模型。密钥保存在系统钥匙串中。"];
    hint.font = [NSFont systemFontOfSize:11.0];
    hint.textColor = NSColor.secondaryLabelColor;

    NSStackView *stack = [NSStackView stackViewWithViews:@[
        MSIMESectionLabel(@"语音识别"), recognitionCard,
        MSIMESectionLabel(@"文本整理"), polishCard,
        hint,
    ]];
    stack.orientation = NSUserInterfaceLayoutOrientationVertical;
    stack.alignment = NSLayoutAttributeLeading;
    stack.distribution = NSStackViewDistributionFill;
    stack.spacing = 10.0;
    stack.translatesAutoresizingMaskIntoConstraints = NO;
    [self addSubview:stack];
    for (NSView *view in stack.arrangedSubviews)
    {
        [view.widthAnchor constraintEqualToAnchor:stack.widthAnchor].active = YES;
    }
    [NSLayoutConstraint activateConstraints:@[
        [stack.leadingAnchor constraintEqualToAnchor:self.leadingAnchor],
        [stack.trailingAnchor constraintEqualToAnchor:self.trailingAnchor],
        [stack.topAnchor constraintEqualToAnchor:self.topAnchor],
        [stack.bottomAnchor constraintEqualToAnchor:self.bottomAnchor],
    ]];
    [self reloadSettings];
    return self;
}

- (void)reloadSettings
{
    _loading = YES;
    MetasequoiaVoiceProviderSettings *value = [MetasequoiaVoiceProviderSettings loadSettings];
    NSMutableArray<NSString *> *providerIDs = [MSIMEVoiceASRProviderIDs() mutableCopy];
    NSMutableArray<NSString *> *providerTitles = [MSIMEVoiceASRProviderTitles() mutableCopy];
    if ([value.provider isEqual:@"tencent"])
    {
        NSUInteger index = [providerIDs indexOfObject:@"custom"];
        if (index == NSNotFound) index = providerIDs.count > 2 ? providerIDs.count - 2 : 0;
        [providerIDs insertObject:@"tencent" atIndex:index];
        [providerTitles insertObject:@"腾讯云 · 混元（请在「腾讯云语音识别…」中设置）" atIndex:index];
    }
    _formProviderIDs = [providerIDs copy];
    _formProviderTitles = [providerTitles copy];
    _tencentRetained = [value.provider isEqual:@"tencent"];
    [_provider removeAllItems];
    [_provider addItemsWithTitles:_formProviderTitles];
    for (NSUInteger index = 0; index < _formProviderIDs.count; ++index)
        _provider.itemArray[index].enabled = ![_formProviderIDs[index] isEqual:@"tencent"];
    NSUInteger providerIndex = [_formProviderIDs indexOfObject:value.provider];
    [_provider selectItemAtIndex:providerIndex == NSNotFound ? 0 : providerIndex];
    _endpoint.stringValue = value.endpoint;
    _model.stringValue = value.model;
    _token.stringValue = value.token;
    _loadedProvider = value.provider;
    _tokenEndpoint = [value.endpoint copy];
    _polishTokenEndpoint = [value.polishEndpoint copy];
    _tokenDrafts = [value.tokenSlots mutableCopy] ?: [NSMutableDictionary dictionary];
    if (MSIMEVoiceASRProviderUsesService(_loadedProvider))
    {
        _tokenDrafts[_loadedProvider] = value.token ?: @"";
    }
    _modelPath.stringValue = value.modelPath;
    [_captureDevice removeAllItems];
    NSMenuItem *automatic = [[NSMenuItem alloc] initWithTitle:@"系统默认" action:nil keyEquivalent:@""];
    automatic.representedObject = @"";
    [_captureDevice.menu addItem:automatic];
    BOOL foundCaptureDevice = value.captureDevice.length == 0;
    for (NSDictionary *device in MSIMEListVoiceCaptureDevices())
    {
        NSString *uid = device[@"uid"], *name = device[@"name"];
        NSString *title =
            [device[@"default"] boolValue] ? [NSString stringWithFormat:@"%@（当前系统默认）", name] : name;
        NSMenuItem *item = [[NSMenuItem alloc] initWithTitle:title action:nil keyEquivalent:@""];
        item.representedObject = uid;
        [_captureDevice.menu addItem:item];
        if ([uid isEqual:value.captureDevice])
        {
            [_captureDevice selectItem:item];
            foundCaptureDevice = YES;
        }
    }
    if (!foundCaptureDevice)
    {
        NSMenuItem *unavailable =
            [[NSMenuItem alloc] initWithTitle:@"已保存的录音设备（当前不可用）" action:nil keyEquivalent:@""];
        unavailable.representedObject = value.captureDevice;
        [_captureDevice.menu addItem:unavailable];
        [_captureDevice selectItem:unavailable];
    }
    else if (value.captureDevice.length == 0)
    {
        [_captureDevice selectItem:automatic];
    }
    _polish.state = value.polishEnabled ? NSControlStateValueOn : NSControlStateValueOff;
    _polishEndpoint.stringValue = value.polishEndpoint;
    _polishModel.stringValue = value.polishModel;
    _polishToken.stringValue = value.polishToken;
    [_polishPromptID selectItemAtIndex:(NSInteger)[MSIMEPolishPromptIdentifiers() indexOfObject:value.polishPromptID]];
    _polishPromptDrafts = [@{
        @"custom_1" : value.polishPromptCustom1 ?: @"",
        @"custom_2" : value.polishPromptCustom2 ?: @"",
        @"custom_3" : value.polishPromptCustom3 ?: @""
    } mutableCopy];
    _polishPromptSelection = [value.polishPromptID copy];
    _polishPrompt.stringValue = [self polishPromptForPreset:value.polishPromptID];
    [self updateEnabled:nil];
    ShowNotice(_recognitionNotice, nil, NSColor.systemRedColor);
    ShowNotice(_polishNotice, nil, NSColor.systemRedColor);
    if ([value.provider isEqual:@"tencent"])
        ShowNotice(_recognitionNotice, @"腾讯云凭据请使用输入法菜单的「腾讯云语音识别…」设置。",
                   NSColor.secondaryLabelColor);
    _loading = NO;
}

/// What the prompt field shows for a preset: a custom preset's own slot, and nothing for a built-in one, whose wording is not editable. An empty slot tells the recogniser to use the built-in default.
- (NSString *)polishPromptForPreset:(NSString *)identifier
{
    return _polishPromptDrafts[identifier ?: @""] ?: @"";
}

/// Selecting another preset puts that preset's wording in the field rather than leaving the previous one there under a new name, and keeps what was in the field for the preset being left.
- (void)polishPromptIDChanged:(id)sender
{
    (void)sender;
    [self retainEditedPolishPrompt];
    NSString *identifier = MSIMEPolishPromptIdentifierForIndex(_polishPromptID.indexOfSelectedItem);
    _polishPrompt.stringValue = [self polishPromptForPreset:identifier];
    _polishPromptSelection = [identifier copy];
    [self updateEnabled:nil];
    [self commit:nil];
}

/// Keeps what is in the prompt field against the preset that is currently selected, so that a preset returned to still reads what was written into it.
- (void)retainEditedPolishPrompt
{
    if (_polishPromptDrafts[_polishPromptSelection ?: @""] != nil)
        _polishPromptDrafts[_polishPromptSelection] = _polishPrompt.stringValue ?: @"";
}

- (void)providerChanged:(id)sender
{
    (void)sender;
    if (MSIMEVoiceASRProviderUsesService(_loadedProvider))
    {
        _tokenDrafts[_loadedProvider] = _token.stringValue ?: @"";
    }
    NSArray *providerIDs = _formProviderIDs ?: MSIMEVoiceASRProviderIDs();
    NSUInteger index = MIN((NSUInteger)_provider.indexOfSelectedItem, providerIDs.count - 1);
    NSString *provider = providerIDs[index];
    const BOOL leavingTencent = [_loadedProvider isEqualToString:@"tencent"];
    _tencentRetained = NO;
    // 离开腾讯云时不能把它的固定 wss 地址或模型带给下一个服务；腾讯的默认值不在公开的
    // 回退服务表里，靠 ProviderValues 识别不出来。
    _endpoint.stringValue = leavingTencent
        ? MSIMEVoiceASRProviderDefaultEndpoint(provider)
        : MSIMEVoiceProviderValueAfterSelection(_endpoint.stringValue,
              MSIMEVoiceASRProviderDefaultEndpoint(provider), ProviderValues(@"endpoint"));
    _model.stringValue = leavingTencent
        ? MSIMEVoiceASRProviderDefaultModel(provider)
        : MSIMEVoiceProviderValueAfterSelection(_model.stringValue,
              MSIMEVoiceASRProviderDefaultModel(provider), ProviderValues(@"model"));
    id draft = _tokenDrafts[provider];
    _token.stringValue = MSIMEVoiceASRProviderUsesService(provider)
        ? ([draft isKindOfClass:NSString.class] ? draft : ReadToken(@"asr", provider, _endpoint.stringValue))
        : @"";
    _loadedProvider = provider;
    _tokenEndpoint = [_endpoint.stringValue copy];
    [self updateEnabled:nil];
    [self commit:nil];
}

- (void)polishChanged:(id)sender
{
    [self updateEnabled:sender];
    [self commit:sender];
}

/// The recognition card takes the shape of the provider that is selected: a local model has no service address, no model name and no key, and a cloud provider has no model file. Rows that do not apply are taken out of the card rather than greyed out inside it — 本地 Whisper used to leave three dead fields occupying more of the card than the one field it uses. The same thing is done a page away, where 全拼 / 双拼 / 五笔 each build a card and only the selected scheme's is shown.
///
/// The polish fields are still greyed rather than hidden: they say what the text would be sent to, and that is worth reading with the switch off.
- (void)updateEnabled:(id)sender
{
    (void)sender;
    NSArray *providerIDs = _formProviderIDs ?: MSIMEVoiceASRProviderIDs();
    NSString *provider = providerIDs[MIN((NSUInteger)_provider.indexOfSelectedItem, providerIDs.count - 1)];
    BOOL service = MSIMEVoiceASRProviderUsesService(provider);
    BOOL tencent = [provider isEqualToString:@"tencent"];
    _endpointRow.hidden = !service;
    // Doubao's model is fixed by the endpoint it is reached through, so there is nothing to name.
    _modelRow.hidden = !service || [provider isEqualToString:@"doubao"];
    _tokenRow.hidden = !service;
    _modelPathRow.hidden = ![provider isEqualToString:@"local"];
    _endpoint.enabled = service && !tencent;
    _model.enabled = service && ![provider isEqualToString:@"doubao"] && !tencent;
    _token.enabled = service && !tencent;
    BOOL polish = _polish.state == NSControlStateValueOn;
    _polishEndpoint.enabled = polish;
    _polishModel.enabled = polish;
    _polishToken.enabled = polish;
    _polishPromptID.enabled = polish;
    // Only a custom preset has wording of its own to edit.
    _polishPrompt.enabled = polish && _polishPromptDrafts[_polishPromptSelection ?: @""] != nil;
}

/// The warning that has to come before the key is cleared, not after it: a key belongs to the service that issued it, so an address that moves to another host leaves it behind. This used to happen from -controlTextDidChange:, which cleared the key on the first keystroke of an edit that had not been made yet and never said that it had.
- (void)controlTextDidChange:(NSNotification *)notification
{
    if (notification.object == _endpoint && _token.stringValue.length > 0)
        ShowNotice(_recognitionNotice, @"改完服务地址后，为原地址保存的 API 密钥会被清除，需要重新填写。",
                   NSColor.secondaryLabelColor);
    if (notification.object == _polishEndpoint && _polishToken.stringValue.length > 0)
        ShowNotice(_polishNotice, @"改完服务地址后，为原地址保存的 API 密钥会被清除，需要重新填写。",
                   NSColor.secondaryLabelColor);
}

// Everything is stored as soon as it is set: a popup or a switch the moment it changes, a field
// when it loses focus — which is also when a key reaches the keychain, rather than on every
// keystroke. Upstream collected the whole form behind a 保存 button, so a change made and not
// confirmed was discarded without a word when the window went away.
- (void)controlTextDidEndEditing:(NSNotification *)notification
{
    if (notification.object == _polishPrompt) [self retainEditedPolishPrompt];
    NSString *cleared = nil;
    if (notification.object == _endpoint && [self clearTokenForMovedEndpoint]) cleared = @"recognition";
    if (notification.object == _polishEndpoint && [self clearPolishTokenForMovedEndpoint]) cleared = @"polish";
    [self commit:nil];
    // After the save, because -commit: is what puts a validation failure on these labels and a cleared key is the more useful of the two things to read.
    if ([cleared isEqual:@"recognition"])
        ShowNotice(_recognitionNotice, @"服务地址已更改，原 API 密钥已清除，请重新填写。", NSColor.secondaryLabelColor);
    else if ([cleared isEqual:@"polish"])
        ShowNotice(_polishNotice, @"服务地址已更改，原 API 密钥已清除，请重新填写。", NSColor.secondaryLabelColor);
}

/// Clears the recognition key when the address it was entered for no longer names the same service, and says whether it did. A path is not part of a credential's origin — see MSIMEVoiceProviderCredentialAccount — so moving between two paths of one host keeps the key.
- (BOOL)clearTokenForMovedEndpoint
{
    NSArray *providerIDs = _formProviderIDs ?: MSIMEVoiceASRProviderIDs();
    NSString *provider = providerIDs[MIN((NSUInteger)_provider.indexOfSelectedItem, providerIDs.count - 1)];
    const BOOL moved = ![MSIMEVoiceProviderCredentialAccount(@"asr", provider, _tokenEndpoint ?: @"")
        isEqual:MSIMEVoiceProviderCredentialAccount(@"asr", provider, _endpoint.stringValue)];
    _tokenEndpoint = [_endpoint.stringValue copy];
    if (!moved || _token.stringValue.length == 0) return NO;
    _token.stringValue = @"";
    _tokenDrafts[provider] = @"";
    return YES;
}

/// The same for the polish key, which is stored against the polish provider and its own address.
- (BOOL)clearPolishTokenForMovedEndpoint
{
    NSString *provider =
        [NSUserDefaults.standardUserDefaults stringForKey:@"MSIMEClientVoicePolishProvider"] ?: MSIMEVoicePolishDefaultProvider;
    const BOOL moved = ![MSIMEVoiceProviderCredentialAccount(@"polish", provider, _polishTokenEndpoint ?: @"")
        isEqual:MSIMEVoiceProviderCredentialAccount(@"polish", provider, _polishEndpoint.stringValue)];
    _polishTokenEndpoint = [_polishEndpoint.stringValue copy];
    if (!moved || _polishToken.stringValue.length == 0) return NO;
    _polishToken.stringValue = @"";
    return YES;
}

- (void)commit:(id)sender
{
    (void)sender;
    if (_loading)
    {
        return;
    }
    MetasequoiaVoiceProviderSettings *value = [MetasequoiaVoiceProviderSettings new];
    NSArray *providerIDs = _formProviderIDs ?: MSIMEVoiceASRProviderIDs();
    value.provider = providerIDs[MIN((NSUInteger)_provider.indexOfSelectedItem, providerIDs.count - 1)];
    // 已选腾讯云时识别方式和识别参数是只读的：保存仍走同一入口，但 save: 只拥有润色与录音
    // 设备字段，不写 ASR、腾讯凭据或钥匙串。这里不再提前 return，否则改润色或麦克风也存不下。
    value.endpoint = _endpoint.stringValue;
    value.model = _model.stringValue;
    value.token = _token.stringValue;
    if ([value.provider isEqualToString:@"tencent"])
    {
        // 腾讯的 ASR 槽位归独立窗口；这里保留载入的槽位，用户随后切到别的服务时不能把它丢掉。
    }
    else if (MSIMEVoiceASRProviderUsesService(value.provider))
    {
        _tokenDrafts[value.provider] = value.token ?: @"";
    }
    else
    {
        [_tokenDrafts removeObjectForKey:value.provider];
    }
    value.tokenSlots = [_tokenDrafts copy];
    value.modelPath = _modelPath.stringValue;
    value.polishEnabled = _polish.state == NSControlStateValueOn;
    value.polishEndpoint = _polishEndpoint.stringValue;
    value.polishModel = _polishModel.stringValue;
    value.polishToken = _polishToken.stringValue;
    [self retainEditedPolishPrompt];
    value.polishPromptID = MSIMEPolishPromptIdentifierForIndex(_polishPromptID.indexOfSelectedItem);
    value.polishPromptCustom1 = _polishPromptDrafts[@"custom_1"] ?: @"";
    value.polishPromptCustom2 = _polishPromptDrafts[@"custom_2"] ?: @"";
    value.polishPromptCustom3 = _polishPromptDrafts[@"custom_3"] ?: @"";
    id captureDevice = _captureDevice.selectedItem.representedObject;
    value.captureDevice = [captureDevice isKindOfClass:NSString.class] ? captureDevice : @"";
    NSError *error = nil;
    const BOOL saved = [value save:&error];
    NSString *message = saved ? nil : (error.localizedDescription ?: @"设置未能保存。");
    NSString *scope = error.userInfo[MSIMEVoiceProviderErrorScopeKey] ?: MSIMEVoiceProviderRecognitionScope;
    ShowNotice(_recognitionNotice, [scope isEqual:MSIMEVoiceProviderRecognitionScope] ? message : nil,
               NSColor.systemRedColor);
    ShowNotice(_polishNotice, [scope isEqual:MSIMEVoiceProviderPolishScope] ? message : nil, NSColor.systemRedColor);
}

- (void)browse:(id)sender
{
    (void)sender;
    NSOpenPanel *panel = [NSOpenPanel openPanel];
    panel.canChooseDirectories = YES;
    panel.canChooseFiles = NO;
    panel.allowsMultipleSelection = NO;
    __weak MetasequoiaVoiceProviderSettingsView *weakSelf = self;
    [panel beginSheetModalForWindow:self.window
                  completionHandler:^(NSModalResponse response) {
                    if (response != NSModalResponseOK) return;
                    MetasequoiaVoiceProviderSettingsView *strongSelf = weakSelf;
                    strongSelf->_modelPath.stringValue = panel.URL.path;
                    [strongSelf commit:nil];
                  }];
}
@end

@implementation MetasequoiaVoiceProviderSettingsWindow
{
    MetasequoiaVoiceProviderSettingsView *_form;
}
+ (instancetype)sharedController
{
    static MetasequoiaVoiceProviderSettingsWindow *window;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
      window = [self new];
    });
    return window;
}
- (instancetype)init
{
    NSWindow *window = [[NSWindow alloc] initWithContentRect:NSMakeRect(0, 0, 620, 560)
                                                   styleMask:NSWindowStyleMaskTitled | NSWindowStyleMaskClosable |
                                                             NSWindowStyleMaskResizable
                                                     backing:NSBackingStoreBuffered
                                                       defer:NO];
    self = [super initWithWindow:window];
    if (self)
    {
        window.title = @"语音输入设置";
        window.releasedWhenClosed = NO;
        _form = [[MetasequoiaVoiceProviderSettingsView alloc] initWithFrame:NSZeroRect];
        [window.contentView addSubview:_form];
        [NSLayoutConstraint activateConstraints:@[
            [_form.leadingAnchor constraintEqualToAnchor:window.contentView.leadingAnchor constant:20.0],
            [_form.trailingAnchor constraintEqualToAnchor:window.contentView.trailingAnchor constant:-20.0],
            [_form.topAnchor constraintEqualToAnchor:window.contentView.topAnchor constant:20.0],
            [_form.bottomAnchor constraintLessThanOrEqualToAnchor:window.contentView.bottomAnchor constant:-20.0],
        ]];
        [window center];
    }
    return self;
}
- (void)showAndActivate
{
    [_form reloadSettings];
    [self showWindow:nil];
    MSIMEPresentWindow(self.window);
}
@end
