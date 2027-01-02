package app

import (
	"github.com/nsgo-dev/nsgo/core"
	"github.com/nsgo-dev/nsgo/icons/lucide"
	"github.com/nsgo-dev/nsgo/ui"
)

type layout struct {
	width, height, sidebar, pad, usable pt
	compact                             bool
}

func measure(cx *core.Scope) layout {
	size := cx.Env().Window()
	safe := cx.Env().SafeArea()
	width := max(1, size.Width-safe.Left-safe.Right)
	l := layout{width: width, height: size.Height - safe.Top - safe.Bottom, compact: width < 760, pad: 32}
	switch {
	case l.compact:
		l.pad = 18
	case width < 1010:
		l.sidebar = 184
		l.pad = 22
	case width < 1400:
		l.sidebar = 210
	default:
		l.sidebar = 236
		l.pad = 40
	}
	l.usable = max(1, l.width-l.sidebar-2*l.pad)
	return l
}

func (a *client) view() node {
	a.cx.SetTitle("OmniMusic")
	return dynamic(func() node {
		l := measure(a.cx)
		if a.mini.Get() {
			return a.miniPlayer(l)
		}
		root := style{FlexGrow: 1, Background: bg, Color: text, Overflow: core.Hidden}
		if !l.compact || a.page.Get().page != "now" {
			root.PaddingEnv = core.EnvAll(core.EnvSafeArea)
		}
		if h := a.cx.Env().KeyboardHeight(); h > 0 {
			root.Padding.Bottom = h
		}
		if !a.ready.Get() {
			if fail := a.startupError.Get(); fail != "" {
				return core.VStack(root, centered(a.brand(), paragraph(fail, 15, muted),
					pill("retry-open", a.t("重试", "Retry"), lucide.RefreshCw, true, a.start),
					pill("skip-legacy", a.t("仅打开新版曲库", "Open without migration"), lucide.Library, false, func() { a.openLibrary(false) })))
			}
			return core.VStack(root, centered(a.brand()))
		}
		body := dynamic(func() node {
			p := a.page.Get()
			content := dynamic(func() node {
				a.revision.Get()
				switch p.page {
				case "home":
					return a.home(l)
				case "search":
					return a.search(l)
				case "now":
					return a.nowPlaying(l)
				case "match":
					return a.matchView(l)
				case "actions":
					return a.actions(l, p.key)
				case "settings":
					return a.settings(l)
				case "sources":
					return a.sources(l)
				case "newList":
					return a.newList(l, p.key)
				case "editList":
					return a.editPlaylist(l, p)
				case "lists":
					return a.playlists(l)
				case "albums", "artists":
					return a.groupGrid(l, p)
				case "filter":
					return a.filters(l)
				default:
					return a.collection(l, p)
				}
			})
			if p.page == "now" {
				s := grow()
				s.Overflow = core.Hidden
				if l.compact {
					// Let the sleeve reach the screen edges. Only interactive
					// content needs to avoid the camera and home indicator.
					inset := style{FlexGrow: 1, PaddingEnv: core.EnvAll(core.EnvSafeArea)}
					return core.VStack(s, a.playerBackground(), core.VStack(inset, a.header(l, p), content))
				}
				return core.VStack(s, a.playerBackground(), a.header(l, p), content)
			}
			return stretch(a.header(l, p), content)
		})
		var panes []node
		if !l.compact {
			panes = append(panes, dynamic(func() node { a.revision.Get(); return a.side(l, a.page.Get()) }))
		}
		panes = append(panes, body)
		area := grow()
		area.AlignItems = core.AlignStretch
		children := []node{core.HStack(area, panes...), dynamic(func() node {
			a.transport.Get()
			if l.compact {
				if a.page.Get().page == "now" {
					return gap(0)
				}
				if a.state.Index < 0 {
					return gap(0)
				}
			}
			return a.playerBar(l)
		})}
		if l.compact {
			children = append(children, dynamic(func() node {
				if a.cx.Env().KeyboardHeight() > 0 || a.page.Get().page == "now" {
					return gap(0)
				}
				return a.tabs(a.page.Get())
			}))
		}
		children = append(children, dynamic(func() node {
			msg := a.notice.Get()
			if a.scanning.Get() {
				msg = a.t("正在读取音乐…", "Reading music…")
			}
			if msg == "" {
				return gap(0)
			}
			bottom := pt(104)
			if l.compact {
				bottom = 136
				if a.page.Get().page == "now" {
					bottom = 20
				}
			}
			return core.View{TestID: "notice", PointerEvents: core.PointerEventsNone, Style: style{Position: core.Absolute, Bottom: core.Pt(bottom), AlignSelf: core.AlignCenter, MaxWidth: core.Pct(90), Background: hover, BorderColor: edge, BorderWidth: 1, CornerRadius: 14, Padding: core.Symmetric(10, 18)}, Children: []node{paragraph(msg, 13, text)}}
		}))
		return core.View{TestID: "shell", Style: root, OnFileDrop: a.drop, Children: children}
	})
}

func (a *client) brand() node {
	mark := square(32)
	mark.CornerRadius = 10
	mark.Background = accent
	mark.AlignItems = core.AlignCenter
	mark.JustifyContent = core.JustifyCenter
	word := label("OmniMusic", 19, bold, text)
	word.Style.LetterSpacing = -.65
	return row(10, core.VStack(mark, glyph(lucide.AudioLines, 23, onAccent)), word)
}

type destination struct {
	page string
	i    icon
}

func (a *client) side(l layout, p place) node {
	nav := func(page, key, name string, i icon) node {
		active := page == p.page && (key == "" || key == p.key) || page == "albums" && p.page == "album" || page == "artists" && p.page == "artist"
		s := style{Direction: core.Row, AlignItems: core.AlignCenter, Gap: 13, Height: core.Pt(41), CornerRadius: 10, Padding: core.Symmetric(0, 14)}
		c, w := muted, medium
		if active {
			s.Background = accent.Faded(.115)
			s.Hover = &style{Background: accent.Faded(.17)}
			c = accent
			w = semi
		}
		id := "nav-" + page
		if key != "" {
			id += "-" + key
		}
		v := button(id, name, s, func() {
			if page == "search" {
				a.find()
			} else {
				a.goTo(page, key)
			}
		}, glyph(i, 18, c), label(name, 14, w, c))
		v.Selected = func() bool { return active }
		return v
	}
	section := func(name string) node {
		s := label(name, 11, semi, muted)
		s.Style.LetterSpacing = .45
		return core.VStack(style{Padding: core.Edges{Top: 24, Left: 14, Bottom: 8}}, s)
	}
	items := []node{}
	for _, d := range []destination{{"home", lucide.House}, {"search", lucide.Search}, {"library", lucide.LibraryBig}, {"albums", lucide.Disc3}, {"artists", lucide.UserRound}, {"liked", lucide.Heart}, {"history", lucide.Clock3}} {
		if d.page == "library" {
			items = append(items, section(a.t("我的音乐", "LIBRARY")))
		}
		items = append(items, nav(d.page, "", a.title(place{page: d.page}), d.i))
	}
	playlist := a.title(place{page: "lists"})
	items = append(items, gap(18), core.HStack(style{Padding: core.Edges{Left: 14, Right: 5}},
		button("nav-lists", playlist, style{CornerRadius: 6, Padding: core.Symmetric(6, 0)}, func() { a.goTo("lists", "") }, label(playlist, 12, semi, muted)), core.Spacer(),
		round("new-playlist", a.t("新建歌单", "New playlist"), lucide.Plus, 17, 30, muted, func() { a.goTo("newList", "") })))
	for _, list := range a.session.Lists {
		items = append(items, nav("list", list.ID, list.Name, lucide.ListMusic))
	}
	for _, rule := range a.session.Rules {
		items = append(items, nav("smart", rule.ID, rule.Name, lucide.ListFilter))
	}
	if len(a.session.Lists) == 0 && len(a.session.Rules) == 0 {
		items = append(items, nav("daily", "", a.title(place{page: "daily"}), lucide.Sparkles))
	}
	return core.VStack(style{Width: core.Pt(l.sidebar), FlexShrink: core.NoShrink, Background: surface, Borders: core.Edges{Right: 1}, BorderColor: edge, Padding: core.Symmetric(12, 12)},
		core.VStack(style{Padding: core.Edges{Top: 10, Left: 12, Bottom: 24}}, a.brand()),
		core.Scroll{Style: grow(), HideIndicator: true, Children: []node{col(3, items...)}},
		gap(8), separator(), gap(8),
		button("add-folder", a.t("添加音乐", "Add music"), style{Direction: core.Row, AlignItems: core.AlignCenter, Gap: 13, Height: core.Pt(40), CornerRadius: 10, Padding: core.Symmetric(0, 14)}, a.pickFolder, glyph(lucide.FolderPlus, 18, muted), label(a.t("添加音乐", "Add music"), 14, medium, muted)),
		nav("settings", "", a.title(place{page: "settings"}), lucide.Settings2))
}

func (a *client) tabs(p place) node {
	var tabs []node
	for _, d := range []destination{{"home", lucide.House}, {"search", lucide.Search}, {"library", lucide.LibraryBig}, {"lists", lucide.ListMusic}, {"settings", lucide.Settings2}} {
		name := a.title(place{page: d.page})
		if d.page == "library" {
			name = a.t("曲库", "Library")
		}
		c := muted
		if p.page == d.page || d.page == "lists" && (p.page == "list" || p.page == "smart" || p.page == "editList") {
			c = accent
		}
		s := grow()
		s.AlignItems = core.AlignCenter
		s.JustifyContent = core.JustifyCenter
		s.Gap = 4
		s.Height = core.Pt(55)
		s.CornerRadius = 12
		tabs = append(tabs, button("nav-"+d.page, name, s, func() {
			if d.page == "search" {
				a.find()
			} else {
				a.goTo(d.page, "")
			}
		}, glyph(d.i, 20, c), label(name, 11, medium, c)))
	}
	return core.HStack(style{Padding: core.Symmetric(4, 6), Background: bg, BorderColor: edge, Borders: core.Edges{Top: 1}, FlexShrink: core.NoShrink}, tabs...)
}

func (a *client) header(l layout, p place) node {
	s := style{Padding: core.Symmetric(0, l.pad), Gap: 10, Height: core.Pt(76), FlexShrink: core.NoShrink}
	if l.compact {
		s.Height = core.Pt(64)
		s.Gap = 6
	}
	children := []node{}
	if p.page != "home" {
		backIcon := lucide.ChevronLeft
		if p.page == "now" {
			backIcon = lucide.ChevronDown
		}
		children = append(children, round("back", a.t("返回", "Back"), backIcon, 20, 36, muted, func() { a.back() }))
	}
	if p.page == "home" && l.compact {
		children = append(children, a.brand())
	} else if p.page == "search" {
		field := grow()
		field.Height = core.Pt(40)
		field.CornerRadius = 20
		field.Background = surface
		field.FontSize = 15
		field.Padding = core.Symmetric(0, 16)
		name := a.t("搜索歌曲、艺人或专辑", "Search songs, artists or albums")
		children = append(children, ui.Input{TestID: "query", Label: name, Placeholder: name, Value: a.query.Get, Ref: &a.searchField, OnChange: a.query.Set, AutoFocus: true, NoAutoCorrect: true, MaxLength: 180, Style: field},
			round("clear-search", a.t("清空", "Clear"), lucide.X, 18, 36, muted, func() { a.query.Set(""); a.searchField.Focus() }))
		return core.HStack(s, children...)
	} else {
		title := label(a.title(p), 22, bold, text)
		if p.page == "home" {
			hour := a.cx.Now().Hour()
			switch {
			case hour < 5:
				title.Content = a.t("夜深了", "Late night")
			case hour < 12:
				title.Content = a.t("早上好", "Good morning")
			case hour < 18:
				title.Content = a.t("下午好", "Good afternoon")
			default:
				title.Content = a.t("晚上好", "Good evening")
			}
			title.Style.FontSize = 25
		}
		children = append(children, title)
	}
	children = append(children, core.Spacer())
	if p.page == "now" {
		children = append(children, dynamic(func() node {
			a.transport.Get()
			if t, ok := a.current(); ok {
				return round("match", a.t("歌词与封面", "Lyrics & artwork"), lucide.WandSparkles, 19, 38, accent, func() { a.openMatch(t, "lyrics") })
			}
			return gap(0)
		}))
	} else if !l.compact && l.usable > 560 {
		name := a.t("搜索歌曲、艺人或专辑", "Search music, artists or albums")
		key := "Ctrl F"
		if a.cx.Env().OS() == core.OSMacOS {
			key = "⌘ F"
		}
		children = append(children, button("find", name, style{Direction: core.Row, AlignItems: core.AlignCenter, Gap: 10, Width: core.Pt(min(325, l.usable*.39)), Height: core.Pt(38), CornerRadius: 19, Background: surface, Padding: core.Symmetric(0, 14)}, a.find, glyph(lucide.Search, 16, muted), label(name, 13, normal, muted), core.Spacer(), label(key, 11, normal, muted)))
	} else if p.page == "home" || p.page == "library" {
		children = append(children, round("find", a.t("搜索", "Search"), lucide.Search, 20, 38, muted, a.find))
	}
	if p.page == "home" || p.page == "library" {
		children = append(children, round("import", a.t("导入音乐", "Import music"), lucide.Plus, 22, 38, text, a.pickFiles))
	} else if p.page == "queue" && len(a.state.Queue) > 0 {
		children = append(children, round("clear-queue", a.t("清空队列", "Clear queue"), lucide.ListRestart, 20, 40, muted, a.confirmClear))
	} else if p.page == "list" || p.page == "smart" || p.page == "liked" {
		if p.page == "list" {
			children = append(children, round("edit-list", a.t("编辑歌单", "Edit playlist"), lucide.SquarePen, 19, 38, muted, func() { a.goTo("editList", p.key) }))
		}
		if p.page == "smart" {
			children = append(children, round("edit-rule", a.t("编辑规则", "Edit rule"), lucide.ListFilter, 19, 38, muted, func() { a.goTo("filter", p.key) }))
		}
		children = append(children, round("export-list", a.t("导出歌单", "Export playlist"), lucide.Download, 19, 38, muted, func() { a.exportList(p) }))
	}
	return core.HStack(s, children...)
}
