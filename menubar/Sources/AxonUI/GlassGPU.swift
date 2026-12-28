import AppKit
import IOSurface
import Metal

/// Draws the glass on the GPU while it moves. The formulas are the ones in `Glass`, which still draws the icons and the
/// previews, and the frames on a Mac without Metal. A test compares the two.
///
/// First it works out the distance to the surface for every pixel, then the light on it. Each tile of the picture has a
/// list of the pieces of thread near it, so a pixel only looks at those.
final class GlassGPU: @unchecked Sendable {
    static let shared = GlassGPU()
    /// A frame, and the part of it that is used.
    struct Frame: @unchecked Sendable { var surface: IOSurface, part: CGRect }

    private struct Piece { var a, b: SIMD2<Float>, ra, rb: Float, thread: UInt32, unused: UInt32 = 0 }
    private struct Pane { var middle, half: SIMD2<Float>, corner: Float, unused: Float = 0 }
    private struct Facts {
        var origin, cell: SIMD2<Float>, scale, web, tint, alpha: Float
        var width, height, across, panes, edge, solid, contrast, dark: UInt32
    }
    private static let tile = 32
    private let device: MTLDevice, queue: MTLCommandQueue, measure: MTLComputePipelineState, light: MTLRenderPipelineState
    // Only one frame is drawn at a time, so nothing here needs a lock.
    private var pool: [(IOSurface, MTLTexture)] = [], distance: MTLTexture?, pane: MTLTexture?

    /// macOS keeps the compiled shader, so only the very first start takes long.
    init?() {
        guard let d = MTLCreateSystemDefaultDevice(), let q = d.makeCommandQueue(), let l = try? d.makeLibrary(source: Self.shader, options: nil), let m = l.makeFunction(name: "measure"),
            let compute = try? d.makeComputePipelineState(function: m)
        else { return nil }
        let r = MTLRenderPipelineDescriptor()
        r.vertexFunction = l.makeFunction(name: "whole"); r.fragmentFunction = l.makeFunction(name: "shade")
        let c = r.colorAttachments[0]!
        c.pixelFormat = .bgra8Unorm; c.isBlendingEnabled = true
        c.sourceRGBBlendFactor = .one; c.sourceAlphaBlendFactor = .one; c.destinationRGBBlendFactor = .oneMinusSourceAlpha; c.destinationAlphaBlendFactor = .oneMinusSourceAlpha
        guard let render = try? d.makeRenderPipelineState(descriptor: r) else { return nil }
        device = d; queue = q; measure = compute; light = render
    }

    /// Draws the layers on top of each other. The last frame stays on screen, so it gets a surface of just its size and
    /// everything else is given back.
    func draw(_ layers: [(glass: Glass, alpha: Double)], _ box: CGRect, _ scale: CGFloat, last: Bool) async -> Frame? {
        let w = Int(box.width * scale), h = Int(box.height * scale)
        guard w > 0, h > 0, let commands = queue.makeCommandBuffer() else { return nil }
        let most = (Int(Scene.size.width * scale), Int(Scene.size.height * scale))
        guard let (surface, target) = last ? make(w, h) : free(max(w, most.0), max(h, most.1)), let (distance, pane) = fields(max(w, most.0), max(h, most.1)) else { return nil }
        for (i, l) in layers.enumerated() {
            guard encode(l.glass, l.alpha, box, scale, w, h, to: target, distance, pane, first: i == 0, commands) else { return nil }
        }
        let ok = await withCheckedContinuation { k in
            commands.addCompletedHandler { k.resume(returning: $0.status == .completed) }
            commands.commit()
        }
        if last { pool = []; self.distance = nil; self.pane = nil }
        return ok ? Frame(surface: surface, part: CGRect(x: 0, y: 0, width: Double(w) / Double(surface.width), height: Double(h) / Double(surface.height))) : nil
    }

    private func make(_ w: Int, _ h: Int) -> (IOSurface, MTLTexture)? {
        guard let s = IOSurface(properties: [.width: w, .height: h, .bytesPerElement: 4, .pixelFormat: kCVPixelFormatType_32BGRA]) else { return nil }
        if let p = Paint.space.copyPropertyList() { IOSurfaceSetValue(s, kIOSurfaceColorSpace, p) }
        let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: w, height: h, mipmapped: false)
        d.usage = .renderTarget
        return device.makeTexture(descriptor: d, iosurface: s, plane: 0).map { (s, $0) }
    }
    /// A surface that is not on screen any more.
    private func free(_ w: Int, _ h: Int) -> (IOSurface, MTLTexture)? {
        pool.removeAll { $0.0.width != w || $0.0.height != h }
        if let i = pool.firstIndex(where: { !$0.0.isInUse }) { let s = pool.remove(at: i); pool.append(s); return s }
        guard let s = make(w, h) else { return nil }
        pool.append(s)
        if pool.count > 4 { pool.removeFirst() }
        return s
    }
    private func fields(_ w: Int, _ h: Int) -> (MTLTexture, MTLTexture)? {
        if let distance, let pane, distance.width == w, distance.height == h { return (distance, pane) }
        func make(_ f: MTLPixelFormat) -> MTLTexture? {
            let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: f, width: w, height: h, mipmapped: false)
            d.usage = [.shaderRead, .shaderWrite]; d.storageMode = .private
            return device.makeTexture(descriptor: d)
        }
        distance = make(.rg32Float); pane = make(.r16Float)
        return distance.flatMap { d in pane.map { (d, $0) } }
    }

    private func encode(
        _ g: Glass, _ alpha: Double, _ box: CGRect, _ scale: CGFloat, _ w: Int, _ h: Int, to target: MTLTexture, _ distance: MTLTexture, _ pane: MTLTexture, first: Bool, _ commands: MTLCommandBuffer
    ) -> Bool {
        let side = Float(Self.tile) / Float(scale), across = (w + Self.tile - 1) / Self.tile, down = (h + Self.tile - 1) / Self.tile
        let origin = SIMD2(Float(box.minX), Float(box.minY))
        var pieces: [Piece] = [], tiles: [(Int32, Int32, Int32, Int32)] = [], starts = [UInt32](repeating: 0, count: across * down + 1)
        for (n, t) in g.threads.enumerated() {
            for i in 0..<t.points.count - 1 {
                let p = Piece(
                    a: SIMD2(Float(t.points[i].x), Float(t.points[i].y)), b: SIMD2(Float(t.points[i + 1].x), Float(t.points[i + 1].y)), ra: Float(t.radii[i]), rb: Float(t.radii[i + 1]), thread: UInt32(n))
                let reach = max(p.ra, p.rb) + 9, low = (pointwiseMin(p.a, p.b) - reach - origin) / side, high = (pointwiseMax(p.a, p.b) + reach - origin) / side
                guard high.x >= 0, high.y >= 0, low.x < Float(across), low.y < Float(down) else { continue }
                let r = (Int32(max(0, low.x)), Int32(max(0, low.y)), min(Int32(high.x), Int32(across - 1)), min(Int32(high.y), Int32(down - 1)))
                pieces.append(p); tiles.append(r)
                for y in r.1...r.3 { for x in r.0...r.2 { starts[Int(y) * across + Int(x) + 1] += 1 } }
            }
        }
        for i in 1..<starts.count { starts[i] += starts[i - 1] }
        // The pieces stay in order inside each tile, so all of one thread come together.
        var next = starts, list = [UInt32](repeating: 0, count: max(1, Int(starts.last!)))
        for (i, r) in tiles.enumerated() { for y in r.1...r.3 { for x in r.0...r.2 { let t = Int(y) * across + Int(x); list[Int(next[t])] = UInt32(i); next[t] += 1 } } }
        if pieces.isEmpty { pieces = [Piece(a: .zero, b: .zero, ra: 0, rb: 0, thread: 0)] }
        var panes = g.panes.map { p in
            Pane(
                middle: SIMD2(Float(p.rect.midX), Float(p.rect.midY)), half: SIMD2(Float(p.rect.width / 2 - p.corner), Float(p.rect.height / 2 - p.corner)), corner: Float(p.corner))
        }
        var facts = Facts(
            origin: origin, cell: g.cell.map { SIMD2(Float($0.width / 2), Float($0.height)) } ?? .zero, scale: Float(scale), web: Float(g.web), tint: Float(g.look.tint), alpha: Float(alpha), width: UInt32(w),
            height: UInt32(h), across: UInt32(across), panes: UInt32(panes.count), edge: g.edge ? 1 : 0, solid: g.look.solid ? 1 : 0, contrast: g.look.contrast ? 1 : 0, dark: g.look.dark ? 1 : 0)
        if panes.isEmpty { panes = [Pane(middle: .zero, half: .zero, corner: 0)] }
        func buffer<T: BitwiseCopyable>(_ a: [T]) -> MTLBuffer? { device.makeBuffer(bytes: a, length: a.count * MemoryLayout<T>.stride, options: .storageModeShared) }
        guard let p = buffer(pieces), let s = buffer(starts), let l = buffer(list), let q = buffer(panes), let c = commands.makeComputeCommandEncoder() else { return false }
        c.setComputePipelineState(measure)
        c.setBytes(&facts, length: MemoryLayout<Facts>.stride, index: 0)
        for (i, b) in [p, s, l, q].enumerated() { c.setBuffer(b, offset: 0, index: i + 1) }
        c.setTexture(distance, index: 0); c.setTexture(pane, index: 1)
        c.dispatchThreadgroups(MTLSize(width: (w + 7) / 8, height: (h + 7) / 8, depth: 1), threadsPerThreadgroup: MTLSize(width: 8, height: 8, depth: 1))
        c.endEncoding()
        let r = MTLRenderPassDescriptor()
        r.colorAttachments[0].texture = target; r.colorAttachments[0].storeAction = .store; r.colorAttachments[0].loadAction = first ? .clear : .load
        r.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 0)
        guard let e = commands.makeRenderCommandEncoder(descriptor: r) else { return false }
        e.setRenderPipelineState(light)
        e.setScissorRect(MTLScissorRect(x: 0, y: 0, width: w, height: h))
        e.setFragmentBytes(&facts, length: MemoryLayout<Facts>.stride, index: 0)
        e.setFragmentTexture(distance, index: 0); e.setFragmentTexture(pane, index: 1)
        e.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        e.endEncoding()
        return true
    }

    /// The names are those in `Glass`, where the comments are.
    private static let shader = """
        #include <metal_stdlib>
        using namespace metal;
        struct Piece { float2 a, b; float ra, rb; uint owner, unused; };
        struct Pane { float2 middle, half_; float corner, unused; };
        struct Facts { float2 origin, cell; float scale, web, tint, alpha; uint width, height, across, panes, edge, solid, contrast, dark; };

        static void join(thread float2 &p, float d, float r, float k) {
            if (d - p.x >= k) return;
            if (p.x - d >= k) { p = float2(d, r); return; }
            float e = max(k - abs(p.x - d), 0.0) / k, t = saturate(0.5 + 0.5 * (p.x - d) / k);
            p = float2(min(p.x, d) - e * e * k * 0.25, p.y + (r - p.y) * t);
        }
        static void finish(thread float2 &p, float2 best) { join(p, best.x, clamp(best.y, 0.8, 7.0), min(7.0, 1.2 + 1.6 * best.y)); }

        kernel void measure(constant Facts &f [[buffer(0)]], const device Piece *pieces [[buffer(1)]], const device uint *starts [[buffer(2)]], const device uint *list [[buffer(3)]],
                            const device Pane *panes [[buffer(4)]], texture2d<float, access::write> distance [[texture(0)]], texture2d<float, access::write> pane [[texture(1)]],
                            uint2 at [[thread_position_in_grid]]) {
            if (at.x >= f.width || at.y >= f.height) return;
            float2 p = f.origin + (float2(at) + 0.5) / f.scale, s = float2(1e3, 1), best = float2(1e9, 0);
            float near = 1e3;
            uint tile = at.y / \(tile) * f.across + at.x / \(tile), owner = ~0u;
            for (uint i = starts[tile]; i < starts[tile + 1]; i++) {
                Piece q = pieces[list[i]];
                if (q.owner != owner) { if (best.x < 1e9) finish(s, best); best = float2(1e9, 0); owner = q.owner; }
                float reach = max(q.ra, q.rb) + 9;
                if (any(p < min(q.a, q.b) - reach) || any(p > max(q.a, q.b) + reach)) continue;
                float2 ab = q.b - q.a;
                float u = saturate(dot(p - q.a, ab) / max(1e-6, dot(ab, ab))), r = q.ra + (q.rb - q.ra) * u, d = length(p - q.a - ab * u) - r;
                if (d < best.x) best = float2(d, r);
            }
            if (best.x < 1e9) finish(s, best);
            if (f.cell.x > 0) {
                float2 q = p / f.cell, g = p / (f.cell * f.cell);
                float l = length(q), d = l < 0.01 ? -min(f.cell.x, f.cell.y) : l * (l - 1) / max(1e-4, length(g));
                join(s, d, min(f.cell.y * 0.75, f.edge ? 8.0 : 15.0), f.web);
            }
            for (uint i = 0; i < f.panes; i++) {
                float2 o = abs(p - panes[i].middle) - panes[i].half_;
                float d = length(max(o, 0)) + min(max(o.x, o.y), 0.0) - panes[i].corner;
                near = min(near, d);
                join(s, d, 6, 9);
            }
            if (f.edge && p.y < 13 && s.x < 12) join(s, p.y + 1.5, max(1.0, s.y), 7);
            distance.write(float4(s, 0, 0), at); pane.write(float4(near), at);
        }

        vertex float4 whole(uint i [[vertex_id]]) { return float4(i == 1 ? 3 : -1, i == 2 ? 3 : -1, 0, 1); }

        static void over(thread float4 &c, float3 q, float k) { k = saturate(k); c = c * (1 - k) + float4(q * k, k); }
        static void add(thread float4 &c, float3 q, float k) { c.a = min(1.0, c.a + k * 0.55); c.rgb = min(c.rgb + q * k, 1); c.a = max(c.a, max3(c.r, c.g, c.b)); }

        fragment float4 shade(float4 where [[position]], constant Facts &f [[buffer(0)]], texture2d<float> distance [[texture(0)]], texture2d<float> pane [[texture(1)]]) {
            uint2 at = uint2(where.xy), most = uint2(f.width, f.height) - 1;
            float2 p = distance.read(at).xy;
            if (p.x >= 12) return 0;
            const float3 hue = float3(0.74, 0.84, 1), night = float3(0.02, 0.04, 0.14), white = 1, sun = float3(-0.42, -0.72, 0.55), low = float3(0.35, 0.86, 0.38);
            float3 frost = f.dark ? float3(0.15, 0.16, 0.2) : float3(0.95, 0.96, 0.98);
            float4 c = 0;
            if (p.x > -1) over(c, night, 0.34 * exp(-max(0.0, p.x) / 1.5) * min(1.0, 0.35 + p.y * 0.4));
            float cover = saturate(0.5 - p.x * f.scale);
            if (cover > 0) {
                float2 g = float2(distance.read(uint2(min(at.x + 1, most.x), at.y)).x - distance.read(uint2(at.x > 0 ? at.x - 1 : 0, at.y)).x,
                                  distance.read(uint2(at.x, min(at.y + 1, most.y))).x - distance.read(uint2(at.x, at.y > 0 ? at.y - 1 : 0)).x);
                g /= max(1e-4, length(g));
                float t = saturate(1 + p.x / p.y), z = sqrt(1 - t * t), near = pane.read(at).x, middle = saturate(1 + (near + 2) / 5);
                float3 n = float3(g * t, z);
                float4 was = c;
                c = 0;
                if (f.solid) {
                    over(c, frost * 0.85 + hue * 0.15, 0.96 * middle);
                } else {
                    over(c, frost, f.tint * 0.7 * middle);
                    over(c, hue * 0.7 + night * 0.3, 0.07 * middle);
                    over(c, night, 0.26 * min(1.0, 5 / p.y) * max(0.0, 1 - abs(t - 0.72) / 0.3) * (0.55 + 0.45 * max(0.0, n.y)));
                }
                if (near > 0 && near < 30) over(c, white * 0.8, 0.2 * exp(-near / 7));
                add(c, hue * 0.6 + white * 0.4, 0.24 * pow(max(0.0, dot(n, low)), 5));
                over(c, hue * 0.35 + white * 0.65, pow(t, 5) * (0.3 + 0.38 * max(0.0, -n.y) + 0.24 * max(0.0, n.y)));
                if (f.contrast) over(c, f.dark ? white : night, saturate(1.6 + p.x));
                float l = max(0.0, dot(n, sun));
                add(c, white, 0.85 * pow(l, 38) + 0.16 * pow(l, 7));
                float thin = saturate((1.7 - p.y) / 0.8);
                if (thin > 0 && !f.solid) c = c * (1 - thin) + float4((hue * 0.45 + white * 0.55) * 0.42, 0.42) * thin;
                c = c * cover + was * (1 - cover);
            }
            c.rgb = min(c.rgb, c.a);
            return c * f.alpha;
        }
        """
}
