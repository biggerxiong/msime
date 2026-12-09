//! 腾讯云混元流式语音识别（`Hy-ASR-3.0-preview`）的签名地址与消息解码。
//!
//! 地址签名由 `AppID`、`SecretID`、`SecretKey` 与一组查询参数算出，服务端按同样的原文核对，
//! 所以 `HMAC-SHA1`、查询串顺序和百分号编码都在这里固定下来，宿主只拿最终地址。
//! 签名和音频只能发往腾讯云官方地址：`endpoint` 参数只接受空或官方基地址，其余主机、路径、
//! 端口、查询、用户信息和片段一律拒绝。解码器按句 `index` 幂等拼接，稳态句不会被迟到的
//! 中间结果覆盖。

use hmac::{Hmac, KeyInit, Mac};
use serde_json::Value;
use sha1::Sha1;
use std::collections::BTreeMap;

/// 腾讯云流式识别默认地址。
pub const DEFAULT_ENDPOINT: &str = "wss://asr.cloud.tencent.com/asr/v2";
/// 默认模型：混元流式识别。
pub const DEFAULT_MODEL: &str = "Hy-ASR-3.0-preview";
/// 结束一帧音频的标记，服务端收到后给出最终结果。
pub const END_FRAME: &str = r#"{"type":"end"}"#;
/// 单次录音最长秒数；超过后服务端会断开。
pub const MAX_STREAM_SECONDS: u32 = 300;

/// 签名地址的有效期：只用于建立一次连接，不应缓存复用。
const URL_LIFETIME_SECONDS: u64 = 300;
/// 官方基地址只额外接受一个末尾斜杠，其他形式都不是腾讯云。
const DEFAULT_ENDPOINT_WITH_SLASH: &str = "wss://asr.cloud.tencent.com/asr/v2/";
/// 一次解码最多携带的分句数，与输入消息一样先检查再克隆。
const MAX_SEGMENTS: usize = 1024;
/// 全部分句合计的最大字符数。
const MAX_TEXT_CHARS: usize = 10_000;
/// 单帧消息的最大字节数。
const MAX_MESSAGE_BYTES: usize = 1_048_576;

/// `SecretKey` 的共享校验：先 `trim`，满足凭据的通用可用性（有界、单行、不是掩码占位）且为 ASCII。
pub fn valid_secret_key(value: &str) -> bool {
    msime_client_core::preferences::valid_tencent_secret_key(value, false)
}

/// 腾讯云模型名的共享校验：`trim` 后空表示回退默认模型；否则最多 128 个 ASCII 字节，
/// 只允许字母、数字、点、下划线和短横线。语法正确不代表账号已开通这个模型。
pub fn valid_model(value: &str) -> bool {
    msime_client_core::preferences::valid_tencent_model(value)
}

/// 腾讯云配置的纯校验：按 AppID、SecretID、SecretKey、模型的顺序返回第一个问题，
/// 全部可用时返回 `None`。只检查语法，不发请求、不签名、不判断账号是否开通模型。
pub fn configuration_issue(
    app_id: &str,
    secret_id: &str,
    secret_key: &str,
    model: &str,
) -> Option<&'static str> {
    let app_id = app_id.trim();
    if !msime_client_core::preferences::valid_tencent_app_id(app_id, false) {
        return Some("app_id");
    }
    let secret_id = secret_id.trim();
    if !msime_client_core::preferences::valid_tencent_secret_id(secret_id, false) {
        return Some("secret_id");
    }
    let secret_key = secret_key.trim();
    if !valid_secret_key(secret_key) {
        return Some("secret_key");
    }
    if !valid_model(model) {
        return Some("model");
    }
    None
}

/// `RFC 2104` 的 HMAC-SHA1，块大小 64 字节；密钥更长时由实现先取它的 SHA-1。
fn hmac_sha1(key: &[u8], message: &[u8]) -> [u8; 20] {
    let mut mac = Hmac::<Sha1>::new_from_slice(key).expect("HMAC accepts any key length");
    mac.update(message);
    let digest = mac.finalize().into_bytes();
    let mut output = [0u8; 20];
    output.copy_from_slice(&digest);
    output
}

/// 查询参数值的百分号编码：只保留 `RFC 3986` 的 unreserved 字符，其余字节写成大写 `%XX`。
pub fn percent_encode_query_value(input: &str) -> String {
    let mut encoded = String::with_capacity(input.len());
    for byte in input.bytes() {
        if byte.is_ascii_alphanumeric() || matches!(byte, b'-' | b'_' | b'.' | b'~') {
            encoded.push(byte as char);
        } else {
            encoded.push_str(&format!("%{byte:02X}"));
        }
    }
    encoded
}

/// 生成签名地址所需的全部输入；测试向量可以直接填固定时间与 `nonce`。
pub struct SignedUrlParams<'a> {
    pub endpoint: &'a str,
    pub app_id: &'a str,
    pub secret_id: &'a str,
    pub secret_key: &'a str,
    pub model: &'a str,
    pub enable_itn: bool,
    pub enable_punc: bool,
    pub timestamp: u64,
    pub expired: u64,
    pub nonce: u64,
    pub voice_id: &'a str,
}

/// 按腾讯云文档的规则拼出带 `signature` 的 `wss` 地址；任何一项不合法都返回 `None`，不回显输入。
pub fn signed_websocket_url(params: &SignedUrlParams<'_>) -> Option<String> {
    use base64::Engine as _;

    let endpoint = params.endpoint;
    if !(endpoint.is_empty()
        || endpoint == DEFAULT_ENDPOINT
        || endpoint == DEFAULT_ENDPOINT_WITH_SLASH)
    {
        return None;
    }
    let app_id = params.app_id.trim();
    let secret_id = params.secret_id.trim();
    let secret_key = params.secret_key.trim();
    if configuration_issue(app_id, secret_id, secret_key, params.model).is_some() {
        return None;
    }
    let model = match params.model.trim() {
        "" => DEFAULT_MODEL,
        value => value,
    };
    let voice_id = params.voice_id.trim();
    if voice_id.is_empty()
        || voice_id.len() > 128
        || !voice_id
            .bytes()
            .all(|byte| byte.is_ascii_alphanumeric() || matches!(byte, b'-' | b'_'))
    {
        return None;
    }
    if params.expired <= params.timestamp
        || params.expired - params.timestamp > URL_LIFETIME_SECONDS
        || params.nonce == 0
        || params.nonce > 9_999_999_999
    {
        return None;
    }

    // 主机和路径固定为官方基地址，只把 `AppID` 拼在最后，用户给的 `endpoint` 不参与签名和连接。
    let url = reqwest::Url::parse(DEFAULT_ENDPOINT).ok()?;
    let host = url.host_str()?;
    let path = url.path().trim_end_matches('/');
    let full_path = format!("{path}/{app_id}");

    let mut values: BTreeMap<&str, String> = BTreeMap::new();
    values.insert("engine_model_type", model.to_owned());
    values.insert("expired", params.expired.to_string());
    values.insert("needvad", "1".into());
    values.insert("nonce", params.nonce.to_string());
    values.insert("secretid", secret_id.to_owned());
    values.insert("timestamp", params.timestamp.to_string());
    values.insert("voice_format", "1".into());
    values.insert("voice_id", voice_id.to_owned());
    // 混元预览版不接受普通话引擎专有的 `filter_punc` / `convert_num_mode`，带上会以 4001
    // 拒绝整次握手。不传时服务端默认就是智能数字转换并保留句末句号。`16k_zh` 与
    // `16k_zh_en` 仍按开关传递。`needvad` 没有这条约束，各模型都传。
    if model != DEFAULT_MODEL {
        values.insert(
            "convert_num_mode",
            if params.enable_itn { "1" } else { "0" }.into(),
        );
        values.insert(
            "filter_punc",
            if params.enable_punc { "0" } else { "1" }.into(),
        );
    }
    let query = values
        .iter()
        .map(|(key, value)| format!("{key}={value}"))
        .collect::<Vec<_>>()
        .join("&");
    let signed = format!("{host}{full_path}?{query}");
    let signature = base64::engine::general_purpose::STANDARD
        .encode(hmac_sha1(secret_key.as_bytes(), signed.as_bytes()));
    let encoded_signature = percent_encode_query_value(&signature);
    Some(format!(
        "wss://{host}{full_path}?{query}&signature={encoded_signature}"
    ))
}

/// 用当前时间生成五分钟有效的签名地址；`nonce` 取自同一个 UUID，最多 10 位数字。
///
/// 宿主必须在每次开始识别时重新调用，不能缓存地址：签名过期后服务端会拒绝连接。
pub fn signed_websocket_url_now(
    endpoint: &str,
    app_id: &str,
    secret_id: &str,
    secret_key: &str,
    model: &str,
    enable_itn: bool,
    enable_punc: bool,
) -> Option<String> {
    let timestamp = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .ok()?
        .as_secs();
    let expired = timestamp.checked_add(URL_LIFETIME_SECONDS)?;
    let uuid = uuid::Uuid::new_v4();
    let voice_id = uuid.to_string();
    let nonce = ((uuid.as_u128() as u64) % 9_000_000_000) + 1;
    signed_websocket_url(&SignedUrlParams {
        endpoint,
        app_id,
        secret_id,
        secret_key,
        model,
        enable_itn,
        enable_punc,
        timestamp,
        expired,
        nonce,
        voice_id: &voice_id,
    })
}

/// 一句已解码的文字；`stable` 表示服务端已用 `slice_type=2` 定稿。
#[derive(Clone, Debug, Default, PartialEq, Eq, serde::Serialize, serde::Deserialize)]
pub struct Segment {
    #[serde(default)]
    pub text: String,
    #[serde(default)]
    pub stable: bool,
}

/// 一帧消息解码后的状态；`segments` 是已按句拼接的结果，`text` 是它们的连接。
#[derive(Clone, Debug, PartialEq, Eq, serde::Serialize)]
pub struct DecodedMessage {
    pub handshake: bool,
    pub last: bool,
    pub error_code: Option<i64>,
    pub segments: Vec<Segment>,
    pub text: String,
}

/// 历史分句先按数组长度和合计字符数检查，避免在克隆前接受超限状态。
fn history_is_valid(segments: &[Segment]) -> bool {
    if segments.len() > MAX_SEGMENTS {
        return false;
    }
    let mut characters = 0usize;
    for segment in segments {
        if segment.text.contains('\0') {
            return false;
        }
        characters = match characters.checked_add(segment.text.chars().count()) {
            Some(characters) => characters,
            None => return false,
        };
        if characters > MAX_TEXT_CHARS {
            return false;
        }
    }
    true
}

fn concatenate(segments: &[Segment]) -> String {
    segments
        .iter()
        .map(|segment| segment.text.as_str())
        .collect()
}

/// 解码一帧腾讯云流式识别消息；`segments` 是上一条消息解出的分句，按 `index` 幂等覆盖拼接。
///
/// 错误帧返回 `error_code` 与空的分句（不回传历史转写）；`code=0` 且没有 `result` 的帧是业务
/// 握手，`final=1` 可以不带结果。`slice_type` 只接受 `0`、`1`、`2`，迟到的 `0`/`1` 不会覆盖
/// 已定稿的句子，空的中间结果也不会抹掉已有文字。
pub fn decode_message(segments: &[Segment], message: &str) -> Result<DecodedMessage, &'static str> {
    if message.len() > MAX_MESSAGE_BYTES || !history_is_valid(segments) {
        return Err("Tencent ASR message exceeds bound");
    }
    let body: Value = serde_json::from_str(message).map_err(|_| "invalid Tencent ASR message")?;
    if !body.is_object() {
        return Err("invalid Tencent ASR message");
    }
    let code = body
        .get("code")
        .and_then(Value::as_i64)
        .ok_or("missing Tencent ASR code")?;
    if code != 0 {
        return Ok(DecodedMessage {
            handshake: false,
            last: true,
            error_code: Some(code),
            segments: Vec::new(),
            text: String::new(),
        });
    }
    let final_flag = match body.get("final") {
        None => false,
        Some(value) => match value.as_i64() {
            Some(1) => true,
            Some(0) => false,
            _ => return Err("invalid Tencent ASR final flag"),
        },
    };
    if let Some(result) = body.get("result").filter(|value| !value.is_null()) {
        let result = result.as_object().ok_or("invalid Tencent ASR message")?;
        let raw_index = result
            .get("index")
            .and_then(Value::as_u64)
            .ok_or("missing Tencent ASR index")?;
        // 先做 `usize` 转换再查上限，32 位宿主上的超大 `index` 不会被截断成合法槽位。
        let index =
            usize::try_from(raw_index).map_err(|_| "Tencent ASR segment index out of range")?;
        if index >= MAX_SEGMENTS {
            return Err("Tencent ASR segment index out of range");
        }
        let stable = match result
            .get("slice_type")
            .and_then(Value::as_i64)
            .ok_or("missing Tencent ASR slice_type")?
        {
            0 | 1 => false,
            2 => true,
            _ => return Err("invalid Tencent ASR slice_type"),
        };
        let voice_text = result
            .get("voice_text_str")
            .and_then(Value::as_str)
            .ok_or("missing Tencent ASR voice_text_str")?;
        if !msime_client_core::is_bounded_chars_without_nul(voice_text, MAX_TEXT_CHARS)
            || voice_text.contains('\0')
        {
            return Err("invalid Tencent ASR voice_text_str");
        }
        let mut next = segments.to_vec();
        if index >= next.len() {
            next.resize_with(index + 1, Segment::default);
        }
        let current = &next[index];
        // 稳态句不再接受迟到的中间结果；任何空文本也不能把已有文字抹掉，包括重复投递的
        // `slice_type=2` 空稳态帧。
        let keeps_existing = voice_text.is_empty() && !current.text.is_empty();
        let update = !keeps_existing && (stable || !current.stable);
        if update {
            next[index] = Segment {
                text: voice_text.to_owned(),
                stable,
            };
        }
        if !history_is_valid(&next) {
            return Err("Tencent ASR message exceeds bound");
        }
        return Ok(DecodedMessage {
            handshake: false,
            last: final_flag,
            error_code: None,
            text: concatenate(&next),
            segments: next,
        });
    }
    Ok(DecodedMessage {
        handshake: !final_flag,
        last: final_flag,
        error_code: None,
        text: concatenate(segments),
        segments: segments.to_vec(),
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    use base64::Engine as _;

    /// 腾讯云文档示例在仓库里按凭据脱敏保存，只作为 HMAC 输入的回归向量；它不能证明签名
    /// 原文与线上服务一致，因此下面另有一条 RFC 2202 的独立已知答案。
    const REDACTED_DOCUMENT_SIGNATURE_TEXT: &str = "asr.cloud.tencent.com/asr/v2/125922***?engine_model_type=16k_zh&expired=1673494772&needvad=1&nonce=1673408372&secretid=*****Qq1zhZMN8dv0******&timestamp=1673408372&voice_format=1&voice_id=c64385ee-3e5c-4fc5-bbfd-7c71addb35b0";
    const REDACTED_DOCUMENT_SECRET_KEY: &str = "*****SkqpeHgqmSz*****";

    #[test]
    fn model_and_configuration_issues_are_syntax_only() {
        assert!(valid_model(""));
        assert!(valid_model("  "));
        assert!(valid_model("Hy-ASR-3.0-preview"));
        assert!(valid_model("16k_zh_en"));
        assert!(valid_model("future.model-v2"));
        assert!(!valid_model("bad model"));
        assert!(!valid_model("模型"));
        assert!(!valid_model("bad/model"));
        assert!(!valid_model(&"x".repeat(129)));

        let app_id = "1259220000";
        let secret_id = "AKIDsynthetic_Secret-Id";
        let secret_key = "syntheticSecretKey";
        assert_eq!(configuration_issue(app_id, secret_id, secret_key, ""), None);
        assert_eq!(
            configuration_issue(app_id, secret_id, secret_key, "Hy-ASR-3.0-preview"),
            None
        );
        assert_eq!(
            configuration_issue("", secret_id, secret_key, ""),
            Some("app_id")
        );
        assert_eq!(
            configuration_issue("AKID1259220000", secret_id, secret_key, ""),
            Some("app_id")
        );
        assert_eq!(
            configuration_issue(app_id, "id/value", secret_key, ""),
            Some("secret_id")
        );
        assert_eq!(
            configuration_issue(app_id, secret_id, "密钥", ""),
            Some("secret_key")
        );
        assert_eq!(
            configuration_issue(app_id, secret_id, secret_key, "bad model"),
            Some("model")
        );
        // 优先返回最前面的问题：凭据不全时不会先报模型。
        assert_eq!(configuration_issue("", "", "", "bad model"), Some("app_id"));
        // 语法正确的未知模型仍然可用；是否开通只能由探测结果回答。
        assert_eq!(
            configuration_issue(app_id, secret_id, secret_key, "future-model"),
            None
        );
    }

    #[test]
    fn redacted_document_signature_vector_matches() {
        let digest = hmac_sha1(
            REDACTED_DOCUMENT_SECRET_KEY.as_bytes(),
            REDACTED_DOCUMENT_SIGNATURE_TEXT.as_bytes(),
        );
        let encoded = base64::engine::general_purpose::STANDARD.encode(digest);
        assert_eq!(encoded, "G8jDQBRg1JfeBi/YnTjyjekxfDA=");
        assert_eq!(
            percent_encode_query_value(&encoded),
            "G8jDQBRg1JfeBi%2FYnTjyjekxfDA%3D"
        );
    }

    /// RFC 2202 的 HMAC-SHA1 测试向量，独立验证 `hmac_sha1` 的算法实现；
    /// 上面的文档示例被脱敏，不能单独证明签名算法正确。
    #[test]
    fn hmac_sha1_matches_rfc_2202() {
        let digest = hmac_sha1(b"Jefe", b"what do ya want for nothing?");
        assert_eq!(
            digest,
            [
                0xef, 0xfc, 0xdf, 0x6a, 0xe5, 0xeb, 0x2f, 0xa2, 0xd2, 0x74, 0x16, 0xd5, 0xf1, 0x84,
                0xdf, 0x9c, 0x25, 0x9a, 0x7c, 0x79,
            ]
        );
        assert_eq!(
            base64::engine::general_purpose::STANDARD.encode(digest),
            "7/zfauXrL6LSdBbV8YTfnCWafHk="
        );
    }

    #[test]
    fn hexadecimal_digits_and_reserved_bytes_are_encoded() {
        assert_eq!(
            percent_encode_query_value("ABZabz019-_.~+/="),
            "ABZabz019-_.~%2B%2F%3D"
        );
        assert_eq!(percent_encode_query_value("汉字"), "%E6%B1%89%E5%AD%97");
    }

    #[test]
    fn signed_url_is_pinned_to_the_official_host_and_path() {
        let url = signed_websocket_url(&SignedUrlParams {
            endpoint: DEFAULT_ENDPOINT,
            app_id: "1259220000",
            secret_id: "AKIDsynthetic_Secret-Id",
            secret_key: "syntheticSecretKey",
            model: "Hy-ASR-3.0-preview",
            enable_itn: true,
            enable_punc: true,
            timestamp: 1_700_000_000,
            expired: 1_700_000_300,
            nonce: 4_294_967_295,
            voice_id: "c64385ee-3e5c-4fc5-bbfd-7c71addb35b0",
        })
        .unwrap();
        assert!(url.starts_with(
            "wss://asr.cloud.tencent.com/asr/v2/1259220000?engine_model_type=Hy-ASR-3.0-preview&expired=1700000300&needvad=1&nonce=4294967295&secretid=AKIDsynthetic_Secret-Id&timestamp=1700000000&voice_format=1&voice_id=c64385ee-3e5c-4fc5-bbfd-7c71addb35b0&signature="
        ));
        assert!(!url.contains("convert_num_mode="));
        assert!(!url.contains("filter_punc="));

        let signed = "asr.cloud.tencent.com/asr/v2/1259220000?engine_model_type=Hy-ASR-3.0-preview&expired=1700000300&needvad=1&nonce=4294967295&secretid=AKIDsynthetic_Secret-Id&timestamp=1700000000&voice_format=1&voice_id=c64385ee-3e5c-4fc5-bbfd-7c71addb35b0";
        let signature = base64::engine::general_purpose::STANDARD
            .encode(hmac_sha1(b"syntheticSecretKey", signed.as_bytes()));
        assert!(url.ends_with(&format!(
            "&signature={}",
            percent_encode_query_value(&signature)
        )));
        assert!(!url.contains('+'));
        let parsed = reqwest::Url::parse(&url).unwrap();
        let keys: Vec<String> = parsed
            .query_pairs()
            .map(|(key, _)| key.into_owned())
            .collect();
        assert_eq!(
            keys,
            [
                "engine_model_type",
                "expired",
                "needvad",
                "nonce",
                "secretid",
                "timestamp",
                "voice_format",
                "voice_id",
                "signature",
            ]
        );
        assert_eq!(parsed.path(), "/asr/v2/1259220000");

        // 空地址、官方基地址和一个末尾斜杠等价，且都不接受用户自带的主机或路径。
        let with = |endpoint: &str| {
            signed_websocket_url(&SignedUrlParams {
                endpoint,
                app_id: "1259220000",
                secret_id: "AKIDsynthetic_Secret-Id",
                secret_key: "syntheticSecretKey",
                model: "",
                enable_itn: true,
                enable_punc: true,
                timestamp: 1_700_000_000,
                expired: 1_700_000_300,
                nonce: 1,
                voice_id: "voice-id",
            })
        };
        assert_eq!(with(""), with(DEFAULT_ENDPOINT));
        assert_eq!(with(DEFAULT_ENDPOINT), with(DEFAULT_ENDPOINT_WITH_SLASH));
        for endpoint in [
            "wss://evil.example/asr/v2",
            "wss://asr.cloud.tencent.com/asr/v2/1259220000",
            "wss://asr.cloud.tencent.com/asr/v2?x=1",
            "wss://asr.cloud.tencent.com/asr/v2#fragment",
            "wss://user:pass@asr.cloud.tencent.com/asr/v2",
            "wss://asr.cloud.tencent.com:8443/asr/v2",
            "ws://asr.cloud.tencent.com/asr/v2",
            "wss://asr.cloud.tencent.com/asr/v2//",
            " wss://asr.cloud.tencent.com/asr/v2 ",
        ] {
            assert!(with(endpoint).is_none(), "{endpoint}");
        }
    }

    #[test]
    fn signed_url_rejects_invalid_credentials_and_lifetimes() {
        fn signed_with(overrides: impl FnOnce(&mut SignedUrlParams<'_>)) -> Option<String> {
            let mut params = SignedUrlParams {
                endpoint: "",
                app_id: "1259220000",
                secret_id: "AKIDsynthetic_Secret-Id",
                secret_key: "syntheticSecretKey",
                model: "Hy-ASR-3.0-preview",
                enable_itn: true,
                enable_punc: true,
                timestamp: 1_700_000_000,
                expired: 1_700_000_300,
                nonce: 1,
                voice_id: "voice-id",
            };
            overrides(&mut params);
            signed_websocket_url(&params)
        }
        assert!(signed_with(|_| {}).is_some());
        assert!(signed_with(|p| p.app_id = "AKID1259220000").is_none());
        assert!(signed_with(|p| p.app_id = "1259 220000").is_none());
        assert!(signed_with(|p| p.app_id = "").is_none());
        assert!(signed_with(|p| p.secret_id = "id&value").is_none());
        assert!(signed_with(|p| p.secret_id = "id/value").is_none());
        assert!(signed_with(|p| p.secret_id = "").is_none());
        assert!(signed_with(|p| p.secret_key = "***").is_none());
        assert!(signed_with(|p| p.secret_key = "密钥").is_none());
        assert!(signed_with(|p| p.model = "bad model").is_none());
        assert!(signed_with(|p| p.voice_id = "voice/id").is_none());
        assert!(signed_with(|p| p.voice_id = "").is_none());
        assert!(signed_with(|p| p.expired = p.timestamp).is_none());
        assert!(signed_with(|p| p.expired = p.timestamp + 301).is_none());
        assert!(signed_with(|p| p.nonce = 0).is_none());
        assert!(signed_with(|p| p.nonce = 10_000_000_000).is_none());
        // 空模型回落到默认模型，不自动换成候选里的其他模型。
        let defaults = signed_with(|p| p.model = "").unwrap();
        assert!(defaults.contains("engine_model_type=Hy-ASR-3.0-preview"));
        assert!(!defaults.contains("convert_num_mode="));
        assert!(!defaults.contains("filter_punc="));
        for model in ["16k_zh_en", "16k_zh"] {
            let url = signed_with(|p| {
                p.model = model;
                p.enable_itn = false;
                p.enable_punc = false;
            })
            .unwrap();
            assert!(url.contains(&format!("engine_model_type={model}")));
            assert!(url.contains("convert_num_mode=0"));
            assert!(url.contains("filter_punc=1"));
        }
    }

    #[test]
    fn signed_url_now_expires_in_five_minutes_and_uses_a_fresh_voice_id() {
        let first = signed_websocket_url_now(
            "",
            "1259220000",
            "AKIDsynthetic_Secret-Id",
            "syntheticSecretKey",
            "",
            true,
            true,
        )
        .unwrap();
        let second = signed_websocket_url_now(
            "",
            "1259220000",
            "AKIDsynthetic_Secret-Id",
            "syntheticSecretKey",
            "",
            true,
            true,
        )
        .unwrap();
        let first = reqwest::Url::parse(&first).unwrap();
        let second = reqwest::Url::parse(&second).unwrap();
        let timestamp: u64 = first
            .query_pairs()
            .find(|(key, _)| key == "timestamp")
            .unwrap()
            .1
            .parse()
            .unwrap();
        let expired: u64 = first
            .query_pairs()
            .find(|(key, _)| key == "expired")
            .unwrap()
            .1
            .parse()
            .unwrap();
        assert_eq!(expired - timestamp, 300);
        assert!(first.query_pairs().any(|(key, _)| key == "signature"));
        assert_ne!(
            first
                .query_pairs()
                .find(|(key, _)| key == "voice_id")
                .unwrap()
                .1,
            second
                .query_pairs()
                .find(|(key, _)| key == "voice_id")
                .unwrap()
                .1
        );
    }

    fn segment(text: &str, stable: bool) -> Segment {
        Segment {
            text: text.into(),
            stable,
        }
    }

    fn frame(index: u64, text: &str, slice_type: u8, last: bool) -> String {
        format!(
            r#"{{"code":0,"final":{},"result":{{"index":{index},"slice_type":{slice_type},"voice_text_str":"{text}"}}}}"#,
            u8::from(last)
        )
    }

    #[test]
    fn decode_message_stitches_segments_by_index() {
        let handshake =
            decode_message(&[], r#"{"code":0,"message":"success","voice_id":"v"}"#).unwrap();
        assert!(handshake.handshake);
        assert!(!handshake.last);
        assert!(handshake.segments.is_empty());
        assert_eq!(handshake.text, "");

        // 同一句的中间结果先出现，再用稳态结果覆盖。
        let first = decode_message(&handshake.segments, &frame(0, "你", 1, false)).unwrap();
        assert!(!first.handshake && !first.last);
        assert_eq!(first.segments, [segment("你", false)]);
        let refined = decode_message(&first.segments, &frame(0, "你好", 1, false)).unwrap();
        assert_eq!(refined.segments, [segment("你好", false)]);
        let stable = decode_message(&refined.segments, &frame(0, "你好。", 2, false)).unwrap();
        assert_eq!(stable.segments, [segment("你好。", true)]);
        assert_eq!(stable.text, "你好。");

        // 迟到的中间结果不能覆盖稳态句，空的中间结果也不抹掉已有文字。
        let late = decode_message(&stable.segments, &frame(0, "您好", 1, false)).unwrap();
        assert_eq!(late.segments, stable.segments);
        let empty = decode_message(&stable.segments, &frame(0, "", 1, false)).unwrap();
        assert_eq!(empty.segments, stable.segments);
        let partial = decode_message(&[], &frame(0, "你", 1, false)).unwrap();
        let still = decode_message(&partial.segments, &frame(0, "", 1, false)).unwrap();
        assert_eq!(still.segments, partial.segments);

        // 稳态帧重复到达是幂等的。
        let repeated = decode_message(&stable.segments, &frame(0, "你好。", 2, false)).unwrap();
        assert_eq!(repeated.segments, stable.segments);
        // 空的稳态帧也不能把已定稿的句子抹掉。
        let empty_stable = decode_message(&stable.segments, &frame(0, "", 2, false)).unwrap();
        assert_eq!(empty_stable.segments, stable.segments);
        assert_eq!(empty_stable.text, "你好。");

        // 后到的第 1 句补在第二槽位，多句按 index 顺序拼接。
        let second = decode_message(&stable.segments, &frame(1, "世界", 1, false)).unwrap();
        assert_eq!(
            second.segments,
            [segment("你好。", true), segment("世界", false)]
        );
        assert_eq!(second.text, "你好。世界");
        let earlier = decode_message(&second.segments, &frame(0, "您好", 2, false)).unwrap();
        assert_eq!(
            earlier.segments,
            [segment("您好", true), segment("世界", false)]
        );
        assert_eq!(earlier.text, "您好世界");

        // `final=1` 带结果时先更新最后一句再结束。
        let last = decode_message(&earlier.segments, &frame(1, "世界。", 2, true)).unwrap();
        assert!(last.last && !last.handshake);
        assert_eq!(
            last.segments,
            [segment("您好", true), segment("世界。", true)]
        );
        assert_eq!(last.text, "您好世界。");

        // `final=1` 不带结果也保留已有分句，不丢尾句。
        let final_only = decode_message(&last.segments, r#"{"code":0,"final":1}"#).unwrap();
        assert!(final_only.last && !final_only.handshake);
        assert_eq!(final_only.segments, last.segments);
        assert_eq!(final_only.text, "您好世界。");
    }

    #[test]
    fn decode_message_reports_errors_without_transcript_history() {
        let history = vec![segment("你好", true)];
        let error = decode_message(&history, r#"{"code":4002,"message":"auth failed"}"#).unwrap();
        assert!(!error.handshake && error.last);
        assert_eq!(error.error_code, Some(4002));
        assert!(error.segments.is_empty());
        assert_eq!(error.text, "");

        // 零 code、无结果、无 final 是有效握手，保留历史。
        let business = decode_message(&history, r#"{"code":0}"#).unwrap();
        assert!(business.handshake && !business.last);
        assert_eq!(business.error_code, None);
        assert_eq!(business.segments, history);
        assert_eq!(business.text, "你好");
    }

    #[test]
    fn decode_message_rejects_invalid_frames_and_bounds() {
        let history = vec![segment("你好", true)];
        for message in [
            "not json",
            "[]",
            r#"{"final":0}"#,
            r#"{"code":"0"}"#,
            r#"{"code":0,"final":2}"#,
            r#"{"code":0,"result":[]}"#,
            r#"{"code":0,"result":{}}"#,
            r#"{"code":0,"result":{"index":0,"voice_text_str":"x"}}"#,
            r#"{"code":0,"result":{"index":0,"slice_type":3,"voice_text_str":"x"}}"#,
            r#"{"code":0,"result":{"index":1024,"slice_type":2,"voice_text_str":"x"}}"#,
            r#"{"code":0,"result":{"index":18446744073709551615,"slice_type":2,"voice_text_str":"x"}}"#,
            r#"{"code":0,"result":{"index":0,"slice_type":2}}"#,
            r#"{"code":0,"result":{"index":0,"slice_type":2,"voice_text_str":"a\u0000b"}}"#,
        ] {
            assert!(decode_message(&history, message).is_err(), "{message}");
        }

        let too_long = "x".repeat(MAX_MESSAGE_BYTES + 1);
        assert_eq!(
            decode_message(&history, &too_long),
            Err("Tencent ASR message exceeds bound")
        );
        assert_eq!(
            decode_message(&vec![Segment::default(); MAX_SEGMENTS + 1], r#"{"code":0}"#),
            Err("Tencent ASR message exceeds bound")
        );
        // 历史在克隆前就按合计字符数和 NUL 校验。
        let oversized_history = vec![segment(&"x".repeat(MAX_TEXT_CHARS + 1), false)];
        assert_eq!(
            decode_message(&oversized_history, r#"{"code":0}"#),
            Err("Tencent ASR message exceeds bound")
        );
        let nul_history = vec![segment("a\0b", false)];
        assert_eq!(
            decode_message(&nul_history, r#"{"code":0}"#),
            Err("Tencent ASR message exceeds bound")
        );

        // 历史加新句超过合计上限时拒绝整帧。
        let nearly_full = vec![segment(&"x".repeat(MAX_TEXT_CHARS), false)];
        assert_eq!(
            decode_message(&nearly_full, &frame(1, "ab", 2, false)),
            Err("Tencent ASR message exceeds bound")
        );
        // 单句超过字符上限。
        assert!(decode_message(&[], &frame(0, &"x".repeat(MAX_TEXT_CHARS + 1), 2, false)).is_err());
        // 分句按 index 稀疏排布时保留空槽位。
        let sparse = decode_message(&[], &frame(3, "末尾", 2, true)).unwrap();
        assert_eq!(sparse.segments.len(), 4);
        assert!(sparse.segments[0].text.is_empty());
        assert_eq!(sparse.text, "末尾");
    }
}
