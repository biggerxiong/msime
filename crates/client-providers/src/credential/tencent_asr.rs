//! 腾讯云混元流式识别的凭据探测：先读业务握手，再发合成静音，不录音、不回显识别结果。
use crate::credential::probe::ProbeResult;
use crate::voice::tencent_asr::{
    decode_message, signed_websocket_url_now, DEFAULT_ENDPOINT, DEFAULT_MODEL, END_FRAME,
};
use futures_util::{SinkExt, StreamExt};
use serde_json::Value;
use std::time::Duration;
use tokio::io::{AsyncRead, AsyncWrite};
use tokio_tungstenite::{
    tungstenite::{client::IntoClientRequest, protocol::WebSocketConfig, Message},
    WebSocketStream,
};

const MAX_BYTES: usize = 1_048_576;
const MAX_MESSAGES: usize = 64;
const TOTAL_TIMEOUT: Duration = Duration::from_secs(15);
/// 建连后必须在这个时间内读到业务握手，之后才允许发送音频。
const HANDSHAKE_TIMEOUT: Duration = Duration::from_secs(5);

/// 凭据探测只保留签名后的地址；签名里已带 `SecretID`，所以有意不实现 `Debug`。
pub struct ProbeRequest {
    pub endpoint: String,
}

/// 测试没通过的原因，只到设置页能说清该改哪一项的粒度：握手的 HTTP 状态码和错误帧里的数字错误码可以给用户看，服务端的错误文字不给。
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum Failure {
    /// 握手没有升级成 WebSocket，服务端回了这个 HTTP 状态码。
    Rejected(u16),
    /// 连上之后服务端报错：错误帧带它的错误码。
    Service(Option<i64>),
    /// 地址解析、TCP、TLS 失败，或者在最终结果之前连接断了。
    Connection,
    /// 超过五秒没握手成功，或者十五秒内没等到最终结果。
    Timeout,
    /// 结果帧里不是 JSON 对象，或者在帧数、字节数上限内没等到能解开的最终结果。
    InvalidResponse,
}

pub trait Transport {
    /// `Ok` 要求先收到业务握手，再拿到有效的最终识别结果，只有连接成功不算。
    fn probe(&self, request: &ProbeRequest) -> Result<(), Failure>;
}

pub struct WebSocketTransport;

impl Transport for WebSocketTransport {
    fn probe(&self, request: &ProbeRequest) -> Result<(), Failure> {
        // 在桌面端的阻塞工作线程上调用，不占用界面执行器。
        let Ok(runtime) = tokio::runtime::Builder::new_current_thread()
            .enable_all()
            .build()
        else {
            return Err(Failure::Connection);
        };
        let result = runtime.block_on(async {
            tokio::time::timeout(TOTAL_TIMEOUT, connect_and_probe(request))
                .await
                .unwrap_or(Err(Failure::Timeout))
        });
        // DNS 可能走阻塞解析，截止时间已过就不再等运行时析构。
        runtime.shutdown_timeout(Duration::ZERO);
        result
    }
}

fn socket_config() -> WebSocketConfig {
    WebSocketConfig::default()
        .max_message_size(Some(MAX_BYTES))
        .max_frame_size(Some(MAX_BYTES))
}

async fn connect_and_probe(probe: &ProbeRequest) -> Result<(), Failure> {
    let Ok(request) = probe.endpoint.as_str().into_client_request() else {
        return Err(Failure::Connection);
    };
    // 与上游默认实现相同，只信任内置 Mozilla 根证书，不使用系统根证书或自定义校验器。
    let roots = rustls::RootCertStore::from_iter(webpki_roots::TLS_SERVER_ROOTS.iter().cloned());
    let connector = tokio_tungstenite::Connector::Rustls(std::sync::Arc::new(
        rustls::ClientConfig::builder()
            .with_root_certificates(roots)
            .with_no_client_auth(),
    ));
    // 不跟随重定向，签名留在所选地址；五秒截止时间包含 DNS、TCP、TLS 与升级。
    let mut socket = match tokio::time::timeout(
        Duration::from_secs(5),
        tokio_tungstenite::connect_async_tls_with_config(
            request,
            Some(socket_config()),
            false,
            Some(connector),
        ),
    )
    .await
    {
        Ok(Ok((socket, _))) => socket,
        // 只取状态码；握手响应的正文不读也不转发。
        Ok(Err(tokio_tungstenite::tungstenite::Error::Http(response))) => {
            return Err(Failure::Rejected(response.status().as_u16()))
        }
        Ok(Err(_)) => return Err(Failure::Connection),
        Err(_) => return Err(Failure::Timeout),
    };
    let result = exchange(&mut socket).await;
    // 结论已经出来，关闭握手失败不能把有效结果变成失败，也不能拖住设置页。
    let _ = tokio::time::timeout(Duration::from_millis(100), socket.close(None)).await;
    result
}

/// 整个探测会话共享的帧数和字节数上限。
#[derive(Default)]
struct ReadLimits {
    received: usize,
    messages: usize,
    skipped: bool,
}

impl ReadLimits {
    fn ended(&self) -> Failure {
        if self.skipped {
            Failure::InvalidResponse
        } else {
            Failure::Connection
        }
    }
}

/// 读到一条能解开的消息；解不开的文字帧先跳过，但会记下，避免被当成成功。
async fn read_decoded<S: AsyncRead + AsyncWrite + Unpin>(
    socket: &mut WebSocketStream<S>,
    limits: &mut ReadLimits,
) -> Result<crate::voice::tencent_asr::DecodedMessage, Failure> {
    loop {
        if limits.messages >= MAX_MESSAGES {
            return Err(Failure::InvalidResponse);
        }
        limits.messages += 1;
        let Some(Ok(message)) = socket.next().await else {
            return Err(limits.ended());
        };
        limits.received = limits.received.saturating_add(message.len());
        if limits.received > MAX_BYTES {
            return Err(Failure::InvalidResponse);
        }
        match message {
            Message::Text(text) => match decode_message(&[], &text) {
                Ok(decoded) => return Ok(decoded),
                Err(_) => limits.skipped = true,
            },
            Message::Ping(_) => {
                // Tungstenite 读取时已排好对应的 pong，这里只把它发出去。
                if socket.flush().await.is_err() {
                    return Err(Failure::Connection);
                }
            }
            Message::Pong(_) => {}
            Message::Close(_) => return Err(limits.ended()),
            _ => limits.skipped = true,
        }
    }
}

async fn exchange<S: AsyncRead + AsyncWrite + Unpin>(
    socket: &mut WebSocketStream<S>,
) -> Result<(), Failure> {
    let mut limits = ReadLimits::default();
    // 协议要求先读到 `code=0` 的业务握手，之后才能发音频；错误、断开或提前 final 都不发。
    let handshake = tokio::time::timeout(HANDSHAKE_TIMEOUT, read_decoded(socket, &mut limits))
        .await
        .map_err(|_| Failure::Timeout)??;
    if let Some(code) = handshake.error_code {
        return Err(Failure::Service(Some(code)));
    }
    if !handshake.handshake {
        return Err(Failure::InvalidResponse);
    }
    // 200ms 的 16 kHz 单声道 16 位静音，再发结束帧：只证明凭据和接口可用。
    for packet in [
        Message::Binary(vec![0u8; 6400].into()),
        Message::Text(END_FRAME.into()),
    ] {
        if socket.send(packet).await.is_err() {
            return Err(Failure::Connection);
        }
    }
    loop {
        let decoded = read_decoded(socket, &mut limits).await?;
        if let Some(code) = decoded.error_code {
            return Err(Failure::Service(Some(code)));
        }
        if decoded.last {
            return Ok(());
        }
    }
}

/// 设置页上的一句话：说出是哪一步没通过、该去改什么，绝不回显凭据或自定义域名。
fn failure_message(failure: Failure) -> String {
    match failure {
        Failure::Rejected(401) => {
            "腾讯云认证失败（HTTP 401），请确认 AppID、SecretID 与 SecretKey 有效。".into()
        }
        Failure::Rejected(403) => {
            "腾讯云拒绝访问（HTTP 403），请确认该账号已开通语音识别服务。".into()
        }
        Failure::Rejected(429) => {
            "腾讯云语音识别并发或请求过多（HTTP 429），请稍后重试。".into()
        }
        Failure::Rejected(status @ 500..=599) => {
            format!("腾讯云语音识别服务暂时不可用（HTTP {status}），请稍后重试。")
        }
        Failure::Rejected(status) => {
            format!("腾讯云拒绝了连接（HTTP {status}），请检查接口地址。")
        }
        // 《实时语音识别 WebSocket 接口》错误码：4002 认证失败、4003 服务未开通、4004/4005 资源耗尽或欠费、4006 并发或限流。
        Failure::Service(Some(4002)) => {
            "腾讯云认证失败（错误码 4002），请确认 AppID、SecretID 与 SecretKey 属于同一账号且未被禁用。"
                .into()
        }
        Failure::Service(Some(4003)) => {
            "腾讯云语音识别服务未开通（错误码 4003），请先在控制台开通该服务。".into()
        }
        Failure::Service(Some(code @ (4004 | 4005))) => {
            format!("腾讯云语音识别资源包耗尽或账号欠费（错误码 {code}），请检查资源包与账户余额。")
        }
        Failure::Service(Some(4006)) => {
            "腾讯云语音识别并发或请求过多（错误码 4006），请稍后重试。".into()
        }
        Failure::Service(Some(code @ 5000..=5999)) => {
            format!("腾讯云语音识别服务暂时不可用（错误码 {code}），请稍后重试。")
        }
        Failure::Service(Some(code)) => {
            format!("腾讯云语音识别返回错误码 {code}，请检查识别配置。")
        }
        Failure::Service(None) => "腾讯云语音识别返回了错误，请检查识别配置。".into(),
        Failure::Connection => "无法连接腾讯云语音识别或连接中断，请检查接口地址和网络。".into(),
        Failure::Timeout => "腾讯云语音识别测试超时，请检查网络后重试。".into(),
        Failure::InvalidResponse => {
            "腾讯云的响应无法识别，请确认接口地址是腾讯云流式识别接口。".into()
        }
    }
}

pub fn test(config: &Value, transport: &impl Transport) -> ProbeResult {
    fn field<'a>(config: &'a Value, key: &str) -> &'a str {
        config.get(key).and_then(Value::as_str).unwrap_or("").trim()
    }
    if field(config, "provider") != "tencent" {
        return ProbeResult {
            ok: false,
            message: "请填写有效的腾讯云 AppID、SecretID、SecretKey 和 WSS 接口地址。".into(),
        };
    }
    let endpoint = match field(config, "endpoint") {
        "" => DEFAULT_ENDPOINT,
        value => value,
    };
    let app_id = match field(config, "app_id") {
        "" => field(config, "tencent_app_id"),
        value => value,
    };
    let secret_id = match field(config, "secret_id") {
        "" => field(config, "tencent_secret_id"),
        value => value,
    };
    let model = match field(config, "model") {
        "" => DEFAULT_MODEL,
        value => value,
    };
    let enable_itn = config
        .get("enable_itn")
        .and_then(Value::as_bool)
        .unwrap_or(true);
    let enable_punc = config
        .get("enable_punc")
        .and_then(Value::as_bool)
        .unwrap_or(true);
    let Some(endpoint) = signed_websocket_url_now(
        endpoint,
        app_id,
        secret_id,
        field(config, "token"),
        model,
        enable_itn,
        enable_punc,
    ) else {
        return ProbeResult {
            ok: false,
            message: "请填写有效的腾讯云 AppID、SecretID、SecretKey 和 WSS 接口地址。".into(),
        };
    };
    match transport.probe(&ProbeRequest { endpoint }) {
        Ok(()) => ProbeResult {
            ok: true,
            message: "连接成功，腾讯云语音识别凭据有效。".into(),
        },
        Err(failure) => ProbeResult {
            ok: false,
            message: failure_message(failure),
        },
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;
    use std::cell::Cell;
    use tokio::io::DuplexStream;
    use tokio_tungstenite::{tungstenite::protocol::Role, WebSocketStream};

    fn config() -> Value {
        json!({"provider":"tencent", "app_id":"1259220000", "secret_id":"AKIDsyntheticSecretId",
            "token":"syntheticSecretKey", "model":""})
    }

    fn handshake() -> Message {
        Message::Text(r#"{"code":0,"message":"success","voice_id":"fixture"}"#.into())
    }

    fn result(index: u64, text: &str, slice_type: u8, last: bool) -> Message {
        Message::Text(
            format!(
                r#"{{"code":0,"final":{},"result":{{"index":{index},"slice_type":{slice_type},"voice_text_str":"{text}"}}}}"#,
                u8::from(last)
            )
            .into(),
        )
    }

    fn error(code: i64) -> Message {
        Message::Text(format!(r#"{{"code":{code},"message":"synthetic-diagnostic"}}"#).into())
    }

    #[test]
    fn signed_endpoint_and_flags_reach_the_transport_without_the_secret() {
        struct Fake {
            called: Cell<bool>,
        }
        impl Transport for Fake {
            fn probe(&self, request: &ProbeRequest) -> Result<(), Failure> {
                self.called.set(true);
                assert!(
                    request
                        .endpoint
                        .starts_with("wss://asr.cloud.tencent.com/asr/v2/1259220000?"),
                    "{}",
                    request.endpoint
                );
                assert!(request.endpoint.contains("engine_model_type=16k_zh"));
                assert!(request.endpoint.contains("convert_num_mode=0"));
                assert!(request.endpoint.contains("filter_punc=1"));
                assert!(request.endpoint.contains("signature="));
                assert!(!request.endpoint.contains("syntheticSecretKey"));
                Ok(())
            }
        }
        let transport = Fake {
            called: Cell::new(false),
        };
        let mut config = config();
        config["model"] = json!("16k_zh");
        config["enable_itn"] = json!(false);
        config["enable_punc"] = json!(false);
        let result = test(&config, &transport);
        assert!(transport.called.get());
        assert!(result.ok, "{}", result.message);
        assert_eq!(result.message, "连接成功，腾讯云语音识别凭据有效。");
    }

    #[test]
    fn alternative_credential_keys_and_defaults_are_accepted() {
        struct Fake;
        impl Transport for Fake {
            fn probe(&self, request: &ProbeRequest) -> Result<(), Failure> {
                assert!(request.endpoint.starts_with(
                    "wss://asr.cloud.tencent.com/asr/v2/1259220000?engine_model_type=Hy-ASR-3.0-preview"
                ));
                assert!(!request.endpoint.contains("convert_num_mode="));
                assert!(!request.endpoint.contains("filter_punc="));
                assert!(request.endpoint.contains("needvad=1"));
                Ok(())
            }
        }
        let result = test(
            &json!({"provider":"tencent", "tencent_app_id":"1259220000",
                "tencent_secret_id":"AKIDsyntheticSecretId",
                "token":"syntheticSecretKey"}),
            &Fake,
        );
        assert!(result.ok, "{}", result.message);
    }

    #[test]
    fn invalid_credentials_and_endpoints_never_connect() {
        struct Never;
        impl Transport for Never {
            fn probe(&self, _: &ProbeRequest) -> Result<(), Failure> {
                panic!("unexpected connection")
            }
        }
        for (field, value) in [
            ("provider", "openai"),
            ("app_id", ""),
            ("app_id", "AKID1259220000"),
            ("app_id", "1259 220000"),
            ("secret_id", ""),
            ("secret_id", "***"),
            ("secret_id", "id/value"),
            ("token", ""),
            ("token", "***"),
            ("token", "密钥"),
            ("token", "a\r\nb"),
            ("endpoint", "ws://asr.cloud.tencent.com/asr/v2"),
            ("endpoint", "https://asr.cloud.tencent.com/asr/v2"),
            ("endpoint", "wss://user:pass@asr.cloud.tencent.com/asr/v2"),
            ("endpoint", "wss://asr.cloud.tencent.com/asr/v2/1259220000"),
            ("endpoint", "wss://asr.cloud.tencent.com/asr/v2?query=1"),
            ("endpoint", "wss://asr.cloud.tencent.com/asr/v2#fragment"),
            ("endpoint", "wss://evil.example/asr/v2"),
            ("endpoint", "wss://asr.cloud.tencent.com:8443/asr/v2"),
        ] {
            let mut config = config();
            config[field] = json!(value);
            assert!(!test(&config, &Never).ok, "{field}: {value}");
        }
        let mut config = config();
        config["model"] = json!("bad model");
        assert!(!test(&config, &Never).ok);
        config["model"] = json!("");
        config["token"] = json!("x".repeat(8193));
        assert!(!test(&config, &Never).ok);
    }

    // 实际 WebSocket 分帧跑在内存 duplex 上：测试不碰外部服务、DNS、麦克风或凭据日志。
    async fn expect_silence(server: &mut WebSocketStream<DuplexStream>) {
        loop {
            let message = tokio::time::timeout(Duration::from_secs(2), server.next())
                .await
                .expect("client did not send audio")
                .expect("socket closed before audio")
                .expect("websocket error before audio");
            match message {
                Message::Binary(silence) => {
                    assert_eq!(silence.len(), 6400);
                    assert!(silence.iter().all(|byte| *byte == 0));
                    return;
                }
                Message::Ping(_) | Message::Pong(_) => continue,
                other => panic!("expected silence, got {other:?}"),
            }
        }
    }

    async fn expect_end(server: &mut WebSocketStream<DuplexStream>) {
        loop {
            let message = tokio::time::timeout(Duration::from_secs(2), server.next())
                .await
                .expect("client did not send the end frame")
                .expect("socket closed before the end frame")
                .expect("websocket error before the end frame");
            match message {
                Message::Text(end) => {
                    assert_eq!(end, END_FRAME);
                    return;
                }
                Message::Ping(_) | Message::Pong(_) => continue,
                other => panic!("expected end frame, got {other:?}"),
            }
        }
    }

    /// 先确认客户端在握手前没发任何音频，再按计划发握手和结果。
    async fn fixture(
        handshake_messages: Vec<Message>,
        expect_audio: bool,
        result_messages: Vec<Message>,
    ) -> Result<(), Failure> {
        let (client, server) = tokio::io::duplex(128 * 1024);
        let mut client =
            WebSocketStream::from_raw_socket(client, Role::Client, Some(socket_config())).await;
        let mut server = WebSocketStream::from_raw_socket(server, Role::Server, None).await;
        let server = tokio::spawn(async move {
            assert!(
                tokio::time::timeout(Duration::from_millis(100), server.next())
                    .await
                    .is_err(),
                "client sent a frame before the handshake"
            );
            for message in handshake_messages {
                if server.send(message).await.is_err() {
                    break;
                }
            }
            if expect_audio {
                expect_silence(&mut server).await;
                expect_end(&mut server).await;
                for message in result_messages {
                    if server.send(message).await.is_err() {
                        break;
                    }
                }
            } else {
                // 错误、断开或提前 final 之后只能看到关闭帧；任何音频都说明顺序错了。
                loop {
                    match tokio::time::timeout(Duration::from_millis(300), server.next()).await {
                        Ok(Some(Ok(Message::Ping(_) | Message::Pong(_)))) => continue,
                        Ok(Some(Ok(Message::Close(_)))) | Ok(None) | Ok(Some(Err(_))) => break,
                        Ok(Some(Ok(other))) => {
                            panic!("client sent audio without a handshake: {other:?}")
                        }
                        Err(_) => break,
                    }
                }
            }
            let _ = server.close(None).await;
            while let Some(Ok(message)) = server.next().await {
                if matches!(message, Message::Close(_)) {
                    break;
                }
            }
        });
        let result = tokio::time::timeout(Duration::from_secs(3), exchange(&mut client))
            .await
            .unwrap();
        drop(client);
        server.await.unwrap();
        result
    }

    #[test]
    fn websocket_probe_waits_for_handshake_before_audio_and_requires_final() {
        tokio::runtime::Builder::new_current_thread()
            .enable_all()
            .build()
            .unwrap()
            .block_on(async {
                assert_eq!(
                    fixture(
                        vec![Message::Ping(vec![1].into()), handshake()],
                        true,
                        vec![result(0, "你好", 1, false), result(0, "你好。", 2, true)]
                    )
                    .await,
                    Ok(())
                );
                // 解不开的握手前消息跳过，后面的有效握手仍可继续。
                assert_eq!(
                    fixture(
                        vec![Message::Text("not json".into()), handshake()],
                        true,
                        vec![result(1, "世界", 2, true)]
                    )
                    .await,
                    Ok(())
                );
                // 只有握手、没有最终结果不算成功。
                assert_eq!(
                    fixture(vec![handshake()], true, vec![]).await,
                    Err(Failure::Connection)
                );
                assert_eq!(
                    fixture(vec![handshake()], true, vec![result(0, "你好", 1, false)]).await,
                    Err(Failure::Connection)
                );
                assert!(fixture(vec![], false, vec![]).await.is_err());
                assert_eq!(
                    fixture(vec![handshake(), Message::Close(None)], true, vec![]).await,
                    Err(Failure::Connection)
                );
                assert_eq!(
                    fixture(vec![Message::Text("not json".into())], false, vec![]).await,
                    Err(Failure::InvalidResponse)
                );
                assert_eq!(
                    fixture(vec![error(4002)], false, vec![]).await,
                    Err(Failure::Service(Some(4002)))
                );
                assert_eq!(
                    fixture(vec![handshake()], true, vec![error(4002)]).await,
                    Err(Failure::Service(Some(4002)))
                );
                // 提前 final 不发送音频，也不算成功。
                assert_eq!(
                    fixture(
                        vec![Message::Text(r#"{"code":0,"final":1}"#.into())],
                        false,
                        vec![]
                    )
                    .await,
                    Err(Failure::InvalidResponse)
                );
                assert_eq!(
                    fixture(vec![handshake()], true, vec![handshake(); MAX_MESSAGES]).await,
                    Err(Failure::InvalidResponse)
                );
                assert!(fixture(
                    vec![handshake()],
                    true,
                    vec![result(0, &"x".repeat(MAX_BYTES + 1), 2, true)]
                )
                .await
                .is_err());
                assert!(fixture(
                    vec![handshake()],
                    true,
                    vec![Message::Binary(vec![0; MAX_BYTES + 1].into())]
                )
                .await
                .is_err());
            });
    }

    #[test]
    fn websocket_handshake_does_not_follow_redirects() {
        use tokio::io::{AsyncReadExt, AsyncWriteExt};
        tokio::runtime::Builder::new_current_thread()
            .enable_all()
            .build()
            .unwrap()
            .block_on(async {
                let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
                let address = listener.local_addr().unwrap();
                let server = tokio::spawn(async move {
                    let (mut stream, _) = listener.accept().await.unwrap();
                    let mut request = Vec::new();
                    while !request.ends_with(b"\r\n\r\n") {
                        request.push(stream.read_u8().await.unwrap());
                        assert!(request.len() < 8192);
                    }
                    stream
                        .write_all(
                            format!(
                                "HTTP/1.1 302 Found\r\nLocation: ws://{address}/redirected\r\nContent-Length: 0\r\n\r\n"
                            )
                            .as_bytes(),
                        )
                        .await
                        .unwrap();
                    assert!(
                        tokio::time::timeout(Duration::from_millis(200), listener.accept())
                            .await
                            .is_err()
                    );
                });
                assert_eq!(
                    connect_and_probe(&ProbeRequest {
                        endpoint: format!("ws://{address}/asr"),
                    })
                    .await,
                    Err(Failure::Rejected(302))
                );
                server.await.unwrap();
            });
    }

    #[test]
    fn rejected_handshake_reports_its_status_without_the_body() {
        use tokio::io::{AsyncReadExt, AsyncWriteExt};
        tokio::runtime::Builder::new_current_thread()
            .enable_all()
            .build()
            .unwrap()
            .block_on(async {
                for status in [401, 403] {
                    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
                    let address = listener.local_addr().unwrap();
                    let server = tokio::spawn(async move {
                        let (mut stream, _) = listener.accept().await.unwrap();
                        let mut request = Vec::new();
                        while !request.ends_with(b"\r\n\r\n") {
                            request.push(stream.read_u8().await.unwrap());
                            assert!(request.len() < 8192);
                        }
                        let body = r#"{"code":4002,"message":"synthetic-diagnostic"}"#;
                        stream
                            .write_all(
                                format!(
                                    "HTTP/1.1 {status} Error\r\nContent-Type: application/json\r\nContent-Length: {}\r\n\r\n{body}",
                                    body.len()
                                )
                                .as_bytes(),
                            )
                            .await
                            .unwrap();
                    });
                    let failure = connect_and_probe(&ProbeRequest {
                        endpoint: format!("ws://{address}/asr"),
                    })
                    .await
                    .unwrap_err();
                    server.await.unwrap();
                    assert_eq!(failure, Failure::Rejected(status));
                }
            });
    }

    #[test]
    fn each_failure_names_its_cause_and_never_echoes_input() {
        struct Failing(Failure);
        impl Transport for Failing {
            fn probe(&self, _: &ProbeRequest) -> Result<(), Failure> {
                Err(self.0)
            }
        }
        for (failure, explanation) in [
            (Failure::Rejected(401), "腾讯云认证失败（HTTP 401）"),
            (Failure::Rejected(403), "腾讯云拒绝访问（HTTP 403）"),
            (
                Failure::Rejected(429),
                "腾讯云语音识别并发或请求过多（HTTP 429）",
            ),
            (
                Failure::Rejected(503),
                "腾讯云语音识别服务暂时不可用（HTTP 503），请稍后重试",
            ),
            (
                Failure::Service(Some(4002)),
                "腾讯云认证失败（错误码 4002）",
            ),
            (
                Failure::Service(Some(4003)),
                "腾讯云语音识别服务未开通（错误码 4003）",
            ),
            (
                Failure::Service(Some(4004)),
                "腾讯云语音识别资源包耗尽或账号欠费（错误码 4004）",
            ),
            (
                Failure::Service(Some(4005)),
                "腾讯云语音识别资源包耗尽或账号欠费（错误码 4005）",
            ),
            (
                Failure::Service(Some(4006)),
                "腾讯云语音识别并发或请求过多（错误码 4006）",
            ),
            (
                Failure::Service(Some(5000)),
                "腾讯云语音识别服务暂时不可用（错误码 5000），请稍后重试",
            ),
            (Failure::Service(None), "腾讯云语音识别返回了错误"),
            (Failure::Connection, "无法连接腾讯云语音识别"),
            (Failure::Timeout, "腾讯云语音识别测试超时"),
            (Failure::InvalidResponse, "腾讯云的响应无法识别"),
        ] {
            let result = test(&config(), &Failing(failure));
            assert!(!result.ok);
            assert!(
                result.message.starts_with(explanation),
                "{failure:?}: {}",
                result.message
            );
            assert!(result.message.len() < 256);
            for private in [
                "syntheticSecretKey",
                "AKIDsyntheticSecretId",
                "1259220000",
                "asr.cloud.tencent.com",
            ] {
                assert!(!result.message.contains(private), "{failure:?}");
            }
        }
    }
}
