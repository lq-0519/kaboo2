import Foundation

/// 菜单栏只显示套餐基础额度，单独购买的加量包在弹窗中列出。
struct AgentPlanBalance {
  /// 本月实际发放的美元总额，首月可能按剩余天数折算。
  let total: Double
  /// 本月基础额度已消耗的美元数。
  let used: Double
  /// 上游计算的可用美元金额，保留原始精度参与百分比计算。
  let remaining: Double
  /// 由套餐服务给出的下次重置时刻。
  let reset: Date
  /// 加量包剩余金额，没有购买时为空。
  let booster: Double?
  /// 最近一次成功取得本席位余额的时间。
  let fetchedAt: Date

  /// 只复用长周期的时间格式和颜色计算，不参与个人额度历史或重置判断。
  var window: QuotaWindow {
    QuotaWindow(kind: .sevenDay, usedPercent: 100 - remaining / total * 100, resetsAt: reset)
  }

  /// 将 value 美元格式化到分，微量消耗仍与零区分。
  static func dollars(_ value: Double) -> String {
    value > 0 && value < 0.005 ? "<0.01" : String(format: "%.2f", value)
  }

  /// 按菜单栏选择 percent 输出百分比或带美元符号的余额。
  func title(percent: Bool) -> String {
    if !percent { return "$" + Self.dollars(remaining) }
    return Self.percentage(window.remainingPercent)
  }

  /// 将已经按 0～100 刻度换算的 value 格式化为百分比；保留微量用量，不截断可能超过 100% 的比例。
  static func percentage(_ value: Double) -> String {
    if value > 0 && value < 0.005 { return "<0.01%" }
    if value < 100 && value > 99.995 { return ">99.99%" }
    return String(format: "%.2f%%", value)
  }
}

/// 每日图表的共用列，个人使用百分比，公司使用美元；空值表示当日数字尚未返回。
struct UsageColumn: Equatable {
  /// 对应统计时区的自然日起点。
  let date: Date
  /// 当天的总用量，已包含加量包。
  let amount: Double?
  /// 公司当日用量中由加量包承担的部分，个人为零。
  var booster: Double = 0
}

/// 公司席位的七天明细和合计，按服务端北京时间切日。
struct AgentPlanTrend {
  /// 趋势查询和展示共用的北京时间日历，避免随设备时区改变统计日。
  static let calendar: Calendar = {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = TimeZone(identifier: "Asia/Shanghai")!
    return calendar
  }()

  /// 最近七个自然日，由早到晚排列。
  let days: [UsageColumn]
  /// 服务端在整个区间内返回的合计金额。
  let total: Double
  /// 统计区间是否仍有尚未结算的用量。
  let partial: Bool

  /// 读取趋势最后一天的总用量（含加量包）；只有日期确实是今天才使用，未返回用量时不当作零。
  /// - Parameter now: 展示时刻，用于按北京时间判断当前统计日。
  func todayAmount(at now: Date = Date()) -> Double? {
    guard let latest = days.last, Self.calendar.isDate(latest.date, inSameDayAs: now)
    else { return nil }
    return latest.amount
  }
}

/// 在独立的后台串行队列中调用 Ark Connector 配套员工版命令，复用它的登录状态。
final class AgentPlanService {
  /// 临时网络错误时保留同一席位的最近结果，避免和下一个员工混用。
  private var lastSeat: String?
  /// 最近一次验证过的基础额度。
  private var balance: AgentPlanBalance?
  /// 最近一次验证过的日用量。
  private var trend: AgentPlanTrend?

  /// 每轮先解析本人席位，随后独立获取余额和趋势，允许其中一个接口单独失败。
  func fetch() -> (AgentPlanBalance?, AgentPlanTrend?, String?) {
    do {
      let seat = try command(["plans", "get-seat-info"])
      guard let id = seat["seat_id"] as? String, !id.isEmpty else {
        balance = nil
        trend = nil
        throw CodexQuotaError.transport("未找到员工席位，请检查 Ark Connector 登录")
      }
      if id != lastSeat {
        lastSeat = id
        balance = nil
        trend = nil
      }
      var errors: [String] = []
      do {
        let result = try command(["usage", "plan", "--seat-id", id])
        guard result["seat_id"] as? String == id, result["currency"] as? String == "USD",
          let windows = result["windows"] as? [[String: Any]],
          let item = windows.first(where: { $0["level"] as? String == "monthly" })
            ?? windows.first(where: { $0["level"] as? String == "subscribe_window" }),
          let total = number(item["quota_amount"]), total > 0,
          let remaining = number(item["remaining_amount"]), let used = number(item["used_amount"]),
          let reset = number(item["reset_time"]), reset > 0
        else { throw CodexQuotaError.invalidResponse }
        let pack = result["booster"] as? [String: Any]
        let extra = (number(pack?["package_count"]) ?? 0) > 0
          ? number(pack?["remaining_amount"]) : nil
        balance = AgentPlanBalance(
          total: total, used: used, remaining: remaining,
          reset: Date(timeIntervalSince1970: reset / 1000), booster: extra, fetchedAt: Date()
        )
      } catch { errors.append("余额查询失败") }
      do { trend = try readTrend(seat: id) } catch { errors.append("每日用量查询失败") }
      return (balance, trend, errors.isEmpty ? nil : errors.joined(separator: "，"))
    } catch {
      return (balance, trend, error.localizedDescription)
    }
  }

  /// 校验服务返回的美元字符串或时间戳 value，拒绝空值及非有限数字。
  private func number(_ value: Any?) -> Double? {
    let result = (value as? NSNumber)?.doubleValue ?? (value as? String).flatMap(Double.init)
    guard let result, result.isFinite, result >= 0 else { return nil }
    return result
  }

  /// 用本人席位 seat 查询含今天的七天趋势。日明细和趋势合计一致时补零；旧响应没有趋势合计时再用区间汇总校验。
  private func readTrend(seat: String) throws -> AgentPlanTrend {
    let calendar = AgentPlanTrend.calendar
    let today = calendar.startOfDay(for: Date())
    let dates = (-6...0).compactMap { calendar.date(byAdding: .day, value: $0, to: today) }
    let format = DateFormatter()
    format.locale = Locale(identifier: "en_US_POSIX")
    format.timeZone = calendar.timeZone
    format.dateFormat = "yyyy-MM-dd"
    let start = format.string(from: dates[0])
    let end = format.string(from: today)
    let data = try command([
      "usage", "plan-amount", "--seat-id", seat, "--interval", "day", "--start", start, "--end", end,
    ])
    guard data["seat_id"] as? String == seat, data["currency"] as? String == "USD",
      data["start"] as? String == start, data["end"] as? String == end,
      let total = number(data["total_amount"]), let items = data["items"] as? [[String: Any]]
    else { throw CodexQuotaError.invalidResponse }
    var values: [Date: UsageColumn] = [:]
    for item in items {
      guard let time = number(item["time"]), let amount = number(item["total_amount"]) else {
        throw CodexQuotaError.invalidResponse
      }
      let date = calendar.startOfDay(for: Date(timeIntervalSince1970: time / 1000))
      guard dates.contains(date), values[date] == nil else { throw CodexQuotaError.invalidResponse }
      values[date] = UsageColumn(
        date: date, amount: amount, booster: number(item["booster_package_amount"]) ?? 0)
    }
    let sum = values.values.reduce(0.0) { $0 + ($1.amount ?? 0) }
    let trendTotal = number(data["trend_total_amount"]) ?? total
    let consistent = abs(sum - trendTotal) < 0.00001
    let partial = data["partial"] as? Bool == true || !consistent
    let days = dates.map { date in
      values[date] ?? UsageColumn(date: date, amount: consistent && (!partial || date < today) ? 0 : nil)
    }
    return AgentPlanTrend(days: days, total: total, partial: partial)
  }

  /// arguments 为员工版只读查询的完整参数。直接启动程序，限定运行时间，用私有日志保存请求、原始结果与错误。
  private func command(_ arguments: [String]) throws -> [String: Any] {
    let home = FileManager.default.homeDirectoryForCurrentUser
    let candidates = [".local/bin/byted-arkcli", ".local/share/byted-arkcli/bin/byted-arkcli"]
    guard let url = candidates.map({ home.appendingPathComponent($0) })
      .first(where: { FileManager.default.isExecutableFile(atPath: $0.path) })
    else { throw CodexQuotaError.transport("未找到 byted-arkcli，请安装 Ark Connector") }
    var environment = ProcessInfo.processInfo.environment
    environment["ARKCLI_NO_UPDATE_NOTIFIER"] = "1"
    let result = try QuotaCommandRunner.run(
      url.path, arguments: arguments + ["--format", "json"], environment: environment,
      timeout: 20, cancellation: CodexExecutionCancellation())
    if result.timedOut { throw CodexQuotaError.transport("员工额度查询超时") }
    guard result.status == 0,
      let json = try? JSONSerialization.jsonObject(with: Data(result.output.utf8)) as? [String: Any]
    else { throw CodexQuotaError.transport("请检查 Ark Connector 登录和网络连接") }
    return json
  }
}
