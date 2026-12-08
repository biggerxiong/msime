#pragma once

#include <condition_variable>
#include <cstddef>
#include <cstdint>
#include <deque>
#include <functional>
#include <mutex>
#include <string>
#include <thread>
#include <vector>
#include <atomic>

// 录音期间把 16 kHz 单声道 PCM 持续送给豆包或腾讯云流式识别。
// 豆包路径保持不变：Finish() 发带负序号的结束帧并返回最终转写。
// 腾讯路径只接本次会话现取的签名地址，先确认业务握手再发音频，发文字 end 帧后只认 final=1。
class DoubaoAsrClient
{
  public:
    using TranscriptCallback = std::function<void(const std::string &)>;

    DoubaoAsrClient(std::string endpoint, std::string auth_mode, std::string app_key, std::string access_key, std::string resource_id,
                    bool enable_itn, bool enable_punc, bool enable_ddc, std::string boosting_table_id,
                    TranscriptCallback transcript_callback = {});
    // 腾讯云混元流式识别：只接本次会话现取的签名地址和回调，不接收 AppID、SecretID 或地址设置。
    DoubaoAsrClient(std::string signed_url, TranscriptCallback transcript_callback);
    ~DoubaoAsrClient();

    DoubaoAsrClient(const DoubaoAsrClient &) = delete;
    DoubaoAsrClient &operator=(const DoubaoAsrClient &) = delete;

    bool Start();
    void PushFloatSamples(const float *samples, std::size_t count);
    std::string Finish();
    std::string LastError() const;
    void Cancel();

  private:
    void Run();
    void RunTencent();

    bool tencent_ = false;
    std::string endpoint_;
    std::string auth_mode_;
    std::string app_key_;
    std::string access_key_;
    std::string resource_id_;
    bool enable_itn_ = true;
    bool enable_punc_ = true;
    bool enable_ddc_ = false;
    std::string boosting_table_id_;
    TranscriptCallback transcript_callback_;
    std::mutex mutex_;
    std::condition_variable cv_;
    std::deque<std::vector<std::uint8_t>> audio_queue_;
    std::size_t queued_bytes_ = 0;
    // 已由工作线程取走、还没发完的 PCM 也计入同一个上限；否则队列被取空后又能再攒 10 秒。
    std::size_t pending_bytes_ = 0;
    bool finishing_ = false;
    bool canceled_ = false;
    bool started_ = false;
    std::thread worker_;
    mutable std::mutex lifecycle_mutex_;
    mutable std::mutex result_mutex_;
    std::string result_;
    std::string error_;
    // 腾讯会话的握手、结束与读线程状态。与 result_mutex_ 分开，join 时不会持有读线程也要的锁。
    std::mutex tencent_mutex_;
    std::condition_variable tencent_cv_;
    bool tencent_handshake_ = false;
    bool tencent_failed_ = false;
    bool tencent_end_sent_ = false;
    // end 正在写、写成功前到达的 final 先扣在这里，等写成功后再交出；写失败时一并丢弃。
    bool tencent_end_sending_ = false;
    bool tencent_final_pending_ = false;
    std::string tencent_pending_text_;
    bool tencent_final_ = false;
    bool tencent_receiver_done_ = false;
    std::atomic<bool> tencent_abort_{false};
};
