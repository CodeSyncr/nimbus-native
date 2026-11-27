package ui

import "testing"

// With used to drop the box and text fields added after it was written:
// a base style's shadow or gradient vanished as soon as it was extended.
func TestStyleWithKeepsEveryField(t *testing.T) {
	g := LinearGradient(Point{0, 0}, Point{0, 1}, Hex("#000"), Hex("#fff"))
	sh := &Shadow{Color: Hex("#0004"), Radius: 8}
	base := Style{Gradient: g, Shadow: sh, LetterSpacing: -1, TabularDigits: true}

	got := base.With(Style{Background: Hex("#f00"), Scale: 0.9, Rotate: -12, Corners: CornersTop,
		Blur: BlurThin, LineHeight: 20, MinScale: 0.6})
	if got.Gradient != g || got.Shadow != sh || got.LetterSpacing != -1 || !got.TabularDigits {
		t.Fatalf("base fields lost: %+v", got)
	}
	if got.Scale != 0.9 || got.Rotate != -12 || got.Corners != CornersTop || got.Blur != BlurThin ||
		got.LineHeight != 20 || got.MinScale != 0.6 || got.Background != Hex("#f00") {
		t.Fatalf("overlay fields lost: %+v", got)
	}

	sh2 := &Shadow{Color: Hex("#0008")}
	if got := base.With(Style{Shadow: sh2}); got.Shadow != sh2 {
		t.Fatalf("overlay shadow should win")
	}
}

func TestHexShortAlpha(t *testing.T) {
	if got, want := Hex("#0004"), Hex("#00000044"); got != want {
		t.Fatalf("Hex(#0004) = %08x, want %08x", got, want)
	}
	if got, want := Hex("#f80"), Hex("#ff8800ff"); got != want {
		t.Fatalf("Hex(#f80) = %08x, want %08x", got, want)
	}
}
