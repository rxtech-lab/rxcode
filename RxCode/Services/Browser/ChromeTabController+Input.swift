import AppKit
import RxCodeCore

extension ChromeTabController {
    // MARK: - Input Forwarding

    func dispatchMouse(
        type: String,
        point: CGPoint,
        button: String = "none",
        buttons: Int = 0,
        clickCount: Int = 0,
        modifiers: Int = 0,
        deltaX: Double = 0,
        deltaY: Double = 0
    ) {
        guard let sid = sessionId else { return }
        var params: [String: JSONValue] = [
            "type": .string(type),
            "x": .number(Double(point.x)),
            "y": .number(Double(point.y)),
            "modifiers": .number(Double(modifiers)),
            "button": .string(button),
            "buttons": .number(Double(buttons)),
            "clickCount": .number(Double(clickCount)),
        ]
        if type == "mouseWheel" {
            params["deltaX"] = .number(deltaX)
            params["deltaY"] = .number(deltaY)
        }
        Task {
            _ = try? await ChromeBrowserService.shared.send(method: "Input.dispatchMouseEvent", params: params, sessionId: sid)
        }
    }

    func dispatchKey(
        type: String,
        key: String,
        code: String,
        text: String? = nil,
        unmodifiedText: String? = nil,
        windowsVirtualKeyCode: Int,
        modifiers: Int = 0,
        commands: [String]? = nil
    ) {
        guard let sid = sessionId else { return }
        var params: [String: JSONValue] = [
            "type": .string(type),
            "key": .string(key),
            "code": .string(code),
            "windowsVirtualKeyCode": .number(Double(windowsVirtualKeyCode)),
            "nativeVirtualKeyCode": .number(Double(windowsVirtualKeyCode)),
            "modifiers": .number(Double(modifiers)),
        ]
        if let text, !text.isEmpty {
            params["text"] = .string(text)
            params["unmodifiedText"] = .string(unmodifiedText ?? text)
        }
        if let commands, !commands.isEmpty {
            params["commands"] = .array(commands.map(JSONValue.string))
        }
        Task {
            _ = try? await ChromeBrowserService.shared.send(method: "Input.dispatchKeyEvent", params: params, sessionId: sid)
        }
    }

    func insertText(_ text: String) {
        guard let sid = sessionId, !text.isEmpty else { return }
        Task {
            _ = try? await ChromeBrowserService.shared.send(
                method: "Input.insertText",
                params: ["text": .string(text)],
                sessionId: sid
            )
        }
    }

    func copySelectionToPasteboard(cut: Bool = false) {
        guard let sid = sessionId else { return }
        Task {
            let js = """
            (() => {
              const active = document.activeElement;
              if (active && (active.tagName === 'INPUT' || active.tagName === 'TEXTAREA') && typeof active.selectionStart === 'number') {
                const text = active.value.slice(active.selectionStart, active.selectionEnd);
                if (\(cut ? "true" : "false") && text.length > 0) {
                  const start = active.selectionStart, end = active.selectionEnd;
                  active.setRangeText('', start, end, 'start');
                  active.dispatchEvent(new Event('input', {bubbles: true}));
                }
                return text;
              }
              const text = window.getSelection()?.toString() || '';
              if (\(cut ? "true" : "false") && text.length > 0) {
                document.execCommand('delete');
              }
              return text;
            })()
            """
            guard let response = try? await ChromeBrowserService.shared.send(
                method: "Runtime.evaluate",
                params: ["expression": .string(js), "returnByValue": .bool(true)],
                sessionId: sid
            ),
                  let text = response["result"]?["value"]?.stringValue,
                  !text.isEmpty else { return }
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(text, forType: .string)
        }
    }
}
