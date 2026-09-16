import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// Callbacks a `GatewaySocket` fires; may run on any thread. The client guards each one on socket
/// identity so a stale generation cannot touch the current one.
public struct GatewaySocketCallbacks: Sendable {
    public var onOpen: @Sendable () -> Void
    public var onMessage: @Sendable (String) -> Void
    /// The handshake (or the connection) failed before / without a close.
    public var onError: @Sendable (any Error) -> Void
    /// The socket closed; `code` is the WebSocket close code when known.
    public var onClose: @Sendable (_ code: Int?) -> Void

    public init(
        onOpen: @escaping @Sendable () -> Void,
        onMessage: @escaping @Sendable (String) -> Void,
        onError: @escaping @Sendable (any Error) -> Void,
        onClose: @escaping @Sendable (Int?) -> Void
    ) {
        self.onOpen = onOpen
        self.onMessage = onMessage
        self.onError = onError
        self.onClose = onClose
    }
}

/// One WebSocket generation. Created already dialling by a `GatewaySocketFactory`.
public protocol GatewaySocket: AnyObject, Sendable {
    var isOpen: Bool { get }
    func send(_ text: String) throws
    func close()
}

public typealias GatewaySocketFactory = @Sendable (URL, GatewaySocketCallbacks) -> any GatewaySocket

/// `URLSessionWebSocketTask`-backed socket; the production factory.
public final class URLSessionGatewaySocket: NSObject, GatewaySocket, URLSessionWebSocketDelegate, @unchecked Sendable {
    private struct State {
        var open = false
        var closed = false
    }

    private let state = Locked(State())
    private let callbacks: GatewaySocketCallbacks
    private var session: URLSession!
    private var task: URLSessionWebSocketTask!

    public static let factory: GatewaySocketFactory = { url, callbacks in
        URLSessionGatewaySocket(url: url, callbacks: callbacks)
    }

    public init(url: URL, callbacks: GatewaySocketCallbacks, configuration: URLSessionConfiguration = .ephemeral) {
        self.callbacks = callbacks
        super.init()
        let queue = OperationQueue()
        queue.maxConcurrentOperationCount = 1
        session = URLSession(configuration: configuration, delegate: self, delegateQueue: queue)
        task = session.webSocketTask(with: url)
        task.resume()
        receiveLoop()
    }

    public var isOpen: Bool {
        state.withLock { $0.open && !$0.closed }
    }

    public func send(_ text: String) throws {
        guard isOpen else { throw GatewayError.notConnected("gateway not connected") }
        task.send(.string(text)) { _ in
            // A send failure is followed by the receive loop failing, which closes the generation.
        }
    }

    public func close() {
        task.cancel(with: .normalClosure, reason: nil)
        finish(code: Int(URLSessionWebSocketTask.CloseCode.normalClosure.rawValue))
    }

    // MARK: URLSessionWebSocketDelegate

    public func urlSession(_ session: URLSession, webSocketTask: URLSessionWebSocketTask, didOpenWithProtocol protocol: String?) {
        let fire = state.withLock { state -> Bool in
            guard !state.open, !state.closed else { return false }
            state.open = true
            return true
        }
        if fire {
            callbacks.onOpen()
        }
    }

    public func urlSession(
        _ session: URLSession,
        webSocketTask: URLSessionWebSocketTask,
        didCloseWith closeCode: URLSessionWebSocketTask.CloseCode,
        reason: Data?
    ) {
        finish(code: Int(closeCode.rawValue))
    }

    public func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) {
        if let error, !state.withLock({ $0.open }) {
            fail(error)
        } else {
            finish(code: nil)
        }
    }

    // MARK: Private

    private func receiveLoop() {
        task.receive { [weak self] result in
            guard let self else { return }
            switch result {
            case .success(.string(let text)):
                self.callbacks.onMessage(text)
                self.receiveLoop()
            case .success(.data(let data)):
                self.callbacks.onMessage(String(decoding: data, as: UTF8.self))
                self.receiveLoop()
            case .success:
                self.receiveLoop()
            case .failure(let error):
                if self.state.withLock({ $0.open }) {
                    self.finish(code: nil)
                } else {
                    self.fail(error)
                }
            }
        }
    }

    private func fail(_ error: any Error) {
        let fire = state.withLock { state -> Bool in
            guard !state.closed else { return false }
            state.closed = true
            return true
        }
        if fire {
            callbacks.onError(error)
            session.invalidateAndCancel()
        }
    }

    private func finish(code: Int?) {
        let fire = state.withLock { state -> Bool in
            guard !state.closed else { return false }
            state.closed = true
            return true
        }
        if fire {
            callbacks.onClose(code)
            session.invalidateAndCancel()
        }
    }
}
