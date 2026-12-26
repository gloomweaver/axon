import CoreGraphics
import Foundation
import ImageIO
import Testing
import UniformTypeIdentifiers

@testable import AxonEngine

/// A window with stripes, so that every place looks different, and boxes in it.
private func window(_ boxes: [CGRect] = [], scrolled: Int = 0, size: (Int, Int) = (600, 400)) -> Data {
    let c = CGContext(data: nil, width: size.0, height: size.1, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
    c.translateBy(x: 0, y: CGFloat(size.1)); c.scaleBy(x: 1, y: -1)
    c.setFillColor(CGColor(gray: 1, alpha: 1)); c.fill(CGRect(x: 0, y: 0, width: size.0, height: size.1))
    var n: UInt64 = 7
    for i in 0..<900 {
        n = n &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
        c.setFillColor(CGColor(gray: CGFloat(n >> 32 % 200) / 255, alpha: 1)); c.fill(CGRect(x: i % 30 * 20, y: i / 30 * 20 - scrolled, width: 4 + Int(n >> 40 % 12), height: 4 + Int(n >> 50 % 12)))
    }
    c.setFillColor(CGColor(red: 1, green: 0, blue: 0, alpha: 1)); for b in boxes { c.fill(b) }
    let d = NSMutableData(), to = CGImageDestinationCreateWithData(d, UTType.png.identifier as CFString, 1, nil)!
    CGImageDestinationAddImage(to, c.makeImage()!, nil); CGImageDestinationFinalize(to)
    return d as Data
}
private final class Log: @unchecked Sendable { var sizes: [CGSize] = [], slow = 0 }

struct FinderTests {
    private func finder(_ log: Log, _ quick: Finder.Answer?..., slow: Finder.Answer? = nil) -> Finder {
        let left = Log2(quick)
        return Finder(
            quick: { _, png in
                let p = Picture(png)!; log.sizes.append(CGSize(width: p.width, height: p.height)); return left.next()
            },
            slow: { _, _ in
                log.slow += 1; return slow
            })
    }
    private final class Log2: @unchecked Sendable { var a: [Finder.Answer?]; init(_ a: [Finder.Answer?]) { self.a = a }; func next() -> Finder.Answer? { a.isEmpty ? nil : a.removeFirst() } }

    @Test func aThingIsAskedForOnlyOnceWhileItStaysOrScrolls() async throws {
        let log = Log(), f = finder(log, .at(CGPoint(x: 500, y: 500)))
        #expect(try await f.find("the dot", in: window(), window: "a") == CGPoint(x: 500, y: 500))
        #expect(try await f.find("the dot", in: window(), window: "a") == CGPoint(x: 500, y: 500))
        let moved = try #require(try await f.find("the dot", in: window(scrolled: 60), window: "a"))
        #expect(abs(moved.x - 500) < 1 && abs(moved.y - 350) < 1)
        #expect(log.sizes.count == 1 && log.slow == 0)
    }
    @Test func aChangeIsLookedAtFirstAndThenTheWholeWindow() async throws {
        let log = Log(), f = finder(log, .at(CGPoint(x: 10, y: 10)), .at(CGPoint(x: 500, y: 500)), .absent, .at(CGPoint(x: 900, y: 900)))
        _ = try await f.find("something else", in: window(), window: "a")
        let p = try #require(try await f.find("the red box", in: window([CGRect(x: 300, y: 200, width: 40, height: 20)]), window: "a"))
        #expect(abs(p.x - 533) < 3 && abs(p.y - 525) < 3) // the middle of the box
        #expect(log.sizes[1] == CGSize(width: 800, height: 480)) // 200 by 120 around it, enlarged 4 times
        #expect(try await f.find("the menu", in: window([CGRect(x: 100, y: 100, width: 40, height: 20)]), window: "a") == CGPoint(x: 900, y: 900))
        #expect(log.slow == 0)
    }
    @Test func aModelThatNeverSaysNoIsNotAskedAboutAPart() async throws {
        let log = Log(),
            f = Finder(
                quick: { _, png in
                    log.sizes.append(CGSize(width: Picture(png)!.width, height: 0)); return .at(CGPoint(x: 1, y: 1))
                }, slow: { _, _ in nil }, honest: { false })
        _ = try await f.find("a", in: window(), window: "a")
        _ = try await f.find("b", in: window([CGRect(x: 300, y: 200, width: 40, height: 20)]), window: "a")
        #expect(log.sizes.map(\.width) == [900, 900]) // the whole window, enlarged
    }
    @Test func theMainModelIsAskedWhenTheSmallOneCannotSay() async throws {
        let log = Log()
        #expect(try await finder(log, nil, slow: .at(CGPoint(x: 1, y: 2))).find("x", in: window(), window: "a") == CGPoint(x: 1, y: 2))
        #expect(try await finder(log, .absent, slow: .absent).find("x", in: window(), window: "a") == nil)
        #expect(log.slow == 2)
        let broken = Finder(quick: { _, _ in throw AxonError("gone") }, slow: { _, _ in .at(CGPoint(x: 5, y: 5)) })
        #expect(try await broken.find("x", in: window(), window: "a") == CGPoint(x: 5, y: 5))
    }
    @Test func anEmptyPlaceIsNotFollowed() throws {
        let white = try #require(Picture(window(size: (600, 400)))), blank = CGPoint(x: 590, y: 390)
        _ = white.follow(blank, from: white) // must not crash at the edge
        let a = try #require(Picture(window([CGRect(x: 0, y: 0, width: 600, height: 400)])))
        #expect(a.follow(CGPoint(x: 300, y: 200), from: a) == nil)
    }
    @Test func answersAreRead() {
        #expect(Finder.parse("412, 88]") == .at(CGPoint(x: 412, y: 88)))
        #expect(Finder.parse("-1, -1]") == .absent)
        #expect(Finder.parse("1200, 5") == nil && Finder.parse("no") == nil)
    }
    @Test func smallPartsAreEnlarged() { #expect(Picture.enlarge(320, 200) == 2 && Picture.enlarge(640, 400) == 1.5 && Picture.enlarge(1264, 789) == 1) }
}
