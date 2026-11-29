import Foundation
import Darwin

enum NetworkUtils {
    static func localLanIPs() -> [String] {
        var preferred: [String] = []
        var others: [String] = []

        var ifaddrPtr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddrPtr) == 0, let firstAddr = ifaddrPtr else {
            return []
        }
        defer { freeifaddrs(ifaddrPtr) }

        var ptr: UnsafeMutablePointer<ifaddrs>? = firstAddr
        while let current = ptr {
            let interface = current.pointee
            let flags = Int32(interface.ifa_flags)
            let isUp = (flags & (IFF_UP | IFF_RUNNING)) == (IFF_UP | IFF_RUNNING)
            let isLoopback = (flags & IFF_LOOPBACK) != 0

            if isUp && !isLoopback, let addr = interface.ifa_addr, addr.pointee.sa_family == UInt8(AF_INET) {
                var hostname = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                let res = getnameinfo(
                    addr,
                    socklen_t(addr.pointee.sa_len),
                    &hostname,
                    socklen_t(hostname.count),
                    nil,
                    0,
                    NI_NUMERICHOST
                )
                if res == 0 {
                    let ip = String(cString: hostname)
                    let name = String(cString: interface.ifa_name).lowercased()
                    if !ip.hasPrefix("127.") && !ip.hasPrefix("169.254.") {
                        if name == "en0" || name.hasPrefix("en") {
                            if !preferred.contains(ip) { preferred.append(ip) }
                        } else if !name.hasPrefix("pdp_ip") && !name.hasPrefix("lo") {
                            if !others.contains(ip) { others.append(ip) }
                        }
                    }
                }
            }
            ptr = interface.ifa_next
        }

        return preferred + others
    }
}
