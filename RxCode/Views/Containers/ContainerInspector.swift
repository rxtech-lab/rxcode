import RxCodeCore
import SwiftUI

/// The same selection drives both presentations, including the selected tag and terminal session.
@MainActor @Observable
final class ContainerInspection: Identifiable {
    let page: ContainersModel.Page
    var panel: ContainerPanel = .overview {
        didSet {
            if oldValue == .exec && panel != .exec {
                shell.process.terminate()
                shell = ContainerShell()
            }
        }
    }
    var showTags = false
    var tag: ContainerImageReference?
    var logQuery = ""
    var bootLogs = false
    var followLogs = true
    @ObservationIgnored lazy var shell = ContainerShell()

    init(_ page: ContainersModel.Page) {
        self.page = page
        switch page {
        case .container(_, let initial): panel = initial
        case .tags: showTags = true
        default: break
        }
    }
}

struct ContainerInspector: View {
    @Environment(ContainersModel.self) private var model
    let selection: ContainerInspection
    var expanded = false

    var body: some View {
        VStack(spacing: 0) {
            if !expanded {
                HStack(spacing: 12) {
                    if model.path.count > 1 {
                        Button("Back", systemImage: "chevron.left") { model.back() }.help("Back")
                    }
                    Text(selection.page.title).font(.headline)
                    Spacer()
                    Button("Open in Sheet", systemImage: "arrow.up.left.and.arrow.down.right") {
                        model.sheet = .detail
                    }
                    .help("Open in Sheet")
                    .accessibilityIdentifier("container-expand-inspector")
                    Button("Close Inspector", systemImage: "xmark") { model.inspectorPresented = false }
                        .help("Close Inspector")
                }
                .labelStyle(.iconOnly)
                .buttonStyle(.borderless)
                .padding(.horizontal, 18).padding(.vertical, 12)
                ClaudeThemeDivider()
            }
            // Keep one active detail view, so expanding never opens a second log stream or shell.
            if expanded || model.sheet?.isDetail != true {
                content.id(selection.id)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .scrollContentBackground(.hidden)
        .background(ClaudeTheme.background)
        .appThemeForeground()
    }

    @ViewBuilder private var content: some View {
        switch selection.page {
        case .online(let reference), .tags(let reference):
            ContainerRepositoryView(initial: reference, inspection: selection)
        case .local(let reference): LocalImageDetail(reference: reference)
        case .volume(let name): ContainerVolumeDetail(name: name)
        case .container(let id, _): ContainerDetail(id: id, inspection: selection)
        }
    }
}
