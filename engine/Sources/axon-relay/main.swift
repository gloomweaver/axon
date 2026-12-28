// axon-relay VSOCK-PORT TCP-PORT   passes connections from the Mac on to a port of this guest.
import Darwin
import Foundation

let args = CommandLine.arguments.dropFirst().compactMap { UInt32($0) }
guard args.count == 2, let port = UInt16(exactly: args[1]) else { fputs("usage: axon-relay VSOCK-PORT TCP-PORT\n", stderr); exit(2) }
signal(SIGPIPE, SIG_IGN)

func connected<A>(_ call: (Int32, UnsafePointer<sockaddr>, socklen_t) -> Int32, _ fd: Int32, _ address: A) -> Bool {
    withUnsafePointer(to: address) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { call(fd, $0, socklen_t(MemoryLayout<A>.size)) } } == 0
}
func copy(_ from: Int32, _ to: Int32) {
    var buf = [UInt8](repeating: 0, count: 65_536)
    while case let n = read(from, &buf, buf.count), n > 0 {
        var sent = 0
        while sent < n {
            let w = buf.withUnsafeBytes { write(to, $0.baseAddress! + sent, n - sent) }
            if w <= 0 { return }
            sent += w
        }
    }
    shutdown(to, SHUT_WR)
}

let listener = socket(AF_VSOCK, SOCK_STREAM, 0)
var here = sockaddr_vm()
here.svm_len = UInt8(MemoryLayout<sockaddr_vm>.size); here.svm_family = sa_family_t(AF_VSOCK); here.svm_port = args[0]; here.svm_cid = UInt32.max
guard connected(bind, listener, here), listen(listener, 16) == 0 else { perror("axon-relay"); exit(1) }
while true {
    let c = accept(listener, nil, nil)
    if c < 0 { usleep(10_000); continue }
    Thread.detachNewThread {
        let s = socket(AF_INET, SOCK_STREAM, 0)
        var to = sockaddr_in()
        to.sin_len = UInt8(MemoryLayout<sockaddr_in>.size); to.sin_family = sa_family_t(AF_INET); to.sin_port = port.bigEndian; to.sin_addr.s_addr = inet_addr("127.0.0.1")
        if connected(connect, s, to) {
            let done = DispatchGroup()
            DispatchQueue.global().async(group: done) { copy(c, s) }
            copy(s, c)
            done.wait()
        }
        close(s); close(c)
    }
}
