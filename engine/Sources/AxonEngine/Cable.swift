import Foundation

/// The other end of a VM's network cable when the VM may have no network. It hands out an address, because a guest without one
/// spends minutes of its start waiting, and Macs ignore proxy settings. Every other packet is dropped.
enum Cable {
    // Addresses reserved for documentation. They exist nowhere.
    static let guest: [UInt8] = [192, 0, 2, 2], router: [UInt8] = [192, 0, 2, 1], mac: [UInt8] = [0x02, 0x61, 0x78, 0x6F, 0x6E, 0x01]

    /// The guest's end, to give to its VM. Answers until that end is closed.
    static func plug() throws -> (guest: FileHandle, ours: FileHandle) {
        var ends: [Int32] = [0, 0]
        guard socketpair(AF_UNIX, SOCK_DGRAM, 0, &ends) == 0 else { throw AxonError("Could not cut the sandbox off from the network.") }
        for e in ends {
            var send: Int32 = 128 << 10, receive: Int32 = 512 << 10, one: Int32 = 1
            setsockopt(e, SOL_SOCKET, SO_SNDBUF, &send, 4); setsockopt(e, SOL_SOCKET, SO_RCVBUF, &receive, 4); setsockopt(e, SOL_SOCKET, SO_NOSIGPIPE, &one, 4)
            _ = fcntl(e, F_SETFD, FD_CLOEXEC)
        }
        let ours = FileHandle(fileDescriptor: ends[0], closeOnDealloc: true)
        ours.readabilityHandler = { h in
            var frame = [UInt8](repeating: 0, count: 65_536)
            let n = recv(h.fileDescriptor, &frame, frame.count, MSG_DONTWAIT)
            if n == 0 || n < 0 && ![EAGAIN, EINTR].contains(errno) { h.readabilityHandler = nil; return }
            if n > 0, let a = answer(Array(frame[..<n])) { _ = send(h.fileDescriptor, a, a.count, MSG_DONTWAIT) }
        }
        return (FileHandle(fileDescriptor: ends[1], closeOnDealloc: true), ours)
    }

    static func answer(_ f: [UInt8]) -> [UInt8]? {
        guard f.count >= 42 else { return nil }
        let from = Array(f[6..<12])
        // Who has the router's address?
        if f[12] == 8, f[13] == 6 {
            guard f[20] == 0, f[21] == 1, Array(f[38..<42]) == router else { return nil }
            return from + mac + [8, 6, 0, 1, 8, 0, 6, 4, 0, 2] + mac + router + f[22..<32]
        }
        // DHCP: IPv4, UDP, to port 67.
        guard f[12] == 8, f[13] == 0, f[14] >> 4 == 4, f[23] == 17, case let udp = 14 + Int(f[14] & 15) * 4, f.count >= udp + 8 + 240, f[udp + 2] == 0, f[udp + 3] == 67 else { return nil }
        let q = Array(f[(udp + 8)...])
        guard q[0] == 1, Array(q[236..<240]) == [99, 130, 83, 99] else { return nil }
        var i = 240, kind: UInt8 = 0
        while i + 1 < q.count, q[i] != 255 {
            if q[i] == 0 { i += 1; continue }
            if q[i] == 53, i + 2 < q.count { kind = q[i + 2] }
            i += 2 + Int(q[i + 1])
        }
        guard let reply: UInt8 = [1: 2, 3: 5][kind] else { return nil } // discover: offer, request: acknowledge
        var b: [UInt8] = [2, 1, 6, 0] + q[4..<8] + [0, 0] + q[10..<12] + [0, 0, 0, 0] + guest + router + [0, 0, 0, 0] + q[28..<44]
        b += [UInt8](repeating: 0, count: 192) + [99, 130, 83, 99]
        b += [53, 1, reply, 54, 4] + router + [51, 4, 0, 1, 0x51, 0x80, 1, 4, 255, 255, 255, 0, 3, 4] + router + [255]
        let u = [0, 67, 0, 68] + two(b.count + 8) + [0, 0] + b
        var ip: [UInt8] = [0x45, 0] + two(u.count + 20) + [0, 0, 0, 0, 64, 17, 0, 0] + router + [255, 255, 255, 255]
        var sum = stride(from: 0, to: 20, by: 2).reduce(0) { $0 + Int(ip[$1]) << 8 + Int(ip[$1 + 1]) }
        while sum > 0xFFFF { sum = sum & 0xFFFF + sum >> 16 }
        ip.replaceSubrange(10..<12, with: two(~sum & 0xFFFF))
        return from + mac + [8, 0] + ip + u
    }
    private static func two(_ n: Int) -> [UInt8] { [UInt8(n >> 8), UInt8(n & 0xFF)] }
}
