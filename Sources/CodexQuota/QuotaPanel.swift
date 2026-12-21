import AppKit

/// 菜单栏的只读额度面板。显示和点击都保留前台应用的键盘焦点，避免触发输入法切换。
final class QuotaPanel: NSPanel {
  /// 即使用户点到面板里的控件，也不接收前台应用的键盘事件。
  override var canBecomeKey: Bool { false }

  /// 面板只展示额度，不参与主窗口切换，设置窗口仍能独立成为主窗口。
  override var canBecomeMain: Bool { false }

  /// 复用原有内容控制器，管理图表、滚动区域、重置卡和可见期间的倒计时。
  private let controller: PopoverViewController

  /// 使用系统弹窗材质生成毛玻璃，蒙版同时限定圆角、箭头和窗口阴影的轮廓。
  private let backdrop = NSVisualEffectView()

  /// 箭头单独占用顶部空间，避免遮住标题栏或缩短原有内容区域。
  private static let arrowHeight: CGFloat = 10

  /// 内容裁剪和毛玻璃蒙版共用的圆角半径，避免底色从四角溢出。
  private static let cornerRadius: CGFloat = 16

  /// 记录上次蒙版的箭头横坐标，内容大小和箭头位置不变时直接复用。
  private var lastArrowX: CGFloat?

  /// 创建不激活应用的无边框窗口。controller 提供原有内容布局，顶端留出菜单栏指示箭头。
  init(controller: PopoverViewController) {
    self.controller = controller
    let body = controller.view
    var bounds = body.bounds
    bounds.size.height += Self.arrowHeight
    super.init(
      contentRect: bounds, styleMask: [.borderless, .nonactivatingPanel],
      backing: .buffered, defer: false
    )
    becomesKeyOnlyIfNeeded = true
    hidesOnDeactivate = false
    isReleasedWhenClosed = false
    isMovable = false
    allowsToolTipsWhenApplicationIsInactive = true
    acceptsMouseMovedEvents = true
    level = .statusBar
    collectionBehavior = [.transient, .moveToActiveSpace, .fullScreenAuxiliary, .ignoresCycle]
    animationBehavior = .none
    isOpaque = false
    backgroundColor = .clear
    hasShadow = true

    backdrop.material = .popover
    backdrop.blendingMode = .behindWindow
    backdrop.state = .active
    contentView = backdrop
    body.autoresizingMask = [.width, .height]
    body.wantsLayer = true
    body.layer?.cornerRadius = Self.cornerRadius
    body.layer?.masksToBounds = true
    backdrop.addSubview(body)
  }

  /// 在 button 所在屏幕定位面板。首次打开时准备快照，后续更新保持滚动位置和倒计时。
  func showOrUpdate(below button: NSStatusBarButton) {
    guard let window = button.window, let screen = window.screen ?? NSScreen.main else { return }
    let anchor = window.convertToScreen(button.convert(button.bounds, to: nil))
    let visible = screen.visibleFrame
    let top = min(anchor.minY, visible.maxY)
    let bottomMargin: CGFloat = 14
    let maximumHeight = max(1, floor(top - visible.minY - Self.arrowHeight - bottomMargin))
    let opening = !isVisible
    if opening {
      controller.prepareForPresentation(maximumHeight: maximumHeight)
    } else {
      controller.render(maximumHeight: maximumHeight)
    }

    var size = controller.preferredContentSize
    size.height += Self.arrowHeight
    let x = max(visible.minX, min(round(anchor.midX - size.width / 2), visible.maxX - size.width))
    let target = NSRect(origin: NSPoint(x: x, y: top - size.height), size: size)
    let arrowInset = Self.cornerRadius + 14
    let arrowX = min(max(anchor.midX - x, arrowInset), size.width - arrowInset)
    if frame != target {
      setFrame(target, display: false)
    }
    if backdrop.maskImage?.size != size || lastArrowX != arrowX {
      backdrop.maskImage = Self.makeMask(size: size, arrowX: arrowX)
      lastArrowX = arrowX
      invalidateShadow()
    }
    guard opening else { return }
    orderFrontRegardless()
    if isVisible { controller.panelDidShow() }
  }

  /// 隐藏可复用窗口，并在收起时立即停止仅供面板展示的定时器和动画。
  func dismiss() {
    controller.panelWillHide()
    orderOut(nil)
  }

  /// 按包含箭头的窗口尺寸 size 绘制透明蒙版。arrowX 是按钮中心在窗口内的横坐标。
  private static func makeMask(size: NSSize, arrowX: CGFloat) -> NSImage {
    NSImage(size: size, flipped: false) { bounds in
      var body = bounds
      body.size.height -= arrowHeight
      NSColor.black.setFill()
      NSBezierPath(roundedRect: body, xRadius: cornerRadius, yRadius: cornerRadius).fill()
      let arrow = NSBezierPath()
      let y = body.maxY
      arrow.move(to: NSPoint(x: arrowX - 14, y: y - 1))
      arrow.curve(
        to: NSPoint(x: arrowX, y: bounds.maxY),
        controlPoint1: NSPoint(x: arrowX - 8, y: y),
        controlPoint2: NSPoint(x: arrowX - 4, y: bounds.maxY)
      )
      arrow.curve(
        to: NSPoint(x: arrowX + 14, y: y - 1),
        controlPoint1: NSPoint(x: arrowX + 4, y: bounds.maxY),
        controlPoint2: NSPoint(x: arrowX + 8, y: y)
      )
      arrow.close()
      arrow.fill()
      return true
    }
  }
}
