import AxonDaemonCore
import Darwin
import Foundation

/// Runs one JavaScript program that a model wrote, in a process of its own that can do nothing but compute.
/// macOS keeps it away from files, network and other programs. It reaches a window only by asking, and `answer` decides.
final class ProgramRun: @unchecked Sendable {
    /// idle is how long a program may only look, wait or compute.
    struct Limits { var seconds = 600.0, idle = 60.0, bytes: UInt64 = 2 << 30 }
    struct Result { var value = "", log = "", error: String?, colors = ""
        /// How often the program used each function, and the seconds that took.
        var spent: [String: (calls: Int, seconds: Double)] = [:]
        var slowest: String { spent.filter { $0.value.seconds > 0.2 }.sorted { $0.value.seconds > $1.value.seconds }.prefix(3).map { "\($0.key)() \(String(format: "%.1f", $0.value.seconds)) s in \($0.value.calls) calls" }.joined(separator: ", ") }
    }
    typealias Answer = @MainActor (String, JSON) async throws -> JSON

    static let jsc = "/System/Library/Frameworks/JavaScriptCore.framework/Versions/A/Helpers/jsc"
    static let sandbox = """
        (version 1)(deny default)(import "dyld-support.sb")
        (allow process-exec* (regex #"/JavaScriptCore\\.framework/Versions/A/Helpers/jsc$"))
        (allow file-read* (literal "/") (literal "/dev/random") (literal "/dev/urandom") (subpath "/usr/lib") (subpath "/System/Library")
          (subpath "/System/Cryptexes/OS") (subpath "/System/Volumes/Preboot/Cryptexes/OS") (subpath "/usr/share/icu") (subpath "/usr/share/zoneinfo") (subpath "/private/var/db/timezone"))
        (allow file-read* (literal "/dev/fd/2"))
        (allow file-read-metadata)(allow sysctl-read)
        """
    /// The compiler of jsc makes pixel loops about 20 times faster. Its last stage and WebAssembly add little here, and are more code to attack.
    /// They are set when the process starts, so a program cannot change them.
    static let options = ["--useFTLJIT=false", "--useWasm=false"]
    /// What a program can use. Everything else in it is plain JavaScript.
    static let prelude = #"""
        (() => {
          const read = readline, write = print, file = readFile, big = o => typeof o === "string" ? o : JSON.stringify(o, (k, v) => ArrayBuffer.isView(v) ? `${v.length} numbers` : v);
          // The line of an error from here would not be a line of the program.
          const bad = text => Object.assign(new Error(text), { own: true });
          const ask = (call, args = {}) => { write(JSON.stringify({ call, args })); const r = JSON.parse(read()); if (r.error) throw bad(r.error); return r; };
          // The newest picture. As a line of input it would take 50 ms, because jsc reads those letter by letter.
          const unpack = size => {
            const b = file("/dev/fd/2", "binary"), from = new Uint32Array(b.buffer, 0, b.length >> 2), to = new Uint32Array(size);
            for (let i = 0, o = 0; i < from.length;) { const n = from[i] & 0x7fffffff; if (from[i++] >>> 31) { to.set(from.subarray(i, i + n), o); i += n; } else to.fill(from[i++], o, o + n); o += n; }
            return new Uint8Array(to.buffer);
          };
          const start = JSON.parse(read());
          const parsed = s => { try { return JSON.parse(s); } catch { return s === "" ? null : s; } };
          const at = (...p) => p.map(Number), seen = [];
          // Places are numbers, or what find() and ui() returned, which then means the middle of it.
          const points = (name, p) => { const n = at(...p.flatMap(o => o === null || o === undefined ? [NaN] : typeof o === "object" ? [o.x + (o.width ?? 0) / 2, o.y + (o.height ?? 0) / 2] : [o])); if (n.length < 2 || n.some(isNaN)) throw bad(`${name}(${p.map(o => typeof o === "object" ? big(o) : o).join(", ")}): a position is missing or not a number${p.some(o => o && typeof o === "object") ? ". Take the element itself from ui().elements, or what find() returned" : ""}`); return n; };
          const near = (d, i, c, t) => Math.abs(d[i] - c[0]) <= t && Math.abs(d[i + 1] - c[1]) <= t && Math.abs(d[i + 2] - c[2]) <= t;
          const whole = p => ({ x: p.x ?? 0, y: p.y ?? 0, width: p.width, height: p.height });
          // Without this a wrong argument would look like a window with nothing in it.
          const picture = (what, p) => { if (!(p?.width > 0 && p.height > 0 && p.data?.length === p.width * p.height * 4)) throw bad(`${what} needs what screen() returns, not only its data`); return p; };
          const api = {
            screen() { const r = ask("screen"); const data = unpack(r.width * r.height);
              return { width: r.width, height: r.height, data, at(x, y) { const i = (Math.round(y) * r.width + Math.round(x)) * 4; const c = [data[i], data[i + 1], data[i + 2]]; seen.push([x, y, ...c]); if (seen.length > 5) seen.shift(); return c; } }; },
            // Squares of 8 pixels that differ, joined to boxes when they touch.
            changes(a, b, least = 40) {
              const n = 8, w = Math.ceil(a.width / n), h = Math.ceil(a.height / n), hit = new Uint8Array(w * h), out = [];
              if (a.width !== b.width || a.height !== b.height) throw bad("The two pictures differ in size.");
              for (let y = 0, i = 0; y < a.height; y++) for (let x = 0; x < a.width; x++, i += 4)
                if (Math.abs(a.data[i] - b.data[i]) + Math.abs(a.data[i + 1] - b.data[i + 1]) + Math.abs(a.data[i + 2] - b.data[i + 2]) > least) hit[(y >> 3) * w + (x >> 3)] = 1;
              for (let c = 0; c < hit.length; c++) if (hit[c]) {
                let l = w, t = h, r = 0, d = 0; const next = [c]; hit[c] = 0;
                while (next.length) { const p = next.pop(), x = p % w, y = (p - x) / w; l = Math.min(l, x); r = Math.max(r, x); t = Math.min(t, y); d = Math.max(d, y);
                  for (let v = Math.max(0, y - 1); v <= Math.min(h - 1, y + 1); v++) for (let u = Math.max(0, x - 1); u <= Math.min(w - 1, x + 1); u++) if (hit[v * w + u]) { hit[v * w + u] = 0; next.push(v * w + u); } }
                out.push({ x: l * n, y: t * n, width: Math.min(a.width, (r + 1) * n) - l * n, height: Math.min(a.height, (d + 1) * n) - t * n });
              }
              return out.sort((p, q) => q.width * q.height - p.width * p.height);
            },
            // Connected pixels that are not background, each as its box, its number of pixels, and has(x, y).
            objects(p, { background, tolerance = 40, least = 50 } = {}) {
              const { x: X, y: Y, width: w, height: h } = whole(picture("objects(picture)", p)), d = p.data, id = new Int32Array(w * h), out = [], stack = new Int32Array(w * h);
              let back = background;
              if (back === undefined) { const n = new Map(); let best = 0; for (let i = 0; i < d.length; i += 4) { const k = (d[i] >> 4) << 8 | (d[i + 1] >> 4) << 4 | d[i + 2] >> 4, c = (n.get(k) ?? 0) + 1; n.set(k, c); if (c > best) { best = c; back = [d[i], d[i + 1], d[i + 2]]; } } }
              const empty = typeof back === "function" ? i => back(d[i], d[i + 1], d[i + 2]) : i => near(d, i, back, tolerance);
              for (let i = 0; i < id.length; i++) id[i] = empty(i * 4) ? -1 : 0;
              let next = 0;
              for (let s = 0; s < id.length; s++) if (id[s] === 0) {
                const me = ++next; let top = 0, size = 0, l = w, t = h, r = 0, b = 0; stack[top++] = s; id[s] = me;
                while (top) {
                  const q = stack[--top], x = q % w, y = (q - x) / w; size++;
                  if (x < l) l = x; if (x > r) r = x; if (y < t) t = y; if (y > b) b = y;
                  if (x > 0 && id[q - 1] === 0) { id[q - 1] = me; stack[top++] = q - 1; } if (x < w - 1 && id[q + 1] === 0) { id[q + 1] = me; stack[top++] = q + 1; }
                  if (y > 0 && id[q - w] === 0) { id[q - w] = me; stack[top++] = q - w; } if (y < h - 1 && id[q + w] === 0) { id[q + w] = me; stack[top++] = q + w; }
                }
                if (size >= least) out.push({ x: X + l, y: Y + t, width: r - l + 1, height: b - t + 1, size, has: (u, v) => { u = Math.round(u) - X; v = Math.round(v) - Y; return u >= 0 && v >= 0 && u < w && v < h && id[v * w + u] === me; } });
              }
              return out.sort((a, b) => b.size - a.size);
            },
            // Mean difference of color, 0 to 255, of two parts of pictures, which may differ in size. Only where a.has says so.
            compare(p, a, q, b, samples = 24) {
              const P = whole(picture("compare(pictureA, boxA, pictureB, boxB)", p)), Q = whole(picture("compare(pictureA, boxA, pictureB, boxB)", q)); for (const o of [a, b]) if (![o?.x, o?.y, o?.width, o?.height].every(Number.isFinite)) throw bad("compare(pictureA, boxA, pictureB, boxB): a box is {x, y, width, height} with numbers"); let sum = 0, n = 0;
              for (let v = 0; v < samples; v++) for (let u = 0; u < samples; u++) {
                const x = a.x + (u + .5) * a.width / samples, y = a.y + (v + .5) * a.height / samples;
                if (a.has && !a.has(x, y)) continue;
                const i = (Math.floor(y - P.y) * P.width + Math.floor(x - P.x)) * 4, e = Math.floor(b.x - Q.x + (u + .5) * b.width / samples), f = Math.floor(b.y - Q.y + (v + .5) * b.height / samples);
                if (e < 0 || f < 0 || e >= Q.width || f >= Q.height || !(i >= 0 && i < p.data.length)) continue;
                const j = (f * Q.width + e) * 4; sum += Math.abs(p.data[i] - q.data[j]) + Math.abs(p.data[i + 1] - q.data[j + 1]) + Math.abs(p.data[i + 2] - q.data[j + 2]); n++;
              }
              return n < samples ? 255 : sum / n / 3;
            },
            // The engine sends only what changed. Here it is put together to the whole area again.
            watch({ fps = 30, area = [], form = "whole" } = {}) {
              const [X, Y, W, H] = ask("watch", { fps: Math.round(Number(fps)), area: Array.isArray(area) ? area.map(Number) : at(area.x, area.y, area.width, area.height) }).area, all = new Uint8Array(W * H * 4);
              const cut = (x, y, width, height, changed) => {
                let data = all;
                if (width !== W || height !== H) { data = new Uint8Array(width * height * 4); for (let r = 0; r < height; r++) data.set(all.subarray(((y + r) * W + x) * 4, ((y + r) * W + x + width) * 4), r * width * 4); }
                return { x: X + x, y: Y + y, width, height, data, changed, at(u, v) { const i = ((Math.round(v) - Y - y) * width + Math.round(u) - X - x) * 4; if (u < X || v < Y || u >= X + W || v >= Y + H) throw bad(`at(${u}, ${v}) is outside the area of the stream, which goes from ${X}, ${Y} to ${X + W}, ${Y + H}. Positions count from the corner of the window.`); if (u < X + x || v < Y + y || u >= X + x + width || v >= Y + y + height) return [NaN, NaN, NaN]; const c = [data[i], data[i + 1], data[i + 2]]; seen.push([u, v, ...c]); if (seen.length > 5) seen.shift(); return c; } };
              };
              const w = {
                next(ms = 5000) {
                  const f = ask("frame", { wait_ms: Number(ms) });
                  if (!f.width) return null;
                  const part = unpack(f.width * f.height);
                  for (let r = 0; r < f.height; r++) all.set(part.subarray(r * f.width * 4, (r + 1) * f.width * 4), ((f.y + r) * W + f.x) * 4);
                  const changed = { x: X + f.x, y: Y + f.y, width: f.width, height: f.height };
                  return form === "changes" ? cut(f.x, f.y, f.width, f.height, changed) : cut(0, 0, W, H, changed);
                },
                stop() { ask("watch", { fps: 0, area: [] }); },
              };
              w.first = w.next();
              return w;
            },
            ui() { return ask("ui"); },
            find(what, x, y, width, height) { return ask("find", { what: String(what), rect: x === undefined ? [] : at(x, y, width, height) }).box ?? null; },
            click(...p) { if (p.length === 1 && p[0]?.id !== undefined) ask("tap", { id: p[0].id }); else ask("mouse", { points: [points("click", p).slice(0, 2)] }); },
            drag(...p) { const [x1, y1, x2, y2, ms = 150] = points("drag", p); ask("mouse", { points: [[x1, y1], [x2, y2]], ms }); },
            scroll(...p) { const [x, y, dy] = points("scroll", p); ask("mouse", { points: [[x, y]], scroll: Math.round(dy) }); },
            fill(element, text) { if (element?.id === undefined) throw bad("fill(element, text) needs an element from ui()"); ask("fill", { id: element.id, text: String(text) }); },
            // Tells the engine first, so that a program that waits is not taken for one that hangs.
            waitFor(ready, ms = 60000) {
              const end = Date.now() + Number(ms); let r;
              for (ask("wait", { ms: Number(ms) }); !(r = ready());) { if (Date.now() > end) { r = null; break; } api.sleep(200); }
              if (typeof r?.then === "function") throw bad("waitFor(ready, ms): ready must be a plain function, without async");
              ask("wait", { ms: 0 }); return r;
            },
            press(keys) { ask("press", { keys: String(keys) }); },
            hold(keys, ms) { ask("hold", { keys: String(keys), ms: Math.max(20, Math.min(5000, Math.round(Number(ms) || 300))) }); },
            type(text) { ask("type", { text: String(text) }); },
            sleep(ms) { ask("sleep", { ms: Number(ms) }); },
            show(x, y, width, height) { ask("show", { rect: at(x, y, width, height) }); },
            ask(question, { answers, about, area } = {}) {
              const a = Array.isArray(area) ? area : area ? [area.x, area.y, area.width, area.height] : [];
              return ask("ask", { question: String(question), ...(answers === undefined ? {} : { answers: answers === Number ? "number" : answers === String ? "text" : answers }), ...(about === undefined || about === null ? {} : { about: String(about) }), rect: at(...a) }).answer ?? null;
            },
            answer(value) { ask("answer", { value: big(value) }); },
            log(...a) { ask("log", { text: a.map(big).join(" ") }); },
          };
          for (const k of ["readline", "print", "readFile", "writeFile", "load", "run", "quit"]) globalThis[k] = undefined;
          Object.assign(globalThis, api, { window: globalThis, setTimeout(f, ms = 0) { api.sleep(ms); f(); }, goal: start.goal, last: parsed(start.last), console: { log: api.log, warn: api.log, error: api.log } });
          const read5 = () => seen.map(([x, y, ...c]) => `at(${x}, ${y}) was [${c}]`).join("; ");
          const hidden = e => { const n = (/'(\w+)' before init/.exec(e) ?? /TypeError: (\w+) is not a function/.exec(e))?.[1]; return n in api ? `. The program has a variable named ${n}, which hides the function ${n}(). Give the variable another name` : ""; };
          const fail = e => write(JSON.stringify({ call: "end", args: { colors: read5(), error: e && e.stack !== undefined ? `${e}${e.own ? "" : ` (line ${e.line ?? "?"})`}${hidden(e)}` : String(e) } }));
          // Models forget to await their own functions, and an error in one would go unnoticed.
          let waits = start.code;
          // const ui = ui() is a common slip: the variable hides the function. The calls then use another name of the function.
          for (const k in api) if (new RegExp(`(?:const|let|var)\\s+${k}\\s*(?:;|=(?!\\s*(?:async\\b|function\\b|\\(|\\w+\\s*=>)))`).test(waits)) { globalThis["$" + k] = api[k]; waits = waits.replace(new RegExp(`(?<![.\\w$])${k}(?=\\()`, "g"), "$$" + k); }
          for (const m of waits.matchAll(/async function (\w+)|(?:const|let) (\w+) = async/g)) waits = waits.replace(new RegExp(`(^\\s*|[;}]\\s*)(?=${m[1] ?? m[2]}\\()`, "gm"), "$1await ");
          const compile = code => (0, eval)(`(async () => {${code}\n})\n//# sourceURL=program.js`);
          try {
            let program;
            try { program = compile(waits); } catch { program = compile(start.code); }
            program().then(v => write(JSON.stringify({ call: "end", args: { colors: read5(), value: v === undefined ? "" : big(v) } })), fail);
          } catch (e) { fail(e); }
        })()
        """#

    private let process = Process(), input = Pipe(), output = Pipe()
    /// Pictures for the program are in a file without a name, which it has as its standard error and can only read.
    private let picture: FileHandle, pictureToRead: FileHandle

    private init() throws {
        var name = Array(FileManager.default.temporaryDirectory.appendingPathComponent("axon.XXXXXX").path.utf8CString)
        let write = mkstemp(&name)
        guard write >= 0 else { throw AxonError("The program could not start: there is no room for its pictures.") }
        let read = open(name, O_RDONLY | O_CLOEXEC)
        unlink(name)
        guard read >= 0 else {
            close(write)
            throw AxonError("The program could not start: there is no room for its pictures.")
        }
        _ = fcntl(write, F_SETFD, FD_CLOEXEC)
        picture = FileHandle(fileDescriptor: write, closeOnDealloc: true); pictureToRead = FileHandle(fileDescriptor: read, closeOnDealloc: true)
    }

    /// Returns what the program logged and how it ended. Only cancelling the task makes this throw.
    static func run(_ code: String, goal: String, last: String = "", limits: Limits = Limits(), answer: @escaping Answer) async throws -> Result {
        try await ProgramRun().run(["code": code, "goal": goal, "last": last], limits, answer)
    }

    private func run(_ start: JSON, _ limits: Limits, _ answer: @escaping Answer) async throws -> Result {
        process.executableURL = URL(fileURLWithPath: "/usr/bin/sandbox-exec")
        process.arguments = ["-p", Self.sandbox, Self.jsc] + Self.options + ["-e", Self.prelude]
        process.environment = [:]
        process.currentDirectoryURL = URL(fileURLWithPath: "/")
        process.standardInput = input; process.standardOutput = output; process.standardError = pictureToRead
        _ = fcntl(input.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
        try process.run()
        defer { stop() }
        try send(start)

        let lines = AsyncStream<String> { k in
            Thread.detachNewThread { [output] in
                var pending = Data()
                while case let d = output.fileHandleForReading.availableData, !d.isEmpty, pending.count < 4 << 20 {
                    pending.append(d)
                    while let nl = pending.firstIndex(of: 0x0A) {
                        k.yield(String(decoding: pending[pending.startIndex..<nl], as: UTF8.self))
                        pending = Data(pending[(nl + 1)...])
                    }
                }
                k.finish()
            }
        }
        // The program itself may never ask for anything again, so its limits are watched from outside.
        let broke = Broke(), pid = process.processIdentifier
        let watch = Task.detached { [self] in
            let end = Date(timeIntervalSinceNow: limits.seconds)
            while !Task.isCancelled, process.isRunning {
                if -broke.acted.timeIntervalSinceNow > limits.idle { broke.why = "The program was stopped because it did not click, drag or type for \(Int(limits.idle)) seconds."; stop() }
                if Date() > end { broke.why = "The program was stopped after \(Int(limits.seconds)) seconds."; stop() }
                if Self.memory(pid) > limits.bytes { broke.why = "The program was stopped because it used more than \(limits.bytes >> 20) MB of memory."; stop() }
                try? await Task.sleep(for: .milliseconds(20))
            }
        }
        defer { watch.cancel() }

        var result = Result(), ended = false
        return try await withTaskCancellationHandler {
            for await line in lines {
                try Task.checkCancellation()
                guard let m = (try? JSONSerialization.jsonObject(with: Data(line.utf8))) as? JSON, let call = m["call"] as? String else { continue }
                let args = m["args"] as? JSON ?? [:]
                let begin = Date()
                defer { let old = result.spent[call] ?? (0, 0); result.spent[call] = (old.calls + 1, old.seconds - begin.timeIntervalSinceNow) }
                switch call {
                case "end":
                    result.value = String((args["value"] as? String ?? "").prefix(200_000)); result.error = result.error ?? args["error"] as? String; ended = true
                    result.colors = String((args["colors"] as? String ?? "").prefix(500))
                    // Not over yet: a function that was called without await may still be at work.
                case "log":
                    if result.log.count < 6000 { result.log += String((args["text"] as? String ?? "").prefix(3000)) + "\n" }
                    try? send([:])
                case "sleep":
                    try await Task.sleep(for: .milliseconds(max(0, min(60_000, (args["ms"] as? NSNumber)?.doubleValue ?? 0))))
                    try? send([:])
                case "wait":
                    broke.acted = Date(timeIntervalSinceNow: max(0, min(300_000, (args["ms"] as? NSNumber)?.doubleValue ?? 0)) / 1000)
                    try? send([:])
                default:
                    // The person may be asked first, and that takes as long as it takes.
                    let acts = Self.actions.contains(call) || call == "ask"
                    if acts { broke.acted = .distantFuture }
                    defer { if acts { broke.acted = Date() } }
                    var reply: JSON
                    do { reply = try await answer(call, args) } catch {
                        try Task.checkCancellation()
                        reply = ["error": error.localizedDescription]
                    }
                    try? send(reply)
                }
            }
            try Task.checkCancellation()
            if let why = broke.why { result.error = why } else if !ended { result.error = "The program ended without a result." }
            return result
        } onCancel: {
            stop()
        }
    }

    static func packed(_ image: String?) -> Data { image.flatMap(Self.data).map(Runs.pack) ?? Data() }
    /// Data(base64Encoded:) takes 60 times as long with a string from JSONSerialization.
    private static func data(_ base64: String) -> Data? { base64.data(using: .ascii).flatMap { Data(base64Encoded: $0) } }

    static let actions: Set<String> = ["mouse", "tap", "fill", "press", "hold", "type"]
    private final class Broke: @unchecked Sendable { var why: String?, acted = Date() }
    /// data is a packed picture, as bytes or in base64.
    private func send(_ o: JSON) throws {
        var o = o
        if let d = o.removeValue(forKey: "data"), let d = d as? Data ?? (d as? String).flatMap(Self.data) {
            try picture.truncate(atOffset: 0)
            try picture.seek(toOffset: 0)
            try picture.write(contentsOf: d)
        }
        try input.fileHandleForWriting.write(contentsOf: try JSONSerialization.data(withJSONObject: o) + [0x0A])
    }
    private func stop() { if process.isRunning { kill(process.processIdentifier, SIGKILL) } }
    private static func memory(_ pid: pid_t) -> UInt64 {
        var u = rusage_info_v4()
        let ok = withUnsafeMutablePointer(to: &u) { $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(pid, RUSAGE_INFO_V4, $0) } }
        return ok == 0 ? u.ri_phys_footprint : 0
    }
}
