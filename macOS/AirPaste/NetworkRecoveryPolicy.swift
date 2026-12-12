import Foundation
import Network

#if canImport(Darwin)
import Darwin
#endif

/// The port a listener was asked to use. The mode is carried with each
/// listener so stale state callbacks cannot trigger a second fallback.
enum ListenerPortSelection: Equatable {
    case preferred(UInt16)
    case dynamic
}

/// Result of evaluating an `NWListener` state transition.
enum ListenerStateDecision: Equatable {
    case ignore
    case fallbackToDynamicPort
    case reportFailure
}

/// Only physical interfaces participate in restart decisions. Virtual
/// tunnels and Apple wireless diagnostics interfaces flap frequently and
/// must not tear down a healthy LAN listener.
struct NetworkSnapshot: Equatable {
    let isSatisfied: Bool
    let physicalInterfaceAddresses: [String: Set<String>]
}

/// Pure decisions shared by `NetworkService` and the command-line audit
/// harness. Keeping these functions free of app dependencies makes the
/// port-fallback and interface-change rules testable without a signed host.
enum NetworkRecoveryPolicy {
    nonisolated static let preferredPort: UInt16 = 57697

    nonisolated static func isAddressInUse(_ error: NWError?) -> Bool {
        guard case let .posix(code)? = error else { return false }
        return code == .EADDRINUSE
    }

    nonisolated static func decision(
        for state: NWListener.State,
        portSelection: ListenerPortSelection
    ) -> ListenerStateDecision {
        switch state {
        case .waiting(let error):
            guard isAddressInUse(error) else { return .ignore }
            return canFallBackToDynamicPort(portSelection) ? .fallbackToDynamicPort : .ignore
        case .failed(let error):
            if isAddressInUse(error), canFallBackToDynamicPort(portSelection) {
                return .fallbackToDynamicPort
            }
            return .reportFailure
        case .setup, .ready, .cancelled:
            return .ignore
        @unknown default:
            return .ignore
        }
    }

    nonisolated static func canFallBackToDynamicPort(_ selection: ListenerPortSelection) -> Bool {
        if case .preferred = selection {
            return true
        }
        return false
    }

    nonisolated static func isIgnoredInterface(_ name: String) -> Bool {
        let name = name.lowercased()
        return name.hasPrefix("utun") ||
            name.hasPrefix("awdl") ||
            name.hasPrefix("llw") ||
            name == "lo0"
    }

    /// Builds the snapshot used by the path monitor. Tests pass synthetic
    /// interface names and addresses; production passes `NWPath` data.
    nonisolated static func snapshot(
        isSatisfied: Bool,
        availableInterfaceNames: [String],
        addresses: [String: Set<String>]
    ) -> NetworkSnapshot {
        var physical: [String: Set<String>] = [:]
        for name in Set(availableInterfaceNames) where !isIgnoredInterface(name) {
            physical[name] = addresses[name] ?? []
        }
        return NetworkSnapshot(
            isSatisfied: isSatisfied,
            physicalInterfaceAddresses: physical
        )
    }

    nonisolated static func snapshot(
        for path: NWPath,
        addresses: [String: Set<String>]
    ) -> NetworkSnapshot {
        snapshot(
            isSatisfied: path.status == .satisfied,
            availableInterfaceNames: path.availableInterfaces.map(\.name),
            addresses: addresses
        )
    }

    nonisolated static func requiresRestart(
        previous: NetworkSnapshot,
        current: NetworkSnapshot
    ) -> Bool {
        // A disconnected path has nothing to bind to. The useful restart is
        // the transition back to a satisfied path, or an address/name change
        // while the path stays satisfied.
        guard current.isSatisfied else { return false }
        guard previous.isSatisfied else { return true }
        return previous.physicalInterfaceAddresses != current.physicalInterfaceAddresses
    }

    /// Returns IPv4/IPv6 addresses grouped by interface name, excluding
    /// loopback, utun/awdl/llw and IPv6 link-local addresses.
    nonisolated static func currentInterfaceAddresses() -> [String: Set<String>] {
        #if canImport(Darwin)
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddr) == 0 else { return [:] }
        defer { freeifaddrs(ifaddr) }

        var addresses: [String: Set<String>] = [:]
        var pointer = ifaddr
        while let current = pointer {
            defer { pointer = current.pointee.ifa_next }

            let flags = Int32(current.pointee.ifa_flags)
            guard (flags & IFF_UP) != 0, (flags & IFF_LOOPBACK) == 0 else { continue }
            guard let interfaceAddress = current.pointee.ifa_addr else { continue }

            let family = Int32(interfaceAddress.pointee.sa_family)
            guard family == AF_INET || family == AF_INET6 else { continue }

            let name = String(cString: current.pointee.ifa_name)
            guard !isIgnoredInterface(name) else { continue }

            var hostname = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            let result = getnameinfo(
                interfaceAddress,
                socklen_t(interfaceAddress.pointee.sa_len),
                &hostname,
                socklen_t(hostname.count),
                nil,
                0,
                NI_NUMERICHOST
            )
            guard result == 0 else { continue }

            let address = String(cString: hostname)
            if family == AF_INET6, address.lowercased().hasPrefix("fe80:") {
                continue
            }
            addresses[name, default: []].insert(address)
        }
        return addresses
        #else
        return [:]
        #endif
    }
}
