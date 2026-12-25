import CryptoKit
import Foundation

/// 单个日或小时用量桶的本地缓存值，保留预算计算需要的字段。
struct AgentPlanCachedUsage: Codable, Equatable {
  /// 含加量包的总 USD 用量。
  let amount: Double
  /// 由加量包承担的 USD 用量。
  let booster: Double
  /// 基础额度承担的 USD 用量；小时缓存不使用。
  let baseAmount: Double?
}

/// 按席位摘要保存的历史用量 JSON 缓存，供后续刷新复用已查询过的日与小时数据。
final class AgentPlanUsageCache {
  /// 单个席位保存的日用量和小时用量桶，键为北京时间桶起点的 Unix 秒字符串。
  private struct SeatUsage: Codable {
    /// 自然日缓存，键为北京时间当天零点时间戳。
    var daily: [String: AgentPlanCachedUsage] = [:]
    /// 小时缓存，键为北京时间整点时间戳。
    var hourly: [String: AgentPlanCachedUsage] = [:]
  }

  /// 缓存文件顶层结构，version 用于后续格式迁移。
  private struct Snapshot: Codable {
    /// 当前缓存格式版本。
    var version = 1
    /// 席位摘要到用量缓存的映射。
    var seats: [String: SeatUsage] = [:]
  }

  /// 当前内存中的缓存内容。
  private var snapshot = Snapshot()
  /// 本次运行是否修改过缓存，避免无变化时重复写文件。
  private var changed = false
  /// 保护主线程范围切换读取与后台刷新写入之间的缓存访问。
  private let lock = NSLock()
  /// 本地缓存 JSON 文件路径。
  private let fileURL: URL

  /// 初始化时尽量读取已有缓存；文件缺失或损坏时使用空缓存，不影响正常查询。
  init() {
    let directory = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)
      .first?.appendingPathComponent("CodexQuota", isDirectory: true)
      ?? FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Application Support/CodexQuota", isDirectory: true)
    fileURL = directory.appendingPathComponent("agent-plan-usage-cache.json")
    if let data = try? Data(contentsOf: fileURL),
      let decoded = try? JSONDecoder().decode(Snapshot.self, from: data)
    {
      snapshot = decoded
    }
  }

  /// 将席位 ID 摘要为稳定的缓存键，避免在缓存文件中保存原始席位 ID。
  /// - Parameter seat: 上游返回的员工席位 ID。
  static func seatHash(_ seat: String) -> String {
    SHA256.hash(data: Data(seat.utf8)).map { String(format: "%02x", $0) }.joined()
  }

  /// 读取某个北京时间自然日的缓存值。
  /// - Parameters:
  ///   - seat: 席位摘要。
  ///   - date: 北京时间当天零点。
  func daily(seat: String, date: Date) -> AgentPlanCachedUsage? {
    lock.lock()
    defer { lock.unlock() }
    return snapshot.seats[seat]?.daily[Self.key(for: date)]
  }

  /// 读取某个北京时间整点的缓存值。
  /// - Parameters:
  ///   - seat: 席位摘要。
  ///   - hour: 北京时间整点起点。
  func hourly(seat: String, hour: Date) -> AgentPlanCachedUsage? {
    lock.lock()
    defer { lock.unlock() }
    return snapshot.seats[seat]?.hourly[Self.key(for: hour)]
  }

  /// 用一次已校验的查询结果整体替换指定日期范围内的日缓存，缺失桶会从缓存中删除。
  /// - Parameters:
  ///   - seat: 席位摘要。
  ///   - start: 替换范围起点（含）。
  ///   - endExclusive: 替换范围终点（不含）。
  ///   - values: 已确认的日桶，包含确认过的零。
  func replaceDaily(
    seat: String, start: Date, endExclusive: Date, values: [Date: AgentPlanCachedUsage]
  ) {
    lock.lock()
    defer { lock.unlock() }
    var seatUsage = snapshot.seats[seat] ?? SeatUsage()
    let previous = seatUsage.daily
    replace(&seatUsage.daily, start: start, endExclusive: endExclusive, values: values)
    if seatUsage.daily != previous {
      snapshot.seats[seat] = seatUsage
      changed = true
    }
  }

  /// 用一次已校验的查询结果整体替换指定小时范围内的小时缓存，缺失桶会从缓存中删除。
  /// - Parameters:
  ///   - seat: 席位摘要。
  ///   - start: 替换范围起点（含）。
  ///   - endExclusive: 替换范围终点（不含）。
  ///   - values: 已确认的小时桶，包含确认过的零。
  func replaceHourly(
    seat: String, start: Date, endExclusive: Date, values: [Date: AgentPlanCachedUsage]
  ) {
    lock.lock()
    defer { lock.unlock() }
    var seatUsage = snapshot.seats[seat] ?? SeatUsage()
    let previous = seatUsage.hourly
    replace(&seatUsage.hourly, start: start, endExclusive: endExclusive, values: values)
    if seatUsage.hourly != previous {
      snapshot.seats[seat] = seatUsage
      changed = true
    }
  }

  /// 仅在缓存发生变化时裁剪旧数据并原子写入 JSON 文件；写入失败不影响本次查询结果。
  func saveIfChanged(now: Date = Date()) {
    lock.lock()
    defer { lock.unlock() }
    guard changed else { return }
    changed = false
    prune(now: now)
    do {
      try FileManager.default.createDirectory(
        at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
      let data = try JSONEncoder().encode(snapshot)
      try data.write(to: fileURL, options: .atomic)
    } catch {
      // 缓存只是加速手段，写盘失败时继续使用内存中的结果。
    }
  }

  /// 用新值覆盖一个存储字典中的指定时间范围。
  /// - Parameters:
  ///   - storage: 需要更新的日或小时字典。
  ///   - start: 替换范围起点（含）。
  ///   - endExclusive: 替换范围终点（不含）。
  ///   - values: 新写入的桶。
  private func replace(
    _ storage: inout [String: AgentPlanCachedUsage], start: Date, endExclusive: Date,
    values: [Date: AgentPlanCachedUsage]
  ) {
    let startKey = Int64(start.timeIntervalSince1970)
    let endKey = Int64(endExclusive.timeIntervalSince1970)
    storage = storage.filter { key, _ in
      guard let time = Int64(key) else { return true }
      return time < startKey || time >= endKey
    }
    for (date, value) in values {
      storage[Self.key(for: date)] = value
    }
  }

  /// 删除超过展示窗口的旧缓存，避免文件长期增长。
  /// - Parameter now: 当前时刻，用于计算保留边界。
  private func prune(now: Date) {
    let calendar = AgentPlanTrend.calendar
    let dailyCutoff = Int64(
      (calendar.date(byAdding: .day, value: -100, to: now) ?? now).timeIntervalSince1970)
    let hourlyCutoff = Int64(now.addingTimeInterval(-10 * 86_400).timeIntervalSince1970)
    snapshot.seats = snapshot.seats.compactMapValues { seatUsage in
      var seatUsage = seatUsage
      seatUsage.daily = seatUsage.daily.filter { key, _ in
        (Int64(key) ?? 0) >= dailyCutoff
      }
      seatUsage.hourly = seatUsage.hourly.filter { key, _ in
        (Int64(key) ?? 0) >= hourlyCutoff
      }
      return seatUsage.daily.isEmpty && seatUsage.hourly.isEmpty ? nil : seatUsage
    }
  }

  /// 将时间转换为精确到秒的缓存键。
  /// - Parameter date: 北京时间自然日零点或整点起点。
  private static func key(for date: Date) -> String {
    String(Int64(date.timeIntervalSince1970.rounded()))
  }
}
