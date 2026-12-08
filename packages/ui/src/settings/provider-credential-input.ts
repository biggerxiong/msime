/** 服务商凭据编辑器的临时输入；语音组件为它保留领域别名。 */
export interface ProviderCredentialInput {
  token: string;
  appKey: string;
  endpoint?: string;
  /** 腾讯云 AppID。只在识别服务是腾讯云时使用。 */
  appId?: string;
  /** 腾讯云 SecretID。只在识别服务是腾讯云时使用。 */
  secretId?: string;
}
