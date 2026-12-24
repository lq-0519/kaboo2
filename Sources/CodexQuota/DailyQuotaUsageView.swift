import AppKit

/// 展示今日额度消耗和最近七个本地自然日的柱状图，使用弹窗配色适配浅色和深色外观。
final class DailyQuotaUsageView: NSView {
  /// 今日用量入口始终和历史图表同屏，缺少有效样本时显示暂无数据。
  private let todayLabel = NSTextField(labelWithString: "今日暂无数据")

  /// 在图表下方右侧显示含今天在内的最近七个自然日累计用量。
  private let recentTotalLabel = NSTextField(labelWithString: "近 7 天暂无数据")

  /// 说明柱状图和累计用量按一轮七天额度统计。
  private let detailLabel = NSTextField(labelWithString: "按一轮 7 天额度统计")

  /// 共享百分比刻度的原生柱状图，每日一列。
  private let chart = QuotaUsageChartView(style: .dailyPercent)

  /// 保留上次渲染的数据，避免重置卡刷新等无关更新触发图表重绘。
  private var days: [DailyQuotaUsageDay] = []

  /// 构建紧凑的历史区，使用弹窗配色区分标题、今日摘要和统计说明。
  override init(frame frameRect: NSRect) {
    super.init(frame: frameRect)
    translatesAutoresizingMaskIntoConstraints = false

    let title = NSTextField(labelWithString: "个人 Codex · 7 天用量")
    title.font = .systemFont(ofSize: 14, weight: .semibold)
    title.textColor = QuotaPopoverColors.primaryText
    todayLabel.font = .monospacedDigitSystemFont(ofSize: 14, weight: .semibold)
    todayLabel.textColor = QuotaPopoverColors.secondaryText
    todayLabel.alignment = .right
    let captionFont = NSFont.systemFont(ofSize: 11)
    detailLabel.font = captionFont
    detailLabel.textColor = QuotaPopoverColors.secondaryText
    recentTotalLabel.font = captionFont
    recentTotalLabel.textColor = QuotaPopoverColors.secondaryText
    recentTotalLabel.alignment = .right

    let heading = NSStackView(views: [title, NSView(), todayLabel])
    heading.orientation = .horizontal
    heading.alignment = .centerY
    heading.spacing = 8

    let footer = NSStackView(views: [detailLabel, NSView(), recentTotalLabel])
    footer.orientation = .horizontal
    footer.alignment = .firstBaseline
    footer.spacing = 8

    let stack = NSStackView(views: [heading, chart, footer])
    stack.orientation = .vertical
    stack.alignment = .leading
    stack.spacing = 5
    stack.translatesAutoresizingMaskIntoConstraints = false
    addSubview(stack)

    NSLayoutConstraint.activate([
      stack.topAnchor.constraint(equalTo: topAnchor),
      stack.leadingAnchor.constraint(equalTo: leadingAnchor),
      stack.trailingAnchor.constraint(equalTo: trailingAnchor),
      stack.bottomAnchor.constraint(equalTo: bottomAnchor),
      heading.widthAnchor.constraint(equalTo: stack.widthAnchor),
      chart.widthAnchor.constraint(equalTo: stack.widthAnchor),
      chart.heightAnchor.constraint(equalToConstant: 113),
      footer.widthAnchor.constraint(equalTo: stack.widthAnchor),
    ])
  }

  /// 该视图通过程序化布局构建。
  required init?(coder: NSCoder) {
    fatalError("init(coder:) is not supported")
  }

  /// 读取由旧到新排列的自然日记录，末列为今天。只在数据变化时更新标签和图表。
  func update(days: [DailyQuotaUsageDay]) {
    guard self.days != days else { return }
    self.days = days

    if let today = days.last?.usedPercent {
      todayLabel.stringValue = "今日已用约 \(Self.percent(today))"
      todayLabel.textColor = QuotaPopoverColors.accentText
    } else {
      todayLabel.stringValue = "今日暂无数据"
      todayLabel.textColor = QuotaPopoverColors.secondaryText
    }

    let recordedUsage = days.compactMap(\.usedPercent)
    if recordedUsage.isEmpty {
      recentTotalLabel.stringValue = "近 7 天暂无数据"
      detailLabel.stringValue = "按一轮 7 天额度统计，等待积累用量记录"
    } else {
      // 直接累加图表的原始用量，跨周期超过 100% 时仍显示实际合计。
      let total = recordedUsage.reduce(0, +)
      recentTotalLabel.stringValue = "近 7 天累计约 \(Self.percent(total))"
      detailLabel.stringValue = "按一轮 7 天额度统计"
    }
    chart.update(days.map { UsageColumn(date: $0.date, amount: $0.usedPercent) })
  }

  /// 保留一位小数，并把未达到显示精度的正数与真正的零区分开。
  fileprivate static func percent(_ value: Double) -> String {
    if value > 0 && value < 0.1 { return "<0.1%" }
    let rounded = (value * 10).rounded() / 10
    return String(format: rounded.rounded() == rounded ? "%.0f%%" : "%.1f%%", rounded)
  }
}

/// 绘制日或小时用量，按粒度使用原生提示或实时悬停读数，辅助功能始终提供完整数值。
final class QuotaUsageChartView: NSView {
  /// 决定柱数、单位和时区，个人额度与公司用量的格式互不影响。
  enum Style {
    /// 个人额度，按本机自然日显示百分比。
    case dailyPercent
    /// 公司用量，按北京时间自然日显示美元。
    case dailyDollars
    /// 公司用量，按北京时间整点显示美元。
    case hourlyDollars
  }

  /// 初始化时确定图表的粒度和单位，后续刷新只更新数据。
  private let style: Style
  /// 美元图使用独立刻度，并按颜色区分基础额度和加量包。
  private var dollars: Bool { style != .dailyPercent }
  /// 小时图按两位小时标注每列，保留纵轴刻度，单列金额只在悬停时展示。
  private var hourly: Bool { style == .hourlyDollars }
  /// 公历的星期编号从周日为 1 开始，按编号查表生成两个字的横轴标签。
  private static let weekdayLabels = ["周日", "周一", "周二", "周三", "周四", "周五", "周六"]

  /// 给左侧纵轴刻度预留宽度，绘图和列热区都从刻度右侧开始。
  private let axisWidth: CGFloat = 44

  /// 日预算短线的描边宽度，金额标签避让时也使用同一宽度。
  private static let budgetLineWidth: CGFloat = 2

  /// 忽略浮点舍入误差，预算短线的颜色和悬停比较采用同一容差。
  private static let budgetEqualityTolerance = 0.000000001

  /// 用于绘制和悬停定位的共同绘图区，左侧留给纵轴，下方留给时间标签。
  private var plotRect: NSRect {
    NSRect(
      x: bounds.minX + axisWidth, y: bounds.minY + 17,
      width: bounds.width - axisWidth, height: bounds.height - (hourly ? 27 : 36))
  }

  /// 按时段均分图表宽度，提供 VoiceOver 热区以及日图的原生提示。
  private let columns: [NSView]

  /// 与每一列对应的用量和时段，由旧到新排列。
  private var usage: [UsageColumn] = []

  /// 小时悬停读数变化时通知标题栏，传入空值表示恢复默认说明。
  var onHourHoverChange: ((String?) -> Void)?

  /// 记录指针所在的列，跨列时才重绘高亮并更新标题栏。
  private var hoveredIndex: Int? {
    didSet {
      guard hoveredIndex != oldValue else { return }
      publishHourHover()
      needsDisplay = true
    }
  }

  /// 纵轴覆盖最高用量和公司日预算，百分比最多显示到 100%，美元按四等分对齐到分。
  private var axisMaximum: Double = 5

  /// 按个人的本机时区或公司的北京时间换算横轴和悬停日期。
  private var calendar: Calendar {
    if dollars { return AgentPlanTrend.calendar }
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = .autoupdatingCurrent
    return calendar
  }

  /// 按 style 创建日或小时列，并为小时图注册不抢焦点的鼠标跟踪区域。
  /// - Parameter style: 图表使用的时间粒度、用量单位和统计时区。
  init(style: Style) {
    self.style = style
    columns = (0..<(style == .hourlyDollars ? AgentPlanHourlyUsage.hourCount : 7)).map { _ in NSView() }
    super.init(frame: .zero)
    translatesAutoresizingMaskIntoConstraints = false

    let layout = NSStackView(views: columns)
    layout.orientation = .horizontal
    layout.alignment = .centerY
    layout.distribution = .fillEqually
    layout.spacing = 0
    layout.translatesAutoresizingMaskIntoConstraints = false
    addSubview(layout)

    NSLayoutConstraint.activate([
      layout.leadingAnchor.constraint(equalTo: leadingAnchor, constant: axisWidth),
      layout.trailingAnchor.constraint(equalTo: trailingAnchor),
      layout.topAnchor.constraint(equalTo: topAnchor),
      layout.bottomAnchor.constraint(equalTo: bottomAnchor),
    ])
    for column in columns {
      column.translatesAutoresizingMaskIntoConstraints = false
      column.heightAnchor.constraint(equalTo: layout.heightAnchor).isActive = true
      column.setAccessibilityRole(.staticText)
    }
    if hourly {
      addTrackingArea(NSTrackingArea(
        rect: .zero, options: [.mouseEnteredAndExited, .mouseMoved, .activeAlways, .inVisibleRect],
        owner: self, userInfo: nil
      ))
    }
  }

  /// 图表通过程序化布局构建。
  required init?(coder: NSCoder) {
    fatalError("init(coder:) is not supported")
  }

  /// 取当前图表能容纳的最近时段，重新计算纵轴上限并更新各列的悬停和辅助功能说明。
  /// - Parameter values: 按时段从早到晚排列的用量，空金额的时段保留位置。
  func update(_ values: [UsageColumn]) {
    if hourly && (window?.isVisible != true || isHiddenOrHasHiddenAncestor) {
      hoveredIndex = nil
    }
    let visible = Array(values.suffix(columns.count))
    guard usage != visible else { return }
    usage = visible
    let maxBudget = style == .dailyDollars ? usage.compactMap { $0.dailyBudget?.amount }.max() ?? 0 : 0
    let maximum = max(usage.compactMap(\.amount).max() ?? 0, maxBudget * 1.05)
    axisMaximum = dollars ? max(0.04, ceil(maximum * 25) / 25) : min(100, maximum + 5)

    for (index, column) in columns.enumerated() {
      let description = usage.indices.contains(index) ? columnDescription(usage[index]) : nil
      if !hourly { column.toolTip = description }
      column.setAccessibilityElement(description != nil)
      column.setAccessibilityLabel(description)
    }
    if hourly { publishHourHover() }
    needsDisplay = true
  }

  /// 指针进入小时图时，无需等待系统提示即可选中所在列。
  /// - Parameter event: 跟踪区域发出的进入事件，包含窗口内的指针位置。
  override func mouseEntered(with event: NSEvent) {
    trackHour(at: event.locationInWindow)
  }

  /// 指针在小时图内移动时，及时切换高亮和金额。
  /// - Parameter event: 本次移动事件，包含窗口内的指针位置。
  override func mouseMoved(with event: NSEvent) {
    guard hourly else { return super.mouseMoved(with: event) }
    trackHour(at: event.locationInWindow)
  }

  /// 指针离开图表时，移除高亮并恢复不显示金额的状态。
  /// - Parameter event: 跟踪区域发出的离开事件，只用于通知状态变化。
  override func mouseExited(with event: NSEvent) {
    hoveredIndex = nil
  }

  /// 将窗口坐标换算为柱位，零用量和暂无用量的列也可以悬停。
  /// - Parameter point: 窗口坐标系下的鼠标位置。
  private func trackHour(at point: NSPoint) {
    let location = convert(point, from: nil)
    let plot = plotRect
    guard hourly, plot.width > 0, visibleRect.contains(location),
      location.x >= plot.minX, location.x < plot.maxX
    else {
      hoveredIndex = nil
      return
    }
    let index = Int((location.x - plot.minX) / plot.width * CGFloat(columns.count))
    hoveredIndex = usage.indices.contains(index) ? index : nil
  }

  /// 根据当前柱位生成 USD 金额，小时由横轴标注，未返回用量时显示 0 USD。
  private func publishHourHover() {
    guard let hoveredIndex, usage.indices.contains(hoveredIndex) else {
      onHourHoverChange?(nil)
      return
    }
    let amount = usage[hoveredIndex].amount ?? 0
    let displayAmount = amount == 0 ? "0" : AgentPlanBalance.dollars(amount)
    onHourHoverChange?("\(displayAmount) USD")
  }

  /// 系统切换外观时刷新自绘内容，让网格、柱和文字使用新外观下的语义颜色。
  override func viewDidChangeEffectiveAppearance() {
    super.viewDidChangeEffectiveAppearance()
    needsDisplay = true
  }

  /// 绘制按粒度标注的横轴、共用纵轴和用量柱，最新时段使用强调色。
  /// - Parameter dirtyRect: AppKit 本次要求重绘的区域，图表仍使用完整边界计算柱位。
  override func draw(_ dirtyRect: NSRect) {
    super.draw(dirtyRect)
    let plot = plotRect
    guard plot.width > 0, plot.height > 0 else { return }
    let width = plot.width / CGFloat(columns.count)
    if let hoveredIndex {
      let band = NSRect(
        x: plot.minX + width * CGFloat(hoveredIndex), y: 0, width: width, height: plot.maxY + 4)
      QuotaPopoverColors.accentText.withAlphaComponent(0.10).setFill()
      NSBezierPath(roundedRect: band, xRadius: 4, yRadius: 4).fill()
    }

    let axisFont = NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .medium)
    for index in 0...4 {
      let fraction = Double(index) / 4
      let y = (plot.minY + plot.height * CGFloat(fraction)).rounded() + 0.5
      let line = NSBezierPath()
      line.move(to: NSPoint(x: plot.minX, y: y))
      line.line(to: NSPoint(x: plot.maxX, y: y))
      QuotaPopoverColors.border.withAlphaComponent(index == 0 ? 1 : 0.70).setStroke()
      line.lineWidth = 1
      line.stroke()
      drawText(
        valueText(axisMaximum * fraction), font: axisFont, color: QuotaPopoverColors.secondaryText,
        alignedAt: NSPoint(x: plot.minX - 5, y: y), rightAligned: true
      )
    }

    let calendar = self.calendar
    for (index, column) in usage.enumerated() {
      let isLatest = index == usage.count - 1
      let emphasized = isLatest || hoveredIndex == index
      let x = plot.minX + width * (CGFloat(index) + 0.5)
      let font = NSFont.monospacedDigitSystemFont(
        ofSize: hourly ? 10 : 11, weight: emphasized ? .semibold : .medium)
      let labelColor = emphasized ? QuotaPopoverColors.accentText : QuotaPopoverColors.secondaryText
      let label = hourly ? hourLabel(for: column.date)
        : Self.weekdayLabels[calendar.component(.weekday, from: column.date) - 1]
      drawText(label, font: font, color: labelColor, alignedAt: NSPoint(x: x, y: 7))

      let barWidth = min(22, width * 0.59)
      var barTop = plot.minY
      if let value = column.amount, value > 0 {
        // 正用量至少画 2 点以便看清；超过纵轴上限时柱高封顶，文字仍显示实际值。
        let height = max(2, plot.height * CGFloat(min(value, axisMaximum) / axisMaximum))
        let bar = NSRect(x: x - barWidth / 2, y: plot.minY, width: barWidth, height: height)
        let barColor = dollars ? NSColor.systemIndigo.withAlphaComponent(emphasized ? 1 : 0.74)
          : (isLatest ? QuotaPopoverColors.todayBar : QuotaPopoverColors.historyBar)
        barColor.setFill()
        let corner = min(3, height / 2)
        let path = NSBezierPath(roundedRect: bar, xRadius: corner, yRadius: corner)
        path.fill()
        if dollars && column.booster > 0 {
          NSGraphicsContext.saveGraphicsState()
          path.addClip()
          NSColor.systemPurple.setFill()
          let top = height * CGFloat(min(1, column.booster / value))
          NSBezierPath(rect: NSRect(x: bar.minX, y: bar.maxY - top, width: barWidth, height: top)).fill()
          NSGraphicsContext.restoreGraphicsState()
        }
        barTop = bar.maxY
      }
      var budgetY: CGFloat?
      if style == .dailyDollars, let budget = column.dailyBudget {
        budgetY = drawBudget(
          budget, used: column.amount, in: plot, centerX: x, width: min(width * 0.78, barWidth + 10))
      }
      if !hourly, column.amount != nil || style == .dailyDollars {
        let valueColor = column.amount == nil ? labelColor
          : (isLatest ? QuotaPopoverColors.accentText : QuotaPopoverColors.primaryText)
        let amountText = column.amount.map(valueText) ?? "—"
        var labelY = barTop + 9
        if let budgetY {
          let textHeight = (amountText as NSString).size(withAttributes: [.font: font]).height
          let clearance = (textHeight + Self.budgetLineWidth) / 2 + 2
          if abs(labelY - budgetY) < clearance { labelY = budgetY + clearance }
        }
        drawText(
          amountText, font: font, color: valueColor, alignedAt: NSPoint(x: x, y: labelY)
        )
      }
    }
  }

  /// 按美元刻度绘制预算短线，超出为红、未超为绿、用量未知为灰。返回纵坐标供金额标签避让。
  /// - Parameters:
  ///   - budget: 当天的固定预算，零预算与图表基线对齐。
  ///   - used: 包含加量包的总用量，空值表示尚不能判断是否超出。
  ///   - plot: 图表的绘图区，预算和柱高复用相同纵轴。
  ///   - centerX: 当前列的水平中心。
  ///   - width: 短线的总长度，略宽于柱子但不进入相邻列。
  private func drawBudget(
    _ budget: AgentPlanDailyBudget, used: Double?, in plot: NSRect, centerX: CGFloat, width: CGFloat
  ) -> CGFloat {
    let y = (plot.minY + plot.height * CGFloat(budget.amount / axisMaximum)).rounded()
    let halfWidth = width / 2
    let path = NSBezierPath()
    path.move(to: NSPoint(x: centerX - halfWidth, y: y))
    path.line(to: NSPoint(x: centerX + halfWidth, y: y))
    let color = used.map { value in
      value - budget.amount >= Self.budgetEqualityTolerance
        ? QuotaPopoverColors.overBudget : QuotaPopoverColors.withinBudget
    } ?? QuotaPopoverColors.secondaryText.withAlphaComponent(0.48)
    color.setStroke()
    path.lineWidth = Self.budgetLineWidth
    path.stroke()
    return y
  }

  /// 将 value 转为短刻度，大额用量在悬停时仍可查看完整小数。
  private func valueText(_ value: Double) -> String {
    guard dollars else { return DailyQuotaUsageView.percent(value) }
    if value == 0 { return "0" }
    if value >= 1000 { return String(format: "%.1fk", value / 1000) }
    if value >= 100 { return String(format: "%.1f", value) }
    return AgentPlanBalance.dollars(value)
  }

  /// 把北京时间整点格式化为两位小时，用于横轴和悬停读数。
  /// - Parameter date: 对应某个小时柱的起始时间。
  private func hourLabel(for date: Date) -> String {
    String(format: "%02d", calendar.component(.hour, from: date))
  }

  /// 生成悬停和 VoiceOver 共用的日期、用量和日预算说明，小时图同时标注整点。
  /// - Parameter column: 当前被解释的时段，包括起点、总用量、加量包用量和可选预算。
  private func columnDescription(_ column: UsageColumn) -> String {
    let date = calendar.dateComponents([.month, .day], from: column.date)
    let hour = hourly ? " \(hourLabel(for: column.date)) 时（北京时间）" : ""
    let dateText = "\(date.month ?? 0)月\(date.day ?? 0)日\(hour)"
    if dollars {
      let money = AgentPlanBalance.dollars
      let usage = column.amount.map { value in
        "合计 \(money(value)) USD，基础额度 \(money(column.baseAmount ?? max(0, value - column.booster)))"
          + "，加量包 \(money(column.booster))"
      } ?? "暂无数据"
      guard style == .dailyDollars, let budget = column.dailyBudget else { return "\(dateText)，\(usage)" }
      let title = AgentPlanWorkdayBudget.isWorkday(column.date)
        ? (budget.isBackfilled ? "当日预算（估算）" : "当日预算") : "周末未分配预算"
      let comparison = column.amount.map { value in
        let difference = value - budget.amount
        if abs(difference) < Self.budgetEqualityTolerance { return "，与预算持平" }
        return "，\(difference > 0 ? "超出" : "低于")预算 \(money(abs(difference))) USD"
      } ?? ""
      return "\(dateText)，\(usage)，\(title) \(money(budget.amount)) USD\(comparison)"
    }
    guard let value = column.amount else { return "\(dateText)，暂无数据" }
    return "\(dateText)，已用约 \(DailyQuotaUsageView.percent(value))"
  }

  /// 把坐标文字垂直居中，轴标签右对齐，日标签和用量在柱的水平中点居中。
  private func drawText(
    _ text: String, font: NSFont, color: NSColor, alignedAt point: NSPoint, rightAligned: Bool = false
  ) {
    let attributes: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: color]
    let label = text as NSString
    let size = label.size(withAttributes: attributes)
    let origin = NSPoint(
      x: point.x - (rightAligned ? size.width : size.width / 2), y: point.y - size.height / 2
    )
    label.draw(at: origin, withAttributes: attributes)
  }
}
