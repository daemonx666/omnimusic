package library

import (
	"testing"
)

func TestLyricFileEncodings(t *testing.T) {
	for name, data := range map[string][]byte{
		"utf8":    []byte("\ufeff中文"),
		"gbk":     {0xd6, 0xd0, 0xce, 0xc4},
		"utf16le": {0xff, 0xfe, 0x2d, 0x4e, 0x87, 0x65},
		"utf16be": {0xfe, 0xff, 0x4e, 0x2d, 0x65, 0x87},
	} {
		if got := DecodeLyricFile(data); got != "中文" {
			t.Errorf("%s: got %q", name, got)
		}
	}
	for _, bad := range [][]byte{{0xff, 0xfe, 0x12}, {0xff}, {0x00, 0x41}, make([]byte, maxLyrics+1)} {
		if DecodeLyricFile(bad) != "" {
			t.Fatal("corrupt or oversized sidecar accepted")
		}
	}
}

func TestSynchronizedSyllablesKeepWordBoundaries(t *testing.T) {
	data := []byte{3, 'z', 'h', 'o', 2, 1, 0}
	for i, token := range []string{"山", "间", "\n云", "起"} {
		data = append(data, token...)
		data = append(data, 0)
		data = append(data, big32(uint32(i*450))...)
	}
	if got := syncedID3(data); got != "[00:00.000]山<00:00.450>间\n[00:00.900]云<00:01.350>起\n" {
		t.Fatalf("word times were lost: %q", got)
	}
}
