import AppKit

/// 公司套餐区，依次展示小时用量、七日用量和本月余额。
final class AgentPlanView: NSStackView {
  /// 今日总额包含加量包。
  private let today = NSTextField(labelWithString: "")
  /// 含当前小时的 12 个整点用量，置于七天图表上方。
  private let hourlyChart = QuotaUsageChartView(style: .hourlyDollars)
  /// 默认只标注时区和单位，悬停时替换为对应小时及其金额。
  private let hourlyDetail = NSTextField(labelWithString: "暂无用量数据")
  /// 在日图上方显示当前基础余额折算的工作日日均金额和剩余工作日。
  private let budget = NSTextField(labelWithString: "")
  /// 七天用量按北京时间自然日分桶。
  private let chart = QuotaUsageChartView(style: .dailyDollars)
  /// 区间累计使用接口返回合计。
  private let total = NSTextField(labelWithString: "")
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

  /// frame 是初始边界，最终高度按数据和父弹窗宽度自动计算。
  override init(frame: NSRect) {
    super.init(frame: frame)
    orientation = .vertical
    alignment = .leading
    spacing = 6
    let title = NSTextField(labelWithString: "Agent Plan · 公司")
    let hourlyTitle = NSTextField(labelWithString: "近 \(AgentPlanHourlyUsage.hourCount) 小时用量")
    let zone = NSTextField(labelWithString: "北京时间 · USD")
    let base = NSTextField(labelWithString: "本月基础额度")
    for label in [title, today, hourlyTitle, base, remaining] {
      label.font = .monospacedDigitSystemFont(ofSize: 13, weight: .semibold)
      label.textColor = QuotaPopoverColors.primaryText
    }
    title.font = .systemFont(ofSize: 14, weight: .semibold)
    today.textColor = QuotaPopoverColors.accentText
    for label in [hourlyDetail, budget, total, zone, used, booster, status] {
      label.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular)
      label.textColor = QuotaPopoverColors.secondaryText
    }
    budget.toolTip = "北京时间，当前基础余额按重置前的周一至周五平分，今天是工作日就计入。"
      + "短线是当日预算：红色超出，绿色未超，灰色暂无用量。比较包含加量包的总用量。"
    hourlyDetail.alignment = .right
    hourlyChart.onHourHoverChange = { [weak self] detail in
      guard let self else { return }
      hourlyDetail.stringValue = detail ?? (hourlyChart.isHidden ? "暂无用量数据" : "北京时间 · USD")
      hourlyDetail.textColor = detail == nil ? QuotaPopoverColors.secondaryText : QuotaPopoverColors.accentText
    }
    let header = NSStackView(views: [title, NSView(), today])
    let hourlyHeader = NSStackView(views: [hourlyTitle, NSView(), hourlyDetail])
    let footer = NSStackView(views: [zone, NSView(), total])
    let amount = NSStackView(views: [base, NSView(), remaining])
    for row in [header, hourlyHeader, footer, amount] { row.alignment = .firstBaseline }
    for item: NSView in [
      header, hourlyHeader, hourlyChart, budget, chart, footer, amount, progress, used, booster, status,
      localDetails,
    ] {
      addArrangedSubview(item)
      item.widthAnchor.constraint(equalTo: widthAnchor).isActive = true
    }
    setCustomSpacing(12, after: hourlyChart)
    setCustomSpacing(12, after: footer)
    setCustomSpacing(10, after: status)
    hourlyChart.heightAnchor.constraint(equalToConstant: 84).isActive = true
    chart.heightAnchor.constraint(equalToConstant: 105).isActive = true
    progress.heightAnchor.constraint(equalToConstant: 6).isActive = true
  }

  /// 该视图完全使用代码创建，不能从归档恢复。
  required init?(coder: NSCoder) { fatalError("不支持归档初始化") }

  /// 根据余额、两种粒度的用量和查询状态更新各区域，查询失败时保留同一席位的数据。
  /// - Parameter store: 提供公司余额、小时用量、日用量和查询错误的状态仓库。
  func update(_ store: CodexQuotaStore) {
    let balance = store.planBalance
    let trend = store.planTrend
    let now = Date()
    let money = AgentPlanBalance.dollars
    today.stringValue = trend?.todayAmount(at: now).map { "今日已用 \(money($0)) USD" } ?? "今日暂无数据"
    let hours = store.planHourlyUsage?.columns(at: now) ?? []
    hourlyChart.isHidden = hours.isEmpty
    hourlyChart.update(hours)
    let recommendation = AgentPlanWorkdayBudget.recommendation(balance: balance, now: now)
    budget.isHidden = recommendation == nil
    budget.stringValue = recommendation.map { recommendation in
      guard let amount = recommendation.amount else { return "重置前无工作日" }
      return "建议 \(money(amount)) USD/工作日 · 重置前还剩 \(recommendation.workdays) 个工作日"
    } ?? ""
    chart.isHidden = trend == nil
    chart.update(trend?.days ?? [])
    total.stringValue = trend.map { "近 7 天合计 \(money($0.total)) USD" } ?? "尚无用量数据"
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
      snapshot: store.planLocalSnapshot, loading: store.planLocalLoading, error: store.planLocalError)
  }
}
