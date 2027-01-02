package library

import (
	"reflect"
	"slices"
	"testing"
)

func TestFilterCombinesCriteriaAndDirectoryBoundaries(t *testing.T) {
	all := []Track{
		{ID: "one", Artist: "Test Artist", Album: "Original volume", Genre: "Rock / Pop", Year: 2020, Path: "/music/one.wav"},
		{ID: "two", Artist: "Test Artist", Album: "Original volume", Genre: "Rock", Year: 2021, Path: "/music/sub/two.wav"},
		{ID: "three", Artist: "Other artist", Album: "Original volume", Genre: "Rock", Year: 2020, Path: "/music/three.wav"},
		{ID: "four", Artist: "Test Artist", Album: "Original volume", Genre: "Rock", Year: 2020, Path: "/music-other/four.wav"},
		{ID: "unknown", Artist: "Test Artist", Album: "Original volume", Genre: "Rock", Path: "/music/unknown.wav"},
	}
	likes := map[string]bool{"one": true, "two": true, "three": true, "four": true, "unknown": true}
	plays := map[string]int{"one": 3, "two": 8, "three": 7, "four": 9, "unknown": 10}
	before := slices.Clone(all)
	filter := Filter{Artist: "TEST", Album: " ORIGINAL volume ", Genre: "rock", Folder: "/music/", MinYear: 2019, MaxYear: 2021, MinPlays: 2, LikedOnly: true}
	result := filter.Apply(all, likes, plays)
	if len(result) != 2 || result[0].ID != "two" || result[1].ID != "one" {
		t.Fatalf("filter result: %+v", result)
	}
	if !reflect.DeepEqual(all, before) {
		t.Fatal("filter changed input")
	}
	if len((Filter{Folder: "/music"}).Apply(all, nil, nil)) != 4 {
		t.Fatal("folder prefix crossed a directory boundary")
	}
	if len((Filter{Genre: "pop"}).Apply(all, nil, nil)) != 1 {
		t.Fatal("multi-value genre not matched")
	}
	if len((Filter{MinYear: 2022, MaxYear: 2020}).Apply(all, nil, nil)) != 0 {
		t.Fatal("inverted year range accepted")
	}
	if len((Filter{LikedOnly: true}).Apply(all, nil, nil)) != 0 {
		t.Fatal("nil likes map not respected")
	}
	if len((Filter{}).Apply(all, nil, nil)) != len(all) {
		t.Fatal("empty filter removed tracks")
	}
}

func TestFilterWindowsPathsUnknownYearsAndStableTies(t *testing.T) {
	tracks := []Track{{ID: "one", Path: `C:\Music\One\one.wav`, Year: 2020}, {ID: "two", Path: `C:\Music\Two\two.wav`, Year: 2020}, {ID: "other", Path: `C:\MusicOther\other.wav`}, {ID: "provider", Path: "content://audio/1", Year: 2020}}
	result := (Filter{Folder: `C:\Music`, MinPlays: 1}).Apply(tracks, nil, map[string]int{"one": 2, "two": 2, "other": 2, "provider": 2})
	if len(result) != 2 || result[0].ID != "one" || result[1].ID != "two" {
		t.Fatalf("Windows path or stable tie failed: %+v", result)
	}
	if len((Filter{MaxYear: 2020}).Apply(tracks, nil, nil)) != 3 {
		t.Fatal("unknown year should not satisfy a year range")
	}
}
