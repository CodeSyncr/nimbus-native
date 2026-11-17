package ui

import (
	"sync/atomic"

	"github.com/CodeSyncr/nimbus-native/layout"
)

// direction is the app's Dir; SetDirection may change it from any goroutine.
var direction atomic.Uint32

func init() { direction.Store(uint32(LTR)) }

// SetDirection sets the app's reading direction. Apps start left to
// right; pass DirAuto once the app speaks a right-to-left language, so it
// mirrors when the phone's language reads that way, or RTL to always
// mirror. Call it from init, next to Mount, or later, when someone picks a
// language in the app: every screen renders again.
//
// Mirrored, rows run from the right, and Left and Right in styles mean
// start and end. Bars, back buttons, the back swipe, screen transitions
// and tab order mirror too. Canvas drawings, maps, videos, web views and
// 3D scenes don't.
//
//nimbus:param d LTR, RTL or DirAuto
func SetDirection(d Dir) {
	direction.Store(uint32(d))
	live.Range(func(k, _ any) bool {
		rt := k.(*runtime)
		rt.do(func() { rt.dirty, rt.forceAll = true, true })
		return true
	})
}

// UseRTL says whether the app is laid out right to left, for a component
// that places things by hand: a drag that should follow the finger, say.
// Components re-render when it changes.
func UseRTL(c *Ctx) bool { return c.rt.rtl() }

func (rt *runtime) rtl() bool {
	switch Dir(direction.Load()) {
	case RTL:
		return true
	case DirAuto:
		return rt.viewport.RTL
	}
	return false
}

// rootDir is the Dir of a root view: the overlay root, or a modal's.
func (rt *runtime) rootDir() Dir {
	if rt.rtl() {
		return RTL
	}
	return LTR
}

// rtlOf is the direction in has: the nearest Dir set on it or above it.
func (rt *runtime) rtlOf(in *instance) bool {
	for ; in != nil; in = in.parent {
		if in.el != nil && in.el.style.Dir != layout.DirInherit {
			return in.el.style.Dir == RTL
		}
	}
	return rt.rtl()
}

// mirrorCorners swaps the left and right corners in a Corners mask.
func mirrorCorners(c Corners) Corners {
	var out Corners
	swap := [][2]Corners{{CornerTopLeft, CornerTopRight}, {CornerTopRight, CornerTopLeft},
		{CornerBottomLeft, CornerBottomRight}, {CornerBottomRight, CornerBottomLeft}}
	for _, s := range swap {
		if c&s[0] != 0 {
			out |= s[1]
		}
	}
	return out
}
