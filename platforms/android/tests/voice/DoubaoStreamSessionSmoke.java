package app.msime.android;

import java.io.IOException;
import java.io.InputStream;
import java.io.InterruptedIOException;
import java.nio.charset.StandardCharsets;
import java.util.List;
import java.util.concurrent.CopyOnWriteArrayList;
import java.util.concurrent.CountDownLatch;
import java.util.concurrent.LinkedBlockingQueue;
import java.util.concurrent.TimeUnit;
import java.util.concurrent.atomic.AtomicBoolean;
import java.util.concurrent.atomic.AtomicInteger;
import java.util.concurrent.atomic.AtomicReference;
import java.util.function.IntConsumer;

/**
 * 豆包流式会话的收发（#9886）：说话期间就读到服务端的中间结果，失败按原因归类，到上限自己结束。
 *
 * <p>服务端的回包从一个 {@code available()} 永远是 0 的流里来，和 Android 的 TLS socket（Conscrypt）一样：它只报已经解密留在本机的字节。以前靠 available() 判断有没有回包的循环在这样的流上说话期间一帧也读不到，第一个用例因此会在等中间结果时失败。
 */
public final class DoubaoStreamSessionSmoke {
    private static final int CHUNK = 10;

    public static void main(String[] args) throws Exception {
        interimArrivesWhileRecording();
        serverCloseIsClassifiedByStatus();
        serverCloseAfterTextKeepsTheText();
        droppedConnectionIsNetwork();
        silentServerAfterLastFrameTimesOut();
        emptyFinalIsEmpty();
        limitEndsTheRecordingAndSaysSo();
        cancelEndsWithoutText();
        pingIsAnsweredWhileRecording();
        errorFrameIsClassifiedByCode();
        decoderCrashReachesTheCaller();
        failedWriteWithoutServerReasonIsNetwork();
        fragmentedFinalIsReassembled();
        earlyFinalStopsTheMicrophone();
        tencentWaitsForHandshakeBeforeAudio();
        tencentErrorSendsNoAudio();
        tencentSendsRawPcmAndTextEnd();
        tencentRejectsFinalBeforeEndWithoutText();
        tencentDisconnectDropsPartialText();
        tencentTextFragmentsAreReassembled();
        tencentCancelDropsPartialText();
        tencentEndWriteFailureNeverSucceeds();
        tencentTextMessageLimitMatchesRawOneMiB();
        tencentEndpointAndErrorMappingAreBounded();
        tencentChunkAndDurationLimitsArePinned();
        tencentMergesShortReadsIntoFullChunks();
        tencentSendsOnlyEvenTailPackets();
        tencentPacerAnchorsToScheduledTime();
        tencentPacingDoesNotAccumulateSendLatency();
        tencentStopBeforeHandshakeEndsEmptyQuickly();
        tencentEmptyCaptureDoesNotSendEnd();
        tencentSendsAudioCapturedBeforeHandshake();
        tencentUploadsQueuedAudioWhenHandshakeArrivesAfterStop();
        tencentStopWithAudioTimesOutWithoutSending();
        tencentQueueOverflowFailsWithoutSending();
        System.out.println("DoubaoStreamSessionSmoke passed");
    }

    /** 说话期间服务端回的中间结果当场送到监听者，录音不用先停下来。 */
    private static void interimArrivesWhileRecording() throws Exception {
        Harness harness = new Harness();
        CountDownLatch interim = new CountDownLatch(1);
        AtomicBoolean seenWhileRecording = new AtomicBoolean();
        List<String> updates = new CopyOnWriteArrayList<>();
        harness.listener = (text, last) -> {
            updates.add(text + (last ? "|final" : "|interim"));
            if (!last) interim.countDown();
        };
        harness.onRead = index -> {
            if (index == 2) harness.server.push(binary("你好|0"));
            if (index == 3) seenWhileRecording.set(await(interim, 5_000));
            if (index == 5) harness.stopped.set(true);
        };
        harness.connection.onLastAudio = () -> harness.server.push(binary("你好世界|1"));
        DoubaoStreamSession.Outcome outcome = harness.run();
        check(seenWhileRecording.get(), "中间结果必须在录音还没结束时就读到");
        check("你好世界".equals(outcome.text()) && outcome.failure() == null && !outcome.capped(), "正常拿到最终结果");
        check(updates.equals(List.of("你好|interim", "你好世界|final")), "中间结果在最终结果之前");
        check(harness.microphone.stopped, "结束时放开麦克风");
        check(harness.connection.lastAudioFrames.get() == 1, "最后一帧只发一次");
    }

    /**
     * 服务端在最终结果之前发关闭帧：录音随即结束，不会一直录到上限；原因按状态码分。没报错就正常关闭（没带状态码、1000）是服务结束了会话，多半是它的时长或空闲限制，不能再提示用户去检查配置；1011 是服务端故障；1008 这类才是拒绝请求。
     */
    private static void serverCloseIsClassifiedByStatus() throws Exception {
        closesWith(new byte[0], HttpAsrRecognizer.Failure.ENDED, "没带状态码的关闭帧算服务结束会话");
        closesWith(new byte[] {0x03, (byte) 0xe8}, HttpAsrRecognizer.Failure.ENDED, "1000 正常关闭算服务结束会话");
        closesWith(new byte[] {0x03, (byte) 0xf3}, HttpAsrRecognizer.Failure.BUSY, "1011 算服务端故障");
        closesWith(new byte[] {0x03, (byte) 0xf0}, HttpAsrRecognizer.Failure.SERVICE, "1008 算拒绝请求");
    }

    private static void closesWith(byte[] payload, HttpAsrRecognizer.Failure expected, String message)
            throws Exception {
        Harness harness = new Harness();
        harness.limit = 100_000;
        harness.onRead = index -> {
            if (index == 2) harness.server.push(frame(WebSocketFrames.OPCODE_CLOSE, payload, true));
        };
        DoubaoStreamSession.Outcome outcome = harness.run();
        check(outcome.text() == null && outcome.failure() == expected, message);
        check(harness.microphone.reads.get() < 1_000, "服务端断开后不再继续录音");
        check(harness.microphone.stopped, "放开麦克风");
        check(!"语音服务拒绝请求，请检查服务配置".equals(VoiceFailurePolicy.message(outcome.failure()))
            || expected == HttpAsrRecognizer.Failure.SERVICE, "只有真被拒绝时才提示检查配置");
    }

    /** 已经识别出文字之后服务端断开：文字保留，原因一并给出。 */
    private static void serverCloseAfterTextKeepsTheText() throws Exception {
        Harness harness = new Harness();
        harness.limit = 100_000;
        CountDownLatch interim = new CountDownLatch(1);
        harness.listener = (text, last) -> interim.countDown();
        harness.onRead = index -> {
            if (index == 2) harness.server.push(binary("说到一半|0"));
            if (index == 3) {
                await(interim, 5_000);
                harness.server.push(frame(WebSocketFrames.OPCODE_CLOSE, new byte[0], true));
            }
        };
        DoubaoStreamSession.Outcome outcome = harness.run();
        check("说到一半".equals(outcome.text()), "已识别的文字保留");
        check(outcome.failure() == HttpAsrRecognizer.Failure.ENDED, "原因是服务结束了会话");
    }

    /** 连接没发关闭帧就断了：网络问题。 */
    private static void droppedConnectionIsNetwork() throws Exception {
        Harness harness = new Harness();
        harness.limit = 100_000;
        harness.onRead = index -> {
            if (index == 2) harness.server.eof();
        };
        DoubaoStreamSession.Outcome outcome = harness.run();
        check(outcome.text() == null && outcome.failure() == HttpAsrRecognizer.Failure.NETWORK, "断线算网络");
    }

    /** 发完最后一帧服务端一直不回：按时限报超时，不会挂住。 */
    private static void silentServerAfterLastFrameTimesOut() throws Exception {
        Harness harness = new Harness();
        harness.finalTimeoutMillis = 200;
        harness.onRead = index -> {
            if (index == 2) harness.stopped.set(true);
        };
        long started = System.nanoTime();
        DoubaoStreamSession.Outcome outcome = harness.run();
        long elapsed = TimeUnit.NANOSECONDS.toMillis(System.nanoTime() - started);
        check(outcome.failure() == HttpAsrRecognizer.Failure.TIMEOUT, "等最终结果超时");
        check(elapsed >= 200 && elapsed < 5_000, "按给定的时限结束");
    }

    /** 最终结果没有任何文字：空结果。 */
    private static void emptyFinalIsEmpty() throws Exception {
        Harness harness = new Harness();
        harness.onRead = index -> {
            if (index == 2) harness.stopped.set(true);
        };
        harness.connection.onLastAudio = () -> harness.server.push(binary("|1"));
        DoubaoStreamSession.Outcome outcome = harness.run();
        check(outcome.text() == null && outcome.failure() == HttpAsrRecognizer.Failure.EMPTY, "空结果");
    }

    /** 录音到了上限：发出最后一帧、等最终结果，并标明是上限截断的。 */
    private static void limitEndsTheRecordingAndSaysSo() throws Exception {
        Harness harness = new Harness();
        harness.limit = CHUNK * 4;
        harness.connection.onLastAudio = () -> harness.server.push(binary("满了|1"));
        DoubaoStreamSession.Outcome outcome = harness.run();
        check("满了".equals(outcome.text()) && outcome.failure() == null, "到上限照样拿到结果");
        check(outcome.capped(), "标明是到了上限");
        check(harness.microphone.reads.get() == 4, "不多读一块");
        check(harness.connection.lastAudioFrames.get() == 1, "最后一帧只发一次");

        Harness stopped = new Harness();
        stopped.onRead = index -> {
            if (index == 2) stopped.stopped.set(true);
        };
        stopped.connection.onLastAudio = () -> stopped.server.push(binary("说完了|1"));
        check(!stopped.run().capped(), "用户自己结束时不算到上限");
    }

    /** 取消：关掉连接，没有文字也没有提示。 */
    private static void cancelEndsWithoutText() throws Exception {
        Harness harness = new Harness();
        harness.limit = 100_000;
        harness.onRead = index -> {
            if (index == 2) {
                harness.server.push(binary("不要了|0"));
            }
            if (index == 3) {
                harness.cancelled.set(true);
                harness.stopped.set(true);
                harness.connection.abort();
            }
        };
        DoubaoStreamSession.Outcome outcome = harness.run();
        check(outcome.text() == null && outcome.failure() == HttpAsrRecognizer.Failure.CANCELLED, "取消");
    }

    /** 说话期间服务端的 ping 当场回 pong，保活不因为没人读而失效。 */
    private static void pingIsAnsweredWhileRecording() throws Exception {
        Harness harness = new Harness();
        CountDownLatch pong = harness.connection.pong;
        AtomicBoolean answered = new AtomicBoolean();
        harness.onRead = index -> {
            if (index == 1) harness.server.push(frame(WebSocketFrames.OPCODE_PING, bytes("p"), true));
            if (index == 3) {
                answered.set(await(pong, 5_000));
                harness.stopped.set(true);
            }
        };
        harness.connection.onLastAudio = () -> harness.server.push(binary("在|1"));
        DoubaoStreamSession.Outcome outcome = harness.run();
        check(answered.get(), "录音期间回 pong");
        check("p".equals(harness.connection.pongPayload.get()), "pong 原样带回 ping 的内容");
        check("在".equals(outcome.text()), "保活不影响结果");
    }

    /** 错误帧按错误码归类：服务过载、服务端等包超时和拒绝请求各不相同；读不懂的回包按拒绝请求。 */
    private static void errorFrameIsClassifiedByCode() throws Exception {
        errorsWith("ERR:55000031", HttpAsrRecognizer.Failure.BUSY, "服务过载");
        errorsWith("ERR:55000002", HttpAsrRecognizer.Failure.BUSY, "服务内部错误");
        errorsWith("ERR:45000081", HttpAsrRecognizer.Failure.SERVICE_TIMEOUT, "服务端等包超时");
        errorsWith("ERR:45000001", HttpAsrRecognizer.Failure.SERVICE, "请求参数无效");
        errorsWith("ERR", HttpAsrRecognizer.Failure.SERVICE, "读不懂的回包");
    }

    private static void errorsWith(String payload, HttpAsrRecognizer.Failure expected, String message)
            throws Exception {
        Harness harness = new Harness();
        harness.limit = 100_000;
        harness.onRead = index -> {
            if (index == 2) harness.server.push(binary(payload));
        };
        DoubaoStreamSession.Outcome outcome = harness.run();
        check(outcome.text() == null && outcome.failure() == expected, message);
        check(harness.microphone.reads.get() < 1_000, "错误帧之后不再继续录音");
    }

    /**
     * 读线程上解码（真机上是共享层 JNI）抛出意外异常：会话立即结束，异常回到调用线程，由调用方的兜底提示「语音识别服务无法启动」。留在读线程上会走到进程的未捕获异常处理，整个输入法退出；会话也不会结束，要等用户停下再等满最终结果的时限。
     */
    private static void decoderCrashReachesTheCaller() throws Exception {
        Harness harness = new Harness();
        harness.limit = 100_000;
        harness.onRead = index -> {
            if (index == 2) harness.server.push(binary("BOOM"));
        };
        AtomicReference<Throwable> uncaught = new AtomicReference<>();
        Thread.UncaughtExceptionHandler previous = Thread.getDefaultUncaughtExceptionHandler();
        Thread.setDefaultUncaughtExceptionHandler((thread, error) -> uncaught.set(error));
        try {
            Throwable thrown = harness.runExpectingThrow();
            check(thrown instanceof IllegalStateException, "解码的意外异常在调用线程上抛出");
            check(harness.microphone.reads.get() < 1_000, "解码失败后不再继续录音");
            check(uncaught.get() == null, "异常不能走到未捕获异常处理");
        } finally {
            Thread.setDefaultUncaughtExceptionHandler(previous);
        }
    }

    /** 发送失败、服务端也没留下关闭帧：网络问题。 */
    private static void failedWriteWithoutServerReasonIsNetwork() throws Exception {
        Harness harness = new Harness();
        harness.limit = 100_000;
        harness.onRead = index -> {
            if (index == 2) harness.connection.failWrites = true;
        };
        DoubaoStreamSession.Outcome outcome = harness.run();
        check(outcome.failure() == HttpAsrRecognizer.Failure.NETWORK, "写失败算网络");
    }

    /** 分片的最终结果拼起来再解码，中文字节在分片边界上切开也不受影响。 */
    private static void fragmentedFinalIsReassembled() throws Exception {
        Harness harness = new Harness();
        harness.onRead = index -> {
            if (index == 2) harness.stopped.set(true);
        };
        byte[] whole = bytes("你好|1");
        byte[] head = java.util.Arrays.copyOfRange(whole, 0, 4);
        byte[] tail = java.util.Arrays.copyOfRange(whole, 4, whole.length);
        harness.connection.onLastAudio = () -> {
            harness.server.push(frame(WebSocketFrames.OPCODE_BINARY, head, false));
            harness.server.push(frame(WebSocketFrames.OPCODE_CONTINUATION, tail, true));
        };
        check("你好".equals(harness.run().text()), "分片拼回完整的最终结果");
    }

    /** 服务端在录音还没结束时就给了最终结果：放开麦克风收尾，不等用户。 */
    private static void earlyFinalStopsTheMicrophone() throws Exception {
        Harness harness = new Harness();
        harness.limit = 100_000;
        CountDownLatch delivered = new CountDownLatch(1);
        harness.listener = (text, last) -> delivered.countDown();
        harness.onRead = index -> {
            if (index == 2) harness.server.push(binary("提前|1"));
            if (index == 3) await(delivered, 5_000);
        };
        DoubaoStreamSession.Outcome outcome = harness.run();
        check("提前".equals(outcome.text()) && outcome.failure() == null, "提前的最终结果");
        check(harness.microphone.stopped && harness.microphone.reads.get() < 1_000, "不再继续录音");
    }

    /**
     * 腾讯云在业务握手之前一帧音频都不发：握手迟迟不来时按超时结束。
     * 麦克风在等待期间已经开始读，读到的 PCM 留在本机队列里，超时后整段丢掉。
     */
    private static void tencentWaitsForHandshakeBeforeAudio() throws Exception {
        Harness harness = Harness.tencent();
        harness.limit = 100_000;
        harness.handshakeTimeoutMillis = 150;
        DoubaoStreamSession.Outcome outcome = harness.run();
        check(outcome.text() == null && outcome.failure() == HttpAsrRecognizer.Failure.TIMEOUT,
            "握手超时按超时结束");
        check(harness.microphone.reads.get() > 0, "握手等待期间要读麦克风");
        check(harness.connection.sends.isEmpty(), "握手前不发任何帧");
    }

    /** 升级之后第一帧是错误：不发音频，错误码按腾讯云的固定映射归类，不回显服务端文字。 */
    private static void tencentErrorSendsNoAudio() throws Exception {
        Harness harness = Harness.tencent();
        harness.limit = 100_000;
        harness.server.push(text("ERR:4002"));
        DoubaoStreamSession.Outcome outcome = harness.run();
        check(outcome.text() == null && outcome.failure() == HttpAsrRecognizer.Failure.SERVICE,
            "认证失败归到服务配置");
        check(harness.connection.sends.isEmpty(), "错误帧之前不发音频");
    }

    /** 握手之后发裸 PCM，按 6400 字节一块、不加豆包帧头；结束时先发文本 end 再等 final。 */
    private static void tencentSendsRawPcmAndTextEnd() throws Exception {
        Harness harness = Harness.tencent();
        harness.limit = CHUNK * 4L;
        harness.server.push(text("HANDSHAKE"));
        harness.listener = (value, last) -> { };
        harness.onRead = index -> {
            if (index == 1) harness.stopped.set(true);
        };
        harness.connection.onTextEnd = () -> harness.server.push(text("FINAL"));
        DoubaoStreamSession.Outcome outcome = harness.run();
        check("最终".equals(outcome.text()) && outcome.failure() == null, "收到合规 final 才算成功");
        check(harness.connection.sends.size() >= 2, "至少一块 PCM 和结束帧");
        for (int index = 0; index < harness.connection.sends.size() - 1; index++) {
            DoubaoStreamSessionSmoke.Sent sent = harness.connection.sends.get(index);
            check(sent.opcode() == WebSocketFrames.OPCODE_BINARY, "音频必须是二进制帧");
            check(sent.payload().length == CHUNK, "按 6400 字节的块发送");
            for (byte value : sent.payload()) check(value == 0x5a, "发送裸 PCM，不套豆包帧头");
        }
        Sent last = harness.connection.sends.get(harness.connection.sends.size() - 1);
        check(last.opcode() == WebSocketFrames.OPCODE_TEXT, "最后发送文本帧");
        check(TencentAsrCodec.END_FRAME.equals(new String(last.payload(), StandardCharsets.UTF_8)),
            "最后发送腾讯云的 end 文本");
        check(harness.microphone.stopped, "结束时放开麦克风");
    }

    /** 没有主动发 end 就收到 final（或服务端提前结束）：失败，不能把已有半句当最终结果。 */
    private static void tencentRejectsFinalBeforeEndWithoutText() throws Exception {
        Harness harness = Harness.tencent();
        harness.limit = 100_000;
        harness.server.push(text("HANDSHAKE"));
        AtomicBoolean finalCallback = new AtomicBoolean();
        harness.listener = (value, last) -> {
            if (last) finalCallback.set(true);
        };
        harness.onRead = index -> {
            if (index == 1) harness.server.push(text("PARTIAL"));
            if (index == 2) harness.server.push(text("FINAL"));
        };
        DoubaoStreamSession.Outcome outcome = harness.run();
        check(outcome.text() == null && outcome.failure() != null,
            "没有 end 的 final 不能返回文字");
        check(!finalCallback.get(), "提前 final 不触发最终回调");
        check(harness.connection.sends.stream().noneMatch(sent ->
            sent.opcode() == WebSocketFrames.OPCODE_TEXT), "没有主动发 end");
    }

    /** 识别到一半断线：腾讯云不像豆包那样保留 partial，结果必须是失败而不是半句文字。 */
    private static void tencentDisconnectDropsPartialText() throws Exception {
        Harness harness = Harness.tencent();
        harness.limit = 100_000;
        harness.server.push(text("HANDSHAKE"));
        harness.onRead = index -> {
            if (index == 1) {
                harness.server.push(text("PARTIAL"));
                harness.server.eof();
            }
        };
        DoubaoStreamSession.Outcome outcome = harness.run();
        check(outcome.text() == null && outcome.failure() == HttpAsrRecognizer.Failure.NETWORK,
            "断线失败且不返回旧文字");
    }

    /** 文本消息分片后按起始帧类型拼接，严格 UTF-8 在字符中间切开也要还原；续帧不会和二进制混淆。 */
    private static void tencentTextFragmentsAreReassembled() throws Exception {
        Harness harness = Harness.tencent();
        harness.limit = 100_000;
        harness.server.push(text("HANDSHAKE"));
        AtomicReference<String> heard = new AtomicReference<>();
        harness.listener = (value, last) -> {
            if (!last) heard.set(value);
        };
        harness.onRead = index -> {
            if (index == 1) {
                byte[] whole = bytes("中文");
                byte[] head = java.util.Arrays.copyOfRange(whole, 0, 4);
                byte[] tail = java.util.Arrays.copyOfRange(whole, 4, whole.length);
                harness.server.push(frame(WebSocketFrames.OPCODE_TEXT, head, false));
                harness.server.push(frame(WebSocketFrames.OPCODE_CONTINUATION, tail, true));
            }
            if (index == 2) harness.stopped.set(true);
        };
        harness.connection.onTextEnd = () -> harness.server.push(text("FINAL"));
        DoubaoStreamSession.Outcome outcome = harness.run();
        check("中文".equals(heard.get()), "文本分片拼回完整的 UTF-8 字符");
        check("最终".equals(outcome.text()) && !outcome.text().isEmpty(), "分片后仍能正常结束并返回非空文字");
        // 腾讯协议收到二进制数据帧是协议错误，不能当成文本续帧拼接。
        Harness binary = Harness.tencent();
        binary.limit = 100_000;
        binary.server.push(text("HANDSHAKE"));
        binary.onRead = index -> {
            if (index == 1) binary.server.push(binary("不是文本"));
        };
        check(binary.run().failure() == HttpAsrRecognizer.Failure.SERVICE, "腾讯协议拒绝二进制数据帧");
    }

    /** 取消会打断等待、读和写，腾讯云同样不返回已经显示的半句。 */
    private static void tencentCancelDropsPartialText() throws Exception {
        Harness harness = Harness.tencent();
        harness.limit = 100_000;
        harness.server.push(text("HANDSHAKE"));
        harness.onRead = index -> {
            if (index == 1) {
                harness.server.push(text("PARTIAL"));
            }
            if (index == 2) {
                harness.cancelled.set(true);
                harness.stopped.set(true);
                harness.connection.abort();
            }
        };
        DoubaoStreamSession.Outcome outcome = harness.run();
        check(outcome.text() == null && outcome.failure() == HttpAsrRecognizer.Failure.CANCELLED,
            "取消不返回 partial");
    }

    /**
     * 结束帧的 socket 写失败、但服务端已经回了 final：读线程必须等写入结果，不能把这次会话
     * 交成成功，也不能把已经显示的 partial 当最终文字。
     */
    private static void tencentEndWriteFailureNeverSucceeds() throws Exception {
        Harness harness = Harness.tencent();
        harness.limit = 100_000;
        harness.server.push(text("HANDSHAKE"));
        AtomicBoolean finalCallback = new AtomicBoolean();
        harness.listener = (value, last) -> {
            if (last) finalCallback.set(true);
        };
        harness.onRead = index -> {
            if (index == 1) harness.stopped.set(true);
        };
        harness.connection.failEndWritesAfterFinal = true;
        harness.connection.onTextEnd = () -> harness.server.push(text("FINAL"));
        DoubaoStreamSession.Outcome outcome = harness.run();
        check(outcome.text() == null && outcome.failure() == HttpAsrRecognizer.Failure.NETWORK,
            "end 写失败不能交成功");
        check(!finalCallback.get(), "写失败时不触发最终回调");
    }

    /**
     * 腾讯云文本消息的原始上限是 1 MiB：分片恰好 1 MiB 仍交给解码器，多 1 字节在 append 前就被拒绝；
     * 豆包的 8 MiB 分片重组上限不受影响。
     */
    private static void tencentTextMessageLimitMatchesRawOneMiB() throws Exception {
        Harness exact = Harness.tencent();
        exact.limit = 100_000;
        AtomicInteger exactDecodes = new AtomicInteger();
        exact.codec = new DoubaoStreamSession.Codec() {
            @Override public byte[] audioFrame(int sequence, byte[] pcm, int length, boolean last) {
                return java.util.Arrays.copyOf(pcm, length);
            }

            @Override public DoubaoStreamSession.Update decode(byte[] payload) {
                return null;
            }

            @Override public DoubaoStreamSession.Update decodeText(String text) {
                exactDecodes.incrementAndGet();
                if (text.equals("HANDSHAKE")) {
                    return new DoubaoStreamSession.Update("", false, null, true);
                }
                if (text.equals("FINAL")) return new DoubaoStreamSession.Update("最终", true);
                if (text.length() == TencentAsrCodec.MAX_MESSAGE_BYTES) {
                    return new DoubaoStreamSession.Update("边界", false);
                }
                return null;
            }

            @Override public byte[] endFrame() {
                return bytes(TencentAsrCodec.END_FRAME);
            }
        };
        exact.server.push(text("HANDSHAKE"));
        byte[] boundary = new byte[TencentAsrCodec.MAX_MESSAGE_BYTES];
        java.util.Arrays.fill(boundary, (byte) 'a');
        int half = boundary.length / 2;
        exact.server.push(frame(WebSocketFrames.OPCODE_TEXT,
            java.util.Arrays.copyOfRange(boundary, 0, half), false));
        exact.server.push(frame(WebSocketFrames.OPCODE_CONTINUATION,
            java.util.Arrays.copyOfRange(boundary, half, boundary.length), true));
        // 读满一块音频后再松手：空采集分支不该影响这条边界消息的收发。
        exact.onRead = index -> {
            if (index == 1) exact.stopped.set(true);
        };
        exact.connection.onTextEnd = () -> exact.server.push(text("FINAL"));
        DoubaoStreamSession.Outcome accepted = exact.run();
        check(accepted.failure() == null && "最终".equals(accepted.text()),
            "恰好 1 MiB 的腾讯云文本消息仍要能解码");
        check(exactDecodes.get() >= 3, "握手、边界消息和最终结果都交给解码器");

        Harness overflow = Harness.tencent();
        overflow.limit = 100_000;
        AtomicInteger overflowDecodes = new AtomicInteger();
        overflow.codec = new DoubaoStreamSession.Codec() {
            @Override public byte[] audioFrame(int sequence, byte[] pcm, int length, boolean last) {
                return java.util.Arrays.copyOf(pcm, length);
            }

            @Override public DoubaoStreamSession.Update decode(byte[] payload) {
                return null;
            }

            @Override public DoubaoStreamSession.Update decodeText(String text) {
                overflowDecodes.incrementAndGet();
                return text.equals("HANDSHAKE")
                    ? new DoubaoStreamSession.Update("", false, null, true) : null;
            }
        };
        overflow.server.push(text("HANDSHAKE"));
        byte[] oversized = new byte[TencentAsrCodec.MAX_MESSAGE_BYTES];
        java.util.Arrays.fill(oversized, (byte) 'b');
        overflow.server.push(frame(WebSocketFrames.OPCODE_TEXT, oversized, false));
        overflow.server.push(frame(WebSocketFrames.OPCODE_CONTINUATION, new byte[] {'x'}, true));
        DoubaoStreamSession.Outcome rejected = overflow.run();
        check(rejected.failure() == HttpAsrRecognizer.Failure.SERVICE,
            "腾讯云文本消息超过 1 MiB 必须按协议错误结束");
        check(overflowDecodes.get() == 1, "超限消息不能进入解码器");

        Harness doubao = new Harness();
        doubao.limit = 100_000;
        byte[] large = new byte[TencentAsrCodec.MAX_MESSAGE_BYTES + 1];
        java.util.Arrays.fill(large, 0, large.length - 2, (byte) 'd');
        large[large.length - 2] = '|';
        large[large.length - 1] = '0';
        int largeHalf = large.length / 2;
        doubao.server.push(frame(WebSocketFrames.OPCODE_BINARY,
            java.util.Arrays.copyOfRange(large, 0, largeHalf), false));
        doubao.server.push(frame(WebSocketFrames.OPCODE_CONTINUATION,
            java.util.Arrays.copyOfRange(large, largeHalf, large.length), true));
        doubao.onRead = index -> {
            if (index == 2) doubao.stopped.set(true);
        };
        AtomicReference<String> heard = new AtomicReference<>();
        doubao.listener = (value, last) -> {
            if (!last) heard.set(value);
        };
        doubao.connection.onLastAudio = () -> doubao.server.push(binary("完成|1"));
        DoubaoStreamSession.Outcome doubaoOutcome = doubao.run();
        check("完成".equals(doubaoOutcome.text()), "豆包仍接受超过 1 MiB 的分片消息");
        check(heard.get() != null && heard.get().length() == large.length - 2,
            "豆包分片上限仍是原来的 8 MiB");
    }

    /** 只接受官方签名地址和空请求头；常见错误码映射到既有失败类别，不新增用户文案。 */
    private static void tencentEndpointAndErrorMappingAreBounded() {
        String endpoint = "wss://asr.cloud.tencent.com/asr/v2/1259220000?signature=synthetic";
        check(TencentAsrCodec.usable("tencent", "tencent_websocket", endpoint, new String[0]),
            "官方签名 WSS 和空请求头可用");
        check(!TencentAsrCodec.usable("doubao", "tencent_websocket", endpoint, new String[0]),
            "服务名必须是腾讯云");
        check(!TencentAsrCodec.usable("tencent", "tencent_websocket",
                endpoint.replace("asr.cloud.tencent.com", "example.invalid"), new String[0]),
            "非官方地址不可用");
        check(!TencentAsrCodec.usable("tencent", "tencent_websocket", endpoint,
                new String[] {"x-api-key", "secret"}), "腾讯云不接受额外请求头");
        check(VoiceFailurePolicy.tencentError(4000L) == HttpAsrRecognizer.Failure.PACKET
                && VoiceFailurePolicy.tencentError(4006L) == HttpAsrRecognizer.Failure.BUSY
                && VoiceFailurePolicy.tencentError(5001L) == HttpAsrRecognizer.Failure.BUSY
                && VoiceFailurePolicy.tencentError(4002L) == HttpAsrRecognizer.Failure.SERVICE,
            "腾讯云常见错误码映射到现有类别");
        // 4000 说的是音频包/节奏，不是录音时长：提示不能复用 LIMIT 的「请缩短录音」。
        String packetNotice = VoiceFailurePolicy.message(HttpAsrRecognizer.Failure.PACKET);
        check(!packetNotice.contains("缩短录音") && packetNotice.contains("音频发送异常"),
            "腾讯云 4000 给出音频包被拒绝的固定提示，不是「请缩短录音」");
    }

    /**
     * 腾讯云的实时约束是共享层和协议文档里的固定数值，测试把它们钉住，防止改常量时悄悄偏离：
     * 每 200 ms 一块 6400 字节（16 kHz 单声道 16 位），单次上限 300 秒正好 1500 个整块。
     */
    private static void tencentChunkAndDurationLimitsArePinned() {
        check(TencentAsrCodec.CHUNK_BYTES == 6400, "腾讯云一块是 6400 字节");
        check(TencentAsrCodec.CHUNK_BYTES == WavAudio.SAMPLE_RATE * 2 * 200 / 1000,
            "6400 字节正好是 16 kHz 单声道 16 位 PCM 的 200 ms");
        check(TencentAsrCodec.MAX_STREAM_MILLIS == 300_000, "腾讯云单次上限是 300 秒");
        long maximum = (long) WavAudio.SAMPLE_RATE * 2 * TencentAsrCodec.MAX_STREAM_MILLIS / 1000;
        check(maximum == 9_600_000L && TencentAsrCodec.MAX_STREAM_BYTES == maximum,
            "300 秒的字节上限是 9,600,000");
        check(maximum % TencentAsrCodec.CHUNK_BYTES == 0
                && maximum / TencentAsrCodec.CHUNK_BYTES == 1500,
            "300 秒正好是 1500 个整块，到限时不留半块");
        check(TencentAsrCodec.validModel("") && TencentAsrCodec.validModel("  ")
                && TencentAsrCodec.validModel("Hy-ASR-3.0-preview")
                && TencentAsrCodec.validModel("16k_zh_en"),
            "腾讯云模型留空或合法名字可以用");
        check(!TencentAsrCodec.validModel("bad model") && !TencentAsrCodec.validModel("模型")
                && !TencentAsrCodec.validModel("bad/model")
                && !TencentAsrCodec.validModel("x".repeat(129)),
            "腾讯云模型拒绝空格、中文、斜杠和超过 128 字节");
        check(TencentAsrCodec.displayedModel("", "Hy-ASR-3.0-preview").equals("Hy-ASR-3.0-preview")
                && TencentAsrCodec.displayedModel("  ", null).equals(TencentAsrCodec.DEFAULT_MODEL)
                && TencentAsrCodec.displayedModel(null, "  ").equals(TencentAsrCodec.DEFAULT_MODEL)
                && TencentAsrCodec.displayedModel(" 16k_zh ", "Hy-ASR-3.0-preview").equals("16k_zh")
                && TencentAsrCodec.displayedModel("", " Hy-ASR-3.0-preview ").equals("Hy-ASR-3.0-preview"),
            "留空的腾讯云模型在设置页显示目录默认名，已保存的名字原样显示");
    }

    /**
     * 真实的采集块是 6400 字节，而 AudioRecord 会短读：会话必须把短读拼满一块再发，
     * 不能把半块当成一帧。这里用 1000 字节的短读驱动 6400 字节的块。
     */
    private static void tencentMergesShortReadsIntoFullChunks() throws Exception {
        Harness harness = Harness.tencent();
        harness.chunkBytes = TencentAsrCodec.CHUNK_BYTES;
        harness.limit = 2L * TencentAsrCodec.CHUNK_BYTES;
        harness.microphone.maxRead = 1000;
        harness.server.push(text("HANDSHAKE"));
        harness.connection.onTextEnd = () -> harness.server.push(text("FINAL"));
        DoubaoStreamSession.Outcome outcome = harness.run();
        check(outcome.failure() == null && outcome.capped(), "到上限自己收尾并交出结果");
        check(harness.connection.sends.size() == 3, "两块音频加一个结束帧");
        for (int index = 0; index < 2; index++) {
            Sent sent = harness.connection.sends.get(index);
            check(sent.opcode() == WebSocketFrames.OPCODE_BINARY
                    && sent.payload().length == TencentAsrCodec.CHUNK_BYTES,
                "短读拼满 6400 字节才发一块");
            for (byte value : sent.payload()) check(value == 0x5a, "发出去的是裸 PCM");
        }
        check(harness.microphone.reads.get() >= 13,
            "两块 6400 字节至少由 13 次 1000 字节的短读拼出来");
        Sent last = harness.connection.sends.get(2);
        check(last.opcode() == WebSocketFrames.OPCODE_TEXT, "最后仍是文本 end");
    }

    /** S16LE 以两个字节为一个样点：停止时只发偶数个字节的尾包，不留半个样点。 */
    private static void tencentSendsOnlyEvenTailPackets() throws Exception {
        Harness harness = Harness.tencent();
        harness.chunkBytes = TencentAsrCodec.CHUNK_BYTES;
        harness.limit = 100_000;
        harness.microphone.maxRead = 3;
        harness.onRead = index -> {
            if (index == 1) harness.stopped.set(true);
        };
        harness.server.push(text("HANDSHAKE"));
        harness.connection.onTextEnd = () -> harness.server.push(text("FINAL"));
        DoubaoStreamSession.Outcome outcome = harness.run();
        check(outcome.failure() == null, "尾包能正常收尾");
        check(harness.connection.sends.size() == 2, "只有尾包和结束帧");
        Sent tail = harness.connection.sends.get(0);
        check(tail.opcode() == WebSocketFrames.OPCODE_BINARY && tail.payload().length == 2,
            "3 个字节的尾包只发前面的偶数部分");
        check(tail.payload()[0] == 0x5a && tail.payload()[1] == 0x5a, "尾包也是裸 PCM");
        check(harness.connection.sends.get(1).opcode() == WebSocketFrames.OPCODE_TEXT,
            "尾包之后是文本 end");
    }

    /** 发送节拍：完成延迟不逐包累积，落后超过一包才从完成时刻重排。 */
    private static void tencentPacerAnchorsToScheduledTime() {
        final long interval = 200_000_000L;
        TencentAsrPacer pacer = new TencentAsrPacer();
        pacer.reset(1_000_000_000L);
        check(pacer.sent(1_005_000_000L, interval) == 1_200_000_000L,
            "完成晚 5ms 时下一包仍在计划时刻");
        check(pacer.sent(1_205_000_000L, interval) == 1_400_000_000L,
            "连续晚 5ms 不会把计划时刻往后推");
        TencentAsrPacer late = new TencentAsrPacer();
        late.reset(0L);
        check(late.sent(600_000_000L, interval) == 800_000_000L,
            "落后超过一包时从完成时刻重排");
    }

    /** 发送耗时不能逐帧累积：锚应发时刻时 4 帧约 600 ms，锚完成时刻则约 1050 ms。 */
    private static void tencentPacingDoesNotAccumulateSendLatency() throws Exception {
        Harness harness = Harness.tencent();
        harness.chunkBytes = TencentAsrCodec.CHUNK_BYTES;
        harness.limit = TencentAsrCodec.CHUNK_BYTES * 4L;
        harness.connection.binarySendDelayMillis = 150;
        harness.server.push(text("HANDSHAKE"));
        harness.onRead = index -> {
            if (index == 4) harness.stopped.set(true);
        };
        harness.connection.onTextEnd = () -> harness.server.push(text("FINAL"));
        DoubaoStreamSession.Outcome outcome = harness.run();
        check(outcome.failure() == null && "最终".equals(outcome.text()), "慢网下仍能拿到最终结果");
        List<Long> times = harness.connection.binarySendNanos;
        check(times.size() >= 4, "四帧都要发出去");
        long spanMillis = (times.get(3) - times.get(0)) / 1_000_000L;
        check(spanMillis < 850, "发送耗时不能逐帧累积（旧实现约 1050ms，新实现约 600ms）");
        check(spanMillis > 450, "仍要按约 200ms 一帧排期");
    }

    /** 握手没到就松手、而且一个样点都没录到：立即按空结果收尾，不等满握手期限，也不发空 end。 */
    private static void tencentStopBeforeHandshakeEndsEmptyQuickly() throws Exception {
        Harness harness = Harness.tencent();
        harness.handshakeTimeoutMillis = 5_000;
        // 假麦克风不按实时速度读。不限制的话这 100 ms 会积下真实字节，会话必须改去等握手。
        harness.microphone.maxRead = 0;
        Thread stopper = new Thread(() -> {
            try {
                Thread.sleep(100);
            } catch (InterruptedException error) {
                Thread.currentThread().interrupt();
                return;
            }
            harness.stopped.set(true);
        }, "smoke-tencent-stop");
        stopper.setDaemon(true);
        long started = System.nanoTime();
        stopper.start();
        DoubaoStreamSession.Outcome outcome = harness.run();
        long elapsedMillis = TimeUnit.NANOSECONDS.toMillis(System.nanoTime() - started);
        check(outcome.text() == null && outcome.failure() == HttpAsrRecognizer.Failure.EMPTY,
            "没等到握手就松手按空结果收尾");
        check(elapsedMillis < 2_000, "松手后立即收尾，不等满五秒握手期限");
        check(harness.microphone.reads.get() > 0, "松手前已经碰过麦克风");
        check(harness.connection.sends.isEmpty(), "不发任何帧，包括空 end");
    }

    /** 握手到达之前已经读到的 PCM 先留在本机，握手成功后按原样发出，不能把开头丢掉。 */
    private static void tencentSendsAudioCapturedBeforeHandshake() throws Exception {
        Harness harness = Harness.tencent();
        harness.handshakeTimeoutMillis = 2_000;
        harness.limit = 100_000;
        AtomicBoolean handshakeSeen = new AtomicBoolean();
        AtomicBoolean sentBeforeHandshake = new AtomicBoolean();
        harness.connection.onSend = () -> {
            if (!handshakeSeen.get()) sentBeforeHandshake.set(true);
        };
        harness.onRead = index -> {
            if (index == 2) {
                handshakeSeen.set(true);
                harness.server.push(text("HANDSHAKE"));
            }
            if (index == 4) harness.stopped.set(true);
        };
        harness.connection.onTextEnd = () -> harness.server.push(text("FINAL"));
        DoubaoStreamSession.Outcome outcome = harness.run();
        check(outcome.failure() == null && "最终".equals(outcome.text()),
            "握手前录到的音频在握手后发出");
        check(!sentBeforeHandshake.get(), "业务握手之前不发音频");
        int pcm = 0;
        for (Sent sent : harness.connection.sends) {
            if (sent.opcode() == WebSocketFrames.OPCODE_BINARY) pcm += sent.payload().length;
        }
        check(pcm >= 20, "至少发出握手前已经读到的音频");
        Sent last = harness.connection.sends.get(harness.connection.sends.size() - 1);
        check(TencentAsrCodec.END_FRAME.equals(new String(last.payload(), StandardCharsets.UTF_8)),
            "最后仍是 end");
    }

    /** 松手时队列里已经有 PCM、握手还没到：等到握手再按原样上传，不把这段当成空结果丢掉。 */
    private static void tencentUploadsQueuedAudioWhenHandshakeArrivesAfterStop() throws Exception {
        Harness harness = Harness.tencent();
        harness.handshakeTimeoutMillis = 2_000;
        harness.limit = 100_000;
        harness.onRead = index -> {
            if (index == 2) harness.stopped.set(true);
        };
        Thread handshake = new Thread(() -> {
            try {
                Thread.sleep(150);
            } catch (InterruptedException error) {
                Thread.currentThread().interrupt();
                return;
            }
            harness.server.push(text("HANDSHAKE"));
        }, "smoke-late-handshake");
        handshake.setDaemon(true);
        harness.connection.onTextEnd = () -> harness.server.push(text("FINAL"));
        long started = System.nanoTime();
        handshake.start();
        DoubaoStreamSession.Outcome outcome = harness.run();
        long elapsedMillis = TimeUnit.NANOSECONDS.toMillis(System.nanoTime() - started);
        check(outcome.failure() == null && "最终".equals(outcome.text()),
            "松手后等到握手再上传");
        int pcm = 0;
        for (Sent sent : harness.connection.sends) {
            if (sent.opcode() == WebSocketFrames.OPCODE_BINARY) pcm += sent.payload().length;
        }
        check(pcm >= 20, "松手前录到的音频要发出去");
        check(elapsedMillis < 2_000, "握手到来后就上传，不用等满期限");
    }

    /** 松手时已经有 PCM，但握手直到期限都没来：按超时结束，不把队列里的音频发出去。 */
    private static void tencentStopWithAudioTimesOutWithoutSending() throws Exception {
        Harness harness = Harness.tencent();
        harness.handshakeTimeoutMillis = 200;
        harness.onRead = index -> {
            if (index == 2) harness.stopped.set(true);
        };
        long started = System.nanoTime();
        DoubaoStreamSession.Outcome outcome = harness.run();
        long elapsedMillis = TimeUnit.NANOSECONDS.toMillis(System.nanoTime() - started);
        check(outcome.text() == null && outcome.failure() == HttpAsrRecognizer.Failure.TIMEOUT,
            "有音频但握手没到按超时结束");
        check(harness.connection.sends.isEmpty(), "超时后不上传已经录到的音频");
        check(harness.microphone.reads.get() >= 2, "松手前已经读到音频");
        check(elapsedMillis < 2_000, "按握手期限结束，不多等");
    }

    /** 假麦克风读得比实时快，握手期限加一秒的队列会被撑满：整段失败，一帧都不发。 */
    private static void tencentQueueOverflowFailsWithoutSending() throws Exception {
        Harness harness = Harness.tencent();
        harness.chunkBytes = TencentAsrCodec.CHUNK_BYTES;
        harness.handshakeTimeoutMillis = 5_000;
        harness.limit = 10_000_000;
        long started = System.nanoTime();
        DoubaoStreamSession.Outcome outcome = harness.run();
        long elapsedMillis = TimeUnit.NANOSECONDS.toMillis(System.nanoTime() - started);
        check(outcome.text() == null && outcome.failure() == HttpAsrRecognizer.Failure.PACKET,
            "队列满按音频包失败，不提交半截结果");
        check(harness.connection.sends.isEmpty(), "队列满之后不发音频，也不发 end");
        check(elapsedMillis < 2_000, "队列满要马上失败，不能先干等握手期限");
    }

    /** 握手到了但一帧 PCM 都没读到：空结果，不发空 end。 */
    private static void tencentEmptyCaptureDoesNotSendEnd() throws Exception {
        Harness harness = Harness.tencent();
        harness.server.push(text("HANDSHAKE"));
        harness.microphone.maxRead = 0;
        harness.onRead = index -> {
            if (index == 1) harness.stopped.set(true);
        };
        DoubaoStreamSession.Outcome outcome = harness.run();
        check(outcome.text() == null && outcome.failure() == HttpAsrRecognizer.Failure.EMPTY,
            "没有 PCM 时按空结果收尾");
        check(harness.connection.sends.isEmpty(), "空采集不发空 end");
    }

    /** 一次会话的假环境：服务端回包流、连接、麦克风和帧编解码。 */
    private static final class Harness {
        final ServerStream server = new ServerStream();
        final FakeConnection connection = new FakeConnection(server);
        final FakeMicrophone microphone = new FakeMicrophone();
        final AtomicBoolean stopped = new AtomicBoolean();
        final AtomicBoolean cancelled = new AtomicBoolean();
        volatile IntConsumer onRead = index -> { };
        DoubaoStreamSession.Listener listener;
        DoubaoStreamSession.Codec codec = CODEC;
        long limit = 100_000;
        /** 会话的块大小；腾讯云的用例可以换成真实的 6400，其余用例保持最小的 10 字节。 */
        int chunkBytes = CHUNK;
        long finalTimeoutMillis = 5_000;
        boolean textProtocol;
        long handshakeTimeoutMillis = 5_000;

        static Harness tencent() {
            Harness harness = new Harness();
            harness.textProtocol = true;
            harness.codec = TENCENT_CODEC;
            return harness;
        }

        DoubaoStreamSession.Outcome run() throws InterruptedException {
            microphone.harness = this;
            DoubaoStreamSession session = new DoubaoStreamSession(server, connection, microphone, codec,
                listener, stopped, cancelled, limit, chunkBytes, finalTimeoutMillis, textProtocol,
                handshakeTimeoutMillis);
            AtomicReference<DoubaoStreamSession.Outcome> result = new AtomicReference<>();
            Thread runner = new Thread(() -> result.set(session.run()), "smoke-doubao-session");
            runner.setDaemon(true);
            runner.start();
            runner.join(15_000);
            check(!runner.isAlive(), "会话必须结束，不能挂住");
            check(result.get() != null, "会话给出结果");
            return result.get();
        }

        /** 跑一次会话，返回 run() 抛出的异常；没有抛出时失败。 */
        Throwable runExpectingThrow() throws InterruptedException {
            microphone.harness = this;
            DoubaoStreamSession session = new DoubaoStreamSession(server, connection, microphone, codec,
                listener, stopped, cancelled, limit, chunkBytes, finalTimeoutMillis, textProtocol,
                handshakeTimeoutMillis);
            AtomicReference<Throwable> thrown = new AtomicReference<>();
            Thread runner = new Thread(() -> {
                try {
                    session.run();
                } catch (RuntimeException | LinkageError error) {
                    thrown.set(error);
                }
            }, "smoke-doubao-session");
            runner.setDaemon(true);
            runner.start();
            runner.join(15_000);
            check(!runner.isAlive(), "会话必须结束，不能挂住");
            return thrown.get();
        }
    }

    /** 帧编解码：音频帧只带序号和是否最后一帧；回包是「文字|是否最终」，「ERR:错误码」是错误帧，ERR 是读不懂的回包，BOOM 让解码抛出意外异常。 */
    private static final DoubaoStreamSession.Codec CODEC = new DoubaoStreamSession.Codec() {
        @Override public byte[] audioFrame(int sequence, byte[] pcm, int length, boolean last) {
            return new byte[] {(byte) sequence, (byte) (last ? 1 : 0)};
        }

        @Override public DoubaoStreamSession.Update decode(byte[] payload) {
            String value = new String(payload, StandardCharsets.UTF_8);
            if (value.equals("BOOM")) throw new IllegalStateException("synthetic decoder failure");
            if (value.startsWith("ERR:")) {
                return DoubaoStreamSession.Update.failed(
                    VoiceFailurePolicy.doubaoError(Integer.valueOf(value.substring(4))));
            }
            int separator = value.lastIndexOf('|');
            if (separator < 0) return null;
            return new DoubaoStreamSession.Update(value.substring(0, separator),
                value.substring(separator + 1).equals("1"));
        }
    };

    /**
     * 腾讯云的假解码器：握手、错误码、中间结果和最终结果都用固定合成消息；
     * 不经过 Android、org.json 或 JNI，专门驱动会话的收发时序。
     */
    private static final DoubaoStreamSession.Codec TENCENT_CODEC = new DoubaoStreamSession.Codec() {
        @Override public byte[] audioFrame(int sequence, byte[] pcm, int length, boolean last) {
            return java.util.Arrays.copyOf(pcm, length);
        }

        @Override public DoubaoStreamSession.Update decode(byte[] payload) {
            return null;
        }

        @Override public DoubaoStreamSession.Update decodeText(String text) {
            if (text.equals("HANDSHAKE")) {
                return new DoubaoStreamSession.Update("", false, null, true);
            }
            if (text.equals("PARTIAL")) return new DoubaoStreamSession.Update("一半", false);
            if (text.equals("中文")) return new DoubaoStreamSession.Update("中文", false);
            if (text.equals("FINAL")) return new DoubaoStreamSession.Update("最终", true);
            if (text.startsWith("ERR:")) {
                return DoubaoStreamSession.Update.failed(
                    VoiceFailurePolicy.tencentError(Long.valueOf(text.substring(4))));
            }
            return null;
        }

        @Override public byte[] endFrame() {
            return bytes(TencentAsrCodec.END_FRAME);
        }
    };

    /** 一次实际写出的帧，供腾讯云测试核对裸 PCM 与结束文本。 */
    record Sent(int opcode, byte[] payload) {}

    private static final class FakeMicrophone implements DoubaoStreamSession.Microphone {
        final AtomicInteger reads = new AtomicInteger();
        volatile boolean stopped;
        /** 单次最多返回的字节数；真机的 AudioRecord 会短读，默认一次读满方便其他用例。 */
        volatile int maxRead = Integer.MAX_VALUE;
        Harness harness;

        @Override public int read(byte[] buffer, int length) {
            int index = reads.incrementAndGet();
            harness.onRead.accept(index);
            int count = Math.min(length, maxRead);
            // 固定填充值让腾讯云的测试能确认发出去的是裸 PCM，而不是豆包的帧头。
            java.util.Arrays.fill(buffer, 0, count, (byte) 0x5a);
            // 真麦克风每块要等约 100 ms 才读满；这里稍等一下，免得空转的采集循环把读线程挤得来不及收尾。
            try {
                Thread.sleep(2);
            } catch (InterruptedException error) {
                Thread.currentThread().interrupt();
            }
            return count;
        }

        @Override public void stop() {
            stopped = true;
        }
    }

    private static final class FakeConnection implements DoubaoStreamSession.Connection {
        private final ServerStream server;
        final AtomicInteger lastAudioFrames = new AtomicInteger();
        final CountDownLatch pong = new CountDownLatch(1);
        final AtomicReference<String> pongPayload = new AtomicReference<>();
        final List<Sent> sends = new CopyOnWriteArrayList<>();
        final List<Long> binarySendNanos = new CopyOnWriteArrayList<>();
        /** 模拟慢网：二进制帧发送前先等这么久。 */
        volatile long binarySendDelayMillis;
        volatile Runnable onLastAudio = () -> { };
        volatile Runnable onTextEnd = () -> { };
        volatile boolean failWrites;
        /** 模拟服务端已收到 end 并回了 final、但本地写端仍报错的竞态。 */
        volatile boolean failEndWritesAfterFinal;
        /** 每次 send 一开始就调用，用来确认音频没有抢在业务握手之前发出。 */
        volatile Runnable onSend = () -> { };
        private volatile boolean aborted;

        FakeConnection(ServerStream server) {
            this.server = server;
        }

        @Override public synchronized void send(int opcode, byte[] payload) throws IOException {
            onSend.run();
            if (aborted || failWrites) throw new IOException("synthetic closed connection");
            if (opcode == WebSocketFrames.OPCODE_BINARY && binarySendDelayMillis > 0) {
                try {
                    Thread.sleep(binarySendDelayMillis);
                } catch (InterruptedException error) {
                    Thread.currentThread().interrupt();
                    throw new IOException("synthetic interrupted send");
                }
            }
            if (opcode == WebSocketFrames.OPCODE_BINARY) binarySendNanos.add(System.nanoTime());
            sends.add(new Sent(opcode, payload.clone()));
            if (opcode == WebSocketFrames.OPCODE_PONG) {
                pongPayload.set(new String(payload, StandardCharsets.UTF_8));
                pong.countDown();
                return;
            }
            if (opcode == WebSocketFrames.OPCODE_TEXT
                    && TencentAsrCodec.END_FRAME.equals(new String(payload, StandardCharsets.UTF_8))) {
                onTextEnd.run();
                if (failEndWritesAfterFinal) throw new IOException("synthetic end write failure");
                return;
            }
            if (opcode == WebSocketFrames.OPCODE_BINARY && payload.length == 2 && payload[1] == 1) {
                lastAudioFrames.incrementAndGet();
                onLastAudio.run();
            }
        }

        @Override public void abort() {
            aborted = true;
            server.abort();
        }
    }

    /** 服务端回包；available() 永远是 0，和 Conscrypt 的 TLS socket 一样。 */
    private static final class ServerStream extends InputStream {
        private static final byte[] END = new byte[0];
        private static final byte[] CLOSED = new byte[0];
        private final LinkedBlockingQueue<byte[]> chunks = new LinkedBlockingQueue<>();
        private byte[] current;
        private int offset;

        void push(byte[] value) {
            chunks.add(value);
        }

        void eof() {
            chunks.add(END);
        }

        void abort() {
            chunks.add(CLOSED);
        }

        @Override public int available() {
            return 0;
        }

        @Override public int read() throws IOException {
            byte[] one = new byte[1];
            return read(one, 0, 1) < 0 ? -1 : one[0] & 0xff;
        }

        @Override public int read(byte[] buffer, int off, int length) throws IOException {
            while (current == null || offset == current.length) {
                try {
                    current = chunks.take();
                } catch (InterruptedException error) {
                    Thread.currentThread().interrupt();
                    throw new InterruptedIOException();
                }
                offset = 0;
                if (current == END) {
                    chunks.add(END);
                    current = null;
                    return -1;
                }
                if (current == CLOSED) {
                    chunks.add(CLOSED);
                    current = null;
                    throw new IOException("synthetic socket closed");
                }
            }
            int count = Math.min(length, current.length - offset);
            System.arraycopy(current, offset, buffer, off, count);
            offset += count;
            return count;
        }
    }

    private static byte[] binary(String value) {
        return frame(WebSocketFrames.OPCODE_BINARY, bytes(value), true);
    }

    private static byte[] text(String value) {
        return frame(WebSocketFrames.OPCODE_TEXT, bytes(value), true);
    }

    /** 服务端帧不加掩码；支持 7 位、16 位和 64 位的载荷长度。 */
    private static byte[] frame(int opcode, byte[] payload, boolean fin) {
        int offset = payload.length < 126 ? 2 : payload.length <= 0xffff ? 4 : 10;
        byte[] frame = new byte[offset + payload.length];
        frame[0] = (byte) ((fin ? 0x80 : 0) | opcode);
        if (payload.length < 126) {
            frame[1] = (byte) payload.length;
        } else if (payload.length <= 0xffff) {
            frame[1] = (byte) 126;
            frame[2] = (byte) (payload.length >>> 8 & 0xff);
            frame[3] = (byte) (payload.length & 0xff);
        } else {
            frame[1] = (byte) 127;
            long length = payload.length;
            for (int index = 0; index < 8; index++) {
                frame[2 + index] = (byte) (length >>> (7 - index) * 8 & 0xff);
            }
        }
        System.arraycopy(payload, 0, frame, offset, payload.length);
        return frame;
    }

    private static byte[] bytes(String value) {
        return value.getBytes(StandardCharsets.UTF_8);
    }

    private static boolean await(CountDownLatch latch, long millis) {
        try {
            return latch.await(millis, TimeUnit.MILLISECONDS);
        } catch (InterruptedException error) {
            Thread.currentThread().interrupt();
            return false;
        }
    }

    private static void check(boolean value, String message) {
        if (!value) throw new AssertionError(message);
    }
}
