// Package playback owns the native audio player, queue and system media controls.
// All public methods and callbacks run on the NSGo engine goroutine.
package playback

import (
	"fmt"
	"math"
	"math/rand/v2"
	"path/filepath"
	"slices"
	"strings"
	"time"

	"github.com/daemonx666/omnimusic/internal/library"
	"github.com/nsgo-dev/nsgo/audio"
	"github.com/nsgo-dev/nsgo/core"
)

// State contains reported playback state. Playing is true only after the native
// player reports playback; a pending Play is represented by Loading instead.
// Queue preserves repeated tracks as separate entries. Index is -1 when empty.
type State struct {
	Queue                         []library.Track
	Index, PositionMS, DurationMS int
	Playing, Loading              bool
	Mode                          string
	Volume, Rate                  float64
	Error                         string
}

// Player controls one native decoder at a time. Call New once from a stable
// application scope, and keep it outside reactive render functions.
type Player struct {
	cx                           *core.Scope
	native                       *audio.Player
	state                        State
	onChange, onProgress         func()
	generation                   uint64
	closed, wanted               bool
	ids                          []uint64
	nextID                       uint64
	shuffleBag, history, forward []uint64
	segmentEnded                 bool
	resumeCandidate, interrupted bool
	lastPublish                  time.Time
}

func New(cx *core.Scope, onChange func(), onProgress func()) *Player {
	p := &Player{cx: cx, onChange: onChange, onProgress: onProgress,
		state: State{Index: -1, Mode: "normal", Volume: 1, Rate: 1}}
	cx.OnMediaCommand(p.mediaCommand)
	audio.OnInterruption(cx, p.interruption)
	audio.OnRouteChange(cx, func(change audio.RouteChange) {
		if !p.closed && change == audio.DeviceUnavailable {
			// Never automatically send playback to speakers after unplugging.
			p.Pause()
		}
	})
	cx.Cleanup(p.Close)
	return p
}

// Snapshot copies the queue, so callers cannot mutate the controller's state.
// For progress-only bindings use Progress to avoid copying a large queue.
func (p *Player) Snapshot() State {
	s := p.state
	s.Queue = slices.Clone(s.Queue)
	return s
}

func (p *Player) Current() (library.Track, bool) {
	if p.state.Index < 0 || p.state.Index >= len(p.state.Queue) {
		return library.Track{}, false
	}
	return p.state.Queue[p.state.Index], true
}

func (p *Player) Progress() (positionMS, durationMS int) {
	return p.state.PositionMS, p.state.DurationMS
}

func (p *Player) userAction() {
	p.resumeCandidate, p.interrupted = false, false
}

func (p *Player) resetQueue(tracks []library.Track, index int) {
	p.closeNative()
	p.state.Queue = slices.Clone(tracks)
	p.ids = make([]uint64, len(tracks))
	for i := range p.ids {
		p.nextID++
		p.ids[i] = p.nextID
	}
	p.shuffleBag, p.history, p.forward = nil, nil, nil
	p.state.Index = -1
	if len(tracks) > 0 {
		p.state.Index = max(0, min(index, len(tracks)-1))
	}
	p.state.PositionMS, p.state.DurationMS = 0, 0
	p.state.Playing, p.state.Loading, p.wanted = false, false, false
	p.state.Error = ""
	p.segmentEnded = false
}

// Replace replaces the queue and starts the selected entry.
func (p *Player) Replace(tracks []library.Track, index int) {
	if p.closed {
		return
	}
	p.userAction()
	p.resetQueue(tracks, index)
	p.open(true, 0)
}

// Restore loads and seeks the saved entry without starting playback.
func (p *Player) Restore(tracks []library.Track, index, positionMS int) {
	if p.closed {
		return
	}
	p.userAction()
	p.resetQueue(tracks, index)
	p.open(false, max(0, positionMS))
}

func (p *Player) closeNative() {
	p.generation++ // Invalidates every callback from the previous source.
	if p.native != nil {
		p.native.Close()
		p.native = nil
	}
}

func (p *Player) valid(g uint64) bool { return !p.closed && p.generation == g }

func (p *Player) open(play bool, positionMS int) {
	p.closeNative()
	p.state.Playing, p.state.Loading = false, false
	p.state.PositionMS, p.state.DurationMS, p.state.Error = 0, 0, ""
	p.wanted = play
	p.segmentEnded = false
	track, ok := p.Current()
	if !ok {
		p.wanted = false
		p.changed()
		return
	}
	g := p.generation
	interval := 250 * time.Millisecond
	if strings.Contains(track.Lyrics, "<") {
		interval = 80 * time.Millisecond
	}
	if track.CueStartMS > 0 || track.CueEndMS > 0 {
		interval = 50 * time.Millisecond
	}
	p.native = audio.NewPlayer(p.cx, audio.Source{URI: track.Path}, audio.PlayerOptions{
		AudioSession:     core.AudioSessionPlayback,
		ProgressInterval: interval,
		LoopStart:        time.Duration(max(0, track.CueStartMS)) * time.Millisecond,
		LoopEnd:          time.Duration(max(0, track.CueEndMS)) * time.Millisecond,
		OnLoad: func(time.Duration) {
			if p.valid(g) {
				p.syncNative()
			}
		},
		OnProgress: func(time.Duration, time.Duration) {
			if p.valid(g) {
				p.syncNative()
				if p.valid(g) {
					p.segmentBoundary()
				}
			}
		},
		OnBuffer: func(bool) {
			if p.valid(g) {
				p.syncNative()
			}
		},
		OnPause: func(reason audio.PauseReason) {
			if !p.valid(g) {
				return
			}
			if reason == audio.PauseSystem {
				p.resumeCandidate = p.resumeCandidate || p.wanted
				p.wanted = false
			}
			p.syncNative()
			// A queued app pause may arrive after the user pressed Play again.
			if reason == audio.PauseApp && p.wanted {
				p.playNative()
			}
		},
		OnError: func(err error) {
			if p.valid(g) {
				p.failed(err)
			}
		},
		OnEnd: func() {
			if p.valid(g) {
				p.ended()
			}
		},
	})
	p.applyVolume()
	p.native.SetRate(float32(p.state.Rate))
	p.native.SetLoop(p.state.Mode == "one")
	p.native.Seek(p.absolutePosition(positionMS))
	if play {
		p.playNative()
	} else {
		p.native.Preload()
	}
	p.readNative()
	p.changed()
	p.progressed()
}

func (p *Player) playNative() {
	if p.native == nil {
		return
	}
	g := p.generation
	p.native.Play(func(err error) {
		if !p.valid(g) {
			return
		}
		if err != nil {
			p.failed(err)
			return
		}
		// Report actual state, and honour a Pause issued while Play loaded.
		if !p.wanted {
			p.native.Pause()
		}
		p.syncNative()
	})
}

func (p *Player) readNative() {
	if p.native == nil {
		return
	}
	track, _ := p.Current()
	start := max(0, track.CueStartMS)
	end := max(0, int(p.native.Duration().Milliseconds()))
	if track.CueEndMS > start && (end == 0 || track.CueEndMS < end) {
		end = track.CueEndMS
	}
	p.state.DurationMS = max(0, end-start)
	p.state.PositionMS = max(0, int(p.native.Position().Milliseconds())-start)
	if p.state.DurationMS > 0 {
		p.state.PositionMS = min(p.state.PositionMS, p.state.DurationMS)
	}
	p.state.Playing = p.native.State() == audio.PlayerPlaying
	p.state.Loading = p.native.State() == audio.PlayerLoading
}

func (p *Player) syncNative() {
	old := p.state
	p.readNative()
	if old.Playing != p.state.Playing || old.Loading != p.state.Loading || old.DurationMS != p.state.DurationMS {
		p.changed()
	}
	if old.PositionMS != p.state.PositionMS || old.DurationMS != p.state.DurationMS {
		p.progressed()
		if p.cx.Now().Sub(p.lastPublish) >= time.Second {
			p.publish()
		}
	}
}

func (p *Player) failed(err error) {
	if err == nil {
		return
	}
	p.wanted, p.resumeCandidate = false, false
	p.readNative()
	name := "音频"
	if tr, ok := p.Current(); ok {
		name = title(tr)
	}
	message := fmt.Sprintf("无法播放《%s》：%v", name, err)
	if p.state.Error == message {
		return
	} // OnError and Play report the same failure.
	p.state.Error = message
	p.changed()
}

func (p *Player) Play() {
	if p.closed {
		return
	}
	p.userAction()
	if _, ok := p.Current(); !ok {
		return
	}
	if p.segmentEnded {
		p.open(true, 0)
		return
	}
	if p.native == nil || p.native.State() == audio.PlayerFailed {
		p.open(true, p.state.PositionMS)
		return
	}
	p.wanted = true
	p.state.Error = ""
	p.playNative()
	p.syncNative()
	p.changed()
}

func (p *Player) Pause() {
	if p.closed {
		return
	}
	p.userAction()
	p.wanted = false
	if p.native != nil {
		p.native.Pause()
	}
	// Do not claim the native decoder paused before it acknowledges this.
}

func (p *Player) Toggle() {
	if p.closed {
		return
	}
	if p.wanted {
		p.Pause()
	} else {
		p.Play()
	}
}

// Stop preserves the queue and returns the current entry to its start.
func (p *Player) Stop() {
	if !p.closed {
		p.Pause()
		p.Seek(0)
	}
}

func (p *Player) Seek(ms int) {
	if p.closed || p.native == nil {
		return
	}
	p.userAction()
	p.segmentEnded = false
	p.native.Seek(p.absolutePosition(ms))
	p.syncNative()
	p.publish()
}

// absolutePosition maps a virtual CUE entry's relative clock onto its file.
func (p *Player) absolutePosition(ms int) time.Duration {
	track, _ := p.Current()
	start := max(0, track.CueStartMS)
	ms = max(0, ms)
	if track.CueEndMS > start {
		ms = min(ms, track.CueEndMS-start)
	}
	return (time.Duration(start) + time.Duration(ms)) * time.Millisecond
}

func (p *Player) segmentBoundary() {
	if p.native == nil || !p.wanted || p.state.Mode == "one" || p.native.State() != audio.PlayerPlaying {
		return
	}
	track, ok := p.Current()
	if ok && track.CueEndMS > max(0, track.CueStartMS) && p.native.Position() >= time.Duration(track.CueEndMS)*time.Millisecond {
		p.ended()
	}
}

func (p *Player) PlayAt(index int) {
	if p.closed || index < 0 || index >= len(p.state.Queue) {
		return
	}
	p.userAction()
	p.remember(p.ids[index])
	p.state.Index = index
	p.open(true, 0)
}

// Next is a manual skip, so it wraps even in normal and single-repeat modes.
func (p *Player) Next() {
	if p.closed || len(p.ids) == 0 {
		return
	}
	p.userAction()
	p.advance(false)
}

func (p *Player) Previous() {
	if p.closed || len(p.ids) == 0 {
		return
	}
	p.userAction()
	if p.state.Mode == "shuffle" && len(p.history) > 0 {
		current := p.ids[p.state.Index]
		for len(p.history) > 0 {
			id := p.history[len(p.history)-1]
			p.history = p.history[:len(p.history)-1]
			if index := slices.Index(p.ids, id); index >= 0 {
				p.forward = append(p.forward, current)
				p.state.Index = index
				p.open(true, 0)
				return
			}
		}
	}
	p.PlayAt((p.state.Index - 1 + len(p.ids)) % len(p.ids))
}

func (p *Player) remember(next uint64) {
	if p.state.Mode != "shuffle" || p.state.Index < 0 {
		return
	}
	current := p.ids[p.state.Index]
	if current != next {
		p.history = append(p.history, current)
	}
	p.forward = nil
	p.shuffleBag = slices.DeleteFunc(p.shuffleBag, func(id uint64) bool { return id == next })
}

func (p *Player) shuffled() int {
	for len(p.forward) > 0 {
		id := p.forward[len(p.forward)-1]
		p.forward = p.forward[:len(p.forward)-1]
		if index := slices.Index(p.ids, id); index >= 0 {
			p.history = append(p.history, p.ids[p.state.Index])
			return index
		}
	}
	if len(p.shuffleBag) == 0 {
		for _, id := range p.ids {
			if id != p.ids[p.state.Index] {
				p.shuffleBag = append(p.shuffleBag, id)
			}
		}
		rand.Shuffle(len(p.shuffleBag), func(i, j int) { p.shuffleBag[i], p.shuffleBag[j] = p.shuffleBag[j], p.shuffleBag[i] })
	}
	for len(p.shuffleBag) > 0 {
		id := p.shuffleBag[len(p.shuffleBag)-1]
		p.shuffleBag = p.shuffleBag[:len(p.shuffleBag)-1]
		if index := slices.Index(p.ids, id); index >= 0 && index != p.state.Index {
			p.history = append(p.history, p.ids[p.state.Index])
			return index
		}
	}
	return p.state.Index
}

func (p *Player) advance(automatic bool) {
	index := (p.state.Index + 1) % len(p.ids)
	if p.state.Mode == "shuffle" {
		index = p.shuffled()
	}
	if automatic && p.state.Mode == "one" {
		index = p.state.Index
	}
	p.state.Index = index
	p.open(true, 0)
}

func (p *Player) ended() {
	p.segmentEnded = true
	resume := p.wanted
	p.wanted = false
	// CUE boundaries are virtual ends inside a still-running native file.
	if p.native != nil && p.native.State() != audio.PlayerEnded {
		p.native.Pause()
	}
	p.syncNative()
	if !resume || len(p.ids) == 0 {
		return
	}
	if p.state.Mode == "normal" && p.state.Index == len(p.ids)-1 {
		return
	}
	p.advance(true)
}

func (p *Player) SetVolume(volume float64) {
	if p.closed || math.IsNaN(volume) {
		return
	}
	volume = max(0, min(volume, 1))
	if p.state.Volume == volume {
		return
	}
	p.state.Volume = volume
	p.applyVolume()
	p.changed()
}

func (p *Player) applyVolume() {
	if p.native == nil {
		return
	}
	// NSGo's SetVolume(0) means the default volume, so silence needs SetMuted.
	p.native.SetMuted(p.state.Volume == 0)
	if p.state.Volume > 0 {
		p.native.SetVolume(float32(p.state.Volume))
	}
}

func (p *Player) SetRate(rate float64) {
	if p.closed || math.IsNaN(rate) {
		return
	}
	rate = max(0.5, min(rate, 2))
	if p.state.Rate == rate {
		return
	}
	p.state.Rate = rate
	if p.native != nil {
		p.native.SetRate(float32(rate))
	}
	p.changed()
}

func (p *Player) SetMode(mode string) {
	if p.closed || p.state.Mode == mode {
		return
	}
	switch mode {
	case "normal", "repeat", "one", "shuffle":
	default:
		return
	}
	p.state.Mode = mode
	p.shuffleBag, p.history, p.forward = nil, nil, nil
	if p.native != nil {
		p.native.SetLoop(mode == "one")
	}
	p.changed()
}

func (p *Player) CycleMode() {
	modes := []string{"normal", "repeat", "one", "shuffle"}
	p.SetMode(modes[(slices.Index(modes, p.state.Mode)+1)%len(modes)])
}

func (p *Player) Append(track library.Track) {
	if p.closed {
		return
	}
	p.nextID++
	p.state.Queue = append(p.state.Queue, track)
	p.ids = append(p.ids, p.nextID)
	if len(p.ids) == 1 {
		p.state.Index = 0
		p.open(false, 0)
		return
	}
	if p.state.Mode == "shuffle" {
		p.shuffleBag = append(p.shuffleBag, p.nextID)
	}
	p.changed()
}

func (p *Player) InsertNext(track library.Track) {
	if p.closed {
		return
	}
	if len(p.ids) == 0 {
		p.Append(track)
		return
	}
	index := p.state.Index + 1
	p.nextID++
	p.state.Queue = slices.Insert(p.state.Queue, index, track)
	p.ids = slices.Insert(p.ids, index, p.nextID)
	// In shuffle mode an explicit 'next' request takes priority over the bag.
	if p.state.Mode == "shuffle" {
		p.forward = append(p.forward, p.nextID)
	}
	p.changed()
}

func (p *Player) Remove(index int) {
	if p.closed || index < 0 || index >= len(p.ids) {
		return
	}
	p.userAction()
	id := p.ids[index]
	wasCurrent, play := index == p.state.Index, p.wanted
	p.state.Queue = slices.Delete(p.state.Queue, index, index+1)
	p.ids = slices.Delete(p.ids, index, index+1)
	p.shuffleBag = slices.DeleteFunc(p.shuffleBag, func(v uint64) bool { return v == id })
	p.history = slices.DeleteFunc(p.history, func(v uint64) bool { return v == id })
	p.forward = slices.DeleteFunc(p.forward, func(v uint64) bool { return v == id })
	if len(p.ids) == 0 {
		p.Clear()
		return
	}
	if wasCurrent {
		p.state.Index = min(index, len(p.ids)-1)
		p.open(play, 0)
		return
	}
	if index < p.state.Index {
		p.state.Index--
	}
	p.changed()
}

func (p *Player) Clear() {
	if p.closed {
		return
	}
	p.userAction()
	p.resetQueue(nil, -1)
	p.changed()
	p.progressed()
}

// Update refreshes every queue occurrence of the track, preserving their entry
// identity. A changed path reopens the current decoder at its reported position.
func (p *Player) Update(track library.Track) {
	p.UpdateMany(map[string]library.Track{track.ID: track})
}

// UpdateMany refreshes all matching queue occurrences in one pass. Tracks must
// retain the ID they are keyed by. Unchanged, unknown or mismatched IDs do nothing.
// It emits at most one immediate state notification, after the whole batch is
// applied. Reopening the current source preserves position and playback intent;
// subsequent native loading, playback and failure reports notify normally.
func (p *Player) UpdateMany(updates map[string]library.Track) {
	if p.closed || len(updates) == 0 {
		return
	}
	changed, reopen := false, false
	for i, old := range p.state.Queue {
		track, ok := updates[old.ID]
		if !ok || track.ID != old.ID || old == track {
			continue
		}
		changed = true
		if i == p.state.Index && (old.Path != track.Path || old.CueStartMS != track.CueStartMS || old.CueEndMS != track.CueEndMS) {
			reopen = true
		}
		p.state.Queue[i] = track
	}
	if !changed {
		return
	}
	if reopen {
		p.open(p.wanted, p.state.PositionMS)
	} else {
		p.changed()
	}
}

func (p *Player) interruption(event audio.Interruption) {
	if p.closed {
		return
	}
	switch event.Kind {
	case audio.InterruptionBegan:
		p.interrupted = true
		p.resumeCandidate = p.resumeCandidate || p.wanted
		p.wanted = false
		if p.native != nil {
			p.native.Pause()
		}
	case audio.InterruptionEnded:
		resume := p.interrupted && p.resumeCandidate && event.ShouldResume
		p.interrupted, p.resumeCandidate = false, false
		if resume {
			p.Play()
		}
	}
}

func (p *Player) mediaCommand(command core.MediaCommand) {
	if p.closed {
		return
	}
	switch command.Kind {
	case core.MediaPlay:
		p.Play()
	case core.MediaPause:
		p.Pause()
	case core.MediaTogglePlayPause:
		p.Toggle()
	case core.MediaStop:
		p.Stop()
	case core.MediaNext:
		p.Next()
	case core.MediaPrevious:
		p.Previous()
	case core.MediaSeek:
		p.Seek(int(command.Position.Milliseconds()))
	case core.MediaSkipForward:
		p.Seek(p.state.PositionMS + 15000)
	case core.MediaSkipBackward:
		p.Seek(p.state.PositionMS - 15000)
	}
}

func title(track library.Track) string {
	if track.Title != "" {
		return track.Title
	}
	return filepath.Base(track.Path)
}

func (p *Player) publish() {
	track, ok := p.Current()
	if !ok || p.closed {
		p.cx.ClearNowPlaying()
		return
	}
	rate := float32(0)
	if p.state.Playing {
		rate = float32(p.state.Rate)
	}
	info := core.NowPlaying{Title: title(track), Artist: track.Artist, Album: track.Album,
		Position: time.Duration(p.state.PositionMS) * time.Millisecond,
		Duration: time.Duration(p.state.DurationMS) * time.Millisecond, Rate: rate,
		Commands: []core.MediaCommandKind{core.MediaPlay, core.MediaPause, core.MediaTogglePlayPause,
			core.MediaStop, core.MediaNext, core.MediaPrevious, core.MediaSeek,
			core.MediaSkipForward, core.MediaSkipBackward}}
	if track.Cover != "" {
		info.Artwork = &core.ImageSource{URI: track.Cover}
	}
	p.cx.SetNowPlaying(info)
	p.lastPublish = p.cx.Now()
}

func (p *Player) changed() {
	if p.closed {
		return
	}
	p.publish()
	if p.onChange != nil {
		p.onChange()
	}
}

func (p *Player) progressed() {
	if !p.closed && p.onProgress != nil {
		p.onProgress()
	}
}

func (p *Player) Close() {
	if p.closed {
		return
	}
	p.closed = true
	p.closeNative()
	p.wanted, p.resumeCandidate = false, false
	p.state.Playing, p.state.Loading = false, false
	p.cx.ClearNowPlaying()
	p.onChange, p.onProgress = nil, nil
}
