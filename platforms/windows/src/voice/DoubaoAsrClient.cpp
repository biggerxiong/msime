#include "DoubaoAsrClient.h"
#include "DoubaoTranscript.h"
#include "VoiceSendPacing.h"
#include "../../../../shared/voice/DoubaoAuth.h"
#include "../../../../shared/voice/TencentAsrProtocol.h"
#include "msime_client.h"
#include "../../../common/HostApiString.h"

#include <nlohmann/json.hpp>
#include <windows.h>
#if defined(MSIME_WINDOWS7_CLIENT) && MSIME_WINDOWS7_CLIENT
#include "../../compat/Windows7WebSocket.h"
#else
#include <winhttp.h>
#endif

#include <algorithm>
#include <array>
#include <chrono>
#include <exception>
#include <memory>
#include <string_view>
#include <utility>

namespace
{
constexpr std::size_t kPcmChunkBytes = 6400; // 200 ms, 16 kHz, signed 16-bit mono.
constexpr std::size_t kMaximumQueuedBytes = 16000 * 2 * 10; // 10 seconds of PCM.
// Match the shared Doubao frame decoder's limits. A remote WebSocket may send
// arbitrarily many fragments or a tiny gzip stream that expands far beyond a
// transcript; neither may exhaust the Server process.
constexpr std::size_t kMaximumResponseBytes = 1024 * 1024;

#if !defined(MSIME_WINDOWS7_CLIENT) || !MSIME_WINDOWS7_CLIENT
struct WinHttpHandle
{
    HINTERNET value = nullptr;
    ~WinHttpHandle()
    {
        if (value)
            WinHttpCloseHandle(value);
    }
    WinHttpHandle() = default;
    explicit WinHttpHandle(HINTERNET handle) : value(handle)
    {
    }
    WinHttpHandle(const WinHttpHandle &) = delete;
    WinHttpHandle &operator=(const WinHttpHandle &) = delete;
};

std::wstring Utf8ToWide(const std::string &value)
{
    if (value.empty())
        return {};
    const int size = MultiByteToWideChar(CP_UTF8, 0, value.data(), static_cast<int>(value.size()), nullptr, 0);
    std::wstring result(static_cast<std::size_t>(size), L'\0');
    MultiByteToWideChar(CP_UTF8, 0, value.data(), static_cast<int>(value.size()), result.data(), size);
    return result;
}

#endif

// 豆包 v1 帧由共享宿主库（crates/client-providers/src/voice/doubao_frame.rs）构造和解码，其他所有宿主用的也是这个编解码器。每个构造函数调用两次：第一次不给缓冲区，用来得知帧的大小，第二次再写入。
template <typename Build> std::vector<std::uint8_t> BuildFrame(Build build)
{
    std::size_t length = 0;
    if (build(nullptr, 0, &length) || length == 0)
        return {};
    std::vector<std::uint8_t> frame(length);
    if (!build(frame.data(), frame.size(), &length) || length != frame.size())
        return {};
    return frame;
}

std::vector<std::uint8_t> StartFrame(bool enable_itn, bool enable_punc, bool enable_ddc, const std::string &boosting_table_id)
{
    return BuildFrame([&](std::uint8_t *output, std::size_t capacity, std::size_t *length) {
        return msime_client_doubao_start_frame(enable_itn, enable_punc, enable_ddc,
                                               reinterpret_cast<const std::uint8_t *>(boosting_table_id.data()),
                                               boosting_table_id.size(), output, capacity, length);
    });
}

// The final frame negates the sequence and sets the last-packet flag.
std::vector<std::uint8_t> AudioFrame(std::int32_t sequence, const std::uint8_t *pcm, std::size_t size, bool final_chunk)
{
    return BuildFrame([&](std::uint8_t *output, std::size_t capacity, std::size_t *length) {
        return msime_client_doubao_audio_frame(sequence, pcm, size, final_chunk, output, capacity, length);
    });
}

#if !defined(MSIME_WINDOWS7_CLIENT) || !MSIME_WINDOWS7_CLIENT
bool SendPacket(HINTERNET websocket, const std::uint8_t *data, std::size_t size, bool text)
{
    return size != 0 && WinHttpWebSocketSend(
                             websocket,
                             text ? WINHTTP_WEB_SOCKET_UTF8_MESSAGE_BUFFER_TYPE
                                  : WINHTTP_WEB_SOCKET_BINARY_MESSAGE_BUFFER_TYPE,
                             const_cast<std::uint8_t *>(data), static_cast<DWORD>(size)) == NO_ERROR;
}

bool SendBinary(HINTERNET websocket, const std::vector<std::uint8_t> &packet)
{
    return SendPacket(websocket, packet.data(), packet.size(), false);
}

bool SendText(HINTERNET websocket, std::string_view text)
{
    return SendPacket(websocket, reinterpret_cast<const std::uint8_t *>(text.data()), text.size(), true);
}

#endif

struct ParsedResponse
{
    bool last = false;
    int code = 0;
    std::string text;
};

// A message the decoder refuses (another message type, a truncated or oversized frame, a payload that is not gzip JSON) carries no transcript and does not end the exchange.
ParsedResponse ParseResponse(const std::vector<std::uint8_t> &message)
{
    ParsedResponse response;
    if (message.empty())
        return response;
    const auto decoded = msime::host_api::own_string(
        msime_client_doubao_decode_frame(message.data(), message.size()));
    if (!decoded)
        return response;
    try
    {
        const auto reply = nlohmann::json::parse(decoded.get());
        if (!reply.value("ok", false))
            return response;
        const auto &value = reply.at("value");
        if (value.contains("error_code"))
        {
            response.code = value.at("error_code").get<int>();
            return response;
        }
        response.last = value.at("last").get<bool>();
        response.text = msime::windows::doubao_transcript(nlohmann::json::parse(value.at("payload").get<std::string>()));
    }
    catch (...)
    {
    }
    return response;
}

#if !defined(MSIME_WINDOWS7_CLIENT) || !MSIME_WINDOWS7_CLIENT
bool ReceiveMessage(HINTERNET websocket, std::vector<std::uint8_t> &message, bool text = false,
                    bool *idle = nullptr)
{
    if (idle)
        *idle = false;
    message.clear();
    std::array<std::uint8_t, 8192> buffer{};
    message.reserve(buffer.size());
    for (;;)
    {
        DWORD bytes_read = 0;
        WINHTTP_WEB_SOCKET_BUFFER_TYPE type = WINHTTP_WEB_SOCKET_BINARY_FRAGMENT_BUFFER_TYPE;
        const DWORD error =
            WinHttpWebSocketReceive(websocket, buffer.data(), static_cast<DWORD>(buffer.size()), &bytes_read, &type);
        if (error != NO_ERROR)
        {
            // 接收超时只说明这段时间没有新帧：腾讯云在静音期不下发任何帧，不能当断线。
            if (idle && error == ERROR_WINHTTP_TIMEOUT)
                *idle = true;
            return false;
        }
        if (bytes_read > kMaximumResponseBytes - message.size())
            return false;
        message.insert(message.end(), buffer.begin(), buffer.begin() + static_cast<std::ptrdiff_t>(bytes_read));
        if (type == (text ? WINHTTP_WEB_SOCKET_UTF8_MESSAGE_BUFFER_TYPE
                          : WINHTTP_WEB_SOCKET_BINARY_MESSAGE_BUFFER_TYPE))
            return true;
        if (type == WINHTTP_WEB_SOCKET_CLOSE_BUFFER_TYPE)
            return false;
        if (type != (text ? WINHTTP_WEB_SOCKET_UTF8_FRAGMENT_BUFFER_TYPE
                          : WINHTTP_WEB_SOCKET_BINARY_FRAGMENT_BUFFER_TYPE))
            return false;
    }
}

HINTERNET ConnectWebSocketImpl(const std::string &endpoint, const std::string &headers,
                               DWORD request_flags, WinHttpHandle &session, WinHttpHandle &connection)
{
    std::string crackable_endpoint = endpoint;
    if (crackable_endpoint.rfind("wss://", 0) == 0)
        crackable_endpoint.replace(0, 6, "https://");
    const std::wstring url = Utf8ToWide(crackable_endpoint);
    URL_COMPONENTS components{};
    components.dwStructSize = sizeof(components);
    components.dwHostNameLength = static_cast<DWORD>(-1);
    components.dwUrlPathLength = static_cast<DWORD>(-1);
    components.dwExtraInfoLength = static_cast<DWORD>(-1);
    // 不带 ICU_DECODE/ICU_ENCODE 标志：签名 URL 的查询已经按 RFC 3986 编码，这里原样保留。
    if (!WinHttpCrackUrl(url.c_str(), static_cast<DWORD>(url.size()), 0, &components))
        return nullptr;
    const std::wstring host(components.lpszHostName, components.dwHostNameLength);
    std::wstring path(components.lpszUrlPath, components.dwUrlPathLength);
    if (components.dwExtraInfoLength)
        path.append(components.lpszExtraInfo, components.dwExtraInfoLength);
    session.value = WinHttpOpen(L"MetasequoiaImeServer/1.0", WINHTTP_ACCESS_TYPE_AUTOMATIC_PROXY, WINHTTP_NO_PROXY_NAME,
                                WINHTTP_NO_PROXY_BYPASS, 0);
    if (!session.value)
        return nullptr;
    WinHttpSetTimeouts(session.value, 10000, 10000, 10000, 30000);
    connection.value = WinHttpConnect(session.value, host.c_str(), components.nPort, 0);
    if (!connection.value)
        return nullptr;
    WinHttpHandle request(WinHttpOpenRequest(connection.value, L"GET", path.c_str(), nullptr, WINHTTP_NO_REFERER,
                                             WINHTTP_DEFAULT_ACCEPT_TYPES, request_flags));
    if (!request.value)
        return nullptr;
    // 握手可能带着服务商凭据（豆包鉴权头或腾讯签名查询）。绝不跟随跳转重放它们。
    DWORD redirect_policy = WINHTTP_OPTION_REDIRECT_POLICY_NEVER;
    if (!WinHttpSetOption(request.value, WINHTTP_OPTION_REDIRECT_POLICY,
                          &redirect_policy, sizeof(redirect_policy)))
        return nullptr;
    if (!WinHttpSetOption(request.value, WINHTTP_OPTION_UPGRADE_TO_WEB_SOCKET, nullptr, 0))
        return nullptr;
    if (!headers.empty())
    {
        const std::wstring wide_headers = Utf8ToWide(headers);
        if (!WinHttpAddRequestHeaders(request.value, wide_headers.c_str(), static_cast<DWORD>(-1),
                                      WINHTTP_ADDREQ_FLAG_ADD | WINHTTP_ADDREQ_FLAG_REPLACE))
            return nullptr;
    }
    if (!WinHttpSendRequest(request.value, WINHTTP_NO_ADDITIONAL_HEADERS, 0, WINHTTP_NO_REQUEST_DATA, 0, 0, 0) ||
        !WinHttpReceiveResponse(request.value, nullptr))
        return nullptr;
    return WinHttpWebSocketCompleteUpgrade(request.value, 0);
}

HINTERNET ConnectWebSocket(const std::string &endpoint, const std::string &auth_mode, const std::string &app_key, const std::string &access_key,
                           const std::string &resource_id, WinHttpHandle &session, WinHttpHandle &connection)
{
    const auto auth = msime::voice::doubao_auth_headers(auth_mode, app_key, access_key, resource_id);
    if (!auth)
        return nullptr;
    return ConnectWebSocketImpl(endpoint, *auth, WINHTTP_FLAG_SECURE, session, connection);
}

// 腾讯签名 URL 的百分号编码必须原样交给 WinHTTP：默认请求标志会把已经编码的查询再转义一次。
HINTERNET ConnectTencentWebSocket(const std::string &endpoint, WinHttpHandle &session, WinHttpHandle &connection)
{
    return ConnectWebSocketImpl(endpoint, {}, WINHTTP_FLAG_SECURE | WINHTTP_FLAG_ESCAPE_DISABLE,
                                session, connection);
}
#endif
} // namespace

DoubaoAsrClient::DoubaoAsrClient(std::string endpoint, std::string auth_mode, std::string app_key, std::string access_key,
                                 std::string resource_id, bool enable_itn, bool enable_punc, bool enable_ddc,
                                 std::string boosting_table_id, TranscriptCallback transcript_callback)
    : endpoint_(std::move(endpoint)), auth_mode_(std::move(auth_mode)), app_key_(std::move(app_key)), access_key_(std::move(access_key)),
      resource_id_(std::move(resource_id)), enable_itn_(enable_itn), enable_punc_(enable_punc), enable_ddc_(enable_ddc),
      boosting_table_id_(std::move(boosting_table_id)), transcript_callback_(std::move(transcript_callback))
{
}

DoubaoAsrClient::DoubaoAsrClient(std::string signed_url, TranscriptCallback transcript_callback)
    : tencent_(true), endpoint_(std::move(signed_url)),
      transcript_callback_(std::move(transcript_callback))
{
}

DoubaoAsrClient::~DoubaoAsrClient()
{
    Cancel();
}

bool DoubaoAsrClient::Start()
{
    std::lock_guard<std::mutex> lock(mutex_);
    if (started_ || endpoint_.empty())
        return false;
    // 豆包的鉴权头和资源 ID 仍是它自己的启动条件；腾讯只认本次会话现取的签名 URL。
    if (!tencent_ && (access_key_.empty() || resource_id_.empty()))
        return false;
    started_ = true;
    worker_ = std::thread(&DoubaoAsrClient::Run, this);
    return true;
}

void DoubaoAsrClient::PushFloatSamples(const float *samples, std::size_t count)
{
    if (!samples || !count)
        return;
    std::vector<std::uint8_t> pcm;
    pcm.reserve(count * 2);
    for (std::size_t i = 0; i < count; ++i)
    {
        const float clamped = (std::max)(-1.0f, (std::min)(1.0f, samples[i]));
        const auto value = static_cast<std::int16_t>(clamped * 32767.0f);
        pcm.push_back(static_cast<std::uint8_t>(value));
        pcm.push_back(static_cast<std::uint8_t>(static_cast<std::uint16_t>(value) >> 8));
    }
    {
        std::lock_guard<std::mutex> lock(mutex_);
        if (!started_ || finishing_ || canceled_)
            return;
        if (pcm.size() > kMaximumQueuedBytes ||
            queued_bytes_ > kMaximumQueuedBytes - pcm.size() ||
            pending_bytes_ > kMaximumQueuedBytes - queued_bytes_ - pcm.size())
        {
            canceled_ = true;
            {
                std::lock_guard<std::mutex> result_lock(result_mutex_);
                error_ = tencent_ ? "腾讯云语音识别音频队列已满（错误码 10）。"
                                  : "豆包语音识别音频队列已满。";
            }
            if (tencent_)
                tencent_abort_.store(true);
            cv_.notify_one();
            return;
        }
        queued_bytes_ += pcm.size();
        audio_queue_.push_back(std::move(pcm));
    }
    cv_.notify_one();
}

std::string DoubaoAsrClient::Finish()
{
    {
        std::lock_guard<std::mutex> lock(mutex_);
        finishing_ = true;
    }
    cv_.notify_one();
    std::lock_guard<std::mutex> lifecycle_lock(lifecycle_mutex_);
    if (worker_.joinable())
        worker_.join();
    std::lock_guard<std::mutex> result_lock(result_mutex_);
    return result_;
}

std::string DoubaoAsrClient::LastError() const
{
    std::lock_guard<std::mutex> lock(result_mutex_);
    return error_;
}

void DoubaoAsrClient::Cancel()
{
    {
        std::lock_guard<std::mutex> lock(mutex_);
        canceled_ = true;
    }
    tencent_abort_.store(true);
    cv_.notify_one();
    {
        std::lock_guard<std::mutex> lock(tencent_mutex_);
        tencent_cv_.notify_all();
    }
    std::lock_guard<std::mutex> lifecycle_lock(lifecycle_mutex_);
    if (worker_.joinable())
        worker_.join();
}

void DoubaoAsrClient::Run()
{
    if (tencent_)
    {
        // 工作线程上的异常不能让 std::terminate 带走整个输入法；读线程自身的异常另在
        // RunTencent() 里捕获，这里兜住线程创建或分配失败。
        try
        {
            RunTencent();
        }
        catch (...)
        {
            std::lock_guard<std::mutex> lock(result_mutex_);
            if (error_.empty())
                error_ = "腾讯云语音识别初始化失败（错误码 12）。";
        }
        return;
    }

#if defined(MSIME_WINDOWS7_CLIENT) && MSIME_WINDOWS7_CLIENT
    msime::windows::compat::Windows7WebSocket websocket;
    const auto auth = msime::voice::doubao_auth_headers(auth_mode_, app_key_, access_key_, resource_id_);
    const auto send = [&](const std::vector<std::uint8_t>& packet) { return websocket.send(packet); };
    const auto receive = [&](std::vector<std::uint8_t>& message) { return websocket.receive(message); };
    const auto close = [&] { websocket.close(); };
    const bool connected = auth && websocket.connect(endpoint_, *auth);
#else
    WinHttpHandle session;
    WinHttpHandle connection;
    WinHttpHandle websocket(ConnectWebSocket(endpoint_, auth_mode_, app_key_, access_key_, resource_id_, session, connection));
    const auto send = [&](const std::vector<std::uint8_t>& packet) { return SendBinary(websocket.value, packet); };
    const auto receive = [&](std::vector<std::uint8_t>& message) { return ReceiveMessage(websocket.value, message); };
    const auto close = [&] { WinHttpWebSocketClose(websocket.value, WINHTTP_WEB_SOCKET_SUCCESS_CLOSE_STATUS, nullptr, 0); };
    const bool connected = websocket.value != nullptr;
#endif
    if (!connected)
    {
        std::lock_guard<std::mutex> lock(result_mutex_);
        error_ = "无法连接豆包语音识别。请检查鉴权方式、凭据、资源 ID 和接口地址。";
        return;
    }

    // The full client request is sequence 1; audio sequences start at 2.
    std::int32_t sequence = 2;
    if (!send(StartFrame(enable_itn_, enable_punc_, enable_ddc_, boosting_table_id_)))
    {
        std::lock_guard<std::mutex> lock(result_mutex_);
        error_ = "豆包语音识别握手失败。";
        return;
    }

    // 两种传输均允许独立收发，识别增量在 Finish 前交回；curl 的单句柄调用由适配器串行化。
    std::thread receiver([this, &receive] {
        std::vector<std::uint8_t> message;
        std::string last_notified_text;
        while (receive(message))
        {
            const ParsedResponse response = ParseResponse(message);
            if (!response.text.empty())
            {
                {
                    std::lock_guard<std::mutex> lock(result_mutex_);
                    result_ = response.text;
                }
                if (response.text != last_notified_text)
                {
                    last_notified_text = response.text;
                    if (transcript_callback_)
                    {
                        // The callback crosses back into the Server/TSF
                        // boundary. A provider update must never be allowed
                        // to escape this receiver thread: an allocation or a
                        // host callback failure otherwise invokes
                        // std::terminate and takes down the input method.
                        try
                        {
                            transcript_callback_(response.text);
                        }
                        catch (...)
                        {
                            std::lock_guard<std::mutex> lock(result_mutex_);
                            if (error_.empty())
                                error_ = "豆包语音识别结果处理失败。";
                        }
                    }
                }
            }
            if (response.last || response.code != 0)
            {
                if (response.code != 0)
                {
                    std::lock_guard<std::mutex> lock(result_mutex_);
                    if (error_.empty())
                        error_ = "豆包语音识别失败（code " + std::to_string(response.code) + "）。请检查 Access Token。";
                }
                break;
            }
        }
    });

    auto close_and_join_receiver = [&] {
        close();
        if (receiver.joinable())
            receiver.join();
    };

    std::vector<std::uint8_t> pending;
    for (;;)
    {
        bool finishing = false;
        {
            std::unique_lock<std::mutex> lock(mutex_);
            cv_.wait(lock, [this] { return canceled_ || finishing_ || !audio_queue_.empty(); });
            if (canceled_)
            {
                close_and_join_receiver();
                return;
            }
            while (!audio_queue_.empty())
            {
                auto chunk = std::move(audio_queue_.front());
                audio_queue_.pop_front();
                queued_bytes_ -= chunk.size();
                pending.insert(pending.end(), chunk.begin(), chunk.end());
            }
            finishing = finishing_;
        }
        while (pending.size() >= kPcmChunkBytes && !finishing)
        {
            if (!send(AudioFrame(sequence++, pending.data(), kPcmChunkBytes, false)))
            {
                {
                    std::lock_guard<std::mutex> lock(result_mutex_);
                    error_ = "豆包语音识别音频发送失败。";
                }
                close_and_join_receiver();
                return;
            }
            pending.erase(pending.begin(), pending.begin() + static_cast<std::ptrdiff_t>(kPcmChunkBytes));
        }
        if (!finishing)
            continue;
        // Drain complete chunks, leaving the final chunk for the negative sequence packet.
        while (pending.size() > kPcmChunkBytes)
        {
            if (!send(AudioFrame(sequence++, pending.data(), kPcmChunkBytes, false)))
            {
                {
                    std::lock_guard<std::mutex> lock(result_mutex_);
                    error_ = "豆包语音识别音频发送失败。";
                }
                close_and_join_receiver();
                return;
            }
            pending.erase(pending.begin(), pending.begin() + static_cast<std::ptrdiff_t>(kPcmChunkBytes));
        }
        if (!send(AudioFrame(sequence, pending.data(), pending.size(), true)))
        {
            {
                std::lock_guard<std::mutex> lock(result_mutex_);
                error_ = "豆包语音识别结束帧发送失败。";
            }
            close_and_join_receiver();
            return;
        }
        break;
    }
    if (receiver.joinable())
        receiver.join();
    close();
}

void DoubaoAsrClient::RunTencent()
{
#if defined(MSIME_WINDOWS7_CLIENT) && MSIME_WINDOWS7_CLIENT
    msime::windows::compat::Windows7WebSocket websocket;
    const bool connected = websocket.connect(endpoint_, {});
    const auto send_binary = [&](const std::uint8_t *data, std::size_t size) {
        std::vector<std::uint8_t> packet(data, data + size);
        return websocket.send(packet, false);
    };
    const auto send_text = [&](std::string_view text) {
        std::vector<std::uint8_t> packet(text.begin(), text.end());
        return websocket.send(packet, true);
    };
    const auto receive_text = [&](std::vector<std::uint8_t> &message, bool *idle) {
        return websocket.receive(message, true, idle);
    };
    const auto close = [&] { websocket.close(); };
#else
    WinHttpHandle session;
    WinHttpHandle connection;
    WinHttpHandle websocket(ConnectTencentWebSocket(endpoint_, session, connection));
    const bool connected = websocket.value != nullptr;
    const auto send_binary = [&](const std::uint8_t *data, std::size_t size) {
        return SendPacket(websocket.value, data, size, false);
    };
    const auto send_text = [&](std::string_view text) {
        return SendText(websocket.value, text);
    };
    const auto receive_text = [&](std::vector<std::uint8_t> &message, bool *idle) {
        return ReceiveMessage(websocket.value, message, true, idle);
    };
    const auto close = [&] {
        WinHttpWebSocketClose(websocket.value, WINHTTP_WEB_SOCKET_SUCCESS_CLOSE_STATUS, nullptr, 0);
    };
#endif

    const auto set_error = [this](std::string message) {
        std::lock_guard<std::mutex> lock(result_mutex_);
        if (error_.empty())
            error_ = std::move(message);
    };
    const auto fail = [this, &set_error](std::string message) {
        // 先置中止原子量，让正在排期发送的工作线程尽快停下；错误文字随后写下。
        tencent_abort_.store(true);
        {
            std::lock_guard<std::mutex> lock(tencent_mutex_);
            tencent_failed_ = true;
        }
        set_error(std::move(message));
        // 读线程报错时工作线程可能正等音频或发送档期，两个条件变量都要唤醒。
        cv_.notify_all();
        tencent_cv_.notify_all();
    };

    if (!connected)
    {
        fail("无法连接腾讯云语音识别（错误码 5）。");
        return;
    }

    // 分句只由读线程的这份会话实例持有；签名地址已经由 VoiceInputSession 现取并只交给本对象。
    std::function<void()> close_socket = close;
    auto protocol = std::make_shared<msime::voice::TencentAsrProtocol>();
    std::thread receiver([this, protocol, &receive_text, &fail] {
        try
        {
            std::vector<std::uint8_t> message;
            std::string last_notified_text;
            bool got_final = false;
            bool final_held = false;
            while (!tencent_abort_.load())
            {
                bool idle = false;
                if (!receive_text(message, &idle))
                {
                    // 静音超过接收超时只说明服务端这段时间没有新结果，不是断线；但已经开始发 end 就说明
                    // 不会再有 final，读线程必须退出，否则发送线程等 15 秒后的 join 会一直阻塞。
                    if (idle && !tencent_abort_.load())
                    {
                        bool already_ending = false;
                        {
                            std::lock_guard<std::mutex> lock(tencent_mutex_);
                            already_ending = tencent_end_sent_;
                        }
                        if (!already_ending)
                            continue;
                    }
                    break;
                }

                const auto decoded = protocol->decode(std::string_view(
                    reinterpret_cast<const char *>(message.data()), message.size()));
                if (decoded.failed || decoded.error_code)
                {
                    fail(protocol->error());
                    break;
                }
                bool end_sent = false;
                bool end_sending = false;
                bool handshake_ready = false;
                {
                    std::lock_guard<std::mutex> lock(tencent_mutex_);
                    end_sent = tencent_end_sent_;
                    end_sending = tencent_end_sending_;
                    if (decoded.handshake)
                        tencent_handshake_ = true;
                    handshake_ready = tencent_handshake_;
                }
                if (decoded.handshake)
                    tencent_cv_.notify_all();
                // 业务握手之前只接受 handshake=true 且 code=0 的那一帧；结果帧或错误帧都不能先拼分句。
                if (!decoded.handshake && !handshake_ready)
                {
                    fail("腾讯云语音识别握手失败（错误码 4）。");
                    break;
                }
                if (decoded.last && !end_sent)
                {
                    // end 已经交给 socket、还没确认写完：先扣住 final，等发送端给出成功或失败。
                    // 这一步只动 tencent_mutex_，不碰 result_mutex_，避免和发送端收尾时加锁顺序相反。
                    if (end_sending)
                    {
                        {
                            std::lock_guard<std::mutex> lock(tencent_mutex_);
                            tencent_final_pending_ = true;
                            tencent_pending_text_ = decoded.text;
                        }
                        final_held = true;
                        tencent_cv_.notify_all();
                        break;
                    }
                    fail("腾讯云语音识别提前结束（错误码 3）。");
                    break;
                }
                if (decoded.last)
                {
                    // 正常结束只认发送 end 之后收到的 final=1；中间结果从不写进 result_。
                    {
                        std::lock_guard<std::mutex> lock(result_mutex_);
                        result_ = decoded.text;
                    }
                    {
                        std::lock_guard<std::mutex> lock(tencent_mutex_);
                        tencent_final_ = true;
                    }
                    got_final = true;
                    tencent_cv_.notify_all();
                    break;
                }
                if (decoded.text.empty() || end_sent || !handshake_ready)
                    continue;
                if (decoded.text == last_notified_text)
                    continue;
                last_notified_text = decoded.text;
                if (transcript_callback_)
                {
                    try
                    {
                        transcript_callback_(decoded.text);
                    }
                    catch (...)
                    {
                        fail("腾讯云语音识别结果处理失败（错误码 11）。");
                        break;
                    }
                }
            }
            if (!got_final && !final_held && !tencent_abort_.load())
                fail("腾讯云语音识别连接中断（错误码 9）。");
        }
        catch (...)
        {
            fail("腾讯云语音识别连接中断（错误码 9）。");
        }
        {
            std::lock_guard<std::mutex> lock(tencent_mutex_);
            tencent_receiver_done_ = true;
        }
        tencent_cv_.notify_all();
    });
    // 任何异常展开都要先关闭套接字再等读线程，避免可 join 的 std::thread 在析构时 terminate。
    struct ReceiverGuard
    {
        std::thread &thread;
        const std::function<void()> &close;
        ~ReceiverGuard()
        {
            try
            {
                close();
            }
            catch (...)
            {
            }
            if (thread.joinable())
                thread.join();
        }
    } receiver_guard{receiver, close_socket};

    // 业务握手最多等五秒；错误、超时或提前 final 都不发任何音频。
    {
        std::unique_lock<std::mutex> lock(tencent_mutex_);
        tencent_cv_.wait_for(lock, std::chrono::seconds(5), [this] {
            return tencent_handshake_ || tencent_failed_ || tencent_abort_.load() ||
                   tencent_receiver_done_;
        });
    }
    bool handshake = false;
    bool handshake_failed = false;
    {
        std::lock_guard<std::mutex> lock(tencent_mutex_);
        handshake = tencent_handshake_;
        handshake_failed = tencent_failed_ || tencent_abort_.load();
    }
    if (!handshake)
    {
        // 读线程的错误已经写好；这里只补上“等满五秒仍无握手”的固定提示。取消不写错误。
        if (!handshake_failed && !tencent_abort_.load())
            fail("腾讯云语音识别握手超时（错误码 4）。");
        close();
        if (receiver.joinable())
            receiver.join();
        return;
    }
    if (handshake_failed)
    {
        close();
        if (receiver.joinable())
            receiver.join();
        return;
    }

    const auto wait_slot = [this](std::chrono::steady_clock::time_point when) {
        std::unique_lock<std::mutex> lock(mutex_);
        cv_.wait_until(lock, when, [this] {
            return canceled_ || tencent_abort_.load();
        });
        return !canceled_;
    };

    std::vector<std::uint8_t> pending;
    auto next_send = std::chrono::steady_clock::now();
    constexpr auto kChunkInterval = std::chrono::milliseconds(200);
    bool end_sent = false;
    for (;;)
    {
        bool finishing = false;
        {
            std::unique_lock<std::mutex> lock(mutex_);
            cv_.wait(lock, [this] {
                return canceled_ || tencent_abort_.load() || finishing_ ||
                       !audio_queue_.empty();
            });
            if (canceled_ || tencent_abort_.load())
                break;
            while (!audio_queue_.empty())
            {
                auto chunk = std::move(audio_queue_.front());
                audio_queue_.pop_front();
                queued_bytes_ -= chunk.size();
                pending_bytes_ += chunk.size();
                pending.insert(pending.end(), chunk.begin(), chunk.end());
            }
            finishing = finishing_;
        }
        if (tencent_abort_.load())
            break;
        // 合成 6400 字节（200 ms）一包，并按单调时钟排期。落后时不突发补发，只从当前时刻重新计时。
        while (pending.size() >= kPcmChunkBytes)
        {
            if (!wait_slot(next_send))
                break;
            if (tencent_abort_.load())
                break;
            if (!send_binary(pending.data(), kPcmChunkBytes))
            {
                fail("腾讯云语音识别音频发送失败（错误码 6）。");
                break;
            }
            pending.erase(pending.begin(), pending.begin() + static_cast<std::ptrdiff_t>(kPcmChunkBytes));
            {
                std::lock_guard<std::mutex> lock(mutex_);
                pending_bytes_ -= kPcmChunkBytes;
            }
            next_send = msime::windows::tencent_next_send(
                next_send, std::chrono::steady_clock::now(), kChunkInterval);
        }
        if (tencent_abort_.load())
            break;
        if (!finishing)
            continue;
        if (!pending.empty())
        {
            if (!wait_slot(next_send))
                break;
            if (tencent_abort_.load())
                break;
            if (!send_binary(pending.data(), pending.size()))
            {
                fail("腾讯云语音识别音频发送失败（错误码 6）。");
                break;
            }
            {
                std::lock_guard<std::mutex> lock(mutex_);
                pending_bytes_ -= pending.size();
            }
            pending.clear();
            next_send = msime::windows::tencent_next_send(
                next_send, std::chrono::steady_clock::now(), kChunkInterval);
        }
        // end 帧写出期间到达的 final 先扣住；只有写成功后才交出，写失败时连同扣住的文字一起丢掉。
        {
            std::lock_guard<std::mutex> lock(tencent_mutex_);
            tencent_end_sending_ = true;
        }
        if (!send_text(msime::voice::tencent_asr_end_message))
        {
            {
                std::lock_guard<std::mutex> lock(tencent_mutex_);
                tencent_end_sending_ = false;
                tencent_final_pending_ = false;
                tencent_pending_text_.clear();
            }
            fail("腾讯云语音识别结束帧发送失败（错误码 7）。");
            break;
        }
        end_sent = true;
        // 先拿 result_mutex_ 再拿 tencent_mutex_，与读线程正常 final 路径的加锁顺序一致。
        {
            std::lock_guard<std::mutex> result_lock(result_mutex_);
            std::lock_guard<std::mutex> lock(tencent_mutex_);
            tencent_end_sending_ = false;
            tencent_end_sent_ = true;
            if (tencent_final_pending_)
            {
                result_ = std::move(tencent_pending_text_);
                tencent_pending_text_.clear();
                tencent_final_pending_ = false;
                tencent_final_ = true;
            }
        }
        tencent_cv_.notify_all();
        // 发送 end 后最多等 15 秒的 final=1；取消会提前唤醒。
        std::unique_lock<std::mutex> lock(tencent_mutex_);
        tencent_cv_.wait_for(lock, std::chrono::seconds(15), [this] {
            return tencent_final_ || tencent_failed_ || tencent_abort_.load() ||
                   tencent_receiver_done_;
        });
        break;
    }

    close();
    if (receiver.joinable())
        receiver.join();
    if (!end_sent)
    {
        // 结束帧没写成时，即使读线程抢先收到 final=1 也不能把 result_ 交给 Finish()。
        {
            std::lock_guard<std::mutex> lock(tencent_mutex_);
            tencent_final_ = false;
            tencent_end_sent_ = false;
            tencent_end_sending_ = false;
            tencent_final_pending_ = false;
            tencent_pending_text_.clear();
        }
        std::lock_guard<std::mutex> lock(result_mutex_);
        result_.clear();
    }
    bool final = false;
    bool failed = false;
    bool receiver_done = false;
    {
        std::lock_guard<std::mutex> lock(tencent_mutex_);
        final = tencent_final_;
        failed = tencent_failed_;
        receiver_done = tencent_receiver_done_;
    }
    // 固定错误都在锁外写，避免和读线程的 result_mutex_ → tencent_mutex_ 顺序相反。
    if (end_sent && !tencent_abort_.load() && !final && !failed)
        set_error("腾讯云语音识别未返回最终结果（错误码 8）。");
    else if (!end_sent && !tencent_abort_.load() && receiver_done && !final && !failed)
        set_error("腾讯云语音识别连接中断（错误码 9）。");
}
