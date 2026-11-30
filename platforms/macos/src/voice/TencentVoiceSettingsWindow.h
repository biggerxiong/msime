#pragma once
#import <AppKit/AppKit.h>

// 腾讯云混元语音识别的独立原生窗口。编辑三项凭据和识别模型，选择「保存并使用」，不移植通用语音页。
@interface MSIMETencentVoiceSettingsWindow : NSWindowController
+ (void)showForDirectory:(NSString *)directory;
@end
