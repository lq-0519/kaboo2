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

/// 通过 Codex 的配置接口修改用户级连接设置和 Agent Plan 模型目录。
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

  /// 保存逐模型窗口和接管前的配置；验证时可传入独立的偏好容器。
  private let defaults: UserDefaults

  /// Chooses the same user configuration directory as Codex without reading authentication tokens.
  /// defaults 用于保存目录覆盖的归属信息，不保存任何提供方凭证。
  init(homeURL: URL? = nil, executableURL: URL? = nil, defaults: UserDefaults = .standard) {
    let configuredHome = ProcessInfo.processInfo.environment["CODEX_HOME"]
    self.homeURL = homeURL ?? configuredHome.flatMap { value in
      value.isEmpty ? nil : URL(fileURLWithPath: value, isDirectory: true)
    } ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".codex")
    self.executableURL = executableURL
    self.defaults = defaults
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

  /// 根据生效配置识别提供方，并按 edit 保存上下文窗口或外部模型展示设置。
  /// - Parameter edit: 要写入的编辑；为 nil 时只读取状态并补回已保存的公司覆盖。
  func provider(edit: CodexProviderEdit? = nil) throws -> ProviderConfiguration {
    try withSession { session in
      let stamp = ProviderConfiguration.stamp(homeURL)
      let before = try inspect(session)
      guard stamp == ProviderConfiguration.stamp(homeURL) else {
        throw CodexQuotaError.transport("配置正在变化，请稍后重试")
      }
      let requestedWindowEdit: AgentPlanWindowEdit?
      let requestedModelEdit: AgentPlanModelsEdit?
      switch edit {
      case .window(let value):
        requestedWindowEdit = value
        requestedModelEdit = nil
      case .models(let value):
        requestedWindowEdit = nil
        requestedModelEdit = value
      case nil:
        requestedWindowEdit = nil
        requestedModelEdit = nil
      }
      let id = before.config["model_provider"] as? String ?? "openai"
      let model = before.config["model"] as? String
      let isPlan = id == "arkcli-agent-plan"
      let path = before.snapshot.configPath
      let stateKey = "agentPlan.modelWindows." + path
      let previous = defaults.dictionary(forKey: stateKey) ?? [:]
      let personalKey = "agentPlan.personalWindow." + path
      let personalCatalogKey = "agentPlan.personalCatalog." + path
      let windowKey = "model_context_window"
      let catalogKey = "model_catalog_json"
      let current = before.user[windowKey] as? Int
      let catalogPath = before.config[catalogKey] as? String
      let userCatalogPath = before.user[catalogKey] as? String
      let overlayURL = homeURL.appendingPathComponent("codex-quota/agent-plan.models.json")
      let ownsCatalog = catalogPath == overlayURL.path && userCatalogPath == catalogPath
      let supported = isPlan
        ? ((before.config["profile"] as? String ?? "").isEmpty
          && before.user["model_provider"] as? String == id && !(model ?? "").isEmpty)
        : before.snapshot.mode != nil && before.snapshot.restriction == nil
      var source: URL?
      var models: [AgentPlanModelWindow] = []
      var catalogModels: [AgentPlanCatalogModel] = []
      var issue: String?
      var updated = false

      /// 保存窗口和目录两个字段，并回查提供方和生效值；不刷新正在运行的会话。
      func save(window: Int?, catalog: String?) throws {
        let values: [(String, Any)] = [
          (windowKey, window.map { $0 as Any } ?? NSNull()),
          (catalogKey, catalog.map { $0 as Any } ?? NSNull()),
        ]
        let edits: [[String: Any]] = values.compactMap { key, value in
          if key == windowKey && window == current { return nil }
          if key == catalogKey && catalog == userCatalogPath { return nil }
          return ["keyPath": key, "value": value, "mergeStrategy": "replace"]
        }
        if !edits.isEmpty {
          let result = try session.call(method: "config/batchWrite", params: [
            "edits": edits, "filePath": path, "expectedVersion": before.version,
            "reloadUserConfig": false,
          ])
          guard result["status"] as? String == "ok" else {
            throw CodexQuotaError.transport("模型配置写入失败")
          }
          let after = try inspect(session)
          guard after.config[windowKey] as? Int == window,
            after.config[catalogKey] as? String == catalog,
            (after.config["model_provider"] as? String ?? "openai") == id
          else { throw CodexQuotaError.transport("上下文配置已变化，请重新读取") }
          updated = true
        }
      }

      if supported && isPlan {
        let originalPath = ownsCatalog ? previous["source"] as? String : userCatalogPath
        let originalWindow = ownsCatalog ? previous["globalWindow"] as? Int : current
        if let originalPath, !originalPath.isEmpty, catalogPath == userCatalogPath,
          before.config[windowKey] as? Int == current,
          !ownsCatalog || current == nil
        {
          let sourceURL = URL(
            fileURLWithPath: (originalPath as NSString).expandingTildeInPath, relativeTo: homeURL)
          source = sourceURL
          let sourceStamp = ProviderConfiguration.stamp(homeURL, catalog: sourceURL)
          if let catalog = try? AgentPlanContextCatalog(url: sourceURL) {
            let personal = AgentPlanContextCatalog.personalDefaults(in: homeURL)
            let allWindows = catalog.windows(
              globalWindow: originalWindow, overrides: [:], personal: personal, includeHidden: true)
            let editableWindows = Dictionary(
              allWindows.map { ($0.slug, $0) }, uniquingKeysWith: { first, _ in first })
            var overrides = (previous["windows"] as? [String: Int] ?? [:]).filter { slug, value in
              guard let item = editableWindows[slug] else { return false }
              return value > 0 && value <= (item.maximum ?? Int(Int32.max))
            }
            let sourceCatalog = catalog.catalogModels()
            let sourceSlugs = Set(sourceCatalog.map(\.slug))
            let sourceOrder = sourceCatalog.map(\.slug)
            var seenOrder = Set<String>()
            var catalogOrder = (previous["catalogOrder"] as? [String] ?? []).filter {
              sourceSlugs.contains($0) && seenOrder.insert($0).inserted
            }
            let sourceVisibility = Dictionary(
              sourceCatalog.map { ($0.slug, $0.isVisible) },
              uniquingKeysWith: { first, _ in first })
            var catalogVisibility: [String: Bool] = [:]
            let savedVisibility = previous["catalogVisibility"] as? [String: Any] ?? [:]
            for (slug, rawValue) in savedVisibility {
              guard sourceSlugs.contains(slug), let isVisible = rawValue as? Bool else { continue }
              catalogVisibility[slug] = isVisible
            }
            catalogVisibility = catalogVisibility.filter { sourceVisibility[$0.key] != $0.value }
            if catalogOrder == sourceOrder { catalogOrder = [] }
            if let requestedModelEdit {
              let normalized = try catalog.catalogOverrides(for: requestedModelEdit.models)
              catalogOrder = normalized.order
              catalogVisibility = normalized.visibility
            }
            if let requestedWindowEdit {
              guard let item = editableWindows[requestedWindowEdit.slug] else {
                throw CodexQuotaError.transport("当前公司目录已不包含该模型")
              }
              switch requestedWindowEdit.target {
              case .custom(let value):
                guard value > 0 && value <= (item.maximum ?? Int(Int32.max)) else {
                  throw CodexQuotaError.transport("请输入不超过该模型上限的正整数")
                }
                overrides[requestedWindowEdit.slug] = value
              case .personalDefault:
                guard let value = item.resettableWindow else {
                  throw CodexQuotaError.transport("没有可用的个人 Codex 默认窗口")
                }
                overrides[requestedWindowEdit.slug] = value
              case .companyDefault:
                overrides.removeValue(forKey: requestedWindowEdit.slug)
              }
            }
            guard sourceStamp == ProviderConfiguration.stamp(homeURL, catalog: sourceURL) else {
              throw CodexQuotaError.transport("模型目录正在变化，请稍后重试")
            }
            let resolvedCatalog = catalog.resolvedModels(
              order: catalogOrder, visibility: catalogVisibility)
            let needsOverlay = !overrides.isEmpty || !catalogOrder.isEmpty
              || !catalogVisibility.isEmpty
            var state: [String: Any] = ["source": originalPath, "windows": overrides]
            state["globalWindow"] = originalWindow
            if !catalogOrder.isEmpty { state["catalogOrder"] = catalogOrder }
            if !catalogVisibility.isEmpty { state["catalogVisibility"] = catalogVisibility }
            if !needsOverlay {
              if ownsCatalog { try save(window: originalWindow, catalog: originalPath) }
            } else {
              let data = try catalog.data(
                globalWindow: originalWindow, overrides: overrides,
                catalogOrder: catalogOrder, catalogVisibility: catalogVisibility)
              if (try? Data(contentsOf: overlayURL)) != data {
                try FileManager.default.createDirectory(
                  at: overlayURL.deletingLastPathComponent(), withIntermediateDirectories: true,
                  attributes: [.posixPermissions: 0o700])
                try data.write(to: overlayURL, options: .atomic)
                if ownsCatalog { updated = true }
              }
              if !ownsCatalog {
                defaults.set(state, forKey: stateKey)
                do {
                  try save(window: nil, catalog: overlayURL.path)
                } catch {
                  if ProviderConfiguration.stamp(homeURL) == stamp {
                    defaults.set(previous, forKey: stateKey)
                  }
                  throw error
                }
              }
            }
            if needsOverlay || !previous.isEmpty { defaults.set(state, forKey: stateKey) }
            models = catalog.windows(globalWindow: originalWindow, overrides: overrides, personal: personal)
            catalogModels = resolvedCatalog
          } else {
            issue = "暂时无法读取公司模型目录"
          }
        } else {
          issue = "公司模型目录或窗口由其他配置管理，请检查 Ark Connector"
        }
      } else if supported {
        let legacyKey = "agentPlan.override." + path
        let legacy = defaults.dictionary(forKey: legacyKey) as? [String: Int]
        let ownsLegacyWindow = current != nil && current == legacy?["written"]
        let personalWindow = ownsLegacyWindow ? defaults.object(forKey: personalKey) as? Int : current
        let personalCatalog = ownsCatalog ? defaults.string(forKey: personalCatalogKey) : userCatalogPath
        if ownsCatalog || ownsLegacyWindow {
          try save(window: personalWindow, catalog: personalCatalog)
        }
        defaults.set(personalWindow, forKey: personalKey)
        defaults.set(personalCatalog, forKey: personalCatalogKey)
        defaults.removeObject(forKey: legacyKey)
      }
      if requestedWindowEdit != nil && models.isEmpty {
        throw CodexQuotaError.transport(issue ?? "请切换到可编辑的 Agent Plan 配置")
      }
      if requestedModelEdit != nil && catalogModels.isEmpty {
        throw CodexQuotaError.transport(issue ?? "请切换到可编辑的 Agent Plan 配置")
      }
      return ProviderConfiguration(
        home: homeURL, stamp: ProviderConfiguration.stamp(homeURL, catalog: source), provider: id,
        isSupported: supported, model: model, catalog: source, models: models,
        catalogModels: catalogModels, catalogIssue: issue,
        changedWindow: updated && requestedWindowEdit != nil,
        changedCatalog: updated && requestedModelEdit != nil)
    }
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
