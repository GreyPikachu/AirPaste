import Foundation
import Network

#if canImport(Darwin)
import Darwin
#endif

private final class StateWaiter: @unchecked Sendable {
    private let lock = NSLock()
    private let captureWaiting: Bool
    private var continuation: CheckedContinuation<NWListener.State, Never>?
    private var terminalState: NWListener.State?

    init(captureWaiting: Bool = false) {
        self.captureWaiting = captureWaiting
    }

    func resolve(_ state: NWListener.State) {
        lock.lock()

        let isTerminal: Bool
        switch state {
        case .waiting:
            isTerminal = captureWaiting
        case .ready, .failed, .cancelled:
            isTerminal = true
        default:
            isTerminal = false
        }

        guard isTerminal else {
            lock.unlock()
            return
        }

        if let continuation {
            self.continuation = nil
            lock.unlock()
            continuation.resume(returning: state)
        } else {
            terminalState = state
            lock.unlock()
        }
    }

    func wait() async -> NWListener.State {
        await withCheckedContinuation { continuation in
            lock.lock()
            if let terminalState {
                lock.unlock()
                continuation.resume(returning: terminalState)
            } else {
                self.continuation = continuation
                lock.unlock()
            }
        }
    }
}

private func stateDescription(_ state: NWListener.State) -> String {
    switch state {
    case .setup: return "setup"
    case .waiting(let error): return "waiting(\(error.localizedDescription))"
    case .ready: return "ready"
    case .failed(let error): return "failed(\(error.localizedDescription))"
    case .cancelled: return "cancelled"
    @unknown default: return "unknown"
    }
}

private func freeTCPPort() -> UInt16? {
    let fd = socket(AF_INET, SOCK_STREAM, 0)
    guard fd >= 0 else { return nil }
    defer { close(fd) }

    var address = sockaddr_in()
    address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
    address.sin_family = sa_family_t(AF_INET)
    address.sin_port = 0
    address.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))

    let bindResult = withUnsafePointer(to: &address) { pointer in
        pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockaddrPointer in
            bind(fd, sockaddrPointer, socklen_t(MemoryLayout<sockaddr_in>.size))
        }
    }
    guard bindResult == 0 else { return nil }

    var bound = sockaddr_in()
    var length = socklen_t(MemoryLayout<sockaddr_in>.size)
    let getNameResult = withUnsafeMutablePointer(to: &bound) { pointer in
        pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockaddrPointer in
            getsockname(fd, sockaddrPointer, &length)
        }
    }
    guard getNameResult == 0 else { return nil }
    return UInt16(bigEndian: bound.sin_port)
}

@main
struct NetworkListenerFallbackTest {
    static func main() async {
        var failures = 0

        func check(_ condition: Bool, _ name: String) {
            if condition {
                print("PASS  \(name)")
            } else {
                print("FAIL  \(name)")
                failures += 1
            }
        }

        let preferred = ListenerPortSelection.preferred(
            NetworkRecoveryPolicy.preferredPort
        )
        let dynamic = ListenerPortSelection.dynamic

        check(
            NetworkRecoveryPolicy.preferredPort == 57697,
            "preferred listener port is 57697"
        )
        check(
            NetworkRecoveryPolicy.decision(
                for: .waiting(.posix(.EADDRINUSE)),
                portSelection: preferred
            ) == .fallbackToDynamicPort,
            "asynchronous .waiting(address in use) triggers dynamic-port fallback"
        )
        check(
            NetworkRecoveryPolicy.decision(
                for: .failed(.posix(.EADDRINUSE)),
                portSelection: preferred
            ) == .fallbackToDynamicPort,
            "asynchronous .failed(address in use) triggers dynamic-port fallback"
        )
        check(
            NetworkRecoveryPolicy.decision(
                for: .waiting(.posix(.EADDRINUSE)),
                portSelection: dynamic
            ) == .ignore,
            "a dynamic listener never falls back a second time"
        )
        check(
            NetworkRecoveryPolicy.decision(
                for: .failed(.posix(.EADDRINUSE)),
                portSelection: dynamic
            ) == .reportFailure,
            "address-in-use on a dynamic listener is reported, not retried"
        )
        check(
            NetworkRecoveryPolicy.decision(
                for: .waiting(.posix(.ECONNREFUSED)),
                portSelection: preferred
            ) == .ignore,
            "non-address .waiting state does not trigger port fallback"
        )
        check(
            NetworkRecoveryPolicy.decision(
                for: .failed(.posix(.ECONNREFUSED)),
                portSelection: preferred
            ) == .reportFailure,
            "non-address .failed state is reported"
        )

        check(
            NetworkRecoveryPolicy.isIgnoredInterface("utun3") &&
                NetworkRecoveryPolicy.isIgnoredInterface("awdl0") &&
                NetworkRecoveryPolicy.isIgnoredInterface("llw0") &&
                !NetworkRecoveryPolicy.isIgnoredInterface("en0"),
            "utun/awdl/llw are ignored while en0 is physical"
        )

        let old = NetworkRecoveryPolicy.snapshot(
            isSatisfied: true,
            availableInterfaceNames: ["en0", "utun3"],
            addresses: ["en0": ["192.168.1.10"], "utun3": ["10.8.0.2"]]
        )
        let vpnFlap = NetworkRecoveryPolicy.snapshot(
            isSatisfied: true,
            availableInterfaceNames: ["en0", "utun3", "utun4", "awdl0", "llw0"],
            addresses: [
                "en0": ["192.168.1.10"],
                "utun3": ["10.8.0.9"],
                "utun4": ["10.9.0.2"],
                "awdl0": ["169.254.1.2"],
                "llw0": ["169.254.2.2"],
            ]
        )
        check(
            !NetworkRecoveryPolicy.requiresRestart(previous: old, current: vpnFlap),
            "VPN/Apple wireless interface flap keeps a healthy listener"
        )

        let dhcpChange = NetworkRecoveryPolicy.snapshot(
            isSatisfied: true,
            availableInterfaceNames: ["en0", "utun3"],
            addresses: ["en0": ["192.168.1.77"], "utun3": ["10.8.0.2"]]
        )
        check(
            NetworkRecoveryPolicy.requiresRestart(previous: old, current: dhcpChange),
            "DHCP address change on en0 restarts the listener"
        )

        let disconnected = NetworkRecoveryPolicy.snapshot(
            isSatisfied: false,
            availableInterfaceNames: ["en0"],
            addresses: ["en0": ["192.168.1.77"]]
        )
        check(
            NetworkRecoveryPolicy.requiresRestart(previous: disconnected, current: dhcpChange),
            "transition from unsatisfied to satisfied restarts the listener"
        )
        check(
            !NetworkRecoveryPolicy.requiresRestart(previous: dhcpChange, current: disconnected),
            "losing connectivity does not start a listener on an unsatisfied path"
        )

        let queue = DispatchQueue(label: "airpaste.audit.nwlistener")
        var first: NWListener?
        var second: NWListener?
        defer {
            second?.cancel()
            first?.cancel()
        }

        do {
            guard let candidatePort = freeTCPPort(),
                  let port = NWEndpoint.Port(rawValue: candidatePort) else {
                print("FAIL  NWListener port fallback: could not allocate a candidate port")
                exit(1)
            }

            let listener = try NWListener(using: .tcp, on: port)
            first = listener
            let ready = StateWaiter()
            listener.stateUpdateHandler = { ready.resolve($0) }
            listener.start(queue: queue)
            let firstState = await ready.wait()

            guard case .ready = firstState, listener.port != nil else {
                print(
                    "NOT TESTED  NWListener runtime fallback: unsigned command-line host " +
                    "cannot start NWListener (\(stateDescription(firstState))); " +
                    "run this harness from a signed app/test host"
                )
                print("NOT TESTED  Physical mDNS and en0 DHCP change require a signed host and real network")
                exit(failures == 0 ? 0 : 1)
            }

            var constructorThrew = false
            var occupiedState: NWListener.State?
            do {
                let listener2 = try NWListener(using: .tcp, on: port)
                second = listener2
                let occupied = StateWaiter(captureWaiting: true)
                listener2.stateUpdateHandler = { occupied.resolve($0) }
                listener2.start(queue: queue)
                occupiedState = await occupied.wait()
            } catch {
                constructorThrew = true
            }

            func dynamicListenerReachesReady() async -> Bool {
                do {
                    let listener = try NWListener(using: .tcp)
                    let waiter = StateWaiter()
                    listener.stateUpdateHandler = { waiter.resolve($0) }
                    listener.start(queue: queue)
                    let state = await waiter.wait()
                    let isReady: Bool
                    if case .ready = state {
                        isReady = true
                    } else {
                        isReady = false
                    }
                    let dynamicPort = listener.port?.rawValue
                    listener.cancel()
                    return isReady && dynamicPort != nil && dynamicPort != candidatePort
                } catch {
                    return false
                }
            }

            if constructorThrew {
                check(
                    await dynamicListenerReachesReady(),
                    "occupied port rejected by the initializer still reaches ready on a dynamic port"
                )
            } else if let occupiedState {
                switch occupiedState {
                case .waiting(let error), .failed(let error):
                    let decision = NetworkRecoveryPolicy.decision(
                        for: occupiedState,
                        portSelection: preferred
                    )
                    check(
                        NetworkRecoveryPolicy.isAddressInUse(error) &&
                            decision == .fallbackToDynamicPort,
                        "occupied port surfaces asynchronously as \(stateDescription(occupiedState))"
                    )
                    check(
                        await dynamicListenerReachesReady(),
                        "asynchronous occupied-port state reaches ready on a dynamic port"
                    )

                case .ready:
                    print("PASS  NWListener can bind the same port twice on this host")

                default:
                    print(
                        "FAIL  NWListener occupied-port fallback: unexpected state " +
                        stateDescription(occupiedState)
                    )
                    failures += 1
                }
            }
        } catch {
            print("FAIL  NWListener fallback harness could not start: \(error)")
            failures += 1
        }

        print("NOT TESTED  Physical mDNS and en0 DHCP change require a signed host and real network")
        exit(failures == 0 ? 0 : 1)
    }
}
