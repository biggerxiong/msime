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
  // 腾讯云只走原生入口，不能落进按 HTTP 地址或豆包鉴权发起探测的通用测试。
  if (!available || isTencentAsrProvider(provider) || !isAsrServiceProvider(provider)) return null;

  return (
    <SettingsGroupBlock>
      <VoiceSyntheticSilenceNotice />
      {credentialTestControl(
        "voice.asr",
        provider === "doubao" ? "测试豆包识别配置" : "测试语音识别配置",
        asrServiceCredentialTestConfig(voiceInput, doubaoAuthMode),
        asrServiceCredentialTestDisabled(voiceInput, doubaoAuthMode),
      )}
    </SettingsGroupBlock>
  );
}
