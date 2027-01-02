package library

import (
	"bytes"
	"context"
	"encoding/binary"
	"errors"
	"image"
	"image/color"
	"image/png"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

// Every audio fixture below contains silence or invented structural bytes.
// No recording, melody, lyric, or protected sample is copied into these tests.
func put(t *testing.T, path string, data []byte) {
	t.Helper()
	if err := os.WriteFile(path, data, 0600); err != nil {
		t.Fatal(err)
	}
}
func picture(t *testing.T, red uint8) []byte {
	t.Helper()
	var data bytes.Buffer
	sample := image.NewNRGBA(image.Rect(0, 0, 2, 2))
	sample.Set(0, 0, color.NRGBA{R: red, A: 255})
	if err := png.Encode(&data, sample); err != nil {
		t.Fatal(err)
	}
	return data.Bytes()
}
func little32(n uint32) []byte {
	data := make([]byte, 4)
	binary.LittleEndian.PutUint32(data, n)
	return data
}
func big32(n uint32) []byte {
	data := make([]byte, 4)
	binary.BigEndian.PutUint32(data, n)
	return data
}
func chunk(kind string, data []byte) []byte {
	out := append([]byte(kind), little32(uint32(len(data)))...)
	out = append(out, data...)
	if len(data)&1 != 0 {
		out = append(out, 0)
	}
	return out
}
func silentWAV(extra ...[]byte) []byte {
	format := make([]byte, 16)
	binary.LittleEndian.PutUint16(format, 1)
	binary.LittleEndian.PutUint16(format[2:], 1)
	binary.LittleEndian.PutUint32(format[4:], 8000)
	binary.LittleEndian.PutUint32(format[8:], 8000)
	binary.LittleEndian.PutUint16(format[12:], 1)
	binary.LittleEndian.PutUint16(format[14:], 8)
	body := append([]byte("WAVE"), chunk("fmt ", format)...)
	for _, data := range extra {
		body = append(body, data...)
	}
	body = append(body, chunk("data", bytes.Repeat([]byte{128}, 8000))...)
	return append(append([]byte("RIFF"), little32(uint32(len(body)))...), body...)
}
func safe32(n int) []byte {
	return []byte{byte(n>>21) & 127, byte(n>>14) & 127, byte(n>>7) & 127, byte(n) & 127}
}
func id3Frame(name string, data []byte) []byte {
	out := append([]byte(name), safe32(len(data))...)
	out = append(out, 0, 0)
	return append(out, data...)
}
func id3Tag(frames ...[]byte) []byte {
	body := bytes.Join(frames, nil)
	out := append([]byte{'I', 'D', '3', 4, 0, 0}, safe32(len(body))...)
	return append(out, body...)
}
func textFrame(name, value string) []byte { return id3Frame(name, append([]byte{3}, []byte(value)...)) }
func pictureFrame(data []byte) []byte {
	body := append([]byte{0}, []byte("image/png\x00")...)
	body = append(body, 3, 0)
	return id3Frame("APIC", append(body, data...))
}
func lyricFrame(text string) []byte {
	return id3Frame("USLT", append([]byte{3, 'e', 'n', 'g', 0}, []byte(text)...))
}
func comments(entries ...string) []byte {
	out := append(little32(4), []byte("test")...)
	out = append(out, little32(uint32(len(entries)))...)
	for _, entry := range entries {
		out = append(out, little32(uint32(len(entry)))...)
		out = append(out, entry...)
	}
	return out
}
func atom(name string, data []byte) []byte {
	return append(append(big32(uint32(len(data)+8)), []byte(name)...), data...)
}
func item(name string, data []byte) []byte {
	return atom(name, atom("data", append(make([]byte, 8), data...)))
}

func TestTrackIDMatchesDart(t *testing.T) {
	// sha1 of UTF-8 JSON ["曲名 <a>","artist","album",2].
	if got := TrackID("  曲名 <A>  ", " ARTIST ", "Album", 1500); got != "l:d2abf58c84586641a2a6b75d5d42e06323aa4c14" {
		t.Fatalf("ID = %s", got)
	}
	if TrackID("a", "b", "c", 1499) == TrackID("a", "b", "c", 1500) {
		t.Fatal("nearest-second rounding lost")
	}
}

func TestSidecarsRefreshAndMissingCache(t *testing.T) {
	root := t.TempDir()
	cache := filepath.Join(root, "cache")
	audio := filepath.Join(root, "Track.WAV")
	put(t, audio, silentWAV())
	lrc := filepath.Join(root, "TRACK.LrC")
	put(t, lrc, append([]byte{0xef, 0xbb, 0xbf}, []byte("[00:01]Invented first line")...))
	album := picture(t, 40)
	specific := picture(t, 90)
	put(t, filepath.Join(root, "CoVeR.PNG"), album)
	specificPath := filepath.Join(root, "track.PNG")
	put(t, specificPath, specific)
	first, err := Read(audio, cache)
	if err != nil {
		t.Fatal(err)
	}
	if first.Lyrics != "[00:01]Invented first line" || first.DurationMS != 1000 {
		t.Fatalf("unexpected metadata: %+v", first)
	}
	got, err := os.ReadFile(first.Cover)
	if err != nil {
		t.Fatal(err)
	}
	if !bytes.Equal(got, specific) {
		t.Fatal("same-name cover must win")
	}
	second, err := Read(audio, cache)
	if err != nil {
		t.Fatal(err)
	}
	if first.ID != second.ID || first.Cover != second.Cover || first.Stamp != second.Stamp {
		t.Fatal("unchanged scan is unstable")
	}
	// A move simulates a missing cache or sidecar without deleting any user file.
	if err := os.Rename(first.Cover, first.Cover+".retained"); err != nil {
		t.Fatal(err)
	}
	third, err := Read(audio, cache)
	if err != nil {
		t.Fatal(err)
	}
	if _, err := os.Stat(third.Cover); err != nil {
		t.Fatal("missing cache was not recreated", err)
	}
	if err := os.Rename(specificPath, specificPath+".retained"); err != nil {
		t.Fatal(err)
	}
	put(t, lrc, []byte{0xff, 0xfe, '[', 0, '0', 0, '0', 0, ':', 0, '0', 0, '2', 0, ']', 0, 'N', 0, 'e', 0, 'w', 0})
	changed, err := Read(audio, cache)
	if err != nil {
		t.Fatal(err)
	}
	if changed.Lyrics != "[00:02]New" || changed.Stamp == first.Stamp || changed.Cover == first.Cover {
		t.Fatalf("sidecar change not detected: %+v", changed)
	}
	if err := os.Rename(lrc, lrc+".retained"); err != nil {
		t.Fatal(err)
	}
	removed, err := Read(audio, cache)
	if err != nil {
		t.Fatal(err)
	}
	if removed.Lyrics != "" {
		t.Fatal("removed lyric remained")
	}
}

func TestEmbeddedMetadataWinsAndKeepsMP3IdentityArtist(t *testing.T) {
	root := t.TempDir()
	cache := filepath.Join(root, "cache")
	art := picture(t, 100)
	tag := id3Tag(textFrame("TIT2", "Synthetic title"), textFrame("TPE1", "Performer"), textFrame("TPE2", "Album performer"), textFrame("TALB", "Test volume"), textFrame("TRCK", "3/10"), lyricFrame("[00:00]Invented embedded line"), pictureFrame(art))
	frame := make([]byte, 417)
	copy(frame, []byte{255, 251, 144, 0})
	audio := filepath.Join(root, "synthetic.mp3")
	put(t, audio, append(tag, append(frame, frame...)...))
	put(t, filepath.Join(root, "synthetic.LRC"), []byte("External invented line"))
	put(t, filepath.Join(root, "folder.png"), picture(t, 30))
	track, err := Read(audio, cache)
	if err != nil {
		t.Fatal(err)
	}
	if track.Title != "Synthetic title" || track.Artist != "Performer" || track.AlbumArtist != "Album performer" || track.Number != 3 || track.DurationMS < 50 {
		t.Fatalf("wrong embedded metadata: %+v", track)
	}
	if track.ID != TrackID(track.Title, "Album performer", track.Album, track.DurationMS) {
		t.Fatal("legacy MP3 identity artist changed")
	}
	if track.Lyrics != "[00:00]Invented embedded line" {
		t.Fatal("external lyrics replaced embedded lyrics")
	}
	data, err := os.ReadFile(track.Cover)
	if err != nil || !bytes.Equal(data, art) {
		t.Fatal("external art replaced embedded art", err)
	}
}

func TestBoundedMetadataAndSidecarFailures(t *testing.T) {
	root := t.TempDir()
	audio := filepath.Join(root, "safe.wav")
	put(t, audio, silentWAV())
	put(t, filepath.Join(root, "safe.png"), []byte("invalid image"))
	put(t, filepath.Join(root, "cover.PNG"), picture(t, 4))
	track, err := Read(audio, filepath.Join(root, "cache"))
	if err != nil || track.Cover == "" {
		t.Fatal("invalid image blocked fallback", err)
	}
	bad := filepath.Join(root, "bad.flac")
	raw := append([]byte("fLaC"), []byte{0, 0, 0, 34}...)
	stream := make([]byte, 34)
	binary.BigEndian.PutUint64(stream[10:18], uint64(8000)<<44|8000)
	raw = append(raw, stream...)
	raw = append(raw, 0x86, 0xff, 0xff, 0xff, 0)
	put(t, bad, raw)
	if _, err := Read(bad, filepath.Join(root, "cache")); err == nil {
		t.Fatal("unbounded/truncated FLAC metadata accepted")
	}
	huge := filepath.Join(root, "oversized.mp3")
	put(t, huge, append([]byte{'I', 'D', '3', 4, 0, 0}, safe32(maxMetadata+1)...))
	if _, err := Read(huge, filepath.Join(root, "cache")); err == nil {
		t.Fatal("oversized ID3 accepted")
	}
}

func TestContainerMetadata(t *testing.T) {
	root := t.TempDir()
	cache := filepath.Join(root, "cache")
	stream := make([]byte, 34)
	binary.BigEndian.PutUint64(stream[10:18], uint64(8000)<<44|8000)
	comment := comments("TITLE=Invented FLAC", "ARTIST=Test artist", "LYRICS=[00:00]Original test text")
	flac := append([]byte("fLaC"), []byte{0, 0, 0, 34}...)
	flac = append(flac, stream...)
	flac = append(flac, 0x84, byte(len(comment)>>16), byte(len(comment)>>8), byte(len(comment)))
	flac = append(flac, comment...)
	flac = append(flac, 0)
	movieHeader := make([]byte, 20)
	binary.BigEndian.PutUint32(movieHeader[12:16], 8000)
	binary.BigEndian.PutUint32(movieHeader[16:20], 8000)
	list := append(item("\xa9nam", []byte("Invented MP4")), item("\xa9lyr", []byte("[00:00]MP4 test line"))...)
	mp4 := append(atom("ftyp", []byte("M4A \x00\x00\x00\x00M4A ")), atom("moov", append(atom("mvhd", movieHeader), atom("udta", atom("meta", append(make([]byte, 4), atom("ilst", list)...)))...))...)
	opusHead := make([]byte, 19)
	copy(opusHead, "OpusHead")
	opusHead[8] = 1
	opusHead[9] = 1
	binary.LittleEndian.PutUint16(opusHead[10:12], 312)
	opusComment := append([]byte("OpusTags"), comments("TITLE=Invented Opus", "LYRICS=[00:00]Opus test line")...)
	oggPage := func(packet []byte, granule uint64) []byte {
		header := make([]byte, 27)
		copy(header, "OggS")
		binary.LittleEndian.PutUint64(header[6:14], granule)
		binary.LittleEndian.PutUint32(header[14:18], 1)
		header[26] = 1
		return append(append(header, byte(len(packet))), packet...)
	}
	opus := append(oggPage(opusHead, 0), oggPage(opusComment, 0)...)
	opus = append(opus, oggPage([]byte{0}, 48312)...)
	wavInfo := append([]byte("INFO"), chunk("INAM", []byte("Invented WAV\x00"))...)
	tests := []struct {
		name, title, lyrics string
		data                []byte
	}{{"one.flac", "Invented FLAC", "[00:00]Original test text", flac}, {"two.m4a", "Invented MP4", "[00:00]MP4 test line", mp4}, {"three.opus", "Invented Opus", "[00:00]Opus test line", opus}, {"four.wav", "Invented WAV", "", silentWAV(chunk("LIST", wavInfo))}}
	for _, test := range tests {
		t.Run(test.name, func(t *testing.T) {
			path := filepath.Join(root, test.name)
			put(t, path, test.data)
			track, err := Read(path, cache)
			if err != nil {
				t.Fatal(err)
			}
			if track.Title != test.title || track.Lyrics != test.lyrics || track.DurationMS != 1000 {
				t.Fatalf("unexpected container data: %+v", track)
			}
		})
	}
}

func TestScanCancellationPartialResultsAndLinks(t *testing.T) {
	root := t.TempDir()
	cache := filepath.Join(root, "cache")
	nested := filepath.Join(root, "nested")
	if err := os.Mkdir(nested, 0700); err != nil {
		t.Fatal(err)
	}
	put(t, filepath.Join(nested, "good.wav"), silentWAV())
	put(t, filepath.Join(root, "broken.mp3"), []byte("not an audio file"))
	outside := t.TempDir()
	put(t, filepath.Join(outside, "secret.wav"), silentWAV())
	if err := os.Symlink(outside, filepath.Join(root, "linked")); err != nil {
		t.Log("symlinks unavailable:", err)
	}
	if err := os.Symlink(filepath.Join(nested, "good.wav"), filepath.Join(root, "linked.wav")); err == nil {
		if _, err := Read(filepath.Join(root, "linked.wav"), cache); err == nil {
			t.Fatal("Read followed an audio symlink")
		}
	}
	tracks, err := Scan(t.Context(), root, cache)
	if len(tracks) != 1 || err == nil || !strings.Contains(err.Error(), "broken.mp3") {
		t.Fatalf("partial results lost: %d, %v", len(tracks), err)
	}
	ctx, cancel := context.WithCancel(t.Context())
	cancel()
	if _, err := Scan(ctx, root, cache); !errors.Is(err, context.Canceled) {
		t.Fatal("cancellation lost", err)
	}
	if tracks[0].Added <= 0 || tracks[0].Added > time.Now().UnixMilli() {
		t.Fatal("Added is not UnixMilli")
	}
}

func TestUTF16BigEndianAndSyncedLyrics(t *testing.T) {
	if got := decodeText([]byte{0xfe, 0xff, 0, 91, 0, 48, 0, 93, 0x4e, 0x2d}, 3); got != "[0]中" {
		t.Fatalf("UTF-16BE = %q", got)
	}
	data := append([]byte{3, 'e', 'n', 'g', 2, 1, 0}, []byte("Invented timed line\x00")...)
	data = append(data, big32(1234)...)
	var metadata audioMetadata
	if err := parseID3(id3Tag(id3Frame("SYLT", data)), &metadata); err != nil {
		t.Fatal(err)
	}
	if metadata.track.Lyrics != "[00:01.234]Invented timed line\n" {
		t.Fatalf("synced lyric = %q", metadata.track.Lyrics)
	}
}
