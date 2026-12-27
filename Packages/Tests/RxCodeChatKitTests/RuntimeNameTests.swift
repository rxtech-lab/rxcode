import Foundation
import RuntimeProtocol
import Testing
@testable import RxCodeChatKit

@MainActor @Test func runtimeNameSurvivesRefreshAndRelaunch() throws {
    let suite = "RuntimeNameTests.\(UUID())"
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let original = Data(#"[{"id":"a","name":"ubuntu","sshHost":"server.example","sshUser":"dev"},{"id":"b","name":"work"}]"#.utf8)
    defaults.set(original, forKey: "rxcode.executionMachines.v1")
    let directory = RuntimeDirectory(defaults: defaults)
    let stale = try #require(directory.machines.first)
    #expect(stale.name == "ubuntu")
    #expect(throws: RuntimeFailure.self) { try directory.rename(stale.id, to: " \n ") }
    #expect(throws: RuntimeFailure.self) { try directory.rename("missing", to: "Other") }
    try directory.rename(stale.id, to: "  zeta  ")
    #expect(directory.machines.map(\.name) == ["work", "zeta"])
    try directory.recordContact(with: stale, hostName: "ubuntu-02")

    let reopened = RuntimeDirectory(defaults: defaults)
    let renamed = try #require(reopened.machines.last)
    #expect(renamed.name == "zeta")
    #expect(renamed.hostName == "ubuntu-02")
    #expect(renamed.sshHost == "server.example")
    #expect(renamed.sshUser == "dev")
    try reopened.rename(renamed.id, to: renamed.hostName)
    #expect(reopened.machines.first?.name == "ubuntu-02")
    try reopened.recordContact(with: renamed, hostName: "ubuntu-03")
    #expect(RuntimeDirectory(defaults: defaults).machines.map(\.name) == ["ubuntu-03", "work"])
}

#if os(macOS)
import SwiftUI

@MainActor @Test func runtimeNameViews() async throws {
    var machine = ExecutionMachine(id: "fixture", direct: nil, relay: nil, name: "ubuntu-01")
    machine.customName = "Home Server"
    let status = RuntimeStatus(
        name: machine.hostName, system: "Ubuntu 26.04", architecture: "arm64", version: "0.1.2",
        cores: 4, memory: 8_326_000_000, uptime: 86400, availableDisk: 100_820_000_000, active: 0,
        pending: 0, installed: [], permissions: Set(RuntimePermission.allCases), lingers: true,
        isolation: .init(docker: .missing), invites: true)
    let overview = NavigationStack {
        MachineOverview(machine: machine, status: status, route: "Encrypted relay", agents: 1, projects: 2, conversations: 3, invite: {})
    }
    try await capture(overview, size: CGSize(width: 620, height: 640), name: "overview")
    try await capture(RenameRuntimeSheet(machine: machine) { _ in }, size: CGSize(width: 460, height: 250), name: "rename")
    let isolation = NavigationStack {
        RuntimeIsolationContent(machine: machine.name, isolation: .init(docker: .missing), setUp: {})
            .navigationTitle("Job Isolation")
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") {} } }
    }
    try await capture(isolation, size: CGSize(width: 620, height: 520), name: "isolation")
    try await capture(
        RuntimeImageSheet(image: RuntimeIsolation.defaultImage) { _ in }, size: CGSize(width: 460, height: 270),
        name: "isolation-image")
}

@MainActor private func capture(_ view: some View, size: CGSize, name: String) async throws {
    let host = NSHostingController(rootView: Color.clear.sheet(isPresented: .constant(true)) {
        view.frame(width: size.width, height: size.height)
    })
    let window = NSWindow(contentViewController: host)
    window.setContentSize(CGSize(width: 820, height: 760))
    window.setFrameOrigin(NSPoint(x: -10000, y: -10000))
    window.orderFront(nil)
    defer { window.orderOut(nil) }
    try await Task.sleep(for: .milliseconds(450))
    let sheet = try #require(window.attachedSheet)
    #expect(sheet.frame.width <= size.width)
    if let path = ProcessInfo.processInfo.environment["RXCODE_RUNTIME_CAPTURE"] {
        let frame = try #require(sheet.contentView?.superview)
        let rep = try #require(frame.bitmapImageRepForCachingDisplay(in: frame.bounds))
        frame.cacheDisplay(in: frame.bounds, to: rep)
        let url = URL(fileURLWithPath: path).appendingPathComponent("\(name).png")
        try rep.representation(using: .png, properties: [:])?.write(to: url)
    }
}
#endif
