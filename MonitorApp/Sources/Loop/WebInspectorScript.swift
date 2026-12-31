import Foundation
import WebKit

/// Closed Shadow DOM element inspector, 4-layer frontend context collector,
/// inline micro-annotation overlay, and lightweight console error tap for `WKWebView`.
enum WebInspectorScript {
    static let messageHandlerName = "loopInspector"
    static let contentWorld: WKContentWorld = .page

    static func makeUserScript() -> WKUserScript {
        WKUserScript(
            source: source,
            injectionTime: .atDocumentStart,
            forMainFrameOnly: true,
            in: contentWorld
        )
    }

    static let source: String = #"""
(function () {
  "use strict";

  if (window.__loopWebInspector && window.__loopWebInspector.__installed) {
    return;
  }

  var HOST_TAG = "loop-web-inspector";
  var MAX_HTML_LEN = 360;
  var MAX_TEXT_LEN = 140;
  var STYLE_PROPS = [
    ["display", "display"],
    ["position", "position"],
    ["flexDirection", "flex-direction"],
    ["justifyContent", "justify-content"],
    ["alignItems", "align-items"],
    ["gap", "gap"],
    ["padding", "padding"],
    ["margin", "margin"],
    ["font", "font"],
    ["color", "color"],
    ["backgroundColor", "background-color"],
    ["border", "border"],
    ["borderRadius", "border-radius"],
    ["opacity", "opacity"]
  ];

  var inspectEnabled = false;
  var snapshotActive = false;
  var pins = [];
  var editingPinId = null;

  var host = null;
  var shadow = null;
  var hoverBox = null;
  var hoverLabel = null;
  var pinsLayer = null;
  var editorBar = null;
  var editorChip = null;
  var editorInput = null;
  var editorRemoveBtn = null;

  var pointerX = -1;
  var pointerY = -1;
  var hoverRafId = 0;
  var repositionRafId = 0;
  var resizeObserver = null;

  function postToSwift(payload) {
    try {
      var handler =
        window.webkit &&
        window.webkit.messageHandlers &&
        window.webkit.messageHandlers.loopInspector;
      if (handler && typeof handler.postMessage === "function") {
        handler.postMessage(payload);
      }
    } catch (_) {}
  }

  function generateUUID() {
    if (typeof crypto !== "undefined" && typeof crypto.randomUUID === "function") {
      try {
        return crypto.randomUUID();
      } catch (_) {}
    }
    var bytes = new Uint8Array(16);
    if (typeof crypto !== "undefined" && typeof crypto.getRandomValues === "function") {
      crypto.getRandomValues(bytes);
    } else {
      for (var i = 0; i < 16; i++) {
        bytes[i] = Math.floor(Math.random() * 256);
      }
    }
    bytes[6] = (bytes[6] & 0x0f) | 0x40;
    bytes[8] = (bytes[8] & 0x3f) | 0x80;
    var hex = [];
    for (var j = 0; j < 16; j++) {
      hex.push((bytes[j] + 0x100).toString(16).slice(1));
    }
    return (
      hex[0] + hex[1] + hex[2] + hex[3] + "-" +
      hex[4] + hex[5] + "-" +
      hex[6] + hex[7] + "-" +
      hex[8] + hex[9] + "-" +
      hex[10] + hex[11] + hex[12] + hex[13] + hex[14] + hex[15]
    );
  }

  // MARK: - Console Error Tap

  var consoleWindowStart = 0;
  var consoleWindowCount = 0;
  var isPageUnloading = false;

  function formatConsoleArg(val) {
    if (val === null) return "null";
    if (val === undefined) return "undefined";
    if (typeof val === "string") return val;
    if (val instanceof Error) {
      return val.message ? (val.name ? val.name + ": " + val.message : val.message) : String(val);
    }
    if (typeof val === "object") {
      try {
        return JSON.stringify(val);
      } catch (_) {
        return Object.prototype.toString.call(val);
      }
    }
    return String(val);
  }

  function shortSourceName(raw) {
    if (!raw || typeof raw !== "string") return null;
    var cleaned = raw.trim().replace(/^webpack-internal:\/\/\/(\.\/)?/, "").replace(/^file:\/\/\//, "/");
    var qIdx = cleaned.indexOf("?");
    if (qIdx !== -1) {
      var tailMatch = cleaned.slice(qIdx).match(/:(\d+)(?::(\d+))?$/);
      cleaned = cleaned.slice(0, qIdx) + (tailMatch ? tailMatch[0] : "");
    }
    return cleaned || null;
  }

  function reportConsoleEntry(level, message, source) {
    if (isPageUnloading) return;
    var now = Date.now();
    if (now - consoleWindowStart > 1000) {
      consoleWindowStart = now;
      consoleWindowCount = 0;
    }
    if (consoleWindowCount >= 24) return;
    consoleWindowCount += 1;

    var text = String(message || "").replace(/\s+/g, " ").trim();
    if (!text) return;
    if (text.length > 420) {
      text = text.slice(0, 419) + "…";
    }
    postToSwift({
      type: "consoleError",
      level: level || "error",
      message: text,
      source: shortSourceName(source)
    });
  }

  (function installConsoleTap() {
    window.addEventListener("pagehide", function () {
      isPageUnloading = true;
    });

    window.addEventListener("pageshow", function () {
      isPageUnloading = false;
    });

    try {
      var origError = console.error;
      console.error = function () {
        var parts = [];
        var errSource = null;
        for (var i = 0; i < arguments.length; i++) {
          var arg = arguments[i];
          if (!errSource && arg instanceof Error && arg.stack) {
            var lines = String(arg.stack).split("\n");
            if (lines.length > 1) {
              errSource = lines[1].trim().replace(/^at\s+/, "");
            }
          }
          parts.push(formatConsoleArg(arg));
        }
        reportConsoleEntry("error", parts.join(" "), errSource);
        if (typeof origError === "function") {
          return origError.apply(this, arguments);
        }
      };
    } catch (_) {}

    window.addEventListener(
      "error",
      function (e) {
        if (!e) return;
        var msg = e.message || (e.error && e.error.message) || "";
        if (!msg) return;
        var loc = e.filename
          ? e.filename + (e.lineno ? ":" + e.lineno + (e.colno ? ":" + e.colno : "") : "")
          : null;
        reportConsoleEntry("error", msg, loc);
      },
      true
    );

    window.addEventListener("unhandledrejection", function (e) {
      if (!e) return;
      var reason = e.reason;
      var msg = "Unhandled Rejection: " + formatConsoleArg(reason);
      var src = null;
      if (reason && reason.stack) {
        var lines = String(reason.stack).split("\n");
        if (lines.length > 1) {
          src = lines[1].trim().replace(/^at\s+/, "");
        }
      }
      reportConsoleEntry("unhandledrejection", msg, src);
    });
  })();

  // MARK: - Closed ShadowRoot Overlay

  function ensureOverlay() {
    var root = document.documentElement;
    if (!root) return false;

    if (host && shadow) {
      if (!host.isConnected) {
        root.appendChild(host);
      }
      return true;
    }

    host = document.createElement(HOST_TAG);
    host.setAttribute("data-loop-web-inspector", "1");
    host.style.cssText = [
      "all: initial",
      "position: fixed",
      "inset: 0",
      "top: 0",
      "left: 0",
      "width: 100vw",
      "height: 100vh",
      "pointer-events: none",
      "z-index: 2147483647",
      "margin: 0",
      "padding: 0",
      "border: 0",
      "background: transparent",
      "overflow: visible",
      "display: block"
    ].join(" !important; ") + " !important;";

    shadow = host.attachShadow({ mode: "closed" });

    var style = document.createElement("style");
    style.textContent = [
      ":host { all: initial; }",
      "*, *::before, *::after { box-sizing: border-box; }",
      ".hover-box {",
      "  position: fixed;",
      "  border: 1.5px solid #3B82F6;",
      "  background: rgba(59, 130, 246, 0.08);",
      "  border-radius: 3px;",
      "  pointer-events: none;",
      "  display: none;",
      "}",
      ".hover-label {",
      "  position: fixed;",
      "  background: rgba(15, 16, 19, 0.94);",
      "  color: #F7F8F8;",
      "  border: 1px solid rgba(255, 255, 255, 0.14);",
      "  border-radius: 5px;",
      "  padding: 2px 7px;",
      "  font: 500 11px/16px -apple-system, BlinkMacSystemFont, 'SF Pro Text', sans-serif;",
      "  font-variant-numeric: tabular-nums;",
      "  white-space: nowrap;",
      "  max-width: 360px;",
      "  overflow: hidden;",
      "  text-overflow: ellipsis;",
      "  pointer-events: none;",
      "  box-shadow: 0 4px 12px rgba(0, 0, 0, 0.28);",
      "  display: none;",
      "}",
      ".pins-layer {",
      "  position: fixed;",
      "  inset: 0;",
      "  pointer-events: none;",
      "}",
      ".pin-frame {",
      "  position: fixed;",
      "  border: 1.5px solid #3B82F6;",
      "  background: rgba(59, 130, 246, 0.055);",
      "  border-radius: 3px;",
      "  pointer-events: none;",
      "}",
      ".pin-badge {",
      "  position: fixed;",
      "  min-width: 22px;",
      "  height: 22px;",
      "  padding: 0 5px;",
      "  border-radius: 999px;",
      "  background: #2563EB;",
      "  color: #FFFFFF;",
      "  border: 1.5px solid #FFFFFF;",
      "  box-shadow: 0 2px 8px rgba(0, 0, 0, 0.30);",
      "  font: 600 11px/19px -apple-system, BlinkMacSystemFont, 'SF Pro Text', sans-serif;",
      "  font-variant-numeric: tabular-nums;",
      "  display: inline-flex;",
      "  align-items: center;",
      "  justify-content: center;",
      "  cursor: pointer;",
      "  pointer-events: auto;",
      "  user-select: none;",
      "  transition: transform 90ms ease-out, background-color 90ms ease-out;",
      "}",
      ".pin-badge:hover {",
      "  transform: scale(1.07);",
      "  background: #1D4ED8;",
      "}",
      ".editor-bar {",
      "  position: fixed;",
      "  width: 276px;",
      "  height: 32px;",
      "  padding: 0 5px 0 7px;",
      "  border-radius: 9px;",
      "  background: rgba(18, 19, 22, 0.96);",
      "  -webkit-backdrop-filter: blur(14px);",
      "  backdrop-filter: blur(14px);",
      "  border: 1px solid rgba(255, 255, 255, 0.15);",
      "  box-shadow: 0 10px 28px rgba(0, 0, 0, 0.38);",
      "  display: none;",
      "  align-items: center;",
      "  gap: 6px;",
      "  pointer-events: auto;",
      "}",
      ".editor-chip {",
      "  height: 18px;",
      "  min-width: 20px;",
      "  padding: 0 5px;",
      "  border-radius: 999px;",
      "  background: #2563EB;",
      "  color: #FFFFFF;",
      "  font: 600 10.5px/18px -apple-system, BlinkMacSystemFont, 'SF Pro Text', sans-serif;",
      "  font-variant-numeric: tabular-nums;",
      "  display: inline-flex;",
      "  align-items: center;",
      "  justify-content: center;",
      "  flex-shrink: 0;",
      "  user-select: none;",
      "}",
      ".editor-input {",
      "  flex: 1;",
      "  min-width: 0;",
      "  height: 24px;",
      "  background: transparent;",
      "  border: none;",
      "  outline: none;",
      "  padding: 0;",
      "  margin: 0;",
      "  color: #F7F8F8;",
      "  font: 400 12px/24px -apple-system, BlinkMacSystemFont, 'SF Pro Text', sans-serif;",
      "}",
      ".editor-input::placeholder {",
      "  color: rgba(247, 248, 248, 0.44);",
      "}",
      ".editor-remove {",
      "  width: 20px;",
      "  height: 20px;",
      "  border-radius: 999px;",
      "  border: none;",
      "  background: transparent;",
      "  color: rgba(247, 248, 248, 0.56);",
      "  font: 600 13px/18px -apple-system, BlinkMacSystemFont, sans-serif;",
      "  display: inline-flex;",
      "  align-items: center;",
      "  justify-content: center;",
      "  cursor: pointer;",
      "  flex-shrink: 0;",
      "  padding: 0;",
      "  transition: background-color 80ms ease-out, color 80ms ease-out;",
      "}",
      ".editor-remove:hover {",
      "  background: rgba(255, 255, 255, 0.12);",
      "  color: #F7F8F8;",
      "}"
    ].join("\n");

    hoverBox = document.createElement("div");
    hoverBox.className = "hover-box";

    hoverLabel = document.createElement("div");
    hoverLabel.className = "hover-label";

    pinsLayer = document.createElement("div");
    pinsLayer.className = "pins-layer";

    editorBar = document.createElement("div");
    editorBar.className = "editor-bar";

    editorChip = document.createElement("span");
    editorChip.className = "editor-chip";

    editorInput = document.createElement("input");
    editorInput.type = "text";
    editorInput.className = "editor-input";
    editorInput.placeholder = "输入修改说明，回车确认";
    editorInput.autocomplete = "off";
    editorInput.spellcheck = false;

    editorRemoveBtn = document.createElement("button");
    editorRemoveBtn.type = "button";
    editorRemoveBtn.className = "editor-remove";
    editorRemoveBtn.title = "移除标点";
    editorRemoveBtn.setAttribute("aria-label", "移除标点");
    editorRemoveBtn.textContent = "×";

    editorBar.appendChild(editorChip);
    editorBar.appendChild(editorInput);
    editorBar.appendChild(editorRemoveBtn);

    shadow.appendChild(style);
    shadow.appendChild(hoverBox);
    shadow.appendChild(hoverLabel);
    shadow.appendChild(pinsLayer);
    shadow.appendChild(editorBar);

    bindEditorEvents();
    root.appendChild(host);

    if (typeof ResizeObserver !== "undefined" && !resizeObserver) {
      resizeObserver = new ResizeObserver(function () {
        scheduleReposition();
      });
      try {
        resizeObserver.observe(root);
      } catch (_) {}
    }

    return true;
  }

  function bindEditorEvents() {
    editorBar.addEventListener("pointerdown", function (e) {
      e.stopPropagation();
    });
    editorBar.addEventListener("mousedown", function (e) {
      e.stopPropagation();
    });
    editorBar.addEventListener("click", function (e) {
      e.stopPropagation();
    });

    editorInput.addEventListener("keydown", function (e) {
      e.stopPropagation();
      if (e.isComposing || e.keyCode === 229) {
        return;
      }
      if (e.key === "Enter") {
        e.preventDefault();
        confirmEditingPin();
      } else if (e.key === "Escape") {
        e.preventDefault();
        cancelEditingPin();
      }
    });

    editorInput.addEventListener("keyup", function (e) {
      e.stopPropagation();
    });
    editorInput.addEventListener("keypress", function (e) {
      e.stopPropagation();
    });

    editorRemoveBtn.addEventListener("click", function (e) {
      e.preventDefault();
      e.stopPropagation();
      if (!editingPinId) return;
      var targetId = editingPinId;
      closeEditor();
      removePinById(targetId, true);
    });
  }

  // MARK: - 4-Layer Context Collector

  function cssEscapeIdent(value) {
    if (window.CSS && typeof window.CSS.escape === "function") {
      return window.CSS.escape(value);
    }
    return String(value).replace(/([^a-zA-Z0-9_-])/g, "\\$1");
  }

  function isUniqueSelector(sel) {
    if (!sel) return false;
    try {
      return document.querySelectorAll(sel).length === 1;
    } catch (_) {
      return false;
    }
  }

  function extractCleanClasses(el) {
    if (!el || !el.classList) return [];
    var out = [];
    for (var i = 0; i < el.classList.length; i++) {
      var cls = el.classList[i];
      if (cls && cls.length <= 48) {
        out.push(cls);
      }
    }
    return out;
  }

  function semanticClassesForSelector(el) {
    var list = extractCleanClasses(el);
    var filtered = [];
    for (var i = 0; i < list.length; i++) {
      var cls = list[i];
      // Prefer clean semantic identifiers without Tailwind arbitrary value brackets/colons
      if (/^[a-zA-Z_-][a-zA-Z0-9_-]{0,36}$/.test(cls)) {
        filtered.push(cls);
        if (filtered.length >= 2) break;
      }
    }
    return filtered;
  }

  function buildUniqueSelector(el) {
    if (!el || el.nodeType !== 1) return "body";
    var tag = el.tagName.toLowerCase();
    if (tag === "html" || tag === "body") return tag;

    if (el.id) {
      var idSel = "#" + cssEscapeIdent(el.id);
      if (isUniqueSelector(idSel)) return idSel;
    }

    var testAttrs = ["data-testid", "data-test-id", "data-qa", "data-cy"];
    for (var t = 0; t < testAttrs.length; t++) {
      var val = el.getAttribute(testAttrs[t]);
      if (val) {
        var attrSel = tag + "[" + testAttrs[t] + '="' + val.replace(/\\/g, "\\\\").replace(/"/g, '\\"') + '"]';
        if (isUniqueSelector(attrSel)) return attrSel;
      }
    }

    var ownClasses = semanticClassesForSelector(el);
    if (ownClasses.length > 0) {
      var clsSel = tag + "." + ownClasses.map(cssEscapeIdent).join(".");
      if (isUniqueSelector(clsSel)) return clsSel;
    }

    var segments = [];
    var cur = el;
    var depth = 0;

    while (cur && cur.nodeType === 1 && cur !== document.documentElement && depth < 8) {
      var curTag = cur.tagName.toLowerCase();
      if (cur.id) {
        var ancId = "#" + cssEscapeIdent(cur.id);
        var candidateWithId = [ancId].concat(segments).join(" > ");
        if (isUniqueSelector(candidateWithId)) {
          return candidateWithId;
        }
      }

      var curTestId = cur.getAttribute("data-testid") || cur.getAttribute("data-test-id");
      if (curTestId) {
        var attrKey = cur.hasAttribute("data-testid") ? "data-testid" : "data-test-id";
        var ancTest = curTag + "[" + attrKey + '="' + curTestId.replace(/\\/g, "\\\\").replace(/"/g, '\\"') + '"]';
        var candidateWithTest = [ancTest].concat(segments).join(" > ");
        if (isUniqueSelector(candidateWithTest)) {
          return candidateWithTest;
        }
      }

      var seg = curTag;
      var sem = semanticClassesForSelector(cur);
      if (sem.length > 0) {
        seg += "." + sem.map(cssEscapeIdent).join(".");
      }

      var parent = cur.parentElement;
      if (parent) {
        var sameTagSiblings = 0;
        var nthOfType = 0;
        var children = parent.children;
        for (var i = 0; i < children.length; i++) {
          var sib = children[i];
          if (sib === host) continue;
          if (sib.tagName === cur.tagName) {
            sameTagSiblings += 1;
            if (sib === cur) {
              nthOfType = sameTagSiblings;
            }
          }
        }
        if (sameTagSiblings > 1 && nthOfType > 0) {
          seg += ":nth-of-type(" + nthOfType + ")";
        }
      }

      segments.unshift(seg);
      var partial = segments.join(" > ");
      if (isUniqueSelector(partial)) {
        return partial;
      }

      cur = parent;
      depth += 1;
    }

    var joined = segments.join(" > ");
    if (isUniqueSelector(joined)) {
      return joined;
    }

    // Guaranteed unique fallback via strict :nth-child chain
    var strictParts = [];
    var node = el;
    while (node && node.nodeType === 1 && node !== document.documentElement) {
      var p = node.parentElement;
      if (!p) break;
      var idx = 0;
      var pos = 1;
      for (var k = 0; k < p.children.length; k++) {
        idx += 1;
        if (p.children[k] === node) {
          pos = idx;
          break;
        }
      }
      strictParts.unshift(node.tagName.toLowerCase() + ":nth-child(" + pos + ")");
      var strictCandidate = strictParts.join(" > ");
      if (isUniqueSelector(strictCandidate)) {
        return strictCandidate;
      }
      node = p;
    }
    return strictParts.join(" > ") || tag;
  }

  function formatSourceFileAndLine(file, line, col) {
    if (!file || typeof file !== "string") return null;
    var clean = shortSourceName(file);
    if (!clean) return null;
    if (typeof line === "number" || (typeof line === "string" && /^\d+$/.test(line))) {
      clean += ":" + line;
      if (typeof col === "number" || (typeof col === "string" && /^\d+$/.test(col))) {
        clean += ":" + col;
      }
    }
    return clean;
  }

  function basenameSourceLabel(sourceLoc) {
    if (!sourceLoc) return null;
    var parts = sourceLoc.split("/");
    return parts[parts.length - 1] || sourceLoc;
  }

  function extractFrameworkSourceFromNode(node) {
    if (!node || node.nodeType !== 1) return null;

    // 1. Explicit DOM source attributes (Vite inspector, Vue inspector, data-source)
    var vueInsp = node.getAttribute("data-v-inspector");
    if (vueInsp) return shortSourceName(vueInsp);

    var explicitSource =
      node.getAttribute("data-source") ||
      node.getAttribute("data-source-loc") ||
      node.getAttribute("data-inspector-source");
    if (explicitSource) return shortSourceName(explicitSource);

    var inspFile = node.getAttribute("data-inspector-file") || node.getAttribute("data-sentry-source-file");
    var inspLine = node.getAttribute("data-inspector-line");
    var inspCol = node.getAttribute("data-inspector-column");
    if (inspFile) {
      return formatSourceFileAndLine(inspFile, inspLine, inspCol);
    }
    if (inspLine) {
      var compName = node.getAttribute("data-sentry-component") || node.tagName.toLowerCase();
      return compName + ":" + inspLine;
    }

    // 2. React Fiber (_debugSource & _debugOwner chain)
    try {
      var keys = Object.keys(node);
      for (var i = 0; i < keys.length; i++) {
        var k = keys[i];
        if (k.indexOf("__reactFiber$") === 0 || k.indexOf("__reactInternalInstance$") === 0) {
          var fiber = node[k];
          var hops = 0;
          var curFiber = fiber;
          while (curFiber && hops < 10) {
            var dbg = curFiber._debugSource;
            if (dbg && dbg.fileName) {
              return formatSourceFileAndLine(dbg.fileName, dbg.lineNumber, dbg.columnNumber);
            }
            curFiber = curFiber._debugOwner || curFiber.return;
            hops += 1;
          }
          break;
        }
      }
    } catch (_) {}

    // 3. Vue 3 / Vue 2 instance metadata
    try {
      var vueComp = node.__vueParentComponent;
      var vHops = 0;
      while (vueComp && vHops < 6) {
        if (vueComp.vnode && vueComp.vnode.props && vueComp.vnode.props["data-v-inspector"]) {
          return shortSourceName(vueComp.vnode.props["data-v-inspector"]);
        }
        if (vueComp.type && vueComp.type.__file) {
          return shortSourceName(vueComp.type.__file);
        }
        vueComp = vueComp.parent;
        vHops += 1;
      }
      if (node.__vue__ && node.__vue__.$options && node.__vue__.$options.__file) {
        return shortSourceName(node.__vue__.$options.__file);
      }
    } catch (_) {}

    // 4. Svelte dev metadata
    try {
      var svelteMeta = node.__svelte_meta;
      if (svelteMeta && svelteMeta.loc && svelteMeta.loc.file) {
        return formatSourceFileAndLine(svelteMeta.loc.file, svelteMeta.loc.line, svelteMeta.loc.column);
      }
    } catch (_) {}

    return null;
  }

  function resolveSourceLocation(el) {
    var cur = el;
    var hops = 0;
    while (cur && cur.nodeType === 1 && cur !== document.documentElement && hops < 6) {
      var found = extractFrameworkSourceFromNode(cur);
      if (found) return found;
      cur = cur.parentElement;
      hops += 1;
    }
    return null;
  }

  function buildTextSnippet(el) {
    if (!el) return "";
    var raw = "";
    if (el.tagName === "INPUT" || el.tagName === "TEXTAREA") {
      raw = el.value || el.getAttribute("placeholder") || el.getAttribute("aria-label") || "";
    } else {
      raw =
        el.innerText ||
        el.textContent ||
        el.getAttribute("aria-label") ||
        el.getAttribute("title") ||
        el.getAttribute("alt") ||
        "";
    }
    var clean = String(raw).replace(/\s+/g, " ").trim();
    if (clean.length > MAX_TEXT_LEN) {
      clean = clean.slice(0, MAX_TEXT_LEN - 1) + "…";
    }
    return clean;
  }

  function buildTrimmedHTML(el) {
    if (!el || el.nodeType !== 1) return "";
    var tag = el.tagName.toLowerCase();
    var allowedAttrs = [
      "id",
      "class",
      "role",
      "type",
      "name",
      "href",
      "src",
      "aria-label",
      "placeholder",
      "data-testid",
      "data-test-id",
      "disabled",
      "value"
    ];
    var attrParts = [];
    for (var i = 0; i < allowedAttrs.length; i++) {
      var name = allowedAttrs[i];
      if (!el.hasAttribute(name)) continue;
      if (name === "type" && tag === "input" && (el.getAttribute("type") || "").toLowerCase() === "password") {
        attrParts.push('type="password"');
        continue;
      }
      if (name === "value" && tag === "input" && (el.getAttribute("type") || "").toLowerCase() === "password") {
        continue;
      }
      var val = String(el.getAttribute(name) || "").replace(/\s+/g, " ").trim();
      if (val.length > 64) {
        val = val.slice(0, 61) + "…";
      }
      attrParts.push(name + '="' + val.replace(/"/g, "&quot;") + '"');
    }

    var openTag = "<" + tag + (attrParts.length ? " " + attrParts.join(" ") : "") + ">";
    var voidTags = {
      area: 1, base: 1, br: 1, col: 1, embed: 1, hr: 1,
      img: 1, input: 1, link: 1, meta: 1, param: 1, source: 1, track: 1, wbr: 1
    };
    if (voidTags[tag]) {
      return openTag.length <= MAX_HTML_LEN ? openTag : openTag.slice(0, MAX_HTML_LEN - 1) + "…";
    }

    var closeTag = "</" + tag + ">";
    var budget = MAX_HTML_LEN - openTag.length - closeTag.length;
    if (budget <= 4) {
      var raw = openTag + closeTag;
      return raw.length <= MAX_HTML_LEN ? raw : raw.slice(0, MAX_HTML_LEN - 1) + "…";
    }

    var childCount = el.children ? el.children.length : 0;
    var innerSummary = "";
    if (childCount === 0) {
      innerSummary = String(el.textContent || "").replace(/\s+/g, " ").trim();
    } else {
      var childTags = [];
      for (var c = 0; c < Math.min(childCount, 3); c++) {
        var ch = el.children[c];
        if (ch === host) continue;
        var ct = ch.tagName.toLowerCase();
        var cid = ch.id ? "#" + ch.id : "";
        var ccls = ch.classList && ch.classList.length ? "." + ch.classList[0] : "";
        childTags.push("<" + ct + cid + ccls + ">…</" + ct + ">");
      }
      if (childCount > 3) {
        childTags.push("<!-- +" + (childCount - 3) + " more -->");
      }
      innerSummary = childTags.join(" ");
    }

    if (innerSummary.length > budget) {
      innerSummary = innerSummary.slice(0, Math.max(0, budget - 1)) + "…";
    }
    return openTag + innerSummary + closeTag;
  }

  function collectComputedStyles(el) {
    var result = {};
    if (!el || typeof window.getComputedStyle !== "function") return result;
    var cs = window.getComputedStyle(el);
    if (!cs) return result;

    for (var i = 0; i < STYLE_PROPS.length; i++) {
      var camel = STYLE_PROPS[i][0];
      var kebab = STYLE_PROPS[i][1];
      var val = cs.getPropertyValue(kebab) || cs[camel] || "";

      if (!val && camel === "padding") {
        val = [cs.paddingTop, cs.paddingRight, cs.paddingBottom, cs.paddingLeft].join(" ");
      } else if (!val && camel === "margin") {
        val = [cs.marginTop, cs.marginRight, cs.marginBottom, cs.marginLeft].join(" ");
      } else if (!val && camel === "borderRadius") {
        val = cs.borderTopLeftRadius || "";
      } else if (!val && camel === "border") {
        if (cs.borderTopStyle && cs.borderTopStyle !== "none") {
          val = [cs.borderTopWidth, cs.borderTopStyle, cs.borderTopColor].join(" ");
        }
      } else if (!val && camel === "font") {
        val = [cs.fontWeight, cs.fontSize + "/" + cs.lineHeight, cs.fontFamily].join(" ");
      } else if (!val && camel === "gap") {
        val = cs.rowGap && cs.rowGap !== "normal" ? cs.rowGap + " " + (cs.columnGap || "") : "";
      }

      val = String(val || "").replace(/\s+/g, " ").trim();
      if (val) {
        result[camel] = val;
      }
    }
    return result;
  }

  function collectElementMetadata(el) {
    var rect = el.getBoundingClientRect();
    var tag = el.tagName.toLowerCase();
    var classes = extractCleanClasses(el).slice(0, 6);
    var role = el.getAttribute("role") || null;
    return {
      selector: buildUniqueSelector(el),
      tagName: tag,
      elementID: el.id ? String(el.id) : null,
      classList: classes,
      role: role,
      textSnippet: buildTextSnippet(el),
      htmlSnippet: buildTrimmedHTML(el),
      sourceLocation: resolveSourceLocation(el),
      boundingRect: {
        x: Math.round(rect.left * 10) / 10,
        y: Math.round(rect.top * 10) / 10,
        width: Math.round(rect.width * 10) / 10,
        height: Math.round(rect.height * 10) / 10
      },
      computedStyles: collectComputedStyles(el)
    };
  }

  // MARK: - Hover Aiming & Pin Overlay Rendering

  function isEventInsideInspector(e) {
    if (!host || !e) return false;
    if (e.target === host) return true;
    if (typeof e.composedPath === "function") {
      var path = e.composedPath();
      for (var i = 0; i < path.length; i++) {
        if (path[i] === host) return true;
      }
    }
    return false;
  }

  function pickBusinessElementAt(x, y, fallbackTarget) {
    var el = null;
    if (typeof x === "number" && typeof y === "number" && x >= 0 && y >= 0) {
      el = document.elementFromPoint(x, y);
    }
    if (!el && fallbackTarget && fallbackTarget.nodeType === 1) {
      el = fallbackTarget;
    }
    if (!el || el === host || el === document.documentElement) {
      return null;
    }
    if (host && host.contains(el)) {
      return null;
    }
    return el;
  }

  function formatHoverLabelText(el, rect) {
    var tag = el.tagName.toLowerCase();
    var suffix = "";
    if (el.id && el.id.length <= 24) {
      suffix = "#" + el.id;
    } else {
      var sem = semanticClassesForSelector(el);
      if (sem.length > 0) {
        suffix = "." + sem[0];
      }
    }
    var dims = Math.round(rect.width) + "×" + Math.round(rect.height);
    var label = tag + suffix + " · " + dims;
    var src = resolveSourceLocation(el);
    var shortSrc = basenameSourceLabel(src);
    if (shortSrc) {
      label += " · " + shortSrc;
    }
    return label;
  }

  function hideHover() {
    if (hoverBox) hoverBox.style.display = "none";
    if (hoverLabel) hoverLabel.style.display = "none";
  }

  function updateHoverAtPointer() {
    hoverRafId = 0;
    if (!inspectEnabled || snapshotActive || editingPinId !== null) {
      hideHover();
      return;
    }
    if (!ensureOverlay()) return;

    var el = pickBusinessElementAt(pointerX, pointerY, null);
    if (!el) {
      hideHover();
      return;
    }
    var rect = el.getBoundingClientRect();
    if (rect.width < 1 && rect.height < 1) {
      hideHover();
      return;
    }

    hoverBox.style.display = "block";
    hoverBox.style.left = Math.round(rect.left) + "px";
    hoverBox.style.top = Math.round(rect.top) + "px";
    hoverBox.style.width = Math.max(2, Math.round(rect.width)) + "px";
    hoverBox.style.height = Math.max(2, Math.round(rect.height)) + "px";

    hoverLabel.textContent = formatHoverLabelText(el, rect);
    hoverLabel.style.display = "block";

    var vw = window.innerWidth || document.documentElement.clientWidth || 800;
    var vh = window.innerHeight || document.documentElement.clientHeight || 600;
    var lw = hoverLabel.offsetWidth || 160;
    var lh = hoverLabel.offsetHeight || 22;

    var labelTop = rect.top - lh - 5;
    if (labelTop < 4) {
      labelTop = rect.bottom + 5;
      if (labelTop + lh > vh - 4) {
        labelTop = Math.max(4, Math.min(vh - lh - 4, rect.top + 4));
      }
    }
    var labelLeft = Math.max(4, Math.min(vw - lw - 4, rect.left));

    hoverLabel.style.left = Math.round(labelLeft) + "px";
    hoverLabel.style.top = Math.round(labelTop) + "px";
  }

  function resolvePinElement(pin) {
    if (pin._el && pin._el.isConnected) {
      return pin._el;
    }
    if (pin.selector) {
      try {
        var found = document.querySelector(pin.selector);
        if (found && found !== host) {
          pin._el = found;
          return found;
        }
      } catch (_) {}
    }
    return null;
  }

  function reindexPins() {
    var counter = 0;
    for (var i = 0; i < pins.length; i++) {
      counter += 1;
      pins[i].index = counter;
    }
  }

  function findPinById(id) {
    for (var i = 0; i < pins.length; i++) {
      if (pins[i].id === id) return pins[i];
    }
    return null;
  }

  function positionEditorNearBadge(badgeLeft, badgeTop, elemRect) {
    if (!editorBar || editorBar.style.display === "none") return;
    var vw = window.innerWidth || document.documentElement.clientWidth || 800;
    var vh = window.innerHeight || document.documentElement.clientHeight || 600;
    var ew = 276;
    var eh = 32;

    // Prefer opening right below or beside the top-right #N badge without covering it
    var left = badgeLeft - ew + 22;
    if (badgeLeft + 28 + ew <= vw - 8) {
      left = badgeLeft + 26;
    }
    left = Math.max(8, Math.min(vw - ew - 8, left));

    var top = badgeTop - 4;
    if (top < 8 || (left <= badgeLeft + 24 && left + ew >= badgeLeft)) {
      top = badgeTop + 26;
    }
    if (top + eh > vh - 8) {
      top = Math.max(8, (elemRect ? elemRect.top : badgeTop) - eh - 8);
    }
    top = Math.max(8, Math.min(vh - eh - 8, top));

    editorBar.style.left = Math.round(left) + "px";
    editorBar.style.top = Math.round(top) + "px";
  }

  function computePinRect(pin) {
    var el = resolvePinElement(pin);
    if (el) {
      var r = el.getBoundingClientRect();
      if (r.width > 0 || r.height > 0) {
        pin.boundingRect = {
          x: Math.round(r.left * 10) / 10,
          y: Math.round(r.top * 10) / 10,
          width: Math.round(r.width * 10) / 10,
          height: Math.round(r.height * 10) / 10
        };
        return {
          left: r.left,
          top: r.top,
          right: r.right,
          bottom: r.bottom,
          width: r.width,
          height: r.height
        };
      }
    }
    if (pin.boundingRect && (pin.boundingRect.width > 0 || pin.boundingRect.height > 0)) {
      return {
        left: pin.boundingRect.x,
        top: pin.boundingRect.y,
        right: pin.boundingRect.x + pin.boundingRect.width,
        bottom: pin.boundingRect.y + pin.boundingRect.height,
        width: pin.boundingRect.width,
        height: pin.boundingRect.height
      };
    }
    return null;
  }

  function renderPins() {
    if (!ensureOverlay() || !pinsLayer) return;

    while (pinsLayer.firstChild) {
      pinsLayer.removeChild(pinsLayer.firstChild);
    }

    var vw = window.innerWidth || document.documentElement.clientWidth || 800;
    var vh = window.innerHeight || document.documentElement.clientHeight || 600;
    var editingBadgeCoords = null;

    for (var i = 0; i < pins.length; i++) {
      var pin = pins[i];
      if (snapshotActive && !pin.confirmed) {
        continue;
      }

      var rect = computePinRect(pin);
      if (!rect) continue;

      var badgeLeft = Math.max(2, Math.min(vw - 26, Math.round(rect.right - 11)));
      var badgeTop = Math.max(2, Math.min(vh - 24, Math.round(rect.top - 11)));
      if (editingPinId === pin.id) {
        editingBadgeCoords = { left: badgeLeft, top: badgeTop, rect: rect, index: pin.index };
      }

      if (rect.bottom < -40 || rect.top > vh + 40 || rect.right < -40 || rect.left > vw + 40) {
        continue;
      }

      var frame = document.createElement("div");
      frame.className = "pin-frame";
      frame.style.left = Math.round(rect.left) + "px";
      frame.style.top = Math.round(rect.top) + "px";
      frame.style.width = Math.max(2, Math.round(rect.width)) + "px";
      frame.style.height = Math.max(2, Math.round(rect.height)) + "px";
      pinsLayer.appendChild(frame);

      var badge = document.createElement("button");
      badge.type = "button";
      badge.className = "pin-badge";
      badge.textContent = "#" + pin.index;
      if (pin.comment) {
        badge.title = "#" + pin.index + ": " + pin.comment;
      } else {
        badge.title = "点击编辑 #" + pin.index + " 修改说明";
      }

      badge.style.left = badgeLeft + "px";
      badge.style.top = badgeTop + "px";

      (function (boundPinId) {
        badge.addEventListener("pointerdown", function (e) {
          e.stopPropagation();
        });
        badge.addEventListener("mousedown", function (e) {
          e.stopPropagation();
        });
        badge.addEventListener("click", function (e) {
          e.preventDefault();
          e.stopPropagation();
          openEditorForPin(boundPinId);
        });
      })(pin.id);

      pinsLayer.appendChild(badge);
    }

    if (editingPinId && !snapshotActive && editingBadgeCoords) {
      editorChip.textContent = "#" + editingBadgeCoords.index;
      editorBar.style.display = "flex";
      positionEditorNearBadge(editingBadgeCoords.left, editingBadgeCoords.top, editingBadgeCoords.rect);
    } else if (editorBar) {
      editorBar.style.display = "none";
    }
  }

  function scheduleReposition() {
    if (repositionRafId) return;
    repositionRafId = requestAnimationFrame(function () {
      repositionRafId = 0;
      if (pins.length > 0 || editingPinId !== null) {
        renderPins();
      }
      if (inspectEnabled && !snapshotActive && editingPinId === null && pointerX >= 0) {
        updateHoverAtPointer();
      }
    });
  }

  // MARK: - Pin Lifecycle & Swift Sync

  function serializeConfirmedPins() {
    var out = [];
    var idx = 0;
    for (var i = 0; i < pins.length; i++) {
      var p = pins[i];
      if (!p.confirmed) continue;
      idx += 1;
      out.push({
        id: p.id,
        index: idx,
        pageURL: p.pageURL || window.location.href,
        selector: p.selector,
        tagName: p.tagName,
        elementID: p.elementID,
        classList: p.classList || [],
        role: p.role,
        textSnippet: p.textSnippet || "",
        htmlSnippet: p.htmlSnippet || "",
        sourceLocation: p.sourceLocation,
        boundingRect: p.boundingRect || { x: 0, y: 0, width: 0, height: 0 },
        computedStyles: p.computedStyles || {},
        comment: p.comment || ""
      });
    }
    return out;
  }

  function syncPinsToSwift() {
    postToSwift({
      type: "pinsUpdated",
      pageURL: window.location.href,
      pins: serializeConfirmedPins()
    });
  }

  function openEditorForPin(pinId) {
    var pin = findPinById(pinId);
    if (!pin || !ensureOverlay()) return;

    if (editingPinId && editingPinId !== pinId) {
      settleActiveDraftBeforeSwitch();
    }

    editingPinId = pinId;
    hideHover();
    editorInput.value = pin.comment || "";
    renderPins();

    requestAnimationFrame(function () {
      if (editingPinId === pinId && editorInput) {
        try {
          editorInput.focus({ preventScroll: true });
          editorInput.select();
        } catch (_) {
          editorInput.focus();
        }
      }
    });
  }

  function closeEditor() {
    editingPinId = null;
    if (editorBar) {
      editorBar.style.display = "none";
    }
    if (editorInput) {
      try {
        editorInput.blur();
      } catch (_) {}
    }
  }

  function confirmEditingPin() {
    if (!editingPinId) return;
    var pin = findPinById(editingPinId);
    if (!pin) {
      closeEditor();
      return;
    }
    pin.comment = String(editorInput.value || "").trim();
    pin.confirmed = true;
    reindexPins();
    closeEditor();
    renderPins();
    syncPinsToSwift();
  }

  function cancelEditingPin() {
    if (!editingPinId) return;
    var pin = findPinById(editingPinId);
    closeEditor();
    if (pin && !pin.confirmed) {
      removePinById(pin.id, true);
      return;
    }
    renderPins();
  }

  function settleActiveDraftBeforeSwitch() {
    if (!editingPinId) return;
    var active = findPinById(editingPinId);
    if (!active) {
      editingPinId = null;
      return;
    }
    var typed = editorInput ? String(editorInput.value || "").trim() : "";
    if (!active.confirmed) {
      if (typed.length > 0) {
        active.comment = typed;
        active.confirmed = true;
        reindexPins();
        syncPinsToSwift();
      } else {
        pins = pins.filter(function (item) {
          return item.id !== active.id;
        });
        reindexPins();
      }
    }
    editingPinId = null;
  }

  function removePinById(pinId, shouldSync) {
    removePinsByIds([pinId], shouldSync);
  }

  function removePinsByIds(pinIds, shouldSync) {
    if (!Array.isArray(pinIds) || pinIds.length === 0) return pins.length;
    var idSet = {};
    for (var i = 0; i < pinIds.length; i++) {
      if (pinIds[i]) {
        idSet[String(pinIds[i]).toLowerCase()] = true;
      }
    }
    var before = pins.length;
    pins = pins.filter(function (item) {
      return !idSet[String(item.id || "").toLowerCase()];
    });
    if (editingPinId !== null && idSet[String(editingPinId).toLowerCase()]) {
      closeEditor();
    }
    if (pins.length !== before) {
      reindexPins();
      renderPins();
      if (shouldSync) {
        syncPinsToSwift();
      }
    } else {
      renderPins();
    }
    return pins.length;
  }

  // MARK: - Document Capture Listeners

  window.addEventListener(
    "mousemove",
    function (e) {
      if (!inspectEnabled || snapshotActive) return;
      if (isEventInsideInspector(e)) {
        hideHover();
        return;
      }
      pointerX = e.clientX;
      pointerY = e.clientY;
      if (!hoverRafId) {
        hoverRafId = requestAnimationFrame(updateHoverAtPointer);
      }
    },
    true
  );

  function blockPointerIfInspecting(e) {
    if (!inspectEnabled) {
      if (
        editingPinId !== null &&
        !isEventInsideInspector(e) &&
        (e.type === "pointerdown" || e.type === "mousedown" || e.type === "touchstart")
      ) {
        closeEditor();
      }
      return;
    }
    if (isEventInsideInspector(e)) return;
    e.preventDefault();
    e.stopPropagation();
    e.stopImmediatePropagation();
  }

  // Register pin-placement click handler first so `click` during active inspection places a pin
  // (unless `snapshotActive` is true, in which case `blockPointerIfInspecting` below still swallows
  // the page click without dropping a new pin into the in-flight PNG).
  window.addEventListener(
    "click",
    function (e) {
      if (snapshotActive) return;
      if (!inspectEnabled) return;
      if (isEventInsideInspector(e)) return;

      e.preventDefault();
      e.stopPropagation();
      e.stopImmediatePropagation();

      if (editingPinId !== null) {
        settleActiveDraftBeforeSwitch();
      }

      var target = pickBusinessElementAt(e.clientX, e.clientY, e.target);
      if (!target) return;

      var meta = collectElementMetadata(target);
      var pin = {
        id: generateUUID(),
        index: pins.length + 1,
        confirmed: false,
        _el: target,
        pageURL: window.location.href,
        selector: meta.selector,
        tagName: meta.tagName,
        elementID: meta.elementID,
        classList: meta.classList,
        role: meta.role,
        textSnippet: meta.textSnippet,
        htmlSnippet: meta.htmlSnippet,
        sourceLocation: meta.sourceLocation,
        boundingRect: meta.boundingRect,
        computedStyles: meta.computedStyles,
        comment: ""
      };

      pins.push(pin);
      reindexPins();
      if (resizeObserver) {
        try {
          resizeObserver.observe(target);
        } catch (_) {}
      }
      openEditorForPin(pin.id);
    },
    { capture: true, passive: false }
  );

  var BLOCKED_CAPTURE_EVENTS = [
    "pointerdown",
    "pointerup",
    "mousedown",
    "mouseup",
    "click",
    "dblclick",
    "contextmenu",
    "auxclick",
    "touchstart",
    "touchend"
  ];
  for (var b = 0; b < BLOCKED_CAPTURE_EVENTS.length; b++) {
    window.addEventListener(BLOCKED_CAPTURE_EVENTS[b], blockPointerIfInspecting, {
      capture: true,
      passive: false
    });
  }

  window.addEventListener(
    "keydown",
    function (e) {
      if (e.isComposing || e.keyCode === 229) return;
      if (isEventInsideInspector(e)) return;
      if (e.key === "Escape") {
        if (editingPinId !== null) {
          e.preventDefault();
          e.stopPropagation();
          cancelEditingPin();
          return;
        }
        if (inspectEnabled) {
          e.preventDefault();
          e.stopPropagation();
          setInspectEnabled(false);
          postToSwift({ type: "inspectExited" });
        }
      }
    },
    true
  );

  window.addEventListener("scroll", scheduleReposition, true);
  window.addEventListener("resize", scheduleReposition, { passive: true });
  document.addEventListener("DOMContentLoaded", function () {
    ensureOverlay();
    renderPins();
  });

  // MARK: - Public Bridge API

  function setInspectEnabled(enabled) {
    var next = Boolean(enabled);
    if (!next && editingPinId !== null) {
      var active = findPinById(editingPinId);
      if (active && !active.confirmed) {
        settleActiveDraftBeforeSwitch();
      } else {
        closeEditor();
      }
    }
    inspectEnabled = next;
    ensureOverlay();
    if (!inspectEnabled) {
      hideHover();
    } else if (pointerX >= 0 && pointerY >= 0) {
      updateHoverAtPointer();
    }
    renderPins();
    return inspectEnabled;
  }

  function prepareForSnapshot(active) {
    snapshotActive = Boolean(active);
    ensureOverlay();
    if (snapshotActive) {
      hideHover();
      if (editorBar) {
        editorBar.style.display = "none";
      }
      renderPins();
      return true;
    }

    renderPins();
    if (editingPinId !== null && editorBar) {
      var activePin = findPinById(editingPinId);
      if (activePin) {
        var vw = window.innerWidth || document.documentElement.clientWidth || 800;
        var vh = window.innerHeight || document.documentElement.clientHeight || 600;
        var rect = computePinRect(activePin);
        var badgeLeft = rect
          ? Math.max(2, Math.min(vw - 26, Math.round(rect.right - 11)))
          : Math.round(vw * 0.5 - 12);
        var badgeTop = rect
          ? Math.max(2, Math.min(vh - 24, Math.round(rect.top - 11)))
          : 16;
        if (editorChip) {
          editorChip.textContent = "#" + activePin.index;
        }
        editorBar.style.display = "flex";
        positionEditorNearBadge(badgeLeft, badgeTop, rect);
      } else {
        closeEditor();
      }
    } else if (inspectEnabled && pointerX >= 0 && pointerY >= 0) {
      updateHoverAtPointer();
    }
    return true;
  }

  function clearPins() {
    closeEditor();
    pins = [];
    if (pinsLayer) {
      while (pinsLayer.firstChild) {
        pinsLayer.removeChild(pinsLayer.firstChild);
      }
    }
    syncPinsToSwift();
    return true;
  }

  function restorePins(serialized) {
    closeEditor();
    pins = [];
    if (Array.isArray(serialized)) {
      for (var i = 0; i < serialized.length; i++) {
        var item = serialized[i];
        if (!item || !item.id) continue;
        var p = {
          id: String(item.id),
          index: i + 1,
          confirmed: true,
          _el: null,
          pageURL: item.pageURL || window.location.href,
          selector: item.selector || "",
          tagName: item.tagName || "div",
          elementID: item.elementID || null,
          classList: Array.isArray(item.classList) ? item.classList : [],
          role: item.role || null,
          textSnippet: item.textSnippet || "",
          htmlSnippet: item.htmlSnippet || "",
          sourceLocation: item.sourceLocation || null,
          boundingRect: item.boundingRect || { x: 0, y: 0, width: 0, height: 0 },
          computedStyles: item.computedStyles || {},
          comment: item.comment || ""
        };
        var resolved = resolvePinElement(p);
        if (resolved && resizeObserver) {
          try {
            resizeObserver.observe(resolved);
          } catch (_) {}
        }
        pins.push(p);
      }
    }
    reindexPins();
    renderPins();
    syncPinsToSwift();
    return pins.length;
  }

  window.__loopWebInspector = {
    __installed: true,
    setInspectEnabled: setInspectEnabled,
    prepareForSnapshot: prepareForSnapshot,
    removePin: function (pinId) {
      removePinById(String(pinId || ""), true);
      return true;
    },
    removePins: function (pinIds) {
      return removePinsByIds(pinIds, true);
    },
    clearPins: clearPins,
    restorePins: restorePins,
    getState: function () {
      return {
        inspectEnabled: inspectEnabled,
        snapshotActive: snapshotActive,
        pins: serializeConfirmedPins()
      };
    }
  };
})();
"""#
}
