import AppKit

/// 让非激活面板里的分段选择器首次点击即可切换，不抢走当前应用的键盘焦点。
private final class PanelSegmentedControl: NSSegmentedControl {
  /// 直接处理首次鼠标事件，避免需要先点击一次激活面板。
  override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

/// 公司套餐区，依次展示小时用量、日用量和本月余额。
final class AgentPlanView: NSStackView {
  /// 今日总额包含加量包。
  private let today = NSTextField(labelWithString: "")
  /// 含当前小时的最近 N 个整点用量，置于日用量图表上方。
  private let hourlyChart = QuotaUsageChartView(style: .hourlyDollars)
  /// 选择最近 10 小时、24 小时或 7 天的小时分段控件。
  private let hourlyRangeControl = PanelSegmentedControl(
    labels: AgentPlanHourlyRange.allCases.map(\.controlTitle),
    trackingMode: .selectOne, target: nil, action: nil)
  /// 默认只标注时区和单位，悬停时替换为对应小时及其金额。
  private let hourlyDetail = NSTextField(labelWithString: "暂无用量数据")
  /// 左上角显示日图时区和单位，悬停时替换为对应日期、金额和预算差额。
  private let dailyDetail = NSTextField(labelWithString: "暂无用量数据")
  /// 在日图上方显示当前基础余额折算的工作日日均金额和剩余工作日。
  private let budget = NSTextField(labelWithString: "")
  /// 日用量按北京时间自然日分桶，柱顶依次展示用量和预算差额。
  private let chart = QuotaUsageChartView(style: .dailyDollars)
  /// 选择最近 7 天或 30 天的日用量分段控件。
  private let dailyRangeControl = PanelSegmentedControl(
    labels: AgentPlanDailyRange.allCases.map(\.controlTitle),
    trackingMode: .selectOne, target: nil, action: nil)
  /// 展示月度基础余额与百分比。
  private let remaining = NSTextField(labelWithString: "")
  /// 以剩余比例绘制，和个人额度进度方向保持一致。
  private let progress = QuotaProgressView()
  /// 展示已用额度和当月实际发放额度。
  private let used = NSTextField(labelWithString: "")
  /// 有加量包时单独列出剩余额度。
  private let booster = NSTextField(labelWithString: "")
  /// 区分余额更新时间、统计延迟和查询错误。
  private let status = NSTextField(wrappingLabelWithString: "")
  /// 放在原有席位统计之后，折叠时只保留本机详情和目录的入口。
  let localDetails = AgentPlanLocalDetailsView(frame: .zero)
  /// 保存共享仓库引用，供两个范围选择器读写当前选择。
  private weak var store: CodexQuotaStore?

  /// frame 是初始边界，最终高度按数据和父弹窗宽度自动计算。
  override init(frame: NSRect) {
    super.init(frame: frame)
    orientation = .vertical
    alignment = .leading
    spacing = 6
    let title = NSTextField(labelWithString: "Agent Plan · 公司")
    let hourlyTitle = NSTextField(labelWithString: "小时用量")
    let dailyTitle = NSTextField(labelWithString: "日用量")
    let base = NSTextField(labelWithString: "本月基础额度")
    for label in [title, hourlyTitle, dailyTitle, today, base, remaining] {
      label.font = .monospacedDigitSystemFont(ofSize: 13, weight: .semibold)
      label.textColor = QuotaPopoverColors.primaryText
    }
    title.font = .systemFont(ofSize: 14, weight: .semibold)
    today.textColor = QuotaPopoverColors.accentText
    for label in [hourlyDetail, dailyDetail, budget, used, booster, status] {
      label.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular)
      label.textColor = QuotaPopoverColors.secondaryText
    }
    for control in [hourlyRangeControl, dailyRangeControl] {
      control.segmentStyle = .rounded
      control.controlSize = .small
      control.refusesFirstResponder = true
      control.target = self
    }
    hourlyRangeControl.action = #selector(hourlyRangeChanged)
    hourlyRangeControl.setAccessibilityLabel("最近小时数")
    dailyRangeControl.action = #selector(dailyRangeChanged)
    dailyRangeControl.setAccessibilityLabel("最近天数")
    budget.toolTip = "建议从北京时间明天起算，只看基础额度：当天没超就先留出当天预算，超出后按当前基础余额平分。"
      + "柱顶差额以 USD 计，按含加量包的总用量比较：绿色 + 表示尚余，红色 − 表示超出。"
    hourlyDetail.alignment = .right
    hourlyChart.onHoverChange = { [weak self] detail in
      guard let self else { return }
      hourlyDetail.stringValue = detail ?? (hourlyChart.isHidden ? "暂无用量数据" : "北京时间 · USD")
      hourlyDetail.textColor = detail == nil ? QuotaPopoverColors.secondaryText : QuotaPopoverColors.accentText
    }
    chart.onHoverChange = { [weak self] detail in
      guard let self else { return }
      dailyDetail.stringValue = detail ?? (chart.isHidden ? "暂无用量数据" : "北京时间 · USD")
      dailyDetail.textColor = detail == nil ? QuotaPopoverColors.secondaryText : QuotaPopoverColors.accentText
    }
    let header = NSStackView(views: [title, NSView(), today])
    let hourlyHeader = NSStackView(views: [hourlyTitle, NSView(), hourlyRangeControl])
    let dailyHeader = NSStackView(views: [dailyTitle, NSView(), dailyRangeControl])
    let amount = NSStackView(views: [base, NSView(), remaining])
    for row in [header, amount] { row.alignment = .firstBaseline }
    for row in [hourlyHeader, dailyHeader] { row.alignment = .centerY }
    for item: NSView in [
      header, hourlyHeader, hourlyDetail, hourlyChart, dailyHeader, dailyDetail, budget, chart, amount, progress,
      used, booster, status, localDetails,
    ] {
      addArrangedSubview(item)
      item.widthAnchor.constraint(equalTo: widthAnchor).isActive = true
    }
    setCustomSpacing(2, after: hourlyHeader)
    setCustomSpacing(4, after: hourlyDetail)
    setCustomSpacing(12, after: hourlyChart)
    setCustomSpacing(2, after: dailyHeader)
    setCustomSpacing(3, after: dailyDetail)
    setCustomSpacing(0, after: budget)
    setCustomSpacing(12, after: chart)
    setCustomSpacing(10, after: status)
    hourlyChart.heightAnchor.constraint(equalToConstant: 84).isActive = true
    chart.heightAnchor.constraint(equalToConstant: 117).isActive = true
    progress.heightAnchor.constraint(equalToConstant: 6).isActive = true
  }

  /// 该视图完全使用代码创建，不能从归档恢复。
  required init?(coder: NSCoder) { fatalError("不支持归档初始化") }

  /// 根据余额、两种粒度的用量和查询状态更新各区域，查询失败时保留同一席位的数据。
  /// - Parameter store: 提供公司余额、小时用量、日用量和查询错误的状态仓库。
  func update(_ store: CodexQuotaStore) {
    self.store = store
    let balance = store.planBalance
    let trend = store.planTrend
    let now = Date()
    let money = AgentPlanBalance.dollars
    today.stringValue = trend?.todayAmount(at: now).map { "今日已用 \(money($0)) USD" } ?? "今日暂无数据"
    let hourlyRange = store.planHourlyRange
    let dailyRange = store.planDailyRange
    hourlyRangeControl.selectedSegment = AgentPlanHourlyRange.allCases.firstIndex(of: hourlyRange) ?? -1
    dailyRangeControl.selectedSegment = AgentPlanDailyRange.allCases.firstIndex(of: dailyRange) ?? -1
    let hourCount = hourlyRange.hours
    let hours = store.planHourlyUsage?.columns(at: now, hourCount: hourCount) ?? []
    hourlyChart.isHidden = hours.isEmpty
    hourlyChart.update(hours, columnCount: hourCount)
    let recommendation = AgentPlanWorkdayBudget.recommendation(balance: balance, trend: trend, now: now)
    budget.isHidden = recommendation == nil && trend != nil
    budget.stringValue = recommendation.map { recommendation in
      guard recommendation.workdays > 0 else { return "重置前无工作日" }
      guard let amount = recommendation.amount else { return "预算数据待更新" }
      return "未来 \(recommendation.workdays) 个工作日，建议每天用 \(money(amount)) USD"
        + (recommendation.isProvisional ? "（暂估）" : "")
    } ?? (trend == nil ? "暂无用量数据" : "")
    chart.isHidden = trend == nil
    chart.update(trend?.days ?? [], columnCount: dailyRange.days)
    remaining.stringValue = balance.map { "剩余 \(money($0.remaining)) USD · \($0.title(percent: true))" } ?? "—"
    progress.update(remainingPercent: balance?.window.remainingPercent ?? 0, color: .systemIndigo)
    used.stringValue = balance.map { "已用 \(money($0.used)) / \(money($0.total)) USD" } ?? ""
    used.isHidden = balance == nil
    booster.isHidden = balance?.booster == nil
    booster.stringValue = balance?.booster.map { "加量包剩余 \(money($0)) USD · 紫色为加量包消耗" } ?? ""
    status.textColor = store.planError == nil ? QuotaPopoverColors.secondaryText : .systemOrange
    let label = DisplayFormatter.freshness(balance?.fetchedAt)
    status.stringValue = [label, store.planError ?? (trend?.partial == true ? "今日仍在统计" : nil)]
      .compactMap { $0 }.joined(separator: " · ")
    localDetails.update(
      snapshot: store.planLocalSnapshot, loading: store.planLocalLoading, error: store.planLocalError,
      hourRange: hourlyRange, dayRange: dailyRange)
  }

  /// 保存分段控件选中的小时范围，立即触发小时图和本机统计刷新。
  @objc private func hourlyRangeChanged() {
    let ranges = AgentPlanHourlyRange.allCases
    guard ranges.indices.contains(hourlyRangeControl.selectedSegment) else { return }
    store?.planHourlyRange = ranges[hourlyRangeControl.selectedSegment]
  }

  /// 保存分段控件选中的天数范围，立即触发日用量图和本机统计刷新。
  @objc private func dailyRangeChanged() {
    let ranges = AgentPlanDailyRange.allCases
    guard ranges.indices.contains(dailyRangeControl.selectedSegment) else { return }
    store?.planDailyRange = ranges[dailyRangeControl.selectedSegment]
  }
}
