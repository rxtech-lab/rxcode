import Foundation

extension IDEToolRegistry {
    static let mediaTools: [IDETool] = [
        IDETool(name: "ide__media_models", description: "List configured media defaults, downloaded models and Flowcy models by capability. Pass a Flowcy model ID to get its image options schema or narration voices. Use capabilities, not labels, to distinguish music from speech.", visibility: .alwaysIDEOnly,
                inputSchema: .object(["type": .string("object"), "properties": .object([
                    "model": .object(["type": .string("string"), "description": .string("Optional exact Flowcy model ID from the catalog.")])
                ])])),
        IDETool(name: "ide__generate_media", description: "Generate an image, video, music track or spoken narration. Use configured defaults or pass provider and model from ide__media_models. Flowcy uses the signed-in account allowance. For Flowcy video and music, poll with the same kind and job_id until succeeded or failed. Completed files are returned as savedPath and paths. Overrides do not change preferences.", visibility: .alwaysIDEOnly,
                inputSchema: .object([
                    "type": .string("object"),
                    "properties": .object([
                        "kind": .object(["type": .string("string"), "enum": .array(["image", "video", "music", "narration", "audio", "narrative", "speech"].map(JSONValue.string)), "description": .string("Use music for songs or instrumental audio. Narration, narrative, speech and legacy audio mean text-to-speech.")]),
                        "prompt": .object(["type": .string("string"), "description": .string("Required unless polling. For narration supply the text to speak.")]),
                        "source_path": .object(["type": .string("string"), "description": .string("Absolute path to an image to refine; local and Codex only.")]),
                        "provider": .object(["type": .string("string"), "enum": .array([.string("codex"), .string("local"), .string("flowcy")])]),
                        "model": .object(["type": .string("string")]),
                        "job_id": .object(["type": .string("string"), "description": .string("Poll a previously returned Flowcy video or music job instead of submitting again.")]),
                        "options": .object(["type": .string("object"), "description": .string("Flowcy overrides saved defaults. Video supports aspect_ratio, duration_seconds, resolution, generate_audio and negative_prompt. Music accepts response_mime_type. Narration accepts voice, locale or Gemini speakers. Image accepts n and fields from options_schema or legacy size, quality and background. No file inputs.")]),
                    ]), "required": .array([.string("kind")])
                ])),
        IDETool(name: "ide__pet_draft", description: "Show or control the draft pet preview inside the pet creation sheet. Pass a completed pack path to show it before finalizing. Supports pose, play/pause and frame selection. Only available inside a pet-look creation session; never changes the live pet.", visibility: .alwaysIDEOnly,
                inputSchema: .object(["type": .string("object"), "properties": .object([
                    "path": .object(["type": .string("string")]),
                    "pose": .object(["type": .string("string"), "enum": .array(["idle", "working", "waiting", "resting", "waving", "walking", "celebration", "failure"].map(JSONValue.string))]),
                    "playing": .object(["type": .string("boolean")]),
                    "mouth": .object(["type": .string("string"), "enum": .array([.string("automatic"), .string("closed"), .string("open")])]),
                    "frame": .object(["type": .string("integer"), "minimum": .number(0)]),
                ])]))
    ]
}
