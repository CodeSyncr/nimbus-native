// Package ui is Nimbus Native's component layer: apps describe their screens
// as Go components, and the runtime keeps real native views (UIKit, Android
// Views) in step with them.
//
// Everything happens on one goroutine, the UI loop: host events, state
// updates, rendering, layout and effects. A render reconciles the new
// element tree against the one on screen, lays it out with the layout
// package, and sends the differences to the host as one render.Commit.
package ui

import (
	"context"
	"os"
	"reflect"
	"runtime/debug"
	"slices"
	"strconv"
	"sync"
	"time"

	"github.com/CodeSyncr/nimbus-native/bridge"
	"github.com/CodeSyncr/nimbus-native/layout"
	"github.com/CodeSyncr/nimbus-native/plugin"
	"github.com/CodeSyncr/nimbus-native/ui/render"
)

// Mount makes root the app's UI. Call it from init; the UI loop starts when
// the host starts the runtime.
func Mount(root Component) {
	rt := newRuntime(root)
	rt.send = func(b []byte) { bridge.Send(b) }
	rt.measure = func(m *render.MeasureText) render.TextSize {
		reply, err := bridge.CallHost(render.Encode(m))
		if err == nil {
			if r, err := render.Decode(reply); err == nil {
				if ts, ok := r.(*render.TextSize); ok {
					return *ts
				}
			}
		}
		logf("text measurement failed: %v", err)
		return render.TextSize{}
	}
	logf = bridge.Logf
	if f := os.Getenv("NIMBUS_DEV_STATE"); f != "" {
		rt.loadNav(f)
	}
	bridge.OnMessage(rt.receive)
	bridge.OnStart(rt.loop)
}

// Main is for the app's main function: func main() { ui.Main() }. On a device
// the host owns the process and main never runs; under `nimbus native dev`
// the app runs on the laptop and Main serves the device until it reloads.
func Main() { bridge.Main() }

type runtime struct {
	mu    sync.Mutex
	queue []func()
	wake  chan struct{}

	// Ports to the host; tests replace them.
	send    func([]byte)
	measure func(*render.MeasureText) render.TextSize

	// Owned by the UI loop.
	root         Component
	rootInst     *instance
	rootTag      uint32
	viewport     ViewportInfo
	haveViewport bool
	dirty        bool
	forceAll     bool // re-render every component (the viewport changed)
	nextTag      uint32
	byTag        map[uint32]*instance
	ops          []render.Op
	destroyed    []uint32
	effects      []*hookSlot
	sentChrome   render.Chrome // the theme the host last got
	queries      map[string]*queryEntry
	modals       []*modal // open modals, bottom first
	modalKey     int
	lists        map[*instance]bool // mounted Lists
	rechild      map[*instance]bool // Lists and Stacks whose children must render again
	toggled      map[*instance]bool // Switches the user flipped, to check against Go's answer
	seq          uint64
	measures     uint32

	pendingLink string // a link that arrived before the first render (links.go)

	// Stores (store.go).
	storesMu sync.Mutex
	stores   map[any]*storeState

	// Sessions (session.go).
	hostLayout func(tag uint32, s layout.Style)
	values     map[any]any
	closed     bool

	// ctx is the parent of the contexts hooks hand to app code; a web
	// session's carries its tab, for plugin calls, and ends when it closes.
	ctx    context.Context
	endCtx context.CancelFunc

	// Dev reloads (navstate.go).
	navFile            string
	navSaved           *navState
	navLast            string
	navTabs, navStacks int
}

func newRuntime(root Component) *runtime {
	ctx, end := context.WithCancel(context.Background())
	rt := &runtime{root: root, ctx: ctx, endCtx: end, wake: make(chan struct{}, 1), byTag: map[uint32]*instance{},
		lists: map[*instance]bool{}, rechild: map[*instance]bool{}, toggled: map[*instance]bool{}, queries: map[string]*queryEntry{},
		stores: map[any]*storeState{}}
	live.Store(rt, true)
	return rt
}

// live are the runtimes still running: the app's, or each web session's.
var live sync.Map

// do runs f on the UI loop. Safe from any goroutine, including the loop.
func (rt *runtime) do(f func()) {
	rt.mu.Lock()
	if rt.closed {
		rt.mu.Unlock()
		return
	}
	rt.queue = append(rt.queue, f)
	rt.mu.Unlock()
	select {
	case rt.wake <- struct{}{}:
	default:
	}
}

func (rt *runtime) loop() {
	for range rt.wake {
		rt.drain()
		if rt.closed {
			return
		}
	}
}

// drain runs queued work until none is left, then renders if anything
// changed: many state updates in a row cost one render.
func (rt *runtime) drain() {
	for {
		rt.mu.Lock()
		q := rt.queue
		rt.queue = nil
		rt.mu.Unlock()
		if len(q) == 0 {
			break
		}
		for _, f := range q {
			guard("update", f)
		}
	}
	if rt.closed {
		return
	}
	// A List measures its items after layout and may need another pass to
	// place them; a few passes always settle.
	for pass := 0; rt.dirty && rt.haveViewport && pass < 4; pass++ {
		rt.commit()
	}
}

// receive handles a message from the host (on the bridge's goroutine).
func (rt *runtime) receive(b []byte) {
	m, err := render.Decode(b)
	if err != nil {
		logf("ui: undecodable host message: %v", err)
		return
	}
	if r, ok := m.(*render.PluginResult); ok {
		plugin.Deliver(r) // straight to the waiting call, not through the UI loop
		return
	}
	if r, ok := m.(*render.BackgroundRun); ok {
		plugin.RunBackground(r.Name) // the app may have no screen to run a UI loop for
		return
	}
	rt.do(func() {
		switch m := m.(type) {
		case *render.Viewport:
			rt.viewport = ViewportInfo{W: m.W, H: m.H, Scale: m.Scale, SafeTop: m.SafeTop, SafeBottom: m.SafeBottom,
				SafeLeft: m.SafeLeft, SafeRight: m.SafeRight, Platform: m.Platform, Dark: m.Dark, Keyboard: m.Keyboard, RTL: m.RTL}
			rt.haveViewport, rt.dirty, rt.forceAll = true, true, true
		case *render.Press:
			if in := rt.byTag[m.Tag]; in != nil {
				if in.el.copies != "" {
					rt.copy(in.el.copies)
				}
				if in.el.onPress != nil {
					in.el.onPress()
				}
			}
		case *render.Submitted:
			if in := rt.byTag[m.Tag]; in != nil && in.el.onSubmit != nil {
				in.el.onSubmit()
			}
		case *render.Changed:
			if in := rt.byTag[m.Tag]; in != nil && in.el.onChange != nil {
				in.el.onChange(m.Text)
			}
		case *render.Scrolled:
			if in := rt.byTag[m.Tag]; in != nil {
				rt.scrolled(in, m)
			}
		case *render.Popped:
			if in := rt.byTag[m.Tag]; in != nil {
				rt.popped(in, int(m.Depth))
			}
		case *render.Selected:
			if in := rt.byTag[m.Tag]; in != nil {
				rt.selected(in, int(m.Index))
			}
		case *render.Resized:
			if in := rt.byTag[m.Tag]; in != nil && !rt.modalResized(in, m.W, m.H) {
				rt.resized(in, m.W, m.H, m.Bottom)
			}
		case *render.Dismissed:
			rt.dismissed(m.Tag)
		case *render.Reattach:
			rt.replay()
		case *render.Open:
			rt.openLink(m.URL)
		case *render.Slid:
			if in := rt.byTag[m.Tag]; in != nil {
				in.sent.slider.Value = m.Value // what the host shows
				if in.el.onSlide != nil {
					in.el.onSlide(m.Value)
				}
				rt.dirty = true
			}
		case *render.LongPressed:
			if in := rt.byTag[m.Tag]; in != nil && in.el.onLongPress != nil {
				in.el.onLongPress()
			}
		case *render.NativeEvent:
			if in := rt.byTag[m.Tag]; in != nil && in.el.onEvent != nil {
				in.el.onEvent(m.Name, m.Data)
			}
		case *render.Panned:
			if in := rt.byTag[m.Tag]; in != nil {
				p := Pan{Phase(m.Phase), m.X, m.Y, m.VX, m.VY}
				if in.el.onPan != nil {
					in.el.onPan(p)
				}
				if in.el.onSwipe != nil && p.Phase == Ended {
					if d := swipeOf(p); d != 0 {
						in.el.onSwipe(d)
					}
				}
			}
		case *render.Pinched:
			if in := rt.byTag[m.Tag]; in != nil && in.el.onPinch != nil {
				in.el.onPinch(Pinch{Phase(m.Phase), m.Scale})
			}
		case *render.Toggled:
			if in := rt.byTag[m.Tag]; in != nil {
				in.sent.toggle.On = m.On // what the host shows; Go's answer is diffed against it
				if in.el.onToggle != nil {
					in.el.onToggle(m.On)
				}
				rt.toggled[in] = true
				rt.dirty = true
			}
		case *render.Refresh:
			if in := rt.byTag[m.Tag]; in != nil {
				in.sent.scroll.Refreshing = true // the host is spinning until Go says otherwise
				if in.el.onRefresh != nil {
					in.el.onRefresh()
				}
				rt.dirty = true
			}
		}
	})
}

// instance is an element on screen: a component with its hooks, or a native
// view with its tag, layout node and the last props sent for it.
type instance struct {
	el        *Element
	parent    *instance
	unmounted bool
	dirty     bool // a component whose state changed since its last render

	// Component
	hooks []*hookSlot
	child *instance

	// Native view
	tag       uint32
	node      *layout.Node
	children  []*instance
	childTags []uint32
	sent      sentProps
	title     string // a stack screen's or tab's title, as last sent
	icon      string // a tab's icon, as last sent
	measured  map[measureKey]render.TextSize
	list      *listState  // for a List
	stack     *stackState // for a Stack
	tabs      *tabsState  // for Tabs
}

type sentProps struct {
	box    render.Box
	text   render.Text
	image  render.Image
	input  render.Input
	scroll render.Scroll
	spin   render.Spinner
	toggle render.Switch
	slider render.Slider
	draw   render.Draw
	native render.Native
	frame  render.Frame
}

type measureKey struct {
	w    float32
	mode layout.Mode
}

// perfLog is NIMBUS_PERF=1: a line per commit with what it cost, to find
// what re-renders too often or too much.
var perfLog = os.Getenv("NIMBUS_PERF") == "1"

// commit renders the whole tree and sends what changed.
func (rt *runtime) commit() {
	t0 := time.Now()
	rt.dirty, rt.measures = false, 0
	rt.chrome()
	rt.rootInst = rt.reconcile(rt.rootInst, C(overlayRoot{rt.root}), nil)
	rt.reconcileModals()
	rt.forceAll = false
	for in := range rt.rechild {
		if !in.unmounted {
			rt.children(in)
		}
		delete(rt.rechild, in)
	}
	// A flipped switch whose handler kept the old state goes back.
	for in := range rt.toggled {
		if !in.unmounted && in.sent.toggle.On != in.el.on {
			sw := in.sent.toggle
			sw.On = in.el.on
			in.sent.toggle = sw
			rt.op(&sw)
		}
		delete(rt.toggled, in)
	}
	c := &render.Commit{}
	host := hostRoot(rt.rootInst)
	// The app fills the root, under whatever overlays are open.
	if host != nil && len(host.children) > 0 {
		if app := hostRoot(host.children[0]); app != nil && app.node != nil && app.node.Style.Grow != 1 {
			app.node.Style.Grow = 1
			app.node.MarkDirty()
		}
	}
	if host != nil && host.tag != rt.rootTag {
		rt.rootTag, c.Root = host.tag, host.tag
	}
	t1 := time.Now()
	if host != nil && rt.hostLayout == nil {
		host.node.Calculate(rt.viewport.W, rt.viewport.H)
		if rt.measureLists() {
			rt.dirty = true // drain renders again with the measured heights
		}
		rt.emitFrames(host)
	}
	if rt.hostLayout == nil {
		rt.layoutModals()
	}
	t2 := time.Now()
	if len(rt.destroyed) > 0 {
		rt.ops = append(rt.ops, &render.Destroy{Tags: rt.destroyed})
		rt.destroyed = nil
	}
	rt.seq++
	c.Seq, c.Ops = rt.seq, rt.ops
	c.BuildNs, c.LayoutNs, c.Measures = uint64(t1.Sub(t0)), uint64(t2.Sub(t1)), rt.measures
	enc := render.Encode(c)
	if perfLog {
		bridge.Logf("[nimbus] commit %d: build %.1fms, layout %.1fms (%d measures), %d ops, %d bytes",
			c.Seq, float64(t1.Sub(t0).Microseconds())/1000, float64(t2.Sub(t1).Microseconds())/1000, rt.measures, len(c.Ops), len(enc))
	}
	rt.send(enc)
	rt.ops = rt.ops[:0]

	rt.saveNav()
	if rt.pendingLink != "" {
		link := rt.pendingLink
		rt.pendingLink = ""
		rt.do(func() { rt.openLink(link) })
	}

	effects := rt.effects
	rt.effects = nil
	for _, s := range effects {
		if s.pending {
			s.pending = false
			s.start(rt.ctx)
		}
	}
}

func (rt *runtime) op(o render.Op) { rt.ops = append(rt.ops, o) }

// reconcile makes old show el, reusing it when it is the same type.
func (rt *runtime) reconcile(old *instance, el *Element, parent *instance) *instance {
	switch {
	case el == nil:
		if old != nil {
			rt.unmount(old)
		}
		return nil
	case old == nil:
		return rt.mount(el, parent)
	case !el.sameType(old.el):
		rt.unmount(old)
		return rt.mount(el, parent)
	}
	rt.update(old, el)
	return old
}

func (rt *runtime) mount(el *Element, parent *instance) *instance {
	in := &instance{el: el, parent: parent}
	if el.comp != nil {
		in.child = rt.reconcile(nil, rt.renderComponent(in), in)
		return in
	}
	rt.nextTag++
	in.tag = rt.nextTag
	in.node = &layout.Node{}
	rt.byTag[in.tag] = in
	rt.op(&render.Create{Tag: in.tag, Kind: el.kind})
	switch el.kind {
	case render.KindText:
		in.node.Measure = rt.textMeasure(in)
	case render.KindInput:
		in.node.Measure = rt.inputMeasure(in)
	case render.KindSpinner:
		in.node.Measure = rt.spinnerMeasure
	case render.KindSwitch:
		in.node.Measure = rt.switchMeasure
	case render.KindSlider:
		in.node.Measure = rt.sliderMeasure
	}
	rt.props(in, true)
	rt.children(in)
	return in
}

func (rt *runtime) update(in *instance, el *Element) {
	if el.comp != nil {
		// Same props and no state change: what it rendered last time stands.
		skip := !rt.forceAll && !in.dirty && propsEqual(in.el.comp, el.comp)
		in.el = el
		if skip {
			rt.refresh(in.child) // components further down may have changed state
		} else {
			in.dirty = false
			in.child = rt.reconcile(in.child, rt.renderComponent(in), in)
		}
		return
	}
	in.el = el
	rt.props(in, false)
	rt.children(in)
}

// refresh walks a subtree whose elements are unchanged and re-renders the
// components in it whose state changed.
func (rt *runtime) refresh(in *instance) {
	if in == nil {
		return
	}
	if in.el.comp != nil {
		if in.dirty {
			in.dirty = false
			in.child = rt.reconcile(in.child, rt.renderComponent(in), in)
		} else {
			rt.refresh(in.child)
		}
		return
	}
	for _, c := range in.children {
		rt.refresh(c)
	}
	rt.syncChildren(in) // a re-rendered component may now show a different view
}

// children reconciles a native view's children: its elements, or for a
// List the window of items to show.
func (rt *runtime) children(in *instance) {
	switch {
	case in.el.list != nil:
		rt.reconcileList(in)
		return
	case in.el.stack != nil:
		rt.reconcileStack(in)
		return
	case in.el.tabs != nil:
		rt.reconcileTabs(in)
		return
	}
	rt.reconcileChildren(in, in.el.children)
}

func (rt *runtime) renderComponent(in *instance) (out *Element) {
	defer func() {
		if r := recover(); r != nil {
			logf("panic rendering %T: %v\n%s", in.el.comp, r, debug.Stack())
			out = nil
		}
	}()
	out = inheritWrapper(in.el, element(in.el.comp.Render(&Ctx{rt: rt, inst: in})))
	return out
}

// inheritWrapper gives what a component rendered the Element it was wrapped
// in: ui.C(Card{}).OnSwipe(f) swipes the card, and TestID and Label name it.
// What the component set itself stays.
func inheritWrapper(w, out *Element) *Element {
	gesture := w.onPan != nil || w.onSwipe != nil || w.onPinch != nil
	if out == nil || !gesture && w.testID == "" && w.label == "" && w.onLongPress == nil && w.href == "" && w.copies == "" {
		return out
	}
	cp := *out // the component may return a shared element
	if cp.testID == "" {
		cp.testID = w.testID
	}
	if cp.label == "" {
		cp.label = w.label
	}
	if cp.href == "" {
		cp.href = w.href
	}
	if cp.copies == "" {
		cp.copies = w.copies
	}
	if cp.onLongPress == nil {
		cp.onLongPress = w.onLongPress
	}
	if cp.onPinch == nil {
		cp.onPinch = w.onPinch
	}
	if cp.onSwipe == nil {
		cp.onSwipe = w.onSwipe
	}
	if cp.onPan == nil {
		cp.onPan = w.onPan
	}
	if cp.panAxis == 0 {
		cp.panAxis = w.panAxis
	}
	return &cp
}

// reconcileChildren matches new child elements to existing instances by key
// (or position), then tells the host the native child order if it changed.
func (rt *runtime) reconcileChildren(in *instance, els []*Element) {
	old := make(map[string]*instance, len(in.children))
	for i, c := range in.children {
		old[childKey(c.el, i)] = c
	}
	next := make([]*instance, 0, len(els))
	for i, el := range els {
		if el == nil {
			continue
		}
		k := childKey(el, i)
		if o := old[k]; o != nil && el.sameType(o.el) {
			delete(old, k)
			rt.update(o, el)
			next = append(next, o)
		} else {
			next = append(next, rt.mount(el, in))
		}
	}
	for _, o := range old {
		rt.unmount(o)
	}
	in.children = next
	rt.syncChildren(in)
}

// syncChildren tells the host (and the layout) a view's native children
// when they changed.
func (rt *runtime) syncChildren(in *instance) {
	tags := make([]uint32, 0, len(in.children))
	for _, c := range in.children {
		if h := hostRoot(c); h != nil {
			tags = append(tags, h.tag)
		}
	}
	if !equalTags(tags, in.childTags) {
		// Tags name instances one to one, so the layout children change
		// exactly when the tags do.
		nodes := make([]*layout.Node, 0, len(tags))
		for _, t := range tags {
			nodes = append(nodes, rt.byTag[t].node)
		}
		in.node.Children = nodes
		in.node.MarkDirty()
		in.childTags = tags
		rt.op(&render.Children{Tag: in.tag, Children: tags})
	}
}

// propsEqual reports whether two components have equal props. Components
// with props Go can't compare (slices, maps, funcs) always re-render.
func propsEqual(a, b Component) (eq bool) {
	t := reflect.TypeOf(a)
	if t != reflect.TypeOf(b) || !t.Comparable() {
		return false
	}
	defer func() {
		if recover() != nil {
			eq = false // an interface field holding something incomparable
		}
	}()
	return a == b
}

func childKey(el *Element, i int) string {
	if el.key != "" {
		return "k" + el.key
	}
	return "i" + strconv.Itoa(i)
}

func (rt *runtime) unmount(in *instance) {
	in.unmounted = true
	for _, s := range in.hooks {
		s.stop()
		s.pending = false
	}
	if in.child != nil {
		rt.unmount(in.child)
	}
	for _, c := range in.children {
		rt.unmount(c)
	}
	if in.tag != 0 {
		delete(rt.byTag, in.tag)
		rt.destroyed = append(rt.destroyed, in.tag)
	}
	delete(rt.lists, in)
	delete(rt.rechild, in)
}

// hostRoot is the native view an instance renders to.
func hostRoot(in *instance) *instance {
	for in != nil && in.tag == 0 {
		in = in.child
	}
	return in
}

// props sends whatever of el's look changed since the last commit.
func (rt *runtime) props(in *instance, first bool) {
	el, s := in.el, &in.el.style
	ls := s.layout()
	ls.Scroll = el.kind == render.KindScroll
	if ls != in.node.Style || (first && rt.hostLayout != nil) {
		in.node.Style = ls
		in.node.MarkDirty()
		if rt.hostLayout != nil {
			rt.hostLayout(in.tag, ls)
		}
	}
	if rt.hostLayout != nil && el.kind == render.KindScroll {
		rt.scroll(in, 0, 0) // the host sizes the content itself
	}

	rtl := rt.rtlOf(in)
	corners := s.Corners
	if rtl {
		corners = mirrorCorners(corners)
	}
	box := render.Box{Tag: in.tag, Background: uint32(s.Background), Radius: s.Radius, BorderWidth: s.BorderWidth,
		BorderColor: uint32(s.BorderColor), Opacity: s.opacity(), Clip: s.Clip, Label: el.label, TestID: el.testID, Href: el.href, Copy: el.copies,
		Transition: uint32(max(s.Transition, 0)), LongPress: el.onLongPress != nil, Blur: s.Blur, Corners: uint8(corners), Hidden: s.Hidden, Rotate: s.Rotate, Pan: el.panAxis, Pinch: el.onPinch != nil, Back: el.takesBack}
	if s.Scale != 0 && s.Scale != 1 {
		box.Scale = s.Scale
	}
	if g := s.Gradient; g != nil && len(g.Colors) > 0 {
		for _, c := range g.Colors {
			box.GradientColors = append(box.GradientColors, uint32(c))
		}
		box.GradientStops = g.Stops
		box.GradientRadial = g.Radial
		box.GradientX0, box.GradientY0, box.GradientX1, box.GradientY1 = g.From.X, g.From.Y, g.To.X, g.To.Y
	}
	if sh := s.Shadow; sh != nil && sh.Color != 0 {
		box.ShadowColor, box.ShadowRadius, box.ShadowX, box.ShadowY = uint32(sh.Color), sh.Radius, sh.X, sh.Y
	}
	if !boxEqual(box, in.sent.box) && !(first && boxEqual(box, render.Box{Tag: in.tag, Opacity: 1})) {
		rt.op(&box)
	}
	in.sent.box = box

	font := render.Font{Size: s.fontSize(), Weight: s.FontWeight, Family: s.FontFamily,
		Tracking: s.LetterSpacing, LineHeight: s.LineHeight, Tabular: s.TabularDigits}
	theme := rt.theme()
	textColor := s.Color
	if textColor == 0 {
		textColor = theme.Text
	}
	switch el.kind {
	case render.KindText:
		t := render.Text{Tag: in.tag, Text: el.text, Font: font, Color: uint32(textColor), Align: textAlign(s.TextAlign), Lines: s.Lines, MinScale: s.MinScale,
			PadLeft: s.Padding.Left, PadTop: s.Padding.Top, PadRight: s.Padding.Right, PadBottom: s.Padding.Bottom}
		if rtl { // start and end are on the other sides
			t.Align = 2 - t.Align
			t.PadLeft, t.PadRight = t.PadRight, t.PadLeft
		}
		for _, sp := range el.spans {
			t.Spans = append(t.Spans, spanOf(sp, font, textColor))
		}
		if first || !textEqual(t, in.sent.text) {
			if t.Text != in.sent.text.Text || t.Font != in.sent.text.Font || t.Lines != in.sent.text.Lines || !slices.Equal(t.Spans, in.sent.text.Spans) {
				in.measured = nil
				in.node.MarkDirty()
			}
			in.sent.text = t
			rt.op(&t)
		}
	case render.KindImage:
		img := render.Image{Tag: in.tag, URL: el.src, Fit: el.fit}
		if first || img != in.sent.image {
			in.sent.image = img
			rt.op(&img)
		}
	case render.KindInput:
		inp := render.Input{Tag: in.tag, Value: el.text, Placeholder: el.placeholder, Font: font,
			Color: uint32(textColor), Secure: el.secure, Keyboard: el.keyboard, Multiline: el.multiline,
			Submit: el.onSubmit != nil, AutoFocus: el.autoFocus, RTL: rtl}
		if first || inp != in.sent.input {
			if inp.Font != in.sent.input.Font || inp.Multiline != in.sent.input.Multiline {
				in.measured = nil
				in.node.MarkDirty()
			}
			in.sent.input = inp
			rt.op(&inp)
		}
	case render.KindSpinner:
		spin := s.Color
		if spin == 0 {
			spin = theme.Primary
		}
		sp := render.Spinner{Tag: in.tag, Color: uint32(spin)}
		if first || sp != in.sent.spin {
			in.sent.spin = sp
			rt.op(&sp)
		}
	case render.KindSwitch:
		tint := s.Color
		if tint == 0 {
			tint = theme.Primary
		}
		sw := render.Switch{Tag: in.tag, On: el.on, Enabled: el.onToggle != nil, Tint: uint32(tint)}
		if first || sw != in.sent.toggle {
			in.sent.toggle = sw
			rt.op(&sw)
		}
	case render.KindCanvas:
		if d := el.draw; d != nil {
			d.Tag = in.tag
			d.Strs = shadersFor(d.Strs, rt.viewport.Platform)
			old := in.sent.draw
			if first || d.W != old.W || d.H != old.H || d.Touch != old.Touch || !slices.Equal(d.Cmds, old.Cmds) ||
				!slices.Equal(d.Nums, old.Nums) || !slices.Equal(d.Colors, old.Colors) ||
				!slices.Equal(d.Strs, old.Strs) || !slices.Equal(d.Anims, old.Anims) {
				in.sent.draw = *d
				rt.op(d)
			}
		}
	case render.KindNative:
		if n := el.native; n != nil {
			n.Tag = in.tag
			if first || *n != in.sent.native {
				in.sent.native = *n
				rt.op(n)
			}
		}
	case render.KindSlider:
		tint := s.Color
		if tint == 0 {
			tint = theme.Primary
		}
		sl := render.Slider{Tag: in.tag, Value: el.value, Min: el.min, Max: el.max, Enabled: el.onSlide != nil, Tint: uint32(tint)}
		if first || sl != in.sent.slider {
			in.sent.slider = sl
			rt.op(&sl)
		}
	}
}

// emitFrames sends the frames (and scroll content sizes) layout changed.
func (rt *runtime) emitFrames(in *instance) {
	n := in.node
	f := render.Frame{Tag: in.tag, X: n.X, Y: n.Y, W: n.W, H: n.H}
	if f != in.sent.frame {
		in.sent.frame = f
		rt.op(&f)
	}
	if in.el.kind == render.KindScroll {
		rt.scroll(in, n.ContentW, n.ContentH)
	}
	for _, c := range in.children {
		if h := hostRoot(c); h != nil {
			rt.emitFrames(h)
		}
	}
}

// scroll sends a scroll view's settings and content size, if they changed.
func (rt *runtime) scroll(in *instance, w, h float32) {
	sc := render.Scroll{Tag: in.tag, W: w, H: h, Horizontal: in.el.horizontal, Report: in.el.list != nil || in.el.onScroll != nil,
		Refreshable: in.el.onRefresh != nil, Refreshing: in.el.onRefresh != nil && in.el.refreshing, StickToEnd: in.el.stickToEnd}
	if sc != in.sent.scroll {
		in.sent.scroll = sc
		rt.op(&sc)
	}
}

func (rt *runtime) textMeasure(in *instance) layout.MeasureFunc {
	return func(w float32, wm layout.Mode, h float32, hm layout.Mode) (float32, float32) {
		if wm == layout.Undefined {
			w = -1
		}
		key := measureKey{w, wm}
		if sz, ok := in.measured[key]; ok {
			return sz.W, sz.H
		}
		t := in.sent.text
		rt.measures++
		sz := rt.measure(&render.MeasureText{Text: t.Text, Font: t.Font, MaxWidth: w, Lines: t.Lines, Spans: t.Spans})
		if in.measured == nil {
			in.measured = map[measureKey]render.TextSize{}
		}
		in.measured[key] = sz
		return sz.W, sz.H
	}
}

// inputMeasure: one line of the input's font plus the platform's field
// padding; as wide as offered.
func (rt *runtime) inputMeasure(in *instance) layout.MeasureFunc {
	return func(w float32, wm layout.Mode, h float32, hm layout.Mode) (float32, float32) {
		key := measureKey{-2, 0}
		sz, ok := in.measured[key]
		if !ok {
			rt.measures++
			sz = rt.measure(&render.MeasureText{Text: "Ag", Font: in.sent.input.Font, MaxWidth: -1})
			if in.measured == nil {
				in.measured = map[measureKey]render.TextSize{}
			}
			in.measured[key] = sz
		}
		width := float32(160)
		if wm != layout.Undefined {
			width = w
		}
		if in.sent.input.Multiline {
			return width, 3*sz.H + 2*fieldPadding
		}
		return width, sz.H + 2*fieldPadding
	}
}

// sliderMeasure: as wide as offered (160 when free), the control's height.
func (rt *runtime) sliderMeasure(w float32, wm layout.Mode, h float32, hm layout.Mode) (float32, float32) {
	width := float32(160)
	if wm != layout.Undefined {
		width = w
	}
	return width, 32
}

// switchMeasure is the platform toggle's own size.
func (rt *runtime) switchMeasure(w float32, wm layout.Mode, h float32, hm layout.Mode) (float32, float32) {
	if rt.viewport.Platform == "android" {
		return 52, 32
	}
	return 51, 31
}

const fieldPadding = 10

func (rt *runtime) spinnerMeasure(w float32, wm layout.Mode, h float32, hm layout.Mode) (float32, float32) {
	if rt.viewport.Platform == "android" {
		return 32, 32
	}
	return 20, 20
}

func textAlign(a Align) render.Align {
	switch a {
	case AlignCenter:
		return render.AlignCenter
	case AlignEnd:
		return render.AlignEnd
	}
	return render.AlignStart
}

func equalTags(a, b []uint32) bool {
	if len(a) != len(b) {
		return false
	}
	for i := range a {
		if a[i] != b[i] {
			return false
		}
	}
	return true
}

func guard(what string, f func()) {
	defer func() {
		if r := recover(); r != nil {
			logf("panic in %s: %v\n%s", what, r, debug.Stack())
		}
	}()
	f()
}

// boxEqual reports whether two Box ops would look the same.
func boxEqual(a, b render.Box) bool {
	if !slices.Equal(a.GradientColors, b.GradientColors) || !slices.Equal(a.GradientStops, b.GradientStops) {
		return false
	}
	a.GradientColors, a.GradientStops, b.GradientColors, b.GradientStops = nil, nil, nil, nil
	return reflect.DeepEqual(a, b) // the rest are plain values
}

// spanOf is a Rich text's run as sent: its own look where it has one, the
// text's elsewhere.
func spanOf(sp Span, f render.Font, color Color) render.Span {
	s := sp.Style
	if s.FontFamily != "" {
		f.Family = s.FontFamily
	}
	if s.FontSize > 0 {
		f.Size = s.FontSize
	}
	if s.FontWeight > 0 {
		f.Weight = s.FontWeight
	}
	if s.LetterSpacing != 0 {
		f.Tracking = s.LetterSpacing
	}
	if s.TabularDigits {
		f.Tabular = true
	}
	if s.Color != 0 {
		color = s.Color
	}
	return render.Span{Text: sp.Text, Font: f, Color: uint32(color)}
}

// textEqual reports whether two Text ops would look the same.
func textEqual(a, b render.Text) bool {
	if !slices.Equal(a.Spans, b.Spans) {
		return false
	}
	a.Spans, b.Spans = nil, nil
	return reflect.DeepEqual(a, b) // the rest are plain values
}

// copy puts a Pressable's Copies text on the clipboard. A browser has
// already copied it, inside the tap.
func (rt *runtime) copy(text string) {
	if plugin.InBrowser(rt.ctx) {
		return
	}
	go func() {
		ctx, cancel := context.WithTimeout(rt.ctx, 5*time.Second)
		defer cancel()
		if _, err := plugin.CallJSON(ctx, "clipboard", "set", map[string]string{"text": text}); err != nil {
			logf("copying: %v", err)
		}
	}()
}
