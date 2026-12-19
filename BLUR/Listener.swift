import Foundation

// Start and stop run in order, even when reusing the port immediately.
// Stop can wait for file reads. It never needs to block the UIKit thread.
final class Listener: Sendable {
    private static let lifecycle = DispatchQueue(label: "com.personal.blurlauncher.http")

    // The pointer has one owner. blur_ready synchronizes with the accept loop.
    private final class Handle: @unchecked Sendable {
        let pointer: OpaquePointer
        let scope: (any Sendable)?
        init(_ pointer: OpaquePointer, scope: (any Sendable)?) {
            self.pointer = pointer
            self.scope = scope
        }
    }

    private let handle: Handle
    let port: UInt16
    let token: String
    var ready: Bool { blur_ready(handle.pointer) }

    init(root: URL, preferred: UInt16, owner: (any Sendable)? = nil, onlineOrigin: String? = nil, overlay: URL? = nil, failure: @escaping BlurFailure) throws {
        let key = UUID().uuidString.replacingOccurrences(of: "-", with: "")
        token = key
        handle = try Self.lifecycle.sync {
            let candidate: OpaquePointer?
            if let overlay {
                if let onlineOrigin {
                    candidate = blur_start_overlay(root.path, overlay.path, preferred, key, onlineOrigin, failure)
                } else {
                    candidate = blur_start_overlay(root.path, overlay.path, preferred, key, nil, failure)
                }
            } else if let onlineOrigin {
                candidate = blur_start_online(root.path, preferred, key, onlineOrigin, failure)
            } else {
                candidate = blur_start(root.path, preferred, key, failure)
            }
            guard let server = candidate else {
                throw errno == EADDRINUSE ? LaunchError.busy : LaunchError.server
            }
            return Handle(server, scope: owner)
        }
        port = blur_port(handle.pointer)
    }

    deinit {
        Self.lifecycle.async { [handle] in
            withExtendedLifetime(handle) { blur_stop(handle.pointer) }
        }
    }
}
