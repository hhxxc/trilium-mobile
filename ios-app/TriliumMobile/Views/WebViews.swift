import SwiftUI
import WebKit
import UIKit
import Photos

/// 本地 HTML 渲染（loadHTMLString，不加载 Trilium 桌面页）。
/// baseURL 指向服务器：笔记里的相对路径图片/附件才能加载。
/// 传 noteId 时记忆阅读进度：重进笔记自动滚到上次位置。

/// 页内查找动作（放大镜查找条驱动）
enum FindAction: Equatable {
    case search(String)   // 高亮全部命中并跳第一个
    case next             // 跳下一个命中
    case prev             // 跳上一个命中
    case clear            // 清掉高亮还原 DOM
}

/// 查找信号：action + 自增 seq —— 同样的动作（连点「下一个」）也能重复触发
struct FindSignal: Equatable {
    let action: FindAction
    let seq: Int
}

/// 正文图片协议：`trilium-img://image/<imageNoteId>`
/// 原生代取（镜像优先、再走带 token 的 ETAPI），绕开 WebView 子资源不带鉴权、
/// 以及 baseURL 还是「探测前那个地址」导致的正片全裂。
enum NoteImageScheme {
    static let name = "trilium-img"
    static let imageHost = "image"
    /// 附件内嵌图（为知等导入的笔记都是这种）：`api/attachments/<id>/image/...`
    static let attachmentHost = "attachment"
}

/// WKURLSchemeHandler：把正文 `<img src="api/images/...">` 转成本地协议后在这里落地。
final class NoteImageSchemeHandler: NSObject, WKURLSchemeHandler {
    /// ⚠️ WKURLSchemeTask 被 stop 之后再回调 didReceive/didFinish 会**直接崩**（WebKit 断言的 ObjC 异常），
    ///    所以每个请求挂一个带锁的小盒子，任何回调前先看它有没有被停。
    private final class TaskBox {
        let task: WKURLSchemeTask
        private let lock = NSLock()
        private var stopped = false
        init(_ task: WKURLSchemeTask) { self.task = task }
        func markStopped() { lock.lock(); stopped = true; lock.unlock() }
        var isStopped: Bool { lock.lock(); defer { lock.unlock() }; return stopped }
    }

    private let boxLock = NSLock()
    private var boxes: [ObjectIdentifier: TaskBox] = [:]

    func webView(_ webView: WKWebView, start urlSchemeTask: WKURLSchemeTask) {
        guard let url = urlSchemeTask.request.url,
              let id = url.path.split(separator: "/").first.map(String.init), !id.isEmpty else {
            failNow(urlSchemeTask, message: "图片地址不合法")
            return
        }
        let isAttachment = (url.host?.lowercased() == NoteImageScheme.attachmentHost)
        // 附件 id 和笔记 id 是两套命名空间，镜像里的 key 必须分开，免得撞车
        let key = (isAttachment ? "att:" : "note:") + id
        let box = TaskBox(urlSchemeTask)
        boxLock.lock(); boxes[ObjectIdentifier(urlSchemeTask as AnyObject)] = box; boxLock.unlock()

        Task {
            do {
                let data = try await Self.imageData(id, key: key, isAttachment: isAttachment)
                deliver(box, data: data)
            } catch {
                AppLogger.shared.log("正文图片加载失败[\(id)]：\(error.localizedDescription)")
                fail(box, message: error.localizedDescription)
            }
        }
    }

    /// 镜像 → ETAPI；失败时先做一次地址自愈（主备互换）再重试一次。
    /// ⚠️ 为什么必须自愈：本地优先之后，阅读页可能在 ServerProbe 跑完之前就渲染了，
    ///    这时当前地址可能正是不通的那个（在家用公网 / 出门用内网），图就全裂。
    private static func imageData(_ id: String, key: String, isAttachment: Bool) async throws -> Data {
        if let cached = MirrorStore.shared.loadBlob(key), !cached.isEmpty { return cached }
        let fetch: () async throws -> Data = {
            if isAttachment { return try await ETAPIClient.shared.getAttachmentContent(id) }
            return try await ETAPIClient.shared.getContentData(id)
        }
        do {
            let data = try await fetch()
            MirrorStore.shared.saveBlob(key, data: data)   // 永久缓存，下次离线可看
            return data
        } catch let first {
            guard await ServerProbe.ensureReachable() else { throw first }
            let data = try await fetch()
            MirrorStore.shared.saveBlob(key, data: data)
            return data
        }
    }

    func webView(_ webView: WKWebView, stop urlSchemeTask: WKURLSchemeTask) {
        boxLock.lock()
        boxes.removeValue(forKey: ObjectIdentifier(urlSchemeTask as AnyObject))?.markStopped()
        boxLock.unlock()
    }

    // MARK: - 回调（一律回主线程）

    private func deliver(_ box: TaskBox, data: Data) {
        DispatchQueue.main.async {
            guard !box.isStopped else { return }
            self.discard(box)
            guard let url = box.task.request.url else { return }
            let resp = URLResponse(url: url,
                                   mimeType: Self.mimeType(of: data),
                                   expectedContentLength: data.count,
                                   textEncodingName: nil)
            box.task.didReceive(resp)
            box.task.didReceive(data)
            box.task.didFinish()
        }
    }

    private func failNow(_ task: WKURLSchemeTask, message: String) {
        let error = NSError(domain: "TriliumMobile.ImageScheme", code: -1,
                            userInfo: [NSLocalizedDescriptionKey: message])
        DispatchQueue.main.async {
            task.didFailWithError(error)   // 网页里的 error 监听会把它换成浅色占位块
        }
    }

    /// 失败回调：先注销再判停，停了就什么都不做（否则 WebKit 断言直接崩）
    private func fail(_ box: TaskBox, message: String) {
        discard(box)
        let error = NSError(domain: "TriliumMobile.ImageScheme", code: -1,
                            userInfo: [NSLocalizedDescriptionKey: message])
        DispatchQueue.main.async {
            guard !box.isStopped else { return }
            box.task.didFailWithError(error)
        }
    }

    private func discard(_ box: TaskBox) {
        boxLock.lock()
        boxes.removeValue(forKey: ObjectIdentifier(box.task as AnyObject))
        boxLock.unlock()
    }

    /// 只按魔术字节判类型：图片笔记的 mime 在镜像里不一定有，文件名又已经被丢掉
    static func mimeType(of data: Data) -> String {
        let b = [UInt8](data.prefix(16))
        if b.starts(with: [0x89, 0x50, 0x4E, 0x47]) { return "image/png" }
        if b.starts(with: [0xFF, 0xD8, 0xFF]) { return "image/jpeg" }
        if b.starts(with: [0x47, 0x49, 0x46, 0x38]) { return "image/gif" }
        if b.starts(with: [0x42, 0x4D]) { return "image/bmp" }
        if b.count >= 12, b.starts(with: [0x52, 0x49, 0x46, 0x46]),
           Array(b[8..<12]) == [0x57, 0x45, 0x42, 0x50] { return "image/webp" }
        if b.count >= 12, Array(b[4..<8]) == [0x66, 0x74, 0x79, 0x70] { return "image/heic" }
        if let head = String(data: data.prefix(512), encoding: .utf8),
           head.lowercased().contains("<svg") { return "image/svg+xml" }
        return "application/octet-stream"
    }
}

struct ContentWebView: UIViewRepresentable {
    let html: String
    var noteId: String = ""
    /// 点击笔记内链接时回调（Trilium 链接 → App 内打开该笔记）
    var onOpenNote: ((String) -> Void)? = nil
    /// JS 上报的大纲（h1~h3）
    var onOutline: (([OutlineItem]) -> Void)? = nil
    /// 跳转到大纲第 index 项（变化时驱动 evaluateJavaScript 滚动）
    var jumpToIndex: Int? = nil
    /// 页内查找信号（变化时驱动 JS；结果回调 (当前序号 1 起, 总数)）
    var findSignal: FindSignal? = nil
    var onFindResult: ((Int, Int) -> Void)? = nil
    /// ⚠️ 正文是网页：它的 `prefers-color-scheme` 只认 **UIKit 外观**，
    ///    SwiftUI 的 preferredColorScheme 不会自动透传进来（界面黑了、正文还白）。
    ///    靠这个环境变量把当前外观显式塞给 WKWebView。
    @Environment(\.colorScheme) private var colorScheme

    func makeCoordinator() -> Coordinator {
        Coordinator(noteId: noteId, onOpenNote: onOpenNote, onOutline: onOutline, onFindResult: onFindResult)
    }

    final class Coordinator: NSObject, WKNavigationDelegate, UIScrollViewDelegate, WKScriptMessageHandler {
        let noteId: String
        let onOpenNote: ((String) -> Void)?
        let onOutline: (([OutlineItem]) -> Void)?
        let onFindResult: ((Int, Int) -> Void)?
        var lastHTML = ""
        var hasRestored = false
        var lastSaveTime: TimeInterval = 0
        var lastJump: Int?
        /// 已执行过的最后一个查找信号（去重）
        var lastFindSignal: FindSignal?
        /// 页面加载期间到达的查找信号（didFinish 后补执行）
        var pendingFind: FindSignal?
        /// 重载 HTML（改字号/内容变化）前记下滚动位置，加载完回到原处。
        /// 不记的话，切一次字号整篇就跳回顶部，长文阅读体验很差。
        var reloadRestoreY: CGFloat?
        weak var webView: WKWebView?
        /// 正文图片协议处理器（WKWebViewConfiguration 只持有弱引用，必须自己留住）
        var imageHandler: NoteImageSchemeHandler?
        /// 当前页面用的 baseURL：主备地址互换后要重载，否则链接/附件还指旧地址
        var lastBase = ""

        init(noteId: String, onOpenNote: ((String) -> Void)?, onOutline: (([OutlineItem]) -> Void)?,
             onFindResult: ((Int, Int) -> Void)? = nil) {
            self.noteId = noteId
            self.onOpenNote = onOpenNote
            self.onOutline = onOutline
            self.onFindResult = onFindResult
        }

        /// 页内查找：把信号翻成 JS 调用，结果回传 (当前序号, 总数)
        func runFind(_ signal: FindSignal, in webView: WKWebView) {
            switch signal.action {
            case .search(let q):
                let js = "window.__triliumFind ? window.__triliumFind.run(\(Self.jsLiteral(q))) : 0"
                callJS(webView, js) { [onFindResult] r in
                    let n = Self.intValue(r)
                    DispatchQueue.main.async { [onFindResult] in onFindResult?(n > 0 ? 1 : 0, n) }
                }
            case .next:
                stepFind(webView, 1)
            case .prev:
                stepFind(webView, -1)
            case .clear:
                callJS(webView, "window.__triliumFind && window.__triliumFind.clear()") { [onFindResult] _ in
                    DispatchQueue.main.async { [onFindResult] in onFindResult?(0, 0) }
                }
            }
        }

        private func stepFind(_ webView: WKWebView, _ dir: Int) {
            let sign = dir > 0 ? "1" : "-1"
            callJS(webView, "window.__triliumFind ? window.__triliumFind.step(\(sign)) : [0,0]") { [onFindResult] r in
                let pair = Self.intPair(r)
                DispatchQueue.main.async { [onFindResult] in onFindResult?(pair.0, pair.1) }
            }
        }

        private func callJS(_ webView: WKWebView, _ js: String, done: @escaping (Any?) -> Void) {
            webView.evaluateJavaScript(js) { r, _ in done(r) }
        }

        /// 字符串 → JS 字符串字面量（含引号）：关键词里有引号/反斜杠/换行也不会破坏脚本。
        ///
        /// ⚠️⚠️ 绝对不能用 `JSONSerialization.data(withJSONObject: s)` —— 它要求顶层对象
        ///    必须是 NSArray / NSDictionary，传 String 会抛 **ObjC 异常**
        ///    （"Invalid top-level type in JSON write"）。Swift 的 `try?` 接不住 ObjC 异常，
        ///    结果就是**一点查找条打字就闪退**（v1.9.0 页内查找上线后的真凶）。
        ///    注意对比：RichTextEditorView 插入链接用的是 `JSONEncoder().encode(url)`，
        ///    JSONEncoder 支持顶层片段，所以那条路没炸 —— 同一个需求两种写法，一处崩一处不崩。
        ///    这里改成纯手写转义，行为确定、可单测、零异常风险。
        static func jsLiteral(_ s: String) -> String {
            var out = "\""
            out.reserveCapacity(s.count + 8)
            for scalar in s.unicodeScalars {
                switch scalar {
                case "\"":  out += "\\\""
                case "\\":  out += "\\\\"
                case "\n":  out += "\\n"
                case "\r":  out += "\\r"
                case "\t":  out += "\\t"
                // U+2028 / U+2029 在 JS 里算行终止符，不转义会把字面量截断
                case "\u{2028}": out += "\\u2028"
                case "\u{2029}": out += "\\u2029"
                default:
                    if scalar.value < 0x20 {
                        // 手写 \u00XX（不用 String(format:)：本文件不保证 import Foundation）
                        let hex = String(scalar.value, radix: 16, uppercase: false)
                        out += "\\u" + String(repeating: "0", count: max(0, 4 - hex.count)) + hex
                    } else {
                        out.unicodeScalars.append(scalar)
                    }
                }
            }
            out += "\""
            return out
        }

        static func intValue(_ r: Any?) -> Int {
            (r as? NSNumber)?.intValue ?? 0
        }

        static func intPair(_ r: Any?) -> (Int, Int) {
            guard let arr = r as? [Any], arr.count >= 2,
                  let a = arr[0] as? NSNumber, let b = arr[1] as? NSNumber else { return (0, 0) }
            return (a.intValue, b.intValue)
        }

        /// JS 长按图片 → postMessage("imgsave") → 下载 → 存相册；"outline" → 大纲上报
        func userContentController(_ userContentController: WKUserContentController,
                                   didReceive message: WKScriptMessage) {
            switch message.name {
            case "imgsave":
                guard let src = message.body as? String, !src.isEmpty else { return }
                saveImageToPhotos(src: src)
            case "outline":
                guard let arr = message.body as? [[Any]] else { return }
                var items: [OutlineItem] = []
                for (i, row) in arr.enumerated() {
                    if row.count >= 2, let lvl = row[0] as? Int, let txt = row[1] as? String, !txt.isEmpty {
                        items.append(OutlineItem(id: i, level: lvl, text: txt))
                    }
                }
                DispatchQueue.main.async { [onOutline] in onOutline?(items) }
            default:
                break
            }
        }

        private func saveImageToPhotos(src: String) {
            let url: URL?
            if src.hasPrefix("http://") || src.hasPrefix("https://") {
                url = URL(string: src)
            } else {
                url = URL(string: src, relativeTo: AppSettings.shared.serverURL)
            }
            guard let target = url else { return }
            URLSession.shared.dataTask(with: target) { data, _, _ in
                guard let data, let img = UIImage(data: data) else {
                    DispatchQueue.main.async {
                        AppLogger.shared.log("图片下载失败: \(target.absoluteString.prefix(80))")
                    }
                    return
                }
                // .addOnly：只需「添加到相册」权限，不请求读相册
                PHPhotoLibrary.requestAuthorization(for: .addOnly) { status in
                    guard status == .authorized || status == .limited else {
                        DispatchQueue.main.async { AppLogger.shared.log("无相册写入权限，保存取消") }
                        return
                    }
                    PHPhotoLibrary.shared().performChanges({
                        PHAssetChangeRequest.creationRequestForAsset(from: img)
                    }, completionHandler: { ok, err in
                        DispatchQueue.main.async {
                            if ok {
                                UINotificationFeedbackGenerator().notificationOccurred(.success)
                                AppLogger.shared.log("图片已保存到相册")
                            } else {
                                AppLogger.shared.log("保存失败: \(err?.localizedDescription ?? "?")")
                            }
                        }
                    })
                }
            }.resume()
        }

        private var posKey: String { "trilium.readpos.\(noteId)" }

        /// 链接拦截（loadHTMLString 的 baseURL 指向服务器，不拦的话点链接
        /// 会把整个阅读页导航到 Trilium 桌面页/外部站点，阅读进度全丢）：
        ///   - 站内笔记链接（#root/…=noteId）→ 回调 App 内打开
        ///   - 其他 http/https 外链 → Safari 打开
        ///   - 其余（初始 loadHTMLString、子资源加载）→ 放行
        func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction,
                     decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
            guard navigationAction.navigationType == .linkActivated, let url = navigationAction.request.url else {
                decisionHandler(.allow)
                return
            }
            decisionHandler(.cancel)

            // 站内笔记链接：形如 <server>/#root/xxx=noteId 或 <server>/xxx?noteId=yyy
            if let nid = Self.noteId(from: url, base: AppSettings.shared.serverURL), !nid.isEmpty {
                DispatchQueue.main.async { [onOpenNote] in onOpenNote?(nid) }
                return
            }

            // 外链交 Safari
            if url.scheme == "http" || url.scheme == "https" {
                DispatchQueue.main.async { UIApplication.shared.open(url) }
            }
        }

        /// 从 Trilium 链接 URL 中提取 noteId（桌面端链接格式 #root/父=noteId）。
        private static func noteId(from url: URL, base: URL) -> String? {
            guard url.host == base.host, url.port == base.port else { return nil }
            // 优先 query 参数 noteId=
            if let comps = URLComponents(url: url, resolvingAgainstBaseURL: false),
               let q = comps.queryItems?.first(where: { $0.name == "noteId" })?.value, !q.isEmpty {
                return q
            }
            // fragment "#root/a/b=noteId"：取最后一段 = 后面的部分
            if let frag = url.fragment?.split(separator: "/").last {
                let s = String(frag)
                if let eq = s.lastIndex(of: "=") {
                    return String(s[s.index(after: eq)...])
                }
                return s
            }
            // path 末段兜底
            if let last = url.pathComponents.last, last != "/" {
                return last.contains("=") ? last.split(separator: "=").last.map(String.init) : last
            }
            return nil
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            // 页面加载期到达的查找信号：现在 DOM 就绪，补执行
            // （首次搜索赶在 didFinish 前 / 正文重载后要重跑当前关键词）
            if let pending = pendingFind {
                pendingFind = nil
                runFind(pending, in: webView)
            }
            // 重载（改字号 / 正文刷新）后的位置恢复：优先于「首次进入恢复上次进度」
            if let y = reloadRestoreY {
                reloadRestoreY = nil
                hasRestored = true
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) { [weak webView] in
                    guard let sv = webView?.scrollView, sv.contentSize.height > sv.frame.height else { return }
                    sv.setContentOffset(CGPoint(x: 0, y: min(y, sv.contentSize.height - sv.frame.height)), animated: false)
                }
                return
            }
            // 首次加载完成：恢复上次的阅读位置（需等内容布局出高度）
            guard !hasRestored, !noteId.isEmpty else { return }
            hasRestored = true
            let y = UserDefaults.standard.double(forKey: posKey)
            guard y > 0 else { return }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { [weak webView] in
                guard let sv = webView?.scrollView else { return }
                guard sv.contentSize.height > sv.frame.height else { return }
                let maxY = sv.contentSize.height - sv.frame.height
                sv.setContentOffset(CGPoint(x: 0, y: min(y, maxY)), animated: false)
            }
        }

        func scrollViewDidScroll(_ scrollView: UIScrollView) {
            // 节流保存阅读进度（0.5s 一次，避免滚动时高频写盘）
            guard hasRestored, !noteId.isEmpty else { return }
            let now = Date().timeIntervalSince1970
            guard now - lastSaveTime > 0.5 else { return }
            lastSaveTime = now
            UserDefaults.standard.set(scrollView.contentOffset.y, forKey: posKey)
        }
    }

    func makeUIView(context: Context) -> WKWebView {
        let cfg = WKWebViewConfiguration()
        // 共享进程池：正文/编辑器/服务端页复用同一个 WebContent 进程，
        // 新建 WKWebView 的启动开销和内存都明显更低（以前每篇笔记都单开进程）
        cfg.processPool = FullWebView.sharedProcessPool
        // 正文图片走本地协议（镜像优先 + 带 token 的 ETAPI 兜底）：必须在建 WebView 之前注册
        let imageHandler = NoteImageSchemeHandler()
        context.coordinator.imageHandler = imageHandler
        cfg.setURLSchemeHandler(imageHandler, forURLScheme: NoteImageScheme.name)
        let ucc = cfg.userContentController
        ucc.add(context.coordinator, name: "imgsave")
        ucc.add(context.coordinator, name: "outline")
        let wv = WKWebView(frame: .zero, configuration: cfg)
        context.coordinator.webView = wv
        wv.isOpaque = false
        wv.backgroundColor = .clear
        wv.scrollView.backgroundColor = .clear
        // 外观透传（深色模式下正文 CSS 的 prefers-color-scheme 才会跟着变）
        wv.overrideUserInterfaceStyle = (colorScheme == .dark) ? .dark : .light
        // 隐藏右侧竖向滚动指示条（用户嫌它像一根「进度条」挡内容）
        wv.scrollView.showsVerticalScrollIndicator = false
        wv.navigationDelegate = context.coordinator
        wv.scrollView.delegate = context.coordinator
        context.coordinator.lastHTML = html
        context.coordinator.lastBase = AppSettings.shared.serverURL.absoluteString
        wv.loadHTMLString(html, baseURL: AppSettings.shared.serverURL)
        return wv
    }

    func updateUIView(_ uiView: WKWebView, context: Context) {
        // 外观切换（系统深色切换 / 设置里改档）→ 同步给网页，正文配色才跟得上
        let style: UIUserInterfaceStyle = (colorScheme == .dark) ? .dark : .light
        if uiView.overrideUserInterfaceStyle != style { uiView.overrideUserInterfaceStyle = style }
        // 跳转索引被重置为 nil 时（同一条目可重复点击）同步清记录
        if jumpToIndex == nil { context.coordinator.lastJump = nil }
        // 大纲跳转：索引变化时驱动 WebView 滚动到对应标题
        if let idx = jumpToIndex, context.coordinator.lastJump != idx {
            context.coordinator.lastJump = idx
            uiView.evaluateJavaScript(
                "document.querySelectorAll('h1,h2,h3')[\(idx)].scrollIntoView({behavior:'smooth'})",
                completionHandler: nil)
        }
        // 页内查找信号：变化时驱动 JS（seq 自增保证「连点下一个」每次都执行）
        if let sig = findSignal, context.coordinator.lastFindSignal != sig {
            context.coordinator.lastFindSignal = sig
            if uiView.isLoading {
                context.coordinator.pendingFind = sig   // DOM 还没就绪，等 didFinish
            } else {
                context.coordinator.runFind(sig, in: uiView)
            }
        }
        // 主备地址互换（ServerProbe）之后：页面里的相对链接/附件还指旧地址 → 必须重载一次。
        // ⚠️ 图片不受影响（已走 trilium-img），但站内笔记链接、附件下载会指到废地址。
        let base = AppSettings.shared.serverURL.absoluteString
        if context.coordinator.lastBase != base {
            context.coordinator.lastBase = base
            context.coordinator.lastHTML = ""   // 逼下面按新 baseURL 重载
        }
        guard context.coordinator.lastHTML != html else { return }
        // 只有「已经完成首次排版」后才记位置：首屏那次加载要走正常的阅读进度恢复
        context.coordinator.reloadRestoreY = context.coordinator.hasRestored
            ? uiView.scrollView.contentOffset.y : nil
        context.coordinator.lastHTML = html
        // 正文重载会把 JS 侧高亮清掉：查找开着的话，加载完自动重跑当前关键词
        if case .search? = findSignal?.action, let sig = findSignal {
            context.coordinator.pendingFind = sig
        }
        uiView.loadHTMLString(html, baseURL: AppSettings.shared.serverURL)
    }
}

/// 大纲目录条目（id = h1~h3 NodeList 中的下标，跳转时按同序查询）
struct OutlineItem: Identifiable {
    let id: Int
    let level: Int
    let text: String
}

/// 系统分享面板（UIActivityViewController 包装）
struct ShareSheet: UIViewControllerRepresentable {
    let items: [Any]

    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: items, applicationActivities: nil)
    }

    func updateUIViewController(_ uiViewController: UIActivityViewController, context: Context) {}
}

/// 网页编辑器兜底：加载服务端 Trilium 页面（#root/<noteId>），完整 CKEditor 能力
/// （表格/LaTeX/图片插入/格式刷）。首次使用需在页面里登录一次（密码+验证码），
/// cookie 由 WKWebsiteDataStore 持久化，之后免登录。
struct WebEditorView: View {
    let note: Note
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationView {
            FullWebView(url: editorURL)
                .ignoresSafeArea(edges: .bottom)
                .navigationTitle("网页编辑")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("完成") { dismiss() }
                    }
                }
        }
        .navigationViewStyle(.stack)
    }

    private var editorURL: URL {
        let base = AppSettings.shared.serverURL
        return URL(string: base.absoluteString + "/#root/" + note.noteId) ?? base
    }
}

/// 完整网页视图（共享进程池，cookie/登录态跨打开复用）
struct FullWebView: UIViewRepresentable {
    static let sharedProcessPool = WKProcessPool()
    let url: URL
    /// 网页编辑器 / 服务端页面同样只认 UIKit 外观，必须显式透传
    @Environment(\.colorScheme) private var colorScheme

    func makeUIView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.processPool = FullWebView.sharedProcessPool
        let wv = WKWebView(frame: .zero, configuration: config)
        wv.allowsBackForwardNavigationGestures = true
        wv.overrideUserInterfaceStyle = (colorScheme == .dark) ? .dark : .light
        wv.load(URLRequest(url: url))
        return wv
    }

    func updateUIView(_ uiView: WKWebView, context: Context) {
        let style: UIUserInterfaceStyle = (colorScheme == .dark) ? .dark : .light
        if uiView.overrideUserInterfaceStyle != style { uiView.overrideUserInterfaceStyle = style }
    }
}

/// 图片查看：双指捏合缩放（1x~6x）+ 双击 1x/2x 切换；放大后可拖动平移，缩回 1x 自动复位
struct ZoomableImageView: View {
    let image: UIImage
    @State private var scale: CGFloat = 1
    @State private var lastScale: CGFloat = 1
    @State private var offset: CGSize = .zero
    @State private var lastOffset: CGSize = .zero

    private func reset() {
        withAnimation(.spring(response: 0.3, dampingFraction: 0.8)) {
            scale = 1; lastScale = 1; offset = .zero; lastOffset = .zero
        }
    }

    var body: some View {
        GeometryReader { geo in
            Image(uiImage: image)
                .resizable()
                .scaledToFit()
                .frame(width: geo.size.width, height: geo.size.height)
                .scaleEffect(scale)
                .offset(offset)
                .gesture(
                    MagnificationGesture()
                        .onChanged { v in scale = min(max(lastScale * v, 1), 6) }
                        .onEnded { _ in
                            lastScale = scale
                            if scale <= 1.01 { reset() }
                        }
                )
                .simultaneousGesture(
                    DragGesture()
                        .onChanged { v in
                            guard scale > 1 else { return }
                            offset = CGSize(width: lastOffset.width + v.translation.width,
                                            height: lastOffset.height + v.translation.height)
                        }
                        .onEnded { _ in lastOffset = offset }
                )
                .onTapGesture(count: 2) {
                    if scale > 1 { reset() } else {
                        withAnimation(.spring(response: 0.3, dampingFraction: 0.8)) { scale = 2; lastScale = 2 }
                    }
                }
        }
    }
}
