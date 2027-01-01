// Copyright © 2026 Amar Micro Inc.
// SPDX-License-Identifier: GPL-3.0-or-later
import AppKit
import ScanCore
import Treemap

/// Finished paths, never changed after they are built, so they may cross threads.
private struct Outlines: @unchecked Sendable { let selected, matching: CGPath }

/// Shows the map bitmap, with selection, type and hover outlines on separate layers so they never redraw it.
@MainActor final class MapView: NSView {
    var onSelect: ((NodeID, _ extending: Bool) -> Void)?, onHover: ((NodeID?) -> Void)?
    var onZoomIn: ((NodeID) -> Void)?, onZoomOut: (() -> Void)?

    private var report: Report?, zoom: NodeID = 0
    private(set) var map: Treemap?
    private var rendering: Task<Void, Never>?, outlining: Task<Void, Never>?
    private var selection: [NodeID] = [], group: Int?
    /// Dark frames around free space and the other parts that are not scanned files.
    let frames = CAShapeLayer()
    let types = CAShapeLayer(), halo = CAShapeLayer(), chosen = CAShapeLayer(), hover = CAShapeLayer()
    private var captions: [CATextLayer] = []
    private var hovered: NodeID?, scrolled: CGFloat = 0

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layerContentsRedrawPolicy = .never
        layer?.contentsGravity = .resize
        layer?.backgroundColor = NSColor.underPageBackgroundColor.cgColor
        for (shape, color, width) in [(frames, NSColor.black, 2.0), (types, .white, 1), (halo, .black, 4), (chosen, .white, 2), (hover, .white, 1)] as [(CAShapeLayer, NSColor, CGFloat)] {
            shape.fillColor = nil
            shape.strokeColor = color.cgColor
            shape.lineWidth = width
            shape.actions = ["path": NSNull()]
            layer?.addSublayer(shape)
        }
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseMoved, .mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect], owner: self))
        focusRingType = .exterior
        setAccessibilityElement(true)
        setAccessibilityRole(.image)
        setAccessibilityLabel("Map of file sizes. The All Files list shows the same items.")
    }
    required init?(coder: NSCoder) { nil }
    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }

    func show(_ report: Report?, zoom: NodeID) {
        // Items of another scan mean nothing here. The old picture stays until the new one is drawn.
        if report?.tree !== self.report?.tree || report?.metric != self.report?.metric || zoom != self.zoom { map = nil }
        (self.report, self.zoom) = (report, zoom)
        render()
    }

    override func setFrameSize(_ size: NSSize) { super.setFrameSize(size); render() }
    override func viewDidChangeBackingProperties() { super.viewDidChangeBackingProperties(); render() }

    private func render() {
        rendering?.cancel()
        captions.forEach { $0.removeFromSuperlayer() }
        captions.removeAll()
        frames.path = nil
        let scale = window?.backingScaleFactor ?? 2
        let width = Int(bounds.width * scale), height = Int(bounds.height * scale)
        guard let report, width > 0, height > 0 else {
            map = nil
            layer?.contents = nil
            return outline()
        }
        let zoom = zoom
        rendering = Task { [weak self] in
            let work = Task.detached(priority: .userInitiated) {
                Treemap(tree: report.tree, root: zoom, metric: report.metric, width: width, height: height, colors: report.types.colors, disk: report.disk?.layout ?? DiskLayout()) { Task.isCancelled }
            }
            let result = await withTaskCancellationHandler { await work.value } onCancel: { work.cancel() }
            guard !Task.isCancelled, let self else { return }
            map = result
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            layer?.contents = result.image
            if zoom == 0, let disk = report.disk {
                let outlines = CGMutablePath()
                defer { frames.path = outlines }
                for id in disk.children(0) {
                    guard let rect = result.rectangle(of: id, in: report.tree) else { continue }
                    let inner = CGRect(x: rect.minX / scale, y: rect.minY / scale, width: rect.width / scale, height: rect.height / scale).insetBy(dx: 1, dy: 1)
                    if !inner.isEmpty { outlines.addRect(inner) }
                    let text = NSAttributedString(string: report.name(id), attributes: [
                        .font: NSFont.systemFont(ofSize: 13, weight: .medium),
                        .foregroundColor: id == disk.freeRow ? NSColor.darkGray : NSColor.white
                    ])
                    let size = text.size()
                    guard rect.width / scale > size.width + 12, rect.height / scale > size.height + 6 else { continue }
                    let caption = CATextLayer()
                    caption.string = text
                    caption.contentsScale = scale
                    caption.frame = CGRect(x: rect.midX / scale - size.width / 2, y: rect.midY / scale - size.height / 2,
                                           width: ceil(size.width), height: ceil(size.height)).integral
                    layer?.insertSublayer(caption, below: types)
                    captions.append(caption)
                }
            }
            CATransaction.commit()
            hovered = nil
            outline()
        }
    }

    // MARK: Outlines

    func select(_ nodes: [NodeID]) { selection = nodes; outline() }
    func highlight(_ group: Int?) { self.group = group; outline() }

    /// Positions depend on the finished map, so everything is computed again from it.
    private func outline() {
        outlining?.cancel()
        hover.path = nil
        guard let map, let report else { return [types, halo, chosen].forEach { $0.path = nil } }
        let scale = CGFloat(map.width) / max(bounds.width, 1), selection = selection, group = group
        outlining = Task { [weak self] in
            let work = Task.detached(priority: .userInitiated) { () -> Outlines in
                func path(_ nodes: some Sequence<NodeID>) -> CGPath {
                    let path = CGMutablePath()
                    for node in nodes {
                        if Task.isCancelled { break }
                        guard let r = map.rectangle(of: node, in: report.tree) else { continue }
                        path.addRect(CGRect(x: r.minX / scale, y: r.minY / scale, width: r.width / scale, height: r.height / scale))
                    }
                    return path
                }
                let members = group.map { group in
                    report.tree.nodes.lazy.filter { report.tree.typeIndex($0).map { report.types.row[$0] == group } ?? false }
                }
                return Outlines(selected: path(selection), matching: members.map { path($0) } ?? CGMutablePath())
            }
            let paths = await withTaskCancellationHandler { await work.value } onCancel: { work.cancel() }
            guard !Task.isCancelled, let self else { return }
            (halo.path, chosen.path, types.path) = (paths.selected, paths.selected, paths.matching)
        }
    }

    override var canBecomeKeyView: Bool { !isHiddenOrHasHiddenAncestor }
    override var focusRingMaskBounds: NSRect { bounds }
    override func drawFocusRingMask() { bounds.fill() }

    override func keyDown(with event: NSEvent) {
        guard let map, let report else { return super.keyDown(with: event) }
        if [36, 76].contains(event.keyCode), let node = selection.first { return onOpen?(node) ?? () }
        guard (123...126).contains(event.keyCode) else { return super.keyDown(with: event) }
        let rect = selection.first.flatMap { map.rectangle(of: $0, in: report.tree) }
        var x = 0, y = 0
        if let rect {
            x = Int(rect.midX)
            y = Int(rect.midY)
            switch event.keyCode {
            case 123: x = Int(rect.minX) - 1
            case 124: x = Int(rect.maxX)
            case 125: y = Int(rect.maxY)
            default: y = Int(rect.minY) - 1
            }
        }
        if let id = map.item(atX: x, y: y) { onSelect?(id, false) }
    }
    var onOpen: ((NodeID) -> Void)?

    // MARK: Mouse

    private func item(_ event: NSEvent) -> NodeID? {
        guard let map, bounds.width > 0, bounds.height > 0 else { return nil }
        let point = convert(event.locationInWindow, from: nil)
        guard bounds.contains(point) else { return nil }
        return map.item(atX: Int(point.x / bounds.width * CGFloat(map.width)), y: Int(point.y / bounds.height * CGFloat(map.height)))
    }

    override func mouseMoved(with event: NSEvent) { point(at: item(event)) }
    override func mouseExited(with event: NSEvent) { point(at: nil) }
    private func point(at node: NodeID?) {
        guard node != hovered else { return }
        hovered = node
        let scale = CGFloat(map?.width ?? 1) / max(bounds.width, 1)
        hover.path = node.flatMap { map?.rectangle(of: $0, in: report!.tree) }.map {
            CGPath(rect: CGRect(x: $0.minX / scale, y: $0.minY / scale, width: $0.width / scale, height: $0.height / scale), transform: nil)
        }
        onHover?(node)
    }

    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        guard let node = item(event) else { return }
        if event.clickCount == 2 { onZoomIn?(node) } else { onSelect?(node, event.modifierFlags.contains(.command)) }
    }

    /// A context click selects the item under it first, so the menu never acts on more than what was clicked or selected.
    override func menu(for event: NSEvent) -> NSMenu? {
        guard let node = item(event), report != nil else { return nil }
        if !selection.contains(node) { onSelect?(node, false) }
        return menu
    }

    override func scrollWheel(with event: NSEvent) {
        guard event.modifierFlags.contains(.command) else { return super.scrollWheel(with: event) }
        zoom(by: event.scrollingDeltaY / (event.hasPreciseScrollingDeltas ? 40 : 1), event)
    }
    override func magnify(with event: NSEvent) { zoom(by: event.magnification * 4, event) }

    /// Collects small trackpad movements into whole steps.
    private func zoom(by amount: CGFloat, _ event: NSEvent) {
        if event.phase == .began { scrolled = 0 }
        scrolled += amount
        guard abs(scrolled) >= 1 else { return }
        if scrolled > 0 { if let node = item(event) { onZoomIn?(node) } } else { onZoomOut?() }
        scrolled = 0
    }
}
