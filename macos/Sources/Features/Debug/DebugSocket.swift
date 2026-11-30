import AppKit

import GhosttyKit


/// A Unix socket for inspecting and driving the app from a script: what each
/// terminal shows and where it sits, which view a click would reach, synthetic
/// keys and mouse input, and window snapshots. It exists so a coding agent can
/// see and test UI changes without Screen Recording or Accessibility access.
///
/// Off unless turned on one of two ways: `GHOSTTY_DEBUG_SOCKET` names a socket
/// path at launch (full access, for isolated test builds), or the app calls
/// `start(path:access:)` at runtime (a setting, which can also make it
/// view-only, and `stop()` turns it off again). One socket at a time, and the
/// environment's wins. The protocol is one JSON object per line each way:
/// `{"cmd": "dump"}` → `{"ok": true, ...}`. Coordinates are points from the
/// top-left of a window's content view.
final class DebugSocket {
    /// What a client may do.
    enum Access: Equatable {
        /// Every command, synthetic input and menu items included.
        case full
        /// Only commands that look (`viewCommands`, plus the app's own in
        /// `extra`); snapshots go to their default temporary paths, never to
        /// a path the client names.
        case viewOnly(extra: Set<String>)

        var name: String {
            switch self {
            case .full: return "full"
            case .viewOnly: return "view"
            }
        }
    }

    /// Upstream's commands that change nothing but a temporary snapshot file.
    static let viewCommands: Set<String> = ["ping", "dump", "text", "wait", "views", "layers", "hit", "snap", "record"]

    static private(set) var shared: DebugSocket?

    /// Whether synthetic input may go on: input that plays out over time
    /// (`type`, `key` with gaps, `drag`) stops when the socket is turned
    /// off or down to view-only mid-way. Main thread only.
    static var allowsInput: Bool {
        guard let current = shared else { return false }
        return !current.closed && current.access == .full
    }

    static func startIfRequested() {
        guard let path = ProcessInfo.processInfo.environment["GHOSTTY_DEBUG_SOCKET"],
              !path.isEmpty, shared == nil else { return }
        let server = DebugSocket(path: path, access: .full, fromEnvironment: true)
        if server.bindAndListen() {
            shared = server
        } else {
            Ghostty.logger.warning("debug socket: could not listen on \(path, privacy: .public)")
        }
    }

    /// Listen on `path` with `access`, replacing a socket an earlier call
    /// opened, or just change the access of one already on `path`. Main
    /// thread only. False when it can't listen there, or when the
    /// environment's socket is up (the test build that asked for it keeps it).
    @discardableResult
    static func start(path: String, access: Access) -> Bool {
        if let current = shared {
            if current.fromEnvironment { return false }
            if current.path == path {
                current.access = access
                return true
            }
            stop()
        }
        let server = DebugSocket(path: path, access: access, fromEnvironment: false)
        guard server.bindAndListen() else {
            Ghostty.logger.warning("debug socket: could not listen on \(path, privacy: .public)")
            return false
        }
        shared = server
        return true
    }

    /// Close the socket `start` opened and refuse its clients' further
    /// requests. The environment's socket stays. Main thread only.
    static func stop() {
        guard let current = shared, !current.fromEnvironment else { return }
        shared = nil
        current.shutDown()
    }

    let path: String
    /// Read and changed on the main thread only, like `closed`.
    private(set) var access: Access
    private var closed = false
    let fromEnvironment: Bool
    private var source: DispatchSourceRead?
    /// The socket file this bound, so `shutDown` never removes a newer one.
    private var boundFile: (dev: dev_t, ino: ino_t)?
    /// Connected clients, so `shutDown` can wake each blocked `read`.
    private let clientsLock = NSLock()
    private var clients = Set<Int32>()
    private static let acceptQueue = DispatchQueue(label: "ghostty.debug-socket")

    private init(path: String, access: Access, fromEnvironment: Bool) {
        self.path = path
        self.access = access
        self.fromEnvironment = fromEnvironment
    }

    private func bindAndListen() -> Bool {
        // Replace a stale socket, but never some other file at that path, nor
        // a live app's socket. The variable stays in the environment (the Zig
        // core holds on to it, so unsetenv breaks startup), so shells in this
        // app inherit it and an app started from one would otherwise take over.
        var info = stat()
        if lstat(path, &info) == 0 {
            guard info.st_mode & S_IFMT == S_IFSOCK, !Self.isLive(path) else { return false }
            unlink(path)
        }
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return false }
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8)
        guard bytes.count < MemoryLayout.size(ofValue: addr.sun_path) else {
            close(fd)
            return false
        }
        withUnsafeMutableBytes(of: &addr.sun_path) { $0.copyBytes(from: bytes) }
        // Owner-only from the moment it exists.
        let oldMask = umask(0o077)
        let bound = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        umask(oldMask)
        guard bound == 0, listen(fd, 8) == 0 else {
            close(fd)
            return false
        }
        chmod(path, 0o600)
        var boundInfo = stat()
        if lstat(path, &boundInfo) == 0 { boundFile = (boundInfo.st_dev, boundInfo.st_ino) }
        // A dispatch source rather than a thread blocked in accept, so `stop`
        // can close the socket: closing a descriptor doesn't wake an accept.
        _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK)
        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: Self.acceptQueue)
        source.setEventHandler { [weak self] in self?.acceptPending(fd) }
        source.setCancelHandler { close(fd) }
        source.resume()
        self.source = source
        return true
    }

    private func shutDown() {
        closed = true
        source?.cancel()
        source = nil
        var info = stat()
        if let file = boundFile, lstat(path, &info) == 0,
           info.st_dev == file.dev, info.st_ino == file.ino {
            unlink(path)
        }
        // Idle clients would otherwise hold their threads until they hang up.
        clientsLock.lock()
        clients.forEach { _ = shutdown($0, SHUT_RDWR) }
        clientsLock.unlock()
    }

    /// Whether an app is listening on `path`.
    private static func isLive(_ path: String) -> Bool {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutableBytes(of: &addr.sun_path) { $0.copyBytes(from: Array(path.utf8).prefix($0.count - 1)) }
        return withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) == 0
            }
        }
    }

    private func acceptPending(_ listenFD: Int32) {
        while true {
            let client = accept(listenFD, nil, nil)
            if client < 0 {
                if errno == EINTR { continue }
                return  // EAGAIN: none left until the source fires again.
            }
            // Accepted sockets inherit the listener's O_NONBLOCK; serve blocks.
            _ = fcntl(client, F_SETFL, fcntl(client, F_GETFL) & ~O_NONBLOCK)
            var on: Int32 = 1
            setsockopt(client, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
            clientsLock.lock()
            clients.insert(client)
            clientsLock.unlock()
            // A thread each, not the global queue: a client blocks its thread
            // in read, and GCD caps how many it gives out.
            let thread = Thread { self.serve(client) }
            thread.name = "ghostty.debug-socket.client"
            thread.start()
        }
    }

    /// Answers each request line on `fd` in turn, running it on the main thread.
    private func serve(_ fd: Int32) {
        defer {
            // Under the lock, so `shutDown` never shuts a reused descriptor.
            clientsLock.lock()
            clients.remove(fd)
            close(fd)
            clientsLock.unlock()
        }
        var pending = Data()
        var chunk = [UInt8](repeating: 0, count: 65536)
        while true {
            let count = read(fd, &chunk, chunk.count)
            if count <= 0 { return }
            pending.append(chunk, count: count)
            while let newline = pending.firstIndex(of: 0x0A) {
                let line = pending[pending.startIndex..<newline]
                pending = Data(pending[pending.index(after: newline)...])
                guard !line.isEmpty else { continue }
                let (body, open) = respond(to: Data(line), from: fd)
                var reply = body
                reply.append(0x0A)
                let sent = reply.withUnsafeBytes { raw -> Bool in
                    var offset = 0
                    while offset < raw.count {
                        let written = write(fd, raw.baseAddress! + offset, raw.count - offset)
                        if written <= 0 { return false }
                        offset += written
                    }
                    return true
                }
                if !sent || !open { return }
            }
        }
    }

    /// The reply to one request line, and whether to keep the connection.
    /// Whether the client on `fd` is still there: a hung-up peer reads as end
    /// of file. Main thread, while that client's thread waits for its reply.
    private static func connected(_ fd: Int32) -> Bool {
        var byte: UInt8 = 0
        return recv(fd, &byte, 1, MSG_PEEK | MSG_DONTWAIT) != 0
    }

    private func respond(to line: Data, from fd: Int32) -> (Data, Bool) {
        var result: [String: Any]
        var open = true
        if let request = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any],
           let cmd = request["cmd"] as? String {
            let done = DispatchSemaphore(value: 0)
            var answer: [String: Any] = [:]
            DispatchQueue.main.async {
                if self.closed {
                    open = false
                    answer = ["ok": false, "error": "the debug socket was turned off"]
                    done.signal()
                    return
                }
                var args = request
                if case .viewOnly(let extra) = self.access {
                    guard Self.viewCommands.contains(cmd) || extra.contains(cmd) else {
                        answer = ["ok": false, "error": "\(cmd) needs full access; this debug socket is view-only"]
                        done.signal()
                        return
                    }
                    args["path"] = nil
                    args["dir"] = nil
                }
                let access = self.access.name
                DebugCommands.run(
                    cmd, args,
                    allowed: { !self.closed && self.access == .full },
                    wanted: { Self.connected(fd) }
                ) { reply in
                    answer = reply
                    if cmd == "ping" { answer["access"] = access }
                    done.signal()
                }
            }
            done.wait()
            result = answer
        } else {
            result = ["ok": false, "error": "expected a JSON object with a \"cmd\" string"]
        }
        // NaN or infinity raises an Objective-C exception that `try?` can't catch.
        guard JSONSerialization.isValidJSONObject(result),
              let data = try? JSONSerialization.data(withJSONObject: result, options: [.sortedKeys])
        else { return (Data(#"{"ok":false,"error":"reply was not JSON-serializable"}"#.utf8), open) }
        return (data, open)
    }
}

/// The socket's commands. Each runs on the main thread and calls `reply`
/// exactly once, possibly later (input with pauses, recordings, waits).
enum DebugCommands {
    typealias Reply = ([String: Any]) -> Void

    struct Failure: Error {
        let message: String
        init(_ message: String) { self.message = message }
    }

    /// Commands that act on the UI. They run one at a time, in arrival order,
    /// so input from parallel clients never interleaves within a command
    /// (keystrokes of two `type`s mixed into one terminal).
    static let drivingCommands: Set<String> = [
        "key", "type", "click", "drag", "move", "scroll", "activate", "focus",
        "menu", "press", "settings", "sidebar", "peek",
    ]
    /// Main thread only: whether a driving command is playing, and those waiting.
    private static var driving = false
    private static var waitingToDrive: [() -> Void] = []

    /// `allowed` says whether the socket the request came in on may still
    /// drive the app, `wanted` whether its client is still waiting: a driving
    /// command checks both when its turn comes, so one that waited out a
    /// downgrade, or whose client gave up (and may retry), never acts late.
    static func run(
        _ cmd: String,
        _ args: [String: Any],
        allowed: @escaping () -> Bool,
        wanted: @escaping () -> Bool,
        reply: @escaping Reply
    ) {
        guard drivingCommands.contains(cmd) else {
            perform(cmd, args, reply: reply)
            return
        }
        let start = {
            driving = true
            var replied = false
            let complete: Reply = { body in
                guard !replied else {
                    assertionFailure("debug command \(cmd) replied twice")
                    return
                }
                replied = true
                reply(body)
                driving = false
                // Async, not nested: whatever the finished command queued on
                // the main thread (a menu action, a button click) runs first.
                if !waitingToDrive.isEmpty {
                    let next = waitingToDrive.removeFirst()
                    DispatchQueue.main.async(execute: next)
                }
            }
            if !wanted() {
                complete(["ok": false, "error": "the client left before \(cmd)'s turn"])
            } else if !allowed() {
                complete(["ok": false, "error": "\(cmd) needs full access; this debug socket is view-only"])
            } else {
                perform(cmd, args, reply: complete)
            }
        }
        if driving {
            waitingToDrive.append(start)
        } else {
            start()
        }
    }

    /// Runs one command; calls `reply` exactly once, errors included.
    private static func perform(_ cmd: String, _ args: [String: Any], reply: @escaping Reply) {
        let finish: Reply = { body in
            var body = body
            body["ok"] = body["ok"] ?? true
            reply(body)
        }
        do {
            switch cmd {
            case "ping":
                finish(["pid": ProcessInfo.processInfo.processIdentifier,
                        "bundle": Bundle.main.bundleIdentifier ?? "",
                        "active": NSApp.isActive])
            case "dump": finish(["windows": terminalWindows().enumerated().map { windowInfo($1, index: $0) }])
            case "text": try text(args, finish)
            case "wait": try waitForText(args, finish)
            case "views": finish(try viewTree(args))
            case "layers": finish(try layerTree(args))
            case "hit": finish(try hit(args))
            case "activate": try activate(args, finish)
            case "focus": try focus(args, finish)
            case "key": try DebugInput.keys(args, finish)
            case "type": try DebugInput.typeText(args, finish)
            case "click": try DebugInput.click(args, finish)
            case "drag": try DebugInput.drag(args, finish)
            case "move": try DebugInput.move(args, finish)
            case "scroll": try DebugInput.scroll(args, finish)
            case "snap": try DebugSnapshot.snapFresh(args, finish)
            case "record": try DebugSnapshot.record(args, finish)
            case "menu": try performMenu(args, finish)
            case "press": try pressButton(args, finish)
            default:
                // pcode's own commands (`peek`), when its code is built in.
                guard try PCodeHooks.shared.debugCommand(cmd, args, finish) else {
                    throw Failure("unknown command \(cmd)")
                }
            }
        } catch let failure as Failure {
            reply(["ok": false, "error": failure.message])
        } catch {
            reply(["ok": false, "error": "\(error)"])
        }
    }

    // MARK: Menus and dialogs

    /// Titles compared without a trailing ellipsis ("…" or "...").
    private static func sameTitle(_ a: String, _ b: String) -> Bool {
        func bare(_ s: String) -> String {
            var s = s.trimmingCharacters(in: .whitespaces)
            for suffix in ["…", "..."] where s.hasSuffix(suffix) { s.removeLast(suffix.count) }
            return s.lowercased()
        }
        return bare(a) == bare(b)
    }

    /// `{"cmd": "menu", "title": "Restart Pcode…"}`: perform a main-menu
    /// item, as choosing it would. Replies first: the action may open a
    /// modal dialog (answer it with `press`).
    static func performMenu(_ args: [String: Any], _ finish: @escaping Reply) throws {
        guard let title = args["title"] as? String else { throw Failure("menu needs a title") }
        func find(_ menu: NSMenu) -> NSMenuItem? {
            for item in menu.items {
                if !item.isSeparatorItem, sameTitle(item.title, title) { return item }
                if let sub = item.submenu, let found = find(sub) { return found }
            }
            return nil
        }
        guard let main = NSApp.mainMenu, let item = find(main), let menu = item.menu else {
            throw Failure("no menu item \(title)")
        }
        menu.update()
        guard item.isEnabled else { throw Failure("menu item \(item.title) is disabled") }
        // Queued before the reply, so it runs before the next driving command.
        DispatchQueue.main.async { menu.performActionForItem(at: menu.index(of: item)) }
        finish(["item": item.title])
    }

    /// `{"cmd": "press", "title": "Cancel"}`: click a button in a visible
    /// window, sheets and panels first (an alert's buttons included).
    static func pressButton(_ args: [String: Any], _ finish: @escaping Reply) throws {
        guard let title = args["title"] as? String else { throw Failure("press needs a title") }
        let windows = NSApp.windows.filter(\.isVisible)
        let ordered = windows.filter { $0.sheetParent != nil || $0 is NSPanel }
            + windows.filter { $0.sheetParent == nil && !($0 is NSPanel) }
        func find(_ view: NSView) -> NSButton? {
            if let button = view as? NSButton, sameTitle(button.title, title), button.isEnabled, !button.isHidden {
                return button
            }
            for sub in view.subviews { if let found = find(sub) { return found } }
            return nil
        }
        for window in ordered {
            guard let root = window.contentView?.superview ?? window.contentView,
                  let button = find(root) else { continue }
            DispatchQueue.main.async { button.performClick(nil) }
            finish(["button": button.title, "window": window.title])
            return
        }
        throw Failure("no button \(title)")
    }

    // MARK: Windows, surfaces, coordinates

    /// Visible windows front to back, those with a terminal first.
    static func terminalWindows() -> [NSWindow] {
        let visible = NSApp.orderedWindows.filter { $0.isVisible }
        return visible.filter { !surfaces(in: $0).isEmpty } + visible.filter { surfaces(in: $0).isEmpty }
    }

    static func window(_ args: [String: Any]) throws -> NSWindow {
        let windows = terminalWindows()
        if let index = args["window"] as? Int {
            guard windows.indices.contains(index) else { throw Failure("no window \(index)") }
            return windows[index]
        }
        if let id = args["surface"] as? String, let view = try? surface(id), let window = view.window {
            return window
        }
        if let key = NSApp.keyWindow, !surfaces(in: key).isEmpty { return key }
        guard let first = windows.first else { throw Failure("no visible window") }
        return first
    }

    static func surfaces(in window: NSWindow) -> [Ghostty.SurfaceView] {
        var found: [Ghostty.SurfaceView] = []
        func walk(_ view: NSView) {
            if let surface = view as? Ghostty.SurfaceView { found.append(surface) }
            view.subviews.forEach(walk)
        }
        if let root = window.contentView { walk(root) }
        return found
    }

    static func allSurfaces() -> [Ghostty.SurfaceView] {
        NSApp.windows.flatMap(surfaces(in:))
    }

    static func shortID(_ view: Ghostty.SurfaceView) -> String {
        String(view.id.uuidString.prefix(8)).lowercased()
    }

    /// A surface by ID prefix, or the focused one when `id` is nil.
    static func surface(_ id: String?) throws -> Ghostty.SurfaceView {
        let all = allSurfaces()
        if let id, !id.isEmpty {
            let matches = all.filter { $0.id.uuidString.lowercased().hasPrefix(id.lowercased()) }
            guard matches.count == 1 else {
                throw Failure(matches.isEmpty ? "no surface \(id)" : "surface \(id) is ambiguous")
            }
            return matches[0]
        }
        let key = NSApp.keyWindow ?? terminalWindows().first
        if let responder = key?.firstResponder as? Ghostty.SurfaceView { return responder }
        guard let first = key.map(surfaces(in:))?.first ?? all.first else { throw Failure("no surface") }
        return first
    }

    /// `rect` (in `view`'s coordinates) in top-left points of the window's content view.
    static func topLeftRect(_ rect: NSRect, of view: NSView) -> CGRect? {
        guard let content = view.window?.contentView else { return nil }
        let local = content.convert(rect, from: view)
        let y = content.isFlipped ? local.minY : content.bounds.height - local.maxY
        return CGRect(x: local.minX, y: y, width: local.width, height: local.height)
    }

    /// A top-left content point as a point in the window's base coordinates.
    static func windowPoint(_ x: Double, _ y: Double, in window: NSWindow) throws -> NSPoint {
        guard let content = window.contentView else { throw Failure("window has no content view") }
        let local = NSPoint(x: x, y: content.isFlipped ? y : content.bounds.height - y)
        return content.convert(local, to: nil)
    }

    static func point(_ value: Any?) throws -> (Double, Double) {
        guard let pair = value as? [Any], pair.count == 2,
              let x = (pair[0] as? NSNumber)?.doubleValue,
              let y = (pair[1] as? NSNumber)?.doubleValue else { throw Failure("expected a point [x, y]") }
        return (x, y)
    }

    /// The point named by `at` (`[x, y]`), or `cell` (`[col, row]`) of
    /// `surface` (the middle of that cell), or else a surface's centre.
    static func target(_ args: [String: Any], key: String = "at") throws -> (NSWindow, Double, Double) {
        if let cell = args[key == "at" ? "cell" : "\(key)_cell"] {
            let view = try surface(args["surface"] as? String)
            let (col, row) = try point(cell)
            guard let window = view.window, let frame = topLeftRect(view.bounds, of: view),
                  view.cellSize.width > 0 else { throw Failure("surface is not on screen") }
            let cellW = Double(view.cellSize.width), cellH = Double(view.cellSize.height)
            let corner = cellCorner(view, col: Int(col), row: Int(row))
            let x: Double = Double(frame.minX) + corner.x + 0.5 * cellW
            let y: Double = Double(frame.minY) + corner.y + 0.5 * cellH
            return (window, x, y)
        }
        if let at = args[key] {
            let (x, y) = try point(at)
            return (try window(args), x, y)
        }
        let view = try surface(args["surface"] as? String)
        guard let window = view.window, let frame = topLeftRect(view.bounds, of: view) else {
            throw Failure("surface is not on screen")
        }
        return (window, frame.midX, frame.midY)
    }

    /// A cell's top-left corner in the surface's top-left points, as Ghostty
    /// places it (padding can be balanced or not), from a one-cell selection.
    static func cellCorner(_ view: Ghostty.SurfaceView, col: Int, row: Int) -> (x: Double, y: Double) {
        let cellW = Double(view.cellSize.width), cellH = Double(view.cellSize.height)
        if let surface = view.surface, col >= 0, row >= 0 {
            let point = ghostty_point_s(tag: GHOSTTY_POINT_VIEWPORT, coord: GHOSTTY_POINT_COORD_EXACT,
                                        x: UInt32(col), y: UInt32(row))
            var text = ghostty_text_s()
            if ghostty_surface_read_text(surface, ghostty_selection_s(top_left: point, bottom_right: point,
                                                                      rectangle: false), &text) {
                defer { ghostty_surface_free_text(surface, &text) }
                // `tl_px_y` is the cell's bottom edge (quick look treats it as a baseline).
                if text.tl_px_x.isFinite, text.tl_px_y.isFinite {
                    return (text.tl_px_x, text.tl_px_y - cellH)
                }
            }
        }
        // Fall back to balanced padding.
        let cols = Double(view.surfaceSize?.columns ?? 0), rows = Double(view.surfaceSize?.rows ?? 0)
        return ((Double(view.bounds.width) - cols * cellW) / 2 + Double(col) * cellW,
                (Double(view.bounds.height) - rows * cellH) / 2 + Double(row) * cellH)
    }

    static func rectJSON(_ rect: CGRect?) -> [Double]? {
        guard let rect, [rect.minX, rect.minY, rect.width, rect.height].allSatisfy(\.isFinite) else { return nil }
        return [rect.minX, rect.minY, rect.width, rect.height].map { (Double($0) * 10).rounded() / 10 }
    }

    static func windowInfo(_ window: NSWindow, index: Int) -> [String: Any] {
        var info: [String: Any] = [
            "index": index,
            "number": window.windowNumber,
            "class": String(describing: type(of: window)),
            "title": window.title,
            "key": window.isKeyWindow,
            "main": window.isMainWindow,
            // False when covered: terminals then stop drawing until snap/record wakes them.
            "on_screen": window.occlusionState.contains(.visible),
            "content_size": [window.contentView?.bounds.width ?? 0, window.contentView?.bounds.height ?? 0],
            "scale": window.backingScaleFactor,
            "surfaces": surfaces(in: window).map(surfaceInfo),
        ]
        if let responder = window.firstResponder {
            info["first_responder"] = String(describing: type(of: responder))
        }
        return info
    }

    static func surfaceInfo(_ view: Ghostty.SurfaceView) -> [String: Any] {
        var info: [String: Any] = [
            "id": shortID(view),
            "first_responder": view.window?.firstResponder === view,
            "focused": view.focused,
            "hidden": view.isHiddenOrHasHiddenAncestor,
            "title": view.title,
            "cell": [view.cellSize.width, view.cellSize.height],
            "has_selection": view.surface.map(ghostty_surface_has_selection) ?? false,
        ]
        if let size = view.surfaceSize {
            info["grid"] = [Int(size.columns), Int(size.rows)]
        }
        info["frame"] = rectJSON(topLeftRect(view.bounds, of: view))
        // The part not clipped away by any ancestor view. SwiftUI clips with
        // layers, not views, so `layers` is the truth for SwiftUI clip shapes.
        info["visible"] = rectJSON(topLeftRect(view.visibleRect, of: view))
        if let pwd = view.pwd { info["pwd"] = pwd }
        info.merge(PCodeHooks.shared.debugInfo(view)) { _, pcode in pcode }
        return info
    }

    // MARK: Text

    static func readText(_ view: Ghostty.SurfaceView, scope: String) throws -> String {
        guard let surface = view.surface else { throw Failure("surface has no terminal") }
        var text = ghostty_text_s()
        if scope == "selection" {
            guard ghostty_surface_read_selection(surface, &text) else { return "" }
        } else {
            let tag = scope == "screen" ? GHOSTTY_POINT_SCREEN : GHOSTTY_POINT_VIEWPORT
            let sel = ghostty_selection_s(
                top_left: ghostty_point_s(tag: tag, coord: GHOSTTY_POINT_COORD_TOP_LEFT, x: 0, y: 0),
                bottom_right: ghostty_point_s(tag: tag, coord: GHOSTTY_POINT_COORD_BOTTOM_RIGHT, x: 0, y: 0),
                rectangle: false)
            guard ghostty_surface_read_text(surface, sel, &text) else { return "" }
        }
        defer { ghostty_surface_free_text(surface, &text) }
        guard let ptr = text.text else { return "" }
        return String(cString: ptr)
    }

    static func text(_ args: [String: Any], _ reply: Reply) throws {
        let view = try surface(args["surface"] as? String)
        let scope = args["scope"] as? String ?? "viewport"
        reply(["surface": shortID(view), "scope": scope, "text": try readText(view, scope: scope)])
    }

    /// Polls a surface's text until `pattern` (a regex) matches, or stops
    /// matching with `absent`, or `timeout` seconds pass.
    static func waitForText(_ args: [String: Any], _ reply: @escaping Reply) throws {
        let view = try surface(args["surface"] as? String)
        guard let pattern = args["pattern"] as? String else { throw Failure("wait needs a pattern") }
        let regex = try NSRegularExpression(pattern: pattern, options: [.anchorsMatchLines])
        let scope = args["scope"] as? String ?? "viewport"
        // Bounded: it polls on the main thread, and nothing cancels it.
        let timeout = min((args["timeout"] as? NSNumber)?.doubleValue ?? 10, 120)
        let absent = args["absent"] as? Bool ?? false
        let deadline = Date().addingTimeInterval(timeout)
        func poll() {
            let text = (try? readText(view, scope: scope)) ?? ""
            let found = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) != nil
            if found != absent {
                reply(["surface": shortID(view), "text": text])
            } else if Date() >= deadline {
                reply(["ok": false, "error": "timed out", "text": text])
            } else {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.05, execute: poll)
            }
        }
        poll()
    }

    // MARK: Views, layers, hit-testing

    static func viewTree(_ args: [String: Any]) throws -> [String: Any] {
        let window = try self.window(args)
        let maxDepth = args["depth"] as? Int ?? 40
        func node(_ view: NSView, _ depth: Int) -> [String: Any] {
            var info: [String: Any] = ["class": String(describing: type(of: view))]
            info["frame"] = rectJSON(topLeftRect(view.bounds, of: view))
            if view.isHidden { info["hidden"] = true }
            if view.alphaValue < 1 { info["alpha"] = view.alphaValue }
            if let surface = view as? Ghostty.SurfaceView { info["surface"] = shortID(surface) }
            if depth < maxDepth, !view.subviews.isEmpty {
                info["children"] = view.subviews.map { node($0, depth + 1) }
            }
            return info
        }
        guard let root = window.contentView else { throw Failure("window has no content view") }
        return ["tree": node(root, 0)]
    }

    static func layerTree(_ args: [String: Any]) throws -> [String: Any] {
        let window = try self.window(args)
        let maxDepth = args["depth"] as? Int ?? 40
        guard let content = window.contentView, let rootLayer = content.layer else {
            throw Failure("window content is not layer-backed")
        }
        func frame(_ layer: CALayer) -> CGRect {
            let local = rootLayer.convert(layer.bounds, from: layer)
            // Sublayer coordinates are y-down exactly when the root layer flips its geometry.
            let y = rootLayer.isGeometryFlipped ? local.minY : rootLayer.bounds.height - local.maxY
            return CGRect(x: local.minX, y: y, width: local.width, height: local.height)
        }
        func node(_ layer: CALayer, _ depth: Int) -> [String: Any] {
            var info: [String: Any] = ["class": String(describing: type(of: layer))]
            info["frame"] = rectJSON(frame(layer))
            if layer.isHidden { info["hidden"] = true }
            if layer.opacity < 1 { info["opacity"] = layer.opacity }
            if layer.masksToBounds { info["clips"] = true }
            if layer.cornerRadius > 0 { info["corner_radius"] = layer.cornerRadius }
            if layer.shadowOpacity > 0 { info["shadow"] = [Double(layer.shadowOpacity), layer.shadowRadius] }
            if layer.mask != nil { info["mask"] = true }
            if let color = layer.backgroundColor, let hex = hexColor(color) { info["background"] = hex }
            if let contents = layer.contents {
                info["contents"] = CFGetTypeID(contents as CFTypeRef) == IOSurfaceGetTypeID()
                    ? "IOSurface" : String(describing: type(of: contents))
            }
            if let view = layer.delegate as? Ghostty.SurfaceView { info["surface"] = shortID(view) }
            if depth < maxDepth, let sublayers = layer.sublayers, !sublayers.isEmpty {
                info["children"] = sublayers.map { node($0, depth + 1) }
            }
            return info
        }
        return ["tree": node(rootLayer, 0)]
    }

    static func hexColor(_ color: CGColor) -> String? {
        guard let srgb = CGColorSpace(name: CGColorSpace.sRGB),
              let converted = color.converted(to: srgb, intent: .defaultIntent, options: nil),
              let parts = converted.components, parts.count >= 3 else { return nil }
        let bytes = parts.prefix(4).map { Int(($0 * 255).rounded()) }
        return "#" + bytes.map { String(format: "%02x", $0) }.joined()
    }

    /// Which view a click at a point would reach, and the terminal it belongs to.
    static func hit(_ args: [String: Any]) throws -> [String: Any] {
        let (window, x, y) = try target(args)
        let base = try windowPoint(x, y, in: window)
        guard let content = window.contentView else { throw Failure("window has no content view") }
        let root = content.superview ?? content
        guard let view = root.hitTest(root.convert(base, from: nil)) else {
            return ["point": [x, y], "view": NSNull()]
        }
        var chain: [String] = []
        var surface: Ghostty.SurfaceView?
        var cursor: NSView? = view
        while let current = cursor, chain.count < 12 {
            chain.append(String(describing: type(of: current)))
            if surface == nil { surface = current as? Ghostty.SurfaceView }
            cursor = current.superview
        }
        // A wrapper around a terminal (its scroll view) hit outside the terminal's own view.
        if surface == nil {
            surface = surfaces(in: window).first { view !== content && $0.isDescendant(of: view) }
        }
        var result: [String: Any] = ["point": [x, y], "view": chain.first ?? "", "chain": chain]
        if let surface { result["surface"] = surfaceInfo(surface) }
        return result
    }

    // MARK: Focus

    static func activate(_ args: [String: Any], _ reply: Reply) throws {
        let window = try self.window(args)
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
        reply(["window": window.windowNumber])
    }

    static func focus(_ args: [String: Any], _ reply: Reply) throws {
        let view = try surface(args["surface"] as? String)
        guard let window = view.window else { throw Failure("surface is not in a window") }
        reply(["surface": shortID(view), "focused": window.makeFirstResponder(view)])
    }
}
