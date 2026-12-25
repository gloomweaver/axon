import AxonEngine
import Foundation

private let help = """
    axon profile create NAME [--target vm_macos|vm_linux]
    axon profile setup NAME                 sign in to websites in a clean browser, for later tasks
    axon profile list
    axon profile delete NAME                also deletes its secrets from the Keychain
    axon profile secret set NAME ENV_KEY [--mode proxy|env] [--domains a.com,b.com]
    axon profile secret list NAME
    axon profile secret delete NAME ENV_KEY

    proxy, the default, never lets the real value into the sandbox. It works for https requests to the domains.
    env gives the value to every command that runs in the sandbox.
    """

@MainActor func profileCommand(_ words: [String]) async throws {
    var words = words
    func option(_ n: String) throws -> String? {
        guard let i = words.firstIndex(of: n) else { return nil }
        guard i + 1 < words.count else { throw AxonError("\(n) needs a value.") }
        defer { words.removeSubrange(i...(i + 1)) }
        return words[i + 1]
    }
    if words.isEmpty || words.contains("--help") || words.contains("-h") { return print(help) }
    let target = try option("--target"), mode = try option("--mode"), domains = try option("--domains")
    let store = ProfileStore()
    switch (words[0], words.count) {
    case ("create", 2):
        guard let t = Mode.parse(target ?? "vm_macos") else { throw AxonError("Unknown target \(target ?? "").") }
        try store.create(words[1], target: t)
        print("Made \(store.folder(words[1]).path)/profile.json")
    case ("list", 1):
        for n in store.names() {
            do { print("\(n)\t\(try store.load(n).target.rawValue)") } catch { print("\(n)\t\(error.localizedDescription)") }
        }
    case ("delete", 2): try store.delete(words[1])
    case ("setup", 2):
        var p = try store.load(words[1])
        if !p.browser.enabled { p.browser.enabled = true; try store.save(p) }
        // Control-C ends Axon, and the VM is then deleted by its cleaner.
        try await ProfileSession(p, store: store).setUp {
            _ = await line("Sign in to the sites this profile needs, in the browser that just opened. Press Return here when you are done.")
            print("Saving...")
        }
        print("\(p.name) is ready. Try: axon --profile \(p.name) \"open my inbox\"")
    case ("secret", 3) where words[1] == "list":
        for s in try store.load(words[2]).secrets { print("\(s.env)\t\(s.mode.rawValue)\t\((s.allowDomains ?? []).joined(separator: ","))") }
    case ("secret", 4) where words[1] == "delete": try store.deleteSecret(words[2], words[3])
    case ("secret", 4) where words[1] == "set":
        guard let kind = Profile.Secret.Kind(rawValue: mode ?? "proxy") else { throw AxonError("--mode is proxy or env.") }
        let list = domains?.lowercased().split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
        var secret = Profile.Secret(env: words[3], mode: kind, allowDomains: list)
        var p = try store.load(words[2])
        // Setting only a new value keeps the rest as it is.
        if mode == nil, domains == nil, let old = p.secrets.first(where: { $0.env == words[3] }) { secret = old }
        p.secrets = p.secrets.filter { $0.env != secret.env } + [secret]
        try p.validate() // before asking for the value
        try store.setSecret(words[2], secret, value: try readSecret("Value for \(words[3]): "))
    default: throw AxonError(help)
    }
}

/// Never from the command line, where other programs and the shell's history could see it.
private func readSecret(_ prompt: String) throws -> String {
    if isatty(0) == 0 { return String(decoding: FileHandle.standardInput.readDataToEndOfFile(), as: UTF8.self).trimmingCharacters(in: .newlines) }
    var buf = [CChar](repeating: 0, count: 8192)
    defer { buf.withUnsafeMutableBytes { _ = memset_s($0.baseAddress, $0.count, 0, $0.count) } }
    guard readpassphrase(prompt, &buf, buf.count, 0) != nil else { throw AxonError("Nothing was read.") }
    return String(cString: buf)
}
