import Foundation

@main struct PetPacks {
    static func main() throws {
        let source = URL(fileURLWithPath: "RxCode/Resources/Pet")
        let output = URL(fileURLWithPath: CommandLine.arguments[1])
        let fm = FileManager.default
        for kind in ["robot", "cat", "dog", "puff"] {
            let folder = output.appending(path: kind)
            let check = output.appending(path: "test-" + kind)
            try fm.createDirectory(at: folder, withIntermediateDirectories: true)
            for index in 1...4 {
                try autoreleasepool {
                    let stem = "pet-\(kind)-\(index)"
                    let body = source.appending(path: stem + ".png")
                    guard fm.contentsEqual(atPath: body.path, andPath: source.appending(path: stem + "-closed.png").path)
                        else { throw CocoaError(.fileReadCorruptFile) }
                    for ext in [".png", ".json"] {
                        try fm.copyItem(at: source.appending(path: stem + ext), to: folder.appending(path: stem + ext))
                    }
                    let delta = try PetPackCodec.difference(PetPackCodec.pixels(body),
                        PetPackCodec.pixels(source.appending(path: stem + "-open.png")))
                    try (delta as NSData).compressed(using: .lzfse).write(to: folder.appending(path: stem + ".lzfse"))
                }
            }
            try fm.copyItem(at: folder, to: check)
            try PetPackCodec.expand(check, kind: kind)
            for index in 1...4 {
                let name = "pet-\(kind)-\(index)-open.png"
                guard try PetPackCodec.pixels(check.appending(path: name)) == PetPackCodec.pixels(source.appending(path: name))
                    else { throw CocoaError(.fileReadCorruptFile) }
            }
            print("Verified all four \(kind) pages and both speech poses.")
        }
    }
}
