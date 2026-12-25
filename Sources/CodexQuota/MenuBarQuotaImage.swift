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

  /// 在 22 点高的菜单栏图像内绘制公司额度，将有数据的预算差额放在今日 USD 金额正上方。
  /// - Parameters:
  ///   - upper: 单行或双行模式的首行，可以包含今日已用与剩余，查询异常时带警告。
  ///   - lower: 双行模式下另一单位的文本；单行模式时为空。
  ///   - fontSize: 公司主数字的目标字号，空间不足时适当缩小以免和差额重叠。
  ///   - usageBudget: 今日 USD 所在行、UTF-16 字符范围及差额样式；为空时不绘制差额。
  ///   - highlightsUsage: 是否把超预算的今日 USD 金额标红，不改变差额、余额或百分比的颜色。
  ///   - percent: 公司剩余百分比，用于计算动态颜色；为空时其余文字使用系统文字颜色。
  ///   - personalSevenDay: 同时使用个人额度时显示在左侧的个人 7 天剩余比例，为空时不占宽度。
  static func agentPlan(
    upper: String, lower: String?, fontSize: CGFloat,
    usageBudget: (isUpper: Bool, usageRange: NSRange, label: AgentPlanBudgetLabel)?, highlightsUsage: Bool,
    percent: Double?, personalSevenDay: String?
  ) -> NSImage {
    let tint = percent.flatMap(quotaColor)
    let isTemplate = tint == nil && usageBudget == nil
    let neutral = isTemplate
      ? NSColor.black : (NSColor.controlTextColor.usingColorSpace(.sRGB) ?? .controlTextColor)
    let color = tint ?? neutral
    let topHighlight = highlightsUsage ? usageBudget.flatMap { $0.isUpper ? $0.usageRange : nil } : nil
    let bottomHighlight = highlightsUsage ? usageBudget.flatMap { $0.isUpper ? nil : $0.usageRange } : nil
    let budgetLine = usageBudget.map { budget in
      let tint = budget.label.color
      return textLine(budget.label.text, font: AgentPlanBudgetLabel.font, color: tint.usingColorSpace(.sRGB) ?? tint)
    }
    let budgetBounds = budgetLine.map { glyphBounds(of: $0) } ?? .zero
    let budgetHeight = budgetLine == nil ? 0 : ceil(budgetBounds.height) + 1
    let mainHeight = 22 - budgetHeight

    /// 按字号生成两行带局部颜色的字形，供测量与最终绘制复用。
    /// - Parameter size: 当前尝试的字号，必要时按扣除差额行后的高度缩小。
    func makeLines(size: CGFloat) -> (CTLine, CTLine?) {
      let font = NSFont.monospacedDigitSystemFont(ofSize: size, weight: .medium)
      return (
        textLine(upper, font: font, color: color, redRange: topHighlight),
        lower.map { textLine($0, font: font, color: color, redRange: bottomHighlight) }
      )
    }

    let requested = makeLines(size: fontSize)
    let glyphHeight = glyphBounds(of: requested.0).height
      + (requested.1.map { glyphBounds(of: $0).height } ?? 0)
    let maxGlyphHeight = mainHeight - 2
    let (top, bottom) = glyphHeight > maxGlyphHeight
      ? makeLines(size: fontSize * maxGlyphHeight / glyphHeight) : requested
    let topBounds = glyphBounds(of: top)
    let bottomBounds = bottom.map { glyphBounds(of: $0) } ?? .zero
    let planWidth = ceil(max(topBounds.width, bottomBounds.width))
    let bottomHeight = bottom == nil ? 0
      : min(max(mainHeight / 2, bottomBounds.height + 1), mainHeight - 1 - topBounds.height)
    let budgetOnTop = usageBudget?.isUpper ?? true
    let budgetCenter = usageBudget.map { budget in
      let line = budget.isUpper ? top : (bottom ?? top)
      let bounds = budget.isUpper ? topBounds : bottomBounds
      let start = CTLineGetOffsetForStringIndex(line, budget.usageRange.location, nil)
      let end = CTLineGetOffsetForStringIndex(line, NSMaxRange(budget.usageRange), nil)
      return (planWidth - bounds.width) / 2 - bounds.minX + (start + end) / 2
    }
    let beforePlan = budgetCenter.map { max(0, ceil(budgetBounds.width / 2 - $0)) } ?? 0
    let afterPlan = budgetCenter.map { max(0, ceil($0 + budgetBounds.width / 2 - planWidth)) } ?? 0
    let personal = personalSevenDay.map { value in
      let personalFont = NSFont.monospacedDigitSystemFont(ofSize: 11.5, weight: .medium)
      let title = textLine(value, font: personalFont, color: neutral)
      let caption = textLine("个人 7 天", font: .systemFont(ofSize: 9, weight: .medium), color: neutral)
      let width = ceil(max(glyphBounds(of: title).width, glyphBounds(of: caption).width))
      return (title: title, caption: caption, width: width)
    }
    let planOrigin = (personal.map { $0.width + 4 } ?? 0) + beforePlan
    let imageSize = NSSize(width: planOrigin + planWidth + afterPlan, height: 22)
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
      draw(top, bounds: topBounds, origin: planOrigin, width: planWidth,
        regionMinY: bottomHeight + (budgetOnTop ? 0 : budgetHeight), regionHeight: mainHeight - bottomHeight,
        in: context)
      if let bottom {
        draw(bottom, bounds: bottomBounds, origin: planOrigin, width: planWidth,
          regionMinY: 0, regionHeight: bottomHeight, in: context)
      }
      if let budgetLine, let budgetCenter {
        draw(budgetLine, bounds: budgetBounds, origin: planOrigin + budgetCenter - budgetBounds.width / 2,
          width: budgetBounds.width, regionMinY: budgetOnTop ? mainHeight : bottomHeight,
          regionHeight: budgetHeight, in: context)
      }
      return true
    }
    image.isTemplate = isTemplate
    return image
  }

  /// 创建用于精确测量和绘制的 Core Text 行，需要时只将超预算金额的字符标红。
  /// - Parameters:
  ///   - text: 要绘制的完整文本。
  ///   - font: 整行共用的字形和字号。
  ///   - color: 未被标红的文字颜色。
  ///   - redRange: 今日超预算金额的 UTF-16 范围，空值不改变颜色。
  private static func textLine(_ text: String, font: NSFont, color: NSColor, redRange: NSRange? = nil)
    -> CTLine
  {
    let line = NSMutableAttributedString(string: text, attributes: [.font: font, .foregroundColor: color])
    if let redRange {
      let red = NSColor.systemRed.usingColorSpace(.sRGB) ?? .systemRed
      line.addAttribute(.foregroundColor, value: red, range: redRange)
    }
    return CTLineCreateWithAttributedString(line)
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
