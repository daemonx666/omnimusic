package catalog

import (
	"errors"
	"os"
	"path/filepath"
	"runtime"
	"slices"
	"testing"
)

func TestLegacyLocationsArePureExplicitAndPlatformSpecific(t *testing.T) {
	home := filepath.Join(t.TempDir(), "InventedHome")
	roaming := filepath.Join(home, "Roaming")
	dir := filepath.Join(home, "new-app-data")
	tests := []struct {
		platform string
		want     []string
	}{
		{"ios", []string{filepath.Join(dir, "music.sqlite"), filepath.Join(home, "Library", "Application Support", "music.sqlite")}},
		{"darwin", []string{filepath.Join(dir, "music.sqlite"), filepath.Join(home, "Library", "Application Support", legacyAppID, "music.sqlite"), filepath.Join(home, "Library", "Containers", legacyAppID, "Data", "Library", "Application Support", legacyAppID, "music.sqlite")}},
		{"windows", []string{filepath.Join(dir, "music.sqlite"), filepath.Join(roaming, "io.github.daemonx666", "omnimusic", "music.sqlite")}},
		{"android", []string{filepath.Join(dir, "music.sqlite")}},
	}
	for _, test := range tests {
		got := LegacyLocations(LegacyLocationOptions{Platform: test.platform, Home: home, RoamingAppData: roaming, DataDir: dir})
		if !slices.Equal(got, test.want) {
			t.Errorf("%s paths: %v, want %v", test.platform, got, test.want)
		}
	}
	if _, err := os.Stat(home); !errors.Is(err, os.ErrNotExist) {
		t.Fatal("pure location function touched the filesystem", err)
	}
	if got := LegacyLocations(LegacyLocationOptions{Platform: "darwin"}); len(got) != 0 {
		t.Fatal("empty options consulted actual user environment", got)
	}
}

func TestBootstrapCandidateBoundaryIsDerivedFromDataDir(t *testing.T) {
	home := t.TempDir()
	dir := filepath.Join(home, "Library", "Application Support", legacyAppID)
	expected := LegacyLocations(LegacyLocationOptions{Platform: "darwin", Home: home, DataDir: dir})
	if _, _, err := validateLegacyCandidates(dir, expected); err != nil {
		t.Fatal("same-app locations rejected", err)
	}
	for _, candidate := range []string{filepath.Join(home, "Library", "Application Support", "different.app", "music.sqlite"), filepath.Join(t.TempDir(), "Library", "Application Support", legacyAppID, "music.sqlite"), "relative/music.sqlite"} {
		if _, _, err := validateLegacyCandidates(dir, []string{candidate}); !errors.Is(err, ErrLegacyLocation) {
			t.Fatal("cross-app/user candidate accepted", candidate, err)
		}
	}
	isolated := filepath.Join(home, "isolated-test-data")
	if _, _, err := validateLegacyCandidates(isolated, expected); !errors.Is(err, ErrLegacyLocation) {
		t.Fatal("custom test directory can reach a global-shaped application location", err)
	}
}

func TestLegacyLocationRejectsDirectoryAndFileLinks(t *testing.T) {
	home := t.TempDir()
	dir := filepath.Join(home, "Library", "Application Support", legacyAppID)
	if err := os.MkdirAll(filepath.Dir(dir), 0700); err != nil {
		t.Fatal(err)
	}
	outside := t.TempDir()
	if err := os.Symlink(outside, dir); err != nil {
		t.Skip("symlinks unavailable")
	}
	if _, err := legacyRegularFile(filepath.Join(dir, "music.sqlite"), home); !errors.Is(err, ErrLegacyLocation) {
		t.Fatal("directory symlink accepted", err)
	}
}

func TestBootstrapRemainsIsolatedFromExplicitEnvironment(t *testing.T) {
	fakeHome := t.TempDir()
	t.Setenv("HOME", fakeHome)
	t.Setenv("APPDATA", filepath.Join(fakeHome, "Roaming"))
	dir := t.TempDir()
	store, data, err := Bootstrap(t.Context(), dir)
	if err != nil {
		t.Fatal(err)
	}
	defer store.Close()
	if len(data.Tracks) != 0 {
		t.Fatal("isolated bootstrap imported external tracks")
	}
	entries, err := os.ReadDir(fakeHome)
	if err != nil || len(entries) != 0 {
		t.Fatal("bootstrap accessed global-shaped directories", err)
	}
}

func TestIOSLegacyCandidateIsConfinedToItsOwnContainer(t *testing.T) {
	home := filepath.Join(t.TempDir(), "Containers", "Data", "Application", "22222222-2222-2222-2222-222222222222")
	dir := filepath.Join(home, "Library", "Application Support", legacyAppID)
	candidates := LegacyLocations(LegacyLocationOptions{Platform: "ios", Home: home, DataDir: dir})
	if _, _, err := validateLegacyCandidates(dir, candidates); err != nil {
		t.Fatal("own iOS container rejected", err)
	}
	other := filepath.Join(filepath.Dir(home), "11111111-1111-1111-1111-111111111111", "Library", "Application Support", "music.sqlite")
	if _, _, err := validateLegacyCandidates(dir, []string{other}); !errors.Is(err, ErrLegacyLocation) {
		t.Fatal("another iOS application's container accepted", err)
	}
}

func TestBootstrapSurfacesLegacyPermissionErrors(t *testing.T) {
	if runtime.GOOS == "windows" || os.Geteuid() == 0 {
		t.Skip("permission bits cannot be enforced in this environment")
	}
	home := t.TempDir()
	dir := filepath.Join(home, "Library", "Application Support", legacyAppID)
	oldDir := filepath.Join(home, "Library", "Containers", legacyAppID, "Data", "Library", "Application Support", legacyAppID)
	legacyFixture(t, filepath.Join(oldDir, "music.sqlite"), func(t *testing.T, store *Store) {})
	if err := os.Chmod(oldDir, 0); err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = os.Chmod(oldDir, 0700) })
	store, _, err := BootstrapWithLegacy(t.Context(), dir, []string{oldDir})
	if store != nil {
		store.Close()
	}
	if err == nil {
		t.Fatal("unreadable legacy catalog was silently treated as absent")
	}
}
