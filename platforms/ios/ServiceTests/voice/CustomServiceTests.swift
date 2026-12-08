import XCTest
import Foundation

final class FixtureProtocol: URLProtocol, @unchecked Sendable {
  override class func canInit(with request: URLRequest) -> Bool { true }
  override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
  override func startLoading() {
    let denied = request.url?.path == "/denied"
    let replies = [
      "/length": #"{"choices":[{"finish_reason":"length","message":{"content":"润色结果"}}]}"#,
      "/filtered": #"{"choices":[{"finish_reason":"content_filter","message":{"content":"润色结果"}}]}"#,
      "/error-object": #"{"error":{"message":"private server detail"},"choices":[{"message":{"content":"润色结果"}}]}"#,
      "/error-empty-object": #"{"error":{},"choices":[{"message":{"content":"润色结果"}}]}"#,
      "/error-false": #"{"error":false,"choices":[{"message":{"content":"润色结果"}}]}"#,
      "/error-zero": #"{"error":0,"choices":[{"message":{"content":"润色结果"}}]}"#,
      "/error-empty-string": #"{"error":"","choices":[{"message":{"content":"润色结果"}}]}"#,
      "/error-string": #"{"error":"private server detail","choices":[{"message":{"content":"润色结果"}}]}"#,
      "/empty-choices": #"{"choices":[]}"#,
      "/stop": #"{"choices":[{"finish_reason":"stop","message":{"content":"润色结果"}}]}"#,
      "/null-finish": #"{"choices":[{"finish_reason":null,"message":{"content":"润色结果"}}]}"#,
      "/null-error": #"{"error":null,"choices":[{"message":{"content":"润色结果"}}]}"#,
    ]
    let body = denied ? "private server detail" : replies[request.url?.path ?? ""]
      ?? #"{"choices":[{"message":{"content":"润色结果"}}]}"#
    let data = Data(body.utf8)
    // `/status/402` 这样的路径回对应的状态码，用来测「测试连接」按状态码给出的提示。
    let path = request.url?.path ?? ""
    let fixedStatus = path.hasPrefix("/status/") ? Int(path.dropFirst("/status/".count)) : nil
    let response = HTTPURLResponse(url: request.url!, statusCode: fixedStatus ?? (denied ? 401 : 200),
                                   httpVersion: nil, headerFields: ["Content-Type": "application/json"])!
    client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
    client?.urlProtocol(self, didLoad: data)
    client?.urlProtocolDidFinishLoading(self)
  }
  override func stopLoading() {}
}

final class CustomServiceTests: XCTestCase {
  func testUnconfiguredVoiceDefaultsToLocalRecognition() throws {
    let suite = "msime-voice-default-\(UUID().uuidString)"
    let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    XCTAssertEqual(CustomServiceConfiguration().voiceProvider, .local)
    for provider in [nil, "unknown"] as [String?] {
      defaults.set(provider, forKey: "service.voice.provider")
      defaults.set(" \n", forKey: "service.voice.endpoint")
      let configuration = CustomServiceConfiguration.load(.voice, defaults: defaults)
      XCTAssertEqual(configuration.voiceProvider, .local)
      XCTAssertNoThrow(try configuration.save(.voice, token: "", defaults: defaults))
      XCTAssertEqual(defaults.string(forKey: "service.voice.provider"), "local")
    }
  }

  func testVoiceDefaultPreservesSavedProvidersAndLegacyCustomService() throws {
    let suite = "msime-voice-default-compatibility-\(UUID().uuidString)"
    let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    for provider in VoiceProviderPreset.allCases {
      defaults.set(provider.rawValue, forKey: "service.voice.provider")
      XCTAssertEqual(CustomServiceConfiguration.load(.voice, defaults: defaults).voiceProvider, provider)
    }
    defaults.removeObject(forKey: "service.voice.provider")
    defaults.set("https://fixture.invalid/transcriptions", forKey: "service.voice.endpoint")
    defaults.set("fixture-model", forKey: "service.voice.model")
    let configuration = CustomServiceConfiguration.load(.voice, defaults: defaults)
    XCTAssertEqual(configuration.voiceProvider, .custom)
    XCTAssertEqual(configuration.endpoint, "https://fixture.invalid/transcriptions")
    XCTAssertEqual(configuration.model, "fixture-model")
    XCTAssertNil(defaults.string(forKey: "service.voice.provider"), "读取不应重写旧配置")
  }

  func testDoubaoRequestUsesPCMCoordinatorAndHandshake() async throws {
    let transport = DoubaoRequestFixtureTransport()
    var packets: [(Int32, Int, Bool)] = []
    let codec = DoubaoVoiceCoordinator.FrameCodec(
      startFrame: { Data([0x01]) },
      audioFrame: { sequence, pcm, final in
        packets.append((sequence, pcm.count, final))
        return Data([UInt8(truncatingIfNeeded: sequence)])
      },
      decodeFrame: { frame in frame == Data([0xFF]) ? (true, "fixture transcript") : nil }
    )
    let client = DoubaoVoiceClient(transport: transport, codec: codec)
    var configuration = CustomServiceConfiguration.loadVoicePreset(.doubao)
    configuration.voiceAppKey = "fixture-app"
    configuration.voiceResourceID = "fixture-resource"
    let result = try await CustomServiceClient.request(
      kind: .voice, configuration: configuration, pcm: Data(repeating: 0x2A, count: 6_401),
      token: "fixture-access", generation: 19, doubaoClient: client)

    XCTAssertEqual(result, "fixture transcript")
    XCTAssertEqual(transport.handshake?.appKey, "fixture-app")
    XCTAssertEqual(transport.handshake?.accessKey, "fixture-access")
    XCTAssertEqual(transport.handshake?.resourceID, "fixture-resource")
    XCTAssertEqual(transport.sent, [Data([0x01]), Data([2]), Data([0xFD])])
    XCTAssertEqual(packets.map(\.0), [2, -3])
    XCTAssertEqual(packets.map(\.1), [6_400, 1])
    XCTAssertEqual(packets.map(\.2), [false, true])
  }

  func testDoubaoStreamsWhileRecordingAndReportsEachPartial() async throws {
    let transport = DoubaoLiveFixtureTransport()
    var packets: [(Int32, Int, Bool)] = []
    let codec = DoubaoVoiceCoordinator.FrameCodec(
      startFrame: { Data([0x01]) },
      audioFrame: { sequence, pcm, final in
        packets.append((sequence, pcm.count, final))
        return Data([UInt8(truncatingIfNeeded: sequence)])
      },
      decodeFrame: { frame in
        switch frame {
        case Data([0xA1]): (false, "你好")
        case Data([0xFF]): (true, "你好世界")
        default: nil
        }
      }
    )
    var configuration = CustomServiceConfiguration.loadVoicePreset(.doubao)
    configuration.voiceAppKey = "fixture-app"
    configuration.voiceResourceID = "fixture-resource"
    let (pcm, continuation) = AsyncStream<Data>.makeStream()
    continuation.yield(Data(repeating: 0x2A, count: 4_000))
    continuation.yield(Data(repeating: 0x2A, count: 2_401))
    continuation.finish()
    var partials: [String] = []
    let result = try await CustomServiceClient.streamDoubao(
      configuration: configuration, token: "fixture-access", generation: 7,
      client: DoubaoVoiceClient(transport: transport, codec: codec), pcm: pcm) { partials.append($0) }

    XCTAssertEqual(result, "你好世界")
    XCTAssertEqual(partials, ["你好", "你好世界"])
    XCTAssertEqual(transport.handshake?.accessKey, "fixture-access")
    XCTAssertEqual(transport.sentFrames, [Data([0x01]), Data([2]), Data([0xFD])])
    XCTAssertEqual(packets.map(\.0), [2, -3])
    XCTAssertEqual(packets.map(\.1), [6_400, 1])
    XCTAssertEqual(packets.map(\.2), [false, true])
  }

  func testDoubaoRequestDoesNotFallBackToMultipartWithoutHostCodec() async throws {
    let configuration = CustomServiceConfiguration.loadVoicePreset(.doubao)
    do {
      _ = try await CustomServiceClient.request(
        kind: .voice, configuration: configuration, pcm: Data([0x01]), token: "fixture-access")
      XCTFail("Doubao accepted a request without a host codec")
    } catch {
      XCTAssertTrue(error.localizedDescription.contains("原生 host codec"))
    }
  }

  func testDoubaoRejectsAnOversizedResponseFrame() async throws {
    let transport = DoubaoOversizedFrameFixtureTransport()
    let codec = DoubaoVoiceCoordinator.FrameCodec(
      startFrame: { Data([0x01]) },
      audioFrame: { _, _, _ in Data([0x02]) },
      decodeFrame: { frame in frame == Data([0xFF]) ? (true, "fixture transcript") : nil }
    )
    // 握手要求资源 ID 非空，不填时在握手就抛 `missingResourceID`，根本到不了这里要测的响应帧大小检查。
    var configuration = CustomServiceConfiguration.loadVoicePreset(.doubao)
    configuration.voiceAppKey = "fixture-app"
    configuration.voiceResourceID = "fixture-resource"
    do {
      _ = try await CustomServiceClient.request(
        kind: .voice, configuration: configuration, pcm: Data([0x01]), token: "fixture-access",
        generation: 1, doubaoClient: DoubaoVoiceClient(transport: transport, codec: codec))
      XCTFail("oversized response frame was accepted")
    } catch DoubaoVoiceCoordinator.Failure.responseTooLarge {
    }
  }

  func testPresetsAreUsableAndKeepSeparateSavedConfigurations() throws {
    let suite = "msime-provider-tests-\(UUID().uuidString)"
    let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    var custom = CustomServiceConfiguration()
    custom.endpoint = "https://custom.invalid/v1/chat/completions"
    custom.model = "custom-model"
    try custom.save(.ai, token: "", defaults: defaults)
    for provider in AIProviderPreset.allCases where provider != .custom {
      var configuration = CustomServiceConfiguration.loadPreset(provider, defaults: defaults)
      XCTAssertEqual(configuration.provider, provider)
      XCTAssertEqual(try configuration.validatedURL().absoluteString, provider.endpoint)
      XCTAssertNotNil(provider.documentation)
      configuration.model = "my-\(provider.rawValue)-model"
      try configuration.save(.ai, token: "", defaults: defaults)
      XCTAssertEqual(CustomServiceConfiguration.load(.ai, defaults: defaults).provider, provider)
    }
    for provider in AIProviderPreset.allCases where provider != .custom {
      XCTAssertEqual(CustomServiceConfiguration.loadPreset(provider, defaults: defaults).model,
                     "my-\(provider.rawValue)-model")
    }
    XCTAssertEqual(CustomServiceConfiguration.loadPreset(.custom, defaults: defaults).endpoint, custom.endpoint)
    XCTAssertEqual(CustomServiceConfiguration.loadPreset(.custom, defaults: defaults).model, custom.model)
  }

  func testSavingAnOversizedPolishPromptIsRejectedBeforeItReachesSharedDefaults() throws {
    let suite = "msime-provider-limit-tests-\(UUID().uuidString)"
    let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    var configuration = CustomServiceConfiguration()
    configuration.endpoint = "https://custom.invalid/v1/chat/completions"
    configuration.model = "custom-model"
    configuration.prompt = String(repeating: "提示", count: 16_385)
    XCTAssertThrowsError(try configuration.save(.ai, token: "", defaults: defaults))
  }

  func testVoicePresetsPreserveCustomAndDoNotChangeAI() throws {
    let suite = "msime-voice-tests-\(UUID().uuidString)"
    let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let ai = CustomServiceConfiguration.loadPreset(.deepSeek, defaults: defaults)
    try ai.save(.ai, token: "", defaults: defaults)
    var customVoice = CustomServiceConfiguration.loadVoicePreset(.custom, defaults: defaults)
    customVoice.endpoint = "https://custom.invalid/audio/transcriptions"
    customVoice.model = "custom-model"
    try customVoice.save(.voice, token: "", defaults: defaults)
    for provider in VoiceProviderPreset.allCases where provider != .custom && !provider.isOnDevice {
      var config = CustomServiceConfiguration.loadVoicePreset(provider, defaults: defaults)
      XCTAssertEqual(try config.validatedURL(allowWebSocket: provider == .doubao).absoluteString,
                     provider.endpoint)
      if provider == .doubao {
        XCTAssertNil(provider.documentation)
      } else {
        XCTAssertNotNil(provider.documentation)
      }
      config.model = "saved-\(provider.rawValue)"
      try config.save(.voice, token: "", defaults: defaults)
      XCTAssertEqual(CustomServiceConfiguration.load(.voice, defaults: defaults).voiceProvider, provider)
    }
    for provider in VoiceProviderPreset.allCases where provider != .custom && !provider.isOnDevice {
      XCTAssertEqual(CustomServiceConfiguration.loadVoicePreset(provider, defaults: defaults).model,
                     "saved-\(provider.rawValue)")
    }
    let custom = CustomServiceConfiguration.loadVoicePreset(.custom, defaults: defaults)
    XCTAssertEqual(custom.model, "custom-model")
    XCTAssertEqual(custom.endpoint, "https://custom.invalid/audio/transcriptions")
    XCTAssertEqual(CustomServiceConfiguration.load(.ai, defaults: defaults).endpoint, ai.endpoint)
    XCTAssertEqual(CustomServiceConfiguration.load(.ai, defaults: defaults).provider, .deepSeek)
  }

  func testOnDeviceProvidersSaveOnlyTheChoiceAndKeepTheCloudService() throws {
    let suite = "msime-voice-on-device-\(UUID().uuidString)"
    let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    var customVoice = CustomServiceConfiguration.loadVoicePreset(.custom, defaults: defaults)
    customVoice.endpoint = "https://custom.invalid/audio/transcriptions"
    customVoice.model = "custom-model"
    try customVoice.save(.voice, token: "", defaults: defaults)
    for provider in [VoiceProviderPreset.local, .system] {
      XCTAssertTrue(provider.isOnDevice)
      XCTAssertEqual(provider.endpoint, "")
      XCTAssertNil(provider.documentation)
      let config = CustomServiceConfiguration.loadVoicePreset(provider, defaults: defaults)
      XCTAssertThrowsError(try config.validatedURL())
      XCTAssertNoThrow(try config.save(.voice, token: "", defaults: defaults))
      XCTAssertEqual(CustomServiceConfiguration.load(.voice, defaults: defaults).voiceProvider, provider)
      XCTAssertEqual(defaults.string(forKey: "service.voice.endpoint"), "https://custom.invalid/audio/transcriptions")
    }
    XCTAssertNil(defaults.string(forKey: "service.voice.presets.local.endpoint"))
    let custom = CustomServiceConfiguration.loadVoicePreset(.custom, defaults: defaults)
    XCTAssertEqual(custom.endpoint, "https://custom.invalid/audio/transcriptions")
    XCTAssertEqual(custom.model, "custom-model")
    XCTAssertFalse(VoiceProviderPreset.allCases.filter { !$0.isOnDevice }.contains { $0.endpoint.isEmpty && $0 != .custom })
  }

  func testDoubaoKeepsTheChosenStreamEndpointAndReadsBothResultShapes() throws {
    let suite = "msime-doubao-endpoint-\(UUID().uuidString)"
    let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let endpoints = VoiceProviderPreset.doubaoStreamEndpoints.map(\.endpoint)
    XCTAssertTrue(endpoints.contains(VoiceProviderPreset.doubao.endpoint), "默认接口要在可选列表里")
    let nostream = try XCTUnwrap(endpoints.first { $0.hasSuffix("bigmodel_nostream") })
    var config = CustomServiceConfiguration.loadVoicePreset(.doubao, defaults: defaults)
    config.endpoint = nostream
    try config.save(.voice, token: "", defaults: defaults)
    XCTAssertEqual(CustomServiceConfiguration.loadVoicePreset(.doubao, defaults: defaults).endpoint, nostream)
    XCTAssertEqual(CustomServiceConfiguration.load(.voice, defaults: defaults).endpoint, nostream)

    XCTAssertEqual(DoubaoHostFrameCodec.transcript(in: ["result": ["text": "你好"]]), "你好")
    XCTAssertEqual(DoubaoHostFrameCodec.transcript(in: ["result": [["text": "你好，"], ["text": "世界"]]]), "你好，世界")
    XCTAssertEqual(DoubaoHostFrameCodec.transcript(in: ["result": [[String: Any]]()]), "")
    XCTAssertEqual(DoubaoHostFrameCodec.transcript(in: ["text": "网关"]), "网关")
    XCTAssertNil(DoubaoHostFrameCodec.transcript(in: [:]))
    XCTAssertNil(DoubaoHostFrameCodec.transcript(in: ["text": String(repeating: "字", count: 10_001)]))

    XCTAssertEqual(DoubaoHostFrameCodec.strictFinal(in: ["last": true]), true)
    XCTAssertEqual(DoubaoHostFrameCodec.strictFinal(in: ["last": false]), false)
    for invalid: Any in [1, 0, "true", NSNull()] {
      XCTAssertNil(DoubaoHostFrameCodec.strictFinal(in: ["last": invalid]), "last: \(invalid)")
    }
    XCTAssertNil(DoubaoHostFrameCodec.strictFinal(in: [:]))
  }

  func testConfigurationRejectsUnsafeOrIncompleteEndpoints() {
    for endpoint in ["http://example.invalid/v1", "https://user:password@example.invalid/v1", "https://example.invalid/v1#fragment", ""] {
      var configuration = CustomServiceConfiguration()
      configuration.endpoint = endpoint
      configuration.model = "fixture"
      XCTAssertThrowsError(try configuration.validatedURL())
    }
    var configuration = CustomServiceConfiguration()
    configuration.endpoint = "https://example.invalid/v1/chat/completions"
    XCTAssertThrowsError(try configuration.validatedURL())
    configuration.model = "fixture"
    XCTAssertEqual(try configuration.validatedURL().path, "/v1/chat/completions")
  }

  /// AI 辅助可以用本机或局域网的 http（如 LM Studio），公网 http 要说明原因；语音识别仍然只走 https。
  func testOnlyTheAIServiceAcceptsLocalNetworkHTTP() throws {
    var configuration = CustomServiceConfiguration()
    configuration.model = "fixture"
    configuration.endpoint = "http://192.168.1.20:1234/v1/chat/completions"
    XCTAssertEqual(try configuration.validatedURL(allowsLocalHTTP: true).absoluteString, configuration.endpoint)
    XCTAssertThrowsError(try configuration.validatedURL())
    let request = try CustomServiceClient.makeRequest(kind: .ai, configuration: configuration, prompt: "p",
                                                      text: "t", wav: nil, token: "fixture-key")
    XCTAssertEqual(request.url?.absoluteString, configuration.endpoint)
    XCTAssertThrowsError(try CustomServiceClient.makeRequest(kind: .voice, configuration: configuration, prompt: "p",
                                                             text: "t", wav: Data([0]), token: "fixture-key"))
    XCTAssertEqual(try ModelCatalogClient.modelsURL(configuration: configuration, kind: .ai).absoluteString,
                   "http://192.168.1.20:1234/v1/models")
    XCTAssertThrowsError(try ModelCatalogClient.modelsURL(configuration: configuration, kind: .voice))

    configuration.endpoint = "http://api.example.com/v1/chat/completions"
    XCTAssertThrowsError(try configuration.validatedURL(allowsLocalHTTP: true)) { error in
      XCTAssertEqual(error.localizedDescription, AIEndpointPolicy.cleartextMessage)
    }
  }

  func testConfigurationRejectsOverlongModelAndEndpoint() {
    var configuration = CustomServiceConfiguration()
    configuration.endpoint = "https://example.invalid/v1/chat/completions"
    configuration.model = String(repeating: "m", count: 257)
    XCTAssertThrowsError(try configuration.validatedURL())

    configuration.model = "fixture"
    configuration.endpoint = "https://example.invalid/" + String(repeating: "a", count: 2_048)
    XCTAssertThrowsError(try configuration.validatedURL())

    configuration.endpoint = "https://example.invalid/" + String(repeating: "界", count: 700)
    XCTAssertThrowsError(try configuration.validatedURL())
  }

  func testDoubaoConfigurationRejectsOversizedCredentialFields() throws {
    var configuration = CustomServiceConfiguration.loadVoicePreset(.doubao)
    configuration.voiceAppKey = String(repeating: "a", count: 8_193)
    configuration.voiceResourceID = "fixture-resource"
    configuration.doubaoBoostingTableID = "fixture-table"
    XCTAssertThrowsError(try configuration.save(.voice, token: "fixture-access"))

    configuration.voiceAppKey = "fixture-app"
    configuration.voiceResourceID = "fixture-resource"
    configuration.doubaoBoostingTableID = String(repeating: "表", count: 2_731)
    XCTAssertThrowsError(try configuration.save(.voice, token: "fixture-access"))

    configuration.doubaoBoostingTableID = "fixture-table"
    configuration.voiceResourceID = String(repeating: "r", count: 8_193)
    XCTAssertThrowsError(try configuration.doubaoHandshake(accessKey: "fixture-access"))
  }

  func testEngineCodecsPreserveTextAndAudioAndRejectMalformedResponses() throws {
    let text = "你好\n\"测试\""
    let data = try AppServicesBridge.polishBody("fixture", endpoint: URL(string: "https://fixture.invalid/v1/chat/completions")!, prompt: "润色", text: text)
    let json = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
    let messages = try XCTUnwrap(json["messages"] as? [[String: String]])
    XCTAssertEqual(messages.last?["content"], text)
    let wav = Data([0x52, 0x49, 0x46, 0x46, 0, 255, 17])
    let multipart = try AppServicesBridge.transcriptionBody(wav, model: "asr-fixture")
    let body = try XCTUnwrap(multipart["body"] as? Data)
    XCTAssertNotNil(body.range(of: wav))
    XCTAssertTrue(try XCTUnwrap(multipart["contentType"] as? String).contains("boundary="))
    XCTAssertEqual(try AppServicesBridge.parseResponse(Data("{\"text\":\"语音测试\"}".utf8), voice: true), "语音测试")
    XCTAssertThrowsError(try AppServicesBridge.parseResponse(Data("{\"error\":\"private\"}".utf8), voice: false))
  }

  func testVoiceResponseRejectsExplicitFailureBeforeReadingTextAliases() throws {
    let replies = [
      #"{"error":{},"text":"部分转写"}"#,
      #"{"error":"synthetic failure","text":"部分转写"}"#,
      #"{"choices":[{"finish_reason":"length","message":{"content":"部分转写"}}]}"#,
      #"{"choices":[{"finish_reason":"content_filter","message":{"content":"部分转写"}}]}"#,
    ]
    for reply in replies {
      XCTAssertThrowsError(try AppServicesBridge.parseResponse(Data(reply.utf8), voice: true), reply)
    }
    XCTAssertEqual(
      try AppServicesBridge.parseResponse(Data(#"{"error":null,"text":"完整转写"}"#.utf8), voice: true),
      "完整转写")
  }

  func testBailianSendsTheRecordingAsChatAudioAndReadsTheMessage() throws {
    XCTAssertTrue(VoiceProviderPreset.bailian.usesChatAudio)
    XCTAssertFalse(VoiceProviderPreset.openAI.usesChatAudio)
    XCTAssertEqual(VoiceProviderPreset.bailian.endpoint,
                   "https://dashscope.aliyuncs.com/compatible-mode/v1/chat/completions")
    XCTAssertEqual(VoiceProviderPreset.bailian.models.first, "qwen3-asr-flash")
    let wav = Data([0x52, 0x49, 0x46, 0x46])
    let body = try AppServicesBridge.chatAudioBody(wav, model: "qwen3-asr-flash")
    let json = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: Any])
    XCTAssertEqual(json["model"] as? String, "qwen3-asr-flash")
    XCTAssertEqual(json["stream"] as? Bool, false)
    let messages = try XCTUnwrap(json["messages"] as? [[String: Any]])
    XCTAssertEqual(messages.count, 1)
    let part = try XCTUnwrap((messages[0]["content"] as? [[String: Any]])?.first)
    XCTAssertEqual(part["type"] as? String, "input_audio")
    XCTAssertEqual((part["input_audio"] as? [String: String])?["data"], "data:audio/wav;base64,UklGRg==")
    var configuration = CustomServiceConfiguration.loadVoicePreset(.bailian, defaults: UserDefaults(suiteName: "msime-bailian-\(UUID().uuidString)")!)
    configuration.model = "qwen3-asr-flash"
    let request = try CustomServiceClient.makeRequest(kind: .voice, configuration: configuration, prompt: "",
                                                      text: "", wav: wav, token: "synthetic-token")
    XCTAssertEqual(request.value(forHTTPHeaderField: "Content-Type"), "application/json")
    // JSONSerialization 输出字典键的顺序随实例而变，两次编码的字节不一定相同，所以比较解析后的内容。
    let sent = try XCTUnwrap(request.httpBody)
    XCTAssertEqual(try JSONSerialization.jsonObject(with: sent) as? NSDictionary, json as NSDictionary)
    let answer = Data("{\"choices\":[{\"message\":{\"role\":\"assistant\",\"content\":\"百炼\"}}]}".utf8)
    XCTAssertEqual(try AppServicesBridge.parseResponse(answer, voice: true), "百炼")
  }

  func testEngineCodecsRejectOversizedRecognitionAndPolishText() throws {
    let oversized = String(repeating: "字", count: 20_000)
    let voice = try JSONSerialization.data(withJSONObject: ["text": oversized])
    let voiceWithChatFallback = try JSONSerialization.data(withJSONObject: [
      "text": oversized,
      "choices": [["message": ["content": "错误协议回退"]]]
    ])
    let polish = try JSONSerialization.data(withJSONObject: [
      "choices": [["message": ["content": oversized]]]
    ])
    XCTAssertThrowsError(try AppServicesBridge.parseResponse(voice, voice: true))
    XCTAssertThrowsError(try AppServicesBridge.parseResponse(voiceWithChatFallback, voice: true))
    XCTAssertThrowsError(try AppServicesBridge.parseResponse(polish, voice: false))
  }

  func testPolishBodyTurnsOffThinkingOnlyForArkSeedModels() throws {
    func thinking(_ endpoint: String, _ model: String) throws -> [String: String]? {
      let data = try AppServicesBridge.polishBody(model, endpoint: XCTUnwrap(URL(string: endpoint)), prompt: "润色", text: "合成文本")
      return try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])["thinking"] as? [String: String]
    }
    let ark = "https://ark.cn-beijing.volces.com/api/v3/chat/completions"
    XCTAssertEqual(try thinking(ark, "doubao-seed-2-0-mini-260428"), ["type": "disabled"])
    XCTAssertEqual(try thinking("https://ark.cn-shanghai.volces.com/api/v3/chat/completions", "Doubao-Seed-2-0-lite-260428"), ["type": "disabled"])
    XCTAssertNil(try thinking(ark, "glm-5-3-flash-260828"))
    XCTAssertNil(try thinking(ark, "ep-20261105123456-abcde"))
    XCTAssertNil(try thinking("https://volces.com.example/v1/chat/completions", "doubao-seed-2-0-mini-260428"))
    XCTAssertNil(try thinking("https://fixture.invalid/v1/chat/completions", "doubao-seed-2-0-mini-260428"))
  }

  func testPolishBodyRejectsAnOversizedPromptBeforeBuildingTheRequest() {
    XCTAssertThrowsError(try AppServicesBridge.polishBody(
      "fixture", endpoint: URL(string: "https://fixture.invalid/v1/chat/completions")!, prompt: String(repeating: "提示", count: 16_385), text: "合成文本"))
  }

  func testPolishBodyRejectsAnOversizedUnicodeTextBeforeBuildingTheRequest() {
    XCTAssertThrowsError(try AppServicesBridge.polishBody(
      "fixture", endpoint: URL(string: "https://fixture.invalid/v1/chat/completions")!, prompt: "润色", text: String(repeating: "😀", count: 8_193)))
  }

  func testTranscriptionBodyRejectsOversizedAudioBeforeBuildingTheRequest() {
    XCTAssertThrowsError(try AppServicesBridge.transcriptionBody(
      Data(repeating: 0x2A, count: 2_100_001), model: "asr-fixture"))
  }

  func testTransportUsesConfiguredEndpointAndReportsHTTPFailure() async throws {
    let session = URLSessionConfiguration.ephemeral
    session.protocolClasses = [FixtureProtocol.self]
    var configuration = CustomServiceConfiguration()
    configuration.endpoint = "https://msime-tests.invalid/success"
    configuration.model = "fixture"
    let result = try await CustomServiceClient.request(kind: .ai, configuration: configuration,
      text: "你好", token: "fixture-token", sessionConfiguration: session)
    XCTAssertEqual(result, "润色结果")
    configuration.endpoint = "https://msime-tests.invalid/denied"
    do {
      _ = try await CustomServiceClient.request(kind: .ai, configuration: configuration,
        text: "你好", token: "fixture-token", sessionConfiguration: session)
      XCTFail("HTTP failure was accepted")
    } catch {
      XCTAssertTrue(error.localizedDescription.contains("401"))
      XCTAssertFalse(error.localizedDescription.contains("private server detail"))
    }
  }

  func testAIRequestRejectsIncompleteAndErrorReplies() async throws {
    let session = URLSessionConfiguration.ephemeral
    session.protocolClasses = [FixtureProtocol.self]
    var configuration = CustomServiceConfiguration()
    configuration.model = "fixture"
    for path in ["length", "filtered", "error-object", "error-empty-object", "error-false",
                 "error-zero", "error-empty-string", "error-string", "empty-choices"] {
      configuration.endpoint = "https://msime-tests.invalid/\(path)"
      do {
        _ = try await CustomServiceClient.request(kind: .ai, configuration: configuration,
          text: "合成完整转写", token: "fixture-token", sessionConfiguration: session)
        XCTFail("不应接受 \(path) 回复中的正文")
      } catch {
        XCTAssertEqual(error.localizedDescription, "服务未返回可用文字。", path)
        XCTAssertFalse(error.localizedDescription.contains("private server detail"), path)
      }
    }
  }

  func testAIRequestPreservesCompatibleReplyStates() async throws {
    let session = URLSessionConfiguration.ephemeral
    session.protocolClasses = [FixtureProtocol.self]
    var configuration = CustomServiceConfiguration()
    configuration.model = "fixture"
    for path in ["success", "stop", "null-finish", "null-error"] {
      configuration.endpoint = "https://msime-tests.invalid/\(path)"
      let result = try await CustomServiceClient.request(kind: .ai, configuration: configuration,
        text: "合成完整转写", token: "fixture-token", sessionConfiguration: session)
      XCTAssertEqual(result, "润色结果", path)
    }
  }

  func testConnectionTestAcceptsAnySuccessAndReportsHTTPFailure() async throws {
    let session = URLSessionConfiguration.ephemeral
    session.protocolClasses = [FixtureProtocol.self]
    var configuration = CustomServiceConfiguration()
    configuration.endpoint = "https://msime-tests.invalid/success"
    configuration.model = "fixture"
    try await CustomServiceClient.test(kind: .ai, configuration: configuration, token: "fixture-token",
                                       sessionConfiguration: session)
    // The fixture's chat reply is not a transcript; a voice test still passes on the status alone.
    try await CustomServiceClient.test(kind: .voice, configuration: configuration, token: "fixture-token",
                                       sessionConfiguration: session)
    configuration.endpoint = "https://msime-tests.invalid/denied"
    do {
      try await CustomServiceClient.test(kind: .ai, configuration: configuration, token: "fixture-token",
                                         sessionConfiguration: session)
      XCTFail("HTTP failure was accepted")
    } catch {
      XCTAssertTrue(error.localizedDescription.contains("401"))
    }
  }

  /// 与共享 Rust 的 `rejected_status_message` 相同：402 和 5xx 不再把用户打发去改接口地址；对话接口的 404 说清地址要到 /chat/completions、模型要填模型 ID（#10876）。
  func testConnectionTestNamesBalanceAndServerFailuresByStatus() async throws {
    XCTAssertEqual(CredentialStatusPolicy.chatNotFound, "服务找不到所填的接口地址或模型（HTTP 404）。接口地址要填完整的对话接口，通常以 /chat/completions 结尾；模型要填服务商控制台列出的模型 ID，并确认账号已开通该模型。")
    let session = URLSessionConfiguration.ephemeral
    session.protocolClasses = [FixtureProtocol.self]
    var configuration = CustomServiceConfiguration()
    configuration.model = "fixture"
    let cases: [(CustomServiceKind, Int, String)] = [
      (.ai, 401, "认证失败（HTTP 401），请检查 API Key 和访问权限。"),
      (.ai, 402, "账户余额不足（HTTP 402），请到服务商控制台充值后重试。"),
      (.ai, 429, "服务限流或额度不足（HTTP 429），请稍后重试。"),
      (.ai, 503, "服务暂时不可用（HTTP 503），请稍后重试；一直如此时，请确认该服务支持所填的模型。"),
      (.ai, 404, CredentialStatusPolicy.chatNotFound),
      (.ai, 422, "服务拒绝请求，请检查接口地址和模型配置（HTTP 422）"),
      (.voice, 500, "服务暂时不可用（HTTP 500），请稍后重试；一直如此时，请确认该服务支持所填的模型。"),
      (.voice, 404, "转写测试未成功，请检查接口地址、模型和服务对静音音频的支持（HTTP 404）"),
    ]
    for (kind, status, expected) in cases {
      configuration.endpoint = "https://msime-tests.invalid/status/\(status)"
      do {
        try await CustomServiceClient.test(kind: kind, configuration: configuration, token: "fixture-token",
                                           sessionConfiguration: session)
        XCTFail("HTTP \(status) was accepted")
      } catch {
        XCTAssertEqual(error.localizedDescription, expected, "\(kind) \(status)")
      }
    }
  }

  /// 豆包握手被拒、错误帧都要说出状态码或错误码；错误帧以前被当成空的最终结果，测试会报连接成功。
  func testDoubaoConnectionTestNamesRejectionsAndErrorFrames() async throws {
    var configuration = CustomServiceConfiguration.loadVoicePreset(.doubao)
    configuration.voiceAppKey = "fixture-app"
    configuration.voiceResourceID = "fixture-resource"
    func errorFrame(_ code: UInt32) -> Data {
      var frame = Data([0x11, 0xF0, 0x00, 0x00])
      withUnsafeBytes(of: code.bigEndian) { frame.append(contentsOf: $0) }
      let message = Data("synthetic-diagnostic".utf8)
      withUnsafeBytes(of: UInt32(message.count).bigEndian) { frame.append(contentsOf: $0) }
      return frame + message
    }
    let codec = DoubaoVoiceCoordinator.FrameCodec(
      startFrame: { Data([0x01]) },
      audioFrame: { _, _, _ in Data([0x02]) },
      decodeFrame: DoubaoHostFrameCodec.decodeFrame
    )
    let cases: [(DoubaoErrorFixtureTransport.Reply, String)] = [
      (.rejected(401), "豆包认证失败（HTTP 401），请确认密钥来自豆包语音控制台，且鉴权方式与之对应。"),
      (.rejected(403), "豆包拒绝访问（HTTP 403），请检查密钥的权限，以及资源 ID 对应的服务是否已开通。"),
      (.rejected(503), "豆包服务暂时不可用（HTTP 503），请稍后重试。"),
      (.rejected(404), "豆包拒绝了连接（HTTP 404），请检查接口地址和资源 ID。"),
      (.frame(errorFrame(45_000_001)), "豆包返回错误码 45000001，请检查资源 ID 和识别选项。"),
      (.frame(errorFrame(55_000_031)), "豆包服务暂时不可用（错误码 55000031），请稍后重试。"),
      (.timedOut, "豆包测试超时，请检查网络后重试。"),
    ]
    for (reply, expected) in cases {
      do {
        try await CustomServiceClient.test(kind: .voice, configuration: configuration, token: "fixture-access",
                                           doubaoClient: DoubaoVoiceClient(transport: DoubaoErrorFixtureTransport(reply), codec: codec))
        XCTFail("\(reply) was accepted")
      } catch {
        XCTAssertEqual(error.localizedDescription, expected, "\(reply)")
        XCTAssertFalse(error.localizedDescription.contains("synthetic-diagnostic"))
      }
    }
  }

  func testConnectionTestSendsOneSecondOfSilence() throws {
    let pcm = Data(count: 32_000)
    let wav = CustomServiceClient.silentWAV(pcm)
    XCTAssertEqual(wav.count, 44 + pcm.count)
    XCTAssertEqual(WAVPCMExtractor.extract(from: wav), pcm)
  }

  // MARK: - 腾讯云混元流式

  private func tencentConfiguration() -> CustomServiceConfiguration {
    var configuration = CustomServiceConfiguration()
    configuration.voiceProvider = .tencent
    configuration.endpoint = VoiceProviderPreset.tencentEndpoint
    configuration.model = "Hy-ASR-3.0-preview"
    configuration.tencentAppID = "1259220000"
    configuration.tencentSecretID = "AKIDsyntheticSecretId"
    return configuration
  }

  private func waitUntil(timeout: TimeInterval = 3, _ condition: @escaping () -> Bool) async throws {
    let deadline = Date().addingTimeInterval(timeout)
    while !condition() {
      guard Date() < deadline else { throw ServiceFailure(message: "fixture timed out") }
      try await Task.sleep(nanoseconds: 1_000_000)
    }
  }

  // 签名地址来自共享层，但宿主在发音频前仍只接受官方 wss 主机、`/asr/v2/` 路径和默认端口。
  func testTencentSignedURLAcceptsOnlyTheOfficialEndpoint() {
    for raw in ["", "ws://asr.cloud.tencent.com/asr/v2/1259220000",
                "wss://evil.example/asr/v2/1259220000",
                "wss://asr.cloud.tencent.com.evil.example/asr/v2/1259220000",
                "wss://asr.cloud.tencent.com/asr/v1/1259220000",
                "wss://asr.cloud.tencent.com/other/1259220000",
                "wss://user:pass@asr.cloud.tencent.com/asr/v2/1259220000",
                "wss://asr.cloud.tencent.com:8443/asr/v2/1259220000",
                "wss://asr.cloud.tencent.com/asr/v2/1259220000#fragment"] {
      XCTAssertThrowsError(try TencentHostCodec.validatedWebSocketURL(raw), raw)
    }
    XCTAssertNoThrow(try TencentHostCodec.validatedWebSocketURL(
      "wss://asr.cloud.tencent.com/asr/v2/1259220000?signature=synthetic&nonce=1"))
  }

  func testTencentStreamsOnlyAfterHandshakeAndSendsEndLast() async throws {
    let transport = TencentFixtureTransport()
    transport.responses = ["segment0", "segment1", "final"]
    let codec = TencentFixtureCodec()
    let (pcm, continuation) = AsyncStream<Data>.makeStream()
    var partials: [String] = []
    let task = Task {
      try await TencentVoiceClient(transport: transport, codec: codec)
        .transcribeLive(configuration: tencentConfiguration(), secretKey: "fixture-key", pcm: pcm) { partials.append($0) }
    }
    continuation.yield(Data(repeating: 0x2A, count: 6_400))
    continuation.yield(Data(repeating: 0x2A, count: 2))
    continuation.finish()
    let result = try await task.value
    XCTAssertEqual(result, "你好世界。")
    XCTAssertFalse(transport.binaryBeforeHandshake, "握手确认前不能发送 PCM")
    XCTAssertEqual(transport.sentFrameSizes, [6_400, 2])
    XCTAssertEqual(transport.sentTexts, [TencentVoiceClient.endFrame])
    XCTAssertEqual(transport.finishCount, 1)
    XCTAssertEqual(partials, ["你好", "你好世界", "你好世界。"])
  }

  func testTencentServiceErrorIsNotCancellation() async throws {
    let transport = TencentFixtureTransport()
    transport.responses = ["error"]
    let codec = TencentFixtureCodec()
    let (pcm, continuation) = AsyncStream<Data>.makeStream()
    continuation.yield(Data(repeating: 0x2A, count: 6_400))
    continuation.finish()
    do {
      _ = try await TencentVoiceClient(transport: transport, codec: codec)
        .transcribeLive(configuration: tencentConfiguration(), secretKey: "fixture-key", pcm: pcm) { _ in
          XCTFail("错误帧不能回调 partial")
        }
      XCTFail("错误帧被当成成功")
    } catch is CancellationError {
      XCTFail("服务错误被吞成了取消")
    } catch let error as TencentVoiceError {
      XCTAssertEqual(error, .service(code: 4002))
    } catch {
      XCTFail("错误类型不对：\(error)")
    }
  }

  func testTencentPrematureFinalIsRejectedBeforePartial() async throws {
    let transport = TencentFixtureTransport()
    transport.responses = ["prematureFinal"]
    let codec = TencentFixtureCodec()
    let (pcm, continuation) = AsyncStream<Data>.makeStream()
    defer { continuation.finish() }
    do {
      _ = try await TencentVoiceClient(transport: transport, codec: codec)
        .transcribeLive(configuration: tencentConfiguration(), secretKey: "fixture-key", pcm: pcm) { _ in
          XCTFail("提前 final 之前不能回调 partial")
        }
      XCTFail("提前 final 被接受")
    } catch let error as TencentVoiceError {
      XCTAssertEqual(error, .prematureFinal)
    } catch {
      XCTFail("错误类型不对：\(error)")
    }
  }

  func testTencentEmptyFinalDoesNotReuseTheLatestPartial() async throws {
    let transport = TencentFixtureTransport()
    transport.responses = ["segment0", "finalEmpty"]
    let codec = TencentFixtureCodec()
    let (pcm, continuation) = AsyncStream<Data>.makeStream()
    continuation.yield(Data(repeating: 0x2A, count: 6_400))
    continuation.finish()
    var partials: [String] = []
    let result = try await TencentVoiceClient(transport: transport, codec: codec)
      .transcribeLive(configuration: tencentConfiguration(), secretKey: "fixture-key", pcm: pcm) { partials.append($0) }
    XCTAssertEqual(result, "")
    XCTAssertEqual(partials, ["你好"])
  }

  func testTencentCloseIsNotFinal() async throws {
    let transport = TencentFixtureTransport()
    transport.closeAfterHandshake = true
    let codec = TencentFixtureCodec()
    let (pcm, continuation) = AsyncStream<Data>.makeStream()
    defer { continuation.finish() }
    do {
      _ = try await TencentVoiceClient(transport: transport, codec: codec)
        .transcribeLive(configuration: tencentConfiguration(), secretKey: "fixture-key", pcm: pcm) { _ in }
      XCTFail("关闭被当成最终结果")
    } catch let error as TencentVoiceError {
      XCTAssertEqual(error, .connection)
    } catch {
      XCTFail("错误类型不对：\(error)")
    }
  }

  func testTencentCancelCancelsTransportImmediately() async throws {
    let transport = TencentFixtureTransport()
    transport.neverResponds = true
    let codec = TencentFixtureCodec()
    let (pcm, continuation) = AsyncStream<Data>.makeStream()
    defer { continuation.finish() }
    let task = Task {
      try await TencentVoiceClient(transport: transport, codec: codec)
        .transcribeLive(configuration: tencentConfiguration(), secretKey: "fixture-key", pcm: pcm) { _ in }
    }
    try await waitUntil { transport.handshakeDelivered }
    task.cancel()
    do {
      _ = try await task.value
      XCTFail("取消被当成成功")
    } catch is CancellationError {
    } catch {
      XCTFail("错误类型不对：\(error)")
    }
    XCTAssertGreaterThan(transport.cancelCount, 0)
  }

  func testTencentHandshakeTimeoutFailsWithoutSendingPCM() async throws {
    let transport = TencentFixtureTransport()
    transport.stallHandshake = true
    let codec = TencentFixtureCodec()
    let (pcm, continuation) = AsyncStream<Data>.makeStream()
    continuation.yield(Data(repeating: 0x2A, count: 6_400))
    continuation.finish()
    let task = Task {
      try await TencentVoiceClient(transport: transport, codec: codec,
                                   timeouts: .init(start: .milliseconds(100),
                                                   handshake: .milliseconds(100),
                                                   finalResult: .milliseconds(100)))
        .transcribeLive(configuration: tencentConfiguration(), secretKey: "fixture-key", pcm: pcm) { _ in
          XCTFail("握手超时前不能回调 partial")
        }
    }
    try await waitUntil { transport.handshakeDelivered }
    do {
      _ = try await task.value
      XCTFail("握手卡住却当成成功")
    } catch is CancellationError {
      XCTFail("握手超时被吞成了取消")
    } catch let error as TencentVoiceError {
      XCTAssertEqual(error, .timeout)
    } catch {
      XCTFail("错误类型不对：\(error)")
    }
    XCTAssertFalse(transport.binaryBeforeHandshake)
    XCTAssertTrue(transport.sentFrameSizes.isEmpty)
    XCTAssertTrue(transport.sentTexts.isEmpty)
    XCTAssertEqual(transport.finishCount, 0)
    XCTAssertGreaterThan(transport.cancelCount, 0)
  }

  func testTencentFinalWatchdogCancelsAndDoesNotCommitPartial() async throws {
    let transport = TencentFixtureTransport()
    transport.responses = ["segment0"]
    transport.stallWhenNoResponses = true
    let codec = TencentFixtureCodec()
    let (pcm, continuation) = AsyncStream<Data>.makeStream()
    var partials: [String] = []
    let task = Task {
      try await TencentVoiceClient(transport: transport, codec: codec,
                                   timeouts: .init(start: .milliseconds(100),
                                                   handshake: .milliseconds(100),
                                                   finalResult: .milliseconds(100)))
        .transcribeLive(configuration: tencentConfiguration(), secretKey: "fixture-key", pcm: pcm) { partials.append($0) }
    }
    continuation.yield(Data(repeating: 0x2A, count: 6_400))
    continuation.finish()
    do {
      let result = try await task.value
      XCTFail("没有 final 却返回了 \(result)")
    } catch is CancellationError {
      XCTFail("final 超时被吞成了取消")
    } catch let error as TencentVoiceError {
      XCTAssertEqual(error, .timeout)
    } catch {
      XCTFail("错误类型不对：\(error)")
    }
    XCTAssertEqual(transport.sentFrameSizes, [6_400])
    XCTAssertEqual(transport.sentTexts, [TencentVoiceClient.endFrame])
    XCTAssertEqual(partials, ["你好"])
    XCTAssertTrue(transport.endFinished)
    XCTAssertEqual(transport.finishCount, 0)
    XCTAssertGreaterThan(transport.cancelCount, 0)
  }

  func testTencentFinalWhileEndSendIsInFlightWaitsForSend() async throws {
    let transport = TencentFixtureTransport()
    transport.responses = ["final"]
    transport.blockEndSend = true
    let codec = TencentFixtureCodec()
    let (pcm, continuation) = AsyncStream<Data>.makeStream()
    let finalSeen = TencentFlag()
    let task = Task {
      try await TencentVoiceClient(transport: transport, codec: codec)
        .transcribeLive(configuration: tencentConfiguration(), secretKey: "fixture-key", pcm: pcm) { text in
          if text == "你好世界。" { finalSeen.set() }
        }
    }
    continuation.yield(Data(repeating: 0x2A, count: 6_400))
    continuation.finish()
    try await waitUntil { transport.endStarted }
    try await waitUntil { finalSeen.value }
    transport.releaseEndSend()
    let result = try await task.value
    XCTAssertEqual(result, "你好世界。")
    XCTAssertTrue(transport.endFinished)
    XCTAssertEqual(transport.finishCount, 1)
  }

  func testTencentEndSendFailureAfterFinalFailsTheWholeRun() async throws {
    let transport = TencentFixtureTransport()
    transport.responses = ["final"]
    transport.blockEndSend = true
    let codec = TencentFixtureCodec()
    let (pcm, continuation) = AsyncStream<Data>.makeStream()
    let finalSeen = TencentFlag()
    let task = Task {
      try await TencentVoiceClient(transport: transport, codec: codec)
        .transcribeLive(configuration: tencentConfiguration(), secretKey: "fixture-key", pcm: pcm) { text in
          if text == "你好世界。" { finalSeen.set() }
        }
    }
    continuation.yield(Data(repeating: 0x2A, count: 6_400))
    continuation.finish()
    try await waitUntil { transport.endStarted }
    try await waitUntil { finalSeen.value }
    transport.releaseEndSend(throwing: .connection)
    do {
      _ = try await task.value
      XCTFail("发送 end 失败却提交了 final")
    } catch let error as TencentVoiceError {
      XCTAssertEqual(error, .connection)
    } catch {
      XCTFail("错误类型不对：\(error)")
    }
    XCTAssertEqual(transport.finishCount, 0)
  }

  func testTencentPacesEachFrameAfterThePreviousSend() async throws {
    let transport = TencentFixtureTransport()
    transport.responses = ["final"]
    let codec = TencentFixtureCodec()
    let (pcm, continuation) = AsyncStream<Data>.makeStream()
    continuation.yield(Data(repeating: 0x2A, count: 6_400))
    continuation.yield(Data(repeating: 0x2A, count: 6_400))
    continuation.finish()
    _ = try await TencentVoiceClient(transport: transport, codec: codec)
      .transcribeLive(configuration: tencentConfiguration(), secretKey: "fixture-key", pcm: pcm) { _ in }
    let times = transport.sentTimes
    XCTAssertEqual(times.count, 2)
    XCTAssertGreaterThanOrEqual(times[1].timeIntervalSince(times[0]), 0.18,
                                "第二帧要等上一帧实际发送后约 200ms，不能突发补发")
    XCTAssertLessThan(times[1].timeIntervalSince(times[0]), 0.35,
                      "第二帧应在约 200ms 后发出；约 400ms 说明间隔被加了两次")
  }

  /// 发送耗时不能逐帧累积：锚应发时刻时 4 帧约 600 ms，锚完成时刻则是约 1050 ms。
  func testTencentPacingDoesNotAccumulateSendLatency() async throws {
    let transport = TencentFixtureTransport()
    transport.responses = ["final"]
    transport.binarySendDelayMillis = 150
    let codec = TencentFixtureCodec()
    let (pcm, continuation) = AsyncStream<Data>.makeStream()
    for _ in 0..<4 {
      continuation.yield(Data(repeating: 0x2A, count: 6_400))
    }
    continuation.finish()
    _ = try await TencentVoiceClient(transport: transport, codec: codec)
      .transcribeLive(configuration: tencentConfiguration(), secretKey: "fixture-key", pcm: pcm) { _ in }
    let times = transport.sentTimes
    XCTAssertEqual(times.count, 4)
    let span = times[3].timeIntervalSince(times[0])
    XCTAssertLessThan(span, 0.85, "发送耗时不能逐帧累积（旧实现约 1.05 s，新实现约 0.6 s）")
    XCTAssertGreaterThan(span, 0.45, "仍要按约 200ms 一帧排期")
  }

  /// 单帧发送卡住时由 send 超时取消连接并报超时，不能一直停在“正在识别”。
  func testTencentStalledBinarySendTimesOut() async throws {
    let transport = TencentFixtureTransport()
    transport.blockBinarySend = true
    let codec = TencentFixtureCodec()
    let (pcm, continuation) = AsyncStream<Data>.makeStream()
    continuation.yield(Data(repeating: 0x2A, count: 6_400))
    continuation.finish()
    let started = Date()
    do {
      _ = try await TencentVoiceClient(
        transport: transport, codec: codec,
        timeouts: .init(start: .milliseconds(100), handshake: .milliseconds(100),
                        send: .milliseconds(50), finalResult: .milliseconds(100))
      ).transcribeLive(configuration: tencentConfiguration(), secretKey: "fixture-key", pcm: pcm) { _ in }
      XCTFail("发送卡住却提交了结果")
    } catch let error as TencentVoiceError {
      XCTAssertEqual(error, .timeout)
    } catch {
      XCTFail("错误类型不对：\(error)")
    }
    XCTAssertLessThan(Date().timeIntervalSince(started), 1.0, "超时后要立刻收尾")
    XCTAssertGreaterThan(transport.cancelCount, 0, "超时要取消传输，让阻塞的发送返回")
    XCTAssertEqual(transport.finishCount, 0)
  }

  func testTencentCredentialsStayOutOfCodableConfigurationAndOtherProviders() throws {
    var configuration = tencentConfiguration()
    configuration.tencentAppID = "1259220000"
    configuration.tencentSecretID = "AKIDsyntheticSecretId"
    let data = try JSONEncoder().encode(configuration)
    let encoded = try XCTUnwrap(String(data: data, encoding: .utf8))
    XCTAssertFalse(encoded.contains("1259220000"))
    XCTAssertFalse(encoded.contains("AKIDsyntheticSecretId"))
    let decoded = try JSONDecoder().decode(CustomServiceConfiguration.self, from: data)
    XCTAssertEqual(decoded.tencentAppID, "")
    XCTAssertEqual(decoded.tencentSecretID, "")

    let suite = "msime-tencent-slots-\(UUID().uuidString)"
    let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    defaults.set("1259220000", forKey: "service.voice.presets.tencent.app_id")
    defaults.set("AKIDsyntheticSecretId", forKey: "service.voice.presets.tencent.secret_id")
    defaults.set(VoiceProviderPreset.local.rawValue, forKey: "service.voice.provider")
    let local = CustomServiceConfiguration.load(.voice, defaults: defaults)
    XCTAssertEqual(local.tencentAppID, "")
    XCTAssertEqual(local.tencentSecretID, "")
  }

  func testTencentConfigurationPinsTheOfficialEndpointAndKeepsItsOwnSlots() throws {
    let suite = "msime-tencent-config-\(UUID().uuidString)"
    let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    defaults.set("wss://example.invalid/asr/v2", forKey: "service.voice.presets.tencent.endpoint")
    defaults.set("1259220000", forKey: "service.voice.presets.tencent.app_id")
    defaults.set("AKIDsyntheticSecretId", forKey: "service.voice.presets.tencent.secret_id")
    let preset = CustomServiceConfiguration.loadVoicePreset(.tencent, defaults: defaults)
    XCTAssertEqual(preset.endpoint, VoiceProviderPreset.tencentEndpoint)
    XCTAssertEqual(preset.model, VoiceProviderPreset.tencent.models.first)
    XCTAssertEqual(preset.tencentAppID, "1259220000")
    XCTAssertEqual(preset.tencentSecretID, "AKIDsyntheticSecretId")

    defaults.set("wss://example.invalid/old", forKey: "service.voice.endpoint")
    defaults.set(VoiceProviderPreset.tencent.rawValue, forKey: "service.voice.provider")
    let loaded = CustomServiceConfiguration.load(.voice, defaults: defaults)
    XCTAssertEqual(loaded.endpoint, VoiceProviderPreset.tencentEndpoint)
    XCTAssertFalse(try loaded.validatedURL().absoluteString.contains("example.invalid"))

    var saved = preset
    saved.model = "Hy-ASR-3.0-preview"
    try saved.save(.voice, token: "", defaults: defaults)
    XCTAssertEqual(defaults.string(forKey: "service.voice.endpoint"), VoiceProviderPreset.tencentEndpoint)
    XCTAssertEqual(defaults.string(forKey: "service.voice.presets.tencent.app_id"), "1259220000")
    XCTAssertEqual(defaults.string(forKey: "service.voice.presets.tencent.secret_id"), "AKIDsyntheticSecretId")
    XCTAssertNil(defaults.string(forKey: "service.voice.app_key"), "不能挪用豆包字段")
  }

  func testTencentBatchUploadAndModelListAreRejected() async throws {
    let configuration = tencentConfiguration()
    do {
      _ = try await CustomServiceClient.request(kind: .voice, configuration: configuration,
                                                pcm: Data([0x01]), token: "fixture-key")
      XCTFail("腾讯云接受了整段上传")
    } catch {
      XCTAssertTrue(error.localizedDescription.contains("边说边识别"))
    }
    XCTAssertThrowsError(try ModelCatalogClient.modelsURL(configuration: configuration, kind: .voice))
    do {
      _ = try await ModelCatalogClient.fetch(configuration: configuration, kind: .voice, token: "fixture-key")
      XCTFail("腾讯云调用了模型列表")
    } catch {
      XCTAssertFalse(error.localizedDescription.isEmpty)
    }
  }

  func testTencentCredentialTestRequestShapeAndSecretKeyControlCharacters() throws {
    let request = TencentHostCodec.credentialTestRequest(
      appID: "1259220000", secretID: "AKIDsyntheticSecretId", secretKey: "fixture-key",
      model: "Hy-ASR-3.0-preview", enableITN: true, enablePunctuation: false)
    XCTAssertEqual(request["service"] as? String, "voice.asr")
    let config = try XCTUnwrap(request["config"] as? [String: Any])
    XCTAssertEqual(config["provider"] as? String, "tencent")
    XCTAssertEqual(config["app_id"] as? String, "1259220000")
    XCTAssertEqual(config["secret_id"] as? String, "AKIDsyntheticSecretId")
    XCTAssertEqual(config["token"] as? String, "fixture-key")
    XCTAssertEqual(config["enable_itn"] as? Bool, true)
    XCTAssertEqual(config["enable_punc"] as? Bool, false)
    XCTAssertNil(config["endpoint"], "不传旧 endpoint")
    XCTAssertTrue(CustomServiceConfiguration.validTencentSecretKey("fixture-key"))
    XCTAssertTrue(CustomServiceConfiguration.validTencentSecretKey("line1line2"))
    XCTAssertFalse(CustomServiceConfiguration.validTencentSecretKey("line1\nline2"))
    XCTAssertFalse(CustomServiceConfiguration.validTencentSecretKey("line1\rline2"))
  }

  func testTencentFieldsUseTheRustTrimSetAndValidateTheModel() throws {
    // Rust `str::trim` 不含 U+200B；这里必须用同一集合，否则带零宽空格的凭据会“保存成功、签名失败”。
    XCTAssertEqual(CustomServiceConfiguration.trimTencentField(" \t1259220000\n "), "1259220000")
    XCTAssertFalse(CustomServiceConfiguration.validTencentAppID("\u{200B}1259220000\u{200B}"))
    XCTAssertTrue(CustomServiceConfiguration.validTencentSecretID(" AKIDsyntheticSecretId "))
    XCTAssertTrue(CustomServiceConfiguration.validTencentModel(""))
    XCTAssertTrue(CustomServiceConfiguration.validTencentModel(" Hy-ASR-3.0-preview "))
    XCTAssertTrue(CustomServiceConfiguration.validTencentModel("16k_zh_en"))
    XCTAssertFalse(CustomServiceConfiguration.validTencentModel("Hy ASR"))
    XCTAssertFalse(CustomServiceConfiguration.validTencentModel("模型"))
    XCTAssertFalse(CustomServiceConfiguration.validTencentModel("bad/model"))
    XCTAssertFalse(CustomServiceConfiguration.validTencentModel(String(repeating: "x", count: 129)))

    let suite = "msime-tencent-trim-\(UUID().uuidString)"
    let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    var configuration = tencentConfiguration()
    configuration.tencentAppID = " 1259220000 "
    configuration.tencentSecretID = "\tAKIDsyntheticSecretId\n"
    configuration.model = " Hy-ASR-3.0-preview "
    try configuration.save(.voice, token: "", defaults: defaults)
    XCTAssertEqual(defaults.string(forKey: "service.voice.presets.tencent.app_id"), "1259220000")
    XCTAssertEqual(defaults.string(forKey: "service.voice.presets.tencent.secret_id"), "AKIDsyntheticSecretId")
    XCTAssertEqual(defaults.string(forKey: "service.voice.presets.tencent.model"), "Hy-ASR-3.0-preview")

    // 非法模型必须在保存前被拒，不能只留给共享签名器在录音时报“凭据不合法”。
    var invalid = tencentConfiguration()
    invalid.model = "Hy ASR"
    XCTAssertThrowsError(try invalid.save(.voice, token: "", defaults: defaults))
  }

  /// C ABI 信封形状：签名地址由共享 Rust 生成，Swift 只负责解 `{ok, value:{url}}`。这里用真实
  /// 静态库跑一次，替身 codec 测不到这一层；失败时共享层只回固定文案，不回显凭据。
  func testTencentHostCodecReadsTheRealSigningEnvelope() throws {
    let url = try TencentHostCodec().signedURL(
      appID: "1259220000", secretID: "AKIDsyntheticSecretId", secretKey: "syntheticSecretKey",
      model: "Hy-ASR-3.0-preview", enableITN: true, enablePunctuation: false)
    XCTAssertTrue(url.absoluteString.hasPrefix("wss://asr.cloud.tencent.com/asr/v2/1259220000?"),
                  url.absoluteString)
    XCTAssertTrue(url.absoluteString.contains("signature="), url.absoluteString)
    XCTAssertFalse(url.absoluteString.contains("syntheticSecretKey"), "SecretKey 不能出现在签名地址里")
    XCTAssertEqual(url.scheme, "wss")
    XCTAssertEqual(url.host, "asr.cloud.tencent.com")
    XCTAssertEqual(URLComponents(url: url, resolvingAgainstBaseURL: false)?.path, "/asr/v2/1259220000")
    XCTAssertThrowsError(try TencentHostCodec().signedURL(
      appID: "", secretID: "AKIDsyntheticSecretId", secretKey: "syntheticSecretKey",
      model: "Hy-ASR-3.0-preview", enableITN: true, enablePunctuation: true)) { error in
      XCTAssertEqual(error as? TencentVoiceError, .invalidConfiguration)
    }
  }

  /// decode 的信封是 `{ok, value:{handshake,last,error_code,segments,text}}`；分句拼接和错误帧都由
  /// 共享 Rust 决定，Swift 只解字段。这里同样走真实静态库，钉住键名和类型。
  func testTencentHostCodecReadsTheRealDecodeEnvelope() throws {
    let codec = TencentHostCodec()
    let handshake = try codec.decode(segments: [], message: #"{"code":0,"message":"success"}"#)
    XCTAssertTrue(handshake.handshake)
    XCTAssertFalse(handshake.last)
    XCTAssertNil(handshake.errorCode)
    XCTAssertEqual(handshake.segments, [])
    XCTAssertEqual(handshake.text, "")

    let partial = try codec.decode(
      segments: [], message: #"{"code":0,"result":{"index":0,"slice_type":1,"voice_text_str":"合成中间结果"}}"#)
    XCTAssertFalse(partial.handshake || partial.last)
    XCTAssertEqual(partial.segments, [TencentVoiceSegment(text: "合成中间结果", stable: false)])
    XCTAssertEqual(partial.text, "合成中间结果")

    let stable = try codec.decode(
      segments: partial.segments,
      message: #"{"code":0,"result":{"index":0,"slice_type":2,"voice_text_str":"合成稳态句"}}"#)
    XCTAssertEqual(stable.segments, [TencentVoiceSegment(text: "合成稳态句", stable: true)])
    XCTAssertEqual(stable.text, "合成稳态句")

    let final = try codec.decode(
      segments: stable.segments,
      message: #"{"code":0,"final":1,"result":{"index":1,"slice_type":2,"voice_text_str":" 结尾"}}"#)
    XCTAssertTrue(final.last)
    XCTAssertEqual(final.segments.count, 2)
    XCTAssertEqual(final.text, "合成稳态句 结尾")

    let error = try codec.decode(segments: [], message: #"{"code":4002,"message":"synthetic diagnostic"}"#)
    XCTAssertEqual(error.errorCode, 4002)
    XCTAssertEqual(error.segments, [])
    XCTAssertEqual(error.text, "")

    XCTAssertThrowsError(try codec.decode(segments: [], message: "{invalid")) { error in
      XCTAssertEqual(error as? TencentVoiceError, .protocolViolation)
    }
  }

  /// 凭据测试信封是 `{ok, value:{ok, message}}`；配置不合法时共享层直接回固定文案、不联网，
  /// 所以这条可以在没有网络和真实账号时跑。
  func testTencentHostCodecReadsTheRealCredentialTestEnvelope() async throws {
    do {
      _ = try await TencentHostCodec().testCredential(
        appID: "", secretID: "AKIDsyntheticSecretId", secretKey: "syntheticSecretKey",
        model: "Hy-ASR-3.0-preview", enableITN: true, enablePunctuation: true)
      XCTFail("缺 AppID 却通过了凭据测试")
    } catch let error as TencentVoiceError {
      guard case .credentialTest(let message) = error else {
        return XCTFail("错误类型不对：\(error)")
      }
      XCTAssertTrue(message.contains("AppID"), message)
      XCTAssertFalse(message.contains("AKIDsyntheticSecretId"), "不能回显 SecretID")
      XCTAssertFalse(message.contains("syntheticSecretKey"), "不能回显 SecretKey")
    }
  }

  func testDoubaoConnectionTestTreatsAnEmptyTranscriptAsAccepted() async throws {
    let transport = DoubaoRequestFixtureTransport()
    let codec = DoubaoVoiceCoordinator.FrameCodec(
      startFrame: { Data([0x01]) },
      audioFrame: { _, _, _ in Data([0x02]) },
      decodeFrame: { _ in (true, "") }
    )
    var configuration = CustomServiceConfiguration.loadVoicePreset(.doubao)
    configuration.voiceAppKey = "fixture-app"
    configuration.voiceResourceID = "fixture-resource"
    try await CustomServiceClient.test(kind: .voice, configuration: configuration, token: "fixture-access",
                                       doubaoClient: DoubaoVoiceClient(transport: transport, codec: codec))
    XCTAssertEqual(transport.handshake?.accessKey, "fixture-access")
  }
}

private final class DoubaoRequestFixtureTransport: DoubaoVoiceTransport {
  var handshake: DoubaoHandshake?
  var sent: [Data] = []

  func start(endpoint: URL) async throws {}
  func start(endpoint: URL, handshake: DoubaoHandshake) async throws { self.handshake = handshake }
  func send(binary frame: Data) async throws { sent.append(frame) }
  func receive() async throws -> Data { Data([0xFF]) }
  func finish() {}
}

private final class DoubaoErrorFixtureTransport: DoubaoVoiceTransport {
  enum Reply { case rejected(Int), frame(Data), timedOut }
  private let reply: Reply

  init(_ reply: Reply) { self.reply = reply }

  func start(endpoint: URL) async throws {}
  func start(endpoint: URL, handshake: DoubaoHandshake) async throws {
    if case .rejected(let status) = reply { throw DoubaoWebSocketTransport.Failure.rejected(status: status) }
  }
  func send(binary frame: Data) async throws {}
  func receive() async throws -> Data {
    switch reply {
    case .frame(let frame): return frame
    case .timedOut: throw URLError(.timedOut)
    case .rejected: throw DoubaoWebSocketTransport.Failure.notConnected
    }
  }
  func finish() {}
}

private final class DoubaoOversizedFrameFixtureTransport: DoubaoVoiceTransport {
  private var first = true

  func start(endpoint: URL) async throws {}
  func start(endpoint: URL, handshake: DoubaoHandshake) async throws {}
  func send(binary frame: Data) async throws {}
  func receive() async throws -> Data {
    if first {
      first = false
      return Data(repeating: 0x2A, count: 1_048_577)
    }
    return Data([0xFF])
  }
  func finish() {}
}

/// Answers with a partial result at once and holds the final one until the last packet has gone out, the order a live session sees.
private final class DoubaoLiveFixtureTransport: DoubaoVoiceTransport, @unchecked Sendable {
  private let lock = NSLock()
  private var sent: [Data] = []
  private var received = 0
  var handshake: DoubaoHandshake?

  var sentFrames: [Data] { lock.withLock { sent } }

  func start(endpoint: URL) async throws {}
  func start(endpoint: URL, handshake: DoubaoHandshake) async throws { self.handshake = handshake }
  func send(binary frame: Data) async throws { lock.withLock { sent.append(frame) } }
  func receive() async throws -> Data {
    let first = lock.withLock { () -> Bool in
      received += 1
      return received == 1
    }
    if first { return Data([0xA1]) }
    while !lock.withLock({ sent.contains(Data([0xFD])) }) { try await Task.sleep(nanoseconds: 1_000_000) }
    return Data([0xFF])
  }
  func finish() {}
}

final class CatalogFixtureProtocol: URLProtocol, @unchecked Sendable {
  override class func canInit(with request: URLRequest) -> Bool { true }
  override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
  override func startLoading() {
    let anthropic = request.url?.host == "api.anthropic.com"
    let authorized = anthropic
      ? request.value(forHTTPHeaderField: "x-api-key") == "fixture" && request.value(forHTTPHeaderField: "anthropic-version") == "2023-06-01"
      : request.value(forHTTPHeaderField: "Authorization") == "Bearer fixture"
    let valid = authorized && request.httpMethod == "GET" && request.url!.path.hasSuffix("/models")
    var payload = "private failure detail"
    if valid {
      if anthropic {
        payload = request.url!.query!.contains("after_id=")
          ? #"{"data":[{"id":"claude-second"}],"has_more":false}"#
          : #"{"data":[{"id":"claude-first"}],"has_more":true,"last_id":"claude-first"}"#
      } else {
        payload = #"{"data":[{"id":"chat-model","supported_endpoint_types":["openai"]},{"id":"speech-model","supported_endpoint_types":["audio-transcription"]},{"id":"chat-model","supported_endpoint_types":["openai"]},{"id":"disabled","active":false},{"id":"response-model","supported_endpoint_types":["openai-response"],"chat_completions_bridge":true}]}"#
      }
    }
    let response = HTTPURLResponse(url: request.url!, statusCode: valid ? 200 : 401,
      httpVersion: nil, headerFields: ["Content-Type": "application/json"])!
    client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
    client?.urlProtocol(self, didLoad: Data(payload.utf8))
    client?.urlProtocolDidFinishLoading(self)
  }
  override func stopLoading() {}
}

extension CustomServiceTests {
  func testAnthropicAIRequestUsesNativeAuthenticationHeaders() throws {
    let configuration = CustomServiceConfiguration.loadPreset(.anthropic)
    let request = try CustomServiceClient.makeRequest(
      kind: .ai, configuration: configuration, prompt: "Reply OK", text: "OK", wav: nil,
      token: "fixture")
    XCTAssertEqual(request.value(forHTTPHeaderField: "x-api-key"), "fixture")
    XCTAssertEqual(request.value(forHTTPHeaderField: "anthropic-version"), "2023-06-01")
    XCTAssertNil(request.value(forHTTPHeaderField: "Authorization"))
  }

  func testModelCatalogUsesKeyWithoutRequiringAModelAndFiltersCapabilities() async throws {
    let session = URLSessionConfiguration.ephemeral
    session.protocolClasses = [CatalogFixtureProtocol.self]
    var config = CustomServiceConfiguration.loadPreset(.everyAPI)
    config.model = ""
    XCTAssertEqual(try ModelCatalogClient.modelsURL(configuration: config, kind: .ai).absoluteString, "https://api.everyapi.ai/v1/models")
    let models = try await ModelCatalogClient.fetch(configuration: config, kind: .ai, token: "fixture", sessionConfiguration: session)
    XCTAssertEqual(models, ["chat-model", "response-model"])
    let voice = CustomServiceConfiguration.loadVoicePreset(.everyAPI)
    XCTAssertEqual(try ModelCatalogClient.modelsURL(configuration: voice, kind: .voice).absoluteString, "https://api.everyapi.ai/v1/models")
    let voiceModels = try await ModelCatalogClient.fetch(configuration: voice, kind: .voice, token: "fixture", sessionConfiguration: session)
    XCTAssertEqual(voiceModels, ["speech-model"])
    let gemini = CustomServiceConfiguration.loadPreset(.gemini)
    XCTAssertEqual(try ModelCatalogClient.modelsURL(configuration: gemini, kind: .ai).absoluteString,
      "https://generativelanguage.googleapis.com/v1beta/openai/models")
  }

  func testModelCatalogAnthropicPaginationAndAuthenticationFailures() async throws {
    let session = URLSessionConfiguration.ephemeral
    session.protocolClasses = [CatalogFixtureProtocol.self]
    let config = CustomServiceConfiguration.loadPreset(.anthropic)
    let models = try await ModelCatalogClient.fetch(configuration: config, kind: .ai, token: "fixture", sessionConfiguration: session)
    XCTAssertEqual(models, ["claude-first", "claude-second"])
    for key in ["", "invalid"] {
      do {
        _ = try await ModelCatalogClient.fetch(configuration: config, kind: .ai, token: key, sessionConfiguration: session)
        XCTFail("Invalid key accepted")
      } catch {
        XCTAssertFalse(error.localizedDescription.contains("private failure detail"))
        XCTAssertTrue(error.localizedDescription.contains(key.isEmpty ? "API Key" : "401"))
      }
    }
  }
}

private struct TencentFixtureCodec: TencentVoiceCodec {
  func signedURL(appID: String, secretID: String, secretKey: String, model: String,
                 enableITN: Bool, enablePunctuation: Bool) throws -> URL {
    URL(string: "wss://asr.cloud.tencent.com/asr/v2/1259220000")!
  }

  func decode(segments: [TencentVoiceSegment], message: String) throws -> TencentDecodedMessage {
    switch message {
    case "handshake":
      return TencentDecodedMessage(handshake: true, last: false, errorCode: nil, segments: [], text: "")
    case "segment0":
      return TencentDecodedMessage(handshake: false, last: false, errorCode: nil,
                                   segments: [TencentVoiceSegment(text: "你好", stable: false)], text: "你好")
    case "segment1":
      return TencentDecodedMessage(
        handshake: false, last: false, errorCode: nil,
        segments: [TencentVoiceSegment(text: "你好", stable: true),
                   TencentVoiceSegment(text: "世界", stable: false)],
        text: "你好世界")
    case "final":
      return TencentDecodedMessage(
        handshake: false, last: true, errorCode: nil,
        segments: [TencentVoiceSegment(text: "你好", stable: true),
                   TencentVoiceSegment(text: "世界", stable: true)],
        text: "你好世界。")
    case "finalEmpty":
      return TencentDecodedMessage(handshake: false, last: true, errorCode: nil,
                                   segments: segments, text: "")
    case "prematureFinal":
      return TencentDecodedMessage(handshake: false, last: true, errorCode: nil,
                                   segments: segments, text: "错误的最终结果")
    case "error":
      return TencentDecodedMessage(handshake: false, last: true, errorCode: 4002, segments: [], text: "")
    default:
      throw TencentVoiceError.protocolViolation
    }
  }

  func testCredential(appID: String, secretID: String, secretKey: String, model: String,
                      enableITN: Bool, enablePunctuation: Bool) async throws -> String {
    "fixture"
  }
}

private final class TencentFlag: @unchecked Sendable {
  private let lock = NSLock()
  private var stored = false

  var value: Bool { lock.withLock { stored } }
  func set() { lock.withLock { stored = true } }
}

private final class TencentFixtureTransport: TencentVoiceTransport, @unchecked Sendable {
  var responses: [String] = []
  var closeAfterHandshake = false
  var neverResponds = false
  var blockEndSend = false
  var stallHandshake = false
  var stallWhenNoResponses = false
  /// 模拟慢网：每帧二进制发送先等这么久，用来区分「锚应发时刻」与「锚完成时刻」。
  var binarySendDelayMillis: UInt64 = 0
  /// 模拟黑洞连接：二进制发送卡在 continuation 上，只有产品层 cancel() 能放开。
  var blockBinarySend = false

  private enum EndSendDecision {
    case wait, cancelled, release(TencentVoiceError?)
  }

  private let lock = NSLock()
  private var endContinuation: CheckedContinuation<Void, Error>?
  private var receiveContinuation: CheckedContinuation<Void, Error>?
  private var binaryContinuation: CheckedContinuation<Void, Error>?
  private var releaseRequested = false
  private var releaseError: TencentVoiceError?
  private var cancelled = false
  private(set) var endStarted = false
  private(set) var endFinished = false
  private(set) var handshakeDelivered = false
  private(set) var binaryBeforeHandshake = false
  private(set) var sentFrameSizes: [Int] = []
  private(set) var sentTimes: [Date] = []
  private(set) var sentTexts: [String] = []
  private(set) var finishCount = 0
  private(set) var cancelCount = 0

  func start(endpoint: URL) async throws {}

  func send(binary frame: Data) async throws {
    let block = lock.withLock { () -> Bool in
      if !handshakeDelivered { binaryBeforeHandshake = true }
      sentFrameSizes.append(frame.count)
      sentTimes.append(Date())
      return blockBinarySend
    }
    if block {
      try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
        let alreadyCancelled = lock.withLock { () -> Bool in
          if cancelled { return true }
          binaryContinuation = continuation
          return false
        }
        if alreadyCancelled { continuation.resume(throwing: CancellationError()) }
      }
      return
    }
    if binarySendDelayMillis > 0 {
      try await Task.sleep(for: .milliseconds(binarySendDelayMillis))
    }
  }

  func send(text: String) async throws {
    let shouldBlock = lock.withLock { () -> Bool in
      sentTexts.append(text)
      endStarted = true
      return blockEndSend
    }
    if shouldBlock {
      try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
        let decision: EndSendDecision = lock.withLock {
          if cancelled { return .cancelled }
          if releaseRequested { return .release(releaseError) }
          endContinuation = continuation
          return .wait
        }
        switch decision {
        case .wait: break
        case .cancelled: continuation.resume(throwing: CancellationError())
        case .release(let error):
          if let error { continuation.resume(throwing: error) } else { continuation.resume() }
        }
      }
    }
    lock.withLock { endFinished = true }
  }

  private enum ReceiveAction {
    case handshake, response(String), closed, wait, cancelled
  }

  func receiveText() async throws -> String {
    while true {
      let action: ReceiveAction = lock.withLock {
        if cancelled { return .cancelled }
        if !handshakeDelivered {
          handshakeDelivered = true
          return .handshake
        }
        if closeAfterHandshake { return .closed }
        if let next = responses.first, !((next == "final" || next == "finalEmpty") && !endStarted) {
          responses.removeFirst()
          return .response(next)
        }
        return .wait
      }
      switch action {
      case .handshake:
        if stallHandshake {
          try await waitForCancellation()
          throw CancellationError()
        }
        return "handshake"
      case .response(let text): return text
      case .closed: throw DoubaoWebSocketTransport.Failure.closed
      case .cancelled: throw CancellationError()
      case .wait:
        if stallWhenNoResponses {
          try await waitForCancellation()
          throw CancellationError()
        }
        try await Task.sleep(nanoseconds: 1_000_000)
      }
    }
  }

  /// 真正卡在 await 上，只有产品层取消传输时才由 `cancel()` 放开；不在 fixture 里另设超时。
  private func waitForCancellation() async throws {
    try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
      let alreadyCancelled = lock.withLock { () -> Bool in
        if cancelled { return true }
        receiveContinuation = continuation
        return false
      }
      if alreadyCancelled { continuation.resume(throwing: CancellationError()) }
    }
  }

  func finish() {
    lock.withLock { finishCount += 1 }
  }

  func cancel() {
    let (endWaiting, receiveWaiting, binaryWaiting) = lock.withLock {
      () -> (CheckedContinuation<Void, Error>?, CheckedContinuation<Void, Error>?,
             CheckedContinuation<Void, Error>?) in
      cancelled = true
      cancelCount += 1
      let end = endContinuation
      let receive = receiveContinuation
      let binary = binaryContinuation
      endContinuation = nil
      receiveContinuation = nil
      binaryContinuation = nil
      return (end, receive, binary)
    }
    endWaiting?.resume(throwing: CancellationError())
    receiveWaiting?.resume(throwing: CancellationError())
    binaryWaiting?.resume(throwing: CancellationError())
  }

  func releaseEndSend(throwing error: TencentVoiceError? = nil) {
    let continuation = lock.withLock { () -> CheckedContinuation<Void, Error>? in
      releaseRequested = true
      releaseError = error
      let waiting = endContinuation
      endContinuation = nil
      return waiting
    }
    if let error { continuation?.resume(throwing: error) } else { continuation?.resume() }
  }
}
