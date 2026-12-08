export {};

declare function require(name: "fs"): { readFileSync(path: string, encoding: "utf8"): string };
declare function require(name: "module"): { stripTypeScriptTypes(source: string): string };
declare const __dirname: string;

import { TENCENT_ASR_MAX_MESSAGE_BYTES } from "../entry/src/main/ets/keyboard/input/TencentAsrProtocol";
import { utf8Length } from "../entry/src/main/ets/keyboard/Utf8";

/**
 * 腾讯云面板与识别器的宿主侧适配：面板是 `.ets`，node 下编不了，这里把真实方法从源码里取出执行，
 * 只替换桥接、弹窗和模块级依赖。覆盖两件只有真方法才看得出来的事：
 *
 * - 「测试连接」必须解共享 C ABI 信封 `{ok,value:{ok,message}}` 再读结论；只读外层会把每次凭据失败都显示成成功。
 * - 忙碌/未保存保护与外链跳转：面板盘上还有没保存的三项凭据时，外部页面链接不能绕过确认直接关掉它。
 */

function check(condition: boolean, message: string): void {
  if (!condition) throw new Error(message);
}

const panelSource = require("fs").readFileSync(
  `${__dirname}/../../../platforms/harmony/entry/src/main/ets/pages/TencentVoicePanel.ets`,
  "utf8",
);
// ArkUI 的 Select 按钮只画 value；只设 selected 时，默认选中的 Hy-ASR-3.0-preview 在按钮上是空白。
check(panelSource.includes(".value(this.selectedModel())"),
  "模型下拉必须把当前模型名绑到 Select 按钮");

/** 从源码里按首尾标记取一段；找不到就是被测方法改名了，测试必须失败而不是静默跳过。 */
function slice(source: string, startMarker: string, endMarker: string, what: string): string {
  const start = source.indexOf(startMarker);
  check(start >= 0, `没有找到 ${what}`);
  const end = source.indexOf(endMarker, start + startMarker.length);
  check(end > start, `${what} 没有闭合`);
  return source.slice(start, end);
}

const panelMethods = [
  slice(panelSource, "  private async test(", "\n  private stringTokens(", "TencentVoicePanel.test"),
  slice(panelSource, "  private markChanged(", "\n  private askBack(", "TencentVoicePanel.markChanged"),
  slice(panelSource, "  private askBack(", "\n  @Builder", "TencentVoicePanel.askBack"),
].join("\n");
// record/text/booleanOr 是面板里的三个纯函数，测试里用真实实现而不是复制一份。
const panelHelpers = panelSource.slice(
  panelSource.indexOf("function record("),
  panelSource.indexOf("@Component"),
);
const panelCompiled = require("module").stripTypeScriptTypes(
  `${panelHelpers}\nclass TencentPanel {\n${panelMethods}\n}`,
);

interface CredentialTestBridge {
  test(request: string): Promise<string>;
}

interface TencentPanelView {
  appId: string;
  secretId: string;
  secretKey: string;
  enableItn: boolean;
  enablePunc: boolean;
  modelIndex: number;
  models: string[];
  busy: boolean;
  testing: boolean;
  message: string;
  problem: string;
  dirty: boolean;
  bridge: CredentialTestBridge;
  testConfig(): string;
  credentialProblem(): string;
  back(): void;
  getUIContext(): { showAlertDialog(options: Object): void };
  test(): Promise<void>;
  markChanged(): void;
  askBack(): void;
}

interface PanelProbe {
  view: TencentPanelView;
  requests: string[];
  dialogs: Object[];
  backCalls: number;
}

const consent = { allowed: true };
const consentPolicy = { networkAllowed: (): boolean => consent.allowed };
const privacyPolicy = { KEYBOARD_REFUSED: "请先同意隐私政策" };
const PanelClass: new () => TencentPanelView = new Function(
  "HarmonyPrivacyConsent",
  "PrivacyConsentPolicy",
  `${panelCompiled}; return TencentPanel;`,
)(consentPolicy, privacyPolicy) as new () => TencentPanelView;

function panelProbe(reply: () => Promise<string>, credentialProblem: string = ""): PanelProbe {
  const probe: PanelProbe = {
    view: new PanelClass(),
    requests: [],
    dialogs: [],
    backCalls: 0,
  };
  Object.assign(probe.view, {
    appId: "1259220000",
    secretId: "AKIDsyntheticSecretId",
    secretKey: "synthetic-secret-key",
    enableItn: true,
    enablePunc: true,
    modelIndex: 0,
    models: ["Hy-ASR-3.0-preview"],
    busy: false,
    testing: false,
    message: "",
    problem: "",
    dirty: false,
    bridge: {
      test: (request: string): Promise<string> => {
        probe.requests.push(request);
        return reply();
      },
    },
    testConfig: (): string => '{"service":"voice.asr","config":{"provider":"tencent"}}',
    credentialProblem: (): string => credentialProblem,
    back: (): void => {
      probe.backCalls += 1;
    },
    getUIContext: (): { showAlertDialog(options: Object): void } => ({
      showAlertDialog: (options: Object): void => {
        probe.dialogs.push(options);
      },
    }),
  });
  return probe;
}

function credentialReply(outerOk: boolean, value: Object | undefined): string {
  return JSON.stringify(outerOk ? { ok: true, value: value } : { ok: false, error: "synthetic failure" });
}

const settingsSource = require("fs").readFileSync(
  `${__dirname}/../../../platforms/harmony/entry/src/main/ets/pages/Settings.ets`,
  "utf8",
);
const openPageMarker = "EntryAbility.onOpenPage = (link: SettingsLinkRequest): void => {";
const openPageStart = settingsSource.indexOf(openPageMarker);
check(openPageStart >= 0, "没有找到 Settings.onOpenPage 接线");
const openPageBodyStart = openPageStart + openPageMarker.length;
const openPageBodyEnd = settingsSource.indexOf("\n    };", openPageBodyStart);
check(openPageBodyEnd > openPageBodyStart, "Settings.onOpenPage 接线没有闭合");
const openPageBody = settingsSource.slice(openPageBodyStart, openPageBodyEnd);
// 包一层普通函数：箭头函数的 this 是词法的，测试要用 call 换一个假设置页。
const createOpenPage = new Function(
  "EntryAbility",
  `return function open(link) {${openPageBody}\n};`,
) as (entry: Object) => (this: Object, link: Object) => void;
const closeMarker = "private closeTencentVoice(): void {";
const closeStart = settingsSource.indexOf(closeMarker);
check(closeStart >= 0, "没有找到 Settings.closeTencentVoice 接线");
const closeEnd = settingsSource.indexOf("\n  }\n", closeStart + closeMarker.length);
check(closeEnd > closeStart, "Settings.closeTencentVoice 接线没有闭合");
const closeBody = settingsSource.slice(closeStart + closeMarker.length, closeEnd);
// 方法体是 TypeScript（有类型标注），先按 Node 的类型擦除再当普通函数执行。
const closeCompiled = require("module").stripTypeScriptTypes(
  `function closeTencentVoiceImpl() {${closeBody}\n}`,
);
const closeTencentVoice = new Function(
  `${closeCompiled}; return closeTencentVoiceImpl;`,
)() as (this: OpenPageHost) => void;

interface OpenPageHost {
  showShuangpin: boolean;
  showNineKeyFlick: boolean;
  showTencentVoice: boolean;
  tencentBackRequest: number;
  closedShuangpin: number;
  opened: Object[];
  pendingLink: Object | null;
  closeShuangpin(): void;
  closeNineKeyFlick(): void;
  bridge: {
    openPage(link: Object): void;
    refreshPreferencesIfChanged(force: boolean): void;
  };
}

function openPageHost(tencentOpen: boolean): OpenPageHost {
  const host: OpenPageHost = {
    showShuangpin: false,
    showNineKeyFlick: false,
    showTencentVoice: tencentOpen,
    tencentBackRequest: 0,
    closedShuangpin: 0,
    opened: [],
    pendingLink: null,
    closeShuangpin(): void {
      host.closedShuangpin += 1;
    },
    closeNineKeyFlick(): void {},
    bridge: {
      openPage: (link: Object): void => {
        host.opened.push(link);
      },
      refreshPreferencesIfChanged: (_force: boolean): void => {},
    },
  };
  return host;
}

const recognizerSource = require("fs").readFileSync(
  `${__dirname}/../../../platforms/harmony/entry/src/main/ets/keyboard/input/HarmonyTencentRecognizer.ets`,
  "utf8",
);
const messageTextMethod = slice(
  recognizerSource,
  "  private messageText(",
  "\n  }\n",
  "HarmonyTencentRecognizer.messageText",
) + "\n  }\n";
interface MessageTextView {
  messageText(value: string | ArrayBuffer): string | null;
}
const utilStub = {
  TextDecoder: {
    create: (_encoding: string, _options: Object): { decodeWithStream(bytes: Uint8Array): string } => ({
      decodeWithStream: (_bytes: Uint8Array): string => "合成",
    }),
  },
};
const recognizerCompiled = require("module").stripTypeScriptTypes(
  `class TencentRecognizer {\n${messageTextMethod}\n}`,
);
const RecognizerClass: new () => MessageTextView = new Function(
  "util",
  "utf8Length",
  "TENCENT_ASR_MAX_MESSAGE_BYTES",
  `${recognizerCompiled}; return TencentRecognizer;`,
)(utilStub, utf8Length, TENCENT_ASR_MAX_MESSAGE_BYTES) as new () => MessageTextView;

async function main(): Promise<void> {
  console.log("Harmony Tencent voice panel adapter");

  // 外层 ok、内层 ok：显示内层文案；内层没有文案时给默认成功句。
  {
    const probe = panelProbe((): Promise<string> => Promise.resolve(
      credentialReply(true, { ok: true, message: "连接成功，腾讯云语音识别凭据有效。" })));
    await probe.view.test();
    check(probe.view.message === "连接成功，腾讯云语音识别凭据有效。",
      "成功信封显示共享层给的文案");
    check(probe.requests.length === 1 && probe.requests[0] === probe.view.testConfig(),
      "测试请求原样交给工作线程");
    check(probe.view.testing === false, "测试结束后退出忙碌状态");

    const noMessage = panelProbe((): Promise<string> => Promise.resolve(credentialReply(true, { ok: true })));
    await noMessage.view.test();
    check(noMessage.view.message === "连接成功，腾讯云语音识别凭据有效。", "内层没有文案时有默认成功句");
  }

  // 凭据失败：C ABI 外层仍然是 ok:true，结论在 value.ok；必须显示失败，不能显示成功。
  {
    const failed = panelProbe((): Promise<string> => Promise.resolve(
      credentialReply(true, { ok: false, message: "腾讯云认证失败（错误码 4002），请确认 AppID、SecretID 与 SecretKey。" })));
    await failed.view.test();
    check(failed.view.message === "腾讯云认证失败（错误码 4002），请确认 AppID、SecretID 与 SecretKey。",
      "外层 ok、内层失败的凭据必须显示失败文案");
    check(!failed.view.message.includes("连接成功"), "凭据失败不能显示成功");
  }
  {
    const failed = panelProbe((): Promise<string> => Promise.resolve(credentialReply(true, { ok: false })));
    await failed.view.test();
    check(failed.view.message === "测试失败，请检查凭据和网络。", "内层失败且没有文案时给固定失败句");
  }

  // 请求本身失败（外层 ok:false，只有 error）与工作线程抛异常都走同一句固定文案，不回显原文。
  {
    const failed = panelProbe((): Promise<string> => Promise.resolve(credentialReply(false, undefined)));
    await failed.view.test();
    check(failed.view.message === "测试失败，请检查凭据和网络。", "外层失败显示固定失败句");

    const thrown = panelProbe((): Promise<string> => Promise.reject(new Error("synthetic worker failure")));
    await thrown.view.test();
    check(thrown.view.message === "测试失败，请检查凭据和网络。", "工作线程异常显示固定失败句且不回显原文");
  }

  // 隐私与凭据缺口在联网前就被挡住，不调用工作线程。
  {
    consent.allowed = false;
    const blocked = panelProbe((): Promise<string> => Promise.resolve(credentialReply(true, { ok: true })));
    await blocked.view.test();
    check(blocked.view.message === "请先同意隐私政策", "未同意隐私政策时提示授权");
    check(blocked.requests.length === 0, "未同意隐私政策时不发起联网测试");
    consent.allowed = true;

    const missing = panelProbe((): Promise<string> => Promise.resolve(credentialReply(true, { ok: true })), "请填写腾讯云 SecretID");
    await missing.view.test();
    check(missing.view.message === "请填写腾讯云 SecretID", "凭据不全时显示缺项");
    check(missing.requests.length === 0, "凭据不全时不发起联网测试");
  }

  // 「尚未保存」只在 dirty 那一行显示：markChanged 不再把同一句话写进状态行。
  {
    const probe = panelProbe((): Promise<string> => Promise.resolve(credentialReply(true, { ok: true })));
    probe.view.message = "正在使用腾讯云 · 混元";
    probe.view.problem = "旧的错误";
    probe.view.markChanged();
    check(probe.view.dirty === true, "改动后标记未保存");
    check(probe.view.message === "", "改动后清掉旧状态，不重复「尚未保存」");
    check(probe.view.problem === "", "改动后清掉旧错误");
  }

  // 面板自己的返回按钮/系统返回走同一条确认：未保存时问，干净时直接退，忙碌时不动作。
  {
    const dirty = panelProbe((): Promise<string> => Promise.resolve(credentialReply(true, { ok: true })));
    dirty.view.dirty = true;
    dirty.view.askBack();
    check(dirty.dialogs.length === 1, "未保存时返回要问一次");
    check(dirty.backCalls === 0, "确认前不关面板");

    const clean = panelProbe((): Promise<string> => Promise.resolve(credentialReply(true, { ok: true })));
    clean.view.askBack();
    check(clean.backCalls === 1 && clean.dialogs.length === 0, "没有改动时返回直接关面板");

    const busy = panelProbe((): Promise<string> => Promise.resolve(credentialReply(true, { ok: true })));
    busy.view.busy = true;
    busy.view.dirty = true;
    busy.view.askBack();
    check(busy.dialogs.length === 0 && busy.backCalls === 0, "忙碌时不弹确认也不关闭");
  }

  // 外链跳转：腾讯面板开着时不能像普通面板那样直接关掉，交给与系统返回相同的确认；
  // 这次跳转先记下，用户离开面板时补发。
  {
    const open = createOpenPage({ onOpenPage: null });
    const tencent = openPageHost(true);
    open.call(tencent, { page: "voice", target: null });
    check(tencent.tencentBackRequest === 1, "外链到达时走与返回键相同的未保存确认");
    check(tencent.showTencentVoice === true, "不直接关掉腾讯面板");
    check(tencent.opened.length === 0, "面板在上面时不在它背后切页");
    check(tencent.pendingLink !== null, "被拦下的页面跳转先记下来");
    const blockedLink = tencent.pendingLink;
    closeTencentVoice.call(tencent);
    check(tencent.showTencentVoice === false, "离开面板后关闭它");
    check(tencent.opened.length === 1 && tencent.opened[0] === blockedLink,
      "确认离开后补上原本的页面跳转");
    check(tencent.pendingLink === null, "补过之后不再重复跳转");

    const plain = openPageHost(false);
    open.call(plain, { page: "voice", target: null });
    check(plain.opened.length === 1, "面板没开时外链照常打开目标页");
    check(plain.tencentBackRequest === 0, "面板没开时不触碰未保存确认");

    const shuangpin = openPageHost(false);
    shuangpin.showShuangpin = true;
    open.call(shuangpin, { page: "voice", target: null });
    check(shuangpin.closedShuangpin === 1 && shuangpin.opened.length === 1,
      "其他面板仍先关闭再打开目标页");
  }

  // 文本帧也按共享解码器的 1 MiB 上限拒绝；原始的 ArrayBuffer 分支保持原来的长度检查。
  {
    const recognizer = new RecognizerClass();
    check(recognizer.messageText("") === null, "空文本帧不接受");
    check(recognizer.messageText("合成") === "合成", "合法文本帧原样交出");
    const atLimit = "a".repeat(TENCENT_ASR_MAX_MESSAGE_BYTES);
    check(recognizer.messageText(atLimit) === atLimit, "恰好 1 MiB 的文本帧仍接受");
    check(recognizer.messageText(atLimit + "a") === null, "超过 1 MiB 的文本帧拒绝");
    const wideChars = "汉".repeat(Math.floor(TENCENT_ASR_MAX_MESSAGE_BYTES / 3) + 1);
    check(wideChars.length < TENCENT_ASR_MAX_MESSAGE_BYTES && utf8Length(wideChars) > TENCENT_ASR_MAX_MESSAGE_BYTES,
      "多字节样例按 UTF-16 长度没超、按 UTF-8 字节超了");
    check(recognizer.messageText(wideChars) === null, "文本帧的上限按 UTF-8 字节算");
    check(recognizer.messageText(new ArrayBuffer(16)) === "合成", "合法二进制帧交给解码器");
    check(recognizer.messageText(new ArrayBuffer(TENCENT_ASR_MAX_MESSAGE_BYTES + 1)) === null,
      "超过 1 MiB 的二进制帧拒绝");
  }

  console.log("  ok  腾讯云面板：凭据测试信封、未保存保护与外链跳转、文本帧长度上限");
}

main().catch((error: unknown) => {
  setTimeout(() => {
    throw error;
  });
});
