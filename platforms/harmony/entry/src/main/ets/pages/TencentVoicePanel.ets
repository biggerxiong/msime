import { HarmonyPrivacyConsent } from '../privacy/HarmonyPrivacyConsent';
import { PrivacyConsentPolicy } from '../privacy/PrivacyConsentPolicy';
import { TencentCredentialPolicy } from '../keyboard/input/VoiceInputConfiguration';
import { TENCENT_ASR_MAX_MILLIS } from '../keyboard/input/TencentAsrProtocol';

interface Snapshot {
  format_version: number;
  revision: number;
  preferences: Record<string, Object>;
}
interface SnapshotReply {
  ok: boolean;
  value?: Snapshot;
  error?: string;
}
interface CatalogPreset {
  id: string;
  title: string;
  model: string;
  models: string[];
}
interface CatalogValue {
  asr: CatalogPreset[];
}
interface CatalogReply {
  ok: boolean;
  value?: CatalogValue;
}
interface ProviderUpdateValue {
  provider: string;
  token: string;
  tokens: Record<string, string>;
  endpoint?: string;
  model?: string;
}
interface ProviderUpdateReply {
  ok: boolean;
  value?: ProviderUpdateValue;
}
/** 工作线程包装 resolve 的是共享 C ABI 的标准信封；凭据结论在内层 `value`，外层 `ok` 只表示这次调用本身有没有异常。 */
interface CredentialTestEnvelope {
  ok: boolean;
  value?: Object;
}

/** 设置页只把最新快照、共享换槽规则和工作线程测试交进来；签名和请求正文都不在这里拼。 */
export interface TencentVoicePanelBridge {
  loadPreferences(): string;
  savePreferences(revision: number, document: string): string;
  /** 工作线程上的凭据测试：resolve 共享 C ABI 信封 `{ok,value:{ok,message}}`，凭据结论在内层 `value`。 */
  test(request: string): Promise<string>;
  /** 只做共享签名校验，不联网；用于保存前确认三项凭据能签出地址。 */
  sign(request: string): string;
  providerUpdate(request: string): string;
  providerCatalog(): string;
}

function record(value: Object | null | undefined): Record<string, Object> | null {
  return value !== undefined && value !== null && typeof value === 'object' && !Array.isArray(value)
    ? value as Record<string, Object> : null;
}

function text(value: Record<string, Object>, key: string): string {
  const field: Object | undefined = value[key];
  return typeof field === 'string' ? (field as string) : '';
}

function booleanOr(value: Record<string, Object>, key: string, fallback: boolean): boolean {
  const field: Object | undefined = value[key];
  return typeof field === 'boolean' ? field as boolean : fallback;
}

@Component
export struct TencentVoicePanel {
  bridge: TencentVoicePanelBridge = {
    loadPreferences: (): string => '',
    savePreferences: (_revision: number, _document: string): string => '',
    test: (_request: string): Promise<string> => Promise.resolve('{"ok":false,"message":"配置测试不可用。"}'),
    sign: (_request: string): string => '',
    providerUpdate: (_request: string): string => '',
    providerCatalog: (): string => '',
  };
  publishShared: () => void = (): void => {};
  back: () => void = (): void => {};
  @Prop @Watch('askBack') backRequest: number = 0;
  @State private appId: string = '';
  @State private secretId: string = '';
  @State private secretKey: string = '';
  @State private enableItn: boolean = true;
  @State private enablePunc: boolean = true;
  @State private models: string[] = [TencentCredentialPolicy.DEFAULT_MODEL];
  @State private modelIndex: number = 0;
  @State private providerTitle: string = '腾讯云 · 混元';
  @State private busy: boolean = false;
  @State private testing: boolean = false;
  @State private loaded: boolean = false;
  @State private currentProvider: string = '';
  @State private message: string = '';
  @State private problem: string = '';
  @State private dirty: boolean = false;

  aboutToAppear(): void {
    this.readCatalog();
    this.load();
  }

  private readCatalog(): void {
    try {
      const reply: CatalogReply = JSON.parse(this.bridge.providerCatalog()) as CatalogReply;
      const presets: CatalogPreset[] | undefined = reply.ok === true && reply.value !== undefined
        ? reply.value.asr : undefined;
      if (presets === undefined) return;
      for (const preset of presets) {
        if (preset.id !== 'tencent') continue;
        this.providerTitle = preset.title.length > 0 ? preset.title : this.providerTitle;
        const choices: string[] = preset.models.length > 0 ? preset.models.slice() : [preset.model];
        if (choices.length > 0) this.models = choices;
        return;
      }
    } catch {
      // 目录只是模型建议，读不到时保留共享默认值；键盘仍由共享签名接口校验。
    }
  }

  private snapshot(): Snapshot {
    const reply: SnapshotReply = JSON.parse(this.bridge.loadPreferences()) as SnapshotReply;
    if (reply.ok !== true || reply.value === undefined || reply.value.format_version !== 1
      || !Number.isSafeInteger(reply.value.revision) || reply.value.revision < 0
      || record(reply.value.preferences) === null) {
      throw new Error('读取设置失败，请重试');
    }
    return reply.value;
  }

  private load(): void {
    try {
      const snapshot: Snapshot = this.snapshot();
      const voice: Record<string, Object> = record(snapshot.preferences['voice_input']) ?? {};
      this.currentProvider = text(voice, 'asr_provider');
      this.appId = text(voice, 'tencent_app_id');
      this.secretId = text(voice, 'tencent_secret_id');
      const slotKey: string = text(record(voice['asr_tokens']) ?? {}, 'tencent');
      // 只在腾讯就是当前服务时读当前令牌框；否则只读腾讯自己的槽，绝不借用豆包等服务的密钥。
      this.secretKey = this.currentProvider === 'tencent'
        ? (text(voice, 'asr_token').length > 0 ? text(voice, 'asr_token') : slotKey) : slotKey;
      this.enableItn = booleanOr(voice, 'doubao_enable_itn', true);
      this.enablePunc = booleanOr(voice, 'doubao_enable_punc', true);
      this.selectModel(this.currentProvider === 'tencent' && text(voice, 'asr_model').length > 0
        ? text(voice, 'asr_model') : TencentCredentialPolicy.DEFAULT_MODEL);
      this.loaded = true;
      this.dirty = false;
      this.problem = '';
      this.message = this.currentProvider === 'tencent'
        ? '正在使用腾讯云 · 混元'
        : '尚未切换到腾讯云；保存并使用后开始使用';
    } catch (error) {
      this.loaded = false;
      this.message = (error as Error).message || '读取设置失败，请重试';
    }
  }

  private selectModel(value: string): void {
    const model: string = value.trim();
    let index: number = -1;
    for (let position: number = 0; position < this.models.length; position++) {
      if (this.models[position] === model) {
        index = position;
        break;
      }
    }
    // 同步来的自定义模型既不丢，也不变成可编辑的接口地址；它作为列表最后一项保留。
    if (index < 0 && model.length > 0) {
      this.models = this.models.concat([model]);
      index = this.models.length - 1;
    }
    this.modelIndex = index >= 0 ? index : 0;
  }

  private selectedModel(): string {
    return this.modelIndex >= 0 && this.modelIndex < this.models.length
      ? this.models[this.modelIndex] : TencentCredentialPolicy.DEFAULT_MODEL;
  }

  private credentialProblem(): string {
    if (this.appId.trim().length === 0) return '请填写腾讯云 AppID';
    if (this.secretId.trim().length === 0) return '请填写腾讯云 SecretID';
    if (this.secretKey.trim().length === 0) return '请填写腾讯云 SecretKey';
    return '';
  }

  /** 共享签名器的本地请求：字段和限长由 Rust 决定，宿主不复制正则或长度边界。 */
  private signConfig(): string {
    return JSON.stringify({
      app_id: this.appId.trim(),
      secret_id: this.secretId.trim(),
      secret_key: this.secretKey.trim(),
      model: this.selectedModel(),
      enable_itn: this.enableItn,
      enable_punc: this.enablePunc,
    });
  }

  private signerAccepts(): boolean {
    try {
      const reply: Record<string, Object> | null = JSON.parse(this.bridge.sign(this.signConfig())) as Record<string, Object>;
      if (reply === null || reply.ok !== true) return false;
      const value: Record<string, Object> | null = record(reply.value);
      const url: string = value === null ? '' : text(value, 'url');
      return url.length > 0;
    } catch {
      return false;
    }
  }

  private testConfig(): string {
    return JSON.stringify({
      service: 'voice.asr',
      config: {
        provider: 'tencent',
        app_id: this.appId.trim(),
        secret_id: this.secretId.trim(),
        token: this.secretKey.trim(),
        model: this.selectedModel(),
        enable_itn: this.enableItn,
        enable_punc: this.enablePunc,
      },
    });
  }

  private async test(): Promise<void> {
    if (this.busy || this.testing) return;
    if (!HarmonyPrivacyConsent.networkAllowed()) {
      this.message = PrivacyConsentPolicy.KEYBOARD_REFUSED;
      return;
    }
    const problem: string = this.credentialProblem();
    if (problem.length > 0) {
      this.message = problem;
      return;
    }
    this.testing = true;
    this.message = '正在测试连接…';
    try {
      const envelope: CredentialTestEnvelope = JSON.parse(
        await this.bridge.test(this.testConfig())) as CredentialTestEnvelope;
      // 只读外层 `ok` 会把任何凭据失败都当成成功：失败时外层仍是 true，结论在 `value.ok` 里。与 Android 的 `ServiceCredentialTest.api` 一样先解一层。
      const result: Record<string, Object> | null = envelope.ok === true ? record(envelope.value) : null;
      const message: string = result === null ? '' : text(result, 'message');
      if (result !== null && booleanOr(result, 'ok', false)) {
        this.message = message.length > 0 ? message : '连接成功，腾讯云语音识别凭据有效。';
      } else {
        this.message = message.length > 0 ? message : '测试失败，请检查凭据和网络。';
      }
    } catch {
      // 不显示工作线程或系统错误的原文，它可能带地址或请求内容。
      this.message = '测试失败，请检查凭据和网络。';
    } finally {
      this.testing = false;
    }
  }

  private stringTokens(value: Record<string, Object> | null): Record<string, string> {
    const tokens: Record<string, string> = {};
    if (value === null) return tokens;
    for (const key of Object.keys(value)) {
      const token: Object = value[key];
      if (typeof token === 'string') tokens[key] = token as string;
    }
    return tokens;
  }

  private updateRequest(voice: Record<string, Object>, tokens: Record<string, string>,
                        provider: string, token: string): string {
    return JSON.stringify({
      service: 'voice.asr',
      provider: 'tencent',
      field_policy: 'fill_defaults',
      current: {
        provider: provider,
        endpoint: text(voice, 'asr_endpoint'),
        model: text(voice, 'asr_model'),
        token: token,
        tokens: tokens,
      },
    });
  }

  private async save(): Promise<void> {
    if (this.busy) return;
    const problem: string = this.credentialProblem();
    if (problem.length > 0) {
      this.problem = problem;
      return;
    }
    // 先用共享签名器做一次纯本地校验：签不出地址的账号不写进偏好，也不借用 16 KiB 的
    // 通用凭据上限去猜 SecretKey 的 ASCII 边界。这里不保存、不显示签名地址。
    if (!this.signerAccepts()) {
      this.problem = '这些凭据无法生成腾讯云签名，请检查 AppID、SecretID 和 SecretKey';
      return;
    }
    this.problem = '';
    this.busy = true;
    try {
      // 保存前重新读一次，按最新修订号只改 voice_input，别的页面刚写的字段原样保留。
      const snapshot: Snapshot = this.snapshot();
      const voice: Record<string, Object> = record(snapshot.preferences['voice_input']) ?? {};
      const oldProvider: string = text(voice, 'asr_provider').trim();
      const oldFlat: string = text(voice, 'asr_token').trim();
      const tokens: Record<string, string> = this.stringTokens(record(voice['asr_tokens']));
      const oldSlot: string = tokens[oldProvider] === undefined ? '' : tokens[oldProvider];
      const oldToken: string = oldFlat.length > 0 ? oldFlat : oldSlot;
      // 预填腾讯槽位，共享换槽规则会保留旧服务的槽，再把这里的新 SecretKey 取回。
      tokens['tencent'] = this.secretKey.trim();
      const reply: ProviderUpdateReply = JSON.parse(this.bridge.providerUpdate(this.updateRequest(
        voice, tokens, oldProvider === 'tencent' ? '' : oldProvider, oldToken))) as ProviderUpdateReply;
      if (reply.ok !== true || reply.value === undefined
        || reply.value.provider !== 'tencent' || typeof reply.value.token !== 'string'
        || reply.value.tokens === undefined || reply.value.tokens === null) {
        this.message = '切换语音服务失败，请重试';
        return;
      }
      const nextTokens: Record<string, string> = {};
      for (const key of Object.keys(reply.value.tokens)) {
        const value: Object = reply.value.tokens[key];
        if (typeof value !== 'string') {
          this.message = '切换语音服务失败，请重试';
          return;
        }
        nextTokens[key] = value as string;
      }
      const nextVoice: Record<string, Object> = JSON.parse(JSON.stringify(voice)) as Record<string, Object>;
      nextVoice['asr_provider'] = reply.value.provider;
      nextVoice['asr_token'] = reply.value.token;
      nextVoice['asr_tokens'] = nextTokens;
      if (typeof reply.value.endpoint === 'string') nextVoice['asr_endpoint'] = reply.value.endpoint;
      nextVoice['asr_model'] = this.selectedModel();
      nextVoice['tencent_app_id'] = this.appId.trim();
      nextVoice['tencent_secret_id'] = this.secretId.trim();
      nextVoice['doubao_enable_itn'] = this.enableItn;
      nextVoice['doubao_enable_punc'] = this.enablePunc;
      snapshot.preferences['voice_input'] = nextVoice;
      const saved: SnapshotReply = JSON.parse(this.bridge.savePreferences(
        snapshot.revision, JSON.stringify(snapshot))) as SnapshotReply;
      if (saved.ok !== true) {
        this.message = '保存失败或设置已变化，请重试';
        return;
      }
      // 先让键盘进程读到新槽位，再让共享设置页拿到新修订号。
      this.publishShared();
      this.load();
      this.message = '已保存并使用腾讯云 · 混元';
    } catch {
      this.message = '保存失败或设置已变化，请重试';
    } finally {
      this.busy = false;
    }
  }

  private markChanged(): void {
    this.dirty = true;
    this.problem = '';
    // 「尚未保存」只由 `dirty` 那一行显示；这里清掉上一条状态，避免同一句话画两遍或留着已经过期的提示。
    this.message = '';
  }

  private askBack(): void {
    if (this.busy) return;
    if (!this.dirty) {
      this.back();
      return;
    }
    this.getUIContext().showAlertDialog({
      title: '放弃未保存的修改？',
      message: '凭据和模型只在点「保存并使用」后才写入本机。',
      primaryButton: { value: '继续编辑', action: (): void => {} },
      secondaryButton: { value: '放弃', action: (): void => this.back() },
    });
  }

  @Builder
  help(title: string, message: string) {
    Button('?').type(ButtonType.Circle).width(28).height(28).accessibilityText(`${title}的说明`)
      .onClick((): void => {
        this.getUIContext().showAlertDialog({
          title: title,
          message: message,
          confirm: { value: '好', action: (): void => {} },
        });
      })
  }

  private setCredential(field: number, value: string): void {
    if (field === 0) this.appId = value;
    else if (field === 1) this.secretId = value;
    else this.secretKey = value;
    this.markChanged();
  }

  @Builder
  credentialRow(label: string, value: string, placeholder: string, field: number) {
    Column({ space: 6 }) {
      Text(label).fontSize(15).width('100%')
      TextInput({ text: value, placeholder: placeholder }).type(InputType.Password)
        .enabled(this.loaded && !this.busy)
        .accessibilityText(label)
        .onChange((next: string): void => this.setCredential(field, next))
    }.width('100%')
  }

  private modelOptions(): SelectOption[] {
    const options: SelectOption[] = [];
    for (const model of this.models) options.push({ value: model });
    return options;
  }

  build() {
    Column({ space: 16 }) {
      Row({ space: 12 }) {
        Button('返回').enabled(!this.busy).onClick((): void => this.askBack())
        Text('腾讯云语音').fontSize(22).fontWeight(FontWeight.Bold).layoutWeight(1)
        this.help('腾讯云语音',
          `使用${this.providerTitle}实时语音识别。AppID、SecretID 和 SecretKey 只保存在本机；开始识别时才会连接腾讯云，需先同意隐私政策。音频上限 ${Math.floor(TENCENT_ASR_MAX_MILLIS / 1000)} 秒，说完后点「说完了」结束。`)
      }.width('100%')
      Scroll() {
        Column({ space: 18 }) {
          Row({ space: 8 }) {
            Text(this.providerTitle).fontSize(18).fontWeight(FontWeight.Medium)
            this.help('腾讯云凭据', '在腾讯云控制台的语音识别与 API 密钥页面获取三项凭据。SecretKey 与当前识别服务的令牌分开保存，切换其他服务后旧令牌仍在。')
          }.width('100%')
          if (!this.loaded) {
            Text('设置读取失败，请返回后重试').fontColor($r('sys.color.font_secondary')).width('100%')
            Button('重试').onClick((): void => this.load())
          } else {
            this.credentialRow('AppID', this.appId, '腾讯云 AppID', 0)
            this.credentialRow('SecretID', this.secretId, '腾讯云 SecretID', 1)
            this.credentialRow('SecretKey', this.secretKey, '腾讯云 SecretKey', 2)
            Row({ space: 12 }) {
              Text('模型').fontSize(16).layoutWeight(1)
              // Select 的按钮文字只认 value；只设 selected 时，默认选中的模型名不会画出来。
              Select(this.modelOptions()).selected(this.modelIndex).value(this.selectedModel())
                .enabled(!this.busy)
                .accessibilityText('识别模型')
                .onSelect((index: number): void => {
                  this.modelIndex = index; this.markChanged();
                })
            }.width('100%')
            Row({ space: 12 }) {
              Text('数字格式化').fontSize(16).layoutWeight(1)
              this.help('数字格式化', '识别结果里的数字写成阿拉伯数字；关闭后保留中文数字。')
              Toggle({ type: ToggleType.Switch, isOn: this.enableItn }).enabled(!this.busy)
                .onChange((value: boolean): void => {
                  this.enableItn = value; this.markChanged();
                })
            }.width('100%')
            Row({ space: 12 }) {
              Text('自动标点').fontSize(16).layoutWeight(1)
              this.help('自动标点', '识别结果保留服务返回的句末标点；关闭后不添加句末句号。')
              Toggle({ type: ToggleType.Switch, isOn: this.enablePunc }).enabled(!this.busy)
                .onChange((value: boolean): void => {
                  this.enablePunc = value; this.markChanged();
                })
            }.width('100%')
            if (this.dirty) {
              Text('尚未保存').fontColor($r('sys.color.font_secondary')).width('100%')
            }
            if (this.problem.length > 0) {
              Text(this.problem).fontColor($r('sys.color.font_secondary')).width('100%')
            }
            if (this.message.length > 0) {
              Text(this.message).fontColor($r('sys.color.font_secondary')).width('100%')
            }
            Row({ space: 12 }) {
              Button(this.testing ? '正在测试…' : '测试连接').enabled(!this.busy && !this.testing)
                .onClick((): void => { void this.test(); })
              Button('保存并使用').enabled(!this.busy && !this.testing)
                .onClick((): void => { void this.save(); })
            }.width('100%')
          }
        }.width('100%')
      }.layoutWeight(1)
    }.padding(20).width('100%').height('100%').backgroundColor($r('app.color.start_window_background'))
  }
}
