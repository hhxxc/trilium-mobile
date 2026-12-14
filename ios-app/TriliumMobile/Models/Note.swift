import Foundation

/// Trilium 笔记（对齐 ETAPI /etapi/notes/{id} 返回）
struct Note: Codable, Identifiable, Equatable {
    let noteId: String
    let title: String
    let type: String
    let mime: String?
    let isProtected: Bool?
    let isArchived: Bool?
    let blobId: String?
    let childNoteIds: [String]?
    let parentNoteIds: [String]?
    let parentBranchIds: [String]?
    let childBranchIds: [String]?
    let attributes: [Attribute]?
    let dateCreated: String?
    let dateModified: String?
    let utcDateCreated: String?
    let utcDateModified: String?

    var id: String { noteId }

    /// 是否文件夹（text/code/render/image/file 等是内容笔记；book 等是容器）
    var isContainer: Bool {
        type == "book" || type == "noteMap" || type == "search" || type == "relationMap"
    }

    /// 冲突比对用的版本戳：服务端改过它就会变（保存前拿它跟本地基准比）
    /// ⚠️ 取 utc 字段为准：dateModified 是本地时区字符串，跨端比对会错
    var versionStamp: String? {
        if let s = utcDateModified, !s.isEmpty { return s }
        if let s = dateModified, !s.isEmpty { return s }
        return nil
    }

    /// 两类：
    ///   1. id 以 `_` 开头 —— 根下那个「隐藏的笔记」(`_hidden`)、`_share`、`_options`、
    ///      搜索历史、SQL 控制台、AI 对话…全是引擎自己的数据，不是用户内容；
    ///   2. 带 `#hideInNoteTree` 标签 —— Trilium 官方的「树里不显示」约定。
    var isSystemNote: Bool {
        if noteId.hasPrefix("_") { return true }
        if let attrs = attributes,
           attrs.contains(where: { $0.type == "label" && $0.name == "hideInNoteTree" }) {
            return true
        }
        return false
    }

    /// 展示用的修改时间（原样字符串，避免时区换算出错）
    var modifiedDisplay: String {
        guard let raw = dateModified, !raw.isEmpty else { return "" }
        let s = raw.replacingOccurrences(of: "T", with: " ").replacingOccurrences(of: "Z", with: "")
        if s.count >= 16 { return String(s.prefix(16)) }
        return s
    }

    // 缓存 formatter / 解析器（创建开销大，不能每次求值新建）
    private static let isoParser: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()
    private static let isoParserNoFrac: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        return f
    }()
    private static let timeFormatter: DateFormatter = {
        let f = DateFormatter(); f.dateFormat = "HH:mm"; return f
    }()
    private static let dateFormatter: DateFormatter = {
        let f = DateFormatter(); f.dateFormat = "yyyy-MM-dd"; return f
    }()

    /// dateModified 解析成本地 Date（分组/相对时间共用；解析失败返回 nil）
    ///
    /// ⚠️ 性能（2026-10-22 深度优化）：ISO8601DateFormatter 解析很贵，
    ///    而列表每行每次 body 重算都会调它（滚动一屏几十次）。
    ///    按原始字符串缓存解析结果（笔记不可变，字符串相同 = 时间相同）。
    private static let parsedDateCache: NSCache<NSString, NSDate> = {
        let c = NSCache<NSString, NSDate>()
        c.countLimit = 800
        return c
    }()

    var modifiedDate: Date? {
        guard let raw = dateModified, !raw.isEmpty else { return nil }
        let key = raw as NSString
        if let hit = Self.parsedDateCache.object(forKey: key) { return hit as Date }
        guard let d = Self.isoParser.date(from: raw) ?? Self.isoParserNoFrac.date(from: raw) else {
            return nil
        }
        Self.parsedDateCache.setObject(d as NSDate, forKey: key)
        return d
    }

    /// 列表展示的友好时间：今天 HH:mm，昨天「昨天」，更早日期（本地时区，修正 UTC+8 差 8 小时）
    var friendlyModified: String {
        guard let d = modifiedDate else { return modifiedDisplay }
        let cal = Calendar.current
        if cal.isDateInToday(d) { return Self.timeFormatter.string(from: d) }
        if cal.isDateInYesterday(d) { return "昨天" }
        return Self.dateFormatter.string(from: d)
    }
}

/// 笔记属性（label/relation）
struct Attribute: Codable, Equatable {
    let attributeId: String?
    let noteId: String?
    let type: String?
    let name: String?
    let value: String?
    let isInheritable: Bool?
}

extension Note {
    /// 收藏标记的 attributeId（收藏 = 一条 name 为 bookmarked 的 label）
    var bookmarkAttributeId: String? {
        attributes?.first { $0.type == "label" && $0.name == "bookmarked" }?.attributeId
    }

    var isBookmarked: Bool { bookmarkAttributeId != nil }
}

/// ETAPI 搜索响应（TriliumNext v0.106 起合并进 GET /etapi/notes?search=…）
struct SearchResponse: Codable {
    let results: [Note]?
}

/// ETAPI 创建笔记响应 { note, branch }
struct CreateNoteResponse: Codable {
    let note: Note
    let branch: Branch?
}

struct Branch: Codable {
    let branchId: String?
    let noteId: String?
    let parentNoteId: String?
}

/// ETAPI `GET /etapi/notes/history` 的一条变更记录（v0.106）。
/// ⚠️ 服务端返回的是**下划线混排**的字段名（current_isDeleted / current_title …），
///    Swift 的默认键名策略不认，必须显式 CodingKeys，否则整条解不出来。
struct RecentChange: Codable {
    let noteId: String
    let title: String?
    let currentTitle: String?
    let currentIsDeleted: Bool
    let currentDeleteId: String?
    let currentIsProtected: Bool?
    let utcDate: String?
    let date: String?
    let canBeUndeleted: Bool?

    enum CodingKeys: String, CodingKey {
        case noteId
        case title
        case currentTitle = "current_title"
        case currentIsDeleted = "current_isDeleted"
        case currentDeleteId = "current_deleteId"
        case currentIsProtected = "current_isProtected"
        case utcDate
        case date
        case canBeUndeleted
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        noteId = try c.decode(String.self, forKey: .noteId)
        title = try c.decodeIfPresent(String.self, forKey: .title)
        currentTitle = try c.decodeIfPresent(String.self, forKey: .currentTitle)
        currentIsDeleted = try c.decodeIfPresent(Bool.self, forKey: .currentIsDeleted) ?? false
        currentDeleteId = try c.decodeIfPresent(String.self, forKey: .currentDeleteId)
        currentIsProtected = try c.decodeIfPresent(Bool.self, forKey: .currentIsProtected)
        utcDate = try c.decodeIfPresent(String.self, forKey: .utcDate)
        date = try c.decodeIfPresent(String.self, forKey: .date)
        canBeUndeleted = try c.decodeIfPresent(Bool.self, forKey: .canBeUndeleted)
    }
}

/// ETAPI app-info 响应
struct AppInfo: Codable {
    let appVersion: String?
    let dbVersion: Int?
    let syncVersion: Int?
    let buildDate: String?
    let buildRevision: String?
}
