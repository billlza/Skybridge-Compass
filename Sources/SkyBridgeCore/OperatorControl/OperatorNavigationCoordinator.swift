import Combine
import Foundation

/// App-owned navigation coordinator backing `crossnet.navigate`.
///
/// The coordinator is deliberately String-typed over the `crossnet-control/1`
/// wire vocabulary rather than over any UI enum, so the single implementation
/// lives in SkyBridgeCore where it is testable, and each app maps the wire
/// destinations onto its own navigation items — the same shared-core rule the
/// discovery stack follows, with no per-platform fork.
///
/// Honesty model: an operator request only sets `requestedDestination`. The
/// view that owns the real selection observes the request, applies it, and
/// calls ``confirmPresented(_:)`` from its own selection change — including
/// changes the user makes by hand. `presentedDestination` is therefore the
/// UI's own testimony, and ``awaitPresentation(of:timeout:)`` refuses to
/// report a navigation the UI never confirmed (view unmounted, request
/// superseded, destination rejected).
@MainActor
public final class OperatorNavigationCoordinator: ObservableObject {
    public static let shared = OperatorNavigationCoordinator()

    /// The destination an operator asked for, in wire vocabulary.
    @Published public private(set) var requestedDestination: String?
    /// The destination the UI last confirmed actually presenting.
    @Published public private(set) var presentedDestination: String?

    private var latestRequestID: UUID?
    private var confirmedRequestID: UUID?

    /// Published properties notify from willSet. The mounted view must be able
    /// to acknowledge the newly stored request, including an already-visible tab.
    public var committedRequests: AnyPublisher<String?, Never> {
        $requestedDestination.receive(on: DispatchQueue.main).eraseToAnyPublisher()
    }

    public init() {}

    /// Records an operator navigation request for the owning view to apply.
    @discardableResult
    public func requestNavigation(to destination: String) -> UUID {
        let requestID = UUID()
        latestRequestID = requestID
        requestedDestination = destination
        return requestID
    }

    /// Reserve the latest request while the launch screen owns the window. Publish it only after
    /// the dashboard reports its initial selection and the caller revalidates its account.
    public func requestAfterInitialPresentation(
        to destination: String,
        timeout: Duration = .seconds(8),
        authorize: @MainActor () throws -> Void
    ) async throws -> UUID {
        let owner = UUID()
        latestRequestID = owner
        requestedDestination = nil
        let deadline = ContinuousClock.now.advanced(by: timeout)
        while presentedDestination == nil {
            try Task.checkCancellation()
            guard latestRequestID == owner, ContinuousClock.now < deadline else {
                throw CrossnetControlFailure.navigationApplyFailed
            }
            try await Task.sleep(for: .milliseconds(25))
        }
        try Task.checkCancellation()
        guard latestRequestID == owner else { throw CrossnetControlFailure.navigationApplyFailed }
        try authorize()
        requestedDestination = destination
        return owner
    }

    /// Shares the sidebar's selection and also brings its owning window forward.
    public func showSettingsInMainWindow() {
        requestNavigation(to: "settings")
        NotificationCenter.default.post(name: .skybridgePresentSettingsWindow, object: nil)
    }

    /// Called by the owning view whenever its real selection changes — for
    /// operator-requested changes and user-made changes alike.
    public func confirmPresented(_ destination: String) {
        presentedDestination = destination
        if requestedDestination == destination {
            confirmedRequestID = latestRequestID
            requestedDestination = nil
        }
    }

    /// Waits until the UI confirms presenting `destination`.
    ///
    /// Returns `false` on timeout — the fail-closed answer when no view is
    /// mounted to apply the request or the request was superseded.
    public func awaitPresentation(
        of destination: String,
        requestID: UUID? = nil,
        timeout: Duration = .seconds(2)
    ) async -> Bool {
        guard let owner = requestID ?? latestRequestID else { return false }
        let deadline = ContinuousClock.now.advanced(by: timeout)
        while latestRequestID == owner {
            if confirmedRequestID == owner {
                return presentedDestination == destination && requestedDestination == nil
            }
            guard !Task.isCancelled, ContinuousClock.now < deadline else { break }
            do {
                try await Task.sleep(for: .milliseconds(25))
            } catch { break }
        }
        if latestRequestID == owner, requestedDestination == destination { requestedDestination = nil }
        return false
    }
}


public extension Notification.Name {
    static let skybridgePresentSettingsWindow = Notification.Name("com.skybridge.menuBar.openSettings")
}
