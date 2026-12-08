#!/usr/bin/env python3
"""腾讯混元实时识别的行为测试：假连接、注入签名/解析，不访问网络或真实凭据。"""
import importlib.machinery
import importlib.util
import contextlib
import io
import json
from pathlib import Path
import queue
import sys
import tempfile
import threading
import time
import unittest
from types import SimpleNamespace
from unittest import mock


ROOT = Path(__file__).resolve().parents[2]
SCRIPTS = ROOT / "scripts"
sys.path.insert(0, str(SCRIPTS))
import msime_voice_tencent as tencent

PROVIDER = SCRIPTS / "msime-linux-voice-provider"


def load_provider(name):
    loader = importlib.machinery.SourceFileLoader(name, str(PROVIDER))
    spec = importlib.util.spec_from_loader(loader.name, loader)
    module = importlib.util.module_from_spec(spec)
    loader.exec_module(module)
    return module


voice = load_provider("voice_provider_tencent_stream")
FULL_CHUNK = b"\x01\x00" * 3200


def wait_until(predicate, timeout=5):
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        if predicate():
            return
        time.sleep(0.01)
    raise AssertionError("condition was not reached")


class FakeApi:
    """只认识测试用的简短帧名，不复制产品里的签名或 JSON 业务解析。"""

    def __init__(self, credential_result=None):
        self.requests = []
        self.decoded = []
        self.credential_result = credential_result or {"ok": True, "message": "连接成功，腾讯云语音识别凭据有效。"}

    def signed_websocket_url(self, request):
        self.requests.append(dict(request))
        return "wss://asr.cloud.tencent.com/asr/v2/1259220000?fixture=1"

    def decode_message(self, segments, message):
        self.decoded.append(message)
        copied = [dict(segment) for segment in segments]
        if message == "handshake":
            return {"handshake": True, "last": False, "error_code": None,
                    "segments": copied, "text": "".join(segment["text"] for segment in copied)}
        if message == "final":
            return {"handshake": False, "last": True, "error_code": None,
                    "segments": copied, "text": "".join(segment["text"] for segment in copied)}
        if message == "early-final":
            return {"handshake": False, "last": True, "error_code": None,
                    "segments": copied, "text": "".join(segment["text"] for segment in copied)}
        if message == "error":
            return {"handshake": False, "last": True, "error_code": 4002,
                    "segments": [], "text": ""}
        if message.startswith("segment:"):
            _, index, text, stable = message.split(":", 3)
            index = int(index)
            while len(copied) <= index:
                copied.append({"text": "", "stable": False})
            copied[index] = {"text": text, "stable": bool(int(stable))}
            return {"handshake": False, "last": False, "error_code": None,
                    "segments": copied, "text": "".join(segment["text"] for segment in copied)}
        raise AssertionError("unexpected fixture message")

    def test_api_credential(self, request):
        self.credential_request = request
        return dict(self.credential_result)


class FakeConnection:
    def __init__(self, auto_final=False, final_in_send=False, fail_end=False,
                 fail_exit=False):
        self.incoming = queue.Queue()
        self.frames = []
        self.auto_final = auto_final
        self.final_in_send = final_in_send
        self.fail_end = fail_end
        self.fail_exit = fail_exit
        self.final_delivered = threading.Event()
        self.closed = False

    def push(self, message):
        self.incoming.put(message)

    def recv(self, timeout=None):
        try:
            message = self.incoming.get(timeout=timeout)
        except queue.Empty:
            raise TimeoutError from None
        if message is None:
            raise OSError("fixture connection closed")
        if message == "final":
            self.final_delivered.set()
        return message

    def send(self, frame):
        if self.closed:
            raise OSError("fixture connection closed")
        self.frames.append((time.monotonic(), frame))
        if isinstance(frame, str) and self.fail_end:
            # end 写失败前服务端已经把 final 推了出来，整次会话仍必须失败。
            self.push("final")
            self.final_delivered.wait(1)
            raise OSError("fixture end write failed")
        if isinstance(frame, str) and self.final_in_send:
            # 模拟服务端在 end 的 send 调用返回之前就推送 final。
            self.push("final")
            self.final_delivered.wait(1)
        elif isinstance(frame, str) and self.auto_final:
            # end_sent 由发送线程在本调用返回后设置；延后一帧，避免被误判成提前 final。
            threading.Timer(0.02, self.push, ("final",)).start()

    def shutdown(self):
        if not self.closed:
            self.closed = True
            self.incoming.put(None)

    def close(self):
        self.shutdown()

    def __enter__(self):
        return self

    def __exit__(self, *unused):
        self.shutdown()
        if self.fail_exit:
            raise OSError("fixture close handshake failed")


class FakeConnect:
    def __init__(self, auto_final=False, final_in_send=False, fail_end=False,
                 fail_exit=False):
        self.auto_final = auto_final
        self.final_in_send = final_in_send
        self.fail_end = fail_end
        self.fail_exit = fail_exit
        self.calls = []
        self.connection = None

    def __call__(self, url, **options):
        self.calls.append((url, dict(options)))
        self.connection = FakeConnection(self.auto_final, self.final_in_send,
                                         self.fail_end, self.fail_exit)
        return self.connection


class TencentStreamTest(unittest.TestCase):
    def options(self, **overrides):
        options = {
            "doubao_enable_itn": False,
            "doubao_enable_punc": False,
            "asr_endpoint": "wss://evil.example/asr/v2",
            "token": "socket-token-must-not-win",
            "app_id": "999",
            "secret_id": "socket-secret-id-must-not-win",
            "asr_model": "socket-model-must-not-win",
            "voice_hotwords": "合成热词\the cheng",
        }
        options.update(overrides)
        return options

    def config(self):
        return {
            "provider": "tencent",
            "app_id": "1259220000",
            "secret_id": "AKIDsyntheticSecretId",
            "token": "syntheticSecretKey",
            "endpoint": tencent.DEFAULT_ENDPOINT,
            "model": tencent.DEFAULT_MODEL,
        }

    def test_waits_for_handshake_before_any_pcm_and_ignores_socket_credentials(self):
        api = FakeApi()
        connect = FakeConnect(auto_final=True)
        stream = tencent.TencentStream(self.config(), self.options(), threading.Event(), api, connect)
        try:
            stream.feed(FULL_CHUNK)
            wait_until(lambda: connect.connection is not None)
            time.sleep(0.15)
            self.assertEqual(connect.connection.frames, [], "握手前不能发送 PCM")
            connect.connection.push("handshake")
            wait_until(stream.handshake.is_set)
            connect.connection.push("segment:0:你好:0")
            wait_until(lambda: stream.latest() == "你好")
            connect.connection.push("segment:0:你好。:1")
            wait_until(lambda: stream.latest() == "你好。")
            text = stream.finish(lambda: None)
            self.assertEqual(text, "你好。")
            frames = [frame for _, frame in connect.connection.frames]
            self.assertEqual(frames[0], FULL_CHUNK)
            self.assertEqual(frames[-1], tencent.END_FRAME)
            self.assertIsInstance(frames[-1], str)
            self.assertEqual(sum(1 for frame in frames if isinstance(frame, bytes)), 1)
        finally:
            stream.close()
        request = api.requests[0]
        self.assertEqual(set(request), {"app_id", "secret_id", "secret_key", "model",
                                        "enable_itn", "enable_punc"})
        self.assertEqual((request["app_id"], request["secret_id"], request["secret_key"]),
                         ("1259220000", "AKIDsyntheticSecretId", "syntheticSecretKey"))
        self.assertEqual(request["model"], tencent.DEFAULT_MODEL)
        self.assertIs(request["enable_itn"], False)
        self.assertIs(request["enable_punc"], False)
        url, options = connect.calls[0]
        self.assertEqual(url, "wss://asr.cloud.tencent.com/asr/v2/1259220000?fixture=1")
        self.assertNotIn("additional_headers", options)
        self.assertIsNone(options["compression"])
        self.assertTrue(options["logger"].disabled)
        self.assertNotIn("evil.example", url)

    def test_chunks_are_paced_and_the_even_tail_precedes_the_end_frame(self):
        api = FakeApi()
        connect = FakeConnect(auto_final=True)
        stream = tencent.TencentStream(self.config(), self.options(), threading.Event(), api, connect)
        tail = b"\x02\x00" * 61 + b"\x03"
        try:
            stream.feed(FULL_CHUNK)
            stream.feed(FULL_CHUNK)
            stream.feed(tail)
            wait_until(lambda: connect.connection is not None)
            connect.connection.push("handshake")
            wait_until(stream.handshake.is_set)
            text = stream.finish(lambda: None)
            self.assertEqual(text, "")
        finally:
            stream.close()
        binary = [(at, frame) for at, frame in connect.connection.frames if isinstance(frame, bytes)]
        self.assertEqual([frame for _, frame in binary], [FULL_CHUNK, FULL_CHUNK, b"\x02\x00" * 61])
        self.assertEqual(connect.connection.frames[-1][1], tencent.END_FRAME)
        self.assertGreaterEqual(binary[1][0] - binary[0][0], 0.15,
                                "积压音频不能一次性突发")
        self.assertGreaterEqual(binary[2][0] - binary[1][0], 0.15,
                                "最后一包也要按实时节奏")

    def test_final_released_during_end_send_is_accepted(self):
        api = FakeApi()
        connect = FakeConnect(final_in_send=True)
        stream = tencent.TencentStream(self.config(), self.options(), threading.Event(), api, connect)
        try:
            stream.feed(FULL_CHUNK)
            wait_until(lambda: connect.connection is not None)
            connect.connection.push("handshake")
            wait_until(stream.handshake.is_set)
            connect.connection.push("segment:0:你好:1")
            wait_until(lambda: stream.latest() == "你好")
            self.assertEqual(stream.finish(lambda: None), "你好")
            self.assertTrue(stream.final_received.is_set())
        finally:
            stream.close()

    def test_close_failure_after_final_and_successful_end_keeps_the_result(self):
        api = FakeApi()
        connect = FakeConnect(auto_final=True, fail_exit=True)
        stream = tencent.TencentStream(self.config(), self.options(), threading.Event(), api, connect)
        try:
            stream.feed(FULL_CHUNK)
            wait_until(lambda: connect.connection is not None)
            connect.connection.push("handshake")
            wait_until(stream.handshake.is_set)
            connect.connection.push("segment:0:完整结果:1")
            wait_until(lambda: stream.latest() == "完整结果")
            self.assertEqual(stream.finish(lambda: None), "完整结果")
            self.assertTrue(stream.end_send_succeeded.is_set())
            self.assertTrue(stream.final_received.is_set())
            self.assertFalse(stream.failed)
        finally:
            stream.close()

    def test_long_pause_without_results_keeps_recording_until_final(self):
        api = FakeApi()
        connect = FakeConnect(auto_final=True)
        stream = tencent.TencentStream(self.config(), self.options(), threading.Event(), api, connect)
        try:
            stream.feed(FULL_CHUNK)
            wait_until(lambda: connect.connection is not None)
            connect.connection.push("handshake")
            wait_until(stream.handshake.is_set)
            stream.feed(FULL_CHUNK)
            # 用假时钟跳过旧实现录音期的 30 秒无回包判死，不真的等 30 秒。
            real_monotonic = time.monotonic
            with mock.patch.object(tencent.time, "monotonic",
                                   side_effect=lambda: real_monotonic() + 31):
                time.sleep(0.25)
            self.assertFalse(stream.done.is_set())
            self.assertFalse(stream.failed)
            connect.connection.push("segment:0:停顿后结果:1")
            wait_until(lambda: stream.latest() == "停顿后结果")
            self.assertEqual(stream.finish(lambda: None), "停顿后结果")
            self.assertTrue(stream.final_received.is_set())
        finally:
            stream.close()

    def test_end_write_failure_stays_failed_even_if_final_arrived(self):
        api = FakeApi()
        connect = FakeConnect(final_in_send=True, fail_end=True)
        stream = tencent.TencentStream(self.config(), self.options(), threading.Event(), api, connect)
        try:
            stream.feed(FULL_CHUNK)
            wait_until(lambda: connect.connection is not None)
            connect.connection.push("handshake")
            wait_until(stream.handshake.is_set)
            with self.assertRaises(ValueError):
                stream.finish(lambda: None)
            self.assertTrue(stream.failed)
        finally:
            stream.close()

    def test_non_handshake_before_handshake_fails_without_preview_or_audio(self):
        api = FakeApi()
        connect = FakeConnect()
        stream = tencent.TencentStream(self.config(), self.options(), threading.Event(), api, connect)
        try:
            stream.feed(FULL_CHUNK)
            wait_until(lambda: connect.connection is not None)
            connect.connection.push("segment:0:握手前预览:1")
            wait_until(stream.done.is_set)
            with self.assertRaises(ValueError):
                stream.latest()
            with self.assertRaises(ValueError):
                stream.finish(lambda: None)
            self.assertFalse(stream.handshake.is_set())
            self.assertFalse(stream.final_received.is_set())
            self.assertFalse(any(isinstance(frame, bytes)
                                 for _, frame in connect.connection.frames))
        finally:
            stream.close()

    def test_early_final_is_not_success_and_does_not_send_end(self):
        api = FakeApi()
        connect = FakeConnect()
        stream = tencent.TencentStream(self.config(), self.options(), threading.Event(), api, connect)
        try:
            stream.feed(FULL_CHUNK)
            wait_until(lambda: connect.connection is not None)
            connect.connection.push("handshake")
            wait_until(stream.handshake.is_set)
            connect.connection.push("early-final")
            wait_until(stream.done.is_set)
            with self.assertRaises(ValueError):
                stream.finish(lambda: None)
            self.assertFalse(stream.end_sent.is_set())
            self.assertFalse(any(frame == tencent.END_FRAME for _, frame in connect.connection.frames))
        finally:
            stream.close()

    def test_error_and_disconnect_do_not_turn_partial_into_final(self):
        for message in ("error", None):
            with self.subTest(message=message):
                api = FakeApi()
                connect = FakeConnect()
                stream = tencent.TencentStream(self.config(), self.options(), threading.Event(),
                                               api, connect)
                try:
                    stream.feed(FULL_CHUNK)
                    wait_until(lambda: connect.connection is not None)
                    connect.connection.push("handshake")
                    wait_until(stream.handshake.is_set)
                    connect.connection.push("segment:0:中间结果:1")
                    wait_until(lambda: stream.latest() == "中间结果")
                    if message is None:
                        connect.connection.shutdown()
                    else:
                        connect.connection.push(message)
                    wait_until(stream.done.is_set)
                    with self.assertRaises(ValueError):
                        stream.finish(lambda: None)
                    self.assertFalse(stream.final_received.is_set())
                    # 服务端的数字错误码要留下来，不能只剩一句通用失败。
                    self.assertEqual(stream.error_code, 4002 if message else None)
                finally:
                    stream.close()

    def test_error_code_log_keeps_the_number_and_a_fixed_hint(self):
        buffer = io.StringIO()
        with contextlib.redirect_stderr(buffer):
            tencent.log_error_code(4002)
            tencent.log_error_code(5001)
            tencent.log_error_code(4099)
        lines = buffer.getvalue().splitlines()
        self.assertEqual(len(lines), 3)
        self.assertIn("4002", lines[0])
        self.assertIn("authentication failed", lines[0])
        self.assertIn("5001", lines[1])
        self.assertIn("service unavailable", lines[1])
        self.assertIn("unclassified", lines[2])

    def test_cancel_returns_no_final_and_never_sends_end(self):
        api = FakeApi()
        connect = FakeConnect()
        cancelled = threading.Event()
        stream = tencent.TencentStream(self.config(), self.options(), cancelled, api, connect)
        try:
            stream.feed(FULL_CHUNK)
            wait_until(lambda: connect.connection is not None)
            connect.connection.push("handshake")
            wait_until(stream.handshake.is_set)
            connect.connection.push("segment:0:中间结果:1")
            wait_until(lambda: stream.latest() == "中间结果")
            cancelled.set()
            self.assertEqual(stream.finish(lambda: None), "")
            self.assertFalse(stream.final_received.is_set())
            self.assertFalse(any(frame == tencent.END_FRAME for _, frame in connect.connection.frames))
        finally:
            stream.close()

    def test_no_final_after_end_times_out_without_returning_partial(self):
        api = FakeApi()
        connect = FakeConnect(auto_final=False)
        stream = tencent.TencentStream(self.config(), self.options(), threading.Event(), api, connect)
        try:
            stream.feed(FULL_CHUNK)
            wait_until(lambda: connect.connection is not None)
            connect.connection.push("handshake")
            wait_until(stream.handshake.is_set)
            connect.connection.push("segment:0:中间结果:1")
            wait_until(lambda: stream.latest() == "中间结果")
            with mock.patch.object(tencent, "FINAL_TIMEOUT", 0.2):
                with self.assertRaises(TimeoutError):
                    stream.finish(lambda: None)
            self.assertFalse(stream.final_received.is_set())
        finally:
            stream.close()

    def test_abi_values_are_bounded_and_errors_do_not_echo_them(self):
        for value in ("wss://evil.example/private-token", "wss://asr.cloud.tencent.com/asr/v2/x\n"):
            with self.assertRaises(tencent.TencentError) as raised:
                tencent._validated_url(value)
            self.assertNotIn("evil", str(raised.exception))
            self.assertNotIn("private-token", str(raised.exception))
        with self.assertRaises(tencent.TencentError):
            tencent._encode_request({"x": "y"}, 1)
        with self.assertRaises(tencent.TencentError) as raised:
            tencent._validated_decode({"handshake": False, "last": False, "error_code": None,
                                       "segments": [{"text": "合成识别文本", "stable": "no"}],
                                       "text": "合成识别文本"})
        self.assertNotIn("合成识别文本", str(raised.exception))

    def test_credential_test_uses_fixed_messages_and_no_audio_stream(self):
        api = FakeApi({"ok": False,
                       "message": "腾讯云认证失败 https://evil.example syntheticSecretKey 识别文本"})
        result = tencent.credential_test(api, self.config(), self.options())
        self.assertFalse(result["ok"])
        self.assertNotIn("evil.example", result["message"])
        self.assertNotIn("syntheticSecretKey", result["message"])
        self.assertNotIn("识别文本", result["message"])
        request = api.credential_request
        self.assertEqual(request["service"], "voice.asr")
        self.assertEqual(set(request["config"]),
                         {"provider", "app_id", "secret_id", "token", "model",
                          "enable_itn", "enable_punc"})
        self.assertNotIn("endpoint", request["config"])
        api.credential_result = {
            "ok": False,
            "message": "腾讯云认证失败（HTTP 401），请确认 AppID、SecretID 与 SecretKey 有效。",
        }
        self.assertEqual(tencent.credential_test(api, self.config(), self.options())["message"],
                         api.credential_result["message"])


class TencentConfigTest(unittest.TestCase):
    def setUp(self):
        self.directory = tempfile.TemporaryDirectory()
        self.root = Path(self.directory.name)
        self.root.chmod(0o700)
        self.path = self.root / "voice-provider.json"

    def tearDown(self):
        self.directory.cleanup()

    def write(self, document, mode=0o600):
        self.path.write_text(json.dumps(document), encoding="utf-8")
        self.path.chmod(mode)
        return self.path

    def configuration(self):
        return {
            "asr": {"provider": "openai", "token": "synthetic-token",
                    "endpoint": "https://fixture.invalid/asr"},
            "asr_profiles": {
                "tencent": {
                    "provider": "tencent",
                    "app_id": "1259220000",
                    "secret_id": "AKIDsyntheticSecretId",
                    "token": "syntheticSecretKey",
                    "endpoint": tencent.DEFAULT_ENDPOINT + "/",
                    "model": "",
                }
            },
        }

    def test_tencent_profile_uses_default_model_and_only_the_official_base_url(self):
        loaded = voice.load_config(self.write(self.configuration()))
        entry = loaded["asr_profiles"]["tencent"]
        self.assertEqual(entry["endpoint"], tencent.DEFAULT_ENDPOINT)
        self.assertEqual(entry["model"], tencent.DEFAULT_MODEL)
        self.assertEqual(entry["token"], "syntheticSecretKey")
        selected = voice.select_profile(loaded, {"asr_provider": "tencent"}, "asr")
        self.assertIs(selected, entry)
        self.assertEqual(voice.capture_byte_limit("tencent"),
                         voice.RATE * 2 * tencent.MAX_STREAM_SECONDS)

    def test_a_stale_asr_model_is_named_in_the_service_log(self):
        # 设置里残留的 asr_model 与私有配置不一致时请求只回 ok:false、宿主提示是通用的；
        # 服务日志要能看出是哪一栏，否则用户只能猜。
        loaded = voice.load_config(self.write(self.configuration()))
        options = {"asr_provider": "tencent", "asr_model": "whisper-1"}
        self.assertIsNone(voice.select_profile(loaded, options, "asr"))
        buffer = io.StringIO()
        with contextlib.redirect_stderr(buffer):
            voice.log_unselected_profile(loaded, options, "asr")
        log = buffer.getvalue()
        self.assertIn("asr profile not selected", log)
        self.assertIn("whisper-1", log)
        self.assertIn(tencent.DEFAULT_MODEL, log)

    def test_invalid_tencent_entries_are_dropped_without_disabling_other_services(self):
        # 私有文件是手写的，腾讯条目写错只应停用腾讯；豆包/整句识别/润色不能跟着服务一起退出。
        for endpoint in (
            "wss://evil.example/asr/v2",
            "wss://asr.cloud.tencent.com.evil.example/asr/v2",
            "wss://asr.cloud.tencent.com/asr/v2?x=1",
            "wss://user:pass@asr.cloud.tencent.com/asr/v2",
            "wss://asr.cloud.tencent.com:8443/asr/v2",
            "https://asr.cloud.tencent.com/asr/v2",
        ):
            with self.subTest(endpoint=endpoint):
                document = self.configuration()
                document["asr_profiles"]["tencent"]["endpoint"] = endpoint
                buffer = io.StringIO()
                with contextlib.redirect_stderr(buffer):
                    loaded = voice.load_config(self.write(document))
                self.assertNotIn("tencent", loaded["asr_profiles"])
                self.assertEqual(loaded["asr"]["provider"], "openai")
                self.assertIn("ignoring invalid Tencent ASR entry", buffer.getvalue())
        for key, value in (("app_id", "AKID1259220000"), ("app_id", "1259 220000"),
                           ("secret_id", "bad/value"), ("token", "synthetic\x01key"),
                           ("model", "bad model"), ("token", 123), ("app_id", ["1259220000"])):
            with self.subTest(key=key):
                document = self.configuration()
                document["asr_profiles"]["tencent"][key] = value
                buffer = io.StringIO()
                with contextlib.redirect_stderr(buffer):
                    loaded = voice.load_config(self.write(document))
                self.assertNotIn("tencent", loaded["asr_profiles"])
                self.assertIn("ignoring invalid Tencent ASR entry", buffer.getvalue())

    def test_tencent_fields_use_the_rust_trim_set(self):
        # 共享 Rust 的 str::trim 会裁 U+0085/U+00A0 等 Unicode 空白；运行期必须用同一集合，
        # 否则 Tauri 状态校验说有效、语音服务却丢掉条目。
        document = self.configuration()
        entry = document["asr_profiles"]["tencent"]
        entry["app_id"] = "\u00851259220000\u00a0"
        entry["secret_id"] = "\u3000AKIDsyntheticSecretId\u3000"
        entry["token"] = "\u0085syntheticSecretKey\u00a0"
        entry["model"] = "\u3000Hy-ASR-3.0-preview\u0085"
        entry["endpoint"] = "\u0085" + tencent.DEFAULT_ENDPOINT + "\u3000"
        loaded = voice.load_config(self.write(document))
        trimmed = loaded["asr_profiles"]["tencent"]
        self.assertEqual(trimmed["app_id"], "1259220000")
        self.assertEqual(trimmed["secret_id"], "AKIDsyntheticSecretId")
        self.assertEqual(trimmed["token"], "syntheticSecretKey")
        self.assertEqual(trimmed["model"], "Hy-ASR-3.0-preview")

    def test_invalid_tencent_default_entry_keeps_polish_and_other_profiles(self):
        document = self.configuration()
        document["asr_profiles"].pop("tencent")
        document["asr"] = {"provider": "tencent", "app_id": "not-digits",
                           "secret_id": "AKIDsyntheticSecretId", "token": "syntheticSecretKey"}
        document["asr_profiles"]["groq"] = {
            "provider": "groq", "token": "synthetic-groq-token",
            "endpoint": "https://api.groq.com/openai/v1/audio/transcriptions", "model": "whisper-large-v3"}
        document["polish"] = {"provider": "openai", "token": "synthetic-polish-token",
                              "endpoint": "https://api.openai.com/v1/chat/completions",
                              "model": "synthetic-model"}
        buffer = io.StringIO()
        with contextlib.redirect_stderr(buffer):
            loaded = voice.load_config(self.write(document))
        self.assertIsNone(loaded.get("asr"))
        self.assertIn("groq", loaded["asr_profiles"])
        self.assertEqual(loaded["polish"]["provider"], "openai")
        self.assertIn("ignoring invalid Tencent ASR entry", buffer.getvalue())

    def test_private_file_permissions_are_still_required(self):
        with self.assertRaises(ValueError):
            voice.load_config(self.write(self.configuration(), 0o644))

    def test_credential_test_takes_the_tencent_branch_not_batch_upload(self):
        loaded = voice.load_config(self.write(self.configuration()))
        server = SimpleNamespace(config_path=self.path, host_library=None)
        with mock.patch.object(voice, "load_config", return_value=loaded), \
                mock.patch.object(voice, "tencent_credential_test",
                                  return_value={"ok": True, "message": "腾讯云连接成功。"}) as probe, \
                mock.patch.object(voice, "batch_asr_credential_test") as batch:
            result = voice.credential_test(
                {"service": "voice.asr", "config": {"asr_provider": "tencent"}}, server)
        self.assertEqual(result, {"ok": True, "message": "腾讯云连接成功。"})
        probe.assert_called_once()
        batch.assert_not_called()

    def test_missing_host_library_only_rejects_the_tencent_probe(self):
        entry = voice.load_config(self.write(self.configuration()))["asr_profiles"]["tencent"]
        result = voice.tencent_credential_test(
            entry, {}, SimpleNamespace(config_path=self.path, host_library=None))
        self.assertFalse(result["ok"])
        self.assertIn("重新安装输入法", result["message"])


class TencentPacerTest(unittest.TestCase):
    """发送节拍锚在应发时刻：完成延迟不逐包累积，落后超过一包才重排。"""

    def test_completion_delay_does_not_accumulate(self):
        scheduled = 1000.0
        # 完成晚 5 ms：下一包仍在计划时刻放行。
        following = tencent.next_send_time(scheduled, scheduled + 0.005)
        self.assertAlmostEqual(following, scheduled + tencent.CHUNK_SECONDS)
        # 连续每包晚 5 ms，计划时刻仍只按 200 ms 递增。
        completed = following - tencent.CHUNK_SECONDS + 0.005
        following = tencent.next_send_time(following, completed)
        self.assertAlmostEqual(following, scheduled + 2 * tencent.CHUNK_SECONDS)

    def test_one_chunk_late_is_caught_up(self):
        scheduled = 10.0
        completed = scheduled + tencent.CHUNK_SECONDS
        following = tencent.next_send_time(scheduled, completed)
        self.assertAlmostEqual(following, scheduled + tencent.CHUNK_SECONDS)

    def test_more_than_one_chunk_late_reanchors(self):
        scheduled = 20.0
        completed = scheduled + 3 * tencent.CHUNK_SECONDS
        following = tencent.next_send_time(scheduled, completed)
        self.assertAlmostEqual(following, completed + tencent.CHUNK_SECONDS)


if __name__ == "__main__":
    unittest.main()
