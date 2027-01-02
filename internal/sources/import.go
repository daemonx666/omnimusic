package sources

import (
	"bufio"
	"context"
	"crypto/rand"
	"crypto/sha256"
	"encoding/hex"
	"errors"
	"fmt"
	"io"
	"io/fs"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"time"

	"github.com/daemonx666/omnimusic/internal/library"
)

const maxImportBytes = 128 << 20
const maxCacheBytes = 1 << 30

var ErrUnknownItem = errors.New("reload the personal source before importing this item")
var ErrStreamOnly = errors.New("this entry is stream-only or its server prohibits downloading")

type rememberedCatalog struct {
	items   map[string]Item
	touched time.Time
}

var catalogs = struct {
	sync.Mutex
	entries map[[32]byte]rememberedCatalog
}{entries: map[[32]byte]rememberedCatalog{}}
var importGate = make(chan struct{}, 1)

func sourceFingerprint(source Source) [32]byte {
	return sha256.Sum256([]byte(strings.ToLower(strings.TrimSpace(source.Kind)) + "\x00" + strings.TrimSpace(source.URL) + "\x00" + source.Username + "\x00" + source.Password))
}
func remember(source Source, items []Item) {
	catalogs.Lock()
	defer catalogs.Unlock()
	key := sourceFingerprint(source)
	if _, exists := catalogs.entries[key]; !exists && len(catalogs.entries) >= 16 {
		var oldest [32]byte
		var when time.Time
		for candidate, catalog := range catalogs.entries {
			if when.IsZero() || catalog.touched.Before(when) {
				oldest, when = candidate, catalog.touched
			}
		}
		delete(catalogs.entries, oldest)
	}
	next := rememberedCatalog{items: map[string]Item{}, touched: time.Now()}
	for _, item := range items {
		if item.ID != "" && len(next.items) < maxItems {
			next.items[item.ID] = item
		}
	}
	catalogs.entries[key] = next
}
func known(source Source, item Item) bool {
	catalogs.Lock()
	defer catalogs.Unlock()
	catalog, ok := catalogs.entries[sourceFingerprint(source)]
	if !ok || time.Since(catalog.touched) > 24*time.Hour {
		return false
	}
	original, ok := catalog.items[item.ID]
	return ok && original == item
}

// ExternalHost returns the destination authority that the UI must confirm
// before Import. An empty result means same-origin (or an invalid URL, which
// Import independently rejects). No source authentication follows this host.
func ExternalHost(source Source, item Item) string {
	base, err := validURL(strings.TrimSpace(source.URL), true)
	if err != nil {
		return ""
	}
	media, err := validURL(item.URL, false)
	if err != nil {
		return ""
	}
	if origin(base) == origin(media) {
		return ""
	}
	return strings.ToLower(media.Host)
}

// Import is an explicit download action. The caller must first obtain consent
// for ExternalHost when it is nonempty. Only an unchanged item returned by Load
// in this process is accepted. Reloading is required after an application restart.
func Import(ctx context.Context, source Source, item Item, dataDir string) (library.Track, error) {
	return (Loader{}).Import(ctx, source, item, dataDir)
}
func (loader Loader) Import(ctx context.Context, source Source, item Item, dataDir string) (library.Track, error) {
	if err := ctx.Err(); err != nil {
		return library.Track{}, err
	}
	source.Kind = strings.ToLower(strings.TrimSpace(source.Kind))
	if !known(source, item) {
		return library.Track{}, ErrUnknownItem
	}
	if item.StreamOnly {
		return library.Track{}, ErrStreamOnly
	}
	base, err := validURL(strings.TrimSpace(source.URL), true)
	if err != nil {
		return library.Track{}, errors.New("invalid configured source")
	}
	target, err := validURL(item.URL, false)
	if err != nil {
		return library.Track{}, errors.New("import requires an HTTPS media URL")
	}
	if (source.Kind == "webdav" || source.Kind == "subsonic" || source.Kind == "jellyfin") && origin(base) != origin(target) {
		return library.Track{}, ErrRedirect
	}
	select {
	case importGate <- struct{}{}:
		defer func() { <-importGate }()
	case <-ctx.Done():
		return library.Track{}, ctx.Err()
	}
	root, err := filepath.Abs(dataDir)
	if err != nil {
		return library.Track{}, errors.New("invalid authorized cache directory")
	}
	if err := privateDirectory(root); err != nil {
		return library.Track{}, err
	}
	cache := filepath.Join(root, "personal-imports")
	if err := privateDirectory(cache); err != nil {
		return library.Track{}, err
	}
	covers := filepath.Join(cache, "covers")
	if err := privateDirectory(covers); err != nil {
		return library.Track{}, err
	}
	size, err := cacheSize(cache)
	if err != nil {
		return library.Track{}, err
	}
	prefixHash := sha256.Sum256([]byte(item.ID))
	prefix := hex.EncodeToString(prefixHash[:16]) + "-"
	entries, err := os.ReadDir(cache)
	if err != nil {
		return library.Track{}, errors.New("unable to inspect personal import cache")
	}
	for _, entry := range entries {
		if !entry.Type().IsRegular() || !strings.HasPrefix(entry.Name(), prefix) {
			continue
		}
		cached := filepath.Join(cache, entry.Name())
		if track, err := library.Read(cached, covers); err == nil {
			return retainIdentity(track, item), nil
		}
	}
	budget := min(int64(maxImportBytes), int64(maxCacheBytes)-size-maxResponse*2)
	if budget <= 0 {
		return library.Track{}, ErrLimit
	}
	response, err := loader.request(ctx, source, base, target, 2*time.Minute)
	if err != nil {
		return library.Track{}, err
	}
	defer response.Body.Close()
	if response.StatusCode != 200 {
		return library.Track{}, fmt.Errorf("personal download returned HTTP %d", response.StatusCode)
	}
	if response.ContentLength > budget {
		return library.Track{}, ErrLimit
	}
	mediaType := strings.ToLower(strings.Split(response.Header.Get("Content-Type"), ";")[0])
	if strings.Contains(mediaType, "mpegurl") || strings.Contains(mediaType, "scpls") || strings.Contains(mediaType, "html") || strings.Contains(mediaType, "json") || strings.Contains(mediaType, "xml") {
		return library.Track{}, ErrStreamOnly
	}
	input := bufio.NewReaderSize(response.Body, 65536)
	header, peekErr := input.Peek(64)
	if peekErr != nil && !errors.Is(peekErr, io.EOF) {
		return library.Track{}, ErrRequest
	}
	extension := audioExtension(header)
	if extension == "" {
		return library.Track{}, errors.New("download is not a supported standalone audio file")
	}
	random := make([]byte, 16)
	if _, err := rand.Read(random); err != nil {
		return library.Track{}, errors.New("unable to create private import name")
	}
	name := prefix + hex.EncodeToString(random) + extension
	stage := filepath.Join(cache, ".pending-"+name)
	destination := filepath.Join(cache, name)
	output, err := os.OpenFile(stage, os.O_CREATE|os.O_EXCL|os.O_WRONLY, 0600)
	if err != nil {
		return library.Track{}, errors.New("unable to create private import file")
	}
	created, statErr := output.Stat()
	if statErr != nil {
		_ = output.Close()
		return library.Track{}, errors.New("unable to identify newly created import file")
	}
	cleanup := func() error {
		current, err := os.Lstat(stage)
		if errors.Is(err, os.ErrNotExist) {
			return nil
		}
		if err != nil || !current.Mode().IsRegular() || !os.SameFile(created, current) {
			return errors.New("pending import ownership changed; existing file was preserved")
		}
		// Only the exclusive, uncommitted file created by this invocation is removed.
		if err := os.Remove(stage); err != nil {
			return errors.New("unable to reclaim this invocation's pending import")
		}
		return nil
	}
	count, copyErr := io.Copy(output, io.LimitReader(input, budget+1))
	closeErr := output.Close()
	fail := func(err error) (library.Track, error) { return library.Track{}, errors.Join(err, cleanup()) }
	if copyErr != nil || closeErr != nil {
		if ctx.Err() != nil {
			return fail(ctx.Err())
		}
		return fail(ErrRequest)
	}
	if count > budget {
		return fail(ErrLimit)
	}
	if response.ContentLength >= 0 && count != response.ContentLength {
		return fail(errors.New("personal audio download was incomplete"))
	}
	track, err := library.Read(stage, "")
	if err != nil {
		return fail(errors.New("downloaded file has no supported audio metadata or structure"))
	}
	if ctx.Err() != nil {
		return fail(ctx.Err())
	}
	// The final name contains 128 random bits and is never intentionally reused.
	// A collision never replaces another file and only reclaims our pending copy.
	if _, err := os.Lstat(destination); !errors.Is(err, os.ErrNotExist) {
		return fail(errors.New("personal import destination already exists"))
	}
	if err := os.Rename(stage, destination); err != nil {
		return fail(errors.New("unable to commit personal import file"))
	}
	track.Path = destination
	// Artwork is cached only after commit; failures cannot leave new cover files.
	if withCover, err := library.Read(destination, covers); err == nil {
		track = withCover
	}
	return retainIdentity(track, item), nil
}
func retainIdentity(track library.Track, item Item) library.Track {
	track.ID = item.ID
	if item.Title != "" {
		track.Title = item.Title
	}
	if item.Artist != "" {
		track.Artist = item.Artist
	}
	if item.Album != "" {
		track.Album = item.Album
	}
	return track
}
func privateDirectory(path string) error {
	if err := os.MkdirAll(path, 0700); err != nil {
		return errors.New("unable to create personal import cache")
	}
	info, err := os.Lstat(path)
	if err != nil || !info.IsDir() || info.Mode()&os.ModeSymlink != 0 {
		return errors.New("personal import cache must be a directory without links")
	}
	return nil
}
func cacheSize(root string) (int64, error) {
	var total int64
	err := filepath.WalkDir(root, func(path string, entry fs.DirEntry, walkErr error) error {
		if walkErr != nil {
			return errors.New("unable to inspect personal import cache")
		}
		if entry.Type()&os.ModeSymlink != 0 {
			return errors.New("personal import cache contains an unexpected link")
		}
		if entry.IsDir() {
			return nil
		}
		if !entry.Type().IsRegular() {
			return errors.New("personal import cache contains a nonregular file")
		}
		info, err := entry.Info()
		if err != nil {
			return errors.New("unable to inspect personal import file")
		}
		total += info.Size()
		if total > maxCacheBytes {
			return ErrLimit
		}
		return nil
	})
	return total, err
}
func audioExtension(header []byte) string {
	if len(header) >= 12 && string(header[:4]) == "RIFF" && string(header[8:12]) == "WAVE" {
		return ".wav"
	}
	if len(header) >= 4 && string(header[:4]) == "fLaC" {
		return ".flac"
	}
	if len(header) >= 4 && string(header[:4]) == "OggS" {
		if strings.Contains(string(header), "OpusHead") {
			return ".opus"
		}
		return ".ogg"
	}
	if len(header) >= 8 && string(header[4:8]) == "ftyp" {
		return ".m4a"
	}
	if len(header) >= 3 && string(header[:3]) == "ID3" {
		return ".mp3"
	}
	if len(header) >= 2 && header[0] == 255 {
		if header[1]&0xf6 == 0xf0 {
			return ".aac"
		}
		if header[1]&0xe0 == 0xe0 {
			return ".mp3"
		}
	}
	return ""
}
