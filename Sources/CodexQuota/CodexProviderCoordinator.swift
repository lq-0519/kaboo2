import AppKit

/// 只缓存选择路由所需的非敏感字段，避免把提供方令牌带进界面或偏好设置。
struct ProviderConfiguration {
  /// 与 Codex 配置和会话数据库共用的主目录。
  let home: URL
  /// 成功读取后记录文件版本，提交前据此检查并发切换。
  let stamp: String
  /// 已合并配置中真正选中的提供方编号。
  let provider: String
  /// 当前是否为可识别的个人连接或 Ark Connector 员工配置。
  let isSupported: Bool
  /// 当前 Codex 默认模型 ID，只用于设置页的初始选择。
  let model: String?
  /// Ark 来源目录；监听它和个人缓存以刷新模型列表和重置目标。
  let catalog: URL?
  /// 当前可编辑的 Agent Plan 模型。
  let models: [AgentPlanModelWindow]
  /// Agent Plan 模型目录中的全部外部模型，包含隐藏项及保存后的展示顺序。
  let catalogModels: [AgentPlanCatalogModel]
  /// 目录或上下文窗口不能编辑时的具体原因。
  let catalogIssue: String?
  /// 本轮是否保存了上下文窗口，需要等待 Codex 空闲后重启。
  let changedWindow: Bool
  /// 本轮是否保存了外部模型顺序或可见性，需要等待 Codex 空闲后重启。
  let changedCatalog: Bool
  /// 只按提供方识别公司模式，同名模型可能来自两种额度。
  var isPlan: Bool { provider == "arkcli-agent-plan" }
  /// 检测等待退出期间是否又发生了保存或文件替换。
  var unchanged: Bool { !stamp.isEmpty && stamp == Self.stamp(home, catalog: catalog) }

  /// 读取 home 中配置的版本；传入 catalog 时同时跟踪公司来源与个人默认值缓存。
  static func stamp(_ home: URL, catalog: URL? = nil) -> String {
    let config = fileStamp(home.appendingPathComponent("config.toml"))
    guard let catalog else { return config }
    let caches = AgentPlanContextCatalog.personalCacheNames.map {
      fileStamp(home.appendingPathComponent($0))
    }
    return ([config, fileStamp(catalog)] + caches).joined(separator: ":")
  }

  /// 读取 url 的时间和文件编号，兼容外部工具的原子替换。
  private static func fileStamp(_ url: URL) -> String {
    guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
      let date = attrs[.modificationDate] as? Date
    else { return "" }
    return "\(date.timeIntervalSince1970)-\(attrs[.systemFileNumber] ?? 0)-\(attrs[.size] ?? 0)"
  }
}

/// 观察当前配置和运行中的聊天以显示额度，不修改任何聊天的模型或提供方。
final class CodexProviderCoordinator {
  /// 仅读取现有配置和按需覆盖窗口，提供方仍由 Ark Connector 管理。
  private let settings = CodexTransportSettings()
  /// 文件和数据库操作在串行队列执行，避免阻塞菜单栏。
  private let worker = DispatchQueue(label: "com.local.CodexQuota.provider", qos: .utility)
  /// 定时核对配置版本与活动轮次，不会在每次轮询时启动 CLI。
  private var timer: Timer?
  /// 当前读取或切换未结束时跳过后续轮询。
  private var working = false
  /// 连续两次观察到相同文件版本后才消费外部改动。
  private var observedStamp = ""
  /// 下轮需要重新读取配置，包括上下文偏好被编辑的情况。
  private var reload = true
  /// 下次读取时提交的配置编辑，避免在主线程写配置。
  private var providerEdit: CodexProviderEdit?
  /// 从用户提交到写入结果返回期间，防止重复点击与切换编辑模型。
  private(set) var isSavingWindow = false
  /// 外部模型保存期间禁用列表操作，避免并发提交覆盖新的顺序或勾选状态。
  private(set) var isSavingCatalog = false
  /// 绑定被观察的桌面进程；用户自行关闭或重开后不再沿用旧进程的重启请求。
  private var observedPID: pid_t?
  /// 该进程首次观察到的模式（或已请求重载的模式）；仅个人与公司之间的变化需要重启。
  private var desktopPlanMode: Bool?
  /// 当前实例是否还需加载手动保存的公司上下文窗口，切回个人模式时取消。
  private var pendingWindowReload = false
  /// 当前实例是否还需加载刚保存的外部模型顺序和可见性。
  private var pendingCatalogReload = false
  /// 连续确认空闲的次数，避免在排队消息接续执行前过早重启 Codex。
  private var consecutiveIdlePolls = 0
  /// 读取失败时等待下一次重读，避免外部配置分步写入导致停留在中间状态。
  private var retryRead: Date?
  /// 最新成功读取的配置，与运行中会话的路由分别保留。
  private(set) var config: ProviderConfiguration?
  /// 当前未结束轮次的提供方，含并行状态。
  private(set) var activity = CodexThreadStore.Activity()
  /// 设置和弹窗可见的配置读取错误或等待重启原因。
  private(set) var message = ""
  /// 配置、运行状态或提示变化时通知主界面更新。
  var onChange: (() -> Void)?

  /// 没有打开会话时跟随默认提供方，有任务时优先反映任务绑定的提供方。
  var showsPlan: Bool { activity.plan || (!activity.personal && config?.isPlan == true) }
  /// 只运行一种聊天时将对应的额度放在弹窗最上方。两边同时运行或都空闲时跟随默认提供方。
  var planFirstInPopover: Bool {
    if activity.plan == activity.personal { return config?.isPlan == true }
    return activity.plan
  }
  /// 公司模式和配置尚未确认时均不提交个人自动问候。
  var allowsGreetings: Bool {
    config?.isSupported == true && config?.isPlan == false && !activity.plan
      && !reload && config?.unchanged == true
  }
  /// 标出实际运行态与默认配置不一致的情况，不将未知状态表述为已扣费。
  var summary: String {
    if activity.personal && activity.plan { return "个人和 Agent Plan 同时运行" }
    if activity.personal { return "运行中 · 个人 Codex" }
    if activity.plan { return "运行中 · Agent Plan" }
    guard let config else { return "正在读取提供方" }
    if !config.isSupported { return "其他配置 · \(config.provider)" }
    return config.isPlan ? "默认 · Agent Plan" : "默认 · 个人 Codex"
  }

  /// 建立低频轮询，并立即读取首次配置，不改变已有聊天的提供方。
  func start() {
    observedStamp = ProviderConfiguration.stamp(settings.homeURL)
    timer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in self?.poll() }
    poll()
  }

  /// 应用退出时停止检测。
  func stop() { timer?.invalidate(); timer = nil }

  /// 通过 edit 指定模型和修改动作；串行提交并等待结果后才更新设置页。
  func setWindow(_ edit: AgentPlanWindowEdit) {
    guard !isSavingWindow, !isSavingCatalog, config?.isPlan == true else { return }
    providerEdit = .window(edit)
    isSavingWindow = true
    message = "正在保存上下文窗口…"
    reload = true
    onChange?()
    poll()
  }

  /// 提交外部模型的完整顺序和勾选状态，保存完成后等待所有 Codex 会话结束再自动重启。
  /// - Parameter edit: 用户确认保存的全部外部模型；顺序即期望的展示顺序，每项同时给出勾选状态。
  func setModels(_ edit: AgentPlanModelsEdit) {
    guard !isSavingWindow, !isSavingCatalog, config?.isPlan == true else { return }
    providerEdit = .models(edit)
    isSavingCatalog = true
    message = "正在保存外部模型…"
    reload = true
    onChange?()
    poll()
  }

  /// 重新读取磁盘上的 Codex 配置和模型目录，供设置页手动刷新使用。
  func reloadConfiguration() {
    guard timer != nil else { return }
    retryRead = nil
    reload = true
    message = "正在重新读取 Codex 配置…"
    onChange?()
    poll()
  }

  /// 仅定位本机 Codex 桌面主应用，绝不按名称批量结束其他进程。
  private var desktop: NSRunningApplication? {
    NSRunningApplication.runningApplications(withBundleIdentifier: "com.openai.codex")
      .first(where: { !$0.isTerminated })
  }

  /// 比较配置版本，只在变化时通过 App Server 读取生效配置；平时仅读取未完成轮次。
  private func poll() {
    guard timer != nil, !working else { return }
    let stamp = ProviderConfiguration.stamp(settings.homeURL, catalog: config?.catalog)
    if stamp != observedStamp {
      observedStamp = stamp
      reload = true
      return
    }
    if let retryRead, retryRead <= Date() { reload = true }
    let read = reload
    let edit = providerEdit
    providerEdit = nil
    if read { retryRead = nil }
    reload = false
    let app = desktop
    let launch = app?.launchDate
    let settings = self.settings
    working = true
    worker.async { [weak self] in
      let route = read ? Result { try settings.provider(edit: edit) } : nil
      let running = Result {
        try launch.map { try CodexThreadStore.activity(home: settings.homeURL, launch: $0) }
          ?? CodexThreadStore.Activity()
      }
      DispatchQueue.main.async {
        guard let self, self.timer != nil else { return }
        self.working = false
        if let edit {
          switch edit {
          case .window: self.isSavingWindow = false
          case .models: self.isSavingCatalog = false
          }
        }
        guard !self.reload else { self.poll(); return }
        let old = (self.activity, self.message)
        defer {
          if read || old != (self.activity, self.message) { self.onChange?() }
        }
        if case .success(let current) = running { self.activity = current }
        if self.observedPID != app?.processIdentifier {
          self.observedPID = app?.processIdentifier
          self.desktopPlanMode = nil
          self.pendingWindowReload = false
          self.pendingCatalogReload = false
          self.consecutiveIdlePolls = 0
          if self.config?.isSupported == true { self.message = "" }
        }
        if let route {
          do {
            let snapshot = try route.get()
            self.config = snapshot
            self.observedStamp = snapshot.stamp
            self.message = snapshot.isSupported ? "" : "当前提供方由其他配置管理"
            if !snapshot.isSupported {
              self.desktopPlanMode = nil
              self.pendingWindowReload = false
              self.pendingCatalogReload = false
            } else if !snapshot.isPlan {
              self.pendingWindowReload = false
              self.pendingCatalogReload = false
            } else {
              if snapshot.changedWindow {
                if app != nil {
                  self.pendingWindowReload = true
                  self.message = "配置已保存，等待所有会话结束后重启 Codex"
                } else {
                  self.message = "上下文窗口已保存，下次打开 Codex 生效"
                }
              }
              if snapshot.changedCatalog {
                if app != nil {
                  self.pendingCatalogReload = true
                  self.message = "外部模型已保存，等待所有会话结束后重启 Codex"
                } else {
                  self.message = "外部模型已保存，下次打开 Codex 生效"
                }
              }
            }
          } catch {
            if let edit {
              let prefix: String
              switch edit {
              case .window: prefix = "窗口保存失败"
              case .models: prefix = "外部模型保存失败"
              }
              self.message = "\(prefix)，\(error.localizedDescription)"
              return
            }
            self.config = nil
            self.retryRead = Date().addingTimeInterval(20)
            self.message = "提供方读取失败，\(error.localizedDescription)"
            return
          }
        }
        guard let app, !app.isTerminated, let snapshot = self.config,
          snapshot.isSupported, snapshot.unchanged else { return }
        if self.desktopPlanMode == nil { self.desktopPlanMode = snapshot.isPlan }
        let providerChanged = self.desktopPlanMode != snapshot.isPlan
        guard providerChanged || self.pendingWindowReload || self.pendingCatalogReload else {
          self.consecutiveIdlePolls = 0
          return
        }
        let reason: String
        if providerChanged {
          reason = snapshot.isPlan ? "已切换至 Agent Plan" : "已切回个人 Codex"
        } else if self.pendingCatalogReload && self.pendingWindowReload {
          reason = "外部模型和上下文窗口已保存"
        } else if self.pendingCatalogReload {
          reason = "外部模型已保存"
        } else {
          reason = "上下文窗口已保存"
        }
        guard launch != nil, case .success(let current) = running else {
          self.consecutiveIdlePolls = 0
          self.message = "\(reason)，等待确认任务状态后重启 Codex"
          return
        }
        guard !current.busy else {
          self.consecutiveIdlePolls = 0
          self.message = "\(reason)，等待所有会话结束后重启 Codex"
          return
        }
        self.consecutiveIdlePolls += 1
        guard self.consecutiveIdlePolls >= 2 else {
          self.message = "\(reason)，确认所有会话已结束后重启 Codex"
          return
        }
        self.consecutiveIdlePolls = 0
        self.desktopPlanMode = snapshot.isPlan
        self.pendingWindowReload = false
        self.pendingCatalogReload = false
        self.restartDesktop(app, reason: reason)
      }
    }
  }

  /// 正常退出已确认空闲的桌面实例 app，退出后若没有新实例则重新打开；reason 向用户说明本次重启原因。
  private func restartDesktop(_ app: NSRunningApplication, reason: String) {
    guard let url = app.bundleURL, app.terminate() else {
      message = "\(reason)，请手动重启 Codex"
      return
    }
    message = "\(reason)，正在重启 Codex…"
    working = true
    worker.async { [weak self] in
      for _ in 0..<100 {
        if app.isTerminated { break }
        Thread.sleep(forTimeInterval: 0.2)
      }
      DispatchQueue.main.async {
        guard let self else { return }
        self.working = false
        self.message = app.isTerminated ? "" : "\(reason)，请手动重启 Codex"
        if app.isTerminated, self.desktop == nil {
          NSWorkspace.shared.openApplication(at: url, configuration: .init()) { _, error in
            if error != nil {
              DispatchQueue.main.async {
                self.message = "请手动重新打开 Codex"
                self.onChange?()
              }
            }
          }
        }
        self.onChange?()
      }
    }
  }
}
