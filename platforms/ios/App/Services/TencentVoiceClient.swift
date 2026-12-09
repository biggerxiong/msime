import Foundation

private typealias MSIMEByte = UInt8

@_silgen_name("msime_client_tencent_asr_websocket_url")
private func msimeClientTencentAsrWebsocketURL(_ request: UnsafePointer<MSIMEByte>?,
                                               _ length: UInt) -> UnsafeMutablePointer<CChar>?

@_silgen_name("msime_client_tencent_asr_decode_message")
private func msimeClientTencentAsrDecodeMessage(_ request: UnsafePointer<MSIMEByte>?,
                                                _ length: UInt) -> UnsafeMutablePointer<CChar>?

@_silgen_name("msime_client_test_api_credential")
private func msimeClientTestAPICredential(_ request: UnsafePointer<MSIMEByte>?,
                                           _ length: UInt) -> UnsafeMutablePointer<CChar>?

@_silgen_name("msime_client_string_free")
private func msimeClientStringFree(_ value: UnsafeMutablePointer<CChar>?)

/// 腾讯云混元流式识别的一句文字；`stable` 对应服务端的 `slice_type=2`。
struct TencentVoiceSegment: Codable, Equatable, Sendable {
  let text: String
  let stable: Bool
}

/// 一帧解码后的状态，字段就是共享 Rust `decode_message` 的输出。
struct TencentDecodedMessage: Equatable, Sendable {
  let handshake: Bool
  let last: Bool
  let errorCode: Int64?
  let segments: [TencentVoiceSegment]
  let text: String
}

/// 腾讯云端点与消息解码的注入点。生产实现只经 host-api 的 C ABI，Swift 不重写签名或分句。
protocol TencentVoiceCodec {
  func signedURL(appID: String, secretID: String, secretKey: String, model: String,
                 enableITN: Bool, enablePunctuation: Bool) throws -> URL
  func decode(segments: [TencentVoiceSegment], message: String) throws -> TencentDecodedMessage
  func testCredential(appID: String, secretID: String, secretKey: String, model: String,
                      enableITN: Bool, enablePunctuation: Bool) async throws -> String
}

/// 腾讯云的传输只需要复用豆包传输已经建立的 TLS、重定向拒绝和连接生命周期，不另造跨平台抽象。
protocol TencentVoiceTransport: AnyObject {
  func start(endpoint: URL) async throws
  func send(binary frame: Data) async throws
  func send(text: String) async throws
  func receiveText() async throws -> String
  func finish()
  func cancel()
}

extension DoubaoWebSocketTransport: TencentVoiceTransport {}

enum TencentVoiceError: Error, Equatable, LocalizedError, Sendable {
  case invalidConfiguration
  case rejected(status: Int)
  case service(code: Int64)
  case connection
  case handshake
  case timeout
  case protocolViolation
  case prematureFinal
  case emptyTranscript
  case tooLong
  case credentialTest(String)

  var errorDescription: String? {
    switch self {
    case .invalidConfiguration:
      return "腾讯云的 AppID、SecretID 或 SecretKey 不完整或不合法，请检查后重试。"
    case .rejected(let status):
      switch status {
      case 401:
        return "腾讯云认证失败（HTTP 401），请确认 AppID、SecretID 与 SecretKey 有效。"
      case 403:
        return "腾讯云拒绝访问（HTTP 403），请确认该账号已开通语音识别服务。"
      case 429:
        return "腾讯云语音识别并发或请求过多（HTTP 429），请稍后重试。"
      case 500...599:
        return "腾讯云语音识别服务暂时不可用（HTTP \(status)），请稍后重试。"
      default:
        return "腾讯云拒绝了连接（HTTP \(status)），请稍后重试。"
      }
    case .service(let code):
      switch code {
      case 4002:
        return "腾讯云认证失败（错误码 4002），请确认 AppID、SecretID 与 SecretKey 属于同一账号且未被禁用。"
      case 4003:
        return "腾讯云语音识别服务未开通（错误码 4003），请先在控制台开通该服务。"
      case 4004, 4005:
        return "腾讯云语音识别资源包耗尽或账号欠费（错误码 \(code)），请检查资源包与账户余额。"
      case 4006:
        return "腾讯云语音识别并发或请求过多（错误码 4006），请稍后重试。"
      case 5000...5999:
        return "腾讯云语音识别服务暂时不可用（错误码 \(code)），请稍后重试。"
      default:
        return "腾讯云语音识别返回错误码 \(code)，请稍后重试。"
      }
    case .connection:
      return "无法连接腾讯云语音识别或连接中断，请检查网络。"
    case .handshake:
      return "腾讯云语音识别没有完成握手，请稍后重试。"
    case .timeout:
      return "腾讯云语音识别超时，请稍后重试。"
    case .protocolViolation:
      return "腾讯云的响应无法识别，请稍后重试。"
    case .prematureFinal:
      return "腾讯云提前结束了识别，请重试。"
    case .emptyTranscript:
      return "腾讯云未返回可用的语音文本。"
    case .tooLong:
      // iOS 的听写上限是 60 秒，300 秒只是共享的硬边界；提示要写用户实际撞到的那个限。
      return "录音超过 60 秒，无法发送。"
    case .credentialTest(let message):
      return message
    }
  }

  /// 传输层的错误只保留状态码或数字错误码，不回传系统 NSError、签名地址或服务端正文。
  static func map(_ error: Error) -> TencentVoiceError {
    if let error = error as? TencentVoiceError { return error }
    if let error = error as? DoubaoWebSocketTransport.Failure {
      switch error {
      case .rejected(let status): return .rejected(status: status)
      case .notConnected, .closed: return .connection
      }
    }
    if let error = error as? URLError {
      return error.code == .timedOut ? .timeout : .connection
    }
    return .connection
  }
}

private final class TencentStreamState: @unchecked Sendable {
  private let lock = NSLock()
  private var ended = false
  private var timedOut = false
  private var cancelled = false

  var hasEnded: Bool { lock.withLock { ended } }
  var didTimeOut: Bool { lock.withLock { timedOut } }
  var wasCancelled: Bool { lock.withLock { cancelled } }

  func markEndSent() { lock.withLock { ended = true } }
  func markTimedOut() { lock.withLock { timedOut = true } }
  func markCancelled() { lock.withLock { cancelled = true } }
}

/// 单次行程的超时。生产仍用 10/5/30/15 秒，测试只经内部 initializer 注入更短的值；不写进设置。
struct TencentVoiceTimeouts: Sendable {
  var start: Duration = .seconds(10)
  var handshake: Duration = .seconds(5)
  /// 单帧 PCM 发送上限：慢网或黑洞连接不能让语音页一直停在“正在识别”。
  var send: Duration = .seconds(30)
  var finalResult: Duration = .seconds(15)
}

/// 腾讯云混元流式的单次行程：先读业务握手，再边收边发 PCM，麦关后发完剩余偶数字节再发 `{"type":"end"}`。
///
/// 读写并发，但 PCM 只有握手确认后才开始发送；结束帧发出前不承认任何 `final`。取消时同步取消传输，
/// 归一化错误只保留固定中文和数字码，不记录签名地址、密钥或服务端正文。
final class TencentVoiceClient: @unchecked Sendable {
  static let pcmChunkBytes = 6_400
  /// 60 秒用户上限之外再留一层硬边界，任何调用路径都不会把超过 300 秒的音频交给服务端。
  static let maximumPCMBytes = 300 * 32_000
  static let maximumMessageBytes = 1_048_576
  static let endFrame = #"{"type":"end"}"#

  private let transport: TencentVoiceTransport
  private let codec: TencentVoiceCodec
  private let timeouts: TencentVoiceTimeouts
  private let watchdogLock = NSLock()
  private var watchdog: Task<Void, Never>?

  init(transport: TencentVoiceTransport = DoubaoWebSocketTransport(),
       codec: TencentVoiceCodec = TencentHostCodec(),
       timeouts: TencentVoiceTimeouts = TencentVoiceTimeouts()) {
    self.transport = transport
    self.codec = codec
    self.timeouts = timeouts
  }

  func transcribeLive(configuration: CustomServiceConfiguration, secretKey: String,
                      pcm: AsyncStream<Data>, partial: @escaping (String) -> Void) async throws -> String {
    let state = TencentStreamState()
    return try await withTaskCancellationHandler(operation: {
      try await run(configuration: configuration, secretKey: secretKey, state: state,
                    pcm: pcm, partial: partial)
    }, onCancel: {
      state.markCancelled()
      transport.cancel()
    })
  }

  private func run(configuration: CustomServiceConfiguration, secretKey: String,
                   state: TencentStreamState, pcm: AsyncStream<Data>,
                   partial: @escaping (String) -> Void) async throws -> String {
    // 无论正常结束、协议错误还是任务取消，都先停掉 final 定时器，避免它留到下一次行程。
    defer { cancelWatchdog() }
    do {
      try Task.checkCancellation()
      let url = try codec.signedURL(
        appID: configuration.tencentAppID,
        secretID: configuration.tencentSecretID,
        secretKey: secretKey,
        model: configuration.model,
        enableITN: configuration.doubaoEnableITN,
        enablePunctuation: configuration.doubaoEnablePunctuation)
      try await withTimeout(timeouts.start, state: state) {
        try await self.transport.start(endpoint: url)
      }
      try Task.checkCancellation()
      let handshakeMessage = try await withTimeout(timeouts.handshake, state: state) {
        try await self.transport.receiveText()
      }
      try Task.checkCancellation()
      let handshake = try codec.decode(segments: [], message: handshakeMessage)
      if let code = handshake.errorCode { throw TencentVoiceError.service(code: code) }
      guard handshake.handshake, !handshake.last else { throw TencentVoiceError.handshake }

      // 读写放在同一个结构化任务组里：任一侧失败都会取消并排空另一侧，AsyncStream 的取消会结束 PCM 循环，
      // 不在方法返回后留下未等完的发送任务。final 先到、`send(text:)` 还没返回时也等它落到成功或失败。
      let result = try await withThrowingTaskGroup(of: String?.self) { group -> String in
        group.addTask {
          try await self.send(pcm: pcm, state: state)
          return nil
        }
        group.addTask {
          try await self.receive(segments: handshake.segments, state: state, partial: partial)
        }
        var final: String?
        do {
          while let value = try await group.next() {
            if let value { final = value }
          }
        } catch {
          self.transport.cancel()
          group.cancelAll()
          throw error
        }
        guard let final else { throw TencentVoiceError.connection }
        return final
      }
      transport.finish()
      return result
    } catch {
      transport.cancel()
      if Task.isCancelled || state.wasCancelled { throw CancellationError() }
      if state.didTimeOut { throw TencentVoiceError.timeout }
      throw TencentVoiceError.map(error)
    }
  }

  /// 一个超时任务和实际操作赛车；超时先到就取消连接，让阻塞在 `receive` 或 `start` 的一侧立即退出。
  private func withTimeout<T: Sendable>(_ timeout: Duration, state: TencentStreamState,
                                        operation: @escaping @Sendable () async throws -> T) async throws -> T {
    try await withThrowingTaskGroup(of: T.self) { group in
      group.addTask { try await operation() }
      group.addTask {
        try await Task.sleep(for: timeout)
        state.markTimedOut()
        self.transport.cancel()
        throw TencentVoiceError.timeout
      }
      defer { group.cancelAll() }
      guard let result = try await group.next() else { throw TencentVoiceError.connection }
      return result
    }
  }

  private func receive(segments initial: [TencentVoiceSegment], state: TencentStreamState,
                       partial: @escaping (String) -> Void) async throws -> String {
    var segments = initial
    var latest = initial.map(\.text).joined()
    while true {
      let message = try await transport.receiveText()
      try Task.checkCancellation()
      if state.didTimeOut { throw TencentVoiceError.timeout }
      guard message.utf8.count <= Self.maximumMessageBytes else { throw TencentVoiceError.protocolViolation }
      let decoded = try codec.decode(segments: segments, message: message)
      if let code = decoded.errorCode { throw TencentVoiceError.service(code: code) }
      segments = decoded.segments
      if decoded.last {
        // end 开始发送之前收到的 final 是协议错误；必须在任何 partial 回调之前拒绝，不能把中间文字顶成最终结果。
        guard state.hasEnded else { throw TencentVoiceError.prematureFinal }
        if !decoded.text.isEmpty, decoded.text != latest { partial(decoded.text) }
        // Rust 已按句拼出全文；合法空 final 就是空结果，不用本地 latest 顶替。
        return decoded.text
      }
      if !decoded.text.isEmpty, decoded.text != latest {
        latest = decoded.text
        partial(latest)
      }
    }
  }

  /// 合并成 200ms 的帧。返回值就是下一帧的应发时刻：发送耗时只平移一次、不逐帧累积；落后超过
  /// 一帧时从当前时刻重排，不连续补发。与鸿蒙、Android、Windows、Linux 的节拍语义一致。
  private func send(pcm: AsyncStream<Data>, state: TencentStreamState) async throws {
    var pending = Data()
    var totalBytes = 0
    var nextSend: ContinuousClock.Instant?
    for await chunk in pcm {
      try Task.checkCancellation()
      totalBytes += chunk.count
      guard totalBytes <= Self.maximumPCMBytes else { throw TencentVoiceError.tooLong }
      pending.append(chunk)
      while pending.count >= Self.pcmChunkBytes {
        let frame = Data(pending.prefix(Self.pcmChunkBytes))
        pending.removeFirst(Self.pcmChunkBytes)
        nextSend = try await send(frame, scheduledAt: nextSend, state: state)
      }
    }
    try Task.checkCancellation()
    // PCM16 是偶数字节；尾部只剩半个采样点时丢掉它，整段音频保持偶数长度。
    if pending.count % 2 == 1 { pending.removeLast() }
    if !pending.isEmpty {
      _ = try await send(pending, scheduledAt: nextSend, state: state)
    }
    try Task.checkCancellation()
    // 标记和定时器与“开始发送 end”同一刻：服务端可能在 `send` 返回前就回 final，但发送失败仍让整次失败。
    // end 帧卡住由 finalResult 看门狗收尾，这里不再叠一层 send 超时。
    state.markEndSent()
    startFinalWatchdog(state: state, timeout: timeouts.finalResult)
    try await transport.send(text: Self.endFrame)
  }

  /// 发送一帧并返回下一帧的应发时刻。`scheduledAt` 是这一帧的应发时刻（上一帧的返回值）；
  /// 第一次传 nil，表示马上发。不要在入口再加 200 ms：返回值已经是下一帧的时刻，再加一次会变成半速。
  private func send(_ frame: Data, scheduledAt: ContinuousClock.Instant?,
                    state: TencentStreamState) async throws -> ContinuousClock.Instant {
    let now = ContinuousClock.now
    let scheduled = scheduledAt ?? now
    if now < scheduled {
      try await ContinuousClock().sleep(until: scheduled)
    }
    try await withTimeout(timeouts.send, state: state) {
      try await self.transport.send(binary: frame)
    }
    let completed = ContinuousClock.now
    let following = scheduled.advanced(by: .milliseconds(200))
    return following >= completed - .milliseconds(200) ? following : completed + .milliseconds(200)
  }

  private func startFinalWatchdog(state: TencentStreamState, timeout: Duration) {
    let task = Task { [weak self] in
      try? await Task.sleep(for: timeout)
      guard !Task.isCancelled, let self else { return }
      state.markTimedOut()
      self.transport.cancel()
    }
    watchdogLock.withLock { watchdog = task }
  }

  private func cancelWatchdog() {
    watchdogLock.withLock {
      watchdog?.cancel()
      watchdog = nil
    }
  }
}

/// host-api 的 C ABI 薄适配：管指针和字符串释放，返回前把 JSON 信封解成 Swift 类型；签名与分句规则仍归共享 Rust。
struct TencentHostCodec: TencentVoiceCodec {
  /// 外层 JSON 按共享约定留到 2 MiB + 256 KiB；原始 Text 消息仍受 `maximumMessageBytes` 的 1 MiB 限制。
  static let maximumDecodeRequestBytes = 2 * 1_048_576 + 256 * 1024

  private struct URLValue: Decodable {
    let url: String
  }

  private struct URLEnvelope: Decodable {
    let ok: Bool
    let value: URLValue?
  }

  private struct TestValue: Decodable {
    let ok: Bool
    let message: String
  }

  private struct TestEnvelope: Decodable {
    let ok: Bool
    let value: TestValue?
  }

  func signedURL(appID: String, secretID: String, secretKey: String, model: String,
                 enableITN: Bool, enablePunctuation: Bool) throws -> URL {
    let request: [String: Any] = [
      "app_id": appID,
      "secret_id": secretID,
      "secret_key": secretKey,
      "model": model,
      "enable_itn": enableITN,
      "enable_punc": enablePunctuation,
    ]
    let data: Data
    do { data = try JSONSerialization.data(withJSONObject: request) }
    catch { throw TencentVoiceError.invalidConfiguration }
    guard let raw = data.withUnsafeBytes({ bytes in
      msimeClientTencentAsrWebsocketURL(bytes.bindMemory(to: MSIMEByte.self).baseAddress, UInt(data.count))
    }) else { throw TencentVoiceError.invalidConfiguration }
    defer { msimeClientStringFree(raw) }
    let response = Data(bytes: raw, count: strlen(raw))
    guard let envelope = try? JSONDecoder().decode(URLEnvelope.self, from: response),
          envelope.ok, let value = envelope.value
    else { throw TencentVoiceError.invalidConfiguration }
    return try Self.validatedWebSocketURL(value.url)
  }

  /// 签名地址由共享层生成，宿主仍核对一次：只允许官方 wss 主机、`/asr/v2/` 路径和默认端口，绝不跟随到别处。
  static func validatedWebSocketURL(_ raw: String) throws -> URL {
    guard !raw.isEmpty, raw.utf8.count <= 8192,
          let url = URL(string: raw),
          let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
          components.scheme?.lowercased() == "wss",
          components.host?.lowercased() == "asr.cloud.tencent.com",
          components.user == nil, components.password == nil,
          components.fragment == nil,
          components.path.hasPrefix("/asr/v2/"),
          components.port == nil || components.port == 443
    else { throw TencentVoiceError.invalidConfiguration }
    return url
  }

  func decode(segments: [TencentVoiceSegment], message: String) throws -> TencentDecodedMessage {
    let request: [String: Any] = [
      "segments": segments.map { ["text": $0.text, "stable": $0.stable] },
      "message": message,
    ]
    let data: Data
    do { data = try JSONSerialization.data(withJSONObject: request) }
    catch { throw TencentVoiceError.protocolViolation }
    guard data.count <= Self.maximumDecodeRequestBytes else { throw TencentVoiceError.protocolViolation }
    guard let raw = data.withUnsafeBytes({ bytes in
      msimeClientTencentAsrDecodeMessage(bytes.bindMemory(to: MSIMEByte.self).baseAddress, UInt(data.count))
    }) else { throw TencentVoiceError.protocolViolation }
    defer { msimeClientStringFree(raw) }
    let response = Data(bytes: raw, count: strlen(raw))
    guard let object = try? JSONSerialization.jsonObject(with: response) as? [String: Any],
          object["ok"] as? Bool == true,
          let value = object["value"] as? [String: Any],
          let handshake = value["handshake"] as? Bool,
          let last = value["last"] as? Bool,
          let text = value["text"] as? String,
          let rawSegments = value["segments"] as? [[String: Any]]
    else { throw TencentVoiceError.protocolViolation }
    let errorCode: Int64?
    if let rawCode = value["error_code"], !(rawCode is NSNull) {
      guard let number = rawCode as? NSNumber else { throw TencentVoiceError.protocolViolation }
      errorCode = number.int64Value
    } else {
      errorCode = nil
    }
    let decodedSegments = try rawSegments.map { item -> TencentVoiceSegment in
      guard let text = item["text"] as? String, let stable = item["stable"] as? Bool else {
        throw TencentVoiceError.protocolViolation
      }
      return TencentVoiceSegment(text: text, stable: stable)
    }
    return TencentDecodedMessage(handshake: handshake, last: last, errorCode: errorCode,
                                 segments: decodedSegments, text: text)
  }

  func testCredential(appID: String, secretID: String, secretKey: String, model: String,
                      enableITN: Bool, enablePunctuation: Bool) async throws -> String {
    let request = Self.credentialTestRequest(
      appID: appID, secretID: secretID, secretKey: secretKey, model: model,
      enableITN: enableITN, enablePunctuation: enablePunctuation)
    let data: Data
    do { data = try JSONSerialization.data(withJSONObject: request) }
    catch { throw TencentVoiceError.invalidConfiguration }
    // C ABI 会阻塞到约 15 秒，放到后台线程，调用页面的主 actor 不被它占住。
    return try await Task.detached(priority: .userInitiated) {
      try Self.performCredentialTest(data)
    }.value
  }

  /// 共享 Rust 的测试入口要求的形状：`{service:"voice.asr",config:{provider:"tencent",...}}`，不传旧 endpoint。
  static func credentialTestRequest(appID: String, secretID: String, secretKey: String, model: String,
                                    enableITN: Bool, enablePunctuation: Bool) -> [String: Any] {
    [
      "service": "voice.asr",
      "config": [
        "provider": "tencent",
        "app_id": appID,
        "secret_id": secretID,
        "token": secretKey,
        "model": model,
        "enable_itn": enableITN,
        "enable_punc": enablePunctuation,
      ],
    ]
  }

  private static func performCredentialTest(_ data: Data) throws -> String {
    guard let raw = data.withUnsafeBytes({ bytes in
      msimeClientTestAPICredential(bytes.bindMemory(to: MSIMEByte.self).baseAddress, UInt(data.count))
    }) else { throw TencentVoiceError.invalidConfiguration }
    defer { msimeClientStringFree(raw) }
    let response = Data(bytes: raw, count: strlen(raw))
    guard let envelope = try? JSONDecoder().decode(TestEnvelope.self, from: response),
          envelope.ok, let value = envelope.value
    else { throw TencentVoiceError.credentialTest("腾讯云语音识别测试失败，请检查填写内容。") }
    guard value.ok else { throw TencentVoiceError.credentialTest(value.message) }
    return value.message
  }
}
