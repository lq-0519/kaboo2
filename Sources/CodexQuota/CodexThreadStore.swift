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

/// 仅读取运行中会话的提供方，不读取消息正文或修改会话记录。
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

  /// 从 home 下的历史表读取 launch 后尚未完成的轮次，排除上次崩溃遗留的运行标记。
  static func activity(home: URL, launch: Date) throws -> Activity {
    let history = try ThreadDatabase(home.appendingPathComponent("thread_history_1.sqlite"))
    let rows = try history.query("""
      SELECT DISTINCT thread_id FROM thread_turns
      WHERE status = 'inProgress' AND started_at >= CAST(? AS INTEGER)
      """, [String(Int(launch.timeIntervalSince1970))])
    var activity = Activity()
    guard !rows.isEmpty else { return activity }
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
    return activity
  }
}
