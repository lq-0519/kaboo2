import CryptoKit
import Foundation

/// 给今天预留当日预算后，将基础额度分配给重置前的北京时间工作日。法定节假日不额外扣除。
struct AgentPlanWorkdayBudget {
  /// 从北京时间明天起到重置前还有可用时间的工作日数，不含今天。
  let workdays: Int

  /// 每个剩余工作日可分配的美元金额；无工作日或预算数据不足时为空。
  let amount: Double?

  /// 固定日预算或当天基础用量尚未确认、金额暂用余额估算时为真。
  var isProvisional = false

  /// 明天起的工作日平摊今天用完预算后的余额；今天超预算时改用当前基础余额。
  /// - Parameters:
  ///   - balance: 本席位最近一次成功获取的基础额度余额和重置时间。
  ///   - trend: 席位的日用量和固定预算，仅使用北京时间当天的数据，不含加量包。
  ///   - now: 展示时刻，用于确定今天和余额是否已跨过重置时间。
  static func recommendation(balance: AgentPlanBalance?, trend: AgentPlanTrend?, now: Date) -> Self? {
    let calendar = AgentPlanTrend.calendar
    guard let balance, now < balance.reset,
      let todayInterval = calendar.dateInterval(of: .day, for: now)
    else { return nil }
    let days = count(from: todayInterval.end, until: balance.reset)
    let unavailable = Self(workdays: days, amount: nil)
    guard days > 0, calendar.isDate(balance.fetchedAt, inSameDayAs: now) else { return unavailable }
    let futureDays = Double(days)
    guard isWorkday(now) else { return Self(workdays: days, amount: balance.remaining / futureDays) }
    guard let trend, let today = trend.days.last, today.date == todayInterval.start else {
      return unavailable
    }

    if let budget = today.dailyBudget {
      let openingBalance = budget.openingBalance ?? budget.amount * (futureDays + 1)
      let afterToday = max(0, openingBalance - budget.amount)
      if let used = today.baseAmount {
        let available = used > budget.amount ? balance.remaining : afterToday
        return Self(workdays: days, amount: available / futureDays)
      }
      return Self(
        workdays: days, amount: min(afterToday, balance.remaining) / futureDays, isProvisional: true)
    }

    guard trend.amountsReconcile, today.amount == nil || today.baseAmount == 0 else { return unavailable }
    let estimatedTodayBudget = balance.remaining / (futureDays + 1)
    return Self(
      workdays: days, amount: (balance.remaining - estimatedTodayBudget) / futureDays,
      isProvisional: true)
  }

  /// 判断 date 所在的北京时间自然日是否为周一至周五。
  /// - Parameter date: 自然日内的任意时刻。
  static func isWorkday(_ date: Date) -> Bool {
    (2...6).contains(AgentPlanTrend.calendar.component(.weekday, from: date))
  }

  /// 统计与时间区间有交集的工作日。整周按五天计，重置日在零点后才重置时也参与计数。
  /// - Parameters:
  ///   - start: 预算开始时刻，包含其所在自然日剩余的时间。
  ///   - reset: 本轮额度结束时刻，不包含该时刻及其之后的时间。
  static func count(from start: Date, until reset: Date) -> Int {
    guard start < reset else { return 0 }
    let calendar = AgentPlanTrend.calendar
    let firstDay = calendar.startOfDay(for: start)
    let resetDay = calendar.startOfDay(for: reset)
    guard let fullDays = calendar.dateComponents([.day], from: firstDay, to: resetDay).day
    else { return 0 }
    let days = fullDays + (resetDay < reset ? 1 : 0)
    let firstWeekday = calendar.component(.weekday, from: firstDay) - 1
    let tail = (0..<(days % 7)).filter { (1...5).contains((firstWeekday + $0) % 7) }
    return (days / 7) * 5 + tail.count
  }
}

/// 一根日柱对应的固定预算，用于展示预算差额及计算未来工作日的建议。
struct AgentPlanDailyBudget: Codable, Equatable {
  /// 当日预算金额，周末为零；用图表的总用量判断是否超过它。
  let amount: Double

  /// 预算是否在该自然日结束后补算，用于在悬停提示中区分历史估算。
  var isBackfilled = false

  /// 首次算出当日预算时估算的日初基础余额；旧记录没有此字段，可由当日固定预算反推。
  var openingBalance: Double? = nil
}

/// 仅由公司额度的串行刷新队列访问。按席位摘要和北京时间自然日保存已确定的预算。
final class AgentPlanBudgetHistory {
  /// 保存本机历史记录的偏好键，不存席位原文、凭据或原始账单。
  private static let storageKey = "agentPlan.dailyBudgets.v1"

  /// 允许余额和同批日用量在分以下的精度误差；超过容差不回填。
  private static let balanceTolerance = 0.01

  /// 首次成功获取日趋势时读取；新预算出现时才写回。
  private lazy var records: [String: [Date: AgentPlanDailyBudget]] = {
    guard let data = UserDefaults.standard.data(forKey: Self.storageKey) else { return [:] }
    return (try? JSONDecoder().decode([String: [Date: AgentPlanDailyBudget]].self, from: data)) ?? [:]
  }()

  /// 为日用量趋势附加预算：周末标零，已有预算优先，可信的同周期新估算只保存一次。
  /// - Parameters:
  ///   - trend: 本次成功取得的日用量趋势，使用北京时间日桶。
  ///   - seat: 已由上游校验的席位 ID，仅使用摘要区分不同席位的本机记录。
  ///   - balance: 同批成功获取的余额；查询失败时不使用旧余额补算。
  ///   - now: 本次处理时刻，用于检查查询是否跨日或重置，并标记历史补算。
  func annotate(
    _ trend: AgentPlanTrend, seat: String, balance: AgentPlanBalance?, now: Date
  ) -> AgentPlanTrend {
    let key = SHA256.hash(data: Data(seat.utf8)).map { String(format: "%02x", $0) }.joined()
    var saved = records[key] ?? [:]
    let originalCount = saved.count
    let estimates = balance.map { estimate(trend, balance: $0, now: now) } ?? [:]
    var result = trend
    for index in result.days.indices {
      let date = result.days[index].date
      if !AgentPlanWorkdayBudget.isWorkday(date) {
        result.days[index].dailyBudget = AgentPlanDailyBudget(amount: 0)
      } else {
        if saved[date] == nil { saved[date] = estimates[date] }
        result.days[index].dailyBudget = saved[date]
      }
    }
    if saved.count != originalCount {
      records[key] = saved
      let cutoff = AgentPlanTrend.calendar.date(byAdding: .day, value: -95, to: now) ?? now
      records = records.mapValues { $0.filter { $0.key >= cutoff } }.filter { !$0.value.isEmpty }
      if let data = try? JSONEncoder().encode(records) {
        UserDefaults.standard.set(data, forKey: Self.storageKey)
      }
    }
    return result
  }

  /// 从当前余额向前加回连续日桶的基础额度用量，估算当日开始时的余额并按剩余工作日平摊。
  /// - Parameters:
  ///   - trend: 有服务端合计校验的日用量；缺桶或跨周期时不继续向前倒推。
  ///   - balance: 同批余额、基础额度已用金额及完整的周期边界。
  ///   - now: 估算时刻；只在余额、趋势处在同一个北京时间自然日且周期未结束时计算。
  private func estimate(
    _ trend: AgentPlanTrend, balance: AgentPlanBalance, now: Date
  ) -> [Date: AgentPlanDailyBudget] {
    let calendar = AgentPlanTrend.calendar
    let today = calendar.startOfDay(for: now)
    let tolerance = Self.balanceTolerance
    guard let start = balance.periodStart, start <= balance.fetchedAt, now < balance.reset,
      calendar.isDate(balance.fetchedAt, inSameDayAs: now), trend.days.last?.date == today,
      trend.amountsReconcile, abs(balance.remaining + balance.used - balance.total) <= tolerance
    else { return [:] }

    if trend.days.contains(where: { $0.date == start }) {
      let cycleDays = trend.days.filter { $0.date >= start }
      let baseAmounts = cycleDays.compactMap(\.baseAmount)
      guard baseAmounts.count == cycleDays.count, abs(baseAmounts.reduce(0, +) - balance.used) <= tolerance
      else { return [:] }
    }

    var result: [Date: AgentPlanDailyBudget] = [:]
    var spent = 0.0
    for column in trend.days.reversed() {
      guard column.date >= start, let baseAmount = column.baseAmount else { break }
      spent += baseAmount
      guard spent <= balance.used + tolerance else { break }
      guard AgentPlanWorkdayBudget.isWorkday(column.date) else { continue }
      let workdays = AgentPlanWorkdayBudget.count(from: column.date, until: balance.reset)
      guard workdays > 0 else { continue }
      let openingBalance = min(balance.total, balance.remaining + spent)
      result[column.date] = AgentPlanDailyBudget(
        amount: openingBalance / Double(workdays), isBackfilled: column.date < today,
        openingBalance: openingBalance)
    }
    return result
  }
}
