import CoreText
import UIKit

/// The root of a Nimbus Native app's UI. Make it the window's root view
/// controller; it starts the Go runtime and shows what the app renders.
open class NimbusViewController: UIViewController {
    /// The app's root, for what acts on the whole screen (plugins).
    public private(set) static weak var current: NimbusViewController?
    /// What's on top now, for plugins that present a screen of their own.
    public static var top: UIViewController? {
        var t: UIViewController? = current
        while let p = t?.presentedViewController { t = p }
        return t
    }
    public static var statusBarStyle: UIStatusBarStyle = .default
    public static var statusBarHidden = false
    public static var orientations: UIInterfaceOrientationMask = .all

    open override var supportedInterfaceOrientations: UIInterfaceOrientationMask { Self.orientations }
    open override var preferredStatusBarStyle: UIStatusBarStyle { Self.statusBarStyle }
    open override var prefersStatusBarHidden: Bool { Self.statusBarHidden }

    public let renderer: Renderer

    /// schema is the app's generated NimbusSchema.combined.
    public init(schema: UInt64) {
        renderer = Renderer(schema: schema)
        super.init(nibName: nil, bundle: nil)
    }

    public required init?(coder: NSCoder) { fatalError("create NimbusViewController in code, with init(schema:)") }

    open override func loadView() {
        view = renderer.container
        renderer.viewController = self
    }

    open override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .systemBackground
        Self.current = self
        Plugins.boot()
        renderer.start()
        // The keyboard covers part of the screen: tell Go how much, so SafeArea pads clear of it.
        // A tap outside a text field puts the keyboard away (the number pad has
        // no Return key). It never takes the tap: buttons under it still work.
        let dismiss = UITapGestureRecognizer(target: self, action: #selector(tappedOutside(_:)))
        dismiss.cancelsTouchesInView = false
        dismiss.delegate = keyboardTaps
        view.addGestureRecognizer(dismiss)
        let center = NotificationCenter.default
        center.addObserver(self, selector: #selector(keyboardChanged(_:)), name: UIResponder.keyboardWillChangeFrameNotification, object: nil)
        center.addObserver(self, selector: #selector(keyboardChanged(_:)), name: UIResponder.keyboardWillHideNotification, object: nil)
    }

    private let keyboardTaps = KeyboardTaps()

    @objc private func tappedOutside(_ g: UITapGestureRecognizer) {
        view.endEditing(true)
    }

    @objc private func keyboardChanged(_ n: Notification) {
        var overlap: CGFloat = 0
        if n.name != UIResponder.keyboardWillHideNotification,
           let end = (n.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? NSValue)?.cgRectValue {
            let kb = view.convert(end, from: nil)
            overlap = max(0, view.bounds.maxY - kb.minY)
        }
        renderer.keyboard = overlap
        renderer.sendViewport()
    }

    open override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        renderer.sendViewport()
    }

    open override func traitCollectionDidChange(_ previous: UITraitCollection?) {
        super.traitCollectionDidChange(previous)
        renderer.sendViewport()
    }
}

/// Decides which taps put the keyboard away: any not on a text field or text
/// view (tapping another field moves the keyboard there instead), and only
/// while one is being edited.
final class KeyboardTaps: NSObject, UIGestureRecognizerDelegate {
    func gestureRecognizer(_ g: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        var v = touch.view
        while let x = v {
            if x is UITextField || x is UITextView || x is NNInput { return false }
            v = x.superview
        }
        return g.view?.window?.firstResponder(in: g.view) != nil
    }

    func gestureRecognizer(_ g: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool { true }
}

private extension UIWindow {
    /// The view being edited inside root, if any.
    func firstResponder(in root: UIView?) -> UIView? {
        func find(_ v: UIView) -> UIView? {
            if v.isFirstResponder { return v }
            for s in v.subviews { if let r = find(s) { return r } }
            return nil
        }
        return root.flatMap(find)
    }
}

/// Applies the Go runtime's commits to UIKit views and reports taps, edits
/// and the viewport back. One instance per app.
public final class Renderer {
    /// The view the app's root view goes into.
    public let container = UIView()

    /// After each commit is applied: the commit and how long applying took, in
    /// milliseconds. For diagnostics and tests.
    public var onCommit: ((Render.Commit, Double) -> Void)?

    /// Called after the renderer sends a press, before Go has answered.
    public var onPressSent: ((UInt32) -> Void)?

    /// The view controller hosting the UI; navigation stacks become its children.
    public weak var viewController: UIViewController?

    private var screens: [UInt32: NNScreenController] = [:]
    private var tabControllers: [UInt32: NNTabController] = [:]
    private var modals: [UInt32: NNModalController] = [:]

    /// The theme for what UIKit draws itself (bars, backgrounds); see Chrome.
    private(set) var chrome = Render.Chrome()

    private var views: [UInt32: UIView] = [:]
    private var radii: [UInt32: CGFloat] = [:] // as asked; drawn at most half the short side
    private var decor: [UInt32: Decor] = [:] // blur, gradient and shadow, laid out with the view
    private var hidden: Set<UInt32> = [] // tags hidden by Style.Hidden
    private var transitions: [UInt32: UInt32] = [:] // ms, for views whose changes animate
    private lazy var scrollReporter = ScrollReporter(renderer: self)
    private var rootTag: UInt32 = 0
    private var lastViewport: Render.Viewport?
    /// How far the keyboard covers the container's bottom (NimbusViewController keeps it current).
    public var keyboard: CGFloat = 0
    private var started = false
    private let schema: UInt64

    /// schema is the app's generated NimbusSchema.combined.
    public init(schema: UInt64) {
        self.schema = schema
        // Where a view is in the window, for what opens beside it (ui.Menu).
        Plugins.register("nimbusView") { [weak self] call in
            guard let tag = (call.args["tag"] as? NSNumber)?.uint32Value, let v = self?.views[tag] else {
                return call.reject(Plugins.notFound, "no such view")
            }
            let f = v.convert(v.bounds, to: nil)
            call.resolve(["X": f.minX, "Y": f.minY, "W": f.width, "H": f.height])
        }
    }

    public func start() {
        let bridge = Bridge.shared
        bridge.onReceive = { [weak self] data in
            guard let self, let m = try? Render.Message.decode([UInt8](data)) else { return }
            if case .commit(let c) = m { self.apply(c) }
        }
        bridge.onHostCall = { try Renderer.answer($0) }
        do {
            let fresh = try bridge.start(schema: schema)
            started = true
            // A runtime already running drew into views that are gone: draw it all again here.
            if !fresh { send(.reattach(Render.Reattach(reason: "view controller created again"))) }
        } catch {
            let label = UILabel(frame: container.bounds.insetBy(dx: 20, dy: 80))
            label.numberOfLines = 0
            label.text = "Nimbus Native could not start: \(error)"
            container.addSubview(label)
        }
    }

    /// Sends the container's size and safe area if they changed.
    public func sendViewport() {
        guard started else { return }
        let size = container.bounds.size, inset = container.safeAreaInsets
        let v = Render.Viewport(w: Float(size.width), h: Float(size.height), scale: Float(container.traitCollection.displayScale),
                                safeTop: Float(inset.top), safeBottom: Float(inset.bottom),
                                safeLeft: Float(inset.left), safeRight: Float(inset.right),
                                platform: "ios", dark: container.traitCollection.userInterfaceStyle == .dark,
                                keyboard: Float(keyboard), rtl: Renderer.phoneRTL)
        if v != lastViewport, size.width > 0 {
            lastViewport = v
            send(.viewport(v))
        }
    }

    /// Sends a press as if the user tapped the view (for tests and demos).
    public func press(tag: UInt32) {
        send(.press(Render.Press(tag: tag)))
        onPressSent?(tag)
    }

    /// Goes back one step, as the system gesture would: the top modal's own
    /// stack, else the modal itself, else the visible stack. Returns false
    /// when there is nowhere to go. (Android's back button calls the same
    /// method in its kit; on iOS, tests and deep links use it.)
    @discardableResult
    public func back() -> Bool {
        var top = viewController
        while let presented = top?.presentedViewController { top = presented }
        let stacks = views.values.compactMap { $0 as? NNStackView }.filter { $0.window != nil && $0.nav.viewControllers.count > 1 }
        if let modal = top as? NNModalController {
            if let s = stacks.first(where: { $0.isDescendant(of: modal.view) }) {
                s.nav.popViewController(animated: true) // reported to Go as Popped
                return true
            }
            modal.close()
            return true
        }
        guard let s = stacks.first else { return false }
        s.nav.popViewController(animated: true)
        return true
    }

    /// Opens a link to the app (myapp://orders/42): its page shows, pushed on
    /// the navigation stack on screen, or as a sheet.
    public func open(_ url: URL) {
        send(.open(Render.Open(url: url.absoluteString)))
    }

    /// Types into an input as the user would, replacing its text (for tests and demos).
    public func type(tag: UInt32, text: String) {
        (views[tag] as? NNInput)?.userTyped(text)
    }

    /// Pull to refresh on a scroll view: a UIRefreshControl that reports pulls.
    private func refresh(_ s: UIScrollView, tag: UInt32, _ o: Render.Scroll) {
        guard o.refreshable else {
            s.refreshControl = nil
            return
        }
        let rc = s.refreshControl ?? {
            let rc = UIRefreshControl()
            rc.addAction(UIAction { [weak self] _ in self?.send(.refresh(Render.Refresh(tag: tag))) }, for: .valueChanged)
            s.refreshControl = rc
            return rc
        }()
        if o.refreshing, !rc.isRefreshing {
            rc.beginRefreshing()
        } else if !o.refreshing, rc.isRefreshing {
            rc.endRefreshing()
        }
    }

    /// The tag of the view with this test ID, if it is on screen.
    public func tag(forTestID id: String) -> UInt32? {
        views.first { $0.value.accessibilityIdentifier == id }?.key
    }

    public func view(forTag tag: UInt32) -> UIView? { views[tag] }

    // MARK: applying commits

    private func apply(_ c: Render.Commit) {
        let t0 = CACurrentMediaTime()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for op in c.ops {
            guard let op else { continue }
            switch op {
            case .create(let o): create(o)
            case .destroy(let o):
                // Detach only the top of each destroyed subtree: its
                // descendants go with it. A stack screen's root stays in its
                // controller, which may be animating out, and goes with it.
                let gone = Set(o.tags.compactMap { views[$0] }.map(ObjectIdentifier.init))
                for t in o.tags {
                    radii.removeValue(forKey: t)
                    transitions.removeValue(forKey: t)
                    decor.removeValue(forKey: t)
                    hidden.remove(t)
                    let v = views.removeValue(forKey: t)
                    if let m = modals.removeValue(forKey: t) {
                        // Its controller keeps the views while it animates away.
                        if m.presentingViewController != nil { m.dismiss(animated: true) }
                        views.removeValue(forKey: t)
                        continue
                    }
                    let isScreen = screens.removeValue(forKey: t) != nil || tabControllers.removeValue(forKey: t) != nil
                    if let v, !isScreen, !(v.superview.map { gone.contains(ObjectIdentifier($0)) } ?? false) {
                        v.removeFromSuperview()
                    }
                }
            case .children(let o): children(o)
            case .frame(let o):
                guard let v = views[o.tag] else { break }
                let f = CGRect(x: CGFloat(o.x), y: CGFloat(o.y), width: CGFloat(o.w), height: CGFloat(o.h))
                // A transformed view (Style.Scale, Rotate) is placed by bounds and centre:
                // its frame is undefined under a transform.
                let place = {
                    if v.transform.isIdentity { v.frame = f } else {
                        v.bounds.size = f.size
                        v.center = CGPoint(x: f.midX, y: f.midY)
                    }
                }
                if let ms = transitions[o.tag], v.bounds.size != .zero {
                    animate(ms) {
                        place()
                        if let r = self.radii[o.tag] { self.round(v, r) }
                        self.decor[o.tag]?.layout(v)
                    }
                } else {
                    place()
                    if let r = radii[o.tag] { round(v, r) }
                    decor[o.tag]?.layout(v)
                }
            case .box(let o): box(o)
            case .draw(let o):
                let tag = o.tag
                if let v = views[o.tag] as? NNCanvas {
                    v.emit = { [weak self] name, data in
                        self?.send(.nativeEvent(Render.NativeEvent(tag: tag, name: name, data: data)))
                    }
                    v.set(o)
                }
            case .native(let o):
                let tag = o.tag
                (views[o.tag] as? NNNativeHost)?.set(o) { [weak self] name, data in
                    self?.send(.nativeEvent(Render.NativeEvent(tag: tag, name: name, data: data)))
                }
            case .text(let o): (views[o.tag] as? UILabel).map { text($0, o) }
            case .image(let o): (views[o.tag] as? NNImageView)?.load(o)
            case .input(let o): (views[o.tag] as? NNInput)?.apply(o)
            case .scroll(let o):
                if let s = views[o.tag] as? UIScrollView {
                    let grew = CGFloat(o.h) > s.contentSize.height
                    s.contentSize = CGSize(width: CGFloat(o.w), height: CGFloat(o.h))
                    if o.stickToEnd, grew, s.window != nil {
                        // A chat: show the newest at the end.
                        let end = max(-s.adjustedContentInset.top, s.contentSize.height - s.bounds.height + s.adjustedContentInset.bottom)
                        s.setContentOffset(CGPoint(x: s.contentOffset.x, y: end), animated: true)
                    }
                    s.alwaysBounceVertical = !o.horizontal
                    s.alwaysBounceHorizontal = o.horizontal
                    s.delegate = o.report ? scrollReporter : nil
                    refresh(s, tag: o.tag, o)
                }
            case .spinner(let o): (views[o.tag] as? UIActivityIndicatorView)?.color = color(o.color) ?? .gray
            case .slider(let o):
                if let sl = views[o.tag] as? UISlider {
                    sl.minimumValue = o.min
                    sl.maximumValue = o.max
                    if !sl.isTracking, sl.value != o.value { sl.setValue(o.value, animated: sl.window != nil) }
                    sl.isEnabled = o.enabled
                    sl.minimumTrackTintColor = color(o.tint)
                }
            case .switch(let o):
                if let sw = views[o.tag] as? UISwitch {
                    if sw.isOn != o.on { sw.setOn(o.on, animated: sw.window != nil) }
                    sw.isEnabled = o.enabled
                    sw.onTintColor = color(o.tint)
                }
            case .screen(let o): screen(o.tag).title = o.title
            case .tabItem(let o):
                tab(o.tag).tabBarItem = UITabBarItem(title: o.title, image: o.icon.isEmpty ? nil : UIImage(systemName: o.icon), tag: 0)
            case .tabSelect(let o): (views[o.tag] as? NNTabsView)?.select(Int(o.index))
            case .chrome(let o): applyChrome(o)
            case .present(let o):
                if let m = modals[o.tag], m.presentingViewController == nil, var top = viewController {
                    while let p = top.presentedViewController { top = p }
                    top.present(m, animated: true)
                }
            }
        }
        if c.root != 0, let v = views[c.root] {
            views[rootTag]?.removeFromSuperview()
            rootTag = c.root
            container.addSubview(v)
        }
        CATransaction.commit()
        onCommit?(c, (CACurrentMediaTime() - t0) * 1000)
    }

    private func create(_ o: Render.Create) {
        let v: UIView
        switch o.kind {
        case .text:
            let l = NNLabel()
            l.numberOfLines = 0
            l.lineBreakMode = .byTruncatingTail
            v = l
        case .image: v = NNImageView()
        case .pressable:
            let p = NNPressable()
            p.addAction(UIAction { [weak self] _ in self?.press(tag: o.tag) }, for: .touchUpInside)
            v = p
        case .scroll:
            let sv = UIScrollView()
            // Go lays out the safe area (ui.SafeArea), as Android and the web do: a
            // full-bleed scroll mustn't get the status bar's inset added again.
            sv.contentInsetAdjustmentBehavior = .never
            sv.keyboardDismissMode = .interactive // drag the content down to put the keyboard away
            v = sv
        case .input:
            let input = NNInput { [weak self] text in self?.send(.changed(Render.Changed(tag: o.tag, text: text))) }
            input.onSubmit = { [weak self] in self?.send(.submitted(Render.Submitted(tag: o.tag))) }
            v = input
        case .slider:
            let sl = UISlider()
            sl.semanticContentAttribute = semantic(chrome)
            sl.addAction(UIAction { [weak self, weak sl] _ in
                guard let sl else { return }
                self?.send(.slid(Render.Slid(tag: o.tag, value: sl.value)))
            }, for: .valueChanged)
            v = sl
        case .switch:
            let sw = UISwitch()
            sw.addAction(UIAction { [weak self, weak sw] _ in
                guard let sw else { return }
                self?.send(.toggled(Render.Toggled(tag: o.tag, on: sw.isOn)))
            }, for: .valueChanged)
            v = sw
        case .canvas: v = NNCanvas()
        case .native: v = NNNativeHost()
        case .spinner:
            let s = UIActivityIndicatorView(style: .medium)
            s.startAnimating()
            v = s
        case .stack:
            let st = NNStackView(renderer: self, tag: o.tag)
            st.style(chrome)
            v = st
        case .tabs:
            let tb = NNTabsView(renderer: self, tag: o.tag)
            tb.style(chrome)
            v = tb
        case .modal:
            v = UIView()
            let m = NNModalController(renderer: self, tag: o.tag, content: v)
            m.loadViewIfNeeded()
            m.view.backgroundColor = color(chrome.background)
            modals[o.tag] = m
        default: v = UIView()
        }
        v.tag = Int(o.tag)
        views[o.tag] = v
    }

    /// Makes the managed subviews of a view exactly `children`, in order.
    private func children(_ o: Render.Children) {
        guard let parent = views[o.tag] else { return }
        let wanted = o.children.compactMap { views[$0] }
        if let stack = parent as? NNStackView {
            // A stack's children are screens: each goes in its own controller.
            stack.setScreens(o.children.compactMap { t in views[t].map { screen(t).holding($0, in: stack) } })
            return
        }
        if let tabs = parent as? NNTabsView {
            tabs.setTabs(o.children.compactMap { t in views[t].map { tab(t).holding($0, in: tabs) } })
            return
        }
        let keep = Set(wanted.map(ObjectIdentifier.init))
        for sub in parent.subviews where views[UInt32(truncatingIfNeeded: sub.tag)] === sub && !keep.contains(ObjectIdentifier(sub)) {
            sub.removeFromSuperview()
        }
        // A blur stays under the children (Decor).
        let base = parent.subviews.first is NNBackdrop ? 1 : 0
        for (i, v) in wanted.enumerated() where base + i >= parent.subviews.count || parent.subviews[base + i] !== v {
            parent.insertSubview(v, at: base + i)
        }
        // A child put at the bottom went under the gradient: it stays below them.
        decor[o.tag]?.keepGradientBelow(parent)
    }

    private func box(_ o: Render.Box) {
        guard let v = views[o.tag] else { return }
        let animated = transitions[o.tag] != nil && v.window != nil
        transitions[o.tag] = o.transition > 0 ? o.transition : nil
        let d = decor[o.tag] ?? Decor()
        d.apply(o, to: v)
        decor[o.tag] = d.isEmpty ? nil : d
        let tint = color(o.background) ?? .clear // nil paints some views (UILabel) black
        let scale = CGFloat(o.scale == 0 ? 1 : o.scale)
        let transform = CGAffineTransform(scaleX: scale, y: scale).rotated(by: CGFloat(o.rotate) * .pi / 180)
        let look = {
            if v.transform != transform {
                // Keep the view where layout put it while the transform changes.
                let center = v.center
                v.transform = transform
                v.center = center
            }
            // With a blur the tint goes over it, in the blur's own view.
            if let b = d.blur { b.contentView.backgroundColor = d.glass ? .clear : tint; v.backgroundColor = .clear } else { v.backgroundColor = tint }
            if let p = v as? NNPressable { p.baseAlpha = CGFloat(o.opacity) } else { v.alpha = CGFloat(o.opacity) }
        }
        if animated, o.transition > 0 { animate(o.transition, look) } else { look() }
        radii[o.tag] = o.radius > 0 ? CGFloat(o.radius) : nil
        round(v, CGFloat(o.radius))
        v.layer.maskedCorners = Decor.corners(o.corners)
        d.layout(v)
        v.layer.borderWidth = CGFloat(o.borderWidth)
        v.layer.borderColor = color(o.borderColor)?.cgColor
        if o.longPress, let p = v as? NNPressable {
            let tag = o.tag
            p.reportLongPress { [weak self] in self?.send(.longPressed(Render.LongPressed(tag: tag))) }
        }
        gestures(v, o)
        if !(v is UIScrollView) { v.clipsToBounds = o.clip }
        // Only a change of Style.Hidden touches isHidden.
        if o.hidden { if hidden.insert(o.tag).inserted { v.isHidden = true } }
        else if hidden.remove(o.tag) != nil { v.isHidden = false }
        v.accessibilityLabel = o.label.isEmpty ? nil : o.label
        v.accessibilityIdentifier = o.testID.isEmpty ? nil : o.testID
        if !o.label.isEmpty { v.isAccessibilityElement = true }
    }

    /// Runs changes as an animation of ms milliseconds (Style.Transition).
    private func animate(_ ms: UInt32, _ changes: @escaping () -> Void) {
        UIView.animate(withDuration: Double(ms) / 1000, delay: 0, options: [.curveEaseInOut, .beginFromCurrentState, .allowUserInteraction], animations: changes)
    }

    /// Core Animation draws nothing for a corner radius over half the short
    /// side, so a pill (Radius: 999) is clamped to a full round end.
    private func round(_ v: UIView, _ r: CGFloat) {
        v.layer.cornerRadius = min(r, min(v.bounds.width, v.bounds.height) / 2)
    }

    private func text(_ l: UILabel, _ o: Render.Text) {
        // The label's own settings first: set after an attributed text, UILabel
        // rebuilds its paragraph style from them and loses Style.LineHeight.
        let align: NSTextAlignment = o.align == .center ? .center : o.align == .end ? .right : .left
        l.font = Renderer.font(o.font)
        l.textAlignment = align
        l.numberOfLines = Int(o.lines)
        l.lineBreakMode = .byTruncatingTail
        if o.spans.isEmpty { l.textColor = color(o.color) ?? .label } // spans carry their own
        // A line height's paragraph style carries the alignment, and an ellipsis
        // when the text is one line (wrapping otherwise, so it isn't kept to one).
        func para(_ s: NSMutableAttributedString) {
            guard s.length > 0, let p = s.attribute(.paragraphStyle, at: 0, effectiveRange: nil) as? NSParagraphStyle,
                  let m = p.mutableCopy() as? NSMutableParagraphStyle else { return }
            m.alignment = align
            if o.lines == 1 { m.lineBreakMode = .byTruncatingTail }
            s.addAttribute(.paragraphStyle, value: m, range: NSRange(location: 0, length: s.length))
        }
        if !o.spans.isEmpty {
            let s = NSMutableAttributedString(attributedString: Renderer.rich(o.spans, base: o.font))
            para(s)
            l.attributedText = s
        } else if let attrs = Renderer.extraAttributes(o.font) {
            let s = NSMutableAttributedString(string: o.text, attributes: attrs)
            para(s)
            l.attributedText = s
        } else {
            l.attributedText = nil
            l.text = o.text
        }
        // Shrink to fit (Style.MinScale): one line, smaller rather than cut.
        l.adjustsFontSizeToFitWidth = o.minScale > 0
        l.minimumScaleFactor = o.minScale > 0 ? CGFloat(o.minScale) : 0
        (l as? NNLabel)?.inset = UIEdgeInsets(top: CGFloat(o.padTop), left: CGFloat(o.padLeft), bottom: CGFloat(o.padBottom), right: CGFloat(o.padRight))
    }

    /// Adds or removes a view's drag and pinch recognizers to match Style.
    private func gestures(_ v: UIView, _ o: Render.Box) {
        let tag = o.tag
        let pan = v.gestureRecognizers?.first { $0 is NNPan } as? NNPan
        if o.pan == 0 {
            if let pan { v.removeGestureRecognizer(pan) }
        } else if let pan {
            pan.axis = o.pan
        } else {
            let g = NNPan { [weak self] phase, t, s in
                self?.send(.panned(Render.Panned(tag: tag, phase: phase, x: Float(t.x), y: Float(t.y), vx: Float(s.x), vy: Float(s.y))))
            }
            g.axis = o.pan
            v.addGestureRecognizer(g)
            v.isUserInteractionEnabled = true
        }
        let pinch = v.gestureRecognizers?.first { $0 is NNPinch }
        if !o.pinch {
            if let pinch { v.removeGestureRecognizer(pinch) }
        } else if pinch == nil {
            v.addGestureRecognizer(NNPinch { [weak self] phase, scale in
                self?.send(.pinched(Render.Pinched(tag: tag, phase: phase, scale: scale)))
            })
            v.isUserInteractionEnabled = true
        }
    }

    fileprivate func send(_ m: Render.Message) { try? Bridge.shared.send(Data(m.encode())) }

    /// The phone's first language reads right to left.
    static var phoneRTL: Bool {
        Locale.characterDirection(forLanguage: Locale.preferredLanguages.first ?? "en") == .rightToLeft
    }

    private func applyChrome(_ c: Render.Chrome) {
        if c.rtl != chrome.rtl || views.isEmpty {
            // UIKit mirrors what it lays out itself: bars, back buttons and
            // the back swipe, push transitions, tab order, alerts. Go
            // mirrors its own frames.
            // Views UIKit makes later (alerts, menus) take it from here.
            UIView.appearance().semanticContentAttribute = c.rtl ? .forceRightToLeft : .unspecified
            container.semanticContentAttribute = semantic(c)
        }
        chrome = c
        container.backgroundColor = color(c.background)
        for v in views.values {
            (v as? NNStackView)?.style(c)
            (v as? NNTabsView)?.style(c)
            (v as? UISlider)?.semanticContentAttribute = semantic(c) // fills from the right, right to left
        }
        let backgrounds: [UIViewController] = Array(screens.values) + Array(tabControllers.values) + Array(modals.values)
        for vc in backgrounds where vc.isViewLoaded { vc.view.backgroundColor = color(c.background) }
    }

    private func tab(_ tag: UInt32) -> NNTabController {
        if let c = tabControllers[tag] { return c }
        let c = NNTabController()
        c.loadViewIfNeeded()
        c.view.backgroundColor = color(chrome.background)
        tabControllers[tag] = c
        return c
    }

    private func screen(_ tag: UInt32) -> NNScreenController {
        if let c = screens[tag] { return c }
        let c = NNScreenController(renderer: self)
        c.loadViewIfNeeded()
        c.view.backgroundColor = color(chrome.background)
        screens[tag] = c
        return c
    }

    // MARK: answering Go (on a Go thread)

    /// Answers Go's synchronous calls: text measurement, and starting plugin calls.
    static func answer(_ data: Data) throws -> Data {
        switch try Render.Message.decode([UInt8](data)) {
        case .measureText(let m): return measure(m)
        case .pluginCall(let c): return Data(Render.Message.pluginAck(Plugins.start(c)).encode())
        default: throw WireError.variant
        }
    }

    /// Measures text the way UILabel draws it.
    static func measure(_ m: Render.MeasureText) -> Data {
        let font = font(m.font)
        let maxW = m.maxWidth < 0 ? CGFloat.greatestFiniteMagnitude : CGFloat(m.maxWidth)
        var attrs: [NSAttributedString.Key: Any] = [.font: font]
        extraAttributes(m.font)?.forEach { attrs[$0.key] = $0.value }
        let size = CGSize(width: maxW, height: .greatestFiniteMagnitude)
        let r = m.spans.isEmpty
            ? (m.text as NSString).boundingRect(with: size, options: [.usesLineFragmentOrigin, .usesFontLeading], attributes: attrs, context: nil)
            : rich(m.spans, base: m.font).boundingRect(with: size, options: [.usesLineFragmentOrigin, .usesFontLeading], context: nil)
        let line = m.font.lineHeight > 0 ? CGFloat(m.font.lineHeight) : font.lineHeight
        var h = ceil(r.height)
        if m.font.lineHeight > 0 { h = wholeLines(r.height, line) }
        if m.lines > 0 { h = min(h, ceil(line * CGFloat(m.lines))) }
        if m.text.isEmpty { h = ceil(line) }
        return Data(Render.Message.textSize(Render.TextSize(w: Float(ceil(r.width)), h: Float(h))).encode())
    }

    /// A height in whole lines of a fixed line height. boundingRect comes up a
    /// point or two short of n × lineHeight, and UILabel drops a last line that
    /// doesn't fit whole.
    static func wholeLines(_ h: CGFloat, _ line: CGFloat) -> CGFloat {
        guard line > 0 else { return ceil(h) }
        return ceil(max(1, (h / line).rounded()) * line)
    }

    /// A rich text (ui.Rich): each run in its own font, spacing and color, the
    /// paragraph's line height from the text's own font.
    static func rich(_ spans: [Render.Span], base: Render.Font) -> NSAttributedString {
        let out = NSMutableAttributedString()
        for sp in spans {
            var a: [NSAttributedString.Key: Any] = [.font: font(sp.font)]
            if sp.font.tracking != 0 { a[.kern] = CGFloat(sp.font.tracking) }
            if let c = color(sp.color) { a[.foregroundColor] = c }
            out.append(NSAttributedString(string: sp.text, attributes: a))
        }
        if base.lineHeight > 0, let extra = extraAttributes(base), let p = extra[.paragraphStyle] {
            out.addAttribute(.paragraphStyle, value: p, range: NSRange(location: 0, length: out.length))
        }
        return out
    }

    /// Letter spacing and line height, as text attributes; nil when the font
    /// asks for neither (plain text is cheaper).
    static func extraAttributes(_ f: Render.Font) -> [NSAttributedString.Key: Any]? {
        guard f.tracking != 0 || f.lineHeight > 0 else { return nil }
        var a: [NSAttributedString.Key: Any] = [.font: font(f)]
        if f.tracking != 0 { a[.kern] = CGFloat(f.tracking) }
        if f.lineHeight > 0 {
            let p = NSMutableParagraphStyle()
            p.minimumLineHeight = CGFloat(f.lineHeight)
            p.maximumLineHeight = CGFloat(f.lineHeight)
            // Wrap, not truncate: a paragraph style's truncating mode lays the text
            // out on one line, in measuring and drawing alike. The label truncates
            // the last line itself (lineBreakMode, set after the text).
            p.lineBreakMode = .byWordWrapping
            a[.paragraphStyle] = p
            // Centre the glyphs in the taller (or shorter) line.
            a[.baselineOffset] = (CGFloat(f.lineHeight) - font(f).lineHeight) / 4
        }
        return a
    }

    static func font(_ f: Render.Font) -> UIFont {
        let base = plainFont(f)
        guard f.tabular else { return base }
        // Every digit the same width.
        let desc = base.fontDescriptor.addingAttributes([.featureSettings: [[
            UIFontDescriptor.FeatureKey.type: kNumberSpacingType,
            UIFontDescriptor.FeatureKey.selector: kMonospacedNumbersSelector,
        ]]])
        return UIFont(descriptor: desc, size: base.pointSize)
    }

    private static func plainFont(_ f: Render.Font) -> UIFont {
        let weights: [UIFont.Weight] = [.ultraLight, .thin, .light, .regular, .medium, .semibold, .bold, .heavy, .black]
        let w = f.weight == 0 ? 400 : Int(f.weight)
        let weight = weights[max(0, min(8, w / 100 - 1))]
        if !f.family.isEmpty, let family = Fonts.families[f.family] {
            // The weight trait picks a static font's face; a variable font has one
            // face, so also set its wght axis (static fonts ignore the variation).
            let wght = 0x7767_6874 // 'wght'
            let desc = UIFontDescriptor(fontAttributes: [.family: family,
                                                         .traits: [UIFontDescriptor.TraitKey.weight: weight],
                                                         UIFontDescriptor.AttributeName(rawValue: kCTFontVariationAttribute as String): [wght: w]])
            return UIFont(descriptor: desc, size: CGFloat(f.size))
        }
        return .systemFont(ofSize: CGFloat(f.size), weight: weight)
    }
}

/// The fonts the app bundles (`nimbus native font add` puts them in
/// Runner/Fonts), registered at first use: by file name (what Style.FontFamily
/// names) to the family name inside the file.
enum Fonts {
    static let families: [String: String] = {
        var map: [String: String] = [:]
        let urls = (Bundle.main.urls(forResourcesWithExtension: "ttf", subdirectory: nil) ?? [])
            + (Bundle.main.urls(forResourcesWithExtension: "otf", subdirectory: nil) ?? [])
        for url in urls {
            CTFontManagerRegisterFontsForURL(url as CFURL, .process, nil)
            if let descs = CTFontManagerCreateFontDescriptorsFromURL(url as CFURL) as? [CTFontDescriptor],
               let family = descs.first.flatMap({ CTFontDescriptorCopyAttribute($0, kCTFontFamilyNameAttribute) as? String }) {
                map[url.deletingPathExtension().lastPathComponent] = family
            }
        }
        return map
    }()
}

/// A canvas (ui.Canvas): Go's shapes, drawn with Core Graphics in a W×H space
/// fitted to the view.
/// A view a plugin makes, for ui.Native. update gets the props from Go.
public protocol NimbusNativeView: AnyObject {
    var view: UIView { get }
    func update(_ props: [String: Any])
}

/// The native views Go can show. Register at launch, like Plugins.
public enum NativeViews {
    /// emit sends a name and JSON to Go (Element.OnEvent).
    public typealias Maker = (_ emit: @escaping (String, String) -> Void) -> NimbusNativeView
    private static var makers: [String: Maker] = [:]

    public static func register(_ kind: String, _ make: @escaping Maker) { makers[kind] = make }
    static func make(_ kind: String, _ emit: @escaping (String, String) -> Void) -> NimbusNativeView? { makers[kind]?(emit) }
}

final class NNNativeHost: UIView {
    private var content: NimbusNativeView?

    func set(_ o: Render.Native, emit: @escaping (String, String) -> Void) {
        if content == nil, let made = NativeViews.make(o.type, emit) {
            content = made
            made.view.frame = bounds
            made.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            addSubview(made.view)
        }
        let props = (try? JSONSerialization.jsonObject(with: Data(o.props.utf8))) as? [String: Any] ?? [:]
        content?.update(props)
    }
}

final class NNCanvas: UIView {
    private var d = Render.Draw()
    /// Sends Go a NativeEvent from this canvas: an animation ended.
    var emit: ((String, String) -> Void)?

    /// One of Draw.Anims, and where it is.
    private struct Anim {
        var id: Float, run: Float, kind: Float, ms: Double, delay: Double, ease: Int, bounce: Double, repeats: Int, rev: Int, to: Double
        var lo: Double, hi: Double
        var reverse: Bool { rev != 0 }
    }
    private struct Clock {
        var run: Float, start: Double, from: Double, to: Double, done: Bool
        var live: Double? = nil // where a finger has a drag
    }
    /// The tagged shapes as last drawn, in the view's points, for taps: topmost last.
    private var hits: [(n: Int, path: CGPath, evenOdd: Bool)] = []
    /// Where the drawing sits in the view: its offset and scale.
    private var ox: CGFloat = 0, oy: CGFloat = 0, scale: CGFloat = 1
    private lazy var tap = UITapGestureRecognizer(target: self, action: #selector(tapped))
    private lazy var pan: UIPanGestureRecognizer = {
        UIPanGestureRecognizer(target: self, action: #selector(panned))
    }()
    private var dragging: (anim: Anim, v0: Double)?
    private var anims: [Anim] = []
    private var clocks: [Float: Clock] = [:]
    private var link: CADisplayLink?

    override init(frame: CGRect) {
        super.init(frame: frame)
        isOpaque = false
        backgroundColor = .clear
        contentMode = .redraw
        isUserInteractionEnabled = false
    }
    required init?(coder: NSCoder) { fatalError() }

    private static func now() -> Double { CACurrentMediaTime() * 1000 }

    func set(_ o: Render.Draw) {
        let now = NNCanvas.now()
        var next: [Anim] = []
        var i = 0
        while i + 12 <= o.anims.count {
            let a = o.anims
            let anim = Anim(id: a[i], run: a[i + 1], kind: a[i + 2], ms: Double(a[i + 3]), delay: Double(a[i + 4]), ease: Int(a[i + 5]),
                            bounce: Double(a[i + 6]), repeats: Int(a[i + 7]), rev: Int(a[i + 8]), to: Double(a[i + 9]),
                            lo: Double(a[i + 10]), hi: Double(a[i + 11]))
            if let c = clocks[anim.id], !(anim.kind == 0 && c.run != anim.run) {
                if anim.kind != 0, c.to != anim.to, c.live == nil {
                    // A tween's new target: from where it is now.
                    var c = c
                    let old = anims.first { $0.id == anim.id } ?? anim
                    c.from = value(old, &c, now)
                    c.to = anim.to
                    c.start = now
                    c.done = false
                    clocks[anim.id] = c
                }
            } else {
                clocks[anim.id] = Clock(run: anim.run, start: now, from: anim.to, to: anim.to, done: anim.kind != 0)
            }
            next.append(anim)
            i += 12
        }
        let ids = Set(next.map(\.id))
        clocks = clocks.filter { ids.contains($0.key) }
        anims = next
        d = o
        isUserInteractionEnabled = o.touch
        if o.touch, tap.view == nil {
            addGestureRecognizer(tap)
            addGestureRecognizer(pan)
        }
        let was = whole != nil
        whole = NNCanvas.wholeMotion(o)
        if let _ = whole {
            picStale = true
            drawPic()
        } else if was {
            pic.isHidden = true
            pic.contents = nil
        }
        setNeedsDisplay()
        running()
    }

    /// The topmost tagged shape at p, 0 for none.
    private func shape(at p: CGPoint) -> Int {
        hits.last { $0.path.contains(p, using: $0.evenOdd ? .evenOdd : .winding) }?.n ?? 0
    }

    @objc private func tapped(_ g: UITapGestureRecognizer) {
        let p = g.location(in: self)
        emit?("tap", "\(shape(at: p)),\((p.x - ox) / scale),\((p.y - oy) / scale)")
    }

    /// The drag a pan starting at p moves: the one whose handle is under it, or one that starts anywhere.
    private func drag(at p: CGPoint) -> Anim? {
        let n = shape(at: p)
        return anims.first { $0.kind == 2 && n != 0 && $0.rev == n } ?? anims.first { $0.kind == 2 && $0.rev == 0 }
    }

    @objc private func panned(_ g: UIPanGestureRecognizer) {
        let t = g.translation(in: self)
        switch g.state {
        case .began:
            let start = CGPoint(x: g.location(in: self).x - t.x, y: g.location(in: self).y - t.y)
            guard let a = drag(at: start), var c = clocks[a.id] else { return }
            dragging = (a, value(a, &c, NNCanvas.now()))
            fallthrough
        case .changed:
            guard let (a, v0) = dragging else { return }
            let delta = Double((a.repeats == 1 ? t.y : t.x) / scale)
            clocks[a.id]?.live = min(max(v0 + delta, a.lo), a.hi)
            setNeedsDisplay()
        default:
            guard let (a, _) = dragging, let v = clocks[a.id]?.live else { dragging = nil; return }
            dragging = nil
            clocks[a.id]?.live = nil
            clocks[a.id]?.from = v
            clocks[a.id]?.to = v
            clocks[a.id]?.done = true
            emit?("drag", "\(Int(a.id)):\(v)")
            setNeedsDisplay()
        }
    }

    /// eased is ui/animate.go's: where a run is t ms in, and how long a run takes.
    private static func eased(_ e: Int, _ bounce: Double, _ t: Double, _ ms: Double) -> (Double, Double) {
        if e == 4 {
            let z = min(max(1 - bounce, 0.05), 1), w = 2 * Double.pi
            if z == 1 {
                let len = ms * 9.24 / w, u = min(t, len) / ms
                return (1 - exp(-w * u) * (1 + w * u), len)
            }
            let wd = w * (1 - z * z).squareRoot(), len = ms * max(1, log(1000 * (1 + z * w / wd)) / (z * w)), u = min(t, len) / ms
            return (1 - exp(-z * w * u) * (cos(wd * u) + z * w / wd * sin(wd * u)), len)
        }
        let x = min(max(t / ms, 0), 1)
        switch e {
        case 1: return (x, ms)
        case 2: return (x * x * x, ms)
        case 3: return (1 - pow(1 - x, 3), ms)
        default: return (x < 0.5 ? 4 * x * x * x : 1 - 4 * pow(1 - x, 3), ms)
        }
    }

    /// An animation's number now; it marks the clock done after its last run.
    private func value(_ a: Anim, _ c: inout Clock, _ now: Double) -> Double {
        let t = now - c.start - a.delay
        if a.kind != 0 { // a tween, or a drag let go
            if let live = c.live { return live }
            if t <= 0 { return c.from }
            let (v, len) = NNCanvas.eased(a.ease, a.bounce, t, a.ms)
            if t >= len { c.done = true; return c.to }
            return c.from + (c.to - c.from) * v
        }
        if t < 0 { return 0 }
        let len = NNCanvas.eased(a.ease, a.bounce, 0, a.ms).1
        var i = Int(t / len), v: Double
        if a.repeats >= 0, i > a.repeats {
            c.done = true
            i = a.repeats
            v = 1
        } else {
            v = NNCanvas.eased(a.ease, a.bounce, t - Double(i) * len, a.ms).0
        }
        return a.reverse && i % 2 == 1 ? 1 - v : v
    }

    /// Redraws every frame while an animation runs and the canvas is on screen.
    private func running() {
        let active = window != nil && clocks.values.contains { !$0.done }
        if active, link == nil {
            let l = CADisplayLink(target: Ticker(self), selector: #selector(Ticker.tick))
            // Redrawing is the main thread's work: 60 a second is smooth, and
            // half what ProMotion would ask for. A moved layer costs nothing.
            if whole == nil { l.preferredFrameRateRange = CAFrameRateRange(minimum: 30, maximum: 60, preferred: 60) }
            l.add(to: .main, forMode: .common)
            link = l
        } else if !active {
            link?.invalidate()
            link = nil
        }
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        running()
    }

    private final class Ticker: NSObject {
        weak var canvas: NNCanvas?
        init(_ c: NNCanvas) { canvas = c }
        @objc func tick(_ l: CADisplayLink) {
            guard let c = canvas else { return l.invalidate() }
            c.tick()
        }
    }

    private static let blends: [CGBlendMode] = [.normal, .multiply, .screen, .overlay, .darken, .lighten, .colorDodge, .colorBurn,
                                                 .hardLight, .softLight, .difference, .exclusion, .hue, .saturation, .color, .luminosity,
                                                 .destinationOut, .sourceAtop, .plusLighter]

    /// Every animation's number now, telling Go of runs that just ended, and
    /// stopping the frame clock once none is left running.
    private func advance() -> [Double] {
        let now = NNCanvas.now()
        var vals: [Double] = []
        for a in anims {
            guard var clock = clocks[a.id] else { vals.append(0); continue }
            let was = clock.done
            vals.append(value(a, &clock, now))
            clocks[a.id] = clock
            if clock.done, !was, a.kind == 0 { emit?("anim", "\(Int(a.id)):\(Int(a.run))") }
        }
        if !clocks.values.contains(where: { !$0.done }) { running() }
        return vals
    }

    override func draw(_ rect: CGRect) {
        guard let c = UIGraphicsGetCurrentContext(), d.w > 0, d.h > 0, whole == nil else { return }
        paint(c, d, advance())
    }

    // MARK: Drawn once, moved by Core Animation
    //
    // A canvas whose whole drawing moves as one — it opens with a Motion, that
    // Motion's Restore closes it, and nothing else in it animates: a spinning
    // pizza, a pulsing dot — doesn't need redrawing every frame. Its picture is
    // drawn once, with the Motion at rest, into a layer, and each frame only
    // sets that layer's transform and opacity: the GPU's work, not the main
    // thread's. Redrawn, a large canvas with shadows and gradients costs
    // milliseconds a frame, 120 times a second on ProMotion phones.

    /// One number of the Motion: following animation anim from from to to, or fixed at from.
    private struct Part { var anim: Int? = nil, from: Double, to: Double = 0 }
    private struct Whole {
        var opacity = Part(from: 1), x = Part(from: 0), y = Part(from: 0), rotate = Part(from: 0), scale = Part(from: 1)
        /// The drawing with the Motion at rest and no binds, to draw once.
        var still = Render.Draw()
    }
    private var whole: Whole?
    private lazy var pic: CALayer = {
        let l = CALayer()
        l.anchorPoint = .zero
        layer.addSublayer(l)
        return l
    }()
    private var picSize: CGSize = .zero
    private var picStale = true

    /// The Whole d is, or nil when it isn't one.
    private static func wholeMotion(_ d: Render.Draw) -> Whole? {
        let cmds = d.cmds, nums = d.nums
        guard !d.touch, !d.anims.isEmpty, cmds.count >= 2 else { return nil }
        var i = 0, n = 0
        var pending: [Int: (Int, Double, Double)] = [:]
        var w = Whole()
        var stillCmds: [UInt8] = [], stillNums: [Float] = []
        func binds() -> Bool {
            while i < cmds.count, cmds[i] == 28 {
                guard n + 4 <= nums.count else { return false }
                pending[Int(nums[n])] = (Int(nums[n + 1]), Double(nums[n + 2]), Double(nums[n + 3]))
                n += 4; i += 1
            }
            return i < cmds.count
        }
        func part(_ arg: Int) -> Part {
            let fixed = n + arg < nums.count ? Double(nums[n + arg]) : 0
            if let b = pending[arg] { return Part(anim: b.0, from: b.1, to: b.2) }
            return Part(from: fixed)
        }
        guard binds() else { return nil }
        switch cmds[i] {
        case 17:
            guard n < nums.count else { return nil }
            w.opacity = part(0); n += 1
            stillCmds.append(17); stillNums.append(1)
        case 15:
            guard pending.isEmpty else { return nil }
            stillCmds.append(15)
        default: return nil
        }
        i += 1; pending = [:]
        guard binds() else { return nil }
        if cmds[i] == 18 {
            guard n + 2 <= nums.count else { return nil }
            w.x = part(0); w.y = part(1); n += 2; i += 1; pending = [:]
            stillCmds.append(18); stillNums += [Float(w.x.from), Float(w.y.from)]
            guard binds() else { return nil }
        }
        if cmds[i] == 19 {
            guard n + 1 <= nums.count else { return nil }
            w.rotate = part(0); n += 1; i += 1; pending = [:]
            guard binds() else { return nil }
        }
        if cmds[i] == 20 {
            guard n + 2 <= nums.count else { return nil }
            w.scale = part(0); n += 2; i += 1; pending = [:]
        }
        guard pending.isEmpty, [w.opacity, w.x, w.y, w.rotate, w.scale].contains(where: { $0.anim != nil }) else { return nil }
        // The rest draws without animating, and the Motion's Restore ends it.
        var depth = 1
        for j in i..<cmds.count {
            switch cmds[j] {
            case 28: return nil
            case 15, 17: depth += 1
            case 16:
                depth -= 1
                if depth == 0, j != cmds.count - 1 { return nil }
            default: break
            }
        }
        guard depth == 0 else { return nil }
        var still = d
        still.cmds = stillCmds + cmds[i...]
        still.nums = stillNums + nums[n...]
        still.anims = []
        w.still = still
        return w
    }

    /// Draws the still picture into the layer, when the drawing or the size changed.
    private func drawPic() {
        guard let w = whole, d.w > 0, d.h > 0, bounds.width > 0, bounds.height > 0 else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        pic.isHidden = false
        if picStale || picSize != bounds.size {
            picStale = false
            picSize = bounds.size
            pic.setAffineTransform(.identity)
            pic.frame = CGRect(origin: .zero, size: bounds.size)
            let f = UIGraphicsImageRendererFormat.preferred()
            f.opaque = false
            pic.contents = UIGraphicsImageRenderer(size: bounds.size, format: f).image { ctx in
                paint(ctx.cgContext, w.still, [])
            }.cgImage
            pic.contentsScale = f.scale
        }
        CATransaction.commit()
        movePic()
    }

    /// Moves the still picture to where the Motion is now.
    private func movePic() {
        guard let w = whole, d.w > 0, d.h > 0 else { return }
        let vals = advance()
        func v(_ p: Part) -> CGFloat {
            guard let a = p.anim, a < vals.count else { return CGFloat(p.from) }
            return CGFloat(p.from + (p.to - p.from) * vals[a])
        }
        let s = min(bounds.width / CGFloat(d.w), bounds.height / CGFloat(d.h))
        let m = CGAffineTransform(scaleX: s, y: s)
            .concatenating(CGAffineTransform(translationX: (bounds.width - CGFloat(d.w) * s) / 2, y: (bounds.height - CGFloat(d.h) * s) / 2))
        let k = v(w.scale)
        let t = m.inverted()
            .concatenating(CGAffineTransform(translationX: -CGFloat(w.x.from), y: -CGFloat(w.y.from)))
            .concatenating(CGAffineTransform(scaleX: k, y: k))
            .concatenating(CGAffineTransform(rotationAngle: v(w.rotate) * .pi / 180))
            .concatenating(CGAffineTransform(translationX: v(w.x), y: v(w.y)))
            .concatenating(m)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        pic.setAffineTransform(t)
        pic.opacity = Float(min(max(v(w.opacity), 0), 1))
        CATransaction.commit()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        if whole != nil { drawPic() }
    }

    /// Whether any of the canvas is on screen: one scrolled away, or under
    /// another screen, isn't drawn.
    fileprivate var onScreen: Bool {
        guard let w = window, !isHidden, alpha > 0.01 else { return false }
        return convert(bounds, to: nil).intersects(w.bounds)
    }

    /// One frame of the animations: the layer moved, or the drawing redrawn.
    fileprivate func tick() {
        guard onScreen else { return }
        if whole != nil { movePic() } else { setNeedsDisplay() }
    }

    private func paint(_ c: CGContext, _ d: Render.Draw, _ vals: [Double]) {
        let s = min(bounds.width / CGFloat(d.w), bounds.height / CGFloat(d.h))
        scale = s
        ox = (bounds.width - CGFloat(d.w) * s) / 2
        oy = (bounds.height - CGFloat(d.h) * s) / 2
        hits = []
        let base = c.ctm.inverted() // device back to the view's points
        var tagNext = 0
        /// Remembers the path as drawn if it's tagged: stroked w wide, or filled.
        func hit(_ w: CGFloat) {
            guard tagNext != 0 else { return }
            var t = c.ctm.concatenating(base)
            let shape = w > 0 ? path.copy(strokingWithWidth: w, lineCap: .round, lineJoin: .round, miterLimit: 10) : path
            if let p = shape.copy(using: &t) { hits.append((tagNext, p, w > 0 ? false : evenOdd)) }
            tagNext = 0
        }
        c.saveGState()
        defer { c.restoreGState() }
        c.translateBy(x: (bounds.width - CGFloat(d.w) * s) / 2, y: (bounds.height - CGFloat(d.h) * s) / 2)
        c.scaleBy(x: s, y: s)
        c.setLineCap(.round)
        c.setLineJoin(.round)
        var n = 0, k = 0, si = 0, argBase = 0
        var pending: [Int: (Int, Double, Double)]? = nil, binds: [Int: (Int, Double, Double)]? = nil
        func num() -> CGFloat {
            defer { n += 1 }
            if let b = binds?[n - argBase], b.0 < vals.count { return CGFloat(b.1 + (b.2 - b.1) * vals[b.0]) }
            return n < d.nums.count ? CGFloat(d.nums[n]) : 0
        }
        func col() -> UInt32 { defer { k += 1 }; return k < d.colors.count ? d.colors[k] : 0 }
        func cg(_ v: UInt32) -> CGColor { (color(v) ?? .clear).cgColor }
        func str() -> String { defer { si += 1 }; return si < d.strs.count ? d.strs[si] : "" }
        var path = CGMutablePath(), evenOdd = false
        var trim: (CGFloat, CGFloat, CGFloat)? = nil
        // The shadow, as asked (Core Graphics ignores the transform for it), and
        // what each Save remembers of it; true marks a Layer.
        var shadow: (CGFloat, CGFloat, CGFloat, UInt32)? = nil
        var stack: [((CGFloat, CGFloat, CGFloat, UInt32)?, Bool)] = []
        func applyShadow() {
            guard let sh = shadow, sh.3 != 0 else { c.setShadow(offset: .zero, blur: 0, color: nil); return }
            c.setShadow(offset: CGSize(width: sh.0 * s, height: sh.1 * s), blur: sh.2 * s, color: cg(sh.3))
        }
        func fresh() { path = CGMutablePath(); evenOdd = false }
        func gradient() -> (Int, CGPoint, CGPoint, [CGFloat], [CGColor]) {
            let kind = Int(num())
            let a = CGPoint(x: num(), y: num()), b = CGPoint(x: num(), y: num())
            let count = max(Int(num()), 0)
            var stops: [CGFloat] = [], cols: [CGColor] = []
            for _ in 0..<count { stops.append(num()) }
            for _ in 0..<count { cols.append(cg(col())) }
            return (kind, a, b, stops, cols)
        }
        /// Paints a gradient inside the current clip.
        func paint(_ g: (Int, CGPoint, CGPoint, [CGFloat], [CGColor])) {
            let (kind, a, b, stops, cols) = g
            guard !cols.isEmpty, let grad = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: cols as CFArray, locations: stops) else { return }
            switch kind {
            case 1:
                c.drawRadialGradient(grad, startCenter: a, startRadius: 0, endCenter: a, endRadius: hypot(b.x - a.x, b.y - a.y), options: [.drawsAfterEndLocation])
            case 2:
                // Core Graphics has no sweep: thin wedges, each its color, overlapping a little.
                let start = atan2(b.y - a.y, b.x - a.x), r = max(CGFloat(d.w), CGFloat(d.h)) * 4
                let steps = 360
                c.setShouldAntialias(false)
                for i in 0..<steps {
                    let t = CGFloat(i) / CGFloat(steps)
                    let a0 = start + t * 2 * .pi, a1 = a0 + 2 * .pi / CGFloat(steps) * 1.5
                    let wedge = CGMutablePath()
                    wedge.move(to: a)
                    wedge.addArc(center: a, radius: r, startAngle: a0, endAngle: a1, clockwise: false)
                    wedge.closeSubpath()
                    c.addPath(wedge)
                    c.setFillColor(NNCanvas.mix(stops, cols, t + 0.5 / CGFloat(steps)))
                    c.fillPath()
                }
                c.setShouldAntialias(true)
            default:
                c.drawLinearGradient(grad, start: a, end: b, options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
            }
        }
        /// Strokes the path, trimmed if asked: Trim is a dash as long as the part shown.
        func stroke(_ w: CGFloat, _ then: (() -> Void)? = nil) {
            c.saveGState()
            defer { c.restoreGState() }
            if let t = trim {
                trim = nil
                let (len, a, b) = t, vis = max(min(b, 1) - max(a, 0), 0) * len
                if vis <= 0 { return }
                c.setLineDash(phase: vis + 2 * len - max(a, 0) * len, lengths: [vis, 2 * len])
            }
            c.addPath(path)
            c.setLineWidth(w)
            if let then {
                c.replacePathWithStrokedPath()
                c.clip()
                then()
            } else {
                c.strokePath()
            }
        }
        for cmd in d.cmds {
            if cmd == 28 { // DrawBind: for the next command's numbers
                let arg = n < d.nums.count ? Int(d.nums[n]) : 0
                let anim = n + 1 < d.nums.count ? Int(d.nums[n + 1]) : 0
                let from = n + 2 < d.nums.count ? Double(d.nums[n + 2]) : 0, to = n + 3 < d.nums.count ? Double(d.nums[n + 3]) : 0
                n += 4
                if pending == nil { pending = [:] }
                pending?[arg] = (anim, from, to)
                continue
            }
            binds = pending
            pending = nil
            argBase = n
            switch cmd {
            case 0: path.move(to: CGPoint(x: num(), y: num()))
            case 1: path.addLine(to: CGPoint(x: num(), y: num()))
            case 2: let cx = num(), cy = num(); path.addQuadCurve(to: CGPoint(x: num(), y: num()), control: CGPoint(x: cx, y: cy))
            case 3:
                let a = CGPoint(x: num(), y: num()), b = CGPoint(x: num(), y: num())
                path.addCurve(to: CGPoint(x: num(), y: num()), control1: a, control2: b)
            case 4: path.closeSubpath()
            case 5: let x = num(), y = num(), r = num(); path.addEllipse(in: CGRect(x: x - r, y: y - r, width: r * 2, height: r * 2))
            case 6:
                let r = CGRect(x: num(), y: num(), width: num(), height: num()), rad = min(num(), min(r.width, r.height) / 2)
                path.addRoundedRect(in: r, cornerWidth: max(rad, 0), cornerHeight: max(rad, 0))
            case 7:
                let fill = cg(col())
                c.addPath(path); c.setFillColor(fill); c.fillPath(using: evenOdd ? .evenOdd : .winding)
                hit(0)
                fresh()
            case 8:
                let w = num(), sc = cg(col())
                c.setStrokeColor(sc)
                stroke(w)
                hit(w)
                fresh()
            case 9:
                let g = gradient()
                c.saveGState()
                c.addPath(path)
                c.clip(using: evenOdd ? .evenOdd : .winding)
                paint(g)
                c.restoreGState()
                hit(0)
                fresh()
            case 10:
                let x = num(), y = num(), r = num(), a0 = num() * .pi / 180, sw = num() * .pi / 180
                path.move(to: CGPoint(x: x + r * cos(a0), y: y + r * sin(a0)))
                // y points down, so Core Graphics' "clockwise" is the screen's counterclockwise.
                path.addArc(center: CGPoint(x: x, y: y), radius: r, startAngle: a0, endAngle: a0 + sw, clockwise: sw < 0)
            case 11: path.addEllipse(in: CGRect(x: num(), y: num(), width: num(), height: num()))
            case 12: evenOdd = true
            case 13:
                let w = num(), g = gradient()
                stroke(w) { paint(g) }
                hit(w)
                fresh()
            case 14:
                c.addPath(path)
                c.clip(using: evenOdd ? .evenOdd : .winding)
                fresh()
            case 15:
                c.saveGState()
                stack.append((shadow, false))
            case 16:
                guard let (sh, layer) = stack.popLast() else { continue }
                if layer { c.endTransparencyLayer() }
                c.restoreGState()
                shadow = sh
            case 17:
                let op = min(max(num(), 0), 1)
                c.saveGState()
                stack.append((shadow, true))
                // Blended in without the shadow; the drawing inside keeps it.
                c.setShadow(offset: .zero, blur: 0, color: nil)
                c.setAlpha(op)
                c.beginTransparencyLayer(auxiliaryInfo: nil)
                applyShadow()
            case 18: c.translateBy(x: num(), y: num())
            case 19: c.rotate(by: num() * .pi / 180)
            case 20: c.scaleBy(x: num(), y: num())
            case 21:
                let m = Int(num())
                c.setBlendMode(m >= 0 && m < NNCanvas.blends.count ? NNCanvas.blends[m] : .normal)
            case 22:
                shadow = (num(), num(), num(), col())
                applyShadow()
            case 23:
                let m = max(Int(num()), 0)
                var ls: [CGFloat] = []
                for _ in 0..<m { ls.append(num()) }
                c.setLineDash(phase: 0, lengths: ls)
            case 24:
                let cap = Int(num()), join = Int(num())
                c.setLineCap([.round, .butt, .square][min(max(cap, 0), 2)])
                c.setLineJoin([.round, .miter, .bevel][min(max(join, 0), 2)])
            case 25: trim = (num(), num(), num())
            case 26:
                let url = str()
                let r = CGRect(x: num(), y: num(), width: num(), height: num()), fit = Int(num())
                guard let img = NNImageView.picture(url, { [weak self] in self?.setNeedsDisplay() }) else { continue }
                let iw = img.size.width, ih = img.size.height
                if fit == 2 || iw <= 0 || ih <= 0 {
                    img.draw(in: r)
                } else {
                    let sc = fit == 1 ? min(r.width / iw, r.height / ih) : max(r.width / iw, r.height / ih)
                    c.saveGState()
                    c.clip(to: r)
                    img.draw(in: CGRect(x: r.midX - iw * sc / 2, y: r.midY - ih * sc / 2, width: iw * sc, height: ih * sc))
                    c.restoreGState()
                }
            case 27:
                let text = str(), family = str()
                let x = num(), y = num(), w = num(), size = num(), weight = num(), align = Int(num()), lines = Int(num())
                let tc = col()
                let font = Renderer.font(Render.Font(size: Float(size), weight: UInt16(max(weight, 100)), family: family))
                let para = NSMutableParagraphStyle()
                para.alignment = align == 1 ? .center : align == 2 ? .right : .left
                para.lineBreakMode = .byWordWrapping
                let attr = NSAttributedString(string: text, attributes: [.font: font, .foregroundColor: color(tc) ?? UIColor.label,
                                                                          .paragraphStyle: para])
                let width = w > 0 ? w : .greatestFiniteMagnitude
                let height = lines > 0 ? font.lineHeight * CGFloat(lines) + 1 : .greatestFiniteMagnitude
                var opts: NSStringDrawingOptions = [.usesLineFragmentOrigin]
                if lines > 0 { opts.insert(.truncatesLastVisibleLine) }
                attr.draw(with: CGRect(x: x, y: y, width: width, height: height), options: opts, context: nil)
            case 29: tagNext = Int(num())
            case 30:
                let box = CGRect(x: num(), y: num(), width: num(), height: num())
                let n = max(Int(num()), 0)
                var u: [Float] = []
                for _ in 0..<n { u.append(Float(num())) }
                let fallback = cg(col()), src = str()
                // Run it over the box at the canvas's resolution, then draw that inside the path.
                let t = c.ctm, k = (t.a * t.a + t.b * t.b).squareRoot()
                let pw = min(Int((box.width * k).rounded(.up)), 2048), ph = min(Int((box.height * k).rounded(.up)), 2048)
                c.saveGState()
                c.addPath(path)
                c.clip(using: evenOdd ? .evenOdd : .winding)
                if let img = Shaders.picture(src, u, box: SIMD4(Float(box.minX), Float(box.minY), Float(box.width), Float(box.height)),
                                             width: pw, height: ph) {
                    UIImage(cgImage: img).draw(in: box)
                } else {
                    c.setFillColor(fallback)
                    c.fill(box)
                }
                c.restoreGState()
                hit(0)
                fresh()
            default: return // a newer command: stop rather than draw it wrong
            }
        }
        while let (_, layer) = stack.popLast() {
            if layer { c.endTransparencyLayer() }
            c.restoreGState()
        }
    }

    /// A gradient's color at t (0 to 1), for the sweep's wedges.
    private static func mix(_ stops: [CGFloat], _ cols: [CGColor], _ t: CGFloat) -> CGColor {
        guard let first = cols.first else { return UIColor.clear.cgColor }
        var i = 0
        while i < stops.count && stops[i] < t { i += 1 }
        if i == 0 { return first }
        if i >= cols.count { return cols[cols.count - 1] }
        let a = cols[i - 1].components ?? [], b = cols[i].components ?? []
        guard a.count == 4, b.count == 4 else { return cols[i] }
        let f = (t - stops[i - 1]) / max(stops[i] - stops[i - 1], 0.0001)
        return CGColor(colorSpace: CGColorSpaceCreateDeviceRGB(), components: (0..<4).map { a[$0] + (b[$0] - a[$0]) * f }) ?? cols[i]
    }
}

extension NNCanvas {
    /// The canvas's pan starts only where a drag can, and along its axis, so
    /// a scroll around the canvas keeps the other direction. UIKit asks about
    /// the scroll's own pan here too: that one is left alone.
    override func gestureRecognizerShouldBegin(_ g: UIGestureRecognizer) -> Bool {
        guard g === pan, let p = g as? UIPanGestureRecognizer else { return super.gestureRecognizerShouldBegin(g) }
        let t = p.translation(in: self), v = p.velocity(in: self)
        let start = CGPoint(x: p.location(in: self).x - t.x, y: p.location(in: self).y - t.y)
        guard let a = drag(at: start) else { return false }
        return a.repeats == 1 ? abs(v.y) >= abs(v.x) : abs(v.x) >= abs(v.y)
    }
}

/// The blur under a view's children (Style.Blur): kept first among them.
final class NNBackdrop: UIVisualEffectView {
    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? { nil }
}

/// What a box draws besides its background: a blur of what is behind it, a
/// gradient and a shadow. Laid out again whenever the view's frame changes.
final class Decor {
    var blur: NNBackdrop?
    var glass = false // Liquid Glass: no tint over it
    var gradient: CAGradientLayer?
    private var shadow = false
    private var corners: UInt8 = 0

    var isEmpty: Bool { blur == nil && gradient == nil && !shadow }

    /// Above the blur, under everything else.
    func keepGradientBelow(_ v: UIView) {
        guard let gradient else { return }
        if let blur { v.layer.insertSublayer(gradient, above: blur.layer) } else { v.layer.insertSublayer(gradient, at: 0) }
    }

    static func corners(_ mask: UInt8) -> CACornerMask {
        guard mask != 0 else { return [.layerMinXMinYCorner, .layerMaxXMinYCorner, .layerMaxXMaxYCorner, .layerMinXMaxYCorner] }
        var m: CACornerMask = []
        if mask & 1 != 0 { m.insert(.layerMinXMinYCorner) }
        if mask & 2 != 0 { m.insert(.layerMaxXMinYCorner) }
        if mask & 4 != 0 { m.insert(.layerMaxXMaxYCorner) }
        if mask & 8 != 0 { m.insert(.layerMinXMaxYCorner) }
        return m
    }

    func apply(_ o: Render.Box, to v: UIView) {
        corners = o.corners
        // Blur: the system materials.
        let style: UIBlurEffect.Style? = switch o.blur {
        case .ultraThin, .glass: .systemUltraThinMaterial
        case .thin: .systemThinMaterial
        case .regular: .systemMaterial
        case .thick: .systemThickMaterial
        default: nil
        }
        if let style {
            if blur == nil {
                let b = NNBackdrop(effect: nil)
                b.clipsToBounds = true
                v.insertSubview(b, at: 0)
                blur = b
            }
            glass = false
            if o.blur == .glass, #available(iOS 26.0, *) {
                let g = UIGlassEffect(style: .regular)
                g.isInteractive = true
                blur?.effect = g
                glass = true
            } else {
                blur?.effect = UIBlurEffect(style: style)
            }
        } else if let b = blur {
            b.removeFromSuperview()
            blur = nil
        }

        // Gradient, over the background and under the children.
        if o.gradientColors.count >= 2 {
            let g = gradient ?? CAGradientLayer()
            if gradient == nil { v.layer.insertSublayer(g, at: 0); gradient = g }
            g.colors = o.gradientColors.map { (color($0) ?? .clear).cgColor }
            g.locations = o.gradientStops.count == o.gradientColors.count ? o.gradientStops.map { NSNumber(value: $0) } : nil
            g.type = o.gradientRadial ? .radial : .axial
            g.startPoint = CGPoint(x: CGFloat(o.gradientX0), y: CGFloat(o.gradientY0))
            if o.gradientRadial {
                // Radial: the end point sets the radius, in both directions.
                let r = hypot(CGFloat(o.gradientX1 - o.gradientX0), CGFloat(o.gradientY1 - o.gradientY0))
                g.endPoint = CGPoint(x: CGFloat(o.gradientX0) + r, y: CGFloat(o.gradientY0) + r)
            } else {
                g.endPoint = CGPoint(x: CGFloat(o.gradientX1), y: CGFloat(o.gradientY1))
            }
        } else if let g = gradient {
            g.removeFromSuperlayer()
            gradient = nil
        }

        // Shadow, on the view's own layer.
        shadow = o.shadowColor != 0
        v.layer.shadowColor = color(o.shadowColor)?.cgColor
        v.layer.shadowOpacity = shadow ? 1 : 0
        v.layer.shadowRadius = CGFloat(o.shadowRadius) / 2 // CSS-like: the blur's extent
        v.layer.shadowOffset = CGSize(width: CGFloat(o.shadowX), height: CGFloat(o.shadowY))
        if !shadow { v.layer.shadowPath = nil }
    }

    func layout(_ v: UIView) {
        let r = v.layer.cornerRadius
        let masked = v.layer.maskedCorners
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if let b = blur {
            b.frame = v.bounds
            b.layer.cornerRadius = r
            b.layer.maskedCorners = masked
            if glass, #available(iOS 26.0, *) {
                // Liquid Glass follows the view's corner configuration, not its layer mask.
                func at(_ c: CACornerMask) -> UICornerRadius { .fixed(masked.contains(c) ? Double(r) : 0) }
                b.cornerConfiguration = .corners(topLeftRadius: at(.layerMinXMinYCorner), topRightRadius: at(.layerMaxXMinYCorner),
                                                 bottomLeftRadius: at(.layerMinXMaxYCorner), bottomRightRadius: at(.layerMaxXMaxYCorner))
            }
        }
        if let g = gradient {
            g.frame = v.bounds
            g.cornerRadius = r
            g.maskedCorners = masked
        }
        if shadow {
            var rc: UIRectCorner = []
            if masked.contains(.layerMinXMinYCorner) { rc.insert(.topLeft) }
            if masked.contains(.layerMaxXMinYCorner) { rc.insert(.topRight) }
            if masked.contains(.layerMaxXMaxYCorner) { rc.insert(.bottomRight) }
            if masked.contains(.layerMinXMaxYCorner) { rc.insert(.bottomLeft) }
            v.layer.shadowPath = UIBezierPath(roundedRect: v.bounds, byRoundingCorners: rc, cornerRadii: CGSize(width: r, height: r)).cgPath
        }
        CATransaction.commit()
    }
}

/// The Chrome's direction, for UIKit.
func semantic(_ c: Render.Chrome) -> UISemanticContentAttribute {
    c.rtl ? .forceRightToLeft : .forceLeftToRight
}

/// Gives a navigation or tab controller the layout direction trait, which
/// flips its back chevron, push transitions and back swipe.
func layOut(_ vc: UIViewController, rtl: Bool) {
    let dir: UITraitEnvironmentLayoutDirection = rtl ? .rightToLeft : .leftToRight
    if #available(iOS 17.0, *) {
        vc.traitOverrides.layoutDirection = dir
    } else {
        vc.parent?.setOverrideTraitCollection(UITraitCollection(layoutDirection: dir), forChild: vc)
    }
}

/// Sets a direction on a view UIKit lays out and on everything inside it:
/// bars keep their own subviews' directions from when they were made.
func mirror(_ v: UIView, _ d: UISemanticContentAttribute) {
    v.semanticContentAttribute = d
    for s in v.subviews { mirror(s, d) }
}

/// 0xRRGGBBAA → UIColor; 0 means unset.
func color(_ c: UInt32) -> UIColor? {
    guard c != 0 else { return nil }
    return UIColor(red: CGFloat(c >> 24 & 0xff) / 255, green: CGFloat(c >> 16 & 0xff) / 255,
                   blue: CGFloat(c >> 8 & 0xff) / 255, alpha: CGFloat(c & 0xff) / 255)
}

/// A label that draws its text at the top of its frame, as Go's layout and
/// Android do (UILabel centres it vertically when the frame is taller).
private func gesturePhase(_ s: UIGestureRecognizer.State) -> UInt8? {
    switch s {
    case .began: return 0
    case .changed: return 1
    case .ended: return 2
    case .cancelled, .failed: return 3
    default: return nil
    }
}

/// Reports drags, measured in the window so a view that follows the finger
/// doesn't change them. A one-way drag only starts going that way.
final class NNPan: UIPanGestureRecognizer, UIGestureRecognizerDelegate {
    var axis: UInt8 = 1
    private let report: (UInt8, CGPoint, CGPoint) -> Void

    init(_ report: @escaping (UInt8, CGPoint, CGPoint) -> Void) {
        self.report = report
        super.init(target: nil, action: nil)
        addTarget(self, action: #selector(moved))
        delegate = self
    }

    func gestureRecognizerShouldBegin(_ g: UIGestureRecognizer) -> Bool {
        let v = velocity(in: view?.window)
        switch axis {
        case 2: return abs(v.x) > abs(v.y)
        case 3: return abs(v.y) > abs(v.x)
        default: return true
        }
    }

    @objc private func moved() {
        guard let phase = gesturePhase(state) else { return }
        report(phase, translation(in: view?.window), velocity(in: view?.window))
    }
}

/// Reports two-finger pinches.
final class NNPinch: UIPinchGestureRecognizer {
    private let report: (UInt8, Float) -> Void

    init(_ report: @escaping (UInt8, Float) -> Void) {
        self.report = report
        super.init(target: nil, action: nil)
        addTarget(self, action: #selector(moved))
    }

    @objc private func moved() {
        guard let phase = gesturePhase(state) else { return }
        report(phase, Float(scale))
    }
}

final class NNLabel: UILabel {
    /// Style.Padding: the text keeps this far inside the frame.
    var inset: UIEdgeInsets = .zero { didSet { if inset != oldValue { setNeedsDisplay() } } }

    override func textRect(forBounds bounds: CGRect, limitedToNumberOfLines n: Int) -> CGRect {
        super.textRect(forBounds: bounds.inset(by: inset), limitedToNumberOfLines: n)
    }

    override func drawText(in rect: CGRect) {
        let r = rect.inset(by: inset)
        let fit = super.textRect(forBounds: r, limitedToNumberOfLines: numberOfLines)
        // UILabel's textRect ignores a paragraph's minimum line height
        // (Style.LineHeight taller than the font's own): measure the text as
        // the renderer did, or only the first line fits and is cut off.
        var height = fit.height
        if let a = attributedText, a.length > 0 {
            let b = a.boundingRect(with: CGSize(width: r.width, height: .greatestFiniteMagnitude),
                                   options: [.usesLineFragmentOrigin, .usesFontLeading], context: nil)
            var bh = ceil(b.height)
            if let p = a.attribute(.paragraphStyle, at: 0, effectiveRange: nil) as? NSParagraphStyle, p.minimumLineHeight > 0 {
                bh = Renderer.wholeLines(b.height, p.minimumLineHeight)
            }
            height = max(height, bh)
        }
        super.drawText(in: CGRect(x: r.minX, y: r.minY, width: r.width, height: min(height, r.height)))
    }
}

/// A container that dims while pressed.
final class NNPressable: UIControl {
    var baseAlpha: CGFloat = 1 { didSet { alpha = isHighlighted ? baseAlpha * 0.6 : baseAlpha } }
    override var isHighlighted: Bool { didSet { alpha = isHighlighted ? baseAlpha * 0.6 : baseAlpha } }

    private(set) var reportsLongPress = false
    private var onLongPress: (() -> Void)?

    /// Reports long presses (and keeps a long press from also being a tap).
    func reportLongPress(_ f: @escaping () -> Void) {
        guard !reportsLongPress else { return }
        reportsLongPress = true
        onLongPress = f
        addGestureRecognizer(UILongPressGestureRecognizer(target: self, action: #selector(longPressed(_:))))
    }

    @objc private func longPressed(_ g: UILongPressGestureRecognizer) {
        guard g.state == .began else { return }
        cancelTracking(with: nil) // the touch is a long press now, not a tap
        isHighlighted = false
        onLongPress?()
    }
}

/// A text field with room around the text (the runtime measures inputs with
/// 10 pt of padding).
/// A text input: a UITextField, or a UITextView once Go asks for several
/// lines. Border, background and corners are on this view either way.
final class NNInput: UIView, UITextViewDelegate {
    private let pad: CGFloat = 10
    private let onChange: (String) -> Void
    var onSubmit: (() -> Void)?
    private var submits = false
    private var focusedOnce = false
    private lazy var field: UITextField = {
        let f = UITextField()
        f.addAction(UIAction { [weak self, weak f] _ in self?.onChange(f?.text ?? "") }, for: .editingChanged)
        // Return: send, keeping the keyboard up (a chat goes on); in a field
        // that doesn't submit, Return is done and puts the keyboard away.
        f.addAction(UIAction { [weak self, weak f] _ in
            if self?.submits == true { self?.onSubmit?() } else { f?.resignFirstResponder() }
        }, for: .primaryActionTriggered)
        return f
    }()
    private var area: UITextView?
    private let hint = UILabel() // the text view's placeholder
    private var multiline = false

    init(onChange: @escaping (String) -> Void) {
        self.onChange = onChange
        super.init(frame: .zero)
        addSubview(field)
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    var text: String {
        multiline ? area?.text ?? "" : field.text ?? ""
    }

    func apply(_ o: Render.Input) {
        if o.multiline != multiline { switchMode(o.multiline) }
        let font = Renderer.font(o.font), ink = color(o.color) ?? .label
        // The placeholder is the text's own colour, fainter: the system's grey
        // follows the phone's dark mode, and on an app drawn light it vanishes.
        let faint = color(o.color)?.withAlphaComponent(0.4) ?? .placeholderText
        if let area {
            if area.text != o.value { area.text = o.value }
            area.font = font
            area.textColor = ink
            hint.text = o.placeholder
            hint.font = font
            hint.textColor = faint
            hint.isHidden = !o.value.isEmpty
        } else {
            if field.text != o.value { field.text = o.value }
            field.attributedPlaceholder = o.placeholder.isEmpty ? nil
                : NSAttributedString(string: o.placeholder, attributes: [.foregroundColor: faint, .font: font])
            field.font = font
            field.textColor = ink
            field.isSecureTextEntry = o.secure
        }
        let type: UIKeyboardType
        switch o.keyboard {
        case .number: type = .decimalPad
        case .email: type = .emailAddress
        case .url: type = .URL
        default: type = .default
        }
        field.keyboardType = type
        area?.keyboardType = type
        let align: NSTextAlignment = o.rtl ? .right : .left
        let dir: UISemanticContentAttribute = o.rtl ? .forceRightToLeft : .forceLeftToRight
        for v in [field, area, hint] as [UIView?] { v?.semanticContentAttribute = dir }
        field.textAlignment = align
        area?.textAlignment = align
        hint.textAlignment = align
        submits = o.submit
        field.returnKeyType = o.submit ? .send : .done
        area?.returnKeyType = o.submit ? .send : .default
        if o.autoFocus && !focusedOnce {
            focusedOnce = true
            // Once on screen: focusing a view outside a window does nothing.
            DispatchQueue.main.async { [weak self] in
                guard let self, self.window != nil else { return }
                _ = (self.area as UIView?)?.becomeFirstResponder() ?? self.field.becomeFirstResponder()
            }
        }
    }

    /// Return in a text view that submits sends instead of breaking the line.
    func textView(_ t: UITextView, shouldChangeTextIn range: NSRange, replacementText s: String) -> Bool {
        if submits, s == "\n" { onSubmit?(); return false }
        return true
    }

    private func switchMode(_ multi: Bool) {
        multiline = multi
        if multi {
            field.removeFromSuperview()
            let a = UITextView()
            a.backgroundColor = .clear
            a.textContainerInset = UIEdgeInsets(top: pad, left: pad - 5, bottom: pad, right: pad - 5)
            a.delegate = self
            hint.textColor = .placeholderText
            hint.numberOfLines = 1
            addSubview(a)
            addSubview(hint)
            area = a
        } else {
            area?.removeFromSuperview()
            hint.removeFromSuperview()
            area = nil
            addSubview(field)
        }
        setNeedsLayout()
    }

    func textViewDidChange(_ t: UITextView) {
        hint.isHidden = !t.text.isEmpty
        onChange(t.text)
    }

    /// What the renderer's type(tag:text:) does: set the text and report it.
    func userTyped(_ s: String) {
        if let area {
            area.text = s
            textViewDidChange(area)
        } else {
            field.text = s
            field.sendActions(for: .editingChanged)
        }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        field.frame = bounds.insetBy(dx: pad, dy: 0)
        area?.frame = bounds
        hint.frame = CGRect(x: pad, y: pad, width: bounds.width - 2 * pad, height: hint.font.lineHeight)
    }
}

/// An image view that loads its picture from a URL, with a shared cache.
final class NNImageView: UIImageView {
    private static let cache = NSCache<NSString, UIImage>()
    /// Pictures on disk, by the server's own rules: 100 MB, shared by every image view.
    private static let session: URLSession = {
        let c = URLSessionConfiguration.default
        c.urlCache = URLCache(memoryCapacity: 0, diskCapacity: 100 << 20, directory: nil)
        return URLSession(configuration: c)
    }()
    private var url = ""

    /// The picture in data, decoded here, off the main thread. UIImage(data:)
    /// alone decodes on first draw — on the main thread, as a list scrolls.
    static func decoded(_ data: Data) -> UIImage? {
        guard let img = UIImage(data: data) else { return nil }
        return img.preparingForDisplay() ?? img
    }

    /// The picture at url if it's loaded; otherwise nil, and loaded fires
    /// (on the main thread) once it is. For canvases.
    static func picture(_ url: String, _ loaded: @escaping () -> Void) -> UIImage? {
        if let hit = cache.object(forKey: url as NSString) { return hit }
        guard let u = URL(string: url) else { return nil }
        session.dataTask(with: u) { data, _, _ in
            guard let data, let img = NNImageView.decoded(data) else { return }
            cache.setObject(img, forKey: url as NSString)
            DispatchQueue.main.async(execute: loaded)
        }.resume()
        return nil
    }

    func load(_ o: Render.Image) {
        switch o.fit {
        case .contain: contentMode = .scaleAspectFit
        case .stretch: contentMode = .scaleToFill
        default: contentMode = .scaleAspectFill
        }
        clipsToBounds = true
        guard o.url != url else { return }
        url = o.url
        image = nil
        if let hit = NNImageView.cache.object(forKey: o.url as NSString) {
            image = hit
            return
        }
        guard let u = URL(string: o.url) else { return }
        let show = { [weak self] (data: Data?) -> Bool in
            guard let data, let img = NNImageView.decoded(data) else { return false }
            NNImageView.cache.setObject(img, forKey: o.url as NSString)
            DispatchQueue.main.async {
                if self?.url == o.url { self?.image = img }
            }
            return true
        }
        NNImageView.session.dataTask(with: u) { data, _, _ in
            if show(data) { return }
            // No network: an old copy beats an empty box.
            let old = URLRequest(url: u, cachePolicy: .returnCacheDataDontLoad)
            NNImageView.session.dataTask(with: old) { data, _, _ in _ = show(data) }.resume()
        }.resume()
    }
}

/// Reports scrolling for scroll views that asked for it (Lists).
final class ScrollReporter: NSObject, UIScrollViewDelegate {
    private weak var renderer: Renderer?

    init(renderer: Renderer) { self.renderer = renderer }

    func scrollViewDidScroll(_ s: UIScrollView) {
        let o = s.contentOffset, b = s.bounds.size
        renderer?.send(.scrolled(Render.Scrolled(tag: UInt32(truncatingIfNeeded: s.tag), x: Float(o.x), y: Float(o.y),
                                                 w: Float(b.width), h: Float(b.height))))
    }
}

/// A navigation stack: a UINavigationController whose screens' content is
/// Go-rendered views. It animates when Go pushes or pops one screen, and
/// tells Go when the user goes back.
final class NNStackView: UIView, UINavigationControllerDelegate {
    let nav = UINavigationController()
    let stackTag: UInt32
    private weak var renderer: Renderer?
    private var depth = 0 // the depth Go last asked for
    private var dir = UISemanticContentAttribute.unspecified

    init(renderer: Renderer, tag: UInt32) {
        self.renderer = renderer
        stackTag = tag
        super.init(frame: .zero)
        nav.delegate = self
        nav.view.frame = bounds
        nav.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        addSubview(nav.view)
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window != nil, nav.parent == nil, let host = owningViewController(self) ?? renderer?.viewController {
            host.addChild(nav)
            nav.didMove(toParent: host)
            layOut(nav, rtl: dir == .forceRightToLeft) // before iOS 17 the trait goes through the parent
        }
    }

    /// Bar colors from the theme, and its direction.
    func style(_ c: Render.Chrome) {
        dir = semantic(c)
        nav.view.semanticContentAttribute = dir
        mirror(nav.navigationBar, dir)
        layOut(nav, rtl: c.rtl)
        guard c.bar != 0 else { return }
        let a = UINavigationBarAppearance()
        a.configureWithOpaqueBackground()
        a.backgroundColor = color(c.bar)
        a.shadowColor = color(c.border)
        if let t = color(c.barText) {
            a.titleTextAttributes = [.foregroundColor: t]
            a.largeTitleTextAttributes = [.foregroundColor: t]
        }
        let bar = nav.navigationBar
        bar.standardAppearance = a
        bar.scrollEdgeAppearance = a
        bar.compactAppearance = a
        bar.tintColor = color(c.accent)
    }

    func setScreens(_ controllers: [UIViewController]) {
        let current = nav.viewControllers
        depth = controllers.count
        let animated = window != nil
        if controllers.count == current.count + 1, Array(controllers.prefix(current.count)) == current {
            nav.pushViewController(controllers.last!, animated: animated)
        } else if controllers.count == current.count - 1, Array(current.prefix(controllers.count)) == controllers {
            nav.popViewController(animated: animated)
        } else if controllers != current {
            nav.setViewControllers(controllers, animated: false)
        }
    }

    func navigationController(_ n: UINavigationController, willShow vc: UIViewController, animated: Bool) {
        mirror(n.navigationBar, dir) // the bar makes a back button's views as it shows one
    }

    func navigationController(_ n: UINavigationController, didShow vc: UIViewController, animated: Bool) {
        // Fewer screens than Go asked for: the user went back.
        if n.viewControllers.count < depth {
            depth = n.viewControllers.count
            renderer?.send(.popped(Render.Popped(tag: stackTag, depth: UInt32(depth))))
        }
    }

    func reportSize(_ size: CGSize) {
        renderer?.send(.resized(Render.Resized(tag: stackTag, w: Float(size.width), h: Float(size.height))))
    }
}

/// One stack screen: its view sits below the navigation bar and holds the
/// screen's Go-rendered root view.
final class NNScreenController: UIViewController {
    private weak var renderer: Renderer?
    private weak var stack: NNStackView?
    private var reported = CGSize.zero

    init(renderer: Renderer) {
        self.renderer = renderer
        super.init(nibName: nil, bundle: nil)
        edgesForExtendedLayout = []
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .systemBackground
    }

    func holding(_ content: UIView, in stack: NNStackView) -> NNScreenController {
        self.stack = stack
        if content.superview !== view { view.addSubview(content) }
        return self
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        let size = view.bounds.size
        if size != reported, size.width > 0 {
            reported = size
            stack?.reportSize(size)
        }
    }
}

/// The view controller whose view contains v (for nesting stacks in tabs).
func owningViewController(_ v: UIView) -> UIViewController? {
    var r: UIResponder? = v.next
    while let x = r {
        if let vc = x as? UIViewController { return vc }
        r = x.next
    }
    return nil
}

/// A tab bar: a UITabBarController whose tabs' content is Go-rendered views.
/// It tells Go which tab the user picks and how much room tabs have.
final class NNTabsView: UIView, UITabBarControllerDelegate {
    let bar = UITabBarController()
    let tabsTag: UInt32
    private weak var renderer: Renderer?

    init(renderer: Renderer, tag: UInt32) {
        self.renderer = renderer
        tabsTag = tag
        super.init(frame: .zero)
        bar.delegate = self
        bar.view.frame = bounds
        bar.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        addSubview(bar.view)
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window != nil, bar.parent == nil, let host = owningViewController(self) ?? renderer?.viewController {
            host.addChild(bar)
            bar.didMove(toParent: host)
            layOut(bar, rtl: bar.tabBar.semanticContentAttribute == .forceRightToLeft)
        }
    }

    /// Tab bar colors from the theme, and its direction.
    func style(_ c: Render.Chrome) {
        bar.view.semanticContentAttribute = semantic(c)
        mirror(bar.tabBar, semantic(c))
        layOut(bar, rtl: c.rtl)
        guard c.bar != 0 else { return }
        let a = UITabBarAppearance()
        a.configureWithOpaqueBackground()
        a.backgroundColor = color(c.bar)
        a.shadowColor = color(c.border)
        for item in [a.stackedLayoutAppearance, a.inlineLayoutAppearance, a.compactInlineLayoutAppearance] {
            item.normal.iconColor = color(c.textMuted)
            item.normal.titleTextAttributes = [.foregroundColor: color(c.textMuted) ?? .gray]
            item.selected.iconColor = color(c.accent)
            item.selected.titleTextAttributes = [.foregroundColor: color(c.accent) ?? .systemBlue]
        }
        bar.tabBar.standardAppearance = a
        bar.tabBar.scrollEdgeAppearance = a
        bar.tabBar.tintColor = color(c.accent)
    }

    func setTabs(_ controllers: [UIViewController]) {
        if bar.viewControllers ?? [] != controllers {
            bar.setViewControllers(controllers, animated: false)
        }
    }

    func select(_ i: Int) {
        if i < (bar.viewControllers?.count ?? 0) { bar.selectedIndex = i }
    }

    func tabBarController(_ c: UITabBarController, didSelect vc: UIViewController) {
        renderer?.send(.selected(Render.Selected(tag: tabsTag, index: UInt32(c.selectedIndex))))
    }

    func reportSize(_ size: CGSize, bottom: CGFloat) {
        renderer?.send(.resized(Render.Resized(tag: tabsTag, w: Float(size.width), h: Float(size.height), bottom: Float(bottom))))
    }
}

/// One tab: its Go-rendered root view fills the screen, under the status bar
/// and the translucent tab bar, as UIKit expects; Go is told how much of the
/// bottom the bar covers. A stack inside stops above the bar by itself.
final class NNTabController: UIViewController {
    private weak var tabs: NNTabsView?
    private var reported = CGSize.zero, reportedBottom: CGFloat = -1

    func holding(_ content: UIView, in tabs: NNTabsView) -> NNTabController {
        self.tabs = tabs
        if content.superview !== view { view.addSubview(content) }
        return self
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .systemBackground
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        let size = view.bounds.size, bottom = view.safeAreaInsets.bottom
        if (size != reported || bottom != reportedBottom), size.width > 0 {
            reported = size
            reportedBottom = bottom
            tabs?.reportSize(size, bottom: bottom)
        }
    }
}

/// A modal: a page sheet holding a Go-rendered tree. Swiping it down tells Go;
/// Go dismissing it animates it away.
final class NNModalController: UIViewController, UIAdaptivePresentationControllerDelegate {
    private weak var renderer: Renderer?
    private let modalTag: UInt32
    private let content: UIView
    private var reported = CGSize.zero

    init(renderer: Renderer, tag: UInt32, content: UIView) {
        self.renderer = renderer
        modalTag = tag
        self.content = content
        super.init(nibName: nil, bundle: nil)
        modalPresentationStyle = .pageSheet
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.addSubview(content)
        presentationController?.delegate = self
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        let size = view.bounds.size
        if size != reported, size.width > 0 {
            reported = size
            renderer?.send(.resized(Render.Resized(tag: modalTag, w: Float(size.width), h: Float(size.height))))
        }
    }

    func presentationControllerDidDismiss(_ p: UIPresentationController) {
        renderer?.send(.dismissed(Render.Dismissed(tag: modalTag)))
    }

    /// Closes the sheet as the user would, and tells Go.
    func close() {
        dismiss(animated: true)
        renderer?.send(.dismissed(Render.Dismissed(tag: modalTag)))
    }
}
