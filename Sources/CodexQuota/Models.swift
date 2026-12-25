import Foundation

/// Describes the OAuth material read from Codex's local `auth.json` file.
struct CodexAuth {
  /// OAuth bearer used only for requests to the hard-coded ChatGPT host.
  let accessToken: String

  /// Workspace account identifier forwarded through the supported account headers.
  let accountID: String

  /// Absolute path of the Codex authentication file used to scope App Server.
  let authPath: String

  /// 由当前登录用户和工作区生成的额度历史摘要。未请求或缺少用户标识时为空。
  let quotaHistoryAccountKey: String?
}

/// Transient identity used only by opt-in credit consumption, without retaining an ID token.
struct CodexAutoUseIdentity {
  /// SHA-256 of the user subject and workspace; moving auth files must not reset card deduplication.
  let key: String

  /// Canonical login-file location bound to the opt-in separately from stable account/card history.
  let authPath: String

  /// Local login email checked against App Server's account before any consumption request.
  let email: String
}

/// Authoritative consume outcomes; unknown values must keep the original operation unresolved.
enum ResetCreditConsumeOutcome: String {
  /// The requested card reset the account's rate limits.
  case reset
  /// The backend confirms this card was redeemed already, including an idempotent replay.
  case alreadyRedeemed
  /// No eligible limits needed resetting; this attempt did not consume the card.
  case nothingToReset
  /// The requested card is unavailable and must not be selected again.
  case noCredit
}

/// Identifies one of the two rolling Codex subscription windows.
enum QuotaKind {
  /// Five-hour rolling usage window.
  case fiveHour

  /// Seven-day rolling usage window.
  case sevenDay

  /// Stable Chinese label displayed in the popover.
  var displayName: String {
    switch self {
    case .fiveHour:
      return "5 小时额度"
    case .sevenDay:
      return "7 天额度"
    }
  }
}

/// Selects how the primary menu-bar row represents the remaining amount of one quota window.
/// Each window persists its own raw value so the two styles can be configured independently.
enum MenuBarQuotaDisplayStyle: String, CaseIterable {
  /// Shows the remaining percentage as an integer using the configured percentage font size.
  case percentage

  /// Shows the remaining fraction as a filled pie inside the fixed thirteen-point primary canvas.
  case pie

  /// Chinese label used by the native quota-style selectors in settings.
  var displayName: String {
    switch self {
    case .percentage:
      return "百分比"
    case .pie:
      return "饼图"
    }
  }
}

/// 选择 Agent Plan 在菜单栏显示的单位，保存稳定值以便重启后恢复。
enum AgentPlanMenuBarUnit: String, CaseIterable {
  /// 默认同时显示 USD 和百分比，按已保存的顺序分为两行。
  case both

  /// 仅显示一行美元金额。
  case usd

  /// 仅显示一行百分比。
  case percentage

  /// 设置下拉菜单中用于区分三种显示单位的名称。
  var displayName: String {
    switch self {
    case .both: return "USD 和百分比"
    case .usd: return "仅 USD"
    case .percentage: return "仅百分比"
    }
  }
}

/// 弹窗小时用量图可选的最近时间范围，同时用于设置项和弹出菜单。
enum AgentPlanHourlyRange: Int, CaseIterable {
  /// 最近 10 个小时，适合观察当天短时波动。
  case tenHours = 10

  /// 最近 24 个小时，覆盖完整的一天。
  case day = 24

  /// 最近 7 天，仍按小时展示每个整点的用量。
  case week = 168

  /// 当前选项对应的整点数量。
  var hours: Int { rawValue }

  /// 设置控件中的选项名称。
  var optionTitle: String {
    switch self {
    case .tenHours: return "最近 10 小时"
    case .day: return "最近 24 小时"
    case .week: return "最近 7 天"
    }
  }

  /// 弹窗顶部分段选择器中的紧凑名称。
  var controlTitle: String {
    switch self {
    case .tenHours: return "10小时"
    case .day: return "24小时"
    case .week: return "7天"
    }
  }

  /// 弹窗图表标题中使用的名称。
  var chartTitle: String {
    switch self {
    case .tenHours: return "近 10 小时用量"
    case .day: return "近 24 小时用量"
    case .week: return "近 7 天小时用量"
    }
  }

  /// 本机统计分段控件中的短名称。
  var segmentTitle: String {
    switch self {
    case .tenHours: return "近 10 小时"
    case .day: return "近 24 小时"
    case .week: return "近 7 天"
    }
  }

  /// 将历史上保存的任意小时数映射到最接近的预设选项。
  /// - Parameter hours: 之前设置或偏好文件中保存的小时数。
  static func closest(hours: Int) -> Self {
    allCases.min { abs($0.hours - hours) < abs($1.hours - hours) } ?? .tenHours
  }
}

/// 弹窗日用量图可选的最近天数范围，同时用于设置项和弹出菜单。
enum AgentPlanDailyRange: Int, CaseIterable {
  /// 最近 7 个自然日。
  case week = 7

  /// 最近 30 个自然日。
  case month = 30

  /// 最近 90 个自然日。
  case quarter = 90

  /// 当前选项对应的自然日数量。
  var days: Int { rawValue }

  /// 设置控件和弹出菜单中的选项名称。
  var optionTitle: String { "最近 \(rawValue) 天" }

  /// 弹窗顶部分段选择器中的紧凑名称。
  var controlTitle: String { "\(rawValue)天" }

  /// 弹窗图表标题中使用的名称。
  var chartTitle: String { "近 \(rawValue) 天用量" }

  /// 本机统计分段控件中的短名称。
  var segmentTitle: String { "近 \(rawValue) 天" }

  /// 将历史上保存的任意天数映射到最接近的预设选项。
  /// - Parameter days: 之前设置或偏好文件中保存的天数。
  static func closest(days: Int) -> Self {
    allCases.min { abs($0.days - days) < abs($1.days - days) } ?? .week
  }
}

/// Selects the meaning of the secondary menu-bar row for both quota windows.
/// Raw values are persisted so the user's choice survives app restarts and future label changes.
enum MenuBarTimeDisplayMode: String, CaseIterable {
  /// Shows the remaining duration using the existing compact hour/minute and day/hour formats.
  case countdown

  /// Shows the local reset clock time, or a month/day for a seven-day reset after today.
  case resetTime

  /// Native settings label describing the displayed information rather than its implementation.
  var displayName: String {
    switch self {
    case .countdown:
      return "距离重置"
    case .resetTime:
      return "下次重置时间"
    }
  }
}

/// Normalized usage information for one Codex rate-limit window.
struct QuotaWindow {
  /// Semantic window type determined from the upstream duration.
  let kind: QuotaKind

  /// Percentage already consumed according to the upstream response.
  let usedPercent: Double

  /// Absolute reset instant represented in the current user's local timezone by the UI.
  let resetsAt: Date

  /// Remaining percentage clamped to the valid range expected by the menu bar.
  var remainingPercent: Double {
    min(100, max(0, 100 - usedPercent))
  }
}

/// Successful HTTPS snapshot containing both subscription windows.
struct QuotaSnapshot {
  /// Seven-day window, if the upstream response supplied it.
  let sevenDay: QuotaWindow?

  /// Five-hour window, if the upstream response supplied it.
  let fiveHour: QuotaWindow?

  /// 与额度窗口来自同一次成功查询的套餐标识；服务未提供时保留为空，避免仅凭窗口缺失猜测套餐。
  let planType: String?

  /// Local completion time used to show freshness without another request.
  let fetchedAt: Date

  /// 将已识别的服务套餐标识转换为界面名称，其中 pro 和 prolite 均展示为 Pro。
  /// 未提供或尚未识别的标识不生成名称，由界面显示通用套餐提示。
  var planDisplayName: String? {
    switch planType?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
    case "pro", "prolite": return "Pro"
    case "plus": return "Plus"
    case "free": return "Free"
    case "team": return "Team"
    case "business": return "Business"
    case "enterprise": return "Enterprise"
    case "edu": return "Edu"
    default: return nil
    }
  }
}

/// Displayable details for one Codex rate-limit reset credit.
struct ResetCredit {
  /// Opaque backend identifier used for stable ordering and account-scoped reminder deduplication.
  /// Sent reminder slots remain tied to this ID even when its expiry or configured lead time changes.
  let id: String

  /// Backend-provided title, normalized to a useful fallback when absent.
  let title: String

  /// Backend state used to exclude non-available entries from the active list.
  let status: String

  /// Optional absolute expiry instant supplied as Unix seconds by App Server.
  let expiresAt: Date?
}

/// Persisted use time for one verified account/card; every newly discovered card gets a default.
/// Keeping this separate from consumption history preserves edited times across refreshes/restarts.
struct ResetCreditUseTime: Codable {
  /// Exact backend card ID, paired with accountKey as the ledger key.
  let creditID: String

  /// Latest service title retained for pending cards that disappear from a later snapshot.
  var title: String

  /// Latest finite service expiry; default use times follow changes to this expiry.
  var expiresAt: Date

  /// Stable user/workspace digest prevents another login from inheriting this card's settings.
  let accountKey: String

  /// Canonical login-file path verified by the successful query that last exposed this card.
  var authPath: String

  /// Absolute trigger instant; checked only on the existing successful credit-refresh cadence.
  var useAt: Date

  /// Distinguishes a saved user edit from the automatically maintained expiry-minus-30-minute time.
  var isCustom = false
}

/// Native settings row bound to an account/card, including retained uncertain submissions.
struct ResetCreditUseRow {
  /// Stable identity used to retain the same native date control across asynchronous refreshes.
  let accountKey: String
  /// Exact backend ID passed back when the user edits this row's time.
  let creditID: String
  /// Service title displayed beside the ID suffix.
  let title: String
  /// Optional expiry; rows lacking one stay visible without an editable automatic time.
  let expiresAt: Date?
  /// Persisted absolute automatic time; nil means the service supplied no valid expiry.
  let useAt: Date?
  /// False while identity is unverified, storage is unavailable or a submission needs reconciliation.
  let canEdit: Bool
  /// Short feedback for pending, missing-expiry or temporarily stale data.
  let statusText: String
}

/// Captures the condition authorizing a single card submission after a successful refresh.
enum ResetCreditUseTrigger {
  /// Global lead mode may use only the current earliest-expiring eligible card.
  case expiryLead(Int)
  /// This card's always-enabled saved absolute use time, independent of the global lead switch.
  case cardTime(Date)
  /// An uncertain prior request must reuse its original card/key without selecting a new card.
  case reconciliation

  /// Stable diagnostic label kept with complete RPC request/response logs.
  var logName: String {
    switch self {
    case .expiryLead: return "expiry_lead"
    case .cardTime: return "card_time"
    case .reconciliation: return "reconciliation"
    }
  }
}

/// Successful App Server snapshot for reset-credit availability.
struct ResetCreditsSnapshot {
  /// Authoritative available count, which may exceed the number of detail rows.
  let availableCount: Int

  /// Available detail rows sorted by soonest expiry.
  let items: [ResetCredit]

  /// Local completion time used to report the age of the reset-credit snapshot.
  let fetchedAt: Date
}

/// User-visible failures emitted by local authentication and transport services.
enum CodexQuotaError: LocalizedError {
  /// Codex has no readable OAuth authentication file.
  case notSignedIn

  /// The authentication file exists but does not contain subscription credentials.
  case unsupportedAuthentication

  /// The upstream response does not contain the required quota fields.
  case invalidResponse

  /// A child process or network operation exceeded its bounded execution time.
  case timedOut

  /// No supported Codex executable could be found on the machine.
  case codexNotFound

  /// A transport returned a concise, already-sanitized diagnostic.
  case transport(String)

  /// Exact JSON-RPC error code and message, retained for unsupported-method diagnosis.
  case rpc(code: Int, message: String)

  /// Chinese error description shown directly in the compact popover.
  var errorDescription: String? {
    switch self {
    case .notSignedIn:
      return "未检测到 Codex 登录"
    case .unsupportedAuthentication:
      return "当前登录方式不支持订阅额度"
    case .invalidResponse:
      return "Codex 返回了无法识别的数据"
    case .timedOut:
      return "查询超时"
    case .codexNotFound:
      return "未找到 Codex"
    case .transport(let message):
      return message
    case .rpc(let code, let message):
      return "RPC \(code)：\(message)"
    }
  }
}
