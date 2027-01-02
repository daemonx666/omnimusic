package app

import (
	"fmt"
	"strings"
	"testing"
	"time"

	"github.com/nsgo-dev/nsgo/core"
	"github.com/nsgo-dev/nsgo/nsgotest"
)

func TestLyricsBrowsingKeepsItsPlaceUntilFollowingResumes(t *testing.T) {
	if nsgotest.Target() != "" {
		t.Skip("inspects the simulated list's scroll commands")
	}
	data, dir := sample(t, false)
	var lines strings.Builder
	for i := range 50 {
		fmt.Fprintf(&lines, "[00:%02d.00]Example line %02d\n", i, i)
	}
	data.Tracks[0].Lyrics = lines.String()
	data.Tracks[0].DurationMS = 60000
	view, a := render(t, data, dir, 390, 844, core.OSAndroid)
	view.Press("id:now")
	view.Press("id:show-lyrics")
	view.WaitFor("id:lyric-lines", time.Second)
	view.Advance(20 * time.Millisecond)
	view.DragScroll("id:lyric-lines", core.Point{Y: 600}, 0)
	view.WaitFor("id:follow-lyrics", time.Second)
	view.Settle()
	before := view.Find("id:lyric-lines").Offset.Y
	view.Post(func() { a.active.Set(24) })
	view.Advance(50 * time.Millisecond)
	if got := view.Find("id:lyric-lines").Offset.Y; got != before {
		t.Fatalf("playback moved the lyrics while browsing: %v -> %v", before, got)
	}
	view.Press("id:follow-lyrics")
	view.WaitForGone("id:follow-lyrics", time.Second)
	view.WaitUntil(time.Second, func() bool { return view.Find("id:lyric-lines").Offset.Y > before+100 })
	view.DragScroll("id:lyric-lines", core.Point{Y: 0}, 0)
	view.WaitFor("id:follow-lyrics", time.Second)
	view.Press("id:lyric-1")
	view.WaitForGone("id:follow-lyrics", time.Second)
	if pos, _ := a.player.Progress(); pos != 1000 {
		t.Fatalf("selecting a line did not seek: %d", pos)
	}
}

func TestPlayerLongTitleLeavesTransportAccessible(t *testing.T) {
	if nsgotest.Target() != "" {
		t.Skip("checks simulated layout at several viewport sizes")
	}
	for _, size := range [][2]pt{{320, 568}, {390, 844}, {1024, 680}} {
		t.Run(fmt.Sprint(size), func(t *testing.T) {
			data, dir := sample(t, false)
			data.Tracks[0].Title = strings.Repeat("A longer song title ", 5)
			view, _ := render(t, data, dir, size[0], size[1], core.OSAndroid)
			view.Press("id:now")
			title := view.Find("id:player-title")
			if title.MaxLines != 2 {
				t.Fatalf("title is limited to %d lines", title.MaxLines)
			}
			titleBounds, heart := title.Bounds(), view.Find("id:player-like").Bounds()
			if titleBounds.Origin.X+titleBounds.Size.Width > heart.Origin.X+1 {
				t.Fatal("long title overlaps the like control")
			}
			if size[0] < 760 {
				play := view.Find("id:play").Bounds()
				if play.Origin.Y < 0 || play.Origin.Y+play.Size.Height > size[1] {
					t.Fatal("long title pushes the playback control outside the viewport")
				}
			}
		})
	}
}
