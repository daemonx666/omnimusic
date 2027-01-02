package app

import (
	"cmp"
	"context"
	"errors"
	"fmt"
	"strings"
	"time"

	"github.com/daemonx666/omnimusic/internal/catalog"
	"github.com/daemonx666/omnimusic/internal/library"
	"github.com/daemonx666/omnimusic/internal/metadata"
	"github.com/nsgo-dev/nsgo/core"
	"github.com/nsgo-dev/nsgo/icons/lucide"
	"github.com/nsgo-dev/nsgo/ui"
)

type matcher struct {
	target                    string
	tab, title, artist, album *core.Signal[string]
	fillAlbum                 *core.Signal[bool]
	update                    *core.Signal[int]
	status                    string
	busy                      bool
	lyrics                    []metadata.LyricCandidate
	art                       []metadata.Artwork
	lyricSource               string
	firstResult               core.Ref
}

func (m *matcher) notify() { m.update.Set(m.update.GetUntracked() + 1) }

func (a *client) revealMatch(m *matcher, generation int) {
	a.cx.AfterFunc(10*time.Millisecond, func() {
		if a.manualID == generation && a.match == m {
			m.firstResult.Reveal(core.RevealOptions{Vertical: core.ScrollAlignNearest, Animated: !a.cx.Env().ReduceMotion(), Margin: core.Edges{Bottom: 14}})
		}
	})
}
func matchArtist(t track, kind string) string {
	if kind == "cover" {
		return cmp.Or(t.AlbumArtist, t.Artist)
	}
	return t.Artist
}
func (a *client) openMatch(t track, kind string) {
	if _, ok := a.byID(t.ID); !ok {
		return
	}
	a.cancelManual()
	title, artist, album := metadata.ManualQuery(t.Title, matchArtist(t, kind), t.Album)
	a.match = &matcher{
		target: t.ID, tab: core.NewSignal(a.cx, kind), title: core.NewSignal(a.cx, title),
		artist: core.NewSignal(a.cx, artist), album: core.NewSignal(a.cx, album),
		fillAlbum: core.NewSignal(a.cx, a.page.GetUntracked().page == "album"), update: core.NewSignal(a.cx, 0),
	}
	a.goTo("match", t.ID)
}
func (a *client) cancelManual() {
	a.manualID++
	if a.manualCancel != nil {
		a.manualCancel()
		a.manualCancel = nil
	}
}
func (a *client) matchError(err error) string {
	cover, _ := errors.AsType[*metadata.CoverHTTPError](err)
	lyrics, _ := errors.AsType[*metadata.LyricsHTTPError](err)
	limited := cover != nil && (cover.RetryAfter > 0 || cover.StatusCode == 429 || cover.StatusCode == 503) ||
		lyrics != nil && (lyrics.RetryAfter > 0 || lyrics.StatusCode == 503) || errors.Is(err, metadata.ErrLyricsRateLimited)
	if limited && errors.Is(err, context.DeadlineExceeded) {
		return a.t("一个来源暂不可用，另一个连接超时。请稍后重试或选本地文件", "One source is busy and the other timed out. Retry later or choose a file.")
	}
	if errors.Is(err, context.DeadlineExceeded) {
		return a.t("连接超时，请检查网络后重试", "Timed out. Check your connection and try again.")
	}
	if limited {
		return a.t("来源繁忙，请稍后重试或选择本地文件", "Source busy. Retry later or choose a file.")
	}
	if errors.Is(err, metadata.ErrCoverInvalidImage) {
		return a.t("封面无效，请选择 8 MB 以内的 JPEG 或 PNG", "Select a valid JPEG or PNG up to 8 MB.")
	}
	return a.t("来源暂不可用，请重试或选择本地文件", "Source unavailable. Retry or choose a local file.")
}

func (a *client) runMatch(m *matcher) {
	if a.match != m || a.page.GetUntracked().page != "match" {
		return
	}
	if m.busy {
		a.cancelManual()
		m.busy = false
		m.status = a.t("搜索已取消", "Search cancelled")
		m.notify()
		return
	}
	a.cancelManual()
	ctx, cancel := context.WithTimeout(a.ctx, 48*time.Second)
	a.manualCancel = cancel
	generation := a.manualID
	title, artist, album := strings.TrimSpace(m.title.GetUntracked()), strings.TrimSpace(m.artist.GetUntracked()), strings.TrimSpace(m.album.GetUntracked())
	kind := m.tab.GetUntracked()
	m.art = nil
	m.lyrics = nil
	if title == "" && (kind == "lyrics" || album == "") {
		cancel()
		m.status = a.t("请输入歌名或专辑名", "Enter a title or album")
		m.notify()
		return
	}
	original, ok := a.byID(m.target)
	if !ok {
		cancel()
		return
	}
	ms := original.DurationMS
	if current, ok := a.current(); ok && current.ID == original.ID && a.state.DurationMS > 0 {
		ms = a.state.DurationMS
	}
	m.busy = true
	m.status = ""
	m.notify()
	go func() {
		defer cancel()
		var err error
		var lyrics []metadata.LyricCandidate
		var source string
		if kind == "lyrics" {
			lyrics, source, err = a.lyrics.FindLyrics(ctx, title, artist, album, ms)
		} else {
			err = a.covers.FindArtwork(ctx, title, artist, album, ms, func(choice metadata.Artwork) {
				a.cx.Post(func() {
					if a.manualID != generation || a.match != m {
						return
					}
					m.art = append(m.art, choice)
					m.notify()
					if len(m.art) == 1 {
						a.revealMatch(m, generation)
					}
				})
			})
		}
		a.cx.Post(func() {
			if a.manualID != generation || a.match != m {
				return
			}
			m.busy = false
			m.lyrics = lyrics
			m.lyricSource = source
			if len(m.lyrics) == 0 && len(m.art) == 0 {
				if err != nil {
					m.status = a.matchError(err)
				} else {
					m.status = a.t("没有匹配结果，试试修改歌名、艺人或专辑", "No match. Try changing the title, artist or album.")
				}
			}
			m.notify()
			if len(m.art) == 0 {
				a.revealMatch(m, generation)
			}
		})
	}()
}

func (a *client) fetchMissing(t track) {
	a.autoID++
	if a.autoCancel != nil {
		a.autoCancel()
		a.autoCancel = nil
	}
	if t.ID == "" || strings.HasPrefix(t.ID, "p:omni.studio:") || strings.HasPrefix(t.ID, "source:") {
		return
	}
	needLyrics := a.session.AutoLyrics && strings.TrimSpace(t.Lyrics) == ""
	needArt := a.session.AutoCovers && t.Cover == ""
	if !needLyrics && !needArt {
		return
	}
	ctx, cancel := context.WithCancel(a.ctx)
	a.autoCancel = cancel
	token := a.autoID
	apply := func(update func()) {
		a.cx.Post(func() {
			current, ok := a.current()
			if !ok || current.ID != t.ID || a.autoID != token || ctx.Err() != nil {
				return
			}
			update()
		})
	}
	if needLyrics {
		go func() {
			choices, err := a.lyrics.Search(ctx, t.Title, t.Artist, t.Album, t.DurationMS)
			if err != nil {
				apply(func() { a.toast(a.matchError(err)) })
				return
			}
			for _, choice := range choices {
				if !choice.Confident {
					continue
				}
				apply(func() {
					if tr, ok := a.byID(t.ID); !ok || tr.Lyrics != "" || !a.session.AutoLyrics {
						return
					}
					b := a.bindings[t.ID]
					b.Lyrics = choice.LRC
					b.LyricSource = "LRCLIB"
					a.bind(t.ID, b)
				})
				return
			}
		}()
	}
	if needArt {
		go func() {
			notifyFailure := func(cause error, saving bool) {
				apply(func() {
					if tr, ok := a.byID(t.ID); !ok || tr.Cover != "" || !a.session.AutoCovers {
						return
					}
					if saving {
						a.toast(a.coverSaveError(cause))
					} else {
						a.toast(a.t("自动补图失败，", "Artwork lookup failed. ") + a.matchError(cause))
					}
				})
			}
			proposals, err := a.covers.Search(ctx, t.Title, cmp.Or(t.AlbumArtist, t.Artist), t.Album, t.DurationMS)
			if err != nil {
				notifyFailure(err, false)
				return
			}
			var lastDownloadErr error
			for _, choice := range proposals {
				if !choice.Confident {
					continue
				}
				data, err := a.covers.Download(ctx, choice)
				if err != nil {
					lastDownloadErr = err
					continue
				}
				if ctx.Err() != nil {
					return
				}
				file, err := metadata.SaveCover(a.coverDir(), data)
				if err != nil {
					notifyFailure(err, true)
					return
				}
				apply(func() {
					if tr, ok := a.byID(t.ID); !ok || tr.Cover != "" || !a.session.AutoCovers {
						return
					}
					a.bindArtwork(t, file, "Cover Art Archive", true)
				})
				return
			}
			if lastDownloadErr != nil {
				notifyFailure(lastDownloadErr, false)
			}
		}()
	}
}

func (a *client) bindArtwork(t track, path, origin string, fillAlbum bool) {
	album := albumOf(t)
	changes := make(map[string]catalog.Binding)
	for _, other := range a.tracks {
		if other.ID != t.ID {
			if !fillAlbum || album.artist == "" || album.title == "" || other.Cover != "" || albumOf(other) != album {
				continue
			}
		}
		b := a.bindings[other.ID]
		b.Cover = path
		b.CoverSource = origin
		changes[other.ID] = b
	}
	a.bindMany(changes)
}

func (a *client) applyLyrics(m *matcher, raw, source string) {
	if a.match != m || a.page.GetUntracked().page != "match" {
		return
	}
	if len(metadata.ParseLyrics(raw)) == 0 {
		a.toast(a.t("没有可显示的歌词", "No readable lyrics"))
		return
	}
	b := a.bindings[m.target]
	b.Lyrics = raw
	b.LyricSource = source
	a.bind(m.target, b)
	a.back()
	a.toast(a.t("歌词已保存", "Lyrics saved"))
}
func (a *client) coverSaveError(err error) string {
	if errors.Is(err, metadata.ErrCoverInvalidImage) {
		return a.matchError(err)
	}
	return a.t("无法保存封面，请检查存储空间和目录权限", "Cannot save artwork. Check free space and folder permissions.")
}

func (a *client) applyCover(m *matcher, data []byte, source string) {
	if a.match != m || a.page.GetUntracked().page != "match" {
		return
	}
	a.cancelManual()
	id := a.manualID
	fill := m.fillAlbum.GetUntracked()
	go func() {
		path, err := metadata.SaveCover(a.coverDir(), data)
		a.cx.Post(func() {
			if a.manualID != id || a.match != m {
				return
			}
			if err != nil {
				m.busy = false
				m.status = a.coverSaveError(err)
				m.notify()
				return
			}
			t, ok := a.byID(m.target)
			if !ok {
				return
			}
			a.bindArtwork(t, path, source, fill)
			a.back()
			a.toast(a.t("专辑封面已保存", "Artwork saved"))
		})
	}()
}

func (a *client) matchView(l layout) node {
	m := a.match
	if m == nil {
		return a.emptyMusic()
	}
	t, ok := a.byID(m.target)
	if !ok {
		return a.emptyMusic()
	}
	kind := m.tab.Get()
	isCover := kind == "cover"
	resetSearch := func() {
		a.cancelManual()
		m.busy = false
		m.status = ""
		m.lyrics = nil
		m.art = nil
		m.lyricSource = ""
		m.notify()
	}
	switchTo := func(tab string) {
		if tab == kind {
			return
		}
		resetSearch()
		oldTitle, oldArtist, _ := metadata.ManualQuery(t.Title, matchArtist(t, kind), t.Album)
		if m.title.GetUntracked() == oldTitle && m.artist.GetUntracked() == oldArtist {
			newTitle, newArtist, _ := metadata.ManualQuery(t.Title, matchArtist(t, tab), t.Album)
			m.title.Set(newTitle)
			m.artist.Set(newArtist)
		}
		m.tab.Set(tab)
	}
	title := a.t("歌词", "Lyrics")
	imageName := a.t("专辑封面", "Artwork")
	current := a.bindings[t.ID]
	bound := a.t("还没有歌词", "No lyrics")
	if t.Lyrics != "" {
		bound = cmp.Or(current.LyricSource, a.t("本地歌词", "Local lyrics"))
	}
	source, local, exists := "LRCLIB", a.t("选择歌词文件", "Choose LRC or TXT"), current.Lyrics != ""
	if isCover {
		bound = a.t("默认插画", "Placeholder artwork")
		if t.Cover != "" {
			bound = cmp.Or(current.CoverSource, a.t("本地封面", "Local artwork"))
		}
		source = "MusicBrainz · Cover Art Archive"
		local = a.t("选择图片", "Choose image")
		exists = current.Cover != ""
	}
	importFile := func() {
		generation := a.manualID
		if isCover {
			a.oneFile([]string{".jpg", ".jpeg", ".png"}, 8<<20, func(_ core.File, data []byte) {
				if generation == a.manualID {
					a.applyCover(m, data, a.t("本地图片", "Local image"))
				}
			})
		} else {
			a.oneFile([]string{".lrc", ".txt"}, 2<<20, func(_ core.File, data []byte) {
				if generation == a.manualID {
					a.applyLyrics(m, library.DecodeLyricFile(data), a.t("本地文件", "Local file"))
				}
			})
		}
	}
	wide := l.usable >= 760
	named := func(id, name string, value *core.Signal[string]) node {
		input := field(id, name, value)
		input.OnChange = func(v string) {
			if a.match == m && v != value.GetUntracked() {
				value.Set(v)
				resetSearch()
			}
		}
		input.OnSubmit = func(v string) {
			input.OnChange(v)
			if !m.busy {
				a.runMatch(m)
			}
		}
		if l.compact {
			tag := label(name, 13, medium, muted)
			tag.Style.Width = core.Pt(52)
			return row(8, tag, stretch(input))
		}
		return col(7, label(name, 12, medium, muted), input)
	}
	fields := []node{named("match-title", a.t("歌名", "Title"), m.title), named("match-artist", a.t("艺人", "Artist"), m.artist), named("match-album", a.t("专辑", "Album"), m.album)}
	inputs := col(10, fields...)
	if wide {
		inputs = col(15, fields[0], row(12, stretch(fields[1]), stretch(fields[2])))
	} else if !l.compact {
		inputs = row(10, stretch(fields[0]), stretch(fields[1]), stretch(fields[2]))
	}
	segment := func(key, name string, symbol icon) node {
		selected := kind == key
		s := style{Direction: core.Row, Height: core.Pt(40), AlignItems: core.AlignCenter, JustifyContent: core.JustifyCenter, Gap: 7, FlexGrow: 1, FlexBasis: core.Pt(0), MinWidth: core.Pt(0), CornerRadius: 10}
		ink := muted
		if selected {
			ink, s.Background = accent, bg
			s.Hover = &style{Background: bg}
		}
		return button("match-"+key, name, s, func() { switchTo(key) }, glyph(symbol, 16, ink), label(name, 14, semi, ink))
	}
	swap := round("swap-match", a.t("交换歌名和艺人", "Swap title and artist"), lucide.ArrowUpDown, 17, 44, muted, func() {
		song, artist := m.title.GetUntracked(), m.artist.GetUntracked()
		if strings.TrimSpace(song) == "" || strings.TrimSpace(artist) == "" {
			a.toast(a.t("请先填入歌名和艺人", "Enter a title and artist first"))
			return
		}
		resetSearch()
		m.title.Set(artist)
		m.artist.Set(song)
	})
	tabs := core.HStack(style{Padding: core.All(4), CornerRadius: 14, Background: surface, FlexGrow: 1, MinWidth: core.Pt(0)}, segment("lyrics", title, lucide.MicVocal), segment("cover", imageName, lucide.ImagePlus))
	items := []node{
		row(8, tabs, swap),
		gap(18), inputs, gap(13),
		paragraph(fmt.Sprintf(a.t("用歌名、艺人和专辑查询 %s，必要时再查 LrcAPI。", "Title, artist and album go to %s, then LrcAPI if needed."), source), 12, muted), gap(15),
	}
	if album := albumOf(t); isCover && album.artist != "" && album.title != "" {
		missing := 0
		for _, other := range a.tracks {
			if other.ID != t.ID && other.Cover == "" && albumOf(other) == album {
				missing++
			}
		}
		if missing > 0 {
			name := fmt.Sprintf(a.t("同时补齐同专辑另 %d 首缺失的封面", "Also fill missing artwork on %d other tracks"), missing)
			items = append(items, row(10, ui.Switch{TestID: "fill-album", Label: name, Checked: m.fillAlbum.Get, OnChange: m.fillAlbum.Set}, stretch(paragraph(name, 13, muted))), gap(16))
		}
	}
	items = append(items, dynamic(func() node {
		m.update.Get()
		name, i := a.t("在线搜索", "Search online"), lucide.Search
		if m.busy {
			name = a.t("取消搜索", "Cancel")
			i = lucide.X
		} else if m.status != "" {
			name = a.t("重试", "Retry")
			i = lucide.RefreshCw
		}
		actions := []node{pill("online-search", name, i, true, func() { a.runMatch(m) }), pill("local-match", local, lucide.FolderOpen, false, importFile)}
		if exists {
			actions = append(actions, pill("reset-binding", a.t("恢复原始", "Reset"), lucide.RefreshCcw, false, func() {
				b := a.bindings[t.ID]
				if isCover {
					b.Cover = ""
					b.CoverSource = ""
				} else {
					b.Lyrics = ""
					b.LyricSource = ""
				}
				a.bind(t.ID, b)
				a.back()
			}))
		}
		result := []node{core.HStack(style{Wrap: core.Wrap, Gap: 10}, actions...), gap(18)}
		if m.busy {
			result = append(result, paragraph(a.t("正在搜索…", "Searching…"), 14, muted))
		}
		if m.status != "" {
			message := col(0, paragraph(m.status, 14, muted))
			if len(m.lyrics) == 0 && len(m.art) == 0 {
				message.Ref = &m.firstResult
			}
			result = append(result, message)
		}
		if count := len(m.lyrics) + len(m.art); count > 0 {
			result = append(result, row(10, label(a.t("搜索结果", "Results"), 16, semi, text), label(fmt.Sprint(count), 13, medium, muted)), gap(3))
		}
		for idx, candidate := range m.lyrics {
			syncType := a.t("纯文本", "Plain text")
			if candidate.Synced {
				syncType = a.t("同步歌词", "Synced")
			}
			provider := cmp.Or(candidate.Source, m.lyricSource)
			info := provider
			if candidate.Artist != "" {
				info += "  ·  " + candidate.Artist
			}
			if candidate.Album != "" {
				info += "  ·  " + candidate.Album
			}
			if candidate.DurationMS > 0 {
				info += "  ·  " + clock(candidate.DurationMS)
			}
			var preview string
			if lines := metadata.ParseLyrics(candidate.LRC); len(lines) > 0 {
				preview = lines[0].Text
				if len(lines) > 1 {
					preview += "\n" + lines[1].Text
				}
			}
			symbol := lucide.MicVocal
			if candidate.Synced {
				symbol = lucide.AudioLines
			}
			result = append(result, a.candidate(m, idx, glyph(symbol, 23, accent), candidate.Title, syncType+"  ·  "+info, preview, func() { a.applyLyrics(m, candidate.LRC, provider) }))
		}
		for idx, option := range m.art {
			c := option.Candidate
			side := min(152, l.usable*.26)
			img := core.Image{Source: core.ImageSource{Data: option.Data}, Style: style{Width: core.Pt(side), Height: core.Pt(side), CornerRadius: 9, Overflow: core.Hidden}, ResizeMode: core.Cover, MaxPixels: 400}
			result = append(result, a.candidate(m, idx, img, cmp.Or(c.Album, c.Title), c.Artist, option.Source, func() { a.applyCover(m, option.Data, option.Source) }))
		}
		return col(8, result...)
	}))
	if wide {
		side := min(l.usable*.32, 312)
		preview := core.VStack(style{Width: core.Pt(side)}, a.cover(t, side), gap(17),
			label(t.Title, 22, bold, text), gap(7), label(a.artist(t), 16, medium, muted), gap(6), label(a.album(t), 14, normal, muted), gap(14), label(bound, 13, medium, accent))
		return a.scroll(l, core.HStack(style{AlignItems: core.AlignStart, Gap: min(56, l.usable*.05)}, preview, stretch(items...)))
	}
	info := stretch(label(t.Title, 18, bold, text), gap(5), label(a.artist(t)+"  ·  "+a.album(t), 13, medium, muted), gap(5), label(bound, 12, medium, accent))
	panel := a.scroll(l, row(15, a.cover(t, 70), info), gap(18), col(0, items...))
	panel.TestID = "match-scroll"
	return panel
}

func (a *client) candidate(m *matcher, i int, art node, name, info, preview string, use func()) node {
	lines := []node{label(name, 15, semi, text)}
	if info != "" {
		details := paragraph(info, 12, muted)
		details.MaxLines = 2
		lines = append(lines, gap(5), details)
	}
	if preview != "" {
		detail := paragraph(preview, 13, muted)
		detail.MaxLines = 2
		lines = append(lines, gap(7), detail)
	}
	meta := stretch(lines...)
	action := a.t("使用", "Use")
	item := button(fmt.Sprintf("candidate-%d", i), action+" "+name+" "+info, style{Direction: core.Row, Gap: 12, Padding: core.All(12), CornerRadius: 14, AlignItems: core.AlignCenter, Background: surface}, use, art, meta, label(action, 13, semi, accent))
	if i == 0 {
		item.Ref = &m.firstResult
	}
	return item
}
