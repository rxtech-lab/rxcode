import Foundation

/// Only accept the exact loopback path and OAuth state advertised by the
/// provider in this session. The paired device never chooses a forwarding port.
public struct LoginRedirect: Sendable, Equatable {
  public let port: UInt16
  public let path: String
  private let state: String

  public init?(authorization: URL) {
    guard authorization.scheme == "https", authorization.host != nil,
      authorization.user == nil, authorization.password == nil,
      let items = URLComponents(url: authorization, resolvingAgainstBaseURL: false)?.queryItems,
      items.filter({ $0.name == "state" }).count == 1,
      items.filter({ $0.name == "redirect_uri" }).count == 1,
      let state = items.first(where: { $0.name == "state" })?.value, !state.isEmpty,
      let uri = items.first(where: { $0.name == "redirect_uri" })?.value,
      let target = URLComponents(string: uri), target.scheme == "http",
      ["localhost", "127.0.0.1"].contains(target.host), target.user == nil, target.password == nil,
      let number = target.port, let port = UInt16(exactly: number), port >= 1024,
      target.query == nil, target.fragment == nil
    else { return nil }
    self.port = port
    self.state = state
    path = target.percentEncodedPath.isEmpty ? "/" : target.percentEncodedPath
  }

  public func accepts(_ request: String) -> Bool {
    guard request.utf8.count <= 8192, request.utf8.allSatisfy({ $0 > 32 && $0 < 127 }),
      request.hasPrefix(path + "?"), let target = URLComponents(string: request),
      target.host == nil, target.fragment == nil,
      let items = target.queryItems,
      items.filter({ $0.name == "state" }).count == 1,
      items.filter({ $0.name == "state" }).compactMap(\.value) == [state]
    else { return false }
    let results = items.filter { $0.name == "code" || $0.name == "error" }
    return results.count == 1 && results.first?.value?.isEmpty == false
  }
}

extension RuntimeLoginPrompt {
  public var transcript: String {
    output.replacingOccurrences(
      of: #"\x1b(?:\[[0-?]*[ -/]*[@-~]|\][^\x07]*\x07)"#,
      with: "", options: .regularExpression
    ).trimmingCharacters(in: .whitespacesAndNewlines)
  }

  public var links: [URL] {
    var seen = Set<URL>()
    if let browserURL, browserURL.scheme == "https", browserURL.host != nil,
      browserURL.user == nil, browserURL.password == nil { seen.insert(browserURL) }
    let captured = Array(seen)
    return captured + transcript.matches(of: /https:\/\/[^\s\x00-\x1f<>"']+/).compactMap {
      guard let url = URL(string: String($0.output)), url.host != nil,
        url.user == nil, url.password == nil, seen.insert(url).inserted
      else { return nil }
      return url
    }
  }
}
