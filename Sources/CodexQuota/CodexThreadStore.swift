import Foundation
import SQLite3

/// 只打开已存在的本地数据库，连接与预编译语句均限于同一次后台操作。
private final class ThreadDatabase {
  /// 当前 SQLite 连接，关闭时释放所有文件锁。
  private let handle: OpaquePointer

  /// 以只读方式打开 url 指向的会话数据库；文件不存在时不会创建。
  init(_ url: URL) throws {
    var db: OpaquePointer?
    guard sqlite3_open_v2(url.path, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK, let db else {
      sqlite3_close(db)
      throw CodexQuotaError.transport("无法打开 \(url.lastPathComponent)")
    }
    handle = db
    sqlite3_busy_timeout(db, 1500)
  }

  /// 本次读取结束后释放数据库连接。
  deinit { sqlite3_close(handle) }

  /// 对只读查询 sql 中的占位符顺序绑定 values，返回每一行的文本列并保留 NULL。
  func query(_ sql: String, _ values: [String?] = []) throws -> [[String?]] {
    var raw: OpaquePointer?
    guard sqlite3_prepare_v2(handle, sql, -1, &raw, nil) == SQLITE_OK, let stmt = raw else {
      throw CodexQuotaError.transport("无法读取 Codex 会话表，请检查桌面版兼容性")
    }
    defer { sqlite3_finalize(stmt) }
    for (index, value) in values.enumerated() {
      let position = Int32(index + 1)
      let code = value.map {
        sqlite3_bind_text(stmt, position, $0, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
      } ?? sqlite3_bind_null(stmt, position)
      guard code == SQLITE_OK else { throw CodexQuotaError.invalidResponse }
    }
    var result: [[String?]] = []
    while true {
      switch sqlite3_step(stmt) {
      case SQLITE_DONE: return result
      case SQLITE_ROW:
        result.append((0..<sqlite3_column_count(stmt)).map { column in
          sqlite3_column_text(stmt, column).map { String(cString: $0) }
        })
      default: throw CodexQuotaError.transport("无法读取会话状态，请稍后重试")
      }
    }
  }
}

/// 只读查询 Codex 会话索引，用于运行状态和 Agent Plan 本机统计。
enum CodexThreadStore {
  /// 桌面进程启动后正在运行的聊天类型，供菜单栏判断并行用量和延后退出。
  struct Activity: Equatable {
    /// 是否存在使用个人额度的聊天。
    var personal = false
    /// 是否存在使用员工席位的聊天。
    var plan = false
    /// 其他正在运行的任务同样需要等待。
    var busy = false
  }

  /// 从 home 下的历史表和排队消息表读取尚未结束的任务，排除上次崩溃遗留的运行标记。
  /// - Parameters:
  ///   - home: Codex 配置主目录，用于定位轮次历史、会话路由和排队消息数据库。
  ///   - launch: 当前 Codex 桌面进程的启动时间，早于该时间的运行标记视为上次异常退出的残留。
  /// - Returns: 是否存在未结束任务，以及运行中的任务分别使用个人额度还是 Agent Plan。
  static func activity(home: URL, launch: Date) throws -> Activity {
    let history = try ThreadDatabase(home.appendingPathComponent("thread_history_1.sqlite"))
    let rows = try history.query("""
      SELECT DISTINCT thread_id FROM thread_turns
      WHERE status = 'inProgress' AND started_at >= CAST(? AS INTEGER)
      """, [String(Int(launch.timeIntervalSince1970))])
    var activity = Activity()
    if !rows.isEmpty {
      activity.busy = true
      let state = try ThreadDatabase(home.appendingPathComponent("state_5.sqlite"))
      for row in rows {
        let routes = try state.query("SELECT model_provider FROM threads WHERE id = ?", [row[0]])
        switch routes.first?[0] {
        case "openai", "codex_quota_http": activity.personal = true
        case "arkcli-agent-plan": activity.plan = true
        default: break
        }
      }
    }
    let queueURL = home.appendingPathComponent("queue_1.sqlite")
    if FileManager.default.fileExists(atPath: queueURL.path) {
      let queue = try ThreadDatabase(queueURL)
      let hasQueueTable = try queue.query(
        "SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = 'queued_items'")
      if !hasQueueTable.isEmpty {
        let pending = try queue.query("SELECT 1 FROM queued_items LIMIT 1")
        if !pending.isEmpty { activity.busy = true }
      }
    }
    return activity
  }

  /// 查找当前仍标为 Agent Plan 且在统计期有活动的本机日志，并读取轮次起点和执行状态。
  /// - Parameters:
  ///   - home: 当前 Codex 配置主目录，仅接受其会话和归档目录中的日志。
  ///   - since: 最早统计时刻，保留跨过此时刻且尚未完成或刚完成的轮次。
  static func agentPlanSources(home: URL, since: Date) throws -> [AgentPlanLocalSource] {
    let state = try ThreadDatabase(home.appendingPathComponent("state_5.sqlite"))
    let history = try ThreadDatabase(home.appendingPathComponent("thread_history_1.sqlite"))
    let after = String(Int(since.timeIntervalSince1970))
    let candidates = try state.query("""
      SELECT id,          -- 会话 ID
             rollout_path -- 本机 JSONL 路径
      FROM threads
      WHERE model_provider = 'arkcli-agent-plan' AND updated_at >= CAST(? AS INTEGER)
      ORDER BY id
      """, [after])
    let roots = ["sessions", "archived_sessions"].map {
      home.appendingPathComponent($0, isDirectory: true).resolvingSymlinksInPath().path + "/"
    }
    return try candidates.compactMap { row in
      guard let id = row[0] else { return nil }
      let file = row[1].flatMap { path -> URL? in
        guard path.hasPrefix("/") else { return nil }
        let file = URL(fileURLWithPath: path).resolvingSymlinksInPath()
        return file.pathExtension == "jsonl" && roots.contains(where: { file.path.hasPrefix($0) }) ? file : nil
      }
      let turns = try history.query("""
        SELECT turn_id,             -- 轮次 ID
               root_turn_id,        -- 主轮次 ID
               started_at,          -- 开始时间（Unix 秒）
               status,              -- 执行状态
               duration_ms,         -- 整轮耗时（毫秒）
               rollout_ordinal,     -- 轮次起点的日志序号
               rollout_byte_offset -- 轮次起点的日志字节偏移
        FROM thread_turns
        WHERE thread_id = ? AND
          (started_at >= CAST(? AS INTEGER) OR completed_at >= CAST(? AS INTEGER) OR status = 'inProgress')
        """, [id, after, after])
      return AgentPlanLocalSource(id: id, file: file, turns: turns.compactMap { turn in
        guard let key = turn[0], let start = turn[2].flatMap(Double.init), start.isFinite,
          let status = turn[3], let ordinal = turn[5].flatMap(Int64.init), ordinal >= 0,
          let offset = turn[6].flatMap(Int64.init), offset >= 0
        else { return nil }
        return AgentPlanLocalTurn(
          id: key, root: turn[1], started: Date(timeIntervalSince1970: start), status: status,
          duration: turn[4].flatMap(Int64.init), ordinal: ordinal, offset: offset)
      })
    }
  }
}
