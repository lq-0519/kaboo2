import AppKit

/// 管理菜单栏按钮、非激活式额度面板和共享数据源。
final class AppDelegate: NSObject, NSApplicationDelegate {
  /// Variable-width status item containing available quota values and their selected reset times.
  private var statusItem: NSStatusItem!

  /// Observes effective menu-bar appearance so non-template status colors retain native contrast.
  private var statusAppearanceObservation: NSKeyValueObservation?

  /// Coalesces temporary appearance transitions produced while macOS snapshots the status item.
  private var statusAppearanceRefreshPending = false

  /// Last complete visual key used to avoid rebuilding the same image on local timer ticks.
  private var lastStatusPresentationKey = ""

  /// Local display-only timer that advances countdowns or switches dates at midnight without network calls.
  private var menuBarCountdownTimer: Timer?

  /// Refreshes local time formatting after time-zone, day or system-clock changes; removed on exit.
  private var timeChangeObservers: [NSObjectProtocol] = []

  /// Long-lived coordinator for network, App Server, timers, and retained snapshots.
  private let store = CodexQuotaStore()

  /// 复用不抢键盘焦点的面板，只有用户明确点击设置时才激活设置窗口。
  private lazy var panel: QuotaPanel = {
    let controller = PopoverViewController(store: store)
    controller.onOpenSettings = { [weak self] in
      self?.openSettings()
    }
    controller.onOpenAgentPlanSettings = { [weak self] in
      self?.openSettings(agentPlan: true)
    }
    controller.onContentChange = { [weak self] in self?.renderVisiblePopover() }
    return QuotaPanel(controller: controller)
  }()

  /// Retained settings window that applies preferences immediately through the shared store.
  private lazy var settingsWindowController = SettingsWindowController(store: store)

  /// 面板打开期间观察本应用和其他应用的外部点击，收起后一起移除。
  private var dismissalMonitors: [Any] = []

  /// 切换桌面或前台应用后自动收起面板，单独保存令牌以免误删唤醒监听。
  private var workspaceObservers: [NSObjectProtocol] = []

  /// Observes wake events so reset detection refreshes immediately after sleep.
  private var wakeObserver: NSObjectProtocol?

  /// Creates the menu-bar surface, binds updates, and starts live data loading.
  func applicationDidFinishLaunching(_ notification: Notification) {
    NSApp.setActivationPolicy(.accessory)

    statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    if let button = statusItem.button {
      button.target = self
      button.action = #selector(togglePopover)
      button.sendAction(on: [.leftMouseUp])
      button.imagePosition = .imageOnly
      button.imageScaling = .scaleNone
      statusAppearanceObservation = button.observe(
        \.effectiveAppearance,
        options: [.new]
      ) { [weak self] _, _ in
        guard let self, !self.statusAppearanceRefreshPending else {
          return
        }
        self.statusAppearanceRefreshPending = true
        DispatchQueue.main.async { [weak self] in
          guard let self else {
            return
          }
          self.statusAppearanceRefreshPending = false
          self.renderStatusItem()
        }
      }
    }

    store.onChange = { [weak self] in
      self?.render()
    }
    render()
    store.start()
    startMenuBarCountdownTimer()
    observeTimeChanges()
    wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
      forName: NSWorkspace.didWakeNotification, object: nil, queue: .main
    ) { [weak self] _ in
      self?.renderStatusItem()
      self?.store.refreshAll()
    }
  }

  /// Removes timers and observations before the accessory process exits.
  func applicationWillTerminate(_ notification: Notification) {
    store.shutdown()
    dismissPanel()
    menuBarCountdownTimer?.invalidate()
    menuBarCountdownTimer = nil
    statusAppearanceObservation?.invalidate()
    statusAppearanceObservation = nil
    for observer in timeChangeObservers {
      NotificationCenter.default.removeObserver(observer)
    }
    timeChangeObservers.removeAll()
    if let wakeObserver { NSWorkspace.shared.notificationCenter.removeObserver(wakeObserver) }
  }

  /// 显示器布局或可用区域变化时，按菜单栏按钮的新位置重新适配已打开的弹窗。
  func applicationDidChangeScreenParameters(_ notification: Notification) {
    renderVisiblePopover()
  }

  /// Updates the always-visible status image and delegates popover refreshes to its visibility gate.
  private func render() {
    renderStatusItem()
    renderVisiblePopover()
  }

  /// 仅在面板可见时更新内容和位置，避免后台刷新触发隐藏视图的布局计算。
  private func renderVisiblePopover() {
    guard panel.isVisible, let button = statusItem.button else { return }
    panel.showOrUpdate(below: button)
  }

  /// Renders available quota columns for one instant and skips image work when nothing visible changed.
  /// A successful snapshot without a five-hour window removes that column and its descriptive text;
  /// before the first success, placeholders keep the status item visible and clickable.
  private func renderStatusItem(now: Date = Date()) {
    guard let button = statusItem.button else {
      return
    }
    let fiveHourWindow = store.quotaSnapshot?.fiveHour
    let sevenDayWindow = store.quotaSnapshot?.sevenDay
    let showsFiveHourQuota = store.quotaSnapshot == nil || fiveHourWindow != nil
    let fiveHourTitle = DisplayFormatter.percent(fiveHourWindow?.remainingPercent)
    let sevenDayTitle = DisplayFormatter.percent(sevenDayWindow?.remainingPercent)
    let provider = store.provider
    if provider.showsPlan {
      let balance = store.planBalance
      let dollars = balance?.title(percent: false) ?? "—"
      let percentage = balance?.title(percent: true) ?? "—"
      let showsTodayUsage = store.planShowsTodayUsage
      let trend = showsTodayUsage ? store.planTrend : nil
      let today = trend?.todayColumn(at: now)
      let todayAmount = trend.map { _ in today?.amount ?? 0 }
      let todayDollars = todayAmount.map { "$" + AgentPlanBalance.dollars($0) } ?? "—"
      let todayPercentage = balance.flatMap { balance in
        todayAmount.map { AgentPlanBalance.percentage($0 / balance.total * 100) }
      } ?? "—"
      let usageSeparator = "\u{2004}/\u{2004}"
      let dollarRow = (
        title: showsTodayUsage ? "\(todayDollars)\(usageSeparator)\(dollars)" : dollars,
        remaining: dollars, used: todayDollars, showsDollarUsage: showsTodayUsage)
      let percentRow = (
        title: showsTodayUsage ? "\(todayPercentage)\(usageSeparator)\(percentage)" : percentage,
        remaining: percentage, used: todayPercentage, showsDollarUsage: false)
      let rows: [(title: String, remaining: String, used: String, showsDollarUsage: Bool)]
      switch store.planMenuBarUnit {
      case .both: rows = store.planPercentFirst ? [percentRow, dollarRow] : [dollarRow, percentRow]
      case .usd: rows = [dollarRow]
      case .percentage: rows = [percentRow]
      }
      let warning = store.planError == nil ? "" : "⚠ "
      let upper = warning + rows[0].title
      let lower = rows.dropFirst().first?.title
      let usageBudget: (isUpper: Bool, usageRange: NSRange, label: AgentPlanBudgetLabel)?
      if let index = rows.firstIndex(where: { $0.showsDollarUsage }), let difference = today?.budgetDifference {
        usageBudget = (
          index == 0,
          NSRange(location: index == 0 ? warning.utf16.count : 0, length: todayDollars.utf16.count),
          AgentPlanBudgetLabel(difference: difference)
        )
      } else {
        usageBudget = nil
      }
      let highlightsUsage = store.planHighlightsOverspend && (usageBudget?.label.difference ?? 0) < 0
      let fontSize = store.planMenuBarFontSize ?? (lower == nil ? 13 : 11.5)
      let personal = provider.activity.personal && provider.activity.plan ? sevenDayTitle : nil
      let color = store.menuBarDynamicColorsEnabled ? balance?.window.remainingPercent : nil
      let key = [
        "AP", upper, lower ?? "", personal ?? "", String(color ?? -1), String(fontSize),
        usageBudget.map { "\($0.isUpper):\($0.usageRange.location):\($0.usageRange.length):\($0.label.text)" } ?? "",
        String(highlightsUsage),
        button.effectiveAppearance.name.rawValue,
      ].joined(separator: "|")
      if key != lastStatusPresentationKey {
        button.effectiveAppearance.performAsCurrentDrawingAppearance {
          let image = MenuBarQuotaImage.agentPlan(
            upper: upper, lower: lower, fontSize: CGFloat(fontSize), usageBudget: usageBudget,
            highlightsUsage: highlightsUsage,
            percent: color, personalSevenDay: personal)
          button.title = ""
          button.image = image
          statusItem.length = image.size.width
        }
        lastStatusPresentationKey = key
      }
      let remainingHint = rows.map { $0.remaining }.joined(separator: " · ")
      let usedHint = rows.map { $0.used }.joined(separator: " · ")
      let budgetHint = usageBudget.map { budget in
        let difference = budget.label.difference
        if difference == 0 { return "今日用量与预算持平" }
        return "今日\(difference < 0 ? "超出预算" : "预算还剩") \(AgentPlanBalance.dollars(abs(difference))) USD"
      } ?? ""
      let hint = [provider.summary, provider.message, "个人 7 天剩余 \(sevenDayTitle)",
        balance == nil ? "Agent Plan 暂无数据" : "Agent Plan 剩余 \(remainingHint)",
        showsTodayUsage ? "今日已用（北京时间）\(usedHint)" : "",
        budgetHint,
        store.planError ?? "",
      ].filter { !$0.isEmpty }.joined(separator: "\n")
      button.toolTip = hint
      button.setAccessibilityLabel("Codex 额度")
      button.setAccessibilityValue(hint)
      return
    }
    let fiveHourStyle = store.menuBarQuotaStyle(for: .fiveHour)
    let sevenDayStyle = store.menuBarQuotaStyle(for: .sevenDay)
    let timeMode = store.menuBarTimeDisplayMode
    let fiveHourTime = DisplayFormatter.menuBarResetTime(
      for: fiveHourWindow,
      mode: timeMode,
      now: now
    )
    let sevenDayTime = DisplayFormatter.menuBarResetTime(
      for: sevenDayWindow,
      mode: timeMode,
      now: now
    )
    let dynamicColorsEnabled = store.menuBarDynamicColorsEnabled
    let presentationKey = [
      button.effectiveAppearance.name.rawValue,
      String(store.menuBarFontSize),
      String(dynamicColorsEnabled),
      String(showsFiveHourQuota),
      timeMode.rawValue,
      fiveHourStyle.rawValue,
      sevenDayStyle.rawValue,
      fiveHourTitle,
      fiveHourTime,
      fiveHourWindow.map { String($0.remainingPercent) } ?? "nil",
      sevenDayTitle,
      sevenDayTime,
      sevenDayWindow.map { String($0.remainingPercent) } ?? "nil",
    ].joined(separator: "|")

    if presentationKey != lastStatusPresentationKey {
      var image: NSImage?
      button.effectiveAppearance.performAsCurrentDrawingAppearance {
        image = MenuBarQuotaImage.make(
          fiveHourWindow: fiveHourWindow,
          sevenDayWindow: sevenDayWindow,
          showsFiveHourQuota: showsFiveHourQuota,
          fiveHourStyle: fiveHourStyle,
          sevenDayStyle: sevenDayStyle,
          fiveHourTime: fiveHourTime,
          sevenDayTime: sevenDayTime,
          primaryFontSize: store.menuBarFontSize,
          dynamicColorsEnabled: dynamicColorsEnabled
        )
      }
      if let image {
        lastStatusPresentationKey = presentationKey
        button.title = ""
        button.image = image
        statusItem.length = image.size.width
      }
    }

    let fiveHourDescription = DisplayFormatter.menuBarResetDescription(
      for: fiveHourWindow, mode: timeMode, now: now
    )
    let sevenDayDescription = DisplayFormatter.menuBarResetDescription(
      for: sevenDayWindow, mode: timeMode, now: now
    )
    button.toolTip =
      (showsFiveHourQuota ? "5 小时剩余 \(fiveHourTitle)，\(fiveHourDescription)\n" : "")
      + "7 天剩余 \(sevenDayTitle)，\(sevenDayDescription)"
    button.setAccessibilityLabel("Codex 额度")
    button.setAccessibilityValue(
      (showsFiveHourQuota ? "5 小时额度剩余 \(fiveHourTitle)，\(fiveHourDescription)；" : "")
        + "7 天额度剩余 \(sevenDayTitle)，\(sevenDayDescription)"
    )
  }

  /// Starts a coalescible local timer for minute changes, reset expiry and absolute-mode midnight rollover.
  private func startMenuBarCountdownTimer() {
    menuBarCountdownTimer?.invalidate()
    let timer = Timer.scheduledTimer(withTimeInterval: 30, repeats: true) {
      [weak self] _ in
      self?.renderStatusItem()
    }
    timer.tolerance = 1
    menuBarCountdownTimer = timer
  }

  /// Observes calendar and system-time events so absolute times and today's date update immediately.
  /// These callbacks only render retained quota data and never cause an additional network request.
  private func observeTimeChanges() {
    for name in [
      NSNotification.Name.NSSystemTimeZoneDidChange,
      NSNotification.Name.NSCalendarDayChanged,
      NSNotification.Name.NSSystemClockDidChange,
    ] {
      let observer = NotificationCenter.default.addObserver(
        forName: name, object: nil, queue: .main
      ) { [weak self] _ in
        self?.renderStatusItem()
        self?.renderVisiblePopover()
      }
      timeChangeObservers.append(observer)
    }
  }

  /// 先收起额度面板，再由设置窗口接管键盘焦点。agentPlan 为真时直达公司模型目录。
  private func openSettings(agentPlan: Bool = false) {
    dismissPanel()
    settingsWindowController.present(agentPlan: agentPlan)
  }

  /// 再次点击菜单栏按钮时收起面板，首次打开时仅置前并保持按钮高亮。
  @objc private func togglePopover() {
    guard let button = statusItem.button else { return }
    if panel.isVisible {
      dismissPanel()
      return
    }
    panel.showOrUpdate(below: button)
    guard panel.isVisible else { return }
    button.highlight(true)
    observePanelDismissal()
    if let window = button.window {
      for name in [NSWindow.didMoveNotification, NSWindow.didResizeNotification] {
        NotificationCenter.default.addObserver(
          self, selector: #selector(statusItemDidMove(_:)), name: name, object: window
        )
      }
    }
  }

  /// notification 来自菜单栏按钮窗口，图标增减或宽度变化时让箭头继续对准按钮。
  @objc private func statusItemDidMove(_ notification: Notification) {
    renderVisiblePopover()
  }

  /// 全局只观察其他应用的鼠标按下事件。本应用内保留面板和菜单栏按钮的正常点击，
  /// 在设置窗口等其他位置点击时收起面板，不拦截前台应用的按键或鼠标移动。
  private func observePanelDismissal() {
    let clicks: NSEvent.EventTypeMask = [.leftMouseDown, .rightMouseDown, .otherMouseDown]
    if let monitor = NSEvent.addGlobalMonitorForEvents(matching: clicks, handler: {
      [weak self] _ in self?.dismissPanel()
    }) {
      dismissalMonitors.append(monitor)
    }
    if let monitor = NSEvent.addLocalMonitorForEvents(matching: clicks.union(.keyDown), handler: {
      [weak self] event in
      guard let self else { return event }
      if event.type == .keyDown {
        guard event.keyCode == 53 else { return event }
        self.dismissPanel()
        return nil
      }
      if event.window !== self.panel, event.window !== self.statusItem.button?.window {
        self.dismissPanel()
      }
      return event
    }) {
      dismissalMonitors.append(monitor)
    }
    for name in [
      NSWorkspace.activeSpaceDidChangeNotification, NSWorkspace.didActivateApplicationNotification,
    ] {
      let observer = NSWorkspace.shared.notificationCenter.addObserver(
        forName: name, object: nil, queue: .main
      ) { [weak self] _ in self?.dismissPanel() }
      workspaceObservers.append(observer)
    }
  }

  /// 统一移除本次展示的事件监听、清除菜单栏高亮并结束面板刷新。
  private func dismissPanel() {
    for monitor in dismissalMonitors {
      NSEvent.removeMonitor(monitor)
    }
    dismissalMonitors.removeAll()
    for observer in workspaceObservers {
      NSWorkspace.shared.notificationCenter.removeObserver(observer)
    }
    workspaceObservers.removeAll()
    for name in [NSWindow.didMoveNotification, NSWindow.didResizeNotification] {
      NotificationCenter.default.removeObserver(self, name: name, object: nil)
    }
    statusItem.button?.highlight(false)
    panel.dismiss()
  }
}
