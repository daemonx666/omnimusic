package library

import (
	"fmt"
	"reflect"
	"slices"
	"strings"
	"testing"
	"time"
)

func TestInitialsAndSearch(t *testing.T) {
	tests := map[string]string{"重庆银行": "cqyh", "重慶銀行": "cqyh", "地藏": "dz", "RiFF": "riff", "Song🎼 ": "song🎼", "音樂Music": "yy music"}
	for text, want := range tests {
		if got := Initials(text); got != want {
			t.Errorf("Initials(%q) = %q, want %q", text, got, want)
		}
	}
	track := Track{Title: "重庆银行", Artist: "测试艺人", Album: "Original Volume"}
	for _, query := range []string{"", "CQYH", "重庆 volume", "cqyh csyr", "测试 original"} {
		if !Matches(track, query) {
			t.Errorf("expected match: %q", query)
		}
	}
	for _, query := range []string{"missing", "cqyh missing", "original cqyy"} {
		if Matches(track, query) {
			t.Errorf("unexpected match: %q", query)
		}
	}
	if got := Initials(strings.Repeat("重庆银行", 1500)); got != strings.Repeat("cqyh", 1500) {
		t.Fatal("long phrase list truncated")
	}
}

func TestDailyStableDiverseAndDeduplicated(t *testing.T) {
	var tracks []Track
	likes := map[string]bool{}
	plays := map[string]int{}
	for i := range 36 {
		id := fmt.Sprintf("l:%02d", i)
		artist := fmt.Sprintf("Artist %d", i%6)
		tracks = append(tracks, Track{ID: id, Title: fmt.Sprintf("Invented title %d", i), Artist: artist, Album: fmt.Sprintf("Album %d", i%9), Genre: fmt.Sprintf("Genre %d", i%3), DurationMS: 1000})
		if i < 8 {
			likes[id] = true
			plays[id] = 500
		}
	}
	tracks = append(tracks, tracks[0])
	duplicate := tracks[1]
	duplicate.ID = "other-source"
	tracks = append(tracks, duplicate)
	day := time.Date(2026, 12, 31, 12, 30, 0, 0, time.FixedZone("CST", 8*60*60))
	before := slices.Clone(tracks)
	result := Daily(tracks, likes, plays, day, 12)
	if len(result) != 12 {
		t.Fatalf("got %d results", len(result))
	}
	if !reflect.DeepEqual(before, tracks) {
		t.Fatal("Daily mutated input")
	}
	reversed := slices.Clone(tracks)
	slices.Reverse(reversed)
	if !reflect.DeepEqual(result, Daily(reversed, likes, plays, day, 12)) {
		t.Fatal("Daily depends on input order")
	}
	if !reflect.DeepEqual(result, Daily(tracks, likes, plays, day.Add(time.Hour), 12)) {
		t.Fatal("same-day recommendation changed")
	}
	if reflect.DeepEqual(result, Daily(tracks, likes, plays, day.AddDate(0, 0, 1), 12)) {
		t.Fatal("recommendation never rotates")
	}
	artists := map[string]bool{}
	seen := map[string]bool{}
	for _, track := range result {
		key := track.Title + track.Artist
		if seen[key] {
			t.Fatal("duplicate recording")
		}
		seen[key] = true
		artists[track.Artist] = true
	}
	if len(artists) < 4 {
		t.Fatalf("insufficient diversity: %v", artists)
	}
	if len(Daily(tracks, likes, plays, day, 100)) != 36 {
		t.Fatal("deduplication lost or added recordings")
	}
	if len(Daily(tracks, nil, nil, day, 0)) != 0 {
		t.Fatal("zero limit ignored")
	}
}

func TestPlaylistImportFormatsAndRoundTrip(t *testing.T) {
	tracks := []Track{{ID: "l:one", Title: "Invented One", Artist: "Artist A", Album: "Album A", Path: "/music/Album A/one.wav", DurationMS: 120000}, {ID: "l:two", Title: "Invented, Two", Artist: "Artist B", Album: "Album B", Path: "/music/Album B/two.wav", DurationMS: 130000}, {ID: "l:three", Title: "第三首测试", Artist: "测试艺人", Path: "/music/测试/three.wav", DurationMS: 140000}}
	tests := []struct {
		name, text string
		want       []string
		unmatched  int
	}{
		{"pasted", "Invented One - Artist A\nArtist B - Invented, Two\nMissing title - Nobody", []string{"l:one", "l:two"}, 1},
		{"csv", "Title,Artist,Album\nInvented One,Artist A,Album A\n\"Invented, Two\",Artist B,Album B", []string{"l:one", "l:two"}, 0},
		{"chinese csv", "歌名;歌手\n第三首测试;测试艺人", []string{"l:three"}, 0},
		{"tab", "Title\tArtist\nInvented One\tArtist A", []string{"l:one"}, 0},
		{"m3u", "#EXTM3U\n#EXTINF:120,Artist A - Invented One\nC:\\Music\\Album A\\one.wav\n#EXTINF:130,Artist B - Invented, Two\n/music/Album B/two.wav", []string{"l:one", "l:two"}, 0},
		{"plain paths", "/music/Album A/one.wav\n/music/Album B/two.wav", []string{"l:one", "l:two"}, 0},
		{"dedup", "Invented One - Artist A\nInvented One - Artist A", []string{"l:one"}, 0},
	}
	for _, test := range tests {
		t.Run(test.name, func(t *testing.T) {
			ids, unmatched, err := ImportPlaylist([]byte(test.text), tracks)
			if err != nil {
				t.Fatal(err)
			}
			if !slices.Equal(ids, test.want) || unmatched != test.unmatched {
				t.Fatalf("got %v/%d, want %v/%d", ids, unmatched, test.want, test.unmatched)
			}
		})
	}
	exported := ExportPlaylist(tracks)
	ids, unmatched, err := ImportPlaylist(exported, tracks)
	if err != nil || unmatched != 0 || !slices.Equal(ids, []string{"l:one", "l:two", "l:three"}) {
		t.Fatalf("roundtrip: %v/%d %v", ids, unmatched, err)
	}
}

func TestPlaylistNeverReadsPathsAndRejectsAmbiguity(t *testing.T) {
	tracks := []Track{{ID: "one", Title: "Same", Artist: "A", Path: "/music/known.wav"}, {ID: "two", Title: "Same", Artist: "B", Path: "/music/other.wav"}}
	ids, unmatched, err := ImportPlaylist([]byte("Same\n../../private/secrets.txt\nhttps://example.invalid/private.mp3"), tracks)
	if err != nil || len(ids) != 0 || unmatched != 3 {
		t.Fatalf("untrusted import unexpectedly matched: %v/%d %v", ids, unmatched, err)
	}
	for _, bad := range [][]byte{nil, []byte{255, 128}, []byte(strings.Repeat("x", playlistLimit+1)), []byte("Title,Artist\n\"unclosed,artist")} {
		if _, _, err := ImportPlaylist(bad, tracks); err == nil {
			t.Fatal("invalid playlist accepted")
		}
	}
}

func TestPlaylistEscapesControlCharactersAndSupportsUTF16(t *testing.T) {
	tracks := []Track{{ID: "one\n#EXTINF:1,injection", Title: "Invented\nTitle", Artist: "Test\rArtist", Path: "/music/line\n#name.wav", DurationMS: 1000}}
	exported := ExportPlaylist(tracks)
	if strings.Count(string(exported), "#EXTINF:") != 1 {
		t.Fatalf("playlist directive injection: %s", exported)
	}
	ids, unmatched, err := ImportPlaylist(exported, tracks)
	if err != nil || unmatched != 0 || len(ids) != 1 || ids[0] != tracks[0].ID {
		t.Fatalf("unsafe filename did not roundtrip: %v/%d %v", ids, unmatched, err)
	}
	text := "Invented - Artist"
	encoded := []byte{255, 254}
	for _, character := range text {
		encoded = append(encoded, byte(character), byte(character>>8))
	}
	ids, unmatched, err = ImportPlaylist(encoded, []Track{{ID: "utf16", Title: "Invented", Artist: "Artist"}})
	if err != nil || unmatched != 0 || !slices.Equal(ids, []string{"utf16"}) {
		t.Fatalf("UTF-16 import: %v/%d %v", ids, unmatched, err)
	}
}
