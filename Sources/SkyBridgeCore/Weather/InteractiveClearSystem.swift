#if os(macOS)
import SwiftUI
import AppKit
import SkyBridgeWeatherRendering

public typealias DynamicClearZone = SkyBridgeWeatherRendering.DynamicClearZone
public typealias MouseTrailTracker = SkyBridgeWeatherRendering.MouseTrailTracker
public typealias InteractiveClearManager = SkyBridgeWeatherRendering.InteractiveClearManager

// MARK: - 🖱️ 鼠标跟踪视图

/// 全屏鼠标跟踪视图
public struct InteractiveMouseTrackingView: NSViewRepresentable {
    let onMouseSample: (CGPoint, TimeInterval) -> Void
    let onMouseExit: (() -> Void)?
    let onWindowActivity: ((Bool) -> Void)?

    public init(onMouseExit: (() -> Void)? = nil, onMouseMove: @escaping (CGPoint) -> Void) {
        self.init(onMouseExit: onMouseExit, onMouseSample: { point, _ in onMouseMove(point) })
    }

    public init(onMouseExit: (() -> Void)?, onWindowActivity: ((Bool) -> Void)? = nil,
                onMouseSample: @escaping (CGPoint, TimeInterval) -> Void) {
        self.onWindowActivity = onWindowActivity
        self.onMouseSample = onMouseSample
        self.onMouseExit = onMouseExit
    }

    public func makeNSView(context: Context) -> NSView {
        let view = MouseTrackingNSView()
        view.onMouseSample = onMouseSample
        view.onMouseExit = onMouseExit
        view.onWindowActivity = onWindowActivity
        return view
    }

    public func updateNSView(_ nsView: NSView, context: Context) {
        guard let view = nsView as? MouseTrackingNSView else { return }
        view.onMouseSample = onMouseSample
        view.onMouseExit = onMouseExit
        view.onWindowActivity = onWindowActivity
    }
}

final class MouseTrackingNSView: NSView {
    var onMouseSample: ((CGPoint, TimeInterval) -> Void)?
    var onMouseExit: (() -> Void)?
    var onWindowActivity: ((Bool) -> Void)?
    private var windowActive = false
    private var activityUpdateScheduled = false
    private var resetPointerAfterMove = false
    private static let activityNotifications = [NSWindow.didBecomeKeyNotification, NSWindow.didResignKeyNotification,
                                                NSWindow.didChangeOcclusionStateNotification]
    private var monitor: Any?
    private var exitArea: NSTrackingArea?
    private var isTrackingPointer = false

    // Both the Canvas and Metal fog layers use a top-left origin in view points.
    override var isFlipped: Bool { true }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        if let monitor {
            NSEvent.removeMonitor(monitor)
            self.monitor = nil
        }
        if let window {
            for name in Self.activityNotifications {
                NotificationCenter.default.removeObserver(self, name: name, object: window)
            }
        }
        if window != nil && window !== newWindow { resetPointerAfterMove = true }
        syncWindowActivity()
        super.viewWillMove(toWindow: newWindow)
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard let window else { return }
        window.acceptsMouseMovedEvents = true
        for name in Self.activityNotifications {
            NotificationCenter.default.addObserver(self, selector: #selector(syncWindowActivity),
                                                   name: name, object: window)
        }
        syncWindowActivity()
        // The fog sits behind interactive controls. Observe moves in its own window
        // while leaving clicks, scrolling and the responder chain with those controls.
        monitor = NSEvent.addLocalMonitorForEvents(matching: .mouseMoved) { [weak self] event in
            self?.track(event)
            return event
        }
    }

    @objc private func syncWindowActivity() {
        // AppKit may attach, reparent and notify the view inside one SwiftUI update.
        // Publish only the resulting window state after that transaction has finished.
        guard !activityUpdateScheduled else { return }
        activityUpdateScheduled = true
        DispatchQueue.main.async { [self] in
            activityUpdateScheduled = false
            if resetPointerAfterMove {
                resetPointerAfterMove = false
                endTracking()
            }
            setWindowActive(window?.isKeyWindow == true && window?.occlusionState.contains(.visible) == true)
        }
    }

    private func setWindowActive(_ active: Bool) {
        guard active != windowActive else { return }
        windowActive = active
        if !active { endTracking() }
        onWindowActivity?(active)
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let exitArea { removeTrackingArea(exitArea) }
        let area = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
                                  owner: self, userInfo: nil)
        addTrackingArea(area)
        exitArea = area
    }

    func location(for event: NSEvent) -> CGPoint? {
        guard let window, event.window === window else { return nil }
        let point = convert(event.locationInWindow, from: nil)
        return bounds.contains(point) && visibleRect.contains(point) ? point : nil
    }

    private func track(_ event: NSEvent) {
        guard window?.isKeyWindow == true, let point = location(for: event) else {
            endTracking()
            return
        }
        isTrackingPointer = true
        onMouseSample?(point, event.timestamp)
    }

    override func mouseExited(with event: NSEvent) { endTracking() }

    private func endTracking() {
        guard isTrackingPointer else { return }
        isTrackingPointer = false
        onMouseExit?()
    }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

// MARK: - 🎨 可视化调试视图（可选）

@available(macOS 14.0, *)
public struct ClearZoneDebugView: View {
    @ObservedObject var manager: InteractiveClearManager

    public init(manager: InteractiveClearManager) {
        self.manager = manager
    }

    public var body: some View {
        Canvas { context, size in
            for zone in manager.clearZones {
 // 绘制清空区域（调试用）
                let rect = CGRect(
                    x: zone.center.x - zone.radius,
                    y: zone.center.y - zone.radius,
                    width: zone.radius * 2,
                    height: zone.radius * 2
                )

                let gradient = Gradient(colors: [
                    Color.red.opacity(Double(zone.strength) * 0.3),
                    Color.red.opacity(0)
                ])

                context.fill(
                    Path(ellipseIn: rect),
                    with: .radialGradient(
                        gradient,
                        center: zone.center,
                        startRadius: 0,
                        endRadius: zone.radius
                    )
                )

 // 显示信息
                context.draw(
                    Text("\(Int(zone.strength * 100))%")
                        .font(.caption)
                        .foregroundColor(.white),
                    at: zone.center
                )
            }
        }
    }
}
// 保持文件末尾仅包含调试视图定义
#endif
