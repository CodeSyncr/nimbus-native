package ui

import (
	"slices"
	"testing"

	"github.com/CodeSyncr/nimbus-native/ui/render"
)

type dirApp struct{}

func (dirApp) Render(c *Ctx) Component {
	return SafeArea(Style{Grow: 1},
		View(Style{Direction: Row, Height: Pt(40)},
			View(Style{Width: Pt(50)}).TestID("first"),
			View(Style{Width: Pt(30), Radius: 8, Corners: CornersLeft}).TestID("second")).TestID("row"),
		Text("Hello", Style{TextAlign: AlignStart, Padding: Edges{Left: 6}}).TestID("text"),
		View(Style{Direction: Row, Height: Pt(20), Dir: LTR},
			View(Style{Width: Pt(40)}).TestID("phone")),
		Icon("arrow-left", 24, 0).TestID("icon"))
}

func withDirection(t *testing.T, d Dir) {
	old := direction.Load()
	direction.Store(uint32(d))
	t.Cleanup(func() { direction.Store(old) })
}

func TestSetDirectionWhileRunning(t *testing.T) {
	withDirection(t, LTR)
	h := start(t, dirApp{})
	SetDirection(RTL)
	h.rt.drain()
	if f := h.frameOf("first"); f == nil || f.X != 270 {
		t.Fatalf("after SetDirection(RTL): first at %+v, want x 270", f)
	}
}

func lastOp[T render.Op](h *host, tag uint32) T {
	var zero T
	for i := len(h.commits) - 1; i >= 0; i-- {
		for _, o := range h.commits[i].Ops {
			if v, ok := o.(T); ok && (tag == 0 || opTag(o) == tag) {
				return v
			}
		}
	}
	return zero
}

func opTag(o render.Op) uint32 {
	switch v := o.(type) {
	case *render.Text:
		return v.Tag
	case *render.Box:
		return v.Tag
	}
	return 0
}

func TestRTLMirrors(t *testing.T) {
	withDirection(t, RTL)
	h := start(t, dirApp{}) // 320 wide
	h.send(&render.Viewport{W: 320, H: 480, SafeLeft: 44, Platform: "ios"})
	// The safe inset stays on the physical left; the row starts on the right.
	if f := h.frameOf("row"); f == nil || f.X != 44 || f.W != 276 {
		t.Fatalf("row at %+v, want x 44, w 276", f)
	}
	if f := h.frameOf("first"); f == nil || f.X != 276-50 {
		t.Fatalf("first at %+v, want x 226", f)
	}
	if f := h.frameOf("second"); f == nil || f.X != 276-80 {
		t.Fatalf("second at %+v, want x 196", f)
	}
	if b := lastOp[*render.Box](h, h.tagOf("second")); b == nil || b.Corners != uint8(CornersRight) {
		t.Fatalf("second's corners %+v, want the right ones", b)
	}
	if tx := lastOp[*render.Text](h, h.tagOf("text")); tx == nil || tx.Align != render.AlignEnd || tx.PadRight != 6 || tx.PadLeft != 0 {
		t.Fatalf("text %+v, want aligned and padded at the right", tx)
	}
	// An LTR subtree keeps its order, its row placed from the left edge.
	if f := h.frameOf("phone"); f == nil || f.X != 0 {
		t.Fatalf("phone at %+v, want x 0 inside its row", f)
	}
	if ch := lastOp[*render.Chrome](h, 0); ch == nil || !ch.RTL {
		t.Fatalf("chrome %+v, want RTL for the host", ch)
	}
	d := lastOp[*render.Draw](h, 0)
	if d == nil || !slices.Contains(d.Cmds, uint8(render.DrawScale)) {
		t.Fatalf("the back arrow isn't mirrored: %+v", d)
	}
}

func TestDirAutoFollowsThePhone(t *testing.T) {
	withDirection(t, DirAuto)
	h := start(t, dirApp{})
	if f := h.frameOf("first"); f == nil || f.X != 0 {
		t.Fatalf("an English phone: first at %+v, want x 0", f)
	}
	h.send(&render.Viewport{W: 320, H: 480, Platform: "ios", RTL: true})
	if f := h.frameOf("first"); f == nil || f.X != 270 {
		t.Fatalf("an Arabic phone: first at %+v, want x 270", f)
	}
}

func TestLTRByDefault(t *testing.T) {
	h := start(t, dirApp{})
	h.send(&render.Viewport{W: 320, H: 480, Platform: "ios", RTL: true})
	if f := h.frameOf("first"); f == nil || f.X != 0 {
		t.Fatalf("an app that didn't opt in mirrored: first at %+v", f)
	}
	if ch := lastOp[*render.Chrome](h, 0); ch != nil && ch.RTL {
		t.Fatal("chrome says RTL for an app that didn't opt in")
	}
}
