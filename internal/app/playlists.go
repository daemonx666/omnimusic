package app

import (
	"fmt"
	"slices"
	"strconv"
	"strings"
	"uuid"

	"github.com/daemonx666/omnimusic/internal/catalog"
	"github.com/daemonx666/omnimusic/internal/library"
	"github.com/nsgo-dev/nsgo/core"
	"github.com/nsgo-dev/nsgo/icons/lucide"
)

// A draft survives keyboard and window layout changes. Only Save commits it.
type playlistDraft struct {
	page                               place
	name, artist, album, genre, folder *core.Signal[string]
	from, until, plays, days           *core.Signal[string]
	liked                              *core.Signal[bool]
	ids                                *core.Signal[[]string]
}

func (a *client) rule(id string) (catalog.SmartRule, bool) {
	for _, r := range a.session.Rules {
		if r.ID == id {
			return r, true
		}
	}
	return catalog.SmartRule{}, false
}

func (a *client) draftFor(p place) *playlistDraft {
	if a.draft != nil && a.draft.page == p {
		return a.draft
	}
	var name string
	var ids []string
	var f library.Filter
	switch p.page {
	case "editList":
		for _, list := range a.session.Lists {
			if list.ID == p.key {
				name, ids = list.Name, slices.Clone(list.Tracks)
				break
			}
		}
	case "filter":
		if r, ok := a.rule(p.key); ok {
			name, f = r.Name, r.Filter
		}
	}
	input := func(v string) *core.Signal[string] { return core.NewSignal(a.cx, v) }
	number := func(v int) *core.Signal[string] {
		if v <= 0 {
			return input("")
		}
		return input(strconv.Itoa(v))
	}
	a.draft = &playlistDraft{page: p, name: input(name), ids: core.NewSignalFunc(a.cx, ids, slices.Equal[[]string]),
		artist: input(f.Artist), album: input(f.Album), genre: input(f.Genre), folder: input(f.Folder),
		from: number(f.MinYear), until: number(f.MaxYear), plays: number(f.MinPlays), days: number(f.Days), liked: core.NewSignal(a.cx, f.LikedOnly)}
	return a.draft
}

func (a *client) saveListDraft(d *playlistDraft) {
	if a.draft != d {
		return
	}
	name := strings.TrimSpace(d.name.GetUntracked())
	if name == "" {
		a.toast(a.t("请输入歌单名称", "Enter a playlist name"))
		return
	}
	for i, list := range a.session.Lists {
		if list.ID == d.page.key {
			list.Name, list.Tracks = name, slices.Clone(d.ids.GetUntracked())
			a.session.Lists[i] = list
			a.save(nil, nil)
			a.redraw()
			a.back()
			a.toast(a.t("歌单已保存", "Playlist saved"))
			return
		}
	}
}

func (a *client) removePlaylist(p place) {
	a.confirm(a.t("移除这个歌单？", "Remove this playlist?"),
		a.t("曲库、音乐文件和当前队列均会保留。", "Your library, audio files and play queue will stay in place."),
		a.t("移除", "Remove"), func() {
			if a.page.GetUntracked() != p {
				return
			}
			view := "list"
			if p.page == "filter" {
				view = "smart"
				a.session.Rules = slices.DeleteFunc(a.session.Rules, func(r catalog.SmartRule) bool { return r.ID == p.key })
			} else {
				a.session.Lists = slices.DeleteFunc(a.session.Lists, func(v catalog.Playlist) bool { return v.ID == p.key })
			}
			a.backstack = slices.DeleteFunc(a.backstack, func(v place) bool { return v.key == p.key && (v.page == view || v.page == p.page) })
			a.save(nil, nil)
			a.redraw()
			a.back()
		})
}

func (d *playlistDraft) move(from, to int) {
	ids := slices.Clone(d.ids.GetUntracked())
	if from < 0 || from >= len(ids) || to < 0 || to >= len(ids) || from == to {
		return
	}
	id := ids[from]
	ids = slices.Delete(ids, from, from+1)
	d.ids.Set(slices.Insert(ids, to, id))
}

func (a *client) editPlaylist(l layout, p place) node {
	d := a.draftFor(p)
	save := func() { a.saveListDraft(d) }
	title := field("list-name", a.t("歌单名称", "Playlist name"), d.name)
	title.OnSubmit = func(v string) { d.name.Set(v); save() }
	top := core.VStack(style{Gap: 12, Padding: core.Edges{Left: l.pad, Right: l.pad, Bottom: 12}},
		title, row(8, pill("save-list", a.t("保存", "Save"), lucide.Check, true, save),
			dynamic(func() node { return label(a.count(len(d.ids.Get())), 13, medium, muted) }),
			core.Spacer(), round("delete-list", a.t("移除歌单", "Remove playlist"), lucide.Trash, 17, 36, muted, func() { a.removePlaylist(p) })))
	list := core.List{TestID: "edit-songs", Style: grow(), Count: func() int { return len(d.ids.Get()) }, EstimatedSize: 62,
		Row: func(cx *core.Scope, r core.ListRow) node {
			return dynamic(func() node {
				i, ids := r.Index(), d.ids.Get()
				if i < 0 || i >= len(ids) {
					return gap(0)
				}
				song, ok := a.byID(ids[i])
				if !ok {
					song.Title = a.t("未找到原曲", "Missing track")
				}
				control := func(action, name string, ico icon, to int) node {
					if to < 0 || to >= len(ids) {
						return core.View{Style: square(35)}
					}
					return round(fmt.Sprintf("%s-%d", action, i), name, ico, 17, 35, muted, func() { d.move(i, to) })
				}
				remove := func() {
					fresh := slices.Clone(d.ids.GetUntracked())
					if i < len(fresh) && fresh[i] == ids[i] {
						d.ids.Set(slices.Delete(fresh, i, i+1))
					}
				}
				return core.HStack(style{Height: core.Pt(62), Padding: core.Symmetric(0, l.pad), Gap: 7},
					a.cover(song, 40), stretch(label(song.Title, 14, semi, text), gap(4), label(a.artist(song), 12, medium, muted)),
					control("up", a.t("上移", "Move up"), lucide.ChevronUp, i-1),
					control("down", a.t("下移", "Move down"), lucide.ChevronDown, i+1),
					round(fmt.Sprintf("drop-%d", i), a.t("移出歌单", "Remove song"), lucide.X, 17, 35, muted, remove))
			})
		}}
	return stretch(top, list)
}

func (d *playlistDraft) criteria() (library.Filter, bool) {
	read := func(s *core.Signal[string]) string { return strings.TrimSpace(s.Get()) }
	parse := func(s *core.Signal[string]) int {
		value := read(s)
		if value == "" {
			return 0
		}
		n, err := strconv.Atoi(value)
		if err != nil || n < 0 || n > 9999 {
			return -1
		}
		return n
	}
	f := library.Filter{Artist: read(d.artist), Album: read(d.album), Genre: read(d.genre), Folder: read(d.folder),
		MinYear: parse(d.from), MaxYear: parse(d.until), MinPlays: parse(d.plays), Days: parse(d.days), LikedOnly: d.liked.Get()}
	return f, f.MinPlays >= 0 && f.Days >= 0 && (f.MinYear == 0 || f.MinYear >= 1000) && (f.MaxYear == 0 || f.MaxYear >= 1000) && (f.MaxYear == 0 || f.MinYear <= f.MaxYear)
}

func (a *client) saveSmart(d *playlistDraft, f library.Filter) {
	if a.draft != d {
		return
	}
	name := strings.TrimSpace(d.name.GetUntracked())
	if name == "" {
		a.toast(a.t("请输入智能歌单名称", "Enter a smart playlist name"))
		return
	}
	id := d.page.key
	if id == "" {
		id = uuid.New().String()
		a.session.Rules = append(a.session.Rules, catalog.SmartRule{ID: id, Name: name, Filter: f})
	} else {
		for i, r := range a.session.Rules {
			if r.ID == id {
				a.session.Rules[i] = catalog.SmartRule{ID: id, Name: name, Filter: f}
				break
			}
		}
	}
	a.save(nil, nil)
	a.redraw()
	if d.page.key != "" {
		a.back()
	} else {
		a.goTo("smart", id)
	}
}

func (a *client) saveSnapshot(name string, rows []track) {
	ids := make([]string, len(rows))
	for i, t := range rows {
		ids[i] = t.ID
	}
	if name = strings.TrimSpace(name); name == "" {
		name = a.t("筛选结果", "Selection")
	}
	a.addList(name+" · "+a.cx.Now().Format("01-02 15:04"), ids)
}
