import XCTest
@testable import TriliumMobile

/// 纯函数单元测试：这些函数不碰网络/UI，是最值得测、也最容易回归的部分。
final class PureFunctionTests: XCTestCase {

    // MARK: - NoteRow.plainText（HTML → 纯文本）

    func testPlainTextStripsTags() {
        XCTAssertEqual(NoteRow.plainText(from: "<p>hello <b>world</b></p>"), "hello world")
    }

    func testPlainTextDecodesEntities() {
        XCTAssertEqual(NoteRow.plainText(from: "a &amp; b &lt; c"), "a & b < c")
    }

    func testPlainTextEmpty() {
        XCTAssertEqual(NoteRow.plainText(from: "   "), "")
    }

    // MARK: - ComposeView.html（纯文本 → 段落 HTML）

    func testHTMLSingleParagraph() {
        XCTAssertEqual(ComposeView.html(fromPlain: "hello"), "<p>hello</p>")
    }

    func testHTMLMultiParagraph() {
        XCTAssertEqual(ComposeView.html(fromPlain: "a\n\nb"), "<p>a</p><p>b</p>")
    }

    func testHTMLEscapesSpecialChars() {
        XCTAssertEqual(ComposeView.html(fromPlain: "a < b & c"), "<p>a &lt; b &amp; c</p>")
    }

    func testHTMLBlankInput() {
        XCTAssertEqual(ComposeView.html(fromPlain: "  \n\n  "), "")
    }

    // MARK: - NoteDetailView.fileExtension / sniffExtension（附件扩展名判定）

    func testFileExtensionFromMime() {
        XCTAssertEqual(NoteDetailView.fileExtension(mime: "application/pdf", name: "doc"), "pdf")
    }

    func testFileExtensionFromName() {
        XCTAssertEqual(NoteDetailView.fileExtension(mime: nil, name: "report.pdf"), "pdf")
    }

    func testFileExtensionUnknown() {
        XCTAssertEqual(NoteDetailView.fileExtension(mime: nil, name: "noext"), "")
    }

    func testSniffPDF() {
        XCTAssertEqual(NoteDetailView.sniffExtension(Data([0x25, 0x50, 0x44, 0x46])), "pdf")
    }

    func testSniffZIP() {
        XCTAssertEqual(NoteDetailView.sniffExtension(Data([0x50, 0x4B, 0x03, 0x04])), "zip")
    }

    func testSniffPNG() {
        XCTAssertEqual(NoteDetailView.sniffExtension(Data([0x89, 0x50, 0x4E, 0x47])), "png")
    }

    func testSniffUnknown() {
        XCTAssertNil(NoteDetailView.sniffExtension(Data([0x00, 0x01, 0x02])))
    }

    // MARK: - PendingOp 向后兼容（老版本队列缺 noteType/baseStamp/conflicted）

    func testPendingOpDecodesLegacyJSON() throws {
        let json = """
        [{"kind":"putContent","id":"1","noteId":"abc","title":"t","content":"c","createdAt":0}]
        """.data(using: .utf8)!
        let ops = try JSONDecoder().decode([PendingOp].self, from: json)
        XCTAssertEqual(ops.count, 1)
        XCTAssertNil(ops[0].noteType)      // 老队列没有这个键，必须是 nil 而不是抛错
        XCTAssertFalse(ops[0].conflicted)
    }

    func testPendingOpRoundTripsCreateWithBody() throws {
        let op = PendingOp(kind: "create", id: "2", noteId: "", title: "标题",
                           content: "<p>正文</p>", noteType: "text", parentNoteId: "inbox")
        let data = try JSONEncoder().encode(op)
        let back = try JSONDecoder().decode(PendingOp.self, from: data)
        XCTAssertEqual(back.content, "<p>正文</p>")
        XCTAssertEqual(back.noteType, "text")
        XCTAssertEqual(back.parentNoteId, "inbox")
    }

    // MARK: - 阅读页 HTML 增强脚本（2026-10-22 前 <script> 未闭合，整段 JS 语法错误）

    func testWrappedHTMLHasBalancedScriptTags() {
        let html = NoteHTML.wrap(title: "t", raw: "<p>x</p>", noteType: "text")
        let opens = html.components(separatedBy: "<script").count - 1
        let closes = html.components(separatedBy: "</script>").count - 1
        XCTAssertEqual(opens, closes, "增强脚本里 <script> 与 </script> 必须成对，否则整段不执行")
    }

    // MARK: - 页内查找（阅读页放大镜）

    func testFindScriptPresentInWrappedHTML() {
        let html = NoteHTML.wrap(title: "t", raw: "<p>x</p>", noteType: "text")
        XCTAssertTrue(html.contains("window.__triliumFind"), "查找脚本必须随增强脚本注入")
        XCTAssertTrue(html.contains("tf-hit"), "命中高亮样式必须存在")
        XCTAssertTrue(html.contains("tf-cur"), "当前命中样式必须存在")
    }

    func testJSLiteralEscapesSpecials() {
        // 关键词含引号/反斜杠/换行时必须是合法 JS 字符串字面量
        XCTAssertEqual(ContentWebView.Coordinator.jsLiteral(#"a"b\c"# + "\nd"), "\"a\\\"b\\\\c\\nd\"")
        XCTAssertEqual(ContentWebView.Coordinator.jsLiteral(""), "\"\"")
    }

    /// 回归：旧实现用 JSONSerialization.data(withJSONObject: String) —— 顶层非数组/字典会抛
    /// **ObjC 异常**（try? 接不住）→ 一点查找条就闪退。纯手写转义必须覆盖这些字符。
    func testJSLiteralEscapesControlAndLineSeparators() {
        // 控制字符 \u0001 / \u001f
        XCTAssertEqual(ContentWebView.Coordinator.jsLiteral("\u{01}"), "\"\\u0001\"")
        XCTAssertEqual(ContentWebView.Coordinator.jsLiteral("\u{1f}"), "\"\\u001f\"")
        // U+2028 / U+2029 在 JS 里是行终止符，不转义会把字面量截断
        XCTAssertEqual(ContentWebView.Coordinator.jsLiteral("\u{2028}"), "\"\\u2028\"")
        XCTAssertEqual(ContentWebView.Coordinator.jsLiteral("\u{2029}"), "\"\\u2029\"")
        // 中文/emoji 原样保留（不能被转义成 \uXXXX）
        XCTAssertEqual(ContentWebView.Coordinator.jsLiteral("笔记😀"), "\"笔记😀\"")
    }

    /// 生成出来的字面量必须是**成对闭合**的（引号数为偶数），否则整段 JS 语法错误
    func testJSLiteralQuotesBalanced() {
        for s in ["", "a\"b", "a\\b", "\n\r\t", "\u{2028}", "x\u{01}y", "中文\"引号"] {
            let lit = ContentWebView.Coordinator.jsLiteral(s)
            XCTAssertTrue(lit.hasPrefix("\"") && lit.hasSuffix("\""), "字面量必须以引号包裹：\(s)")
            // 去掉首尾引号后，内部不应再出现未转义的裸引号
            let inner = String(lit.dropFirst().dropLast())
            var i = inner.startIndex
            while i < inner.endIndex {
                if inner[i] == "\\" {
                    i = inner.index(after: i)
                    if i < inner.endIndex { i = inner.index(after: i) }
                    continue
                }
                XCTAssertNotEqual(inner[i], "\"", "字面量内部出现未转义引号：\(s)")
                i = inner.index(after: i)
            }
        }
    }

    func testIntPairParsing() {
        XCTAssertEqual(ContentWebView.Coordinator.intPair([1, 12] as [Any]).1, 12)
        XCTAssertEqual(ContentWebView.Coordinator.intPair([NSNumber(value: 3), NSNumber(value: 7)]).0, 3)
        // 非数组 / 长度不足 → 0/0，别崩
        XCTAssertEqual(ContentWebView.Coordinator.intPair("x").0, 0)
        XCTAssertEqual(ContentWebView.Coordinator.intPair(nil).1, 0)
        XCTAssertEqual(ContentWebView.Coordinator.intPair([NSNumber(value: 1)]).1, 0)
    }

    func testIntValueParsing() {
        XCTAssertEqual(ContentWebView.Coordinator.intValue(NSNumber(value: 5)), 5)
        XCTAssertEqual(ContentWebView.Coordinator.intValue(nil), 0)
        XCTAssertEqual(ContentWebView.Coordinator.intValue("x"), 0)
    }

    // MARK: - NoteCache 版本戳（打开过的笔记不重复云加载，改过才同步）

    func testStampSaveAndOverwrite() {
        NoteCache.shared.saveStamp("test-stamp-1", stamp: "v1")
        XCTAssertEqual(NoteCache.shared.cachedStamp("test-stamp-1"), "v1")
        NoteCache.shared.saveStamp("test-stamp-1", stamp: "v2")
        XCTAssertEqual(NoteCache.shared.cachedStamp("test-stamp-1"), "v2")
    }

    func testStampEmptyIsIgnored() {
        // 空戳（服务端没返回 utcDateModified）不能覆盖已有记录，也不能新增
        NoteCache.shared.saveStamp("test-stamp-2", stamp: "")
        XCTAssertNil(NoteCache.shared.cachedStamp("test-stamp-2"))
        NoteCache.shared.saveStamp("test-stamp-2", stamp: nil)
        XCTAssertNil(NoteCache.shared.cachedStamp("test-stamp-2"))
    }

    func testSaveContentRecordsStamp() {
        NoteCache.shared.saveContent("test-stamp-3", text: "x", stamp: "s1")
        XCTAssertEqual(NoteCache.shared.cachedStamp("test-stamp-3"), "s1")
        // 编辑器本地保存（不传戳）不能动已记录的版本戳：
        // 服务端已改成新戳，保持旧戳才能让下次打开发现不一致并重拉
        NoteCache.shared.saveContent("test-stamp-3", text: "y")
        XCTAssertEqual(NoteCache.shared.cachedStamp("test-stamp-3"), "s1")
    }

    func testRemoveClearsStamp() {
        NoteCache.shared.saveStamp("test-stamp-4", stamp: "v")
        NoteCache.shared.remove("test-stamp-4")
        XCTAssertNil(NoteCache.shared.cachedStamp("test-stamp-4"))
    }

    // MARK: - 富文本编辑：整篇 HTML → 可编辑片段

    func testEditableBodyStripsFullDocument() {
        let html = "<!DOCTYPE html><html><head><title>x</title></head><body><p>hi</p></body></html>"
        XCTAssertEqual(RichTextEditorView.editableBody(from: html), "<p>hi</p>")
    }

    func testEditableBodyKeepsFragment() {
        XCTAssertEqual(RichTextEditorView.editableBody(from: "<p>a</p>"), "<p>a</p>")
    }

    // MARK: - 富文本编辑页（脚本必须闭合、桥接名要对）

    func testRichEditorPageStructure() {
        let html = RichTextEditorView.pageHTML(body: "<p>x</p>", fontScale: 1.0)
        let opens = html.components(separatedBy: "<script").count - 1
        let closes = html.components(separatedBy: "</script>").count - 1
        XCTAssertEqual(opens, closes)
        XCTAssertTrue(html.contains("contenteditable=\"true\""))
        XCTAssertTrue(html.contains("messageHandlers.state"))
        XCTAssertTrue(html.contains("messageHandlers.dirty"))
        XCTAssertTrue(html.contains("__getHTML"))
        XCTAssertTrue(html.contains("__insertLink"))
    }

    /// 编辑页的图片只能换「显示用」的 src，取值时必须原样换回去 ——
    /// 否则保存会把 trilium-img:// 写回服务端，别的客户端全裂。
    func testRichEditorMapsImagesWithoutPollutingSavedHTML() throws {
        let html = RichTextEditorView.pageHTML(body: #"<img src="api/attachments/AbC/image/a.png">"#, fontScale: 1.0)
        XCTAssertTrue(html.contains("data-trilium-src"), "缺少显示地址映射")
        XCTAssertTrue(html.contains("function __mapImages"))
        XCTAssertTrue(html.contains("trilium-img://"), "没有把图片指向本地协议")
        // 取值函数里要有「换回原地址」这一步
        let get = try XCTUnwrap(html.range(of: "function __getHTML()"))
        let tail = String(html[get.lowerBound...])
        let end = tail.range(of: "__IMG_RE")?.lowerBound ?? tail.endIndex
        XCTAssertTrue(String(tail[..<end]).contains("setAttribute('src', mapped[i].getAttribute('data-trilium-src'))"))
        // 脚本标签仍然成对闭合
        XCTAssertEqual(html.components(separatedBy: "<script").count, html.components(separatedBy: "</script>").count)
        // 正文本身不改写：传入什么就是什么
        XCTAssertTrue(html.contains(#"src="api/attachments/AbC/image/a.png""#))
    }

    // MARK: - 双端同步：镜像条目

    /// 老版本写下的 index.json 可能只有 noteId + title —— 整表解不出来就等于镜像清零，
    /// 所以解码必须容错（缺字段给默认值）。
    func testMirrorNoteDecodesTolerantly() throws {
        let json = #"{"abc123": {"noteId": "abc123", "title": "旧笔记"}}"#
        let data = json.data(using: .utf8)!
        let decoded = try JSONDecoder().decode([String: MirrorNote].self, from: data)
        let m = try XCTUnwrap(decoded["abc123"])
        XCTAssertEqual(m.title, "旧笔记")
        XCTAssertEqual(m.type, "text")
        XCTAssertFalse(m.isDeleted)
        XCTAssertNil(m.contentStamp)
        XCTAssertTrue(m.childNoteIds.isEmpty)
    }

    /// contentStamp 是「本地正文对应哪个服务端版本」的账，绝不能被元数据覆盖
    /// （覆盖了会误判「正文已最新」，永远不重拉）。
    func testApplyMetadataKeepsContentStamp() {
        var m = MirrorNote(placeholder: "n1")
        m.contentStamp = "2026-01-01 00:00:00.000Z"
        let n = Note(noteId: "n1", title: "新标题", type: "text", mime: nil,
                     isProtected: nil, isArchived: nil, blobId: nil,
                     childNoteIds: ["c1"], parentNoteIds: ["p1"],
                     parentBranchIds: nil, childBranchIds: nil, attributes: nil,
                     dateCreated: nil, dateModified: nil, utcDateCreated: nil,
                     utcDateModified: "2026-02-02 00:00:00.000Z")
        XCTAssertTrue(m.applyMetadata(n))
        XCTAssertEqual(m.title, "新标题")
        XCTAssertEqual(m.contentStamp, "2026-01-01 00:00:00.000Z")
        // 同样数据再应用一次 → 没有变化（不惊动 UI、不重发通知）
        XCTAssertFalse(m.applyMetadata(n))
    }

    /// 需要镜像正文的判定：文本类、非加密、戳落后于服务端
    func testMirrorNoteContentKind() {
        var m = MirrorNote(placeholder: "n2")
        m.type = "text"
        m.utcDateModified = "2026-02-02 00:00:00.000Z"
        XCTAssertTrue(m.isTextContent)
        XCTAssertNotEqual(m.contentStamp, m.versionStamp)   // 没镜像过 → 需要拉

        var img = MirrorNote(placeholder: "n3")
        img.type = "image"
        XCTAssertFalse(img.isTextContent)                    // 图片按需下载，不进正文镜像

        var prot = MirrorNote(placeholder: "n4")
        prot.type = "text"
        prot.isProtected = true
        XCTAssertTrue(prot.isProtected)
    }

    // MARK: - 正文图片：相对地址 → 本地协议

    /// 双端同步后正文是镜像秒开的，baseURL 可能是「探测前那个不可达地址」，
    /// 图片必须由原生代取 —— 所以相对地址一律改写成 trilium-img://image/<id>。
    func testRewriteRelativeImageSource() {
        let html = #"<p>x</p><img src="api/images/AbC123/pic.png" alt="a">"#
        let out = NoteHTML.rewriteImageSources(html)
        XCTAssertTrue(out.contains(#"src="trilium-img://image/AbC123""#), out)
        XCTAssertFalse(out.contains("api/images/"), out)
    }

    func testRewriteRootedAndAbsoluteImageSource() {
        let rooted = #"<img src="/api/images/Img1/a.jpg">"#
        XCTAssertTrue(NoteHTML.rewriteImageSources(rooted).contains("trilium-img://image/Img1"))
        let absolute = #"<img src="https://nas.example:18190/api/images/Img2/b%20c.webp">"#
        XCTAssertTrue(NoteHTML.rewriteImageSources(absolute).contains("trilium-img://image/Img2"))
        // 单引号写法同样要吃掉
        let single = "<img src='api/images/Img3/c.gif'>"
        XCTAssertTrue(NoteHTML.rewriteImageSources(single).contains("trilium-img://image/Img3"))
    }

    /// 为知笔记导入的笔记用的是附件内嵌图（api/attachments/<id>/image/...），
    /// 第一版只认 api/images/ → 用户实测图照样裂。两种必须都认，且 host 要分开。
    func testRewriteAttachmentImageSource() {
        let html = #"<img style="aspect-ratio:1471/1407;" src="api/attachments/bffO3tp2WzZB/image/%E5%9B%BE%E7%89%87.png" width="1471">"#
        let out = NoteHTML.rewriteImageSources(html)
        XCTAssertTrue(out.contains(#"src="trilium-img://attachment/bffO3tp2WzZB""#), out)
        XCTAssertTrue(out.contains(#"width="1471""#))          // 其它属性不能被吃掉
        XCTAssertFalse(out.contains("api/attachments/"))
        // 一篇里两种混排：各归各的 host
        let mixed = #"<img src="api/images/N1/a.png"><img src="/api/attachments/A2/image/b.png">"#
        let m = NoteHTML.rewriteImageSources(mixed)
        XCTAssertTrue(m.contains("trilium-img://image/N1") && m.contains("trilium-img://attachment/A2"), m)
        // 外站图片（为知迁移残留的 wiznote-desktop 等）不属于 Trilium，原样保留
        let external = #"<img src="http://wiznote-desktop/ks/a.png">"#
        XCTAssertEqual(NoteHTML.rewriteImageSources(external), external)
    }

    func testRewriteLeavesOtherHTMLAlone() {
        let html = "<p>没有图片</p><a href=\"api/notes/x\">链接</a>"
        XCTAssertEqual(NoteHTML.rewriteImageSources(html), html)
    }

    /// 图片类型只能靠魔术字节判（文件名已被丢掉，镜像里也未必有 mime）
    func testImageMimeSniffing() {
        XCTAssertEqual(NoteImageSchemeHandler.mimeType(of: Data([0x89, 0x50, 0x4E, 0x47, 0x0D])), "image/png")
        XCTAssertEqual(NoteImageSchemeHandler.mimeType(of: Data([0xFF, 0xD8, 0xFF, 0xE0])), "image/jpeg")
        XCTAssertEqual(NoteImageSchemeHandler.mimeType(of: Data("GIF89a".utf8)), "image/gif")
        XCTAssertEqual(NoteImageSchemeHandler.mimeType(of: Data("<svg xmlns=\"x\"></svg>".utf8)), "image/svg+xml")
        XCTAssertEqual(NoteImageSchemeHandler.mimeType(of: Data([0x00, 0x01])), "application/octet-stream")
    }
}
