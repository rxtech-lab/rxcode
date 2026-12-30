import AgentManagementUI
import PhotosUI
import RxAgentManagement
import RxCodeChatKit
import RxCodeCore
import RxCodeSync
import SwiftUI

extension RemoteAgentContact {
    @MainActor var mobileAvatarStudio: some View {
        MobileAgentAvatarPicker(profile: profile, contact: self, sharesArtwork: sharesArtwork) { look, draft in
            try await saveAvatar(look: look, artwork: draft?.png)
        }
        .mobileSheetPresentation([.large])
    }
}

/// The same preview and pose controls work without a paired Mac. When one is
/// available it can also generate a new look in an isolated Studio session.
struct MobileAgentAvatarPicker: View {
    let contact: RemoteAgentContact?
    let sharesArtwork: Bool
    let embedded: Bool
    let paired: AgentHubAgent?
    let use: (String?, MobileAvatarDraft?) async throws -> Void
    private let original: String?
    @EnvironmentObject private var state: MobileAppState
    @Environment(\.dismiss) private var dismiss
    @State private var profile: AgentProfile
    @State private var draft: MobileAvatarDraft?
    @State private var photo: PhotosPickerItem?
    @State private var action = FlowcyCloudAction()
    @State private var pose = StudioPose.idle
    @State private var designer = false
    @State private var designID = UUID()

    init(profile: AgentProfile, contact: RemoteAgentContact?, sharesArtwork: Bool, paired: AgentHubAgent? = nil,
         draft: MobileAvatarDraft? = nil, embedded: Bool = false,
         use: @escaping (String?, MobileAvatarDraft?) async throws -> Void) {
        self.contact = contact
        self.embedded = embedded
        self.sharesArtwork = sharesArtwork
        self.paired = paired
        self.use = use
        self.original = contact?.profile.petLookId ?? profile.petLookId
        _profile = State(initialValue: profile)
        _draft = State(initialValue: draft)
    }

    private var selectedDraft: MobileAvatarDraft? { draft?.id == profile.petLookId ? draft : nil }
    private var frames: Int {
        if profile.petLookId.flatMap(MobilePetPreset.init(rawValue:)) != nil { return 6 }
        if let selectedDraft { return selectedDraft.isPortrait ? 1 : 3 }
        return profile.petLookId?.hasPrefix("portrait-") == false && (paired?.petSpritePNG != nil || contact?.artworkSource() != nil) ? 3 : 1
    }

    var body: some View {
        AgentPageNavigation(embedded: embedded) {
            Form {
                Section {
                    let avatar = paired != nil && selectedDraft == nil
                        ? MobileAgentAvatar(profile: profile, agent: paired, state: state, size: 76)
                        : MobileAgentAvatar(preset: profile, remote: contact, draft: selectedDraft, size: 76)
                    AvatarStage(avatar: avatar.source(previewRow: pose.row), tint: Color(hex: profile.colorHex),
                                frames: frames, available: nil, extras: [], pose: $pose, refine: nil)
                        .listRowInsets(EdgeInsets())
                        .listRowBackground(Color.clear)
                }
                Section {
                    Picker("Avatar", selection: $profile.petLookId) {
                        Text("Symbol").tag(nil as String?)
                        ForEach(MobilePetPreset.allCases, id: \.self) { pet in
                            Text(pet.name).tag(Optional(pet.rawValue))
                        }
                        if let original, MobilePetPreset(rawValue: original) == nil, original != draft?.id {
                            Text("Current Avatar").tag(Optional(original))
                        }
                        if let draft { Text("Studio Draft").tag(Optional(draft.id)) }
                    }
                    .sensoryFeedback(.selection, trigger: profile.petLookId)
                    if sharesArtwork {
                        PhotosPicker(selection: $photo, matching: .images) {
                            Label("Choose Photo", systemImage: "photo")
                        }
                    }
                    if state.isPaired && (sharesArtwork || paired != nil) {
                        Button("Design on Mac", systemImage: "sparkles") {
                            MobileHaptics.buttonTap()
                            designer = true
                        }
                    }
                } footer: {
                    if paired == nil && !sharesArtwork { Text("Update the runtime to share custom artwork across devices.") }
                }
            }
            .accessibilityIdentifier("avatar-studio-form")
            .navigationTitle("Avatar Studio")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                if !embedded {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Cancel") { MobileHaptics.buttonTap(); dismiss() }
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save & Use") {
                        action.run("Saving avatar…") {
                            try await use(profile.petLookId, selectedDraft)
                            dismiss()
                        }
                    }
                }
            }
        }
        .flowcyCloudFeedback(action)
        .interactiveDismissDisabled(embedded || action.status != nil)
        .sheet(isPresented: $designer) {
            let base = AgentProfile(id: designID, name: profile.name, symbol: profile.symbol, colorHex: profile.colorHex,
                                    petLookId: profile.petLookId.flatMap(MobilePetPreset.init(rawValue:))?.rawValue)
            let avatar = MobileAgentAvatar(profile: base, agent: nil, state: state, size: 76)
            MobileAvatarStudio(target: .local(base, avatar, select))
        }
        .onChange(of: photo) { _, item in
            guard let item else { return }
            action.run("Preparing avatar…") {
                defer { photo = nil }
                guard let data = try await item.loadTransferable(type: Data.self),
                      let image = await Task.detached(priority: .utility, operation: {
                          Self.portrait(data)
                      }).value else { throw MobileAgentRequestError.failed("Couldn’t open the photo.") }
                let picture = UIImage(cgImage: image)
                guard let png = picture.pngData(), png.count <= AgentHubAgent.maximumAvatarBytes else {
                    throw MobileAgentRequestError.failed("Couldn’t prepare the photo for sharing.")
                }
                select(.init(id: "portrait-" + UUID().uuidString, sprite: picture, png: png))
            }
        }
    }

    private func select(_ value: MobileAvatarDraft) {
        draft = value
        profile.petLookId = value.id
        pose = .idle
    }

    /// Re-render only the centered thumbnail. No original photo metadata is sent.
    nonisolated private static func portrait(_ data: Data) -> CGImage? {
        let options = [kCGImageSourceCreateThumbnailFromImageAlways: true,
                       kCGImageSourceCreateThumbnailWithTransform: true,
                       kCGImageSourceThumbnailMaxPixelSize: 384] as [CFString: Any]
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary),
              let context = CGContext(data: nil, width: 96, height: 96, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        let side = min(image.width, image.height)
        let box = CGRect(x: (image.width - side) / 2, y: (image.height - side) / 2, width: side, height: side)
        guard let cropped = image.cropping(to: box) else { return nil }
        context.interpolationQuality = .high
        context.draw(cropped, in: CGRect(x: 0, y: 0, width: 96, height: 96))
        return context.makeImage()
    }
}
