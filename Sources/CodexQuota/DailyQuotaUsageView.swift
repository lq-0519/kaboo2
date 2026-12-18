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
  private let chart = DailyQuotaUsageChartView()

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
    chart.update(days: days.map { UsageColumn(date: $0.date, amount: $0.usedPercent) })
  }

  /// 保留一位小数，并把未达到显示精度的正数与真正的零区分开。
  fileprivate static func percent(_ value: Double) -> String {
    if value > 0 && value < 0.1 { return "<0.1%" }
    let rounded = (value * 10).rounded() / 10
    return String(format: rounded.rounded() == rounded ? "%.0f%%" : "%.1f%%", rounded)
  }
}

/// 绘制同一纵轴上的七个日用量柱，每列使用原生提示和辅助功能标签提供完整数值。
final class DailyQuotaUsageChartView: NSView {
  /// 美元图按北京时间切日，使用独立刻度，区分基础和加量包消费。
  private var dollars = false
  /// 公历的星期编号从周日为 1 开始，按编号查表生成两个字的横轴标签。
  private static let weekdayLabels = ["周日", "周一", "周二", "周三", "周四", "周五", "周六"]

  /// 给较大的百分比刻度预留空间，绘图和原生提示热区使用同一列宽。
  private let axisWidth: CGFloat = 44

  /// 每日一项的提示和 VoiceOver 热区，由固定列布局平均分配屏幕宽度。
  private let columns = (0..<7).map { _ in NSView() }

  /// 与每一列对应的用量和日期，由旧到新排列。
  private var days: [UsageColumn] = []

  /// 纵轴上限为最高日用量加 5 个百分点，最多显示到 100%。暂无记录时以 0% 为基准。
  private var axisMaximum: Double = 5

  /// 以本机当前时区换算横轴星期和悬停提示的具体日期。
  private var calendar: Calendar {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = dollars ? TimeZone(identifier: "Asia/Shanghai")! : .autoupdatingCurrent
    return calendar
  }

  /// 创建没有额外绘制开销的原生列视图，供鼠标悬停与 VoiceOver 定位。
  override init(frame frameRect: NSRect) {
    super.init(frame: frameRect)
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
  }

  /// 图表通过程序化布局构建。
  required init?(coder: NSCoder) {
    fatalError("init(coder:) is not supported")
  }

  /// 从 days 取最近七列，根据 dollars 选择美元或百分比刻度，同时更新各列的辅助说明。
  func update(days: [UsageColumn], dollars: Bool = false) {
    guard self.days != days || self.dollars != dollars else { return }
    self.dollars = dollars
    self.days = Array(days.suffix(columns.count))
    let maximum = self.days.compactMap(\.amount).max() ?? 0
    axisMaximum = dollars ? max(0.04, ceil(maximum * 25) / 25) : min(100, maximum + 5)

    for (index, column) in columns.enumerated() {
      let description = self.days.indices.contains(index) ? dayDescription(at: index) : nil
      column.toolTip = description
      column.setAccessibilityElement(description != nil)
      column.setAccessibilityLabel(description)
    }
    needsDisplay = true
  }

  /// 系统切换外观时刷新自绘内容，让网格、柱和文字使用新外观下的语义颜色。
  override func viewDidChangeEffectiveAppearance() {
    super.viewDidChangeEffectiveAppearance()
    needsDisplay = true
  }

  /// 绘制共用百分比刻度、每天的柱和值。刻度和日期保持清晰，今日使用强调色。
  /// 历史柱统一着色，缺失列留空，零用量仅在基线上方显示数值。
  override func draw(_ dirtyRect: NSRect) {
    super.draw(dirtyRect)
    let plot = NSRect(x: axisWidth, y: 17, width: bounds.width - axisWidth, height: bounds.height - 36)
    guard plot.width > 0, plot.height > 0 else { return }

    let axisFont = NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .medium)
    for index in 0...4 {
      let fraction = Double(index) / 4
      let tick = axisMaximum * fraction
      let y = (plot.minY + plot.height * CGFloat(fraction)).rounded() + 0.5
      let line = NSBezierPath()
      line.move(to: NSPoint(x: plot.minX, y: y))
      line.line(to: NSPoint(x: plot.maxX, y: y))
      QuotaPopoverColors.border.withAlphaComponent(index == 0 ? 1 : 0.70).setStroke()
      line.lineWidth = 1
      line.stroke()
      drawText(
        valueText(tick), font: axisFont, color: QuotaPopoverColors.secondaryText,
        alignedAt: NSPoint(x: plot.minX - 5, y: y), rightAligned: true
      )
    }

    let width = plot.width / CGFloat(columns.count)
    let calendar = self.calendar
    for (index, day) in days.enumerated() {
      let isToday = index == days.count - 1
      let x = plot.minX + width * (CGFloat(index) + 0.5)
      let weekday = calendar.component(.weekday, from: day.date)
      let weekdayText = Self.weekdayLabels[weekday - 1]
      let font = NSFont.monospacedDigitSystemFont(ofSize: 11, weight: isToday ? .semibold : .medium)
      let weekdayColor = isToday ? QuotaPopoverColors.accentText : QuotaPopoverColors.secondaryText
      drawText(weekdayText, font: font, color: weekdayColor, alignedAt: NSPoint(x: x, y: 7))

      guard let value = day.amount else {
        if dollars {
          drawText("—", font: font, color: weekdayColor, alignedAt: NSPoint(x: x, y: plot.minY + 9))
        }
        continue
      }
      var barTop = plot.minY
      if value > 0 {
        // 正用量至少画 2 点以便看清；超过纵轴上限时柱高封顶，文字仍显示实际值。
        let height = max(2, plot.height * CGFloat(min(value, axisMaximum) / axisMaximum))
        let barWidth = min(22, width * 0.59)
        let bar = NSRect(x: x - barWidth / 2, y: plot.minY, width: barWidth, height: height)
        let barColor = dollars ? NSColor.systemIndigo.withAlphaComponent(isToday ? 1 : 0.74)
          : (isToday ? QuotaPopoverColors.todayBar : QuotaPopoverColors.historyBar)
        barColor.setFill()
        let corner = min(3, height / 2)
        let path = NSBezierPath(roundedRect: bar, xRadius: corner, yRadius: corner)
        path.fill()
        if dollars && day.booster > 0 {
          NSGraphicsContext.saveGraphicsState()
          path.addClip()
          NSColor.systemPurple.setFill()
          let top = height * CGFloat(min(1, day.booster / value))
          NSBezierPath(rect: NSRect(x: bar.minX, y: bar.maxY - top, width: barWidth, height: top)).fill()
          NSGraphicsContext.restoreGraphicsState()
        }
        barTop = bar.maxY
      }
      let valueColor = isToday ? QuotaPopoverColors.accentText : QuotaPopoverColors.primaryText
      drawText(
        valueText(value), font: font, color: valueColor,
        alignedAt: NSPoint(x: x, y: barTop + 9)
      )
    }
  }

  /// 将 value 转为短刻度，大额用量在悬停时仍可查看完整小数。
  private func valueText(_ value: Double) -> String {
    guard dollars else { return DailyQuotaUsageView.percent(value) }
    if value == 0 { return "0" }
    if value >= 1000 { return String(format: "%.1fk", value / 1000) }
    if value >= 100 { return String(format: "%.1f", value) }
    return AgentPlanBalance.dollars(value)
  }

  /// 生成悬停和 VoiceOver 共用的日期与观测用量说明。
  private func dayDescription(at index: Int) -> String {
    let day = days[index]
    let date = calendar.dateComponents([.month, .day], from: day.date)
    let dateText = "\(date.month ?? 0)月\(date.day ?? 0)日"
    guard let value = day.amount else { return "\(dateText)，暂无数据" }
    if dollars {
      return "\(dateText)，合计 \(AgentPlanBalance.dollars(value)) USD，基础额度 "
        + "\(AgentPlanBalance.dollars(max(0, value - day.booster)))，加量包 \(AgentPlanBalance.dollars(day.booster))"
    }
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
