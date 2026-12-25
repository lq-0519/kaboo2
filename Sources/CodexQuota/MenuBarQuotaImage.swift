import AppKit
import CoreText

/// Builds the complete two-row menu-bar presentation as one image so AppKit can apply
/// native status-item highlighting and inactive-state treatment to the whole surface.
enum MenuBarQuotaImage {
  /// Produces centered columns with independently selected percentage or pie primary rows.
  /// Percentages follow the configured font size, while pies keep a thirteen-point canvas and time rows use
  /// the battery monitor's nine-point secondary hierarchy inside a stable 22-point canvas.
  /// Time labels come from the caller's shared presentation so image, cache and tooltip agree.
  /// - Parameter showsFiveHourQuota: Preserves placeholders before the first successful fetch,
  ///   then omits the five-hour column and its spacing when the snapshot lacks that window.
  static func make(
    fiveHourWindow: QuotaWindow?,
    sevenDayWindow: QuotaWindow?,
    showsFiveHourQuota: Bool,
    fiveHourStyle: MenuBarQuotaDisplayStyle,
    sevenDayStyle: MenuBarQuotaDisplayStyle,
    fiveHourTime: String,
    sevenDayTime: String,
    primaryFontSize: Int,
    dynamicColorsEnabled: Bool
  ) -> NSImage {
    let primaryFont = NSFont.monospacedDigitSystemFont(
      ofSize: CGFloat(primaryFontSize),
      weight: .regular
    )
    let secondaryFont = NSFont.monospacedDigitSystemFont(ofSize: 9, weight: .medium)
    let fiveHourColor =
      dynamicColorsEnabled
      ? fiveHourWindow.flatMap { quotaColor(for: $0.remainingPercent) } : nil
    let sevenDayColor =
      dynamicColorsEnabled
      ? sevenDayWindow.flatMap { quotaColor(for: $0.remainingPercent) } : nil
    let isTemplate = fiveHourColor == nil && sevenDayColor == nil
    let neutralColor =
      isTemplate
      ? NSColor.black
      : NSColor.controlTextColor.usingColorSpace(.sRGB) ?? .controlTextColor

    let fiveHourTitle = textLine(
      DisplayFormatter.percent(fiveHourWindow?.remainingPercent),
      font: primaryFont,
      color: fiveHourColor ?? neutralColor
    )
    let fiveHourTitleBounds = glyphBounds(of: fiveHourTitle)
    let sevenDayTitle = textLine(
      DisplayFormatter.percent(sevenDayWindow?.remainingPercent),
      font: primaryFont,
      color: sevenDayColor ?? neutralColor
    )
    let sevenDayTitleBounds = glyphBounds(of: sevenDayTitle)
    let fiveHourTimeLine = textLine(
      fiveHourTime,
      font: secondaryFont,
      color: neutralColor
    )
    let fiveHourTimeBounds = glyphBounds(of: fiveHourTimeLine)
    let sevenDayTimeLine = textLine(
      sevenDayTime,
      font: secondaryFont,
      color: neutralColor
    )
    let sevenDayTimeBounds = glyphBounds(of: sevenDayTimeLine)
    let widestPercentageBounds = glyphBounds(
      of: textLine("100%", font: primaryFont, color: neutralColor)
    )
    // Reserve all normal formats across both modes so minute changes and midnight transitions
    // cannot shift the adjacent status items. Glyph ink, rather than character count, sets the width.
    let fiveHourTimeWidth = maximumTextWidth(
      ["5h59", "23:59", "待刷新", "—"],
      font: secondaryFont
    )
    let sevenDayTimeWidth = maximumTextWidth(
      ["7d23", "23h59", "23:59", "12/31", "待刷新", "—"],
      font: secondaryFont
    )

    let pieCanvasSize: CGFloat = 13
    let groupSpacing: CGFloat = showsFiveHourQuota ? 4 : 0
    let fiveHourPrimaryWidth =
      fiveHourStyle == .percentage
      ? max(widestPercentageBounds.width, fiveHourTitleBounds.width) : pieCanvasSize
    let sevenDayPrimaryWidth =
      sevenDayStyle == .percentage
      ? max(widestPercentageBounds.width, sevenDayTitleBounds.width) : pieCanvasSize
    let fiveHourWidth =
      showsFiveHourQuota
      ? ceil(
        max(
          fiveHourPrimaryWidth,
          max(fiveHourTimeWidth, fiveHourTimeBounds.width)
        )
      ) : 0
    let sevenDayWidth = ceil(
      max(
        sevenDayPrimaryWidth,
        max(sevenDayTimeWidth, sevenDayTimeBounds.width)
      )
    )
    let imageSize = NSSize(
      width: max(1, fiveHourWidth + groupSpacing + sevenDayWidth),
      height: 22
    )
    let sevenDayOrigin = fiveHourWidth + groupSpacing

    let image = NSImage(size: imageSize, flipped: false) { _ in
      guard let context = NSGraphicsContext.current?.cgContext else {
        return false
      }
      context.saveGState()
      defer { context.restoreGState() }
      context.textMatrix = .identity

      if showsFiveHourQuota {
        switch fiveHourStyle {
        case .percentage:
          draw(
            fiveHourTitle,
            bounds: fiveHourTitleBounds,
            origin: 0,
            width: fiveHourWidth,
            regionMinY: 9,
            regionHeight: 13,
            in: context
          )
        case .pie:
          drawPie(
            remainingPercent: fiveHourWindow?.remainingPercent,
            color: fiveHourColor ?? neutralColor,
            rect: CGRect(
              x: (fiveHourWidth - pieCanvasSize) / 2,
              y: 9,
              width: pieCanvasSize,
              height: pieCanvasSize
            ),
            in: context
          )
        }
        draw(
          fiveHourTimeLine,
          bounds: fiveHourTimeBounds,
          origin: 0,
          width: fiveHourWidth,
          regionMinY: 0,
          regionHeight: 9,
          in: context
        )
      }
      switch sevenDayStyle {
      case .percentage:
        draw(
          sevenDayTitle,
          bounds: sevenDayTitleBounds,
          origin: sevenDayOrigin,
          width: sevenDayWidth,
          regionMinY: 9,
          regionHeight: 13,
          in: context
        )
      case .pie:
        drawPie(
          remainingPercent: sevenDayWindow?.remainingPercent,
          color: sevenDayColor ?? neutralColor,
          rect: CGRect(
            x: sevenDayOrigin + (sevenDayWidth - pieCanvasSize) / 2,
            y: 9,
            width: pieCanvasSize,
            height: pieCanvasSize
          ),
          in: context
        )
      }
      draw(
        sevenDayTimeLine,
        bounds: sevenDayTimeBounds,
        origin: sevenDayOrigin,
        width: sevenDayWidth,
        regionMinY: 0,
        regionHeight: 9,
        in: context
      )
      return true
    }
    image.isTemplate = isTemplate
    return image
  }

  /// 一个单位下的公司额度文本；USD 和百分比各占一行，顺序由调用方决定。
  struct AgentPlanRow {
    /// 已按该单位格式化的月度余额。
    let remaining: String
    /// 已按该单位格式化的今日用量；不显示今日用量时为空。
    let used: String?
    /// 这一行是否是 USD；有今日美元用量时启用两组独立排版。
    let isUSD: Bool
    /// 今日 USD 上方的预算差额；无数据或百分比行为空。
    let budget: AgentPlanBudgetLabel?
  }

  /// 左侧今日用量与右侧斜杠和余额分别垂直居中，差额只叠在左侧的 USD 金额上方。
  /// - Parameters:
  ///   - rows: 按设置顺序从上到下排列的一行或两行额度。
  ///   - fontSize: 余额和百分比的目标字号，分组时左侧百分比仍用略小的字号。
  ///   - todayUSDFontSize: 左侧今日已用 USD 的独立目标字号，空间不足时只缩小该行。
  ///   - showsWarning: 查询异常时显示警告符号，分组时放在左侧，不挤占差额所在的列。
  ///   - highlightsUsage: 是否把超预算的今日 USD 标红，不改变差额或余额的颜色。
  ///   - percent: 公司剩余百分比，用于计算动态颜色；为空时其余文字使用系统文字颜色。
  ///   - personalSevenDay: 同时使用个人额度时显示在左侧的个人 7 天剩余比例，为空时不占宽度。
  static func agentPlan(
    rows: [AgentPlanRow], fontSize: CGFloat, todayUSDFontSize: CGFloat, showsWarning: Bool, highlightsUsage: Bool,
    percent: Double?, personalSevenDay: String?
  ) -> NSImage {
    let tint = percent.flatMap(quotaColor)
    let budgetIndex = rows.firstIndex { $0.budget != nil }
    let isTemplate = tint == nil && budgetIndex == nil
    let neutral = isTemplate
      ? NSColor.black : (NSColor.controlTextColor.usingColorSpace(.sRGB) ?? .controlTextColor)
    let color = tint ?? neutral
    let separatesUsage = rows.contains { $0.isUSD && $0.used != nil }
    let budgetLine = budgetIndex.flatMap { rows[$0].budget }.map { budget in
      textLine(budget.text, font: AgentPlanBudgetLabel.font, color: budget.color.usingColorSpace(.sRGB) ?? budget.color)
    }
    let red = NSColor.systemRed.usingColorSpace(.sRGB) ?? .systemRed
    var usageLines: [CTLine] = []
    if separatesUsage {
      let budgetHeight = budgetLine.map { glyphBounds(of: $0).height + planLineSpacing } ?? 0
      let usageLineHeight = (20 - budgetHeight - CGFloat(rows.count - 1) * planLineSpacing) / CGFloat(rows.count)
      usageLines = rows.flatMap { row in
        let size = row.isUSD ? todayUSDFontSize : fontSize * 0.84
        let marked = highlightsUsage && (row.budget?.difference ?? 0) < 0
        return fittedPlanLines(size: size, maximumHeight: usageLineHeight) { font in
          [textLine(row.used ?? "—", font: font, color: marked ? red : color)]
        }
      }
      if let budgetIndex, let budgetLine { usageLines.insert(budgetLine, at: budgetIndex) }
    }
    let separatorSpace = "\u{2004}"
    let balanceLines = fittedPlanLines(size: fontSize) { font in
      rows.enumerated().map { index, row in
        if separatesUsage {
          return textLine("/\(separatorSpace)\(row.remaining)", font: font, color: color)
        }
        let value = row.used.map { "\($0)\(separatorSpace)/\(separatorSpace)\(row.remaining)" } ?? row.remaining
        let warning = index == 0 && showsWarning ? "⚠ " : ""
        return textLine(warning + value, font: font, color: color)
      }
    }
    let warning = separatesUsage && showsWarning
      ? textLine("⚠", font: .systemFont(ofSize: 10, weight: .medium), color: color) : nil
    let warningWidth = warning.map { ceil(glyphBounds(of: $0).width) } ?? 0
    let usageWidth = ceil(usageLines.map { glyphBounds(of: $0).width }.max() ?? 0)
    let balanceWidth = ceil(balanceLines.map { glyphBounds(of: $0).width }.max() ?? 0)
    let personal = personalSevenDay.map { value in
      let personalFont = NSFont.monospacedDigitSystemFont(ofSize: 11.5, weight: .medium)
      let title = textLine(value, font: personalFont, color: neutral)
      let caption = textLine("个人 7 天", font: .systemFont(ofSize: 9, weight: .medium), color: neutral)
      let width = ceil(max(glyphBounds(of: title).width, glyphBounds(of: caption).width))
      return (title: title, caption: caption, width: width)
    }
    let planOrigin = personal.map { $0.width + 4 } ?? 0
    let usageOrigin = planOrigin + (warning == nil ? 0 : warningWidth + 2)
    let slashLeftSpacing: CGFloat
    if separatesUsage, let line = balanceLines.first {
      let spaceStart = CTLineGetOffsetForStringIndex(line, 1, nil)
      let spaceEnd = CTLineGetOffsetForStringIndex(line, 1 + separatorSpace.utf16.count, nil)
      slashLeftSpacing = CGFloat(spaceEnd - spaceStart)
    } else {
      slashLeftSpacing = 0
    }
    let balanceOrigin = usageOrigin + usageWidth + slashLeftSpacing
    let imageSize = NSSize(width: max(1, balanceOrigin + balanceWidth), height: 22)
    let image = NSImage(size: imageSize, flipped: false) { _ in
      guard let context = NSGraphicsContext.current?.cgContext else { return false }
      context.saveGState()
      defer { context.restoreGState() }
      context.textMatrix = .identity
      if let personal {
        draw(personal.title, bounds: glyphBounds(of: personal.title), origin: 0,
          width: personal.width, regionMinY: 11, regionHeight: 11, in: context)
        draw(personal.caption, bounds: glyphBounds(of: personal.caption), origin: 0,
          width: personal.width, regionMinY: 0, regionHeight: 11, in: context)
      }
      if let warning {
        draw(warning, bounds: glyphBounds(of: warning), origin: planOrigin, width: warningWidth,
          regionMinY: 0, regionHeight: 22, in: context)
      }
      drawPlanStack(usageLines, origin: usageOrigin, width: usageWidth, leftAligned: false, in: context)
      drawPlanStack(balanceLines, origin: balanceOrigin, width: balanceWidth, leftAligned: separatesUsage, in: context)
      return true
    }
    image.isTemplate = isTemplate
    return image
  }

  /// 公司菜单栏组内相邻两行的字形间距，用于测量与绘制。
  private static let planLineSpacing: CGFloat = 1

  /// 按可用高度缩放一组同字号的文字，不改变其他文字组。
  /// - Parameters:
  ///   - size: 主数字期望的字号。
  ///   - maximumHeight: 文字组可用高度，默认保留菜单栏上下各 1 点。
  ///   - makeLines: 用指定字号的字体创建一组主数字文本。
  private static func fittedPlanLines(
    size: CGFloat, maximumHeight: CGFloat = 20, makeLines: (NSFont) -> [CTLine]
  ) -> [CTLine] {
    let requested = makeLines(.monospacedDigitSystemFont(ofSize: size, weight: .medium))
    let glyphHeight = requested.reduce(CGFloat.zero) { $0 + glyphBounds(of: $1).height }
    let available = maximumHeight - CGFloat(max(0, requested.count - 1)) * planLineSpacing
    guard glyphHeight > available else { return requested }
    return makeLines(.monospacedDigitSystemFont(ofSize: size * available / glyphHeight, weight: .medium))
  }

  /// 将单组的实际字形作为整体垂直居中，不受另一组的字号或行数影响。
  /// - Parameters:
  ///   - lines: 按从上到下顺序排列的文本。
  ///   - origin: 该组在图像中的水平起点。
  ///   - width: 分配给该组的宽度。
  ///   - leftAligned: 为真时让右组的斜杠对齐，否则逐行水平居中。
  ///   - context: 绘制菜单栏图像的 Core Graphics 上下文。
  private static func drawPlanStack(
    _ lines: [CTLine], origin: CGFloat, width: CGFloat, leftAligned: Bool, in context: CGContext
  ) {
    guard !lines.isEmpty else { return }
    let bounds = lines.map { glyphBounds(of: $0) }
    let height = bounds.reduce(CGFloat.zero) { $0 + $1.height } + CGFloat(lines.count - 1) * planLineSpacing
    var top = (22 + height) / 2
    for (line, rect) in zip(lines, bounds) {
      top -= rect.height
      draw(line, bounds: rect, origin: origin, width: leftAligned ? rect.width : width,
        regionMinY: top, regionHeight: rect.height, in: context)
      top -= planLineSpacing
    }
  }

  /// 创建单色 Core Text 行，用实际字形测量宽高后再绘制。
  /// - Parameters:
  ///   - text: 要绘制的完整文本。
  ///   - font: 整行共用的字形和字号。
  ///   - color: 整行使用的文字颜色。
  private static func textLine(_ text: String, font: NSFont, color: NSColor) -> CTLine {
    CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: [.font: font, .foregroundColor: color]))
  }

  /// Returns actual glyph-path bounds so each column tracks visible ink instead of character count.
  private static func glyphBounds(of line: CTLine) -> CGRect {
    CTLineGetBoundsWithOptions(line, .useGlyphPathBounds)
  }

  /// Measures the widest reference label across display modes to reserve stable column geometry.
  private static func maximumTextWidth(_ samples: [String], font: NSFont) -> CGFloat {
    samples.map { glyphBounds(of: textLine($0, font: font, color: .black)).width }.max() ?? 0
  }

  /// Centers one measured text line inside a fixed column and vertical row without changing its size.
  private static func draw(
    _ line: CTLine,
    bounds: CGRect,
    origin: CGFloat,
    width: CGFloat,
    regionMinY: CGFloat,
    regionHeight: CGFloat,
    in context: CGContext
  ) {
    context.textPosition = CGPoint(
      x: origin + (width - bounds.width) / 2 - bounds.minX,
      y: regionMinY + (regionHeight - bounds.height) / 2 - bounds.minY
    )
    CTLineDraw(line, context)
  }

  /// Draws either quota's remaining fraction clockwise from twelve o'clock inside its primary row.
  private static func drawPie(
    remainingPercent: Double?,
    color: NSColor,
    rect: CGRect,
    in context: CGContext
  ) {
    let circle = rect.insetBy(dx: 0.75, dy: 0.75)
    let center = CGPoint(x: circle.midX, y: circle.midY)
    let radius = min(circle.width, circle.height) / 2
    let fraction = remainingPercent.map {
      CGFloat(min(1, max(0, $0 / 100)))
    }

    context.setFillColor(color.cgColor)
    if let fraction {
      if fraction >= 0.999 {
        context.fillEllipse(in: circle)
      } else if fraction > 0 {
        context.move(to: center)
        context.addArc(
          center: center,
          radius: radius,
          startAngle: .pi / 2,
          endAngle: .pi / 2 - (2 * .pi * fraction),
          clockwise: true
        )
        context.closePath()
        context.fillPath()
      }
    }

    context.setStrokeColor(color.cgColor)
    context.setLineWidth(1.2)
    context.strokeEllipse(in: circle)
  }

  /// Interpolates remaining quota over the shared green, yellow, orange, and red status scale.
  private static func quotaColor(for remainingPercent: Double) -> NSColor? {
    guard remainingPercent.isFinite else {
      return nil
    }
    let severity = (100 - min(100, max(0, remainingPercent))) / 100
    let stops: [(position: Double, color: NSColor)] = [
      (0, .systemGreen),
      (0.5, .systemYellow),
      (0.75, .systemOrange),
      (1, .systemRed),
    ]
    let upper = stops.firstIndex { $0.position >= severity } ?? (stops.count - 1)
    guard upper > 0 else {
      return stops[0].color.usingColorSpace(.sRGB) ?? stops[0].color
    }

    let start = stops[upper - 1]
    let end = stops[upper]
    let fraction = CGFloat((severity - start.position) / (end.position - start.position))
    let first = start.color.usingColorSpace(.sRGB) ?? start.color
    let last = end.color.usingColorSpace(.sRGB) ?? end.color
    return NSColor(
      srgbRed: first.redComponent + (last.redComponent - first.redComponent) * fraction,
      green: first.greenComponent + (last.greenComponent - first.greenComponent) * fraction,
      blue: first.blueComponent + (last.blueComponent - first.blueComponent) * fraction,
      alpha: 1
    )
  }
}
