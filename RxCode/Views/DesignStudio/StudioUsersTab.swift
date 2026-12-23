import ImageIO
import SwiftUI
import UniformTypeIdentifiers

private struct StudioAccount: Identifiable {
    let id: String
    var username: String
    var avatar: String?
    let revision: String
    let version: String
    var arguments: [String: String] { ["id": id, "revision": revision] }

    init(_ record: [String: String] = [:], version: String) {
        id = record["id"] ?? ""
        username = record["username"] ?? ""
        avatar = record["avatar"]
        revision = record["revision"] ?? ""
        self.version = version
    }
}

private struct StudioAvatar: View {
    let url: String?
    var body: some View {
        if let raw = url?.split(separator: ",").last, let data = Data(base64Encoded: String(raw)),
           let image = NSImage(data: data) {
            Image(nsImage: image).resizable().scaledToFill().clipShape(Circle())
        } else {
            Image(systemName: "person.crop.circle.fill").resizable().foregroundStyle(.secondary)
        }
    }

    @concurrent static func thumbnail(_ url: URL) async throws -> String {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceThumbnailMaxPixelSize: 192,
                kCGImageSourceCreateThumbnailWithTransform: true
              ] as CFDictionary),
              let data = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]) else {
            throw StudioServiceError("Choose a readable image.")
        }
        return "data:image/png;base64," + data.base64EncodedString()
    }
}

struct StudioUsersTab: View {
    let model: StudioServicesModel
    @State private var accounts = [StudioAccount]()
    @State private var edit: StudioAccount?
    @State private var deleting: StudioAccount?
    @State private var resetting = false
    @State private var busy = false

    var body: some View {
        VStack(spacing: 0) {
            List(accounts) { account in
                HStack(spacing: 10) {
                    StudioAvatar(url: account.avatar).frame(width: 32, height: 32)
                    Text(account.username).fontWeight(.medium).lineLimit(1)
                    Spacer()
                    Button("Edit…") { edit = account }
                    Button("Delete", systemImage: "trash", role: .destructive) { deleting = account }
                        .labelStyle(.iconOnly)
                }.padding(.vertical, 4)
            }
            .overlay {
                if accounts.isEmpty {
                    ContentUnavailableView("No Test Users", systemImage: "person.2",
                                           description: Text("Add an account to try signing in."))
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            Divider()
            HStack {
                Button("Add User", systemImage: "plus") { edit = StudioAccount(version: model.version("users")) }
                    .buttonStyle(.borderedProminent)
                Spacer()
                Button("Reset Test Users…", role: .destructive) { resetting = true }.disabled(accounts.isEmpty)
            }.padding(12)
        }
        .task(id: model.revision) {
            do {
                let version = model.version("users")
                let records = try await model.call("users.list") as? [[String: String]] ?? []
                if !Task.isCancelled { accounts = records.map { StudioAccount($0, version: version) } }
            } catch { if !Task.isCancelled { model.failure = error.localizedDescription } }
        }
        .disabled(busy)
        .overlay { if busy { ProgressView().padding().glassEffect() } }
        .sheet(item: $edit) { StudioAccountSheet(model: model, account: $0) }
        .confirmationDialog("Delete test user?", isPresented: Binding(get: { deleting != nil }, set: {
            if !$0 { deleting = nil }
        }), titleVisibility: .visible, presenting: deleting) { account in
            Button("Delete \(account.username)", role: .destructive) { remove(account) }
        } message: { _ in Text("Their active preview sessions will end.") }
        .confirmationDialog("Reset Test Users?", isPresented: $resetting, titleVisibility: .visible) {
            Button("Reset Test Users", role: .destructive) { remove(nil) }
        } message: {
            Text("Restore an empty account list for this plan. All test users will be signed out.")
        }
    }

    private func remove(_ account: StudioAccount?) {
        busy = true
        Task {
            defer { busy = false }
            do {
                try await model.call(account == nil ? "users.reset" : "users.delete",
                                     account?.arguments ?? [:], version: account?.version) { model.failure = $0 }
            } catch { model.failure = error.localizedDescription }
        }
    }
}

private struct StudioAccountSheet: View {
    let model: StudioServicesModel
    @State var account: StudioAccount
    @Environment(\.dismiss) private var dismiss
    @State private var password = ""
    @State private var picking = false
    @State private var busy = false
    @State private var failure: String?

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    HStack(spacing: 14) {
                        StudioAvatar(url: account.avatar).frame(width: 56, height: 56)
                        Button("Choose Avatar…") { picking = true }
                        if account.avatar != nil { Button("Remove") { account.avatar = nil } }
                    }
                    TextField("Username", text: $account.username)
                    SecureField(account.id.isEmpty ? "Password" : "New password", text: $password)
                } footer: {
                    Text(account.id.isEmpty ? "Use a test password only." : "Leave the password blank to keep it. Changing it signs out this user.")
                }
                if let failure { Text(failure).foregroundStyle(.red) }
            }
            .formStyle(.grouped)
            .navigationTitle(account.id.isEmpty ? "Add Test User" : "Edit Test User")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save", action: save).disabled(account.username.isEmpty || account.id.isEmpty && password.isEmpty)
                }
            }
        }
        .frame(width: 430, height: 350)
        .disabled(busy)
        .overlay { if busy { ProgressView().padding().glassEffect() } }
        .fileImporter(isPresented: $picking, allowedContentTypes: [.image]) { result in
            busy = true
            Task {
                defer { busy = false }
                do { account.avatar = try await StudioAvatar.thumbnail(result.get()) }
                catch { failure = error.localizedDescription }
            }
        }
    }

    private func save() {
        busy = true
        Task {
            defer { busy = false }
            do {
                var args = account.arguments
                args["username"] = account.username
                args["password"] = password
                args["avatar"] = account.avatar
                try await model.call(account.id.isEmpty ? "users.create" : "users.update", args, version: account.version)
                dismiss()
            } catch { failure = error.localizedDescription }
        }
    }
}
