#import "TencentVoiceSettingsWindow.h"
#import "TencentVoiceProtocol.h"
#import "VoiceProviderSettings.h"
#import "../core/PreferenceEditsSave.h"
#import "../core/SharedVoicePreferences.h"
#import "../core/WindowPresentation.h"
#include "msime_client.h"
#include "../../../common/HostApiString.h"
#include <cstring>

namespace {
NSString *VoiceText(id value) {
    return [value isKindOfClass:NSString.class] ? value : @"";
}

// 与 Rust `str::trim` 相同的 Unicode White_Space 集合。Foundation 的 whitespaceAndNewline 还
// 包含 U+200B，直接用它会让带零宽空格的凭据通过设置页校验、却永远签不出地址。
NSCharacterSet *RustTrimmedWhitespace(void) {
    static NSCharacterSet *set;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSMutableCharacterSet *value = [NSMutableCharacterSet new];
        [value addCharactersInRange:NSMakeRange(0x09, 5)]; // 0x09-0x0D
        [value addCharactersInString:@" \u0085\u00A0\u1680"];
        [value addCharactersInRange:NSMakeRange(0x2000, 0x0B)]; // 0x2000-0x200A
        [value addCharactersInString:@"\u2028\u2029\u202F\u205F\u3000"];
        set = [value copy];
    });
    return set;
}

NSString *TrimmedVoiceText(id value) {
    return [VoiceText(value) stringByTrimmingCharactersInSet:RustTrimmedWhitespace()] ?: @"";
}

BOOL AllAsterisks(NSString *value) {
    if (!value.length) return NO;
    return [value stringByTrimmingCharactersInSet:
        [NSCharacterSet characterSetWithCharactersInString:@"*"]].length == 0;
}

BOOL SecretKeyLooksUsable(NSString *value) {
    if (!value.length) return YES; // 留空表示删除，由保存流程明确处理。
    return value.length <= 8192 && [value canBeConvertedToEncoding:NSASCIIStringEncoding] &&
        [value rangeOfCharacterFromSet:NSCharacterSet.controlCharacterSet].location == NSNotFound &&
        ![value hasPrefix:@"<"] && !AllAsterisks(value);
}

BOOL AppIDLooksUsable(NSString *value) {
    NSCharacterSet *asciiDigits =
        [NSCharacterSet characterSetWithCharactersInString:@"0123456789"];
    return !value.length || (value.length <= 64 &&
        [value rangeOfCharacterFromSet:asciiDigits.invertedSet].location == NSNotFound);
}

BOOL SecretIDLooksUsable(NSString *value) {
    if (!value.length) return YES;
    NSCharacterSet *allowed =
        [NSCharacterSet characterSetWithCharactersInString:@"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789_-"];
    return value.length <= 256 &&
        [value rangeOfCharacterFromSet:allowed.invertedSet].location == NSNotFound;
}

// 与共享 Rust 的 valid_tencent_model 相同：最多 128 个 ASCII 字节，只允许字母、数字、点、
// 下划线和短横线；空值表示回退目录默认模型。
BOOL ModelLooksUsable(NSString *value) {
    if (!value.length) return YES;
    if (![value canBeConvertedToEncoding:NSASCIIStringEncoding] ||
        [value lengthOfBytesUsingEncoding:NSASCIIStringEncoding] > 128) return NO;
    NSCharacterSet *allowed =
        [NSCharacterSet characterSetWithCharactersInString:@"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789._-"];
    return [value rangeOfCharacterFromSet:allowed.invertedSet].location == NSNotFound;
}

// 通过共享的换服务补丁得到腾讯槽位。当前服务的 token 原样保留在分槽里，新的 SecretKey
// 只是覆盖 `tokens["tencent"]`；补丁返回的 tokens 再整体写回，其他服务的槽位不受影响。
NSDictionary *TencentProviderPatch(NSDictionary *voice, NSString *secretKey) {
    NSString *currentProvider = VoiceText(voice[@"asr_provider"]);
    NSDictionary *validSlots = MSIMEValidVoiceTokenSlots(voice[@"asr_tokens"]) ?: @{};
    NSMutableDictionary *tokens = [validSlots mutableCopy];
    NSString *currentToken = @"";
    if ([currentProvider isEqual:@"tencent"]) {
        currentToken = secretKey;
    } else if ([tokens[currentProvider] isKindOfClass:NSString.class]) {
        currentToken = tokens[currentProvider];
    } else {
        currentToken = VoiceText(voice[@"asr_token"]);
    }
    if (secretKey.length) tokens[@"tencent"] = secretKey;
    else [tokens removeObjectForKey:@"tencent"];
    NSDictionary *request = @{@"service" : @"voice.asr", @"provider" : @"tencent", @"current" : @{
        @"provider" : currentProvider,
        @"endpoint" : VoiceText(voice[@"asr_endpoint"]),
        @"model" : VoiceText(voice[@"asr_model"]),
        @"token" : currentToken,
        @"tokens" : tokens,
    }};
    NSData *body = [NSJSONSerialization dataWithJSONObject:request options:0 error:nil];
    if (!body) return nil;
    auto raw = msime::host_api::own_string(msime_client_voice_provider_update(
        static_cast<const uint8_t *>(body.bytes), body.length));
    id envelope = raw ? [NSJSONSerialization JSONObjectWithData:
        [NSData dataWithBytes:raw.get() length:std::strlen(raw.get())] options:0 error:nil] : nil;
    NSDictionary *value = msime::voice::MSIMETencentEnvelopeValue(envelope);
    id provider = value[@"provider"];
    id token = value[@"token"];
    id returnedTokens = value[@"tokens"];
    id endpoint = value[@"endpoint"];
    id model = value[@"model"];
    if (![provider isEqual:@"tencent"] || ![token isKindOfClass:NSString.class] ||
        ![returnedTokens isKindOfClass:NSDictionary.class] ||
        (endpoint && ![endpoint isKindOfClass:NSString.class]) ||
        (model && ![model isKindOfClass:NSString.class]))
        return nil;
    NSDictionary *slots = MSIMEValidVoiceTokenSlots(returnedTokens);
    if (!slots || slots.count != ((NSDictionary *)returnedTokens).count) return nil;
    NSMutableDictionary *patch = [@{@"provider" : provider, @"token" : token, @"tokens" : slots} mutableCopy];
    if (endpoint) patch[@"endpoint"] = endpoint;
    if (model) patch[@"model"] = model;
    return [patch copy];
}

// CAS 重试时在最新偏好上重算补丁。edits 是 AppID、SecretID、SecretKey 和模型；空串表示删除
// 腾讯自己的字段。模型由下拉框选择，和其他字段一起在最新快照上写回。
NSDictionary *TencentPreferencesApplying(NSDictionary *preferences, NSDictionary *edits) {
    NSString *appID = TrimmedVoiceText(edits[@"app_id"]);
    NSString *secretID = TrimmedVoiceText(edits[@"secret_id"]);
    NSString *secretKey = TrimmedVoiceText(edits[@"token"]);
    NSString *model = TrimmedVoiceText(edits[@"model"]);
    if (!AppIDLooksUsable(appID) || !SecretIDLooksUsable(secretID) ||
        !SecretKeyLooksUsable(secretKey) || !ModelLooksUsable(model)) return nil;
    NSDictionary *voice = [preferences[@"voice_input"] isKindOfClass:NSDictionary.class]
        ? preferences[@"voice_input"] : @{};
    NSDictionary *patch = TencentProviderPatch(voice, secretKey);
    if (!patch) return nil;
    NSMutableDictionary *next = [preferences mutableCopy] ?: [NSMutableDictionary dictionary];
    NSMutableDictionary *voiceNext = [voice mutableCopy] ?: [NSMutableDictionary dictionary];
    voiceNext[@"asr_provider"] = @"tencent";
    voiceNext[@"asr_token"] = patch[@"token"] ?: @"";
    voiceNext[@"asr_tokens"] = patch[@"tokens"] ?: @{};
    if ([patch[@"endpoint"] isKindOfClass:NSString.class]) voiceNext[@"asr_endpoint"] = patch[@"endpoint"];
    // 测试连接和保存使用下拉框里同一个模型。共享补丁省略模型时表示保留原值；用户有自定义
    // 模型时这里显式写回选中的那一项，不会被目录默认值悄悄替换。
    if (model.length) voiceNext[@"asr_model"] = model;
    else if ([patch[@"model"] isKindOfClass:NSString.class]) voiceNext[@"asr_model"] = patch[@"model"];
    if (appID.length) voiceNext[@"tencent_app_id"] = appID;
    else [voiceNext removeObjectForKey:@"tencent_app_id"];
    if (secretID.length) voiceNext[@"tencent_secret_id"] = secretID;
    else [voiceNext removeObjectForKey:@"tencent_secret_id"];
    next[@"voice_input"] = voiceNext;
    return next;
}
}

@interface MSIMETencentVoiceSettingsWindow () <NSWindowDelegate>
@end

@implementation MSIMETencentVoiceSettingsWindow {
    NSString *_directory;
    NSDictionary *_snapshot;
    NSTextField *_appID, *_secretID;
    NSPopUpButton *_model;
    NSSecureTextField *_secretKey;
    NSButton *_test, *_save, *_other;
    NSTextField *_status;
    BOOL _busy;
    BOOL _saving;
    BOOL _pendingClose;
    NSString *_loadedModelTitle;
    NSUInteger _generation;
}

+ (void)showForDirectory:(NSString *)directory {
    if (![directory isKindOfClass:NSString.class] || !directory.isAbsolutePath) return;
    static MSIMETencentVoiceSettingsWindow *controller;
    if (!controller) controller = [[self alloc] initWithWindow:nil];
    if (controller->_busy && ![controller->_directory isEqual:directory]) return;
    controller->_directory = [directory copy];
    if (!controller.window) [controller loadWindow];
    [controller showWindow:nil];
    MSIMEPresentWindow(controller.window);
    if (!controller->_busy) [controller reload];
}

- (void)loadWindow {
    NSWindow *window = [[NSWindow alloc] initWithContentRect:NSMakeRect(0, 0, 500, 275)
        styleMask:NSWindowStyleMaskTitled | NSWindowStyleMaskClosable
          backing:NSBackingStoreBuffered defer:NO];
    window.title = @"腾讯云语音识别";
    window.releasedWhenClosed = NO;
    window.delegate = self;
    self.window = window;

    _appID = [NSTextField textFieldWithString:@""];
    _appID.placeholderString = @"账号中心 AppID";
    _secretID = [NSTextField textFieldWithString:@""];
    _secretID.placeholderString = @"API 密钥 SecretId";
    _secretKey = [[NSSecureTextField alloc] initWithFrame:NSZeroRect];
    _secretKey.placeholderString = @"API 密钥 SecretKey";
    _model = [[NSPopUpButton alloc] initWithFrame:NSZeroRect pullsDown:NO];
    _model.accessibilityLabel = @"识别模型";
    for (NSTextField *field in @[_appID, _secretID, _secretKey]) {
        field.translatesAutoresizingMaskIntoConstraints = NO;
        [field.widthAnchor constraintEqualToConstant:300].active = YES;
    }
    _model.translatesAutoresizingMaskIntoConstraints = NO;
    [_model.widthAnchor constraintEqualToConstant:300].active = YES;

    NSButton *help = [NSButton buttonWithTitle:@"?" target:self action:@selector(showHelp:)];
    help.bezelStyle = NSBezelStyleCircular;
    help.controlSize = NSControlSizeSmall;
    help.toolTip = @"腾讯云凭据与本机存储说明";
    NSTextField *title = [NSTextField labelWithString:@"腾讯云 · 混元"];
    title.font = [NSFont systemFontOfSize:15 weight:NSFontWeightSemibold];
    NSStackView *header = [NSStackView stackViewWithViews:@[title, help]];
    header.orientation = NSUserInterfaceLayoutOrientationHorizontal;
    header.alignment = NSLayoutAttributeCenterY;
    header.spacing = 6;

    NSGridView *grid = [NSGridView gridViewWithViews:@[
        @[[NSTextField labelWithString:@"AppID"], _appID],
        @[[NSTextField labelWithString:@"SecretID"], _secretID],
        @[[NSTextField labelWithString:@"SecretKey"], _secretKey],
        @[[NSTextField labelWithString:@"模型"], _model],
    ]];
    grid.rowSpacing = 12;

    _test = [NSButton buttonWithTitle:@"测试连接" target:self action:@selector(testConnection:)];
    _save = [NSButton buttonWithTitle:@"保存并使用" target:self action:@selector(save:)];
    _save.keyEquivalent = @"\r";
    _other = [NSButton buttonWithTitle:@"其他语音设置…" target:self action:@selector(showOtherSettings:)];
    NSStackView *actions = [NSStackView stackViewWithViews:@[_test, _save, _other]];
    actions.orientation = NSUserInterfaceLayoutOrientationHorizontal;
    actions.spacing = 8;
    _status = [NSTextField wrappingLabelWithString:@""];
    _status.textColor = NSColor.secondaryLabelColor;

    NSStackView *stack = [NSStackView stackViewWithViews:@[header, grid, actions, _status]];
    stack.orientation = NSUserInterfaceLayoutOrientationVertical;
    stack.alignment = NSLayoutAttributeLeading;
    stack.spacing = 18;
    stack.translatesAutoresizingMaskIntoConstraints = NO;
    [window.contentView addSubview:stack];
    [NSLayoutConstraint activateConstraints:@[
        [stack.leadingAnchor constraintEqualToAnchor:window.contentView.leadingAnchor constant:24],
        [stack.trailingAnchor constraintEqualToAnchor:window.contentView.trailingAnchor constant:-24],
        [stack.topAnchor constraintEqualToAnchor:window.contentView.topAnchor constant:22],
        [_status.widthAnchor constraintEqualToAnchor:stack.widthAnchor],
    ]];
    [window center];
    [self updateControls];
}

- (void)updateControls {
    BOOL ready = _snapshot != nil && !_busy;
    _appID.enabled = ready;
    _secretID.enabled = ready;
    _secretKey.enabled = ready;
    _model.enabled = ready;
    _test.enabled = ready;
    _save.enabled = ready;
    _other.enabled = !_busy;
}

// 下拉框只列共享目录给腾讯的模型，并把已有自定义模型追加进去；已有选择保持选中，不因目录
// 默认值不同而改写。目录不可用时仍显示当前值和静态默认模型。
- (void)setModelChoices:(NSString *)model {
    NSDictionary *preset = msime::voice::MSIMETencentCatalogPreset();
    NSString *catalogDefault = [preset[@"model"] isKindOfClass:NSString.class]
        ? preset[@"model"] : msime::voice::MSIMETencentDefaultModel();
    NSMutableArray<NSString *> *models = [NSMutableArray array];
    id catalogModels = preset[@"models"];
    if ([catalogModels isKindOfClass:NSArray.class]) {
        for (id candidate in (NSArray *)catalogModels) {
            if ([candidate isKindOfClass:NSString.class] && [(NSString *)candidate length] &&
                ![models containsObject:candidate])
                [models addObject:candidate];
        }
    }
    if (catalogDefault.length && ![models containsObject:catalogDefault])
        [models insertObject:catalogDefault atIndex:0];
    NSString *current = model.length ? model : catalogDefault;
    if (!current.length) current = msime::voice::MSIMETencentDefaultModel();
    if (current.length && ![models containsObject:current]) [models addObject:current];
    [_model removeAllItems];
    [_model addItemsWithTitles:models];
    if (current.length) [_model selectItemWithTitle:current];
}

- (void)reload {
    if (_busy) return;
    if (!_directory.isAbsolutePath) {
        _status.stringValue = @"请先激活输入法。";
        _status.textColor = NSColor.systemRedColor;
        [self updateControls];
        return;
    }
    _busy = YES;
    _status.stringValue = @"正在读取…";
    _status.textColor = NSColor.secondaryLabelColor;
    [self updateControls];
    NSString *directory = _directory;
    NSUInteger generation = ++_generation;
    __weak MSIMETencentVoiceSettingsWindow *weakSelf = self;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        @autoreleasepool {
            NSDictionary *snapshot = [MSIMEClientSession loadPreferencesInDirectory:directory error:nil];
            NSDictionary *voice = [snapshot[@"preferences"][@"voice_input"] isKindOfClass:NSDictionary.class]
                ? snapshot[@"preferences"][@"voice_input"] : @{};
            NSString *provider = VoiceText(voice[@"asr_provider"]);
            NSString *appID = VoiceText(voice[@"tencent_app_id"]);
            NSString *secretID = VoiceText(voice[@"tencent_secret_id"]);
            NSDictionary *slots = MSIMEValidVoiceTokenSlots(voice[@"asr_tokens"]) ?: @{};
            NSString *secretKey = [slots[@"tencent"] isKindOfClass:NSString.class] ? slots[@"tencent"] : @"";
            if ([provider isEqual:@"tencent"] && !secretKey.length) secretKey = VoiceText(voice[@"asr_token"]);
            // 空模型交给 setModelChoices: 用共享目录的默认值；已有自定义模型原样传入并保留选中。
            NSString *model = [provider isEqual:@"tencent"] ? VoiceText(voice[@"asr_model"]) : @"";
            dispatch_async(dispatch_get_main_queue(), ^{
                MSIMETencentVoiceSettingsWindow *owner = weakSelf;
                if (!owner) return;
                owner->_busy = NO;
                if (owner->_generation != generation) {
                    if (owner.window.isVisible) [owner reload];
                    return;
                }
                owner->_snapshot = snapshot;
                owner->_appID.stringValue = appID;
                owner->_secretID.stringValue = secretID;
                owner->_secretKey.stringValue = secretKey;
                [owner setModelChoices:model];
                owner->_loadedModelTitle = owner->_model.titleOfSelectedItem ?: @"";
                owner->_status.stringValue = snapshot ? @"" : @"读取设置失败。";
                owner->_status.textColor = snapshot ? NSColor.secondaryLabelColor : NSColor.systemRedColor;
                [owner updateControls];
            });
        }
    });
}

- (void)showHelp:(id)sender {
    (void)sender;
    NSAlert *alert = [[NSAlert alloc] init];
    alert.messageText = @"腾讯云语音识别";
    alert.informativeText = @"AppID、SecretID 与 SecretKey 在腾讯云控制台获取。模型可从共享预设中选择；已有的自定义模型会保留。保存后录音会直接发送到腾讯云的流式识别服务，不录音时不会联网；凭据只保存在本机配置，不参与云端同步。一次录音最多 300 秒，麦克风权限由现有语音流程在开始录音时请求。";
    [alert beginSheetModalForWindow:self.window completionHandler:nil];
}

- (void)testConnection:(id)sender {
    (void)sender;
    if (_busy || !_snapshot) return;
    [self.window makeFirstResponder:nil];
    _busy = YES;
    _status.stringValue = @"正在测试…";
    _status.textColor = NSColor.secondaryLabelColor;
    [self updateControls];
    NSString *appID = TrimmedVoiceText(_appID.stringValue);
    NSString *secretID = TrimmedVoiceText(_secretID.stringValue);
    NSString *secretKey = TrimmedVoiceText(_secretKey.stringValue);
    NSString *model = TrimmedVoiceText(_model.titleOfSelectedItem);
    if (!model.length) model = msime::voice::MSIMETencentDefaultModel();
    NSUserDefaults *defaults = NSUserDefaults.standardUserDefaults;
    BOOL itn = [defaults objectForKey:@"MSIMEClientVoiceDoubaoEnableITN"] == nil ||
        [defaults boolForKey:@"MSIMEClientVoiceDoubaoEnableITN"];
    BOOL punc = [defaults objectForKey:@"MSIMEClientVoiceDoubaoEnablePunctuation"] == nil ||
        [defaults boolForKey:@"MSIMEClientVoiceDoubaoEnablePunctuation"];
    NSUInteger generation = _generation;
    __weak MSIMETencentVoiceSettingsWindow *weakSelf = self;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        NSDictionary *result = msime::voice::MSIMETencentCredentialProbe(
            appID, secretID, secretKey, model, itn, punc);
        dispatch_async(dispatch_get_main_queue(), ^{
            MSIMETencentVoiceSettingsWindow *owner = weakSelf;
            if (!owner) return;
            owner->_busy = NO;
            if (owner->_generation != generation) {
                if (owner.window.isVisible) [owner reload];
                return;
            }
            BOOL ok = [result[@"ok"] boolValue];
            NSString *message = VoiceText(result[@"message"]);
            owner->_status.stringValue = message.length ? message : (ok ? @"连接成功。" : @"测试失败，请重试。");
            owner->_status.textColor = ok ? NSColor.secondaryLabelColor : NSColor.systemRedColor;
            [owner updateControls];
        });
    });
}

// 当前四个字段是否可保存；不合法时把原因写进状态栏并返回 NO。
- (BOOL)fieldsAreValid {
    NSString *appID = TrimmedVoiceText(_appID.stringValue);
    NSString *secretID = TrimmedVoiceText(_secretID.stringValue);
    NSString *secretKey = TrimmedVoiceText(_secretKey.stringValue);
    NSString *model = TrimmedVoiceText(_model.titleOfSelectedItem);
    if (!model.length) model = msime::voice::MSIMETencentDefaultModel();
    if (!AppIDLooksUsable(appID)) {
        _status.stringValue = @"AppID 只能填写数字。";
        _status.textColor = NSColor.systemRedColor;
        return NO;
    }
    if (!SecretIDLooksUsable(secretID)) {
        _status.stringValue = @"SecretID 只能包含字母、数字、下划线和短横线。";
        _status.textColor = NSColor.systemRedColor;
        return NO;
    }
    if (!SecretKeyLooksUsable(secretKey)) {
        _status.stringValue = @"SecretKey 必须是单行 ASCII 文本。";
        _status.textColor = NSColor.systemRedColor;
        return NO;
    }
    if (!ModelLooksUsable(model)) {
        _status.stringValue = @"模型名称只能包含字母、数字、点、下划线和短横线，且最多 128 字节。";
        _status.textColor = NSColor.systemRedColor;
        return NO;
    }
    return YES;
}

// 窗口里的编辑是否属于当前正在使用的腾讯服务。当前选的是别的服务时，关闭窗口不能自动保存：
// 保存的语义是「切到腾讯并使用」，而 asr_model 是各服务共用的一格，自动写回会覆盖别人。
- (BOOL)tencentSelected {
    if (!_snapshot) return NO;
    NSDictionary *preferences = [_snapshot[@"preferences"] isKindOfClass:NSDictionary.class]
        ? _snapshot[@"preferences"] : @{};
    NSDictionary *voice = [preferences[@"voice_input"] isKindOfClass:NSDictionary.class]
        ? preferences[@"voice_input"] : @{};
    return [VoiceText(voice[@"asr_provider"]) isEqual:@"tencent"];
}

// 关闭前重新读一次磁盘上的 provider：另一个窗口（「其他语音设置…」）可能已经把服务切走，
// 只信打开窗口时的 _snapshot 会在关窗时把服务又切回腾讯、覆盖刚保存的模型。
- (BOOL)currentTencentSelected {
    if (!_directory.isAbsolutePath) return [self tencentSelected];
    NSDictionary *latest = [MSIMEClientSession loadPreferencesInDirectory:_directory error:nil];
    NSDictionary *preferences = [latest[@"preferences"] isKindOfClass:NSDictionary.class]
        ? latest[@"preferences"] : nil;
    NSDictionary *voice = [preferences[@"voice_input"] isKindOfClass:NSDictionary.class]
        ? preferences[@"voice_input"] : nil;
    if (!voice) return [self tencentSelected];
    return [VoiceText(voice[@"asr_provider"]) isEqual:@"tencent"];
}

// 和磁盘上的快照比较，判断关闭时有没有没保存的编辑。空的 SecretKey 框表示删除文档里已保存
// 的腾讯 SecretKey（与保存语义一致）；模型与打开窗口时选中的那一项比较，不用当前服务的
// asr_model，免得别的服务换模型时被误判成腾讯的编辑。
- (BOOL)hasUnsavedEdits {
    if (!_snapshot) return NO;
    NSDictionary *preferences = [_snapshot[@"preferences"] isKindOfClass:NSDictionary.class]
        ? _snapshot[@"preferences"] : @{};
    NSDictionary *voice = [preferences[@"voice_input"] isKindOfClass:NSDictionary.class]
        ? preferences[@"voice_input"] : @{};
    NSDictionary *slots = MSIMEValidVoiceTokenSlots(voice[@"asr_tokens"]) ?: @{};
    NSString *storedSecretKey = [slots[@"tencent"] isKindOfClass:NSString.class] ? slots[@"tencent"] : @"";
    if (!storedSecretKey.length && [VoiceText(voice[@"asr_provider"]) isEqual:@"tencent"])
        storedSecretKey = VoiceText(voice[@"asr_token"]);
    BOOL dirty = ![TrimmedVoiceText(_appID.stringValue)
            isEqual:TrimmedVoiceText(VoiceText(voice[@"tencent_app_id"]))]
        || ![TrimmedVoiceText(_secretID.stringValue)
            isEqual:TrimmedVoiceText(VoiceText(voice[@"tencent_secret_id"]))]
        || ![TrimmedVoiceText(_secretKey.stringValue) isEqual:TrimmedVoiceText(storedSecretKey)]
        || ![TrimmedVoiceText(_model.titleOfSelectedItem) isEqual:TrimmedVoiceText(_loadedModelTitle)];
    return dirty;
}

- (BOOL)confirmDiscardWithReason:(NSString *)reason {
    NSAlert *alert = [[NSAlert alloc] init];
    alert.messageText = @"放弃未保存的修改？";
    alert.informativeText = reason;
    // 与 AppearancePreferences 的约定一致：取消在前，Return 不会触发破坏性按钮。
    [alert addButtonWithTitle:@"继续编辑"];
    [alert addButtonWithTitle:@"放弃修改"];
    return [alert runModal] == NSAlertSecondButtonReturn;
}

// 当前服务就是腾讯时，关闭窗口把有改动、且校验通过的编辑提交掉，不静默丢弃刚粘贴的三项凭据；
// 当前是别的服务时关闭不落盘，避免「看一眼腾讯窗口」就切换服务、覆盖原服务的模型。保存期间
// 点关闭会等保存完成后再关，失败则留在窗口里显示原因；无法保存的修改要先明确放弃才能关。
- (BOOL)windowShouldClose:(NSWindow *)sender {
    (void)sender;
    if (!_snapshot) return YES;
    if (_busy) {
        if (_saving) {
            // 在途保存完成后再关；失败时回调会取消这次关闭请求。
            _pendingClose = YES;
        } else {
            _status.stringValue = @"正在读取或测试设置，请稍候再关闭。";
            _status.textColor = NSColor.secondaryLabelColor;
        }
        return NO;
    }
    if (![self hasUnsavedEdits]) return YES;
    if (![self currentTencentSelected]) {
        return [self confirmDiscardWithReason:
            @"当前使用其他识别服务；关闭这个窗口会丢弃刚填写的腾讯云修改，不会切换识别服务。"];
    }
    [self.window makeFirstResponder:nil];
    if (![self fieldsAreValid]) {
        return [self confirmDiscardWithReason:@"当前的腾讯云设置无法保存，关闭会丢弃这些修改。"];
    }
    _pendingClose = YES;
    [self save:nil];
    return NO;
}

- (void)save:(id)sender {
    (void)sender;
    if (_busy || !_snapshot) return;
    [self.window makeFirstResponder:nil];
    if (![self fieldsAreValid]) return;
    NSString *appID = TrimmedVoiceText(_appID.stringValue);
    NSString *secretID = TrimmedVoiceText(_secretID.stringValue);
    NSString *secretKey = TrimmedVoiceText(_secretKey.stringValue);
    NSString *model = TrimmedVoiceText(_model.titleOfSelectedItem);
    if (!model.length) model = msime::voice::MSIMETencentDefaultModel();
    NSDictionary *edits = @{@"app_id" : appID, @"secret_id" : secretID, @"token" : secretKey,
                            @"model" : model};
    NSString *directory = _directory;
    NSDictionary *snapshot = _snapshot;
    NSUInteger generation = _generation;
    _busy = YES;
    _saving = YES;
    _status.stringValue = @"正在保存…";
    _status.textColor = NSColor.secondaryLabelColor;
    [self updateControls];
    __weak MSIMETencentVoiceSettingsWindow *weakSelf = self;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        @autoreleasepool {
            NSDictionary *saved = MSIMESavePreferenceEdits(directory, snapshot, edits, TencentPreferencesApplying);
            NSDictionary *voice = [saved[@"preferences"][@"voice_input"] isKindOfClass:NSDictionary.class]
                ? saved[@"preferences"][@"voice_input"] : nil;
            dispatch_async(dispatch_get_main_queue(), ^{
                MSIMETencentVoiceSettingsWindow *owner = weakSelf;
                if (owner) owner->_saving = NO;
                BOOL current = owner && owner->_generation == generation;
                if (saved && voice) {
                    // 即使窗口在保存途中关闭，本机默认值和重载通知也要落地；否则共享文档
                    // 与本机设置会各留一份不同的腾讯配置。
                    NSDictionary *tokens = MSIMEValidVoiceTokenSlots(voice[@"asr_tokens"]) ?: @{};
                    NSUserDefaults *defaults = NSUserDefaults.standardUserDefaults;
                    MSIMEApplySharedVoicePreferences(voice, defaults);
                    // 共享快照可能省略空的腾讯字段；本机设置显式写入同一组值，清空编辑才能真的
                    // 删掉旧凭据，也不会留下另一个 provider 的 token。
                    [defaults setObject:appID forKey:@"MSIMEClientVoiceTencentAppID"];
                    [defaults setObject:secretID forKey:@"MSIMEClientVoiceTencentSecretID"];
                    [defaults setObject:VoiceText(voice[@"asr_token"]) forKey:@"MSIMEClientVoiceASRToken"];
                    [defaults setObject:tokens forKey:@"MSIMEClientVoiceASRTokens"];
                    [[NSNotificationCenter defaultCenter] postNotificationName:
                        MSIMEVoiceProviderSettingsDidChangeNotification object:owner];
                }
                if (!owner) return;
                owner->_busy = NO;
                if (!saved || !voice) {
                    owner->_pendingClose = NO;
                    owner->_status.stringValue = @"保存失败，修改尚未写入。";
                    owner->_status.textColor = NSColor.systemRedColor;
                    [owner updateControls];
                    return;
                }
                if (owner->_pendingClose) {
                    // 关闭请求在保存期间提出：写盘成功后再真正关窗，失败时上面会取消。
                    owner->_pendingClose = NO;
                    [owner.window close];
                    return;
                }
                if (!current) {
                    if (owner.window.isVisible) [owner reload];
                    return;
                }
                owner->_snapshot = saved;
                NSString *savedModel = VoiceText(voice[@"asr_model"]);
                owner->_appID.stringValue = appID;
                owner->_secretID.stringValue = secretID;
                owner->_secretKey.stringValue = secretKey;
                [owner setModelChoices:savedModel.length ? savedModel : model];
                owner->_loadedModelTitle = owner->_model.titleOfSelectedItem ?: @"";
                BOOL complete = appID.length && secretID.length && secretKey.length;
                owner->_status.stringValue = complete
                    ? @"已保存并使用腾讯云语音识别。"
                    : @"已保存；还缺 AppID、SecretID 或 SecretKey，录音前请补齐。";
                owner->_status.textColor = complete ? NSColor.secondaryLabelColor : NSColor.systemRedColor;
                [owner updateControls];
            });
        }
    });
}

- (void)showOtherSettings:(id)sender {
    (void)sender;
    [[MetasequoiaVoiceProviderSettingsWindow sharedController] showAndActivate];
}

- (void)windowWillClose:(NSNotification *)notification {
    (void)notification;
    // 只让迟到的界面更新失效；在途的保存仍要完成并同步本机默认值，所以 busy 不在
    // 关闭时清掉，回调结束后再放开下一次读取。
    ++_generation;
    _secretKey.stringValue = @"";
}
@end
