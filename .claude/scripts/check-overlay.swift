#!/usr/bin/env swift
// Is the lyra overlay window up and drawing? (#377, #407)
//
//   swift .claude/scripts/check-overlay.swift [--pid <pid>] [--no-wallpaper] [--no-liveness] [--interval <seconds>]
//   swift .claude/scripts/check-overlay.swift --classify <first.png> [<second.png>]
//
// Three stages per lyra window: its structure (no permission needed), the
// Screen Recording permission of whatever runs this script, then the pixels of
// two captures taken `--interval` seconds apart. The exit code names the first
// failure; the table is in .claude/rules/dev-verification.md.
// `kCGWindowMemoryUsage`, which the old check compared with width x height, is
// a WindowServer internal that read 2432 for a healthy 1920x1080 window on
// macOS 27.2.1, so it is no longer read.
import CoreGraphics
import Foundation
import ImageIO

enum Verdict: Int32 {
    case pass = 0
    case error = 1
    case noWindow = 2
    case structure = 3
    case blank = 4
    case frozen = 5
    case noPermission = 6
    case captureFailed = 7
    case transparent = 8

    var label: String {
        switch self {
        case .pass: "OK"
        case .error: "FAIL[1 error]"
        case .noWindow: "FAIL[2 no window]"
        case .structure: "FAIL[3 structure]"
        case .blank: "FAIL[4 blank]"
        case .frozen: "FAIL[5 frozen]"
        case .noPermission: "FAIL[6 no capture permission]"
        case .captureFailed: "FAIL[7 capture failed]"
        case .transparent: "FAIL[8 transparent]"
        }
    }
}

struct Outcome {
    let verdict: Verdict
    let detail: String
}

struct Options {
    var pid: Int32?
    var wallpaper = true
    var liveness = true
    var interval = 1.5
    var classify: [String] = []
}

// MARK: - Options

func parsed(_ arguments: ArraySlice<String>, into options: Options = Options()) -> Options? {
    guard let flag = arguments.first else { return options }
    let rest = arguments.dropFirst()
    var next = options
    switch flag {
    case "--no-wallpaper": next.wallpaper = false
    case "--no-liveness": next.liveness = false
    case "--pid":
        guard let value = rest.first.flatMap({ Int32($0) }), value > 0 else { return nil }
        next.pid = value
        return parsed(rest.dropFirst(), into: next)
    case "--interval":
        guard let value = rest.first.flatMap({ Double($0) }), value.isFinite, value > 0 else { return nil }
        next.interval = value
        return parsed(rest.dropFirst(), into: next)
    case "--classify":
        guard (1...2).contains(rest.count) else { return nil }
        next.classify = Array(rest)
        return next
    default: return nil
    }
    return parsed(rest, into: next)
}

// MARK: - Structure

struct OverlayWindow {
    let id: CGWindowID
    let pid: Int32
    let bounds: CGRect
    let alpha: Double
    let isOnscreen: Bool
    let layer: Int
    let sharingState: Int
}

func lyraWindows(pid: Int32?) -> [OverlayWindow] {
    let all = CGWindowListCopyWindowInfo(.optionAll, kCGNullWindowID) as? [[String: Any]] ?? []
    return all.compactMap { info in
        guard info[kCGWindowOwnerName as String] as? String == "lyra",
            let id = info[kCGWindowNumber as String] as? Int,
            let owner = info[kCGWindowOwnerPID as String] as? Int,
            pid.map({ $0 == Int32(owner) }) ?? true,
            let boundsInfo = info[kCGWindowBounds as String] as? NSDictionary,
            let bounds = CGRect(dictionaryRepresentation: boundsInfo)
        else { return nil }
        return OverlayWindow(
            id: CGWindowID(id), pid: Int32(owner), bounds: bounds,
            alpha: info[kCGWindowAlpha as String] as? Double ?? 0,
            isOnscreen: info[kCGWindowIsOnscreen as String] as? Bool ?? false,
            layer: info[kCGWindowLayer as String] as? Int ?? 0,
            sharingState: info[kCGWindowSharingState as String] as? Int ?? 0)
    }
}

func displayBounds() -> [CGRect] {
    var count: UInt32 = 0
    guard CGGetActiveDisplayList(0, nil, &count) == .success, count > 0 else { return [] }
    var ids = [CGDirectDisplayID](repeating: 0, count: Int(count))
    guard CGGetActiveDisplayList(count, &ids, &count) == .success else { return [] }
    return ids.prefix(Int(count)).map(CGDisplayBounds)
}

/// Everything that is wrong with the window's placement, empty when it sits
/// where `AppWindow` puts it: on screen, visible, covering one display exactly,
/// one level above the desktop, and capturable.
func structuralProblems(of window: OverlayWindow) -> [String] {
    let expectedLayer = Int(CGWindowLevelForKey(.desktopWindow)) + 1
    let close = { (a: CGFloat, b: CGFloat) in abs(a - b) <= 1 }
    let matchesDisplay = displayBounds().contains {
        close($0.minX, window.bounds.minX) && close($0.minY, window.bounds.minY)
            && close($0.width, window.bounds.width) && close($0.height, window.bounds.height)
    }
    return [
        window.isOnscreen ? nil : "not on screen",
        window.alpha > 0 ? nil : "alpha is 0",
        matchesDisplay ? nil : "bounds \(window.bounds) match no display",
        window.layer == expectedLayer ? nil : "layer \(window.layer), expected \(expectedLayer)",
        window.sharingState != 0 ? nil : "sharing state is none, so captures come back black",
    ].compactMap { $0 }
}

// MARK: - Pixels

/// The capture shrunk to a small grid (CoreGraphics averages the pixels it
/// drops), keeping only the centre that #373 sampled: away from the header in
/// the top-left band and a top or bottom spectrum. Lyrics columns and the
/// ripple can still cross it, which is why a frame counts as dark only when
/// almost nothing in it is lit.
struct Frame {
    static let gridWidth = 96
    /// RGBA, premultiplied, one entry per grid cell of the centre region.
    let cells: [[UInt8]]

    var litFraction: Double {
        Double(cells.filter { Int($0[0]) + Int($0[1]) + Int($0[2]) > 24 }.count) / Double(max(cells.count, 1))
    }

    var meanAlpha: Double {
        Double(cells.reduce(0) { $0 + Int($1[3]) }) / Double(max(cells.count, 1))
    }

    /// Mean per-channel absolute difference over the centre, 0…255.
    func difference(from other: Frame) -> Double {
        let total = zip(cells, other.cells).reduce(0) { sum, pair in
            sum + (0..<3).reduce(0) { $0 + abs(Int(pair.0[$1]) - Int(pair.1[$1])) }
        }
        return Double(total) / Double(max(cells.count, 1) * 3)
    }
}

func frame(at url: URL) -> Frame? {
    guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
        let image = CGImageSourceCreateImageAtIndex(source, 0, nil), image.width > 0
    else { return nil }
    let width = Frame.gridWidth
    let height = max(1, Int((Double(width) * Double(image.height) / Double(image.width)).rounded()))
    guard let space = CGColorSpace(name: CGColorSpace.sRGB),
        let context = CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
            space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
    else { return nil }
    context.interpolationQuality = .high
    context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
    guard let data = context.data else { return nil }
    let bytes = UnsafeRawBufferPointer(start: data, count: width * height * 4)
    let cells = (height * 6 / 24..<height * 18 / 24).flatMap { y in
        (width * 5 / 24..<width * 19 / 24).map { x in Array(bytes[(y * width + x) * 4..<(y * width + x) * 4 + 4]) }
    }
    return Frame(cells: cells)
}

func pixelOutcome(first: Frame, second: Frame?) -> Outcome {
    let stats = String(format: "lit=%.2f alpha=%.0f", first.litFraction, first.meanAlpha)
    guard first.meanAlpha >= 255 * 0.1 else {
        return Outcome(
            verdict: .transparent,
            detail: "\(stats): the centre is see-through, so no wallpaper layer is attached. "
                + "Expected when the config sets no wallpaper; rerun with --no-wallpaper then.")
    }
    let dark = first.litFraction < 0.02 && (second?.litFraction ?? 0) < 0.02
    guard let second else {
        return dark
            ? Outcome(verdict: .blank, detail: "\(stats): the centre is black")
            : Outcome(verdict: .pass, detail: "\(stats) (liveness not checked)")
    }
    let difference = first.difference(from: second)
    let detail = stats + String(format: " diff=%.1f", difference)
    let moving = difference >= 1
    switch (dark, moving) {
    case (true, false): return Outcome(verdict: .blank, detail: "\(detail): black, and nothing changed between the captures")
    case (false, false):
        return Outcome(
            verdict: .frozen,
            detail: "\(detail): nothing changed between the captures. Expected while the occlusion pause, "
                + "system sleep or a dimmed display holds the wallpaper")
    case (true, true): return Outcome(verdict: .pass, detail: "\(detail) (a dark scene, but it is moving)")
    case (false, true): return Outcome(verdict: .pass, detail: detail)
    }
}

// MARK: - Capture

func capture(_ window: OverlayWindow, into directory: URL, name: String) -> Frame? {
    let url = directory.appendingPathComponent(name)
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
    process.arguments = ["-x", "-o", "-l\(window.id)", url.path]
    process.standardOutput = FileHandle.nullDevice
    process.standardError = FileHandle.nullDevice
    guard (try? process.run()) != nil else { return nil }
    process.waitUntilExit()
    guard process.terminationStatus == 0 else { return nil }
    return frame(at: url)
}

func outcome(for window: OverlayWindow, options: Options) -> Outcome {
    let problems = structuralProblems(of: window)
    guard problems.isEmpty else { return Outcome(verdict: .structure, detail: problems.joined(separator: "; ")) }
    guard options.wallpaper else { return Outcome(verdict: .pass, detail: "structure only (--no-wallpaper)") }
    guard CGPreflightScreenCaptureAccess() else {
        return Outcome(
            verdict: .noPermission,
            detail: "structure OK, pixels not checked: the app running this script (terminal, "
                + "Claude Code, ssh) has no Screen Recording permission")
    }
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent("check-overlay-\(UUID().uuidString)")
    guard (try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)) != nil else {
        return Outcome(verdict: .error, detail: "could not create \(directory.path)")
    }
    // The captures show the overlay's contents (wallpaper, lyrics, track): never keep them.
    defer { try? FileManager.default.removeItem(at: directory) }
    guard let first = capture(window, into: directory, name: "first.png") else {
        return Outcome(verdict: .captureFailed, detail: "screencapture -l\(window.id) failed")
    }
    guard options.liveness else { return pixelOutcome(first: first, second: nil) }
    Thread.sleep(forTimeInterval: options.interval)
    guard let second = capture(window, into: directory, name: "second.png") else {
        return Outcome(verdict: .captureFailed, detail: "the second screencapture -l\(window.id) failed")
    }
    return pixelOutcome(first: first, second: second)
}

// MARK: - Main

let usage = """
    usage: check-overlay.swift [--pid <pid>] [--no-wallpaper] [--no-liveness] [--interval <seconds>]
           check-overlay.swift --classify <first.png> [<second.png>]
    """

guard let options = parsed(CommandLine.arguments.dropFirst()) else {
    FileHandle.standardError.write(Data((usage + "\n").utf8))
    exit(Verdict.error.rawValue)
}

guard options.classify.isEmpty else {
    let frames = options.classify.map { frame(at: URL(fileURLWithPath: $0)) }
    guard let first = frames[0], frames.allSatisfy({ $0 != nil }) else {
        print("\(Verdict.error.label): could not read \(options.classify.joined(separator: ", "))")
        exit(Verdict.error.rawValue)
    }
    let result = pixelOutcome(first: first, second: frames.count == 2 ? frames[1] : nil)
    print("\(result.verdict.label): \(result.detail)")
    exit(result.verdict.rawValue)
}

let windows = lyraWindows(pid: options.pid)
guard !windows.isEmpty else {
    print("\(Verdict.noWindow.label): no lyra window found" + (options.pid.map { " for PID=\($0)" } ?? ""))
    exit(Verdict.noWindow.rawValue)
}
if windows.count > 1 {
    print("WARN: \(windows.count) lyra windows; are the debug and the installed builds both running? (--pid picks one)")
}
let results = windows.map { window in
    let result = outcome(for: window, options: options)
    let size = "\(Int(window.bounds.width))x\(Int(window.bounds.height))"
    print("\(result.verdict.label): lyra overlay (PID=\(window.pid) window=\(window.id) \(size)) \(result.detail)")
    return result.verdict
}
exit(results.first { $0 != .pass }?.rawValue ?? Verdict.pass.rawValue)
