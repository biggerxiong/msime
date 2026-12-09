import type { ReactNode } from "react";
import type { VoiceInputPreferences } from "../index";
import { isAsrServiceProvider, isTencentAsrProvider } from "../voice/voice-providers";
import {
  asrServiceCredentialTestConfig,
  asrServiceCredentialTestDisabled,
} from "./voice-credential-test-config";
import type { DoubaoAuthMode } from "./doubao-auth-mode-section";
import { VoiceSyntheticSilenceNotice } from "./voice-synthetic-silence-notice";
import { SettingsGroupBlock } from "./settings-group-block";

export interface VoiceAsrServiceTestSectionProps {
  available: boolean;
  voiceInput: VoiceInputPreferences;
  doubaoAuthMode: DoubaoAuthMode;
  credentialTestControl: (
    service: "voice.asr",
    label: string,
    config: Record<string, unknown>,
    disabled?: boolean,
  ) => ReactNode;
}

/** Shared remote ASR test notice and credential test control. */
export function VoiceAsrServiceTestSection({
  available,
  voiceInput,
  doubaoAuthMode,
  credentialTestControl,
}: VoiceAsrServiceTestSectionProps) {
  const provider = voiceInput.asr_provider ?? "";
  const tencent = isTencentAsrProvider(provider);
  // 腾讯云走自己的 WebSocket 探测，不走 HTTP 上传；系统识别和本地模型没有这项测试。
  if (!available || (!tencent && !isAsrServiceProvider(provider))) return null;

  return (
    <SettingsGroupBlock>
      <VoiceSyntheticSilenceNotice />
      {credentialTestControl(
        "voice.asr",
        tencent
          ? "测试腾讯云识别配置"
          : provider === "doubao"
            ? "测试豆包识别配置"
            : "测试语音识别配置",
        asrServiceCredentialTestConfig(voiceInput, doubaoAuthMode),
        asrServiceCredentialTestDisabled(voiceInput, doubaoAuthMode),
      )}
    </SettingsGroupBlock>
  );
}
