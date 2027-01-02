package app

import (
	"cmp"
	"fmt"
	"slices"
	"strings"

	"github.com/daemonx666/omnimusic/internal/art"
	"github.com/daemonx666/omnimusic/internal/library"
	"github.com/nsgo-dev/nsgo/core"
	"github.com/nsgo-dev/nsgo/icons/lucide"
)

var studioTracks = []track{
	{ID: "p:omni.studio:dawn", Title: "雾中来信", Artist: "OmniMusic", Album: "清晨", Path: "dawn.mp3", DurationMS: 27000, Format: "MP3"},
	{ID: "p:omni.studio:tram", Title: "蓝线末班车", Artist: "OmniMusic", Album: "夜行", Path: "tram.mp3", DurationMS: 22200, Format: "MP3"},
	{ID: "p:omni.studio:tide", Title: "月落潮生", Artist: "OmniMusic", Album: "潮汐", Path: "tide.mp3", DurationMS: 33000, Format: "MP3"},
}

func (a *client) daily() []track {
	return library.Daily(a.tracks, a.session.Likes, a.session.Plays, a.cx.Now(), 30)
}
func (a *client) scroll(l layout, items ...node) core.Scroll {
	return core.Scroll{Style: grow(), Children: []node{core.VStack(style{Padding: core.Edges{Left: l.pad, Right: l.pad, Bottom: 32}}, items...)}}
}
func (a *client) section(title string, action func()) node {
	contents := []node{label(title, 20, bold, text), core.Spacer()}
	if action != nil {
		contents = append(contents, button("", a.t("查看全部", "See all ")+title, style{Direction: core.Row, Gap: 4, AlignItems: core.AlignCenter, CornerRadius: 9, Padding: core.Symmetric(7, 9)}, action, label(a.t("查看全部", "See all"), 12, medium, muted), glyph(lucide.ChevronRight, 14, muted)))
	}
	return core.HStack(style{Height: core.Pt(46)}, contents...)
}
func (a *client) home(l layout) node {
	empty := len(a.tracks) == 0
	items := []node{a.hero(l, empty)}
	if empty {
		items = append(items, gap(20), a.section(a.t("原创试听", "Studio originals"), nil), gap(6), a.studioShelf(l))
	} else {
		list := a.resolve(a.session.History)
		title, dest := a.t("接着听", "Listen again"), "history"
		if len(list) < 3 {
			list = a.tracks
			title, dest = a.t("最近添加", "Recently added"), "library"
		}
		items = append(items, gap(15), a.shelf(l, list, title, dest))
		groups := a.groups("albums")
		if len(groups) > 1 {
			// Avoid repeating all the same artwork in two adjacent rows.
			seen := make(map[albumKey]bool)
			for _, t := range list[:min(len(list), max(3, int(l.usable/shelfSide(l))))] {
				seen[albumOf(t)] = true
			}
			slices.SortStableFunc(groups, func(x, y group) int {
				if seen[albumOf(x.first)] == seen[albumOf(y.first)] {
					return 0
				}
				if seen[albumOf(x.first)] {
					return 1
				}
				return -1
			})
			items = append(items, gap(17), a.albumShelf(l, groups))
		}
		if len(a.tracks) > 1 {
			songs := a.tracks
			if dest == "library" {
				songs = a.daily()
			}
			items = append(items, gap(18), a.section(a.t("随心听", "On rotation"), func() { a.goTo("daily", "") }))
			for i := range min(6, len(songs)) {
				items = append(items, a.songRow(l, songs, i, false))
			}
		}
	}
	return a.scroll(l, items...)
}

func (a *client) hero(l layout, empty bool) node {
	height := min(336, max(203, l.usable*.29))
	if l.height < 660 && !l.compact {
		height = 184
	}
	if l.compact {
		height = min(250, max(184, l.usable*.47))
	}
	title, sub, kicker := a.t("每日推荐", "Daily mix"), "", a.t("为你推荐", "MADE FOR YOU")
	primary, secondary := a.t("播放推荐", "Play mix"), a.t("查看曲目", "Track list")
	play, more := func() { a.player.Replace(a.daily(), 0) }, func() { a.goTo("daily", "") }
	glyphMain := playMark
	if empty {
		title = a.t("听你喜欢的", "Your music")
		kicker = a.t("本地曲库", "MUSIC LIBRARY")
		sub = a.t("从一个音乐文件夹开始", "Start with a music folder")
		primary, secondary = a.t("添加文件夹", "Add folder"), a.t("选择文件", "Open files")
		play, more = a.pickFolder, a.pickFiles
		glyphMain = lucide.FolderPlus
	} else {
		var artists []string
		for _, t := range a.daily() {
			if t.Artist != "" && !slices.Contains(artists, t.Artist) {
				artists = append(artists, t.Artist)
			}
			if len(artists) == 3 {
				break
			}
		}
		sub = cmp.Or(strings.Join(artists, "  ·  "), a.count(min(len(a.tracks), 30)))
		kicker = a.cx.Now().Format("01 / 02") + "    " + kicker
	}
	white := core.RGB(0xffffff)
	imageStyle := fill()
	imageStyle.Width = core.Pct(100)
	imageStyle.Height = core.Pct(100)
	overlay := fill()
	overlay.Gradients = []core.Gradient{core.LinearGradient(90, core.RGBA(0x07090e, .58), core.RGBA(0x07090e, .08), core.Transparent)}
	space := min(48, max(24, height*.136))
	titleSize := min(54, max(34, height*.18))
	width := core.Pct(58)
	if l.compact {
		space = 20
		titleSize = 32
		width = core.Pct(87)
		overlay.Gradients = []core.Gradient{core.LinearGradient(90, core.RGBA(0x09090c, .86), core.RGBA(0x09090c, .38), core.RGBA(0x09090c, .08))}
	}
	eyebrow := label(kicker, 11, semi, white.Faded(.82))
	eyebrow.Style.LetterSpacing = 1.1
	heading := label(title, titleSize, bold, white)
	heading.Style.LetterSpacing = -.8
	action := pill("hero-play", primary, glyphMain, true, play)
	action.Style.Background = white
	action.Style.Hover = &style{Background: core.RGB(0xe0f7ee)}
	action.Style.Active = &style{Background: core.RGB(0xcbded7)}
	action.Children = []node{glyph(glyphMain, 16, core.RGB(0x101216)), label(primary, 13, semi, core.RGB(0x101216))}
	aux := button("hero-more", secondary, style{Height: core.Pt(40), CornerRadius: 20, JustifyContent: core.JustifyCenter, Padding: core.Symmetric(0, 14), Background: white.Faded(.13), Hover: &style{Background: white.Faded(.22)}}, more, label(secondary, 13, medium, white))
	controls := []node{action, aux}
	if l.usable < 315 {
		controls = controls[:1]
	}
	return core.View{TestID: "feature", Style: style{Height: core.Pt(height), CornerRadius: 18, Background: core.RGB(0x101015), Overflow: core.Hidden, JustifyContent: core.JustifyCenter}, Children: []node{
		core.Image{Source: core.ImageSource{Data: art.Hero}, Style: imageStyle, ResizeMode: core.Cover, Still: true, ElementsHidden: true},
		core.View{Style: overlay},
		core.VStack(style{Width: width, Padding: core.Edges{Left: space}, AlignItems: core.AlignStart},
			eyebrow, gap(8), heading, gap(6), label(sub, 14, normal, white.Faded(.83)), gap(max(15, height*.095)), row(10, controls...)),
	}}
}

func (a *client) studioShelf(l layout) node {
	children := []node{}
	for i, t := range studioTracks {
		index := i
		play := func() { a.studio(index) }
		artSize := min(128, (l.usable-44)/5.3)
		if l.usable < 790 {
			artSize = 65
		}
		s := style{Direction: core.Row, AlignItems: core.AlignCenter, Gap: 14, Background: surface, Padding: core.All(10), CornerRadius: 14, MinWidth: core.Pt(0)}
		if l.usable >= 790 {
			s.FlexGrow = 1
			s.FlexBasis = core.Pt(0)
			artSize = min(108, l.usable*.093)
		}
		info := stretch(label(t.Title, 15, semi, text), gap(5), label(t.Artist, 12, normal, muted), gap(6), label(clock(t.DurationMS), 11, medium, muted))
		children = append(children, button(fmt.Sprintf("studio-%d", i), a.t("试听 ", "Listen to ")+t.Title, s, play, a.cover(t, artSize), info, glyph(lucide.CirclePlay, 23, muted)))
	}
	if l.usable < 790 {
		return col(10, children...)
	}
	return row(14, children...)
}
func shelfSide(l layout) pt {
	if l.compact {
		return min(166, max(122, (l.usable-14)/2.3))
	}
	n := max(3, int((l.usable+18)/172))
	return (l.usable - 18*pt(n-1)) / pt(n)
}
func (a *client) tile(t track, side pt, name, subtitle string, play func()) node {
	s := style{Width: core.Pt(side), CornerRadius: 12, FlexShrink: core.NoShrink, Hover: &style{Background: core.Transparent}}
	v := button("", name, s, play, a.cover(t, side), gap(11), label(name, 14, semi, text), gap(4), label(subtitle, 12, normal, muted))
	v.OnContextMenu = func(core.ContextMenuEvent) { a.goTo("actions", t.ID) }
	v.OnLongPress = tap(func() { a.goTo("actions", t.ID) })
	v.Children[0] = core.Dynamic(func(cx *core.Scope) node {
		over := core.NewSignal(cx, false)
		return core.View{Style: square(side), OnMouseEnter: func(core.MouseEvent) { over.Set(true) }, OnMouseLeave: func(core.MouseEvent) { over.Set(false) }, Children: []node{
			a.cover(t, side), dynamic(func() node {
				a.transport.Get()
				current, ok := a.current()
				active := ok && t.ID == current.ID && a.state.Playing
				if !over.Get() && !active {
					return gap(0)
				}
				i := lucide.Play
				if active {
					i = lucide.AudioLines
				}
				indicator := square(36)
				indicator.Position = core.Absolute
				indicator.Right = core.Pt(10)
				indicator.Bottom = core.Pt(10)
				indicator.AlignItems = core.AlignCenter
				indicator.JustifyContent = core.JustifyCenter
				indicator.Background = accent
				indicator.CornerRadius = 18
				return core.View{PointerEvents: core.PointerEventsNone, Style: indicator, Children: []node{glyph(i, 17, onAccent)}}
			}),
		}}
	})
	return v
}
func (a *client) shelf(l layout, tracks []track, title, dest string) node {
	side := shelfSide(l)
	var cards []node
	for i := range min(len(tracks), 18) {
		t := tracks[i]
		cards = append(cards, a.tile(t, side, t.Title, a.artist(t), func() { a.player.Replace(tracks, i) }))
	}
	return a.horizontal(l, title, dest, side, cards)
}

func (a *client) horizontal(l layout, title, dest string, side pt, cards []node) node {
	open := func() { a.goTo(dest, "") }
	shelf := core.Scroll{TestID: "shelf-" + dest, Horizontal: true, HideIndicator: true, Style: style{Height: core.Pt(side + 61), FlexShrink: core.NoShrink}, Children: []node{core.HStack(style{Gap: 18, AlignItems: core.AlignStart}, cards...)}}
	limit := pt(len(cards))*(side+18) - 18 - l.usable
	if l.compact || limit < 1 {
		return col(6, a.section(title, open), shelf)
	}
	return core.Dynamic(func(cx *core.Scope) node {
		ref := &core.Ref{}
		scroll := shelf
		scroll.Ref = ref
		at := core.NewSignal(cx, pt(0))
		scroll.OnScroll = func(e core.ScrollEvent) {
			if !e.Stale {
				at.Set(min(limit, max(0, e.Offset.X)))
			}
		}
		step := l.usable + 18
		pager := func(prefix, name string, symbol icon, delta pt) node {
			blocked := func() bool {
				if delta < 0 {
					return at.Get() <= .5
				}
				return at.Get() >= limit-.5
			}
			change := func() {
				target := min(limit, max(0, at.GetUntracked()+delta))
				at.Set(target)
				ref.ScrollTo(core.Point{X: target}, !cx.Env().ReduceMotion())
			}
			b := round(prefix+dest, name, symbol, 17, 32, muted, change)
			b.Disabled = blocked
			b.StyleFunc = func() style {
				if blocked() {
					return style{Opacity: core.Alpha(.32)}
				}
				return style{}
			}
			return b
		}
		all := button("all-"+dest, a.t("查看全部", "See all ")+title, style{CornerRadius: 8, Padding: core.Symmetric(7, 10)}, open,
			label(a.t("查看全部", "See all"), 12, medium, muted))
		header := core.HStack(style{Height: core.Pt(46), Gap: 3}, label(title, 20, bold, text), core.Spacer(), all,
			pager("left-", a.t("上一组", "Previous page"), lucide.ChevronLeft, -step),
			pager("right-", a.t("下一组", "Next page"), lucide.ChevronRight, step))
		return col(6, header, scroll)
	})
}
func (a *client) albumShelf(l layout, groups []group) node {
	side := shelfSide(l)
	var cards []node
	for _, g := range groups[:min(15, len(groups))] {
		cards = append(cards, a.tile(g.first, side, g.name, cmp.Or(g.first.AlbumArtist, a.artist(g.first)), func() { a.goTo("album", g.first.ID) }))
	}
	return a.horizontal(l, a.t("专辑精选", "Albums in your library"), "albums", side, cards)
}
