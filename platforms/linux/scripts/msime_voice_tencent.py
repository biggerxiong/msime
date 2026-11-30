"""腾讯云混元实时识别：签名与分句解析只走已安装的 Host API。

本模块不实现 HMAC-SHA1，也不解析服务端 JSON。签名地址、原始消息和转写都属于敏感数据，
不写日志、不落盘、不把 URL、远端正文、凭据或识别文本放进错误文字。
"""

import ctypes
import json
import queue
import re
import sys
import threading
import time

from host_api import ResponseDecoder
from msime_voice_doubao import (
    CHUNK_BYTES,
    MAX_RESPONSE,
    RealtimeAudioQueue,
    interrupt_transport,
    silent_logger,
    websocket_dependency,
)


DEFAULT_ENDPOINT = "wss://asr.cloud.tencent.com/asr/v2"
DEFAULT_MODEL = "Hy-ASR-3.0-preview"
END_FRAME = '{"type":"end"}'
MAX_STREAM_SECONDS = 300
MAX_SEGMENTS = 1024
MAX_TEXT_CHARS = 10000
MAX_URL_REQUEST = 32 * 1024
MAX_DECODE_REQUEST = 2 * 1_048_576 + 256 * 1024
MAX_CREDENTIAL_REQUEST = 64 * 1024
MAX_URL_BYTES = 8192
HANDSHAKE_TIMEOUT = 5
FINAL_TIMEOUT = 30
BACKLOG_TIMEOUT = 15
# 一块 6400 字节裸 PCM 对应的音频时长（16 kHz 单声道 16 位）。
CHUNK_SECONDS = CHUNK_BYTES / (16000 * 2)

# 与 Rust `str::trim` 相同的 Unicode White_Space 集合；只用 ASCII 空白会让带 U+0085/U+00A0
# 等边缘空白的凭据在共享校验里合法、在运行期被当成非法。
RUST_WHITESPACE = ("\t\n\x0b\x0c\r \x85\xa0\u1680" +
                   "".join(chr(code) for code in range(0x2000, 0x200B)) +
                   "\u2028\u2029\u202f\u205f\u3000")


def rust_trim(value):
    """按 Rust `str::trim` 的字符集合裁剪首尾空白。"""
    return value.strip(RUST_WHITESPACE)


def next_send_time(scheduled, completed, duration=CHUNK_SECONDS):
    """一包发送完成后的下一包应发时刻。

    锚在上一包的应发时刻，而不是完成时刻：发送耗时和轮询延迟只平移一次、不逐包累积，
    平均发送速率正好 1 倍速，采集端（恒为实时）就不会把有界队列越填越满。完成时刻落后
    超过一包（网络卡顿）时从当前时刻重排，不把多包连在一起突发。
    """
    following = scheduled + duration
    return following if following >= completed - duration else completed + duration

# 腾讯云的错误码是唯一能区分鉴权、欠费、并发和服务故障的线索。宿主目前只把 ok:false
# 显示成一句通用失败，所以把固定说明写进服务日志；只写数字和固定文字，不带服务端正文。
ERROR_CODE_HINTS = {
    4002: "authentication failed, check SecretID and SecretKey",
    4003: "the recognition service is not enabled for this account",
    4004: "insufficient balance",
    4005: "resource exhausted",
    4006: "concurrency or rate limit exceeded",
}


def log_error_code(code):
    hint = ERROR_CODE_HINTS.get(code)
    if hint is None and 5000 <= code <= 5999:
        hint = "service unavailable"
    print("msime-linux-voice-provider: tencent error code %d (%s)"
          % (code, hint or "unclassified"), file=sys.stderr, flush=True)


class TencentError(Exception):
    """固定文字的内部错误，异常消息不带服务端返回或任何凭据。"""


class TencentDependencyMissing(TencentError):
    """腾讯分支所需的已安装 Host API 或 WebSocket 依赖不可用。"""


def _ascii_visible(value, limit):
    return (isinstance(value, str) and 0 < len(value) <= limit and value.isascii()
            and not any(ord(character) < 32 or ord(character) == 127 for character in value))


def valid_app_id(value):
    return (isinstance(value, str) and value.isascii() and value.isdigit()
            and 0 < len(value) <= 64)


def valid_secret_id(value):
    return (isinstance(value, str) and 0 < len(value) <= 256 and value.isascii()
            and all(character.isalnum() or character in "_-" for character in value))


def valid_model(value):
    return (isinstance(value, str) and len(value) <= 128 and value.isascii()
            and all(character.isalnum() or character in "-_." for character in value))


def normalize_private_entry(entry):
    """校验并规整私有配置里的腾讯识别条目；不接受官方基地址以外的接口。"""
    if not isinstance(entry, dict):
        raise ValueError("invalid Tencent ASR configuration")
    endpoint = entry.get("endpoint", DEFAULT_ENDPOINT)
    if not isinstance(endpoint, str):
        raise ValueError("invalid Tencent ASR configuration")
    endpoint = rust_trim(endpoint)
    # Rust 的签名器只接受空地址或官方基地址，末尾斜杠等价；这里一并固定成无斜杠的官方值。
    if endpoint not in ("", DEFAULT_ENDPOINT, DEFAULT_ENDPOINT + "/"):
        raise ValueError("invalid Tencent ASR configuration")
    entry["endpoint"] = DEFAULT_ENDPOINT

    app_id = entry.get("app_id")
    secret_id = entry.get("secret_id")
    token = entry.get("token")
    if not isinstance(app_id, str) or not isinstance(secret_id, str) or not isinstance(token, str):
        raise ValueError("invalid Tencent ASR configuration")
    app_id = rust_trim(app_id)
    secret_id = rust_trim(secret_id)
    token = rust_trim(token)
    if not valid_app_id(app_id) or not valid_secret_id(secret_id):
        raise ValueError("invalid Tencent ASR configuration")
    if (not _ascii_visible(token, 8192) or token.startswith("<")
            or token.startswith("FAKESECRET_") or set(token) == {"*"}):
        raise ValueError("invalid Tencent ASR configuration")

    model = entry.get("model", "")
    if not isinstance(model, str):
        raise ValueError("invalid Tencent ASR configuration")
    model = rust_trim(model) or DEFAULT_MODEL
    if not valid_model(model):
        raise ValueError("invalid Tencent ASR configuration")
    entry["app_id"] = app_id
    entry["secret_id"] = secret_id
    entry["token"] = token
    entry["model"] = model
    return entry


def _flag(options, key):
    value = options.get(key, True)
    if type(value) is not bool:
        raise ValueError("invalid Tencent ASR option")
    return value


def session_request(entry, options):
    """交给签名器的请求只含私有条目与两个非敏感开关，socket 选项不能改写凭据或地址。"""
    return {
        "app_id": entry["app_id"],
        "secret_id": entry["secret_id"],
        "secret_key": entry["token"],
        "model": entry.get("model", DEFAULT_MODEL),
        "enable_itn": _flag(options, "doubao_enable_itn"),
        "enable_punc": _flag(options, "doubao_enable_punc"),
    }


def credential_request(entry, options):
    request = session_request(entry, options)
    return {
        "service": "voice.asr",
        "config": {
            "provider": "tencent",
            "app_id": request["app_id"],
            "secret_id": request["secret_id"],
            "token": request["secret_key"],
            "model": request["model"],
            "enable_itn": request["enable_itn"],
            "enable_punc": request["enable_punc"],
        },
    }


def _safe_credential_message(message, ok):
    generic = ("连接成功，当前配置有效。" if ok else
               "测试失败，请检查腾讯云 AppID、SecretID、SecretKey 和网络。")
    if not isinstance(message, str) or not 0 < len(message) <= 512:
        return generic
    if any(ord(character) < 32 or ord(character) == 127 for character in message):
        return generic
    # 只接受共享 Rust 已有的整句固定文案；数字错误码可以变化，其余一个字都不转发。
    patterns = (
        r"连接成功，腾讯云语音识别凭据有效。",
        r"腾讯云认证失败（HTTP \d{3}），请确认 AppID、SecretID 与 SecretKey 有效。",
        r"腾讯云拒绝访问（HTTP \d{3}），请确认该账号已开通语音识别服务。",
        r"腾讯云语音识别并发或请求过多（HTTP \d{3}），请稍后重试。",
        r"腾讯云语音识别服务暂时不可用（HTTP \d{3}），请稍后重试。",
        r"腾讯云拒绝了连接（HTTP \d{3}），请检查接口地址。",
        r"腾讯云认证失败（错误码 4002），请确认 AppID、SecretID 与 SecretKey 属于同一账号且未被禁用。",
        r"腾讯云语音识别服务未开通（错误码 4003），请先在控制台开通该服务。",
        r"腾讯云语音识别资源包耗尽或账号欠费（错误码 \d+），请检查资源包与账户余额。",
        r"腾讯云语音识别并发或请求过多（错误码 4006），请稍后重试。",
        r"腾讯云语音识别服务暂时不可用（错误码 \d+），请稍后重试。",
        r"腾讯云语音识别返回错误码 -?\d+，请检查识别配置。",
        r"腾讯云语音识别返回了错误，请检查识别配置。",
        r"无法连接腾讯云语音识别或连接中断，请检查接口地址和网络。",
        r"腾讯云语音识别测试超时，请检查网络后重试。",
        r"腾讯云的响应无法识别，请确认接口地址是腾讯云流式识别接口。",
        r"请填写有效的腾讯云 AppID、SecretID、SecretKey 和 WSS 接口地址。",
    )
    return message if any(re.fullmatch(pattern, message) for pattern in patterns) else generic


def _encode_request(document, limit):
    try:
        encoded = json.dumps(document, ensure_ascii=False, separators=(",", ":")).encode("utf-8")
    except (TypeError, ValueError):
        raise TencentError("invalid Tencent request") from None
    if not 0 < len(encoded) <= limit:
        raise TencentError("Tencent request exceeds bound")
    return encoded


def _validated_value(document, keys):
    if not isinstance(document, dict) or not all(key in document for key in keys):
        raise TencentError("invalid Tencent response")
    return document


def _validated_url(value):
    if not isinstance(value, str) or not 0 < len(value) <= MAX_URL_BYTES:
        raise TencentError("invalid Tencent response")
    if any(ord(character) < 33 or ord(character) == 127 for character in value):
        raise TencentError("invalid Tencent response")
    if not value.startswith(DEFAULT_ENDPOINT + "/"):
        raise TencentError("invalid Tencent response")
    return value


def _validated_decode(value):
    value = _validated_value(value, ("handshake", "last", "error_code", "segments", "text"))
    if type(value["handshake"]) is not bool or type(value["last"]) is not bool:
        raise TencentError("invalid Tencent response")
    error_code = value["error_code"]
    if error_code is not None and (type(error_code) is not int or not -(2 ** 63) <= error_code < 2 ** 63):
        raise TencentError("invalid Tencent response")
    segments = value["segments"]
    text = value["text"]
    if not isinstance(segments, list) or len(segments) > MAX_SEGMENTS or not isinstance(text, str):
        raise TencentError("invalid Tencent response")
    total = 0
    for segment in segments:
        if (not isinstance(segment, dict) or not isinstance(segment.get("text"), str)
                or type(segment.get("stable")) is not bool or "\0" in segment["text"]):
            raise TencentError("invalid Tencent response")
        total += len(segment["text"])
    if total > MAX_TEXT_CHARS or len(text) > MAX_TEXT_CHARS or "\0" in text:
        raise TencentError("invalid Tencent response")
    return value


class TencentHostApi:
    """`libmsime_host_api.so` 的薄包装；每次响应都在这里释放。"""

    def __init__(self, library_path):
        if not library_path:
            raise TencentDependencyMissing("host library unavailable")
        try:
            library = ctypes.CDLL(str(library_path))
            functions = (
                library.msime_client_tencent_asr_websocket_url,
                library.msime_client_tencent_asr_decode_message,
                library.msime_client_test_api_credential,
            )
            for function in functions:
                function.argtypes = [ctypes.c_char_p, ctypes.c_size_t]
                function.restype = ctypes.c_void_p
            responses = ResponseDecoder(library)
        except (OSError, AttributeError, TypeError):
            raise TencentDependencyMissing("host library unavailable") from None
        self.library = library
        self.responses = responses

    def _call(self, function, request, limit):
        encoded = _encode_request(request, limit)
        try:
            raw = function(encoded, len(encoded))
            if not raw:
                raise TencentError("Tencent request failed")
            document = self.responses.decode(raw)
        except TencentError:
            raise
        except Exception:
            raise TencentError("Tencent request failed") from None
        if not isinstance(document, dict) or document.get("ok") is not True:
            raise TencentError("Tencent request failed")
        return document.get("value")

    def signed_websocket_url(self, request):
        value = self._call(self.library.msime_client_tencent_asr_websocket_url,
                           request, MAX_URL_REQUEST)
        value = _validated_value(value, ("url",))
        return _validated_url(value["url"])

    def decode_message(self, segments, message):
        if not isinstance(message, str):
            raise TencentError("invalid Tencent message")
        return _validated_decode(self._call(
            self.library.msime_client_tencent_asr_decode_message,
            {"segments": segments, "message": message}, MAX_DECODE_REQUEST))

    def test_api_credential(self, request):
        return _validated_value(self._call(
            self.library.msime_client_test_api_credential, request, MAX_CREDENTIAL_REQUEST),
            ("ok", "message"))


def credential_test(api, entry, options):
    """用共享 Rust 的静音握手探测，不打开麦克风、不建立 Python 音频流。"""
    result = api.test_api_credential(credential_request(entry, options))
    ok = result.get("ok") is True
    return {"ok": ok, "message": _safe_credential_message(result.get("message"), ok)}


class TencentStream:
    """一次腾讯混元会话；接口与 DoubaoStream 对齐，供现有录音/partial/final 路径复用。"""

    def __init__(self, config, options, cancelled, api, connect=None):
        self.config = config
        self.options = options
        self.cancelled = cancelled
        self.api = api
        self.connect = connect
        self.closed = threading.Event()
        self.done = threading.Event()
        self.handshake = threading.Event()
        self.end_sent = threading.Event()
        self.end_send_succeeded = threading.Event()
        self.final_received = threading.Event()
        self.finished = threading.Event()
        self.stopped = threading.Event()
        self.audio_queue = RealtimeAudioQueue()
        # 与 DoubaoStream 一致的队列属性，便于现有调用方观察积压。
        self.audio = self.audio_queue.audio
        self.pending = self.audio_queue.pending
        self.lock = threading.Lock()
        self.transport = None
        self.segments = []
        self.text = ""
        self.failed = False
        self.error_code = None
        self.worker = threading.Thread(target=self.run, daemon=True)
        self.worker.start()

    def feed(self, chunk):
        if (self.cancelled.is_set() or self.closed.is_set() or self.finished.is_set()
                or self.done.is_set()):
            return
        try:
            self.audio_queue.feed(chunk)
        except queue.Full:
            self.fail()
            raise ValueError("Tencent audio buffer full") from None

    def latest(self):
        with self.lock:
            if self.failed:
                raise ValueError("Tencent recognition failed")
            return self.text

    def finish(self, tick):
        if not self.done.is_set() and not self.finished.is_set() and not self.cancelled.is_set():
            self.finished.set()
            try:
                self.audio_queue.finish()
            except queue.Full:
                self.fail()
                raise ValueError("Tencent audio buffer full") from None
        started = time.monotonic()
        end_sent_at = None
        while not self.done.wait(0.1):
            if self.cancelled.is_set():
                self.close()
                return ""
            now = time.monotonic()
            if self.end_sent.is_set():
                if end_sent_at is None:
                    end_sent_at = now
                if now - end_sent_at >= FINAL_TIMEOUT:
                    self.close()
                    raise TimeoutError("Tencent final response timeout")
            elif now - started >= BACKLOG_TIMEOUT:
                self.close()
                raise TimeoutError("Tencent final response timeout")
            tick()
        if self.cancelled.is_set():
            self.close()
            return ""
        with self.lock:
            failed = self.failed
            text = self.text
        if failed:
            raise ValueError("Tencent recognition failed")
        if not self.final_received.is_set():
            raise TimeoutError("Tencent final response timeout")
        return text

    def close(self):
        self.closed.set()
        with self.lock:
            transport = self.transport
        # 立即打断阻塞的发送/接收；TLS 证书校验仍由 WebSocket 客户端负责。
        interrupt_transport(transport)
        self.worker.join(timeout=12)

    def fail(self):
        with self.lock:
            self.failed = True
        self.closed.set()
        interrupt_transport(self.transport)

    def _wait_for(self, event, timeout):
        deadline = time.monotonic() + timeout
        while not event.is_set():
            if self.closed.is_set() or self.cancelled.is_set() or self.stopped.is_set():
                return False
            remaining = deadline - time.monotonic()
            if remaining <= 0:
                raise TimeoutError("Tencent handshake timeout")
            self.closed.wait(min(0.05, remaining))
        return True

    def _pace_until(self, deadline):
        while not self.closed.is_set() and not self.cancelled.is_set() and not self.stopped.is_set():
            remaining = deadline - time.monotonic()
            if remaining <= 0:
                return
            self.closed.wait(min(0.05, remaining))

    def _receive(self, websocket):
        last_response = time.monotonic()
        try:
            while not self.closed.is_set() and not self.cancelled.is_set():
                try:
                    message = websocket.recv(timeout=0.1)
                except TimeoutError:
                    # 录音期间长时间没有识别回包是正常停顿；只有业务握手和 end 后的最终结果有时限。
                    elapsed = time.monotonic() - last_response
                    if not self.handshake.is_set() and elapsed >= HANDSHAKE_TIMEOUT:
                        raise TimeoutError("Tencent handshake timeout") from None
                    continue
                # 腾讯协议只发文本 JSON；二进制或其他帧视为无效，不把远端正文带出去。
                if not isinstance(message, str):
                    raise ValueError("invalid Tencent message")
                decoded = self.api.decode_message(list(self.segments), message)
                last_response = time.monotonic()
                if decoded["error_code"] is not None:
                    self.error_code = decoded["error_code"]
                    log_error_code(self.error_code)
                    raise ValueError("Tencent recognition error")
                if not self.handshake.is_set():
                    # 握手前只接受 code:0 且没有 result 的业务握手；其他帧不能先更新预览。
                    if not decoded["handshake"]:
                        raise ValueError("unexpected Tencent frame before handshake")
                    with self.lock:
                        self.segments = decoded["segments"]
                        self.text = decoded["text"]
                    self.handshake.set()
                    continue
                with self.lock:
                    self.segments = decoded["segments"]
                    self.text = decoded["text"]
                if decoded["handshake"]:
                    continue
                if decoded["last"]:
                    # 只有主动开始发 end 之后的 final 才算完整结果；提前 final 不发送音频。
                    if not self.end_sent.is_set():
                        raise ValueError("unexpected Tencent final")
                    self.final_received.set()
                    return
        except Exception:
            if (not self.cancelled.is_set() and not self.closed.is_set()
                    and not self.final_received.is_set()):
                self.fail()
        finally:
            # 收到有效 final 时发送线程可能还在写 end；此时不能由接收线程关闭 socket，
            # 否则一次已经成功的 end 写会被打断。发送线程返回后由 run 统一释放连接。
            with self.lock:
                failed = self.failed
            if not (self.final_received.is_set() and not failed):
                interrupt_transport(self.transport)

    def _send(self, websocket):
        if not self._wait_for(self.handshake, HANDSHAKE_TIMEOUT):
            return
        # 第一包的应发时刻；之后每包都锚在计划时刻，发送耗时不会逐包累积。
        next_send = time.monotonic()
        while not self.closed.is_set() and not self.cancelled.is_set() and not self.stopped.is_set():
            if self.final_received.is_set():
                return
            try:
                chunk, final = self.audio_queue.audio.get(timeout=0.05)
            except queue.Empty:
                continue
            if chunk:
                self._pace_until(next_send)
                if self.closed.is_set() or self.cancelled.is_set() or self.stopped.is_set():
                    return
                websocket.send(chunk)
                next_send = next_send_time(next_send, time.monotonic())
            if final:
                # 标记先于写操作：服务端可能在 send 返回前就推送 final。
                # 写失败仍由下面的异常路径把整次会话判为失败。
                self.end_sent.set()
                websocket.send(END_FRAME)
                self.end_send_succeeded.set()
                deadline = time.monotonic() + FINAL_TIMEOUT
                while not self.final_received.is_set():
                    if self.closed.is_set() or self.cancelled.is_set() or self.stopped.is_set():
                        return
                    if time.monotonic() >= deadline:
                        raise TimeoutError("Tencent final response timeout")
                    self.closed.wait(0.05)
                return

    def run(self):
        try:
            if self.cancelled.is_set() or self.closed.is_set():
                return
            url = self.api.signed_websocket_url(session_request(self.config, self.options))
            if self.cancelled.is_set() or self.closed.is_set():
                return
            connection_type = None
            connect = self.connect
            if connect is None:
                connection_type, connect = websocket_dependency()

            def connection_factory(sock, protocol, **kwargs):
                with self.lock:
                    self.transport = sock
                if self.closed.is_set() or self.cancelled.is_set():
                    sock.close()
                    raise ValueError("cancelled")
                return (connection_type(sock, protocol, **kwargs)
                        if connection_type is not None else sock)

            # 与豆包共用默认 TLS 校验、禁压缩、限帧/队列和关闭日志；腾讯不发认证头。
            with connect(url, user_agent_header="MSIME-Client", open_timeout=10,
                         close_timeout=1, ping_interval=10, ping_timeout=10,
                         max_size=MAX_RESPONSE, max_queue=4, compression=None,
                         logger=silent_logger("msime.voice.tencent"),
                         create_connection=connection_factory) as websocket:
                if self.closed.is_set() or self.cancelled.is_set():
                    return
                receiver = threading.Thread(target=self._receive, args=(websocket,), daemon=True)
                receiver.start()
                try:
                    self._send(websocket)
                finally:
                    self.stopped.set()
                    interrupt_transport(self.transport)
                    receiver.join()
        except Exception:
            # 连接关闭握手（with 的 __exit__）可能在完整 final 之后失败；只有 end 真实写完且
            # 已收到 final、没有取消或先前失败时，这个收尾异常才不影响已经完成的结果。
            with self.lock:
                completed = (self.end_send_succeeded.is_set()
                             and self.final_received.is_set() and not self.failed
                             and not self.cancelled.is_set())
            if not completed and not self.cancelled.is_set() and not self.closed.is_set():
                self.fail()
        finally:
            with self.lock:
                self.transport = None
            self.stopped.set()
            self.done.set()
