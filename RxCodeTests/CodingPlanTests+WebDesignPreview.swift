import XCTest
import SwiftUI
import WebKit
import RxCodeChatKit
import RxCodeCore
@testable import RxCode

extension CodingPlanTests {
    func testWebMultiPageDraftBuildReproducibilityFailureIsolationAndRetry() async throws {
        executionTimeAllowance = 300
        _ = isolatedWebStoreRoot()
        defer { WebDesignPreparedRegistry.shared.releaseAll() }
        let room = try savedDesignRoom()
        let speaker = backend(.codex)

        let v1Payload = makeWebPayload(
            title: "Flowcy Launch Site",
            routes: [
                WebDesignRoute(name: "Home", path: "/"),
                WebDesignRoute(name: "Pricing", path: "/pricing")
            ],
            files: [
                "src/app/custom.css": """
                .launch-banner {
                  border: 1px solid rgba(148, 163, 184, 0.35);
                  background: linear-gradient(135deg, rgba(15, 23, 42, 0.92), rgba(30, 41, 59, 0.92));
                  border-radius: 16px;
                  padding: 20px;
                }
                """,
                "src/components/PricingToggle.tsx": """
                "use client";
                import { useState } from "react";
                export function PricingToggle() {
                  const [annual, setAnnual] = useState(true);
                  return (
                    <div data-rxcode-id="pricing-toggle" className="mt-4 flex items-center gap-3">
                      <button
                        type="button"
                        onClick={() => setAnnual((v) => !v)}
                        className="rounded-lg bg-sky-500 px-4 py-2 text-sm font-semibold text-white"
                      >
                        {annual ? "Annual Billing" : "Monthly Billing"}
                      </button>
                    </div>
                  );
                }
                """,
                "src/app/page.tsx": """
                import Link from "next/link";
                export default function HomePage() {
                  return (
                    <main className="min-h-screen bg-slate-950 p-10 text-slate-100">
                      <section className="launch-banner max-w-2xl">
                        <h1 data-rxcode-id="hero-title" className="text-4xl font-bold">Flowcy Launch</h1>
                        <p data-rxcode-id="promo-badge" className="mt-2 text-sky-300">Spring Release</p>
                        <Link href="/pricing" data-rxcode-id="hero-cta" className="mt-4 inline-block rounded-lg bg-sky-500 px-4 py-2 font-medium text-white">
                          See Pricing
                        </Link>
                      </section>
                    </main>
                  );
                }
                """,
                "src/app/pricing/page.tsx": """
                import Link from "next/link";
                import { PricingToggle } from "../../components/PricingToggle";
                export default function PricingPage() {
                  return (
                    <main className="min-h-screen bg-slate-950 p-10 text-slate-100">
                      <h1 data-rxcode-id="pricing-title" className="text-3xl font-bold">Simple Pricing</h1>
                      <PricingToggle />
                      <Link href="/" className="mt-6 inline-block text-sky-400 underline">Back Home</Link>
                    </main>
                  );
                }
                """
            ],
            reply: "Drafted Home and Pricing."
        )
        await answer(try fencedWeb(v1Payload), using: speaker)
        _ = try state.confirmDesignPlatform(.web, mode: .draftWithAgent, room: room, cwd: repo.path)
        await room.designTask?.value

        XCTAssertNil(room.designError)
        let v1 = try XCTUnwrap(room.designVersions.first)
        let web1 = try XCTUnwrap(v1.web)
        XCTAssertEqual(web1.routes.map(\.path), ["/", "/pricing"])
        XCTAssertFalse(web1.fileFingerprints.isEmpty)
        XCTAssertTrue(web1.fileFingerprints.keys.allSatisfy { !$0.hasPrefix("node_modules/") && !$0.hasPrefix(".next/") })
        XCTAssertNotNil(web1.dependencyVersions["next"])
        XCTAssertNotNil(web1.dependencyVersions["tailwindcss"])
        XCTAssertNotNil(web1.dependencyVersions["typescript"])
        XCTAssertFalse(try XCTUnwrap(web1.verifiedBunVersion).isEmpty)
        let v1SourceURL = URL(fileURLWithPath: web1.sourceFolderPath, isDirectory: true)
        XCTAssertFalse(FileManager.default.fileExists(atPath: v1SourceURL.appending(path: "node_modules").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: v1SourceURL.appending(path: ".next").path))
        XCTAssertNoThrow(try WebDesignFingerprints.verify(expected: web1.fileFingerprints, in: v1SourceURL, versionNumber: v1.number))
        let snap1 = try XCTUnwrap(web1.snapshotPath)
        XCTAssertGreaterThan(try Data(contentsOf: URL(fileURLWithPath: snap1)).count, 100)

        // Completion Check 2: Reproducibility outside RxCode from the immutable v1 folder.
        let cleanCopy = repo.appending(path: "CleanExternalCopy-\(UUID().uuidString)", directoryHint: .isDirectory)
        try WebDesignFingerprints.copyCleanSource(from: v1SourceURL, to: cleanCopy)
        let toolchain = try await WebDesignToolchain.discover()
        let buildEnv = toolchain.environment
        let ciOut = try await WebDesignProcess.run(executable: toolchain.bunPath, arguments: ["install", "--frozen-lockfile"], cwd: cleanCopy, environment: buildEnv)
        XCTAssertEqual(ciOut.exitCode, 0, ciOut.combinedOutput)
        let tcOut = try await WebDesignProcess.run(executable: toolchain.bunPath, arguments: ["--bun", "run", "typecheck"], cwd: cleanCopy, environment: buildEnv)
        XCTAssertEqual(tcOut.exitCode, 0, tcOut.combinedOutput)
        let buildOut = try await WebDesignProcess.run(executable: toolchain.bunPath, arguments: ["--bun", "run", "build"], cwd: cleanCopy, environment: buildEnv)
        XCTAssertEqual(buildOut.exitCode, 0, buildOut.combinedOutput)
        let externalServer = try await WebDesignPreviewServer.start(workingDirectory: cleanCopy, toolchain: toolchain, entryRoute: "/")
        defer { externalServer.stop(removeWorkingDirectory: true) }
        for path in ["/", "/pricing"] {
            let (data, response) = try await URLSession.shared.data(from: externalServer.url(for: path))
            XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 200)
            let html = String(decoding: data, as: UTF8.self)
            if path == "/" {
                XCTAssertTrue(html.contains("launch-banner") && html.contains("Flowcy Launch"))
            } else {
                XCTAssertTrue(html.contains("Simple Pricing") && html.contains("Annual Billing"))
            }
        }
        // Original immutable v1 folder remains untouched and fingerprint-clean.
        XCTAssertNoThrow(try WebDesignFingerprints.verify(expected: web1.fileFingerprints, in: v1SourceURL, versionNumber: v1.number))

        // Failure isolation 1: TypeScript error reports Type check stage, preserves v1 & approval, then Retry publishes v2.
        try state.approveDesign(v1.id, room: room)
        let brokenTSPayload = makeWebPayload(
            title: "Flowcy Launch Site",
            routes: web1.routes,
            files: [
                "src/app/page.tsx": """
                export default function HomePage() {
                  const broken: number = "not-a-number";
                  return <main>{broken}</main>;
                }
                """
            ],
            reply: "Broke TS."
        )
        await speaker.enqueueScript([.assistantText(try fencedWeb(brokenTSPayload)), .result(sessionId: "web-refinement")],
                                    forCwd: repo.path)
        state.reworkDesign(room: room, baseVersionID: v1.id, commentIDs: [], message: "Polish hero", cwd: repo.path)
        await room.designTask?.value
        XCTAssertEqual(room.designVersions.count, 1)
        XCTAssertEqual(room.plan.approvedDesignVersionID, v1.id)
        XCTAssertTrue(room.designError?.contains(WebDesignBuildStage.typecheck.rawValue) == true,
                      "Expected Type check error, got: \(room.designError ?? "nil")")

        // Retry with fixed v2 payload succeeds and clears approval.
        let fixedV2Payload = makeWebPayload(
            title: "Flowcy Launch Site v2",
            routes: web1.routes,
            files: [
                "src/app/page.tsx": """
                import Link from "next/link";
                export default function HomePage() {
                  return (
                    <main className="min-h-screen bg-slate-950 p-10 text-slate-100">
                      <section className="launch-banner max-w-2xl">
                        <h1 data-rxcode-id="hero-title" className="text-4xl font-bold text-amber-300">Flowcy Launch Polished</h1>
                        <Link href="/pricing" data-rxcode-id="hero-cta" className="mt-4 inline-block rounded-lg bg-amber-500 px-4 py-2 font-medium text-slate-950">
                          Explore Pricing
                        </Link>
                      </section>
                    </main>
                  );
                }
                """
            ],
            reply: "Polished hero styling."
        )
        await answer(try fencedWeb(fixedV2Payload), using: speaker)
        state.retryDesign(room: room, cwd: repo.path)
        await room.designTask?.value
        XCTAssertNil(room.designError)
        XCTAssertEqual(room.designVersions.count, 2)
        XCTAssertNil(room.plan.approvedDesignVersionID, "Publishing v2 must clear stale v1 approval.")
        let requests = await speaker.receivedRequests
        let retry = try XCTUnwrap(requests.last)
        XCTAssertEqual(retry.sessionId, "web-refinement")
        XCTAssertEqual(retry.clientSessionKey, requests.dropLast().last?.clientSessionKey)
        XCTAssertTrue(retry.prompt.contains(WebDesignBuildStage.typecheck.rawValue))
        XCTAssertTrue(retry.prompt.contains("Polish hero"))
        XCTAssertEqual(room.plan.designChat?.filter(\.isUser).map(\.text), ["Polish hero"])
        XCTAssertNil(room.plan.failedDesignRequest)

        // Failure isolation 2: Buildable candidate whose entry route returns HTTP 500 fails at Route verification and preserves v2.
        let http500Payload = makeWebPayload(
            title: "Broken Runtime",
            routes: [WebDesignRoute(name: "Home", path: "/")],
            files: [
                "src/app/page.tsx": """
                export const dynamic = "force-dynamic";
                export default function HomePage(): never {
                  throw new Error("Intentional HTTP 500 failure");
                }
                """
            ],
            reply: "Throws at runtime."
        )
        await answer(try fencedWeb(http500Payload), using: speaker)
        state.reworkDesign(room: room, baseVersionID: room.designVersions.last?.id, commentIDs: [], message: "Break runtime", cwd: repo.path)
        await room.designTask?.value
        XCTAssertEqual(room.designVersions.count, 2)
        XCTAssertTrue(room.designError?.contains(WebDesignBuildStage.routeVerification.rawValue) == true
                      || room.designError?.contains(WebDesignBuildStage.serverStart.rawValue) == true,
                      "Expected route verification/server error for HTTP 500, got: \(room.designError ?? "nil")")
    }

    func testWebSidebarReportsRedirectAndOpensDirectPage() async throws {
        let root = isolatedWebStoreRoot()
        let source = root.appending(path: "route-fixture", directoryHint: .isDirectory)
        try WebDesignFingerprints.copyCleanSource(from: WebDesignTemplate.resolveDirectory(), to: source)
        let dashboard = WebDesignRoute(name: "Dashboard", path: "/dashboard")
        let details = WebDesignRoute(name: "Details", path: "/details")
        for (route, contents) in [
            (dashboard, "import { redirect } from 'next/navigation'; export default function Page() { redirect('/'); }"),
            (details, "export default function Page() { return <h1>Details page</h1>; }")
        ] {
            let directory = source.appending(path: "src/app" + route.path, directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try contents.write(to: directory.appending(path: "page.tsx"), atomically: true, encoding: .utf8)
        }
        let routes = [WebDesignRoute(name: "Home", path: "/"), dashboard, details]
        let metadata = WebDesignVersionMetadata(
            title: "Route Fixture", entryRoute: "/", routes: routes,
            sourceFolderPath: source.path, snapshotPath: nil, fileFingerprints: [:],
            dependencyVersions: [:], verifiedNodeVersion: "", routeElementIDs: [:], elementLabels: [:]
        )
        let planID = UUID()
        let candidate = try await WebDesignBuilder.preparePublishedPreview(baseURL: root, planID: planID, metadata: metadata)
        defer { candidate.server.stop() }
        try await WebDesignBuilder.verifyRoutes([routes[0], details], entryRoute: "/", server: candidate.server)
        do {
            try await WebDesignBuilder.verifyRoutes(routes, entryRoute: "/", server: candidate.server)
            XCTFail("Publishing should reject a listed page that redirects to Home.")
        } catch let error as WebDesignBuildError {
            XCTAssertEqual(error.stage, .routeVerification)
            XCTAssertTrue(error.localizedDescription.contains("/dashboard redirects to /"))
        }

        let version = DesignVersion(id: UUID(), planID: planID, number: 1, createdAt: Date(),
                                    platform: .web, mock: nil, data: Data(), web: metadata)
        let controller = WebDesignPreviewController()
        defer { controller.shutdown() }
        let verified = try await WebDesignRenderVerifier.verify(candidate: candidate, captureSnapshot: false)
        try await controller.promote(verified, version: version)

        controller.navigate(to: dashboard)
        XCTAssertEqual(controller.currentPath, "/")
        for _ in 0..<100 where controller.pageNavigationMessage == nil {
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTAssertEqual(controller.currentPath, "/")
        XCTAssertTrue(try XCTUnwrap(controller.pageNavigationMessage).contains("Dashboard redirected to /"))

        controller.navigate(to: details)
        for _ in 0..<100 where controller.currentPath != details.path {
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTAssertEqual(controller.currentPath, details.path)
        XCTAssertNil(controller.pageNavigationMessage)
    }

    func testWebProcessesCannotReadOrModifyStudioServiceFiles() async throws {
        let root = isolatedWebStoreRoot()
        let scope = StudioServiceScope(root: root, planID: UUID())
        let fixture = scope.directory.appending(path: "fixture")
        try FileManager.default.createDirectory(at: scope.directory, withIntermediateDirectories: true)
        try "private".write(to: fixture, atomically: true, encoding: .utf8)
        let link = root.appending(path: "linked")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: fixture)
        let probe = try await WebDesignProcess.run(
            executable: "/bin/sh",
            arguments: ["-c", """
            echo ok > public || exit 1
            if /bin/cat linked; then exit 2; fi
            if echo replacement > linked; then exit 3; fi
            exit 0
            """],
            cwd: root, environment: [:], protectServices: true
        )
        XCTAssertEqual(probe.exitCode, 0)
        XCTAssertTrue(probe.stdout.isEmpty)
        XCTAssertEqual(try String(contentsOf: fixture, encoding: .utf8), "private")
        XCTAssertTrue(FileManager.default.fileExists(atPath: root.appending(path: "public").path))
    }

    func testWebVerificationStartFailureAndCancellationCleanUp() async throws {
        let root = isolatedWebStoreRoot()
        let scope = StudioServiceScope(root: root, planID: UUID())
        let disposable = scope.directory.appending(path: "Verification")
        let toolchain = WebDesignToolchain.Resolved(bunPath: "/bin/sh", bunVersion: "test")
        for cancel in [false, true] {
            // Substitute only the Next CLI. The launch grant, probe and exit paths are real.
            let build = root.appending(path: UUID().uuidString)
            let binary = build.appending(path: "node_modules/next/dist/bin/next")
            try FileManager.default.createDirectory(at: binary.deletingLastPathComponent(), withIntermediateDirectories: true)
            let script = cancel ? "touch started\nexec /bin/sleep 20" : "exit 42"
            try script.write(to: binary, atomically: true, encoding: .utf8)
            let launch = Task {
                try await WebDesignPreviewServer.start(
                    workingDirectory: build, toolchain: toolchain, entryRoute: "/", scope: scope
                )
            }
            if cancel {
                let marker = build.appending(path: "started").path
                for _ in 0..<100 where !FileManager.default.fileExists(atPath: marker) {
                    try await Task.sleep(for: .milliseconds(50))
                }
                XCTAssertTrue(FileManager.default.fileExists(atPath: marker))
                launch.cancel()
            }
            do {
                let server = try await launch.value
                await server.close()
                XCTFail("An unresponsive verification process was accepted.")
            } catch is CancellationError {
                XCTAssertTrue(cancel)
            } catch let failure as WebDesignBuildError {
                XCTAssertFalse(cancel)
                XCTAssertEqual(failure.stage, .serverStart)
            }
            XCTAssertFalse(FileManager.default.fileExists(atPath: build.path))
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: disposable.path), [])
        }
    }

    func testWebServiceVerificationHandoff() async throws {
        executionTimeAllowance = 240
        let root = isolatedWebStoreRoot()
        let planID = UUID()
        let scope = StudioServiceScope(root: root, planID: planID)
        let editor = await StudioServices.shared.editor(for: scope)
        try await editor.setEnabled("database", true)
        let snapshot = try await editor.snapshot()
        let version = try XCTUnwrap(snapshot["database"])

        @MainActor func perform(_ op: String, _ args: [String: Any] = [:]) async throws -> Data {
            let body = try JSONSerialization.data(withJSONObject: ["op": op, "version": version, "args": args])
            return try await editor.execute(body)
        }
        _ = try await perform("database.create", ["table": "notes", "columns": [
            ["name": "id", "type": "INTEGER", "primary": true], ["name": "title", "type": "TEXT"]
        ]])
        _ = try await perform("database.baseline")
        _ = try await perform("database.insert", ["table": "notes", "values": ["title": "working-only"]])

        // Only the baseline is empty. A draft that writes there must never publish that row.
        let page = """
        export default function Home() {
          return <main>Notes<script dangerouslySetInnerHTML={{__html: `
            (async () => {
              const {call} = window.rxStudio;
              const page = await call("database.rows", {table:"notes"});
              if (page.rows.length === 0) {
                await call("database.insert", {table:"notes", values:{title:"verification-only"}});
                document.querySelector("main").setAttribute("data-rxcode-id","verified-write");
              }
            })()
          `}}/></main>;
        }
        """
        let payload = makeWebPayload(title: "Notes", routes: [.init(name: "Home", path: "/")],
                                     files: ["src/app/page.tsx": page])
        let candidate = try await WebDesignBuilder.buildAgentCandidate(
            baseURL: root, planID: planID, baseSourceFolder: nil, payload: payload
        )
        let verified = try await WebDesignRenderVerifier.verify(candidate: candidate, captureSnapshot: false)
        XCTAssertTrue(verified.routeElementIDs["/"]?.contains("verified-write") == true)
        XCTAssertFalse(candidate.server.isRunning)
        let disposable = scope.directory.appending(path: "Verification")
        XCTAssertEqual((try? FileManager.default.contentsOfDirectory(atPath: disposable.path)) ?? [], [])

        let metadata = WebDesignVersionMetadata(title: "Notes", entryRoute: "/", routes: payload.routes,
                                                sourceFolderPath: candidate.workingDirectory.path, snapshotPath: nil,
                                                fileFingerprints: [:], dependencyVersions: [:])
        let design = DesignVersion(id: UUID(), planID: planID, number: 1, createdAt: .now,
                                   platform: .web, mock: nil, data: Data(), web: metadata)
        let controller = WebDesignPreviewController()
        defer { controller.shutdown() }
        try await controller.promote(verified, version: design)
        let web = try XCTUnwrap(controller.activeWebView)
        let body = """
        const {call} = window.rxStudio;
        const page = await call('database.rows', {table: 'notes'});
        const {id,revision} = page.rows[0];
        await call('database.update', {table:'notes', id, revision, values:{title:'preview-edit'}});
        try { await call('database.reset'); } catch (e) {
          return [String(page.rows.length), page.rows[0].values.title, e.code];
        }
        return [];
        """
        let result = try await web.callAsyncJavaScript(body, arguments: [:], in: nil, contentWorld: .page)
        XCTAssertEqual(result as? [String], ["1", "working-only", "forbidden"])
        let records = try await perform("database.rows", ["table": "notes"])
        XCTAssertTrue(String(decoding: records, as: UTF8.self).contains("preview-edit"))
        XCTAssertFalse(String(decoding: records, as: UTF8.self).contains("verification-only"))
    }

    func testWebConcurrentPreviewControllersIsolatePortsAndCleanup() async throws {
        executionTimeAllowance = 240
        let root = isolatedWebStoreRoot()
        defer { WebDesignPreparedRegistry.shared.releaseAll() }
        let room = try savedDesignRoom()
        _ = try state.confirmDesignPlatform(.web, mode: .startFromScratch, room: room, cwd: repo.path)
        await room.designTask?.value
        let v1 = try XCTUnwrap(room.designVersions.first)
        WebDesignPreparedRegistry.shared.releaseAll()

        let controllerA = WebDesignPreviewController()
        let controllerB = WebDesignPreviewController()
        defer {
            controllerA.shutdown()
            controllerB.shutdown()
        }

        controllerA.show(version: v1, storageBaseURL: root)
        controllerB.show(version: v1, storageBaseURL: root)

        let deadline = Date().addingTimeInterval(60)
        while (controllerA.displayedVersion == nil || controllerB.displayedVersion == nil) && Date() < deadline {
            if let errA = controllerA.previewError { XCTFail("Controller A failed: \(errA)"); break }
            if let errB = controllerB.previewError { XCTFail("Controller B failed: \(errB)"); break }
            try await Task.sleep(for: .milliseconds(250))
        }

        let portA = try XCTUnwrap(controllerA.activePort)
        let portB = try XCTUnwrap(controllerB.activePort)
        XCTAssertNotEqual(portA, portB, "Two concurrent Web Design Studio windows must use distinct loopback ports.")

        // Closing Studio A stops A's server while leaving Studio B healthy and serving.
        controllerA.shutdown()
        XCTAssertNil(controllerA.activePort)
        XCTAssertEqual(controllerB.activePort, portB)
        let (_, responseB) = try await URLSession.shared.data(from: URL(string: "http://127.0.0.1:\(portB)/")!)
        XCTAssertEqual((responseB as? HTTPURLResponse)?.statusCode, 200)
        controllerB.reload()
    }
}
