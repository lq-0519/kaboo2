import Foundation

/// Coordinates independent lightweight quota and low-frequency reset-credit refresh loops.
final class CodexQuotaStore {
  /// 观察本机 Codex 配置和会话活动，用于菜单栏展示和个人自动问候。
  let provider = CodexProviderCoordinator()
  /// 独立的公司额度查询，个人登录失败时仍可继续执行。
  private let planService = AgentPlanService()
  /// 在同一后台队列中顺序完成席位、余额、日用量和小时用量查询。
  private let planQueue = DispatchQueue(label: "com.local.CodexQuota.plan", qos: .utility)
  /// 公司额度刷新不受个人订阅定时器影响。
  private var planTimer: Timer?
  /// 定时、手动和唤醒刷新共享同一个请求标记。
  private var planLoading = false
  /// 小时窗口在查询期间改变时，等本轮返回后再按新窗口补查一次。
  private var planRefreshPending = false
  /// 公司当前月度基础额度及可选加量包。
  private(set) var planBalance: AgentPlanBalance?
  /// 公司最近七个北京时间自然日的用量。
  private(set) var planTrend: AgentPlanTrend?
  /// 公司最近一次成功获取的小时用量，弹窗根据当前整点截取最近 N 小时。
  private(set) var planHourlyUsage: AgentPlanHourlyUsage?
  /// 仅在公司额度区域展示的查询错误。
  private(set) var planError: String?
  /// 专用后台队列，避免本机会话扫描阻塞 USD 查询或弹窗布局。
  private let planLocalQueue = DispatchQueue(label: "com.local.CodexQuota.plan-local", qos: .utility)
  /// 只在 planLocalQueue 上访问，保存会话日志的增量读入位置。
  private let planLocalService = AgentPlanLocalStatsService()
  /// 最近确认的本机统计；更新失败时仍保留上次成功值。
  private(set) var planLocalSnapshot: AgentPlanLocalSnapshot?
  /// 正在读本机日志时合并重复触发，不影响菜单栏余额刷新。
  private(set) var planLocalLoading = false
  /// 本机数据读取错误，不与席位余额的错误混用。
  private(set) var planLocalError: String?
  /// 只更新设置中的联动提示，保留输入中的窗口数字。
  var onProviderChange: (() -> Void)?
  /// 保存公司菜单栏显示的单位；没有有效偏好时保留原有的双行显示，改动仅触发重绘。
  var planMenuBarUnit: AgentPlanMenuBarUnit {
    get {
      let stored = UserDefaults.standard.string(forKey: "agentPlan.menuBarUnit")
      return stored.flatMap(AgentPlanMenuBarUnit.init(rawValue:)) ?? .both
    }
    set {
      UserDefaults.standard.set(newValue.rawValue, forKey: "agentPlan.menuBarUnit")
      onChange?()
    }
  }
  /// 公司余额和百分比支持 9 至 16 磅，每 0.5 磅一档。
  static let planMenuBarFontSizes = (18...32).map { Double($0) / 2 }

  /// 今日已用 USD 支持更小的字号，给双单位模式留出预算差额的空间。
  static let planTodayUSDFontSizes = (14...32).map { Double($0) / 2 }

  /// 保存公司余额和百分比的菜单栏字号；空值沿用默认值，修改后立即重绘。
  var planMenuBarFontSize: Double? {
    get {
      let stored = UserDefaults.standard.double(forKey: Self.planMenuBarFontSizeKey)
      return Self.planMenuBarFontSizes.contains(stored) ? stored : nil
    }
    set {
      if let newValue, Self.planMenuBarFontSizes.contains(newValue) {
        UserDefaults.standard.set(newValue, forKey: Self.planMenuBarFontSizeKey)
      } else {
        UserDefaults.standard.removeObject(forKey: Self.planMenuBarFontSizeKey)
      }
      onChange?()
    }
  }
  /// 单独保存今日已用 USD 的菜单栏字号；空值按单位数选默认值，不读取余额字号。
  var planTodayUSDFontSize: Double? {
    get {
      let stored = UserDefaults.standard.double(forKey: Self.planTodayUSDFontSizeKey)
      return Self.planTodayUSDFontSizes.contains(stored) ? stored : nil
    }
    set {
      if let newValue, Self.planTodayUSDFontSizes.contains(newValue) {
        UserDefaults.standard.set(newValue, forKey: Self.planTodayUSDFontSizeKey)
      } else {
        UserDefaults.standard.removeObject(forKey: Self.planTodayUSDFontSizeKey)
      }
      onChange?()
    }
  }
  /// 两种单位同时显示时，沿用已保存的上下顺序；默认美元在上。
  var planPercentFirst: Bool {
    get { UserDefaults.standard.bool(forKey: "agentPlan.percent") }
    set {
      UserDefaults.standard.set(newValue, forKey: "agentPlan.percent")
      onChange?()
    }
  }
  /// 是否在 Agent Plan 菜单栏余额左侧显示今日已用。默认关闭；保存后仅重绘，不触发查询。
  var planShowsTodayUsage: Bool {
    get { UserDefaults.standard.bool(forKey: "agentPlan.showTodayUsage") }
    set {
      UserDefaults.standard.set(newValue, forKey: "agentPlan.showTodayUsage")
      onChange?()
    }
  }
  /// 是否把超预算的今日 USD 金额标红，默认关闭；不影响日图和菜单栏差额的颜色。
  var planHighlightsOverspend: Bool {
    get { UserDefaults.standard.bool(forKey: "agentPlan.highlightOverspend") }
    set {
      UserDefaults.standard.set(newValue, forKey: "agentPlan.highlightOverspend")
      onChange?()
    }
  }
  /// 员工版查询间隔，初始为一分钟。
  var planInterval: Int {
    get { Self.clampInterval(UserDefaults.standard.object(forKey: "agentPlan.interval") as? Int ?? 60) }
    set {
      UserDefaults.standard.set(Self.clampInterval(newValue), forKey: "agentPlan.interval")
      schedulePlanTimer()
    }
  }

  /// 弹窗小时用量图使用的时间范围，默认最近 10 小时。
  var planHourlyRange: AgentPlanHourlyRange {
    get {
      let stored = UserDefaults.standard.object(forKey: Self.planHourlyHoursKey) as? Int
      return AgentPlanHourlyRange.closest(hours: stored ?? AgentPlanHourlyRange.tenHours.hours)
    }
    set {
      let previous = planHourlyRange
      UserDefaults.standard.set(newValue.hours, forKey: Self.planHourlyHoursKey)
      guard newValue != previous else { return }
      refreshForRangeChange()
    }
  }

  /// 当前小时窗口对应的整点数，供公司小时用量查询和图表使用。
  var planHourlyHours: Int { planHourlyRange.hours }

  /// 弹窗日用量图使用的时间范围，默认最近 7 天。
  var planDailyRange: AgentPlanDailyRange {
    get {
      let stored = UserDefaults.standard.object(forKey: Self.planDailyDaysKey) as? Int
      return AgentPlanDailyRange.closest(days: stored ?? AgentPlanDailyRange.week.days)
    }
    set {
      let previous = planDailyRange
      UserDefaults.standard.set(newValue.days, forKey: Self.planDailyDaysKey)
      guard newValue != previous else { return }
      refreshForRangeChange()
    }
  }

  /// 当前日窗口对应的自然日数。
  var planDailyDays: Int { planDailyRange.days }

  /// 图表范围变化后按新窗口重新查询公司额度，不改动本机详情使用的固定范围。
  private func refreshForRangeChange() {
    applyCachedPlanSnapshot()
    onChange?()
    if planLoading {
      planRefreshPending = true
    } else {
      refreshPlan()
    }
  }

  /// 范围切换时先用本地缓存构造当前窗口并立即重绘，网络刷新返回后再覆盖修正。
  /// - Parameter now: 计算北京时间窗口的基准时刻。
  private func applyCachedPlanSnapshot(now: Date = Date()) {
    let budgets = Dictionary(uniqueKeysWithValues: (planTrend?.days ?? []).compactMap { day in
      day.dailyBudget.map { (day.date, $0) }
    })
    if var cached = planService.cachedTrend(dayCount: planDailyDays, now: now) {
      for index in cached.days.indices where cached.days[index].dailyBudget == nil {
        cached.days[index].dailyBudget = budgets[cached.days[index].date]
      }
      planTrend = cached
    } else {
      planTrend = nil
    }
    planHourlyUsage = planService.cachedHourlyUsage(hourCount: planHourlyHours, now: now)
  }

  /// 是否在弹窗展示个人额度、用量趋势和重置卡。未保存时默认开启，修改后只重绘界面。
  var showsPersonalQuotaInPopover: Bool {
    get { UserDefaults.standard.object(forKey: "popover.showPersonalQuota") as? Bool ?? true }
    set {
      UserDefaults.standard.set(newValue, forKey: "popover.showPersonalQuota")
      onChange?()
    }
  }

  /// 是否在弹窗展示公司 Agent Plan。未保存时默认开启，修改后不改变菜单栏或查询周期。
  var showsAgentPlanInPopover: Bool {
    get { UserDefaults.standard.object(forKey: "popover.showAgentPlan") as? Bool ?? true }
    set {
      UserDefaults.standard.set(newValue, forKey: "popover.showAgentPlan")
      onChange?()
    }
  }

  /// Persisted key for the user-selected HTTPS refresh interval.
  private static let refreshIntervalKey = "quotaRefreshIntervalSeconds"

  /// 保存弹窗小时用量图使用的最近小时数。
  private static let planHourlyHoursKey = "agentPlan.hourlyHours"

  /// 保存弹窗日用量图使用的最近天数。
  private static let planDailyDaysKey = "agentPlan.dailyDays"

  /// Persisted key for the low-frequency reset-credit refresh interval.
  private static let creditsRefreshIntervalKey = "creditsRefreshIntervalMinutes"

  /// Persisted key for the menu-bar percentage font size.
  private static let menuBarFontSizeKey = "menuBarFontSize"

  /// 独立保存公司菜单栏字号，避免影响个人额度栏的字号设置。
  private static let planMenuBarFontSizeKey = "agentPlan.menuBarFontSize"

  /// 单独保存今日已用 USD 的字号，不覆盖余额和百分比的字号偏好。
  private static let planTodayUSDFontSizeKey = "agentPlan.todayUSDFontSize"

  /// Persisted key controlling quota-driven menu-bar text and pie colors.
  private static let menuBarDynamicColorsKey = "menuBarDynamicColorsEnabled"

  /// Persisted selection shared by both menu-bar time rows; absent or unknown values use countdown.
  private static let menuBarTimeDisplayModeKey = "menuBarTimeDisplayMode"

  /// Independent style preference for the five-hour quota; missing values preserve the percentage default.
  private static let fiveHourMenuBarStyleKey = "fiveHourMenuBarDisplayStyle"

  /// Independent style preference for the seven-day quota; missing values preserve the pie default.
  private static let sevenDayMenuBarStyleKey = "sevenDayMenuBarDisplayStyle"

  /// Minimum interval that protects the account endpoint from accidental request storms.
  private static let minimumRefreshInterval = 10

  /// Maximum interval accepted by the compact numeric control.
  private static let maximumRefreshInterval = 86_400

  /// Minimum reset-credit interval that avoids repeatedly launching App Server.
  private static let minimumCreditsRefreshInterval = 1

  /// Maximum reset-credit interval accepted by the settings control.
  private static let maximumCreditsRefreshInterval = 60

  /// Smallest menu-bar font size offered by the settings page.
  private static let minimumMenuBarFontSize = 13

  /// Largest menu-bar font size offered by the settings page.
  private static let maximumMenuBarFontSize = 15

  /// Local reader for Codex OAuth material.
  private let authStore = CodexAuthStore()

  /// Reusable HTTPS service for five-hour and seven-day quota windows.
  private let usageService = CodexUsageService()

  /// 由现有额度刷新驱动的本地趋势记录；弹窗只读取当前账号的内存数据。
  private let dailyQuotaUsageHistory = DailyQuotaUsageHistory()

  /// 最近一次额度查询所用的用户和工作区摘要，退出登录或无法识别用户时清空。
  private var dailyQuotaUsageAccountKey: String?

  /// One-shot App Server client used only on the reset-credit schedule.
  private let appServerClient = CodexAppServerClient()

  /// Account-scoped detector and macOS delivery coordinator for confirmed quota resets.
  private let notificationCoordinator = QuotaNotificationCoordinator()

  /// Refresh-only expiry reminders sharing the existing notification permissions and transport.
  private lazy var creditNotificationCoordinator = ResetCreditNotificationCoordinator(
    notifications: notificationCoordinator
  )

  /// Independent opt-in, cycle ledger and CLI sender for automatic reset greetings.
  private let greetingCoordinator = QuotaGreetingCoordinator()

  /// Always-enabled card times plus optional expiry lead, driven by successful credit refreshes.
  private let creditAutoUseCoordinator = ResetCreditAutoUseCoordinator()

  /// Serial queue that prevents overlapping Codex child processes.
  private let appServerQueue = DispatchQueue(
    label: "com.local.CodexQuota.app-server",
    qos: .utility
  )

  /// Timer driving the user-configurable lightweight HTTPS refresh.
  private var usageTimer: Timer?

  /// Timer driving the fixed five-minute reset-credit refresh.
  private var creditsTimer: Timer?

  /// Guards duplicate startup when AppKit delivers repeated activation callbacks.
  private var hasStarted = false

  /// Tracks an in-flight HTTPS operation for button state and request deduplication.
  private var usageRefreshInFlight = false

  /// Tracks an in-flight App Server operation for button state and process deduplication.
  private var creditsRefreshInFlight = false

  /// Queues a display-only refresh when consumption finishes during an already active query.
  private var postConsumptionRefreshPending = false

  /// Replays a settings display-only query after an older in-flight query finishes.
  private var settingsCreditsRefreshPending = false

  /// Requests a fresh quota query after an older in-flight HTTPS response finishes.
  private var postConsumptionUsageRefreshPending = false

  /// Prevents shutdown callbacks from scheduling new automatic work or background refreshes.
  private var isShuttingDown = false

  /// Latest successful subscription quota snapshot retained across transient errors.
  private(set) var quotaSnapshot: QuotaSnapshot?

  /// Latest successful reset-credit snapshot retained across transient errors.
  private(set) var creditsSnapshot: ResetCreditsSnapshot?

  /// Most recent quota error shown without discarding stale valid data.
  private(set) var quotaError: String?

  /// Most recent reset-credit error shown without discarding stale valid data.
  private(set) var creditsError: String?

  /// Main-thread callback used by both status-item and popover rendering.
  var onChange: (() -> Void)?

  /// Settings-only callback that updates delivery feedback without replacing an edited text field.
  var onGreetingChange: (() -> Void)?

  /// Settings-only callback updates automatic-use feedback without replacing the edited minute field.
  var onCreditAutoUseChange: (() -> Void)?

  /// Explicit opt-in; absent state defaults to off until the user enables it for the current login.
  var creditAutoUseEnabled: Bool { creditAutoUseCoordinator.isEnabled }

  /// Persisted integer-minute lead, independent of expiry reminder hour settings.
  var creditAutoUseLeadMinutes: Int { creditAutoUseCoordinator.leadMinutes }

  /// False when state storage is unsafe, another instance owns it, or shutdown has started.
  var creditAutoUseAvailable: Bool { creditAutoUseCoordinator.isAvailable }

  /// Current operation state and the latest confirmed card result for settings.
  var creditAutoUseStatus: String { creditAutoUseCoordinator.statusText }

  /// Sorted account-bound rows, with default/saved use times and pending-result feedback.
  var creditUseRows: [ResetCreditUseRow] { creditAutoUseCoordinator.cardRows }

  /// Explicit opt-in for sending a greeting after a confirmed quota-cycle change.
  var resetGreetingsEnabled: Bool { greetingCoordinator.isEnabled }

  /// A manual test must not overwrite a pending automatic job or an unreviewed execution.
  var canSendResetGreetingTest: Bool { greetingCoordinator.canSendTest }

  /// User-facing background state, measured usage and the most recent confirmed model response.
  var resetGreetingStatus: String {
    if resetGreetingsEnabled && !provider.allowsGreetings {
      return "个人自动问候已暂停，切回个人额度后恢复"
    }
    return greetingCoordinator.statusText
  }

  /// Indicates whether a manual or automatic CLI submission is executing.
  var isSendingGreeting: Bool { greetingCoordinator.isSending }

  /// Disables sender controls after a persistent-state or competing-instance failure.
  var resetGreetingsAvailable: Bool { greetingCoordinator.isAvailable }

  /// Exposes an uncertain prior submission for explicit acknowledgement in settings.
  var resetGreetingNeedsReview: Bool { greetingCoordinator.needsReview }

  /// Indicates whether either independent refresh path is currently active.
  var isRefreshing: Bool {
    usageRefreshInFlight || creditsRefreshInFlight || planLoading
  }

  /// Current persisted HTTPS refresh interval expressed in whole seconds.
  var refreshIntervalSeconds: Int {
    let stored = UserDefaults.standard.integer(forKey: Self.refreshIntervalKey)
    return Self.clampInterval(stored == 0 ? 60 : stored)
  }

  /// Current persisted reset-credit refresh interval expressed in whole minutes.
  var creditsRefreshIntervalMinutes: Int {
    let stored = UserDefaults.standard.integer(forKey: Self.creditsRefreshIntervalKey)
    return Self.clampCreditsInterval(stored == 0 ? 5 : stored)
  }

  /// Current persisted menu-bar font size expressed in whole points.
  var menuBarFontSize: Int {
    let stored = UserDefaults.standard.integer(forKey: Self.menuBarFontSizeKey)
    return Self.clampMenuBarFontSize(stored == 0 ? 14 : stored)
  }

  /// Indicates whether menu-bar quota values use remaining-percentage status colors.
  var menuBarDynamicColorsEnabled: Bool {
    let defaults = UserDefaults.standard
    guard defaults.object(forKey: Self.menuBarDynamicColorsKey) != nil else {
      return true
    }
    return defaults.bool(forKey: Self.menuBarDynamicColorsKey)
  }

  /// Current time-row preference, defaulting to countdown for existing installations or invalid values.
  var menuBarTimeDisplayMode: MenuBarTimeDisplayMode {
    let stored = UserDefaults.standard.string(forKey: Self.menuBarTimeDisplayModeKey)
    return stored.flatMap(MenuBarTimeDisplayMode.init(rawValue:)) ?? .countdown
  }

  /// Reads one quota's saved primary-row style without changing the other window's preference.
  /// Absent or unrecognized values preserve the original five-hour percentage and seven-day pie layout.
  func menuBarQuotaStyle(for kind: QuotaKind) -> MenuBarQuotaDisplayStyle {
    let stored = UserDefaults.standard.string(forKey: Self.menuBarQuotaStyleKey(for: kind))
    let defaultStyle: MenuBarQuotaDisplayStyle = kind == .fiveHour ? .percentage : .pie
    return stored.flatMap(MenuBarQuotaDisplayStyle.init(rawValue:)) ?? defaultStyle
  }

  /// Indicates whether quota reset alerts were explicitly enabled inside the app.
  var resetNotificationsEnabled: Bool {
    notificationCoordinator.isEnabled
  }

  /// Latest macOS notification permission state rendered by the settings window.
  var resetNotificationAuthorizationState: QuotaNotificationAuthorizationState {
    notificationCoordinator.authorizationState
  }

  /// Default-enabled expiry preference, independent of the quota-reset notification switch.
  var creditExpiryNotificationsEnabled: Bool { creditNotificationCoordinator.isEnabled }

  /// Settings-only callback that refreshes permission feedback without replacing edited hour fields.
  var onNotificationChange: (() -> Void)?

  /// Returns one reminder's persisted independent switch and positive whole-hour threshold.
  func creditExpiryReminderSettings(for slot: ResetCreditReminderSlot) -> ResetCreditReminderSettings {
    creditNotificationCoordinator.settings(for: slot)
  }

  /// Creates the store and forwards asynchronous permission changes to shared UI rendering.
  init() {
    provider.onChange = { [weak self] in
      self?.onChange?()
      self?.onProviderChange?()
      self?.onGreetingChange?()
    }
    notificationCoordinator.onAuthorizationStatusChange = { [weak self] in
      self?.onChange?()
      self?.onNotificationChange?()
    }
    greetingCoordinator.onChange = { [weak self] in
      self?.onChange?()
      self?.onGreetingChange?()
    }
    greetingCoordinator.onNeedsFreshSnapshot = { [weak self] in self?.refreshUsage() }
    creditAutoUseCoordinator.onChange = { [weak self] in self?.onCreditAutoUseChange?() }
    creditAutoUseCoordinator.onConsumed = { [weak self] in
      guard let self, !self.isShuttingDown else { return }
      if self.usageRefreshInFlight {
        self.postConsumptionUsageRefreshPending = true
      } else {
        self.refreshUsage()
      }
      if self.creditsRefreshInFlight {
        self.postConsumptionRefreshPending = true
      } else {
        self.refreshCredits(allowAutomaticUse: false)
      }
    }
  }

  /// Starts both refresh loops and performs the initial live queries immediately.
  func start() {
    guard !hasStarted else {
      return
    }
    hasStarted = true
    provider.start()
    schedulePlanTimer()
    notificationCoordinator.start()
    if creditNotificationCoordinator.isEnabled {
      notificationCoordinator.ensureAuthorization { _ in }
    }
    scheduleUsageTimer()
    scheduleCreditsTimer()
    refreshAll()
  }

  /// Refreshes quota and reset-credit data while each path independently deduplicates work.
  func refreshAll() {
    refreshPlan()
    refreshUsage()
    refreshCredits()
  }

  /// 按用户选择的秒数安排公司额度查询，重设间隔时移除旧计时器。
  private func schedulePlanTimer() {
    planTimer?.invalidate()
    planTimer = Timer.scheduledTimer(withTimeInterval: TimeInterval(planInterval), repeats: true) {
      [weak self] _ in self?.refreshPlan()
    }
    planTimer?.tolerance = 2
  }

  /// 同一席位沿用最近成功的余额、日用量和小时用量，单项查询失败不清空其他结果。
  private func refreshPlan() {
    guard !isShuttingDown, !planLoading else { return }
    planLoading = true
    onChange?()
    let service = planService
    let hourCount = planHourlyHours
    let dayCount = planDailyDays
    planQueue.async { [weak self] in
      let result = service.fetch(hourCount: hourCount, dayCount: dayCount)
      DispatchQueue.main.async {
        guard let self, !self.isShuttingDown else { return }
        if self.planHourlyHours != hourCount || self.planDailyDays != dayCount {
          self.planRefreshPending = true
        } else {
          (self.planBalance, self.planTrend, self.planHourlyUsage, self.planError) = result
        }
        self.planLoading = false
        self.onChange?()
        if self.planRefreshPending {
          self.planRefreshPending = false
          self.refreshPlan()
        }
      }
    }
  }

  /// 展开、重新打开或手动刷新本机详情时才查询，只发布到 Agent Plan 弹窗。
  func refreshPlanLocalStats() {
    guard !isShuttingDown, showsAgentPlanInPopover, !planLocalLoading else { return }
    let home = provider.config?.home ?? CodexTransportSettings().homeURL
    let service = planLocalService
    planLocalLoading = true
    planLocalError = nil
    onChange?()
    planLocalQueue.async { [weak self] in
      let result = Result { try service.fetch(home: home) }
      DispatchQueue.main.async {
        guard let self, !self.isShuttingDown else { return }
        self.planLocalLoading = false
        switch result {
        case .success(let snapshot): self.planLocalSnapshot = snapshot
        case .failure: self.planLocalError = "无法读取本机 Agent Plan 记录"
        }
        self.onChange?()
      }
    }
  }

  /// 打开弹窗前核对本机登录身份，切换账号后立即显示对应历史，无需额外发起额度请求。
  func refreshDailyQuotaUsageAccount() {
    let auth = try? authStore.load(includeQuotaHistoryIdentity: true)
    dailyQuotaUsageAccountKey = auth?.quotaHistoryAccountKey
  }

  /// 按本机日期返回当前账号最近七天的额度消耗，供弹窗区分无记录和已观测到的零消耗。
  func recentDailyQuotaUsage(now: Date = Date()) -> [DailyQuotaUsageDay] {
    dailyQuotaUsageHistory.recentDays(accountKey: dailyQuotaUsageAccountKey, now: now)
  }

  /// Refreshes reset credits on popover open only when the configured interval has elapsed.
  func refreshCreditsIfStale(now: Date = Date()) {
    guard let fetchedAt = creditsSnapshot?.fetchedAt else {
      refreshCredits()
      return
    }
    let interval = TimeInterval(creditsRefreshIntervalMinutes * 60)
    if now.timeIntervalSince(fetchedAt) >= interval {
      refreshCredits()
    }
  }

  /// Shows cached rows immediately on settings open, then obtains a display-only fresh card list.
  /// It initializes missing defaults but never evaluates consumption as a consequence of opening.
  func refreshCreditsForSettings() {
    guard !isShuttingDown else { return }
    if creditsRefreshInFlight {
      settingsCreditsRefreshPending = true
    } else {
      refreshCredits(allowAutomaticUse: false)
    }
  }

  /// Applies a new interval, persists the clamped value, and reschedules only HTTPS work.
  func setRefreshInterval(seconds: Int) {
    let clamped = Self.clampInterval(seconds)
    UserDefaults.standard.set(clamped, forKey: Self.refreshIntervalKey)
    scheduleUsageTimer()
    onChange?()
  }

  /// Persists a reset-credit interval and reschedules only the App Server timer.
  func setCreditsRefreshInterval(minutes: Int) {
    let clamped = Self.clampCreditsInterval(minutes)
    UserDefaults.standard.set(clamped, forKey: Self.creditsRefreshIntervalKey)
    scheduleCreditsTimer()
    onChange?()
  }

  /// Persists a menu-bar font size and immediately asks the status item to redraw.
  func setMenuBarFontSize(_ size: Int) {
    let clamped = Self.clampMenuBarFontSize(size)
    UserDefaults.standard.set(clamped, forKey: Self.menuBarFontSizeKey)
    onChange?()
  }

  /// Persists quota-driven menu-bar coloring and immediately redraws the status item.
  func setMenuBarDynamicColorsEnabled(_ enabled: Bool) {
    UserDefaults.standard.set(enabled, forKey: Self.menuBarDynamicColorsKey)
    onChange?()
  }

  /// Saves the chosen time meaning and immediately redraws both quota rows without fetching data.
  func setMenuBarTimeDisplayMode(_ mode: MenuBarTimeDisplayMode) {
    UserDefaults.standard.set(mode.rawValue, forKey: Self.menuBarTimeDisplayModeKey)
    onChange?()
  }

  /// Saves only the selected quota's primary-row style and immediately requests a local redraw.
  /// This display preference neither fetches quota data nor changes the refresh or reset-time schedules.
  func setMenuBarQuotaStyle(_ style: MenuBarQuotaDisplayStyle, for kind: QuotaKind) {
    UserDefaults.standard.set(style.rawValue, forKey: Self.menuBarQuotaStyleKey(for: kind))
    onChange?()
  }

  /// Applies an explicit reset-notification preference and returns the effective result.
  func setResetNotificationsEnabled(
    _ enabled: Bool,
    completion: @escaping (Bool) -> Void
  ) {
    notificationCoordinator.setEnabled(enabled) { [weak self] effectiveValue in
      self?.onChange?()
      completion(effectiveValue)
    }
  }

  /// Reloads notification authorization after System Settings may have changed it.
  func refreshResetNotificationAuthorizationStatus(
    completion: (() -> Void)? = nil
  ) {
    notificationCoordinator.refreshAuthorizationStatus(completion: completion)
  }

  /// Opens the app-specific macOS notification settings pane for denied permission.
  func openResetNotificationSystemSettings() {
    notificationCoordinator.openSystemSettings()
  }

  /// Saves the overall expiry preference and requests shared system permission when enabling it.
  /// Preference changes never check cached cards or fetch data; reminders wait for the next refresh.
  func setCreditExpiryNotificationsEnabled(
    _ enabled: Bool,
    completion: @escaping (Bool) -> Void
  ) {
    creditNotificationCoordinator.setEnabled(enabled)
    onNotificationChange?()
    guard enabled else {
      completion(false)
      return
    }
    notificationCoordinator.ensureAuthorization(completion: completion)
  }

  /// Saves one expiry reminder switch without clearing its per-card notification history.
  func setCreditExpiryReminderEnabled(_ enabled: Bool, for slot: ResetCreditReminderSlot) {
    creditNotificationCoordinator.setReminderEnabled(enabled, for: slot)
    onNotificationChange?()
  }

  /// Saves an integer-hour lead time applied only by the next successful reset-credit refresh.
  func setCreditExpiryReminderHours(_ hours: Int, for slot: ResetCreditReminderSlot) {
    creditNotificationCoordinator.setReminderHours(hours, for: slot)
  }

  /// Binds an explicit enable to the current login; no immediate check or consume is performed.
  func setCreditAutoUseEnabled(_ enabled: Bool) throws {
    let auth = enabled ? try authStore.load() : nil
    try creditAutoUseCoordinator.setEnabled(enabled, auth: auth)
  }

  /// Saves integer minutes for the next successful refresh without using stale cached cards.
  func setCreditAutoUseLeadMinutes(_ minutes: Int) throws {
    try creditAutoUseCoordinator.setLeadMinutes(minutes)
  }

  /// Saves one account/card's time without starting a query or an automatic use request.
  func setCreditUseTime(accountKey: String, creditID: String, at date: Date) throws {
    try creditAutoUseCoordinator.setCardUseTime(
      accountKey: accountKey, creditID: creditID, at: date, auth: authStore.load()
    )
  }

  /// Persists the greeting switch and seeds a fresh account-bound baseline after enabling it.
  func setResetGreetingsEnabled(_ enabled: Bool) throws {
    let auth: CodexAuth?
    if enabled { auth = try authStore.load() } else { auth = nil }
    try greetingCoordinator.setEnabled(enabled, auth: auth)
    if enabled { refreshUsage() }
  }

  /// Sends one explicitly requested test greeting independently of the automatic opt-in.
  func sendResetGreetingTest() throws {
    try greetingCoordinator.sendTest(auth: authStore.load())
  }

  /// Clears an inspected uncertain result and resumes from a fresh baseline without replaying it.
  func acknowledgeResetGreetingReview() throws {
    try greetingCoordinator.acknowledgeReview()
    if resetGreetingsEnabled { refreshUsage() }
  }

  /// Stops both refresh loops and automatic workers, retaining all ambiguous request identities.
  func shutdown() {
    isShuttingDown = true
    provider.stop()
    planTimer?.invalidate()
    usageTimer?.invalidate()
    creditsTimer?.invalidate()
    dailyQuotaUsageHistory.flush()
    creditAutoUseCoordinator.shutdown()
    greetingCoordinator.shutdown()
  }

  /// Performs one lightweight authenticated HTTPS fetch unless another is already active.
  private func refreshUsage() {
    guard !isShuttingDown, !usageRefreshInFlight else {
      return
    }
    let auth: CodexAuth
    do {
      auth = try authStore.load(includeQuotaHistoryIdentity: true)
    } catch {
      dailyQuotaUsageAccountKey = nil
      quotaError = message(for: error, fallback: "额度查询失败")
      onChange?()
      return
    }

    dailyQuotaUsageAccountKey = auth.quotaHistoryAccountKey
    usageRefreshInFlight = true
    onChange?()
    usageService.fetch(auth: auth) { [weak self] result in
      DispatchQueue.main.async {
        guard let self else {
          return
        }
        self.usageRefreshInFlight = false
        guard !self.isShuttingDown else { return }
        switch result {
        case .success(let snapshot):
          if let window = snapshot.sevenDay, let accountKey = auth.quotaHistoryAccountKey {
            self.dailyQuotaUsageHistory.observe(
              window: window,
              planType: snapshot.planType,
              accountKey: accountKey,
              fetchedAt: snapshot.fetchedAt
            )
          }
          self.notificationCoordinator.observe(
            snapshot: snapshot,
            accountID: auth.accountID
          )
          self.greetingCoordinator.observe(
            snapshot: snapshot, auth: auth, allowAutomatic: self.provider.allowsGreetings)
          self.quotaSnapshot = snapshot
          self.quotaError = nil
        case .failure(let error):
          self.quotaError = self.message(for: error, fallback: "额度查询失败")
        }
        self.onChange?()
        if self.postConsumptionUsageRefreshPending {
          self.postConsumptionUsageRefreshPending = false
          self.refreshUsage()
        }
      }
    }
  }

  /// Performs a low-frequency query and checks automation only after a successful fresh snapshot.
  /// Display-only post-consumption queries suppress automatic selection to avoid cascading cards.
  private func refreshCredits(allowAutomaticUse: Bool = true) {
    guard !isShuttingDown else { return }
    if creditsRefreshInFlight {
      return
    }
    let auth: CodexAuth
    do {
      auth = try authStore.load()
    } catch {
      creditsError = message(for: error, fallback: "重置卡查询失败")
      creditAutoUseCoordinator.reportRefreshFailure(error)
      onChange?()
      return
    }

    creditsRefreshInFlight = true
    onChange?()
    appServerQueue.async { [weak self] in
      guard let self else {
        return
      }
      let result: Result<ResetCreditsSnapshot, Error>
      // Bracket the existing query with local identity reads, retaining no ID-token bytes.
      // A login changed during the query cannot authorize editable times or consumption.
      let identityBeforeQuery = try? self.authStore.autoUseIdentity(for: auth)
      let queryIdentity: CodexAutoUseIdentity?
      do {
        result = .success(try self.appServerClient.readResetCredits(
          auth: auth, identity: identityBeforeQuery
        ))
        let identityAfterQuery = try? self.authStore.autoUseIdentity(for: auth)
        queryIdentity = identityBeforeQuery?.key == identityAfterQuery?.key
          && identityBeforeQuery?.authPath == identityAfterQuery?.authPath
          ? identityAfterQuery : nil
      } catch {
        result = .failure(error)
        queryIdentity = nil
      }
      DispatchQueue.main.async {
        self.creditsRefreshInFlight = false
        guard !self.isShuttingDown else { return }
        switch result {
        case .success(let snapshot):
          let currentIdentity = try? self.authStore.autoUseIdentity(for: auth)
          let verifiedIdentity = queryIdentity?.key == currentIdentity?.key
            && queryIdentity?.authPath == currentIdentity?.authPath ? queryIdentity : nil
          self.creditAutoUseCoordinator.updateCards(
            snapshot: snapshot, identity: verifiedIdentity
          )
          self.creditNotificationCoordinator.observe(
            snapshot: snapshot,
            accountID: auth.accountID,
            isCurrentAccount: { [weak self] in
              guard let self, let currentAuth = try? self.authStore.load() else { return false }
              return currentAuth.accountID == auth.accountID && currentAuth.authPath == auth.authPath
            }
          )
          self.creditsSnapshot = snapshot
          self.creditsError = nil
          if allowAutomaticUse, !self.postConsumptionRefreshPending {
            if verifiedIdentity != nil {
              self.creditAutoUseCoordinator.observe(
                snapshot: snapshot, auth: auth, client: self.appServerClient,
                queue: self.appServerQueue
              )
            } else {
              self.creditAutoUseCoordinator.reportRefreshFailure(
                CodexQuotaError.transport("无法核对刷新时的登录身份，等待后续重置卡刷新")
              )
            }
          }
        case .failure(let error):
          self.creditsError = self.message(for: error, fallback: "重置卡查询失败")
          self.creditAutoUseCoordinator.reportRefreshFailure(error)
        }
        self.onChange?()
        if self.postConsumptionRefreshPending || self.settingsCreditsRefreshPending {
          self.postConsumptionRefreshPending = false
          self.settingsCreditsRefreshPending = false
          self.refreshCredits(allowAutomaticUse: false)
        }
      }
    }
  }

  /// Replaces the HTTPS timer and grants tolerance so macOS can coalesce wakeups.
  private func scheduleUsageTimer() {
    usageTimer?.invalidate()
    let timer = Timer.scheduledTimer(
      withTimeInterval: TimeInterval(refreshIntervalSeconds),
      repeats: true
    ) { [weak self] _ in
      self?.refreshUsage()
    }
    timer.tolerance = min(5, TimeInterval(refreshIntervalSeconds) * 0.1)
    usageTimer = timer
  }

  /// Replaces the reset-credit timer with the user-selected low-frequency cadence.
  private func scheduleCreditsTimer() {
    creditsTimer?.invalidate()
    let interval = TimeInterval(creditsRefreshIntervalMinutes * 60)
    let timer = Timer.scheduledTimer(withTimeInterval: interval, repeats: true) {
      [weak self] _ in
      self?.refreshCredits()
    }
    timer.tolerance = min(30, interval * 0.05)
    creditsTimer = timer
  }

  /// Produces concise Chinese diagnostics while suppressing transport implementation details.
  private func message(for error: Error, fallback: String) -> String {
    if let localized = error as? LocalizedError,
      let description = localized.errorDescription,
      !description.isEmpty
    {
      return description
    }
    return fallback
  }

  /// Clamps persisted or typed intervals to the resource-protection bounds.
  private static func clampInterval(_ value: Int) -> Int {
    min(maximumRefreshInterval, max(minimumRefreshInterval, value))
  }

  /// Clamps reset-credit minutes to the process-friendly settings range.
  private static func clampCreditsInterval(_ value: Int) -> Int {
    min(
      maximumCreditsRefreshInterval,
      max(minimumCreditsRefreshInterval, value)
    )
  }

  /// Maps a quota window to its stable, independent preference key for both reads and writes.
  private static func menuBarQuotaStyleKey(for kind: QuotaKind) -> String {
    switch kind {
    case .fiveHour:
      return fiveHourMenuBarStyleKey
    case .sevenDay:
      return sevenDayMenuBarStyleKey
    }
  }

  /// Clamps menu-bar typography to the three sizes supported by the layout.
  private static func clampMenuBarFontSize(_ value: Int) -> Int {
    min(maximumMenuBarFontSize, max(minimumMenuBarFontSize, value))
  }
}
