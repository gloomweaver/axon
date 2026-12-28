import Foundation
import Testing

@testable import AxonEngine

/// One heavy public site and what to try there. Nothing is signed in to, bought or booked.
struct Site {
    let name: String, run: (Visit) async throws -> Void
}
/// Thrown when a site shows a bot check or a login wall. It is reported and never worked around.
struct Blocked: Error { let why: String }

/// Uses one site and measures every snapshot on the way.
final class Visit {
    let s: Surfer, name: String
    private(set) var bytes: [Int] = [], times: [Double] = [], shadow = 0, truncated = false, page = ""
    init(_ s: Surfer, _ name: String) { self.s = s; self.name = name }

    private func see(_ what: String, _ out: ToolOutput) throws -> String {
        page = out.structured?["page"] as? String ?? ""
        bytes.append(out.structured?["bytes"] as? Int ?? 0); times.append(out.structured?["ms"] as? Double ?? 0)
        truncated = out.structured?["truncated"] as? Bool ?? false
        try? "\(what)\n\(out.text)\n\(page)".write(to: shots.appendingPathComponent("site-\(name)-\(times.count).txt"), atomically: true, encoding: .utf8)
        // Only headings and short lines count, and only on a page with little text, so an article about such checks is not one.
        let wall =
            #"(?i)captcha|(are you|i am|i'm|you're|you are) (not )?(a )?(human|robot)|unusual traffic|verify(ing)? (that )?you|security (check|verification)|blocked by network security|access denied|enable javascript to|checking your browser|just need to make sure"#
        let text = page.components(separatedBy: "\nTEXT:\n").dropFirst().first?.components(separatedBy: "\n\nELEMENTS:").first?.replacing(#"\(a frame from another site.*"#, with: "") ?? ""
        if text.count < 600, let m = (page.match(#"TITLE: .*"#)?[0] ?? "" + "\n" + text).match(wall)?[0] ?? page.match(#"URL: https?://[^/]+/([^?#]*/)?(checkpoint|captcha|challenge)\b"#)?[2] { throw Blocked(why: m) }
        return page
    }
    @discardableResult func call(_ tool: String, _ args: JSON) async throws -> String {
        try see("\(tool) \(json(args))", try ok(try await s.tools.call("browser_\(tool)", args)))
    }
    func open(_ url: String) async throws { try await call("navigate", ["url": url]); shadow = try await s.tools.snapshot().elements.filter(\.shadow).count }
    func click(_ part: String) async throws { try await call("click", ["id": try s.find(page, part)]) }
    func has(_ pattern: String) -> Bool { page.has(pattern) }
    func id(_ patterns: String...) -> Int? {
        for p in patterns { for l in page.components(separatedBy: "\n") where l.has(p) { if let n = l.match(#"^\[(\d+)\]"#)?[1].flatMap({ Int($0) }) { return n } } }
        return nil
    }
    func need(_ patterns: String...) throws -> Int {
        for p in patterns { if let i = id(p) { return i } }
        throw AxonError("Nothing matches \(patterns) in:\n\(page.prefix(6000))")
    }
    /// Closes a cookie or sign-in notice if there is one, always with the choice that shares least.
    func dismissNotices() async throws {
        for _ in 0..<3 {
            guard
                let i = id(
                    #"(?i)^\[\d+\] button.*"(reject|decline|refuse|only necessary|necessary only|reject all)[^"]*""#,
                    #"(?i)^\[\d+\] button.*"(dismiss|close)[^"]*(sign|cookie|notice|banner|info)[^"]*""#)
            else { return }
            try await call("click", ["id": i])
        }
    }
}

let sites: [Site] = [
    Site(name: "reddit") { v in
        try await v.open("https://www.reddit.com/r/LocalLLaMA")
        let first = v.page
        #expect(v.shadow > 0, "nothing inside a shadow root was tagged")
        #expect(v.id(#"^\[\d+\] a ".{15,}"#) != nil, "no post titles in:\n\(first)")
        try await v.call("scroll", ["direction": "down", "pages": 2])
        #expect(v.page != first && v.id(#"^\[\d+\] a ".{15,}"#) != nil)
        // The search field lives inside a shadow root.
        try await v.call("scroll", ["direction": "up", "pages": 5])
        try await v.call("type", ["id": try v.need(#"(?i)(input|textarea).*(search|find)"#), "text": "quantization"])
        #expect(v.has(#"value="quantization""#), "\(v.page)")
    },
    Site(name: "github") { v in
        try await v.open("https://github.com/apple/swift/issues")
        #expect(v.id(#"^\[\d+\] a ".{15,}"#) != nil)
        try await v.call("type", ["id": try v.need(#"(?i)(input|textarea|textbox|combobox).*(search|filter)"#), "text": "is:issue state:open sendable crash", "submit": true])
        #expect(v.has(#"(?i)URL: .*q=.*sendable"#), "\(v.page)")
        #expect(v.has(#"(?i)\] a ".*(sendable|crash)"#), "\(v.page)")
    },
    Site(name: "amazon") { v in
        try await v.open("https://www.amazon.com")
        try await v.dismissNotices()
        try await v.call("type", ["id": try v.need(#"(?i)input.*search"#), "text": "usb c cable", "submit": true])
        #expect(v.has(#"URL: .*k=usb"#), "\(v.page)")
        // The first results are often ads, which say so in their label or lead through another address.
        for _ in 0..<3 where v.id(#"(?i)^\[\d+\] a "(?!sponsored)[^"]*(usb|cable)[^"]{25,}"#) == nil { try await v.call("scroll", ["direction": "down"]) }
        try await v.call("click", ["id": try v.need(#"(?i)^\[\d+\] a "(?!sponsored)[^"]*(usb|cable)[^"]{25,}"#)])
        #expect(v.has(#"URL: https://www\.amazon\.com/[^?]*/?(dp|gp)/"#), "\(v.page)")
    },
    Site(name: "booking") { v in
        try await v.open("https://www.booking.com")
        try await v.dismissNotices()
        try await v.call("type", ["id": try v.need(#"(?i)input.*(where|destination|search in your own words)"#), "text": "Lisbon"])
        try await v.call("click", ["id": try v.need(#"(?i)^\[\d+\] (option|button|li|div).*lisbon.*portugal"#, #"(?i)^\[\d+\] (option|button|li|div).*lisbon"#)])
        #expect(v.has(#"(?i)value="[^"]*lisbon[^"]+""#), "\(v.page)")
    },
    Site(name: "wikipedia") { v in
        try await v.open("https://en.wikipedia.org/wiki/World_War_II")
        #expect(v.truncated && v.has("# World War II"))
        let first = v.page
        try await v.call("scroll", ["direction": "down", "pages": 10])
        #expect(v.truncated && v.page != first)
    },
    Site(name: "hackernews") { v in
        try await v.open("https://news.ycombinator.com")
        let first = v.page
        if v.id(#"\] a "More""#) == nil { try await v.call("scroll", ["direction": "down", "pages": 10]) }
        try await v.click(#"a "More""#)
        #expect(v.has(#"URL: \S*p=2"#) && v.page != first, "\(v.page)")
    },
]

/// Visits the sites and prints one line for each. A site that shows a wall is marked as blocked and does not count as passed.
func visitSites(_ s: Surfer, _ place: String) async {
    let only = ProcessInfo.processInfo.environment["AXON_SITES"] ?? ""
    for site in sites where only.isEmpty || only == "1" || only.contains(site.name) {
        let v = Visit(s, site.name), t = Date()
        var result = "done"
        do { try await site.run(v) } catch let b as Blocked { result = "BLOCKED by the site (\(b.why))" } catch {
            result = "FAILED"
            Issue.record("\(site.name): \(error.localizedDescription)")
        }
        if result.hasPrefix("BLOCKED") { Issue.record("\(place) \(site.name): \(result)", severity: .warning) }
        let most = v.bytes.max() ?? 0, slowest = v.times.max() ?? 0
        print(
            "SITE \(place) \(site.name): \(result), \(v.bytes.count) snapshots, at most \(most) bytes, \(v.times.sorted().dropFirst(v.times.count / 2).first ?? 0) ms median, \(slowest) ms slowest, \(v.shadow) elements in shadow roots, \(Int(-t.timeIntervalSinceNow)) s"
        )
        #expect(most <= 12_000)
        #expect(slowest < 150, "\(site.name) took \(slowest) ms")
    }
}
