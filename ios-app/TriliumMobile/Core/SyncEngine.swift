import Foundation
import Combine

/// 双端同步引擎。
///
/// 对标的成熟形态（印象笔记 / 各类笔记 App 的「双端同步」）：
///   1. **本地库是唯一数据源**：UI 只读 MirrorStore，打开即有内容，不等网络；
///   2. **pull（下行）**：元数据增量 + 删除墓碑 + 正文渐进镜像；
///   3. **push（上行）**：本地改动先落本地（乐观更新），再由离线队列保序补交；
///   4. **冲突**：以服务端版本戳（utcDateModified）为基准，补交前比对，
///      对不上就挂起等用户裁决（保留我的 / 丢弃我的）；
///   5. **对账**：每日一次全量比对，兜住「增量通道看不见的变更」。
///
/// ⚠️ ETAPI v0.106 的能力边界（2026-12-14 实测服务端源码确认，方案必须贴着它做）：
///   - 没有 offset 分页、没有变更游标 → 增量只能靠「按 utcDateModified 倒序取前 N 条」；
///   - 搜索语法里**没有 isDeleted** → 已删除笔记只能从 `GET /etapi/notes/history` 看见
///     （服务端写死 LIMIT 500，无游标）；
///   - ETAPI 写入（PUT content / PATCH note）服务端会 `saveRevisionIfNeeded`，
///     但「按修改时间倒序取前 N 条」这条通道不依赖 revision，更可靠 —— 两条通道互为兜底。
///
/// ⚠️ 刻意**不**标 @MainActor：SwiftUI 视图的存储属性默认值是非隔离上下文，
///    `@ObservedObject var sync = SyncEngine.shared` 引用 @MainActor 单例会编译报错。
///    改为「内部所有 @Published 赋值统一回主线程」。
final class SyncEngine: ObservableObject {
    static let shared = SyncEngine()

    enum Phase: Equatable {
        case idle
        case syncing
        /// 网络不可达：本地照常可读可写，队列攒着，下次再推
        case offline
        case failed(String)
    }

    @Published private(set) var phase: Phase = .idle
    /// 当前在做什么（设置页展示，别让用户以为卡死）
    @Published private(set) var progress: String = ""
    @Published private(set) var lastSyncedAt: Date?
    @Published private(set) var mirroredCount: Int = 0
    @Published private(set) var contentMirroredCount: Int = 0

    /// 单次同步最多镜像多少篇正文（剩下的下次继续，避免首次全量跑到天荒地老）
    private static let contentBudgetPerRun = 600
    /// 增量元数据一次取多少条（按修改时间倒序）
    private static let incrementalLimit = 300
    /// 全量对账间隔
    private static let reconcileInterval: TimeInterval = 24 * 3600

    private let stateLock = NSLock()
    private var isSyncing = false
    private var lastReconcileAt: Date?
    private var contentTask: Task<Void, Never>?

    private init() {}

    // MARK: - 入口

    /// App 启动调用：先把本地镜像读起来（第一帧就有数据），再后台同步。
    func bootstrap() {
        MirrorStore.shared.loadIfNeeded()
        refreshCounters()
        Task { await syncNow(reason: "启动") }
    }

    /// 立即同步一次。并发调用是安全的（单飞，后来的直接返回）。
    func syncNow(reason: String) async {
        stateLock.lock()
        if isSyncing {
            stateLock.unlock()
            AppLogger.shared.log("同步：已在进行，忽略「\(reason)」触发")
            return
        }
        isSyncing = true
        stateLock.unlock()

        guard AppSettings.shared.isLoggedIn else {
            stateLock.lock(); isSyncing = false; stateLock.unlock()
            return
        }

        setPhase(.syncing)
        setProgress("正在同步…")
        AppLogger.shared.log("同步开始（\(reason)）")

        // ① push：先把本地积压推上去（保序，失败即停）
        setProgress("正在上传本地改动…")
        _ = await NoteCache.shared.flushPendingOps()

        // ② pull 元数据
        do {
            try await pullMetadata()
        } catch {
            handle(error, stage: "元数据")
            finish()
            return
        }

        // ③ pull 删除墓碑
        do {
            try await pullDeletions()
        } catch {
            // 删除检测失败不影响主流程：下一次同步会补
            AppLogger.shared.log("同步：删除检测失败（忽略，下次重试）\(error.localizedDescription)")
        }

        // ④ 每日全量对账
        if shouldReconcile {
            do {
                try await reconcile()
            } catch {
                AppLogger.shared.log("同步：对账失败（忽略，下次重试）\(error.localizedDescription)")
            }
        }

        // ⑤ 正文渐进镜像（后台任务，不阻塞本次同步收尾）
        startContentMirroring()

        onMain { self.lastSyncedAt = Date() }
        setPhase(.idle)
        setProgress("")
        AppLogger.shared.log("同步完成：镜像 \(MirrorStore.shared.count) 条，正文 \(MirrorStore.shared.contentMirroredCount) 篇")
        finish()
    }

    /// 进后台前落盘（RootView 调用）
    func flushToDisk() {
        MirrorStore.shared.flush()
    }

    /// 设置页「重置本地镜像」：清空后立刻重新全量同步
    func resetMirror() async {
        contentTask?.cancel()
        MirrorStore.shared.clearAll()
        refreshCounters()
        await syncNow(reason: "重置镜像")
    }

    // MARK: - pull：元数据

    /// 本地还有「未提交的删除」时，服务端那条笔记其实还在 —— 这时绝不能让元数据
    /// 把墓碑复活（否则用户离线删掉的笔记，下一次同步又冒出来）。
    /// 同理，未提交的改标题/改正文也先别让服务端旧数据盖掉本地。
    private func dropPending(_ list: [Note]) -> [Note] {
        let pending = Set(NoteCache.shared.pendingOps.map { $0.noteId })
        guard !pending.isEmpty else { return list }
        let filtered = list.filter { !pending.contains($0.noteId) }
        if filtered.count != list.count {
            AppLogger.shared.log("同步：跳过 \(list.count - filtered.count) 条本地有未提交改动的笔记")
        }
        return filtered
    }

    private func pullMetadata() async throws {
        let store = MirrorStore.shared
        if store.isEmpty {
            // 首次：一次拉全量（比树遍历快得多）
            setProgress("首次同步：正在拉取全部笔记…")
            let all = try await ETAPIClient.shared.allNotes(limit: 5000)
            let n = store.upsert(dropPending(all))
            AppLogger.shared.log("同步：首次全量元数据 \(all.count) 条（新增/更新 \(n)）")
            if all.count >= 5000 {
                AppLogger.shared.log("⚠️ 同步：笔记数达到单次上限 5000，可能被截断；对账将跳过清理")
            }
        } else {
            setProgress("正在同步目录与标题…")
            let recent = try await ETAPIClient.shared.recentModified(limit: Self.incrementalLimit)
            let n = store.upsert(dropPending(recent))
            AppLogger.shared.log("同步：增量元数据 \(recent.count) 条（变化 \(n)）")
        }
        refreshCounters()
        // root 不一定出现在搜索结果里，但目录树要靠它的 childNoteIds 排序 —— 单独补一条，
        // 否则本地镜像给不出根目录的子级（TreeView 会回退网络，白等一次）
        if let root = try? await ETAPIClient.shared.getNote("root") {
            store.upsert([root], notify: false)
        }
    }

    // MARK: - pull：删除墓碑

    private func pullDeletions() async throws {
        let history = try await ETAPIClient.shared.noteHistory()
        let deleted = history
            .filter { $0.currentIsDeleted && !$0.noteId.hasPrefix("_") }
            .map { $0.noteId }
        guard !deleted.isEmpty else { return }
        // ⚠️ 别删本地还有未提交改动的笔记（用户离线删/改的东西优先）
        let pendingIds = Set(NoteCache.shared.pendingOps.map { $0.noteId })
        let safe = deleted.filter { !pendingIds.contains($0) }
        MirrorStore.shared.markDeleted(safe)
        AppLogger.shared.log("同步：标记已删除 \(safe.count) 条")
    }

    // MARK: - 对账

    private var shouldReconcile: Bool {
        stateLock.lock(); defer { stateLock.unlock() }
        guard let last = lastReconcileAt else { return true }
        return Date().timeIntervalSince(last) > Self.reconcileInterval
    }

    private func markReconciled() {
        stateLock.lock()
        lastReconcileAt = Date()
        stateLock.unlock()
    }

    /// 全量对账：找出「本地有、服务端没有」的笔记，确认后彻底清掉。
    /// ⚠️ 双重保险，缺一不可：
    ///   1. 返回条数必须 < limit（等于 limit 说明被截断，可能只是没排到）；
    ///   2. 逐条再 getNote 确认 404 才删（网络抖动/权限变化都会让搜索少返回）。
    private func reconcile() async throws {
        setProgress("正在核对全部笔记…")
        let limit = 5000
        let all = try await ETAPIClient.shared.allNotes(limit: limit)
        MirrorStore.shared.upsert(dropPending(all))
        guard all.count < limit else {
            markReconciled()
            AppLogger.shared.log("对账：服务端返回 \(all.count) 条（达到上限），本次只更新不清理")
            return
        }
        let serverIds = Set(all.map { $0.noteId })
        let pendingIds = Set(NoteCache.shared.pendingOps.map { $0.noteId })
        let orphans = MirrorStore.shared.allNoteIds()
            .filter { !serverIds.contains($0) && !pendingIds.contains($0) && !$0.hasPrefix("_") }
        guard !orphans.isEmpty else {
            markReconciled()
            AppLogger.shared.log("对账：一致（服务端 \(all.count) 条）")
            return
        }
        var removed = 0
        for id in orphans {
            do {
                _ = try await ETAPIClient.shared.getNote(id)
                // 还能取到 → 只是搜索没返回（归档/权限等），保留
            } catch APIError.http(let status) where status == 404 {
                MirrorStore.shared.removeNote(id)
                removed += 1
            } catch {
                // 网络错误：保守起见不动
                AppLogger.shared.log("对账：确认 \(id) 失败（\(error.localizedDescription)），保留")
            }
        }
        markReconciled()
        AppLogger.shared.log("对账：本地多出 \(orphans.count) 条，确认删除 \(removed) 条")
    }

    // MARK: - pull：正文渐进镜像

    private func startContentMirroring() {
        contentTask?.cancel()
        contentTask = Task { [weak self] in
            guard let self = self else { return }
            await self.mirrorContents()
        }
    }

    /// 把「正文戳落后于服务端」的文本笔记逐篇拉下来（并发 3，可随时取消）。
    private func mirrorContents() async {
        let store = MirrorStore.shared
        var todo = store.textNotesNeedingContent()
        guard !todo.isEmpty else { return }
        if todo.count > Self.contentBudgetPerRun {
            AppLogger.shared.log("正文镜像：待镜像 \(todo.count) 篇，本次先处理 \(Self.contentBudgetPerRun) 篇")
            todo = Array(todo.prefix(Self.contentBudgetPerRun))
        }
        // 本地还有未提交改动的笔记先跳过：别拿服务端版盖掉用户刚写的
        let pendingIds = Set(NoteCache.shared.pendingOps.map { $0.noteId })
        todo = todo.filter { !pendingIds.contains($0.noteId) }
        guard !todo.isEmpty else { return }

        setProgress("正在镜像正文 0/\(todo.count)")

        var done = 0
        var failed = 0
        let batchSize = 3
        for start in stride(from: 0, to: todo.count, by: batchSize) {
            if Task.isCancelled { return }
            let batch = Array(todo[start..<min(start + batchSize, todo.count)])
            await withTaskGroup(of: Bool.self) { group in
                for m in batch {
                    group.addTask {
                        do {
                            let text = try await ETAPIClient.shared.getContent(m.noteId)
                            // ⚠️ 存的是「拉下来这一刻的服务端戳」；元数据里的戳若又变了，
                            //    下次同步会再次发现不一致并重拉 —— 宁可多拉一次也不错判新鲜
                            store.saveContent(m.noteId, text: text, stamp: m.versionStamp)
                            return true
                        } catch {
                            AppLogger.shared.log("正文镜像失败 \(m.noteId)：\(error.localizedDescription)")
                            return false
                        }
                    }
                }
                for await ok in group {
                    if ok { done += 1 } else { failed += 1 }
                }
            }
            setProgress("正在镜像正文 \(done + failed)/\(todo.count)")
            refreshCounters()
        }
        AppLogger.shared.log("正文镜像完成：成功 \(done)，失败 \(failed)")
        setProgress("")
        refreshCounters()
    }

    // MARK: - 辅助

    private func finish() {
        stateLock.lock()
        isSyncing = false
        stateLock.unlock()
        refreshCounters()
    }

    /// @Published 只能在主线程改
    private func onMain(_ body: @escaping () -> Void) {
        if Thread.isMainThread { body() } else { DispatchQueue.main.async(execute: body) }
    }

    private func setPhase(_ p: Phase) { onMain { self.phase = p } }
    private func setProgress(_ s: String) { onMain { self.progress = s } }

    private func refreshCounters() {
        let store = MirrorStore.shared
        let total = store.count
        let withContent = store.contentMirroredCount
        onMain {
            self.mirroredCount = total
            self.contentMirroredCount = withContent
        }
    }

    private func handle(_ error: Error, stage: String) {
        if let api = error as? APIError, case .http(let status) = api, status == 401 {
            // 401 由 ETAPIClient 内部广播 sessionExpired 统一处理
            setPhase(.failed("登录已失效"))
            setProgress("")
            return
        }
        AppLogger.shared.log("同步失败[\(stage)]：\(error.localizedDescription)")
        setPhase(.offline)
        setProgress("")
    }
}
