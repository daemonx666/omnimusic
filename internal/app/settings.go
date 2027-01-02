package app

import (
	"errors"
	"fmt"
	"maps"
	"slices"
	"time"

	"github.com/daemonx666/omnimusic/internal/catalog"
	"github.com/nsgo-dev/nsgo/core"
	"github.com/nsgo-dev/nsgo/icons/lucide"
	"github.com/nsgo-dev/nsgo/ui"
)

func (a *client) cycleRate() {
	speeds := []float64{.5, .75, 1, 1.25, 1.5, 1.75, 2}
	next := (slices.Index(speeds, a.state.Rate) + 1) % len(speeds)
	a.player.SetRate(speeds[next])
	a.toast(fmt.Sprintf("%g×", speeds[next]))
	a.redraw()
}
func (a *client) cycleSleep() {
	current := a.cx.Now()
	remaining := a.sleepEnd.Sub(current).Round(time.Minute)
	if a.sleepStop != nil {
		a.sleepStop()
		a.sleepStop = nil
	}
	minutes := 0
	for _, n := range []int{15, 30, 45, 60} {
		if time.Duration(n)*time.Minute > remaining {
			minutes = n
			break
		}
	}
	a.sleepEnd = time.Time{}
	if minutes > 0 {
		delay := time.Duration(minutes) * time.Minute
		a.sleepEnd = current.Add(delay)
		a.sleepStop = a.cx.AfterFunc(delay, func() { a.player.Pause(); a.sleepEnd = time.Time{}; a.sleepStop = nil; a.redraw() })
	}
	a.redraw()
}
func (a *client) settings(l layout) node {
	section := func(title string) node {
		return core.VStack(style{Padding: core.Edges{Top: 18, Bottom: 9}}, label(title, 17, semi, text))
	}
	toggle := func(id string, i icon, name string, value *bool) node {
		return core.HStack(style{Height: core.Pt(52), Gap: 12, Padding: core.Symmetric(0, 10)}, glyph(i, 19, muted), label(name, 15, medium, text), core.Spacer(),
			ui.Switch{TestID: id, Label: name, Checked: func() bool { a.revision.Get(); return *value }, OnChange: func(v bool) {
				*value = v
				a.save(nil, nil)
				a.redraw()
				t, _ := a.current()
				a.fetchMissing(t)
			}})
	}
	themes := []string{"dark", "light", "system"}
	appearance := a.session.Appearance
	if appearance == "" {
		appearance = "dark"
	}
	colors := map[string]string{"dark": a.t("深色", "Dark"), "light": a.t("浅色", "Light"), "system": a.t("跟随系统", "System")}
	sleep := a.t("关闭", "Off")
	if !a.sleepEnd.IsZero() {
		sleep = a.sleepEnd.Format("15:04")
	}
	items := []node{
		section(a.t("播放与外观", "Playback & appearance")),
		a.option("appearance", lucide.SunMoon, a.t("外观", "Appearance"), colors[appearance], func() {
			a.session.Appearance = themes[(slices.Index(themes, appearance)+1)%len(themes)]
			a.theme()
			a.redraw()
			a.save(nil, nil)
		}),
		a.option("language", lucide.Languages, a.t("语言", "Language"), a.t("简体中文", "English"), func() {
			a.session.Language = a.t("en", "zh")
			a.language.Set(a.session.Language)
			a.redraw()
			a.transport.Set(a.transport.GetUntracked() + 1)
			a.save(nil, nil)
		}),
		a.option("rate", lucide.AudioWaveform, a.t("播放速度", "Playback speed"), fmt.Sprintf("%g×", a.state.Rate), a.cycleRate),
		a.option("sleep", lucide.Timer, a.t("睡眠定时", "Sleep timer"), sleep, a.cycleSleep),
		section(a.t("歌词与封面", "Lyrics & artwork")),
		toggle("auto-lyrics", lucide.MicVocal, a.t("自动补全缺失歌词", "Find missing lyrics"), &a.session.AutoLyrics),
		toggle("auto-covers", lucide.ImagePlus, a.t("自动补全缺失封面", "Find missing artwork"), &a.session.AutoCovers),
		core.VStack(style{Padding: core.Symmetric(5, 10)}, paragraph(a.t("只查询当前曲目。歌名、艺人和专辑会发送至 LRCLIB 或 MusicBrainz，封面来自 Cover Art Archive。", "Only the current song is checked. Title, artist and album go to LRCLIB or MusicBrainz. Artwork comes from Cover Art Archive."), 12, muted)),
		section(a.t("音乐库", "Library")),
		a.option("settings-folder", lucide.FolderPlus, a.t("添加音乐文件夹", "Add music folder"), "", a.pickFolder),
		a.option("settings-files", lucide.FileMusic, a.t("选择音乐文件", "Choose music files"), "", a.pickFiles),
		a.option("settings-sources", lucide.Cloud, a.t("个人音源", "Personal sources"), "", func() { a.goTo("sources", "") }),
		a.option("settings-playlist", lucide.ListMusic, a.t("导入歌单", "Import playlist"), "M3U / CSV / TXT", a.importList),
	}
	for i, f := range a.session.Folders {
		action := a.t("重新扫描", "Rescan")
		if catalog.LegacyAuthorizationRequired(f) {
			action = a.t("重新授权", "Grant access")
		}
		items = append(items, a.option(fmt.Sprintf("rescan-%d", i), lucide.FolderSync, f.Name, action, func() { a.rescan(f) }))
		if a.hasPreviousAndroidLibrary && localTree(f) != "" && !catalog.LegacyAuthorizationRequired(f) {
			items = append(items, a.option(fmt.Sprintf("check-art-%d", i), lucide.ImagePlus, a.t("检查旧目录封面", "Check previous artwork"), f.Name, func() { a.recoverFolderPictures(i, f, true) }))
		}
	}
	items = append(items, section(a.t("备份与恢复", "Backup & restore")),
		a.option("backup", lucide.Download, a.t("导出曲库备份", "Export library backup"), "ZIP", a.backup),
		a.option("restore", lucide.Upload, a.t("恢复备份", "Restore backup"), "ZIP", a.restore),
		a.option("legacy", lucide.Clock3, a.t("导入旧版曲库", "Import previous library"), "music.sqlite", a.legacy),
		gap(24), separator(), gap(16), label("OmniMusic 1.1  ·  NSGo 0.8", 12, medium, muted))
	return a.scroll(l, items...)
}
func (a *client) snapshot() catalog.Library {
	rows := make([]track, len(a.tracks))
	for i, t := range a.tracks {
		rows[i] = a.originals[t.ID]
	}
	s := a.currentSession()
	return catalog.Library{Session: s, Tracks: rows, Bindings: maps.Clone(a.bindings)}
}
func (a *client) backup() {
	data := a.snapshot()
	go func() {
		b, err := catalog.Backup(data)
		a.cx.Post(func() {
			if err != nil {
				a.toast(a.t("无法导出备份", "Backup could not be created"))
				return
			}
			a.saveAs("OmniMusic-"+a.cx.Now().Format("2006-01-02")+".zip", b)
		})
	}()
}
func (a *client) restore() {
	a.oneFile([]string{".zip"}, catalog.MaxBackupBytes, func(_ core.File, b []byte) {
		current := a.snapshot()
		go func() {
			result, err := catalog.RestoreBackup(b, current)
			a.cx.Post(func() {
				if errors.Is(err, catalog.ErrBackupNoMatches) {
					a.toast(a.t("请先添加备份中的音乐文件", "Import the audio files from this backup first"))
					return
				}
				if err != nil {
					a.toast(a.t("备份损坏或版本不受支持", "Damaged or unsupported backup"))
					return
				}
				a.confirm(a.t("恢复备份？", "Restore backup?"), fmt.Sprintf(a.t("播放将暂停。恢复 %d 个歌单，以及备份中的喜欢、历史、歌词和播放状态。", "Pause playback and restore %d playlists, likes, history, lyrics and playback state."), len(result.Session.Lists)), a.t("恢复", "Restore"), func() {
					a.install(result)
					a.save(nil, a.bindings)
					a.redraw()
					a.toast(a.t("已恢复备份", "Backup restored"))
				})
			})
		}()
	})
}
func (a *client) legacy() {
	a.cx.PickFiles(core.PickFilesOptions{Types: []string{".sqlite"}, Title: a.t("选择旧版 music.sqlite", "Choose your old music.sqlite")}, func(files []core.File, err error) {
		if err != nil {
			a.toast(a.errorText(err))
			return
		}
		if len(files) == 0 {
			return
		}
		selected := files[0]
		go func() {
			data, err := readLegacyFile(a.ctx, selected, a.dataDir)
			a.cx.Post(func() {
				if err != nil || len(data.Tracks) == 0 {
					a.toast(a.t("无法读取旧曲库或其中没有本地歌曲", "No readable local tracks in this library"))
					return
				}
				a.confirm(a.t("导入旧版曲库？", "Import previous library?"), fmt.Sprintf(a.t("将暂停播放，合并 %d 首歌曲，恢复旧队列并替换歌单、喜欢和播放历史。", "Pause playback, merge %d tracks, restore the old queue and replace playlists, likes and history."), len(data.Tracks)), a.t("导入", "Import"), func() {
					a.importPrevious(data)
				})
			})
		}()
	})
}
