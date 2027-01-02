package catalog

import (
	"context"
	"database/sql"
	"encoding/base64"
	"encoding/json/v2"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"runtime"
	"strings"

	"github.com/daemonx666/omnimusic/internal/library"
)

const legacyAppID = "io.github.daemonx666.omnimusic"
const legacyMigrationState = "legacy.import.v1"
const legacyAuthorizationPrefix = "omnimusic-legacy-permission:"
const legacyMissingPrefix = "omnimusic-legacy-unavailable:"

var ErrLegacyLocation = errors.New("legacy catalog location is outside this application's migration boundary or contains a link")

// LegacyLocationOptions contains explicit paths supplied by the app. This API
// never reads environment variables, probes directories, or discovers user data.
// Paths use the native filesystem convention of the current process.
type LegacyLocationOptions struct{ Platform, Home, RoamingAppData, DataDir string }

func LegacyLocations(options LegacyLocationOptions) []string {
	var out []string
	add := func(path string) {
		if !filepath.IsAbs(path) {
			return
		}
		path = filepath.Clean(path)
		for _, known := range out {
			if sameLegacyLocation(path, known) {
				return
			}
		}
		out = append(out, path)
	}
	if options.DataDir != "" {
		add(filepath.Join(options.DataDir, "music.sqlite"))
	}
	switch options.Platform {
	case "ios":
		if filepath.IsAbs(options.Home) {
			add(filepath.Join(options.Home, "Library", "Application Support", "music.sqlite"))
		}
	case "darwin":
		if filepath.IsAbs(options.Home) {
			home := unsandboxedLegacyHome(filepath.Clean(options.Home))
			add(filepath.Join(home, "Library", "Application Support", legacyAppID, "music.sqlite"))
			add(filepath.Join(home, "Library", "Containers", legacyAppID, "Data", "Library", "Application Support", legacyAppID, "music.sqlite"))
		}
	case "windows":
		if filepath.IsAbs(options.RoamingAppData) {
			add(filepath.Join(options.RoamingAppData, "io.github.daemonx666", "omnimusic", "music.sqlite"))
		}
	}
	return out
}
func unsandboxedLegacyHome(home string) string {
	suffix := filepath.Join("Library", "Containers", legacyAppID, "Data")
	if strings.HasSuffix(home, string(filepath.Separator)+suffix) {
		return strings.TrimSuffix(home, string(filepath.Separator)+suffix)
	}
	return home
}
func sameLegacyLocation(a, b string) bool {
	if runtime.GOOS == "windows" {
		return strings.EqualFold(a, b)
	}
	return a == b
}

// LegacyAuthorizationRequired marks old SAF/MediaStore roots and Apple external
// paths for explicit reauthorization. Token is a migration marker, not an NSGo
// bookmark. Never pass it to OpenDirectory; ask the user to pick the directory.
func LegacyAuthorizationRequired(folder Folder) bool {
	return strings.HasPrefix(folder.Token, legacyAuthorizationPrefix)
}

// LegacyOriginalRoot preserves the exact original root, including @tree: URIs.
func LegacyOriginalRoot(folder Folder) string {
	if !LegacyAuthorizationRequired(folder) {
		return folder.Path
	}
	raw, err := base64.RawURLEncoding.DecodeString(strings.TrimPrefix(folder.Token, legacyAuthorizationPrefix))
	if err != nil {
		return ""
	}
	return string(raw)
}

// LegacyTrackNeedsRelink identifies preserved catalog rows without a recoverable
// local file. The placeholder URI cannot open a local or remote audio resource.
func LegacyTrackNeedsRelink(track library.Track) bool {
	return strings.HasPrefix(track.Path, legacyMissingPrefix)
}

// Bootstrap is deliberately isolated to dir/music.sqlite, including in tests.
// It never consults HOME, APPDATA, or any platform-global location.
func Bootstrap(ctx context.Context, dir string) (*Store, Library, error) {
	return bootstrapLegacy(ctx, dir, nil, false)
}

// BootstrapWithLegacy opts into exact candidate locations. A candidate may be
// music.sqlite or its containing directory. Candidates outside paths derivable
// from DataDir's same-user, same-app layout are rejected before filesystem I/O.
func BootstrapWithLegacy(ctx context.Context, dir string, candidates []string) (*Store, Library, error) {
	return bootstrapLegacy(ctx, dir, candidates, true)
}

func legacyAllowedLocations(dir string) map[string]string {
	allowed := map[string]string{filepath.Join(dir, "music.sqlite"): dir}
	if !sameLegacyLocation(filepath.Base(dir), legacyAppID) {
		return allowed
	}
	parent := filepath.Dir(dir)
	if filepath.Base(parent) == "Application Support" && filepath.Base(filepath.Dir(parent)) == "Library" {
		home := filepath.Dir(filepath.Dir(parent))
		outer := unsandboxedLegacyHome(home)
		allowed[filepath.Join(dir, "music.sqlite")] = outer
		if _, _, container := legacyIOSContainer(filepath.Join(home, "Library", "Application Support", "music.sqlite")); container || runtime.GOOS == "ios" {
			allowed[filepath.Join(home, "Library", "Application Support", "music.sqlite")] = home
		}
		allowed[filepath.Join(outer, "Library", "Application Support", legacyAppID, "music.sqlite")] = outer
		allowed[filepath.Join(outer, "Library", "Containers", legacyAppID, "Data", "Library", "Application Support", legacyAppID, "music.sqlite")] = outer
	} else {
		allowed[filepath.Join(dir, "music.sqlite")] = parent
		allowed[filepath.Join(parent, "io.github.daemonx666", "omnimusic", "music.sqlite")] = parent
	}
	return allowed
}
func validateLegacyCandidates(dir string, candidates []string) ([]string, map[string]string, error) {
	if !filepath.IsAbs(dir) {
		return nil, nil, ErrLegacyLocation
	}
	dir = filepath.Clean(dir)
	allowed := legacyAllowedLocations(dir)
	all := []string{filepath.Join(dir, "music.sqlite")}
	for _, candidate := range candidates {
		if !filepath.IsAbs(candidate) {
			return nil, nil, ErrLegacyLocation
		}
		candidate = filepath.Clean(candidate)
		if filepath.Base(candidate) != "music.sqlite" {
			candidate = filepath.Join(candidate, "music.sqlite")
		}
		anchor := ""
		for permitted, base := range allowed {
			if sameLegacyLocation(candidate, permitted) {
				candidate, anchor = permitted, base
				break
			}
		}
		if anchor == "" {
			return nil, nil, ErrLegacyLocation
		}
		duplicate := false
		for _, old := range all {
			if sameLegacyLocation(old, candidate) {
				duplicate = true
				break
			}
		}
		if !duplicate {
			all = append(all, candidate)
		}
	}
	return all, allowed, nil
}
func legacyRegularFile(path, anchor string) (bool, error) {
	relative, err := filepath.Rel(anchor, path)
	if err != nil || relative == ".." || strings.HasPrefix(relative, ".."+string(filepath.Separator)) {
		return false, ErrLegacyLocation
	}
	current := anchor
	components := append([]string{""}, strings.Split(relative, string(filepath.Separator))...)
	for index, component := range components {
		if component != "" {
			current = filepath.Join(current, component)
		}
		info, err := os.Lstat(current)
		if errors.Is(err, os.ErrNotExist) {
			return false, nil
		}
		if err != nil {
			return false, err
		}
		if info.Mode()&os.ModeSymlink != 0 {
			return false, ErrLegacyLocation
		}
		if index < len(components)-1 && !info.IsDir() {
			return false, ErrLegacyLocation
		}
		if index == len(components)-1 && !info.Mode().IsRegular() {
			return false, ErrLegacyLocation
		}
	}
	return true, nil
}
func legacyDirectorySafe(dir, anchor string) error {
	relative, err := filepath.Rel(anchor, dir)
	if err != nil || relative == ".." || strings.HasPrefix(relative, ".."+string(filepath.Separator)) {
		return ErrLegacyLocation
	}
	current := anchor
	parts := append([]string{""}, strings.Split(relative, string(filepath.Separator))...)
	for _, part := range parts {
		if part != "" && part != "." {
			current = filepath.Join(current, part)
		}
		info, err := os.Lstat(current)
		if errors.Is(err, os.ErrNotExist) {
			return nil
		}
		if err != nil {
			return err
		}
		if !info.IsDir() || info.Mode()&os.ModeSymlink != 0 {
			return ErrLegacyLocation
		}
	}
	return nil
}

func bootstrapLegacy(ctx context.Context, dir string, candidates []string, explicit bool) (*Store, Library, error) {
	if err := ctx.Err(); err != nil {
		return nil, Library{}, err
	}
	paths, anchors, err := validateLegacyCandidates(dir, candidates)
	if err != nil {
		return nil, Library{}, err
	}
	if err := legacyDirectorySafe(filepath.Dir(paths[0]), anchors[paths[0]]); err != nil {
		return nil, Library{}, fmt.Errorf("inspect application data boundary: %w", err)
	}
	store, err := Open(ctx, dir)
	if err != nil {
		return nil, Library{}, err
	}
	fail := func(err error) (*Store, Library, error) { _ = store.Close(); return nil, Library{}, err }
	data, err := store.Load(ctx)
	if err != nil {
		return fail(err)
	}
	var count int
	if err := store.db.QueryRowContext(ctx, "SELECT count(*) FROM state").Scan(&count); err != nil {
		return fail(err)
	}
	var marker string
	err = store.db.QueryRowContext(ctx, "SELECT id FROM state WHERE id=?", legacyMigrationState).Scan(&marker)
	if err != nil && !errors.Is(err, sql.ErrNoRows) {
		return fail(err)
	}
	empty := len(data.Tracks) == 0 && len(data.Bindings) == 0 && len(data.Session.Queue) == 0 && len(data.Session.Likes) == 0 && len(data.Session.History) == 0 && len(data.Session.Lists) == 0 && len(data.Session.Folders) == 0 && len(data.Session.Rules) == 0
	if marker != "" || !empty || !explicit && count != 0 {
		return store, data, nil
	}
	for _, candidate := range paths {
		if err := ctx.Err(); err != nil {
			return fail(err)
		}
		found, err := legacyRegularFile(candidate, anchors[candidate])
		if err != nil {
			return fail(fmt.Errorf("inspect previous application catalog: %w", err))
		}
		if !found {
			continue
		}
		migrated, err := ReadLegacy(ctx, candidate)
		if err != nil {
			return fail(fmt.Errorf("read previous library: %w", err))
		}
		if err := commitLegacy(ctx, store, migrated, candidate); err != nil {
			return fail(err)
		}
		return store, migrated, nil
	}
	return store, data, nil
}
func commitLegacy(ctx context.Context, store *Store, data Library, source string) error {
	tx, err := store.db.BeginTx(ctx, nil)
	if err != nil {
		return err
	}
	defer tx.Rollback()
	put := func(table, id string, value any) error {
		encoded, err := json.Marshal(value)
		if err != nil {
			return err
		}
		_, err = tx.ExecContext(ctx, "INSERT INTO "+table+"(id,data) VALUES(?,?) ON CONFLICT(id) DO UPDATE SET data=excluded.data", id, string(encoded))
		return err
	}
	for _, track := range data.Tracks {
		if track.ID == "" || track.Path == "" || track.Title == "" || track.DurationMS < 0 {
			return errors.New("invalid migrated track")
		}
		if err := put("tracks", track.ID, track); err != nil {
			return err
		}
	}
	for id, binding := range data.Bindings {
		if err := put("bindings", id, binding); err != nil {
			return err
		}
	}
	if err := put("state", "session", data.Session); err != nil {
		return err
	}
	if err := put("state", legacyMigrationState, struct {
		Source string `json:"source"`
	}{Source: source}); err != nil {
		return err
	}
	return tx.Commit()
}
