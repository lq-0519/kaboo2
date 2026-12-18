import Foundation

/// User-selectable Responses transport; WebSocket retains Codex's built-in HTTP fallback.
enum CodexTransportMode: String, CaseIterable {
  /// Uses the built-in OpenAI provider and its normal WebSocket-first behavior.
  case webSocket
  /// Uses OpenAI authentication with Responses over HTTP/SSE, without attempting WebSocket.
  case http

  /// Human-readable selector text that does not promise a WebSocket-only connection.
  var displayName: String {
    switch self {
    case .webSocket: return "WebSocket 优先（默认）"
    case .http: return "HTTP 流式"
    }
  }
}

/// Saved configuration state, distinct from the transport of any already-running conversation.
struct CodexTransportSnapshot {
  /// Selected mode, or nil when another provider is outside this utility's scope.
  let mode: CodexTransportMode?
  /// Nonempty explanation prevents overwriting profiles, managed settings or custom providers.
  let restriction: String?
  /// Exact user configuration file, exposed only as a tooltip for locating the saved preference.
  let configPath: String
}

/// Edits only Codex's transport-related user keys through its comment-preserving config API.
/// No model request, login change, process restart or current-thread override is performed.
final class CodexTransportSettings {
  /// A private provider ID is required because modern Codex rejects overrides of `openai`.
  private static let httpProviderID = "codex_quota_http"

  /// OpenAI's normal authentication and endpoint selection are retained by omitting a base URL.
  /// Keeping the OpenAI name also preserves the built-in hosted-tool capability detection.
  private static let httpProvider: [String: Any] = [
    "name": "OpenAI",
    "wire_api": "responses",
    "requires_openai_auth": true,
    "supports_websockets": false,
  ]

  /// Codex home is injectable so verification can operate entirely in a disposable directory.
  let homeURL: URL

  /// Optional executable override supports isolated compatibility checks without changing PATH.
  private let executableURL: URL?

  /// Chooses the same user configuration directory as Codex without reading authentication tokens.
  init(homeURL: URL? = nil, executableURL: URL? = nil) {
    let configuredHome = ProcessInfo.processInfo.environment["CODEX_HOME"]
    self.homeURL = homeURL ?? configuredHome.flatMap { value in
      value.isEmpty ? nil : URL(fileURLWithPath: value, isDirectory: true)
    } ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".codex")
    self.executableURL = executableURL
  }

  /// Reads current saved settings; opening the settings window never writes the Codex config.
  func read() throws -> CodexTransportSnapshot {
    try withSession { session in
      try inspect(session).snapshot
    }
  }

  /// Saves a deliberate user selection using one version-checked batch, preserving unrelated keys.
  /// Returning to WebSocket restores built-in OpenAI; the unused HTTP definition is retained
  /// so conversations created with that provider can still resolve their stored provider ID.
  func save(_ mode: CodexTransportMode) throws -> CodexTransportSnapshot {
    try withSession { session in
      let before = try inspect(session)
      if let restriction = before.snapshot.restriction {
        throw CodexQuotaError.transport(restriction)
      }
      guard before.snapshot.mode != mode else { return before.snapshot }

      let providerKey = "model_providers.\(Self.httpProviderID)"
      let edits: [[String: Any]]
      switch mode {
      case .http:
        edits = [
          ["keyPath": providerKey, "value": Self.httpProvider, "mergeStrategy": "replace"],
          ["keyPath": "model_provider", "value": Self.httpProviderID, "mergeStrategy": "replace"],
        ]
      case .webSocket:
        edits = [
          ["keyPath": "model_provider", "value": NSNull(), "mergeStrategy": "replace"],
        ]
      }
      let result = try session.call(
        method: "config/batchWrite",
        params: [
          "edits": edits,
          "filePath": before.snapshot.configPath,
          "expectedVersion": before.version,
          "reloadUserConfig": false,
        ]
      )
      guard result["status"] as? String == "ok" else {
        throw CodexQuotaError.transport("连接设置未保存，请重新读取后再试")
      }
      let after = try inspect(session).snapshot
      guard after.mode == mode, after.restriction == nil else {
        throw CodexQuotaError.transport("设置已写入，但被其他配置覆盖，请检查 Codex 配置")
      }
      return after
    }
  }

  /// Restricts editing to the built-in OpenAI configuration and this utility's exact HTTP provider.
  /// Uses the user layer's version so concurrent edits fail instead of replacing a newer config.
  private func inspect(_ session: AppServerSession) throws -> (
    snapshot: CodexTransportSnapshot, version: String, config: [String: Any], user: [String: Any]
  ) {
    let response = try session.call(
      method: "config/read", params: ["includeLayers": true], redactResponse: true
    )
    guard let config = response["config"] as? [String: Any],
      let layers = response["layers"] as? [[String: Any]],
      let user = layers.first(where: {
        let name = $0["name"] as? [String: Any]
        return name?["type"] as? String == "user" && !(name?["profile"] is String)
      }),
      let version = user["version"] as? String,
      let name = user["name"] as? [String: Any], let path = name["file"] as? String
    else {
      throw CodexQuotaError.transport("当前 Codex 不支持读取连接配置，请更新后重试")
    }
    let providerID = config["model_provider"] as? String ?? "openai"
    // Inspect the raw user table, since the merged config materializes optional provider defaults.
    let userConfig = user["config"] as? [String: Any] ?? [:]
    let providers = userConfig["model_providers"] as? [String: Any] ?? [:]
    let ownedProvider = providers[Self.httpProviderID] as? [String: Any]
    let mode: CodexTransportMode? = providerID == "openai" ? .webSocket
      : (providerID == Self.httpProviderID ? .http : nil)
    let origins = response["origins"] as? [String: [String: Any]] ?? [:]
    let providerOrigin = origins["model_provider"]?["name"] as? [String: Any]
    let originType = providerOrigin?["type"] as? String
    let restriction: String?
    if let profile = config["profile"] as? String, !profile.isEmpty {
      restriction = "当前使用 Codex 配置方案，请先取消方案或在方案内设置连接方式"
    } else if let originType, originType != "user" {
      restriction = "连接设置由其他配置管理，暂不能在这里覆盖"
    } else if mode == nil {
      restriction = "当前使用自定义模型服务，暂不能在这里切换连接方式"
    } else if config["openai_base_url"] is String {
      restriction = "当前使用自定义模型地址，暂不能在这里切换连接方式"
    } else if let ownedProvider, !isOwnedProvider(ownedProvider) {
      restriction = "HTTP 连接配置已被手动修改，请先检查 Codex 配置"
    } else {
      restriction = nil
    }
    return (CodexTransportSnapshot(mode: mode, restriction: restriction, configPath: path),
      version, config, userConfig)
  }

  /// 按已合并的配置识别提供方。requested 是用户想要的原始窗口，空值表示保留或还原公司默认值。
  /// 只在公司模式下覆盖，记录缺省和显式设置的区别，切回个人时仅清理本工具残留的覆盖。
  func provider(requested: Int?) throws -> ProviderConfiguration {
    try withSession { session in
      let stamp = ProviderConfiguration.stamp(homeURL)
      let before = try inspect(session)
      guard stamp == ProviderConfiguration.stamp(homeURL) else {
        throw CodexQuotaError.transport("配置正在变化，请稍后重试")
      }
      let id = before.config["model_provider"] as? String ?? "openai"
      let model = before.config["model"] as? String
      let isPlan = id == "arkcli-agent-plan"
      let path = before.snapshot.configPath
      let defaults = UserDefaults.standard
      let overlayKey = "agentPlan.override." + path
      let personalKey = "agentPlan.personalWindow." + path
      let windowKey = "model_context_window"
      let current = before.user[windowKey] as? Int
      let stored = defaults.dictionary(forKey: overlayKey) as? [String: Int]
      let owned = stored != nil && current == stored?["written"]
      let base = owned ? stored?["original"] : current
      var updated = false
      let supported = isPlan
        ? ((before.config["profile"] as? String ?? "").isEmpty
          && before.user["model_provider"] as? String == id && !(model ?? "").isEmpty)
        : before.snapshot.mode != nil && before.snapshot.restriction == nil
      if supported {
        let target: Int?
        if isPlan {
          target = requested ?? base
        } else if owned {
          target = defaults.object(forKey: personalKey) as? Int
        } else {
          target = current
        }
        if target != current {
          let value: Any = target.map { NSNumber(value: $0) as Any } ?? NSNull()
          let edit: [String: Any] = [
            "keyPath": windowKey, "value": value, "mergeStrategy": "replace",
          ]
          let result = try session.call(method: "config/batchWrite", params: [
            "edits": [edit], "filePath": path, "expectedVersion": before.version,
            "reloadUserConfig": false,
          ])
          guard result["status"] as? String == "ok" else {
            throw CodexQuotaError.transport("上下文窗口写入失败")
          }
          if isPlan, let requested {
            var entry = ["written": requested]
            entry["original"] = base
            defaults.set(entry, forKey: overlayKey)
          }
          let after = try inspect(session)
          guard after.user[windowKey] as? Int == target,
            (after.config["model_provider"] as? String ?? "openai") == id
          else { throw CodexQuotaError.transport("上下文配置已变化，请重新读取") }
          updated = true
        }
        if !isPlan { defaults.set(target, forKey: personalKey) }
        if !isPlan || requested == nil || target == base { defaults.removeObject(forKey: overlayKey) }
      }
      // 只为设置页补全原始窗口。公司自定义值由偏好单独显示，不能把回显值写回配置。
      let explicitWindow = owned
        ? (isPlan ? base : defaults.object(forKey: personalKey) as? Int)
        : (before.config[windowKey] as? Int ?? current)
      let original = explicitWindow ?? catalogWindow(
        model: model, path: before.config["model_catalog_json"] as? String, provider: id)
      return ProviderConfiguration(
        home: homeURL, stamp: updated ? ProviderConfiguration.stamp(homeURL) : stamp, provider: id,
        isSupported: supported, originalWindow: original, changedWindow: updated)
    }
  }

  /// 按 model 精确匹配模型目录的原始 context_window，避免把最大值或扣除预留后的有效值填入输入框。
  /// path 指向当前配置的模型目录；只有 provider 属于个人订阅且未指定目录时才回退到桌面缓存。
  private func catalogWindow(model: String?, path: String?, provider: String) -> Int? {
    guard let model, !model.isEmpty else { return nil }
    let catalogs: [URL]
    if let path, !path.isEmpty {
      catalogs = [URL(fileURLWithPath: (path as NSString).expandingTildeInPath, relativeTo: homeURL)]
    } else if provider == "openai" || provider == Self.httpProviderID {
      catalogs = ["models_cache.codex_work_desktop.json", "models_cache.json"]
        .map { homeURL.appendingPathComponent($0) }
    } else {
      return nil
    }
    for url in catalogs {
      guard let data = try? Data(contentsOf: url, options: .mappedIfSafe),
        let catalog = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
        let models = catalog["models"] as? [[String: Any]],
        let item = models.first(where: { $0["slug"] as? String == model }),
        let window = item["context_window"] as? Int, window > 0
      else { continue }
      return window
    }
    return nil
  }

  /// Accepts only the provider created here; never replaces an unrelated object with the same ID.
  private func isOwnedProvider(_ provider: [String: Any]) -> Bool {
    let meaningful = provider.filter { !($0.value is NSNull) }
    return NSDictionary(dictionary: meaningful).isEqual(to: Self.httpProvider)
  }

  /// Starts a bounded local config-only App Server without reading auth or submitting inference.
  /// Secret-bearing config responses are redacted by the shared JSON-RPC session logger.
  private func withSession<T>(_ body: (AppServerSession) throws -> T) throws -> T {
    let executable = try executableURL
      ?? URL(fileURLWithPath: CodexExecutableLocator.locate())
    var environment = ProcessInfo.processInfo.environment
    for key in Array(environment.keys) {
      let upper = key.uppercased()
      if upper.hasPrefix("CODEX_") || upper.hasPrefix("OPENAI_") || upper.hasPrefix("OTEL_")
        || upper == "RUST_LOG"
      {
        environment.removeValue(forKey: key)
      }
    }
    environment["CODEX_HOME"] = homeURL.path
    let session = try AppServerSession(
      executableURL: executable,
      arguments: ["app-server", "--listen", "stdio://", "-c", "analytics.enabled=false"],
      environment: environment
    )
    let timeout = DispatchWorkItem { session.close(reason: "timeout") }
    DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 15, execute: timeout)
    defer {
      timeout.cancel()
      session.close()
    }
    _ = try session.call(
      method: "initialize",
      params: ["clientInfo": ["name": "codex_quota_transport", "version": "1.0.0"]]
    )
    try session.notify(method: "initialized", params: nil)
    return try body(session)
  }
}
