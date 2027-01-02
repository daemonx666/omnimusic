package playback

import (
	"math"
	"strings"
	"testing"
	"time"

	"github.com/daemonx666/omnimusic/internal/library"
	"github.com/nsgo-dev/nsgo/core"
	"github.com/nsgo-dev/nsgo/nsgotest"
)

// These fixtures name fictional files only. nsgotest models decoder events from
// durations, without reading, fetching or synthesizing any musical material.
var fictionalTracks = []library.Track{
	{ID: "a", Path: "/fictional/alpha.m4a", Title: "Fixture Alpha", Artist: "Test Artist", Album: "Test Album", DurationMS: 2000, Cover: "/fictional/cover.png"},
	{ID: "b", Path: "/fictional/beta.mp3", Title: "Fixture Beta", DurationMS: 3000},
	{ID: "c", Path: "/fictional/gamma.wav", Title: "Fixture Gamma", DurationMS: 4000},
}

type playerFixture struct {
	app               *nsgotest.App
	player            *Player
	changes, progress int
}

func fixture(t *testing.T) *playerFixture {
	t.Helper()
	f := &playerFixture{}
	f.app = nsgotest.Start(t, func(cx *core.Scope) core.Node {
		f.player = New(cx, func() { f.changes++ }, func() { f.progress++ })
		return core.View{}
	}, nsgotest.Environment(core.Environment{Audio: true, NowPlaying: true, OS: core.OSMacOS}), func(app *nsgotest.App) {
		app.AudioDurations = map[string]time.Duration{}
		for _, tr := range fictionalTracks {
			app.AudioDurations[tr.Path] = time.Duration(tr.DurationMS) * time.Millisecond
		}
	})
	return f
}

func TestRestorePreloadsSeeksAndNeverAutoplays(t *testing.T) {
	f := fixture(t)
	f.player.Restore(fictionalTracks, 1, 1250)
	if s := f.player.Snapshot(); s.Playing || !s.Loading || s.Index != 1 {
		t.Fatalf("pending restore: %+v", s)
	}
	f.app.Settle()
	s := f.player.Snapshot()
	if s.Playing || s.Loading || s.PositionMS != 1250 || s.DurationMS != 3000 {
		t.Fatalf("restored: %+v", s)
	}
	if len(f.app.Players) != 1 || f.app.Players[0].Playing {
		t.Fatal("restore started playback")
	}
	if f.app.Players[0].Session != core.AudioSessionPlayback {
		t.Fatal("music did not request the playback audio session")
	}
	f.app.Advance(500 * time.Millisecond)
	if pos, _ := f.player.Progress(); pos != 1250 {
		t.Fatalf("paused progress moved to %d", pos)
	}
	f.player.Play()
	if f.player.Snapshot().Playing {
		t.Fatal("claimed playing before the decoder acknowledged Play")
	}
	f.app.Settle()
	if !f.player.Snapshot().Playing {
		t.Fatal("Play was not acknowledged")
	}
}

func TestProgressDoesNotInvalidateWholePlayer(t *testing.T) {
	f := fixture(t)
	f.player.Replace(fictionalTracks, 0)
	f.app.Settle()
	changes, progress := f.changes, f.progress
	f.app.Advance(500 * time.Millisecond)
	if f.changes != changes {
		t.Fatalf("progress emitted %d structural changes", f.changes-changes)
	}
	if f.progress <= progress {
		t.Fatal("no progress notification")
	}
	if pos, dur := f.player.Progress(); pos != 500 || dur != 2000 {
		t.Fatalf("progress %d/%d", pos, dur)
	}
	f.player.Pause()
	f.app.Settle()
	if s := f.player.Snapshot(); s.Playing || s.Loading {
		t.Fatalf("pause: %+v", s)
	}
}

func TestSourceReplacementInvalidatesQueuedCallbacks(t *testing.T) {
	f := fixture(t)
	f.player.Replace(fictionalTracks, 0)
	oldGeneration := f.player.generation
	f.player.PlayAt(2)
	if f.player.valid(oldGeneration) {
		t.Fatal("old source callbacks remain valid")
	}
	f.app.Settle()
	s := f.player.Snapshot()
	if s.Index != 2 || s.DurationMS != 4000 || !s.Playing || s.Error != "" {
		t.Fatalf("replacement: %+v", s)
	}
	if len(f.app.Players) != 2 || !f.app.Players[0].Closed || !f.app.Players[1].Playing {
		t.Fatal("source switch did not release the old decoder")
	}
}

func TestPauseWhileLoadingAndRapidToggleRespectLatestIntent(t *testing.T) {
	f := fixture(t)
	f.player.Replace(fictionalTracks, 0)
	f.player.Pause()
	f.app.Settle()
	if s := f.player.Snapshot(); s.Playing || s.Loading {
		t.Fatalf("pause during loading: %+v", s)
	}
	f.player.Play()
	f.app.Settle()
	f.player.Toggle()
	f.player.Toggle()
	f.app.Settle()
	if !f.player.Snapshot().Playing {
		t.Fatal("stale pause overrode a later play")
	}
}

func TestNormalEndsButManualNextWraps(t *testing.T) {
	f := fixture(t)
	f.player.Replace(fictionalTracks[:2], 0)
	f.app.Settle()
	f.app.Advance(2100 * time.Millisecond)
	if s := f.player.Snapshot(); s.Index != 1 || !s.Playing {
		t.Fatalf("first natural boundary: %+v", s)
	}
	f.app.Advance(3100 * time.Millisecond)
	if s := f.player.Snapshot(); s.Index != 1 || s.Playing || s.Loading || s.PositionMS != 3000 {
		t.Fatalf("queue end: %+v", s)
	}
	f.player.Next()
	f.app.Settle()
	if s := f.player.Snapshot(); s.Index != 0 || !s.Playing {
		t.Fatalf("manual next: %+v", s)
	}
}

func TestRepeatAndSingleRepeatModes(t *testing.T) {
	t.Run("queue repeat", func(t *testing.T) {
		f := fixture(t)
		f.player.SetMode("repeat")
		f.player.Replace(fictionalTracks[:2], 1)
		f.app.Settle()
		f.app.Advance(3100 * time.Millisecond)
		if s := f.player.Snapshot(); s.Index != 0 || !s.Playing {
			t.Fatalf("repeat: %+v", s)
		}
	})
	t.Run("native single repeat", func(t *testing.T) {
		f := fixture(t)
		f.player.SetMode("one")
		f.player.Replace(fictionalTracks, 0)
		f.app.Settle()
		f.app.Advance(4500 * time.Millisecond)
		if s := f.player.Snapshot(); s.Index != 0 || !s.Playing || s.PositionMS >= 2000 {
			t.Fatalf("single repeat: %+v", s)
		}
		if len(f.app.Players) != 1 || !f.app.Players[0].Loop {
			t.Fatal("single repeat reopened the decoder")
		}
		f.player.Next()
		f.app.Settle()
		if f.player.Snapshot().Index != 1 {
			t.Fatal("manual next was blocked by single repeat")
		}
	})
}

func TestShuffleVisitsOccurrencesAndPreviousUsesHistory(t *testing.T) {
	f := fixture(t)
	// Equal library IDs still represent two independent queue occurrences.
	tracks := []library.Track{fictionalTracks[0], fictionalTracks[0], fictionalTracks[1]}
	f.player.SetMode("shuffle")
	f.player.Replace(tracks, 0)
	f.app.Settle()
	seen := map[int]bool{0: true}
	for range 2 {
		previous := f.player.Snapshot().Index
		f.player.Next()
		f.app.Settle()
		index := f.player.Snapshot().Index
		if seen[index] {
			t.Fatalf("shuffle repeated queue entry %d before exhausting bag", index)
		}
		seen[index] = true
		f.player.Previous()
		f.app.Settle()
		if f.player.Snapshot().Index != previous {
			t.Fatal("shuffle previous did not return to actual history")
		}
		f.player.Next()
		f.app.Settle()
		if f.player.Snapshot().Index != index {
			t.Fatal("shuffle forward history was lost")
		}
	}
}

func TestInsertNextOverridesShuffleAndRemovalKeepsIdentity(t *testing.T) {
	f := fixture(t)
	f.player.SetMode("shuffle")
	f.player.Replace(fictionalTracks[:2], 1)
	f.app.Settle()
	f.player.InsertNext(fictionalTracks[2])
	f.player.Next()
	f.app.Settle()
	if tr, _ := f.player.Current(); tr.ID != "c" {
		t.Fatal("insert-next was ignored in shuffle")
	}
	decoder := f.player.native
	f.player.Remove(0)
	f.app.Settle()
	if tr, _ := f.player.Current(); tr.ID != "c" || f.player.native != decoder {
		t.Fatal("removing an earlier entry interrupted the current decoder")
	}
	f.player.Remove(f.player.Snapshot().Index)
	f.app.Settle()
	if tr, _ := f.player.Current(); tr.ID != "b" || !f.player.Snapshot().Playing {
		t.Fatal("removing playing entry failed to select its replacement")
	}
	f.player.Remove(0)
	f.app.Settle()
	if s := f.player.Snapshot(); len(s.Queue) != 0 || s.Index != -1 || s.Playing {
		t.Fatalf("remove final: %+v", s)
	}
	if f.app.NowPlaying() != nil {
		t.Fatal("empty queue left system controls published")
	}
}

func TestRemoveCurrentPausedEntryDoesNotAutoplay(t *testing.T) {
	f := fixture(t)
	f.player.Restore(fictionalTracks, 1, 400)
	f.app.Settle()
	f.player.Remove(1)
	f.app.Settle()
	if s := f.player.Snapshot(); s.Index != 1 || s.Playing || s.PositionMS != 0 || s.Queue[1].ID != "c" {
		t.Fatalf("paused remove: %+v", s)
	}
}

func TestVolumeZeroRateAndSeekAreAppliedToNativePlayer(t *testing.T) {
	f := fixture(t)
	f.player.SetVolume(0)
	f.player.SetRate(1.5)
	f.player.Replace(fictionalTracks, 0)
	f.app.Settle()
	if native := f.app.Players[0]; native.Volume != 0 || native.Rate != 1.5 {
		t.Fatalf("native controls: volume=%v rate=%v", native.Volume, native.Rate)
	}
	f.player.SetVolume(.3)
	f.player.SetRate(8)
	f.player.Seek(9000)
	f.app.Settle()
	if native := f.app.Players[0]; native.Volume != .3 || native.Rate != 2 || native.Position != 2*time.Second {
		t.Fatalf("native clamp: %+v", native)
	}
	f.player.SetVolume(math.NaN())
	f.player.SetRate(math.NaN())
	if s := f.player.Snapshot(); s.Volume != .3 || s.Rate != 2 {
		t.Fatalf("NaN changed controls: %+v", s)
	}
	f.player.Seek(-99)
	f.app.Settle()
	if pos, _ := f.player.Progress(); pos != 0 {
		t.Fatalf("negative seek: %d", pos)
	}
}

func TestSystemMediaCommandsAndMetadata(t *testing.T) {
	f := fixture(t)
	f.player.Replace(fictionalTracks, 0)
	f.app.Settle()
	info := f.app.NowPlaying()
	if info == nil || info.Title != fictionalTracks[0].Title || info.Artist != fictionalTracks[0].Artist || info.Album != fictionalTracks[0].Album || info.Rate != 1 || info.Duration != 2*time.Second {
		t.Fatalf("metadata: %+v", info)
	}
	if info.Artwork == nil || info.Artwork.URI != fictionalTracks[0].Cover {
		t.Fatalf("artwork: %+v", info.Artwork)
	}
	f.app.MediaCommand(core.MediaCommand{Kind: core.MediaPause})
	if f.player.Snapshot().Playing || f.app.NowPlaying().Rate != 0 {
		t.Fatal("system pause did not reach decoder/publication")
	}
	f.app.MediaCommand(core.MediaCommand{Kind: core.MediaSeek, Position: 700 * time.Millisecond})
	if pos, _ := f.player.Progress(); pos != 700 {
		t.Fatalf("system seek %d", pos)
	}
	f.app.MediaCommand(core.MediaCommand{Kind: core.MediaPlay})
	if !f.player.Snapshot().Playing {
		t.Fatal("system play failed")
	}
	f.app.MediaCommand(core.MediaCommand{Kind: core.MediaNext})
	if f.player.Snapshot().Index != 1 {
		t.Fatal("system next failed")
	}
	f.app.MediaCommand(core.MediaCommand{Kind: core.MediaPrevious})
	if f.player.Snapshot().Index != 0 {
		t.Fatal("system previous failed")
	}
	f.app.MediaCommand(core.MediaCommand{Kind: core.MediaStop})
	if s := f.player.Snapshot(); s.Playing || s.PositionMS != 0 || len(s.Queue) != 3 {
		t.Fatalf("system stop: %+v", s)
	}
}

func TestInterruptionResumesOnlyWhenRecommendedAndNoUserPause(t *testing.T) {
	for _, tc := range []struct {
		name                              string
		recommend, userPause, wantPlaying bool
	}{
		{"recommended", true, false, true}, {"not recommended", false, false, false}, {"user paused", true, true, false},
	} {
		t.Run(tc.name, func(t *testing.T) {
			f := fixture(t)
			f.player.Replace(fictionalTracks, 0)
			f.app.Settle()
			f.app.InterruptAudio(core.AudioInterruption{Kind: core.AudioInterruptionBegan})
			if f.player.Snapshot().Playing {
				t.Fatal("interruption did not pause")
			}
			if tc.userPause {
				f.player.Pause()
				f.app.Settle()
			}
			f.app.InterruptAudio(core.AudioInterruption{Kind: core.AudioInterruptionEnded, ShouldResume: tc.recommend})
			if got := f.player.Snapshot().Playing; got != tc.wantPlaying {
				t.Fatalf("playing %v want %v", got, tc.wantPlaying)
			}
		})
	}
}

func TestLostRoutePausesAndDoesNotResumeOnNewDevice(t *testing.T) {
	f := fixture(t)
	f.player.Replace(fictionalTracks, 0)
	f.app.Settle()
	f.app.ChangeAudioRoute(core.AudioRouteDeviceUnavailable)
	if f.player.Snapshot().Playing {
		t.Fatal("unplugging did not pause")
	}
	f.app.ChangeAudioRoute(core.AudioRouteNewDevice)
	if f.player.Snapshot().Playing {
		t.Fatal("new device unexpectedly resumed playback")
	}
}

func TestDecoderErrorsRemainVisibleAndCanBeRetried(t *testing.T) {
	f := fixture(t)
	missing := library.Track{ID: "missing", Path: "/fictional/missing.mp3", Title: "Missing fixture"}
	f.player.Replace([]library.Track{missing, fictionalTracks[0]}, 0)
	f.app.Settle()
	s := f.player.Snapshot()
	if s.Playing || s.Loading || s.Error == "" || !strings.Contains(s.Error, "Missing fixture") || !strings.Contains(s.Error, "no audio") || s.Index != 0 {
		t.Fatalf("decode failure: %+v", s)
	}
	f.app.AudioDurations[missing.Path] = time.Second
	f.player.Play()
	f.app.Settle()
	if s := f.player.Snapshot(); !s.Playing || s.Error != "" {
		t.Fatalf("retry: %+v", s)
	}
}

func TestUpdateRefreshesDuplicatesAndReopensChangedCurrentPath(t *testing.T) {
	f := fixture(t)
	f.player.Replace([]library.Track{fictionalTracks[0], fictionalTracks[0]}, 0)
	f.app.Settle()
	f.app.Advance(500 * time.Millisecond)
	tr := fictionalTracks[0]
	tr.Title = "Updated fixture"
	before := f.player.native
	f.player.Update(tr)
	f.app.Settle()
	if f.player.native != before || f.player.Snapshot().Queue[1].Title != tr.Title || f.app.NowPlaying().Title != tr.Title {
		t.Fatal("metadata update restarted the decoder or missed a duplicate")
	}
	tr.Path = fictionalTracks[2].Path
	f.player.Update(tr)
	f.app.Settle()
	if s := f.player.Snapshot(); f.player.native == before || !s.Playing || s.PositionMS != 500 || s.DurationMS != 4000 {
		t.Fatalf("path update: %+v", s)
	}
}

func TestSnapshotIsolationEmptyAppendAndClose(t *testing.T) {
	f := fixture(t)
	f.player.Restore(nil, 50, 99)
	f.app.Settle()
	if s := f.player.Snapshot(); s.Index != -1 || s.Loading || s.Playing {
		t.Fatalf("empty: %+v", s)
	}
	f.player.Append(fictionalTracks[0])
	f.app.Settle()
	if s := f.player.Snapshot(); s.Index != 0 || s.Playing {
		t.Fatalf("append to empty: %+v", s)
	}
	snapshot := f.player.Snapshot()
	snapshot.Queue[0].Title = "Corrupted"
	if tr, _ := f.player.Current(); tr.Title == "Corrupted" {
		t.Fatal("snapshot aliases controller queue")
	}
	f.player.Close()
	changes, progress := f.changes, f.progress
	f.player.Close()
	f.player.Play()
	f.player.Replace(fictionalTracks, 0)
	f.player.Clear()
	f.app.Settle()
	if f.changes != changes || f.progress != progress || f.app.NowPlaying() != nil || !f.app.Players[0].Closed {
		t.Fatal("closed controller emitted callbacks or retained native resources")
	}
}

func cueTrack(start, end int) library.Track {
	tr := fictionalTracks[2]
	tr.ID = "cue-fixture"
	tr.CueStartMS, tr.CueEndMS = start, end
	tr.DurationMS = end - start
	return tr
}

func TestCUERestoreSeekAndNowPlayingUseRelativeClock(t *testing.T) {
	f := fixture(t)
	f.player.Restore([]library.Track{cueTrack(1000, 3000)}, 0, 500)
	f.app.Settle()
	if s := f.player.Snapshot(); s.PositionMS != 500 || s.DurationMS != 2000 || s.Playing {
		t.Fatalf("cue restore %+v", s)
	}
	if native := f.app.Players[0]; native.Position != 1500*time.Millisecond || native.LoopStart != time.Second || native.LoopEnd != 3*time.Second {
		t.Fatalf("cue native %+v", native)
	}
	if info := f.app.NowPlaying(); info.Position != 500*time.Millisecond || info.Duration != 2*time.Second {
		t.Fatalf("cue system clock %+v", info)
	}
	f.player.Seek(9000)
	f.app.Settle()
	if pos, _ := f.player.Progress(); pos != 2000 || f.app.Players[0].Position != 3*time.Second {
		t.Fatal("cue seek escaped segment")
	}
	f.app.MediaCommand(core.MediaCommand{Kind: core.MediaSeek, Position: 250 * time.Millisecond})
	if pos, _ := f.player.Progress(); pos != 250 || f.app.Players[0].Position != 1250*time.Millisecond {
		t.Fatal("cue system seek mapped to wrong absolute clock")
	}
}

func TestCUEBoundaryAdvancesSameFileAndStopsAtLastSegment(t *testing.T) {
	f := fixture(t)
	first, second := cueTrack(1000, 2000), cueTrack(2000, 3000)
	second.ID = "cue-fixture-second"
	f.player.Replace([]library.Track{first, second}, 0)
	f.app.Settle()
	f.app.Advance(1100 * time.Millisecond)
	if s := f.player.Snapshot(); s.Index != 1 || !s.Playing || s.DurationMS != 1000 || s.PositionMS < 0 || s.PositionMS > 150 {
		t.Fatalf("cue handoff %+v", s)
	}
	if native := f.app.Players[len(f.app.Players)-1]; native.Position < 2*time.Second || native.Position > 2150*time.Millisecond {
		t.Fatalf("next cue starts at %v", native.Position)
	}
	f.app.Advance(1100 * time.Millisecond)
	if s := f.player.Snapshot(); s.Index != 1 || s.Playing || s.PositionMS != 1000 {
		t.Fatalf("last cue did not stop %+v", s)
	}
	f.player.Play()
	f.app.Settle()
	if s := f.player.Snapshot(); !s.Playing || s.PositionMS != 0 {
		t.Fatalf("cue restart %+v", s)
	}
	if native := f.app.Players[len(f.app.Players)-1]; native.Position != 2*time.Second {
		t.Fatal("restarting cue jumped to the beginning of its file")
	}
}

func TestCUESingleRepeatLoopsOnlyTheSegment(t *testing.T) {
	f := fixture(t)
	f.player.SetMode("one")
	f.player.Replace([]library.Track{cueTrack(1000, 2000)}, 0)
	f.app.Settle()
	f.app.Advance(2500 * time.Millisecond)
	if s := f.player.Snapshot(); !s.Playing || s.PositionMS < 0 || s.PositionMS >= 1000 || s.DurationMS != 1000 {
		t.Fatalf("cue loop %+v", s)
	}
	if len(f.app.Players) != 1 || !f.app.Players[0].Loop || f.app.Players[0].Position < time.Second || f.app.Players[0].Position >= 2*time.Second {
		t.Fatal("native loop escaped cue interval")
	}
}

func TestCUEOpenEndedSegmentUsesRemainingNativeDuration(t *testing.T) {
	f := fixture(t)
	f.player.Restore([]library.Track{cueTrack(2500, 0)}, 0, 300)
	f.app.Settle()
	if s := f.player.Snapshot(); s.DurationMS != 1500 || s.PositionMS != 300 {
		t.Fatalf("open ended cue %+v", s)
	}
	f.player.Seek(9000)
	f.app.Settle()
	if pos, _ := f.player.Progress(); pos != 1500 {
		t.Fatalf("open ended clamp %d", pos)
	}
}

func TestUpdateManyRefreshesAllDuplicatesWithOneNotification(t *testing.T) {
	f := fixture(t)
	f.player.Replace([]library.Track{fictionalTracks[0], fictionalTracks[1], fictionalTracks[0], fictionalTracks[2], fictionalTracks[1]}, 0)
	f.app.Settle()
	f.app.Advance(500 * time.Millisecond)
	before, generation := f.player.native, f.player.generation
	entryIDs := append([]uint64(nil), f.player.ids...)
	changes, progress := f.changes, f.progress
	first, second := fictionalTracks[0], fictionalTracks[1]
	first.Title, first.Cover = "Updated first fixture", "/fictional/updated-cover.png"
	second.Title, second.Lyrics = "Updated second fixture", "[00:00.00]Invented fixture text"
	// A changed non-current path must not reopen the current decoder.
	second.Path = fictionalTracks[2].Path
	f.player.UpdateMany(map[string]library.Track{first.ID: first, second.ID: second})
	if f.changes != changes+1 || f.progress != progress {
		t.Fatalf("batch notifications: change=%d progress=%d", f.changes-changes, f.progress-progress)
	}
	f.app.Settle()
	if f.changes != changes+1 || f.player.native != before || f.player.generation != generation {
		t.Fatal("metadata batch reopened the decoder or emitted extra state changes")
	}
	s := f.player.Snapshot()
	for _, index := range []int{0, 2} {
		if s.Queue[index] != first {
			t.Fatalf("first duplicate %d was not updated: %+v", index, s.Queue[index])
		}
	}
	for _, index := range []int{1, 4} {
		if s.Queue[index] != second {
			t.Fatalf("second duplicate %d was not updated: %+v", index, s.Queue[index])
		}
	}
	if s.Queue[3] != fictionalTracks[2] || s.Index != 0 || s.PositionMS != 500 || !s.Playing {
		t.Fatalf("batch changed unaffected playback: %+v", s)
	}
	for i, id := range entryIDs {
		if f.player.ids[i] != id {
			t.Fatal("batch changed a queue occurrence's identity")
		}
	}
	if info := f.app.NowPlaying(); info == nil || info.Title != first.Title || info.Artwork == nil || info.Artwork.URI != first.Cover {
		t.Fatalf("batch metadata missing from system controls: %+v", info)
	}
}

func TestUpdateManyReopensCurrentPathOnceAndPreservesIntent(t *testing.T) {
	for _, playing := range []bool{false, true} {
		name := "paused"
		if playing {
			name = "playing"
		}
		t.Run(name, func(t *testing.T) {
			f := fixture(t)
			f.player.Restore([]library.Track{fictionalTracks[0], fictionalTracks[1], fictionalTracks[0]}, 0, 500)
			f.app.Settle()
			f.player.SetVolume(.25)
			f.player.SetRate(1.5)
			f.player.SetMode("repeat")
			if playing {
				f.player.Play()
			}
			f.app.Settle()
			before, generation := f.player.native, f.player.generation
			changes, decoders := f.changes, len(f.app.Players)
			first, second := fictionalTracks[0], fictionalTracks[1]
			first.Path, first.Title = fictionalTracks[2].Path, "Relocated fixture"
			second.Cover = "/fictional/album-cover.png"
			f.player.UpdateMany(map[string]library.Track{first.ID: first, second.ID: second})
			if f.changes != changes+1 || f.player.native == before || f.player.generation != generation+1 {
				t.Fatal("path batch did not reopen exactly once with one immediate notification")
			}
			if s := f.player.Snapshot(); s.Queue[0] != first || s.Queue[2] != first || s.Queue[1] != second {
				t.Fatalf("reopening exposed an incomplete batch: %+v", s.Queue)
			}
			f.app.Settle()
			s := f.player.Snapshot()
			if len(f.app.Players) != decoders+1 || !f.app.Players[decoders-1].Closed {
				t.Fatal("path batch retained the old decoder or opened more than one replacement")
			}
			if s.Playing != playing || s.Loading || s.Index != 0 || s.PositionMS != 500 || s.DurationMS != 4000 || s.Volume != .25 || s.Rate != 1.5 || s.Mode != "repeat" {
				t.Fatalf("path batch lost playback state: %+v", s)
			}
		})
	}
}

func TestUpdateManyReopensChangedCUERangeAtRelativePosition(t *testing.T) {
	f := fixture(t)
	original := cueTrack(1000, 2000)
	f.player.SetMode("one")
	f.player.Restore([]library.Track{original, original}, 1, 250)
	f.app.Settle()
	changes, generation := f.changes, f.player.generation
	updated := original
	updated.CueStartMS, updated.CueEndMS, updated.DurationMS = 2000, 3500, 1500
	f.player.UpdateMany(map[string]library.Track{updated.ID: updated})
	if f.changes != changes+1 || f.player.generation != generation+1 {
		t.Fatal("CUE batch did not reopen exactly once")
	}
	f.app.Settle()
	s := f.player.Snapshot()
	if s.Queue[0] != updated || s.Queue[1] != updated || s.Index != 1 || s.PositionMS != 250 || s.DurationMS != 1500 || s.Playing {
		t.Fatalf("CUE batch state: %+v", s)
	}
	native := f.app.Players[len(f.app.Players)-1]
	if native.Position != 2250*time.Millisecond || native.LoopStart != 2*time.Second || native.LoopEnd != 3500*time.Millisecond || !native.Loop {
		t.Fatalf("CUE replacement used the wrong native interval: %+v", native)
	}
}

func TestUpdateManyIgnoresEmptyUnchangedUnknownMismatchedAndClosed(t *testing.T) {
	f := fixture(t)
	f.player.Restore(fictionalTracks, 0, 300)
	f.app.Settle()
	changes, generation, before := f.changes, f.player.generation, f.player.native
	f.player.UpdateMany(nil)
	f.player.UpdateMany(map[string]library.Track{})
	f.player.UpdateMany(map[string]library.Track{fictionalTracks[0].ID: fictionalTracks[0]})
	f.player.UpdateMany(map[string]library.Track{"unknown": {ID: "unknown", Title: "Unknown fixture"}})
	f.player.UpdateMany(map[string]library.Track{fictionalTracks[0].ID: fictionalTracks[1]})
	f.app.Settle()
	if f.changes != changes || f.player.generation != generation || f.player.native != before || f.player.Snapshot().Queue[0] != fictionalTracks[0] {
		t.Fatal("an ineffective batch changed playback")
	}
	f.player.Close()
	updated := fictionalTracks[0]
	updated.Title = "Must not apply"
	f.player.UpdateMany(map[string]library.Track{updated.ID: updated})
	f.app.Settle()
	if f.changes != changes || f.player.Snapshot().Queue[0] != fictionalTracks[0] {
		t.Fatal("a closed player accepted a batch")
	}
}

func TestRestoreZeroVolumeOpensMutedBeforeAnyPlayback(t *testing.T) {
	f := fixture(t)
	f.player.SetVolume(0)
	f.player.Restore(fictionalTracks, 0, 500)
	f.app.Settle()
	if len(f.app.Players) != 1 {
		t.Fatalf("restore opened %d decoders", len(f.app.Players))
	}
	native := f.app.Players[0]
	if native.Volume != 0 || native.Playing || f.player.Snapshot().Volume != 0 {
		t.Fatalf("zero-volume restore was not muted and paused: %+v", native)
	}
	// With no later Set command, the native Open itself carried volume zero.
	// A test of only the final volume could miss an audible open-then-mute race.
	for _, command := range native.Commands {
		if command == "set" || command == "resume" {
			t.Fatalf("restore applied settings after opening or started playback: %v", native.Commands)
		}
	}
	f.player.Play()
	f.app.Settle()
	f.app.Advance(250 * time.Millisecond)
	if !native.Playing || native.Volume != 0 || f.player.Snapshot().Volume != 0 {
		t.Fatal("resuming a restored muted player raised its volume")
	}
	for _, command := range native.Commands {
		if command == "set" {
			t.Fatalf("resuming required a late volume correction: %v", native.Commands)
		}
	}
}
