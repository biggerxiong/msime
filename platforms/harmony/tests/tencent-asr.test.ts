import {
  TENCENT_ASR_CHUNK_BYTES,
  TENCENT_ASR_END_MESSAGE,
  TENCENT_ASR_MAX_PCM_BYTES,
  TENCENT_ASR_MAX_PENDING_BYTES,
  TENCENT_ASR_STARTUP_TIMEOUT_MS,
  TencentAsrAudioQueue,
  TencentAsrCredentials,
  TencentAsrNativeBridge,
  TencentAsrPacer,
  TencentAsrProtocol,
  TencentAsrSegment,
  TencentAsrSession,
  tencentAsrServiceFailure,
  tencentAsrStartupExpired,
} from "../entry/src/main/ets/keyboard/input/TencentAsrProtocol";
import {
  DEFAULT_VOICE_INPUT_CONFIGURATION,
  TencentCredentialPolicy,
  VoiceInputConfiguration,
  VoiceInputConfigurationPolicy,
} from "../entry/src/main/ets/keyboard/input/VoiceInputConfiguration";
import { HttpAsrConfigurationPolicy } from "../entry/src/main/ets/keyboard/input/HttpAsrConfigurationPolicy";
import { VoiceRecordingBehaviourPolicy } from "../entry/src/main/ets/keyboard/input/VoiceRecordingBehaviourPolicy";

declare const process: { exitCode?: number };

let failures = 0;
function check(condition: boolean, message: string): void {
  if (condition) return;
  failures++;
  console.error(`FAIL ${message}`);
}

const credentials: TencentAsrCredentials = {
  appId: "1259220000",
  secretId: "AKIDsyntheticSecretId",
  secretKey: "synthetic-secret-key",
  model: "Hy-ASR-3.0-preview",
  enableItn: true,
  enablePunc: true,
};

interface DecodeValue {
  handshake: boolean;
  last: boolean;
  errorCode: number | null;
  segments: TencentAsrSegment[];
  text: string;
}

function decodeReply(value: DecodeValue): string {
  return JSON.stringify({
    ok: true,
    value: {
      handshake: value.handshake,
      last: value.last,
      error_code: value.errorCode,
      segments: value.segments,
      text: value.text,
    },
  });
}

class FakeBridge implements TencentAsrNativeBridge {
  urlRequests: string[] = [];
  decodeRequests: string[] = [];
  urlReplies: string[] = [];
  decodeReplies: string[] = [];

  websocketUrl(request: string): string {
    this.urlRequests.push(request);
    return this.urlReplies.length === 0 ? '{"ok":false,"error":"synthetic"}' : this.urlReplies.shift()!;
  }

  decodeMessage(request: string): string {
    this.decodeRequests.push(request);
    return this.decodeReplies.length === 0 ? '{"ok":false,"error":"synthetic"}' : this.decodeReplies.shift()!;
  }
}

function officialUrl(index: number): string {
  return `wss://asr.cloud.tencent.com/asr/v2/1259220000?engine_model_type=Hy-ASR-3.0-preview&expired=1700000300&nonce=${index + 1}&signature=synthetic`;
}

// 签名地址每次会话现取：请求只有共享契约里的七项，不传用户 asr_endpoint，也不缓存返回值。
{
  const bridge = new FakeBridge();
  bridge.urlReplies = [`{"ok":true,"value":{"url":"${officialUrl(0)}"}}`,
    `{"ok":true,"value":{"url":"${officialUrl(1)}"}}`];
  const protocol = new TencentAsrProtocol(bridge);
  const first = protocol.signedUrl(credentials);
  const second = protocol.signedUrl(credentials);
  check(first === officialUrl(0) && second === officialUrl(1), "每次调用都现取一条新的签名地址");
  check(bridge.urlRequests.length === 2, "协议不缓存签名地址");
  const request = JSON.parse(bridge.urlRequests[0]) as Record<string, Object>;
  check(Object.keys(request).sort().join(",") ===
    "app_id,enable_itn,enable_punc,model,secret_id,secret_key", "签名请求只带共享契约字段");
  check(request.endpoint === undefined, "签名请求不传用户配置的地址");
  check(request.app_id === credentials.appId && request.secret_key === credentials.secretKey,
    "签名请求使用腾讯自己的凭据");
}

// 非官方主机、带空白或不是 wss 的地址一律拒绝，错误固定且不回显地址。
{
  const bridge = new FakeBridge();
  bridge.urlReplies = [
    '{"ok":true,"value":{"url":"wss://synthetic.example.test/asr"}}',
    '{"ok":true,"value":{"url":"ws://asr.cloud.tencent.com/asr/v2/1259220000"}}',
    '{"ok":true,"value":{"url":"wss://asr.cloud.tencent.com asr"}}',
  ];
  const protocol = new TencentAsrProtocol(bridge);
  for (let index = 0; index < 3; index++) {
    check(protocol.signedUrl(credentials) === null, "拒绝非官方或不合法的签名地址");
    check(!(protocol.failure()?.message ?? "").includes("synthetic.example.test"), "错误不回显地址");
  }
}

// 解码请求把上一次返回的分句原样交回共享层，宿主不自己按 index 拼接；重复和晚到的更新也走同一信封。
{
  const bridge = new FakeBridge();
  const firstSegments: TencentAsrSegment[] = [{ text: "合成", stable: false }];
  const stableSegments: TencentAsrSegment[] = [{ text: "合成转写", stable: true }];
  bridge.decodeReplies = [
    decodeReply({ handshake: false, last: false, errorCode: null, segments: firstSegments, text: "合成" }),
    decodeReply({ handshake: false, last: false, errorCode: null, segments: firstSegments, text: "合成" }),
    decodeReply({ handshake: false, last: false, errorCode: null, segments: stableSegments, text: "合成转写" }),
  ];
  const protocol = new TencentAsrProtocol(bridge);
  const first = protocol.decode('{"code":0,"result":{"index":0,"slice_type":1,"voice_text_str":"合成"}}');
  protocol.decode('{"code":0,"result":{"index":0,"slice_type":1,"voice_text_str":"合成"}}');
  const stable = protocol.decode('{"code":0,"result":{"index":0,"slice_type":2,"voice_text_str":"合成转写"}}');
  check(first?.text === "合成" && stable?.text === "合成转写", "宿主只采用共享层拼好的全文");
  check(bridge.decodeRequests.length === 3, "每一帧都交给共享解码器");
  const secondRequest = JSON.parse(bridge.decodeRequests[1]) as Record<string, Object>;
  check(JSON.stringify(secondRequest.segments) === JSON.stringify(firstSegments),
    "下一次解码交回上一次的分句数组");
  check(JSON.stringify(JSON.parse(bridge.decodeRequests[2]) as Record<string, Object>) !==
    JSON.stringify(secondRequest), "重复帧仍走共享信封而不是本地短路");
}

// 握手前不开始会话；错误帧只按数字映射，不回显远端正文；取消后不再产生任何结果。
{
  const earlyBridge = new FakeBridge();
  earlyBridge.urlReplies = [`{"ok":true,"value":{"url":"${officialUrl(0)}"}}`];
  earlyBridge.decodeReplies = [
    decodeReply({ handshake: false, last: false, errorCode: null, segments: [{ text: "早到", stable: false }], text: "早到" }),
  ];
  const session = new TencentAsrSession(earlyBridge);
  check(session.begin(credentials) === officialUrl(0), "会话现取签名地址");
  const early = session.accept('{"code":0,"result":{"index":0,"slice_type":1,"voice_text_str":"早到"}}');
  check(early.kind === "error" && !session.handshake(), "业务握手前的文字不能启动上传");
  check(!(early.failure?.message ?? "").includes("早到"), "握手错误不回显正文");

  const bridge = new FakeBridge();
  bridge.urlReplies = [`{"ok":true,"value":{"url":"${officialUrl(0)}"}}`];
  bridge.decodeReplies = [
    decodeReply({ handshake: true, last: false, errorCode: null, segments: [], text: "" }),
    decodeReply({ handshake: false, last: false, errorCode: null, segments: [{ text: "合成", stable: false }], text: "合成" }),
    decodeReply({ handshake: false, last: false, errorCode: null, segments: [{ text: "合成转写", stable: true }], text: "合成转写" }),
    decodeReply({ handshake: false, last: false, errorCode: null, segments: [{ text: "合成转写", stable: true }], text: "合成转写" }),
    decodeReply({ handshake: false, last: true, errorCode: null, segments: [], text: "" }),
  ];
  const second = new TencentAsrSession(bridge);
  second.begin(credentials);
  const handshake = second.accept('{"code":0,"message":"success"}');
  check(handshake.kind === "handshake" && second.handshake(), "先收到有效 code=0 业务握手");
  const partial = second.accept('{"code":0,"result":{"index":0,"slice_type":1,"voice_text_str":"合成"}}');
  check(partial.kind === "partial" && partial.text === "合成", "握手后交出共享层 partial");
  const duplicate = second.accept('{"code":0,"result":{"index":0,"slice_type":1,"voice_text_str":"合成转写"}}');
  check(duplicate.kind === "partial", "同一句的晚到更新继续走共享解码");
  const repeat = second.accept('{"code":0,"result":{"index":0,"slice_type":1,"voice_text_str":"合成转写"}}');
  check(repeat.kind === "none", "完全重复的 partial 不重复上屏");
  const earlyFinal = second.accept('{"code":0,"final":1}');
  check(earlyFinal.kind === "error" && (earlyFinal.failure?.code ?? 0) === 3,
    "发送 end 之前的 final 不当作成功");

  const finalBridge = new FakeBridge();
  finalBridge.urlReplies = [`{"ok":true,"value":{"url":"${officialUrl(0)}"}}`];
  finalBridge.decodeReplies = [
    decodeReply({ handshake: true, last: false, errorCode: null, segments: [], text: "" }),
    decodeReply({ handshake: false, last: false, errorCode: null, segments: [{ text: "合成转写", stable: true }], text: "合成转写" }),
    decodeReply({ handshake: false, last: true, errorCode: null, segments: [{ text: "合成转写", stable: true }], text: "合成转写" }),
    decodeReply({ handshake: false, last: false, errorCode: null, segments: [{ text: "迟到", stable: true }], text: "迟到" }),
  ];
  const third = new TencentAsrSession(finalBridge);
  third.begin(credentials);
  third.accept('{"code":0,"message":"success"}');
  third.accept('{"code":0,"result":{"index":0,"slice_type":2,"voice_text_str":"合成转写"}}');
  third.markEndSent();
  check(third.endWriteSucceeded() === null, "没有 final 时 end 写入确认不产生结果");
  const final = third.accept('{"code":0,"final":1}');
  check(final.kind === "final" && final.text === "合成转写", "end 后的 last 才成功且保留最后一帧文字");
  const late = third.accept('{"code":0,"result":{"index":1,"slice_type":2,"voice_text_str":"迟到"}}');
  check(late.kind === "none", "final 之后的迟到帧不再上屏");

  const errorBridge = new FakeBridge();
  errorBridge.urlReplies = [`{"ok":true,"value":{"url":"${officialUrl(0)}"}}`];
  errorBridge.decodeReplies = ['{"ok":true,"value":{"handshake":false,"last":true,"error_code":4002,"segments":[],"text":"","message":"synthetic remote body"}}'];
  const errored = new TencentAsrSession(errorBridge);
  errored.begin(credentials);
  const error = errored.accept('{"code":4002,"message":"synthetic remote body"}');
  check(error.kind === "error" && (error.failure?.code ?? 0) === 4002, "错误码按数字映射");
  check(!(error.failure?.message ?? "").includes("synthetic remote body"), "错误不携带远端正文");
  check(tencentAsrServiceFailure(4004).message.includes("4004"), "资源耗尽错误保留数字码");

  const cancelledBridge = new FakeBridge();
  cancelledBridge.urlReplies = [`{"ok":true,"value":{"url":"${officialUrl(0)}"}}`];
  const cancelled = new TencentAsrSession(cancelledBridge);
  cancelled.begin(credentials);
  cancelled.cancel();
  const suppressed = cancelled.accept('{"code":0,"message":"success"}');
  check(suppressed.kind === "none" && !cancelled.handshake(), "取消后抑制所有迟到的成功回调");
}

// 早松手、握手前队列、空完成、握手期限、空 final 和 end 写入竞态都走生产会话与队列。
{
  const bridge = new FakeBridge();
  bridge.urlReplies = [`{"ok":true,"value":{"url":"${officialUrl(0)}"}}`];
  bridge.decodeReplies = [
    decodeReply({ handshake: true, last: false, errorCode: null, segments: [], text: "" }),
    decodeReply({ handshake: false, last: true, errorCode: null, segments: [], text: "早松手结果" }),
  ];
  const session = new TencentAsrSession(bridge);
  check(session.begin(credentials) === officialUrl(0), "早松手会话仍先取签名地址");
  const queue = new TencentAsrAudioQueue();
  queue.reset();
  check(queue.offer(new Uint8Array(TENCENT_ASR_CHUNK_BYTES + 1)) === "accepted",
    "握手前采集的先进入本地队列");
  check(queue.pendingBytes() === TENCENT_ASR_CHUNK_BYTES, "队列只保留完整偶数字节");
  check(!session.handshake() && !session.canUpload(), "握手前有数据但零发包");
  check(session.finishPlan(true) === "await-handshake", "已录到音频的早松手先等握手");
  const handshake = session.accept('{"code":0,"message":"success"}');
  check(handshake.kind === "handshake" && session.canUpload(), "握手成功后才允许取包上传");
  const chunk = queue.takeChunk();
  check(chunk !== null && chunk.length === TENCENT_ASR_CHUNK_BYTES, "握手后按整包排空");
  session.markEndSent();
  check(!session.canUpload(), "end 之后不再取包");
  const held = session.accept('{"code":0,"final":1}');
  check(held.kind === "none", "end 的写未成功前不提前交 final");
  const delivered = session.endWriteSucceeded();
  check(delivered !== null && delivered.kind === "final" && delivered.text === "早松手结果",
    "写入确认后才交早松手的 final");

  // 队列必须覆盖整个握手期限：15 秒期限 + 1 秒余量，长握手不该先以「队列已满」失败。
  check(TENCENT_ASR_MAX_PENDING_BYTES >= 16000 * 2 * (TENCENT_ASR_STARTUP_TIMEOUT_MS / 1000 + 1),
    "握手前队列要覆盖握手期限");

  const overflow = new TencentAsrAudioQueue();
  check(overflow.offer(new Uint8Array(1)) === "ignored", "半采样不进入队列");
  check(overflow.offer(new Uint8Array(TENCENT_ASR_MAX_PENDING_BYTES + 2)) === "full",
    "超过有界 PCM 队列上限就终止");
  check(overflow.pendingBytes() === 0, "溢出帧不留在队列里");
}

// 早松手后握手到达：先排空整包和偶数尾包，再发文本 end。
{
  const bridge = new FakeBridge();
  bridge.urlReplies = [`{"ok":true,"value":{"url":"${officialUrl(0)}"}}`];
  bridge.decodeReplies = [
    decodeReply({ handshake: true, last: false, errorCode: null, segments: [], text: "" }),
    decodeReply({ handshake: false, last: true, errorCode: null, segments: [], text: "排空完成" }),
  ];
  const session = new TencentAsrSession(bridge);
  session.begin(credentials);
  const queue = new TencentAsrAudioQueue();
  queue.offer(new Uint8Array(TENCENT_ASR_CHUNK_BYTES * 2 + 101));
  check(queue.pendingBytes() === TENCENT_ASR_CHUNK_BYTES * 2 + 100, "尾包只留完整采样");
  check(session.finishPlan(true) === "await-handshake", "握手前松手先保留音频");
  session.accept('{"code":0,"message":"success"}');
  check(session.finishPlan(true) === "drain", "握手后松手直接排空队列");
  const frames: number[] = [];
  while (queue.pendingBytes() >= TENCENT_ASR_CHUNK_BYTES) {
    const frame = queue.takeChunk();
    if (frame === null) break;
    frames.push(frame.length);
  }
  const tail = queue.takeTail();
  check(frames.join(",") === `${TENCENT_ASR_CHUNK_BYTES},${TENCENT_ASR_CHUNK_BYTES}`
    && tail !== null && tail.length === 100 && queue.pendingBytes() === 0,
    "握手后连末包一起排空，不突发");
  session.markEndSent();
  const held = session.accept('{"code":0,"final":1}');
  check(held.kind === "none", "end 写入期间收到的 final 先扣住");
  const delivered = session.endWriteSucceeded();
  check(delivered !== null && delivered.kind === "final" && delivered.text === "排空完成",
    "排空并确认 end 写入后交付结果");
  check(TENCENT_ASR_END_MESSAGE === '{"type":"end"}', "收尾只发文本 end");
}

// 没录到有效音频时早松手是空完成，不是错误，也不沿用旧 partial。
{
  const bridge = new FakeBridge();
  bridge.urlReplies = [`{"ok":true,"value":{"url":"${officialUrl(0)}"}}`];
  const session = new TencentAsrSession(bridge);
  session.begin(credentials);
  check(session.finishPlan(false) === "silent", "没有有效音频时不等握手");
  const empty = session.finishEmpty();
  check(empty.kind === "final" && empty.text === "" && session.finished(),
    "未录到声音也交空完成让上层退出识别中");
  check(empty.silent === true, "空完成带静默收尾标记，上层不走识别结果提示");
  check(session.failure() === null && !session.canUpload(), "空完成不是错误也不再上传");
  check(session.accept('{"code":0,"message":"success"}').kind === "none",
    "空完成后的迟到帧不再上屏");
  check(bridge.decodeRequests.length === 0, "空完成不依赖远端回包");
}

// 握手超时按会话开始算，不因松手停录音而重新计时。
{
  check(TENCENT_ASR_STARTUP_TIMEOUT_MS === 15000, "握手与连接合计仍是 15 秒");
  check(!tencentAsrStartupExpired(1000, 1000 + TENCENT_ASR_STARTUP_TIMEOUT_MS - 1),
    "启动期限前不判超时");
  check(tencentAsrStartupExpired(1000, 1000 + TENCENT_ASR_STARTUP_TIMEOUT_MS),
    "到原来的启动期限就判超时");
}

// 合法空 final 不再用上一帧 partial 顶替；写入快于 final 和慢于 final 都只交一次。
{
  const bridge = new FakeBridge();
  bridge.urlReplies = [`{"ok":true,"value":{"url":"${officialUrl(0)}"}}`];
  bridge.decodeReplies = [
    decodeReply({ handshake: true, last: false, errorCode: null, segments: [], text: "" }),
    decodeReply({ handshake: false, last: false, errorCode: null, segments: [{ text: "合成", stable: false }], text: "合成" }),
    decodeReply({ handshake: false, last: true, errorCode: null, segments: [], text: "" }),
  ];
  const session = new TencentAsrSession(bridge);
  session.begin(credentials);
  session.accept('{"code":0,"message":"success"}');
  const partial = session.accept('{"code":0,"result":{"index":0,"slice_type":1,"voice_text_str":"合成"}}');
  check(partial.kind === "partial" && partial.text === "合成", "空 final 前仍有共享层 partial");
  session.markEndSent();
  const held = session.accept('{"code":0,"final":1}');
  check(held.kind === "none", "空 final 也要等 end 写入确认");
  const delivered = session.endWriteSucceeded();
  check(delivered !== null && delivered.kind === "final" && delivered.text === "",
    "合法空 final 不顶替上一帧 partial");
}

// final 与 end 的 socket 写先后到达都不提前交结果；写失败时即使抢到 final 也不交。
{
  const bridge = new FakeBridge();
  bridge.urlReplies = [`{"ok":true,"value":{"url":"${officialUrl(0)}"}}`];
  bridge.decodeReplies = [
    decodeReply({ handshake: true, last: false, errorCode: null, segments: [], text: "" }),
    decodeReply({ handshake: false, last: true, errorCode: null, segments: [], text: "快速完成" }),
  ];
  const session = new TencentAsrSession(bridge);
  session.begin(credentials);
  session.accept('{"code":0,"message":"success"}');
  session.markEndSent();
  check(session.accept('{"code":0,"final":1}').kind === "none", "final 先到也先扣住");
  check(session.socketClosed().kind === "none", "正常 close 不丢已收到的 final");
  check(session.failure() === null, "有 final 的正常关闭不报断线");
  const delivered = session.endWriteSucceeded();
  check(delivered !== null && delivered.kind === "final" && delivered.text === "快速完成",
    "close 之后仍按成功的 end 写交 final");
  check(delivered?.silent !== true, "真实 final 不带静默收尾标记");
}
{
  const bridge = new FakeBridge();
  bridge.urlReplies = [`{"ok":true,"value":{"url":"${officialUrl(0)}"}}`];
  bridge.decodeReplies = [
    decodeReply({ handshake: true, last: false, errorCode: null, segments: [], text: "" }),
    decodeReply({ handshake: false, last: true, errorCode: null, segments: [], text: "写失败结果" }),
  ];
  const session = new TencentAsrSession(bridge);
  session.begin(credentials);
  session.accept('{"code":0,"message":"success"}');
  session.markEndSent();
  check(session.accept('{"code":0,"final":1}').kind === "none", "写失败前先扣住 final");
  session.endWriteFailed();
  check(session.endWriteSucceeded() === null, "end 写失败后不交扣住的结果");
  check(session.accept('{"code":0,"final":1}').kind === "none", "写失败后的 final 也不交");
  check(session.failure() === null, "写失败由宿主按发送错误上报");
}
{
  const bridge = new FakeBridge();
  bridge.urlReplies = [`{"ok":true,"value":{"url":"${officialUrl(0)}"}}`];
  bridge.decodeReplies = [
    decodeReply({ handshake: true, last: false, errorCode: null, segments: [], text: "" }),
    decodeReply({ handshake: false, last: true, errorCode: null, segments: [], text: "迟到" }),
  ];
  const session = new TencentAsrSession(bridge);
  session.begin(credentials);
  session.accept('{"code":0,"message":"success"}');
  const closed = session.socketClosed();
  check(closed.kind === "error" && (closed.failure?.code ?? 0) === 9, "没有 final 的关闭仍是错误 9");
  check(session.accept('{"code":0,"final":1}').kind === "none", "断线后迟到的 final 不上屏");
}

// 取消要立刻隔离扣住的 final，重新开始后旧结果不能进入新会话。
{
  const bridge = new FakeBridge();
  bridge.urlReplies = [
    `{"ok":true,"value":{"url":"${officialUrl(0)}"}}`,
    `{"ok":true,"value":{"url":"${officialUrl(1)}"}}`,
  ];
  bridge.decodeReplies = [
    decodeReply({ handshake: true, last: false, errorCode: null, segments: [], text: "" }),
    decodeReply({ handshake: false, last: true, errorCode: null, segments: [], text: "旧结果" }),
    decodeReply({ handshake: true, last: false, errorCode: null, segments: [], text: "" }),
    decodeReply({ handshake: false, last: true, errorCode: null, segments: [], text: "新结果" }),
  ];
  const session = new TencentAsrSession(bridge);
  session.begin(credentials);
  session.accept('{"code":0,"message":"success"}');
  session.markEndSent();
  check(session.accept('{"code":0,"final":1}').kind === "none", "取消前 final 已被扣住");
  session.cancel();
  check(session.endWriteSucceeded() === null, "取消后不交扣住的 final");
  check(session.finishEmpty().kind === "none", "取消后不产生空完成");
  check(session.accept('{"code":0,"final":1}').kind === "none", "取消后迟到帧不触发解码");
  check(session.begin(credentials) === officialUrl(1), "取消后可以重新开始并重新签名");
  const handshake = session.accept('{"code":0,"message":"success"}');
  check(handshake.kind === "handshake", "重新开始后重新握手");
  session.markEndSent();
  check(session.endWriteSucceeded() === null, "旧会话扣住的 final 不进入新会话");
  const delivered = session.accept('{"code":0,"final":1}');
  check(delivered.kind === "final" && delivered.text === "新结果", "新会话只交自己的 final");
}

// 6400 字节一包、200 ms 一包；节拍锚在上一次的应发时刻，完成延迟不累积，
// 积压不会单调增长（否则采集端恒为实时，队列会在几分钟后撑满并整段失败）。
{
  const pacer = new TencentAsrPacer();
  pacer.reset(1000);
  check(!pacer.due(1000, TENCENT_ASR_CHUNK_BYTES - 1), "不足一包不发");
  check(pacer.due(1000, TENCENT_ASR_CHUNK_BYTES), "第一包可以立即发送");
  pacer.sent(1000);
  check(!pacer.due(1199, TENCENT_ASR_CHUNK_BYTES * 3), "200 ms 内不连续发第二包");
  check(pacer.due(1200, TENCENT_ASR_CHUNK_BYTES * 3), "到点只放行一包");
  // 实际完成比应发晚 10 ms（轮询延迟）：下一包仍排在计划时刻 1400，而不是 1410，延迟不累积。
  pacer.sent(1210);
  check(!pacer.due(1399, TENCENT_ASR_CHUNK_BYTES), "完成延迟不累积到下一包");
  check(pacer.due(1400, TENCENT_ASR_CHUNK_BYTES), "下一包仍在计划时刻放行");
  // 完成晚于下一个应发时刻时，下一包立即放行追平，但最多提前一包。
  pacer.sent(1700);
  check(pacer.due(1700, TENCENT_ASR_CHUNK_BYTES), "完成晚于应发时刻时立即追平");
  pacer.sent(1705);
  check(!pacer.due(1799, TENCENT_ASR_CHUNK_BYTES), "追平后恢复计划节拍");
  check(pacer.due(1800, TENCENT_ASR_CHUNK_BYTES), "追平后仍在计划时刻放行");
  // 落后超过一个包（网络卡顿）时从当前时刻重新起算，不把积压连发成突发。
  pacer.sent(5000);
  check(!pacer.due(5000, TENCENT_ASR_CHUNK_BYTES * 3), "落后超过一个包时不补发");
  check(pacer.due(5200, TENCENT_ASR_CHUNK_BYTES * 3), "从当前时刻重新计时");
  check(TENCENT_ASR_END_MESSAGE === '{"type":"end"}', "结束帧是文本 end");
  check(TENCENT_ASR_MAX_PCM_BYTES === 16000 * 2 * 300, "300 秒上限按 PCM 字节计算");
}

// 腾讯凭据只读自己的字段和槽位；选它就是选它，缺项明确报出来，不悄悄回系统识别，也不进 multipart。
{
  const base: VoiceInputConfiguration = {
    ...DEFAULT_VOICE_INPUT_CONFIGURATION,
    asr_provider: "tencent",
    asr_token: "synthetic-current-secret",
    asr_tokens: { tencent: "synthetic-slot-secret" },
    tencent_app_id: "",
    tencent_secret_id: "",
  };
  check(TencentCredentialPolicy.attempted(base), "选了腾讯就按腾讯走");
  check(TencentCredentialPolicy.missing(base) === "腾讯云缺少 AppID，请在设置中填写", "缺 AppID 不落到系统识别");
  check(TencentCredentialPolicy.secretKey(base) === "synthetic-current-secret", "当前框优先");
  check(TencentCredentialPolicy.secretKey({ ...base, asr_token: "" }) === "synthetic-slot-secret",
    "空框回退腾讯自己的槽位");
  check(TencentCredentialPolicy.secretKey({ ...base, asr_token: "", asr_tokens: { doubao: "synthetic-doubao" } }) === "",
    "不借用豆包的令牌");
  const configured: VoiceInputConfiguration = {
    ...base,
    tencent_app_id: " 1259220000 ",
    tencent_secret_id: " AKIDsyntheticSecretId ",
    asr_model: " ",
  };
  check(TencentCredentialPolicy.missing(configured) === null, "三项齐全即完成");
  check(TencentCredentialPolicy.appId(configured) === "1259220000", "AppID 去空白");
  check(TencentCredentialPolicy.secretId(configured) === "AKIDsyntheticSecretId", "SecretID 去空白");
  check(TencentCredentialPolicy.model(configured) === "Hy-ASR-3.0-preview", "空模型回退共享默认");
  check(VoiceInputConfigurationPolicy.description(configured).includes("腾讯云混元流式语音识别"),
    "语音面板显示腾讯云服务名");
  check(!VoiceInputConfigurationPolicy.description(configured).includes("系统语音识别"),
    "腾讯云不悄悄显示成系统识别");
  check(!HttpAsrConfigurationPolicy.supported("tencent"), "腾讯不进 HTTP multipart 路径");
  check(VoiceRecordingBehaviourPolicy.finalTextReplaces(configured, "", true),
    "腾讯的合法空 final 也要清掉旧 partial");
  check(!VoiceRecordingBehaviourPolicy.finalTextReplaces(
    { ...configured, asr_provider: "doubao" }, "", true),
    "其他服务的空 final 保持原来的空结果路径");
  check(VoiceRecordingBehaviourPolicy.finalTextReplaces(configured, "合成", true),
    "非空 final 照常覆盖视图文本");
  check(!VoiceRecordingBehaviourPolicy.finalTextReplaces(configured, "", false),
    "partial 不走 final 覆盖规则");
}

if (failures > 0) process.exitCode = 1;
else console.log("  ok  腾讯云流式识别：签名、握手、早松手队列、end/final 写入、空完成与取消");
