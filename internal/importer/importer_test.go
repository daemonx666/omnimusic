package importer

import (
	"bytes"
	"context"
	"encoding/binary"
	"errors"
	"image"
	"image/color"
	"image/png"
	"io"
	"io/fs"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"testing/fstest"

	"github.com/nsgo-dev/nsgo/core"
)

// Only silence, a 1-pixel test image and invented lyric text are used here.
func silence() []byte {
	data := make([]byte, 44+8000)
	copy(data, "RIFF")
	binary.LittleEndian.PutUint32(data[4:], uint32(len(data)-8))
	copy(data[8:], "WAVEfmt ")
	binary.LittleEndian.PutUint32(data[16:], 16)
	binary.LittleEndian.PutUint16(data[20:], 1)
	binary.LittleEndian.PutUint16(data[22:], 1)
	binary.LittleEndian.PutUint32(data[24:], 8000)
	binary.LittleEndian.PutUint32(data[28:], 8000)
	binary.LittleEndian.PutUint16(data[32:], 1)
	binary.LittleEndian.PutUint16(data[34:], 8)
	copy(data[36:], "data")
	binary.LittleEndian.PutUint32(data[40:], 8000)
	for i := 44; i < len(data); i++ {
		data[i] = 128
	}
	return data
}
func picture(t *testing.T) []byte {
	t.Helper()
	img := image.NewRGBA(image.Rect(0, 0, 1, 1))
	img.Set(0, 0, color.RGBA{R: 20, A: 255})
	var buf bytes.Buffer
	if err := png.Encode(&buf, img); err != nil {
		t.Fatal(err)
	}
	return buf.Bytes()
}
func virtual(name string, data []byte) core.File {
	return core.File{Name: name, Size: int64(len(data)), Opener: func() (io.ReadCloser, error) { return io.NopCloser(bytes.NewReader(data)), nil }}
}
func write(t *testing.T, name string, data []byte) {
	t.Helper()
	if err := os.WriteFile(name, data, 0600); err != nil {
		t.Fatal(err)
	}
}
func noPending(t *testing.T, dir string) {
	t.Helper()
	matches, err := filepath.Glob(filepath.Join(dir, "imports", "pending-*"))
	if err != nil || len(matches) != 0 {
		t.Fatalf("pending leftovers %v: %v", matches, err)
	}
}

func TestFilesKeepPermanentPathsAndReadSiblings(t *testing.T) {
	root, data := t.TempDir(), t.TempDir()
	audio := filepath.Join(root, "fixture.wav")
	write(t, audio, silence())
	write(t, filepath.Join(root, "fixture.lrc"), []byte("[00:00.00]Invented fixture text"))
	write(t, filepath.Join(root, "cover.png"), picture(t))
	tracks, err := Files(context.Background(), []core.File{{Name: "fixture.wav", Path: audio}, {Name: "fixture.wav", Path: audio}}, data)
	if err != nil || len(tracks) != 1 {
		t.Fatalf("tracks %v error %v", tracks, err)
	}
	if tr := tracks[0]; tr.Path != audio || !strings.Contains(tr.Lyrics, "Invented") || tr.Cover == "" || !strings.HasPrefix(tr.Cover, filepath.Join(data, "covers")) {
		t.Fatalf("track %+v", tr)
	}
	if _, err := os.Stat(filepath.Join(data, "imports")); !os.IsNotExist(err) {
		t.Fatal("permanent path unnecessarily copied")
	}
}

func TestPathlessFilesPersistAndDeduplicateAcrossImports(t *testing.T) {
	data := t.TempDir()
	files := []core.File{virtual("fixture.wav", silence()), virtual("fixture.lrc", []byte("[00:00.00]Made up fixture")), virtual("cover.png", picture(t))}
	first, err := Files(context.Background(), files, data)
	if err != nil || len(first) != 1 {
		t.Fatalf("first %v %v", first, err)
	}
	if strings.Contains(first[0].Path, "pending-") || first[0].Lyrics == "" || first[0].Cover == "" {
		t.Fatalf("unfinished import %+v", first[0])
	}
	if _, err := os.Stat(first[0].Path); err != nil {
		t.Fatal(err)
	}
	second, err := Files(context.Background(), files, data)
	if err != nil || len(second) != 1 || first[0].Path != second[0].Path {
		t.Fatalf("repeat %v %v", second, err)
	}
	objects, err := os.ReadDir(filepath.Join(data, "imports", "objects"))
	if err != nil || len(objects) != 1 {
		t.Fatalf("objects %d: %v", len(objects), err)
	}
	noPending(t, data)
}

func TestTemporaryPickerFileGetsDurableCopyAndKeepsSource(t *testing.T) {
	root, data := t.TempDir(), t.TempDir()
	original := filepath.Join(root, "provider-copy.wav")
	write(t, original, silence())
	write(t, filepath.Join(root, "provider-copy.lrc"), []byte("[00:00.00]Temporary fixture text"))
	write(t, filepath.Join(root, "folder.png"), picture(t))
	tracks, err := Files(context.Background(), []core.File{{Name: "Visible Name.wav", Path: original, Temporary: true}}, data)
	if err != nil || len(tracks) != 1 {
		t.Fatalf("temporary %v: %v", tracks, err)
	}
	if tracks[0].Path == original || filepath.Base(tracks[0].Path) != "Visible Name.wav" || tracks[0].Lyrics == "" || tracks[0].Cover == "" {
		t.Fatalf("copy %+v", tracks[0])
	}
	if source, err := os.ReadFile(original); err != nil || !bytes.Equal(source, silence()) {
		t.Fatal("source changed or removed")
	}
}

func TestPathlessDirectoryKeepsNestedCompanionsAndSkipsUnrelatedFiles(t *testing.T) {
	data := t.TempDir()
	dir := core.Directory{Name: "Fixtures", FS: fstest.MapFS{
		"Album/fixture.wav": {Data: silence()}, "Album/fixture.lrc": {Data: []byte("[00:00.00]Nested fixture")}, "Album/cover.png": {Data: picture(t)},
		"ignore.txt": {Data: []byte("not imported")}, "linked.wav": {Data: []byte("Album/fixture.wav"), Mode: fs.ModeSymlink},
	}}
	tracks, err := Directory(context.Background(), dir, data)
	if err != nil || len(tracks) != 1 {
		t.Fatalf("directory %v: %v", tracks, err)
	}
	if tr := tracks[0]; !strings.Contains(tr.Path, filepath.Join("Album", "fixture.wav")) || tr.Lyrics == "" || tr.Cover == "" {
		t.Fatalf("nested %+v", tr)
	}
	if _, err := os.Stat(filepath.Join(filepath.Dir(filepath.Dir(tracks[0].Path)), "ignore.txt")); !os.IsNotExist(err) {
		t.Fatal("unrelated file copied")
	}
	noPending(t, data)
}

func TestLocalDirectoryReferencesSource(t *testing.T) {
	root := t.TempDir()
	write(t, filepath.Join(root, "fixture.wav"), silence())
	tracks, err := Directory(context.Background(), core.Directory{Path: root}, t.TempDir())
	if err != nil || len(tracks) != 1 || tracks[0].Path != filepath.Join(root, "fixture.wav") {
		t.Fatalf("local %v: %v", tracks, err)
	}
}

func TestPartialSuccessReportsInvalidAudioAndDoesNotCommitIt(t *testing.T) {
	data := t.TempDir()
	tracks, err := Files(context.Background(), []core.File{virtual("good.wav", silence()), virtual("bad.wav", []byte("invalid bytes"))}, data)
	if err == nil || len(tracks) != 1 || !strings.Contains(err.Error(), "bad.wav") {
		t.Fatalf("partial %v: %v", tracks, err)
	}
	if _, err := os.Stat(filepath.Join(filepath.Dir(tracks[0].Path), "bad.wav")); !os.IsNotExist(err) {
		t.Fatal("invalid audio occupied permanent import storage")
	}
	noPending(t, data)
}

type cancelReader struct {
	cancel context.CancelFunc
	data   []byte
}

func (r *cancelReader) Read(buf []byte) (int, error) {
	n := copy(buf, r.data)
	r.data = r.data[n:]
	r.cancel()
	return n, nil
}
func (*cancelReader) Close() error { return nil }

func TestCancellationNeverPublishesPartialPaths(t *testing.T) {
	data := t.TempDir()
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	file := core.File{Name: "cancel.wav", Size: -1, Opener: func() (io.ReadCloser, error) { return &cancelReader{cancel: cancel, data: silence()}, nil }}
	tracks, err := Files(ctx, []core.File{file}, data)
	if !errors.Is(err, context.Canceled) || len(tracks) != 0 {
		t.Fatalf("canceled %v: %v", tracks, err)
	}
	noPending(t, data)
	objects, err := os.ReadDir(filepath.Join(data, "imports", "objects"))
	if err != nil || len(objects) != 0 {
		t.Fatal("cancellation committed a bundle")
	}
}

func TestInvalidNamesNeverOpenSources(t *testing.T) {
	for _, name := range []string{"../escape.wav", "/escape.wav", "a\\escape.wav", "C:escape.wav", "CON.wav", "trailing .wav ", "a/../../escape.wav"} {
		t.Run(name, func(t *testing.T) {
			opened := false
			file := core.File{Name: name, Opener: func() (io.ReadCloser, error) { opened = true; return io.NopCloser(bytes.NewReader(silence())), nil }}
			tracks, err := Files(context.Background(), []core.File{file}, t.TempDir())
			if err == nil || len(tracks) != 0 || opened {
				t.Fatalf("unsafe name accepted: %v %v opened=%v", tracks, err, opened)
			}
		})
	}
}

func TestOversizeIsRejectedBeforeOpeningAndDoesNotBlockGoodFiles(t *testing.T) {
	data := t.TempDir()
	opened := false
	large := core.File{Name: "huge.wav", Size: MaxFileBytes + 1, Opener: func() (io.ReadCloser, error) { opened = true; return nil, errors.New("must not open") }}
	tracks, err := Files(context.Background(), []core.File{large, virtual("good.wav", silence())}, data)
	if err == nil || len(tracks) != 1 || opened {
		t.Fatalf("oversize %v: %v opened=%v", tracks, err, opened)
	}
	noPending(t, data)
}

func TestCaseInsensitiveCollisionIsExplicit(t *testing.T) {
	tracks, err := Files(context.Background(), []core.File{virtual("Same.wav", silence()), virtual("same.WAV", silence())}, t.TempDir())
	if len(tracks) != 1 || err == nil || !strings.Contains(err.Error(), "重复") {
		t.Fatalf("collision %v: %v", tracks, err)
	}
}

func TestImportStoreRefusesSymlinks(t *testing.T) {
	data, target := t.TempDir(), t.TempDir()
	if err := os.Symlink(target, filepath.Join(data, "imports")); err != nil {
		t.Skipf("symlink unavailable: %v", err)
	}
	tracks, err := Files(context.Background(), []core.File{virtual("fixture.wav", silence())}, data)
	if err == nil || len(tracks) != 0 {
		t.Fatalf("linked store %v: %v", tracks, err)
	}
	entries, readErr := os.ReadDir(target)
	if readErr != nil || len(entries) != 0 {
		t.Fatal("import wrote through a symlink")
	}
}

func TestDuplicateImportRefusesCorruptedExistingCopy(t *testing.T) {
	data := t.TempDir()
	file := virtual("fixture.wav", silence())
	tracks, err := Files(context.Background(), []core.File{file}, data)
	if err != nil || len(tracks) != 1 {
		t.Fatalf("initial %v: %v", tracks, err)
	}
	corrupt := silence()
	corrupt[len(corrupt)-1] = 0
	write(t, tracks[0].Path, corrupt)
	again, err := Files(context.Background(), []core.File{file}, data)
	if err == nil || len(again) != 0 || !strings.Contains(err.Error(), "校验失败") {
		t.Fatalf("corruption %v: %v", again, err)
	}
	noPending(t, data)
}

func TestPathlessCUEPreservesAllSegmentsAndRemapsSheet(t *testing.T) {
	data := t.TempDir()
	cue := []byte("TITLE \"Invented fixture album\"\nFILE \"fixture.wav\" WAVE\n TRACK 01 AUDIO\n TITLE \"Fixture part one\"\n INDEX 01 00:00:00\n TRACK 02 AUDIO\n TITLE \"Fixture part two\"\n INDEX 01 00:00:30\n")
	files := []core.File{virtual("fixture.wav", silence()), virtual("fixture.cue", cue)}
	tracks, err := Files(context.Background(), files, data)
	if err != nil || len(tracks) != 2 {
		t.Fatalf("cue import %v: %v", tracks, err)
	}
	if tracks[0].Path != tracks[1].Path || tracks[0].CueStartMS != 0 || tracks[0].CueEndMS != 400 || tracks[1].CueStartMS != 400 || tracks[1].CueEndMS != 1000 {
		t.Fatalf("cue intervals %+v", tracks)
	}
	for _, track := range tracks {
		if track.CueSheet == "" || strings.Contains(track.CueSheet, "pending-") {
			t.Fatalf("cue sheet left in staging: %+v", track)
		}
		if _, err := os.Stat(track.CueSheet); err != nil {
			t.Fatal(err)
		}
	}
	again, err := Files(context.Background(), files, data)
	if err != nil || len(again) != 2 || again[0].Path != tracks[0].Path {
		t.Fatalf("cue repeated import %v: %v", again, err)
	}
	noPending(t, data)
}
