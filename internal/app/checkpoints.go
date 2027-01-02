package app

import (
	"context"
	"maps"
	"sync"
	"time"

	"github.com/daemonx666/omnimusic/internal/catalog"
)

// checkpoints holds one cumulative pending transaction in addition to the
// transaction currently being saved. A volume drag cannot fill a channel,
// and a later progress update cannot displace an earlier metadata edit.
type checkpoints struct {
	mu      sync.Mutex
	pending catalog.Change
	byID    map[string]int
	closed  bool
	wake    chan struct{}
	done    chan struct{}
	cancel  context.CancelFunc
}

func newCheckpoints(db *catalog.Store, onError func()) *checkpoints {
	ctx, cancel := context.WithCancel(context.Background())
	w := &checkpoints{wake: make(chan struct{}, 1), done: make(chan struct{}), cancel: cancel}
	go func() {
		defer close(w.done)
		defer db.Close()
		for range w.wake {
			change, closed := w.take()
			if change.Session != nil {
				run, stop := context.WithTimeout(ctx, 10*time.Second)
				err := db.Save(run, change)
				stop()
				if err != nil && ctx.Err() == nil {
					w.retry(change)
					onError()
				}
			}
			if closed || ctx.Err() != nil {
				return
			}
		}
	}()
	return w
}
func (w *checkpoints) merge(change catalog.Change) {
	if change.Session != nil {
		w.pending.Session = change.Session
	}
	if len(change.Bindings) > 0 {
		if w.pending.Bindings == nil {
			w.pending.Bindings = make(map[string]catalog.Binding)
		}
		maps.Copy(w.pending.Bindings, change.Bindings)
	}
	if len(change.Tracks) > 0 {
		if w.byID == nil {
			w.byID = make(map[string]int, len(change.Tracks))
		}
		for _, t := range change.Tracks {
			if i, ok := w.byID[t.ID]; ok {
				w.pending.Tracks[i] = t
				continue
			}
			w.byID[t.ID] = len(w.pending.Tracks)
			w.pending.Tracks = append(w.pending.Tracks, t)
		}
	}
}
func (w *checkpoints) signal() {
	select {
	case w.wake <- struct{}{}:
	default:
	}
}
func (w *checkpoints) submit(change catalog.Change) {
	w.mu.Lock()
	defer w.mu.Unlock()
	if w.closed {
		return
	}
	w.merge(change)
	w.signal()
}
func (w *checkpoints) take() (catalog.Change, bool) {
	w.mu.Lock()
	defer w.mu.Unlock()
	data := w.pending
	w.pending = catalog.Change{}
	w.byID = nil
	return data, w.closed
}
func (w *checkpoints) retry(older catalog.Change) {
	// Retry on the next user change or final flush. Failed disks never spin.
	w.mu.Lock()
	defer w.mu.Unlock()
	newer := w.pending
	w.pending = catalog.Change{}
	w.byID = nil
	w.merge(older)
	w.merge(newer)
}
func (w *checkpoints) close() {
	w.mu.Lock()
	w.closed = true
	w.signal()
	w.mu.Unlock()
	defer w.cancel()
	select {
	case <-w.done:
	case <-time.After(2500 * time.Millisecond):
	}
}
