import AppKit

/// Development aid (RF_SELFTEST): the file operation engine and its undo, run for real in a
/// scratch folder, each step checked; prints PASS or FAIL lines and quits.
@MainActor
enum SelfTest {
    private static var failures = 0

    private static func check(_ ok: Bool, _ what: String) {
        print((ok ? "PASS " : "FAIL ") + what)
        if !ok { failures += 1 }
    }

    private static func finish(_ root: URL) {
        try? FileManager.default.removeItem(at: root)
        print(failures == 0 ? "ALL PASSED" : "\(failures) FAILED")
        exit(failures == 0 ? 0 : 1)
    }

    static func run() {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("rf-selftest-\(UUID().uuidString)")
        let a = root.appendingPathComponent("a"), b = root.appendingPathComponent("b")
        try? fm.createDirectory(at: a.appendingPathComponent("folder/inner"), withIntermediateDirectories: true)
        try? fm.createDirectory(at: b, withIntermediateDirectories: true)
        try? Data(repeating: 7, count: 3_000_000).write(to: a.appendingPathComponent("big.bin"))
        try? "hello".write(to: a.appendingPathComponent("folder/inner/note.txt"), atomically: true, encoding: .utf8)
        let um = FileUndo.shared.manager

        let sidebarOrder = AppSettings.defaultSidebarSectionOrder
        check(AppSettings.normalizedSidebarSectionOrder([]) == sidebarOrder,
              "a missing sidebar order keeps the original layout")
        check(AppSettings.normalizedSidebarSectionOrder(["drives", "unknown", "drives"]) == [.drives, .libraries, .pinned, .cloud, .tree, .tags],
              "the saved sidebar order skips duplicates and unknown sections and appends missing ones")
        check(SidebarSectionOrderView.moving(sidebarOrder, from: 0, before: sidebarOrder.count) == Array(sidebarOrder.dropFirst()) + [.libraries]
                && SidebarSectionOrderView.moving(sidebarOrder, from: 1, before: 0).first == .pinned
                && SidebarSectionOrderView.moving(sidebarOrder, from: 1, before: 2) == sidebarOrder,
              "a sidebar drop can move a section to either end or leave it in place")

        do {
            let fakeLib = root.appendingPathComponent("Library")
            let cloud = fakeLib.appendingPathComponent("CloudStorage")
            try fm.createDirectory(at: cloud.appendingPathComponent("GoogleDrive-work"), withIntermediateDirectories: true)
            try Data().write(to: cloud.appendingPathComponent("stray-deck.pptx"))
            let places = SidebarView.cloudPlaces(in: fakeLib)
            check(places.count == 1 && places[0].title == "Google Drive",
                  "cloudPlaces lists only folders in CloudStorage and skips stray files")
        } catch {
            check(false, "cloudPlaces fixture failed: \(error)")
        }

        do {
            let folder = try Folder.open(path: a.path, column: .name, ascending: true, foldersFirst: true, showHidden: false)
            let tab = BrowserTab(url: a)
            tab.folder = folder
            tab.error = ("old error", false)
            let list = FileListController()
            list.show(folder, at: tab.url, selecting: ["big.bin"])
            tab.url = b
            check(tab.folder == nil && tab.error == nil, "changing a tab's URL discards the previous listing and error")
            list.holdWhileLoading()
            check(list.numberOfRows(in: list.table) > 0 && list.card.blocksFileInteraction,
                  "the grace period keeps drawing the previous rows without mouse interaction")
            check(list.url == nil && list.folder == nil && list.selectedURLs.isEmpty && list.contextMenu().items.isEmpty,
                  "the previous directory is not actionable during the grace period")
            let next = try Folder.open(path: b.path, column: .name, ascending: true, foldersFirst: true, showHidden: false)
            list.show(next, at: b, selecting: [])
            check(list.url == b && !list.card.blocksFileInteraction,
                  "a quick result replaces the held rows and restores interaction")
            list.show(folder, at: a, selecting: ["big.bin"])
            list.holdWhileLoading()
            list.showLoading()
            check(list.numberOfRows(in: list.table) == 0 && list.selectedURLs.isEmpty,
                  "the loading state clears the held rows")
        } catch {
            check(false, "directory loading regression fixture opens: \(error)")
        }

        do {
            let gestureList = FileListController()
            var tabs: [URL] = []
            gestureList.onOpenInNewTab = { tabs.append($0) }
            let listing = try Folder.open(path: a.path, column: .name, ascending: true, foldersFirst: true, showHidden: false)
            gestureList.show(listing, at: a, selecting: [])
            let folderRow = listing.rowOf(name: "folder").map(Int.init) ?? -1
            let fileRow = listing.rowOf(name: "big.bin").map(Int.init) ?? -1
            check(gestureList.middleClicked(row: folderRow) && tabs.first?.path == a.appendingPathComponent("folder").path,
                  "Ctrl+double-click takes the middle-click path: a folder opens in a new tab (issue 3256)")
            check(!gestureList.middleClicked(row: fileRow) && tabs.count == 1,
                  "Ctrl+double-click on a file opens no tab (issue 3256)")
            check(!gestureList.middleClicked(row: -1) && tabs.count == 1,
                  "Ctrl+double-click on empty space opens no tab (issue 3256)")
        } catch {
            check(false, "the Ctrl+double-click gesture fixture opens: \(error)")
        }

        let permissionList = FileListController()
        let permissionHost = NSView(frame: NSRect(x: 0, y: 0, width: 800, height: 500))
        permissionList.card.frame = permissionHost.bounds
        permissionHost.addSubview(permissionList.card)
        permissionList.show(error: "Test permission error", at: a, needsAccess: true)
        permissionList.card.needsLayout = true
        permissionList.card.layoutSubtreeIfNeeded()
        let privacyButton = permissionList.card.subviews.compactMap { $0 as? ClosureButton }
            .first { $0.title == String(localized: "Open Privacy Settings") }
        let buttonHit = privacyButton.map { button in
            let center = NSPoint(x: button.frame.midX, y: button.frame.midY)
            return permissionList.card.hitTest(permissionHost.convert(center, from: permissionList.card)) === button
        }
        check(buttonHit == true, "the privacy settings button receives hits above the file view")

        check(AppSettings.normalizedPackageExtension(" .APP ") == "app" && AppSettings.normalizedPackageExtension("xcodeproj") == "xcodeproj",
              "package extension entries normalize case and accept an optional leading dot")
        check([" ", ".", "..app", "bad/path", "app, bundle"].allSatisfy { AppSettings.normalizedPackageExtension($0) == nil },
              "package extension entries reject empty input, paths and multiple extensions")
        check(Set(["app", "framework", "xcodeproj"]).isSubset(of: Set(AppSettings.defaultPackageExtensions)),
              "default package extensions cover apps, frameworks and Xcode projects")
        check(ItemDisplay.isPackageDirectory(named: "Demo.app", extraExtensions: []),
              "system package types are recognized with an empty extra list")
        let custom = "Demo.RFSELFTESTBUNDLE"
        check(!ItemDisplay.isPackageDirectory(named: custom, extraExtensions: [])
                  && ItemDisplay.isPackageDirectory(named: custom, extraExtensions: ["rfselftestbundle"])
                  && !ItemDisplay.isPackageDirectory(named: custom, extraExtensions: []),
              "custom extensions supplement rather than alter the cached system result")

        let tileItem = TileItem()
        tileItem.tile.hoverPoint = NSPoint(x: 10, y: 10)
        tileItem.tile.hovered = true
        tileItem.prepareForReuse()
        check(!tileItem.tile.hovered && tileItem.tile.hoverPoint == nil, "a reused grid tile forgets the old item's hover")

        // Extend alternating row stripes into empty space (issue 3600): off by default, continuous parity.
        do {
            let defaults = UserDefaults.standard
            let savedExtend = defaults.object(forKey: "extendAlternatingRows")
            defaults.removeObject(forKey: "extendAlternatingRows")
            check(AppSettings.extendAlternatingRows == false,
                  "extendAlternatingRows defaults to false (issue 3600)")
            if let savedExtend { defaults.set(savedExtend, forKey: "extendAlternatingRows") } else { defaults.removeObject(forKey: "extendAlternatingRows") }

            let rowH: CGFloat = 30
            let zeroRects = FileTableView.extraStripeRects(existingCount: 0, startY: 0, rowHeight: rowH, maxY: 150, x: 6, width: 200)
            check(zeroRects == [
                NSRect(x: 6, y: 30, width: 200, height: 30),
                NSRect(x: 6, y: 90, width: 200, height: 30),
            ], "extraStripeRects keeps odd-row parity for 0 items (issue 3600)")

            let oddRects = FileTableView.extraStripeRects(existingCount: 3, startY: 90, rowHeight: rowH, maxY: 210, x: 6, width: 200)
            check(oddRects == [
                NSRect(x: 6, y: 90, width: 200, height: 30),
                NSRect(x: 6, y: 150, width: 200, height: 30),
            ], "extraStripeRects starts immediately after an odd row count with zero gap (issue 3600)")

            let evenRects = FileTableView.extraStripeRects(existingCount: 4, startY: 120, rowHeight: rowH, maxY: 240, x: 6, width: 200)
            check(evenRects == [
                NSRect(x: 6, y: 150, width: 200, height: 30),
                NSRect(x: 6, y: 210, width: 200, height: 30),
            ], "extraStripeRects skips one row after an even row count with no duplicate stripe (issue 3600)")

            let emptyRange = FileTableView.extraStripeRects(existingCount: 3, startY: 120, rowHeight: rowH, maxY: 120, x: 6, width: 200)
            check(emptyRange.isEmpty, "extraStripeRects returns empty when there is no room below the last row (issue 3600)")

            let listRects = FileTableView.extraStripeRects(existingCount: 3, startY: 8 + 3 * 32, rowHeight: 28, step: 32, maxY: 200, x: 6, width: 240)
            check(listRects == [
                NSRect(x: 6, y: 104, width: 240, height: 28),
                NSRect(x: 6, y: 168, width: 240, height: 28),
            ], "extraStripeRects supports custom step/gap for List view alignment (issue 3600)")

            let sampleRow = FileRowView(frame: NSRect(x: 0, y: 0, width: 400, height: Metrics.rowHeight))
            sampleRow.geometry = ListGeometry(gutter: 24)
            let detailsBox = sampleRow.box
            let detailsStripes = FileTableView.extraStripeRects(existingCount: 1, startY: Metrics.rowHeight, rowHeight: Metrics.rowHeight, maxY: Metrics.rowHeight * 2, x: detailsBox.minX, width: detailsBox.width)
            check(detailsStripes == [NSRect(x: 6, y: Metrics.rowHeight, width: 400 - 6 - (6 + 24), height: Metrics.rowHeight)],
                  "extraStripeRects matches Details row box geometry and rowHeight (issue 3600)")

            sampleRow.inColumn = true
            sampleRow.frame = NSRect(x: 0, y: 0, width: 250, height: ColumnMetrics.rowH)
            let columnBox = sampleRow.box
            let columnStripes = FileTableView.extraStripeRects(existingCount: 1, startY: 4 + ColumnMetrics.rowH, rowHeight: ColumnMetrics.rowH, maxY: 4 + ColumnMetrics.rowH * 2, x: columnBox.minX, width: columnBox.width)
            check(columnStripes == [NSRect(x: 4, y: 4 + ColumnMetrics.rowH, width: 241, height: ColumnMetrics.rowH)],
                  "extraStripeRects matches Columns row box geometry and rowH (issue 3600)")
        }

        // Folder previews in Tiles (issue 3249): the collage the tile gate asks for, and the
        // signals the gate itself reads (a package, a custom icon) where they live.
        do {
            func pngData(_ color: NSColor) -> Data {
                let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 32, pixelsHigh: 32, bitsPerSample: 8, samplesPerPixel: 4,
                                           hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
                NSGraphicsContext.saveGraphicsState()
                NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
                color.setFill()
                NSRect(x: 0, y: 0, width: 32, height: 32).fill()
                NSGraphicsContext.restoreGraphicsState()
                return rep.representation(using: .png, properties: [:])!
            }
            let pics = root.appendingPathComponent("folder-preview")
            try? fm.createDirectory(at: pics, withIntermediateDirectories: true)
            try? pngData(.blue).write(to: pics.appendingPathComponent("a.png"))
            try? pngData(.red).write(to: pics.appendingPathComponent("b.png"))
            try? "text".write(to: pics.appendingPathComponent("c.txt"), atomically: true, encoding: .utf8)
            let preview = ThumbnailCache.folderCollage(pics.path, side: 96, scale: 2)
            check(preview != nil && preview!.width == 192 && preview!.height == 192,
                  "a folder with pictures gets a preview collage (issue 3249)")
            let empty = root.appendingPathComponent("folder-preview-empty")
            try? fm.createDirectory(at: empty, withIntermediateDirectories: true)
            check(ThumbnailCache.folderCollage(empty.path, side: 96, scale: 2) == nil,
                  "an empty folder gets no preview and keeps the folder icon (issue 3249)")
            let plain = root.appendingPathComponent("folder-preview-plain")
            try? fm.createDirectory(at: plain, withIntermediateDirectories: true)
            try? "text".write(to: plain.appendingPathComponent("only.txt"), atomically: true, encoding: .utf8)
            check(ThumbnailCache.folderCollage(plain.path, side: 96, scale: 2) == nil,
                  "a folder with no picturable children gets no preview (issue 3249)")
            check(ItemDisplay.isPackageDirectory(named: "Demo.app", extraExtensions: [])
                    && !ItemDisplay.isPackageDirectory(named: "Demo", extraExtensions: []),
                  "a package is detected as one, so its tile keeps the package icon (issue 3249)")
            let icon = NSImage(size: NSSize(width: 32, height: 32), flipped: false) { r in NSColor.systemPink.setFill(); r.fill(); return true }
            let set = NSWorkspace.shared.setIcon(icon, forFile: pics.path, options: [])
            check(set && ItemDisplay.hasOwnIcon(pics.path),
                  "a folder with an icon of its own is detected, so its tile keeps that icon (issue 3249)")
        }

        var crc = CRC32()
        crc.update(Data("123456789".utf8))
        check(crc.value == 0xCBF4_3926, "CRC32 gives the standard check value")
        check(PropertiesWindow.normalizedHash(" 0xAB-CD:ef 12 ") == "abcdef12", "a pasted hash is compared without spaces, dashes and 0x")
        let sample = """
            <!DOCTYPE NETSCAPE-Bookmark-file-1>
            <DL><p>
                <DT><H3 ADD_DATE="1" PERSONAL_TOOLBAR_FOLDER="true">Bookmarks bar</H3>
                <DL><p>
                    <DT><A HREF="file:///Users/me/My%20Folder" ICON="data:x">My Folder</A>
                    <DT><H3>More</H3>
                    <DL><p>
                        <DT><A HREF="https://example.com/a?b=1&amp;c=2">Web &amp; more</A>
                    </DL><p>
                </DL><p>
                <DT><A HREF="file:///Applications">Apps</A>
            </DL><p>
            """
        let marks = Bookmarks.parse(sample)
        check(marks == [
            .link(name: "My Folder", target: "/Users/me/My Folder"),
            .folder(name: "More", children: [.link(name: "Web & more", target: "https://example.com/a?b=1&c=2")]),
            .link(name: "Apps", target: "/Applications"),
        ], "a browser's bookmark file is read, its toolbar folder first")
        check(Bookmarks.parse(Bookmarks.toHTML(marks)) == marks, "the bookmarks bar is written as a bookmark file that reads back the same")
        check(GitRepo.isValidBranchName("feature/new-look") && !GitRepo.isValidBranchName("bad name")
              && !GitRepo.isValidBranchName("a..b") && !GitRepo.isValidBranchName("-x") && !GitRepo.isValidBranchName("x.lock"),
              "a branch name is checked as git does")
        let tagged: [String: Set<String>] = ["red": ["/a", "/b"], "work": ["/b", "/c"], "done": ["/c"]]
        let tq = { (q: String) in TagQuery.eval(TagQuery.parse(TagQuery.expression(q) ?? ""), with: { tagged[$0] ?? [] }, all: { ["/a", "/b", "/c"] }) }
        check(tq("tag:red AND work") == ["/b"] && tq("tag:red OR work NOT done") == ["/a", "/b"] && tq("etiket:değil done") == ["/a", "/b"],
              "tag searches with AND, OR and NOT read left to right")
        let held = root.appendingPathComponent("held.txt")
        try? "x".write(to: held, atomically: true, encoding: .utf8)
        let holder = Process()
        holder.executableURL = URL(fileURLWithPath: "/usr/bin/tail")
        holder.arguments = ["-f", held.path]
        holder.standardOutput = FileHandle.nullDevice
        try? holder.run()
        Thread.sleep(forTimeInterval: 0.3)
        check(Lockers.holders([held]).contains { $0.pid == holder.processIdentifier }, "\"Programs using it\" finds a program that has the file open")
        holder.terminate()
        let qa = QuickCommands.arguments("--open \"two words\" {selection} -C {folder}", folder: URL(fileURLWithPath: "/tmp/d"),
                                         selection: [URL(fileURLWithPath: "/a b"), URL(fileURLWithPath: "/c")])
        check((try? qa.get()) == ["--open", "two words", "/a b", "/c", "-C", "/tmp/d"], "a command's arguments get the folder and the selection")
        if case .failure(.noSelection) = QuickCommands.arguments("{selection}", folder: nil, selection: []) {
            check(true, "a command that needs a selection says so when there is none")
        } else { check(false, "a command that needs a selection says so when there is none") }

        // 0. the Git look-up ends at the disk's root and finds a repository from inside it (issue 429)
        check(GitRepo.repoRoot(URL(fileURLWithPath: "/")) == nil, "no repository above the root")
        check(GitRepo.repoRoot(URL(string: "file:///../")!) == nil, "a URL above the root ends too")
        let repo = root.appendingPathComponent("repo")
        try? fm.createDirectory(at: repo.appendingPathComponent(".git"), withIntermediateDirectories: true)
        try? fm.createDirectory(at: repo.appendingPathComponent("src/deep"), withIntermediateDirectories: true)
        check(GitRepo.repoRoot(repo.appendingPathComponent("src/deep"))?.standardizedFileURL.path == repo.standardizedFileURL.path,
              "a folder in a repository finds its root")

        // 0-. Settings in categories (as on Windows since 2026-12-07): every setting the long pages
        // had is on exactly one sub-page, none twice, none lost; each category has a sub-page
        do {
            let before = SettingsContent.everyRow().compactMap(\.title).sorted()
            let after = SettingsPage.allCases.flatMap { SettingsContent.rows($0).compactMap(\.title) }.sorted()
            if before != after {
                let diff = Set(before + after).filter { t in before.filter { $0 == t }.count != after.filter { $0 == t }.count }
                print("settings not on exactly one sub-page: \(diff.sorted())")
            }
            check(before == after, "every setting is on exactly one sub-page of Settings")
            check(SettingsCategory.allCases.allSatisfy { !$0.pages.isEmpty }, "every Settings category has a sub-page")
        }

        // 0a. browsing a repository someone else made runs nothing its own settings name (a private
        // security report): its file monitor and its filters are programs git would start by itself
        if FileManager.default.isExecutableFile(atPath: AppSettings.gitProgram) {
            let evil = root.appendingPathComponent("evil-repo")
            let ran1 = root.appendingPathComponent("fsmonitor-ran"), ran2 = root.appendingPathComponent("filter-ran")
            try? fm.createDirectory(at: evil, withIntermediateDirectories: true)
            func git(_ a: [String]) {
                let p = Process()
                p.executableURL = URL(fileURLWithPath: AppSettings.gitProgram)
                p.arguments = a
                p.currentDirectoryURL = evil
                p.standardOutput = FileHandle.nullDevice
                p.standardError = FileHandle.nullDevice
                try? p.run()
                p.waitUntilExit()
            }
            git(["init", "-q"])
            try? "a\n".write(to: evil.appendingPathComponent("a.txt"), atomically: true, encoding: .utf8)
            git(["-c", "user.name=t", "-c", "user.email=t@t", "add", "a.txt"])
            git(["-c", "user.name=t", "-c", "user.email=t@t", "commit", "-q", "-m", "a"])
            try? "a changed\n".write(to: evil.appendingPathComponent("a.txt"), atomically: true, encoding: .utf8)
            try? "* filter=evil\n".write(to: evil.appendingPathComponent(".gitattributes"), atomically: true, encoding: .utf8)
            git(["config", "core.fsmonitor", "touch '\(ran1.path)'; false"])
            git(["config", "filter.evil.clean", "touch '\(ran2.path)'; cat"])
            let info = GitRepo.info(evil), states = GitStatus.read(evil)
            check(!fm.fileExists(atPath: ran1.path) && !fm.fileExists(atPath: ran2.path),
                  "browsing a repository runs neither its file monitor nor its filters")
            check(info != nil && states?["a.txt"] == String(localized: "Modified"), "its branch and its changes are still read")
            let listed = { (s: String) in Data(s.replacingOccurrences(of: "|", with: "\0").utf8) }
            if case .success(let o) = GitRepo.overrides(from: listed("global|filter.lfs.clean|local|filter.x.smudge|command|core.untrackedcache|")) {
                check(o.contains("filter.x.clean=") && !o.contains("filter.lfs.clean="), "the repository's filters are switched off, the user's own are kept")
            } else { check(false, "the repository's filters are switched off, the user's own are kept") }
            if case .failure = GitRepo.overrides(from: listed("local|filter.a=b.clean|command|core.untrackedcache|")),
               case .failure = GitRepo.overrides(from: listed("local|filter.x.clean|")) {
                check(true, "a filter name that cannot be passed safely, or a cut listing, stops git")
            } else { check(false, "a filter name that cannot be passed safely, or a cut listing, stops git") }
        }

        // 0b. a two-finger swipe as macOS 26 sends it: a .began with no movement, movement on
        // .changed, the end as .cancelled (issue 430); and a vertical scroll that is not one
        func scroll(_ v: SwipeScrollView, _ phase: Int64, dx: Int32, dy: Int32 = 0) {
            guard let cg = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 2, wheel1: dy, wheel2: dx, wheel3: 0) else { return }
            cg.setIntegerValueField(.scrollWheelEventIsContinuous, value: 1)
            cg.setIntegerValueField(.scrollWheelEventScrollPhase, value: phase)
            if let e = NSEvent(cgEvent: cg) { v.scrollWheel(with: e) }
        }
        let sv = SwipeScrollView(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
        sv.documentView = FlippedView(frame: NSRect(x: 0, y: 0, width: 400, height: 2000))
        var swiped: [Bool] = []
        sv.onSwipe = { swiped.append($0) }
        sv.canSwipe = { _ in true }
        let began: Int64 = 1, changed: Int64 = 2, ended: Int64 = 4, cancelled: Int64 = 8
        scroll(sv, began, dx: 0)
        for _ in 0..<5 { scroll(sv, changed, dx: 30) }
        scroll(sv, cancelled, dx: 0)
        check(swiped.count == 1, "a swipe that starts still and ends cancelled counts (\(swiped))")
        swiped = []
        scroll(sv, began, dx: 0)
        for _ in 0..<5 { scroll(sv, changed, dx: 4, dy: -40) }
        scroll(sv, ended, dx: 0)
        check(swiped.isEmpty, "a vertical scroll is not a swipe")
        scroll(sv, began, dx: 0)
        for _ in 0..<2 { scroll(sv, changed, dx: 20) }
        scroll(sv, ended, dx: 0)
        check(swiped.isEmpty, "a short sideways nudge is not a swipe")

        // 0c. a full folder keeps room under its last row whose right click opens the
        // folder's own menu (Open in Terminal…): the inset below the document
        let room = SwipeScrollView(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
        room.documentView = FlippedView(frame: NSRect(x: 0, y: 0, width: 400, height: 2000))
        room.automaticallyAdjustsContentInsets = false
        room.contentInsets = NSEdgeInsets(top: 4, left: 0, bottom: 4 + FileListController.tailRoom, right: 0)
        let roomWin = NSWindow(contentRect: room.frame, styleMask: [.borderless], backing: .buffered, defer: true)
        roomWin.contentView = room
        room.contentView.scroll(to: NSPoint(x: 0, y: 2000 - 300 + 4 + FileListController.tailRoom))
        room.reflectScrolledClipView(room.contentView)
        let below = room.hitTest(NSPoint(x: 200, y: 20))
        check(below != nil && below !== room.documentView, "the room under the last row is not a row (\(String(describing: below)))")
        let marker = NSMenu(title: "folder")
        room.emptyMenu = { marker }
        let click = NSEvent.mouseEvent(with: .rightMouseDown, location: NSPoint(x: 200, y: 20), modifierFlags: [], timestamp: 0,
            windowNumber: roomWin.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)
        check(click.map { room.menu(for: $0) === marker } ?? false, "a right click there opens the folder's menu")
        // 0d. light mode contrast and glass appearance (issue 682): active tabs, lenses and option
        // labels stay readable in light mode across Liquid Glass, Translucent and Solid materials
        do {
            let d = UserDefaults.standard
            let savedMaterial = d.object(forKey: "material")
            let savedWash = d.object(forKey: "surfaceWash")
            let savedAccent = d.object(forKey: "accent")
            let savedTheme = d.object(forKey: "theme")
            defer {
                if let savedMaterial { d.set(savedMaterial, forKey: "material") } else { d.removeObject(forKey: "material") }
                if let savedWash { d.set(savedWash, forKey: "surfaceWash") } else { d.removeObject(forKey: "surfaceWash") }
                if let savedAccent { d.set(savedAccent, forKey: "accent") } else { d.removeObject(forKey: "accent") }
                if let savedTheme { d.set(savedTheme, forKey: "theme") } else { d.removeObject(forKey: "theme") }
                Palette.invalidate()
            }
            d.set(50, forKey: "surfaceWash")
            d.set("", forKey: "accent")
            let lightHost = NSView()
            lightHost.appearance = NSAppearance(named: .aqua)
            let darkHost = NSView()
            darkHost.appearance = NSAppearance(named: .darkAqua)
            let darkWallpaper = Palette.hex(0x1E1E1E)
            let whiteBg = Palette.hex(0xFFFFFF)

            for mat in AppSettings.Material.allCases {
                d.set(mat.rawValue, forKey: "material")
                Palette.invalidate()
                let p = Palette.of(lightHost)
                check(!p.dark, "aqua view resolves light palette (\(mat.rawValue))")
                let baseBg: NSColor
                switch mat {
                case .glass:
                    baseBg = Palette.composite(p.windowBg, over: darkWallpaper)
                case .finder:
                    baseBg = Palette.hex(0xE6E6E6)
                case .solid:
                    baseBg = Palette.composite(p.windowBg, over: darkWallpaper)
                }
                let contentSurface = Palette.composite(p.contentBg, over: baseBg)
                let tabSurface = Palette.composite(mat == .glass ? p.tabActive.withAlphaComponent(0.65) : p.tabActive, over: baseBg)
                check(Palette.contrastRatio(p.text, over: tabSurface) >= 7.0, "light active tab text contrast (\(mat.rawValue))")
                check(Palette.contrastRatio(p.text, over: contentSurface) >= 7.0, "light option title contrast (\(mat.rawValue))")
                check(Palette.contrastRatio(p.textSecondary, over: contentSurface) >= 4.5, "light option detail contrast (\(mat.rawValue))")
                check(Palette.contrastRatio(p.textTertiary, over: whiteBg) >= 4.5, "light tertiary label contrast on white (\(mat.rawValue))")
            }

            d.set("glass", forKey: "material")
            Palette.invalidate()
            for hex in AppSettings.swatches {
                d.set(String(format: "#%06X", hex), forKey: "accent")
                Palette.invalidate()
                let p = Palette.of(lightHost)
                check(Palette.contrastRatio(p.accentText, over: p.accent) >= 4.5, String(format: "light accentText contrast on #%06X", hex))
            }

            let lightLens = LensView(cornerRadius: 8)
            lightLens.appearance = NSAppearance(named: .aqua)
            lightLens.applyAppearance()
            let darkLens = LensView(cornerRadius: 8)
            darkLens.appearance = NSAppearance(named: .darkAqua)
            darkLens.applyAppearance()
            check(lightLens.style == .regular, "light lens uses frosted regular glass")
            check(darkLens.style == .clear, "dark lens keeps clear glass")
            check(lightLens.tintColor == nil && darkLens.tintColor == nil, "plain lens stays untinted")
            check(Palette.of(darkHost).dark, "darkAqua view resolves dark palette")

            // 0e. single-row selection lens follows the accent colour and stays readable (issue 4830)
            let selLightLens = LensView(cornerRadius: 15, tinted: true)
            selLightLens.appearance = NSAppearance(named: .aqua)
            let selDarkLens = LensView(cornerRadius: 15, tinted: true)
            selDarkLens.appearance = NSAppearance(named: .darkAqua)
            d.set("#0078D4", forKey: "accent")
            Palette.invalidate()
            selLightLens.applyAppearance()
            selDarkLens.applyAppearance()
            let blueTint = selLightLens.tintColor?.usingColorSpace(.sRGB)
            let darkBlueTint = selDarkLens.tintColor?.usingColorSpace(.sRGB)
            check(blueTint != nil, "tinted light lens carries the accent colour")
            check(darkBlueTint != nil, "tinted dark lens carries the accent colour")
            d.set("#E3008C", forKey: "accent")
            Palette.invalidate()
            selLightLens.applyAppearance()
            selDarkLens.applyAppearance()
            let pinkTint = selLightLens.tintColor?.usingColorSpace(.sRGB)
            let darkPinkTint = selDarkLens.tintColor?.usingColorSpace(.sRGB)
            check(pinkTint != nil && pinkTint != blueTint, "tinted light lens updates when the accent colour changes")
            check(darkPinkTint != nil && darkPinkTint != darkBlueTint, "tinted dark lens updates when the accent colour changes")

            for (themeName, host, baseBg) in [
                ("light", lightHost, darkWallpaper),
                ("dark", darkHost, Palette.hex(0x141414)),
                ("black", darkHost, Palette.hex(0x000000)),
            ] {
                d.set(themeName, forKey: "theme")
                for hex in AppSettings.swatches + [0x003E8F] {
                    d.set(String(format: "#%06X", hex), forKey: "accent")
                    Palette.invalidate()
                    let p = Palette.of(host)
                    let surfaceBase = themeName == "light" ? Palette.composite(p.windowBg, over: baseBg) : baseBg
                    let contentSurface = Palette.composite(p.contentBg, over: surfaceBase)
                    let rowSurface = Palette.composite(p.lensSelectionTint, over: contentSurface)
                    check(Palette.contrastRatio(p.text, over: rowSurface) >= 4.5, String(format: "%@ tinted lens text contrast on #%06X", themeName, hex))
                    check(Palette.contrastRatio(p.textSecondary, over: rowSurface) >= 4.5, String(format: "%@ tinted lens secondary text contrast on #%06X", themeName, hex))
                }
            }
        }

        // 0e. coloured tag chips layout, overflow, colour lookup and contrast (issue 4539)
        do {
            let font = Metrics.textXs
            let sampleTags: [TagChip.Item] = [
                (name: "Alpha", color: TagStore.color(2)),
                (name: "Bravo", color: TagStore.color(4)),
                (name: "Charlie", color: TagStore.color(6)),
            ]
            let emptyLayout = TagChip.layoutSingleLine([], in: NSRect(x: 0, y: 0, width: 120, height: 24), font: font)
            check(emptyLayout.chips.isEmpty && emptyLayout.overflowCount == 0 && emptyLayout.overflowRect == nil,
                  "empty tag list lays out no chips (issue 4539)")

            let wideLayout = TagChip.layoutSingleLine(sampleTags, in: NSRect(x: 0, y: 0, width: 400, height: 24), font: font)
            check(wideLayout.chips.count == sampleTags.count && wideLayout.overflowCount == 0 && wideLayout.overflowRect == nil,
                  "wide tag column shows every chip without overflow (issue 4539)")
            let nonOverlapping = zip(wideLayout.chips, wideLayout.chips.dropFirst()).allSatisfy { $0.rect.maxX <= $1.rect.minX }
            check(nonOverlapping && wideLayout.chips.allSatisfy { $0.rect.maxX <= 400 },
                  "wide tag chips do not overlap or exceed column bounds (issue 4539)")

            let firstPlusOne = TagChip.chipWidth(sampleTags[0].name, font: font) + TagChip.gap + TagChip.overflowWidth(2, font: font)
            let midWidth = firstPlusOne + 1
            let midLayout = TagChip.layoutSingleLine(sampleTags, in: NSRect(x: 0, y: 0, width: midWidth, height: 24), font: font)
            check(midLayout.chips.count == 1 && midLayout.overflowCount == 2
                    && midLayout.chips.count + midLayout.overflowCount == sampleTags.count
                    && (midLayout.overflowRect.map { $0.minX >= midLayout.chips[0].rect.maxX && $0.maxX <= midWidth } ?? false),
                  "narrower tag column collapses remaining tags into +N chip (issue 4539)")

            let veryNarrowWidth = TagChip.overflowWidth(sampleTags.count, font: font)
            let veryNarrow = TagChip.layoutSingleLine(sampleTags, in: NSRect(x: 0, y: 0, width: veryNarrowWidth, height: 24), font: font)
            check(veryNarrow.chips.isEmpty && veryNarrow.overflowCount == sampleTags.count && veryNarrow.overflowRect != nil,
                  "very narrow tag column falls back to +N chip (issue 4539)")

            let wrapped = TagChip.layoutWrapped(sampleTags, width: TagChip.chipWidth(sampleTags[0].name, font: font) + 4, font: font)
            check(wrapped.chips.count == sampleTags.count && wrapped.height > TagChip.height(font: font),
                  "wrapped tag chips flow onto multiple lines (issue 4539)")

            let allTags = TagStore.all
            let colorsMatch = allTags.allSatisfy { tag in
                let a = TagStore.color(of: tag.name)?.usingColorSpace(.sRGB)
                let b = TagStore.color(tag.color)?.usingColorSpace(.sRGB)
                return a == b
            }
            let unknownName = "__rf_selftest_unknown_tag__"
            let resolvedItems = TagStore.items(for: allTags.map(\.name) + [unknownName])
            check(TagStore.color(0) == nil && colorsMatch && resolvedItems.last?.color == nil,
                  "TagStore colour lookup matches TagStore.all without locale assumptions (issue 4539)")

            let d = UserDefaults.standard
            let savedTheme = d.object(forKey: "theme")
            let savedMaterial = d.object(forKey: "material")
            let savedWash = d.object(forKey: "surfaceWash")
            defer {
                if let savedTheme { d.set(savedTheme, forKey: "theme") } else { d.removeObject(forKey: "theme") }
                if let savedMaterial { d.set(savedMaterial, forKey: "material") } else { d.removeObject(forKey: "material") }
                if let savedWash { d.set(savedWash, forKey: "surfaceWash") } else { d.removeObject(forKey: "surfaceWash") }
                Palette.invalidate()
            }
            d.set(AppSettings.Material.solid.rawValue, forKey: "material")
            d.set(50, forKey: "surfaceWash")
            let labelColors = NSWorkspace.shared.fileLabelColors
            let cases: [(name: String, theme: AppSettings.Theme, appearance: NSAppearance.Name, base: NSColor)] = [
                ("light", .light, .aqua, Palette.hex(0xFFFFFF)),
                ("dark", .dark, .darkAqua, Palette.hex(0x1E1E1E)),
                ("black", .black, .darkAqua, Palette.hex(0x000000)),
            ]
            for c in cases {
                d.set(c.theme.rawValue, forKey: "theme")
                Palette.invalidate()
                let host = NSView()
                host.appearance = NSAppearance(named: c.appearance)
                let p = Palette.of(host)
                let contentBg = Palette.composite(p.contentBg, over: c.base)
                let cardBg = Palette.composite(p.tileBg, over: contentBg)
                var ok = true
                for (i, raw) in labelColors.enumerated() {
                    let chipColor: NSColor? = i == 0 ? nil : raw
                    let st = TagChip.style(for: chipColor, palette: p)
                    let onContent = Palette.composite(st.fill, over: contentBg)
                    let onCard = Palette.composite(st.fill, over: cardBg)
                    if Palette.contrastRatio(st.text, over: onContent) < 4.5
                        || Palette.contrastRatio(st.text, over: onCard) < 4.5 {
                        ok = false
                    }
                }
                let ov = TagChip.overflowStyle(palette: p)
                if Palette.contrastRatio(ov.text, over: Palette.composite(ov.fill, over: contentBg)) < 4.5 {
                    ok = false
                }
                check(ok, "tag chip text meets WCAG AA (>= 4.5) for all Finder colours in \(c.name) theme (issue 4539)")
            }
        }

        // 1. copy a file and a folder: both arrive whole
        Transfer(.copy, [a.appendingPathComponent("big.bin"), a.appendingPathComponent("folder")], into: b).start(window: nil) { made in
            check(made.count == 2, "copy reports two new items")
            check((try? Data(contentsOf: b.appendingPathComponent("big.bin")).count) == 3_000_000, "copied file is whole")
            check(fm.fileExists(atPath: b.appendingPathComponent("folder/inner/note.txt").path), "copied folder keeps its inside")
            // 2. undo the copy: the copies go to the Trash, the originals stay
            um.undo()
            check(!fm.fileExists(atPath: b.appendingPathComponent("big.bin").path), "undo copy removes the copy")
            check(fm.fileExists(atPath: a.appendingPathComponent("big.bin").path), "undo copy keeps the original")
            // 3. redo: they come back
            um.redo()
            check(fm.fileExists(atPath: b.appendingPathComponent("folder/inner/note.txt").path), "redo copy brings the copies back")
            // 4. a copy into its own folder is "name - Copy"
            Transfer(.copy, [a.appendingPathComponent("big.bin")], into: a).start(window: nil) { made in
                check(made.first?.lastPathComponent == "big - Copy.bin", "copy into its own folder is named “- Copy”")
                // 5. move within the volume, then undo it
                let note = b.appendingPathComponent("folder/inner/note.txt")
                Transfer(.move, [note], into: b).start(window: nil) { made in
                    check(fm.fileExists(atPath: b.appendingPathComponent("note.txt").path) && !fm.fileExists(atPath: note.path), "move puts it in its new place")
                    um.undo()
                    check(fm.fileExists(atPath: note.path) && !fm.fileExists(atPath: b.appendingPathComponent("note.txt").path), "undo move puts it back")
                    // 6. Trash and back
                    let pairs = (try? FileOps.trash([b.appendingPathComponent("big.bin")])) ?? []
                    FileUndo.shared.record(.moves(pairs), title: "Move to Trash")
                    check(!fm.fileExists(atPath: b.appendingPathComponent("big.bin").path), "trash takes it away")
                    um.undo()
                    check(fm.fileExists(atPath: b.appendingPathComponent("big.bin").path), "undo trash brings it back")
                    // 7. rename and back
                    let renamed = try? FileOps.rename(b.appendingPathComponent("big.bin"), to: "huge.bin")
                    if let renamed { FileUndo.shared.record(.moves([(from: renamed, to: b.appendingPathComponent("big.bin"))]), title: "Rename") }
                    check(um.undoMenuItemTitle.contains("Rename"), "Edit says what undo does (\(um.undoMenuItemTitle))")
                    um.undo()
                    check(fm.fileExists(atPath: b.appendingPathComponent("big.bin").path), "undo rename gives the old name back")
                    // 8. the Trash remembers where things came from, and puts them back
                    let pb = (try? FileOps.trash([b.appendingPathComponent("big.bin")])) ?? []
                    check(pb.count == 1 && TrashBin.origin(of: pb[0].from) == b.appendingPathComponent("big.bin"), "Trash remembers the origin")
                    if let t = pb.first { _ = try? TrashBin.putBack([(trashed: t.from, origin: t.to)]) }
                    check(fm.fileExists(atPath: b.appendingPathComponent("big.bin").path), "Put Back returns it")
                    // 9. the organizer: pictures into Pictures/, then ⌘Z brings them back
                    let inbox = root.appendingPathComponent("inbox")
                    try? fm.createDirectory(at: inbox, withIntermediateDirectories: true)
                    for n in ["one.jpg", "two.png", "note.txt"] { fm.createFile(atPath: inbox.appendingPathComponent(n).path, contents: Data("x".utf8)) }
                    let rule = Organizer.Rule(id: 1, name: "Pictures", enabled: true, folder: inbox.path, subfolders: false, join: "all",
                                              conditions: [.init(type: "kind", kinds: ["image"])], action: .init(type: "move_to", folder: "Pictures"), auto: false)
                    let plan = Organizer.plan(Organizer.json([rule]), only: nil)
                    check(plan?.steps.count == 2, "organizer plans the two pictures (\(plan?.steps.count ?? -1))")
                    if let plan { Organizer.execute(plan, quiet: true) }
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
                        check(fm.fileExists(atPath: inbox.appendingPathComponent("Pictures/one.jpg").path), "organizer moved the pictures")
                        check(fm.fileExists(atPath: inbox.appendingPathComponent("note.txt").path), "organizer left the text file")
                        um.undo()
                        check(fm.fileExists(atPath: inbox.appendingPathComponent("one.jpg").path), "undo puts the pictures back")
                        // 10. a paused copy writes nothing until it is resumed (issue 322)
                        let c = root.appendingPathComponent("c")
                        try? fm.createDirectory(at: c, withIntermediateDirectories: true)
                        let paused = Transfer(.copy, [a.appendingPathComponent("big.bin")], into: c)
                        paused.paused = true
                        paused.start(window: nil) { made in
                            check(made.count == 1 && fm.fileExists(atPath: c.appendingPathComponent("big.bin").path), "a resumed copy finishes")
                            // 11. dragged out of an archive: to another app (a promise) and within the app
                            let zip = root.appendingPathComponent("drag.zip")
                            let p = Process()
                            p.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
                            p.arguments = ["-c", "-k", a.appendingPathComponent("folder").path, zip.path]
                            try? p.run()
                            p.waitUntilExit()
                            guard let arc = try? Archive.open(path: zip.path, password: nil) else {
                                check(false, "a test archive opens")
                                return finish(root)
                            }
                            let out = root.appendingPathComponent("out"), d = root.appendingPathComponent("d")
                            try? fm.createDirectory(at: out, withIntermediateDirectories: true)
                            try? fm.createDirectory(at: d, withIntermediateDirectories: true)
                            let promise = ArchiveDrag.provider(arc, inner: "inner/note.txt", isDir: false)
                            var promiseError: Error? = CocoaError(.fileWriteUnknown)
                            ArchivePromises.shared.filePromiseProvider(promise, writePromiseTo: out.appendingPathComponent("note.txt")) { promiseError = $0 }
                            check(promiseError == nil && (try? String(contentsOf: out.appendingPathComponent("note.txt"), encoding: .utf8)) == "hello",
                                  "a member dragged to another app is written there")
                            ArchiveDrag.current = .init(archive: arc, inner: ["inner"])
                            ArchiveDrag.drop(into: d, window: nil)
                            ArchiveDrag.current = nil
                            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                                check(fm.fileExists(atPath: d.appendingPathComponent("inner/note.txt").path), "a folder dragged out of an archive arrives whole")
                                unreadable(root) { links(root) { inside(root) { symlinkBadge(root) { dualPaneMove(root) { closedWindowFreed(root) { besideName(root) { replacedPicture(root) { folderAlias(root) { ownFolderIcon(root) { listWheel(root) { hyperSearch(root) { columnsRows(root) { scrollBars(root) { dropOnPicture(root) { dropInGap(root) { finish(root) } } } } } } } } } } } } } } } }
                            }
                        }
                        DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
                            check(!fm.fileExists(atPath: c.appendingPathComponent("big.bin").path), "a paused copy writes nothing")
                            paused.paused = false
                        }
                    }
                }
            }
        }
    }

    /// Runs hdiutil (a test disk image: another volume, so moves copy and then delete).
    private static func hdiutil(_ args: [String]) -> Bool {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/hdiutil")
        p.arguments = args
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        guard (try? p.run()) != nil else { return false }
        p.waitUntilExit()
        return p.terminationStatus == 0
    }

    /// 12. what can't be copied stops the copy, and a move to another disk keeps its source
    /// (issue 712): a folder holding a file nobody may read, copied, then moved onto an exFAT
    /// disk image; readable again, the move goes through.
    private static func unreadable(_ root: URL, then done: @escaping () -> Void) {
        let fm = FileManager.default
        let src = root.appendingPathComponent("locked"), to = root.appendingPathComponent("e")
        let secret = src.appendingPathComponent("sub/secret.txt")
        try? fm.createDirectory(at: secret.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? fm.createDirectory(at: to, withIntermediateDirectories: true)
        fm.createFile(atPath: src.appendingPathComponent("a.txt").path, contents: Data("a".utf8))
        fm.createFile(atPath: secret.path, contents: Data("s".utf8), attributes: [.posixPermissions: 0])
        func readable() { try? fm.setAttributes([.posixPermissions: 0o644], ofItemAtPath: secret.path) }
        var copied = false
        Transfer(.copy, [src], into: to).start(window: nil) { _ in copied = true }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
            check(!copied, "a copy that can't read a file does not finish as done")
            let image = root.appendingPathComponent("disk.dmg"), volume = root.appendingPathComponent("volume")
            guard hdiutil(["create", "-size", "8m", "-fs", "ExFAT", "-volname", "RFTEST", image.path]),
                  hdiutil(["attach", "-nobrowse", "-mountpoint", volume.path, image.path]) else {
                check(false, "a test disk image mounts")
                readable()
                return done()
            }
            var moved = false
            Transfer(.move, [src], into: volume).start(window: nil) { _ in moved = true }
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                check(!moved && fm.fileExists(atPath: secret.path), "a move to another disk that can't copy a file keeps its source")
                readable()
                try? fm.removeItem(at: volume.appendingPathComponent("locked"))
                var made: [URL] = []
                Transfer(.move, [src], into: volume).start(window: nil) { made = $0 }
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                    check(made.count == 1 && !fm.fileExists(atPath: src.path)
                          && (try? String(contentsOf: volume.appendingPathComponent("locked/sub/secret.txt"), encoding: .utf8)) == "s",
                          "a move to another disk that copied everything deletes its source")
                    _ = hdiutil(["detach", volume.path])
                    done()
                }
            }
        }
    }

    /// 13. links are checked as links: a folder holding a link to nothing arrives whole on an
    /// APFS image, so its move removes the source, and a copy of it back passes Check copies.
    private static func links(_ root: URL, then done: @escaping () -> Void) {
        let fm = FileManager.default
        let src = root.appendingPathComponent("links")
        try? fm.createDirectory(at: src, withIntermediateDirectories: true)
        fm.createFile(atPath: src.appendingPathComponent("f.txt").path, contents: Data("f".utf8))
        try? fm.createSymbolicLink(atPath: src.appendingPathComponent("to-f").path, withDestinationPath: "f.txt")
        try? fm.createSymbolicLink(atPath: src.appendingPathComponent("to-nothing").path, withDestinationPath: "/nonexistent")
        let image = root.appendingPathComponent("apfs.dmg"), volume = root.appendingPathComponent("apfs")
        guard hdiutil(["create", "-size", "20m", "-fs", "APFS", "-volname", "RFTEST2", image.path]),
              hdiutil(["attach", "-nobrowse", "-mountpoint", volume.path, image.path]) else {
            check(false, "a test APFS image mounts")
            return done()
        }
        var made: [URL] = []
        Transfer(.move, [src], into: volume).start(window: nil) { made = $0 }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
            let link = try? fm.destinationOfSymbolicLink(atPath: volume.appendingPathComponent("links/to-nothing").path)
            check(made.count == 1 && !fm.fileExists(atPath: src.path) && link == "/nonexistent",
                  "a move to another disk of a folder holding a link to nothing goes through")
            // Check copies (full) on for this one copy back: the copy is read through, the links compared as links
            let d = UserDefaults.standard, was = d.object(forKey: "verifyCopies")
            d.set("full", forKey: "verifyCopies")
            var back: [URL] = []
            Transfer(.copy, [volume.appendingPathComponent("links")], into: root).start(window: nil) { back = $0 }
            if let was { d.set(was, forKey: "verifyCopies") } else { d.removeObject(forKey: "verifyCopies") }
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                check(back.count == 1 && fm.fileExists(atPath: src.appendingPathComponent("f.txt").path),
                      "a checked copy of a folder holding a link to nothing goes through")
                _ = hdiutil(["detach", volume.path])
                done()
            }
        }
    }

    /// 14. a folder can't be put inside itself by another spelling of the way in (issue 759):
    /// through a link to its own subfolder, or in other letter case on a disk that ignores it.
    private static func inside(_ root: URL, then done: @escaping () -> Void) {
        let fm = FileManager.default
        let box = root.appendingPathComponent("Box"), sub = box.appendingPathComponent("sub")
        let link = root.appendingPathComponent("to-sub"), other = root.appendingPathComponent("box/sub")
        try? fm.createDirectory(at: sub, withIntermediateDirectories: true)
        fm.createFile(atPath: box.appendingPathComponent("f.txt").path, contents: Data("f".utf8))
        try? fm.createSymbolicLink(at: link, withDestinationURL: sub)
        let caseless = fm.fileExists(atPath: other.path)
        var done1 = false, done2 = false
        Transfer(.copy, [box], into: link).start(window: nil) { _ in done1 = true }
        if caseless { Transfer(.copy, [box], into: other).start(window: nil) { _ in done2 = true } }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
            check(!done1 && !fm.fileExists(atPath: sub.appendingPathComponent("Box").path),
                  "a copy into a link to its own subfolder is refused")
            if caseless {
                check(!done2 && !fm.fileExists(atPath: sub.appendingPathComponent("Box").path),
                      "a copy into its own subfolder in other letter case is refused")
            }
            check((try? FileOps.paste([box], into: link, move: false)) == nil
                  && !fm.fileExists(atPath: sub.appendingPathComponent("Box").path),
                  "a paste into a link to its own subfolder is refused")
            if caseless {
                check((try? FileOps.paste([box], into: other, move: false)) == nil
                      && !fm.fileExists(atPath: sub.appendingPathComponent("Box").path),
                      "a paste into its own subfolder in other letter case is refused")
            }
            let toBox = root.appendingPathComponent("to-box")
            try? fm.createSymbolicLink(at: toBox, withDestinationURL: box)
            let pasted = (try? FileOps.paste([toBox], into: sub, move: false))?.first
            check(pasted.flatMap { try? fm.destinationOfSymbolicLink(atPath: $0.path) } != nil,
                  "a link to a folder pastes into that folder as a link")
            // the same two ways in on exFAT, a disk without APFS's file identities of its own
            let image = root.appendingPathComponent("inside.dmg"), volume = root.appendingPathComponent("inside")
            guard hdiutil(["create", "-size", "8m", "-fs", "ExFAT", "-volname", "RFTEST3", image.path]),
                  hdiutil(["attach", "-nobrowse", "-mountpoint", volume.path, image.path]) else {
                check(false, "a test exFAT image mounts")
                return done()
            }
            let xbox = volume.appendingPathComponent("Box"), xsub = xbox.appendingPathComponent("sub")
            let xlink = volume.appendingPathComponent("to-sub")
            try? fm.createDirectory(at: xsub, withIntermediateDirectories: true)
            fm.createFile(atPath: xbox.appendingPathComponent("f.txt").path, contents: Data("f".utf8))
            try? fm.createSymbolicLink(at: xlink, withDestinationURL: xsub)
            var xdone1 = false, xdone2 = false
            Transfer(.copy, [xbox], into: xlink).start(window: nil) { _ in xdone1 = true }
            Transfer(.copy, [xbox], into: volume.appendingPathComponent("box/sub")).start(window: nil) { _ in xdone2 = true }
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                check(!xdone1 && !xdone2 && !fm.fileExists(atPath: xsub.appendingPathComponent("Box").path),
                      "on exFAT a copy into its own subfolder by a link or other letter case is refused")
                let vol = try? volume.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey, .volumeAvailableCapacityKey])
                check(vol.map { HomeView.freeBytes($0) > 0 } ?? false, "an exFAT disk's free space is not 0 (issue 758)")
                _ = hdiutil(["detach", volume.path])
                done()
            }
        }
    }

    /// 15. moving a file between the two panes updates both panes at once (issue 1357):
    /// dragging from the active or inactive pane, moving to the other pane, and undoing a move.
    private static func dualPaneMove(_ root: URL, then done: @escaping () -> Void) {
        let fm = FileManager.default
        let leftDir = root.appendingPathComponent("pane-left")
        let rightDir = root.appendingPathComponent("pane-right")
        try? fm.createDirectory(at: leftDir, withIntermediateDirectories: true)
        try? fm.createDirectory(at: rightDir, withIntermediateDirectories: true)
        let first = leftDir.appendingPathComponent("first.txt")
        let second = leftDir.appendingPathComponent("second.txt")
        fm.createFile(atPath: first.path, contents: Data("1".utf8))
        fm.createFile(atPath: second.path, contents: Data("2".utf8))

        let wc = BrowserWindowController(url: leftDir)
        wc.toggleDualPane(nil)
        wc.navigate(to: rightDir)

        func waitUntil(timeout: TimeInterval = 5, _ ready: @escaping () -> Bool, then next: @escaping (Bool) -> Void) {
            let deadline = Date().addingTimeInterval(timeout)
            func poll() {
                if ready() { return next(true) }
                if Date() >= deadline { return next(false) }
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { MainActor.assumeIsolated { poll() } }
            }
            poll()
        }

        waitUntil({ wc.leftList.folder?.rowOf(name: "first.txt") != nil && wc.rightList.url == rightDir.standardizedFileURL && wc.rightList.folder != nil }) { ok in
            check(ok && wc.rightList.folder?.rowOf(name: "first.txt") == nil,
                  "dual pane starts with files listed in the left pane only")
            // 15a. drag from active left pane to inactive right pane
            wc.leftList.onFocus?()
            wc.rightList.transfer([first], into: rightDir, kind: .move, selectHere: true)
            waitUntil({ wc.leftList.folder?.rowOf(name: "first.txt") == nil && wc.rightList.folder?.rowOf(name: "first.txt") != nil }) { ok in
                check(ok, "moving from the active left pane to the right pane removes it from the left pane at once")
                // 15b. drag from now-inactive left pane to active right pane
                wc.rightList.transfer([second], into: rightDir, kind: .move, selectHere: true)
                waitUntil({ wc.leftList.folder?.rowOf(name: "second.txt") == nil && wc.rightList.folder?.rowOf(name: "second.txt") != nil }) { ok in
                    check(ok, "moving from the inactive left pane to the active right pane removes it from the left pane at once")
                    // 15c. Move to Other Pane (⇧F6) from right pane back to inactive left pane
                    wc.moveToOtherPane(nil)
                    waitUntil({ wc.rightList.folder?.rowOf(name: "second.txt") == nil && wc.leftList.folder?.rowOf(name: "second.txt") != nil }) { ok in
                        check(ok, "Move to Other Pane updates both the source and destination panes")
                        // 15d. Undo (⌘Z) brings it back to the right pane and removes it from the left pane
                        FileUndo.shared.manager.undo()
                        waitUntil({ wc.leftList.folder?.rowOf(name: "second.txt") == nil && wc.rightList.folder?.rowOf(name: "second.txt") != nil }) { ok in
                            check(ok, "undoing a dual-pane move updates both panes")
                            wc.close()
                            done()
                        }
                    }
                }
            }
        }
    }

    /// 16. a closed window goes from memory with both its panes (issue 1791): closures that
    /// held the window or a pane kept every closed window and its views alive.
    private static func closedWindowFreed(_ root: URL, then done: @escaping () -> Void) {
        final class Weak { weak var window: BrowserWindowController?; weak var left: FileListController?; weak var right: FileListController? }
        let w = Weak()
        do {
            let wc = AppDelegate.shared.openWindow(at: root)
            wc.toggleDualPane(nil)
            wc.openTab(root)
            wc.toggleShelf(nil)
            w.window = wc; w.left = wc.leftList; w.right = wc.rightList
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
            MainActor.assumeIsolated { w.window?.window?.performClose(nil) }
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
                MainActor.assumeIsolated {
                    check(w.window == nil, "a closed window goes from memory")
                    check(w.left == nil && w.right == nil, "a closed window's two panes go from memory")
                    done()
                }
            }
        }
    }

    /// 17. a right-click in the Name column past the end of a name opens the folder's menu, as
    /// on empty space; on the name itself, the item's menu.
    private static func besideName(_ root: URL, then done: @escaping () -> Void) {
        let dir = root.appendingPathComponent("beside-name")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: dir.appendingPathComponent("a.txt").path, contents: Data("a".utf8))
        let wc = AppDelegate.shared.openWindow(at: dir)
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
            MainActor.assumeIsolated {
                let t = wc.list.table
                @MainActor func menu(atX x: CGFloat) -> [String] {
                    let row = t.rect(ofRow: 0)
                    let p = t.convert(NSPoint(x: x, y: row.midY), to: nil)
                    guard let e = NSEvent.mouseEvent(with: .rightMouseDown, location: p, modifierFlags: [], timestamp: 0, windowNumber: wc.window?.windowNumber ?? 0, context: nil, eventNumber: 0, clickCount: 1, pressure: 1) else { return [] }
                    return t.menu(for: e)?.items.map(\.title) ?? []
                }
                let name = t.tableColumns.firstIndex { $0.identifier.rawValue == ListColumn.name.rawValue } ?? 0
                let col = t.rect(ofColumn: name)
                check(t.numberOfRows == 1 && menu(atX: col.maxX - 10).contains(String(localized: "Disk usage")),
                      "a right-click beside a name opens the folder's menu")
                check(!menu(atX: col.minX + 40).contains(String(localized: "Disk usage")),
                      "a right-click on a name opens the item's menu")
                wc.close()
                done()
            }
        }
    }

    /// 18. a picture replaced in place (Finder's Replace) shows its new thumbnail in Tiles
    /// without leaving the folder (issue 1976): the cache was keyed by path alone.
    private static func replacedPicture(_ root: URL, then done: @escaping () -> Void) {
        let dir = root.appendingPathComponent("replaced-picture")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let file = dir.appendingPathComponent("proof.png")
        func png(_ color: NSColor, side: Int) -> Data {
            let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: side, pixelsHigh: side, bitsPerSample: 8, samplesPerPixel: 4,
                                       hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
            color.setFill()
            NSRect(x: 0, y: 0, width: side, height: side).fill()
            NSGraphicsContext.restoreGraphicsState()
            return rep.representation(using: .png, properties: [:])!
        }
        try? png(.red, side: 64).write(to: file)
        let wc = AppDelegate.shared.openWindow(at: dir)
        // with one layout everywhere Tiles become the default view: put the setting back after
        let d = UserDefaults.standard, was = d.object(forKey: "viewMode")
        wc.list.setViewMode(.tiles)
        if let was { d.set(was, forKey: "viewMode") } else { d.removeObject(forKey: "viewMode") }
        @MainActor func blueness() -> CGFloat? {
            guard let item = wc.list.tiles.item(at: IndexPath(item: 0, section: 0)) as? TileItem, item.tile.isThumbnail,
                  let cg = item.tile.picture.image?.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return nil }
            let c = NSBitmapImageRep(cgImage: cg).colorAt(x: cg.width / 2, y: cg.height / 2)?.usingColorSpace(.deviceRGB)
            return c.map { $0.blueComponent - $0.redComponent }
        }
        func waitUntil(_ ready: @escaping () -> Bool, then next: @escaping (Bool) -> Void) {
            let deadline = Date().addingTimeInterval(6)
            func poll() {
                if ready() { return next(true) }
                if Date() >= deadline { return next(false) }
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { MainActor.assumeIsolated { poll() } }
            }
            poll()
        }
        waitUntil({ (blueness() ?? 0) < -0.5 }) { red in
            check(red, "Tiles show a picture's thumbnail")
            try? png(.blue, side: 96).write(to: file, options: .atomic)
            waitUntil({ (blueness() ?? 0) > 0.5 }) { blue in
                check(blue, "a picture replaced in place shows its new thumbnail (issue 1976)")
                wc.close()
                done()
            }
        }
    }

    /// 19. a Finder alias of a folder opens that folder here, not in Finder (issue 2344): an alias is
    /// a file of its own, so it was handed to NSWorkspace like any document.
    private static func folderAlias(_ root: URL, then done: @escaping () -> Void) {
        let dir = root.appendingPathComponent("folder-alias")
        let target = dir.appendingPathComponent("target")
        try? FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
        guard let alias = try? FileOps.makeAlias(target, in: dir) else {
            check(false, "an alias of a folder can be made")
            return done()
        }
        check(FinderAlias.folder(alias)?.standardizedFileURL == target.standardizedFileURL && FinderAlias.folder(target) == nil,
              "a folder's alias resolves to the folder, the folder itself is no alias")
        let link = dir.appendingPathComponent("link")
        try? FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)
        check(FinderAlias.original(alias)?.standardizedFileURL == target.standardizedFileURL
              && FinderAlias.original(link)?.standardizedFileURL == target.standardizedFileURL
              && FinderAlias.original(target) == nil,
              "an alias and a link have an original to show, a plain folder has none (issue 3774)")
        let wc = AppDelegate.shared.openWindow(at: dir)
        let d = UserDefaults.standard, was = d.object(forKey: "viewMode")
        wc.list.setViewMode(.details)
        if let was { d.set(was, forKey: "viewMode") } else { d.removeObject(forKey: "viewMode") }
        // the user's own settings are used: put this one back as it was
        let newTab = d.object(forKey: "foldersInNewTab")
        AppSettings.foldersInNewTab = false
        func waitUntil(_ ready: @escaping () -> Bool, then next: @escaping (Bool) -> Void) {
            let deadline = Date().addingTimeInterval(6)
            func poll() {
                if ready() { return next(true) }
                if Date() >= deadline { return next(false) }
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { MainActor.assumeIsolated { poll() } }
            }
            poll()
        }
        waitUntil({ wc.list.folder?.rowOf(name: alias.lastPathComponent) != nil }) { listed in
            if listed, let row = wc.list.folder?.rowOf(name: alias.lastPathComponent) {
                wc.list.table.selectRowIndexes(IndexSet(integer: Int(row)), byExtendingSelection: false)
                wc.list.openSelected()
            }
            waitUntil({ wc.list.url?.standardizedFileURL == target.standardizedFileURL }) { opened in
                check(listed && opened, "opening a folder's alias opens the folder here (issue 2344)")
                if let newTab { d.set(newTab, forKey: "foldersInNewTab") } else { d.removeObject(forKey: "foldersInNewTab") }
                wc.close()
                done()
            }
        }
    }

    /// 20. a folder given an icon of its own in Finder shows it, a plain folder the plain icon (issue 2343).
    private static func ownFolderIcon(_ root: URL, then done: @escaping () -> Void) {
        let dir = root.appendingPathComponent("own-icon")
        let fm = FileManager.default
        for name in ["custom", "plain"] { try? fm.createDirectory(at: dir.appendingPathComponent(name), withIntermediateDirectories: true) }
        let custom = dir.appendingPathComponent("custom").path, plain = dir.appendingPathComponent("plain").path
        let picture = NSImage(size: NSSize(width: 64, height: 64), flipped: false) { r in NSColor.systemPink.setFill(); r.fill(); return true }
        let set = NSWorkspace.shared.setIcon(picture, forFile: custom, options: [])
        check(set && ItemDisplay.hasOwnIcon(custom) && !ItemDisplay.hasOwnIcon(plain),
              "a folder's own Finder icon is seen, a plain folder has none")
        if let f = try? Folder.open(path: dir.path, column: .name, ascending: true, foldersFirst: true, showHidden: false),
           let ci = f.rowOf(name: "custom").flatMap({ f.item(row: $0) }), let pi = f.rowOf(name: "plain").flatMap({ f.item(row: $0) }) {
            let display = ItemDisplay()
            let a = display.icon(ci, path: custom), b = display.icon(pi, path: plain), c = display.icon(pi, path: plain)
            check(a !== b && b === c, "a folder with its own icon shows it in the list (issue 2343)")
        } else {
            check(false, "a folder with its own icon shows it in the list (issue 2343)")
        }
        done()
    }

    /// 20b. symbolic links carry a bottom-left badge without mutating cached base icons (issue 5449).
    private static func symlinkBadge(_ root: URL, then done: @escaping () -> Void) {
        let fm = FileManager.default
        let dir = root.appendingPathComponent("symlink-badge")
        let realFile = dir.appendingPathComponent("real.txt")
        let realDir = dir.appendingPathComponent("real-dir")
        let fileLink = dir.appendingPathComponent("file-link.txt")
        let dirLink = dir.appendingPathComponent("dir-link")
        let brokenLink = dir.appendingPathComponent("broken-link.txt")
        try? fm.createDirectory(at: realDir, withIntermediateDirectories: true)
        fm.createFile(atPath: realFile.path, contents: Data("x".utf8))
        func ln(_ target: String, _ link: String) -> Bool {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/bin/ln")
            p.arguments = ["-s", target, link]
            p.standardOutput = FileHandle.nullDevice
            p.standardError = FileHandle.nullDevice
            guard (try? p.run()) != nil else { return false }
            p.waitUntilExit()
            return p.terminationStatus == 0
        }
        guard ln("real.txt", fileLink.path),
              ln("real-dir", dirLink.path),
              ln("/nonexistent-rf-5449-target", brokenLink.path),
              let f = try? Folder.open(path: dir.path, column: .name, ascending: true, foldersFirst: true, showHidden: false)
        else {
            check(false, "symlink badge fixture creates symlinks and opens folder (issue 5449)")
            return done()
        }
        func entry(_ name: String) -> FileItem? { f.rowOf(name: name).flatMap { f.item(row: $0) } }
        guard let fi = entry("real.txt"), let di = entry("real-dir"),
              let fl = entry("file-link.txt"), let dl = entry("dir-link"), let bl = entry("broken-link.txt")
        else {
            check(false, "symlink badge fixture lists all items (issue 5449)")
            return done()
        }
        check(!fi.link && !di.link && fl.link && dl.link && bl.link,
              "Folder reports link == true only for file, directory and broken symlinks (issue 5449)")
        func render(_ image: NSImage, side: Int = 64) -> NSBitmapImageRep {
            let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: side, pixelsHigh: side, bitsPerSample: 8, samplesPerPixel: 4,
                                       hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
            image.draw(in: NSRect(x: 0, y: 0, width: side, height: side), from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: false, hints: nil)
            NSGraphicsContext.restoreGraphicsState()
            return rep
        }
        func diffPixels(_ a: NSBitmapImageRep, _ b: NSBitmapImageRep, x: Range<Int>, y: Range<Int>) -> Int {
            var count = 0
            for py in y {
                for px in x {
                    guard let ca = a.colorAt(x: px, y: py)?.usingColorSpace(.deviceRGB),
                          let cb = b.colorAt(x: px, y: py)?.usingColorSpace(.deviceRGB) else { continue }
                    if abs(ca.redComponent - cb.redComponent) > 0.02
                        || abs(ca.greenComponent - cb.greenComponent) > 0.02
                        || abs(ca.blueComponent - cb.blueComponent) > 0.02
                        || abs(ca.alphaComponent - cb.alphaComponent) > 0.02 {
                        count += 1
                    }
                }
            }
            return count
        }
        let display = ItemDisplay()
        let fileIconBefore = display.icon(fi, path: realFile.path)
        let dirIconBefore = display.icon(di, path: realDir.path)
        let fileRepBefore = render(fileIconBefore)
        let dirRepBefore = render(dirIconBefore)
        let fileLinkRep = render(display.icon(fl, path: fileLink.path))
        let dirLinkRep = render(display.icon(dl, path: dirLink.path))
        let brokenLinkRep = render(display.icon(bl, path: brokenLink.path))
        let fileIconAfter = display.icon(fi, path: realFile.path)
        let dirIconAfter = display.icon(di, path: realDir.path)
        let blX = 0..<32, blY = 32..<64
        check(diffPixels(fileRepBefore, fileLinkRep, x: blX, y: blY) > 20,
              "file symlink icon shows a distinct bottom-left badge (issue 5449)")
        check(diffPixels(dirRepBefore, dirLinkRep, x: blX, y: blY) > 20,
              "directory symlink icon shows a distinct bottom-left badge (issue 5449)")
        check(diffPixels(fileRepBefore, brokenLinkRep, x: blX, y: blY) > 20,
              "broken symlink icon shows a distinct bottom-left badge (issue 5449)")
        check(fileIconBefore === fileIconAfter && dirIconBefore === dirIconAfter
              && diffPixels(fileRepBefore, render(fileIconAfter), x: 0..<64, y: 0..<64) == 0
              && diffPixels(dirRepBefore, render(dirIconAfter), x: 0..<64, y: 0..<64) == 0,
              "badging symlinks does not mutate cached regular file or folder icons (issue 5449)")
        let plainThumb = NSImage(size: NSSize(width: 96, height: 96), flipped: false) { r in
            NSColor.systemBlue.setFill(); r.fill(); return true
        }
        let plainThumbRep = render(plainThumb, side: 96)
        let badgedThumbRep = render(display.withLinkBadge(plainThumb), side: 96)
        check(diffPixels(plainThumbRep, badgedThumbRep, x: 0..<48, y: 48..<96) > 50
              && diffPixels(plainThumbRep, render(plainThumb, side: 96), x: 0..<96, y: 0..<96) == 0,
              "withLinkBadge badges a thumbnail at bottom-left without mutating it (issue 5449)")
        done()
    }

    /// 21. a mouse wheel turned down moves the List (filled column by column) sideways (issue 3287).
    private static func listWheel(_ root: URL, then done: @escaping () -> Void) {
        let dir = root.appendingPathComponent("list-wheel")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        for i in 0..<400 {
            FileManager.default.createFile(atPath: dir.appendingPathComponent(String(format: "a file with a long enough name %03d.txt", i)).path, contents: nil)
        }
        let wc = AppDelegate.shared.openWindow(at: dir)
        func waitUntil(_ ready: @escaping () -> Bool, then next: @escaping (Bool) -> Void) {
            let deadline = Date().addingTimeInterval(6)
            func poll() {
                if ready() { return next(true) }
                if Date() >= deadline { return next(false) }
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { MainActor.assumeIsolated { poll() } }
            }
            poll()
        }
        // A scroll view does not move for a wheel event made here (it takes only the window's own
        // event stream), so this checks what the List hands on: the wheel turned into sideways.
        func wheelTest() {
            waitUntil({ wc.list.listByColumns && wc.list.tiles.numberOfItems(inSection: 0) == 400 }) { ready in
                var ok = false
                if let cg = CGEvent(scrollWheelEvent2Source: nil, units: .line, wheelCount: 1, wheel1: -3, wheel2: 0, wheel3: 0),
                   let e = NSEvent(cgEvent: cg) {
                    let t = TileCollectionView.sideways(e)
                    ok = e.scrollingDeltaY != 0 && t.scrollingDeltaX == e.scrollingDeltaY && t.scrollingDeltaY == 0
                }
                check(ready && ok, "a mouse wheel moves the List sideways (issue 3287)")
                wc.close()
                done()
            }
        }
        // the folder is read first: a load that ends later would put back the folder's own layout
        waitUntil({ wc.list.folder?.count() == 400 }) { _ in
            // the List fills by columns only without groups; the user's own settings are used,
            // so the layout is put back as it was
            let d = UserDefaults.standard, keys = ["viewMode", "groupBy", "folderLayouts"]
            let was = keys.map { d.object(forKey: $0) }
            wc.list.group(by: .none)
            wc.list.setViewMode(.list)
            for (key, value) in zip(keys, was) {
                if let value { d.set(value, forKey: key) } else { d.removeObject(forKey: key) }
            }
            wheelTest()
        }
    }

    /// 22. HyperSearch (discussion 3314): what it asks Spotlight for, what it keeps of the answer
    /// and in which order, and the panel's keys. Spotlight does not index the scratch folder, so
    /// the rows are given to the panel here, and no real query runs.
    private static func hyperSearch(_ root: URL, then done: @escaping () -> Void) {
        // a copy that never had the switch touched has it off, and no second shortcut
        check(UserDefaults.standard.object(forKey: "hyperSearch") != nil || (!AppSettings.hyperSearch && !GlobalHotKey.holds(.search)),
              "HyperSearch and its shortcut are off until they are switched on")
        check(GlobalHotKey.searchChoices.contains { $0.id == AppSettings.hyperSearchHotKey } && AppSettings.hyperSearchHotKey != AppSettings.globalHotKey,
              "HyperSearch's shortcut is not the one that opens a window")

        let condition = HyperSearchMatch.predicate("rep*rt \"q\" back\\slash why?")
        func found(_ name: String) -> Bool { condition?.evaluate(with: ["kMDItemFSName": name]) ?? false }
        check(HyperSearchMatch.predicate("  ") == nil && HyperSearchMatch.predicate("one") != nil
                && found("My REP*RT \"q\" back\\slash why?.txt") && !found("My report \"q\" back\\slash why?.txt")
                && !found("rep*rt \"q\" back\\slash whyX.txt") && !found("rep*rt back\\slash why?"),
              "HyperSearch asks for every typed word in the name, with * ? \" and \\ as themselves")
        check(HyperSearchMatch.named("It's a Résumé.pdf", ["resume", "it's"]) && !HyperSearchMatch.named("items.txt", ["it's"]),
              "a name that only has the pieces of a typed word is not a result")

        let home = "/Users/someone"
        func kept(_ path: String) -> Bool { HyperSearchMatch.keeps(path, home: home) { $0.hasSuffix(".photoslibrary") || $0.hasSuffix(".app") } }
        check(kept(home + "/Documents/report.pdf") && kept(home + "/Documents/Library/report.pdf") && kept("/Volumes/Disk/report.pdf")
                && kept(home + "/Library/Mobile Documents/com~apple~CloudDocs/report.pdf") && kept(home + "/Library/CloudStorage/Dropbox/report.pdf")
                && kept(home + "/Library/Mobile Documents/com~apple~Keynote/Documents/report.key") && kept(home + "/Pictures/Photos.photoslibrary"),
              "HyperSearch keeps the user's files, the cloud folders in the Library included")
        check(!kept(home + "/Library/Caches/report.pdf") && !kept("/Library/Logs/report.log") && !kept("/System/Library/report.plist")
                && !kept("/usr/share/report") && !kept(home + "/.config/report.toml") && !kept(home + "/code/.git/report")
                && !kept(home + "/Pictures/Photos.photoslibrary/report.db") && !kept("/Applications/Report.app")
                && !kept("/Applications/Report.app/Contents/report.txt") && !kept(home + "/Library/Mobile Documents/com~apple~Keynote/Documents")
                && !kept(home + "/code/node_modules/jest/report.js") && !kept(home + "/code/node_modules") && !kept(home + "/Library"),
              "HyperSearch leaves out the Library and system folders, hidden items, the inside of packages, downloaded code and apps")

        let order = HyperSearchMatch.merge(
            [], with: [home + "/a/b/report.pdf", home + "/my preport.pdf", home + "/annual report.pdf", home + "/report.pdf", home + "/Library/report.pdf", home + "/notes.txt"],
            words: ["report"], home: home) { _ in false }
        check(order.map(\.path) == [home + "/report.pdf", home + "/a/b/report.pdf", home + "/annual report.pdf", home + "/my preport.pdf"],
              "HyperSearch lists a name that starts with the word first, then a word's start, then the nearer item of two alike")
        check(HyperSearchMatch.merge([], with: [home + "/a/reports", home + "/b/report.md"], words: ["report"], home: home) { _ in false }.first?.path == home + "/b/report.md",
              "a file's extension does not put it behind a longer name in HyperSearch")
        check(HyperSearchMatch.merge([], with: [home + "/Pictures/shots/docking", home + "/code/docs", home + "/Documents", home + "/code/doc.js"], words: ["doc"], home: home) { _ in false }
                .map(\.path) == [home + "/Documents", home + "/code/doc.js", home + "/code/docs", home + "/Pictures/shots/docking"],
              "a few typed letters find the folder near the top of the disk before the ones inside projects")
        check(HyperSearchMatch.merge([], with: (0..<200).map { home + "/report \($0).txt" }, words: ["report"], home: home) { _ in false }.count == HyperSearchMatch.kept,
              "HyperSearch keeps the best results only")

        // apps (discussion 3314: "plus apps")
        let apps = root.appendingPathComponent("apps").path
        for folder in ["Zen.app", "Utilities/Term.app", "Big.app/Contents/Helper.app", ".hidden/Old.app", "Chrome Apps.localized/Docs.app"] {
            try? FileManager.default.createDirectory(atPath: apps + "/" + folder, withIntermediateDirectories: true)
        }
        FileManager.default.createFile(atPath: apps + "/notes.txt", contents: Data("1".utf8))
        check(Set(HyperSearchApps.scan([apps]).keys) == [apps + "/Zen.app", apps + "/Utilities/Term.app", apps + "/Big.app", apps + "/Chrome Apps.localized/Docs.app"],
              "HyperSearch lists the apps in the app folders and the folders inside them, not inside an app or a hidden folder")
        let installed = HyperSearchApps.all(home: NSHomeDirectory())
        check(installed["/System/Applications/Calculator.app"] != nil && installed["/System/Library/CoreServices/Finder.app"] != nil
                && !installed.keys.contains { $0.hasPrefix("/System/Library/CoreServices/Finder.app/") || $0.contains("/Library/Application Support/") },
              "HyperSearch knows this Mac's apps and Finder, and not the helpers inside apps")
        let mixed = HyperSearchMatch.merge(
            [], with: [home + "/notes.txt", home + "/Downloads"], apps: ["/System/Applications/Notes.app", "/Applications/Shadow Do.app"],
            words: ["no"], home: home, appName: { $0.hasSuffix("Notes.app") ? "Bilješke" : (($0 as NSString).lastPathComponent as NSString).deletingPathExtension }) { $0.hasSuffix(".app") }
        check(mixed.map(\.path) == ["/System/Applications/Notes.app", home + "/notes.txt"] && mixed.first?.name == "Bilješke" && mixed.first?.isApp == true,
              "HyperSearch lists an app before a file that has the words as well, under the name macOS shows")
        check(HyperSearchMatch.merge([], with: [home + "/Documents"], apps: ["/Applications/Shadowdo.app"], words: ["do"], home: home) { $0.hasSuffix(".app") }
                .map(\.path) == [home + "/Documents", "/Applications/Shadowdo.app"],
              "a name that starts with the words comes before an app that only has them inside a word")
        check(HyperSearchMatch.merge([], with: [home + "/settings.gradle.kts", home + "/settings"], apps: ["/System/Applications/System Settings.app"],
                                     words: ["settings"], home: home) { $0.hasSuffix(".app") }.first?.path == "/System/Applications/System Settings.app",
              "an app with a word of its name starting with the typed word comes before the files")

        let dir = root.appendingPathComponent("hyper")
        let folder = dir.appendingPathComponent("Found Folder"), file = dir.appendingPathComponent("found.txt")
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: file.path, contents: Data("1".utf8))
        let tool = dir.appendingPathComponent("Tool.app")
        try? FileManager.default.createDirectory(at: tool, withIntermediateDirectories: true)
        let toolRow = HyperSearchRow(tool.path, name: "Tool")
        check(toolRow?.isFolder == false && toolRow?.name == "Tool" && HyperSearchRow(file.path)?.name == "found.txt",
              "an app in HyperSearch is started, not opened as a folder, and shows the name macOS shows")
        func waitUntil(_ ready: @escaping () -> Bool, then next: @escaping (Bool) -> Void) {
            let deadline = Date().addingTimeInterval(5)
            func poll() {
                if ready() { return next(true) }
                if Date() >= deadline { return next(false) }
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { MainActor.assumeIsolated { poll() } }
            }
            poll()
        }
        let before = AppDelegate.shared.controllers
        func shows(_ url: URL) -> Bool { AppDelegate.shared.controllers.contains { $0.current.standardizedFileURL == url.standardizedFileURL } }

        HyperSearch.show()
        HyperSearch.demoRows([folder, file])
        let open = HyperSearch.isOpen
        HyperSearch.demoKey(#selector(NSResponder.cancelOperation(_:)))
        check(open && !HyperSearch.isOpen, "Esc closes HyperSearch")

        // the bar look: it opens into the whole card, without a jump at the end of the motion
        let last = HyperSearchBar.opening(HyperSearchBar.openTime - 1, 500)
        check(last.map { abs($0.w - HyperSearchBar.width) < 1 && abs($0.h - 500) < 1 && abs($0.dy) < 1 && $0.content == 1 } == true
                && HyperSearchBar.opening(HyperSearchBar.openTime, 500) == nil, "HyperSearch's bar opens into its whole card")
        let screen = NSRect(x: 100, y: 0, width: 1920, height: 1000)
        let own = HyperSearchBar.place(screen, moved: .zero)
        let far = HyperSearchBar.place(screen, moved: CGSize(width: 9000, height: 9000))
        check(own == NSPoint(x: 1060, y: 720) && far.x + HyperSearchBar.width / 2 == 2004 && far.y == HyperSearchBar.gap + HyperSearchBar.leastHeight,
              "HyperSearch's bar opens in the upper middle, and a moved one stays on the screen")
        let look = AppSettings.hyperSearchBar
        AppSettings.hyperSearchBar = true
        HyperSearch.show()
        HyperSearch.demoRows([folder, file])
        let barOpen = HyperSearch.isOpen
        HyperSearch.demoKey(#selector(NSResponder.cancelOperation(_:)))
        AppSettings.hyperSearchBar = look
        check(barOpen && !HyperSearch.isOpen, "Esc closes HyperSearch in the bar look")

        // Return on the first row, the folder
        HyperSearch.show()
        HyperSearch.demoRows([folder, file])
        HyperSearch.demoKey(#selector(NSResponder.insertNewline(_:)))
        waitUntil({ shows(folder) }) { ok in
            check(ok && !HyperSearch.isOpen, "Return on a folder in HyperSearch opens it in rustyfiles")
            // ⌘Return on the second row, the file: its folder
            HyperSearch.show()
            HyperSearch.demoRows([folder, file])
            HyperSearch.demoKey(#selector(NSResponder.moveDown(_:)))
            HyperSearch.demoKey(#selector(NSResponder.insertNewline(_:)), reveal: true)
            waitUntil({ shows(dir) }) { ok in
                check(ok && !HyperSearch.isOpen, "⌘Return in HyperSearch shows the item's folder in rustyfiles")
                for wc in AppDelegate.shared.controllers where !before.contains(where: { $0 === wc }) { wc.close() }
                done()
            }
        }
    }

    /// 23. the Columns view: the open folder's rows are laid out as the side columns' rows are
    private static func columnsRows(_ root: URL, then done: @escaping () -> Void) {
        let fm = FileManager.default
        let base = root.appendingPathComponent("columns-rows"), dir = base.appendingPathComponent("open")
        for d in ["a-folder", "b.app"] { try? fm.createDirectory(at: dir.appendingPathComponent(d), withIntermediateDirectories: true) }
        fm.createFile(atPath: dir.appendingPathComponent("c.txt").path, contents: Data())
        let d = UserDefaults.standard, keys = ["viewMode", "syncLayout", "adaptiveLayout", "columnViewStartAtFolder", "groupBy"]
        let was = keys.map { d.object(forKey: $0) }
        // (rows grouped by date would each carry a header above the first one)
        AppSettings.groupBy = .none
        AppSettings.columnViewStartAtFolder = false
        AppSettings.syncLayout = true
        AppSettings.adaptiveLayout = false
        let wc = AppDelegate.shared.openWindow(at: dir)
        wc.window?.setContentSize(NSSize(width: 1700, height: 700))
        let list = wc.list
        list.setViewMode(.columns)
        /// the row views of the list, in order
        @MainActor func rows() -> [FileRowView] {
            wc.window?.contentView?.layoutSubtreeIfNeeded()
            return (0..<list.table.numberOfRows).compactMap { list.table.rowView(atRow: $0, makeIfNecessary: true) as? FileRowView }
        }
        @MainActor func name(_ row: Int) -> NameCellView? { list.table.view(atColumn: 0, row: row, makeIfNecessary: true) as? NameCellView }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
            MainActor.assumeIsolated {
                let shown = rows()
                if let side = list.millerLeft.last(where: { $0.dir != nil }), let sideRows = side.documentView, shown.count == 3 {
                    let box = shown[0].convert(shown[0].box, to: nil)
                    let mark = sideRows.convert(NSRect(x: 4, y: 4, width: sideRows.bounds.width - 9, height: ColumnMetrics.rowH), to: nil)
                    check(shown.allSatisfy { $0.frame.height == ColumnMetrics.rowH }, "Columns: the open folder's rows are as high as the side columns' (got \(shown.map(\.frame.height)))")
                    check(box.minY == mark.minY && box.height == mark.height, "Columns: they start on the same line (got \(box.minY) and \(mark.minY))")
                    check(box.width == mark.width && box.minX - list.table.convert(NSPoint.zero, to: nil).x == 4, "Columns: the selection is as wide as in the side columns (got \(box.width) and \(mark.width))")
                    check(shown.map(\.chevron) == [true, false, false], "Columns: an arrow for the folder, none for the package or the file")
                    name(0)?.layoutSubtreeIfNeeded(); name(2)?.layoutSubtreeIfNeeded()
                    check(name(0)?.textField?.frame.maxX == 250 - 5 - 24 + 2 && name(2)?.textField?.frame.maxX == 250 - 5 - 8 + 2, "Columns: names are cut where the side columns cut them")
                } else {
                    check(false, "Columns: the open folder lists three rows beside its parent")
                }
                /// the height of the first name's field, laid out
                @MainActor func fieldHeight() -> CGFloat {
                    name(0)?.layoutSubtreeIfNeeded()
                    return name(0)?.textField?.frame.height ?? 0
                }
                let label = fieldHeight()
                list.table.selectRowIndexes([0], byExtendingSelection: false)
                list.beginRename()
                let editing = fieldHeight()
                check(name(0)?.textField?.isEditable == true && editing >= 20 && editing <= ColumnMetrics.rowH, "Columns: the rename field is high enough for the name (got \(editing))")
                if let field = name(0)?.textField, let editor = field.currentEditor() as? NSTextView {
                    _ = list.control(field, textView: editor, doCommandBy: #selector(NSResponder.cancelOperation(_:)))
                }
                check(name(0)?.textField?.isEditable == false && fieldHeight() == label, "Columns: the field is a label of its old height after a cancelled rename")
                /// the selection after a right click at `x` of the first row, with the last row selected
                @MainActor func rightClicked(_ x: CGFloat) -> IndexSet {
                    list.table.selectRowIndexes([2], byExtendingSelection: false)
                    let spot = NSPoint(x: x, y: list.table.rect(ofRow: 0).midY)
                    if let e = NSEvent.mouseEvent(with: .rightMouseDown, location: list.table.convert(spot, to: nil), modifierFlags: [], timestamp: 0,
                                                  windowNumber: wc.window?.windowNumber ?? 0, context: nil, eventNumber: 0, clickCount: 1, pressure: 1) {
                        _ = list.table.menu(for: e)
                    }
                    return list.table.selectedRowIndexes
                }
                check(rightClicked(250 - 5 - 14) == [0], "Columns: a right click on a folder's arrow is a click on the folder")
                check(rightClicked(180).isEmpty, "Columns: a right click well past the name still opens the folder's own menu")
                list.setViewMode(.details)
                let plain = rows()
                check(plain.count == 3 && plain.allSatisfy { !$0.inColumn && !$0.chevron && $0.frame.height == Metrics.rowHeight && $0.box.minX == 6 }
                    && name(0)?.lead == ListGeometry.lead + 8 && name(0)?.trailPad == 8 && name(0)?.textHeight == nil, "Details after Columns: rows as before")
                for (key, value) in zip(keys, was) { if let value { d.set(value, forKey: key) } else { d.removeObject(forKey: key) } }
                wc.close()
                done()
            }
        }
    }

    /// 23. the file list's scroll bars: they stay overlay when macOS switches to the legacy
    /// style, show only when there is something to scroll, and follow Show scroll bars.
    private static func scrollBars(_ root: URL, then done: @escaping () -> Void) {
        let fm = FileManager.default
        let base = root.appendingPathComponent("scroll-bars"), short = base.appendingPathComponent("short"), long = base.appendingPathComponent("long")
        for d in [short, long] { try? fm.createDirectory(at: d, withIntermediateDirectories: true) }
        fm.createFile(atPath: short.appendingPathComponent("only.txt").path, contents: Data())
        for i in 0..<300 { fm.createFile(atPath: long.appendingPathComponent("\(i).txt").path, contents: Data()) }
        let d = UserDefaults.standard, keys = ["viewMode", "syncLayout", "adaptiveLayout", "columnViewStartAtFolder", "showScrollBars"]
        let was = keys.map { d.object(forKey: $0) }
        AppSettings.columnViewStartAtFolder = false
        AppSettings.syncLayout = true
        AppSettings.adaptiveLayout = false
        AppSettings.showScrollBars = true
        let wc = AppDelegate.shared.openWindow(at: short)
        wc.window?.setContentSize(NSSize(width: 1700, height: 700))
        let list = wc.list
        /// after the listing and the layout have settled
        func later(_ next: @escaping @MainActor () -> Void) {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { MainActor.assumeIsolated {
                wc.window?.contentView?.layoutSubtreeIfNeeded()
                next()
            } }
        }
        /// what macOS does to every scroll view when a mouse is attached
        @MainActor func switchToLegacy(_ s: NSScrollView) {
            s.scrollerStyle = .legacy
            s.tile()
            s.layoutSubtreeIfNeeded()
        }
        @MainActor func barShown(_ s: NSScrollView) -> Bool { s.hasVerticalScroller && s.verticalScroller?.isHidden == false }
        @MainActor func checkBars(_ what: String, _ s: NSScrollView?, shown: Bool) {
            guard let s else { return check(false, "scroll bars: \(what) has a scroll view") }
            switchToLegacy(s)
            check(s.scrollerStyle == .overlay && s.contentSize.width == s.frame.width,
                  "scroll bars: \(what) stays overlay and keeps its width after macOS switches to legacy (got style \(s.scrollerStyle.rawValue), \(s.contentSize.width) of \(s.frame.width))")
            check(barShown(s) == shown, "scroll bars: \(what) \(shown ? "has a bar" : "has no bar")")
        }
        list.setViewMode(.details)
        later {
            checkBars("a short folder in Details", list.table.enclosingScrollView, shown: false)
            list.setViewMode(.tiles)
            later {
                checkBars("a short folder in Tiles", list.tiles.enclosingScrollView, shown: false)
                list.setViewMode(.columns)
                later {
                    checkBars("a short folder in Columns", list.table.enclosingScrollView, shown: false)
                    checkBars("a side column", list.millerLeft.last(where: { $0.dir != nil }), shown: false)
                    wc.navigate(to: long)
                    later {
                        checkBars("a long folder in Columns", list.table.enclosingScrollView, shown: true)
                        list.setViewMode(.tiles)
                        later {
                            checkBars("a long folder in Tiles", list.tiles.enclosingScrollView, shown: true)
                            AppSettings.showScrollBars = false
                            later {
                                checkBars("Tiles with Show scroll bars off", list.tiles.enclosingScrollView, shown: false)
                                list.setViewMode(.details)
                                later {
                                    checkBars("Details with Show scroll bars off", list.table.enclosingScrollView, shown: false)
                                    AppSettings.showScrollBars = true
                                    later {
                                        checkBars("Details with Show scroll bars on again", list.table.enclosingScrollView, shown: true)
                                        for (key, value) in zip(keys, was) { if let value { d.set(value, forKey: key) } else { d.removeObject(forKey: key) } }
                                        wc.close()
                                        done()
                                    }
                                }
                            }
                        }
                    }
                }
            }
        }
    }

    /// 23. a drag let go on a folder's icon goes into the folder, as one let go on its name does
    /// (issue 3800): the picture's view took the drag itself, so nothing happened.
    private static func dropOnPicture(_ root: URL, then done: @escaping () -> Void) {
        let dir = root.appendingPathComponent("drop-icon")
        let fm = FileManager.default
        try? fm.createDirectory(at: dir.appendingPathComponent("folder"), withIntermediateDirectories: true)
        let file = dir.appendingPathComponent("a.txt"), moved = dir.appendingPathComponent("folder/a.txt")
        let grouped = withoutGroups()
        for mode in [ViewMode.details, .tiles, .cards, .list] {
            for part in ["icon", "name"] {
                try? fm.removeItem(at: moved)
                fm.createFile(atPath: file.path, contents: Data("1".utf8))
                let (list, window) = dropList(dir, mode)
                var view: NSView?, label: NSView?
                if mode == .details {
                    let cell = list.table.view(atColumn: 0, row: 0, makeIfNecessary: true) as? NSTableCellView
                    (view, label) = (cell?.imageView, cell?.textField)
                } else if let item = list.tiles.item(at: IndexPath(item: 0, section: 0)) as? TileItem {
                    (view, label) = (item.tile.picture, item.tile.label)
                }
                let on = part == "icon" ? view : label
                if let on { drop(file, at: on.convert(NSPoint(x: on.bounds.midX, y: on.bounds.midY), to: nil), in: list, window) }
                pump(until: { fm.fileExists(atPath: moved.path) })
                check(fm.fileExists(atPath: moved.path) && !fm.fileExists(atPath: file.path),
                      "a file dropped on a folder's \(part) in \(mode) moves into it (issue 3800)")
                window.orderOut(nil)
            }
        }
        grouped()
        done()
    }

    /// 24. a file brought from elsewhere and let go between two tiles raised an exception (issue 3800):
    /// AppKit asks for a view to mark the gap with, and was given a group's header.
    private static func dropInGap(_ root: URL, then done: @escaping () -> Void) {
        let dir = root.appendingPathComponent("drop-gap"), outside = root.appendingPathComponent("drop-gap-from")
        let fm = FileManager.default
        try? fm.createDirectory(at: dir.appendingPathComponent("folder"), withIntermediateDirectories: true)
        try? fm.createDirectory(at: outside, withIntermediateDirectories: true)
        fm.createFile(atPath: dir.appendingPathComponent("b.txt").path, contents: Data("1".utf8))
        let file = outside.appendingPathComponent("a.txt"), arrived = dir.appendingPathComponent("a.txt")
        let grouped = withoutGroups()
        for mode in [ViewMode.tiles, .cards, .list] {
            try? fm.removeItem(at: arrived)
            fm.createFile(atPath: file.path, contents: Data("1".utf8))
            let (list, window) = dropList(dir, mode)
            var between = false
            if let first = list.tiles.layoutAttributesForItem(at: IndexPath(item: 0, section: 0))?.frame,
               let next = list.tiles.layoutAttributesForItem(at: IndexPath(item: 1, section: 0))?.frame {
                // the next tile is beside the first one, or under it where the view runs in one column
                let gap = next.minY == first.minY ? NSPoint(x: (first.maxX + next.minX) / 2, y: first.midY)
                    : NSPoint(x: first.midX, y: (first.maxY + next.minY) / 2)
                between = list.tiles.indexPathForItem(at: gap) == nil
                drop(file, at: list.tiles.convert(gap, to: nil), in: list, window)
                pump(until: { fm.fileExists(atPath: arrived.path) })
            }
            check(between && fm.fileExists(atPath: arrived.path) && !fm.fileExists(atPath: dir.appendingPathComponent("folder/a.txt").path),
                  "a file dropped between two tiles in \(mode) arrives in the open folder (issue 3800)")
            window.orderOut(nil)
        }
        grouped()
        done()
    }

    /// A list of its own in a window kept off the screen, so no drag test takes the focus.
    /// Turns grouping off for a test (grouped by date, the folder and the file can land in groups of their own, and
    /// the first row carries a header) and gives back what puts the setting back.
    private static func withoutGroups() -> () -> Void {
        let d = UserDefaults.standard, was = d.object(forKey: "groupBy")
        AppSettings.groupBy = .none
        return { if let was { d.set(was, forKey: "groupBy") } else { d.removeObject(forKey: "groupBy") } }
    }

    private static func dropList(_ dir: URL, _ mode: ViewMode) -> (FileListController, NSWindow) {
        let list = FileListController()
        let window = NSWindow(contentRect: NSRect(x: -30000, y: -30000, width: 900, height: 600), styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = list.card
        window.orderBack(nil)
        // with one layout everywhere the view picked becomes the default: put the setting back after
        let d = UserDefaults.standard, was = d.object(forKey: "viewMode")
        if let folder = try? Folder.open(path: dir.path, column: .name, ascending: true, foldersFirst: true, showHidden: false) {
            list.show(folder, at: dir, selecting: [])
        }
        list.setViewMode(mode, byHand: false)
        if let was { d.set(was, forKey: "viewMode") } else { d.removeObject(forKey: "viewMode") }
        list.card.layoutSubtreeIfNeeded()
        list.tiles.layoutSubtreeIfNeeded()
        pump(until: { false }, seconds: 0.15)
        return (list, window)
    }

    /// Drags `file` to `point` and lets go, handed over as AppKit does it: to the
    /// frontmost view under the point that is registered for what the drag carries.
    private static func drop(_ file: URL, at point: NSPoint, in list: FileListController, _ window: NSWindow) {
        func target(_ view: NSView, _ pb: NSPasteboard) -> NSView? {
            guard !view.isHidden, view.bounds.contains(view.convert(point, from: nil)) else { return nil }
            for sub in view.subviews.reversed() { if let found = target(sub, pb) { return found } }
            return pb.availableType(from: view.registeredDraggedTypes) != nil ? view : nil
        }
        // a file of the open folder is dragged from the list itself, any other from another program
        let own = file.deletingLastPathComponent().lastPathComponent == list.url?.lastPathComponent
        let drag = TestDrag(window: window, at: point, from: own ? (list.viewMode == .details ? list.table : list.tiles) : nil)
        drag.draggingPasteboard.clearContents()
        drag.draggingPasteboard.writeObjects([file as NSURL])
        defer { drag.draggingPasteboard.releaseGlobally() }
        guard let view = target(list.card, drag.draggingPasteboard) else { return }
        var operation = view.draggingEntered(drag)
        if view.responds(to: #selector(NSView.draggingUpdated(_:))) { operation = view.draggingUpdated(drag) }
        if operation == [] {
            if view.responds(to: #selector(NSView.draggingExited(_:))) { view.draggingExited(drag) }
        } else if view.prepareForDragOperation(drag), view.performDragOperation(drag) {
            view.concludeDragOperation(drag)
        }
        if view.responds(to: #selector(NSView.draggingEnded(_:))) { view.draggingEnded(drag) }
    }

    private static func pump(until ready: () -> Bool, seconds: TimeInterval = 4) {
        let deadline = Date().addingTimeInterval(seconds)
        while !ready() && Date() < deadline { RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.05)) }
    }
}

/// A drag made up for the tests: no mouse is moved.
private final class TestDrag: NSObject, NSDraggingInfo {
    let draggingDestinationWindow: NSWindow?
    let draggingLocation: NSPoint
    let draggingSource: Any?
    let draggingPasteboard = NSPasteboard.withUniqueName()
    let draggingSequenceNumber = Int.random(in: 1...1_000_000)
    var draggingSourceOperationMask: NSDragOperation { [.copy, .move] }
    var draggedImageLocation: NSPoint { draggingLocation }
    var draggedImage: NSImage? { nil }
    var draggingFormation: NSDraggingFormation = .default
    var animatesToDestination = false
    var numberOfValidItemsForDrop = 1
    var springLoadingHighlight: NSSpringLoadingHighlight { .none }
    /// NSTableView keeps its answer on the drag it is given.
    @objc var _lastDragDestinationOperation: UInt = 0

    init(window: NSWindow, at point: NSPoint, from source: Any?) {
        draggingDestinationWindow = window
        draggingLocation = point
        draggingSource = source
    }

    func slideDraggedImage(to screenPoint: NSPoint) {}
    func enumerateDraggingItems(options: NSDraggingItemEnumerationOptions = [], for view: NSView?, classes: [AnyClass], searchOptions: [NSPasteboard.ReadingOptionKey: Any] = [:], using block: @escaping (NSDraggingItem, Int, UnsafeMutablePointer<ObjCBool>) -> Void) {}
    func resetSpringLoading() {}
}
