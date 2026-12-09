package app.msime.android;

import java.net.URI;
import java.net.URISyntaxException;
import java.nio.charset.CharacterCodingException;
import java.nio.charset.StandardCharsets;
import java.util.ArrayList;
import java.util.Arrays;
import java.util.List;
import org.json.JSONArray;
import org.json.JSONException;
import org.json.JSONObject;

/**
 * 腾讯云混元流式识别的薄协议分支：地址形状、消息解码和分句累积都只经共享 Rust。
 *
 * <p>这里不产生签名、不保存凭据，也不复制服务端的错误正文。共享层每次给出带签名的官方
 * {@code wss://asr.cloud.tencent.com/asr/v2/<AppID>} 地址，Java 只核对它确实是官方地址且
 * 没有任何额外请求头；解码时的 {@code segments} 是当次会话的状态，错误帧会清空它，避免把
 * 服务端拒绝前的半句当成最终结果。
 */
public final class TencentAsrCodec implements DoubaoStreamSession.Codec {
    /** 共享服务标识；不按名字判断协议，协议由 {@link #REQUEST_FORMAT} 决定。 */
    public static final String PROVIDER = "tencent";
    /** 共享层给出的请求格式。 */
    public static final String REQUEST_FORMAT = "tencent_websocket";
    /** 结束时按腾讯云文档发送的文本帧；只有发过它并收到合规 final 才算成功。 */
    static final String END_FRAME = "{\"type\":\"end\"}";
    /** 每 200 ms 一块的 16 kHz 单声道 16 位 PCM：16000 × 2 × 0.2 = 6400。 */
    public static final int CHUNK_BYTES = 6400;
    /** 单次录音上限：腾讯云只支持 5 分钟以内的 16 kHz 单声道流，正好到限也要把结束帧发出去。 */
    public static final int MAX_STREAM_MILLIS = 300_000;
    /** 300 秒按 16 kHz 单声道 16 位算出的字节数，正好是 1500 个整块，到限时不留半块。 */
    public static final long MAX_STREAM_BYTES =
        (long) WavAudio.SAMPLE_RATE * 2 * MAX_STREAM_MILLIS / 1000;
    /** 连接升级后必须在这个时间内读到 code=0 的业务握手，之后才允许发音频。 */
    static final long HANDSHAKE_TIMEOUT_MILLIS = 5_000;
    /** 明确选了腾讯云却缺三项凭据时的固定提示，不回显任何已填值。 */
    public static final String MISSING_CONFIGURATION = "腾讯云混元配置不完整，请填写 AppID、SecretID 和 SecretKey";
    /** 凭据齐全但模型名不合法时的固定提示，不回显输入。 */
    public static final String MODEL_CONFIGURATION =
        "腾讯云混元的模型名称不合法，请使用字母、数字、点、下划线或短横线";
    /** 共享校验读不出来或回了未知字段时的保守提示，不猜测是凭据还是模型。 */
    public static final String CONFIGURATION_UNAVAILABLE =
        "腾讯云混元配置不可用，请重新填写三项凭据和模型";
    /** 腾讯云在共享偏好里的两个自有字段；SecretKey 仍走 `asr_token` / `asr_tokens`。 */
    public static final String APP_ID = "tencent_app_id";
    public static final String SECRET_ID = "tencent_secret_id";
    private static final int MAX_APP_ID_BYTES = 64;
    private static final int MAX_SECRET_ID_BYTES = 256;
    /** 模型名的共享上限；非空时只允许字母、数字、点、下划线和短横线。 */
    private static final int MAX_MODEL_BYTES = 128;
    /** 目录没有给出默认模型时，设置页仍显示这一项。与共享目录的 `Hy-ASR-3.0-preview` 相同。 */
    public static final String DEFAULT_MODEL = "Hy-ASR-3.0-preview";
    /** 官方地址；签名和 AppID 由共享层追加。 */
    private static final String OFFICIAL_HOST = "asr.cloud.tencent.com";
    private static final String OFFICIAL_PATH_PREFIX = "/asr/v2/";
    /** 线上地址上限与共享运行时一致（2048 字节），超出的地址不解析。 */
    private static final int MAX_ENDPOINT_BYTES = 2048;
    /** 一条解码消息的原始上限与共享层一致；外层 JNI JSON 请求另有更大的独立上限。 */
    public static final int MAX_MESSAGE_BYTES = 1_048_576;
    /** 分句数与共享层一致；解码前先核对，避免在 JNI 里接受过大的状态。 */
    private static final int MAX_SEGMENTS = 1024;
    private static final int MAX_TEXT_LENGTH = 10_000;

    /** 已经解码出的分句；按 index 覆盖，错误帧后清空。 */
    private List<Segment> segments = List.of();

    /** 是不是腾讯云混元识别。 */
    public static boolean isProvider(String provider) {
        return PROVIDER.equals(provider);
    }

    /** 是不是腾讯云流式请求格式。 */
    public static boolean isRequestFormat(String requestFormat) {
        return REQUEST_FORMAT.equals(requestFormat);
    }

    /** 空值表示删除；非空 AppID 必须是共享上限内的纯数字。 */
    public static boolean validAppId(String value) {
        String trimmed = TextPolicy.trimUnicodeWhitespace(value);
        if (trimmed == null || trimmed.isEmpty()) return true;
        if (TextPolicy.utf8Length(trimmed) > MAX_APP_ID_BYTES) return false;
        return digits(trimmed);
    }

    /** 空值表示删除；非空 SecretID 是 ASCII 标识符，再过一遍共享凭据预检。 */
    public static boolean validSecretId(String value) {
        String trimmed = TextPolicy.trimUnicodeWhitespace(value);
        if (trimmed == null || trimmed.isEmpty()) return true;
        if (TextPolicy.utf8Length(trimmed) > MAX_SECRET_ID_BYTES) return false;
        for (int index = 0; index < trimmed.length(); index++) {
            char unit = trimmed.charAt(index);
            boolean allowed = unit >= 'A' && unit <= 'Z' || unit >= 'a' && unit <= 'z'
                || unit >= '0' && unit <= '9' || unit == '_' || unit == '-';
            if (!allowed) return false;
        }
        return VoiceProviderPolicy.validCredential(PROVIDER, trimmed);
    }

    /**
     * 设置页要显示的模型名。已经保存的非空名字原样返回；留空表示用默认模型，这时返回目录给的
     * 默认名，目录为空时返回 {@link #DEFAULT_MODEL}。不改已保存的值。
     */
    public static String displayedModel(String stored, String catalogDefault) {
        String model = TextPolicy.trimUnicodeWhitespace(stored == null ? "" : stored);
        if (model != null && !model.isEmpty()) return model;
        String fallback = TextPolicy.trimUnicodeWhitespace(catalogDefault == null ? "" : catalogDefault);
        return fallback == null || fallback.isEmpty() ? DEFAULT_MODEL : fallback;
    }

    /**
     * 空值表示用默认模型；非空时与共享 {@code valid_model} 同一规则：最多 128 个 ASCII 字节，
     * 只允许字母、数字、点、下划线和短横线。设置页存之前用它挡住会让整条腾讯云识别不可用的值，
     * 运行时仍以共享解析为准。
     */
    public static boolean validModel(String value) {
        String trimmed = TextPolicy.trimUnicodeWhitespace(value);
        if (trimmed == null || trimmed.isEmpty()) return true;
        if (TextPolicy.utf8Length(trimmed) > MAX_MODEL_BYTES) return false;
        for (int index = 0; index < trimmed.length(); index++) {
            char unit = trimmed.charAt(index);
            boolean allowed = unit >= 'A' && unit <= 'Z' || unit >= 'a' && unit <= 'z'
                || unit >= '0' && unit <= '9' || unit == '.' || unit == '_' || unit == '-';
            if (!allowed) return false;
        }
        return true;
    }

    /**
     * 设置页判断当前腾讯云配置是否齐全：三项凭据和模型都交给共享纯校验，不在 Java 复制规则。
     * 只查语法，不现签地址、不联网；运行时仍以共享解析为准。
     */
    public static boolean configured(JSONObject voice) {
        return configurationProblem(voice) == null;
    }

    /**
     * 当前腾讯云配置的固定问题文案；可用时返回 null。
     *
     * <p>凭据缺失统一提示三项凭据，模型非法单独提示模型，共享桥失败或未知字段用保守文案；
     * 任何分支都不回显已填值，也不把「语法正确但账号没开通」当成离线错误。
     */
    public static String configurationProblem(JSONObject voice) {
        JSONObject request = new JSONObject();
        try {
            request.put("app_id", field(voice, APP_ID));
            request.put("secret_id", field(voice, SECRET_ID));
            request.put("secret_key", secretKey(voice));
            request.put("model", field(voice, "asr_model"));
            JSONObject root = new JSONObject(
                NativeClient.tencentAsrConfigurationIssue(request.toString()));
            if (!JsonPolicy.strictTrue(root.opt("ok"))) return CONFIGURATION_UNAVAILABLE;
            JSONObject value = JsonPolicy.objectValue(root);
            if (value == null || !value.has("issue")) return CONFIGURATION_UNAVAILABLE;
            Object raw = value.opt("issue");
            if (raw == null || raw == JSONObject.NULL) return null;
            String issue = JsonPolicy.strictString(raw);
            if (issue == null) return CONFIGURATION_UNAVAILABLE;
            return switch (issue) {
                case "app_id", "secret_id", "secret_key" -> MISSING_CONFIGURATION;
                case "model" -> MODEL_CONFIGURATION;
                default -> CONFIGURATION_UNAVAILABLE;
            };
        } catch (JSONException | RuntimeException | LinkageError error) {
            return CONFIGURATION_UNAVAILABLE;
        }
    }

    private static String secretKey(JSONObject voice) {
        String secretKey = field(voice, "asr_token");
        if (secretKey.isEmpty()) secretKey = field(voice.optJSONObject("asr_tokens"), PROVIDER);
        return secretKey;
    }

    private static String field(JSONObject object, String key) {
        Object value = object == null ? null : object.opt(key);
        return TextPolicy.trimUnicodeWhitespace(value instanceof String text ? text : "");
    }

    /**
     * 本机能否按这个请求打开腾讯会话：服务名、请求格式、官方签名地址和空请求头缺一不可。
     * 地址只由共享层生成，这里再核对一次主机、路径和签名参数，防止配置被换成别的服务。
     */
    static boolean usable(String provider, String requestFormat, String endpoint, String[] headers) {
        if (!isProvider(provider) || !isRequestFormat(requestFormat)) return false;
        if (headers == null || headers.length != 0) return false;
        return officialSignedEndpoint(endpoint);
    }

    /** 官方基地址、数字 AppID、签名查询，且没有用户信息、端口或片段。 */
    private static boolean officialSignedEndpoint(String endpoint) {
        if (endpoint == null || endpoint.isEmpty() || TextPolicy.hasControl(endpoint)
                || !TextPolicy.validUnicode(endpoint)
                || TextPolicy.utf8Length(endpoint) > MAX_ENDPOINT_BYTES) return false;
        try {
            URI uri = new URI(endpoint);
            String path = uri.getRawPath();
            String query = uri.getRawQuery();
            return "wss".equals(uri.getScheme())
                && OFFICIAL_HOST.equals(uri.getHost())
                && uri.getPort() == -1
                && uri.getUserInfo() == null
                && uri.getFragment() == null
                && path != null && path.startsWith(OFFICIAL_PATH_PREFIX)
                && path.length() > OFFICIAL_PATH_PREFIX.length()
                && path.length() <= OFFICIAL_PATH_PREFIX.length() + 64
                && digits(path.substring(OFFICIAL_PATH_PREFIX.length()))
                && query != null && query.contains("signature=");
        } catch (URISyntaxException error) {
            return false;
        }
    }

    private static boolean digits(String value) {
        if (value.isEmpty()) return false;
        for (int index = 0; index < value.length(); index++) {
            char unit = value.charAt(index);
            if (unit < '0' || unit > '9') return false;
        }
        return true;
    }

    /** 腾讯云发送裸 PCM，不套豆包的 12 字节帧头；会话只把这当作占位，实际按原始块发送。 */
    @Override public byte[] audioFrame(int sequence, byte[] pcm, int length, boolean last) {
        return Arrays.copyOf(pcm, length);
    }

    /** 豆包那条二进制路径不会走到这里；严格 UTF-8 解不开时交给会话按协议错误结束。 */
    @Override public DoubaoStreamSession.Update decode(byte[] payload) {
        try {
            return decodeText(TextPolicy.utf8Strict(payload));
        } catch (CharacterCodingException error) {
            return null;
        }
    }

    /** 腾讯云的结果是完整 UTF-8 文本帧；分片已由会话拼好。 */
    @Override public DoubaoStreamSession.Update decodeText(String message) {
        if (message == null || message.isEmpty()
                || TextPolicy.utf8Length(message) > MAX_MESSAGE_BYTES) return null;
        try {
            JSONArray history = new JSONArray();
            for (Segment segment : segments) {
                history.put(new JSONObject().put("text", segment.text()).put("stable", segment.stable()));
            }
            String response = NativeClient.tencentAsrDecodeMessage(new JSONObject()
                .put("segments", history).put("message", message).toString());
            JSONObject root = new JSONObject(response);
            if (!JsonPolicy.strictTrue(root.opt("ok"))) return null;
            JSONObject value = JsonPolicy.objectValue(root);
            if (value == null) return null;
            Boolean handshake = JsonPolicy.strictBoolean(value.opt("handshake"));
            Boolean last = JsonPolicy.strictBoolean(value.opt("last"));
            if (handshake == null || last == null) return null;
            Long errorCode = null;
            if (value.has("error_code") && !value.isNull("error_code")) {
                errorCode = JsonPolicy.strictLong(value.opt("error_code"));
                if (errorCode == null) return null;
            }
            if (errorCode != null) {
                // 错误结束本次会话；不保留历史分句，也不把服务端文字带给用户。
                segments = List.of();
                return DoubaoStreamSession.Update.failed(VoiceFailurePolicy.tencentError(errorCode));
            }
            JSONArray decoded = value.optJSONArray("segments");
            String text = JsonPolicy.strictString(value.opt("text"));
            if (decoded == null || text == null || decoded.length() > MAX_SEGMENTS) return null;
            List<Segment> next = new ArrayList<>(decoded.length());
            int characters = 0;
            for (int index = 0; index < decoded.length(); index++) {
                JSONObject entry = decoded.optJSONObject(index);
                if (entry == null) return null;
                String piece = JsonPolicy.strictString(entry.opt("text"));
                Boolean stable = JsonPolicy.strictBoolean(entry.opt("stable"));
                if (piece == null || stable == null || piece.indexOf('\0') >= 0) return null;
                characters += piece.codePointCount(0, piece.length());
                if (characters > MAX_TEXT_LENGTH) return null;
                next.add(new Segment(piece, stable));
            }
            segments = List.copyOf(next);
            return new DoubaoStreamSession.Update(text, last, null, handshake);
        } catch (JSONException | IllegalArgumentException error) {
            // 解不开的响应按协议错误处理，不把原文放进异常或日志。
            return null;
        }
    }

    /** 腾讯云结束识别的文本帧；只有主动发出它才允许把结果当最终结果。 */
    @Override public byte[] endFrame() {
        return END_FRAME.getBytes(StandardCharsets.UTF_8);
    }

    /** 一帧已解码的分句。 */
    private record Segment(String text, boolean stable) {}
}
