import Foundation
import RuntimeProtocol

extension Runtime {
    /// A job never sees a subsequent update, rollback or another provider's skills.
    /// Staging is outside the workspace and only mounted read-only during isolation.
    func skillInstructions(_ resources: [RuntimeResource], for job: UUID,
                           mounts: inout [Container.Mount]) throws -> String {
        var prompt = ""
        var staged: URL?
        for skill in resources where skill.kind == .skill {
            prompt += "\nSkill: " + skill.name + "\n"
            if let bundle = skill.skillBundle {
                try bundle.validate(instructions: skill.content)
                if staged == nil {
                    staged = try Workspace.folder("skills-" + job.uuidString, under: root, create: true)
                }
                guard let staged else { throw RuntimeFailure("Cannot stage skills.") }
                let base = try Workspace.folder(skill.id.uuidString, under: staged, create: true)
                for file in bundle.files {
                    let url = base.appendingPathComponent(file.path)
                    try FileManager.default.createDirectory(at: url.deletingLastPathComponent(),
                        withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
                    try file.data.write(to: url, options: .withoutOverwriting)
                    try FileManager.default.setAttributes([.posixPermissions: file.executable ? 0o500 : 0o400],
                                                          ofItemAtPath: url.path)
                    guard try Data(contentsOf: url).runtimeDigest == file.digest else {
                        throw RuntimeFailure("Could not verify the staged skill.")
                    }
                }
                mounts.append(.init(base.path))
                prompt += "Resolve this skill’s relative paths under \(base.path).\n"
            }
            prompt += skill.content
        }
        return prompt
    }

    nonisolated static func cleanSkills(for job: UUID, under root: URL) {
        try? FileManager.default.removeItem(at: root.appendingPathComponent("skills-" + job.uuidString))
    }
}
