import AppKit
import ApplicationServices
import Foundation
import ImageIO
import UniformTypeIdentifiers

// Capture the native split-view column at its actual position and window scale.
func attribute(_ node: AXUIElement, _ key: String) -> AnyObject? {
    var value: AnyObject?
    guard AXUIElementCopyAttributeValue(node, key as CFString, &value) == .success else { return nil }
    return value
}

func rectangle(_ node: AXUIElement) -> CGRect? {
    guard let position = attribute(node, kAXPositionAttribute),
          let size = attribute(node, kAXSizeAttribute),
          CFGetTypeID(position) == AXValueGetTypeID(), CFGetTypeID(size) == AXValueGetTypeID() else { return nil }
    var origin = CGPoint.zero
    var extent = CGSize.zero
    guard AXValueGetValue(position as! AXValue, .cgPoint, &origin),
          AXValueGetValue(size as! AXValue, .cgSize, &extent) else { return nil }
    return CGRect(origin: origin, size: extent)
}

func children(_ node: AXUIElement) -> [AXUIElement] {
    attribute(node, kAXChildrenAttribute) as? [AXUIElement] ?? []
}

func sidebar(in window: AXUIElement, frame: CGRect) -> CGRect? {
    var pending = [window]
    while let node = pending.popLast() {
        let items = children(node)
        if attribute(node, kAXRoleAttribute) as? String == kAXSplitGroupRole {
            let columns = items.compactMap(rectangle).filter {
                $0.minX >= frame.minX && $0.minX - frame.minX < 32 &&
                $0.width >= 48 && $0.width <= frame.width * 0.45 && $0.height > frame.height * 0.75
            }
            if columns.count == 1 { return columns[0] }
        }
        pending.append(contentsOf: items)
    }
    return nil
}

enum CaptureError: Error { case missingWindow, ambiguousWindow, captureFailed, encodingFailed }

func capture(to destination: URL) throws {
    guard NSRunningApplication.runningApplications(withBundleIdentifier: "com.skybridge.compass.pro").count == 1,
          let app = NSRunningApplication.runningApplications(withBundleIdentifier: "com.skybridge.compass.pro").first,
          let windows = attribute(AXUIElementCreateApplication(app.processIdentifier), kAXWindowsAttribute) as? [AXUIElement],
          let listed = CGWindowListCopyWindowInfo(.optionOnScreenOnly, kCGNullWindowID) as? [[String: Any]] else {
        throw CaptureError.missingWindow
    }
    let candidates = windows.compactMap { window -> (CGRect, CGRect, UInt32)? in
        guard let frame = rectangle(window), let pane = sidebar(in: window, frame: frame),
              let title = attribute(window, kAXTitleAttribute) as? String, !title.isEmpty else { return nil }
        let matches = listed.filter {
            ($0[kCGWindowOwnerPID as String] as? Int32) == app.processIdentifier &&
            ($0[kCGWindowName as String] as? String) == title
        }
        guard matches.count == 1, let id = matches[0][kCGWindowNumber as String] as? UInt32 else { return nil }
        return (frame, pane, id)
    }
    guard candidates.count == 1, let (frame, pane, id) = candidates.first else { throw CaptureError.ambiguousWindow }
    // Keep the outer edge and its surrounding inset on both sides. An expanded
    // 280-point column can begin eight points inside a modern macOS window.
    let inset = pane.minX - frame.minX
    let width = min(frame.width, pane.maxX - frame.minX + max(2, inset))
    let scratch = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: false,
                                           attributes: [.posixPermissions: 0o700])
    defer { try? FileManager.default.removeItem(at: scratch) }
    let grab = scratch.appendingPathComponent("window.png")
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
    process.arguments = ["-x", "-o", "-l", String(id), grab.path]
    try process.run()
    process.waitUntilExit()
    guard process.terminationStatus == 0, let data = CGImageSourceCreateWithURL(grab as CFURL, nil),
          let full = CGImageSourceCreateImageAtIndex(data, 0, nil),
          let crop = full.cropping(to: CGRect(x: 0, y: 0, width: ceil(width * CGFloat(full.width) / frame.width),
                                              height: CGFloat(full.height))) else { throw CaptureError.captureFailed }
    guard let png = CGImageDestinationCreateWithURL(destination as CFURL, UTType.png.identifier as CFString, 1, nil)
    else { throw CaptureError.encodingFailed }
    CGImageDestinationAddImage(png, crop, nil)
    guard CGImageDestinationFinalize(png) else { throw CaptureError.encodingFailed }
    let geometry = ["leftInset": inset, "topInset": pane.minY - frame.minY,
                    "bottomInset": frame.maxY - pane.maxY, "columnWidth": pane.width, "columnHeight": pane.height]
    FileHandle.standardOutput.write(try JSONSerialization.data(withJSONObject: geometry, options: [.sortedKeys]))
}

guard CommandLine.arguments.count == 2 else {
    FileHandle.standardError.write(Data("Usage: swift Scripts/capture_mac_sidebar.swift OUTPUT.png\n".utf8))
    exit(2)
}
let destination = URL(fileURLWithPath: CommandLine.arguments[1])
guard !FileManager.default.fileExists(atPath: destination.path) else { exit(2) }
do {
    try capture(to: destination)
} catch {
    FileHandle.standardError.write(Data("Sidebar capture failed: \(error)\n".utf8))
    exit(1)
}
