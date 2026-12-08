package app.msime.android;

import java.util.Arrays;

/**
 * 腾讯云握手期间的本机 PCM 队列。采集线程只负责往里放，发送线程只在业务握手成功后按块取走。
 *
 * <p>容量是握手期限再加一秒：慢握手先撞期限，而不是把开头丢掉，也不是先把队列撑满。
 * 队列满说明发送已经落后超过这一秒余量，会话按音频包失败结束，不再继续灌。
 * 奇数尾字节留在队列里，由 {@link #pollTail()} 丢掉最后半个样点。
 */
final class TencentPcmBuffer {
    private static final long BYTES_PER_SECOND = (long) WavAudio.SAMPLE_RATE * 2;
    private final Object lock = new Object();
    private final int maxPending;
    private byte[] pending;
    private int size;
    private long recorded;
    private boolean closed;
    private boolean overflow;
    private boolean capped;
    private HttpAsrRecognizer.Failure failure;

    TencentPcmBuffer(int maxPending) {
        this.maxPending = maxPending;
        this.pending = new byte[Math.min(Math.max(maxPending, 1), 8192)];
    }

    /** 握手期限加一秒对应的字节数；至少能放下一块，避免期限被改得很短时第一块就溢出。 */
    static int pendingLimit(long handshakeTimeoutMillis, int chunkBytes) {
        long margin = Math.max(0L, handshakeTimeoutMillis);
        long bytes = BYTES_PER_SECOND * (margin + 1_000L) / 1_000L;
        if (bytes > Integer.MAX_VALUE) bytes = Integer.MAX_VALUE;
        if (bytes < chunkBytes) bytes = chunkBytes;
        return (int) bytes;
    }

    /** 还可以再放多少字节；已关闭或已溢出时返回 0，调用方不要再读麦克风。 */
    int room() {
        synchronized (lock) {
            if (closed || overflow) return 0;
            return maxPending - size;
        }
    }

    /**
     * 追加一段 PCM。已关闭、已溢出，或放下后会超过上限时原样拒绝，不写入半段。
     * 返回 false 且尚未关闭时，调用方应 {@link #markOverflow()}。
     */
    boolean offer(byte[] data, int length) {
        if (length <= 0) return true;
        synchronized (lock) {
            if (closed || overflow) return false;
            if ((long) size + length > maxPending) return false;
            ensure(size + length);
            System.arraycopy(data, 0, pending, size, length);
            size += length;
            recorded += length;
            lock.notifyAll();
            return true;
        }
    }

    /** 取走一整块；不够一块时返回 null，剩余字节留给下一次或尾包。 */
    byte[] pollChunk(int chunkBytes) {
        synchronized (lock) {
            if (chunkBytes <= 0 || size < chunkBytes) return null;
            byte[] chunk = Arrays.copyOf(pending, chunkBytes);
            int rest = size - chunkBytes;
            System.arraycopy(pending, chunkBytes, pending, 0, rest);
            size = rest;
            return chunk;
        }
    }

    /** 取走剩余的偶数字节并清空；半个样点直接丢掉。没有整样点时返回 null。 */
    byte[] pollTail() {
        synchronized (lock) {
            int even = size - (size % 2);
            if (even <= 0) {
                size = 0;
                return null;
            }
            byte[] tail = Arrays.copyOf(pending, even);
            size = 0;
            return tail;
        }
    }

    long recorded() {
        synchronized (lock) {
            return recorded;
        }
    }

    boolean isClosed() {
        synchronized (lock) {
            return closed;
        }
    }

    boolean overflowed() {
        synchronized (lock) {
            return overflow;
        }
    }

    boolean capped() {
        synchronized (lock) {
            return capped;
        }
    }

    HttpAsrRecognizer.Failure failure() {
        synchronized (lock) {
            return failure;
        }
    }

    /** 队列已满：结束采集，发送线程按音频包失败收尾，不再上传已缓冲的内容。 */
    void markOverflow() {
        synchronized (lock) {
            overflow = true;
            closed = true;
            lock.notifyAll();
        }
    }

    /** 采集失败。只记第一次，并唤醒正在等数据的发送线程。 */
    void fail(HttpAsrRecognizer.Failure reason) {
        synchronized (lock) {
            if (failure == null) failure = reason;
            closed = true;
            lock.notifyAll();
        }
    }

    /** 不再有新的 PCM。已经关闭时只补充「到了录音上限」这个标记。 */
    void close(boolean reachedLimit) {
        synchronized (lock) {
            if (reachedLimit) capped = true;
            closed = true;
            lock.notifyAll();
        }
    }

    /**
     * 等到凑满 {@code minSize} 字节、关闭、溢出或采集失败，最多 {@code millis}。
     * 不够一块时不能因为队列里已经有零头就返回，否则发送线程会空转。
     * 被中断时返回 false，中断标记留给调用方。
     */
    boolean awaitUntil(int minSize, long millis) {
        synchronized (lock) {
            if (closed || size >= minSize || overflow || failure != null) return true;
            try {
                lock.wait(millis);
            } catch (InterruptedException error) {
                Thread.currentThread().interrupt();
                return false;
            }
            return closed || size >= minSize || overflow || failure != null;
        }
    }

    private void ensure(int needed) {
        if (needed <= pending.length) return;
        int grown = pending.length;
        while (grown < needed) grown = Math.min(maxPending, grown * 2);
        pending = Arrays.copyOf(pending, grown);
    }
}
