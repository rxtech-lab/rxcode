import JSONSchema
import JSONSchemaForm
import RxCodeCore
import SwiftUI

struct FlowcyMediaOptionsSheet: View {
    let kind: MediaGenerationKind
    let model: FlowcyMediaModel
    let preferences: MediaGenerationPreferences
    let client: FlowcyMediaClient

    @Environment(\.dismiss) private var dismiss
    @State private var values: [String: JSONValue] = [:]
    @State private var schema: JSONSchema?
    @State private var form: FormData = .object(properties: [:])
    @State private var controller = JSONSchemaFormController()
    @State private var voices: [FlowcySpeechVoice] = []
    @State private var loading = true
    @State private var saving = false
    @State private var error: String?

    var body: some View {
        VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 4) {
                Text("\(kind.title) Options").font(.headline)
                Text("Flowcy · \(model.alias)").foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding()
            Divider()
            Form {
                if !loading {
                    Section {
                        controls
                    } footer: {
                        Text("These defaults apply only to this model. Agents can override them for individual requests.")
                    }
                }
            }
            .formStyle(.grouped)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            Divider()
            HStack {
                Button("Reset Defaults") {
                    preferences.saveOptions([:], for: kind, model: model.id)
                    dismiss()
                }
                .disabled(loading)
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Save") { Task { await save() } }
                    .keyboardShortcut(.defaultAction)
                    .disabled(loading)
            }
            .padding()
        }
        .frame(width: 540, height: 520)
        .disabled(saving)
        .overlay {
            if loading || saving {
                PetActionStatusOverlay(message: loading ? "Loading options…" : "Saving options…")
            }
        }
        .task { await load() }
        .alert("Media Options", isPresented: Binding(get: { error != nil }, set: { if !$0 { error = nil } })) {
            Button("OK") { if loading { dismiss() } }
        } message: { Text(error ?? "") }
    }

    @ViewBuilder private var controls: some View {
        switch kind {
        case .image:
            if let schema {
                JSONSchemaForm(schema: schema, uiSchema: nil, formData: $form, liveValidate: true,
                               showSubmitButton: false, controller: controller)
            } else {
                TextField("Aspect ratio", text: string("aspect_ratio"), prompt: Text("1:1"))
                TextField("Resolution", text: string("resolution"), prompt: Text("1K"))
                choice("Quality", key: "quality", options: ["auto", "low", "medium", "high"])
                choice("Background", key: "background", options: ["auto", "opaque", "transparent"])
            }
        case .video:
            Picker("Aspect ratio", selection: string("aspect_ratio")) {
                Text("16:9").tag("")
                Text("9:16").tag("9:16")
            }
            choice("Resolution", key: "resolution", options: ["360p", "480p", "720p", "1080p", "4k"])
            let seconds = Binding<Int>(get: { Int(values["duration_seconds"]?.numberValue ?? 8) },
                                       set: { values["duration_seconds"] = .number(Double($0)) })
            Stepper("Duration · \(seconds.wrappedValue) seconds", value: seconds, in: 3...15)
            Picker("Generate audio", selection: Binding(
                get: { values["generate_audio"]?.boolValue },
                set: { values["generate_audio"] = $0.map(JSONValue.bool) }
            )) {
                Text("Model default").tag(Bool?.none)
                Text("On").tag(true)
                Text("Off").tag(false)
            }
        case .music:
            Picker("Audio format", selection: string("response_mime_type")) {
                Text("Model default").tag("")
                Text("MP3").tag("audio/mpeg")
                Text("WAV").tag("audio/wav")
            }
        case .audio:
            if voices.isEmpty {
                TextField("Voice ID", text: string("voice"))
            } else {
                Picker("Voice", selection: string("voice")) {
                    Text("Choose a voice").tag("")
                    ForEach(voices) { voice in
                        Text(voice.locale == nil ? voice.name : voice.id).tag(voice.id)
                    }
                }
            }
        }
    }

    private func string(_ key: String) -> Binding<String> {
        Binding(get: { values[key]?.stringValue ?? "" }, set: {
            values[key] = $0.isEmpty ? .none : .string($0)
        })
    }

    private func choice(_ title: LocalizedStringKey, key: String, options: [String]) -> some View {
        Picker(title, selection: string(key)) {
            Text("Model default").tag("")
            ForEach(options, id: \.self) { Text($0).tag($0) }
        }
    }

    private func load() async {
        do {
            values = preferences.options(for: kind, model: model.id)
            if kind == .audio {
                voices = try await client.speechVoices(for: model)
            } else if kind == .image, let raw = try await client.optionsSchema(for: model) {
                let parsed = try JSONSchema(jsonString: raw.rawJSONString)
                let defaults = raw["properties"]?.objectValue?.compactMapValues { $0["default"] } ?? [:]
                let seeded = defaults.merging(values) { _, saved in saved }
                form = try FormData.fromJSONString(JSONValue.object(seeded).rawJSONString)
                schema = parsed
            }
            loading = false
        } catch {
            if !Task.isCancelled { self.error = error.localizedDescription }
        }
    }

    private func save() async {
        saving = true
        defer { saving = false }
        do {
            if schema != nil {
                guard try await controller.submit() else {
                    error = "Check the highlighted options."
                    return
                }
                values = try JSONValue(jsonData: JSONEncoder().encode(form)).objectValue ?? [:]
            }
            if kind == .audio {
                values["locale"] = voices.first { $0.id == values["voice"]?.stringValue }?.locale.map(JSONValue.string)
            }
            _ = try model.generationRequest(kind: kind, prompt: "", options: values, schema: nil)
            preferences.saveOptions(values, for: kind, model: model.id)
            dismiss()
        } catch { self.error = error.localizedDescription }
    }
}
