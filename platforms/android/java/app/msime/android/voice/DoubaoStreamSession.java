package app.msime.android;

import java.io.ByteArrayOutputStream;
import java.io.IOException;
import java.io.InputStream;
import java.nio.charset.CharacterCodingException;
import java.nio.charset.StandardCharsets;
import java.util.Arrays;
import java.util.concurrent.CountDownLatch;
import java.util.concurrent.TimeUnit;
import java.util.concurrent.atomic.AtomicBoolean;

/**
 * 豆包流式的一次会话：采集线程只管把音频帧发出去，另起一条读线程从会话开始就一直读服务端的帧。
 *
 * <p>以前在同一个循环里发完一块音频，再用 {@link InputStream#available()} 看有没有回包。Android 的 TLS socket（Conscrypt）的 available() 只报已经解密、留在本机缓冲里的字节，不会去网络上取，所以说话期间一帧回包也读不到：中间文字不显示，服务端的回包在接收窗口里越积越多，窗口满了服务端写不出去就会断开连接。说得越久越容易断，正是短句正常、长句报网络断开的样子（#9886）。这里不再问 available()，读线程阻塞在 read 上，到一帧处理一帧。
 *
 * <p>本类不碰 Android、org.json 和 JNI：麦克风、帧的编解码和底层发送都由 {@link DoubaoRecognizer} 注入，JVM 冒烟可以直接驱动整个收发过程。
 */
final class DoubaoStreamSession {
    /** 共享豆包解码器接受 1 MiB 的线上帧，再给 WebSocket 帧头留 10 字节。 */
    static final int MAX_INBOUND_FRAME_BYTES = 1_048_576 + 10;
    /** 豆包分片重组后的一条消息上限；腾讯云文本消息用 {@link TencentAsrCodec#MAX_MESSAGE_BYTES}。 */
    private static final int MAX_DOUBAO_MESSAGE_BYTES = 8 * 1024 * 1024;
    /** 发送失败后等读线程读出关闭帧或错误帧的时长：写失败多半是服务端已经断开，原因在它最后发来的帧里。 */
    static final long WRITE_FAILURE_GRACE_MILLIS = 1_000;

    /** 采集来源。 */
    interface Microphone {
        /** 读最多 {@code length} 字节 PCM 到 {@code buffer} 开头，返回读到的字节数，负数表示麦克风出错。 */
        int read(byte[] buffer, int length);

        /** 停止采集。结束录音和会话收尾时都会调用，必须可以重复调用。 */
        void stop();
    }

    /** 协议的帧，由共享层构造和解码；豆包是二进制帧，腾讯云是文本帧。 */
    interface Codec {
        byte[] audioFrame(int sequence, byte[] pcm, int length, boolean last);

        /** 一条完整的服务端数据消息；错误帧返回 {@link Update#failed}，读不懂时返回 null。 */
        Update decode(byte[] payload);

        /** 文本协议（腾讯云）的完整消息；默认按 UTF-8 转回二进制解码，旧的豆包实现不用改。 */
        default Update decodeText(String text) {
            return decode(text == null ? new byte[0] : text.getBytes(StandardCharsets.UTF_8));
        }

        /** 文本协议的结束帧；豆包没有，返回 null。 */
        default byte[] endFrame() {
            return null;
        }
    }

    /** 已经握手完毕的连接。 */
    interface Connection {
        /** 发一帧。读线程回 pong 与采集线程发音频可能同时调用，实现方负责串行写出。 */
        void send(int opcode, byte[] payload) throws IOException;

        /** 关掉连接，让阻塞中的读和写立即失败。可以重复调用。 */
        void abort();
    }

    /** 每次收到非空的识别文字时在读线程回调；中间结果在最终结果之前。 */
    interface Listener {
        void onUpdate(String text, boolean finalResult);
    }

    /**
     * 一条服务端消息：识别文字、是不是最终结果、错误和业务握手标记。
     *
     * <p>腾讯云的 {@code handshake} 表示已经收到 {@code code=0} 且没有结果的首帧；豆包不用这个字段。
     */
    record Update(String text, boolean last, HttpAsrRecognizer.Failure failure, boolean handshake) {
        Update(String text, boolean last) {
            this(text, last, null, false);
        }

        Update(String text, boolean last, HttpAsrRecognizer.Failure failure) {
            this(text, last, failure, false);
        }

        /** 错误帧，原因由 {@link VoiceFailurePolicy#doubaoError} 或 {@link VoiceFailurePolicy#tencentError} 按错误码归类。 */
        static Update failed(HttpAsrRecognizer.Failure failure) {
            return new Update(null, true, failure, false);
        }
    }

    /**
     * 会话结果。{@code text} 是最后一次非空的识别文字，失败时也可能有（识别到一半连接断了）；{@code failure} 为 null 表示正常收到了最终结果，最终结果没有任何文字时是 {@code EMPTY}；{@code capped} 表示录音到了上限、由会话自己结束。
     */
    record Outcome(String text, HttpAsrRecognizer.Failure failure, boolean capped) {}

    private final InputStream in;
    private final Connection connection;
    private final Microphone microphone;
    private final Codec codec;
    private final Listener listener;
    private final AtomicBoolean stopped;
    private final AtomicBoolean cancelled;
    private final long limitBytes;
    private final int chunkBytes;
    private final long finalTimeoutMillis;
    /** 腾讯云：结果走文本帧，结束由客户端发文本 end。 */
    private final boolean textProtocol;
    /** 腾讯云：连上之后等业务握手 {@code code=0} 的时限。 */
    private final long handshakeTimeoutMillis;
    /**
     * 主动结束帧的写入状态：读线程只有在 {@link #END_SENT} 时才能把 final 当成功。
     * 用状态而不是布尔的 {@code endSent}，避免「end 写失败但服务端已经回了 final」被当成成功。
     */
    private volatile int endState = END_NOT_SENT;
    private static final int END_NOT_SENT = 0;
    private static final int END_SENDING = 1;
    private static final int END_SENT = 2;
    private static final int END_FAILED = 3;
    private final Object endLock = new Object();

    private final CountDownLatch done = new CountDownLatch(1);
    /** 腾讯云业务握手。失败、取消和结束也会放行，但那不等于握手成功。 */
    private final CountDownLatch handshake;
    /** 腾讯云按单调时钟排队发送；只由发送线程读写。 */
    private final TencentAsrPacer pacer = new TencentAsrPacer();
    private static final long BYTES_PER_SECOND = (long) WavAudio.SAMPLE_RATE * 2;
    /** 读线程上解码（共享层 JNI）或回调抛出的意外异常；会话结束后在调用线程上重新抛出。 */
    private volatile Throwable crash;
    private final Object lock = new Object();
    /** 以下两项由 {@link #lock} 保护；{@link #done} 一旦放行，failure 不再改变。 */
    private String transcript;
    private HttpAsrRecognizer.Failure failure;

    /**
     * @param limitBytes 单次录音的上限（字节），到了就发最后一帧、等最终结果
     * @param finalTimeoutMillis 发出最后一帧之后等最终结果的时限
     */
    DoubaoStreamSession(InputStream in, Connection connection, Microphone microphone, Codec codec,
                        Listener listener, AtomicBoolean stopped, AtomicBoolean cancelled,
                        long limitBytes, int chunkBytes, long finalTimeoutMillis) {
        this(in, connection, microphone, codec, listener, stopped, cancelled,
            limitBytes, chunkBytes, finalTimeoutMillis, false, 0);
    }

    /**
     * @param textProtocol 腾讯云模式：先等业务握手，只收文本结果，最后主动发 end
     * @param handshakeTimeoutMillis 等业务握手的时限，只有文本协议使用
     */
    DoubaoStreamSession(InputStream in, Connection connection, Microphone microphone, Codec codec,
                        Listener listener, AtomicBoolean stopped, AtomicBoolean cancelled,
                        long limitBytes, int chunkBytes, long finalTimeoutMillis,
                        boolean textProtocol, long handshakeTimeoutMillis) {
        this.in = in;
        this.connection = connection;
        this.microphone = microphone;
        this.codec = codec;
        this.listener = listener;
        this.stopped = stopped;
        this.cancelled = cancelled;
        this.limitBytes = limitBytes;
        this.chunkBytes = chunkBytes;
        this.finalTimeoutMillis = finalTimeoutMillis;
        this.textProtocol = textProtocol;
        this.handshakeTimeoutMillis = handshakeTimeoutMillis;
        this.handshake = new CountDownLatch(textProtocol ? 1 : 0);
    }

    /**
     * 在调用线程上采集并发送，直到收到最终结果、失败或取消。阻塞，不能在主线程调用。
     *
     * <p>读线程上解码或回调抛出的 {@link RuntimeException} 与 {@link LinkageError} 在这里原样重新抛出：以前解码在调用线程上做，调用方为共享 JNI 的意外失败写的兜底（提示「语音识别服务无法启动」）照样生效；留在读线程上会走到进程的未捕获异常处理，整个输入法进程退出。
     */
    Outcome run() {
        Thread reader = new Thread(this::receive, "msime-doubao-reader");
        reader.setDaemon(true);
        reader.start();
        Outcome outcome;
        try {
            outcome = send();
        } finally {
            microphone.stop();
            // 读线程可能还阻塞在 read 上（失败、超时或取消时），关掉连接让它退出。
            connection.abort();
        }
        Throwable error = crash;
        if (error instanceof RuntimeException runtime) throw runtime;
        if (error instanceof LinkageError linkage) throw linkage;
        return outcome;
    }

    private Outcome send() {
        if (textProtocol) return sendTextProtocol();
        return sendDoubao();
    }

    private Outcome sendDoubao() {
        byte[] chunk = new byte[chunkBytes];
        long sent = 0;
        int sequence = 1;
        boolean capped = false;
        while (true) {
            if (cancelled.get()) return outcome(false);
            // 读线程已经结束（服务端报错、关闭连接或提前给了最终结果），不必再录。
            if (done.getCount() == 0) return outcome(false);
            boolean stopping = stopped.get();
            boolean full = sent >= limitBytes;
            boolean last = stopping || full;
            if (last) {
                capped = full && !stopping;
                // 等最终结果之前先放开麦克风。
                microphone.stop();
            }
            int requested = last ? 0 : VoiceCapturePolicy.readLength(limitBytes, sent, chunk.length);
            int read = requested == 0 ? 0 : microphone.read(chunk, requested);
            if (read < 0) {
                finish(HttpAsrRecognizer.Failure.UNAVAILABLE);
                return outcome(false);
            }
            sent += read;
            byte[] frame = codec.audioFrame(sequence++, chunk, read, last);
            if (frame == null) {
                finish(HttpAsrRecognizer.Failure.SERVICE);
                return outcome(false);
            }
            try {
                connection.send(WebSocketFrames.OPCODE_BINARY, frame);
            } catch (IOException error) {
                await(WRITE_FAILURE_GRACE_MILLIS);
                finish(cancelled.get() ? HttpAsrRecognizer.Failure.CANCELLED : HttpAsrRecognizer.Failure.NETWORK);
                return outcome(capped);
            }
            if (last) break;
        }
        if (!await(finalTimeoutMillis)) finish(HttpAsrRecognizer.Failure.TIMEOUT);
        return outcome(capped);
    }

    /**
     * 腾讯云模式：一边把麦克风读进有界队列，一边等 {@code code=0} 的业务握手。
     * 握手成功后才按 1 倍速上传，最后发文本 end。
     *
     * <p>采集和发送分开，是因为发送节拍会睡到下一帧的应发时刻，这段时间必须继续把
     * AudioRecord 排空，否则音频积在系统缓冲里，松手时尾音会被丢掉。队列只比握手期限
     * 多一秒：慢握手先超时，发送落后超过这一秒则整段失败，都不把半截音频提交上去。
     * 一帧 PCM 都没有（快按快松）时按空结果收尾，不发空 end。
     */
    private Outcome sendTextProtocol() {
        TencentPcmBuffer buffer = new TencentPcmBuffer(
            TencentPcmBuffer.pendingLimit(handshakeTimeoutMillis, chunkBytes));
        AtomicBoolean captureStop = new AtomicBoolean();
        Thread capture = new Thread(() -> captureTencent(buffer, captureStop), "msime-tencent-capture");
        capture.setDaemon(true);
        capture.start();
        try {
            return uploadTencent(buffer);
        } finally {
            captureStop.set(true);
            microphone.stop();
            buffer.close(false);
            try {
                capture.join(2_000);
            } catch (InterruptedException error) {
                Thread.currentThread().interrupt();
            }
        }
    }

    /** 持续读麦克风，直到松手、到录音上限、队列满或会话结束。发送线程不碰麦克风。 */
    private void captureTencent(TencentPcmBuffer buffer, AtomicBoolean captureStop) {
        byte[] chunk = new byte[chunkBytes];
        try {
            while (!captureStop.get() && !cancelled.get() && done.getCount() > 0) {
                if (stopped.get() || buffer.recorded() >= limitBytes) {
                    buffer.close(buffer.recorded() >= limitBytes && !stopped.get());
                    return;
                }
                int room = buffer.room();
                if (room <= 0) {
                    if (!buffer.isClosed()) buffer.markOverflow();
                    return;
                }
                long remaining = limitBytes - buffer.recorded();
                if (remaining <= 0) {
                    buffer.close(true);
                    return;
                }
                int requested = (int) Math.min(chunk.length, Math.min(room, remaining));
                int read = microphone.read(chunk, requested);
                if (read < 0) {
                    buffer.fail(HttpAsrRecognizer.Failure.UNAVAILABLE);
                    return;
                }
                if (read > 0 && !buffer.offer(chunk, read) && !buffer.isClosed()) {
                    buffer.markOverflow();
                    return;
                }
            }
        } catch (RuntimeException | Error error) {
            crash = error;
            buffer.fail(HttpAsrRecognizer.Failure.SERVICE);
        } finally {
            buffer.close(false);
        }
    }

    private Outcome uploadTencent(TencentPcmBuffer buffer) {
        long deadline = handshakeTimeoutMillis <= 0
            ? Long.MAX_VALUE
            : System.nanoTime() + TimeUnit.MILLISECONDS.toNanos(handshakeTimeoutMillis);
        boolean sentAudio = false;
        try {
            while (true) {
                if (cancelled.get()) {
                    finish(HttpAsrRecognizer.Failure.CANCELLED);
                    return outcome(false);
                }
                if (done.getCount() == 0) return outcome(buffer.capped());
                HttpAsrRecognizer.Failure captureFailure = buffer.failure();
                if (captureFailure != null) {
                    finish(captureFailure);
                    return outcome(false);
                }
                if (buffer.overflowed()) {
                    finish(HttpAsrRecognizer.Failure.PACKET);
                    return outcome(false);
                }
                // 快按快松：队列里没有 PCM 时马上按空结果结束，不等握手期限，也不发空 end。
                if (stopped.get() && buffer.isClosed() && buffer.recorded() == 0) {
                    finish(HttpAsrRecognizer.Failure.EMPTY);
                    return outcome(false);
                }
                if (!handshakeReady()) {
                    if (stopped.get() && buffer.isClosed() && buffer.recorded() > 0) {
                        if (!awaitBusinessHandshake(buffer, deadline)) {
                            return handshakeWaitEnded(buffer);
                        }
                        continue;
                    }
                    // 队列里已经有 PCM 时不能去等队列：那会立刻返回，发送线程空转到握手到来。
                    if (!awaitHandshakeSignal(20)) return outcome(false);
                    if (System.nanoTime() >= deadline) {
                        if (done.getCount() == 0) return outcome(false);
                        finish(HttpAsrRecognizer.Failure.TIMEOUT);
                        return outcome(false);
                    }
                    continue;
                }
                byte[] chunk = buffer.pollChunk(chunkBytes);
                if (chunk != null) {
                    if (!sendRawChunk(chunk, chunk.length)) return outcome(buffer.capped());
                    sentAudio = true;
                    continue;
                }
                if (!buffer.isClosed()) {
                    if (!buffer.awaitUntil(chunkBytes, 20)
                            && Thread.currentThread().isInterrupted()) {
                        finish(HttpAsrRecognizer.Failure.CANCELLED);
                        return outcome(false);
                    }
                    continue;
                }
                byte[] tail = buffer.pollTail();
                if (!sentAudio && (tail == null || tail.length == 0)) {
                    finish(cancelled.get() ? HttpAsrRecognizer.Failure.CANCELLED
                        : HttpAsrRecognizer.Failure.EMPTY);
                    return outcome(false);
                }
                if (tail != null && tail.length > 0) {
                    if (!sendRawChunk(tail, tail.length)) return outcome(buffer.capped());
                }
                if (done.getCount() == 0 || cancelled.get()) return outcome(buffer.capped());
                byte[] end = codec.endFrame();
                if (end == null) {
                    finish(HttpAsrRecognizer.Failure.SERVICE);
                    return outcome(buffer.capped());
                }
                // 写入过程中服务端的 final 可能先到；读线程会等这里给出写入结果，失败时绝不交成功。
                markEndSending();
                connection.send(WebSocketFrames.OPCODE_TEXT, end);
                markEndSent();
                break;
            }
        } catch (IOException error) {
            markEndFailed();
            // 读线程已经记下原因时不再多等一秒；还没有时留出窗口，让它的分类盖过笼统的网络失败。
            if (done.getCount() > 0) {
                await(WRITE_FAILURE_GRACE_MILLIS);
                finish(cancelled.get() ? HttpAsrRecognizer.Failure.CANCELLED
                    : HttpAsrRecognizer.Failure.NETWORK);
            }
            return outcome(buffer.capped());
        }
        if (!await(finalTimeoutMillis)) finish(HttpAsrRecognizer.Failure.TIMEOUT);
        return outcome(buffer.capped());
    }

    /**
     * 松手时队列里已经有 PCM：忽略 {@code stopped}，一直等到业务握手或期限。
     * 成功握手才会放行上传；失败、取消和超时都不发音频。
     */
    private boolean awaitBusinessHandshake(TencentPcmBuffer buffer, long deadline) {
        while (!handshakeReady()) {
            if (done.getCount() == 0 || cancelled.get()) return false;
            if (buffer.failure() != null || buffer.overflowed()) return false;
            if (System.nanoTime() >= deadline) return false;
            if (!awaitHandshakeSignal(20)) return false;
        }
        return true;
    }

    /** 等业务握手闩，最多 {@code millis}。失败、取消和结束也会放行这把闩。被中断时按取消结束。 */
    private boolean awaitHandshakeSignal(long millis) {
        try {
            handshake.await(millis, TimeUnit.MILLISECONDS);
            return true;
        } catch (InterruptedException error) {
            Thread.currentThread().interrupt();
            finish(HttpAsrRecognizer.Failure.CANCELLED);
            return false;
        }
    }

    /** 带音频等待握手没有成功：沿用读线程已经记下的原因，否则按超时结束，不上传。 */
    private Outcome handshakeWaitEnded(TencentPcmBuffer buffer) {
        if (done.getCount() == 0) return outcome(false);
        if (cancelled.get()) {
            finish(HttpAsrRecognizer.Failure.CANCELLED);
            return outcome(false);
        }
        HttpAsrRecognizer.Failure captureFailure = buffer.failure();
        if (captureFailure != null) {
            finish(captureFailure);
            return outcome(false);
        }
        if (buffer.overflowed()) {
            finish(HttpAsrRecognizer.Failure.PACKET);
            return outcome(false);
        }
        finish(HttpAsrRecognizer.Failure.TIMEOUT);
        return outcome(false);
    }

    /** 只有业务握手本身倒数、会话还没结束，才算可以发音频。失败路径也会放行握手闩，不能当成成功。 */
    private boolean handshakeReady() {
        if (handshakeTimeoutMillis <= 0) return done.getCount() > 0;
        return handshake.getCount() == 0 && done.getCount() > 0;
    }

    /**
     * 按 1 倍速发送一块裸 PCM。下一块的应发时刻锚在上一块的应发时刻，发送耗时和轮询延迟只
     * 平移一次、不逐包累积；落后超过一包时从完成时刻重排，不把多包连在一起突发。
     * 会话已经结束或被取消时返回 false，调用方直接交出现有结局，不再额外等一秒。
     */
    private boolean sendRawChunk(byte[] chunk, int length) throws IOException {
        long now = System.nanoTime();
        if (!pacer.started()) pacer.reset(now);
        if (!awaitUntil(pacer.nextSendNanos())) return false;
        connection.send(WebSocketFrames.OPCODE_BINARY, Arrays.copyOf(chunk, length));
        long duration = (long) length * 1_000_000_000L / BYTES_PER_SECOND;
        pacer.sent(System.nanoTime(), duration);
        return true;
    }

    /** 睡到截止时刻；会话结束或取消时立即返回 false，不把阻塞中的停止拖到下一块。 */
    private boolean awaitUntil(long deadlineNanos) {
        while (true) {
            if (cancelled.get() || done.getCount() == 0) return false;
            long remaining = deadlineNanos - System.nanoTime();
            if (remaining <= 0) return true;
            try {
                if (done.await(remaining, TimeUnit.NANOSECONDS)) return false;
            } catch (InterruptedException error) {
                Thread.currentThread().interrupt();
                finish(HttpAsrRecognizer.Failure.CANCELLED);
                return false;
            }
        }
    }

    /** 读线程：一直读到最终结果、关闭帧、连接断开或会话被取消。 */
    private void receive() {
        byte[] inbound = new byte[MAX_INBOUND_FRAME_BYTES];
        int pending = 0;
        ByteArrayOutputStream fragmented = null;
        // 分片消息起始帧的类型；续帧必须沿用它，不能把二进制和文本拼在一起解码。
        boolean fragmentedText = false;
        try {
            while (true) {
                // 一帧占满了缓冲还解不出来，说明它超出了上限。不能把 0 字节的读交给 read()：那不是可移植的「再等等」，会被当成连接结束。
                if (pending == inbound.length) {
                    fail(HttpAsrRecognizer.Failure.SERVICE);
                    return;
                }
                int got = in.read(inbound, pending, inbound.length - pending);
                if (got < 0) {
                    // 没有关闭帧，连接直接断了。
                    fail(cancelled.get() ? HttpAsrRecognizer.Failure.CANCELLED : HttpAsrRecognizer.Failure.NETWORK);
                    return;
                }
                pending += got;
                WebSocketFrames.Frame decoded;
                while ((decoded = WebSocketFrames.decode(inbound, pending)) != null) {
                    System.arraycopy(inbound, decoded.consumed(), inbound, 0, pending - decoded.consumed());
                    pending -= decoded.consumed();
                    int opcode = decoded.opcode();
                    // 服务端在给出最终结果之前主动关闭：按关闭帧的状态码区分服务结束会话（多半是时长或空闲限制）、服务端故障和超出限制。
                    if (opcode == WebSocketFrames.OPCODE_CLOSE) {
                        fail(VoiceFailurePolicy.closed(WebSocketFrames.closeStatus(decoded.payload())));
                        return;
                    }
                    if (opcode == WebSocketFrames.OPCODE_PING) {
                        connection.send(WebSocketFrames.OPCODE_PONG, decoded.payload());
                        continue;
                    }
                    boolean textFrame = opcode == WebSocketFrames.OPCODE_TEXT;
                    boolean binaryFrame = opcode == WebSocketFrames.OPCODE_BINARY;
                    if (!textFrame && !binaryFrame && opcode != WebSocketFrames.OPCODE_CONTINUATION) {
                        continue;
                    }
                    // 腾讯云只回文本帧，收到二进制按协议错误结束；豆包保持原来的行为，忽略文本帧。
                    if (textProtocol && binaryFrame) {
                        fail(HttpAsrRecognizer.Failure.SERVICE);
                        return;
                    }
                    if (!textProtocol && textFrame) continue;
                    byte[] payload;
                    boolean payloadText;
                    if (textFrame || binaryFrame) {
                        // 上一条分片消息还没收完时不能开始新的数据消息。
                        if (fragmented != null) {
                            fail(HttpAsrRecognizer.Failure.SERVICE);
                            return;
                        }
                        int messageLimit = messageLimit();
                        if (decoded.payload().length > messageLimit) {
                            fail(HttpAsrRecognizer.Failure.SERVICE);
                            return;
                        }
                        if (decoded.fin()) {
                            payload = decoded.payload();
                            payloadText = textFrame;
                        } else {
                            fragmented = new ByteArrayOutputStream(decoded.payload().length);
                            fragmentedText = textFrame;
                            if (!append(fragmented, decoded.payload(), messageLimit)) {
                                fail(HttpAsrRecognizer.Failure.SERVICE);
                                return;
                            }
                            continue;
                        }
                    } else {
                        // 续帧只能跟在没收完的同类数据帧后面。
                        if (fragmented == null
                                || !append(fragmented, decoded.payload(), messageLimit())) {
                            fail(HttpAsrRecognizer.Failure.SERVICE);
                            return;
                        }
                        if (!decoded.fin()) continue;
                        payload = fragmented.toByteArray();
                        payloadText = fragmentedText;
                        fragmented = null;
                        fragmentedText = false;
                    }
                    Update update = payloadText ? decodeText(payload) : codec.decode(payload);
                    // 读不懂的回包：服务端不会再给结果。
                    if (update == null) {
                        fail(HttpAsrRecognizer.Failure.SERVICE);
                        return;
                    }
                    // 错误帧：原因按错误码归类，服务过载或超时不再提示用户去检查配置。
                    if (update.failure() != null) {
                        fail(update.failure());
                        return;
                    }
                    // 腾讯云必须先看到 code=0 的业务握手；握手中的普通文字不当作结果。
                    if (textProtocol && handshake.getCount() > 0) {
                        if (!update.handshake()) {
                            fail(HttpAsrRecognizer.Failure.SERVICE);
                            return;
                        }
                        handshake.countDown();
                    }
                    // 腾讯云先判断 final 是否合规，再交给监听者：提前 final 不能触发最终回调，
                    // 也不能因为 end 的 socket 写失败而把服务端已经发来的 final 当成成功。
                    if (textProtocol && update.last() && !endAllowsFinal()) return;
                    if (update.text() != null && !update.text().isEmpty()) {
                        synchronized (lock) {
                            transcript = update.text();
                        }
                        if (listener != null) listener.onUpdate(update.text(), update.last());
                    }
                    if (update.last()) {
                        finish(null);
                        return;
                    }
                }
            }
        } catch (IOException error) {
            fail(cancelled.get() ? HttpAsrRecognizer.Failure.CANCELLED : HttpAsrRecognizer.Failure.NETWORK);
        } catch (RuntimeException | LinkageError error) {
            // 记下来交给 run() 在调用线程上重新抛出，并立即结束会话，不让采集线程等到用户停下再等满最终结果的时限。
            crash = error;
            fail(HttpAsrRecognizer.Failure.SERVICE);
        }
    }

    private void markEndSending() {
        synchronized (endLock) {
            endState = END_SENDING;
        }
    }

    private void markEndSent() {
        synchronized (endLock) {
            endState = END_SENT;
            endLock.notifyAll();
        }
    }

    private void markEndFailed() {
        synchronized (endLock) {
            endState = END_FAILED;
            endLock.notifyAll();
        }
    }

    /**
     * 收到 final 时确认结束帧确实已经成功写出。写入还在进行时短暂等它给出结果；
     * 未发、写失败和等待超时都按失败结束，确保 socket 写失败不会交出一个「成功」。
     */
    private boolean endAllowsFinal() {
        long deadline = System.nanoTime() + TimeUnit.SECONDS.toNanos(1);
        int state;
        boolean cancelledWhileWaiting = false;
        synchronized (endLock) {
            while (endState == END_SENDING && System.nanoTime() < deadline) {
                if (cancelled.get()) {
                    cancelledWhileWaiting = true;
                    break;
                }
                try {
                    endLock.wait(25);
                } catch (InterruptedException error) {
                    Thread.currentThread().interrupt();
                    cancelledWhileWaiting = true;
                    break;
                }
            }
            state = endState;
        }
        if (cancelledWhileWaiting || state == END_FAILED) {
            fail(cancelledWhileWaiting ? HttpAsrRecognizer.Failure.CANCELLED
                : HttpAsrRecognizer.Failure.NETWORK);
            return false;
        }
        if (state == END_SENT) return true;
        // 还没主动发过 end 的 final，或 end 写入卡住超时：都不是合规的结束。
        fail(state == END_SENDING ? HttpAsrRecognizer.Failure.NETWORK
            : HttpAsrRecognizer.Failure.ENDED);
        return false;
    }

    /** 腾讯云文本帧按严格 UTF-8 解码；分片已经在缓冲区里拼完整，半个字符不应出现。 */
    private Update decodeText(byte[] payload) {
        try {
            return codec.decodeText(TextPolicy.utf8Strict(payload));
        } catch (CharacterCodingException error) {
            return null;
        }
    }

    /** 腾讯云文本消息与共享解码器一样限原始 1 MiB；豆包保持原来的 8 MiB 分片重组上限。 */
    private int messageLimit() {
        return textProtocol ? TencentAsrCodec.MAX_MESSAGE_BYTES : MAX_DOUBAO_MESSAGE_BYTES;
    }

    /** 先按上限检查再写入，避免超限消息让缓冲区继续扩容。 */
    private static boolean append(ByteArrayOutputStream message, byte[] payload, int limit) {
        if (payload.length > limit - message.size()) return false;
        message.write(payload, 0, payload.length);
        return true;
    }

    /** 记下结局并放行等待的采集线程；只有第一次生效。 */
    private void finish(HttpAsrRecognizer.Failure reason) {
        synchronized (lock) {
            if (done.getCount() == 0) return;
            failure = reason;
            // 先放行采集线程，再放行业务握手：读线程失败时发送线程不会抢在结局生效前再发一块。
            done.countDown();
            handshake.countDown();
        }
    }

    /** 读线程失败：记下原因，再关掉连接，让可能阻塞在写上的采集线程也立即返回。 */
    private void fail(HttpAsrRecognizer.Failure reason) {
        finish(reason);
        connection.abort();
    }

    /** 等结局最多 {@code millis}；被中断（宿主在拆除）时按取消处理。 */
    private boolean await(long millis) {
        try {
            return done.await(millis, TimeUnit.MILLISECONDS);
        } catch (InterruptedException error) {
            Thread.currentThread().interrupt();
            finish(HttpAsrRecognizer.Failure.CANCELLED);
            return true;
        }
    }

    private Outcome outcome(boolean capped) {
        if (cancelled.get()) return new Outcome(null, HttpAsrRecognizer.Failure.CANCELLED, false);
        synchronized (lock) {
            HttpAsrRecognizer.Failure reason = failure;
            // 腾讯云没有 partial 作为最终结果的语义：网络错误、取消或关闭时交回已经识别到的半句
            // 会让上层把它上屏，所以失败时一律清空文字，只有主动 end 后的合规 final 才有文字。
            String text = textProtocol && reason != null ? null : transcript;
            if (reason == null && (text == null || text.isEmpty())) {
                reason = HttpAsrRecognizer.Failure.EMPTY;
            }
            return new Outcome(text, reason, capped);
        }
    }
}
