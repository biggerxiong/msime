import type { VoiceInputPreferences } from "./voice-input-preferences";
import { SecretSettingRow } from "./secret-setting-row";
import { SwitchRow } from "./switch-row";
import { TextInputRow } from "./text-input-row";
import { VoiceModelSection } from "./voice-model-section";
import { tencentSecretKeyUpdate } from "../voice/voice-providers";

export interface TencentAsrSettingsRowsProps {
  voiceInput: VoiceInputPreferences;
  /** Linux 的三项凭据写在 voice-provider.json，这里只保留模型和两个开关。 */
  linux: boolean;
  models: readonly string[];
  updateVoice: (patch: Partial<VoiceInputPreferences>) => void;
}

/** 选中「腾讯云 · 混元」后跟在识别服务下面的行：三项凭据、模型和两个请求开关。 */
export function TencentAsrSettingsRows({
  voiceInput,
  linux,
  models,
  updateVoice,
}: TencentAsrSettingsRowsProps) {
  const secretKey = voiceInput.asr_token ?? voiceInput.asr_tokens?.tencent ?? "";
  return (
    <>
      {!linux && (
        <>
          <TextInputRow
            title="AppID"
            description="腾讯云控制台的数字 AppID，只保存在本机"
            label="腾讯云 AppID"
            value={voiceInput.tencent_app_id ?? ""}
            onChange={(tencent_app_id) => updateVoice({ tencent_app_id })}
          />
          <SecretSettingRow
            title="SecretID"
            description="腾讯云访问密钥的 SecretID，只保存在本机"
            label="腾讯云 SecretID"
            value={voiceInput.tencent_secret_id ?? ""}
            onChange={(tencent_secret_id) => updateVoice({ tencent_secret_id })}
          />
          <SecretSettingRow
            title="SecretKey"
            description="腾讯云访问密钥的 SecretKey，只保存在本机；切换其他识别服务后仍留在腾讯云自己的槽位"
            label="腾讯云 SecretKey"
            value={secretKey}
            onChange={(secret) =>
              updateVoice(tencentSecretKeyUpdate(voiceInput.asr_tokens, secret))
            }
          />
        </>
      )}
      <VoiceModelSection
        models={models}
        value={voiceInput.asr_model ?? ""}
        onChange={(asr_model) => updateVoice({ asr_model })}
      />
      <SwitchRow
        title="数字格式化"
        aria-label="数字格式化"
        description="识别结果里的数字写成阿拉伯数字"
        checked={voiceInput.doubao_enable_itn !== false}
        onChange={(doubao_enable_itn) => updateVoice({ doubao_enable_itn })}
      />
      <SwitchRow
        title="保留句末句号"
        aria-label="保留句末句号"
        description="关闭后去掉腾讯云识别结果里的句末句号"
        checked={voiceInput.doubao_enable_punc !== false}
        onChange={(doubao_enable_punc) => updateVoice({ doubao_enable_punc })}
      />
    </>
  );
}
