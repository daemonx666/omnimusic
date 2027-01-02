package app

import (
	"cmp"
	"fmt"
	"math"
	"sync"

	"github.com/daemonx666/omnimusic/internal/art"
	"github.com/nsgo-dev/nsgo/core"
	"github.com/nsgo-dev/nsgo/icons/lucide"
)

type icon = func() *core.SVG
type node = core.Node
type pt = core.Points
type style = core.Style
type color = core.Color

var (
	text     = core.ColorText
	muted    = core.ColorTextMuted
	accent   = core.ColorAccent
	onAccent = core.ColorAccentText
	surface  = core.ColorSurface
	hover    = core.ColorSurfaceHover
	edge     = core.ColorBorder
	bg       = core.ColorBackground
	normal   = core.FontWeightNormal
	medium   = core.FontWeightMedium
	semi     = core.FontWeightSemibold
	bold     = core.FontWeightBold
)

func (a *client) theme() {
	theme := core.DefaultTheme()
	d, l := &theme.Dark, &theme.Light
	d.Background, d.Surface = core.RGB(0x111216), core.RGB(0x191a20)
	d.SurfaceHover, d.SurfacePressed = core.RGB(0x26282f), core.RGB(0x30323b)
	d.Border, d.Text, d.TextMuted = core.RGB(0x2a2b32), core.RGB(0xf7f7f9), core.RGB(0xa6a7b2)
	d.Accent, d.AccentText, d.Focus = core.RGB(0x7ee8c2), core.RGB(0x09241d), core.RGB(0x7ee8c2)
	d.AccentHover, d.AccentPressed = core.RGB(0x9cf2d5), core.RGB(0x5bccaa)
	l.Background, l.Surface = core.RGB(0xfdfdfd), core.RGB(0xf3f4f6)
	l.SurfaceHover, l.SurfacePressed = core.RGB(0xe8ebee), core.RGB(0xdde2e4)
	l.Border, l.Text, l.TextMuted = core.RGB(0xe2e3e9), core.RGB(0x18191e), core.RGB(0x636572)
	l.Accent, l.AccentText, l.Focus = core.RGB(0x00765b), core.RGB(0xffffff), core.RGB(0x00765b)
	l.AccentHover, l.AccentPressed = core.RGB(0x00664e), core.RGB(0x005741)
	for _, palette := range []*core.Palette{d, l} {
		palette.Colors["accentFill"] = palette.Accent
		palette.Colors["line"] = palette.Text.Faded(.16)
		palette.Colors["field"] = palette.Surface
		palette.Colors["fieldBorder"] = palette.Border
		palette.Selection = palette.Accent.Faded(.23)
	}
	theme.Radius = 10
	a.cx.SetTheme(theme)
	a.cx.SetImageCacheLimit(32 << 20)
	mode := core.AppearanceDark
	switch a.session.Appearance {
	case "light":
		mode = core.AppearanceLight
	case "system":
		mode = core.AppearanceSystem
	}
	a.cx.SetAppearance(mode)
}

func label(s string, size pt, w core.FontWeight, c color) core.Text {
	return core.Text{Content: s, MaxLines: 1, Style: style{Color: c, FontSize: size, FontWeight: w, FlexShrink: core.Shrink(1)}}
}
func paragraph(s string, size pt, c color) core.Text {
	return core.Text{Content: s, Style: style{Color: c, FontSize: size, LineHeight: size * 1.5}}
}
func glyph(i icon, size pt, c color) core.Icon {
	return core.Icon{SVGFunc: i, Style: style{FontSize: size, Color: c}}
}
func grow() style {
	return style{FlexGrow: 1, FlexBasis: core.Pt(0), MinWidth: core.Pt(0), MinHeight: core.Pt(0)}
}
func square(n pt) style {
	return style{Width: core.Pt(n), Height: core.Pt(n), FlexShrink: core.NoShrink}
}
func fill() style {
	return style{Position: core.Absolute, Left: core.Pt(0), Right: core.Pt(0), Top: core.Pt(0), Bottom: core.Pt(0)}
}
func row(gap pt, children ...node) core.View { return core.HStack(style{Gap: gap}, children...) }
func col(gap pt, children ...node) core.View { return core.VStack(style{Gap: gap}, children...) }
func stretch(children ...node) core.View     { return core.VStack(grow(), children...) }
func centered(children ...node) core.View {
	s := grow()
	s.AlignItems = core.AlignCenter
	s.JustifyContent = core.JustifyCenter
	s.Gap = 14
	s.Padding = core.All(16)
	return core.VStack(s, children...)
}
func gap(h pt) node                       { return core.View{Style: style{Height: core.Pt(h), FlexShrink: core.NoShrink}} }
func separator() node                     { return core.View{Style: style{Height: core.Pt(1), Background: edge}} }
func dynamic(build func() node) node      { return core.Dynamic(func(*core.Scope) node { return build() }) }
func tap(fn func()) func(core.PressEvent) { return func(core.PressEvent) { fn() } }
func button(id, name string, s style, action func(), children ...node) core.View {
	s.Cursor = core.CursorPointer
	if s.Hover == nil {
		s.Hover = &style{Background: hover}
	}
	if s.Active == nil {
		s.Active = &style{Background: core.ColorSurfacePressed}
	}
	s.FocusVisible = &style{OutlineColor: accent, OutlineWidth: 2, OutlineOffset: 2}
	return core.View{TestID: id, Label: name, Role: core.RoleButton, Style: s, OnPress: tap(action), Children: children}
}
func round(id, name string, i icon, size, hit pt, c color, action func()) core.View {
	s := square(hit)
	s.AlignItems = core.AlignCenter
	s.JustifyContent = core.JustifyCenter
	s.CornerRadius = hit / 2
	v := button(id, name, s, action, glyph(i, size, c))
	v.Tooltip = core.View{Style: style{Padding: core.Symmetric(6, 10), Background: hover, CornerRadius: 6}, Children: []node{label(name, 12, medium, text)}}
	return v
}
func pill(id, name string, i icon, primary bool, action func()) core.View {
	s := style{Direction: core.Row, AlignItems: core.AlignCenter, JustifyContent: core.JustifyCenter, Padding: core.Symmetric(0, 17), Gap: 8, Height: core.Pt(40), CornerRadius: 20, Background: surface, FlexShrink: core.NoShrink}
	fg := text
	if primary {
		s.Background = accent
		fg = onAccent
		s.Hover = &style{Background: core.ColorAccentHover}
		s.Active = &style{Background: core.ColorAccentPressed}
	}
	children := []node{}
	if i != nil {
		children = append(children, glyph(i, 16, fg))
	}
	return button(id, name, s, action, append(children, label(name, 13, semi, fg))...)
}
func coverSources(t track) (core.ImageSource, core.ImageSource) {
	key := cmp.Or(t.ID, t.Path, t.Title, "omni")
	if t.Album != "" {
		group := albumOf(t)
		key = group.artist + "\x00" + group.title
	}
	fallback := core.ImageSource{Pixels: art.Sleeve(key)}
	if t.ID == "p:omni.studio:tram" {
		fallback.Pixels = art.Load()[2]
	}
	if t.ID == "p:omni.studio:dawn" {
		fallback.Pixels = art.Load()[0]
	}
	if t.ID == "p:omni.studio:tide" {
		fallback.Pixels = art.Load()[8]
	}
	image := fallback
	if t.Cover != "" {
		image = core.Src(t.Cover)
	}
	return image, fallback
}
func (a *client) cover(t track, side pt) node {
	image, fallback := coverSources(t)
	s := square(side)
	s.CornerRadius = min(12, side*.14)
	s.Overflow = core.Hidden
	picture := core.Image{Source: image, Placeholder: fallback, ResizeMode: core.Cover, Style: s, Still: true, MaxPixels: int(math.Ceil(float64(side * 2))), ElementsHidden: true}
	if t.Cover == "" {
		return picture
	}
	picture.Source = core.ImageSource{}
	return core.Dynamic(func(cx *core.Scope) node {
		broken := core.NewSignal(cx, false)
		picture.SourceFunc = func() core.ImageSource {
			if broken.Get() {
				return fallback
			}
			return image
		}
		picture.OnError = func(error) { broken.Set(true) }
		return picture
	})
}
func (a *client) artist(t track) string {
	return cmp.Or(t.Artist, a.t("未知艺人", "Unknown artist"))
}
func (a *client) album(t track) string { return cmp.Or(t.Album, a.t("未归入专辑", "No album")) }

var savedHeart = sync.OnceValue(func() *core.SVG {
	return core.MustParseSVG([]byte(`<svg viewBox="0 0 24 24" fill="currentColor"><path d="M12 21C10.8 20.1 2 14.2 2 8.2 2 2.3 8.8 1 12 5.5 15.2 1 22 2.3 22 8.2 22 14.2 13.2 20.1 12 21Z"/></svg>`))
})

func (a *client) heart(t track, id string) node {
	return dynamic(func() node {
		a.revision.Get()
		c, name := muted, a.t("喜欢", "Like")
		symbol, saved := lucide.Heart, a.liked(t.ID)
		if saved {
			c = accent
			name = a.t("取消喜欢", "Unlike")
			symbol = savedHeart
		}
		v := round(id, name, symbol, 18, 36, c, func() { a.like(t) })
		v.Selected = func() bool { return saved }
		if saved {
			v.Style.Background = accent.Faded(.12)
		}
		return v
	})
}
func (a *client) count(n int) string { return fmt.Sprintf(a.t("%d 首", "%d tracks"), n) }
func (a *client) title(p place) string {
	switch p.page {
	case "home":
		return a.t("首页", "Home")
	case "search":
		return a.t("搜索", "Search")
	case "library":
		return a.t("歌曲", "Songs")
	case "liked":
		return a.t("我喜欢的", "Liked songs")
	case "albums":
		return a.t("专辑", "Albums")
	case "artists":
		return a.t("艺人", "Artists")
	case "history":
		return a.t("最近播放", "Recently played")
	case "now":
		return a.t("正在播放", "Now playing")
	case "queue":
		return a.t("播放队列", "Play queue")
	case "settings":
		return a.t("设置", "Settings")
	case "sources":
		return a.t("个人音源", "Personal sources")
	case "lists":
		return a.t("歌单", "Playlists")
	case "newList":
		return a.t("新建歌单", "New playlist")
	case "editList":
		return a.t("编辑歌单", "Edit playlist")
	case "smart":
		if r, ok := a.rule(p.key); ok {
			return r.Name
		}
		return a.t("智能歌单", "Smart playlist")
	case "daily":
		return a.t("每日推荐", "Daily mix")
	case "match":
		return a.t("歌词与封面", "Lyrics & artwork")
	case "actions":
		return a.t("歌曲选项", "Track options")
	case "list":
		for _, l := range a.session.Lists {
			if l.ID == p.key {
				return l.Name
			}
		}
	case "filter":
		if p.key != "" {
			return a.t("编辑智能歌单", "Edit smart playlist")
		}
		return a.t("筛选曲库", "Filter library")
	case "album":
		if t, ok := a.byID(p.key); ok {
			return a.album(t)
		}
		return a.t("专辑", "Album")
	case "artist":
		return p.key
	}
	return "OmniMusic"
}
