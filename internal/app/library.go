package app

import (
	"cmp"
	"fmt"
	"slices"
	"strconv"
	"strings"

	"github.com/daemonx666/omnimusic/internal/catalog"
	"github.com/daemonx666/omnimusic/internal/library"
	"github.com/nsgo-dev/nsgo/core"
	"github.com/nsgo-dev/nsgo/icons/lucide"
	"github.com/nsgo-dev/nsgo/ui"
)

type group struct {
	name  string
	first track
	count int
}

// The album artist can differ from the individual performers on compilations.
// Keep the displayed spelling and normalize only the comparison keys.
type albumKey struct {
	artist, title string
}

func albumOf(t track) albumKey {
	return albumKey{
		artist: strings.ToLower(cmp.Or(strings.TrimSpace(t.AlbumArtist), strings.TrimSpace(t.Artist))),
		title:  strings.ToLower(strings.TrimSpace(t.Album)),
	}
}

func (a *client) groups(kind string) []group {
	groups := []group{}
	byName := make(map[albumKey]int)
	for _, t := range a.tracks {
		name := a.album(t)
		key := albumOf(t)
		if kind == "artists" {
			name = a.artist(t)
			key = albumKey{artist: name}
		}
		if i, ok := byName[key]; ok {
			groups[i].count++
			if groups[i].first.Cover == "" && t.Cover != "" {
				groups[i].first = t
			}
		} else {
			byName[key] = len(groups)
			groups = append(groups, group{name, t, 1})
		}
	}
	return groups
}

func (a *client) groupGrid(l layout, p place) node {
	groups := a.groups(p.page)
	if len(groups) == 0 {
		return a.emptyMusic()
	}
	n := max(2, int((l.usable+18)/174))
	side := (l.usable - pt(n-1)*18) / pt(n)
	kind := "album"
	if p.page == "artists" {
		kind = "artist"
	}
	return core.List{TestID: "group-grid", Style: grow(), Count: func() int { return (len(groups) + n - 1) / n }, EstimatedSize: side + 69, Row: func(cx *core.Scope, r core.ListRow) node {
		return dynamic(func() node {
			start := r.Index() * n
			if start < 0 || start >= len(groups) {
				return gap(0)
			}
			var tiles []node
			for _, g := range groups[start:min(start+n, len(groups))] {
				key, sub := g.name, a.count(g.count)
				if kind == "album" {
					key = g.first.ID
					sub = cmp.Or(g.first.AlbumArtist, a.artist(g.first)) + "  ·  " + sub
				}
				tiles = append(tiles, a.tile(g.first, side, g.name, sub, func() { a.goTo(kind, key) }))
			}
			return core.HStack(style{Gap: 18, Padding: core.Edges{Left: l.pad, Right: l.pad, Bottom: 20}}, tiles...)
		})
	}}
}

func (a *client) rowsFor(p place) []track {
	var rows []track
	switch p.page {
	case "history":
		return a.resolve(a.session.History)
	case "queue":
		return a.state.Queue
	case "daily":
		return a.daily()
	case "smart":
		if r, ok := a.rule(p.key); ok {
			return r.Filter.ApplyAt(a.tracks, a.session.Likes, a.session.Plays, a.cx.Now())
		}
		return nil
	case "list":
		for _, l := range a.session.Lists {
			if l.ID == p.key {
				return a.resolve(l.Tracks)
			}
		}
		return nil
	case "liked", "artist", "album":
		selected, ok := a.byID(p.key)
		album := albumOf(selected)
		for _, t := range a.tracks {
			if p.page == "liked" && a.liked(t.ID) || p.page == "artist" && a.artist(t) == p.key || p.page == "album" && ok && albumOf(t) == album {
				rows = append(rows, t)
			}
		}
	case "search":
		query := strings.TrimSpace(a.query.Get())
		for _, t := range a.tracks {
			if library.Matches(t, query) {
				rows = append(rows, t)
			}
		}
	default:
		rows = slices.Clone(a.tracks)
	}
	if p.page == "album" {
		slices.SortStableFunc(rows, func(x, y track) int {
			return cmp.Or(cmp.Compare(x.Disc, y.Disc), cmp.Compare(x.Number, y.Number), cmp.Compare(x.Title, y.Title))
		})
	} else if a.sortOrder != 0 {
		slices.SortStableFunc(rows, func(x, y track) int {
			switch a.sortOrder {
			case 1:
				return strings.Compare(strings.ToLower(x.Title), strings.ToLower(y.Title))
			case 2:
				return strings.Compare(strings.ToLower(x.Artist), strings.ToLower(y.Artist))
			default:
				return cmp.Compare(a.session.Plays[y.ID], a.session.Plays[x.ID])
			}
		})
	}
	return rows
}

func (a *client) search(l layout) node {
	return dynamic(func() node {
		if len(a.tracks) == 0 {
			return a.emptyMusic()
		}
		rows := a.rowsFor(place{page: "search"})
		if len(rows) == 0 {
			return centered(glyph(lucide.Search, 30, muted), label(a.t("曲库里没有匹配的歌曲", "No songs found in this library"), 15, medium, muted), pill("search-import", a.t("导入音乐", "Import music"), lucide.Plus, false, a.pickFiles))
		}
		return a.table(l, rows, false)
	})
}

func (a *client) collection(l layout, p place) node {
	if p.page == "queue" {
		return dynamic(func() node {
			a.transport.Get()
			if len(a.state.Queue) == 0 {
				return centered(glyph(lucide.ListMusic, 36, muted), label(a.t("播放队列是空的", "Your queue is empty"), 17, semi, text), pill("open-library", a.t("去曲库", "Browse library"), lucide.Library, true, func() { a.goTo("library", "") }))
			}
			return a.table(l, a.state.Queue, true)
		})
	}
	if len(a.tracks) == 0 {
		return a.emptyMusic()
	}
	rows := a.rowsFor(p)
	content := []node{}
	if p.page == "album" && len(rows) > 0 && l.height >= 590 {
		content = append(content, a.albumHeading(l, rows))
	}
	if l.compact && p.page == "library" {
		var parts []node
		for _, d := range []destination{{"albums", lucide.Disc3}, {"artists", lucide.UserRound}, {"liked", lucide.Heart}, {"history", lucide.Clock3}} {
			parts = append(parts, pill("library-"+d.page, a.title(place{page: d.page}), d.i, false, func() { a.goTo(d.page, "") }))
		}
		content = append(content, core.Scroll{Horizontal: true, Style: style{Height: core.Pt(56), FlexShrink: core.NoShrink}, HideIndicator: true, Children: []node{core.HStack(style{Gap: 8, Padding: core.Symmetric(0, l.pad)}, parts...)}})
	}
	if len(rows) == 0 {
		hint := a.t("还没有歌曲", "No songs yet")
		if p.page == "liked" {
			hint = a.t("点歌曲旁的爱心，收藏到这里", "Press the heart beside a song to save it here")
		}
		content = append(content, centered(glyph(lucide.Music2, 34, muted), paragraph(hint, 15, muted), pill("browse", a.t("浏览曲库", "Browse library"), lucide.Library, true, func() { a.goTo("library", "") })))
	} else {
		content = append(content, a.table(l, rows, false))
	}
	return stretch(content...)
}

func (a *client) emptyMusic() node {
	return centered(glyph(lucide.LibraryBig, 38, accent), label(a.t("添加你的第一首歌", "Add your first song"), 20, semi, text), pill("empty-folder", a.t("添加音乐文件夹", "Add music folder"), lucide.FolderPlus, true, a.pickFolder), pill("empty-files", a.t("选择文件", "Choose files"), lucide.FileMusic, false, a.pickFiles))
}

func (a *client) albumHeading(l layout, rows []track) node {
	cover := rows[0]
	total, year := 0, 0
	for _, t := range rows {
		total += t.DurationMS
		year = cmp.Or(year, t.Year)
		if cover.Cover == "" && t.Cover != "" {
			cover = t
		}
	}
	side := min(160, l.usable*.285, l.height*.20)
	details := []string{}
	if year > 0 {
		details = append(details, strconv.Itoa(year))
	}
	if total > 0 {
		details = append(details, clock(total))
	}
	info := []node{label(cmp.Or(cover.AlbumArtist, a.artist(cover)), 19, bold, text)}
	if len(details) > 0 {
		info = append(info, gap(6), label(strings.Join(details, "  ·  "), 13, medium, muted))
	}
	edit := func() { a.openMatch(cover, "cover") }
	info = append(info, gap(8), row(6, pill("album-artwork", a.t("匹配封面", "Find artwork"), lucide.ImagePlus, false, edit)))
	return core.HStack(style{Padding: core.Edges{Left: l.pad, Right: l.pad, Bottom: 19}, Gap: 20},
		button("album-sleeve", a.t("匹配专辑封面", "Find album artwork"), square(side), edit, a.cover(cover, side)), stretch(info...))
}
func (a *client) table(l layout, rows []track, queue bool) node {
	toolbar := []node{}
	page := a.page.GetUntracked().page
	if !queue && len(rows) > 0 {
		toolbar = append(toolbar, pill("play-all", a.t("播放全部", "Play all"), lucide.Play, true, func() { a.player.Replace(rows, 0) }))
	}
	toolbar = append(toolbar, label(a.count(len(rows)), 13, medium, muted), core.Spacer())
	if queue {
		if a.state.Index >= 0 {
			toolbar = append(toolbar, label(fmt.Sprintf("%d / %d", a.state.Index+1, len(rows)), 13, medium, muted))
		}
	} else if page == "smart" {
		p := a.page.GetUntracked()
		toolbar = append(toolbar, round("freeze-rule", a.t("固定快照", "Save snapshot"), lucide.Pin, 17, 36, muted, func() { a.saveSnapshot(a.title(p), rows) }))
	} else if page == "library" || page == "search" || page == "liked" || page == "artist" {
		sortNames := []string{a.t("最近添加", "Newest"), a.t("歌名", "Title"), a.t("艺人", "Artist"), a.t("播放次数", "Plays")}
		if !l.compact {
			toolbar = append(toolbar, label(sortNames[a.sortOrder], 13, medium, muted))
		}
		toolbar = append(toolbar, round("sort", a.t("切换排序", "Change sort"), lucide.ArrowDownUp, 17, 36, muted, func() { a.sortOrder = (a.sortOrder + 1) % len(sortNames); a.redraw(); a.toast(sortNames[a.sortOrder]) }))
		if page == "library" {
			toolbar = append(toolbar, round("filter", a.t("筛选曲库", "Filter library"), lucide.ListFilter, 18, 36, muted, func() { a.goTo("filter", "") }))
		}
	}
	list := core.List{TestID: "songs", Style: grow(), Count: func() int { return len(rows) }, EstimatedSize: 62, MaxCells: 18,
		Key: func(i int) any {
			return struct {
				Index int
				ID    string
			}{i, rows[i].ID}
		},
		Row: func(cx *core.Scope, r core.ListRow) node {
			return dynamic(func() node {
				i := r.Index()
				if i < 0 || i >= len(rows) {
					return gap(0)
				}
				return core.VStack(style{Padding: core.Symmetric(0, max(4, l.pad-10))}, a.songRow(l, rows, i, queue))
			})
		}}
	if queue {
		list.InitialScrollIndex = max(0, a.state.Index-2)
	}
	return stretch(core.HStack(style{Padding: core.Edges{Left: l.pad, Right: l.pad, Bottom: 13}, Gap: 10}, toolbar...), list)
}

func (a *client) songRow(l layout, rows []track, i int, queue bool) node {
	t := rows[i]
	play := func() {
		if catalog.LegacyTrackNeedsRelink(t) {
			a.pickFolder()
			return
		}
		if queue {
			a.player.PlayAt(i)
		} else {
			a.player.Replace(rows, i)
		}
	}
	more := func() { a.goTo("actions", t.ID) }
	current := func() bool {
		a.transport.Get()
		if queue {
			return i == a.state.Index
		}
		s, ok := a.current()
		return ok && s.ID == t.ID
	}
	info := grow()
	info.Gap = 4
	title := label(t.Title, 14, semi, text)
	title.StyleFunc = func() style {
		if current() {
			return style{Color: accent}
		}
		return style{Color: text}
	}
	s := grow()
	s.Direction = core.Row
	s.AlignItems = core.AlignCenter
	s.Gap = 13
	s.Height = core.Pt(60)
	s.CornerRadius = 10
	inner := []node{a.cover(t, 43), core.VStack(info, title, label(a.artist(t), 12, normal, muted))}
	if l.usable > 665 {
		album := label(a.album(t), 13, normal, muted)
		album.Style.Width = core.Pct(31)
		inner = append(inner, album)
	}
	if l.usable > 830 && t.Format != "" {
		inner = append(inner, label(t.Format, 11, medium, muted))
	}
	playArea := button(fmt.Sprintf("song-%d", i), t.Title+" · "+a.artist(t), s, play, inner...)
	playArea.Style.Hover = &style{Background: core.Transparent}
	playArea.OnLongPress = tap(more)
	playArea.OnContextMenu = func(core.ContextMenuEvent) { more() }
	actions := []node{playArea}
	if !l.compact {
		if t.Artist != "" && l.usable > 820 {
			actions = append(actions, round("", a.t("查看艺人", "View artist"), lucide.UserRound, 15, 32, muted, func() { a.goTo("artist", a.artist(t)) }))
		}
		duration := label(clock(t.DurationMS), 12, normal, muted)
		if t.DurationMS <= 0 {
			duration.Content = "—"
		}
		duration.Style.Width = core.Pt(52)
		duration.Style.TextAlign = core.TextAlignCenter
		actions = append(actions, duration)
	}
	if !queue || !l.compact {
		actions = append(actions, a.heart(t, fmt.Sprintf("like-%d", i)))
	}
	if queue {
		actions = append(actions, round(fmt.Sprintf("remove-%d", i), a.t("移出队列", "Remove from queue"), lucide.X, 17, 36, muted, func() { a.player.Remove(i) }))
	} else {
		actions = append(actions, round(fmt.Sprintf("more-%d", i), a.t("更多", "More"), lucide.Ellipsis, 19, 36, muted, more))
	}
	row := core.HStack(style{Height: core.Pt(62), Gap: 3, Padding: core.Symmetric(0, 10), CornerRadius: 10, Hover: &style{Background: hover}}, actions...)
	row.StyleFunc = func() style {
		if current() {
			return style{Background: accent.Faded(.065)}
		}
		return style{}
	}
	return row
}

func (a *client) playlists(l layout) node {
	items := []node{core.HStack(style{Wrap: core.Wrap, Gap: 10}, pill("new-list", a.t("新建歌单", "New playlist"), lucide.Plus, true, func() { a.goTo("newList", "") }), pill("import-list", a.t("导入歌单", "Import playlist"), lucide.Upload, false, a.importList)), gap(18)}
	for _, d := range []destination{{"liked", lucide.Heart}, {"history", lucide.Clock3}, {"daily", lucide.Sparkles}} {
		items = append(items, a.option("lists-"+d.page, d.i, a.title(place{page: d.page}), "", func() { a.goTo(d.page, "") }))
	}
	items = append(items, a.option("new-rule", lucide.ListFilter, a.t("新建智能歌单", "New smart playlist"), "", func() { a.goTo("filter", "") }))
	if len(a.session.Rules) > 0 {
		items = append(items, gap(18), separator(), gap(10))
		for _, r := range a.session.Rules {
			items = append(items, a.option("smart-"+r.ID, lucide.ListFilter, r.Name, "", func() { a.goTo("smart", r.ID) }))
		}
	}
	if len(a.session.Lists) > 0 {
		items = append(items, gap(18), separator(), gap(10))
	}
	for _, list := range a.session.Lists {
		items = append(items, a.option("list-"+list.ID, lucide.ListMusic, list.Name, a.count(len(list.Tracks)), func() { a.goTo("list", list.ID) }))
	}
	return a.scroll(l, items...)
}

func field(id, title string, val *core.Signal[string]) ui.Input {
	return ui.Input{TestID: id, Label: title, Placeholder: title, Value: val.Get, OnChange: val.Set, MaxLength: 256, NoAutoCorrect: true, Style: style{Height: core.Pt(42), CornerRadius: 10, Background: surface, FontSize: 14, Padding: core.Symmetric(0, 13)}}
}
func (a *client) newList(l layout, key string) node {
	name := a.draftFor(place{page: "newList", key: key}).name
	save := func() {
		var ids []string
		if _, ok := a.byID(key); ok {
			ids = []string{key}
		}
		a.addList(name.GetUntracked(), ids)
	}
	return a.scroll(l, field("list-name", a.t("歌单名称", "Playlist name"), name), gap(16), row(10, pill("save-list", a.t("创建", "Create"), lucide.Check, true, save)))
}
func (a *client) option(id string, i icon, name, value string, fn func()) node {
	s := style{Height: core.Pt(54), Direction: core.Row, Gap: 12, AlignItems: core.AlignCenter, Padding: core.Symmetric(0, 10), CornerRadius: 10}
	items := []node{glyph(i, 19, muted), label(name, 15, medium, text), core.Spacer()}
	if value != "" {
		items = append(items, label(value, 13, normal, muted))
	}
	return button(id, name, s, fn, append(items, glyph(lucide.ChevronRight, 15, muted))...)
}
func (a *client) actions(l layout, id string) node {
	t, ok := a.byID(id)
	if !ok {
		return a.emptyMusic()
	}
	info := stretch(label(t.Title, 19, bold, text), gap(6), label(a.artist(t)+"  ·  "+a.album(t), 13, normal, muted), gap(5), label(strings.TrimSpace(t.Format+"   "+clock(t.DurationMS)), 12, normal, muted))
	items := []node{row(15, a.cover(t, 84), info, a.heart(t, "like-track")), gap(18), separator(), gap(6)}
	if catalog.LegacyTrackNeedsRelink(t) {
		items = append(items, a.option("relink", lucide.FolderSync, a.t("重新选择音乐文件夹", "Reconnect music folder"), "", a.pickFolder))
	}
	items = append(items,
		a.option("play-next", lucide.ListStart, a.t("下一首播放", "Play next"), "", func() { a.player.InsertNext(t); a.back(); a.toast(a.t("已设为下一首", "Playing next")) }),
		a.option("append", lucide.ListPlus, a.t("添加到播放队列", "Add to queue"), "", func() { a.player.Append(t); a.back(); a.toast(a.t("已加入队列", "Added to queue")) }),
		a.option("lyrics", lucide.MicVocal, a.t("匹配歌词", "Match lyrics"), a.bindings[t.ID].LyricSource, func() { a.openMatch(t, "lyrics") }),
		a.option("artwork", lucide.ImagePlus, a.t("匹配专辑封面", "Match artwork"), a.bindings[t.ID].CoverSource, func() { a.openMatch(t, "cover") }))
	if t.Album != "" {
		items = append(items, a.option("show-album", lucide.Disc3, a.t("查看专辑", "View album"), t.Album, func() { a.goTo("album", t.ID) }))
	}
	if t.Artist != "" {
		items = append(items, a.option("show-artist", lucide.UserRound, a.t("查看艺人", "View artist"), t.Artist, func() { a.goTo("artist", a.artist(t)) }))
	}
	items = append(items, gap(18), label(a.t("添加到歌单", "Add to playlist"), 16, semi, text), gap(8), a.option("new-from-song", lucide.Plus, a.t("新建歌单", "New playlist"), "", func() { a.goTo("newList", t.ID) }))
	for idx, list := range a.session.Lists {
		items = append(items, a.option("add-to-"+list.ID, lucide.ListMusic, list.Name, a.count(len(list.Tracks)), func() {
			a.session.Lists[idx].Tracks = append(list.Tracks, t.ID)
			a.redraw()
			a.save(nil, nil)
			a.back()
			a.toast(a.t("已添加到 ", "Added to ") + list.Name)
		}))
	}
	return a.scroll(l, items...)
}

func (a *client) filters(l layout) node {
	d := a.draftFor(a.page.GetUntracked())
	input := func(id string, name string, value *core.Signal[string]) node {
		return stretch(label(name, 12, medium, muted), gap(5), field(id, name, value))
	}
	pairs := []node{
		row(12, input("artist", a.t("艺人", "Artist"), d.artist), input("album", a.t("专辑", "Album"), d.album)),
		row(12, input("genre", a.t("流派", "Genre"), d.genre), input("folder", a.t("音乐目录", "Music folder"), d.folder)),
		row(12, input("from", a.t("起始年份", "From year"), d.from), input("until", a.t("结束年份", "To year"), d.until)),
		row(12, input("plays", a.t("至少播放次数", "Minimum plays"), d.plays), input("days", a.t("最近几天添加", "Added within days"), d.days)),
	}
	if l.usable > 800 {
		pairs = []node{row(12, stretch(pairs[0]), stretch(pairs[1])), row(12, stretch(pairs[2]), stretch(pairs[3]))}
	}
	top := []node{field("rule-name", a.t("智能歌单名称", "Smart playlist name"), d.name)}
	if d.page.key != "" {
		top = []node{row(8, stretch(top[0]), round("delete-rule", a.t("移除智能歌单", "Remove smart playlist"), lucide.Trash, 18, 38, muted, func() { a.removePlaylist(d.page) }))}
	}
	return a.scroll(l, col(14, append(top, pairs...)...), gap(15), dynamic(func() node {
		a.revision.Get()
		f, valid := d.criteria()
		if !valid {
			return paragraph(a.t("请填写四位年份并按先后排列。天数和次数应是 0 到 9999 的整数。", "Use four-digit years in order and counts from 0 to 9999."), 14, muted)
		}
		rows := f.ApplyAt(a.tracks, a.session.Likes, a.session.Plays, a.cx.Now())
		liked := pill("liked-only", a.t("只看喜欢", "Liked only"), lucide.Heart, d.liked.Get(), func() { d.liked.Set(!d.liked.GetUntracked()) })
		save := a.t("保存智能歌单", "Save smart playlist")
		if d.page.key != "" {
			save = a.t("保存规则", "Save changes")
		}
		buttons := []node{pill("save-filter", save, lucide.ListFilter, true, func() { a.saveSmart(d, f) })}
		if len(rows) > 0 {
			buttons = append(buttons, pill("filtered-play", a.t("播放", "Play"), lucide.Play, false, func() { a.player.Replace(rows, 0) }),
				pill("save-snapshot", a.t("固定快照", "Save snapshot"), lucide.Pin, false, func() { a.saveSnapshot(d.name.GetUntracked(), rows) }))
		}
		children := []node{row(10, liked, label(a.count(len(rows)), 13, medium, muted)), gap(9), core.HStack(style{Wrap: core.Wrap, Gap: 9}, buttons...), gap(12)}
		for i := range min(12, len(rows)) {
			children = append(children, a.songRow(l, rows, i, false))
		}
		return col(3, children...)
	}))
}
