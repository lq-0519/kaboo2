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

/// 设置页展示的 Codex 外部模型条目，数组顺序即最终展示顺序。
struct AgentPlanCatalogModel: Equatable {
  /// 模型唯一标识，用于和来源目录及用户覆盖精确匹配。
  let slug: String
  /// 设置页和 Codex 模型选择器展示的名称。
  let name: String
  /// 是否勾选；只有勾选的模型才会在 Codex 模型选择器中显示。
  var isVisible: Bool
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

/// 一次对外部模型顺序和勾选状态的保存请求。
struct AgentPlanModelsEdit {
  /// 按用户期望顺序排列的全部模型；每一项同时携带目标勾选状态。
  let models: [AgentPlanCatalogModel]
}

/// 配置读取流程可执行的编辑类型，用于区分上下文窗口、外部模型和只读刷新。
enum CodexProviderEdit {
  /// 修改单个模型的上下文窗口。
  case window(AgentPlanWindowEdit)
  /// 修改全部外部模型的顺序和可见性。
  case models(AgentPlanModelsEdit)
}

/// 读取一份 Codex 模型目录，生成副本时只改变窗口、顺序和可见性覆盖字段。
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
  /// - Parameters:
  ///   - globalWindow: 来源配置中的全局上下文窗口，用于计算每个模型的默认窗口。
  ///   - overrides: 以模型 ID 为键的逐模型窗口覆盖。
  ///   - personal: 个人 Codex 同 ID 模型的默认窗口，只用于展示和重置。
  ///   - includeHidden: 为真时同时返回隐藏模型，便于保存时保留其已有窗口覆盖。
  func windows(
    globalWindow: Int?,
    overrides: [String: Int],
    personal: [String: Int],
    includeHidden: Bool = false
  ) -> [AgentPlanModelWindow]
  {
    entries.compactMap { entry in
      guard let slug = entry["slug"] as? String, !slug.isEmpty,
        includeHidden || (entry["visibility"] as? String ?? "list") == "list"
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

  /// 读取来源目录中的全部模型，包含当前隐藏的条目，并按 Codex 实际顺序排列。
  /// 排序规则是 priority 升序；priority 相同时保留原始 JSON 数组中的先后顺序。
  func catalogModels() -> [AgentPlanCatalogModel] {
    entries.enumerated().compactMap { index, entry -> (Int, Int, AgentPlanCatalogModel)? in
      guard let slug = entry["slug"] as? String, !slug.isEmpty else { return nil }
      let priority = (entry["priority"] as? NSNumber)?.intValue ?? 10
      let visible = (entry["visibility"] as? String ?? "list") == "list"
      let model = AgentPlanCatalogModel(
        slug: slug,
        name: entry["display_name"] as? String ?? slug,
        isVisible: visible
      )
      return (priority, index, model)
    }
    .sorted { left, right in
      left.0 == right.0 ? left.1 < right.1 : left.0 < right.0
    }
    .map { $0.2 }
  }

  /// 将用户保存的顺序和可见性覆盖合并到来源模型列表。
  /// - Parameters:
  ///   - order: 用户保存的完整模型顺序；空数组表示沿用来源 priority 排序。
  ///   - visibility: 以模型 ID 为键的可见性覆盖；缺少键的模型沿用来源 visibility。
  /// - Returns: 合并后的完整模型列表；来源新增的模型会追加在末尾。
  func resolvedModels(order: [String], visibility: [String: Bool]) -> [AgentPlanCatalogModel] {
    let source = catalogModels()
    let sourceBySlug = Dictionary(
      source.map { ($0.slug, $0) }, uniquingKeysWith: { first, _ in first })
    var resolved: [AgentPlanCatalogModel] = []
    var seen = Set<String>()
    for slug in order {
      guard let sourceModel = sourceBySlug[slug], seen.insert(slug).inserted else { continue }
      var model = sourceModel
      if let isVisible = visibility[slug] { model.isVisible = isVisible }
      resolved.append(model)
    }
    for sourceModel in source where seen.insert(sourceModel.slug).inserted {
      var model = sourceModel
      if let isVisible = visibility[sourceModel.slug] { model.isVisible = isVisible }
      resolved.append(model)
    }
    return resolved
  }

  /// 校验界面提交的完整模型列表，并转换成相对来源目录的最小覆盖。
  /// - Parameter models: 用户按目标顺序提交的全部模型；必须与来源目录的模型 ID 集合完全一致，且至少勾选一个模型。
  /// - Returns: 仅在顺序或勾选状态与来源不同才保存的顺序与可见性覆盖；恢复来源状态时两项都为空。
  func catalogOverrides(for models: [AgentPlanCatalogModel]) throws -> (
    order: [String], visibility: [String: Bool]
  ) {
    let source = catalogModels()
    let sourceSlugs = source.map(\.slug)
    let desiredSlugs = models.map(\.slug)
    guard desiredSlugs.count == sourceSlugs.count,
      Set(desiredSlugs) == Set(sourceSlugs)
    else { throw CodexQuotaError.transport("模型目录已变化，请重新读取后再保存") }
    guard models.contains(where: { $0.isVisible }) else {
      throw CodexQuotaError.transport("至少保留一个外部模型")
    }
    let sourceVisibility = Dictionary(
      source.map { ($0.slug, $0.isVisible) }, uniquingKeysWith: { first, _ in first })
    var visibility: [String: Bool] = [:]
    for model in models {
      if sourceVisibility[model.slug] != model.isVisible {
        visibility[model.slug] = model.isVisible
      }
    }
    return (desiredSlugs == sourceSlugs ? [] : desiredSlugs, visibility)
  }

  /// 在迁移全局值时保留未编辑模型的实际窗口，包括不出现在菜单中的模型。
  /// - Parameters:
  ///   - globalWindow: 迁移前的全局窗口配置，用于补充未单独覆盖模型的窗口值。
  ///   - overrides: 只包含校验过的逐模型窗口覆盖。
  ///   - catalogOrder: 用户保存的外部模型完整顺序；为空时保留来源 priority，非空时按顺序写入 1...N 的 priority。
  ///   - catalogVisibility: 以模型 ID 为键的可见性覆盖；只改动与来源不同的模型。
  /// - Returns: 保留所有未知字段后的完整目录 JSON 数据。
  func data(
    globalWindow: Int?,
    overrides: [String: Int],
    catalogOrder: [String] = [],
    catalogVisibility: [String: Bool] = [:]
  ) throws -> Data {
    var result = document
    let sourceOrder = catalogModels().map(\.slug)
    let orderedSlugs: [String]
    if catalogOrder.isEmpty {
      orderedSlugs = []
    } else {
      var seen = Set<String>()
      let ordered = catalogOrder.filter { sourceOrder.contains($0) && seen.insert($0).inserted }
      let remaining = sourceOrder.filter { seen.insert($0).inserted }
      orderedSlugs = ordered + remaining
    }
    let priorityBySlug = Dictionary(
      uniqueKeysWithValues: orderedSlugs.enumerated().map { offset, slug in
        (slug, offset + 1)
      })
    result["models"] = entries.map { entry in
      var model = entry
      let slug = entry["slug"] as? String ?? ""
      if let value = overrides[slug] ?? Self.baseWindow(entry, globalWindow: globalWindow) {
        model["context_window"] = value
      }
      if let isVisible = catalogVisibility[slug] {
        model["visibility"] = isVisible ? "list" : "hide"
      }
      if let priority = priorityBySlug[slug] {
        model["priority"] = priority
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
