package importer

import (
	"bytes"
	"crypto/sha256"
	"fmt"
	"image"
	"image/png"
	"io/fs"
	"net/url"
	"os"
	"slices"
	"testing"
	"testing/fstest"

	"github.com/nsgo-dev/nsgo/core"
)

const localTree = "content://com.android.externalstorage.documents/tree/primary%3AMusic%2FTest"

type oldAudioTree struct {
	fstest.MapFS
	opened []string
}

func (tree *oldAudioTree) MediaURI(name string) (string, error) {
	return localTree + "/document/" + url.PathEscape("primary:Music/Test/"+name), nil
}
func (tree *oldAudioTree) Open(name string) (fs.File, error) {
	tree.opened = append(tree.opened, name)
	return tree.MapFS.Open(name)
}

func TestOldAndroidGrantRecoversOnlyExactLocalArtwork(t *testing.T) {
	if LocalTreeToken("@tree:"+localTree) != localTree {
		t.Fatal("valid local tree was lost")
	}
	for _, bad := range []string{"@tree:content://cloud.example/tree/primary%3AA", "@tree:" + localTree + "?key=1", "@tree:" + localTree + "%2F..%2Foutside", "@media", "@tree:content://com.android.externalstorage.documents/tree/primary%3A"} {
		if LocalTreeToken(bad) != "" {
			t.Fatal("unexpected tree accepted")
		}
	}
	var img bytes.Buffer
	if err := png.Encode(&img, image.NewRGBA(image.Rect(0, 0, 32, 32))); err != nil {
		t.Fatal(err)
	}
	tree := &oldAudioTree{MapFS: fstest.MapFS{"A/新曲.wav": {}, "A/COVER.PNG": {Data: img.Bytes()}, "B/新曲.wav": {}, "B/Cover.png": {Data: img.Bytes()}}}
	key := fmt.Sprintf("%x", sha256.Sum256([]byte("primary:Music/Test/A/新曲.wav")))
	d := core.Directory{FS: tree, Token: localTree}
	var report ArtworkReport
	out, err := LegacyArtwork(t.Context(), d, map[string]string{key: "l:track"}, t.TempDir(), &report)
	if report.Matches != 1 || report.Opened != 1 || report.Invalid != 0 || report.Unreadable != 0 {
		t.Fatalf("lookup report=%+v", report)
	}
	if err != nil || len(out) != 1 || !slices.Equal(tree.opened, []string{"A/COVER.PNG"}) {
		t.Fatalf("artwork=%v opened=%v err=%v", out, tree.opened, err)
	}
	if data, err := os.ReadFile(out["l:track"]); err != nil || !bytes.Equal(data, img.Bytes()) {
		t.Fatal("wrong artwork bytes")
	}
	d.Token = localTree + "2"
	out, err = LegacyArtwork(t.Context(), d, map[string]string{key: "l:track"}, t.TempDir(), nil)
	if err != nil || len(out) != 0 || len(tree.opened) != 1 {
		t.Fatal("mismatched grant allowed reading artwork")
	}
}
