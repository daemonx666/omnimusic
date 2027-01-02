package library

import (
	"os"
	"path/filepath"
	"strings"
	"testing"
)

const originalCUE = `PERFORMER "Invented ensemble"
TITLE "Imaginary volume"
FILE "album.WAV" WAVE
  TRACK 01 AUDIO
    TITLE "Invented first part"
    INDEX 01 00:00:00
  TRACK 02 AUDIO
    TITLE "Invented second part"
    PERFORMER "Second performer"
    INDEX 00 00:00:30
    INDEX 01 00:00:37
`

func TestScanExpandsSameDirectoryCUE(t *testing.T) {
	root := t.TempDir()
	audio := filepath.Join(root, "album.wav")
	put(t, audio, silentWAV())
	cue := filepath.Join(root, "ALBUM.CuE")
	put(t, cue, []byte(originalCUE))
	cache := filepath.Join(root, "cache")
	whole, err := Read(audio, cache)
	if err != nil {
		t.Fatal(err)
	}
	if whole.CueEndMS != 0 || whole.DurationMS != 1000 {
		t.Fatal("Read must remain a whole-file read")
	}
	tracks, err := Scan(t.Context(), root, cache)
	if err != nil {
		t.Fatal(err)
	}
	if len(tracks) != 2 {
		t.Fatalf("got %d tracks", len(tracks))
	}
	first, second := tracks[0], tracks[1]
	if first.Title != "Invented first part" || first.Artist != "Invented ensemble" || first.Album != "Imaginary volume" || first.CueStartMS != 0 || first.CueEndMS != 493 || first.DurationMS != 493 {
		t.Fatalf("first segment: %+v", first)
	}
	if second.Title != "Invented second part" || second.Artist != "Second performer" || second.CueStartMS != 493 || second.CueEndMS != 1000 || second.DurationMS != 507 || second.Number != 2 {
		t.Fatalf("second segment: %+v", second)
	}
	for _, track := range tracks {
		if track.Path != audio || track.CueSheet != cue || track.ID == whole.ID || track.ID != TrackID(track.Title, track.Artist, track.Album, track.DurationMS) {
			t.Fatal("CUE segment identity or source invalid")
		}
	}
	put(t, cue, []byte(strings.Replace(originalCUE, "Invented second part", "Changed invented part", 1)))
	changed, err := Scan(t.Context(), root, cache)
	if err != nil {
		t.Fatal(err)
	}
	if changed[1].Stamp == second.Stamp || changed[1].Title == second.Title {
		t.Fatal("CUE change was not reflected")
	}
	if err := os.Rename(cue, cue+".retained"); err != nil {
		t.Fatal(err)
	}
	restored, err := Scan(t.Context(), root, cache)
	if err != nil || len(restored) != 1 || restored[0].ID != whole.ID {
		t.Fatal("removing CUE must restore whole audio", err)
	}
}

func TestInvalidCUEKeepsWholeAudio(t *testing.T) {
	cases := map[string]string{
		"traversal":         strings.Replace(originalCUE, "album.WAV", "../album.WAV", 1),
		"absolute":          strings.Replace(originalCUE, "album.WAV", "/music/album.WAV", 1),
		"windows traversal": strings.Replace(originalCUE, "album.WAV", `..\album.WAV`, 1),
		"wrong file":        strings.Replace(originalCUE, "album.WAV", "other.WAV", 1),
		"out of range":      strings.Replace(originalCUE, "00:00:37", "00:02:00", 1),
		"duplicate start":   strings.Replace(originalCUE, "00:00:37", "00:00:00", 1),
		"invalid frames":    strings.Replace(originalCUE, "00:00:37", "00:00:75", 1),
		"invalid seconds":   strings.Replace(originalCUE, "00:00:37", "00:60:00", 1),
		"duplicate number":  strings.Replace(originalCUE, "TRACK 02", "TRACK 01", 1),
		"malformed title":   strings.Replace(originalCUE, `TITLE "Invented first part"`, `TITLE "unfinished`, 1),
	}
	for name, text := range cases {
		t.Run(name, func(t *testing.T) {
			root := t.TempDir()
			put(t, filepath.Join(root, "album.wav"), silentWAV())
			put(t, filepath.Join(root, "album.cue"), []byte(text))
			tracks, err := Scan(t.Context(), root, filepath.Join(root, "cache"))
			if err != nil {
				t.Fatal(err)
			}
			if len(tracks) != 1 || tracks[0].CueEndMS != 0 {
				t.Fatal("invalid CUE hid the whole audio")
			}
		})
	}
}

func TestCUESymlinkAndMultipleFiles(t *testing.T) {
	root := t.TempDir()
	put(t, filepath.Join(root, "album.wav"), silentWAV())
	outside := filepath.Join(t.TempDir(), "untrusted.cue")
	put(t, outside, []byte(originalCUE))
	if err := os.Symlink(outside, filepath.Join(root, "linked.cue")); err == nil {
		tracks, err := Scan(t.Context(), root, filepath.Join(root, "cache"))
		if err != nil || len(tracks) != 1 {
			t.Fatal("CUE symlink was followed", err)
		}
	}
	sheet := parseCUE([]byte(originalCUE + "FILE \"other.wav\" WAVE\nTRACK 03 AUDIO\nINDEX 01 00:01:00\n"))
	if sheet == nil || len(sheet.parts) != 2 {
		t.Fatal("multi-file sheet did not retain its first file only")
	}
}
