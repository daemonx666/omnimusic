package importer

import (
	"context"
	"crypto/sha256"
	"encoding/hex"
	"errors"
	"io"
	"io/fs"
	"net/url"
	"path"
	"strings"

	"github.com/daemonx666/omnimusic/internal/library"
	"github.com/daemonx666/omnimusic/internal/metadata"
	"github.com/nsgo-dev/nsgo/core"
)

// The old Android client persisted local tree URIs. Never probe a cloud
// provider, request a new permission, or infer a grant from a file path.
func LocalTreeToken(root string) string {
	token, ok := strings.CutPrefix(root, "@tree:")
	if !ok || len(token) > 4096 || strings.ContainsAny(token, "?#\r\n\t") {
		return ""
	}
	encoded, ok := strings.CutPrefix(token, "content://com.android.externalstorage.documents/tree/")
	if !ok || encoded == "" || strings.Contains(encoded, "/") {
		return ""
	}
	document, err := url.PathUnescape(encoded)
	if err != nil || strings.ContainsAny(document, "\x00\r\n\\") {
		return ""
	}
	volume, folder, ok := strings.Cut(document, ":")
	if !ok || volume == "" || strings.Contains(volume, "/") || folder == "." || !fs.ValidPath(folder) {
		return ""
	}
	return token
}

// ArtworkReport contains counts only. Never expose URIs, track names or tokens.
type ArtworkReport struct {
	Audio, Documents, Pictures, Matches, Opened, Unreadable, Invalid int
	Unsaved                                                          int
}

// Match the exact Android document IDs stored by 1.0. MediaURI only reads the
// entry's handle. The audio itself is never opened, materialized or replaced.
func LegacyArtwork(ctx context.Context, d core.Directory, docIDs map[string]string, covers string, report *ArtworkReport) (map[string]string, error) {
	if report == nil {
		report = &ArtworkReport{}
	}
	out := make(map[string]string)
	if len(docIDs) == 0 {
		return out, nil
	}
	if d.Token == "" || LocalTreeToken("@tree:"+d.Token) != d.Token || d.Path != "" || d.FS == nil {
		return out, fs.ErrPermission
	}
	remaining := 32 << 20
	count, images := 0, 0
	seen := map[string]string{}
	load := func(name string) string {
		if cached, ok := seen[name]; ok {
			return cached
		}
		seen[name] = ""
		if remaining <= 0 || images >= 64 || ctx.Err() != nil {
			return ""
		}
		images++
		report.Opened++
		f, err := d.Open(name)
		if err != nil {
			report.Unreadable++
			return ""
		}
		defer f.Close()
		limit := min(remaining, 8<<20)
		data, err := io.ReadAll(io.LimitReader(f, int64(limit+1)))
		remaining -= len(data)
		if err != nil || len(data) > limit || ctx.Err() != nil {
			report.Unreadable++
			return ""
		}
		file, err := metadata.SaveCover(covers, data)
		if err != nil {
			if errors.Is(err, metadata.ErrCoverInvalidImage) {
				report.Invalid++
			} else {
				report.Unsaved++
			}
			return ""
		}
		seen[name] = file
		return file
	}
	var list func(string, int) error
	list = func(parent string, depth int) error {
		if err := ctx.Err(); err != nil {
			return err
		}
		if depth > 64 {
			return errors.New("previous directory is too deep")
		}
		entries, err := d.ReadDir(parent)
		if err != nil {
			return err
		}
		count += len(entries)
		if count > MaxEntries {
			return errors.New("previous directory is too large")
		}
		var tracks, pictures, subdirs []string
		for _, e := range entries {
			if !validName(e.Name(), false) || e.Type()&fs.ModeSymlink != 0 {
				continue
			}
			name := path.Join(parent, e.Name())
			switch {
			case e.IsDir():
				subdirs = append(subdirs, name)
			case !e.Type().IsRegular():
				continue
			case audioName(name):
				tracks = append(tracks, name)
			default:
				switch strings.ToLower(path.Ext(name)) {
				case ".jpg", ".jpeg", ".png":
					pictures = append(pictures, name)
				}
			}
		}
		report.Audio += len(tracks)
		report.Pictures += len(pictures)
		if len(pictures) > 0 {
			for _, song := range tracks {
				if err := ctx.Err(); err != nil {
					return err
				}
				raw, err := d.MediaURI(song)
				if err != nil {
					continue
				}
				report.Documents++
				encoded, ok := strings.CutPrefix(raw, d.Token+"/document/")
				if !ok || encoded == "" || strings.ContainsAny(encoded, "/?#") {
					continue
				}
				id, err := url.PathUnescape(encoded)
				if err != nil {
					continue
				}
				sum := sha256.Sum256([]byte(id))
				track := docIDs[hex.EncodeToString(sum[:])]
				if track == "" || out[track] != "" {
					continue
				}
				report.Matches++
				for _, name := range library.CoverCandidates(song, pictures) {
					if file := load(name); file != "" {
						out[track] = file
						break
					}
				}
			}
		}
		for _, sub := range subdirs {
			if len(out) >= len(docIDs) || remaining <= 0 || images >= 64 {
				break
			}
			if err := list(sub, depth+1); err != nil {
				return err
			}
		}
		return nil
	}
	err := list(".", 0)
	return out, err
}
