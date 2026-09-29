import DBKonnCore
import Foundation
import NIOConcurrencyHelpers
import NIOCore
import NIOPosix
import NIOSSH

/// A local port forwarded through an SSH session to a database server.
///
/// The drivers connect to `127.0.0.1:localPort` as if it were the server;
/// each TCP connection accepted there becomes an SSH `direct-tcpip` channel
/// to the target. This is the Rust `SshTunnel`, with host-key verification
/// (see ``KnownHosts``) where the original accepted any key.
public final class SSHTunnel: Sendable {
    public let localPort: Int
    private let session: any Channel
    private let listener: any Channel

    private init(localPort: Int, session: any Channel, listener: any Channel) {
        self.localPort = localPort
        self.session = session
        self.listener = listener
    }

    /// Log in to the SSH server and start forwarding.
    ///
    /// - Parameter approver: asked about a host key that is not yet known.
    ///   Without one, unknown keys are refused.
    public static func open(
        _ ssh: SshConfig, targetHost: String, targetPort: Int, approver: HostKeyApprover?
    ) async throws -> SSHTunnel {
        guard !ssh.host.isEmpty, !ssh.username.isEmpty else {
            throw DBKonnError.ssh("The SSH host and user are required")
        }
        // Load the key before dialling, so a bad path or passphrase fails
        // fast with its own message.
        var offers: [NIOSSHUserAuthenticationOffer.Offer] = []
        if let keyPath = ssh.keyPath, !keyPath.isEmpty {
            let key = try SSHKeyLoader.load(path: keyPath, passphrase: ssh.keyPassphrase)
            offers.append(.privateKey(.init(privateKey: key)))
        }
        if let password = ssh.password, !password.isEmpty {
            offers.append(.password(.init(password: password)))
        }
        guard !offers.isEmpty else {
            throw DBKonnError.ssh("Enter an SSH password or choose a private key")
        }

        let group = MultiThreadedEventLoopGroup.singleton
        let ready = group.any().makePromise(of: Void.self)
        let userAuth = OfferingAuthDelegate(username: ssh.username, offers: offers)
        let prompting = NIOLockedValueBox(false)
        let hostAuth = VerifyingHostKeyDelegate(
            host: ssh.host, port: Int(ssh.port), approver: approver, prompting: prompting)

        let session: any Channel
        do {
            session = try await ClientBootstrap(group: group)
                .connectTimeout(.seconds(15))
                .channelOption(.socketOption(.tcp_nodelay), value: 1)
                .channelInitializer { channel in
                    channel.eventLoop.makeCompletedFuture {
                        let sync = channel.pipeline.syncOperations
                        try sync.addHandler(NIOSSHHandler(
                            role: .client(.init(userAuthDelegate: userAuth, serverAuthDelegate: hostAuth)),
                            allocator: channel.allocator,
                            inboundChildChannelInitializer: nil))
                        try sync.addHandler(SessionReadyHandler(ready: ready))
                    }
                }
                .connect(host: ssh.host, port: Int(ssh.port))
                .get()
        } catch {
            ready.fail(error)
            throw DBKonnError.ssh("Could not reach the SSH server \(ssh.host):\(ssh.port): \(describe(error))")
        }

        // A server that accepts TCP but never finishes the handshake would
        // otherwise hang the connect. Time spent in the host-key prompt does
        // not count: the user is reading a fingerprint.
        let watchdog = Task {
            var waited = 0
            while waited < loginTimeoutSeconds {
                try await Task.sleep(for: .seconds(1))
                if !prompting.withLockedValue({ $0 }) { waited += 1 }
            }
            ready.fail(DBKonnError.ssh(
                "The SSH server \(ssh.host) did not complete the login within \(loginTimeoutSeconds) seconds"))
        }
        defer { watchdog.cancel() }

        do {
            try await ready.futureResult.get()
        } catch {
            session.close(promise: nil)
            if let error = error as? DBKonnError { throw error }
            throw DBKonnError.ssh("SSH login to \(ssh.host) failed: \(describe(error))")
        }

        do {
            let listener = try await makeListener(session: session, targetHost: targetHost, targetPort: targetPort)
            guard let port = listener.localAddress?.port else {
                throw DBKonnError.ssh("The local end of the tunnel has no port")
            }
            // If the SSH session drops, stop accepting connections into it.
            session.closeFuture.whenComplete { _ in listener.close(promise: nil) }
            return SSHTunnel(localPort: port, session: session, listener: listener)
        } catch {
            session.close(promise: nil)
            throw error as? DBKonnError ?? DBKonnError.ssh("Could not open the local tunnel port: \(error)")
        }
    }

    /// Accept on an ephemeral loopback port. Accepted sockets live on the SSH
    /// session's event loop, so each one and its SSH channel can be glued
    /// together without hopping threads.
    private static func makeListener(
        session: any Channel, targetHost: String, targetPort: Int
    ) async throws -> any Channel {
        try await ServerBootstrap(group: session.eventLoop)
            .serverChannelOption(.socketOption(.so_reuseaddr), value: 1)
            .childChannelOption(.socketOption(.tcp_nodelay), value: 1)
            .childChannelInitializer { inbound in
                let opened = inbound.eventLoop.makePromise(of: (any Channel).self)
                do {
                    let ssh = try session.pipeline.syncOperations.handler(type: NIOSSHHandler.self)
                    let originator = try inbound.remoteAddress ?? SocketAddress(ipAddress: "127.0.0.1", port: 0)
                    ssh.createChannel(
                        opened,
                        channelType: .directTCPIP(.init(
                            targetHost: targetHost, targetPort: targetPort, originatorAddress: originator))
                    ) { child, _ in
                        child.eventLoop.makeCompletedFuture {
                            let (local, remote) = GlueHandler.matchedPair()
                            try child.pipeline.syncOperations.addHandlers([SSHDataWrapper(), remote])
                            try inbound.pipeline.syncOperations.addHandler(local)
                        }
                    }
                } catch {
                    opened.fail(error)
                }
                return opened.futureResult.map { _ in }
            }
            .bind(host: "127.0.0.1", port: 0)
            .get()
    }

    private static let loginTimeoutSeconds = 20

    public func close() async {
        try? await listener.close()
        try? await session.close()
    }

    private static func describe(_ error: any Error) -> String {
        if let error = error as? DBKonnError { return error.localizedDescription }
        if let error = error as? ChannelError, case .connectTimeout = error { return "timed out" }
        return String(describing: error)
    }
}

// MARK: - Authentication

/// Tries each configured credential once, in order: key, then password.
private final class OfferingAuthDelegate: NIOSSHClientUserAuthenticationDelegate, Sendable {
    private let username: String
    private let remaining: NIOLockedValueBox<[NIOSSHUserAuthenticationOffer.Offer]>

    init(username: String, offers: [NIOSSHUserAuthenticationOffer.Offer]) {
        self.username = username
        remaining = NIOLockedValueBox(offers)
    }

    func nextAuthenticationType(
        availableMethods: NIOSSHAvailableUserAuthenticationMethods,
        nextChallengePromise: EventLoopPromise<NIOSSHUserAuthenticationOffer?>
    ) {
        let next = remaining.withLockedValue { offers -> NIOSSHUserAuthenticationOffer.Offer? in
            while !offers.isEmpty {
                let offer = offers.removeFirst()
                switch offer {
                case .privateKey where availableMethods.contains(.publicKey),
                     .password where availableMethods.contains(.password):
                    return offer
                default:
                    continue
                }
            }
            return nil
        }
        guard let next else {
            // Returning nil would leave NIOSSH waiting forever; fail instead.
            nextChallengePromise.fail(DBKonnError.ssh(
                "The SSH server rejected the credentials for \(username)"))
            return
        }
        nextChallengePromise.succeed(NIOSSHUserAuthenticationOffer(username: username, serviceName: "", offer: next))
    }
}

private final class VerifyingHostKeyDelegate: NIOSSHClientServerAuthenticationDelegate, Sendable {
    private let host: String
    private let port: Int
    private let approver: HostKeyApprover?
    /// Set while the user is being asked, to pause the login watchdog.
    private let prompting: NIOLockedValueBox<Bool>

    init(host: String, port: Int, approver: HostKeyApprover?, prompting: NIOLockedValueBox<Bool>) {
        self.host = host
        self.port = port
        self.approver = approver
        self.prompting = prompting
    }

    func validateHostKey(hostKey: NIOSSHPublicKey, validationCompletePromise: EventLoopPromise<Void>) {
        let host = host, port = port, approver = approver, prompting = prompting
        // File reads and the user's decision both happen off the event loop.
        Task {
            switch KnownHosts.verify(hostKey, host: host, port: port) {
            case .trusted:
                validationCompletePromise.succeed(())
            case .revoked:
                validationCompletePromise.fail(DBKonnError.ssh("The host key for \(host) has been revoked"))
            case .changed(let file):
                validationCompletePromise.fail(DBKonnError.ssh("""
                    The host key for \(host) has CHANGED since it was last trusted. This can mean \
                    someone is intercepting the connection. If the server really was reinstalled, \
                    remove its line from \(file) and connect again. New key: \
                    \(KnownHosts.fingerprint(hostKey))
                    """))
            case .unknown:
                let challenge = HostKeyChallenge(
                    host: host, port: port, keyType: KnownHosts.keyType(hostKey),
                    fingerprint: KnownHosts.fingerprint(hostKey))
                prompting.withLockedValue { $0 = true }
                let trusted = await approver?(challenge) ?? false
                prompting.withLockedValue { $0 = false }
                guard trusted else {
                    validationCompletePromise.fail(DBKonnError.ssh("The host key for \(host) was not trusted"))
                    return
                }
                do {
                    try KnownHosts.remember(hostKey, host: host, port: port)
                    validationCompletePromise.succeed(())
                } catch {
                    validationCompletePromise.fail(DBKonnError.ssh("Could not save the trusted host key: \(error)"))
                }
            }
        }
    }
}

// MARK: - Channel handlers

/// Completes `ready` once the user is authenticated, or fails it with the
/// first error (a rejected host key, rejected credentials) if the session
/// ends first.
private final class SessionReadyHandler: ChannelInboundHandler {
    typealias InboundIn = Any
    private let ready: EventLoopPromise<Void>
    private var firstError: (any Error)?

    init(ready: EventLoopPromise<Void>) { self.ready = ready }

    func userInboundEventTriggered(context: ChannelHandlerContext, event: Any) {
        if event is UserAuthSuccessEvent { ready.succeed(()) }
        context.fireUserInboundEventTriggered(event)
    }

    func errorCaught(context: ChannelHandlerContext, error: any Error) {
        if firstError == nil { firstError = error }
        ready.fail(error)
        context.close(promise: nil)
    }

    func channelInactive(context: ChannelHandlerContext) {
        ready.fail(firstError ?? DBKonnError.ssh("The SSH server closed the connection"))
        context.fireChannelInactive()
    }
}

/// Converts between SSH channel messages and plain bytes.
private final class SSHDataWrapper: ChannelDuplexHandler {
    typealias InboundIn = SSHChannelData
    typealias InboundOut = ByteBuffer
    typealias OutboundIn = ByteBuffer
    typealias OutboundOut = SSHChannelData

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        let message = unwrapInboundIn(data)
        // Extended data (stderr) never carries the forwarded stream.
        guard case .channel = message.type, case .byteBuffer(let buffer) = message.data else { return }
        context.fireChannelRead(wrapInboundOut(buffer))
    }

    func write(context: ChannelHandlerContext, data: NIOAny, promise: EventLoopPromise<Void>?) {
        let buffer = unwrapOutboundIn(data)
        context.write(wrapOutboundOut(SSHChannelData(type: .channel, data: .byteBuffer(buffer))), promise: promise)
    }
}

/// Joins two channels on the same event loop, passing reads from each to the
/// other with backpressure. From SwiftNIO's connect-proxy example.
private final class GlueHandler: ChannelDuplexHandler {
    typealias InboundIn = NIOAny
    typealias OutboundIn = NIOAny
    typealias OutboundOut = NIOAny

    private var partner: GlueHandler?
    private var context: ChannelHandlerContext?
    private var pendingRead = false

    static func matchedPair() -> (GlueHandler, GlueHandler) {
        let first = GlueHandler(), second = GlueHandler()
        first.partner = second
        second.partner = first
        return (first, second)
    }

    private func partnerWrite(_ data: NIOAny) { context?.write(data, promise: nil) }
    private func partnerFlush() { context?.flush() }
    private func partnerWriteEOF() { context?.close(mode: .output, promise: nil) }
    private func partnerCloseFull() { context?.close(promise: nil) }
    private var partnerWritable: Bool { context?.channel.isWritable ?? false }

    private func partnerBecameWritable() {
        if pendingRead {
            pendingRead = false
            context?.read()
        }
    }

    func handlerAdded(context: ChannelHandlerContext) {
        self.context = context
        if context.channel.isWritable { partner?.partnerBecameWritable() }
    }

    func handlerRemoved(context: ChannelHandlerContext) {
        self.context = nil
        partner = nil
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) { partner?.partnerWrite(data) }
    func channelReadComplete(context: ChannelHandlerContext) { partner?.partnerFlush() }
    func channelInactive(context: ChannelHandlerContext) { partner?.partnerCloseFull() }
    func errorCaught(context: ChannelHandlerContext, error: any Error) { partner?.partnerCloseFull() }

    func userInboundEventTriggered(context: ChannelHandlerContext, event: Any) {
        if let event = event as? ChannelEvent, case .inputClosed = event { partner?.partnerWriteEOF() }
    }

    func channelWritabilityChanged(context: ChannelHandlerContext) {
        if context.channel.isWritable { partner?.partnerBecameWritable() }
    }

    func read(context: ChannelHandlerContext) {
        if let partner, partner.partnerWritable {
            context.read()
        } else {
            pendingRead = true
        }
    }
}
