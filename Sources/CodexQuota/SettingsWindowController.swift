import AppKit

/// Retains the native settings window after it is closed so controls preserve focus and state.
final class SettingsWindowController: NSWindowController {
  /// Creates a compact utility window backed by the shared application store.
  init(store: CodexQuotaStore) {
    let viewController = SettingsViewController(store: store)
    let window = NSWindow(contentViewController: viewController)
    window.title = "Codex Quota 设置"
    window.styleMask = [.titled, .closable, .miniaturizable]
    window.toolbarStyle = .preference
    let toolbar = NSToolbar(identifier: "CodexQuotaSettings")
    toolbar.displayMode = .iconAndLabel
    toolbar.delegate = viewController
    window.toolbar = toolbar
    toolbar.selectedItemIdentifier = toolbar.items.first?.itemIdentifier
    window.isReleasedWhenClosed = false
    window.collectionBehavior = [.moveToActiveSpace]
    super.init(window: window)
    viewController.resizeToFitContents()
  }

  /// Prevents construction from archived interface files because the window is programmatic.
  required init?(coder: NSCoder) {
    fatalError("init(coder:) is not supported")
  }

  /// 显示设置并交接键盘焦点。agentPlan 为真时直接展示公司模型目录所在的设置页。
  func present(agentPlan: Bool = false) {
    showWindow(nil)
    if agentPlan { (window?.contentViewController as? SettingsViewController)?.selectAgentPlanPage() }
    window?.center()
    window?.makeKeyAndOrderFront(nil)
    NSApp.activate(ignoringOtherApps: true)
  }
}

/// 管理设置窗口的原生标签页，沿用同一份设置数据和控件事件。
final class SettingsViewController: NSViewController, NSTextFieldDelegate, NSToolbarDelegate,
  NSTabViewDelegate, NSTableViewDataSource, NSTableViewDelegate {
  /// 外部模型表格内部使用的本地拖拽类型，避免接收文件或普通文本。
  private static let catalogRowPasteboardType = NSPasteboard.PasteboardType(
    "com.local.CodexQuota.external-model-row")

  /// Shared store that persists and applies application-level preferences.
  private let store: CodexQuotaStore

  /// Reads and edits Codex's saved transport independently of quota or card refresh operations.
  private let transportSettings = CodexTransportSettings()

  /// 选择菜单栏只显示公司余额，或在每行的余额左侧同时显示今日已用。
  private let planDisplayMode = NSPopUpButton()
  /// 控制超预算时是否将菜单栏中的今日 USD 金额标红，不影响预算差额。
  private let planOverspendSwitch = NSSwitch()
  /// 选择公司菜单栏只显示 USD、只显示百分比，或同时显示两者。
  private let planUnit = NSPopUpButton()
  /// 切换菜单栏中公司额度的美元行和百分比行的上下顺序。
  private let planOrder = NSPopUpButton()
  /// 选择公司余额和百分比的菜单栏字号，可恢复按行数使用默认值。
  private let planFontSize = NSPopUpButton()
  /// 单独选择菜单栏左侧今日已用 USD 的字号，不改变预算差额。
  private let planTodayUSDFontSize = NSPopUpButton()
  /// 独立刷新周期，单位为秒。
  private let planSeconds = NSTextField()
  /// 弹窗小时用量图和本机统计共用的最近小时范围。
  private let planHourlyRange = NSPopUpButton()
  /// 弹窗日用量图和本机日统计共用的最近天数范围。
  private let planDailyRange = NSPopUpButton()
  /// 选择要编辑的 Agent Plan 模型，不切换 Codex 当前会话的模型。
  private let planModels = NSPopUpButton(frame: .zero, pullsDown: false)
  /// 记录已渲染的模型列表，以便自动刷新时保留当前选择。
  private var renderedPlanModels: [AgentPlanModelWindow] = []
  /// 展示所选公司模型的原始窗口，只有手动应用后才改变偏好。
  private let planWindow = NSTextField()
  /// 应用所选模型输入框里的窗口。
  private let applyPlanWindowButton = NSButton(title: "应用", target: nil, action: nil)
  /// 将所选模型改为个人 Codex 的同模型默认窗口。
  private let resetPersonalWindowButton = NSButton(title: "重置为个人默认", target: nil, action: nil)
  /// 移除所选模型单独保存的窗口，使其恢复到 Agent Plan 默认。
  private let resetCompanyWindowButton = NSButton(title: "重置为 Agent Plan 默认", target: nil, action: nil)
  /// 显示个人 Codex 同模型的默认窗口，以及超过公司上限等限制。
  private let personalWindowDefault = NSTextField(labelWithString: "")
  /// 显示所选模型移除逐模型覆盖后生效的 Agent Plan 默认窗口。
  private let companyWindowDefault = NSTextField(labelWithString: "")
  /// 说明保存的影响范围，或者在没有可编辑模型时显示原因。
  private let planWindowHint = NSTextField(wrappingLabelWithString: "")
  /// 区分自动回显和用户输入，避免刷新覆盖未提交的数字或误存个人窗口。
  private var planWindowEdited = false
  /// 反馈当前提供方、上下文窗口和配置读取状态。
  private let planStatus = NSTextField(wrappingLabelWithString: "")
  /// 本机默认模型和当前选中模型的只读规格，不把本机别名当服务端实际路由。
  private let planCatalogInfo = NSTextField(wrappingLabelWithString: "")
  /// 输入错误仅在设置内展示，不影响已有的上下文选择。
  private let windowError = NSTextField(wrappingLabelWithString: "")

  /// 展示全部外部模型的原生表格，每行包含勾选框、显示名称和模型 ID。
  private let catalogTable = NSTableView()
  /// 承载外部模型表格的滚动区域，固定高度避免长列表撑高设置窗口。
  private let catalogScroll = NSScrollView()
  /// 把用户调整后的模型顺序和勾选状态提交给协调器保存。
  private let saveCatalogButton = NSButton(title: "保存", target: nil, action: nil)
  /// 丢弃未保存草稿并从磁盘重新读取 Codex 模型目录。
  private let reloadCatalogButton = NSButton(title: "重新读取", target: nil, action: nil)
  /// 说明外部模型勾选、排序和保存后自动重启的作用范围。
  private let catalogHintLabel = NSTextField(wrappingLabelWithString:
    "仅管理 Agent Plan 使用的 Codex 外部模型。勾选的模型才会显示，拖动可调整顺序；保存后会等待所有会话结束并自动重启 Codex。"
  )
  /// 展示外部模型读取、保存、目录冲突和等待重启状态。
  private let catalogStatusLabel = NSTextField(wrappingLabelWithString: "正在读取外部模型…")
  /// 当前表格里的外部模型草稿，数组顺序就是保存后的展示顺序。
  private var catalogDraft: [AgentPlanCatalogModel] = []
  /// 最近一次从 Codex 配置读取到的外部模型状态，用于识别未保存修改。
  private var catalogPersisted: [AgentPlanCatalogModel] = []
  /// 标记是否完成首次配置同步，避免读取期间覆盖用户正在编辑的草稿。
  private var catalogInitialized = false
  /// 标记目录在别处发生变化且当前存在未保存草稿，需要重新读取后才能保存。
  private var catalogConflict = false
  /// 标记表格当前是否允许勾选和拖动，保存中或目录冲突时会关闭。
  private var catalogEditable = false

  /// Explicit HTTP or WebSocket-first choice, disabled until the saved configuration is known.
  private let transportPopup = NSPopUpButton(frame: .zero, pullsDown: false)

  /// Reloads external edits without writing settings or restarting a running Codex conversation.
  private let transportReloadButton = NSButton(title: "重新读取", target: nil, action: nil)

  /// Explains when the saved preference will apply and the retained WebSocket fallback behavior.
  private let transportHintLabel = NSTextField(wrappingLabelWithString:
    "WebSocket 失败时可自动回退 HTTP。修改后请手动重启 ChatGPT / Codex，并新建会话。"
  )

  /// Saved-state feedback must not imply that an already-running connection has changed.
  private let transportStatusLabel = NSTextField(wrappingLabelWithString: "正在读取连接设置…")

  /// Latest successful read restores the selector if saving fails or another config takes priority.
  private var transportSnapshot: CodexTransportSnapshot?

  /// Serializes user-triggered reads and writes without blocking the AppKit main thread.
  private var isUpdatingTransport = false

  /// Native login-item wrapper used only by the launch-at-login row.
  private let launchAtLogin = LaunchAtLoginManager()

  /// Switch reflecting the current macOS login-item registration state.
  private let launchSwitch = NSSwitch()

  /// Secondary status shown only for approval, errors, or unavailable service state.
  private let launchStatusLabel = NSTextField(labelWithString: "")

  /// Command that opens Login Items when system approval is required.
  private let openSystemSettingsButton = NSButton(
    title: "打开系统设置",
    target: nil,
    action: nil
  )

  /// Switch that requests notification permission only after an explicit user action.
  private let notificationSwitch = NSSwitch()

  /// Explains pending, missing or denied system authorization independently of the saved opt-in.
  private let notificationStatusLabel = NSTextField(labelWithString: "")

  /// Entire login feedback row, collapsed when neither status text nor a settings action is needed.
  /// Hiding the grid row removes its empty height and spacing between the two general switches.
  private var launchFeedbackRow: NSGridRow?

  /// Entire reset-notification feedback row, shown only while checking or requiring system permission.
  private var notificationFeedbackRow: NSGridRow?

  /// Entire expiry-notification feedback row, collapsed after system authorization is confirmed.
  private var creditNotificationFeedbackRow: NSGridRow?

  /// Overall default-on expiry preference, retained independently of system notification permission.
  private let creditExpirySwitch = NSSwitch()

  /// Independent first reminder switch, initially enabled with a twelve-hour lead time.
  private let firstCreditReminderSwitch = NSSwitch()

  /// Independent second reminder switch, initially enabled with a one-hour lead time.
  private let secondCreditReminderSwitch = NSSwitch()

  /// Integer-only hour field for the first reminder, saved on Return or when focus leaves it.
  private let firstCreditReminderField = NSTextField()

  /// Integer-only hour field for the second reminder, independent of the first reminder's value.
  private let secondCreditReminderField = NSTextField()

  /// First reminder's bounded hour stepper, incrementing exactly one hour per click.
  private let firstCreditReminderStepper = NSStepper()

  /// Second reminder's bounded hour stepper, incrementing exactly one hour per click.
  private let secondCreditReminderStepper = NSStepper()

  /// Permission feedback for expiry alerts without changing the default-on feature preference.
  private let creditNotificationStatusLabel = NSTextField(labelWithString: "")

  /// System settings entry shown when macOS has blocked expiry notifications.
  private let openCreditNotificationSettingsButton = NSButton(
    title: "打开系统设置", target: nil, action: nil
  )

  /// Independent default-off expiry-lead switch, placed after its minute setting.
  /// This switch does not change any card's always-enabled saved time.
  private let creditAutoUseSwitch = NSSwitch()

  /// Positive integer-minute lead, saved on Return or when editing ends.
  private let creditAutoUseField = NSTextField()

  /// Minute lead stepper with an exact one-minute increment.
  private let creditAutoUseStepper = NSStepper()

  /// Explains refresh cadence and the relationship between the chosen lead and check interval.
  private let creditAutoUseHintLabel = NSTextField(wrappingLabelWithString: "")

  /// Shows selection, success, deferred reconciliation, account change or storage failure.
  private let creditAutoUseStatusLabel = NSTextField(wrappingLabelWithString: "")

  /// Opens dedicated full RPC/decision logs for the user's own subsequent testing.
  private let creditAutoUseLogButton = NSButton(title: "查看自动使用日志", target: nil, action: nil)

  /// Sorted native card rows with one always-enabled absolute time control per card.
  private let creditCardsStack = NSStackView()

  /// Retains controls by account/card identity so asynchronous feedback does not replace active edits.
  private var creditCardViews: [String: ResetCreditTimeRowView] = [:]

  /// Ordered visible identities let metadata-only refreshes avoid rebuilding the native stack.
  private var displayedCreditCardKeys: [String] = []

  /// Empty-state row is present only when there are no current cards or unresolved submissions.
  private let creditCardsEmptyLabel = NSTextField(wrappingLabelWithString: "正在读取重置卡…")

  /// Explains default times and immediate saving without adding another toggle or timer.
  private let creditCardsHintLabel = NSTextField(wrappingLabelWithString:
    "每张卡默认在到期前 30 分钟自动使用。修改时间后自动保存，用完后从列表移除。"
  )

  /// 工具栏与标签页共用同一组标题和图标。每页持有原来的控件和独立的滚动位置。
  private let tabs = NSTabView()

  /// Explicit automatic-greeting opt-in, independent of system notification permission.
  private let greetingSwitch = NSSwitch()

  /// Explains that greetings consume subscription usage without opening or retaining desktop chats.
  private let greetingHintLabel = NSTextField(
    wrappingLabelWithString: "独立后台执行，产生少量额度用量；无需打开聊天。")

  /// Delivery feedback showing accepted, deferred, failed or uncertain submissions.
  private let greetingStatusLabel = NSTextField(wrappingLabelWithString: "")

  /// Explicit user action that sends one greeting without enabling the automatic switch.
  private let testGreetingButton = NSButton(title: "测试发送你好", target: nil, action: nil)

  /// Opens the complete local execution log for inspecting failures and ambiguous requests.
  private let greetingLogButton = NSButton(title: "查看执行日志", target: nil, action: nil)

  /// Acknowledges an inspected uncertain result without automatically submitting it again.
  private let reviewGreetingButton = NSButton(title: "跳过本次，继续后续重置", target: nil, action: nil)

  /// Collapses the complete acknowledgement row when unused, including its otherwise stretchable spacer.
  private lazy var reviewGreetingRow = trailingControls([reviewGreetingButton])

  /// Command that opens the app-specific macOS notification settings pane.
  private let openNotificationSettingsButton = NSButton(
    title: "打开系统设置",
    target: nil,
    action: nil
  )

  /// Three-option selector for the menu-bar percentage font size.
  private let fontSizePopup = NSPopUpButton()

  /// Independently selects percentage or pie for the five-hour quota's primary menu-bar row.
  private let fiveHourStylePopup = NSPopUpButton()

  /// Independently selects percentage or pie for the seven-day quota's primary menu-bar row.
  private let sevenDayStylePopup = NSPopUpButton()

  /// Switch controlling quota-driven colors for menu-bar text and the pie chart.
  private let menuBarColorSwitch = NSSwitch()

  /// 控制弹窗是否展示个人额度、用量趋势和重置卡，不改变菜单栏。
  private let personalQuotaPopoverSwitch = NSSwitch()

  /// 控制弹窗是否展示公司 Agent Plan，独立于个人额度开关。
  private let agentPlanPopoverSwitch = NSSwitch()

  /// Selects countdown or the next reset time for both menu-bar quota columns, saving immediately.
  private let menuBarTimePopup = NSPopUpButton()

  /// Numeric field for lightweight HTTPS quota refresh seconds.
  private let quotaIntervalField = NSTextField()

  /// Stepper paired with the quota refresh field.
  private let quotaIntervalStepper = NSStepper()

  /// Numeric field for low-frequency App Server refresh minutes.
  private let creditsIntervalField = NSTextField()

  /// Stepper paired with the reset-credit refresh field.
  private let creditsIntervalStepper = NSStepper()

  /// Transient error line used when a system setting cannot be applied.
  private let errorLabel = NSTextField(wrappingLabelWithString: "")

  /// Creates a settings controller bound to the long-lived application store.
  init(store: CodexQuotaStore) {
    self.store = store
    super.init(nibName: nil, bundle: nil)
  }

  /// Prevents construction from archived interface files because the UI is programmatic.
  required init?(coder: NSCoder) {
    fatalError("init(coder:) is not supported")
  }

  /// 一次性创建各页控件并绑定原有操作，切换页面时不重复加载设置或重建编辑器。
  override func loadView() {
    view = NSView(frame: NSRect(x: 0, y: 0, width: 552, height: 440))

    launchSwitch.target = self
    launchSwitch.action = #selector(launchSwitchChanged)

    for mode in CodexTransportMode.allCases {
      transportPopup.addItem(withTitle: mode.displayName)
      transportPopup.lastItem?.representedObject = mode.rawValue
    }
    transportPopup.target = self
    transportPopup.action = #selector(transportChanged)
    transportPopup.isEnabled = false
    transportPopup.setAccessibilityLabel("Codex 连接方式")
    transportReloadButton.target = self
    transportReloadButton.action = #selector(reloadTransport)
    transportReloadButton.bezelStyle = .rounded
    transportReloadButton.controlSize = .small
    for label in [transportHintLabel, transportStatusLabel] {
      label.font = .systemFont(ofSize: 11)
      label.textColor = .secondaryLabelColor
    }

    launchStatusLabel.font = .systemFont(ofSize: 11)
    launchStatusLabel.textColor = .secondaryLabelColor
    launchStatusLabel.lineBreakMode = .byTruncatingTail

    openSystemSettingsButton.target = self
    openSystemSettingsButton.action = #selector(openSystemSettingsClicked)
    openSystemSettingsButton.bezelStyle = .rounded
    openSystemSettingsButton.controlSize = .small
    openSystemSettingsButton.isHidden = true

    notificationSwitch.target = self
    notificationSwitch.action = #selector(notificationSwitchChanged)

    creditExpirySwitch.target = self
    creditExpirySwitch.action = #selector(creditExpirySwitchChanged)
    for (toggle, field, stepper, label) in [
      (firstCreditReminderSwitch, firstCreditReminderField, firstCreditReminderStepper, "第一次提醒"),
      (secondCreditReminderSwitch, secondCreditReminderField, secondCreditReminderStepper, "第二次提醒"),
    ] {
      toggle.target = self
      toggle.action = #selector(creditReminderSwitchChanged(_:))
      toggle.setAccessibilityLabel(label)
      configureNumberField(
        field,
        minimum: 1,
        maximum: ResetCreditNotificationCoordinator.maximumReminderHours,
        action: #selector(creditReminderHoursCommitted(_:))
      )
      field.setAccessibilityLabel("\(label)提前小时数")
      configureStepper(
        stepper,
        minimum: 1,
        maximum: Double(ResetCreditNotificationCoordinator.maximumReminderHours),
        increment: 1,
        action: #selector(creditReminderStepperChanged(_:))
      )
      stepper.setAccessibilityLabel("\(label)提前小时数")
    }
    creditNotificationStatusLabel.font = .systemFont(ofSize: 11)
    creditNotificationStatusLabel.textColor = .secondaryLabelColor
    openCreditNotificationSettingsButton.target = self
    openCreditNotificationSettingsButton.action = #selector(openNotificationSettingsClicked)
    openCreditNotificationSettingsButton.bezelStyle = .rounded
    openCreditNotificationSettingsButton.controlSize = .small
    openCreditNotificationSettingsButton.isHidden = true

    creditAutoUseSwitch.target = self
    creditAutoUseSwitch.action = #selector(creditAutoUseSwitchChanged)
    creditAutoUseSwitch.setAccessibilityLabel("到期前自动使用")
    configureNumberField(
      creditAutoUseField, minimum: 1, maximum: ResetCreditAutoUseCoordinator.maximumLeadMinutes,
      action: #selector(creditAutoUseMinutesCommitted)
    )
    configureStepper(
      creditAutoUseStepper, minimum: 1,
      maximum: Double(ResetCreditAutoUseCoordinator.maximumLeadMinutes), increment: 1,
      action: #selector(creditAutoUseStepperChanged)
    )
    creditAutoUseField.setAccessibilityLabel("到期前自动使用分钟数")
    creditAutoUseStepper.setAccessibilityLabel("到期前自动使用分钟数")
    for label in [creditAutoUseHintLabel, creditAutoUseStatusLabel] {
      label.font = .systemFont(ofSize: 11)
      label.textColor = .secondaryLabelColor
    }
    creditAutoUseStatusLabel.maximumNumberOfLines = 5
    creditAutoUseLogButton.target = self
    creditAutoUseLogButton.action = #selector(creditAutoUseLogClicked)
    creditAutoUseLogButton.bezelStyle = .rounded
    creditAutoUseLogButton.controlSize = .small

    creditCardsStack.orientation = .vertical
    creditCardsStack.alignment = .leading
    creditCardsStack.spacing = 8
    creditCardsStack.setContentHuggingPriority(.required, for: .vertical)
    for label in [creditCardsHintLabel, creditCardsEmptyLabel] {
      label.font = .systemFont(ofSize: 11)
      label.textColor = .secondaryLabelColor
    }

    greetingSwitch.target = self
    greetingSwitch.action = #selector(greetingSwitchChanged)
    greetingHintLabel.font = .systemFont(ofSize: 11)
    greetingHintLabel.textColor = .secondaryLabelColor
    greetingStatusLabel.font = .systemFont(ofSize: 11)
    greetingStatusLabel.textColor = .secondaryLabelColor
    greetingStatusLabel.maximumNumberOfLines = 6
    for button in [testGreetingButton, greetingLogButton, reviewGreetingButton] {
      button.target = self
      button.bezelStyle = .rounded
      button.controlSize = .small
    }
    testGreetingButton.action = #selector(testGreetingClicked)
    greetingLogButton.action = #selector(greetingLogClicked)
    reviewGreetingButton.action = #selector(reviewGreetingClicked)

    notificationStatusLabel.font = .systemFont(ofSize: 11)
    notificationStatusLabel.textColor = .secondaryLabelColor
    notificationStatusLabel.lineBreakMode = .byTruncatingTail

    openNotificationSettingsButton.target = self
    openNotificationSettingsButton.action = #selector(openNotificationSettingsClicked)
    openNotificationSettingsButton.bezelStyle = .rounded
    openNotificationSettingsButton.controlSize = .small
    openNotificationSettingsButton.isHidden = true

    for option in [
      ("小（13）", 13),
      ("标准（14）", 14),
      ("大（15）", 15),
    ] {
      fontSizePopup.addItem(withTitle: option.0)
      fontSizePopup.lastItem?.representedObject = option.1
    }
    fontSizePopup.target = self
    fontSizePopup.action = #selector(fontSizeChanged)

    configureQuotaStylePopup(fiveHourStylePopup, label: "5 小时额度样式")
    configureQuotaStylePopup(sevenDayStylePopup, label: "7 天额度样式")

    menuBarColorSwitch.target = self
    menuBarColorSwitch.action = #selector(menuBarColorSwitchChanged)

    personalQuotaPopoverSwitch.target = self
    personalQuotaPopoverSwitch.action = #selector(personalQuotaPopoverSwitchChanged)
    personalQuotaPopoverSwitch.setAccessibilityLabel("在弹窗展示个人额度")
    agentPlanPopoverSwitch.target = self
    agentPlanPopoverSwitch.action = #selector(agentPlanPopoverSwitchChanged)
    agentPlanPopoverSwitch.setAccessibilityLabel("在弹窗展示公司 Agent Plan")

    for mode in MenuBarTimeDisplayMode.allCases {
      menuBarTimePopup.addItem(withTitle: mode.displayName)
      menuBarTimePopup.lastItem?.representedObject = mode.rawValue
    }
    menuBarTimePopup.target = self
    menuBarTimePopup.action = #selector(menuBarTimeModeChanged)
    menuBarTimePopup.setAccessibilityLabel("菜单栏时间")

    configureNumberField(
      quotaIntervalField,
      minimum: 10,
      maximum: 86_400,
      action: #selector(quotaIntervalCommitted)
    )
    configureStepper(
      quotaIntervalStepper,
      minimum: 10,
      maximum: 86_400,
      increment: 10,
      action: #selector(quotaStepperChanged)
    )
    configureNumberField(
      creditsIntervalField,
      minimum: 1,
      maximum: 60,
      action: #selector(creditsIntervalCommitted)
    )
    configureStepper(
      creditsIntervalStepper,
      minimum: 1,
      maximum: 60,
      increment: 1,
      action: #selector(creditsStepperChanged)
    )

    errorLabel.font = .systemFont(ofSize: 11)
    errorLabel.textColor = .systemRed
    errorLabel.maximumNumberOfLines = 2
    errorLabel.isHidden = true

    let generalGrid = settingsGrid(
      rows: [
        [settingLabel("开机时启动"), trailingControls([launchSwitch])],
        [
          launchStatusLabel,
          trailingControls([openSystemSettingsButton]),
        ],
        [
          settingLabel("额度重置通知"),
          trailingControls([notificationSwitch]),
        ],
        [
          notificationStatusLabel,
          trailingControls([openNotificationSettingsButton]),
        ],
      ]
    )
    launchFeedbackRow = generalGrid.row(at: 1)
    notificationFeedbackRow = generalGrid.row(at: 3)
    let greetingGrid = settingsGrid(rows: [
      [settingLabel("重置后发送“你好”"), trailingControls([greetingSwitch])]
    ])
    let creditReminderGrid = settingsGrid(rows: [
      [settingLabel("到期通知"), trailingControls([creditExpirySwitch])],
      [
        settingLabel("第一次提醒"),
        creditReminderControls(
          toggle: firstCreditReminderSwitch,
          field: firstCreditReminderField,
          stepper: firstCreditReminderStepper
        ),
      ],
      [
        settingLabel("第二次提醒"),
        creditReminderControls(
          toggle: secondCreditReminderSwitch,
          field: secondCreditReminderField,
          stepper: secondCreditReminderStepper
        ),
      ],
      [creditNotificationStatusLabel, trailingControls([openCreditNotificationSettingsButton])],
    ])
    creditNotificationFeedbackRow = creditReminderGrid.row(at: 3)
    let creditAutoUseGrid = settingsGrid(rows: [
      [
        settingLabel("到期前自动使用"),
        trailingControls([
          creditAutoUseField, creditAutoUseStepper, settingLabel("分钟"), creditAutoUseSwitch,
        ]),
      ],
    ])
    let creditCardsHeader = NSStackView(views: [
      settingLabel("重置卡（最早到期优先）"), NSView(), settingLabel("自动使用时间"),
    ])
    creditCardsHeader.orientation = .horizontal
    creditCardsHeader.alignment = .centerY

    let appearanceGrid = settingsGrid(
      rows: [
        [settingLabel("5 小时额度样式"), trailingControls([fiveHourStylePopup])],
        [settingLabel("7 天额度样式"), trailingControls([sevenDayStylePopup])],
      ]
    )
    let styleGrid = settingsGrid(rows: [
      [settingLabel("百分比字号"), trailingControls([fontSizePopup])],
      [settingLabel("菜单栏时间"), trailingControls([menuBarTimePopup])],
      [settingLabel("菜单栏额度颜色"), trailingControls([menuBarColorSwitch])],
    ])
    let popoverGrid = settingsGrid(rows: [
      [settingLabel("个人额度"), trailingControls([personalQuotaPopoverSwitch])],
      [settingLabel("公司 Agent Plan"), trailingControls([agentPlanPopoverSwitch])],
    ])
    let refreshGrid = settingsGrid(
      rows: [
        [
          settingLabel("个人额度刷新"),
          numericControls(
            field: quotaIntervalField,
            stepper: quotaIntervalStepper,
            unit: "秒"
          ),
        ],
        [
          settingLabel("重置卡刷新"),
          numericControls(
            field: creditsIntervalField,
            stepper: creditsIntervalStepper,
            unit: "分钟"
          ),
        ],
      ]
    )

    planDisplayMode.addItems(withTitles: ["仅剩余额度", "今日已用 / 剩余额度"])
    planDisplayMode.target = self
    planDisplayMode.action = #selector(planDisplayModeChanged)
    planDisplayMode.setAccessibilityLabel("Agent Plan 菜单栏显示方式")
    planOverspendSwitch.target = self
    planOverspendSwitch.action = #selector(planOverspendSwitchChanged)
    planOverspendSwitch.setAccessibilityLabel("Agent Plan 今日 USD 超预算时标红")
    for unit in AgentPlanMenuBarUnit.allCases {
      planUnit.addItem(withTitle: unit.displayName)
      planUnit.lastItem?.representedObject = unit.rawValue
    }
    planUnit.target = self
    planUnit.action = #selector(planUnitChanged)
    planUnit.setAccessibilityLabel("Agent Plan 菜单栏显示单位")
    planOrder.addItems(withTitles: ["美元在上，百分比在下", "百分比在上，美元在下"])
    planOrder.target = self
    planOrder.action = #selector(planOrderChanged)
    planOrder.setAccessibilityLabel("Agent Plan 菜单栏显示顺序")
    for (popup, sizes) in [
      (planFontSize, CodexQuotaStore.planMenuBarFontSizes),
      (planTodayUSDFontSize, CodexQuotaStore.planTodayUSDFontSizes),
    ] {
      popup.addItem(withTitle: "自动（默认）")
      for size in sizes {
        popup.addItem(withTitle: String(format: "%g 磅", size))
        popup.lastItem?.representedObject = size
      }
      popup.target = self
    }
    planFontSize.action = #selector(planFontSizeChanged)
    planFontSize.setAccessibilityLabel("Agent Plan 菜单栏余额和百分比字号")
    planTodayUSDFontSize.action = #selector(planTodayUSDFontSizeChanged)
    planTodayUSDFontSize.setAccessibilityLabel("Agent Plan 菜单栏今日已用 USD 字号")
    configureNumberField(planSeconds, minimum: 10, maximum: 86400, action: #selector(planIntervalChanged))
    planSeconds.setAccessibilityLabel("Agent Plan 刷新秒数")
    for range in AgentPlanHourlyRange.allCases {
      planHourlyRange.addItem(withTitle: range.optionTitle)
      planHourlyRange.lastItem?.representedObject = range.hours
    }
    planHourlyRange.target = self
    planHourlyRange.action = #selector(planHourlyRangeChanged)
    planHourlyRange.setAccessibilityLabel("最近小时数")
    for range in AgentPlanDailyRange.allCases {
      planDailyRange.addItem(withTitle: range.optionTitle)
      planDailyRange.lastItem?.representedObject = range.days
    }
    planDailyRange.target = self
    planDailyRange.action = #selector(planDailyRangeChanged)
    planDailyRange.setAccessibilityLabel("最近天数")
    planModels.target = self
    planModels.action = #selector(planModelChanged)
    planModels.setAccessibilityLabel("要配置上下文窗口的 Agent Plan 模型")
    planWindow.font = .monospacedDigitSystemFont(ofSize: 12, weight: .regular)
    planWindow.alignment = .right
    planWindow.placeholderString = "暂未读取"
    planWindow.setAccessibilityLabel("Agent Plan 上下文 token 数")
    planWindow.delegate = self
    planWindow.target = self
    planWindow.action = #selector(applyPlanWindow)
    applyPlanWindowButton.target = self
    applyPlanWindowButton.action = #selector(applyPlanWindow)
    resetPersonalWindowButton.target = self
    resetPersonalWindowButton.action = #selector(resetPersonalWindow)
    resetCompanyWindowButton.target = self
    resetCompanyWindowButton.action = #selector(resetCompanyWindow)
    for button in [applyPlanWindowButton, resetPersonalWindowButton, resetCompanyWindowButton] {
      button.controlSize = .small
    }
    let catalogColumn = NSTableColumn(
      identifier: NSUserInterfaceItemIdentifier("ExternalModelColumn"))
    catalogColumn.resizingMask = .autoresizingMask
    catalogColumn.width = 480
    catalogTable.addTableColumn(catalogColumn)
    catalogTable.headerView = nil
    catalogTable.rowHeight = 44
    catalogTable.intercellSpacing = NSSize(width: 0, height: 2)
    catalogTable.selectionHighlightStyle = .none
    catalogTable.backgroundColor = .clear
    catalogTable.columnAutoresizingStyle = .lastColumnOnlyAutoresizingStyle
    catalogTable.dataSource = self
    catalogTable.delegate = self
    catalogTable.registerForDraggedTypes([Self.catalogRowPasteboardType])
    catalogTable.setDraggingSourceOperationMask(.move, forLocal: true)
    catalogTable.setAccessibilityLabel("Codex 外部模型")
    catalogScroll.documentView = catalogTable
    catalogScroll.hasVerticalScroller = true
    catalogScroll.hasHorizontalScroller = false
    catalogScroll.autohidesScrollers = true
    catalogScroll.drawsBackground = false
    catalogScroll.borderType = .noBorder
    catalogScroll.translatesAutoresizingMaskIntoConstraints = false
    catalogScroll.heightAnchor.constraint(equalToConstant: 280).isActive = true
    catalogScroll.setAccessibilityLabel("Codex 外部模型列表")
    saveCatalogButton.target = self
    saveCatalogButton.action = #selector(saveCatalog)
    saveCatalogButton.controlSize = .small
    reloadCatalogButton.target = self
    reloadCatalogButton.action = #selector(reloadCatalog)
    reloadCatalogButton.controlSize = .small
    for label in [catalogHintLabel, catalogStatusLabel] {
      label.font = .systemFont(ofSize: 11)
      label.textColor = .secondaryLabelColor
      label.maximumNumberOfLines = 3
    }
    let planGrid = settingsGrid(rows: [
      [settingLabel("显示方式"), trailingControls([planDisplayMode])],
      [settingLabel("超预算时标红今日 USD"), trailingControls([planOverspendSwitch])],
      [settingLabel("显示单位"), trailingControls([planUnit])],
      [settingLabel("显示顺序"), trailingControls([planOrder])],
      [settingLabel("余额 / 百分比字号"), trailingControls([planFontSize])],
      [settingLabel("今日已用 USD 字号"), trailingControls([planTodayUSDFontSize])],
      [settingLabel("最近小时数"), trailingControls([planHourlyRange])],
      [settingLabel("最近天数"), trailingControls([planDailyRange])],
      [settingLabel("额度刷新"), trailingControls([planSeconds, settingLabel("秒")])],
    ])
    let windowGrid = settingsGrid(rows: [
      [settingLabel("模型"), trailingControls([planModels])],
      [settingLabel("窗口大小（tokens）"), trailingControls([planWindow, applyPlanWindowButton])],
    ])
    let personalDefaultRow = defaultWindowRow(personalWindowDefault, resetButton: resetPersonalWindowButton)
    let companyDefaultRow = defaultWindowRow(companyWindowDefault, resetButton: resetCompanyWindowButton)
    for label in [planWindowHint, personalWindowDefault, companyWindowDefault, planStatus, planCatalogInfo, windowError] {
      label.font = .systemFont(ofSize: 11)
      label.textColor = .secondaryLabelColor
    }
    windowError.textColor = .systemRed
    windowError.isHidden = true
    let transportGrid = settingsGrid(rows: [
      [settingLabel("连接方式"), trailingControls([transportPopup])],
    ])

    tabs.tabPosition = .none
    tabs.tabViewBorderType = .none
    tabs.drawsBackground = false
    addPage("通用", symbol: "gearshape", sections: [
      section("弹窗内容", rows: [popoverGrid]),
      section("启动与通知", rows: [generalGrid]),
      section("数据刷新", rows: [refreshGrid]),
      section("Codex 连接", action: transportReloadButton, rows: [
        transportGrid, transportHintLabel, transportStatusLabel,
      ]),
    ])
    addPage("菜单栏", symbol: "menubar.rectangle", sections: [
      section("个人额度样式", rows: [appearanceGrid]),
      section("文字、时间与颜色", rows: [styleGrid]),
    ])
    addPage("Agent Plan", symbol: "building.2", sections: [
      section("显示与刷新", rows: [planGrid]),
      section("本机模型目录", rows: [planCatalogInfo]),
      section("上下文窗口", rows: [
        windowGrid, personalDefaultRow, companyDefaultRow, windowError, planWindowHint,
      ]),
      section("当前状态", rows: [planStatus]),
    ])
    addPage("外部模型", symbol: "list.bullet.rectangle", sections: [
      section("外部模型", action: reloadCatalogButton, rows: [
        catalogScroll, catalogHintLabel, trailingControls([saveCatalogButton]), catalogStatusLabel,
      ]),
    ])
    addPage("重置卡", symbol: "creditcard", sections: [
      section("到期提醒", rows: [creditReminderGrid]),
      section("自动使用", rows: [creditAutoUseGrid, creditAutoUseHintLabel]),
      section("每张卡的使用时间", rows: [creditCardsHeader, creditCardsStack, creditCardsHintLabel]),
      section("执行记录", action: creditAutoUseLogButton, rows: [creditAutoUseStatusLabel]),
    ])
    addPage("自动问候", symbol: "message", sections: [
      section("自动问候", rows: [greetingGrid, greetingHintLabel, trailingControls([testGreetingButton])]),
      section("执行记录", action: greetingLogButton, rows: [greetingStatusLabel, reviewGreetingRow]),
    ])
    tabs.delegate = self
    // 通用错误提示固定在当前页上方，长列表滚动时仍可见。
    let stack = NSStackView(views: [errorLabel, tabs])
    stack.orientation = .vertical
    stack.alignment = .centerX
    stack.edgeInsets = NSEdgeInsets(top: 8, left: 0, bottom: 0, right: 0)
    stack.spacing = 0
    stack.distribution = .fill
    stack.detachesHiddenViews = true
    stack.translatesAutoresizingMaskIntoConstraints = false
    view.addSubview(stack)

    NSLayoutConstraint.activate([
      stack.topAnchor.constraint(equalTo: view.topAnchor),
      stack.leadingAnchor.constraint(equalTo: view.leadingAnchor),
      stack.trailingAnchor.constraint(equalTo: view.trailingAnchor),
      stack.bottomAnchor.constraint(equalTo: view.bottomAnchor),
      tabs.widthAnchor.constraint(equalTo: stack.widthAnchor),
      errorLabel.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -48),
      planWindow.widthAnchor.constraint(equalToConstant: 112),
      planSeconds.widthAnchor.constraint(equalToConstant: 76),
      quotaIntervalField.widthAnchor.constraint(equalToConstant: 76),
      creditsIntervalField.widthAnchor.constraint(equalToConstant: 76),
      firstCreditReminderField.widthAnchor.constraint(equalToConstant: 54),
      secondCreditReminderField.widthAnchor.constraint(equalToConstant: 54),
      creditAutoUseField.widthAnchor.constraint(equalToConstant: 76),
      fontSizePopup.widthAnchor.constraint(equalToConstant: 172),
      fiveHourStylePopup.widthAnchor.constraint(equalToConstant: 172),
      sevenDayStylePopup.widthAnchor.constraint(equalToConstant: 172),
      menuBarTimePopup.widthAnchor.constraint(equalToConstant: 172),
    ])

    store.onProviderChange = { [weak self] in
      guard let self, self.isViewLoaded else { return }
      self.renderPlanStatus()
      self.renderCatalog()
    }
    store.onGreetingChange = { [weak self] in
      guard let self, self.isViewLoaded else { return }
      self.renderGreeting()
    }
    store.onNotificationChange = { [weak self] in
      guard let self, self.isViewLoaded else { return }
      self.renderNotifications()
    }
    store.onCreditAutoUseChange = { [weak self] in
      guard let self, self.isViewLoaded else { return }
      self.renderCreditAutoUse()
    }
    render()
    updateTransport()
    renderCatalog()
  }

  /// Renders cached settings immediately and obtains a display-only fresh list on every opening.
  override func viewWillAppear() {
    super.viewWillAppear()
    fillPlanWindow(force: true)
    render()
    updateTransport()
    renderCatalog()
    store.refreshCreditsForSettings()
    store.refreshResetNotificationAuthorizationStatus { [weak self] in
      self?.render()
    }
  }

  /// Saves a user-selected transport; actual running Codex processes remain untouched.
  @objc private func transportChanged() {
    guard let value = transportPopup.selectedItem?.representedObject as? String,
      let mode = CodexTransportMode(rawValue: value) else { return }
    updateTransport(saving: mode)
  }

  /// Refreshes the saved selection after the user edits Codex configuration elsewhere.
  @objc private func reloadTransport() {
    updateTransport()
  }

  /// Runs config RPCs off the main thread and shows errors without falsely confirming a save.
  private func updateTransport(saving mode: CodexTransportMode? = nil) {
    guard !isUpdatingTransport else { return }
    isUpdatingTransport = true
    transportPopup.isEnabled = false
    transportReloadButton.isEnabled = false
    transportStatusLabel.stringValue = mode == nil ? "正在读取连接设置…" : "正在保存连接设置…"
    transportStatusLabel.textColor = .secondaryLabelColor
    let settings = transportSettings
    DispatchQueue.global(qos: .utility).async { [weak self] in
      let result = Result { try mode.map { try settings.save($0) } ?? settings.read() }
      DispatchQueue.main.async {
        guard let self else { return }
        self.isUpdatingTransport = false
        self.transportReloadButton.isEnabled = true
        switch result {
        case .success(let snapshot):
          self.transportSnapshot = snapshot
          self.transportStatusLabel.stringValue = snapshot.restriction ?? (mode == nil
            ? "已保存：\(snapshot.mode?.displayName ?? "其他连接配置")"
            : "已保存。手动重启 ChatGPT / Codex 并新建会话后使用。")
          self.transportStatusLabel.textColor = snapshot.restriction == nil
            ? .secondaryLabelColor : .systemOrange
          self.transportPopup.toolTip = snapshot.configPath
        case .failure(let error):
          self.transportStatusLabel.stringValue = error.localizedDescription
          self.transportStatusLabel.textColor = .systemRed
          // A failed write may require a fresh read before another attempt is safe.
          self.transportSnapshot = nil
        }
        if let snapshot = self.transportSnapshot {
          self.transportPopup.isEnabled = snapshot.restriction == nil
          if let selected = snapshot.mode,
            let item = self.transportPopup.itemArray.first(where: {
              $0.representedObject as? String == selected.rawValue
            })
          {
            self.transportPopup.select(item)
          } else {
            self.transportPopup.select(nil)
          }
        } else {
          self.transportPopup.select(nil)
        }
        self.resizeToFitContents()
      }
    }
  }

  /// Commits the edited numeric setting when focus leaves either interval field.
  func controlTextDidEndEditing(_ obj: Notification) {
    guard let field = obj.object as? NSTextField else {
      return
    }
    if field === planSeconds {
      planIntervalChanged()
    } else if field === quotaIntervalField {
      commitQuotaInterval()
    } else if field === creditsIntervalField {
      commitCreditsInterval()
    } else if field === firstCreditReminderField || field === secondCreditReminderField {
      commitCreditReminderHours(field)
    } else if field === creditAutoUseField {
      commitCreditAutoUseMinutes()
    }
  }

  /// 根据 obj 中的输入控件识别手动编辑，不让定时刷新覆盖未提交的输入。
  func controlTextDidChange(_ obj: Notification) {
    if obj.object as? NSTextField === planWindow { planWindowEdited = true }
  }

  /// 查出下拉框选中的公司模型及其窗口。
  private var selectedPlanModel: AgentPlanModelWindow? {
    guard let slug = planModels.selectedItem?.representedObject as? String else { return nil }
    return renderedPlanModels.first { $0.slug == slug }
  }

  /// 回显所选模型的实际配置。force 为真时丢弃未提交的数字，例如切换模型后。
  private func fillPlanWindow(force: Bool = false) {
    let text = selectedPlanModel?.window.map(String.init) ?? ""
    guard force || (!planWindowEdited && text != planWindow.stringValue) else { return }
    planWindowEdited = false
    planWindow.stringValue = text
    windowError.isHidden = true
  }

  /// 刷新模型选择、重置目标和保存状态；只重新生成变化过的模型菜单。
  private func renderPlanStatus() {
    let route = store.provider
    let models = route.config?.models ?? []
    let oldSelection = selectedPlanModel?.slug
    if renderedPlanModels != models {
      renderedPlanModels = models
      planModels.removeAllItems()
      for model in models {
        let item = NSMenuItem(title: model.name, action: nil, keyEquivalent: "")
        item.representedObject = model.slug
        planModels.menu?.addItem(item)
      }
      if let item = planModels.itemArray.first(where: { ($0.representedObject as? String) == oldSelection })
        ?? planModels.itemArray.first(where: { ($0.representedObject as? String) == route.config?.model })
      {
        planModels.select(item)
      } else if !models.isEmpty {
        planModels.selectItem(at: 0)
      }
    }
    let selected = selectedPlanModel
    fillPlanWindow(force: selected?.slug != oldSelection)
    let editable = selected != nil && !route.isSavingWindow
    planModels.isEnabled = editable
    planWindow.isEnabled = editable
    applyPlanWindowButton.isEnabled = editable
    resetPersonalWindowButton.isEnabled = editable && selected?.resettableWindow != nil
    resetCompanyWindowButton.isEnabled = editable
    let unavailable = selected == nil ? "—" : "未提供"
    let personalDefault = selected?.personalDefault.map { "\($0) tokens" } ?? unavailable
    let personalRestriction = selected?.personalDefault != nil && selected?.resettableWindow == nil
      ? "（超过模型上限）" : ""
    personalWindowDefault.stringValue = "个人 Codex 默认：\(personalDefault)\(personalRestriction)"
    let companyDefault = selected?.companyDefault.map { "\($0) tokens" } ?? unavailable
    companyWindowDefault.stringValue = "Agent Plan 默认：\(companyDefault)"
    planWindowHint.stringValue = selected == nil
      ? (route.config?.catalogIssue ?? "切换到 Agent Plan 后选择模型。")
      : "只修改所选模型的 Agent Plan 窗口，不修改个人设置或压缩阈值。配置变更后会等当前任务结束再重启 Codex。"
    if let config = route.config, config.isPlan {
      let model = config.model ?? "未设置"
      var details = ["本机默认：\(model) · 可选 \(models.count) 个模型"]
      if model == "ark-code-latest" {
        details.append("服务端实际路由目标未查询")
      }
      if let selected {
        let limit = selected.maximum.map { "\($0) tokens" } ?? "未提供"
        let modalities = selected.inputModalities.isEmpty ? "未提供" : selected.inputModalities.joined(separator: " / ")
        details.append("所选模型上限：\(limit) · 输入：\(modalities)")
      }
      planCatalogInfo.stringValue = details.joined(separator: "\n")
    } else {
      planCatalogInfo.stringValue = "切换到 Agent Plan 后查看本机目录。"
    }
    var messages = [route.summary]
    if let selected, let value = selected.window {
      let source = selected.isOverridden ? "单独设置" : "公司配置"
      messages.append("\(source) \(value) tokens")
    }
    if !route.message.isEmpty { messages.append(route.message) }
    planStatus.stringValue = messages.joined(separator: " · ")
    planStatus.textColor = route.message.isEmpty ? .secondaryLabelColor : .systemOrange
    resizeToFitContents()
  }

  /// 将协调器读取到的外部模型同步到表格；有未保存草稿时保留用户编辑，并提示目录外部变更。
  private func renderCatalog() {
    let route = store.provider
    let knownPlan = route.config?.isPlan == true
    let persisted: [AgentPlanCatalogModel]
    if let config = route.config {
      persisted = config.isPlan ? config.catalogModels : []
    } else {
      persisted = catalogPersisted
    }
    let previousDraft = catalogDraft
    let previousEditable = catalogEditable
    let hadUnsavedChanges = catalogInitialized && catalogDraft != catalogPersisted
    let externalConflict = knownPlan && hadUnsavedChanges
      && catalogPersisted != persisted && catalogDraft != persisted
    if route.config != nil,
      (!knownPlan || !catalogInitialized || !hadUnsavedChanges || catalogDraft == persisted)
    {
      catalogDraft = persisted
      catalogInitialized = true
    }
    catalogPersisted = persisted
    catalogConflict = externalConflict
    catalogEditable = route.config?.isPlan == true && route.config?.catalogIssue == nil
      && !persisted.isEmpty && !route.isSavingCatalog && !externalConflict
    if catalogDraft != previousDraft || catalogEditable != previousEditable {
      catalogTable.reloadData()
    }
    updateCatalogControls()
  }

  /// 根据当前草稿、保存状态和配置问题刷新外部模型按钮与提示，不重建表格控件。
  private func updateCatalogControls() {
    let route = store.provider
    let hasUnsavedChanges = catalogInitialized && catalogDraft != catalogPersisted
    let hasVisibleModel = catalogDraft.contains { $0.isVisible }
    let saving = route.isSavingCatalog
    saveCatalogButton.isEnabled = catalogEditable && !saving && !catalogConflict
      && hasUnsavedChanges && hasVisibleModel
    reloadCatalogButton.isEnabled = !saving
    let status: String
    var color: NSColor = .secondaryLabelColor
    if let config = route.config {
      if !config.isPlan {
        status = "切换到 Agent Plan 后可管理外部模型。"
      } else if let issue = config.catalogIssue {
        status = issue
        color = .systemOrange
      } else if route.isSavingCatalog {
        status = "正在保存外部模型…"
      } else if catalogConflict {
        status = "模型目录已在别处更新，请点击“重新读取”后再保存。"
        color = .systemOrange
      } else if !route.message.isEmpty {
        status = route.message
        color = .systemOrange
      } else if catalogDraft.isEmpty {
        status = "当前目录没有可管理的外部模型。"
        color = .systemOrange
      } else if !hasVisibleModel {
        status = "至少勾选一个模型后才能保存。"
        color = .systemOrange
      } else if let defaultModel = config.model,
        let selected = catalogDraft.first(where: { $0.slug == defaultModel }),
        !selected.isVisible
      {
        status = "当前默认模型“\(selected.name)”未勾选，保存后不会出现在模型选择器中。"
        color = .systemOrange
      } else if hasUnsavedChanges {
        status = "有未保存的修改。"
      } else {
        status = "已与 Codex 配置一致。"
      }
    } else {
      status = "正在读取外部模型…"
    }
    catalogStatusLabel.stringValue = status
    catalogStatusLabel.textColor = color
  }

  /// 更新指定模型在草稿中的勾选状态，并在选择实际变化后刷新保存按钮。
  /// - Parameters:
  ///   - visible: 用户勾选后的目标状态；true 表示在 Codex 模型选择器中展示。
  ///   - slug: 被修改模型的唯一标识，用于在表格重排后仍能定位正确条目。
  private func setCatalogVisibility(_ visible: Bool, for slug: String) {
    guard catalogEditable, let index = catalogDraft.firstIndex(where: { $0.slug == slug }),
      catalogDraft[index].isVisible != visible
    else { return }
    catalogDraft[index].isVisible = visible
    updateCatalogControls()
  }

  /// 将外部模型草稿提交给协调器保存；至少需要一个勾选模型，成功后由协调器等待会话结束并重启 Codex。
  @objc private func saveCatalog() {
    guard catalogEditable, !store.provider.isSavingCatalog else { return }
    guard catalogDraft.contains(where: { $0.isVisible }) else {
      catalogStatusLabel.stringValue = "至少保留一个外部模型。"
      catalogStatusLabel.textColor = .systemOrange
      return
    }
    store.provider.setModels(AgentPlanModelsEdit(models: catalogDraft))
  }

  /// 丢弃尚未保存的外部模型草稿，并让协调器重新读取磁盘上的 Codex 模型目录。
  @objc private func reloadCatalog() {
    guard !store.provider.isSavingCatalog else { return }
    catalogInitialized = false
    catalogDraft = []
    catalogPersisted = []
    catalogConflict = false
    catalogEditable = false
    catalogTable.reloadData()
    updateCatalogControls()
    store.provider.reloadConfiguration()
  }

  /// 返回外部模型表格的数据行数，表格只展示当前草稿中的模型。
  func numberOfRows(in tableView: NSTableView) -> Int {
    guard tableView === catalogTable else { return 0 }
    return catalogDraft.count
  }

  /// 为外部模型表格创建或复用带勾选框的行视图，并绑定该行的可见性回调。
  /// - Parameters:
  ///   - tableView: 请求行视图的外部模型表格。
  ///   - tableColumn: 当前列；外部模型表只有一列。
  ///   - row: 行号，对应 catalogDraft 中的模型索引。
  /// - Returns: 配置好当前模型和交互状态的原生行视图。
  func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
    guard tableView === catalogTable, row >= 0, row < catalogDraft.count else { return nil }
    let identifier = NSUserInterfaceItemIdentifier("ExternalModelRowView")
    let rowView: ExternalModelRowView
    if let reused = tableView.makeView(withIdentifier: identifier, owner: self)
      as? ExternalModelRowView
    {
      rowView = reused
    } else {
      rowView = ExternalModelRowView()
      rowView.identifier = identifier
    }
    let model = catalogDraft[row]
    rowView.update(model: model, isEnabled: catalogEditable) { [weak self] isVisible in
      self?.setCatalogVisibility(isVisible, for: model.slug)
    }
    return rowView
  }

  /// 为外部模型表格提供可拖动的行数据，仅在当前允许编辑时启动拖动。
  /// - Parameters:
  ///   - tableView: 正在发起拖动的表格。
  ///   - row: 被拖动行在 catalogDraft 中的索引。
  /// - Returns: 携带源行索引的粘贴板项；保存中或目录冲突时返回 nil 禁止拖动。
  func tableView(_ tableView: NSTableView, pasteboardWriterForRow row: Int)
    -> NSPasteboardWriting?
  {
    guard tableView === catalogTable, catalogEditable, row >= 0, row < catalogDraft.count else {
      return nil
    }
    let item = NSPasteboardItem()
    item.setString(String(row), forType: Self.catalogRowPasteboardType)
    return item
  }

  /// 校验拖放目标，只接受来自外部模型表格内部的移动操作。
  /// - Parameters:
  ///   - tableView: 接收拖放的外部模型表格。
  ///   - info: 当前拖放会话，包含粘贴板中的源行索引。
  ///   - row: 目标行号，允许等于模型数量以表示放到列表末尾。
  ///   - dropOperation: 建议的放置方式；这里始终改为 above，避免把行嵌套成子项。
  /// - Returns: 接受时返回 move，否则返回空操作。
  func tableView(
    _ tableView: NSTableView, validateDrop info: NSDraggingInfo, proposedRow row: Int,
    proposedDropOperation dropOperation: NSTableView.DropOperation
  ) -> NSDragOperation {
    guard tableView === catalogTable, catalogEditable,
      info.draggingPasteboard.string(forType: Self.catalogRowPasteboardType) != nil
    else { return [] }
    tableView.setDropRow(row, dropOperation: .above)
    return .move
  }

  /// 完成外部模型行移动并更新草稿顺序，随后刷新保存按钮和状态提示。
  /// - Parameters:
  ///   - tableView: 接收拖放的外部模型表格。
  ///   - info: 当前拖放会话，粘贴板中保存源行索引。
  ///   - row: 放置目标行号，等于模型数量时表示放到末尾。
  ///   - dropOperation: 已由校验阶段统一为 above 的放置方式。
  /// - Returns: 顺序实际变化时返回 true；源和目标相同或数据无效时返回 false。
  func tableView(
    _ tableView: NSTableView, acceptDrop info: NSDraggingInfo, row: Int,
    dropOperation: NSTableView.DropOperation
  ) -> Bool {
    guard tableView === catalogTable, catalogEditable,
      let raw = info.draggingPasteboard.string(forType: Self.catalogRowPasteboardType),
      let source = Int(raw), source >= 0, source < catalogDraft.count
    else { return false }
    let destination = source < row ? row - 1 : row
    guard destination != source else { return false }
    let item = catalogDraft.remove(at: source)
    let insertIndex = max(0, min(destination, catalogDraft.count))
    catalogDraft.insert(item, at: min(insertIndex, catalogDraft.count))
    catalogTable.reloadData()
    updateCatalogControls()
    return true
  }

  /// 保存下拉菜单中的展示方式，使用已有的余额和日用量立即重绘菜单栏。
  @objc private func planDisplayModeChanged() {
    store.planShowsTodayUsage = planDisplayMode.indexOfSelectedItem == 1
  }

  /// 保存今日 USD 金额的标红开关，立即重绘菜单栏，不改变预算差额的显示。
  @objc private func planOverspendSwitchChanged() {
    store.planHighlightsOverspend = planOverspendSwitch.state == .on
  }

  /// 保存所选单位并立即重绘菜单栏；单单位模式下暂时禁用顺序选项，但不清除已保存的顺序。
  @objc private func planUnitChanged() {
    guard let value = planUnit.selectedItem?.representedObject as? String,
      let unit = AgentPlanMenuBarUnit(rawValue: value)
    else { return }
    store.planMenuBarUnit = unit
    planOrder.isEnabled = unit == .both
  }

  /// 保存选中的上下顺序，使用已有的月额度立即重绘菜单栏，无需重新查询。
  @objc private func planOrderChanged() {
    store.planPercentFirst = planOrder.indexOfSelectedItem == 1
  }

  /// 保存公司余额和百分比字号并立即重绘；选择自动时恢复默认值。
  @objc private func planFontSizeChanged() {
    store.planMenuBarFontSize = planFontSize.selectedItem?.representedObject as? Double
  }

  /// 保存今日已用 USD 字号并立即重绘；选择自动时仅恢复这一项的默认值。
  @objc private func planTodayUSDFontSizeChanged() {
    store.planTodayUSDFontSize = planTodayUSDFontSize.selectedItem?.representedObject as? Double
  }

  /// 保存员工额度刷新秒数，并回显限制范围后的实际值。
  @objc private func planIntervalChanged() {
    store.planInterval = planSeconds.integerValue
    planSeconds.integerValue = store.planInterval
  }

  /// 保存下拉菜单选中的最近小时范围，并触发对应图表和本机统计刷新。
  @objc private func planHourlyRangeChanged() {
    guard let hours = planHourlyRange.selectedItem?.representedObject as? Int else { return }
    store.planHourlyRange = AgentPlanHourlyRange.closest(hours: hours)
  }

  /// 保存下拉菜单选中的最近天数范围，并触发对应图表和本机统计刷新。
  @objc private func planDailyRangeChanged() {
    guard let days = planDailyRange.selectedItem?.representedObject as? Int else { return }
    store.planDailyRange = AgentPlanDailyRange.closest(days: days)
  }

  /// 切换编辑对象并回显该模型的设置，不改变 Codex 当前使用的模型。
  @objc private func planModelChanged() {
    fillPlanWindow(force: true)
    renderPlanStatus()
  }

  /// 校验并保存所选模型的窗口；输入留空表示恢复公司窗口。
  @objc private func applyPlanWindow() {
    guard planWindowEdited, let model = selectedPlanModel else { return }
    let text = planWindow.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
      .replacingOccurrences(of: ",", with: "")
    if text.isEmpty {
      submitPlanWindow(.companyDefault, for: model)
      return
    }
    let maximum = model.maximum ?? Int(Int32.max)
    guard let value = Int(text), value > 0, value <= maximum else {
      windowError.stringValue = "请输入 1 到 \(maximum) 之间的整数，或留空恢复公司窗口。"
      windowError.isHidden = false
      resizeToFitContents()
      return
    }
    submitPlanWindow(.custom(value), for: model)
  }

  /// 一键将所选公司模型改为它在个人 Codex 中的默认窗口。
  @objc private func resetPersonalWindow() {
    guard let model = selectedPlanModel, model.resettableWindow != nil else { return }
    submitPlanWindow(.personalDefault, for: model)
  }

  /// 清除所选模型的逐模型覆盖，恢复原有 Agent Plan 窗口，不影响其他模型。
  @objc private func resetCompanyWindow() {
    guard let model = selectedPlanModel else { return }
    submitPlanWindow(.companyDefault, for: model)
  }

  /// 将 target 提交给协调器，只根据实际回读结果显示 model 的新窗口。
  private func submitPlanWindow(_ target: AgentPlanWindowEdit.Target, for model: AgentPlanModelWindow) {
    fillPlanWindow(force: true)
    store.provider.setWindow(AgentPlanWindowEdit(slug: model.slug, target: target))
  }

  /// Synchronizes every control from persisted values and current macOS service state.
  private func render() {
    personalQuotaPopoverSwitch.state = store.showsPersonalQuotaInPopover ? .on : .off
    agentPlanPopoverSwitch.state = store.showsAgentPlanInPopover ? .on : .off
    planDisplayMode.selectItem(at: store.planShowsTodayUsage ? 1 : 0)
    planOverspendSwitch.state = store.planHighlightsOverspend ? .on : .off
    let unit = store.planMenuBarUnit
    if let index = planUnit.itemArray.firstIndex(where: { ($0.representedObject as? String) == unit.rawValue }) {
      planUnit.selectItem(at: index)
    }
    planOrder.isEnabled = unit == .both
    planOrder.selectItem(at: store.planPercentFirst ? 1 : 0)
    for (popup, size) in [
      (planFontSize, store.planMenuBarFontSize),
      (planTodayUSDFontSize, store.planTodayUSDFontSize),
    ] {
      let sizeIndex = popup.itemArray.firstIndex { ($0.representedObject as? Double) == size }
      popup.selectItem(at: sizeIndex ?? 0)
    }
    if planSeconds.currentEditor() == nil { planSeconds.integerValue = store.planInterval }
    for (popup, value) in [
      (planHourlyRange, store.planHourlyRange.hours),
      (planDailyRange, store.planDailyRange.days),
    ] {
      if let item = popup.itemArray.first(where: {
        ($0.representedObject as? Int) == value
      }) {
        popup.select(item)
      }
    }
    renderPlanStatus()
    renderGreeting()
    if creditAutoUseField.currentEditor() == nil {
      creditAutoUseField.integerValue = store.creditAutoUseLeadMinutes
      creditAutoUseStepper.integerValue = store.creditAutoUseLeadMinutes
    }
    renderCreditAutoUse()
    quotaIntervalField.integerValue = store.refreshIntervalSeconds
    quotaIntervalStepper.integerValue = store.refreshIntervalSeconds
    creditsIntervalField.integerValue = store.creditsRefreshIntervalMinutes
    creditsIntervalStepper.integerValue = store.creditsRefreshIntervalMinutes
    for (slot, field, stepper) in [
      (ResetCreditReminderSlot.first, firstCreditReminderField, firstCreditReminderStepper),
      (ResetCreditReminderSlot.second, secondCreditReminderField, secondCreditReminderStepper),
    ] {
      let settings = store.creditExpiryReminderSettings(for: slot)
      field.integerValue = settings.hours
      stepper.integerValue = settings.hours
    }
    menuBarColorSwitch.state = store.menuBarDynamicColorsEnabled ? .on : .off

    for (popup, kind) in [
      (fiveHourStylePopup, QuotaKind.fiveHour),
      (sevenDayStylePopup, QuotaKind.sevenDay),
    ] {
      if let item = popup.itemArray.first(where: {
        ($0.representedObject as? String) == store.menuBarQuotaStyle(for: kind).rawValue
      }) {
        popup.select(item)
      }
    }

    if let item = fontSizePopup.itemArray.first(where: {
      ($0.representedObject as? Int) == store.menuBarFontSize
    }) {
      fontSizePopup.select(item)
    }

    if let item = menuBarTimePopup.itemArray.first(where: {
      ($0.representedObject as? String) == store.menuBarTimeDisplayMode.rawValue
    }) {
      menuBarTimePopup.select(item)
    }

    launchSwitch.isEnabled = true
    openSystemSettingsButton.isHidden = true
    switch launchAtLogin.state {
    case .enabled:
      launchSwitch.state = .on
      launchStatusLabel.stringValue = ""
    case .disabled:
      launchSwitch.state = .off
      launchStatusLabel.stringValue = ""
    case .requiresApproval:
      launchSwitch.state = .on
      launchStatusLabel.stringValue = "等待系统批准"
      openSystemSettingsButton.isHidden = false
    case .unavailable:
      launchSwitch.state = .off
      launchSwitch.isEnabled = false
      launchStatusLabel.stringValue = "当前不可用"
    }
    launchFeedbackRow?.isHidden =
      launchStatusLabel.stringValue.isEmpty && openSystemSettingsButton.isHidden

    renderNotifications()
    resizeToFitContents()
  }

  /// Updates notification switches and permission feedback without overwriting edited hour fields.
  /// Expiry opt-in stays enabled when permission is denied so granting permission resumes reminders.
  private func renderNotifications() {
    notificationSwitch.isEnabled = true
    notificationSwitch.state = store.resetNotificationsEnabled ? .on : .off
    notificationStatusLabel.stringValue = ""
    openNotificationSettingsButton.isHidden = true
    switch store.resetNotificationAuthorizationState {
    case .unknown:
      notificationSwitch.state = .off
      notificationSwitch.isEnabled = false
      notificationStatusLabel.stringValue = "正在检查系统通知权限"
    case .notDetermined:
      notificationSwitch.state = .off
      notificationStatusLabel.stringValue = "尚未授权，请开启通知"
    case .denied:
      notificationSwitch.state = .off
      notificationStatusLabel.stringValue = "系统通知已关闭"
      openNotificationSettingsButton.isHidden = false
    case .authorized:
      break
    }
    notificationFeedbackRow?.isHidden =
      notificationStatusLabel.stringValue.isEmpty && openNotificationSettingsButton.isHidden
    creditExpirySwitch.state = store.creditExpiryNotificationsEnabled ? .on : .off
    creditNotificationStatusLabel.stringValue = ""
    openCreditNotificationSettingsButton.isHidden = true
    switch store.resetNotificationAuthorizationState {
    case .unknown:
      creditNotificationStatusLabel.stringValue = "正在检查系统通知权限"
    case .notDetermined:
      creditNotificationStatusLabel.stringValue = "尚未授权系统通知"
    case .denied:
      creditNotificationStatusLabel.stringValue = "系统通知已关闭"
      openCreditNotificationSettingsButton.isHidden = false
    case .authorized:
      break
    }
    creditNotificationFeedbackRow?.isHidden =
      creditNotificationStatusLabel.stringValue.isEmpty && openCreditNotificationSettingsButton.isHidden
    for (slot, toggle, field, stepper) in [
      (ResetCreditReminderSlot.first, firstCreditReminderSwitch, firstCreditReminderField,
        firstCreditReminderStepper),
      (ResetCreditReminderSlot.second, secondCreditReminderSwitch, secondCreditReminderField,
        secondCreditReminderStepper),
    ] {
      let settings = store.creditExpiryReminderSettings(for: slot)
      toggle.state = settings.isEnabled ? .on : .off
      toggle.isEnabled = store.creditExpiryNotificationsEnabled
      field.isEnabled = store.creditExpiryNotificationsEnabled && settings.isEnabled
      stepper.isEnabled = field.isEnabled
    }
    resizeToFitContents()
  }

  /// Renders background completion and usage without requiring a destination chat or navigation.
  private func renderGreeting() {
    greetingSwitch.state = store.resetGreetingsEnabled ? .on : .off
    greetingSwitch.isEnabled = store.resetGreetingsAvailable
    greetingStatusLabel.stringValue = store.resetGreetingStatus
    testGreetingButton.isEnabled = store.canSendResetGreetingTest
    reviewGreetingButton.isHidden = !store.resetGreetingNeedsReview
    reviewGreetingRow.isHidden = !store.resetGreetingNeedsReview
    reviewGreetingButton.isEnabled = !store.isSendingGreeting
    resizeToFitContents()
  }

  /// Updates async status and switch state without replacing an in-progress minute-field edit.
  /// Cadence feedback makes the minute setting's relationship to periodic refresh explicit.
  private func renderCreditAutoUse() {
    creditAutoUseSwitch.state = store.creditAutoUseEnabled ? .on : .off
    creditAutoUseSwitch.isEnabled = store.creditAutoUseAvailable
    creditAutoUseField.isEnabled = store.creditAutoUseAvailable
    creditAutoUseStepper.isEnabled = store.creditAutoUseAvailable
    creditAutoUseStatusLabel.stringValue = store.creditAutoUseStatus
    let interval = store.creditsRefreshIntervalMinutes
    creditAutoUseHintLabel.stringValue =
      "到期前：开启后只检查最早到期的可用卡。两种时间条件均随重置卡刷新检查（当前每 \(interval) 分钟）。"
    if store.creditAutoUseLeadMinutes <= interval {
      creditAutoUseHintLabel.stringValue += "\n提前时间不大于刷新间隔，可能错过使用窗口。"
    }
    renderCreditCardTimes()
    resizeToFitContents()
  }

  /// Retains one date control per account/card and rebuilds ordering only when visible IDs change.
  /// Successful use removes a row immediately; later successful queries add newly discovered cards.
  private func renderCreditCardTimes() {
    let rows = store.creditUseRows
    let keys = rows.map { "\($0.accountKey):\($0.creditID)" }
    for (row, key) in zip(rows, keys) {
      let rowView: ResetCreditTimeRowView
      if let existing = creditCardViews[key] {
        rowView = existing
      } else {
        rowView = ResetCreditTimeRowView()
        rowView.onTimeChanged = { [weak self] date in
          guard let self else { return false }
          var saved = false
          self.applyCreditAutoUseChange {
            try self.store.setCreditUseTime(
              accountKey: row.accountKey, creditID: row.creditID, at: date
            )
            saved = true
          }
          return saved
        }
        creditCardViews[key] = rowView
      }
      rowView.update(row)
    }
    if displayedCreditCardKeys != keys || creditCardsStack.arrangedSubviews.isEmpty {
      for child in creditCardsStack.arrangedSubviews {
        if let rowView = child as? ResetCreditTimeRowView {
          rowView.stackWidthConstraint?.isActive = false
          rowView.stackWidthConstraint = nil
        }
        creditCardsStack.removeArrangedSubview(child)
        child.removeFromSuperview()
      }
      if rows.isEmpty {
        creditCardsStack.addArrangedSubview(creditCardsEmptyLabel)
      } else {
        for key in keys {
          guard let rowView = creditCardViews[key] else { continue }
          creditCardsStack.addArrangedSubview(rowView)
          // A retained row is removed and re-added only when ordering changes.
          let width = rowView.widthAnchor.constraint(equalTo: creditCardsStack.widthAnchor)
          width.isActive = true
          rowView.stackWidthConstraint = width
        }
      }
      displayedCreditCardKeys = keys
      creditCardViews = creditCardViews.filter { keys.contains($0.key) }
    }
    creditCardsEmptyLabel.stringValue = store.creditsError.map { "读取失败：\($0)" }
      ?? (store.creditsSnapshot == nil ? "正在读取重置卡…" : "当前没有可用重置卡")
  }

  /// Applies an automatic-use setting and exposes persistence/authentication errors inline.
  /// Setting actions save preferences only; none directly submit a card-use request.
  private func applyCreditAutoUseChange(_ change: () throws -> Void) {
    do {
      try change()
      errorLabel.stringValue = ""
      errorLabel.isHidden = true
    } catch {
      errorLabel.stringValue = error.localizedDescription
      errorLabel.isHidden = false
    }
    renderCreditAutoUse()
  }

  /// Commits the minute lead and synchronizes only its own field and stepper.
  private func commitCreditAutoUseMinutes() {
    applyCreditAutoUseChange {
      try store.setCreditAutoUseLeadMinutes(creditAutoUseField.integerValue)
    }
    creditAutoUseField.integerValue = store.creditAutoUseLeadMinutes
    creditAutoUseStepper.integerValue = store.creditAutoUseLeadMinutes
  }

  /// Binds only global expiry lead to the current login; every card's saved time remains enabled.
  @objc private func creditAutoUseSwitchChanged() {
    applyCreditAutoUseChange {
      try store.setCreditAutoUseEnabled(creditAutoUseSwitch.state == .on)
    }
  }

  /// Saves the integer minute setting when the user presses Return.
  @objc private func creditAutoUseMinutesCommitted() {
    commitCreditAutoUseMinutes()
  }

  /// Applies a one-minute stepper change without altering the notification reminder hours.
  @objc private func creditAutoUseStepperChanged() {
    creditAutoUseField.integerValue = creditAutoUseStepper.integerValue
    commitCreditAutoUseMinutes()
  }

  /// Opens the dedicated log, or its containing directory before the first log file exists.
  @objc private func creditAutoUseLogClicked() {
    let directory = FileManager.default.homeDirectoryForCurrentUser
      .appendingPathComponent("Library/Logs/CodexQuota", isDirectory: true)
    let log = directory.appendingPathComponent("reset-credit-auto-use.log")
    NSWorkspace.shared.open(FileManager.default.fileExists(atPath: log.path) ? log : directory)
  }

  /// 只测量当前页，按屏幕可用空间限制窗口高度。切页和异步状态变化时尽量固定窗口顶部。
  func resizeToFitContents() {
    guard isViewLoaded, let window = view.window,
      let scroll = tabs.selectedTabViewItem?.view as? NSScrollView,
      let document = scroll.documentView,
      let screen = window.screen ?? NSScreen.main else { return }
    view.layoutSubtreeIfNeeded()
    let visible = screen.visibleFrame.insetBy(dx: 0, dy: 20)
    let extra = window.frame.height - scroll.frame.height
    let height = min(visible.height, min(620, ceil(document.frame.height)) + extra)
    var frame = window.frame
    guard height > extra, abs(frame.height - height) > 0.5 else { return }
    frame.origin.y = max(visible.minY, min(frame.maxY, visible.maxY) - height)
    frame.size.height = height
    window.setFrame(frame, display: window.isVisible)
  }

  /// Presents actionable greeting errors while retaining the shared settings window and its focus.
  private func applyGreetingChange(_ change: () throws -> Void) {
    do {
      try change()
      errorLabel.stringValue = ""
      errorLabel.isHidden = true
    } catch {
      errorLabel.stringValue = error.localizedDescription
      errorLabel.isHidden = false
    }
    renderGreeting()
  }

  /// Applies the opt-in or stops active local execution when the user disables the switch.
  @objc private func greetingSwitchChanged() {
    let enabled = greetingSwitch.state == .on
    applyGreetingChange { try store.setResetGreetingsEnabled(enabled) }
  }

  /// Submits only after the user explicitly clicks the test button, even with automation disabled.
  @objc private func testGreetingClicked() {
    applyGreetingChange { try store.sendResetGreetingTest() }
  }

  /// Opens local diagnostics in the user's default file viewer without activating a Codex chat.
  @objc private func greetingLogClicked() {
    let fileManager = FileManager.default
    let directory = fileManager.homeDirectoryForCurrentUser
      .appendingPathComponent("Library/Logs/CodexQuota", isDirectory: true)
    let log = directory.appendingPathComponent("rpc.log")
    NSWorkspace.shared.open(fileManager.fileExists(atPath: log.path) ? log : directory)
  }

  /// Resumes future detection after the user has inspected a possibly submitted greeting.
  @objc private func reviewGreetingClicked() {
    applyGreetingChange { try store.acknowledgeResetGreetingReview() }
  }

  /// Populates one independent style selector with stable raw values and an accessible window label.
  /// Both selectors share the same action; sender identity determines which quota preference is saved.
  private func configureQuotaStylePopup(_ popup: NSPopUpButton, label: String) {
    for style in MenuBarQuotaDisplayStyle.allCases {
      popup.addItem(withTitle: style.displayName)
      popup.lastItem?.representedObject = style.rawValue
    }
    popup.target = self
    popup.action = #selector(quotaStyleChanged(_:))
    popup.setAccessibilityLabel(label)
  }

  /// Configures an integer-only text field with bounds and Return-key action.
  private func configureNumberField(
    _ field: NSTextField,
    minimum: Int,
    maximum: Int,
    action: Selector
  ) {
    let formatter = NumberFormatter()
    formatter.numberStyle = .none
    formatter.minimum = NSNumber(value: minimum)
    formatter.maximum = NSNumber(value: maximum)
    formatter.allowsFloats = false
    field.formatter = formatter
    field.alignment = .right
    field.font = .monospacedDigitSystemFont(ofSize: 12, weight: .regular)
    field.delegate = self
    field.target = self
    field.action = action
  }

  /// Configures one bounded numeric stepper and its immediate-save action.
  private func configureStepper(
    _ stepper: NSStepper,
    minimum: Double,
    maximum: Double,
    increment: Double,
    action: Selector
  ) {
    stepper.minValue = minimum
    stepper.maxValue = maximum
    stepper.increment = increment
    stepper.valueWraps = false
    stepper.target = self
    stepper.action = action
  }

  /// 用 title 标记工具栏标签，symbol 指定系统图标，sections 按阅读顺序排列在独立的滚动区域内。
  private func addPage(_ title: String, symbol: String, sections: [NSView]) {
    let scroll = NSScrollView(frame: view.bounds)
    scroll.drawsBackground = false
    scroll.hasVerticalScroller = true
    scroll.autohidesScrollers = true
    scroll.hasHorizontalScroller = false
    let document = SettingsContentView()
    document.translatesAutoresizingMaskIntoConstraints = false
    scroll.documentView = document
    let stack = NSStackView(views: sections)
    stack.orientation = .vertical
    stack.alignment = .leading
    stack.spacing = 20
    stack.setContentHuggingPriority(.required, for: .vertical)
    stack.translatesAutoresizingMaskIntoConstraints = false
    document.addSubview(stack)
    NSLayoutConstraint.activate([
      document.widthAnchor.constraint(equalTo: scroll.contentView.widthAnchor),
      stack.topAnchor.constraint(equalTo: document.topAnchor, constant: 12),
      stack.leadingAnchor.constraint(equalTo: document.leadingAnchor, constant: 24),
      stack.trailingAnchor.constraint(equalTo: document.trailingAnchor, constant: -24),
      stack.bottomAnchor.constraint(equalTo: document.bottomAnchor, constant: -24),
    ])
    for section in sections {
      section.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
    }
    let tab = NSTabViewItem(identifier: title)
    tab.label = title
    tab.image = NSImage(systemSymbolName: symbol, accessibilityDescription: title)
    tab.view = scroll
    tabs.addTabViewItem(tab)
  }

  /// 为 title 指定的设置组排列标题和内容。action 是可选的右侧操作按钮，rows 保留原有控件和事件绑定。
  private func section(_ title: String, action: NSButton? = nil, rows: [NSView]) -> NSView {
    let heading = NSTextField(labelWithString: title)
    heading.font = .systemFont(ofSize: 13, weight: .semibold)
    let header = NSStackView(views: [heading, NSView()])
    header.alignment = .centerY
    if let action { header.addArrangedSubview(action) }
    let body = SettingsGroupView()
    body.orientation = .vertical
    body.alignment = .leading
    body.spacing = 10
    body.edgeInsets = NSEdgeInsets(top: 14, left: 16, bottom: 14, right: 16)
    body.detachesHiddenViews = true
    for row in rows {
      body.addArrangedSubview(row)
      row.widthAnchor.constraint(equalTo: body.widthAnchor, constant: -32).isActive = true
    }
    let group = NSStackView(views: [header, body])
    group.orientation = .vertical
    group.alignment = .leading
    group.spacing = 8
    header.widthAnchor.constraint(equalTo: group.widthAnchor).isActive = true
    body.widthAnchor.constraint(equalTo: group.widthAnchor).isActive = true
    return group
  }

  /// 控件左侧的名称使用主文字颜色，与下方说明和状态信息区分。
  private func settingLabel(_ text: String) -> NSTextField {
    let label = NSTextField(labelWithString: text)
    label.font = .systemFont(ofSize: 13)
    label.textColor = .labelColor
    return label
  }

  /// 将默认值文案 label 与对应操作 resetButton 放在同一行，按钮靠右对齐。
  private func defaultWindowRow(_ label: NSTextField, resetButton: NSButton) -> NSStackView {
    let row = NSStackView(views: [label, NSView(), resetButton])
    row.orientation = .horizontal
    row.alignment = .centerY
    row.spacing = 8
    return row
  }

  /// Creates a right-aligned horizontal control group for one settings row.
  private func trailingControls(_ controls: [NSView]) -> NSStackView {
    let spacer = NSView()
    spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
    let stack = NSStackView(views: [spacer] + controls)
    stack.orientation = .horizontal
    stack.alignment = .centerY
    stack.spacing = 8
    return stack
  }

  /// Creates a right-aligned field, stepper, and unit group for numeric settings.
  private func numericControls(
    field: NSTextField,
    stepper: NSStepper,
    unit: String
  ) -> NSStackView {
    let unitLabel = settingLabel(unit)
    // 秒和分钟统一预留两个汉字的空间，让两行输入框及步进按钮垂直对齐。
    unitLabel.widthAnchor.constraint(equalToConstant: 26).isActive = true
    return trailingControls([field, stepper, unitLabel])
  }

  /// Groups one independent reminder switch with an integer-hour field and one-hour stepper.
  private func creditReminderControls(
    toggle: NSSwitch,
    field: NSTextField,
    stepper: NSStepper
  ) -> NSStackView {
    let prefix = settingLabel("提前")
    let unit = settingLabel("小时")
    return trailingControls([prefix, field, stepper, unit, toggle])
  }

  /// Creates a two-column settings grid with stable row and column spacing.
  private func settingsGrid(rows: [[NSView]]) -> NSGridView {
    let grid = NSGridView(views: rows)
    grid.yPlacement = .center
    grid.rowAlignment = .none
    grid.rowSpacing = 14
    grid.columnSpacing = 20
    grid.column(at: 0).xPlacement = .leading
    grid.column(at: 1).xPlacement = .fill
    return grid
  }

  /// 按设置页创建顺序返回工具栏 toolbar 的初始标签，避免导航和页面维护两套顺序。
  func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
    tabs.tabViewItems.map { NSToolbarItem.Identifier($0.label) }
  }

  /// 工具栏 toolbar 只提供已经创建的设置页，不引入额外操作。
  func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
    toolbarDefaultItemIdentifiers(toolbar)
  }

  /// 让工具栏 toolbar 中的每个标签都能用系统选中样式标出当前页。
  func toolbarSelectableItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
    toolbarDefaultItemIdentifiers(toolbar)
  }

  /// 为 toolbar 创建 identifier 对应的标签。插入与预览时使用相同图文，只有实际插入时才绑定切页操作。
  func toolbar(
    _ toolbar: NSToolbar, itemForItemIdentifier identifier: NSToolbarItem.Identifier,
    willBeInsertedIntoToolbar inserted: Bool
  ) -> NSToolbarItem? {
    guard let tab = tabs.tabViewItems.first(where: { $0.label == identifier.rawValue }) else { return nil }
    let item = NSToolbarItem(itemIdentifier: identifier)
    item.label = tab.label
    item.image = tab.image
    if inserted {
      item.target = self
      item.action = #selector(selectPage(_:))
    }
    return item
  }

  /// 根据工具栏按钮 sender 切换到已有页面。输入框沿用原本的结束编辑处理，不主动保存或刷新设置。
  @objc private func selectPage(_ sender: NSToolbarItem) {
    guard let current = tabs.selectedTabViewItem, current.label != sender.itemIdentifier.rawValue else { return }
    guard view.window?.makeFirstResponder(nil) != false else {
      sender.toolbar?.selectedItemIdentifier = NSToolbarItem.Identifier(current.label)
      return
    }
    tabs.selectTabViewItem(withIdentifier: sender.itemIdentifier.rawValue)
  }

  /// 从菜单栏详情进入 Agent Plan 页，不保存或变更任何模型设置。
  func selectAgentPlanPage() {
    _ = view
    guard view.window?.makeFirstResponder(nil) != false else { return }
    tabs.selectTabViewItem(withIdentifier: "Agent Plan")
  }

  /// 标签容器 tabView 切换到 item 时同步工具栏选中态和窗口尺寸，也覆盖键盘切页。
  func tabView(_ tabView: NSTabView, didSelect item: NSTabViewItem?) {
    guard let item else { return }
    view.window?.toolbar?.selectedItemIdentifier = NSToolbarItem.Identifier(item.label)
    resizeToFitContents()
  }

  /// Persists the quota field through the store's request-protection bounds.
  private func commitQuotaInterval() {
    store.setRefreshInterval(seconds: quotaIntervalField.integerValue)
    render()
  }

  /// Persists the reset-credit field through the store's process-protection bounds.
  private func commitCreditsInterval() {
    store.setCreditsRefreshInterval(minutes: creditsIntervalField.integerValue)
    render()
  }

  /// Commits only the edited reminder value, preserving the other field's focus and saved history.
  private func commitCreditReminderHours(_ field: NSTextField) {
    let slot: ResetCreditReminderSlot = field === firstCreditReminderField ? .first : .second
    store.setCreditExpiryReminderHours(field.integerValue, for: slot)
    let hours = store.creditExpiryReminderSettings(for: slot).hours
    field.integerValue = hours
    let stepper = slot == .first ? firstCreditReminderStepper : secondCreditReminderStepper
    stepper.integerValue = hours
  }

  /// Saves the master preference while keeping system authorization feedback separate from opt-in.
  @objc private func creditExpirySwitchChanged() {
    let enabled = creditExpirySwitch.state == .on
    store.setCreditExpiryNotificationsEnabled(enabled) { [weak self] _ in
      self?.renderNotifications()
    }
  }

  /// Saves an independent reminder switch without sending or forgetting a prior accepted alert.
  @objc private func creditReminderSwitchChanged(_ sender: NSSwitch) {
    let slot: ResetCreditReminderSlot = sender === firstCreditReminderSwitch ? .first : .second
    store.setCreditExpiryReminderEnabled(sender.state == .on, for: slot)
  }

  /// Handles Return in either integer-only expiry reminder hour field.
  @objc private func creditReminderHoursCommitted(_ sender: NSTextField) {
    commitCreditReminderHours(sender)
  }

  /// Applies an exact one-hour stepper change to the associated persisted reminder preference.
  @objc private func creditReminderStepperChanged(_ sender: NSStepper) {
    let field = sender === firstCreditReminderStepper
      ? firstCreditReminderField : secondCreditReminderField
    field.integerValue = sender.integerValue
    commitCreditReminderHours(field)
  }

  /// Applies the native login-item switch and surfaces any registration failure.
  @objc private func launchSwitchChanged() {
    do {
      try launchAtLogin.setEnabled(launchSwitch.state == .on)
      errorLabel.stringValue = ""
      errorLabel.isHidden = true
    } catch {
      errorLabel.stringValue = "无法更新开机启动设置"
      errorLabel.isHidden = false
    }
    render()
  }

  /// Opens the macOS Login Items page for an approval-required registration.
  @objc private func openSystemSettingsClicked() {
    launchAtLogin.openSystemSettings()
  }

  /// Applies the explicit notification opt-in and reflects any denied system permission.
  @objc private func notificationSwitchChanged() {
    let requestedValue = notificationSwitch.state == .on
    notificationSwitch.isEnabled = false
    store.setResetNotificationsEnabled(requestedValue) { [weak self] effectiveValue in
      guard let self else {
        return
      }
      if requestedValue && !effectiveValue
        && self.store.resetNotificationAuthorizationState != .denied
      {
        self.errorLabel.stringValue = "无法开启额度重置通知"
        self.errorLabel.isHidden = false
      } else {
        self.errorLabel.stringValue = ""
        self.errorLabel.isHidden = true
      }
      self.render()
    }
  }

  /// Opens macOS notification settings so denied permission can be restored.
  @objc private func openNotificationSettingsClicked() {
    store.openResetNotificationSystemSettings()
  }

  /// Applies the selected menu-bar font size immediately.
  @objc private func fontSizeChanged() {
    guard let size = fontSizePopup.selectedItem?.representedObject as? Int else {
      return
    }
    store.setMenuBarFontSize(size)
  }

  /// Persists the sending selector's style immediately while preserving the other quota's choice.
  @objc private func quotaStyleChanged(_ sender: NSPopUpButton) {
    guard let value = sender.selectedItem?.representedObject as? String,
      let style = MenuBarQuotaDisplayStyle(rawValue: value)
    else {
      return
    }
    let kind: QuotaKind
    if sender === fiveHourStylePopup {
      kind = .fiveHour
    } else if sender === sevenDayStylePopup {
      kind = .sevenDay
    } else {
      return
    }
    store.setMenuBarQuotaStyle(style, for: kind)
  }

  /// Applies the menu-bar quota color preference immediately without restarting the app.
  @objc private func menuBarColorSwitchChanged() {
    store.setMenuBarDynamicColorsEnabled(menuBarColorSwitch.state == .on)
  }

  /// 保存个人额度开关的当前状态；打开弹窗时使用新值，不改变公司额度的设置。
  @objc private func personalQuotaPopoverSwitchChanged() {
    store.showsPersonalQuotaInPopover = personalQuotaPopoverSwitch.state == .on
  }

  /// 保存公司 Agent Plan 开关的当前状态；打开弹窗时使用新值，不改变个人额度的设置。
  @objc private func agentPlanPopoverSwitchChanged() {
    store.showsAgentPlanInPopover = agentPlanPopoverSwitch.state == .on
  }

  /// Applies and persists the selected secondary-row time format for both quota columns immediately.
  @objc private func menuBarTimeModeChanged() {
    guard let value = menuBarTimePopup.selectedItem?.representedObject as? String,
      let mode = MenuBarTimeDisplayMode(rawValue: value)
    else {
      return
    }
    store.setMenuBarTimeDisplayMode(mode)
  }

  /// Handles Return in the quota interval field.
  @objc private func quotaIntervalCommitted() {
    commitQuotaInterval()
  }

  /// Handles Return in the reset-credit interval field.
  @objc private func creditsIntervalCommitted() {
    commitCreditsInterval()
  }

  /// Synchronizes and persists a quota stepper change.
  @objc private func quotaStepperChanged() {
    quotaIntervalField.integerValue = quotaIntervalStepper.integerValue
    commitQuotaInterval()
  }

  /// Synchronizes and persists a reset-credit stepper change.
  @objc private func creditsStepperChanged() {
    creditsIntervalField.integerValue = creditsIntervalStepper.integerValue
    commitCreditsInterval()
  }
}

/// 用系统外观下的轻量底色和细边框区分相关设置，不改变原生控件的交互。
private final class SettingsGroupView: NSStackView {
  /// 在 dirtyRect 指定的重绘区域内绘制圆角底色，随窗口的深浅外观调整对比度。
  override func draw(_ dirtyRect: NSRect) {
    let dark = effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
    let path = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5), xRadius: 10, yRadius: 10)
    NSColor.white.withAlphaComponent(dark ? 0.055 : 0.65).setFill()
    path.fill()
    NSColor.labelColor.withAlphaComponent(0.09).setStroke()
    path.stroke()
    super.draw(dirtyRect)
  }
}

/// 每个设置页有独立的滚动文档，从顶部开始排列分组。
private final class SettingsContentView: NSView {
  /// Uses a top-left origin so initial scrolling and expanding status rows preserve reading order.
  override var isFlipped: Bool { true }
}

/// 外部模型列表中的原生行视图，左侧提供勾选框，右侧展示名称和模型 ID。
private final class ExternalModelRowView: NSTableCellView {
  /// 用户切换勾选框时回调目标可见性，由设置页更新草稿并刷新保存状态。
  var onVisibilityChanged: ((Bool) -> Void)?
  /// 左侧勾选框，控制模型是否写入 Codex 模型选择器的可见列表。
  private let checkbox = NSButton(checkboxWithTitle: "", target: nil, action: nil)
  /// 主标题，展示模型在 Codex 中的显示名称。
  private let nameLabel = NSTextField(labelWithString: "")
  /// 副标题，展示用于覆盖匹配和排错的模型唯一标识。
  private let slugLabel = NSTextField(labelWithString: "")

  /// 构建固定布局的勾选框和两行文字，内部控件通过 Auto Layout 跟随行宽调整。
  init() {
    super.init(frame: .zero)
    checkbox.target = self
    checkbox.action = #selector(visibilityChanged)
    checkbox.setAccessibilityLabel("在 Codex 中显示")
    nameLabel.font = .systemFont(ofSize: 13, weight: .medium)
    nameLabel.lineBreakMode = .byTruncatingTail
    nameLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
    slugLabel.font = .monospacedSystemFont(ofSize: 11, weight: .regular)
    slugLabel.textColor = .secondaryLabelColor
    slugLabel.lineBreakMode = .byTruncatingTail
    slugLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
    let labels = NSStackView(views: [nameLabel, slugLabel])
    labels.orientation = .vertical
    labels.alignment = .leading
    labels.spacing = 2
    labels.translatesAutoresizingMaskIntoConstraints = false
    checkbox.translatesAutoresizingMaskIntoConstraints = false
    addSubview(checkbox)
    addSubview(labels)
    NSLayoutConstraint.activate([
      checkbox.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 4),
      checkbox.centerYAnchor.constraint(equalTo: centerYAnchor),
      labels.leadingAnchor.constraint(equalTo: checkbox.trailingAnchor, constant: 8),
      labels.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -4),
      labels.centerYAnchor.constraint(equalTo: centerYAnchor),
    ])
  }

  /// 禁止从归档界面创建该行视图，确保所有控件和约束由代码统一生成。
  required init?(coder: NSCoder) {
    fatalError("init(coder:) is not supported")
  }

  /// 更新一行显示的模型信息和可编辑状态，并绑定本次行对象的勾选回调。
  /// - Parameters:
  ///   - model: 要显示的模型名称、唯一标识和当前勾选状态。
  ///   - isEnabled: 是否允许用户切换勾选框；保存中、非 Agent Plan 或目录冲突时为 false。
  ///   - onVisibilityChanged: 勾选状态改变后的回调，参数是用户期望的新可见性。
  func update(
    model: AgentPlanCatalogModel,
    isEnabled: Bool,
    onVisibilityChanged: @escaping (Bool) -> Void
  ) {
    checkbox.state = model.isVisible ? .on : .off
    checkbox.isEnabled = isEnabled
    nameLabel.stringValue = model.name
    slugLabel.stringValue = model.slug
    toolTip = "\(model.name) (\(model.slug))"
    checkbox.setAccessibilityLabel("在 Codex 中显示 \(model.name)")
    self.onVisibilityChanged = onVisibilityChanged
  }

  /// 将勾选框的当前状态转交给当前行绑定的模型回调，避免跨行复用造成错位。
  @objc private func visibilityChanged() {
    onVisibilityChanged?(checkbox.state == .on)
  }
}

/// Compact native two-column card/time row without a scheduling toggle.
/// One retained instance owns each card's editor so unrelated async feedback preserves typed dates.
private final class ResetCreditTimeRowView: NSView {
  /// Callback saves the edited instant for this row's captured account/card; false restores saved time.
  var onTimeChanged: ((Date) -> Bool)?
  /// Explicit parent-width constraint is replaced when sorted rows are removed and reinserted.
  var stackWidthConstraint: NSLayoutConstraint?
  /// Service title plus ID suffix identifies cards with equal titles.
  private let titleLabel = NSTextField(labelWithString: "")
  /// Compact local expiry and optional reconciliation/stale-data feedback.
  private let detailLabel = NSTextField(wrappingLabelWithString: "")
  /// Native absolute date/minute editor saves only when editing ends or the stepper commits.
  private let picker = NSDatePicker()
  /// Missing-expiry cards retain their row with a plain unavailable-time label.
  private let unavailableLabel = NSTextField(labelWithString: "无法设置")
  /// Latest persisted time remains available to restore an authentication or save failure.
  private var savedTime: Date?
  /// Prevents synchronous re-rendering from replacing the date while its save action is active.
  private var isCommitting = false

  /// Builds a 210-point native date control alongside flexible, truncating card metadata.
  init() {
    super.init(frame: .zero)
    translatesAutoresizingMaskIntoConstraints = false
    titleLabel.font = .systemFont(ofSize: 12, weight: .medium)
    titleLabel.lineBreakMode = .byTruncatingTail
    titleLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
    detailLabel.font = .systemFont(ofSize: 11)
    detailLabel.textColor = .secondaryLabelColor
    detailLabel.maximumNumberOfLines = 2
    detailLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
    let metadata = NSStackView(views: [titleLabel, detailLabel])
    metadata.orientation = .vertical
    metadata.alignment = .leading
    metadata.spacing = 3
    metadata.translatesAutoresizingMaskIntoConstraints = false
    picker.datePickerStyle = .textFieldAndStepper
    picker.datePickerMode = .single
    picker.datePickerElements = [.yearMonthDay, .hourMinute]
    picker.isContinuous = false
    picker.cell?.sendsActionOnEndEditing = true
    picker.target = self
    picker.action = #selector(timeChanged)
    picker.translatesAutoresizingMaskIntoConstraints = false
    unavailableLabel.font = .systemFont(ofSize: 11)
    unavailableLabel.textColor = .secondaryLabelColor
    unavailableLabel.translatesAutoresizingMaskIntoConstraints = false
    addSubview(metadata)
    addSubview(picker)
    addSubview(unavailableLabel)
    NSLayoutConstraint.activate([
      metadata.leadingAnchor.constraint(equalTo: leadingAnchor),
      metadata.topAnchor.constraint(equalTo: topAnchor, constant: 6),
      metadata.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -6),
      metadata.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -220),
      titleLabel.widthAnchor.constraint(equalTo: metadata.widthAnchor),
      detailLabel.widthAnchor.constraint(equalTo: metadata.widthAnchor),
      picker.trailingAnchor.constraint(equalTo: trailingAnchor),
      picker.widthAnchor.constraint(equalToConstant: 210),
      picker.centerYAnchor.constraint(equalTo: centerYAnchor),
      unavailableLabel.trailingAnchor.constraint(equalTo: trailingAnchor),
      unavailableLabel.centerYAnchor.constraint(equalTo: centerYAnchor),
      heightAnchor.constraint(greaterThanOrEqualToConstant: 48),
    ])
    setContentHuggingPriority(.required, for: .vertical)
  }

  /// Programmatic rows are never constructed from an archived interface.
  required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

  /// Updates service metadata and saved state while leaving an active native date edit intact.
  func update(_ row: ResetCreditUseRow) {
    titleLabel.stringValue = "\(row.title) · …\(row.creditID.suffix(6))"
    detailLabel.stringValue = DisplayFormatter.creditExpiry(row.expiresAt)
      + (row.statusText.isEmpty ? "" : "\n\(row.statusText)")
    toolTip = "\(row.title)\n到期：\(DisplayFormatter.exact(row.expiresAt))\nID：\(row.creditID)"
    savedTime = row.useAt
    picker.isHidden = row.useAt == nil
    unavailableLabel.isHidden = row.useAt != nil
    picker.isEnabled = row.canEdit
    picker.setAccessibilityLabel("\(row.title) 自动使用时间")
    picker.toolTip = "编辑完成后自动保存；必须早于到期时间，随重置卡刷新执行。"
    if let time = row.useAt, picker.currentEditor() == nil, !isCommitting {
      picker.dateValue = time
    }
  }

  /// Saves one completed time edit and restores the last persisted value after any failure.
  @objc private func timeChanged() {
    guard !isCommitting, picker.isEnabled, let savedTime, picker.dateValue != savedTime else { return }
    isCommitting = true
    defer { isCommitting = false }
    let date = picker.dateValue
    if onTimeChanged?(date) != true {
      picker.dateValue = self.savedTime ?? savedTime
    }
  }
}
