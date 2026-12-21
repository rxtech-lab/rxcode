import AppKit
import RxCodeCore
import WebKit

extension WorkspaceBrowserTab {
    /// This isolated content world only accepts data arguments. Page code has no native message handler.
    func inspectPage(_ operation: String, selector: String = "", text: String = "", point: CGPoint = .zero,
                     access: AgentBrowserSession? = nil) async throws -> JSONValue {
        try access?.validate()
        let json: String
        if let chromeController {
            json = try await chromeController.evaluateIsolatedScript(
                body: Self.inspectionScript,
                arguments: [
                    "operation": .string(operation),
                    "selector": .string(selector),
                    "newText": .string(text),
                    "x": .number(point.x),
                    "y": .number(point.y),
                ], permit: access?.permit
            )
        } else {
            let value = try await webView.callAsyncJavaScript(Self.inspectionScript, arguments: [
                "operation": operation, "selector": selector, "newText": text, "x": point.x, "y": point.y
            ], in: nil, contentWorld: .defaultClient)
            guard let string = value as? String else { throw IDEToolError.handlerFailed("The page did not return an element.") }
            json = string
        }
        let result = try JSONDecoder().decode(JSONValue.self, from: Data(json.utf8))
        if let error = result["targetError"]?.stringValue { throw IDEToolError.handlerFailed(error) }
        return result
    }

    func designSelection(at point: CGPoint, size: CGSize) async throws -> DesignSelection {
        let value = try await inspectDesignPoint("pick", at: point, size: size)
        return DesignSelection(title: value["label"]?.stringValue ?? value["tag"]?.stringValue ?? "HTML element",
                               context: "Browser tab \(id.uuidString)\nPage \(address?.absoluteString ?? "")\n\(value)",
                               image: try? await takeSnapshot(), point: point,
                               rect: Self.designRect(value["bounds"], size: size))
    }

    func designHoverBounds(at point: CGPoint, size: CGSize) async -> CGRect? {
        let bounds = try? await inspectDesignPoint("bounds", at: point, size: size)
        return Self.designRect(bounds, size: size)
    }

    private func inspectDesignPoint(_ operation: String, at point: CGPoint, size: CGSize) async throws -> JSONValue {
        guard size.width > 0, size.height > 0 else { throw IDEToolError.handlerFailed("The page has no visible content.") }
        return try await inspectPage(operation, point: CGPoint(x: point.x / size.width, y: point.y / size.height))
    }

    private static func designRect(_ bounds: JSONValue?, size: CGSize) -> CGRect? {
        guard let x = bounds?["x"]?.numberValue, let y = bounds?["y"]?.numberValue,
              let width = bounds?["width"]?.numberValue, let height = bounds?["height"]?.numberValue,
              width > 0, height > 0 else { return nil }
        return CGRect(x: x * size.width, y: y * size.height, width: width * size.width, height: height * size.height)
    }

    private static let inspectionScript = #"""
    const path = el => {
      const parts = [];
      const root = el.getRootNode();
      while (el && el.nodeType === 1) {
        if (el.id && root.querySelectorAll('#' + CSS.escape(el.id)).length === 1) {
          parts.unshift('#' + CSS.escape(el.id)); break;
        }
        const siblings = el.parentNode ? Array.from(el.parentNode.children).filter(s => s.localName === el.localName) : [el];
        parts.unshift(CSS.escape(el.localName) + (siblings.length > 1 ? ':nth-of-type(' + (siblings.indexOf(el)+1) + ')' : ''));
        el = el.parentElement;
      }
      return parts.join(' > ');
    };
    const viewport = {w: window.innerWidth, h: window.innerHeight};
    const boundsOnly = operation === 'bounds';
    const missing = () => JSON.stringify({targetError:'Target missing, hidden or covered. Inspect the page again.'});
    const pageScroll = (operation === 'scroll' || operation === 'confirm') && !selector;
    const clips = [{left:0, top:0, right:viewport.w, bottom:viewport.h}];
    const parents = [];
    const clip = (node, offsetX, offsetY) => {
      for (let p = node.parentElement; p; p = p.parentElement) {
        const css = getComputedStyle(p);
        if (css.overflowX === 'visible' && css.overflowY === 'visible') continue;
        const r = p.getBoundingClientRect();
        clips.push({left:r.left+offsetX, right:r.right+offsetX, top:r.top+offsetY, bottom:r.bottom+offsetY});
      }
    };
    const locate = () => {
      if (pageScroll) return {x:0.5,y:0.5};
      clip(el,dx,dy);
      const r = el.getBoundingClientRect();
      const left = Math.max(r.left+dx,...clips.map(c=>c.left)), top = Math.max(r.top+dy,...clips.map(c=>c.top));
      const right = Math.min(r.right+dx,...clips.map(c=>c.right)), bottom = Math.min(r.bottom+dy,...clips.map(c=>c.bottom));
      if (!(right>left && bottom>top) || !el.checkVisibility({opacityProperty:true,visibilityProperty:true})) return null;
      const px = (left+right)/2, py = (top+bottom)/2;
      for (const [tree,node,ox,oy] of [...parents,[root,el,dx,dy]]) {
        const hit = tree.elementFromPoint(px-ox,py-oy);
        if (!hit || !node.contains(hit)) return null;
      }
      return {x:px/viewport.w,y:py/viewport.h};
    };
    let root = document, el, prefix = [], dx = 0, dy = 0;
    if (operation === 'pick' || boundsOnly) {
      let px = x * viewport.w, py = y * viewport.h;
      for (let depth = 0; depth < 12; depth++) {
        el = root.elementFromPoint(px, py);
        if (!el) throw Error('No element at this position.');
        if (el.shadowRoot) {
          const inner = el.shadowRoot.elementFromPoint(px, py);
          if (inner && inner !== el) {
            if (!boundsOnly) prefix.push(path(el), 'shadow');
            root = el.shadowRoot;
            continue;
          }
        }
        if (el.localName === 'iframe' && el.contentDocument) {
          const r = el.getBoundingClientRect(), left = r.x + el.clientLeft, top = r.y + el.clientTop;
          dx += left; dy += top; px -= left; py -= top;
          if (!boundsOnly) prefix.push(path(el), 'frame');
          root = el.contentDocument;
          continue;
        }
        break;
      }
    } else if (operation === 'elements') {
      const items = [];
      for (const e of document.querySelectorAll('body *')) {
        const interactive = e.matches('a[href],button,input:not([type=hidden]),textarea,select,[role],[contenteditable=true]');
        const scrollable = (e.scrollHeight > e.clientHeight || e.scrollWidth > e.clientWidth)
          && /(auto|scroll|overlay)/.test(getComputedStyle(e).overflow);
        if (!(interactive || scrollable) || !e.getClientRects().length) continue;
        items.push({selector:path(e), tag:e.localName, scrollable,
          label:(e.getAttribute('aria-label') || e.innerText || e.placeholder || e.title || '').trim().slice(0,120)});
        if (items.length === 150) break;
      }
      return JSON.stringify(items);
    } else {
      const parts = selector.startsWith('[') ? (() => {try {const p=JSON.parse(selector); return Array.isArray(p) ? p : [selector];} catch {return [selector];}})() : [selector];
      if (pageScroll) el = document.scrollingElement;
      else for (let i = 0; i < parts.length; i += 2) {
        try { el = root.querySelector(parts[i]); } catch { return missing(); }
        if (!el) return missing();
        if (i + 1 < parts.length) {
          parents.push([root,el,dx,dy]);
          clip(el,dx,dy);
          if (parts[i+1] === 'shadow') root = el.shadowRoot;
          else {
            const r = el.getBoundingClientRect();
            dx += r.x + el.clientLeft; dy += r.y + el.clientTop;
            clips.push({left:dx,top:dy,right:dx+el.clientWidth,bottom:dy+el.clientHeight});
            root = el.contentDocument;
          }
        }
        if (!root) throw Error('This element belongs to an inaccessible frame.');
      }
      if (!el) return missing();
      const point = locate();
      if (operation === 'confirm') {
        const last = globalThis.__rxcodeAction;
        return JSON.stringify({confirmed:!!last && last.node === el && last.key === newText && !!point &&
          last.w === viewport.w && last.h === viewport.h && last.scale === devicePixelRatio &&
          Math.abs(last.x-point.x)*viewport.w < 1 && Math.abs(last.y-point.y)*viewport.h < 1 &&
          last.scrollX === el.scrollLeft && last.scrollY === el.scrollTop});
      }
      if (!point || el.matches(':disabled')) return missing();
      if (operation === 'click' || operation === 'scroll') {
        const sx = el.scrollLeft, sy = el.scrollTop;
        if (operation === 'click') el.click();
        else el.scrollBy({left:x,top:y,behavior:'instant'});
        const scrollX = el.scrollLeft, scrollY = el.scrollTop;
        const key = String(Math.random());
        globalThis.__rxcodeAction = {node:el,key,...point,...viewport,scale:devicePixelRatio,scrollX,scrollY};
        return JSON.stringify({[operation === 'click' ? 'clicked' : 'scrolled']:selector || 'page',
          ...point,deltaX:scrollX-sx,deltaY:scrollY-sy,key});
      }
      if (operation === 'type') {
        if (!(el.matches('input:not([type=password]):not([type=file]),textarea') || el.isContentEditable)) throw Error('Select an editable text field.');
        el.focus();
        if (el.isContentEditable) el.textContent = newText;
        else {const proto = el.localName === 'textarea' ? HTMLTextAreaElement.prototype : HTMLInputElement.prototype;
          Object.getOwnPropertyDescriptor(proto,'value').set.call(el,newText);}
        el.dispatchEvent(new Event('input',{bubbles:true})); el.dispatchEvent(new Event('change',{bubbles:true}));
        return JSON.stringify({updated:selector});
      }
    }
    const r = el.getBoundingClientRect();
    const bounds = {x:(r.x+dx)/viewport.w, y:(r.y+dy)/viewport.h, width:r.width/viewport.w, height:r.height/viewport.h};
    if (boundsOnly) return JSON.stringify(bounds);
    const name = (el.getAttribute('aria-label') || el.innerText || el.placeholder || el.title || '').trim().slice(0,160);
    return JSON.stringify({selector:prefix.length ? JSON.stringify([...prefix,path(el)]) : path(el), tag:el.localName,
      role:el.getAttribute('role'), label:name || el.localName, bounds});
    """#
}
