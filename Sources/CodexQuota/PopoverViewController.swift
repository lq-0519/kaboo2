import AppKit

/// Renders the complete menu-bar popover and owns its visibility-scoped countdown timer.
final class PopoverViewController: NSViewController {
  /// Shared store supplying live snapshots and accepting refresh settings.
  private let store: CodexQuotaStore

  /// 在弹窗首屏展示今天和最近七个本地自然日观察到的七天额度消耗。
  private let dailyQuotaUsageView = DailyQuotaUsageView()

  /// 公司额度始终位于个人重置卡下方，两套数据互不遮挡。
  private let planView = AgentPlanView(frame: .zero)
  /// 状态显示实际运行中的提供方，空闲时标注全局默认值。
  private let routeLabel = NSTextField(labelWithString: "")
  /// 有配置读取错误或上下文窗口重载提示时展开。
  private let routeNotice = NSTextField(wrappingLabelWithString: "")

  /// 弹窗默认完整展开，仅在屏幕高度不足时保留滚轮和触控板滚动。
  private let scrollView = NSScrollView()

  /// 同时容纳正文、上下留白和贴边分隔线，为弹窗提供完整的布局高度。
  private let document = FlippedDocumentView()

  /// Five-hour quota view placed first to match the status-item order.
  private let fiveHourView = QuotaRowView()

  /// 成功查询但未返回五小时额度时，替代额度行展示套餐名称和缺失说明；加载中仍使用原占位状态。
  private let planSummaryView = NSStackView()

  /// 展示与当前额度快照匹配的套餐名称；未知套餐只显示通用标题，不将缺少五小时额度等同于 Pro。
  private let planLabel = NSTextField(labelWithString: "当前套餐")

  /// Seven-day quota view placed second to match the status-item order.
  private let sevenDayView = QuotaRowView()

  /// Error text for the quota path, collapsed when the latest request succeeded.
  private let quotaErrorLabel = NSTextField(labelWithString: "")

  /// Section count that uses the authoritative `availableCount`.
  private let creditsCountLabel = NSTextField(labelWithString: "--")

  /// Dynamic stack containing individual reset-credit cards or one empty state.
  private let creditsStack = NSStackView()

  /// Active credit cards retained for local one-second countdown ticks.
  private var creditRows: [ResetCreditRowView] = []

  /// Footer freshness summary for both independent data paths.
  private let freshnessLabel = NSTextField(labelWithString: "")

  /// Header activity indicator reflecting either refresh path.
  private let progressIndicator = NSProgressIndicator()

  /// Icon-only refresh command that triggers both independent queries.
  private lazy var refreshButton = makeIconButton(
    symbol: "arrow.clockwise",
    tooltip: "立即刷新",
    action: #selector(refreshClicked)
  )

  /// Icon-only settings command that opens the dedicated preferences window.
  private lazy var settingsButton = makeIconButton(
    symbol: "gearshape",
    tooltip: "设置",
    action: #selector(settingsClicked)
  )

  /// Icon-only quit command kept away from the main data scanning path.
  private lazy var quitButton = makeIconButton(
    symbol: "power",
    tooltip: "退出 Codex Quota",
    action: #selector(quitClicked)
  )

  /// Timer that updates relative labels only while the popover is open.
  private var countdownTimer: Timer?

  /// Callback supplied by the app delegate to open the retained settings window.
  var onOpenSettings: (() -> Void)?

  /// Creates a popover bound to one long-lived application store.
  init(store: CodexQuotaStore) {
    self.store = store
    super.init(nibName: nil, bundle: nil)
    preferredContentSize = NSSize(width: 380, height: 560)
  }

  /// Prevents construction from archived interface files because the UI is programmatic.
  required init?(coder: NSCoder) {
    fatalError("init(coder:) is not supported")
  }

  /// Builds the scrollable, full-width data surface with no nested page cards.
  override func loadView() {
    view = PopoverTintView(frame: NSRect(x: 0, y: 0, width: 380, height: 600))

    scrollView.translatesAutoresizingMaskIntoConstraints = false
    scrollView.drawsBackground = false
    scrollView.hasVerticalScroller = false
    scrollView.verticalScrollElasticity = .none
    scrollView.hasHorizontalScroller = false
    view.addSubview(scrollView)

    document.translatesAutoresizingMaskIntoConstraints = false
    scrollView.documentView = document

    let titleLabel = NSTextField(labelWithString: "Codex 用量")
    titleLabel.font = .systemFont(ofSize: 16, weight: .semibold)
    titleLabel.textColor = QuotaPopoverColors.primaryText
    routeLabel.font = .systemFont(ofSize: 11, weight: .medium)
    routeLabel.textColor = QuotaPopoverColors.accentText
    routeLabel.lineBreakMode = .byTruncatingTail
    routeLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
    routeNotice.font = .systemFont(ofSize: 11)
    routeNotice.textColor = .systemOrange

    progressIndicator.style = .spinning
    progressIndicator.controlSize = .small
    progressIndicator.isDisplayedWhenStopped = false

    let headerSpacer = NSView()
    headerSpacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
    let header = NSStackView(
      views: [
        titleLabel,
        headerSpacer,
        routeLabel,
        progressIndicator,
        refreshButton,
        settingsButton,
        quitButton,
      ]
    )
    header.orientation = .horizontal
    header.alignment = .centerY
    header.spacing = 8

    quotaErrorLabel.font = .systemFont(ofSize: 11)
    quotaErrorLabel.textColor = .systemRed
    quotaErrorLabel.maximumNumberOfLines = 2
    quotaErrorLabel.lineBreakMode = .byWordWrapping
    quotaErrorLabel.isHidden = true

    planLabel.font = .systemFont(ofSize: 13, weight: .semibold)
    planLabel.textColor = QuotaPopoverColors.primaryText
    let noFiveHourLabel = NSTextField(labelWithString: "无 5 小时额度")
    noFiveHourLabel.font = .systemFont(ofSize: 12)
    noFiveHourLabel.textColor = QuotaPopoverColors.secondaryText
    planSummaryView.orientation = .vertical
    planSummaryView.alignment = .leading
    planSummaryView.spacing = 6
    planSummaryView.addArrangedSubview(planLabel)
    planSummaryView.addArrangedSubview(noFiveHourLabel)
    planSummaryView.isHidden = true

    let creditsTitle = NSTextField(labelWithString: "重置卡")
    creditsTitle.font = .systemFont(ofSize: 13, weight: .semibold)
    creditsTitle.textColor = QuotaPopoverColors.primaryText
    creditsCountLabel.font = .monospacedDigitSystemFont(ofSize: 12, weight: .semibold)
    creditsCountLabel.textColor = QuotaPopoverColors.secondaryText
    creditsCountLabel.alignment = .right

    let creditsSpacer = NSView()
    creditsSpacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
    let creditsHeader = NSStackView(
      views: [creditsTitle, creditsSpacer, creditsCountLabel]
    )
    creditsHeader.orientation = .horizontal
    creditsHeader.alignment = .centerY
    creditsHeader.spacing = 8

    creditsStack.orientation = .vertical
    creditsStack.alignment = .leading
    creditsStack.spacing = 8

    freshnessLabel.font = .monospacedDigitSystemFont(ofSize: 10, weight: .regular)
    freshnessLabel.textColor = QuotaPopoverColors.secondaryText
    freshnessLabel.lineBreakMode = .byTruncatingTail

    let headerDivider = divider()
    let dailyUsageDivider = divider()
    let fiveHourDivider = divider()
    let quotaDivider = divider()
    let footerDivider = divider()
    let planDivider = divider(betweenAccounts: true)
    // 栈内只为粗分隔线预留高度，实际色条放在滚动文档上，避开正文两侧的缩进。
    let planDividerSlot = NSView()
    let contentStack = NSStackView()
    for arrangedView in [
      header,
      routeNotice,
      headerDivider,
      dailyQuotaUsageView,
      dailyUsageDivider,
      planSummaryView,
      fiveHourView,
      fiveHourDivider,
      sevenDayView,
      quotaErrorLabel,
      quotaDivider,
      creditsHeader,
      creditsStack,
      planDividerSlot,
      planView,
      footerDivider,
      freshnessLabel,
    ] {
      contentStack.addArrangedSubview(arrangedView)
    }
    contentStack.orientation = .vertical
    contentStack.alignment = .leading
    contentStack.spacing = 12
    contentStack.detachesHiddenViews = true
    contentStack.translatesAutoresizingMaskIntoConstraints = false
    document.addSubview(contentStack)
    document.addSubview(planDivider)

    NSLayoutConstraint.activate([
      scrollView.topAnchor.constraint(equalTo: view.topAnchor),
      scrollView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
      scrollView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
      scrollView.bottomAnchor.constraint(equalTo: view.bottomAnchor),
      document.widthAnchor.constraint(equalTo: scrollView.contentView.widthAnchor),
      contentStack.topAnchor.constraint(equalTo: document.topAnchor, constant: 16),
      contentStack.leadingAnchor.constraint(equalTo: document.leadingAnchor, constant: 18),
      contentStack.trailingAnchor.constraint(equalTo: document.trailingAnchor, constant: -18),
      contentStack.bottomAnchor.constraint(equalTo: document.bottomAnchor, constant: -16),
      header.widthAnchor.constraint(equalTo: contentStack.widthAnchor),
      routeNotice.widthAnchor.constraint(equalTo: contentStack.widthAnchor),
      planDividerSlot.widthAnchor.constraint(equalTo: contentStack.widthAnchor),
      planDividerSlot.heightAnchor.constraint(equalTo: planDivider.heightAnchor),
      planDivider.topAnchor.constraint(equalTo: planDividerSlot.topAnchor),
      planDivider.leadingAnchor.constraint(equalTo: document.leadingAnchor),
      planDivider.trailingAnchor.constraint(equalTo: document.trailingAnchor),
      planView.widthAnchor.constraint(equalTo: contentStack.widthAnchor),
      dailyQuotaUsageView.widthAnchor.constraint(equalTo: contentStack.widthAnchor),
      planSummaryView.widthAnchor.constraint(equalTo: contentStack.widthAnchor),
      fiveHourView.widthAnchor.constraint(equalTo: contentStack.widthAnchor),
      sevenDayView.widthAnchor.constraint(equalTo: contentStack.widthAnchor),
      quotaErrorLabel.widthAnchor.constraint(equalTo: contentStack.widthAnchor),
      creditsHeader.widthAnchor.constraint(equalTo: contentStack.widthAnchor),
      creditsStack.widthAnchor.constraint(equalTo: contentStack.widthAnchor),
      freshnessLabel.widthAnchor.constraint(equalTo: contentStack.widthAnchor),
      headerDivider.widthAnchor.constraint(equalTo: contentStack.widthAnchor),
      dailyUsageDivider.widthAnchor.constraint(equalTo: contentStack.widthAnchor),
      fiveHourDivider.widthAnchor.constraint(equalTo: contentStack.widthAnchor),
      quotaDivider.widthAnchor.constraint(equalTo: contentStack.widthAnchor),
      footerDivider.widthAnchor.constraint(equalTo: contentStack.widthAnchor),
    ])
  }

  /// 面板每次移到前台后检查重置卡是否过期，并启动本次展示的倒计时。
  /// 面板反复显示时内容视图始终挂在窗口上，因此由面板显式通知显示和隐藏。
  func panelDidShow() {
    store.refreshCreditsIfStale()
    startCountdownTimer()
  }

  /// 收起时停止界面计时和加载动画，后台数据刷新仍由共享数据源继续管理。
  func panelWillHide() {
    countdownTimer?.invalidate()
    countdownTimer = nil
    progressIndicator.stopAnimation(nil)
  }

  /// 打开前加载最新快照，按显示器可用高度预先确定弹窗尺寸，并将内容滚回顶部。
  func prepareForPresentation(maximumHeight: CGFloat) {
    _ = view
    store.refreshDailyQuotaUsageAccount()
    renderSnapshot(maximumHeight: maximumHeight)
    scrollView.contentView.scroll(to: .zero)
    scrollView.reflectScrolledClipView(scrollView.contentView)
  }

  /// 仅在面板显示期间同步最新数据，maximumHeight 表示按钮下方可分配给内容的高度。
  func render(maximumHeight: CGFloat) {
    guard isViewLoaded, view.window?.isVisible == true else { return }
    renderSnapshot(maximumHeight: maximumHeight)
  }

  /// 在面板可见更新或打开前准备时，同步额度、套餐说明、重置卡、刷新状态和内容高度。
  /// 仅在已有成功快照且缺少五小时窗口时显示套餐说明，避免将加载中或首次查询失败误判为无额度。
  private func renderSnapshot(maximumHeight: CGFloat) {
    let provider = store.provider
    routeLabel.stringValue = provider.summary
    routeLabel.toolTip = provider.summary
    routeNotice.stringValue = provider.message
    routeNotice.isHidden = provider.message.isEmpty
    planView.update(store)
    dailyQuotaUsageView.update(days: store.recentDailyQuotaUsage())
    let snapshot = store.quotaSnapshot
    let showsPlanSummary = snapshot != nil && snapshot?.fiveHour == nil
    fiveHourView.isHidden = showsPlanSummary
    planSummaryView.isHidden = !showsPlanSummary
    planLabel.stringValue = snapshot?.planDisplayName.map { "当前套餐：\($0)" } ?? "当前套餐"

    sevenDayView.update(
      window: snapshot?.sevenDay,
      fallbackKind: .sevenDay
    )
    fiveHourView.update(
      window: snapshot?.fiveHour,
      fallbackKind: .fiveHour
    )

    quotaErrorLabel.stringValue = store.quotaError ?? ""
    quotaErrorLabel.isHidden = store.quotaError == nil
    refreshButton.isEnabled = !store.isRefreshing
    store.isRefreshing
      ? progressIndicator.startAnimation(nil) : progressIndicator.stopAnimation(nil)

    rebuildCredits()
    let quotaFreshness = DisplayFormatter.freshness(store.quotaSnapshot?.fetchedAt)
    let creditFreshness = DisplayFormatter.freshness(store.creditsSnapshot?.fetchedAt)
    freshnessLabel.stringValue = "额度 \(quotaFreshness) · 重置卡 \(creditFreshness)"
    updatePreferredContentSize(maximumHeight: maximumHeight)
  }

  /// Creates a symbol-only command button with an explicit accessibility description.
  private func makeIconButton(symbol: String, tooltip: String, action: Selector) -> NSButton {
    let button = PanelActionButton()
    button.refusesFirstResponder = true
    button.image = NSImage(systemSymbolName: symbol, accessibilityDescription: tooltip)
    button.imagePosition = .imageOnly
    button.contentTintColor = QuotaPopoverColors.accentText
    button.bezelStyle = .texturedRounded
    button.isBordered = true
    button.controlSize = .small
    button.toolTip = tooltip
    button.target = self
    button.action = action
    return button
  }

  /// betweenAccounts 只在个人与公司额度之间启用，使用实心色条加粗分界，其他分隔线沿用系统样式。
  private func divider(betweenAccounts: Bool = false) -> NSBox {
    let box = NSBox()
    if betweenAccounts {
      box.boxType = .custom
      box.titlePosition = .noTitle
      box.borderWidth = 0
      box.fillColor = QuotaPopoverColors.secondaryText.withAlphaComponent(0.50)
      box.cornerRadius = 0
    } else {
      box.boxType = .separator
    }
    box.translatesAutoresizingMaskIntoConstraints = false
    box.heightAnchor.constraint(equalToConstant: betweenAccounts ? 3 : 1).isActive = true
    return box
  }

  /// Rebuilds the repeated credit cards after a low-frequency store update.
  private func rebuildCredits() {
    for view in creditsStack.arrangedSubviews {
      creditsStack.removeArrangedSubview(view)
      view.removeFromSuperview()
    }
    creditRows.removeAll()

    guard let snapshot = store.creditsSnapshot else {
      creditsCountLabel.stringValue = "--"
      creditsStack.addArrangedSubview(
        mutedLabel(store.creditsError ?? "正在读取重置卡")
      )
      return
    }

    creditsCountLabel.stringValue = "\(snapshot.availableCount) 张"
    for credit in snapshot.items {
      let row = ResetCreditRowView(credit: credit)
      creditRows.append(row)
      creditsStack.addArrangedSubview(row)
      row.widthAnchor.constraint(equalTo: creditsStack.widthAnchor).isActive = true
    }

    if snapshot.items.isEmpty {
      creditsStack.addArrangedSubview(
        mutedLabel(snapshot.availableCount == 0 ? "暂无可用重置卡" : "重置卡明细未提供")
      )
    } else if snapshot.items.count < snapshot.availableCount {
      let omitted = snapshot.availableCount - snapshot.items.count
      creditsStack.addArrangedSubview(mutedLabel("另有 \(omitted) 张未提供明细"))
    }
    if store.creditsError != nil {
      creditsStack.addArrangedSubview(mutedLabel("更新失败 · 显示上次结果"))
    }
  }

  /// Creates one wrapping secondary label for empty, omitted, or stale states.
  private func mutedLabel(_ text: String) -> NSTextField {
    let label = NSTextField(wrappingLabelWithString: text)
    label.font = .systemFont(ofSize: 11)
    label.textColor = QuotaPopoverColors.secondaryText
    return label
  }

  /// 按当前宽度下文档的实际高度展开，包含贴边分隔线和换行文字。maximumHeight 为菜单栏下方的可用高度。
  private func updatePreferredContentSize(maximumHeight: CGFloat) {
    view.layoutSubtreeIfNeeded()
    let requiredHeight = ceil(document.frame.height)
    let boundedHeight = min(maximumHeight, max(260, requiredHeight))
    let size = NSSize(width: 380, height: boundedHeight)
    if preferredContentSize != size {
      preferredContentSize = size
    }
  }

  /// Starts a coalescible one-second timer that changes only countdown strings.
  private func startCountdownTimer() {
    countdownTimer?.invalidate()
    let timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
      guard let self else {
        return
      }
      let now = Date()
      self.sevenDayView.updateCountdown(now: now)
      self.fiveHourView.updateCountdown(now: now)
      self.planView.updateCountdown()
      for row in self.creditRows {
        row.updateCountdown(now: now)
      }
    }
    timer.tolerance = 0.15
    countdownTimer = timer
  }

  /// Handles the icon-only manual refresh command.
  @objc private func refreshClicked() {
    store.refreshAll()
  }

  /// Handles the icon-only settings command through the app delegate callback.
  @objc private func settingsClicked() {
    onOpenSettings?()
  }

  /// Terminates the accessory application without leaving a status item behind.
  @objc private func quitClicked() {
    NSApplication.shared.terminate(nil)
  }
}

/// 允许面板处于后台时直接操作刷新、设置和退出按钮。
private final class PanelActionButton: NSButton {
  /// 直接处理首次鼠标事件 event，无需先点击一次激活窗口。
  override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

/// 在原生弹窗的毛玻璃上叠加色调，露出背景模糊并维持内容的辨识度。
private final class PopoverTintView: NSView {
  /// 将当前外观的半透明色调绘制到需要更新的区域，由 AppKit 与原生材质合成。
  override func draw(_ dirtyRect: NSRect) {
    QuotaPopoverColors.backdropTint.setFill()
    NSBezierPath(rect: dirtyRect).fill()
  }

  /// 系统外观切换后按新的颜色和不透明度重画色调。
  override func viewDidChangeEffectiveAppearance() {
    super.viewDidChangeEffectiveAppearance()
    needsDisplay = true
  }
}
