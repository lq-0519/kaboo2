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
  /// 经过周期校验的服务端起点；没有可信起点时仍展示剩余余额，但不倒推日期预算。
  let periodStart: Date?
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

/// 用量图表的共用列，个人使用百分比，公司使用美元；空值表示该时段用量尚未返回。
struct UsageColumn: Equatable {
  /// 对应统计时区的自然日或整点起始时间。
  let date: Date
  /// 该时段的总用量，已包含加量包。
  let amount: Double?
  /// 公司用量中由加量包承担的部分，个人为零。
  var booster: Double = 0
  /// 日趋势中归属基础额度的用量，无法确认时不参与日预算补算。
  var baseAmount: Double? = nil
  /// 公司日图的当日预算标记；个人和小时图不使用。
  var dailyBudget: AgentPlanDailyBudget? = nil

  /// 公司日预算减去含加量包的总用量，供日图和菜单栏共用；缺少数据时为空，忽略微小的浮点误差。
  var budgetDifference: Double? {
    guard let dailyBudget, let amount else { return nil }
    let difference = dailyBudget.amount - amount
    return abs(difference) < 0.000000001 ? 0 : difference
  }
}

/// 公司席位的自然日明细和合计，按服务端北京时间切日。
struct AgentPlanTrend {
  /// 趋势查询和展示共用的北京时间日历，避免随设备时区改变统计日。
  static let calendar: Calendar = {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = TimeZone(identifier: "Asia/Shanghai")!
    return calendar
  }()

  /// 上游日趋势单次查询最多允许的自然日数，超出时由服务层分批拉取并合并。
  static let maximumDailyQueryDays = 31

  /// 最近 N 个自然日，由早到晚排列。
  var days: [UsageColumn]
  /// 统计区间是否仍有尚未结算的用量。
  let partial: Bool
  /// 日桶用量相加是否等于服务端趋势合计，独立于今日是否仍在统计。
  let amountsReconcile: Bool

  /// 只在趋势最后一列属于北京时间今天时返回它，不把上一天的用量和预算当作今天的。
  /// - Parameter now: 当前展示时刻，用于按北京时间判断统计日期。
  func todayColumn(at now: Date) -> UsageColumn? {
    guard let latest = days.last, Self.calendar.isDate(latest.date, inSameDayAs: now)
    else { return nil }
    return latest
  }

  /// 读取北京时间今天的总用量（含加量包）；未返回用量时保留空值。
  /// - Parameter now: 当前展示时刻，用于按北京时间判断统计日期。
  func todayAmount(at now: Date = Date()) -> Double? {
    todayColumn(at: now)?.amount
  }
}

/// 保存最近一次成功查询中已返回的小时用量和可确认的零值。
struct AgentPlanHourlyUsage {
  /// 默认查询最近 10 个整点，包含当前未结束的小时。
  static let defaultHourCount = AgentPlanHourlyRange.tenHours.hours

  /// 小时窗口下限，至少展示当前整点。
  static let minimumHourCount = 1

  /// 小时窗口上限，最多覆盖最近 7 天的 168 个整点。
  static let maximumHourCount = AgentPlanHourlyRange.week.hours

  /// 以北京时间整点索引，用于查询暂时失败后继续展示仍在当前窗口内的数据。
  let values: [Date: UsageColumn]

  /// 取截至 now 所在北京时间整点的最近 hourCount 个整点，并按时间从早到晚排列。
  /// - Parameters:
  ///   - now: 查询或展示时刻，决定窗口末尾包含哪个尚未结束的小时。
  ///   - hourCount: 窗口包含的小时数，默认使用 10 小时。
  static func hourStarts(at now: Date, hourCount: Int = defaultHourCount) -> [Date] {
    guard let current = AgentPlanTrend.calendar.dateInterval(of: .hour, for: now)?.start
    else { return [] }
    let count = min(maximumHourCount, max(minimumHourCount, hourCount))
    return ((1 - count)...0).map { current.addingTimeInterval(Double($0) * 3600) }
  }

  /// 以 now 对齐横轴，缓存中未记录的小时留空，不把新进入窗口的小时当作零用量。
  /// - Parameters:
  ///   - now: 弹窗展示时刻，默认使用当前时间。
  ///   - hourCount: 展示窗口包含的小时数，默认使用 10 小时。
  func columns(at now: Date = Date(), hourCount: Int = defaultHourCount) -> [UsageColumn] {
    Self.hourStarts(at: now, hourCount: hourCount).map {
      values[$0] ?? UsageColumn(date: $0, amount: nil)
    }
  }
}

/// 在独立的后台串行队列中调用 Ark Connector 配套员工版命令，复用它的登录状态。
final class AgentPlanService {
  /// 保护主线程缓存快照读取与后台查询的席位 ID 访问。
  private let seatLock = NSLock()
  /// 最近一次确认的员工席位 ID。
  private var storedSeat: String?
  /// 线程安全地读写当前已确认的员工席位 ID。
  private var activeSeat: String? {
    get {
      seatLock.lock()
      defer { seatLock.unlock() }
      return storedSeat
    }
    set {
      seatLock.lock()
      storedSeat = newValue
      seatLock.unlock()
    }
  }
  /// 最近一次验证过的基础额度。
  private var balance: AgentPlanBalance?
  /// 最近一次验证过的日用量。
  private var trend: AgentPlanTrend?
  /// 最近一次验证过的小时用量，切换席位时与日用量一起清空。
  private var hourlyUsage: AgentPlanHourlyUsage?
  /// 按席位保存工作日预算，并为本轮查询到的日用量补充标记。
  private let budgetHistory = AgentPlanBudgetHistory()
  /// 按席位保存历史日与小时用量，刷新时只重新查询最近窗口。
  private let usageCache = AgentPlanUsageCache()

  /// 每轮先解析本人席位，随后分别获取余额、日用量和小时用量，单项失败不清空同席位缓存。
  /// - Parameters:
  ///   - hourCount: 小时用量查询窗口包含的整点数，与弹窗当前设置保持一致。
  ///   - dayCount: 日用量查询窗口包含的自然日数。
  func fetch(
    hourCount: Int, dayCount: Int
  ) -> (AgentPlanBalance?, AgentPlanTrend?, AgentPlanHourlyUsage?, String?) {
    defer { usageCache.saveIfChanged() }
    do {
      let seat = try command(["plans", "get-seat-info"])
      guard let id = seat["seat_id"] as? String, !id.isEmpty else {
        balance = nil
        trend = nil
        hourlyUsage = nil
        throw CodexQuotaError.transport("未找到员工席位，请检查 Ark Connector 登录")
      }
      if id != activeSeat {
        activeSeat = id
        balance = nil
        trend = nil
        hourlyUsage = nil
      }
      var errors: [String] = []
      var freshBalance: AgentPlanBalance?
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
        let resetDate = Date(timeIntervalSince1970: reset / 1000)
        let monthlyStartLimit = AgentPlanTrend.calendar.date(byAdding: .month, value: -1, to: resetDate)
        let periodStart = number(item["subscribe_time"]).flatMap { timestamp -> Date? in
          guard timestamp > 0, timestamp < reset else { return nil }
          let start = Date(timeIntervalSince1970: timestamp / 1000)
          if item["level"] as? String == "monthly", let monthlyStartLimit, start < monthlyStartLimit {
            return nil
          }
          return start
        }
        freshBalance = AgentPlanBalance(
          total: total, used: used, remaining: remaining,
          reset: resetDate, periodStart: periodStart, booster: extra, fetchedAt: Date()
        )
        balance = freshBalance
      } catch { errors.append("余额查询失败") }
      do {
        let latestTrend = try readTrend(seat: id, dayCount: dayCount)
        trend = budgetHistory.annotate(latestTrend, seat: id, balance: freshBalance, now: Date())
      } catch { errors.append("每日用量查询失败") }
      do {
        hourlyUsage = try readHourlyUsage(seat: id, now: Date(), hourCount: hourCount)
      } catch {
        errors.append("小时用量查询失败")
      }
      return (balance, trend, hourlyUsage, errors.isEmpty ? nil : errors.joined(separator: "，"))
    } catch {
      return (balance, trend, hourlyUsage, error.localizedDescription)
    }
  }

  /// 直接从本地缓存构造指定天数的趋势快照，用于范围切换时立即展示历史数据，不发起网络请求。
  /// - Parameters:
  ///   - dayCount: 需要展示的自然日数。
  ///   - now: 当前时刻，用于计算北京时间窗口。
  /// - Returns: 缓存中存在窗口内数据时返回趋势快照，否则返回空。
  func cachedTrend(dayCount: Int, now: Date = Date()) -> AgentPlanTrend? {
    guard let seat = activeSeat else { return nil }
    let seatKey = AgentPlanUsageCache.seatHash(seat)
    let calendar = AgentPlanTrend.calendar
    let today = calendar.startOfDay(for: now)
    let count = max(1, dayCount)
    let dates = (-(count - 1)...0).compactMap {
      calendar.date(byAdding: .day, value: $0, to: today)
    }
    guard dates.contains(where: { usageCache.daily(seat: seatKey, date: $0) != nil }) else {
      return nil
    }
    let days = dates.map { date -> UsageColumn in
      guard let usage = usageCache.daily(seat: seatKey, date: date) else {
        return UsageColumn(date: date, amount: nil, baseAmount: nil)
      }
      return UsageColumn(
        date: date, amount: usage.amount, booster: usage.booster, baseAmount: usage.baseAmount)
    }
    let historyKnown = dates.filter { $0 < today }.allSatisfy {
      usageCache.daily(seat: seatKey, date: $0) != nil
    }
    return AgentPlanTrend(days: days, partial: true, amountsReconcile: historyKnown)
  }

  /// 直接从本地缓存构造指定小时窗口的快照，用于范围切换时立即展示，不发起网络请求。
  /// - Parameters:
  ///   - hourCount: 需要展示的整点数。
  ///   - now: 当前时刻，用于计算北京时间窗口。
  /// - Returns: 缓存中存在窗口内小时数据时返回小时用量，否则返回空。
  func cachedHourlyUsage(hourCount: Int, now: Date = Date()) -> AgentPlanHourlyUsage? {
    guard let seat = activeSeat else { return nil }
    let seatKey = AgentPlanUsageCache.seatHash(seat)
    let hours = AgentPlanHourlyUsage.hourStarts(at: now, hourCount: hourCount)
    let visible = hours.compactMap { hour -> UsageColumn? in
      guard let usage = usageCache.hourly(seat: seatKey, hour: hour) else { return nil }
      return UsageColumn(date: hour, amount: usage.amount, booster: usage.booster)
    }
    guard !visible.isEmpty else { return nil }
    return AgentPlanHourlyUsage(
      values: Dictionary(uniqueKeysWithValues: visible.map { ($0.date, $0) }))
  }

  /// 校验服务返回的美元字符串或时间戳 value，拒绝空值及非有限数字。
  private func number(_ value: Any?) -> Double? {
    let result = (value as? NSNumber)?.doubleValue ?? (value as? String).flatMap(Double.init)
    guard let result, result.isFinite, result >= 0 else { return nil }
    return result
  }

  /// 查询一段连续自然日的日用量，校验接口合计后返回每个已确认的自然日桶。
  /// - Parameters:
  ///   - seat: 本次查询的员工席位 ID。
  ///   - start: 查询起始自然日零点。
  ///   - end: 查询结束自然日零点。
  ///   - today: 当前北京时间自然日零点，用于判断今天是否仍允许补零。
  private func queryDailyRange(
    seat: String, from start: Date, through end: Date, today: Date
  ) throws -> (values: [Date: AgentPlanCachedUsage], partial: Bool) {
    let calendar = AgentPlanTrend.calendar
    let data = try queryUsage(seat: seat, from: start, through: end, interval: "day")
    guard let total = number(data["total_amount"]), let items = data["items"] as? [[String: Any]]
    else { throw CodexQuotaError.invalidResponse }
    var dates: [Date] = []
    var cursor = start
    while cursor <= end {
      dates.append(cursor)
      guard let next = calendar.date(byAdding: .day, value: 1, to: cursor), next > cursor else {
        break
      }
      cursor = next
    }
    var raw: [Date: AgentPlanCachedUsage] = [:]
    var sum = 0.0
    for item in items {
      guard let time = number(item["time"]), let amount = number(item["total_amount"]) else {
        throw CodexQuotaError.invalidResponse
      }
      let date = calendar.startOfDay(for: Date(timeIntervalSince1970: time / 1000))
      guard dates.contains(date), raw[date] == nil else { throw CodexQuotaError.invalidResponse }
      let booster = number(item["booster_package_amount"])
      let base = number(item["within_plan_amount"]) ?? booster.flatMap {
        $0 <= amount + 0.00001 ? max(0, amount - $0) : nil
      }
      raw[date] = AgentPlanCachedUsage(
        amount: amount, booster: booster ?? 0,
        baseAmount: base.flatMap { $0 <= amount + 0.00001 ? min($0, amount) : nil })
      sum += amount
    }
    let trendTotal = number(data["trend_total_amount"]) ?? total
    guard abs(sum - trendTotal) < 0.00001 else { throw CodexQuotaError.invalidResponse }
    let partial = data["partial"] as? Bool == true
    var values: [Date: AgentPlanCachedUsage] = [:]
    for date in dates {
      if let value = raw[date] {
        values[date] = value
      } else if !partial || date < today {
        values[date] = AgentPlanCachedUsage(amount: 0, booster: 0, baseAmount: 0)
      }
    }
    return (values, partial)
  }

  /// 用本地历史缓存和最近 7 天实时结果构造日趋势；首次切到更长窗口时按 31 天分批补齐缺失历史。
  /// - Parameters:
  ///   - seat: 本次查询的员工席位 ID。
  ///   - dayCount: 趋势窗口包含的自然日数。
  private func readTrend(seat: String, dayCount: Int) throws -> AgentPlanTrend {
    let calendar = AgentPlanTrend.calendar
    let today = calendar.startOfDay(for: Date())
    let seatKey = AgentPlanUsageCache.seatHash(seat)
    let recentStart = calendar.date(byAdding: .day, value: -6, to: today) ?? today
    let recent = try queryDailyRange(seat: seat, from: recentStart, through: today, today: today)
    let recentEndExclusive = calendar.date(byAdding: .day, value: 1, to: today) ?? today
    usageCache.replaceDaily(
      seat: seatKey, start: recentStart, endExclusive: recentEndExclusive, values: recent.values)
    let count = max(1, dayCount)
    let dates = (-(count - 1)...0).compactMap {
      calendar.date(byAdding: .day, value: $0, to: today)
    }
    guard let earliest = dates.first else { throw CodexQuotaError.invalidResponse }
    let missingHistorical = dates.contains { date in
      date < recentStart && usageCache.daily(seat: seatKey, date: date) == nil
    }
    if missingHistorical,
      let backfillEnd = calendar.date(byAdding: .day, value: -1, to: recentStart),
      earliest <= backfillEnd
    {
      var cursor = earliest
      while cursor <= backfillEnd {
        let remaining = calendar.dateComponents([.day], from: cursor, to: backfillEnd).day ?? 0
        let span = min(AgentPlanTrend.maximumDailyQueryDays - 1, max(0, remaining))
        let chunkEnd = calendar.date(byAdding: .day, value: span, to: cursor) ?? backfillEnd
        let chunkEndExclusive = calendar.date(byAdding: .day, value: 1, to: chunkEnd) ?? chunkEnd
        if let result = try? queryDailyRange(
          seat: seat, from: cursor, through: chunkEnd, today: today)
        {
          usageCache.replaceDaily(
            seat: seatKey, start: cursor, endExclusive: chunkEndExclusive, values: result.values)
        }
        guard let next = calendar.date(byAdding: .day, value: 1, to: chunkEnd), next > cursor else {
          break
        }
        cursor = next
      }
    }
    let days = dates.map { date -> UsageColumn in
      guard let usage = usageCache.daily(seat: seatKey, date: date) else {
        return UsageColumn(date: date, amount: nil, baseAmount: nil)
      }
      return UsageColumn(
        date: date, amount: usage.amount, booster: usage.booster, baseAmount: usage.baseAmount)
    }
    let historyKnown = dates.filter { $0 < today }.allSatisfy {
      usageCache.daily(seat: seatKey, date: $0) != nil
    }
    let amountsReconcile = historyKnown
    let partial = recent.partial || !amountsReconcile
    return AgentPlanTrend(days: days, partial: partial, amountsReconcile: amountsReconcile)
  }

  /// 查询一段连续自然日的小时用量，校验接口合计后返回已确认的小时桶。
  /// - Parameters:
  ///   - seat: 本次查询的员工席位 ID。
  ///   - startDay: 查询起始自然日零点。
  ///   - endDay: 查询结束自然日零点。
  ///   - now: 当前时刻，用于限制今天只查询到当前小时。
  private func queryHourlyRange(
    seat: String, from startDay: Date, through endDay: Date, now: Date
  ) throws -> [Date: AgentPlanCachedUsage] {
    let calendar = AgentPlanTrend.calendar
    let today = calendar.startOfDay(for: now)
    let currentHour = calendar.dateInterval(of: .hour, for: now)?.start ?? now
    guard let rangeEnd = calendar.date(byAdding: .day, value: 1, to: endDay) else {
      throw CodexQuotaError.invalidResponse
    }
    let data = try queryUsage(
      seat: seat, from: startDay, through: endDay, interval: "hour", trendOnly: true)
    guard data["interval"] as? String == "hour", let items = data["items"] as? [[String: Any]]
    else { throw CodexQuotaError.invalidResponse }
    var raw: [Date: AgentPlanCachedUsage] = [:]
    for item in items {
      guard let time = number(item["time"]), let amount = number(item["total_amount"]),
        let hour = calendar.dateInterval(
          of: .hour, for: Date(timeIntervalSince1970: time / 1000))?.start,
        hour >= startDay, hour < rangeEnd, raw[hour] == nil
      else { throw CodexQuotaError.invalidResponse }
      raw[hour] = AgentPlanCachedUsage(
        amount: amount, booster: number(item["booster_package_amount"]) ?? 0, baseAmount: nil)
    }
    let sum = raw.values.reduce(0.0) { $0 + $1.amount }
    guard let trendTotal = number(data["trend_total_amount"]), abs(sum - trendTotal) < 0.00001
    else { throw CodexQuotaError.invalidResponse }
    let partial = data["partial"] as? Bool != false
    let endExclusive = min(rangeEnd, currentHour.addingTimeInterval(3600))
    let lastVisibleHour = endDay < today ? rangeEnd.addingTimeInterval(-3600) : currentHour
    let missingAfter = max(today, raw.keys.filter { $0 <= lastVisibleHour }.max() ?? today)
    var values: [Date: AgentPlanCachedUsage] = [:]
    var hour = startDay
    while hour < endExclusive {
      if let value = raw[hour] {
        values[hour] = value
      } else if hour < today || !partial || hour < missingAfter {
        values[hour] = AgentPlanCachedUsage(amount: 0, booster: 0, baseAmount: nil)
      }
      hour = hour.addingTimeInterval(3600)
    }
    return values
  }

  /// 组合本地小时缓存和最近两天实时结果；第一次查看 7 天窗口时回补更早的历史小时。
  /// - Parameters:
  ///   - seat: 本次查询的员工席位 ID。
  ///   - now: 计算最近 hourCount 个小时和北京时间当天的基准时刻。
  ///   - hourCount: 小时用量窗口包含的整点数。
  private func readHourlyUsage(
    seat: String, now: Date, hourCount: Int
  ) throws -> AgentPlanHourlyUsage {
    let calendar = AgentPlanTrend.calendar
    let today = calendar.startOfDay(for: now)
    let currentHour = calendar.dateInterval(of: .hour, for: now)?.start ?? now
    let yesterday = calendar.date(byAdding: .day, value: -1, to: today) ?? today
    let seatKey = AgentPlanUsageCache.seatHash(seat)
    let recent = try queryHourlyRange(
      seat: seat, from: yesterday, through: today, now: now)
    usageCache.replaceHourly(
      seat: seatKey, start: yesterday, endExclusive: currentHour.addingTimeInterval(3600),
      values: recent)
    let hours = AgentPlanHourlyUsage.hourStarts(at: now, hourCount: hourCount)
    guard let first = hours.first,
      let firstDay = calendar.dateInterval(of: .day, for: first)?.start,
      let backfillEnd = calendar.date(byAdding: .day, value: -1, to: yesterday)
    else { throw CodexQuotaError.invalidResponse }
    if firstDay <= backfillEnd {
      let missingHistorical = hours.contains { hour in
        hour < yesterday && usageCache.hourly(seat: seatKey, hour: hour) == nil
      }
      if missingHistorical {
        var cursor = firstDay
        while cursor <= backfillEnd {
          let remaining = calendar.dateComponents([.day], from: cursor, to: backfillEnd).day ?? 0
          let span = min(AgentPlanTrend.maximumDailyQueryDays - 1, max(0, remaining))
          let chunkEnd = calendar.date(byAdding: .day, value: span, to: cursor) ?? backfillEnd
          let chunkEndExclusive = calendar.date(byAdding: .day, value: 1, to: chunkEnd) ?? chunkEnd
          if let values = try? queryHourlyRange(
            seat: seat, from: cursor, through: chunkEnd, now: now)
          {
            usageCache.replaceHourly(
              seat: seatKey, start: cursor, endExclusive: chunkEndExclusive, values: values)
          }
          guard let next = calendar.date(byAdding: .day, value: 1, to: chunkEnd), next > cursor else {
            break
          }
          cursor = next
        }
      }
    }
    let visible = hours.compactMap { hour -> UsageColumn? in
      guard let usage = usageCache.hourly(seat: seatKey, hour: hour) else { return nil }
      return UsageColumn(date: hour, amount: usage.amount, booster: usage.booster)
    }
    return AgentPlanHourlyUsage(
      values: Dictionary(uniqueKeysWithValues: visible.map { ($0.date, $0) }))
  }

  /// 按北京时间传递起止日期，并校验返回结果属于请求的席位、币种和区间。
  /// - Parameters:
  ///   - seat: 本次查询的员工席位 ID。
  ///   - start: 起始自然日内的任意时刻，发给接口时只保留日期。
  ///   - end: 最后一个包含在查询区间内的自然日，同样只保留日期。
  ///   - interval: 上游趋势粒度，取 `day` 或 `hour`。
  ///   - trendOnly: 只读取趋势，不额外请求所查自然日的区间汇总。
  private func queryUsage(
    seat: String, from start: Date, through end: Date, interval: String, trendOnly: Bool = false
  ) throws -> [String: Any] {
    let format = DateFormatter()
    format.locale = Locale(identifier: "en_US_POSIX")
    format.timeZone = AgentPlanTrend.calendar.timeZone
    format.dateFormat = "yyyy-MM-dd"
    let startDate = format.string(from: start)
    let endDate = format.string(from: end)
    var arguments = [
      "usage", "plan-amount", "--seat-id", seat, "--interval", interval,
      "--start", startDate, "--end", endDate,
    ]
    if trendOnly { arguments += ["--mode", "trend"] }
    let data = try command(arguments)
    guard data["seat_id"] as? String == seat, data["currency"] as? String == "USD",
      data["start"] as? String == startDate, data["end"] as? String == endDate
    else { throw CodexQuotaError.invalidResponse }
    return data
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
