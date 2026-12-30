import Foundation
import RuntimeProtocol
#if canImport(Glibc)
  import Glibc
#else
  import Darwin
#endif

/// Some clients discard the browser launcher's stdout and stderr. Capture URLs
/// over a private FIFO so authorization queries never land in a regular file.
final class LoginBrowser {
  private let directory: URL
  let reader: FileHandle
  private var buffer = Data()

  init(in folder: URL, environment: inout [String: String]) throws {
    let root = folder.appendingPathComponent("browser-" + UUID().uuidString)
    try FileManager.default.createDirectory(
      at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
    directory = root
    do {
      let pipe = root.appendingPathComponent("requests")
      guard mkfifo(pipe.path, 0o600) == 0 else { throw RuntimeFailure("Cannot create login pipe") }
      let fd = open(pipe.path, O_RDWR | O_NONBLOCK | O_CLOEXEC)
      guard fd >= 0 else { throw RuntimeFailure("Cannot open login pipe") }
      reader = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
      let launcher = root.appendingPathComponent("xdg-open")
      let script = #"""
        #!/bin/sh
        for url in "$@"; do
          case "$url" in https://*) printf '%s\n' "$url" > "$RXCODE_BROWSER_PIPE" ;; esac
        done
        """#
      // An unrelated child inheriting a writable descriptor would keep Linux
      // from executing the launcher (ETXTBSY) even after our own close.
      let writer = open(launcher.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o700)
      guard writer >= 0 else { throw RuntimeFailure("Cannot create login launcher") }
      let file = FileHandle(fileDescriptor: writer, closeOnDealloc: true)
      try file.write(contentsOf: Data(script.utf8))
      try file.close()
      environment["RXCODE_BROWSER_PIPE"] = pipe.path
      environment["BROWSER"] = launcher.path
      environment["PATH"] = root.path + ":" + (environment["PATH"] ?? "/usr/local/bin:/usr/bin:/bin")
    } catch {
      try? FileManager.default.removeItem(at: root)
      throw error
    }
  }

  deinit { try? FileManager.default.removeItem(at: directory) }

  func consume(_ data: Data) -> URL? {
    buffer.append(data)
    var latest: URL?
    while let end = buffer.firstIndex(of: 10) {
      let line = buffer[..<end]
      if line.count <= 16384, let url = URL(string: String(decoding: line, as: UTF8.self)),
        url.scheme == "https", url.host != nil, url.user == nil, url.password == nil
      { latest = url }
      buffer.removeSubrange(...end)
    }
    if buffer.count > 16384 { buffer.removeAll() }
    return latest
  }
}
