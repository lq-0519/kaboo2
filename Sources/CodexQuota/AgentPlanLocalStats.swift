import Darwin
import Foundation

/// 会话索引确认的一个本机轮次，日志起点还需与索引位置互相核对。
struct AgentPlanLocalTurn {
  /// 用于匹配日志，并在派生会话间去重的轮次 ID。
  let id: String
  /// 主轮次 ID，用于避免把子任务计入任务数。
  let root: String?
  /// 用于划分任务统计区间的轮次开始时刻。
  let started: Date
  /// Codex 会话数据库记录的权威轮次状态。
  let status: String
  /// Codex 已记录的整轮耗时，单位毫秒。
  let duration: Int64?
  /// Codex 索引中轮次起点的序号，用于避开继承历史。
  let ordinal: Int64
  /// 同一轮次起点在本机日志中的字节偏移。
  let offset: Int64
}

/// 数据库中标为 Agent Plan 的候选会话，仍需校验日志头，不包含会话正文。
struct AgentPlanLocalSource {
  /// 需要与日志头核对的会话 ID。
  let id: String
  /// 安全范围内的本机日志，缺失或不在 Codex 目录时为空。
  let file: URL?
  /// 与本次统计范围相交的索引轮次。
  let turns: [AgentPlanLocalTurn]
}

/// 本机用量事件中的六种 Token 数；总数取 Codex 上报，不自行叠加推理或缓存明细。
struct AgentPlanLocalTokens: Equatable {
  /// Codex 上报的输入 Token。
  var input: Int64 = 0
  /// 输入中命中的缓存 Token。
  var cacheHit: Int64 = 0
  /// 上报的缓存写入 Token。
  var cacheWrite: Int64 = 0
  /// Codex 上报的输出 Token。
  var output: Int64 = 0
  /// 上报的推理 Token。
  var reasoning: Int64 = 0
  /// Codex 上报的总 Token，作为排行依据。
  var total: Int64 = 0

  /// 将另一个已确认的增量加到统计值中，避免损坏日志的极值使应用崩溃。
  /// - Parameter tokens: 已经做过去重和来源核对的 Token 增量。
  mutating func add(_ tokens: Self) {
    for key in [\Self.input, \.cacheHit, \.cacheWrite, \.output, \.reasoning, \.total] {
      let (sum, overflow) = self[keyPath: key].addingReportingOverflow(tokens[keyPath: key])
      self[keyPath: key] = overflow ? Int64.max : sum
    }
  }
}

/// 一个区间内本机已确认的模型用量和任务表现。
struct AgentPlanLocalPeriod: Equatable {
  /// 模型 ID 到 Token 合计；不包含无法确认归属的增量。
  var models: [String: AgentPlanLocalTokens] = [:]
  /// 按北京时间整点或自然日记录各模型的总 Token，仅用于与同粒度的席位金额对齐。
  private var bucketTokens: [Date: [String: Double]] = [:]
  /// 本机主轮次的状态和耗时摘要。
  var tasks = AgentPlanLocalTasks()

  /// 累加已核验的 Token 明细，并在对应时段记录分摊金额所需的总 Token。
  /// - Parameters:
  ///   - tokens: 去重后的本机 Token 增量。
  ///   - model: 该增量所属的已确认模型 ID。
  ///   - bucketStart: 与席位用量接口一致的整点或自然日起点。
  mutating func add(_ tokens: AgentPlanLocalTokens, for model: String, bucketStart: Date) {
    models[model, default: AgentPlanLocalTokens()].add(tokens)
    if tokens.total > 0 {
      bucketTokens[bucketStart, default: [:]][model, default: 0] += Double(tokens.total)
    }
  }

  /// 将各时段的席位 USD 按本机总 Token 占比分给模型，再按模型加总。
  /// 没有金额的时段不当作零；部分时段缺失时保留可计算的金额并标注不完整。
  /// - Parameter usage: 与本机汇总粒度一致的席位用量列，金额含加量包。
  func estimatedUSD(using usage: [UsageColumn]) -> [String: AgentPlanLocalCostEstimate] {
    let amounts = Dictionary(uniqueKeysWithValues: usage.compactMap { column -> (Date, Double)? in
      guard let amount = column.amount, amount.isFinite, amount >= 0 else { return nil }
      return (column.date, amount)
    })
    var estimates: [String: AgentPlanLocalCostEstimate] = [:]
    var missingModels: Set<String> = []
    for (bucketStart, counts) in bucketTokens {
      guard let amount = amounts[bucketStart] else {
        missingModels.formUnion(counts.keys)
        continue
      }
      let total = counts.values.reduce(0, +)
      for (model, count) in counts {
        estimates[model, default: AgentPlanLocalCostEstimate()].amount += amount * (count / total)
      }
    }
    for model in missingModels {
      estimates[model]?.partial = true
    }
    return estimates
  }
}

/// 根据席位用量和本机 Token 占比分摊的模型金额，不代表实际账单。
struct AgentPlanLocalCostEstimate {
  /// 所有已匹配时段分摊到该模型的 USD 合计。
  var amount: Double = 0
  /// 该模型在选定范围内还有部分用量未匹配到席位金额。
  var partial = false
}

/// 主轮次的状态计数，以及可计算中位数的实际观测耗时。
struct AgentPlanLocalTasks: Equatable {
  /// 已确认完成的轮次，不等于底层 API 请求数。
  var completed = 0
  /// 数据库标为失败的轮次。
  var failed = 0
  /// 用户或客户端中断的轮次。
  var interrupted = 0
  /// 尚未结束的轮次，不纳入耗时。
  var running = 0
  /// 可用的整轮耗时，包含工具和等待。
  private(set) var durations: [Int64] = []
  /// 有首 Token 测量的轮次样本，缺失不补零。
  private(set) var firstTokens: [Int64] = []

  /// 按 Codex 索引记录主轮次状态，已结束且有取值时才加入耗时样本。
  /// - Parameters:
  ///   - turn: 已经核对日志归属及起点的主轮次。
  ///   - firstToken: 匹配该轮次结束事件的首 Token 耗时（毫秒）。
  mutating func add(_ turn: AgentPlanLocalTurn, firstToken: Int64?) {
    switch turn.status {
    case "completed": completed += 1
    case "failed": failed += 1
    case "interrupted": interrupted += 1
    case "inProgress": running += 1; return
    default: return
    }
    if let duration = turn.duration, duration >= 0 { durations.append(duration) }
    if let firstToken, firstToken >= 0 { firstTokens.append(firstToken) }
  }
}

/// 同一次快照给出两个北京时间范围，切换区间不重新读取日志。
struct AgentPlanLocalSnapshot: Equatable {
  /// 与小时图一致的当前小时及前 11 个小时。
  let hourly: AgentPlanLocalPeriod
  /// 与天图一致的当前日期及前 6 个自然日。
  let daily: AgentPlanLocalPeriod
}

/// 在独立串行队列上增量读取 Codex 日志，仅保存来源、时间、计数和耗时。
final class AgentPlanLocalStatsService {
  /// 一个通过累加快照核对的增量，等待索引确认其所属轮次。
  private struct Observation {
    /// 日志中的事件时刻，用于分入两段统计范围。
    let date: Date
    /// 该事件之前已记录的模型，尚无轮次上下文时为空。
    let model: String?
    /// 已去掉重复快照的实际增量。
    let tokens: AgentPlanLocalTokens
  }

  /// 从本机日志提取的一轮数据，仅以索引确认的实际起点作为入选依据。
  private struct ObservedTurn {
    /// 首次记录该轮开始事件的字节偏移。
    var offset: Int64?
    /// 最新一次轮次上下文声明的模型 ID。
    var model: String?
    /// 同轮是否换过模型；若换过，不反填先前无法确认的事件。
    var changedModel = false
    /// 该轮实际测量到的首 Token 耗时（毫秒）。
    var firstToken: Int64?
    /// 统计范围内的 Token 增量。
    var observations: [Observation] = []
  }

  /// 单个日志的增量读取状态；路径、文件标识或长度发生替换时重新验证。
  private struct Rollout {
    /// 实际读取的本机文件位置。
    let file: URL
    /// 设备号和 inode，避免重用同路径不同日志的游标。
    let identity: String
    /// 上次读取时获取的修改时间，用于发现等长重写。
    var modified: Date?
    /// 下一条完整日志的起始偏移；遇到末尾半行不推进。
    var cursor: Int64 = 0
    /// 是否已经核对日志头的提供方和会话 ID，未完整写出时为空。
    var matches: Bool?
    /// 继承历史之后的最早可用轮次序号。
    var firstOrdinal: Int64 = 0
    /// 是否为派生会话；去重时优先选择非派生的记录。
    var derived = false
    /// 最近一次任务开始事件对应的轮次 ID。
    var activeTurn: String?
    /// 最近读到的累计 Token 快照，包含区间开始前的计数基线。
    var previous: AgentPlanLocalTokens?
    /// 不持久化正文，仅缓存正在追踪的轮次上下文和用量。
    var turns: [String: ObservedTurn] = [:]
  }

  /// 已经核对归属和起点的轮次；从多个文件读到同一轮时只保留一份。
  private struct VerifiedTurn {
    /// Codex 索引中的状态及时间。
    let index: AgentPlanLocalTurn
    /// 本机日志中的模型、Token 和首 Token 耗时。
    let event: ObservedTurn
    /// 用于优先选择原始记录而不是派生副本。
    let derived: Bool
  }

  /// 会话 ID 对应的已读取日志；保留到该会话不再处于候选范围。
  private var rollouts: [String: Rollout] = [:]
  /// 解析 Codex 带小数秒的日志时间，不受设备所在地影响。
  private let timestamp: ISO8601DateFormatter = {
    let formatter = ISO8601DateFormatter()
    formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    return formatter
  }()
  /// 兼容没有小数秒的旧记录。
  private let secondsTimestamp = ISO8601DateFormatter()

  /// 获取本机候选轮次，校验日志头和轮次起点，返回两个时段的汇总。
  /// - Parameters:
  ///   - home: 当前 Codex 会话数据库和本机日志的目录。
  ///   - now: 刷新时刻，决定北京时间窗口以及本次快照的上限。
  func fetch(home: URL, now: Date = Date()) throws -> AgentPlanLocalSnapshot {
    let calendar = AgentPlanTrend.calendar
    let dayStart = calendar.date(byAdding: .day, value: -6, to: calendar.startOfDay(for: now)) ?? now
    let hourStart = AgentPlanHourlyUsage.hourStarts(at: now).first ?? now
    let sources = try CodexThreadStore.agentPlanSources(home: home, since: dayStart)
    let activeIDs = Set(sources.map(\.id))
    rollouts = rollouts.filter { activeIDs.contains($0.key) }
    var verified: [String: VerifiedTurn] = [:]
    for source in sources {
      guard let rollout = try? read(source, since: dayStart), rollout.matches == true else { continue }
      for turn in source.turns where turn.ordinal >= rollout.firstOrdinal {
        guard let event = rollout.turns[turn.id], event.offset == turn.offset else { continue }
        if let current = verified[turn.id], !current.derived || rollout.derived { continue }
        verified[turn.id] = VerifiedTurn(index: turn, event: event, derived: rollout.derived)
      }
    }
    var hourly = AgentPlanLocalPeriod()
    var daily = AgentPlanLocalPeriod()
    for row in verified.values {
      for sample in row.event.observations where sample.date <= now {
        guard let model = sample.model ?? (row.event.changedModel ? nil : row.event.model) else { continue }
        if sample.date >= dayStart {
          daily.add(sample.tokens, for: model, bucketStart: calendar.startOfDay(for: sample.date))
        }
        if sample.date >= hourStart, let hour = calendar.dateInterval(of: .hour, for: sample.date)?.start {
          hourly.add(sample.tokens, for: model, bucketStart: hour)
        }
      }
      let turn = row.index
      guard turn.root == nil || turn.root == turn.id, turn.started <= now else { continue }
      if turn.started >= dayStart { daily.tasks.add(turn, firstToken: row.event.firstToken) }
      if turn.started >= hourStart { hourly.tasks.add(turn, firstToken: row.event.firstToken) }
    }
    return AgentPlanLocalSnapshot(hourly: hourly, daily: daily)
  }

  /// 逐行读取候选日志的新内容，利用已核对的头部和文件游标跳过已处理内容。
  /// - Parameters:
  ///   - source: 本次仍被索引认定为 Agent Plan 的会话。
  ///   - since: 仅保留此时刻之后的用量事件，较早快照仍可作为基线。
  private func read(_ source: AgentPlanLocalSource, since: Date) throws -> Rollout {
    guard let file = source.file, let stream = fopen(file.path, "r") else {
      throw CodexQuotaError.transport("无法读取 Agent Plan 会话日志")
    }
    defer { fclose(stream) }
    var info = stat()
    guard fstat(fileno(stream), &info) == 0, (info.st_mode & S_IFMT) == S_IFREG else {
      throw CodexQuotaError.invalidResponse
    }
    let identity = "\(info.st_dev):\(info.st_ino)"
    let modified = Date(
      timeIntervalSince1970: Double(info.st_mtimespec.tv_sec) + Double(info.st_mtimespec.tv_nsec) / 1e9)
    var rollout = rollouts[source.id] ?? Rollout(file: file, identity: identity)
    if rollout.file != file || rollout.identity != identity || rollout.cursor > info.st_size
      || (rollout.cursor == info.st_size && rollout.modified != modified)
    {
      rollout = Rollout(file: file, identity: identity)
    }
    guard fseeko(stream, rollout.cursor, SEEK_SET) == 0 else { throw CodexQuotaError.invalidResponse }
    var line: UnsafeMutablePointer<CChar>?
    var capacity = 0
    defer { free(line) }
    while rollout.matches != false, rollout.cursor < info.st_size {
      let length = getline(&line, &capacity, stream)
      guard length > 0, let line, line[length - 1] == 10, Int64(length) <= info.st_size - rollout.cursor
      else { break }
      let offset = rollout.cursor
      rollout.cursor += Int64(length)
      if offset == 0 {
        let head = decode(line, length: length)
        let meta = head?["payload"] as? [String: Any]
        rollout.matches = head?["type"] as? String == "session_meta"
          && meta?["id"] as? String == source.id
          && meta?["model_provider"] as? String == "arkcli-agent-plan"
        let base = meta?["history_base"] as? [String: Any]
        rollout.firstOrdinal = max(
          base?["end_ordinal_exclusive"] as? Int64 ?? 0,
          meta?["forked_from_ordinal_exclusive"] as? Int64 ?? 0)
        rollout.derived = base != nil || meta?["forked_from_id"] is String
      } else if rollout.matches == true,
        strstr(line, "\"turn_context\"") != nil || strstr(line, "\"event_msg\"") != nil,
        strstr(line, "\"turn_context\"") != nil || strstr(line, "\"token_count\"") != nil
          || strstr(line, "\"task_started\"") != nil || strstr(line, "\"task_complete\"") != nil,
        let entry = decode(line, length: length)
      {
        record(entry, offset: offset, since: since, into: &rollout)
      }
    }
    guard ferror(stream) == 0 else { throw CodexQuotaError.invalidResponse }
    rollout.modified = modified
    let relevant = Set(source.turns.map(\.id))
    rollout.turns = rollout.turns.filter { id, record in
      relevant.contains(id) || id == rollout.activeTurn || !record.observations.isEmpty
    }
    for id in rollout.turns.keys {
      rollout.turns[id]?.observations.removeAll { $0.date < since }
    }
    rollouts[source.id] = rollout
    return rollout
  }

  /// 只解析已通过日志类型预筛选的单行 JSON；非目标记录不构造成对象。
  /// - Parameters:
  ///   - line: 指向完整日志行的字节指针。
  ///   - length: 字节长度，包含末尾换行。
  private func decode(_ line: UnsafePointer<CChar>, length: Int) -> [String: Any]? {
    try? JSONSerialization.jsonObject(with: Data(bytes: line, count: length)) as? [String: Any]
  }

  /// 提取轮次 ID、模型、Token 或首 Token 时间，不保留正文或工具参数。
  /// - Parameters:
  ///   - entry: 已解析的日志行。
  ///   - offset: 该行的字节起点，用于校验轮次开始事件。
  ///   - since: 保存 Token 观察值的最早时刻。
  ///   - rollout: 当前日志的增量解析状态。
  private func record(_ entry: [String: Any], offset: Int64, since: Date, into rollout: inout Rollout) {
    guard let kind = entry["type"] as? String, let payload = entry["payload"] as? [String: Any] else { return }
    if kind == "turn_context",
      let id = payload["turn_id"] as? String, let model = payload["model"] as? String, !model.isEmpty
    {
      var turn = rollout.turns[id, default: ObservedTurn()]
      if let before = turn.model, before != model { turn.changedModel = true }
      turn.model = model
      rollout.turns[id] = turn
      return
    }
    guard kind == "event_msg" else { return }
    switch payload["type"] as? String {
    case "task_started":
      guard let id = payload["turn_id"] as? String else { return }
      rollout.activeTurn = id
      if rollout.turns[id]?.offset != nil { rollout.turns[id] = ObservedTurn() }
      rollout.turns[id, default: ObservedTurn()].offset = offset
    case "task_complete":
      guard let id = payload["turn_id"] as? String, let value = payload["time_to_first_token_ms"] as? Int64,
        rollout.turns[id] != nil
      else { return }
      rollout.turns[id]?.firstToken = value
    case "token_count":
      guard let info = payload["info"] as? [String: Any],
        let total = tokens(info["total_token_usage"]), let last = tokens(info["last_token_usage"])
      else { return }
      var expected = rollout.previous ?? AgentPlanLocalTokens()
      expected.add(last)
      let advances = last.total > 0 && total == expected && total != rollout.previous
      rollout.previous = total
      guard advances, let id = rollout.activeTurn, rollout.turns[id]?.offset != nil,
        let text = entry["timestamp"] as? String,
        let date = timestamp.date(from: text) ?? secondsTimestamp.date(from: text), date >= since
      else { return }
      let model = rollout.turns[id]?.model
      rollout.turns[id]?.observations.append(Observation(date: date, model: model, tokens: last))
    default: break
    }
  }

  /// 解码独立的 Token 指标，必填总数、输入和输出缺失或任一数字为负时丢弃。
  /// - Parameter raw: Codex 日志中累计或最近一次的 Token 对象。
  private func tokens(_ raw: Any?) -> AgentPlanLocalTokens? {
    guard let data = raw as? [String: Any], let input = data["input_tokens"] as? Int64,
      let output = data["output_tokens"] as? Int64, let total = data["total_tokens"] as? Int64
    else { return nil }
    let cacheHit = data["cached_input_tokens"] as? Int64 ?? 0
    let cacheWrite = data["cache_write_input_tokens"] as? Int64 ?? 0
    let reasoning = data["reasoning_output_tokens"] as? Int64 ?? 0
    guard [input, output, total, cacheHit, cacheWrite, reasoning].allSatisfy({ $0 >= 0 }) else { return nil }
    return AgentPlanLocalTokens(
      input: input, cacheHit: cacheHit, cacheWrite: cacheWrite, output: output, reasoning: reasoning, total: total)
  }
}
