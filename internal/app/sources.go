package app

import (
	"context"
	"encoding/json/v2"
	"fmt"
	"strings"

	"github.com/daemonx666/omnimusic/internal/sources"
	"github.com/nsgo-dev/nsgo/core"
	"github.com/nsgo-dev/nsgo/icons/lucide"
	"github.com/nsgo-dev/nsgo/ui"
)

// Only the confirmed profile is saved and only to the OS credential vault.
// A protected media URL never becomes a persistent queue entry.
const savedSource = "omnimusic.personal.last"

type remoteLibrary struct {
	kind, location, user, password *core.Signal[string]
	busy, remember                 *core.Signal[bool]
	status                         *core.Signal[string]
	version                        *core.Signal[int]
	current                        sources.Source
	songs                          []sources.Item
	cancel                         context.CancelFunc
	generation                     int
}
type account struct{ Kind, Location, User, Password string }

func (a *client) sources(l layout) node {
	if a.remote == nil {
		cx := a.cx
		a.remote = &remoteLibrary{kind: core.NewSignal(cx, "webdav"), location: core.NewSignal(cx, ""), user: core.NewSignal(cx, ""), password: core.NewSignal(cx, ""), busy: core.NewSignal(cx, false), remember: core.NewSignal(cx, false), status: core.NewSignal(cx, ""), version: core.NewSignal(cx, 0)}
	}
	r := a.remote
	names := []struct{ key, name string }{{"webdav", "WebDAV"}, {"subsonic", "Subsonic"}, {"jellyfin", "Jellyfin"}, {"rss", "RSS / Atom"}, {"m3u", "M3U"}, {"pls", "PLS"}}
	top := dynamic(func() node {
		kind := r.kind.Get()
		var items []node
		for _, k := range names {
			items = append(items, pill("kind-"+k.key, k.name, nil, k.key == kind, func() {
				if k.key == kind {
					return
				}
				r.stop()
				r.songs = nil
				r.location.Set("")
				r.user.Set("")
				r.password.Set("")
				r.kind.Set(k.key)
				r.refresh()
				r.status.Set("")
			}))
		}
		fields := []node{core.HStack(style{Gap: 8, Wrap: core.Wrap}, items...), gap(12), field("source-url", a.t("HTTPS 地址", "HTTPS address"), r.location)}
		if kind == "webdav" || kind == "subsonic" || kind == "jellyfin" {
			user, secret := a.t("用户名", "Username"), a.t("密码", "Password")
			if kind == "jellyfin" {
				user = a.t("用户 ID（可选）", "User ID (optional)")
				secret = a.t("个人 API 令牌", "Personal API token")
			}
			fields = append(fields, gap(10), row(8, stretch(field("source-user", user, r.user)), stretch(ui.Input{TestID: "source-pass", Label: secret, Placeholder: secret, Value: r.password.Get, Masked: true, NoAutoCorrect: true, OnChange: r.password.Set, Style: style{Height: core.Pt(42), CornerRadius: 10, Background: surface, Padding: core.Symmetric(0, 13)}})))
		}
		fields = append(fields, gap(10), row(10, ui.Switch{TestID: "remember-source", Label: a.t("存入系统凭据库", "Use secure storage"), Checked: r.remember.Get, OnChange: r.remember.Set}, label(a.t("记住这次连接", "Remember this connection"), 13, normal, muted)), gap(12),
			dynamic(func() node {
				if r.busy.Get() {
					return row(8, pill("cancel-source", a.t("取消", "Cancel"), lucide.X, false, r.stop), label(a.t("正在读取…", "Loading…"), 13, normal, muted))
				}
				return core.HStack(style{Wrap: core.Wrap, Gap: 10}, pill("source-connect", a.t("连接", "Connect"), lucide.Cloud, true, a.connect), pill("recall-source", a.t("上次连接", "Last connection"), lucide.Clock3, false, a.recall))
			}), gap(8), dynamic(func() node {
				if r.status.Get() == "" {
					return gap(0)
				}
				return paragraph(r.status.Get(), 13, muted)
			}))
		return col(0, fields...)
	})
	return dynamic(func() node {
		r.version.Get()
		list := r.songs
		return core.List{TestID: "source-items", Style: grow(), Header: core.VStack(style{Padding: core.Symmetric(12, l.pad)}, top), Count: func() int { return len(list) }, EstimatedSize: 62, MaxCells: 12, Row: func(cx *core.Scope, row core.ListRow) node {
			return dynamic(func() node {
				i := row.Index()
				if i < 0 || i >= len(list) {
					return gap(0)
				}
				item := list[i]
				return core.VStack(style{Padding: core.Symmetric(0, l.pad)}, a.option(fmt.Sprintf("remote-%d", i), lucide.Download, item.Title, item.Artist, func() { a.importRemote(r.current, item) }))
			})
		}}
	})
}
func (r *remoteLibrary) stop() {
	r.generation++
	if r.cancel != nil {
		r.cancel()
		r.cancel = nil
	}
	r.busy.Set(false)
}
func (r *remoteLibrary) refresh() { r.version.Set(r.version.GetUntracked() + 1) }
func (a *client) recall() {
	r := a.remote
	raw, ok, err := a.cx.Secrets().Get(savedSource)
	if err != nil || !ok {
		r.status.Set(a.t("系统凭据库中没有可用连接", "No saved connection available"))
		return
	}
	var profile account
	if json.Unmarshal([]byte(raw), &profile) != nil {
		return
	}
	r.stop()
	r.songs = nil
	r.refresh()
	r.status.Set("")
	r.kind.Set(profile.Kind)
	r.location.Set(profile.Location)
	r.user.Set(profile.User)
	r.password.Set(profile.Password)
}
func (a *client) connect() {
	r := a.remote
	r.stop()
	r.songs = nil
	r.refresh()
	r.busy.Set(true)
	r.status.Set("")
	s := sources.Source{Kind: r.kind.GetUntracked(), URL: strings.TrimSpace(r.location.GetUntracked()), Username: strings.TrimSpace(r.user.GetUntracked()), Password: r.password.GetUntracked()}
	ctx, cancel := context.WithCancel(a.ctx)
	r.cancel = cancel
	generation := r.generation
	go func() {
		defer cancel()
		rows, err := sources.Load(ctx, s)
		a.cx.Post(func() {
			if generation != r.generation {
				return
			}
			r.busy.Set(false)
			if err != nil {
				r.status.Set(a.t("连接失败，请检查 HTTPS 地址、格式和访问权限", "Check the HTTPS URL, format and access permissions."))
				return
			}
			r.current = s
			r.songs = rows
			r.refresh()
			r.status.Set(fmt.Sprintf(a.t("%d 条，选择一项导入本地", "%d items. Select a track to import."), len(rows)))
			if r.remember.GetUntracked() {
				value, e := json.Marshal(account{s.Kind, s.URL, s.Username, s.Password})
				if e != nil || a.cx.Secrets().Set(savedSource, string(value)) != nil {
					a.toast(a.t("系统凭据库不可用，连接只在本次有效", "Secure storage unavailable. Connection kept in memory."))
				}
			}
		})
	}()
}

func (a *client) importRemote(s sources.Source, item sources.Item) {
	r := a.remote
	if r.busy.GetUntracked() {
		return
	}
	download := func() {
		r.stop()
		ctx, cancel := context.WithCancel(a.ctx)
		r.cancel = cancel
		generation := r.generation
		r.busy.Set(true)
		go func() {
			defer cancel()
			t, err := sources.Import(ctx, s, item, a.dataDir)
			a.cx.Post(func() {
				if generation != r.generation {
					return
				}
				r.busy.Set(false)
				if err != nil {
					a.toast(a.t("导入失败，请检查文件和来源授权", "Import failed. Check content and permission."))
					return
				}
				rows := []track{t}
				a.merge(rows)
				a.save(rows, nil)
				a.toast(a.t("已加入曲库", "Added to library"))
			})
		}()
	}
	if host := sources.ExternalHost(s, item); host != "" {
		a.confirm(a.t("允许从其他站点导入？", "Allow this media host?"), host+"\n"+item.Title, a.t("导入", "Import"), download)
	} else {
		download()
	}
}
