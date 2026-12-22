import AppKit

/// Agent Plan 的可折叠本机详情，展示模型 Token、估算金额和任务表现。
final class AgentPlanLocalDetailsView: NSStackView {
  /// 告知面板按内容调整高度；参数为真时还需要异步刷新本机记录。
  var onChange: ((Bool) -> Void)?
  /// 在现有 Agent Plan 设置页查看本机模型目录。
  var openCatalog: (() -> Void)?
  /// 默认展开，在当前应用运行期间保留用户选择。
  private(set) var expanded = true

  /// 以相同的位置打开或收起本机详情。
  private let disclosure = PanelActionButton(title: "▾  本机用量与任务", target: nil, action: nil)
  /// 打开已有模型设置，避免在窄弹窗重复铺开目录。
  private let catalog = PanelActionButton(title: "模型目录 ›", target: nil, action: nil)
  /// 切换近 12 小时和近 7 天，以同一个本机快照为数据源。
  private let range = LocalStatsSegments(labels: ["近 12 小时", "近 7 天"], trackingMode: .selectOne, target: nil, action: nil)
  /// 在同一位置切换模型排行和任务概览。
  private let tab = LocalStatsSegments(labels: ["模型用量", "任务表现"], trackingMode: .selectOne, target: nil, action: nil)
  /// 折叠时隐藏选择器和内容，不挤占额度图的高度。
  private let body = NSStackView()
  /// 只替换当前选择的统计内容，固定选择器的位置。
  private let rows = NSStackView()
  /// 保存上次汇总，避免无关的面板更新触发重复布局。
  private var snapshot: AgentPlanLocalSnapshot?
  /// 最近 12 小时的席位金额，用于估算同一小时内各模型的用量金额。
  private var hourlyUsage: [UsageColumn] = []
  /// 最近 7 天的席位金额，用于估算同一自然日内各模型的用量金额。
  private var dailyUsage: [UsageColumn] = []
  /// 只在需要读取本机记录时显示加载提示。
  private var loading = false
  /// 读取失败时保留最近汇总，并在本区提示。
  private var error: String?
  /// 当前展开 Token 明细的模型 ID，不影响筛选条件。
  private var selectedModel: String?

  /// 创建折叠行、范围和内容选择。frame 为父级交给自动布局的初始范围。
  override init(frame: NSRect) {
    super.init(frame: frame)
    orientation = .vertical
    alignment = .leading
    spacing = 6
    for button in [disclosure, catalog] {
      button.target = self
      button.bezelStyle = .accessoryBarAction
      button.controlSize = .small
      button.refusesFirstResponder = true
      button.font = .systemFont(ofSize: 11, weight: .medium)
    }
    disclosure.action = #selector(toggle)
    catalog.action = #selector(showCatalog)
    catalog.contentTintColor = QuotaPopoverColors.accentText
    let header = NSStackView(views: [disclosure, NSView(), catalog])
    let selectors = NSStackView(views: [range, NSView(), tab])
    for selector in [range, tab] {
      selector.controlSize = .small
      selector.selectedSegment = 0
      selector.refusesFirstResponder = true
      selector.target = self
      selector.action = #selector(changeSelection)
    }
    range.setAccessibilityLabel("本机统计时间范围")
    tab.setAccessibilityLabel("本机统计视图")
    for stack in [body, rows] {
      stack.orientation = .vertical
      stack.alignment = .leading
      stack.spacing = 5
    }
    addArrangedSubview(header)
    addArrangedSubview(body)
    body.addArrangedSubview(selectors)
    body.addArrangedSubview(rows)
    NSLayoutConstraint.activate([
      header.widthAnchor.constraint(equalTo: widthAnchor),
      body.widthAnchor.constraint(equalTo: widthAnchor),
      selectors.widthAnchor.constraint(equalTo: body.widthAnchor),
      rows.widthAnchor.constraint(equalTo: body.widthAnchor),
    ])
    body.isHidden = !expanded
  }

  /// 详情通过代码创建，不从归档恢复。
  required init?(coder: NSCoder) { fatalError("不支持归档初始化") }

  /// 仅在汇总、估算数据或加载状态变化时重绘已展开的本机详情。
  /// - Parameters:
  ///   - snapshot: 当前可用的两个时段汇总；首次读取前为空。
  ///   - hourlyUsage: 图表使用的小时席位金额，缺失的时段不参与估算。
  ///   - dailyUsage: 图表使用的自然日席位金额，缺失的时段不参与估算。
  ///   - loading: 后台是否正在扫描本机日志。
  ///   - error: 本机读取错误，可能与已有汇总同时存在。
  func update(
    snapshot: AgentPlanLocalSnapshot?, hourlyUsage: [UsageColumn], dailyUsage: [UsageColumn],
    loading: Bool, error: String?
  ) {
    let statsChanged = self.snapshot != snapshot || self.loading != loading || self.error != error
    let usageChanged = self.hourlyUsage != hourlyUsage || self.dailyUsage != dailyUsage
    guard statsChanged || usageChanged else { return }
    self.snapshot = snapshot
    self.hourlyUsage = hourlyUsage
    self.dailyUsage = dailyUsage
    self.loading = loading
    self.error = error
    if expanded && (statsChanged || tab.selectedSegment == 0) { renderRows() }
  }

  /// 展开时读取本机记录，收起时不启动新查询；两种情况下都让面板重新布局。
  @objc private func toggle() {
    expanded.toggle()
    disclosure.title = expanded ? "▾  本机用量与任务" : "▸  本机用量与任务"
    body.isHidden = !expanded
    if expanded { renderRows() }
    onChange?(expanded)
  }

  /// 切换范围或内容，直接重用快照。
  @objc private func changeSelection() {
    selectedModel = nil
    renderRows()
    onChange?(false)
  }

  /// 打开 Agent Plan 设置页，不写入配置。
  @objc private func showCatalog() { openCatalog?() }

  /// 展开或收起 sender 对应的模型明细。
  /// - Parameter sender: 标识符保存模型 ID 的排行按钮。
  @objc private func showModel(_ sender: NSButton) {
    let model = sender.identifier?.rawValue
    selectedModel = selectedModel == model ? nil : model
    renderRows()
    onChange?(false)
  }

  /// 根据选择绘制本机统计，金额只使用同一时间范围的席位用量。
  private func renderRows() {
    for item in rows.arrangedSubviews {
      rows.removeArrangedSubview(item)
      item.removeFromSuperview()
    }
    if let snapshot {
      let isDaily = range.selectedSegment == 1
      let period = isDaily ? snapshot.daily : snapshot.hourly
      if tab.selectedSegment == 0 {
        renderModels(period.models, estimates: period.estimatedUSD(using: isDaily ? dailyUsage : hourlyUsage))
      } else {
        renderTasks(period.tasks)
      }
      if loading { add(note("正在更新…")) }
      if let error { add(note("\(error) · 显示上次结果")) }
    } else {
      add(note(error ?? (loading ? "正在读取本机记录…" : "暂无本机统计")))
    }
  }

  /// 按总 Token 排序显示模型用量和估算金额，仍可展开查看 Token 明细。
  /// - Parameters:
  ///   - models: 此时段按模型汇总的用量，不含归属不明的事件。
  ///   - estimates: 有匹配席位用量的模型估算金额，缺失时不显示为零。
  private func renderModels(_ models: [String: AgentPlanLocalTokens], estimates: [String: AgentPlanLocalCostEstimate]) {
    guard !models.isEmpty else {
      add(note("这个时段暂无可确认的模型用量"))
      return
    }
    let total = models.values.reduce(0.0) { $0 + Double($1.total) }
    for (model, tokens) in models.sorted(by: {
      $0.value.total == $1.value.total ? $0.key < $1.key : $0.value.total > $1.value.total
    }) {
      let title = "\(selectedModel == model ? "▾" : "▸") \(model)"
      let button = PanelActionButton(title: title, target: self, action: #selector(showModel(_:)))
      button.identifier = NSUserInterfaceItemIdentifier(model)
      button.bezelStyle = .accessoryBarAction
      button.controlSize = .small
      button.refusesFirstResponder = true
      button.toolTip = model
      let share = String(format: "%.1f%%", total > 0 ? Double(tokens.total) / total * 100 : 0)
      let estimate = estimates[model]
      let amount = estimate.map {
        "≈ \(AgentPlanBalance.dollars($0.amount)) USD\($0.partial ? "（部分）" : "")"
      } ?? "暂无 USD 估算"
      let values = NSStackView(views: [
        valueLabel(amount),
        valueLabel("\(formatTokens(tokens.total)) Token · \(share)", secondary: true),
      ])
      values.orientation = .vertical
      values.alignment = .trailing
      values.spacing = 1
      values.toolTip = "按同一时段的席位 USD 和本机 Token 占比分摊，非实际账单。"
        + "席位金额可能含其他设备用量，模型单价、缓存和结算延迟也会影响估算。"
      add(row(button, values))
      if selectedModel == model {
        let rate = tokens.input > 0 && tokens.cacheHit <= tokens.input
          ? String(format: "（%.1f%%）", Double(tokens.cacheHit) / Double(tokens.input) * 100) : ""
        add(note(
          "输入 \(formatTokens(tokens.input)) · 输出 \(formatTokens(tokens.output)) · 推理 \(formatTokens(tokens.reasoning))\n"
            + "缓存命中 \(formatTokens(tokens.cacheHit))\(rate) · 写入 \(formatTokens(tokens.cacheWrite))"))
      }
    }
  }

  /// 显示主轮次的状态和耗时，不把任务表现描述成 API 响应指标。
  /// - Parameter tasks: 已核对归属的主轮次状态和实测耗时。
  private func renderTasks(_ tasks: AgentPlanLocalTasks) {
    let total = tasks.completed + tasks.failed + tasks.interrupted + tasks.running
    if total == 0 {
      add(note("这个时段暂无可确认的任务"))
      return
    }
    add(row(note("任务 \(total)"), "完成 \(tasks.completed) · 失败 \(tasks.failed) · 中止 \(tasks.interrupted)"))
    if tasks.running > 0 { add(row(note("进行中"), String(tasks.running))) }
    add(row(note("整轮耗时中位数"), median(tasks.durations)))
    add(row(note("首 Token 中位数"), median(tasks.firstTokens)))
  }

  /// 将统计行加入固定宽度的内容区，让文字可以换行。
  /// - Parameter view: 一个完成布局的统计行或说明。
  private func add(_ view: NSView) {
    rows.addArrangedSubview(view)
    view.widthAnchor.constraint(equalTo: rows.widthAnchor).isActive = true
  }

  /// 压紧一般说明，长内容按弹窗宽度换行。
  /// - Parameter text: 不含会话正文的标签或提示文字。
  private func note(_ text: String) -> NSTextField {
    let label = NSTextField(wrappingLabelWithString: text)
    label.font = .systemFont(ofSize: 11)
    label.textColor = QuotaPopoverColors.secondaryText
    return label
  }

  /// 将标签和单行数值排在同一行。
  /// - Parameters:
  ///   - title: 左侧标签或可点的模型按钮。
  ///   - value: 已按单位格式化的简短数值。
  private func row(_ title: NSView, _ value: String) -> NSStackView {
    row(title, valueLabel(value))
  }

  /// 创建不被模型名挤压的数值标签，用等宽数字对齐金额和计数。
  /// - Parameters:
  ///   - text: 已格式化的金额、百分比或计数。
  ///   - secondary: 为真时使用次级样式，避免 Token 和 USD 争抢视觉焦点。
  private func valueLabel(_ text: String, secondary: Bool = false) -> NSTextField {
    let label = NSTextField(labelWithString: text)
    label.font = .monospacedDigitSystemFont(ofSize: 11, weight: secondary ? .regular : .medium)
    label.textColor = secondary ? QuotaPopoverColors.secondaryText : QuotaPopoverColors.primaryText
    label.setContentCompressionResistancePriority(.required, for: .horizontal)
    return label
  }

  /// 把主要标签和数值视图放入同一行，优先保留完整的数值。
  /// - Parameters:
  ///   - title: 左侧标签或可点的模型按钮。
  ///   - values: 右侧的单个数值或多行数值组。
  private func row(_ title: NSView, _ values: NSView) -> NSStackView {
    title.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
    let stack = NSStackView(views: [title, NSView(), values])
    stack.alignment = .centerY
    return stack
  }

  /// 压缩较大的 Token 数，避免金额和百分比在窄面板挤占位置。
  /// - Parameter value: Codex 汇总的非负 Token 计数。
  private func formatTokens(_ value: Int64) -> String {
    if value >= 1_000_000_000 { return String(format: "%.1fB", Double(value) / 1_000_000_000) }
    if value >= 1_000_000 { return String(format: "%.1fM", Double(value) / 1_000_000) }
    if value >= 1_000 { return String(format: "%.1fK", Double(value) / 1_000) }
    return String(value)
  }

  /// 将实际观测的中位耗时显示成秒或分钟，无样本时不显示零。
  /// - Parameter values: 已过滤无效及缺失值的毫秒样本。
  private func median(_ values: [Int64]) -> String {
    guard !values.isEmpty else { return "暂无样本" }
    let sorted = values.sorted()
    let middle = sorted.count / 2
    let first = Double(sorted[middle])
    let seconds = (sorted.count.isMultiple(of: 2) ? (first + Double(sorted[middle - 1])) / 2 : first) / 1_000
    return seconds >= 60 ? String(format: "%.1f 分钟", seconds / 60) : String(format: "%.1f 秒", seconds)
  }
}

/// 非激活菜单栏面板中的范围和视图选择器。
private final class LocalStatsSegments: NSSegmentedControl {
  /// 让 event 第一次点击即可切换选择，不抢走用户所在应用的键盘焦点。
  override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}
