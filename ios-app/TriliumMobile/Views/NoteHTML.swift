import Foundation

/// HTML 包装工具（抽离，供阅读页复用）
enum NoteHTML {

/// 代码块增强：给每个 pre 动态包一层 + 右上角「复制」按钮（纯 JS，无需原生桥）。
    /// clipboard API 不可用时降级 execCommand；完整 HTML 文档分支同样注入。
    private static let codeEnhance = """
    <style>
      .code-wrap { position: relative; }
      .code-wrap .copy-btn {
        position: absolute; top: 6px; right: 6px; z-index: 5;
        font-size: 12px; padding: 2px 8px; border-radius: 6px;
        border: 1px solid rgba(120,120,128,0.3);
        background: rgba(255,255,255,0.88); color: #333; opacity: 0.85;
      }
      @media (prefers-color-scheme: dark) {
        .code-wrap .copy-btn { background: rgba(60,60,67,0.88); color: #ddd; }
      }
      img { -webkit-touch-callout: none; }
      /* 回到顶部：长文翻到下面就懒得往回滑了，滚动过一屏才浮出来 */
      #to-top-btn {
        position: fixed; right: 14px; bottom: calc(24px + env(safe-area-inset-bottom));
        width: 40px; height: 40px; border-radius: 20px;
        border: 1px solid rgba(120,120,128,0.28);
        background: rgba(255,255,255,0.94); color: #333;
        font-size: 18px; line-height: 38px; text-align: center;
        opacity: 0; pointer-events: none; z-index: 9999;
        transition: opacity .2s ease; box-shadow: 0 2px 10px rgba(0,0,0,0.14);
      }
      #to-top-btn.show { opacity: 1; pointer-events: auto; }
      @media (prefers-color-scheme: dark) {
        #to-top-btn { background: rgba(58,58,60,0.94); color: #eee; }
      }
      /* 页内查找命中高亮：tf-hit = 全部命中，tf-cur = 当前跳到的那个 */
      mark.tf-hit { background: rgba(255, 213, 0, 0.45); color: inherit; border-radius: 2px; }
      mark.tf-cur { background: #ff9f0a; color: #fff; border-radius: 2px; }
    </style>
    <script>
    // 长按图片 600ms → 通知原生保存到相册（禁掉系统 callout，统一走自家流程）
    (function() {
      var timer;
      document.addEventListener('touchstart', function(e) {
        var img = e.target.closest ? e.target.closest('img') : null;
        if (!img || !img.src) return;
        timer = setTimeout(function() {
          window.webkit && window.webkit.messageHandlers.imgsave &&
            window.webkit.messageHandlers.imgsave.postMessage(img.src);
        }, 600);
      }, { passive: true });
      ['touchend', 'touchmove', 'touchcancel'].forEach(function(ev) {
        document.addEventListener(ev, function() { clearTimeout(timer); }, { passive: true });
      });
    })();
    // 大纲上报：收集 h1~h3 发给原生（大纲目录入口用）
    document.addEventListener('DOMContentLoaded', function() {
      var out = [];
      document.querySelectorAll('h1,h2,h3').forEach(function(h) {
        out.push([parseInt(h.tagName.substring(1), 10), h.textContent.trim()]);
      });
      window.webkit && window.webkit.messageHandlers.outline &&
        window.webkit.messageHandlers.outline.postMessage(out);
    });
    </script>
    <script>
    document.addEventListener('DOMContentLoaded', function() {
      document.querySelectorAll('pre').forEach(function(pre) {
        if (pre.parentElement && pre.parentElement.className === 'code-wrap') return;
        var wrap = document.createElement('div');
        wrap.className = 'code-wrap';
        pre.parentNode.insertBefore(wrap, pre);
        wrap.appendChild(pre);
        var btn = document.createElement('button');
        btn.className = 'copy-btn'; btn.type = 'button'; btn.textContent = '复制';
        wrap.appendChild(btn);
      });
    });
    document.addEventListener('click', function(e) {
      var btn = e.target.closest ? e.target.closest('.copy-btn') : null;
      if (!btn) return;
      var pre = btn.parentElement.querySelector('pre');
      var text = pre ? pre.innerText : '';
      var done = function() {
        btn.textContent = '已复制';
        setTimeout(function() { btn.textContent = '复制'; }, 1500);
      };
      var fallback = function() {
        var ta = document.createElement('textarea');
        ta.value = text; ta.style.position = 'fixed'; ta.style.opacity = '0';
        document.body.appendChild(ta); ta.select();
        try { document.execCommand('copy'); done(); } catch (err) {}
        document.body.removeChild(ta);
      };
      if (navigator.clipboard && navigator.clipboard.writeText) {
        navigator.clipboard.writeText(text).then(done).catch(fallback);
      } else { fallback(); }
    });
    </script>
    <script>
    // 回到顶部按钮：纯前端，不经过原生桥；页面没有滚动时自动隐藏
    (function() {
      function makeBtn() {
        if (document.getElementById('to-top-btn')) return;
        var b = document.createElement('div');
        b.id = 'to-top-btn';
        b.textContent = '↑';
        b.addEventListener('click', function() {
          window.scrollTo({ top: 0, behavior: 'smooth' });
        });
        document.body.appendChild(b);
        window.addEventListener('scroll', function() {
          if (window.scrollY > 600) b.classList.add('show');
          else b.classList.remove('show');
        }, { passive: true });
      }
      if (document.readyState === 'loading') {
        document.addEventListener('DOMContentLoaded', makeBtn);
      } else { makeBtn(); }
    })();
    </script>
    <script>
    // 图片加载失败（离线 / 服务端暂时不通）：给个浅色占位块，
    // 别让正文里满屏「破图」图标 —— 离线阅读时这几乎是必然现象。
    window.addEventListener('error', function (e) {
      var img = e.target;
      if (!img || img.tagName !== 'IMG' || img.getAttribute('data-failed')) return;
      img.setAttribute('data-failed', '1');
      img.style.minHeight = '28px';
      img.style.background = 'rgba(120,120,128,0.12)';
      img.style.borderRadius = '6px';
      if (!img.alt) img.alt = '图片未加载（离线？）';
    }, true);
    </script>
    <script>
    // 页内查找（阅读页放大镜）：__triliumFind.run(q) 高亮全部命中并跳第一个，
    // step(±1) 前后跳并返回 [当前序号, 总数]，clear() 还原 DOM。
    // 纯 DOM 实现：WKWebView 原生 find API 要 iOS 16，CSS Highlight API 要 17。
    (function() {
      var marks = [], idx = -1;
      function clear() {
        for (var i = 0; i < marks.length; i++) {
          var m = marks[i];
          if (m.parentNode) m.parentNode.replaceChild(document.createTextNode(m.textContent), m);
        }
        // 合并被拆散的文本节点：反复查找后节点会碎片化，越搜越慢
        if (document.body) document.body.normalize();
        marks = []; idx = -1;
      }
      function run(q) {
        clear();
        if (!q || !document.body) return 0;
        var needle = q.toLowerCase();
        var walker = document.createTreeWalker(document.body, NodeFilter.SHOW_TEXT, {
          acceptNode: function(n) {
            if (!n.nodeValue || !n.nodeValue.trim()) return NodeFilter.FILTER_REJECT;
            var p = n.parentElement;
            if (!p) return NodeFilter.FILTER_REJECT;
            var tag = p.tagName;
            if (tag === 'SCRIPT' || tag === 'STYLE' || tag === 'NOSCRIPT' || tag === 'MARK') return NodeFilter.FILTER_REJECT;
            // 代码块「复制」按钮、回到顶部按钮的文字不该被搜出来
            if (p.closest('button') || p.closest('#to-top-btn')) return NodeFilter.FILTER_REJECT;
            // SVG 文字节点里插 HTML 的 <mark> 会破坏渲染，直接跳过
            if (p.closest('svg')) return NodeFilter.FILTER_REJECT;
            return NodeFilter.FILTER_ACCEPT;
          }
        });
        var nodes = [];
        while (walker.nextNode()) nodes.push(walker.currentNode);
        for (var i = 0; i < nodes.length; i++) {
          var node = nodes[i], text = node.nodeValue, lower = text.toLowerCase();
          var pos = 0, j, frag = null;
          while ((j = lower.indexOf(needle, pos)) !== -1) {
            if (!frag) frag = document.createDocumentFragment();
            if (j > pos) frag.appendChild(document.createTextNode(text.slice(pos, j)));
            var m = document.createElement('mark');
            m.className = 'tf-hit';
            m.textContent = text.slice(j, j + needle.length);
            frag.appendChild(m);
            marks.push(m);
            pos = j + needle.length;
          }
          if (frag) {
            if (pos < text.length) frag.appendChild(document.createTextNode(text.slice(pos)));
            node.parentNode.replaceChild(frag, node);
          }
        }
        if (marks.length) return step(1)[1];
        return 0;
      }
      function step(dir) {
        if (!marks.length) return [0, 0];
        if (idx >= 0 && marks[idx]) marks[idx].classList.remove('tf-cur');
        idx = (idx + dir + marks.length) % marks.length;
        var m = marks[idx];
        m.classList.add('tf-cur');
        m.scrollIntoView({ behavior: 'smooth', block: 'center' });
        return [idx + 1, marks.length];
      }
      window.__triliumFind = { run: run, step: step, clear: clear };
    })();
    </script>
    """

    /// mermaid.min.js 全文（Bundle 内联，~2.6MB；只加载一次）
    private static let mermaidJS: String = {
        guard let url = Bundle.main.url(forResource: "mermaid", withExtension: "js"),
              let s = try? String(contentsOf: url, encoding: .utf8) else {
            AppLogger.shared.log("mermaid.js 资源缺失")
            return ""
        }
        // 保险：防止 JS 字符串中出现的 </script> 截断 HTML
        return s.replacingOccurrences(of: "</script", with: "<\\/script", options: .caseInsensitive)
    }()

    /// mermaid 类型笔记：代码 → 本地渲染图表（无外网也能看，官方移动端没有的能力）
    static func wrapMermaid(title: String, code: String) -> String {
        guard !mermaidJS.isEmpty else {
            return wrap(title: title, raw: "<pre>\(code)</pre>", noteType: "code")
        }
        let escaped = code
            .replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
        return """
        <!DOCTYPE html>
        <html><head>
        <meta charset="utf-8">
        <meta name="viewport" content="width=device-width, initial-scale=1.0, maximum-scale=3.0">
        <style>
          body { font-family: -apple-system, "PingFang SC", sans-serif;
                 margin: 0; padding: 16px 18px 60px; word-wrap: break-word;
                 -webkit-text-size-adjust: 100%; background: #fff; }
          @media (prefers-color-scheme: dark) { body { background: #000; } }
          h1 { font-size: 24px; margin: 8px 0 16px; }
          .mermaid { display: flex; justify-content: center; }
          .mermaid svg { max-width: 100%; height: auto; }
          .err { color: #c0392b; font-size: 13px; white-space: pre-wrap; }
        </style>
        </head><body>
        <h1>\(title.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;"))</h1>
        <pre class="mermaid">
        \(escaped)
        </pre>
        <script>\(mermaidJS)</script>
        <script>
        mermaid.initialize({
          startOnLoad: true,
          theme: window.matchMedia('(prefers-color-scheme: dark)').matches ? 'dark' : 'default',
          securityLevel: 'loose'
        });
        mermaid.parseError = function(err) {
          var el = document.querySelector('.mermaid');
          if (el) { el.className = 'err'; el.textContent = '图表语法错误：' + err; }
        };
        </script>
        </body></html>
        """
    }

    /// 给任意 HTML 注入代码块增强（有 </head> 插头部，否则放开头）
    private static func injectEnhance(_ html: String) -> String {
        // ⚠️ 别用 html.lowercased().contains(...)：正文动辄几百 KB～几 MB，
        //    为了找个标签把整篇小写复制一遍，纯浪费内存和 CPU。
        if html.range(of: "</head>", options: .caseInsensitive) != nil {
            return html.replacingOccurrences(of: "</head>", with: codeEnhance + "</head>", options: .caseInsensitive)
        }
        return codeEnhance + html
    }

    /// 正文里的图片改走本地协议，由原生代取：
    ///   - `api/images/<noteId>/<file>`        → `trilium-img://image/<noteId>`（图片笔记）
    ///   - `api/attachments/<id>/image/<file>` → `trilium-img://attachment/<id>`（附件内嵌图）
    ///
    /// 为什么不交给 WKWebView 自己按相对路径拿（v1.9.2 实测「正文图全裂」的真凶）：
    ///   1. 这两种都是**相对**地址，要靠 baseURL = 当前服务器地址。双端同步之后
    ///      正文是本地镜像秒开的，页面常常在地址探测（主备互换）之前就渲染完了，
    ///      baseURL 指着不可达的那个地址 → 文字有（镜像来的），图片全裂；
    ///   2. 网页子资源请求**不带 ETAPI token**，附件图片接口要鉴权，同样全裂；
    ///   3. 断网时不可能有图，哪怕镜像里早就存过。
    /// 改走原生之后：镜像里有就直接回，没有就用 ETAPI（带 token、用当前地址）拉一次并永久入镜像。
    ///
    /// ⚠️ 实测（2026-12-14，用户一篇从为知笔记导入的笔记）：用的地址是
    ///    `api/attachments/<id>/image/...`，**不是** `api/images/...` —— 第一版只认 images，图照样裂。
    static func rewriteImageSources(_ html: String) -> String {
        guard html.range(of: "api/images/", options: .caseInsensitive) != nil
           || html.range(of: "api/attachments/", options: .caseInsensitive) != nil else { return html }
        // 相对 / 根相对 / 带完整主机名 三种写法都要吃掉；只留 id，文件名由原生重新嗅探 MIME
        let pattern = "(?i)(src\\s*=\\s*[\"'])(?:https?://[^\"']+?/)?/?(?:api/)(images|attachments)/([^/\"'?]+)[^\"']*([\"'])"
        guard let re = try? NSRegularExpression(pattern: pattern) else { return html }
        let ns = html as NSString
        let matches = re.matches(in: html, range: NSRange(location: 0, length: ns.length))
        guard !matches.isEmpty else { return html }
        // 从后往前替换，前面匹配的区间不会被挪位
        var out = html
        for m in matches.reversed() {
            let quote = ns.substring(with: m.range(at: 1))
            let kind = ns.substring(with: m.range(at: 2)).lowercased()
            let id = ns.substring(with: m.range(at: 3))
            let end = ns.substring(with: m.range(at: 4))
            let host = (kind == "attachments") ? NoteImageScheme.attachmentHost : NoteImageScheme.imageHost
            let target = "\(quote)\(NoteImageScheme.name)://\(host)/\(id)\(end)"
            if let r = Range(m.range, in: out) { out.replaceSubrange(r, with: target) }
        }
        return out
    }

    /// fontScale：阅读页字号缩放（1.0 = 17px 标准）
    static func wrap(title: String, raw: String, noteType: String, fontScale: Double = 1.0) -> String {
        let fontSize = Int((17 * fontScale).rounded())
        let escapedTitle = title
            .replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")

        let bodyContent: String
        if noteType == "code" {
            let escaped = raw
                .replacingOccurrences(of: "&", with: "&amp;")
                .replacingOccurrences(of: "<", with: "&lt;")
                .replacingOccurrences(of: ">", with: "&gt;")
            bodyContent = "<pre>\(escaped)</pre>"
        } else {
            bodyContent = rewriteImageSources(raw)
        }

        // 只取开头几十个字符判类型：以前对整篇 raw 做 lowercased()，
        // 一篇 1MB 的笔记就要白复制 1MB 字符串
        let head = raw.trimmingCharacters(in: .whitespacesAndNewlines).prefix(24).lowercased()
        if noteType != "code" && (head.hasPrefix("<!doctype") || head.hasPrefix("<html")) {
            let mobileCSS = """
            <style>
              body { font-family: -apple-system, "PingFang SC", sans-serif;
                     font-size: \(fontSize)px; line-height: 1.75; color: #1c1c1e;
                     padding: 16px 18px 60px;
                     word-wrap: break-word; -webkit-text-size-adjust: 100%; }
              @media (prefers-color-scheme: dark) {
                body { background: #000; color: #e5e5e7; }
                a { color: #6bb3ff; }
                img { background: #1c1c1e; }
                blockquote { color: #98989d; }
              }
              h1 { font-size: 24px; line-height: 1.3; margin: 8px 0 16px; }
              h2 { font-size: 20px; margin: 24px 0 10px; }
              h3 { font-size: 18px; margin: 20px 0 8px; }
              p { margin: 10px 0; }
              img { max-width: 100%; height: auto; border-radius: 8px; }
              pre {
                background: rgba(120,120,128,0.12); border-radius: 8px;
                padding: 12px; overflow-x: auto; font-size: 14px; line-height: 1.5;
              }
              code { font-family: ui-monospace, Menlo, monospace; font-size: 0.9em; }
              p code, li code {
                background: rgba(120,120,128,0.12); border-radius: 4px; padding: 1px 5px;
              }
              blockquote {
                border-left: 3px solid rgba(120,120,128,0.4);
                margin: 12px 0; padding: 2px 0 2px 14px; color: #6e6e73;
              }
              table { border-collapse: collapse; width: 100%; margin: 12px 0; font-size: 15px; }
              th, td { border: 1px solid rgba(120,120,128,0.35); padding: 7px 10px; text-align: left; }
              ul, ol { padding-left: 24px; }
              a { color: #0a66c2; }
              hr { border: none; border-top: 1px solid rgba(120,120,128,0.3); margin: 20px 0; }
            </style>
            """
            if raw.range(of: "</head>", options: .caseInsensitive) != nil {
                return injectEnhance(raw.replacingOccurrences(of: "</head>", with: mobileCSS + "</head>", options: .caseInsensitive))
            }
            return injectEnhance(raw)
        }

        let template = """
        <!DOCTYPE html>
        <html><head>
        <meta charset="utf-8">
        <meta name="viewport" content="width=device-width, initial-scale=1.0, maximum-scale=3.0">
        <style>
          * { box-sizing: border-box; }
          body {
            font-family: -apple-system, "PingFang SC", sans-serif;
            font-size: \(fontSize)px; line-height: 1.75; color: #1c1c1e;
            margin: 0; padding: 16px 18px 60px;
            word-wrap: break-word; -webkit-text-size-adjust: 100%;
          }
          @media (prefers-color-scheme: dark) {
            body { background: #000; color: #e5e5e7; }
            a { color: #6bb3ff; }
            img { background: #1c1c1e; }
            blockquote { color: #98989d; }
          }
          h1 { font-size: 24px; line-height: 1.3; margin: 8px 0 16px; }
          h2 { font-size: 20px; margin: 24px 0 10px; }
          h3 { font-size: 18px; margin: 20px 0 8px; }
          p { margin: 10px 0; }
          img { max-width: 100%; height: auto; border-radius: 8px; }
          pre {
            background: rgba(120,120,128,0.12); border-radius: 8px;
            padding: 12px; overflow-x: auto; font-size: 14px; line-height: 1.5;
          }
          code { font-family: ui-monospace, Menlo, monospace; font-size: 0.9em; }
          p code, li code {
            background: rgba(120,120,128,0.12); border-radius: 4px; padding: 1px 5px;
          }
          blockquote {
            border-left: 3px solid rgba(120,120,128,0.4);
            margin: 12px 0; padding: 2px 0 2px 14px; color: #6e6e73;
          }
          table { border-collapse: collapse; width: 100%; margin: 12px 0; font-size: 15px; }
          th, td { border: 1px solid rgba(120,120,128,0.35); padding: 7px 10px; text-align: left; }
          ul, ol { padding-left: 24px; }
          a { color: #0a66c2; }
          hr { border: none; border-top: 1px solid rgba(120,120,128,0.3); margin: 20px 0; }
        </style>
        </head><body>
        <h1>\(escapedTitle)</h1>
        \(bodyContent)
        </body></html>
        """
        return injectEnhance(template)
    }
}
