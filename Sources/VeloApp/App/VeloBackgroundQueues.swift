import Foundation

/// Dedicated GCD queues for blocking C/Darwin filesystem, preview, and forensics syscalls.
/// Never run blocking C calls on Swift's fixed-size cooperative thread pool (`Task.detached`),
/// because saturating the cooperative pool starves UI callbacks and `@MainActor` tasks.
enum VeloBackgroundQueues {
    static let vfsIO = DispatchQueue(
        label: "com.velofs.vfs.io",
        qos: .userInitiated,
        attributes: .concurrent
    )

    static let preview = DispatchQueue(
        label: "com.velofs.preview",
        qos: .userInitiated,
        attributes: .concurrent
    )

    static let forensics = DispatchQueue(
        label: "com.velofs.forensics",
        qos: .userInitiated,
        attributes: .concurrent
    )

    static let openFDs = DispatchQueue(
        label: "com.velofs.openfds",
        qos: .utility
    )

    static let crawler = DispatchQueue(
        label: "com.velofs.crawler",
        qos: .utility
    )
}
