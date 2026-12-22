import Foundation

/// 设置页展示的单个公司模型窗口，不包含模型指令或服务凭证。
struct AgentPlanModelWindow: Equatable {
  /// 公司与个人目录用于精确匹配模型的 ID，不使用可能重名的展示名称。
  let slug: String
  /// 公司目录中的展示名称。
  let name: String
  /// 快照中此模型当前配置的原始窗口，未扣除 Codex 的预留比例。
  let window: Int?
  /// 撤销逐模型覆盖后生效的 Agent Plan 窗口，包含原有全局设置，不受当前覆盖值影响。
  let companyDefault: Int?
  /// 公司目录声明的窗口上限，用于拒绝会被 Codex 截断的输入。
  let maximum: Int?
  /// 本机公司模型目录声明的输入类型，不代表服务端实时可用性。
  let inputModalities: [String]
  /// 个人 Codex 同 ID 模型的原始默认窗口；没有对应条目时为空。
  let personalDefault: Int?
  /// 该模型是否有本工具单独保存的窗口。
  let isOverridden: Bool

  /// 只有已找到且不超过公司上限的个人默认值才可以一键恢复。
  var resettableWindow: Int? {
    guard let personalDefault, personalDefault <= (maximum ?? Int(Int32.max)) else { return nil }
    return personalDefault
  }
}

/// 一次对单个公司模型的窗口修改，工作线程按最新目录重新验证。
struct AgentPlanWindowEdit {
  /// 指定正整数、使用个人默认值、或撤销该模型的覆盖以跟随公司配置。
  enum Target {
    case custom(Int)
    case personalDefault
    case companyDefault
  }

  /// 设置页选中的公司模型 ID。
  let slug: String
  /// 用户明确请求的操作；重置不直接信任界面回显的旧值。
  let target: Target
}

/// 读取一份 Codex 模型目录，生成副本时只改变各条目的原始上下文窗口。
struct AgentPlanContextCatalog {
  /// 桌面目录优先，缺少指定模型时才尝试 CLI 缓存。
  static let personalCacheNames = ["models_cache.codex_work_desktop.json", "models_cache.json"]
  /// 配置中已有的完整目录，生成副本时保留未识别的顶层字段。
  private let document: [String: Any]
  /// 原始模型条目，保留排序、可见性、压缩阈值、能力等全部字段。
  private let entries: [[String: Any]]

  /// 从 url 读取目录并检查基本结构，缺失或损坏时不生成覆盖文件。
  init(url: URL) throws {
    guard let data = try? Data(contentsOf: url),
      let document = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
      let entries = document["models"] as? [[String: Any]], !entries.isEmpty
    else { throw CodexQuotaError.transport("无法读取公司模型目录") }
    self.document = document
    self.entries = entries
  }

  /// 从 home 下的个人模型缓存读取各 ID 的默认窗口，不读最大窗口或公司模型目录。
  static func personalDefaults(in home: URL) -> [String: Int] {
    var windows: [String: Int] = [:]
    for name in personalCacheNames {
      guard let catalog = try? Self(url: home.appendingPathComponent(name)) else { continue }
      for entry in catalog.entries {
        guard let slug = entry["slug"] as? String, windows[slug] == nil,
          let window = entry["context_window"] as? Int, window > 0
        else { continue }
        windows[slug] = window
      }
    }
    return windows
  }

  /// 按 globalWindow 计算公司默认窗口，再叠加按模型 ID 存储的 overrides 得到当前窗口。
  /// personal 提供同 ID 的个人默认窗口，只用于展示和重置，不影响公司默认值。
  func windows(globalWindow: Int?, overrides: [String: Int], personal: [String: Int])
    -> [AgentPlanModelWindow]
  {
    entries.compactMap { entry in
      guard let slug = entry["slug"] as? String, !slug.isEmpty,
        (entry["visibility"] as? String ?? "list") == "list"
      else { return nil }
      let companyDefault = Self.baseWindow(entry, globalWindow: globalWindow)
      return AgentPlanModelWindow(
        slug: slug, name: entry["display_name"] as? String ?? slug,
        window: overrides[slug] ?? companyDefault, companyDefault: companyDefault,
        maximum: entry["max_context_window"] as? Int,
        inputModalities: entry["input_modalities"] as? [String] ?? [],
        personalDefault: personal[slug], isOverridden: overrides[slug] != nil)
    }
  }

  /// 在迁移全局值时保留未编辑模型的实际窗口，包括不出现在菜单中的模型。
  /// globalWindow 是迁移前的全局配置；overrides 只包含校验过的逐模型窗口。
  func data(globalWindow: Int?, overrides: [String: Int]) throws -> Data {
    var result = document
    result["models"] = entries.map { entry in
      var model = entry
      let slug = entry["slug"] as? String ?? ""
      if let value = overrides[slug] ?? Self.baseWindow(entry, globalWindow: globalWindow) {
        model["context_window"] = value
      }
      return model
    }
    return try JSONSerialization.data(withJSONObject: result, options: [.sortedKeys])
  }

  /// 计算 entry 在迁移前实际配置的原始窗口；Codex 会将 globalWindow 限制到该模型声明的上限。
  private static func baseWindow(_ entry: [String: Any], globalWindow: Int?) -> Int? {
    guard let globalWindow else { return entry["context_window"] as? Int }
    return min(globalWindow, entry["max_context_window"] as? Int ?? globalWindow)
  }
}
