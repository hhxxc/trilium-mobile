import Foundation

/// 本地镜像库（双端同步的「本地一侧」）。
///
/// 设计目标：UI 的**唯一数据源**。打开 App 先读这里（秒开、断网可看），
/// 后台同步引擎再把服务端的变更搬进来、把本地改动推上去。
///
/// 与旧 `NoteCache` 的区别（别再混用）：
///   - NoteCache 是「看过才存」的缓存，放在 Caches 目录，会被系统清、会被 200MB 淘汰；
///   - MirrorStore 是**全量镜像**，放在 Application Support，不淘汰、不被系统清，
///     只有用户在设置页主动清才清。
///
/// 目录结构：
///   Application Support/TriliumMirror/
///     index.json          全量笔记元数据（[noteId: MirrorNote]）
///     content/<id>.txt    文本类正文（text/code/render/mermaid…）
///     blob/<key>          二进制（image/file 笔记正文、附件、图片）——永久缓存
final class MirrorStore {
    static let shared = MirrorStore()

    /// 镜像内容变了（UI 据此重读）。一律主线程发。
    static let changed = Notification.Name("trilium.mirrorChanged")

    private let fm = FileManager.default
    private var root: URL {
        fm.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("TriliumMirror", isDirectory: true)
    }
    private var contentDir: URL { root.appendingPathComponent("content", isDirectory: true) }
    private var blobDir: URL { root.appendingPathComponent("blob", isDirectory: true) }
    private var indexURL: URL { root.appendingPathComponent("index.json") }

    /// 磁盘 IO 专用串行队列（写 index/正文/二进制都走这里，别占主线程）。
    /// ⚠️ 与 NoteCache 同理：写盘必须串行，否则会互相覆盖。
    private let ioQueue = DispatchQueue(label: "trilium.mirror.io", qos: .utility)

    /// 内存表（读写都要拿锁；UI 读是同步内存操作，不碰磁盘）
    private var notes: [String: MirrorNote] = [:]
    private let lock = NSLock()
    private var loaded = false

    /// index.json 落盘节流：元数据变更很频繁（一次增量拉几百条），
    /// 不能每条都写一遍几 MB 的 JSON。
    private var dirty = false
    private var lastFlushAt = Date.distantPast
    private static let flushInterval: TimeInterval = 30

    /// 正文内存缓存（刚写/刚读的正文，避免反复读盘）
    private let contentCache: NSCache<NSString, NSString> = {
        let c = NSCache<NSString, NSString>()
        c.countLimit = 60
        return c
    }()

    /// 二进制内存缓存（大图别反复解码前先别读盘）
    private let blobCache: NSCache<NSString, NSData> = {
        let c = NSCache<NSString, NSData>()
        c.totalCostLimit = 48 * 1024 * 1024
        return c
    }()

    private init() {
        try? fm.createDirectory(at: contentDir, withIntermediateDirectories: true)
        try? fm.createDirectory(at: blobDir, withIntermediateDirectories: true)
        // ⚠️ Application Support 默认会被 iCloud 备份带走 —— 镜像可能有几百 MB，
        //    备份既慢又占空间，而且它随时能从服务端重建。必须排除。
        var url = root
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? url.setResourceValues(values)
    }

    // MARK: - 启动加载 / 旧缓存迁移

    /// 启动时调用一次：读 index.json（没有就空表），并把旧 NoteCache 里已有的
    /// 正文/二进制搬过来（老用户不用重新下载一遍）。
    /// 读盘是同步的：index.json 几 MB 也就几十毫秒，换来「第一帧就有数据」，
    /// 比异步加载再发通知简单可靠得多。
    func loadIfNeeded() {
        lock.lock()
        if loaded { lock.unlock(); return }
        loaded = true
        lock.unlock()

        if let data = try? Data(contentsOf: indexURL),
           let decoded = try? JSONDecoder().decode([String: MirrorNote].self, from: data) {
            lock.lock()
            notes = decoded
            lock.unlock()
            AppLogger.shared.log("镜像库加载：\(decoded.count) 条笔记")
        } else {
            AppLogger.shared.log("镜像库为空（首次使用或已清空）")
        }
        migrateLegacyCacheIfNeeded()
    }

    /// 把 Caches/TriliumCache 里的正文、二进制、版本戳搬进镜像库（只做一次）。
    private func migrateLegacyCacheIfNeeded() {
        let key = "trilium.mirror.migratedFromCache"
        guard !UserDefaults.standard.bool(forKey: key) else { return }
        UserDefaults.standard.set(true, forKey: key)

        let cacheRoot = fm.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("TriliumCache", isDirectory: true)
        let oldContent = cacheRoot.appendingPathComponent("content", isDirectory: true)
        let oldBlob = cacheRoot.appendingPathComponent("blob", isDirectory: true)

        var moved = 0
        if let files = try? fm.contentsOfDirectory(at: oldContent, includingPropertiesForKeys: nil) {
            for f in files where f.pathExtension == "txt" {
                let id = f.deletingPathExtension().lastPathComponent
                let dst = contentURL(id)
                guard !fm.fileExists(atPath: dst.path) else { continue }
                if (try? fm.copyItem(at: f, to: dst)) != nil { moved += 1 }
            }
        }
        if let files = try? fm.contentsOfDirectory(at: oldBlob, includingPropertiesForKeys: nil) {
            for f in files {
                let dst = blobDir.appendingPathComponent(f.lastPathComponent)
                guard !fm.fileExists(atPath: dst.path) else { continue }
                try? fm.copyItem(at: f, to: dst)
            }
        }
        // 旧版本戳 → 镜像的 contentStamp（否则迁移过来的正文会被当成「没镜像过」重下）
        if let data = try? Data(contentsOf: cacheRoot.appendingPathComponent("stamps.json")),
           let stamps = try? JSONDecoder().decode([String: String].self, from: data) {
            lock.lock()
            for (id, stamp) in stamps where notes[id] != nil {
                notes[id]?.contentStamp = stamp
            }
            lock.unlock()
            markDirty()
        }
        if moved > 0 {
            AppLogger.shared.log("镜像库迁移旧缓存：\(moved) 篇正文")
        }
    }

    // MARK: - 读（UI 侧）

    var isEmpty: Bool {
        lock.lock(); defer { lock.unlock() }
        return notes.isEmpty
    }

    var count: Int {
        lock.lock(); defer { lock.unlock() }
        return notes.count
    }

    /// 已镜像正文的笔记数（设置页展示同步进度用）
    var contentMirroredCount: Int {
        lock.lock(); defer { lock.unlock() }
        return notes.values.filter { $0.contentStamp != nil }.count
    }

    func note(_ id: String) -> Note? {
        lock.lock(); defer { lock.unlock() }
        guard let m = notes[id], !m.isDeleted else { return nil }
        return m.asNote
    }

    /// 元数据（含墓碑），同步引擎内部用
    func mirrorNote(_ id: String) -> MirrorNote? {
        lock.lock(); defer { lock.unlock() }
        return notes[id]
    }

    /// 最近修改（本地排序，不联网）。列表首页直接用它，秒开。
    func recent(limit: Int) -> [Note] {
        lock.lock()
        let all = notes.values.filter { !$0.isDeleted && !$0.isSystem }
        lock.unlock()
        let sorted = all.sorted { ($0.utcDateModified ?? "") > ($1.utcDateModified ?? "") }
        return sorted.prefix(limit).map { $0.asNote }
    }

    /// 某个父笔记下的直接子笔记（本地，不联网）。
    /// 返回 nil 表示「镜像里没有这个父节点的结构」或「子级没同步全」，调用方应回退网络。
    /// ⚠️ 宁可回退网络也不能给残缺的树：增量同步只取最近改过的 N 条，
    ///    首次全量若被 limit 截断，就会出现「父节点认识、子节点没同步下来」的情况。
    ///    那种时候给半棵树比转一圈圈更糟（用户会以为笔记丢了）。
    func children(of parentId: String) -> [Note]? {
        lock.lock()
        guard let parent = notes[parentId] else { lock.unlock(); return nil }
        let ids = parent.childNoteIds
        // 有子级在镜像里**完全不存在**（没同步下来）→ 整棵树回退网络。
        // ⚠️ 下划线开头的系统笔记（_hidden/_share…）在解码阶段就被过滤掉了，永远不在镜像里，
        //    不能算「缺失」，否则根目录每次都会回退网络，秒开就没了。
        var missing = false
        for id in ids where !id.hasPrefix("_") && notes[id] == nil { missing = true; break }
        if missing { lock.unlock(); return nil }
        // 存在但已打墓碑 / 是系统笔记 → 正常过滤掉（不算缺失）
        let kids = ids.compactMap { notes[$0] }.filter { !$0.isDeleted && !$0.isSystem }
        lock.unlock()
        // 保持服务端给的顺序（childNoteIds 本身就是有序的）
        var byId: [String: MirrorNote] = [:]
        for k in kids { byId[k.noteId] = k }
        return ids.compactMap { byId[$0]?.asNote }
    }

    /// 收藏（本地）
    func bookmarked(limit: Int) -> [Note] {
        lock.lock()
        let all = notes.values.filter { !$0.isDeleted && !$0.isSystem && $0.isBookmarked }
        lock.unlock()
        return all.sorted { ($0.utcDateModified ?? "") > ($1.utcDateModified ?? "") }
            .prefix(limit).map { $0.asNote }
    }

    /// 同步引擎用：还需要镜像正文的文本类笔记（按最近修改倒序）。
    /// 判定口径 = 本地正文的戳 ≠ 服务端元数据的戳（含「从没镜像过」）。
    /// 加密笔记（isProtected）读不到内容，直接排除。
    func textNotesNeedingContent() -> [MirrorNote] {
        lock.lock()
        let list = notes.values.filter { m in
            guard !m.isDeleted, !m.isProtected, m.isTextContent else { return false }
            guard let stamp = m.versionStamp else { return true }
            return m.contentStamp != stamp
        }
        lock.unlock()
        return list.sorted { ($0.utcDateModified ?? "") > ($1.utcDateModified ?? "") }
    }

    /// 同步引擎用：镜像里所有未打墓碑的 noteId（对账时找「本地有、服务端没有」）
    func allNoteIds() -> [String] {
        lock.lock(); defer { lock.unlock() }
        return notes.values.filter { !$0.isDeleted }.map { $0.noteId }
    }

    /// 本地搜索：标题 + 正文全文（不联网）。
    /// ⚠️ 正文要读盘，必须在后台线程跑（async），别在主线程扫几千个文件。
    func search(_ query: String, limit: Int = 100) async -> [Note] {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !q.isEmpty else { return [] }
        lock.lock()
        let snapshot = notes.values.filter { !$0.isDeleted && !$0.isSystem }
        lock.unlock()

        return await withCheckedContinuation { (cont: CheckedContinuation<[Note], Never>) in
            ioQueue.async { [weak self] in
                guard let self = self else { cont.resume(returning: [Note]()); return }
                var titleHits: [MirrorNote] = []
                var contentHits: [MirrorNote] = []
                for m in snapshot {
                    if m.title.lowercased().contains(q) {
                        titleHits.append(m)
                        continue
                    }
                    // 正文只扫文本类；图片/文件笔记没有可搜的文本
                    guard m.isTextContent, m.contentStamp != nil else { continue }
                    guard let text = self.readContentFromDisk(m.noteId),
                          text.lowercased().contains(q) else { continue }
                    contentHits.append(m)
                }
                let merged = (titleHits + contentHits)
                    .sorted { ($0.utcDateModified ?? "") > ($1.utcDateModified ?? "") }
                cont.resume(returning: merged.prefix(limit).map { $0.asNote })
            }
        }
    }

    // MARK: - 正文 / 二进制

    private func contentURL(_ id: String) -> URL {
        contentDir.appendingPathComponent("\(id).txt")
    }

    private func blobURL(_ key: String) -> URL {
        blobDir.appendingPathComponent(key)
    }

    /// 读正文（先内存后磁盘）
    func loadContent(_ id: String) -> String? {
        if let hit = contentCache.object(forKey: id as NSString) { return hit as String }
        guard let text = readContentFromDisk(id) else { return nil }
        contentCache.setObject(text as NSString, forKey: id as NSString)
        return text
    }

    private func readContentFromDisk(_ id: String) -> String? {
        try? String(contentsOf: contentURL(id), encoding: .utf8)
    }

    func hasContent(_ id: String) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return notes[id]?.contentStamp != nil
    }

    /// 本地正文对应的服务端版本戳（nil = 没镜像过正文）
    func contentStamp(_ id: String) -> String? {
        lock.lock(); defer { lock.unlock() }
        return notes[id]?.contentStamp
    }

    /// 存正文。stamp 传 nil 表示「本地编辑产生的正文，不知道服务端新戳」——
    /// 保持旧戳，下次同步会发现戳对不上而重新拉服务端版校正（与 NoteCache 同一套约定）。
    func saveContent(_ id: String, text: String, stamp: String?) {
        contentCache.setObject(text as NSString, forKey: id as NSString)
        ioQueue.async { [weak self] in
            guard let self = self else { return }
            try? text.write(to: self.contentURL(id), atomically: true, encoding: .utf8)
        }
        lock.lock()
        if notes[id] == nil {
            // 正文先到、元数据还没到（极少见）：建一个占位，避免丢内容
            notes[id] = MirrorNote(placeholder: id)
        }
        if let s = stamp, !s.isEmpty { notes[id]?.contentStamp = s }
        lock.unlock()
        markDirty()
    }

    func loadBlob(_ key: String) -> Data? {
        if let hit = blobCache.object(forKey: key as NSString) { return hit as Data }
        guard let data = try? Data(contentsOf: blobURL(key)) else { return nil }
        blobCache.setObject(data as NSData, forKey: key as NSString, cost: data.count)
        return data
    }

    func hasBlob(_ key: String) -> Bool {
        fm.fileExists(atPath: blobURL(key).path)
    }

    /// 存二进制（永久缓存，不淘汰）
    func saveBlob(_ key: String, data: Data) {
        blobCache.setObject(data as NSData, forKey: key as NSString, cost: data.count)
        ioQueue.async { [weak self] in
            guard let self = self else { return }
            try? data.write(to: self.blobURL(key), options: .atomic)
        }
    }

    // MARK: - 写（同步引擎侧）

    /// 合并服务端元数据。已存在且服务端内容没变 → 不动（省得重发通知、UI 重排）。
    /// ⚠️ 墓碑可以在这里「复活」：搜索接口永远不返回已删除的笔记，
    ///    所以服务端又把某条笔记返回给我们 = 它已经被恢复了。
    @discardableResult
    func upsert(_ incoming: [Note], notify: Bool = true) -> Int {
        guard !incoming.isEmpty else { return 0 }
        var changed = 0
        lock.lock()
        for n in incoming {
            guard !n.isSystemNote else { continue }
            var m = notes[n.noteId] ?? MirrorNote(placeholder: n.noteId)
            let revived = m.isDeleted
            if revived { m.isDeleted = false }
            if m.applyMetadata(n) || revived {
                notes[n.noteId] = m
                changed += 1
            }
        }
        lock.unlock()
        if changed > 0 {
            markDirty()
            if notify { Self.postChanged() }
        }
        return changed
    }

    /// 打墓碑（服务端已删除）。保留正文文件，用户在服务端回收站恢复后还能直接用。
    func markDeleted(_ ids: [String]) {
        guard !ids.isEmpty else { return }
        var changed = 0
        lock.lock()
        for id in ids {
            guard var m = notes[id], !m.isDeleted else { continue }
            m.isDeleted = true
            notes[id] = m
            changed += 1
        }
        lock.unlock()
        if changed > 0 {
            markDirty()
            Self.postChanged()
        }
    }

    /// 彻底删除（元数据 + 正文 + 二进制）。仅用于「确认服务端已不存在」的对账清理。
    func removeNote(_ id: String) {
        lock.lock()
        notes[id] = nil
        lock.unlock()
        contentCache.removeObject(forKey: id as NSString)
        blobCache.removeObject(forKey: id as NSString)
        ioQueue.async { [weak self] in
            guard let self = self else { return }
            try? self.fm.removeItem(at: self.contentURL(id))
            try? self.fm.removeItem(at: self.blobURL(id))
        }
        markDirty()
        Self.postChanged()
    }

    /// 清空整个镜像库（设置页「重置本地镜像」）。待同步队列不动（那是真实数据）。
    func clearAll() {
        lock.lock()
        notes = [:]
        lock.unlock()
        contentCache.removeAllObjects()
        blobCache.removeAllObjects()
        ioQueue.sync { [weak self] in
            guard let self = self else { return }
            try? self.fm.removeItem(at: self.root)
            try? self.fm.createDirectory(at: self.contentDir, withIntermediateDirectories: true)
            try? self.fm.createDirectory(at: self.blobDir, withIntermediateDirectories: true)
        }
        UserDefaults.standard.set(true, forKey: "trilium.mirror.migratedFromCache")
        markDirty(force: true)
        Self.postChanged()
    }

    func totalSize() -> Int64 {
        var size: Int64 = 0
        if let e = fm.enumerator(at: root, includingPropertiesForKeys: [.fileSizeKey]) {
            for case let url as URL in e {
                size += Int64((try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
            }
        }
        return size
    }

    // MARK: - 落盘

    private func markDirty(force: Bool = false) {
        lock.lock()
        dirty = true
        let now = Date()
        let shouldFlush = force || now.timeIntervalSince(lastFlushAt) > Self.flushInterval
        if shouldFlush { lastFlushAt = now; dirty = false }
        let snapshot: [String: MirrorNote]? = shouldFlush ? notes : nil
        lock.unlock()
        guard let snapshot = snapshot else { return }
        ioQueue.async { [weak self] in
            guard let self = self else { return }
            guard let data = try? JSONEncoder().encode(snapshot) else { return }
            try? data.write(to: self.indexURL, options: .atomic)
        }
    }

    /// 进后台/退出前强制落盘（RootView 调用），避免丢最后一批元数据
    func flush() {
        lock.lock()
        guard dirty else { lock.unlock(); return }
        dirty = false
        lastFlushAt = Date()
        let snapshot = notes
        lock.unlock()
        ioQueue.async { [weak self] in
            guard let self = self else { return }
            guard let data = try? JSONEncoder().encode(snapshot) else { return }
            try? data.write(to: self.indexURL, options: .atomic)
        }
    }

    private static func postChanged() {
        DispatchQueue.main.async {
            NotificationCenter.default.post(name: MirrorStore.changed, object: nil)
        }
    }
}

// MARK: - 镜像条目

/// 镜像里的一条笔记元数据。
/// ⚠️ 解码必须容错：老版本写下的 index.json 可能缺字段，整表解不出来就等于镜像清零。
struct MirrorNote: Codable {
    var noteId: String
    var title: String
    var type: String
    var mime: String?
    var isProtected: Bool
    var isArchived: Bool
    var parentNoteIds: [String]
    var childNoteIds: [String]
    var parentBranchIds: [String]
    var attributes: [Attribute]
    var dateCreated: String?
    var dateModified: String?
    var utcDateCreated: String?
    var utcDateModified: String?

    /// 本地正文对应的服务端版本戳（nil = 正文没镜像过）
    var contentStamp: String?
    /// 墓碑：服务端已删除（正文文件保留，等服务端恢复）
    var isDeleted: Bool

    init(placeholder id: String) {
        noteId = id
        title = ""
        type = "text"
        mime = nil
        isProtected = false
        isArchived = false
        parentNoteIds = []
        childNoteIds = []
        parentBranchIds = []
        attributes = []
        dateCreated = nil
        dateModified = nil
        utcDateCreated = nil
        utcDateModified = nil
        contentStamp = nil
        isDeleted = false
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        noteId = try c.decode(String.self, forKey: .noteId)
        title = try c.decodeIfPresent(String.self, forKey: .title) ?? ""
        type = try c.decodeIfPresent(String.self, forKey: .type) ?? "text"
        mime = try c.decodeIfPresent(String.self, forKey: .mime)
        isProtected = try c.decodeIfPresent(Bool.self, forKey: .isProtected) ?? false
        isArchived = try c.decodeIfPresent(Bool.self, forKey: .isArchived) ?? false
        parentNoteIds = try c.decodeIfPresent([String].self, forKey: .parentNoteIds) ?? []
        childNoteIds = try c.decodeIfPresent([String].self, forKey: .childNoteIds) ?? []
        parentBranchIds = try c.decodeIfPresent([String].self, forKey: .parentBranchIds) ?? []
        attributes = try c.decodeIfPresent([Attribute].self, forKey: .attributes) ?? []
        dateCreated = try c.decodeIfPresent(String.self, forKey: .dateCreated)
        dateModified = try c.decodeIfPresent(String.self, forKey: .dateModified)
        utcDateCreated = try c.decodeIfPresent(String.self, forKey: .utcDateCreated)
        utcDateModified = try c.decodeIfPresent(String.self, forKey: .utcDateModified)
        contentStamp = try c.decodeIfPresent(String.self, forKey: .contentStamp)
        isDeleted = try c.decodeIfPresent(Bool.self, forKey: .isDeleted) ?? false
    }

    var isSystem: Bool {
        if noteId.hasPrefix("_") { return true }
        return attributes.contains { $0.type == "label" && $0.name == "hideInNoteTree" }
    }

    var isBookmarked: Bool {
        attributes.contains { $0.type == "label" && $0.name == "bookmarked" }
    }

    /// 正文是字符串的类型（可以镜像成 .txt，也能做本地全文搜索）
    var isTextContent: Bool {
        switch type {
        case "text", "code", "render", "mermaid", "doc", "contentWidget": return true
        default: return false
        }
    }

    /// 服务端版本戳（与 Note.versionStamp 同一口径：优先 utc）
    var versionStamp: String? {
        if let s = utcDateModified, !s.isEmpty { return s }
        if let s = dateModified, !s.isEmpty { return s }
        return nil
    }

    /// 用服务端返回的元数据更新自己；返回是否有变化（没变化就别惊动 UI）。
    /// ⚠️ contentStamp 是「本地正文对应哪个服务端版本」的账，**绝不能**被元数据覆盖，
    ///   否则会误判「正文已最新」而永远不重拉。
    mutating func applyMetadata(_ n: Note) -> Bool {
        var changed = false
        if title != n.title { title = n.title; changed = true }
        if type != n.type { type = n.type; changed = true }
        if mime != n.mime { mime = n.mime; changed = true }
        let prot = n.isProtected ?? false
        if isProtected != prot { isProtected = prot; changed = true }
        let arch = n.isArchived ?? false
        if isArchived != arch { isArchived = arch; changed = true }
        let pids = n.parentNoteIds ?? []
        if parentNoteIds != pids { parentNoteIds = pids; changed = true }
        let cids = n.childNoteIds ?? []
        if childNoteIds != cids { childNoteIds = cids; changed = true }
        let pbids = n.parentBranchIds ?? []
        if parentBranchIds != pbids { parentBranchIds = pbids; changed = true }
        let attrs = n.attributes ?? []
        if attributes != attrs { attributes = attrs; changed = true }
        if dateCreated != n.dateCreated { dateCreated = n.dateCreated; changed = true }
        if dateModified != n.dateModified { dateModified = n.dateModified; changed = true }
        if utcDateCreated != n.utcDateCreated { utcDateCreated = n.utcDateCreated; changed = true }
        if utcDateModified != n.utcDateModified { utcDateModified = n.utcDateModified; changed = true }
        return changed
    }

    /// 转成 UI 用的 Note（现有视图零改动就能换数据源）
    var asNote: Note {
        Note(noteId: noteId,
             title: title,
             type: type,
             mime: mime,
             isProtected: isProtected,
             isArchived: isArchived,
             blobId: nil,
             childNoteIds: childNoteIds,
             parentNoteIds: parentNoteIds,
             parentBranchIds: parentBranchIds,
             childBranchIds: nil,
             attributes: attributes,
             dateCreated: dateCreated,
             dateModified: dateModified,
             utcDateCreated: utcDateCreated,
             utcDateModified: utcDateModified)
    }
}
