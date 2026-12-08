import { TextPolicy } from "../TextPolicy";
import { utf8Length } from "../Utf8";

/** 腾讯云流式识别每包 PCM 的字节数：16 kHz × 16 位 × 单声道 × 200 ms。 */
export const TENCENT_ASR_CHUNK_BYTES: number = 6400;
/** 两包之间的计划间隔；节拍锚在上一包的应发时刻，平均值正好 1 倍速，落后一个包内允许追平。 */
export const TENCENT_ASR_CHUNK_INTERVAL_MS: number = 200;
/** 录音结束后发给腾讯云的文本帧，不是豆包的二进制序号帧。 */
export const TENCENT_ASR_END_MESSAGE: string = '{"type":"end"}';
/** 单次录音上限，与共享层和腾讯云的限制一致。 */
export const TENCENT_ASR_MAX_MILLIS: number = 300000;
/** 300 秒 × 16 kHz × 16 位 × 单声道；用实际收到的 PCM 字节封顶，不靠墙钟估算。 */
export const TENCENT_ASR_MAX_PCM_BYTES: number = 16000 * 2 * 300;
/** 建立连接并收到业务握手的总时限；连接卡住不能等到录音上限。 */
export const TENCENT_ASR_STARTUP_TIMEOUT_MS: number = 15000;
/** 握手前只在内存里留 16 秒 PCM；比 15 秒握手期限多一秒，握手慢时先撞期限而不是队列上限。 */
export const TENCENT_ASR_MAX_PENDING_BYTES: number = 16000 * 2 * 16;

/** 从会话开始算，握手启动期限是否已过；供宿主计时和收尾等待共用。 */
export function tencentAsrStartupExpired(startedAt: number, now: number): boolean {
  return now - startedAt >= TENCENT_ASR_STARTUP_TIMEOUT_MS;
}

/** 握手前收集本机音频的结果；调用方按结果终止会话或继续等待。 */
export type TencentAsrAudioResult = "accepted" | "ignored" | "full" | "limit";

/**
 * 握手前的有界 PCM 队列：只保留完整偶数字节，最多 {@link TENCENT_ASR_MAX_PENDING_BYTES}。
 * 队列里有数据不代表已经上传；宿主只有在业务握手后才从这里取包。
 */
export class TencentAsrAudioQueue {
  private pending: Uint8Array = new Uint8Array(0);
  private recorded: number = 0;

  reset(): void {
    this.pending = new Uint8Array(0);
    this.recorded = 0;
  }

  pendingBytes(): number {
    return this.pending.length;
  }

  /** 本次会话录到的有效 PCM 字节数；静默结束和上限都按它判断。 */
  recordedBytes(): number {
    return this.recorded;
  }

  offer(data: Uint8Array): TencentAsrAudioResult {
    // 只保留完整的 16 位采样；半采样在队尾也不会成为奇数尾包。
    const usable: number = data.length - (data.length % 2);
    if (usable === 0) return "ignored";
    const remaining: number = TENCENT_ASR_MAX_PCM_BYTES - this.recorded;
    if (remaining <= 0) return "limit";
    const take: number = Math.min(usable, remaining);
    if (this.pending.length + take > TENCENT_ASR_MAX_PENDING_BYTES) return "full";
    const merged: Uint8Array = new Uint8Array(this.pending.length + take);
    merged.set(this.pending, 0);
    merged.set(data.subarray(0, take), this.pending.length);
    this.pending = merged;
    this.recorded += take;
    // 到达 300 秒音频上限时先停止采集，再按正常节奏排空剩余 PCM 和 end。
    return this.recorded >= TENCENT_ASR_MAX_PCM_BYTES ? "limit" : "accepted";
  }

  /** 取出一整包 6400 字节；不足一包时返回 null。 */
  takeChunk(): Uint8Array | null {
    if (this.pending.length < TENCENT_ASR_CHUNK_BYTES) return null;
    const chunk: Uint8Array = this.pending.slice(0, TENCENT_ASR_CHUNK_BYTES);
    this.pending = this.pending.slice(TENCENT_ASR_CHUNK_BYTES);
    return chunk;
  }

  /** 收尾时取出不足一包的偶数尾包，并丢掉最后一个半采样。 */
  takeTail(): Uint8Array | null {
    const length: number = this.pending.length - (this.pending.length % 2);
    const tail: Uint8Array | null = length > 0 ? this.pending.slice(0, length) : null;
    this.pending = new Uint8Array(0);
    return tail;
  }
}

/** 一帧原始回包的上限；与共享解码器的 1 MiB 相同，宿主也用它挡住字符串帧。 */
export const TENCENT_ASR_MAX_MESSAGE_BYTES: number = 1048576;
const MAX_URL_BYTES: number = 2048;
const MAX_SEGMENTS: number = 1024;
const MAX_TEXT_CHARS: number = 10000;

/** 只暴露给 ArkTS 的两个共享入口；签名与按句拼接仍由 Rust 实现。 */
export interface TencentAsrNativeBridge {
  websocketUrl(request: string): string;
  decodeMessage(request: string): string;
}

export interface TencentAsrCredentials {
  appId: string;
  secretId: string;
  secretKey: string;
  model: string;
  enableItn: boolean;
  enablePunc: boolean;
}

export interface TencentAsrSegment {
  text: string;
  stable: boolean;
}

export interface TencentAsrDecoded {
  handshake: boolean;
  last: boolean;
  errorCode: number | null;
  segments: TencentAsrSegment[];
  text: string;
}

export interface TencentAsrFailure {
  code: number;
  message: string;
}

/** 会话动作；`none` 表示重复或晚到的帧不改变上屏状态。 */
export interface TencentAsrOutcome {
  kind: "none" | "handshake" | "partial" | "final" | "error";
  text: string;
  failure: TencentAsrFailure | null;
  /** 没有有效音频的空完成：上层只清理聆听状态，不当作识别结果提示。 */
  silent?: boolean;
}

/** 松手后的收尾方式：没录到有效音频就静默完成，否则等握手或直接排空。 */
export type TencentAsrFinishPlan = "silent" | "await-handshake" | "drain";

interface TencentAsrUrlRequest {
  app_id: string;
  secret_id: string;
  secret_key: string;
  model: string;
  enable_itn: boolean;
  enable_punc: boolean;
}

interface TencentAsrDecodeRequest {
  segments: TencentAsrSegment[];
  message: string;
}

function record(value: unknown): Record<string, Object> | null {
  return value !== undefined && value !== null && typeof value === "object" && !Array.isArray(value)
    ? (value as Record<string, Object>)
    : null;
}

/** 解共享层的标准 `{ok,value}` 信封；错误正文不向上传递，调用方只看到固定文案。 */
export function tencentAsrEnvelope(reply: string): Record<string, Object> | null {
  if (reply.length === 0 || utf8Length(reply) > 2 * TENCENT_ASR_MAX_MESSAGE_BYTES) return null;
  try {
    const envelope: Record<string, Object> | null = record(JSON.parse(reply));
    if (envelope === null || envelope.ok !== true) return null;
    return record(envelope.value);
  } catch {
    return null;
  }
}

function stringField(value: Record<string, Object>, key: string): string | null {
  const field: Object | undefined = value[key];
  return typeof field === "string" ? (field as string) : null;
}

function integerField(value: Record<string, Object>, key: string): number | null {
  const field: Object | undefined = value[key];
  return typeof field === "number" && Number.isSafeInteger(field) ? (field as number) : null;
}

/** 腾讯云错误码只按数字映射；任何情况下都不回显远端正文或签名地址。 */
export function tencentAsrServiceFailure(code: number): TencentAsrFailure {
  if (code === 4002) {
    return { code: code, message: "腾讯云认证失败（错误码 4002），请确认 AppID、SecretID 与 SecretKey。" };
  }
  if (code === 4003) {
    return { code: code, message: "腾讯云语音识别服务未开通（错误码 4003）。" };
  }
  if (code === 4004 || code === 4005) {
    return { code: code, message: `腾讯云语音识别资源包耗尽或账号欠费（错误码 ${code}）。` };
  }
  if (code === 4006) {
    return { code: code, message: "腾讯云语音识别并发或请求过多（错误码 4006），请稍后重试。" };
  }
  return { code: code, message: `腾讯云语音识别失败（错误码 ${code}）。` };
}

/** 把录音切成 6400 字节一包，按计划节拍每 200 ms 放行一包；完成延迟不累积，落后一个包内允许追平。 */
export class TencentAsrPacer {
  private nextSendAt: number = 0;

  reset(now: number): void {
    this.nextSendAt = now;
  }

  ready(now: number): boolean {
    return now >= this.nextSendAt;
  }

  due(now: number, available: number): boolean {
    return available >= TENCENT_ASR_CHUNK_BYTES && this.ready(now);
  }

  /** 距离下一次允许发送还有多少毫秒。 */
  remaining(now: number): number {
    return Math.max(0, this.nextSendAt - now);
  }

  /**
   * 实际一包发送完成后才调用。下一包的应发时刻从上一次的应发时刻 + 200 ms 算起，而不是从完成时刻
   * 算起：发送耗时和 50 ms 轮询的延迟只平移一次、不会每包累积，平均发送速率正好 1 倍速，
   * 采集端（恒为实时）就不会把有界队列越填越满。
   *
   * 完成晚于应发时刻时下一包立即放行追平；但落后超过一个包（网络卡顿）时从当前时刻重新起算，
   * 不把多包连在一起突发，避免服务端按超过 1:1 实时率拒绝。
   */
  sent(now: number): void {
    const scheduled: number = this.nextSendAt + TENCENT_ASR_CHUNK_INTERVAL_MS;
    this.nextSendAt = scheduled >= now - TENCENT_ASR_CHUNK_INTERVAL_MS
      ? scheduled
      : now + TENCENT_ASR_CHUNK_INTERVAL_MS;
  }
}

/**
 * 共享腾讯云接口的薄适配：每次会话现取签名地址，解码时只保存 Rust 返回的分句，
 * 不重复实现 HMAC、查询串顺序或按 index 拼接。签名地址、原始回包和转写全文都不落日志。
 */
export class TencentAsrProtocol {
  private segments: TencentAsrSegment[] = [];
  private failureCode: number = 0;
  private failureMessage: string = "";

  constructor(private bridge: TencentAsrNativeBridge) {}

  reset(): void {
    this.segments = [];
    this.clearFailure();
  }

  failure(): TencentAsrFailure | null {
    return this.failureCode === 0
      ? null
      : { code: this.failureCode, message: this.failureMessage };
  }

  /** 每次调用都会新建一条五分钟有效的签名地址；调用方只把它交给本次连接，不缓存、不持久化。 */
  signedUrl(credentials: TencentAsrCredentials): string | null {
    this.clearFailure();
    const request: TencentAsrUrlRequest = {
      app_id: credentials.appId,
      secret_id: credentials.secretId,
      secret_key: credentials.secretKey,
      model: credentials.model,
      enable_itn: credentials.enableItn,
      enable_punc: credentials.enablePunc,
    };
    let reply: string = "";
    try {
      reply = this.bridge.websocketUrl(JSON.stringify(request));
    } catch {
      return this.fail(2, "腾讯云语音识别配置无效（错误码 2）。");
    }
    const value: Record<string, Object> | null = tencentAsrEnvelope(reply);
    const url: string | null = value === null ? null : stringField(value, "url");
    if (url === null || url.length === 0 || utf8Length(url) > MAX_URL_BYTES
      || TextPolicy.hasControl(url) || url.indexOf(" ") >= 0
      || !url.startsWith("wss://asr.cloud.tencent.com/asr/v2/")) {
      return this.fail(2, "腾讯云语音识别配置无效（错误码 2）。");
    }
    return url;
  }

  /** 解一帧文字消息并保存新的分句；失败或错误帧都不保留不可信的历史转写。 */
  decode(message: string): TencentAsrDecoded | null {
    this.clearFailure();
    if (message.length === 0 || utf8Length(message) > TENCENT_ASR_MAX_MESSAGE_BYTES) {
      return this.decodeFailure();
    }
    const request: TencentAsrDecodeRequest = {
      segments: this.segments.map((segment: TencentAsrSegment): TencentAsrSegment => ({
        text: segment.text,
        stable: segment.stable,
      })),
      message: message,
    };
    let reply: string = "";
    try {
      reply = this.bridge.decodeMessage(JSON.stringify(request));
    } catch {
      return this.decodeFailure();
    }
    const value: Record<string, Object> | null = tencentAsrEnvelope(reply);
    if (value === null) return this.decodeFailure();
    const handshake: Object | undefined = value.handshake;
    const last: Object | undefined = value.last;
    const text: string | null = stringField(value, "text");
    const returned: Object | undefined = value.segments;
    if (typeof handshake !== "boolean" || typeof last !== "boolean" || text === null
      || !Array.isArray(returned)) {
      return this.decodeFailure();
    }
    if (text.indexOf("\0") >= 0 || utf8Length(text) > TENCENT_ASR_MAX_MESSAGE_BYTES) {
      return this.decodeFailure();
    }
    const errorCode: number | null = value.error_code === undefined || value.error_code === null
      ? null : integerField(value, "error_code");
    if (errorCode !== null) {
      // 服务端错误不携带历史转写；本会话也不留下不再可信的分句。
      this.segments = [];
      const failure: TencentAsrFailure = tencentAsrServiceFailure(errorCode);
      this.failureCode = failure.code;
      this.failureMessage = failure.message;
      return {
        handshake: false,
        last: true,
        errorCode: errorCode,
        segments: [],
        text: "",
      };
    }
    if (value.error_code !== undefined && value.error_code !== null && errorCode === null) {
      return this.decodeFailure();
    }
    const next: TencentAsrSegment[] = [];
    let characters: number = 0;
    for (const item of returned) {
      const segment: Record<string, Object> | null = record(item);
      const segmentText: string | null = segment === null ? null : stringField(segment, "text");
      const stable: Object | undefined = segment === null ? undefined : segment.stable;
      if (segmentText === null || typeof stable !== "boolean"
        || segmentText.indexOf("\0") >= 0) {
        return this.decodeFailure();
      }
      characters += TextPolicy.characters(segmentText).length;
      if (next.length >= MAX_SEGMENTS || characters > MAX_TEXT_CHARS) {
        return this.decodeFailure();
      }
      next.push({ text: segmentText, stable: stable as boolean });
    }
    this.segments = next;
    return {
      handshake: handshake as boolean,
      last: last as boolean,
      errorCode: null,
      segments: next.map((segment: TencentAsrSegment): TencentAsrSegment => ({
        text: segment.text,
        stable: segment.stable,
      })),
      text: text,
    };
  }

  private decodeFailure(): null {
    this.fail(1, "腾讯云语音识别返回了无法解析的数据（错误码 1）。");
    return null;
  }

  private clearFailure(): void {
    this.failureCode = 0;
    this.failureMessage = "";
  }

  private fail(code: number, message: string): null {
    this.failureCode = code;
    this.failureMessage = message;
    return null;
  }
}

/**
 * 一次腾讯云识别会话的状态机：先收到有效 `code=0` 握手才允许上传；只有发送 end 之后
 * 的 `final=1` 才算成功，提前 final、错误帧、断线和取消都不会产生迟到的最终结果。
 * end 的写入还没确认时收到的 final 先扣在会话里，等这次写成功后才交出。
 */
export class TencentAsrSession {
  private readonly protocol: TencentAsrProtocol;
  private handshakeReceived: boolean = false;
  private endSent: boolean = false;
  private endWriteConfirmed: boolean = false;
  private endWriteLost: boolean = false;
  private heldFinalText: string | null = null;
  private cancelled: boolean = false;
  private finalDelivered: boolean = false;
  private lastText: string = "";
  private failureState: TencentAsrFailure | null = null;

  constructor(bridge: TencentAsrNativeBridge) {
    this.protocol = new TencentAsrProtocol(bridge);
  }

  /** 为本次会话签名；失败时返回 null，调用方不得连接或上传任何 PCM。 */
  begin(credentials: TencentAsrCredentials): string | null {
    this.handshakeReceived = false;
    this.endSent = false;
    this.endWriteConfirmed = false;
    this.endWriteLost = false;
    this.heldFinalText = null;
    this.cancelled = false;
    this.finalDelivered = false;
    this.lastText = "";
    this.failureState = null;
    this.protocol.reset();
    const url: string | null = this.protocol.signedUrl(credentials);
    if (url === null) this.failureState = this.protocol.failure();
    return url;
  }

  handshake(): boolean {
    return this.handshakeReceived;
  }

  finished(): boolean {
    return this.finalDelivered || this.cancelled || this.failureState !== null;
  }

  failure(): TencentAsrFailure | null {
    return this.failureState;
  }

  /** 当前是否允许取包上传：握手前、end 之后、取消或失败后都为否。 */
  canUpload(): boolean {
    return !this.cancelled && !this.finalDelivered && this.failureState === null
      && this.handshakeReceived && !this.endSent;
  }

  /** 松手后的收尾方式；没有有效音频时连握手都不等，直接静默完成。 */
  finishPlan(hasAudio: boolean): TencentAsrFinishPlan {
    if (!hasAudio) return "silent";
    return this.handshakeReceived ? "drain" : "await-handshake";
  }

  /** 没有录到声音、也没有可发送的 PCM：交一个空完成，让上层退出「识别中」。 */
  finishEmpty(): TencentAsrOutcome {
    if (this.cancelled || this.finalDelivered || this.failureState !== null) {
      return { kind: "none", text: "", failure: null };
    }
    this.finalDelivered = true;
    return { kind: "final", text: "", failure: null, silent: true };
  }

  /** 所有 PCM 已交给 end 的发送；之后收到的 `final=1` 先扣住，等写完成确认。 */
  markEndSent(): void {
    if (this.cancelled || !this.handshakeReceived || this.failureState !== null || this.endSent) return;
    this.endSent = true;
    this.endWriteConfirmed = false;
    this.endWriteLost = false;
    this.heldFinalText = null;
  }

  /** end 的 socket 写成功后调用；扣住的 final 只在这里交出。 */
  endWriteSucceeded(): TencentAsrOutcome | null {
    if (this.cancelled || this.failureState !== null || !this.endSent || this.endWriteLost) {
      return null;
    }
    this.endWriteConfirmed = true;
    if (this.heldFinalText === null || this.finalDelivered) return null;
    const text: string = this.heldFinalText;
    this.heldFinalText = null;
    this.finalDelivered = true;
    this.lastText = text;
    return { kind: "final", text: text, failure: null };
  }

  /** end 的 socket 写失败：即使已经抢到 final 也不能再交结果。 */
  endWriteFailed(): void {
    this.endWriteLost = true;
    this.heldFinalText = null;
  }

  cancel(): void {
    this.cancelled = true;
    this.failureState = null;
    this.heldFinalText = null;
  }

  /**
   * socket close：已经完整收到的 final（哪怕还在等 end 的写确认）不当作断线；
   * 没有 final 的关闭仍是错误 9。
   */
  socketClosed(): TencentAsrOutcome {
    if (this.cancelled || this.finalDelivered || this.failureState !== null) {
      return { kind: "none", text: "", failure: null };
    }
    if (this.heldFinalText !== null) return { kind: "none", text: "", failure: null };
    return this.fail({ code: 9, message: "腾讯云语音识别连接中断（错误码 9）。" });
  }

  accept(message: string): TencentAsrOutcome {
    if (this.cancelled || this.finalDelivered || this.failureState !== null || this.endWriteLost) {
      return { kind: "none", text: "", failure: null };
    }
    const decoded: TencentAsrDecoded | null = this.protocol.decode(message);
    if (decoded === null) {
      return this.fail(this.protocol.failure() ?? {
        code: 1,
        message: "腾讯云语音识别返回了无法解析的数据（错误码 1）。",
      });
    }
    if (decoded.errorCode !== null) {
      return this.fail(tencentAsrServiceFailure(decoded.errorCode));
    }
    // 发送 end 之前就收到 final 是协议错误，绝不当作成功结果上屏。
    if (decoded.last && !this.endSent) {
      return this.fail({ code: 3, message: "腾讯云语音识别提前结束（错误码 3）。" });
    }
    if (decoded.handshake) {
      const first: boolean = !this.handshakeReceived;
      this.handshakeReceived = true;
      if (decoded.text.length > 0) this.lastText = decoded.text;
      return { kind: first ? "handshake" : "none", text: "", failure: null };
    }
    if (!this.handshakeReceived) {
      if (decoded.text.length > 0) {
        return this.fail({ code: 4, message: "腾讯云语音识别握手失败（错误码 4）。" });
      }
      return { kind: "none", text: "", failure: null };
    }
    if (decoded.last) {
      // end 的写还在路上：先扣住这一帧，写成功后再由 endWriteSucceeded 交出；
      // 不把空 final 换成上一帧的 partial，Rust 已按分句返回全文。
      if (!this.endWriteConfirmed) {
        this.heldFinalText = decoded.text;
        return { kind: "none", text: "", failure: null };
      }
      this.finalDelivered = true;
      this.lastText = decoded.text;
      return { kind: "final", text: decoded.text, failure: null };
    }
    if (decoded.text.length === 0 || decoded.text === this.lastText) {
      return { kind: "none", text: "", failure: null };
    }
    this.lastText = decoded.text;
    return { kind: "partial", text: decoded.text, failure: null };
  }

  private fail(failure: TencentAsrFailure): TencentAsrOutcome {
    this.failureState = failure;
    return { kind: "error", text: "", failure: failure };
  }
}
