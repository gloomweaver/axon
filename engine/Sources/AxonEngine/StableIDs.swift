import Foundation

/// Gives elements from a driver without lasting ids the same id in every reading. An id is never given to a second element.
struct StableIDs {
    struct Seen: Equatable { var window: Int, role: String, label: String, name: String, frame: String }
    private struct Key: Hashable { var window: Int, role: String, label: String, name: String }
    private var last: [Key: [(id: Int, frame: String)]] = [:]
    private var next = 1

    /// An element that nothing else resembles is recognized anywhere in its window. Lookalikes, such as one Delete button
    /// per row, are recognized only while there are as many as before, each in its place. Otherwise all of them get new ids.
    mutating func assign(_ seen: [Seen]) -> [Int] {
        var groups: [Key: [Int]] = [:]
        for (i, e) in seen.enumerated() { groups[Key(window: e.window, role: e.role, label: e.label, name: e.name), default: []].append(i) }
        var ids = Array(repeating: 0, count: seen.count), now: [Key: [(id: Int, frame: String)]] = [:]
        for (key, places) in groups.sorted(by: { $0.value[0] < $1.value[0] }) {
            let old = last[key] ?? [], frames = places.map { seen[$0].frame }
            let same = old.count == places.count && (places.count == 1 || old.map(\.frame) == frames && Set(frames).count == frames.count)
            for (n, i) in places.enumerated() {
                if same { ids[i] = old[n].id } else { ids[i] = next; next += 1 }
                now[key, default: []].append((ids[i], seen[i].frame))
            }
        }
        last = now
        return ids
    }
}
