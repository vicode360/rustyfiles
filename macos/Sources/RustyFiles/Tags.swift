import AppKit

/// Tags (settings_view.rs `tags`): Finder's own tags, which every Mac app shares. rustyfiles
/// keeps the list it offers (names and colours), finds tagged files with Spotlight, and renames
/// or deletes a tag on every file that has it.
@MainActor
enum TagStore {
    struct Tag: Codable, Equatable {
        var name: String
        /// Finder's colour index: 0 none, 1 gray, 2 green, 3 purple, 4 blue, 5 yellow, 6 red, 7 orange.
        var color: Int
    }

    private static let key = "tagList"

    /// The tags offered in menus, the sidebar and Home: the user's own list, or Finder's
    /// coloured tags as this Mac names them.
    static var all: [Tag] {
        get {
            if let data = UserDefaults.standard.data(forKey: key), let list = try? JSONDecoder().decode([Tag].self, from: data) { return list }
            let names = NSWorkspace.shared.fileLabels
            return names.indices.dropFirst().map { Tag(name: names[$0], color: $0) }
        }
        set {
            if let data = try? JSONEncoder().encode(newValue) { UserDefaults.standard.set(data, forKey: key) }
            NotificationCenter.default.post(name: .rfSettingsChanged, object: nil, userInfo: ["key": "tagList"])
        }
    }

    static func color(_ index: Int) -> NSColor? {
        let colors = NSWorkspace.shared.fileLabelColors
        return index > 0 && index < colors.count ? colors[index] : nil
    }

    static func color(of name: String) -> NSColor? { all.first { $0.name == name }.flatMap { color($0.color) } }

    /// Resolves tag names to chip items using the current tag list once (issue 4539).
    static func items(for names: [String]) -> [TagChip.Item] {
        let known = all
        return names.map { name in
            (name: name, color: known.first { $0.name == name }.flatMap { color($0.color) })
        }
    }

    static let colorNames: [String] = [
        String(localized: "No colour"), String(localized: "Gray"), String(localized: "Green"), String(localized: "Purple"),
        String(localized: "Blue"), String(localized: "Yellow"), String(localized: "Red"), String(localized: "Orange"),
    ]

    /// The files that carry `name`, from Spotlight (only what it indexes).
    nonisolated static func files(tagged name: String) -> [String] {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/mdfind")
        let safe = name.replacingOccurrences(of: "\"", with: "").replacingOccurrences(of: "\\", with: "")
        p.arguments = ["kMDItemUserTags == \"\(safe)\""]
        let out = Pipe()
        p.standardOutput = out
        p.standardError = FileHandle.nullDevice
        guard (try? p.run()) != nil else { return [] }
        let data = out.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return String(decoding: data, as: UTF8.self).split(separator: "\n").map(String.init)
    }

    /// Gives `new` in place of `old` (nil: takes it away) on every file that has `old`.
    nonisolated static func retag(_ old: String, to new: String?) {
        for path in files(tagged: old) {
            var u = URL(fileURLWithPath: path)
            var tags = (try? u.resourceValues(forKeys: [.tagNamesKey]).tagNames) ?? []
            tags.removeAll { $0 == old }
            if let new, !tags.contains(new) { tags.append(new) }
            try? (u as NSURL).setResourceValue(tags, forKey: .tagNamesKey)
            u.removeAllCachedResourceValues()
        }
    }

    static func rename(_ i: Int) {
        var list = all
        guard list.indices.contains(i) else { return }
        let old = list[i].name
        guard let name = TagPrompt.ask(String(localized: "Rename the tag “\(old)”"), initial: old), name != old else { return }
        list[i].name = name
        all = list
        DispatchQueue.global(qos: .userInitiated).async { retag(old, to: name) }
    }

    static func recolor(_ i: Int) {
        var list = all
        guard list.indices.contains(i) else { return }
        let menu = NSMenu()
        for (c, title) in colorNames.enumerated() {
            let item = ClosureMenuItem(title: title) {
                list[i].color = c
                all = list
            }
            item.state = list[i].color == c ? .on : .off
            if let col = color(c) { item.image = TagStore.dot(col) }
            menu.addItem(item)
        }
        menu.popUp(positioning: nil, at: NSEvent.mouseLocation, in: nil)
    }

    static func delete(_ i: Int) {
        var list = all
        guard list.indices.contains(i) else { return }
        let name = list[i].name
        let alert = NSAlert()
        alert.messageText = String(localized: "Delete the tag “\(name)”?")
        alert.informativeText = String(localized: "The tag is taken off every item. The files are not deleted.")
        alert.addButton(withTitle: String(localized: "Delete"))
        alert.addButton(withTitle: String(localized: "Cancel"))
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        list.remove(at: i)
        all = list
        DispatchQueue.global(qos: .userInitiated).async { retag(name, to: nil) }
    }

    static func add() {
        guard let name = TagPrompt.ask(String(localized: "New tag"), initial: ""), !all.contains(where: { $0.name == name }) else { return }
        all = all + [Tag(name: name, color: 0)]
    }

    static func dot(_ color: NSColor?) -> NSImage {
        NSImage(size: NSSize(width: 12, height: 12), flipped: false) { r in
            if let color {
                color.setFill()
                NSBezierPath(ovalIn: r.insetBy(dx: 1, dy: 1)).fill()
            } else {
                NSColor.secondaryLabelColor.setStroke()
                NSBezierPath(ovalIn: r.insetBy(dx: 1.5, dy: 1.5)).stroke()
            }
            return true
        }
    }

    /// The address of a tag's results page.
    static func url(_ name: String) -> URL {
        URL(string: "rustyfiles:tag/" + (name.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? name))!
    }

    /// The tag a results page shows, if `url` is one.
    nonisolated static func name(of url: URL) -> String? {
        guard url.scheme == "rustyfiles" else { return nil }
        let spec = url.absoluteString.dropFirst("rustyfiles:".count)
        guard spec.hasPrefix("tag/") else { return nil }
        return String(spec.dropFirst(4)).removingPercentEncoding
    }
}

@MainActor
enum TagPrompt {
    static func ask(_ title: String, initial: String) -> String? {
        let alert = NSAlert()
        alert.messageText = title
        let field = NSTextField(string: initial)
        field.frame = NSRect(x: 0, y: 0, width: 240, height: 24)
        alert.accessoryView = field
        alert.addButton(withTitle: String(localized: "OK"))
        alert.addButton(withTitle: String(localized: "Cancel"))
        alert.window.initialFirstResponder = field
        guard alert.runModal() == .alertFirstButtonReturn else { return nil }
        let name = field.stringValue.trimmingCharacters(in: .whitespaces)
        return name.isEmpty ? nil : name
    }
}

extension SettingsContent {
    static func tagRows() -> [SettingsRow] {
        let tags = TagStore.all
        return [
            .table(
                title: String(localized: "Tags"),
                detail: String(localized: "Finder’s tags, shared with every app on this Mac. Renaming or deleting a tag changes it on every file that has it."),
                icon: "tag",
                entries: tags.map { ($0.name, nil, TagStore.color($0.color)) },
                empty: String(localized: "No tags"),
                rowActions: [
                    (String(localized: "Rename…"), { TagStore.rename($0) }),
                    (String(localized: "Colour"), { TagStore.recolor($0) }),
                    (String(localized: "Delete"), { TagStore.delete($0) }),
                ],
                buttons: [(String(localized: "New tag…"), { TagStore.add() })]),
        ]
    }
}


/// A search for tags: "tag:red", "tag:red AND work", "tag:red OR blue NOT done", read left to
/// right as on Windows (tags.rs parse_query / eval_query); "etiket:" and "ve / veya / değil" too.
enum TagQuery {
    enum Join: Equatable { case and, or, not }

    /// The expression after "tag:", or nil when the search is not one for tags.
    static func expression(_ query: String) -> String? {
        let q = query.trimmingCharacters(in: .whitespaces)
        for prefix in ["tag:", "etiket:"] where q.lowercased().hasPrefix(prefix) {
            let rest = String(q.dropFirst(prefix.count)).trimmingCharacters(in: .whitespaces)
            return rest.isEmpty ? nil : rest
        }
        return nil
    }

    static func parse(_ text: String) -> [(Join, String)] {
        var out: [(Join, String)] = []
        var join = Join.or
        var name = ""
        func flush() {
            if !name.isEmpty { out.append((join, name)); name = "" }
        }
        for word in text.split(whereSeparator: \.isWhitespace).map(String.init) {
            switch word.lowercased() {
            case "and", "ve", "&", "&&": flush(); join = .and
            case "or", "veya", "|", "||": flush(); join = .or
            case "not", "değil", "degil", "!": flush(); join = .not
            default: name += (name.isEmpty ? "" : " ") + word
            }
        }
        flush()
        return out
    }

    static func eval(_ terms: [(Join, String)], with: (String) -> Set<String>, all: () -> Set<String>) -> Set<String> {
        var set = Set<String>()
        for (i, (join, name)) in terms.enumerated() {
            let tagged = with(name)
            switch join {
            case .or: set.formUnion(tagged)
            case .and: set.formIntersection(tagged)
            case .not:
                if i == 0 { set = all() }
                set.subtract(tagged)
            }
        }
        return set
    }

    /// The paths under `root` that the expression asks for; a tag is named as in `known`,
    /// whatever its letter case.
    nonisolated static func run(_ expr: String, under root: String, known: [String]) -> [String] {
        let inside = root == "/" ? "/" : root + "/"
        func tagged(_ name: String) -> Set<String> {
            let real = known.first { $0.compare(name, options: [.caseInsensitive, .diacriticInsensitive]) == .orderedSame } ?? name
            return Set(TagStore.files(tagged: real).filter { $0.hasPrefix(inside) })
        }
        let result = eval(parse(expr), with: tagged, all: { known.reduce(into: Set<String>()) { $0.formUnion(tagged($1)) } })
        return result.sorted()
    }
}

/// Shared layout, colour styling and drawing for coloured Finder tag chips (issue 4539).
enum TagChip {
    typealias Item = (name: String, color: NSColor?)

    struct Style {
        let fill: NSColor
        let border: NSColor
        let dot: NSColor?
        let text: NSColor
    }

    struct PlacedChip {
        let item: Item
        let rect: NSRect
    }

    struct SingleLineLayout {
        let chips: [PlacedChip]
        let overflowCount: Int
        let overflowRect: NSRect?
    }

    struct WrappedLayout {
        let chips: [PlacedChip]
        let height: CGFloat
    }

    static let dotSize: CGFloat = 6
    static let dotGap: CGFloat = 5
    static let padLeft: CGFloat = 6
    static let padRight: CGFloat = 7
    static let overflowPad: CGFloat = 6
    static let gap: CGFloat = 4
    static let lineGap: CGFloat = 4

    static func height(font: NSFont) -> CGFloat {
        ceil(font.ascender - font.descender) + 4
    }

    /// Pill fill, border, dot and readable text colour for a tag on `palette` (issue 4539).
    static func style(for color: NSColor?, palette p: Palette) -> Style {
        guard let srgb = color?.usingColorSpace(.sRGB) else {
            return Style(
                fill: p.text.withAlphaComponent(p.dark ? 0.09 : 0.06),
                border: p.text.withAlphaComponent(p.dark ? 0.18 : 0.14),
                dot: nil,
                text: p.text)
        }
        return Style(
            fill: srgb.withAlphaComponent(p.dark ? 0.20 : 0.14),
            border: srgb.withAlphaComponent(p.dark ? 0.40 : 0.32),
            dot: srgb,
            text: p.text)
    }

    static func overflowStyle(palette p: Palette) -> Style {
        Style(
            fill: p.text.withAlphaComponent(p.dark ? 0.09 : 0.06),
            border: p.text.withAlphaComponent(p.dark ? 0.18 : 0.14),
            dot: nil,
            text: p.textSecondary)
    }

    static func chipWidth(_ name: String, font: NSFont) -> CGFloat {
        padLeft + dotSize + dotGap + Draw.textWidth(name, font: font) + padRight
    }

    static func overflowWidth(_ count: Int, font: NSFont) -> CGFloat {
        overflowPad + Draw.textWidth("+\(count)", font: font) + overflowPad
    }

    /// Fits as many tag chips as possible on one line inside `rect`, collapsing any remaining
    /// tags into a compact `+N` chip (issue 4539).
    static func layoutSingleLine(_ tags: [Item], in rect: NSRect, font: NSFont, gap: CGFloat = gap) -> SingleLineLayout {
        guard !tags.isEmpty, rect.width > 0 else {
            return SingleLineLayout(chips: [], overflowCount: 0, overflowRect: nil)
        }
        let h = height(font: font)
        let y = rect.midY - h / 2
        let widths = tags.map { chipWidth($0.name, font: font) }
        let total = widths.reduce(0, +) + CGFloat(max(tags.count - 1, 0)) * gap
        if total <= rect.width {
            var x = rect.minX
            let placed = zip(tags, widths).map { item, w -> PlacedChip in
                let chip = PlacedChip(item: item, rect: NSRect(x: x, y: y, width: w, height: h))
                x += w + gap
                return chip
            }
            return SingleLineLayout(chips: placed, overflowCount: 0, overflowRect: nil)
        }
        if tags.count == 1 {
            return SingleLineLayout(
                chips: [PlacedChip(item: tags[0], rect: NSRect(x: rect.minX, y: y, width: rect.width, height: h))],
                overflowCount: 0,
                overflowRect: nil)
        }

        var placed: [PlacedChip] = []
        var x = rect.minX
        for (i, item) in tags.enumerated() {
            let w = widths[i]
            let remaining = tags.count - (i + 1)
            let reserved = remaining > 0 ? gap + overflowWidth(remaining, font: font) : 0
            if x + w + reserved <= rect.maxX {
                placed.append(PlacedChip(item: item, rect: NSRect(x: x, y: y, width: w, height: h)))
                x += w + gap
                continue
            }
            if placed.isEmpty {
                let overflowW = overflowWidth(remaining, font: font)
                let avail = rect.width - gap - overflowW
                let minChipW = padLeft + dotSize + dotGap + 14 + padRight
                if avail >= minChipW {
                    placed.append(PlacedChip(item: item, rect: NSRect(x: rect.minX, y: y, width: avail, height: h)))
                    let ox = rect.minX + avail + gap
                    return SingleLineLayout(
                        chips: placed,
                        overflowCount: remaining,
                        overflowRect: NSRect(x: ox, y: y, width: overflowW, height: h))
                }
                let allOverflowW = overflowWidth(tags.count, font: font)
                if rect.width >= allOverflowW {
                    return SingleLineLayout(
                        chips: [],
                        overflowCount: tags.count,
                        overflowRect: NSRect(x: rect.minX, y: y, width: allOverflowW, height: h))
                }
                return SingleLineLayout(
                    chips: [PlacedChip(item: item, rect: NSRect(x: rect.minX, y: y, width: rect.width, height: h))],
                    overflowCount: 0,
                    overflowRect: nil)
            }
            break
        }
        let overflowCount = tags.count - placed.count
        guard overflowCount > 0 else {
            return SingleLineLayout(chips: placed, overflowCount: 0, overflowRect: nil)
        }
        let overflowW = overflowWidth(overflowCount, font: font)
        return SingleLineLayout(
            chips: placed,
            overflowCount: overflowCount,
            overflowRect: NSRect(x: x, y: y, width: min(overflowW, max(rect.maxX - x, 0)), height: h))
    }

    /// Wraps tag chips across lines within `width` for Preview and Properties (issue 4539).
    static func layoutWrapped(_ tags: [Item], width: CGFloat, font: NSFont, gap: CGFloat = gap, lineGap: CGFloat = lineGap) -> WrappedLayout {
        guard !tags.isEmpty, width > 0 else {
            return WrappedLayout(chips: [], height: 0)
        }
        let h = height(font: font)
        var placed: [PlacedChip] = []
        var x: CGFloat = 0
        var y: CGFloat = 0
        for item in tags {
            let natural = chipWidth(item.name, font: font)
            if x > 0, x + natural > width {
                x = 0
                y += h + lineGap
            }
            let w = min(natural, width)
            placed.append(PlacedChip(item: item, rect: NSRect(x: x, y: y, width: w, height: h)))
            x += w + gap
        }
        return WrappedLayout(chips: placed, height: y + h)
    }

    static func drawChip(_ label: String, in rect: NSRect, style: Style, font: NSFont, palette p: Palette, isOverflow: Bool = false) {
        guard rect.width > 1, rect.height > 1 else { return }
        let pill = rect.insetBy(dx: 0.5, dy: 0.5)
        let radius = pill.height / 2
        let path = NSBezierPath(roundedRect: pill, xRadius: radius, yRadius: radius)
        style.fill.setFill()
        path.fill()
        style.border.setStroke()
        path.lineWidth = 1
        path.stroke()

        if isOverflow {
            Draw.text(label, in: rect, font: font, color: style.text, align: .center, truncation: .byClipping)
            return
        }
        let dotRect = NSRect(x: rect.minX + padLeft, y: rect.midY - dotSize / 2, width: dotSize, height: dotSize)
        if let dot = style.dot {
            dot.setFill()
            NSBezierPath(ovalIn: dotRect).fill()
        } else {
            p.textSecondary.setStroke()
            let ring = NSBezierPath(ovalIn: dotRect.insetBy(dx: 0.5, dy: 0.5))
            ring.lineWidth = 1
            ring.stroke()
        }
        let textX = rect.minX + padLeft + dotSize + dotGap
        let textW = max(rect.maxX - padRight - textX, 0)
        if textW > 0 {
            Draw.text(label, in: NSRect(x: textX, y: rect.minY, width: textW, height: rect.height), font: font, color: style.text)
        }
    }

    static func drawSingleLine(_ tags: [Item], in rect: NSRect, font: NSFont, palette p: Palette) {
        let laid = layoutSingleLine(tags, in: rect, font: font)
        for chip in laid.chips {
            drawChip(chip.item.name, in: chip.rect, style: style(for: chip.item.color, palette: p), font: font, palette: p)
        }
        if laid.overflowCount > 0, let overflowRect = laid.overflowRect {
            drawChip("+\(laid.overflowCount)", in: overflowRect, style: overflowStyle(palette: p), font: font, palette: p, isOverflow: true)
        }
    }

    static func drawWrapped(_ tags: [Item], width: CGFloat, font: NSFont, palette p: Palette) {
        let laid = layoutWrapped(tags, width: width, font: font)
        for chip in laid.chips {
            drawChip(chip.item.name, in: chip.rect, style: style(for: chip.item.color, palette: p), font: font, palette: p)
        }
    }
}

/// Wrapping row of coloured tag chips used in the Preview pane and Properties window (issue 4539).
@MainActor
final class TagChipsView: FlippedView {
    var tags: [TagChip.Item] = [] {
        didSet {
            toolTip = tags.isEmpty ? nil : tags.map(\.name).joined(separator: ", ")
            invalidateIntrinsicContentSize()
            needsLayout = true
            needsDisplay = true
        }
    }
    var font: NSFont = Metrics.textXs {
        didSet {
            invalidateIntrinsicContentSize()
            needsLayout = true
            needsDisplay = true
        }
    }
    var preferredMaxLayoutWidth: CGFloat = 0 {
        didSet {
            if abs(preferredMaxLayoutWidth - oldValue) > 0.5 { invalidateIntrinsicContentSize() }
        }
    }
    private var lastLayoutWidth: CGFloat = 0

    override init(frame: NSRect) {
        super.init(frame: frame)
        setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func layout() {
        super.layout()
        if abs(bounds.width - lastLayoutWidth) > 0.5 {
            lastLayoutWidth = bounds.width
            invalidateIntrinsicContentSize()
        }
    }

    override var intrinsicContentSize: NSSize {
        let w = bounds.width > 0 ? bounds.width : (preferredMaxLayoutWidth > 0 ? preferredMaxLayoutWidth : 240)
        let h = TagChip.layoutWrapped(tags, width: w, font: font).height
        return NSSize(width: NSView.noIntrinsicMetric, height: max(h, 16))
    }

    override var firstBaselineOffsetFromTop: CGFloat {
        let chipH = TagChip.height(font: font)
        let textH = ceil(font.ascender - font.descender)
        return (chipH - textH) / 2 + font.ascender
    }

    override func draw(_ dirtyRect: NSRect) {
        TagChip.drawWrapped(tags, width: bounds.width, font: font, palette: Palette.of(self))
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }

    override func accessibilityValue() -> Any? {
        tags.map(\.name).joined(separator: ", ")
    }
}
