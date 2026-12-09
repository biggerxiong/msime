import webSocket from '@ohos.net.webSocket';
import util from '@ohos.util';
import { systemDateTime } from '@kit.BasicServicesKit';
import client from 'libmsimeclient.so';
import { HarmonyPcmCapture, PcmChunkHandler } from './HarmonyPcmCapture';
import { utf8Length } from '../Utf8';
import { TencentCredentialPolicy, VoiceInputConfiguration } from './VoiceInputConfiguration';
import {
  TENCENT_ASR_CHUNK_BYTES,
  TENCENT_ASR_END_MESSAGE,
  TENCENT_ASR_MAX_MESSAGE_BYTES,
  TENCENT_ASR_MAX_MILLIS,
  TENCENT_ASR_STARTUP_TIMEOUT_MS,
  TencentAsrAudioQueue,
  TencentAsrCredentials,
  TencentAsrFinishPlan,
  TencentAsrOutcome,
  TencentAsrPacer,
  TencentAsrSession,
  tencentAsrStartupExpired,
} from './TencentAsrProtocol';

const FINAL_TIMEOUT_MS: number = 15000;
const PUMP_INTERVAL_MS: number = 50;
const HANDSHAKE_TIMEOUT_MESSAGE: string =
  '腾讯云语音识别连接或握手超时（错误码 5）。';

export type TencentResultHandler = (text: string, final: boolean, silent?: boolean) => void;
export type TencentErrorHandler = (message: string) => void;

/**
 * 腾讯云混元流式识别：复用键盘的 16 kHz PCM 采集、会话代次和发送队列，只在共享层
 * 给出的官方签名地址上连接。会话被允许后本地采集和 WSS 连接并行启动；业务握手前
 * 音频只进有界内存队列，不发 PCM/end，也不写盘。握手后由 `pump` 按 200 ms 一包
 * 排空，平均 1 倍速，最多追平一个包。松手先停麦克风：没有有效音频就静默交出空完成；有音频时最多
 * 等原来的 15 秒启动期限，握手成功后排空队列（含偶数尾包）再发文本 end，只有其后的
 * `final=1` 才算成功。任何时刻最多一笔 socket.send 在途，签名地址、原始回包和转写
 * 全文都不写日志、不持久化。
 */
export class HarmonyTencentRecognizer {
  private socket: webSocket.WebSocket | undefined = undefined;
  private readonly capture: HarmonyPcmCapture = new HarmonyPcmCapture();
  private sessionToken: number = 0;
  private running: boolean = false;
  private stopping: boolean = false;
  private settled: boolean = false;
  private readonly audio: TencentAsrAudioQueue = new TencentAsrAudioQueue();
  private readonly pacer: TencentAsrPacer = new TencentAsrPacer();
  private startedAt: number = 0;
  private sending: boolean = false;
  private pumpTimer: number = -1;
  private startupTimer: number = -1;
  private limitTimer: number = -1;
  private finalTimer: number = -1;
  private resultHandler: TencentResultHandler | undefined = undefined;
  private errorHandler: TencentErrorHandler | undefined = undefined;
  /** 只用来算电平，不保存也不改动麦克风数据。 */
  private chunkObserver: PcmChunkHandler | undefined = undefined;
  private currentConfig: VoiceInputConfiguration | undefined = undefined;
  private session: TencentAsrSession = new TencentAsrSession({
    websocketUrl: (request: string): string => client.tencentAsrWebsocketUrl(request),
    decodeMessage: (request: string): string => client.tencentAsrDecodeMessage(request),
  });

  isActive(): boolean {
    return this.running || this.socket !== undefined || this.capture.isActive();
  }

  async start(config: VoiceInputConfiguration, onResult: TencentResultHandler,
    onError: TencentErrorHandler, onChunk: PcmChunkHandler | undefined = undefined): Promise<void> {
    if (this.isActive()) throw new Error('腾讯云语音识别正在进行');
    if (config.asr_provider !== 'tencent') throw new Error('当前不是腾讯云语音识别');
    const missing: string | null = TencentCredentialPolicy.missing(config);
    if (missing !== null) throw new Error(missing);
    const token: number = this.sessionToken + 1;
    this.sessionToken = token;
    this.resultHandler = onResult;
    this.errorHandler = onError;
    this.chunkObserver = onChunk;
    this.currentConfig = config;
    this.running = true;
    this.stopping = false;
    this.settled = false;
    this.audio.reset();
    this.sending = false;
    this.pacer.reset(this.now());
    this.session = new TencentAsrSession({
      websocketUrl: (request: string): string => client.tencentAsrWebsocketUrl(request),
      decodeMessage: (request: string): string => client.tencentAsrDecodeMessage(request),
    });
    const credentials: TencentAsrCredentials = {
      appId: TencentCredentialPolicy.appId(config),
      secretId: TencentCredentialPolicy.secretId(config),
      secretKey: TencentCredentialPolicy.secretKey(config),
      model: TencentCredentialPolicy.model(config),
      enableItn: config.doubao_enable_itn,
      enablePunc: config.doubao_enable_punc,
    };
    // 每次会话现取五分钟有效的签名地址；它只活在这个局部变量和 socket 连接调用里。
    let url: string | null = null;
    try {
      url = this.session.begin(credentials);
    } catch {
      await this.fail('腾讯云语音识别配置无效（错误码 2）。', token);
      return;
    }
    if (url === null) {
      const message: string = this.session.failure()?.message ?? '腾讯云语音识别配置无效（错误码 2）。';
      await this.fail(message, token);
      return;
    }
    const socket: webSocket.WebSocket = webSocket.createWebSocket();
    this.socket = socket;
    socket.on('error', (): void => {
      if (this.isCurrent(token, socket)) void this.fail('腾讯云语音识别连接失败（错误码 5）。', token);
    });
    socket.on('close', (_error: Object, _result: webSocket.CloseResult): void => {
      if (!this.isCurrent(token, socket) || this.settled) return;
      // 已经完整收到的 final 不在正常关闭时丢掉；没有 final 的关闭才按断线上报。
      const outcome: TencentAsrOutcome = this.session.socketClosed();
      if (outcome.kind === 'error') {
        void this.fail(outcome.failure?.message ?? '腾讯云语音识别连接中断（错误码 9）。', token);
      }
    });
    socket.on('message', (_error: Object, value: string | ArrayBuffer): void => {
      if (this.isCurrent(token, socket)) this.receive(value, token, socket);
    });
    // 收尾等待按这个计时器的同一段期限算，不在松手时重新计时。
    this.startedAt = this.now();
    this.startupTimer = setTimeout((): void => {
      if (this.isCurrent(token, socket) && !this.settled && !this.session.handshake()) {
        void this.fail(HANDSHAKE_TIMEOUT_MESSAGE, token);
      }
    }, TENCENT_ASR_STARTUP_TIMEOUT_MS);
    this.limitTimer = setTimeout((): void => {
      if (this.isCurrent(token, socket) && !this.settled) this.stop();
    }, TENCENT_ASR_MAX_MILLIS);
    // 隐私闸门、本机签名和用户启动都已通过：本地采集和 WSS 连接从现在起并行推进。
    void this.startCapture(token, socket);
    try {
      // 只使用现有公开连接选项；没有可证明的禁止重定向字段，就不编造属性或自定义 TLS。
      const options: webSocket.WebSocketRequestOptions = {};
      const connected: boolean = await socket.connect(url, options);
      if (!this.isCurrent(token, socket) || this.settled) return;
      if (!connected) {
        await this.fail('腾讯云语音识别连接失败（错误码 5）。', token);
        return;
      }
      if (this.stopping) return;
      // 业务握手由服务端主动下发；采集从 start 起就在本地队列里等它。
    } catch {
      if (!this.isCurrent(token, socket) || this.settled) return;
      await this.fail('腾讯云语音识别连接失败（错误码 5）。', token);
    }
  }

  stop(): void {
    if (!this.running || this.stopping || this.settled) return;
    this.stopping = true;
    void this.finish();
  }

  cancel(): void {
    this.sessionToken += 1;
    this.stopping = true;
    this.settled = true;
    this.running = false;
    this.clearTimers();
    this.session.cancel();
    void this.capture.stop();
    const socket: webSocket.WebSocket | undefined = this.socket;
    this.socket = undefined;
    if (socket !== undefined) socket.close().catch((): void => undefined);
    this.resultHandler = undefined;
    this.errorHandler = undefined;
    this.chunkObserver = undefined;
    this.audio.reset();
    this.currentConfig = undefined;
    this.sending = false;
  }

  shutdown(): void {
    this.cancel();
  }

  private receive(value: string | ArrayBuffer, token: number, socket: webSocket.WebSocket): void {
    if (!this.isCurrent(token, socket) || this.settled) return;
    const message: string | null = this.messageText(value);
    if (message === null) {
      void this.fail('腾讯云语音识别返回了无法解析的数据（错误码 1）。', token);
      return;
    }
    const outcome: TencentAsrOutcome = this.session.accept(message);
    if (outcome.kind === 'error') {
      void this.fail(outcome.failure?.message ?? '腾讯云语音识别失败。', token);
      return;
    }
    if (outcome.kind === 'handshake') {
      this.clearStartupTimer();
      // 握手刚到时不把积压连在第一批里补发：从这一刻重新起拍，第一包立即发、下一包 200 ms 后，
      // 避免两包挤在一起被服务端按超过 1:1 实时率拒绝。
      this.pacer.reset(this.now());
      // 松手收尾时不再启动自动排空；finish 会等这次握手并按节奏把队列和 end 发完。
      if (!this.stopping && this.pumpTimer === -1) {
        this.pumpTimer = setInterval((): void => this.pump(token), PUMP_INTERVAL_MS);
      }
      return;
    }
    if (outcome.kind === 'partial') {
      // 发送 end 之后不再把中间结果当上屏内容；成功的最终结果只来自 end 后的 last。
      if (!this.stopping && outcome.text.length > 0 && this.resultHandler !== undefined) {
        this.resultHandler(outcome.text, false);
      }
      return;
    }
    if (outcome.kind === 'final') {
      void this.deliverFinal(outcome.text, token, socket);
    }
  }

  /** 建立本地采集；握手前后都只把音频交给有界队列，上传由 `pump` 在握手后决定。 */
  private async startCapture(token: number, socket: webSocket.WebSocket): Promise<void> {
    const config: VoiceInputConfiguration | undefined = this.currentConfig;
    if (config === undefined || !this.isCurrent(token, socket) || this.settled) return;
    let started: boolean = false;
    try {
      started = await this.capture.start(config.capture_backend, config.capture_device,
        (data: ArrayBuffer): void => this.onAudio(data, token, socket));
    } catch {
      if (this.isCurrent(token, socket) && !this.settled && !this.stopping) {
        await this.fail('腾讯云语音采集启动失败（错误码 5）。', token);
      }
      return;
    }
    if (!this.isCurrent(token, socket) || this.settled) return;
    if (!started) {
      // 新会话已经接管麦克风时不能再 stop，否则会把它的采集代数一起作废。
      await this.capture.stop();
      if (this.isCurrent(token, socket) && !this.settled && !this.stopping) {
        await this.fail('腾讯云语音采集启动失败（错误码 5）。', token);
      }
    }
  }

  private onAudio(data: ArrayBuffer, token: number, socket: webSocket.WebSocket): void {
    if (!this.isCurrent(token, socket) || this.settled || this.stopping) return;
    if (data.byteLength === 0) return;
    if (this.chunkObserver !== undefined) this.chunkObserver(data);
    const result: string = this.audio.offer(new Uint8Array(data));
    if (result === 'full') {
      void this.fail('腾讯云语音识别音频队列已满（错误码 10）。', token);
      return;
    }
    if (result === 'limit') {
      // 到达 300 秒音频上限时先停止采集，再按正常节奏排空剩余 PCM 和 end。
      this.stop();
      return;
    }
    if (result === 'ignored') return;
    // 握手前队列只进不出；canUpload 在会话层保证一帧都不会发。
    this.pump(token);
  }

  private pump(token: number): void {
    if (token !== this.sessionToken || this.settled || this.stopping || this.sending
      || !this.session.canUpload()) return;
    const now: number = this.now();
    if (!this.pacer.due(now, this.audio.pendingBytes())) return;
    const chunk: Uint8Array | null = this.audio.takeChunk();
    if (chunk === null) return;
    void this.sendFrame(chunk.buffer as ArrayBuffer, token).then((sent: boolean): void => {
      if (!sent) {
        if (this.isCurrent(token, this.socket)) {
          void this.fail('腾讯云语音识别音频发送失败（错误码 6）。', token);
        }
        return;
      }
      if (!this.stopping) this.pump(token);
    });
  }

  private async finish(): Promise<void> {
    if (this.settled) return;
    this.stopping = true;
    const token: number = this.sessionToken;
    const socket: webSocket.WebSocket | undefined = this.socket;
    // 只停自动排期，不取消 15 秒启动计时：接下来停麦克风时握手可能还在路上。
    this.clearPumpTimer();
    this.clearLimitTimer();
    if (socket === undefined) {
      await this.capture.stop();
      if (!this.isCurrent(token, socket) || this.settled) return;
      await this.fail('腾讯云语音识别未完成（错误码 4）。', token);
      return;
    }
    // 松手后 onAudio 不再收新数据；先按此刻的有效音频定下收尾方式，空结束不会被随后的断开覆盖。
    const plan: TencentAsrFinishPlan = this.session.finishPlan(this.audio.recordedBytes() > 0);
    if (plan === 'silent') {
      // 没有有效音频：不报错、不沿用旧 partial，交一个空完成让上层退出「识别中」。
      const empty: TencentAsrOutcome = this.session.finishEmpty();
      if (empty.kind === 'final') {
        await this.deliverFinal(empty.text, token, socket, empty.silent === true);
      }
      return;
    }
    // 先停本机麦克风；等握手期间仍不取消启动计时。
    await this.capture.stop();
    if (!this.isCurrent(token, socket) || this.settled) return;
    if (plan === 'await-handshake') {
      const ready: boolean = await this.waitForHandshake(token, socket);
      if (!this.isCurrent(token, socket) || this.settled) return;
      if (!ready) {
        await this.fail(HANDSHAKE_TIMEOUT_MESSAGE, token);
        return;
      }
    }
    if (!this.isCurrent(token, socket) || this.settled) return;
    // 先等可能在途的自动排空，再按一包/200 ms 补发；平均 1 倍速，最多追平一个包。
    if (!await this.waitForSendBounded(token, socket)) {
      if (this.isCurrent(token, socket) && !this.settled) {
        await this.fail('腾讯云语音识别音频发送失败（错误码 6）。', token);
      }
      return;
    }
    while (this.audio.pendingBytes() >= TENCENT_ASR_CHUNK_BYTES) {
      if (!await this.waitForSendSlot(token, socket)) return;
      const chunk: Uint8Array | null = this.audio.takeChunk();
      if (chunk === null) break;
      if (!await this.sendFrameBounded(chunk.buffer as ArrayBuffer, token, socket)) {
        if (this.isCurrent(token, socket) && !this.settled) {
          await this.fail('腾讯云语音识别音频发送失败（错误码 6）。', token);
        }
        return;
      }
    }
    const tail: Uint8Array | null = this.audio.takeTail();
    if (tail !== null) {
      if (!await this.waitForSendSlot(token, socket)) return;
      if (!await this.sendFrameBounded(tail.buffer as ArrayBuffer, token, socket)) {
        if (this.isCurrent(token, socket) && !this.settled) {
          await this.fail('腾讯云语音识别音频发送失败（错误码 6）。', token);
        }
        return;
      }
    }
    if (!this.isCurrent(token, socket) || this.settled) return;
    // 尾包仍是裸 PCM 二进制，之后才是结束文本帧；end 发出后才接受 final。
    this.session.markEndSent();
    if (!await this.sendFrameBounded(TENCENT_ASR_END_MESSAGE, token, socket)) {
      // 写失败时即使 final 已经抢到也不能交结果；新会话已经接管时不要碰它的会话状态。
      if (this.isCurrent(token, socket)) this.session.endWriteFailed();
      if (this.isCurrent(token, socket) && !this.settled) {
        await this.fail('腾讯云语音识别结束帧发送失败（错误码 7）。', token);
      }
      return;
    }
    if (!this.isCurrent(token, socket) || this.settled) return;
    // end 的写已经成功；写期间扣住的 final 在这里补交，没收到就继续等。
    const confirmed: TencentAsrOutcome | null = this.session.endWriteSucceeded();
    if (confirmed !== null && confirmed.kind === 'final') {
      await this.deliverFinal(confirmed.text, token, socket);
      return;
    }
    this.finalTimer = setTimeout((): void => {
      if (this.isCurrent(token, socket) && !this.settled) {
        void this.fail('腾讯云语音识别未返回最终结果（错误码 8）。', token);
      }
    }, FINAL_TIMEOUT_MS);
  }

  /** 早松手时等业务握手，最多到会话开始时的 15 秒启动期限。 */
  private async waitForHandshake(token: number, socket: webSocket.WebSocket): Promise<boolean> {
    for (;;) {
      if (!this.isCurrent(token, socket) || this.settled) return false;
      if (this.session.handshake()) return true;
      if (tencentAsrStartupExpired(this.startedAt, this.now())) return false;
      await new Promise<void>((resolve: () => void): void => {
        setTimeout(resolve, PUMP_INTERVAL_MS);
      });
    }
  }

  /** 等已经在途的那笔发送结束；取消、会话失效或超时都返回 false，收尾不会无限等。 */
  private async waitForSendBounded(token: number, socket: webSocket.WebSocket): Promise<boolean> {
    const deadline: number = this.now() + FINAL_TIMEOUT_MS;
    while (this.isCurrent(token, socket) && !this.settled && this.sending) {
      if (this.now() >= deadline) return false;
      await new Promise<void>((resolve: () => void): void => {
        setTimeout(resolve, PUMP_INTERVAL_MS);
      });
    }
    return this.isCurrent(token, socket) && !this.settled && !this.sending;
  }

  /** 收尾发送也限时；超时后调用方按发送失败清理，取消时立刻返回 false。 */
  private async sendFrameBounded(frame: string | ArrayBuffer, token: number,
                                 socket: webSocket.WebSocket): Promise<boolean> {
    const completion: Promise<boolean> = this.sendFrame(frame, token);
    if (!this.sending) return await completion;
    if (!await this.waitForSendBounded(token, socket)) return false;
    return await completion;
  }

  private sendFrame(frame: string | ArrayBuffer, token: number): Promise<boolean> {
    const socket: webSocket.WebSocket | undefined = this.socket;
    if (socket === undefined || this.sending || this.settled || !this.isCurrent(token, socket)) {
      return Promise.resolve(false);
    }
    this.sending = true;
    return this.performSend(frame, token, socket);
  }

  private async performSend(frame: string | ArrayBuffer, token: number,
                            socket: webSocket.WebSocket): Promise<boolean> {
    let sent: boolean = false;
    try {
      sent = await socket.send(frame);
    } catch {
      sent = false;
    }
    // 取消或新会话已经接管时，不再改发送状态、也不把旧完成时间排进新会话。
    if (!this.isCurrent(token, socket)) return false;
    this.sending = false;
    this.pacer.sent(this.now());
    return sent;
  }

  private async waitForSendSlot(token: number, socket: webSocket.WebSocket): Promise<boolean> {
    for (;;) {
      if (!this.isCurrent(token, socket) || this.settled) return false;
      const now: number = this.now();
      if (this.pacer.ready(now)) return true;
      const wait: number = Math.max(1, Math.min(PUMP_INTERVAL_MS, this.pacer.remaining(now)));
      await new Promise<void>((resolve: () => void): void => {
        setTimeout(resolve, wait);
      });
    }
  }

  private async deliverFinal(text: string, token: number, socket: webSocket.WebSocket,
                             silent: boolean = false): Promise<void> {
    const handler: TencentResultHandler | undefined = this.resultHandler;
    // 先完成清理再交付；清理期间取消会把 token 推进，complete 返回假，旧 final 不上屏。
    const completed: boolean = await this.complete(token, socket);
    if (completed && handler !== undefined) handler(text, true, silent);
  }

  private async complete(token: number, socket: webSocket.WebSocket): Promise<boolean> {
    if (!this.isCurrent(token, socket) || this.settled) return false;
    this.settled = true;
    this.running = false;
    this.clearTimers();
    const stopCapture: Promise<void> = this.capture.stop();
    const handler: TencentResultHandler | undefined = this.resultHandler;
    // 先只在 token 仍属于本次会话时摘掉回调；取消后新建的会话有自己的回调。
    this.socket = undefined;
    this.resultHandler = undefined;
    this.errorHandler = undefined;
    this.chunkObserver = undefined;
    this.audio.reset();
    this.currentConfig = undefined;
    // 旧 socket 先开始关：即使等待麦克风释放期间新会话接管，也不把这条连接留在服务端。
    void socket.close().catch((): void => undefined);
    await stopCapture;
    if (token !== this.sessionToken) return false;
    // 返回前再核对一次，避免清理期间取消后把旧 final 当成新结果。
    return handler !== undefined;
  }

  private async fail(message: string, token: number): Promise<void> {
    if (token !== this.sessionToken || this.settled) return;
    const socket: webSocket.WebSocket | undefined = this.socket;
    const handler: TencentErrorHandler | undefined = this.errorHandler;
    this.settled = true;
    this.running = false;
    this.session.cancel();
    this.clearTimers();
    const stopCapture: Promise<void> = this.capture.stop();
    this.socket = undefined;
    this.resultHandler = undefined;
    this.errorHandler = undefined;
    this.chunkObserver = undefined;
    this.audio.reset();
    this.currentConfig = undefined;
    this.sending = false;
    // 清理旧连接不依赖 token：等待麦克风释放期间新会话接管时也要关掉它。
    if (socket !== undefined) void socket.close().catch((): void => undefined);
    await stopCapture;
    if (token !== this.sessionToken) return;
    if (handler !== undefined) handler(message);
  }

  private messageText(value: string | ArrayBuffer): string | null {
    // 文本帧也先按共享解码器的 1 MiB 上限拒绝：把整段超长字符串交给下游会先占住内存再去校验。
    if (typeof value === 'string') {
      return value.length > 0 && utf8Length(value) <= TENCENT_ASR_MAX_MESSAGE_BYTES ? value : null;
    }
    if (!(value instanceof ArrayBuffer) || value.byteLength === 0
      || value.byteLength > TENCENT_ASR_MAX_MESSAGE_BYTES) {
      return null;
    }
    try {
      const decoder: util.TextDecoder = util.TextDecoder.create('utf-8', { fatal: true });
      return decoder.decodeWithStream(new Uint8Array(value));
    } catch {
      return null;
    }
  }

  private now(): number {
    return systemDateTime.getUptime(systemDateTime.TimeType.STARTUP);
  }

  private clearStartupTimer(): void {
    if (this.startupTimer !== -1) clearTimeout(this.startupTimer);
    this.startupTimer = -1;
  }

  private clearLimitTimer(): void {
    if (this.limitTimer !== -1) clearTimeout(this.limitTimer);
    this.limitTimer = -1;
  }

  private clearPumpTimer(): void {
    if (this.pumpTimer !== -1) clearInterval(this.pumpTimer);
    this.pumpTimer = -1;
  }

  private clearTimers(): void {
    this.clearPumpTimer();
    this.clearStartupTimer();
    this.clearLimitTimer();
    if (this.finalTimer !== -1) clearTimeout(this.finalTimer);
    this.finalTimer = -1;
  }

  private isCurrent(token: number, socket: webSocket.WebSocket | undefined): boolean {
    return token === this.sessionToken && this.socket === socket;
  }
}
