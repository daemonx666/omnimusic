package app

import (
	"cmp"
	"errors"
	"fmt"
	"io"
	"net/url"
	"os"
	"path/filepath"
	"runtime"
	"slices"
	"strings"
	"uuid"

	"github.com/daemonx666/omnimusic/internal/catalog"
	"github.com/daemonx666/omnimusic/internal/importer"
	"github.com/daemonx666/omnimusic/internal/library"
	"github.com/nsgo-dev/nsgo/core"
)

func (a *client) pickFolder() {
	a.pickDirectoryFor(nil)
}

func (a *client) pickDirectoryFor(previous *catalog.Folder) {
	if a.scanning.GetUntracked() || !a.ready.GetUntracked() {
		return
	}
	title := a.t("添加音乐文件夹", "Add music folder")
	if previous != nil {
		title = a.t("重新授权原音乐文件夹", "Grant access to the original music folder")
	}
	a.cx.PickDirectories(core.PickDirectoriesOptions{Title: title, Persist: true}, func(dirs []core.Directory, err error) {
		if err != nil {
			a.toast(a.errorText(err))
			return
		}
		if len(dirs) == 0 {
			return
		}
		a.scanDirectory(dirs[0], previous)
	})
}
func (a *client) pickFiles() {
	if a.scanning.GetUntracked() || !a.ready.GetUntracked() {
		return
	}
	a.cx.PickFiles(core.PickFilesOptions{Title: a.t("选择音乐和随附文件", "Choose audio and companion files"), Multiple: true,
		Types: []string{"audio/*", ".mp3", ".flac", ".wav", ".m4a", ".ogg", ".opus", ".alac", ".aac", ".cue", ".lrc", ".jpeg", ".jpg", ".png"}},
		func(files []core.File, err error) {
			if err != nil {
				a.toast(a.errorText(err))
				return
			}
			if len(files) > 0 {
				a.scan(func() ([]track, error) { return importer.Files(a.ctx, files, a.dataDir) }, nil, -1)
			}
		})
}

func (a *client) readDir(d core.Directory) {
	a.scanDirectory(d, nil)
}
func (a *client) scanDirectory(d core.Directory, previous *catalog.Folder) {
	folder := catalog.Folder{Name: cmp.Or(d.Name, filepath.Base(d.Path)), Path: d.Path, Token: d.Token}
	a.scanReplacing(func() ([]track, error) { return importer.Directory(a.ctx, d, a.dataDir) }, &folder, -1, previous)
}
func (a *client) reopenFolders() {
	// Refresh security-scoped bookmarks without rescanning external drives.
	// Only Android's local storage provider supports the legacy artwork path.
	pending := false
	for i, f := range a.session.Folders {
		if catalog.LegacyAuthorizationRequired(f) {
			if !a.reclaimTree(i, f) {
				pending = true
			}
			continue
		}
		if f.Token == "" || f.Path == "" {
			continue
		}
		a.cx.OpenDirectory(f.Token, func(d core.Directory, err error) {
			if err != nil {
				a.toast(a.t("音乐目录需要重新授权", "Music folder needs permission"))
				return
			}
			if i < len(a.session.Folders) && a.session.Folders[i] == f && d.Token != "" && d.Token != f.Token {
				a.session.Folders[i].Token = d.Token
				a.save(nil, nil)
			}
		})
	}
	if pending {
		a.toast(a.t("请在设置中重新授权旧版音乐目录", "Grant the previous music folders access in Settings."))
	} else if slices.ContainsFunc(a.tracks, catalog.LegacyTrackNeedsRelink) {
		a.toast(a.t("部分旧曲目需要重新选择音乐文件夹", "Choose the original folder to reconnect missing tracks."))
	}
}
func (a *client) rescan(f catalog.Folder) {
	if catalog.LegacyAuthorizationRequired(f) {
		a.pickDirectoryFor(&f)
		return
	}
	if f.Token != "" {
		a.cx.OpenDirectory(f.Token, func(d core.Directory, err error) {
			if err != nil {
				a.pickDirectoryFor(&f)
				return
			}
			a.readDir(d)
		})
	} else if f.Path != "" {
		a.readDir(core.Directory{Name: f.Name, Path: f.Path})
	} else {
		a.pickFolder()
	}
}

func (a *client) studio(index int) {
	if a.scanning.GetUntracked() {
		return
	}
	var files []core.File
	for _, t := range studioTracks {
		name := t.Path
		files = append(files, core.File{Name: name, Size: -1, Opener: func() (io.ReadCloser, error) { return a.assets.Open("assets/studio/" + name) }})
	}
	a.scan(func() ([]track, error) {
		rows, err := importer.Files(a.ctx, files, a.dataDir)
		if err != nil && len(rows) == 0 {
			return nil, err
		}
		var out []track
		for _, demo := range studioTracks {
			for _, r := range rows {
				if filepath.Base(r.Path) == demo.Path {
					r.ID, r.Title, r.Artist, r.Album = demo.ID, demo.Title, demo.Artist, demo.Album
					if r.DurationMS < 1 {
						r.DurationMS = demo.DurationMS
					}
					out = append(out, r)
					break
				}
			}
		}
		return out, err
	}, nil, index)
}

func (a *client) scan(work func() ([]track, error), folder *catalog.Folder, play int) {
	a.scanReplacing(work, folder, play, nil)
}

func (a *client) scanReplacing(work func() ([]track, error), folder *catalog.Folder, play int, previous *catalog.Folder) {
	if a.scanning.GetUntracked() {
		return
	}
	a.scanning.Set(true)
	go func() {
		rows, err := work()
		a.cx.Post(func() {
			a.scanning.Set(false)
			if len(rows) == 0 {
				if err != nil {
					a.toast(a.errorText(err))
				} else {
					a.toast(a.t("没有找到支持的音频文件", "No supported audio found"))
				}
				return
			}
			if folder != nil && (folder.Path != "" || folder.Token != "") {
				if previous != nil && (previous.Path == "" || previous.Path != folder.Path) {
					related := slices.ContainsFunc(rows, func(t track) bool {
						_, known := a.byID(t.ID)
						return known
					})
					if !related && len(a.tracks) != 0 {
						a.toast(a.t("未找到旧曲库中的歌曲，请选择原目录", "No matching tracks. Select the original folder."))
						return
					}
				}
				at := slices.IndexFunc(a.session.Folders, func(old catalog.Folder) bool {
					return previous != nil && old == *previous || folder.Path != "" && folder.Path == old.Path || folder.Token != "" && folder.Token == old.Token
				})
				if at < 0 {
					a.session.Folders = append(a.session.Folders, *folder)
				} else {
					a.session.Folders[at] = *folder
				}
			}
			before := len(a.tracks)
			a.merge(rows)
			a.save(rows, nil)
			if play >= 0 {
				a.player.Replace(rows, min(play, len(rows)-1))
			} else {
				msg := fmt.Sprintf(a.t("已读取 %d 首，新增 %d 首", "Read %d tracks, added %d"), len(rows), len(a.tracks)-before)
				if err != nil {
					msg += a.t("，部分文件无法读取", ". Some files could not be read.")
				}
				a.toast(msg)
			}
		})
	}()
}

func (a *client) drop(uris []string) {
	if len(uris) == 0 {
		return
	}
	a.scan(func() ([]track, error) {
		var out []track
		var files []core.File
		var errs []error
		for _, value := range uris {
			path := value
			if !filepath.IsAbs(value) {
				u, err := url.Parse(value)
				if err != nil || u.Scheme != "file" || u.Host != "" && u.Host != "localhost" {
					continue
				}
				path = u.Path
				if runtime.GOOS == "windows" {
					path = filepath.FromSlash(strings.TrimPrefix(path, "/"))
				}
			}
			if !filepath.IsAbs(path) {
				continue
			}
			f, e := os.Lstat(path)
			if e != nil {
				errs = append(errs, e)
				continue
			}
			if f.IsDir() {
				rows, e := library.Scan(a.ctx, path, a.coverDir())
				out = append(out, rows...)
				errs = append(errs, e)
			} else if f.Mode().IsRegular() {
				files = append(files, core.File{Name: f.Name(), Path: path, Size: f.Size()})
			}
		}
		if len(files) > 0 {
			rows, e := importer.Files(a.ctx, files, a.dataDir)
			out = append(out, rows...)
			errs = append(errs, e)
		}
		return out, errors.Join(errs...)
	}, nil, -1)
}

func readPicked(f core.File, maxSize int64) ([]byte, error) {
	if f.Size > maxSize {
		return nil, errors.New("file too large")
	}
	r, err := f.Open()
	if err != nil {
		return nil, err
	}
	defer r.Close()
	data, err := io.ReadAll(io.LimitReader(r, maxSize+1))
	if err != nil {
		return nil, err
	}
	if len(data) == 0 || int64(len(data)) > maxSize {
		return nil, errors.New("invalid file size")
	}
	return data, nil
}
func (a *client) oneFile(types []string, limit int64, done func(core.File, []byte)) {
	a.cx.PickFiles(core.PickFilesOptions{Types: types}, func(files []core.File, err error) {
		if err != nil {
			a.toast(a.errorText(err))
			return
		}
		if len(files) != 1 {
			return
		}
		f := files[0]
		go func() {
			b, err := readPicked(f, limit)
			a.cx.Post(func() {
				if err != nil {
					a.toast(a.t("文件过大、为空或无法读取", "File is too large, empty or unreadable"))
					return
				}
				done(f, b)
			})
		}()
	})
}
func (a *client) saveAs(name string, b []byte) {
	a.cx.SaveFile(core.SaveOptions{Name: name, Data: b}, func(saved bool, _ string, err error) {
		if err != nil {
			a.toast(a.errorText(err))
		} else if saved {
			a.toast(a.t("已导出", "Exported"))
		}
	})
}
func (a *client) addList(name string, ids []string) {
	name = strings.TrimSpace(name)
	if name == "" {
		a.toast(a.t("请输入歌单名称", "Enter a playlist name"))
		return
	}
	list := catalog.Playlist{ID: uuid.New().String(), Name: name, Tracks: ids}
	a.session.Lists = append(a.session.Lists, list)
	a.save(nil, nil)
	a.redraw()
	a.goTo("list", list.ID)
}
func (a *client) importList() {
	a.oneFile([]string{".m3u", ".m3u8", ".txt", ".csv"}, 4<<20, func(f core.File, b []byte) {
		rows := slices.Clone(a.tracks)
		go func() {
			ids, missing, err := library.ImportPlaylist(b, rows)
			a.cx.Post(func() {
				if err != nil || len(ids) == 0 {
					a.toast(a.t("未在曲库中匹配到歌曲", "No tracks matched your library"))
					return
				}
				a.addList(cmp.Or(strings.TrimSuffix(filepath.Base(f.Name), filepath.Ext(f.Name)), a.t("导入的歌单", "Imported playlist")), ids)
				a.toast(fmt.Sprintf(a.t("已匹配 %d 首，未匹配 %d 首", "%d matched, %d missing"), len(ids), missing))
			})
		}()
	})
}
func (a *client) exportList(p place) {
	tracks := a.rowsFor(p)
	if len(tracks) == 0 {
		a.toast(a.t("歌单暂无歌曲", "Empty playlist"))
		return
	}
	a.saveAs("OmniMusic.m3u8", library.ExportPlaylist(tracks))
}
func (a *client) confirm(title, msg, yes string, action func()) {
	a.cx.ShowAlert(core.AlertConfig{Title: title, Message: msg, Cancelable: true, Actions: []core.AlertAction{{Label: a.t("取消", "Cancel"), Role: core.AlertCancel}, {Label: yes}}}, func(i int) {
		if i == 1 {
			action()
		}
	})
}
func (a *client) confirmClear() {
	a.confirm(a.t("清空播放队列？", "Clear queue?"), a.t("播放将停止，音乐文件仍保留。", "Playback will stop. Your files will stay in place."), a.t("清空", "Clear"), a.player.Clear)
}
