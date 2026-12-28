import UIKit

/// 悬浮虚拟鼠标（移植自上游 dc462aa）：顶部拖动手柄，下方等宽左键、滚轮条和右键。
/// 单手按住左键同时单指滑动画面即可顺滑框选/拖拽窗口；外面的手指照常交给画面或游戏按键。
final class VirtualMouseView: UIView {
    var moved: (VirtualMouse) -> Void = { _ in }
    var holding: (Bool) -> Void = { _ in }
    var onWheel: ((Int, Int) -> Void)?
    var naturalScroll = true
    var scrollSpeed: CGFloat = 1.0
    private let output: GameOutput
    private var mouse: VirtualMouse?
    private var area: CGRect = .zero

    private enum Part {
        case grip, left, wheel, right

        var bind: String? {
            switch self {
            case .left: return "mouse:left"
            case .right: return "mouse:right"
            default: return nil
            }
        }
    }

    private struct Contact {
        let part: Part
        let start: CGPoint
        let original: VirtualMouse
        var dragging = false
        var sent = 0
    }

    private var contacts: [ObjectIdentifier: Contact] = [:]

    init(output: GameOutput) {
        self.output = output
        super.init(frame: .zero)
        backgroundColor = .clear
        isOpaque = false
        isHidden = true
        isMultipleTouchEnabled = true
        contentMode = .redraw
    }

    required init?(coder: NSCoder) { fatalError() }

    func apply(_ settings: VirtualMouse?) {
        var next = settings?.enabled == true ? settings : nil
        if let s = next {
            next?.x = min(1, max(0, s.x))
            next?.y = min(1, max(0, s.y))
            next?.size = min(VirtualMouse.sizes.upperBound, max(VirtualMouse.sizes.lowerBound, s.size))
            next?.opacity = min(VirtualMouse.opacities.upperBound, max(VirtualMouse.opacities.lowerBound, s.opacity))
        }
        guard mouse != next else { return }
        reset()
        mouse = next
        isHidden = next == nil
        alpha = CGFloat(next?.opacity ?? 100) / 100
        place(in: area)
        setNeedsDisplay()
    }

    func place(in area: CGRect) {
        self.area = area
        guard let mouse, area.width > 0, area.height > 0 else { frame = .zero; return }
        let k = min(CGFloat(mouse.size) / 100, area.width / 180, area.height / 96)
        let w = 180 * k, h = 96 * k
        frame = CGRect(x: area.minX + (area.width - w) * mouse.x, y: area.minY + (area.height - h) * mouse.y, width: w, height: h)
    }

    private func pressed(_ part: Part) -> Bool {
        contacts.values.contains { $0.part == part }
    }

    private func changed() {
        holding(pressed(.left) || pressed(.right))
        setNeedsDisplay()
    }

    func begin(_ id: ObjectIdentifier, at p: CGPoint) {
        guard let mouse, contacts[id] == nil, frame.contains(p) else { return }
        let part: Part
        if p.y < frame.minY + frame.height / 3 { part = .grip }
        else if p.x < frame.minX + frame.width / 3 { part = .left }
        else if p.x >= frame.maxX - frame.width / 3 { part = .right }
        else { part = .wheel }
        if part.bind == nil && pressed(part) { return }
        contacts[id] = Contact(part: part, start: p, original: mouse)
        if let key = part.bind {
            output.press(key)
            output.tick()
        }
        changed()
    }

    func move(_ id: ObjectIdentifier, to p: CGPoint) {
        guard var c = contacts[id] else { return }
        let dx = p.x - c.start.x, dy = p.y - c.start.y
        switch c.part {
        case .grip:
            guard c.dragging || hypot(dx, dy) >= 8 else { return }
            c.dragging = true
            let w = area.width - frame.width, h = area.height - frame.height
            if w > 0 { mouse?.x = min(1, max(0, c.original.x + dx / w)) }
            if h > 0 { mouse?.y = min(1, max(0, c.original.y + dy / h)) }
            place(in: area)
        case .wheel:
            guard c.dragging || abs(dy) >= 3 else { return }
            c.dragging = true
            let dir: CGFloat = naturalScroll ? 1 : -1
            let total = Int(dy * 9 * scrollSpeed * dir)
            if total != c.sent {
                let delta = total - c.sent
                if let onWheel { onWheel(0, delta) } else { output.send([Input.wheel(0, delta)]) }
            }
            c.sent = total
        case .left, .right: return
        }
        contacts[id] = c
    }

    func end(_ id: ObjectIdentifier, cancelled: Bool = false) {
        guard let c = contacts.removeValue(forKey: id) else { return }
        if let key = c.part.bind { output.release(key) }
        if c.part == .grip, let mouse, mouse != c.original {
            if cancelled {
                self.mouse = c.original
                place(in: area)
            } else {
                moved(mouse)
            }
        }
        changed()
    }

    func reset() {
        for id in Array(contacts.keys) { end(id, cancelled: true) }
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        for t in touches where t.type != .indirectPointer { begin(ObjectIdentifier(t), at: t.location(in: superview)) }
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
        for t in touches { move(ObjectIdentifier(t), to: t.location(in: superview)) }
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
        for t in touches {
            move(ObjectIdentifier(t), to: t.location(in: superview))
            end(ObjectIdentifier(t))
        }
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
        for t in touches { end(ObjectIdentifier(t), cancelled: true) }
    }

    override func draw(_ rect: CGRect) {
        guard let ctx = UIGraphicsGetCurrentContext(), bounds.width > 0 else { return }
        ctx.scaleBy(x: bounds.width / 180, y: bounds.height / 96)
        let accent = UIColor(red: 0.36, green: 0.49, blue: 1, alpha: 1)
        let panel = UIBezierPath(roundedRect: CGRect(x: 0, y: 0, width: 180, height: 96), cornerRadius: 18)
        UIColor(red: 0.08, green: 0.095, blue: 0.14, alpha: 0.94).setFill()
        panel.fill()
        UIColor(white: 1, alpha: 0.48).setStroke()
        panel.lineWidth = 1.4
        panel.stroke()
        (pressed(.grip) ? accent : UIColor(white: 1, alpha: 0.78)).setFill()
        UIBezierPath(roundedRect: CGRect(x: 66, y: 13.5, width: 48, height: 5), cornerRadius: 2.5).fill()
        UIColor(white: 1, alpha: 0.28).setStroke()
        ctx.setLineWidth(1)
        ctx.strokeLineSegments(between: [
            CGPoint(x: 8, y: 32), CGPoint(x: 172, y: 32), CGPoint(x: 60, y: 39), CGPoint(x: 60, y: 88),
            CGPoint(x: 120, y: 39), CGPoint(x: 120, y: 88),
        ])
        let attrs: [NSAttributedString.Key: Any] = [.font: UIFont.boldSystemFont(ofSize: 15), .foregroundColor: UIColor.white]
        for (i, part) in [Part.left, .wheel, .right].enumerated() {
            let cx = CGFloat(i * 60 + 30)
            if pressed(part) {
                accent.setFill()
                UIBezierPath(roundedRect: CGRect(x: cx - 26, y: 36, width: 52, height: 56), cornerRadius: 13).fill()
            }
            if part != .wheel {
                let label = (part == .left ? "左键" : "右键") as NSString
                let size = label.size(withAttributes: attrs)
                label.draw(at: CGPoint(x: cx - size.width / 2, y: 64 - size.height / 2), withAttributes: attrs)
            }
        }
        UIColor.white.setStroke()
        ctx.setLineWidth(2.4)
        ctx.setLineCap(.round)
        ctx.strokeLineSegments(between: [
            CGPoint(x: 84, y: 50), CGPoint(x: 90, y: 45), CGPoint(x: 96, y: 50), CGPoint(x: 90, y: 45),
            CGPoint(x: 84, y: 78), CGPoint(x: 90, y: 83), CGPoint(x: 96, y: 78), CGPoint(x: 90, y: 83),
        ])
        for y: CGFloat in [59, 64, 69] {
            ctx.strokeLineSegments(between: [CGPoint(x: 82, y: y), CGPoint(x: 98, y: y)])
        }
    }
}

/// 画面右侧单指专用滚轮条：
/// - 大拇指单指上下滑动即可顺滑滚动，完全不触发双指缩放；
/// - 松手带自然惯性滑行，支持点顶部 ▲ / 底部 ▼ 精准步进，自动遵循「Mac 自然滚动 / Windows 传统滚轮」与灵敏度设置。
final class EdgeScrollStripView: UIView {
    var onWheel: (Int, Int) -> Void = { _, _ in }
    var onActiveChange: (Bool) -> Void = { _ in }
    var embeddedStyle = false
    var naturalScroll = true
    var scrollSpeed: CGFloat = 1.0

    private var activeTouch: UITouch?
    private var startY: CGFloat = 0
    private var lastY: CGFloat = 0
    private var lastT: Double = 0
    private var moved = false
    private var thumbNormalized: CGFloat = 0.5
    private var wheelAcc: CGFloat = 0
    private var velY: CGFloat = 0
    private var flingTimer: DispatchWorkItem?
    private static let wheelPerPx: CGFloat = 11.5
    private static let frameMs: CGFloat = 16

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear
        isOpaque = false
        isHidden = true
        contentMode = .redraw
    }

    required init?(coder: NSCoder) { fatalError() }

    func stopFling() {
        flingTimer?.cancel()
        flingTimer = nil
        velY = 0
    }

    private func flushWheel() {
        let iy = Int(wheelAcc)
        if iy != 0 {
            onWheel(0, iy)
            wheelAcc -= CGFloat(iy)
        }
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard activeTouch == nil, let t = touches.first else { return }
        stopFling()
        activeTouch = t
        let y = t.location(in: self).y
        startY = y
        lastY = y
        lastT = CACurrentMediaTime() * 1000
        moved = false
        wheelAcc = 0
        velY = 0
        updateThumb(y)
        onActiveChange(true)
        setNeedsDisplay()
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard let t = activeTouch, touches.contains(t) else { return }
        let y = t.location(in: self).y
        let now = CACurrentMediaTime() * 1000
        let dy = y - lastY
        let dt = CGFloat(max(1, now - lastT))
        if !moved && abs(y - startY) >= 4 {
            moved = true
            UIImpactFeedbackGenerator(style: .light).impactOccurred(intensity: 0.45)
        }
        if moved {
            let dir: CGFloat = naturalScroll ? 1 : -1
            wheelAcc += dy * Self.wheelPerPx * scrollSpeed * dir
            flushWheel()
            velY = 0.55 * velY + 0.45 * (dy / dt)
        }
        lastY = y
        lastT = now
        updateThumb(y)
        setNeedsDisplay()
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard let t = activeTouch, touches.contains(t) else { return }
        let y = t.location(in: self).y
        activeTouch = nil
        if !moved {
            // 轻点顶部 ▲ 或底部 ▼ 触发精准单格滚轮
            let h = bounds.height
            let step = Int(240 * scrollSpeed)
            let edgeRatio: CGFloat = embeddedStyle ? 0.24 : 0.34
            if y < h * edgeRatio {
                UIImpactFeedbackGenerator(style: .light).impactOccurred(intensity: 0.6)
                onWheel(0, step)
            } else if y > h * (1 - edgeRatio) {
                UIImpactFeedbackGenerator(style: .light).impactOccurred(intensity: 0.6)
                onWheel(0, -step)
            }
        } else {
            startFling()
        }
        thumbNormalized = 0.5
        onActiveChange(false)
        setNeedsDisplay()
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
        activeTouch = nil
        stopFling()
        thumbNormalized = 0.5
        onActiveChange(false)
        setNeedsDisplay()
    }

    private func updateThumb(_ y: CGFloat) {
        let pad: CGFloat = embeddedStyle ? 18 : 28
        let usable = max(1, bounds.height - pad * 2)
        thumbNormalized = min(1, max(0, (y - pad) / usable))
    }

    private func startFling() {
        guard abs(velY) >= 0.35 else { return }
        let dir: CGFloat = naturalScroll ? 1 : -1
        let gain = Self.wheelPerPx * scrollSpeed * dir
        func tick() {
            velY *= 0.92
            if abs(velY) < 0.04 {
                flingTimer = nil
                return
            }
            wheelAcc += velY * Self.frameMs * gain
            flushWheel()
            let w = DispatchWorkItem { tick() }
            flingTimer = w
            DispatchQueue.main.asyncAfter(deadline: .now() + Double(Self.frameMs) / 1000, execute: w)
        }
        let w = DispatchWorkItem { tick() }
        flingTimer = w
        DispatchQueue.main.asyncAfter(deadline: .now() + Double(Self.frameMs) / 1000, execute: w)
    }

    override func draw(_ rect: CGRect) {
        guard let ctx = UIGraphicsGetCurrentContext(), bounds.width > 4, bounds.height > 40 else { return }
        let active = activeTouch != nil
        let r = bounds.insetBy(dx: 1, dy: 1)
        let pill = UIBezierPath(roundedRect: r, cornerRadius: embeddedStyle ? 11 : r.width / 2)
        UIColor(red: 0.06, green: 0.075, blue: 0.125, alpha: embeddedStyle ? (active ? 0.55 : 0.25) : (active ? 0.95 : 0.84)).setFill()
        pill.fill()
        (active
            ? UIColor(red: 0.07, green: 0.83, blue: 0.93, alpha: 0.85)
            : UIColor.white.withAlphaComponent(embeddedStyle ? 0.16 : 0.28)).setStroke()
        pill.lineWidth = active ? 1.5 : 1.0
        pill.stroke()

        let cx = bounds.midX
        // 顶部 ▲ 与底部 ▼ 指示箭头
        UIColor.white.withAlphaComponent(active ? 0.92 : 0.65).setStroke()
        ctx.setLineWidth(1.8)
        ctx.setLineCap(.round)
        ctx.setLineJoin(.round)
        ctx.strokeLineSegments(between: [
            CGPoint(x: cx - 5, y: 17), CGPoint(x: cx, y: 12),
            CGPoint(x: cx, y: 12), CGPoint(x: cx + 5, y: 17),
            CGPoint(x: cx - 5, y: bounds.height - 17), CGPoint(x: cx, y: bounds.height - 12),
            CGPoint(x: cx, y: bounds.height - 12), CGPoint(x: cx + 5, y: bounds.height - 17),
        ])

        // 中部刻度槽
        let trackTop: CGFloat = embeddedStyle ? 20 : 30
        let trackBottom = bounds.height - trackTop
        UIColor.white.withAlphaComponent(0.16).setFill()
        UIBezierPath(roundedRect: CGRect(x: cx - 2, y: trackTop, width: 4, height: max(8, trackBottom - trackTop)), cornerRadius: 2).fill()

        // 随手指滑动的发光滑块
        let thumbH: CGFloat = embeddedStyle ? 26 : 40
        let travel = max(0, (trackBottom - trackTop) - thumbH)
        let thumbY = trackTop + travel * thumbNormalized
        let thumbRect = CGRect(x: cx - 10, y: thumbY, width: 20, height: thumbH)
        let thumbColor = active
            ? UIColor(red: 0.30, green: 0.49, blue: 1.0, alpha: 0.95)
            : UIColor.white.withAlphaComponent(0.26)
        thumbColor.setFill()
        UIBezierPath(roundedRect: thumbRect, cornerRadius: 10).fill()

        // 滑块上的防滑滚轮纹理
        UIColor.white.withAlphaComponent(active ? 0.95 : 0.72).setStroke()
        ctx.setLineWidth(1.3)
        for dy: CGFloat in [-6, 0, 6] {
            let ly = thumbRect.midY + dy
            ctx.strokeLineSegments(between: [CGPoint(x: cx - 5, y: ly), CGPoint(x: cx + 5, y: ly)])
        }
    }
}
