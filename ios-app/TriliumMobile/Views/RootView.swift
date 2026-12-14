import SwiftUI
import UIKit

/// 根视图：未登录 → 登录页；已登录 → 主界面（列表优先，有道云风格）。
/// 监听会话过期通知（服务端重启导致 token 失效），自动踢回登录页。
///
/// ⚠️ 登录态校验（2026-10-22 改为「后台校验」）：
///   ETAPI token 会随服务端重启失效，必须实测一次；但**不能拿它挡首屏**——
///   现在是本地有 token 立刻进主界面（缓存优先），校验异步跑，只有明确 401 才清 token 回登录页。
///   网络/证书错误一律保留登录态（否则穿透证书一过期，用户就被无故登出）。
struct RootView: View {
    @EnvironmentObject private var settings: AppSettings
    @Environment(\.scenePhase) private var scenePhase
    /// 生物识别锁：进后台即锁，回前台需认证（设置页可开关）。
    /// ⚠️ 初值直接取持久化开关：冷启动第一帧就得上锁，不能等 .task 跑起来
    ///    —— 否则开着锁的用户会先看到一帧正文（缓存优先渲染后的隐私泄露）。
    @State private var isLocked = AppSettings.shared.lockEnabled
    /// 上次认证失败的原因（展示在锁定遮罩上，别让用户对着屏幕猜）
    @State private var authError: String?

    var body: some View {
        Group {
            // ⚠️ 启动不再等网络：以前这里有个 validating 全屏「校验登录…」，
            //    要等 ServerProbe(最多 4s) + getNote(root) 两个往返，慢隧道下白屏好几秒。
            //    现在直接用本地登录态进主界面（列表命中磁盘缓存，见 NoteListView 的
            //    stale-while-revalidate），token 校验挪到后台，只有明确 401 才踢回登录页。
            if settings.isLoggedIn {
                MainView()
            } else {
                LoginView()
            }
        }
        .overlay {
            if isLocked {
                lockCover
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .sessionExpired)) { _ in
            AppLogger.shared.log("收到 sessionExpired 通知，执行 logout")
            settings.logout()
        }
        .task {
            // 双端同步：先把本地镜像读起来（第一帧就有数据），再后台静默同步
            if settings.isLoggedIn {
                SyncEngine.shared.bootstrap()
            }
            // 连接自愈放后台（换网/证书恢复时主备地址自动互换）
            if settings.isLoggedIn {
                Task { @MainActor in await ServerProbe.ensureReachable() }
            }
            // 冷启动也要上锁：以前只有「切过后台」才锁，重新打开 App 是不验的
            if settings.lockEnabled { authenticate() }
            // 启动补交离线积压（有网才成功，失败留队列）
            await NoteCache.shared.flushPendingOps()
            // 启动即静默检查更新：有新版直接在后台下，不弹任何东西
            if settings.isLoggedIn {
                Task { await UpdateCenter.shared.silentCheck() }
            }
        }
        // 进后台立即上锁（锁屏/切走都算）；回前台弹认证 + 补交离线积压
        .onChange(of: scenePhase) { phase in
            // ⚠️ 进后台的戳**不能**被任何门禁挡掉：那时「进后台」是既成事实，
            //    不打戳 → 下次启动一律误报「疑似闪退」（2026-10-20 修）。
            if phase == .background {
                CrashBreadcrumb.markBackground()
                AppLogger.shared.flush()   // 日志落盘（平时是合并写，防拖慢主线程）
                SyncEngine.shared.flushToDisk()   // 镜像索引落盘（别丢最后一批元数据）
            }
            if phase == .background {
                if settings.lockEnabled { isLocked = true }
            } else if phase == .active {
                if settings.lockEnabled, isLocked { authenticate() }
                Task { await NoteCache.shared.flushPendingOps() }
                // 回前台：后台再同步一次（内部单飞，正在同步会自动忽略）
                if settings.isLoggedIn {
                    Task { await SyncEngine.shared.syncNow(reason: "回前台") }
                }
                // 回前台补一次连接自愈（换网/证书恢复都能自动切回）
                if settings.isLoggedIn {
                    Task { await ServerProbe.ensureReachable() }
                }
                // 回前台顺带补一次更新检查（内部有 5 分钟节流，不会频繁打服务端）
                if settings.isLoggedIn {
                    Task { await UpdateCenter.shared.silentCheck() }
                }
            }
        }
        .onChange(of: settings.isLoggedIn) { loggedIn in
            AppLogger.shared.log("isLoggedIn 变为 \(loggedIn)")
        }
        // 分享扩展回传（trilium://quick-note?text=...）：直接进离线队列，断网也能收
        .onOpenURL { url in
            guard url.scheme == "trilium", url.host == "quick-note",
                  let comps = URLComponents(url: url, resolvingAgainstBaseURL: false),
                  let text = comps.queryItems?.first(where: { $0.name == "text" })?.value,
                  !text.isEmpty else { return }
            // 整段分享文字直接当标题，会得到一条「几千字的标题」，列表里没法看：
            // 首行（≤60 字）当标题，全文转成 HTML 进正文（以前正文直接丢）
            let firstLine = text.split(separator: "\n", maxSplits: 1, omittingEmptySubsequences: true)
                .first.map(String.init) ?? text
            var noteTitle = firstLine.trimmingCharacters(in: .whitespacesAndNewlines)
            if noteTitle.count > 60 { noteTitle = String(noteTitle.prefix(60)) }
            if noteTitle.isEmpty { noteTitle = ComposeView.defaultDateTitle() }
            NoteCache.shared.enqueue(PendingOp(kind: "create", id: UUID().uuidString,
                noteId: "", title: noteTitle, content: ComposeView.html(fromPlain: text),
                noteType: "text", parentNoteId: nil, createdAt: Date()))
            UINotificationFeedbackGenerator().notificationOccurred(.success)
            AppLogger.shared.log("分享收藏已入队：\(text.prefix(30))…")
            if settings.isLoggedIn {
                Task { await NoteCache.shared.flushPendingOps() }
            }
        }
    }

    /// 锁定遮罩：挡住全部内容，防后台截屏泄露
    private var lockCover: some View {
        ZStack {
            Color(UIColor.systemBackground).ignoresSafeArea()
            VStack(spacing: 16) {
                Image(systemName: "lock.shield")
                    .font(.system(size: 44))
                    .foregroundColor(Theme.accent)
                Text("已锁定").font(.headline)
                if let authError {
                    Text(authError)
                        .font(.footnote)
                        .foregroundColor(.secondary)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 32)
                }
                Button("解锁") {
                    authError = nil
                    authenticate()
                }
                .buttonStyle(.borderedProminent)
            }
        }
    }

    private func authenticate() {
        settings.authenticate { ok, reason in
            isLocked = !ok
            // 失败原因要露出来：以前失败了界面上只有一句「已锁定」，
            // 用户看到的是「点了没反应」，实际可能是没录 Face ID / 被锁定 / 缺用途声明
            authError = ok ? nil : (reason ?? "认证失败")
        }
    }

    /// ⚠️ 启动不再单独打一次 `getNote("root")` 验 token（2026-10-22 第四轮）：
    ///    首屏列表/目录/搜索本身就是鉴权请求，token 失效一样会 401 →
    ///    ETAPIClient 内部广播 `.sessionExpired` → RootView 自动登出。
    ///    单独校验等于每次冷启动白扔一个往返（慢隧道下 300ms+）。
    ///    网络/证书错误一律保留登录态（否则穿透证书一过期，用户就被无故登出）。
}

/// 主界面：单一 NavigationView，列表优先（有道云风格）。
/// 首页=笔记列表；右上角只有「设置」；右下角悬浮「+」速记。
/// ⚠️ 树的入口刻意只留两处，各司其职：
///   底部「目录」胶囊 = 切到目录页正式浏览；左上/左滑抽屉 = 快速跳转（不改变当前浏览模式）。
///   这里原来还有个「文件夹」图标弹 TreeView sheet，和上面两个完全重叠，已删。
struct MainView: View {
    @EnvironmentObject private var settings: AppSettings
    @ObservedObject private var sync = SyncEngine.shared
    @State private var showSettings = false
    /// 首页抽屉（目录树）是否打开。状态放在这里是因为导航栏按钮由 NavigationView
    /// 渲染、层级高于 NoteListView 内容区 —— 抽屉打开时必须由这里把按钮收掉，
    /// 否则「设置」图标会浮在遮罩和抽屉之上（穿模且能点穿）。
    @State private var drawerOpen = false

    var body: some View {
        NavigationView {
            NoteListView(drawerOpen: $drawerOpen)
                .toolbar {
                    ToolbarItemGroup(placement: .navigationBarTrailing) {
                        // 双端同步：首页直接给一个「立即同步」入口（设置页里那个太深，
                        // 实际使用中「同步卡住/图片不全」时用户第一反应就是找刷新按钮）。
                        Button {
                            UIImpactFeedbackGenerator(style: .light).impactOccurred()
                            Task { await sync.syncNow(reason: "首页同步按钮") }
                        } label: {
                            syncIcon
                        }
                        .accessibilityLabel(sync.phase == .syncing ? "同步中" : "立即同步")
                        .opacity(drawerOpen ? 0 : 1)
                        .disabled(drawerOpen)
                        .allowsHitTesting(!drawerOpen)
                        .accessibilityHidden(drawerOpen)
                        Button { showSettings = true } label: {
                            Image(systemName: "gearshape")
                        }
                        .accessibilityLabel("设置")
                        .opacity(drawerOpen ? 0 : 1)
                        .disabled(drawerOpen)
                        .allowsHitTesting(!drawerOpen)
                        .accessibilityHidden(drawerOpen)
                    }
                }
                .sheet(isPresented: $showSettings) { SettingsView() }
        }
        .navigationViewStyle(.stack)
        // 登出信号：sheet 的 dismiss() 在「sheet+根视图条件切换」组合下会与视图销毁竞争
        // 导致面板残留（实测点三次都不关）。这里由持有 sheet 状态的 MainView 显式关闭，
        // 等 sheet 关闭动画结束后再清 token 切换根视图，时序才稳。
        .onReceive(NotificationCenter.default.publisher(for: .performLogout)) { _ in
            AppLogger.shared.log("MainView 收到登出信号：关闭所有面板")
            showSettings = false
            Task {
                try? await Task.sleep(nanoseconds: 400_000_000) // 等 sheet 关闭动画
                AppLogger.shared.log("面板已关，执行 settings.logout()")
                settings.logout()
            }
        }
        // token 失效被踢（服务端重启）时同样要先关面板，否则面板残留挡住登录页
        .onReceive(NotificationCenter.default.publisher(for: .sessionExpired)) { _ in
            AppLogger.shared.log("MainView 收到会话过期：关闭所有面板")
            showSettings = false
        }
    }

    /// 同步按钮图标：同步中转圈；离线/失败染成橙色（一眼看出来「该点一下」）
    @ViewBuilder
    private var syncIcon: some View {
        switch sync.phase {
        case .syncing:
            ProgressView()
                .progressViewStyle(.circular)
                .scaleEffect(0.8)
        case .offline, .failed:
            Image(systemName: "arrow.triangle.2.circlepath")
                .foregroundColor(.orange)
        case .idle:
            Image(systemName: "arrow.triangle.2.circlepath")
        }
    }
}
