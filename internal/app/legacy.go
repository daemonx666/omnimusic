package app

import (
	"cmp"
	"context"
	"errors"
	"fmt"
	"io"
	"maps"
	"os"
	"path/filepath"
	"runtime"
	"slices"
	"time"

	"github.com/daemonx666/omnimusic/internal/catalog"
	"github.com/daemonx666/omnimusic/internal/importer"
	"github.com/nsgo-dev/nsgo/core"
)

func legacyCandidates(dir string) []string {
	// Use only the app's actual container. A test DataDir or a separately
	// installed build must never fall back to another profile's home.
	options := catalog.LegacyLocationOptions{DataDir: dir}
	if filepath.Base(dir) == "io.github.daemonx666.omnimusic" {
		options.Platform = runtime.GOOS
		parent := filepath.Dir(dir)
		options.RoamingAppData = parent
		if filepath.Base(parent) == "Application Support" && filepath.Base(filepath.Dir(parent)) == "Library" {
			options.Home = filepath.Dir(filepath.Dir(parent))
		}
	}
	return catalog.LegacyLocations(options)
}

func openClientLibrary(ctx context.Context, dir string, migrate bool) (*catalog.Store, catalog.Library, error) {
	if migrate {
		return catalog.BootstrapWithLegacy(ctx, dir, legacyCandidates(dir))
	}
	db, err := catalog.Open(ctx, dir)
	if err != nil {
		return nil, catalog.Library{}, err
	}
	data, err := db.Load(ctx)
	if err != nil {
		db.Close()
		return nil, catalog.Library{}, err
	}
	return db, data, nil
}

func (a *client) reclaimTree(index int, old catalog.Folder) bool {
	return a.recoverFolderPictures(index, old, false)
}
func localTree(f catalog.Folder) string {
	if catalog.LegacyAuthorizationRequired(f) {
		return importer.LocalTreeToken(catalog.LegacyOriginalRoot(f))
	}
	return importer.LocalTreeToken("@tree:" + f.Token)
}

func (a *client) recoverFolderPictures(index int, old catalog.Folder, explain bool) bool {
	if runtime.GOOS != "android" {
		return false
	}
	token := localTree(old)
	if token == "" {
		return false
	}
	current := func() bool { return index < len(a.session.Folders) && a.session.Folders[index] == old }
	// OpenDirectory asks Android to verify the persisted read permission.
	// Never pass an unverified marker or a token from a cloud provider.
	a.cx.OpenDirectory(token, func(dir core.Directory, err error) {
		if !current() {
			return
		}
		if err != nil || dir.Token != token {
			if explain {
				a.pickDirectoryFor(&old)
				return
			}
			a.toast(a.t("请在设置中重新授权旧版音乐目录", "Grant folder access in Settings."))
			return
		}
		missing := make(map[string]string)
		for _, song := range a.tracks {
			if song.Cover == "" {
				missing[song.ID] = song.Path
			}
		}
		if explain {
			a.toast(a.t("正在核对本地封面…", "Checking local artwork…"))
		}
		go func() {
			ctx, cancel := context.WithTimeout(a.ctx, 40*time.Second)
			defer cancel()
			var found map[string]string
			var lookupErr error
			var stats importer.ArtworkReport
			var records, eligible int
			if len(missing) > 0 {
				var ids map[string]string
				ids, lookupErr = catalog.LegacyTreeDocuments(ctx, a.dataDir, token)
				if lookupErr == nil {
					records = len(ids)
					maps.DeleteFunc(ids, func(_ string, id string) bool { _, ok := missing[id]; return !ok })
					eligible = len(ids)
					found, lookupErr = importer.LegacyArtwork(ctx, dir, ids, a.coverDir(), &stats)
				}
			}
			a.cx.Post(func() {
				if !current() {
					return
				}
				a.session.Folders[index] = catalog.Folder{Name: cmp.Or(dir.Name, old.Name), Token: token}
				saved := a.mergeRecoveredArtwork(missing, found)
				if explain {
					message := fmt.Sprintf(a.t("旧目录中有 %d 条记录，%d 首缺封面。\n找到 %d 张图片，确认对应 %d 首歌曲。",
						"The previous folder has %d entries and %d tracks without artwork.\nFound %d images and identified %d matching tracks."), records, eligible, stats.Pictures, stats.Matches)
					if stats.Unreadable+stats.Invalid+stats.Unsaved > 0 {
						message += fmt.Sprintf(a.t("\n读取失败 %d 张，图片无效 %d 张，保存失败 %d 张。", "\nUnreadable %d, invalid %d, unsaved %d."), stats.Unreadable, stats.Invalid, stats.Unsaved)
					}
					if len(missing) == 0 {
						message = a.t("曲库中的歌曲都已有封面。", "All tracks have artwork.")
					} else if lookupErr != nil {
						message += "\n" + a.t("检查未完成，请重新扫描原目录。", "Check incomplete. Rescan the original folder.")
					} else if records == 0 {
						message = a.t("旧库没有这个目录的文件标识。请重新扫描原目录。", "There are no previous file identifiers for this folder. Rescan the original folder.")
					} else if eligible == 0 {
						message = a.t("这个目录中没有需要补齐的封面。", "No artwork needs to be filled in this folder.")
					}
					a.cx.ShowAlert(core.AlertConfig{Title: fmt.Sprintf(a.t("已补齐 %d 首封面", "Artwork added to %d tracks"), saved), Message: message, Cancelable: true, Actions: []core.AlertAction{{Label: a.t("好", "Done")}}}, func(int) {})
				} else if lookupErr != nil || stats.Unreadable+stats.Unsaved > 0 {
					a.toast(a.t("部分图片未恢复，可在设置中重新扫描", "Some artwork could not be restored. Rescan in Settings."))
				}
			})
		}()
	})
	return true
}

func (a *client) mergeRecoveredArtwork(missing, found map[string]string) int {
	var rows []track
	for id, path := range found {
		song, ok := a.originals[id]
		expected, requested := missing[id]
		if !ok || !requested || song.Path != expected || path == "" || song.Cover != "" || a.bindings[id].Cover != "" {
			continue
		}
		song.Cover = path
		rows = append(rows, song)
	}
	if len(rows) > 0 {
		a.merge(rows)
	} else {
		a.redraw()
	}
	a.save(rows, nil)
	return len(rows)
}

// A document provider can grant a reader without a filesystem path. SQLite
// needs random access, so only this case uses a private, short-lived copy.
func readLegacyFile(ctx context.Context, f core.File, dir string) (catalog.Library, error) {
	if filepath.IsAbs(f.Path) {
		return catalog.ReadLegacy(ctx, f.Path)
	}
	const maxSize = 256 << 20
	if f.Size > maxSize {
		return catalog.Library{}, errors.New("previous library exceeds the import limit")
	}
	in, err := f.Open()
	if err != nil {
		return catalog.Library{}, err
	}
	defer in.Close()
	tmp, err := os.CreateTemp(dir, ".import-*.sqlite")
	if err != nil {
		return catalog.Library{}, err
	}
	defer os.Remove(tmp.Name())
	n, copyErr := io.Copy(tmp, io.LimitReader(in, maxSize+1))
	if err := errors.Join(copyErr, tmp.Close(), ctx.Err()); err != nil {
		return catalog.Library{}, err
	}
	if n == 0 || n > maxSize {
		return catalog.Library{}, errors.New("invalid previous library size")
	}
	return catalog.ReadLegacy(ctx, tmp.Name())
}

// Manual import can run after files have been scanned in the new app.
// Migrate references using the same file and cue offsets as merge().
func (a *client) importPrevious(data catalog.Library) {
	known := make(map[trackLocation]string, len(a.tracks))
	for _, tr := range a.tracks {
		if tr.Path != "" {
			known[locationOf(tr)] = tr.ID
		}
	}
	ids := make(map[string]string)
	for i, tr := range data.Tracks {
		if existing, ok := known[locationOf(tr)]; ok {
			ids[tr.ID] = existing
			data.Tracks[i].ID = existing
		}
	}
	remap := func(list []string) []string {
		for i, id := range list {
			list[i] = cmp.Or(ids[id], id)
		}
		return list
	}
	next := a.currentSession()
	next.History = remap(data.Session.History)
	next.Likes = make(map[string]bool)
	next.Plays = make(map[string]int)
	for id, liked := range data.Session.Likes {
		next.Likes[cmp.Or(ids[id], id)] = liked
	}
	for id, n := range data.Session.Plays {
		next.Plays[cmp.Or(ids[id], id)] += n
	}
	next.Lists = data.Session.Lists
	next.Rules = data.Session.Rules
	for i := range next.Lists {
		remap(next.Lists[i].Tracks)
	}
	if len(data.Session.Queue) > 0 {
		next.Queue = remap(data.Session.Queue)
		next.Index, next.PositionMS = data.Session.Index, data.Session.PositionMS
	}
	for _, f := range data.Session.Folders {
		if !slices.ContainsFunc(next.Folders, func(old catalog.Folder) bool {
			return f.Path != "" && f.Path == old.Path || f.Token != "" && f.Token == old.Token
		}) {
			next.Folders = append(next.Folders, f)
		}
	}
	bindings := maps.Clone(a.bindings)
	for id, b := range data.Bindings {
		key := cmp.Or(ids[id], id)
		current := bindings[key]
		if current.Lyrics != "" {
			b.Lyrics, b.LyricSource, b.OffsetMS = current.Lyrics, current.LyricSource, current.OffsetMS
		}
		if current.Cover != "" {
			b.Cover, b.CoverSource = current.Cover, current.CoverSource
		}
		bindings[key] = b
	}
	data.Session, data.Bindings = next, bindings
	a.toast(a.t("旧版曲库已导入", "Library imported"))
	a.install(data)
	a.save(data.Tracks, data.Bindings)
}
