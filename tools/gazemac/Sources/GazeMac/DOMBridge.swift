import Foundation
import Network
import GazeCore

/// Receives clickable-element snapshots from the Safari userscript on
/// 127.0.0.1 (loopback only; requests must carry the shared token).
final class DOMBridge {
    private var listener: NWListener?
    private let queue = DispatchQueue(label: "gazemac.dombridge")
    private let lock = NSLock()
    private var snapshots: [String: DOMSnapshot] = [:]   // by URL
    private let token: String
    private(set) var lastReceived: Date?

    init(port: Int, token: String) {
        self.token = token
        let params = NWParameters.tcp
        params.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: NWEndpoint.Port(integerLiteral: UInt16(port)))
        do {
            listener = try NWListener(using: params)
        } catch {
            Log.info("DOM bridge: cannot listen on \(port): \(error)")
            return
        }
        listener?.newConnectionHandler = { [weak self] c in self?.handle(c) }
        listener?.stateUpdateHandler = { state in
            if case .failed(let e) = state { Log.info("DOM bridge failed: \(e)") }
        }
        listener?.start(queue: queue)
    }

    /// Latest fresh snapshot for a page (by URL, else by title).
    func snapshot(url: String?, title: String?, maxAge: TimeInterval = 4) -> DOMSnapshot? {
        lock.lock(); defer { lock.unlock() }
        let fresh = snapshots.values.filter { Date().timeIntervalSince($0.receivedAt ?? .distantPast) <= maxAge }
        if let url, let s = fresh.first(where: { $0.url == url }) { return s }
        if let title, !title.isEmpty, let s = fresh.filter({ $0.title == title })
            .max(by: { ($0.receivedAt ?? .distantPast) < ($1.receivedAt ?? .distantPast) }) { return s }
        return nil
    }

    private func handle(_ c: NWConnection) {
        c.start(queue: queue)
        receive(c, buffer: Data())
    }

    private func receive(_ c: NWConnection, buffer: Data) {
        c.receive(minimumIncompleteLength: 1, maximumLength: 1 << 20) { [weak self] data, _, done, error in
            guard let self else { return }
            var buf = buffer
            if let data { buf.append(data) }
            if let req = Self.parse(buf) {
                self.process(req, c)
            } else if done || error != nil || buf.count > 4 << 20 {
                c.cancel()
            } else {
                self.receive(c, buffer: buf)
            }
        }
    }

    private static func parse(_ d: Data) -> (method: String, path: String, body: Data)? {
        guard let sep = d.range(of: Data("\r\n\r\n".utf8)),
              let head = String(data: d[..<sep.lowerBound], encoding: .utf8) else { return nil }
        let lines = head.components(separatedBy: "\r\n")
        let parts = lines.first?.split(separator: " ") ?? []
        guard parts.count >= 2 else { return nil }
        let length = lines.dropFirst().compactMap { l -> Int? in
            let kv = l.split(separator: ":", maxSplits: 1)
            return kv.count == 2 && kv[0].lowercased() == "content-length" ? Int(kv[1].trimmingCharacters(in: .whitespaces)) : nil
        }.first ?? 0
        let body = d[sep.upperBound...]
        guard body.count >= length else { return nil }
        return (String(parts[0]), String(parts[1]), Data(body.prefix(length)))
    }

    private func process(_ r: (method: String, path: String, body: Data), _ c: NWConnection) {
        var status = "204 No Content"
        if r.method == "POST", r.path == "/dom" {
            if var s = try? JSONDecoder().decode(DOMSnapshot.self, from: r.body), s.token == token {
                s.receivedAt = Date()
                lock.lock()
                snapshots[s.url] = s
                if snapshots.count > 30, let oldest = snapshots.min(by: { ($0.value.receivedAt ?? .distantPast) < ($1.value.receivedAt ?? .distantPast) }) {
                    snapshots.removeValue(forKey: oldest.key)
                }
                lastReceived = Date()
                lock.unlock()
            } else {
                status = "403 Forbidden"
            }
        } else if r.path != "/ping" {
            status = "404 Not Found"
        }
        let resp = "HTTP/1.1 \(status)\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
        c.send(content: Data(resp.utf8), completion: .contentProcessed { _ in c.cancel() })
    }

    /// The userscript, with port and token filled in.
    static func userscript(port: Int, token: String) -> String {
        userscriptTemplate.replacingOccurrences(of: "__PORT__", with: "\(port)")
            .replacingOccurrences(of: "__TOKEN__", with: token)
    }
}

private let userscriptTemplate = #"""
// ==UserScript==
// @name         GazeMac bridge
// @namespace    gazemac.local
// @version      1.0.0
// @description  Sends the visible page's clickable elements to GazeMac (127.0.0.1 only) so gaze clicks can snap to them.
// @match        *://*/*
// @run-at       document-idle
// @inject-into  content
// @connect      127.0.0.1
// @grant        GM.xmlHttpRequest
// @noframes
// ==/UserScript==

(() => {
  const ENDPOINT = "http://127.0.0.1:__PORT__/dom";
  const TOKEN = "__TOKEN__";
  const MAX = 800;
  const SEL = [
    "a[href]", "button", "input:not([type=hidden])", "select", "textarea", "summary", "label[for]",
    "[role=button]", "[role=link]", "[role=tab]", "[role=menuitem]", "[role=menuitemcheckbox]",
    "[role=menuitemradio]", "[role=checkbox]", "[role=radio]", "[role=switch]", "[role=option]",
    "[role=textbox]", "[role=searchbox]", "[role=combobox]", "[onclick]",
    "[tabindex]:not([tabindex='-1'])", "[contenteditable='']", "[contenteditable=true]",
  ].join(",");

  const vw = () => window.innerWidth, vh = () => window.innerHeight;
  const visibleRect = (el) => {
    const r = el.getBoundingClientRect();
    if (r.width < 2 || r.height < 2 || r.bottom < 0 || r.right < 0 || r.top > vh() || r.left > vw()) return null;
    return r;
  };
  const label = (el) => (el.getAttribute("aria-label") || el.innerText || el.value || el.title ||
                         el.getAttribute("alt") || el.getAttribute("placeholder") || "").trim().replace(/\s+/g, " ").slice(0, 80);
  const shown = (el) => {
    const s = getComputedStyle(el);
    return s.visibility !== "hidden" && s.display !== "none" && s.pointerEvents !== "none" && parseFloat(s.opacity) > 0.05;
  };

  function collect() {
    const out = [], seen = new Set();
    const push = (el, r, pointer) => {
      if (seen.has(el) || out.length >= MAX) return;
      seen.add(el);
      out.push({ x: r.left, y: r.top, w: r.width, h: r.height, tag: el.tagName.toLowerCase(),
                 role: el.getAttribute("role") || undefined, type: el.getAttribute("type") || undefined,
                 label: label(el) || undefined, pointer: pointer || undefined });
    };
    for (const el of document.querySelectorAll(SEL)) {
      const r = visibleRect(el);
      if (r && shown(el)) push(el, r, false);
    }
    // JS-driven controls: outermost element with cursor:pointer.
    const walker = document.createTreeWalker(document.body || document.documentElement, NodeFilter.SHOW_ELEMENT);
    let n = 0;
    for (let el = walker.nextNode(); el && n < 6000 && out.length < MAX; el = walker.nextNode()) {
      n++;
      const r = visibleRect(el);
      if (!r || r.width * r.height > vw() * vh() * 0.25) continue;
      if (getComputedStyle(el).cursor !== "pointer") continue;
      const p = el.parentElement;
      if (p && !seen.has(p) && getComputedStyle(p).cursor === "pointer" && visibleRect(p)) continue;
      push(el, r, true);
    }
    return out;
  }

  let timer = null, last = 0;
  function send() {
    timer = null;
    if (document.visibilityState !== "visible") return;
    last = Date.now();
    const body = JSON.stringify({ token: TOKEN, url: location.href, title: document.title,
                                  vw: vw(), vh: vh(), ts: last, elements: collect() });
    try {
      GM.xmlHttpRequest({ method: "POST", url: ENDPOINT, data: body,
                          headers: { "Content-Type": "application/json" }, timeout: 1000 });
    } catch (e) {}
  }
  function schedule(delay = 150) {
    if (timer) return;
    timer = setTimeout(send, Math.max(0, Math.min(delay, last + 1000 - Date.now())));
  }

  ["scroll", "resize", "focus", "click", "keyup", "transitionend"].forEach((ev) =>
    window.addEventListener(ev, () => schedule(), { passive: true, capture: true }));
  document.addEventListener("visibilitychange", () => schedule(0));
  new MutationObserver(() => schedule(250)).observe(document.documentElement,
    { subtree: true, childList: true, attributes: true, attributeFilter: ["class", "style", "hidden", "aria-expanded"] });
  setInterval(() => { if (document.hasFocus()) schedule(0); }, 2000);   // keep fresh while idle
  schedule(0);
})();
"""#
