package library

import (
	"testing"
	"time"
)

func TestSmartPlaylistRollsForward(t *testing.T) {
	now := time.Date(2026, 12, 31, 10, 0, 0, 0, time.UTC)
	earliest := now.Add(-7 * 24 * time.Hour).UnixMilli()
	songs := []Track{
		{ID: "old", Added: earliest - 1}, {ID: "boundary", Added: earliest},
		{ID: "recent", Added: now.UnixMilli()}, {ID: "unliked", Added: now.UnixMilli()},
	}
	f := Filter{Days: 7, LikedOnly: true}
	likes := map[string]bool{"boundary": true, "old": true, "recent": true}
	first := f.ApplyAt(songs, likes, nil, now)
	later := f.ApplyAt(songs, likes, nil, now.Add(time.Millisecond))
	if len(first) != 2 || first[0].ID != "boundary" || len(later) != 1 || later[0].ID != "recent" {
		t.Fatal("a saved time window must roll forward and keep the boundary")
	}
	f.Days = 10000
	if len(f.ApplyAt(songs, likes, nil, now)) != 0 {
		t.Fatal("out of range window expanded the rule")
	}
}
