import AppKit
import Foundation
import RxCodeCore
import WebKit

/// Loads a built candidate in a temporary `WKWebView`, validates HTTP & DOM rendering, and captures its snapshot.
@MainActor
enum WebDesignRenderVerifier {
    static func verify(
        candidate: WebDesignBuiltCandidate,
        captureSnapshot: Bool = true,
        verifyAgentDraft: Bool = false
    ) async throws -> WebDesignVerifiedPreview {
        do {
            let verified = try await render(candidate, captureSnapshot: captureSnapshot, verifyAgentDraft: verifyAgentDraft)
            try Task.checkCancellation()
            await candidate.server.close(keepingBuild: true)
            return verified
        } catch {
            await candidate.server.close()
            throw error
        }
    }

    static func load(entryRoute: String, server: WebDesignPreviewServer, in webView: WKWebView) async throws {
        let delegate = NavigationProbe(entryRoute: entryRoute)
        webView.navigationDelegate = delegate
        defer { webView.navigationDelegate = nil }
        try await withTaskCancellationHandler {
            try Task.checkCancellation()
            try await delegate.load(server.url(for: entryRoute), in: webView)
        } onCancel: {
            Task { @MainActor in
                webView.stopLoading()
                delegate.cancel()
            }
        }
    }

    private static func render(
        _ candidate: WebDesignBuiltCandidate, captureSnapshot: Bool, verifyAgentDraft: Bool
    ) async throws -> WebDesignVerifiedPreview {
        guard let scope = candidate.server.scope else { throw DesignFormatError("Missing preview service scope.") }
        let webView = candidate.server.makeWebView()
        defer { webView.stopLoading() }

        // Mount into a temporary offscreen window so WebKit composites backing pixels for DOM layout and snapshots.
        let hostWindow = NSWindow(
            contentRect: NSRect(x: -16000, y: -16000, width: 1280, height: 800),
            styleMask: .borderless,
            backing: .buffered,
            defer: false
        )
        hostWindow.isReleasedWhenClosed = false
        hostWindow.alphaValue = 0
        hostWindow.contentView = webView
        hostWindow.orderBack(nil)
        defer {
            webView.removeFromSuperview()
            hostWindow.contentView = nil
            hostWindow.orderOut(nil)
            hostWindow.close()
        }

        try await load(entryRoute: candidate.entryRoute, server: candidate.server, in: webView)

        // Wait briefly for hydration/layout using setTimeout (never throttled offscreen unlike requestAnimationFrame).
        try Task.checkCancellation()
        let domCheckScript = """
        await new Promise(resolve => setTimeout(resolve, 180));
        const title = document.title || '';
        const textLen = (document.body?.innerText || '').trim().length;
        // Next.js can leave a body full of scripts even when the page returns null.
        const hasVisual = textLen > 0 || Array.from(document.querySelectorAll(
          'img,svg,canvas,video,iframe,input,textarea,select,button,[role="img"]'
        )).some(el => el.checkVisibility({ opacityProperty: true, visibilityProperty: true })
          && el.getBoundingClientRect().width > 0 && el.getBoundingClientRect().height > 0);
        const hasNextError = Boolean(document.getElementById('__next_error__') && textLen < 400 && /Application error|This page could not be found|Internal Server Error/i.test(document.body?.innerText || ''));
        const elements = [];
        for (const el of document.querySelectorAll('[data-rxcode-id]')) {
          const id = el.getAttribute('data-rxcode-id');
          if (!id) continue;
          const label = (el.getAttribute('aria-label') || el.getAttribute('title') || el.innerText || el.tagName || id).trim().replace(/\\s+/g, ' ').slice(0, 80);
          elements.push({ id, label });
        }
        return { title, textLen, childCount: document.body?.children?.length || 0, hasVisual, hasNextError, elements };
        """

        let domResult = try? await webView.callAsyncJavaScript(domCheckScript, arguments: [:], in: nil, contentWorld: .defaultClient) as? [String: Any]
        if let hasNextError = domResult?["hasNextError"] as? Bool, hasNextError {
            throw WebDesignBuildError(stage: .renderVerification, message: "Entry page \(candidate.entryRoute) rendered a Next.js runtime error.")
        }
        let empty = (domResult?["childCount"] as? Int ?? 0) == 0 && (domResult?["textLen"] as? Int ?? 0) == 0
        if empty || (verifyAgentDraft && domResult?["hasVisual"] as? Bool != true) {
            throw WebDesignBuildError(stage: .renderVerification, message: "Entry page \(candidate.entryRoute) rendered an empty document.")
        }

        if verifyAgentDraft {
            let check = """
            const images = Array.from(document.images);
            await Promise.race([
              Promise.allSettled(images.map(image => { image.loading = 'eager'; return image.decode(); })),
              new Promise(resolve => setTimeout(resolve, 8000))
            ]);
            return images.filter(image => !image.naturalWidth).slice(0, 5)
              .map(image => image.getAttribute('src') || image.alt || '(empty image)');
            """
            let missing = try await webView.callAsyncJavaScript(check, arguments: [:], in: nil, contentWorld: .defaultClient) as? [String] ?? []
            if !missing.isEmpty {
                throw WebDesignBuildError(stage: .renderVerification, message: "Preview images failed to load: " + missing.joined(separator: ", "))
            }
        }

        // Collect element IDs & labels from entry DOM + SSR HTML across all listed routes + source fallback.
        var routeElementIDs: [String: [String]] = [:]
        var elementLabels: [String: String] = [:]
        var entryIDs: [String] = []
        if let elements = domResult?["elements"] as? [[String: Any]] {
            for item in elements {
                guard let id = item["id"] as? String, !id.isEmpty else { continue }
                if !entryIDs.contains(id) { entryIDs.append(id) }
                if let label = item["label"] as? String, !label.isEmpty, elementLabels[id] == nil {
                    elementLabels[id] = label
                }
            }
        }
        routeElementIDs[candidate.entryRoute] = entryIDs

        // Also inspect SSR HTML for all other listed routes so element IDs across every page are recorded.
        let ssrRouteIDs = await collectSSRElementIDs(routes: candidate.routes, server: candidate.server)
        for (path, ids) in ssrRouteIDs {
            var existing = routeElementIDs[path] ?? []
            for id in ids where !existing.contains(id) {
                existing.append(id)
            }
            routeElementIDs[path] = existing
        }

        // Capture snapshot PNG of the rendered entry page with a bounded timeout.
        var snapshotPNG: Data?
        if captureSnapshot {
            let snapConfig = WKSnapshotConfiguration()
            snapConfig.rect = CGRect(x: 0, y: 0, width: 1280, height: 800)
            if let image = await Self.takeSnapshotWithTimeout(webView: webView, configuration: snapConfig, timeout: .seconds(10)) {
                snapshotPNG = Self.pngData(from: image)
            }
        }

        return WebDesignVerifiedPreview(
            candidate: candidate,
            scope: scope,
            snapshotPNG: snapshotPNG,
            routeElementIDs: routeElementIDs,
            elementLabels: elementLabels
        )
    }

    private static func collectSSRElementIDs(
        routes: [WebDesignRoute],
        server: WebDesignPreviewServer
    ) async -> [String: [String]] {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 8
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        let regex = #/data-rxcode-id=["']([A-Za-z0-9._:-]+)["']/#
        var map: [String: [String]] = [:]
        for route in routes {
            guard let (data, response) = try? await session.data(from: server.url(for: route.path)),
                  let http = response as? HTTPURLResponse,
                  (200..<300).contains(http.statusCode) else { continue }
            let html = String(decoding: data, as: UTF8.self)
            var ids: [String] = []
            var seen = Set<String>()
            for match in html.matches(of: regex) {
                let id = String(match.1)
                if seen.insert(id).inserted { ids.append(id) }
            }
            map[route.path] = ids
        }
        return map
    }

    private static func takeSnapshotWithTimeout(
        webView: WKWebView,
        configuration: WKSnapshotConfiguration,
        timeout: Duration
    ) async -> NSImage? {
        await withCheckedContinuation { continuation in
            var resumed = false
            let timer = Task { @MainActor in
                try? await Task.sleep(for: timeout)
                if !resumed {
                    resumed = true
                    continuation.resume(returning: nil)
                }
            }
            webView.takeSnapshot(with: configuration) { image, _ in
                timer.cancel()
                if !resumed {
                    resumed = true
                    continuation.resume(returning: image)
                }
            }
        }
    }

    private static func pngData(from image: NSImage) -> Data? {
        guard let tiff = image.tiffRepresentation,
              let rep = NSBitmapImageRep(data: tiff) else { return nil }
        return rep.representation(using: .png, properties: [:])
    }

    @MainActor
    private final class NavigationProbe: NSObject, WKNavigationDelegate {
        let entryRoute: String
        private var continuation: CheckedContinuation<Void, Error>?
        private var timeoutTask: Task<Void, Never>?

        init(entryRoute: String) {
            self.entryRoute = entryRoute
        }

        func load(_ url: URL, in webView: WKWebView) async throws {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
                self.continuation = cont
                self.timeoutTask = Task { @MainActor [weak self] in
                    try? await Task.sleep(for: .seconds(20))
                    self?.finish(.failure(WebDesignBuildError(stage: .renderVerification, message: "Timed out loading \(self?.entryRoute ?? "/").")))
                }
                webView.load(URLRequest(url: url))
            }
        }

        func cancel() {
            finish(.failure(CancellationError()))
        }

        private func finish(_ result: Result<Void, Error>) {
            timeoutTask?.cancel()
            timeoutTask = nil
            guard let cont = continuation else { return }
            continuation = nil
            cont.resume(with: result)
        }

        func webView(_ webView: WKWebView, decidePolicyFor navigationResponse: WKNavigationResponse) async -> WKNavigationResponsePolicy {
            if navigationResponse.isForMainFrame,
               let http = navigationResponse.response as? HTTPURLResponse,
               !(200..<400).contains(http.statusCode) {
                finish(.failure(WebDesignBuildError(
                    stage: .renderVerification,
                    message: "Entry page \(entryRoute) returned HTTP \(http.statusCode)."
                )))
                return .cancel
            }
            return .allow
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            finish(.success(()))
        }

        func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
            finish(.failure(WebDesignBuildError(stage: .renderVerification, message: error.localizedDescription)))
        }

        func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
            finish(.failure(WebDesignBuildError(stage: .renderVerification, message: error.localizedDescription)))
        }
    }
}
