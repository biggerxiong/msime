package app.msime.android;

/**
 * 腾讯云裸 PCM 的发送档期：锚在上一包的应发时刻，而不是发送完成时刻。
 *
 * <p>发送耗时和轮询延迟只平移一次、不会逐包累积，平均发送速率正好 1 倍速，采集端（恒为
 * 实时）就不会把有界队列或 AudioRecord 缓冲越填越满。完成时刻落后超过一包（网络卡顿）时
 * 从当前时刻重排，不把多包连在一起突发。语义与鸿蒙 {@code TencentAsrPacer} 一致。
 */
final class TencentAsrPacer {
    private boolean started;
    private long nextSendNanos;

    void reset(long nowNanos) {
        started = true;
        nextSendNanos = nowNanos;
    }

    /** 是否已经排过第一包；不要用纳秒时钟的 0 当未初始化哨兵。 */
    boolean started() {
        return started;
    }

    long nextSendNanos() {
        return nextSendNanos;
    }

    /** 一包发送完成后调用；返回下一包的应发时刻。 */
    long sent(long completedNanos, long durationNanos) {
        long scheduled = nextSendNanos + durationNanos;
        nextSendNanos = scheduled >= completedNanos - durationNanos
            ? scheduled : completedNanos + durationNanos;
        return nextSendNanos;
    }
}
