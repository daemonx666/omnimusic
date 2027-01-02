package sources

import (
	"bytes"
	"context"
	"encoding/xml"
	"errors"
	"io"
	"net/url"
	"path"
	"strings"
)

type xmlNode struct {
	name     string
	attrs    []xml.Attr
	text     []byte
	children []*xmlNode
}

func (node *xmlNode) child(name string) *xmlNode {
	if node == nil {
		return nil
	}
	for _, child := range node.children {
		if child.name == name {
			return child
		}
	}
	return nil
}
func (node *xmlNode) all(name string) []*xmlNode {
	if node == nil {
		return nil
	}
	var out []*xmlNode
	for _, child := range node.children {
		if child.name == name {
			out = append(out, child)
		}
	}
	return out
}
func (node *xmlNode) attribute(name string) string {
	if node == nil {
		return ""
	}
	for _, attribute := range node.attrs {
		if attribute.Name.Local == name {
			return attribute.Value
		}
	}
	return ""
}
func (node *xmlNode) value() string {
	if node == nil {
		return ""
	}
	var out strings.Builder
	out.Write(node.text)
	for _, child := range node.children {
		out.WriteString(child.value())
	}
	return strings.TrimSpace(out.String())
}
func parseXML(data []byte) (*xmlNode, error) {
	if len(data) > maxResponse {
		return nil, ErrLimit
	}
	decoder := xml.NewDecoder(bytes.NewReader(data))
	var root *xmlNode
	var stack []*xmlNode
	for tokens := 0; ; tokens++ {
		if tokens > 100000 {
			return nil, ErrLimit
		}
		token, err := decoder.Token()
		if errors.Is(err, io.EOF) {
			break
		}
		if err != nil {
			return nil, errors.New("invalid source XML")
		}
		switch token := token.(type) {
		case xml.Directive:
			return nil, errors.New("XML directives and DTDs are not allowed")
		case xml.StartElement:
			if len(stack) >= 64 {
				return nil, ErrLimit
			}
			node := &xmlNode{name: token.Name.Local, attrs: token.Attr}
			if len(stack) == 0 {
				if root != nil {
					return nil, errors.New("multiple XML roots")
				}
				root = node
			} else {
				parent := stack[len(stack)-1]
				parent.children = append(parent.children, node)
			}
			stack = append(stack, node)
		case xml.EndElement:
			if len(stack) == 0 {
				return nil, errors.New("invalid XML nesting")
			}
			stack = stack[:len(stack)-1]
		case xml.CharData:
			if len(stack) > 0 {
				node := stack[len(stack)-1]
				node.text = append(node.text, token...)
			} else if len(bytes.TrimSpace(token)) > 0 {
				return nil, errors.New("text outside XML root")
			}
		}
	}
	if root == nil || len(stack) != 0 {
		return nil, errors.New("source XML has no complete root")
	}
	return root, nil
}
func audioMedia(mediaType string, address *url.URL) bool {
	mediaType = strings.ToLower(strings.TrimSpace(strings.Split(mediaType, ";")[0]))
	if mediaType != "" {
		return strings.HasPrefix(mediaType, "audio/") || mediaType == "application/ogg" || mediaType == "application/vnd.apple.mpegurl" || mediaType == "application/x-mpegurl"
	}
	switch strings.ToLower(path.Ext(address.Path)) {
	case ".jpg", ".jpeg", ".png", ".gif", ".webp", ".mp4", ".m4v", ".mov", ".pdf", ".xml", ".txt":
		return false
	}
	return true
}
func safeCover(base *url.URL, raw string) string {
	if raw == "" {
		return ""
	}
	address, err := resolveMedia(base, raw, true)
	if err != nil {
		return ""
	}
	return address.String()
}
func nodeCover(base *url.URL, node *xmlNode) string {
	if node == nil {
		return ""
	}
	for _, name := range []string{"image", "thumbnail"} {
		image := node.child(name)
		for _, raw := range []string{image.attribute("href"), image.attribute("url"), image.child("url").value()} {
			if cover := safeCover(base, raw); cover != "" {
				return cover
			}
		}
	}
	for _, name := range []string{"icon", "logo"} {
		if cover := safeCover(base, node.child(name).value()); cover != "" {
			return cover
		}
	}
	return ""
}
func author(node *xmlNode) string {
	if node == nil {
		return ""
	}
	value := node.child("author")
	if value.child("name") != nil {
		return value.child("name").value()
	}
	return value.value()
}

func parseFeed(data []byte, base *url.URL, fallback string) ([]Item, error) {
	document, err := parseXML(data)
	if err != nil {
		return nil, err
	}
	channel := document
	var episodes []*xmlNode
	switch document.name {
	case "rss":
		channel = document.child("channel")
		if channel == nil {
			return nil, errors.New("RSS has no channel")
		}
		episodes = channel.all("item")
	case "RDF":
		channel = document.child("channel")
		episodes = document.all("item")
	case "feed":
		episodes = document.all("entry")
	default:
		return nil, errors.New("expected RSS or Atom feed")
	}
	album := channel.child("title").value()
	if album == "" {
		album = fallback
	}
	artist := author(channel)
	cover := nodeCover(base, channel)
	var items []Item
	seen := map[string]bool{}
	for _, episode := range episodes {
		var media *url.URL
		choices := append(episode.all("enclosure"), episode.all("content")...)
		for _, choice := range episode.all("link") {
			if strings.EqualFold(choice.attribute("rel"), "enclosure") {
				choices = append(choices, choice)
			}
		}
		for _, choice := range choices {
			raw := choice.attribute("url")
			if raw == "" {
				raw = choice.attribute("href")
			}
			if raw == "" {
				continue
			}
			candidate, err := resolveMedia(base, raw, true)
			if err == nil && audioMedia(choice.attribute("type"), candidate) {
				media = candidate
				break
			}
		}
		if media == nil {
			continue
		}
		guid := episode.child("guid").value()
		if guid == "" {
			guid = episode.child("id").value()
		}
		if guid == "" {
			guid = media.String()
		}
		id := itemID("rss", base.String(), guid)
		if seen[id] {
			continue
		}
		if len(items) >= maxItems {
			return items, ErrLimit
		}
		seen[id] = true
		title := episode.child("title").value()
		if title == "" {
			title = titleFromURL(media)
		}
		performer := author(episode)
		if performer == "" {
			performer = artist
		}
		art := nodeCover(base, episode)
		if art == "" {
			art = cover
		}
		items = append(items, Item{ID: id, Title: title, Artist: performer, Album: album, URL: media.String(), Cover: art, DurationMS: duration(episode.child("duration").value()), StreamOnly: prohibitsDownload(episode)})
	}
	return items, nil
}

type davEntry struct {
	address            *url.URL
	title, contentType string
	directory          bool
}

func safeDAVPath(root, address *url.URL) bool {
	if origin(root) != origin(address) || address.RawQuery != "" || address.User != nil {
		return false
	}
	decoded := address.Path
	lower := strings.ToLower(decoded)
	if strings.ContainsAny(decoded, "\\\x00") || strings.Contains(lower, "%2e") || strings.Contains(lower, "%2f") || strings.Contains(lower, "%5c") {
		return false
	}
	for _, segment := range strings.Split(decoded, "/") {
		if segment == "." || segment == ".." {
			return false
		}
	}
	prefix := strings.TrimSuffix(root.Path, "/") + "/"
	return strings.HasPrefix(decoded, prefix) || strings.TrimSuffix(decoded, "/") == strings.TrimSuffix(root.Path, "/")
}
func parseDAV(data []byte, root, current *url.URL) ([]davEntry, error) {
	document, err := parseXML(data)
	if err != nil {
		return nil, err
	}
	if document.name != "multistatus" {
		return nil, errors.New("expected WebDAV multistatus")
	}
	var entries []davEntry
	for _, response := range document.all("response") {
		raw := response.child("href").value()
		if raw == "" {
			continue
		}
		address, err := resolveMedia(current, raw, true)
		if err != nil || !safeDAVPath(root, address) {
			continue
		}
		var properties *xmlNode
		for _, propstat := range response.all("propstat") {
			status := strings.Fields(propstat.child("status").value())
			if len(status) == 0 || len(status) > 1 && strings.HasPrefix(status[1], "2") {
				properties = propstat.child("prop")
				if properties != nil {
					break
				}
			}
		}
		if properties == nil {
			continue
		}
		isDirectory := properties.child("resourcetype").child("collection") != nil
		entries = append(entries, davEntry{address: address, title: properties.child("displayname").value(), contentType: properties.child("getcontenttype").value(), directory: isDirectory})
	}
	return entries, nil
}
func (loader Loader) loadDAV(ctx context.Context, source Source, root *url.URL) ([]Item, error) {
	queue := []*url.URL{root}
	visited := map[string]bool{}
	seen := map[string]bool{}
	var items []Item
	var failures []error
	total := 0
	for len(queue) > 0 {
		if err := ctx.Err(); err != nil {
			return items, err
		}
		current := queue[0]
		queue = queue[1:]
		key := strings.TrimSuffix(current.Path, "/")
		if visited[key] {
			continue
		}
		if len(visited) >= 128 {
			return items, errors.Join(ErrLimit, errors.Join(failures...))
		}
		visited[key] = true
		data, err := loader.get(ctx, source, root, current, true)
		if err != nil {
			if len(items) == 0 && len(visited) == 1 {
				return nil, err
			}
			failures = append(failures, err)
			continue
		}
		total += len(data)
		if total > 32<<20 {
			return items, errors.Join(ErrLimit, errors.Join(failures...))
		}
		entries, err := parseDAV(data, root, current)
		if err != nil {
			if len(items) == 0 && len(visited) == 1 {
				return nil, err
			}
			failures = append(failures, err)
			continue
		}
		albumCover := ""
		for _, entry := range entries {
			if entry.directory {
				continue
			}
			name := strings.ToLower(path.Base(entry.address.Path))
			if name == "cover.jpg" || name == "cover.jpeg" || name == "cover.png" || name == "folder.jpg" || name == "folder.png" || name == "front.jpg" {
				albumCover = entry.address.String()
				break
			}
		}
		for _, entry := range entries {
			if entry.directory {
				if strings.TrimSuffix(entry.address.Path, "/") == strings.TrimSuffix(root.Path, "/") || visited[strings.TrimSuffix(entry.address.Path, "/")] {
					continue
				}
				copy := *entry.address
				if !strings.HasSuffix(copy.Path, "/") {
					copy.Path += "/"
					copy.RawPath = ""
				}
				if len(queue) >= 128 {
					return items, errors.Join(ErrLimit, errors.Join(failures...))
				}
				queue = append(queue, &copy)
				continue
			}
			switch strings.ToLower(path.Ext(entry.address.Path)) {
			case ".mp3", ".m4a", ".aac", ".flac", ".ogg", ".opus", ".wav", ".alac":
			default:
				continue
			}
			if !audioMedia(entry.contentType, entry.address) {
				continue
			}
			if seen[entry.address.String()] {
				continue
			}
			if len(items) >= maxItems {
				return items, errors.Join(ErrLimit, errors.Join(failures...))
			}
			seen[entry.address.String()] = true
			title := entry.title
			if title == "" {
				title = titleFromURL(entry.address)
			}
			album := path.Base(path.Dir(entry.address.Path))
			if album == "." || album == "/" {
				album = source.Name
			}
			relative := strings.TrimPrefix(entry.address.Path, root.Path)
			items = append(items, Item{ID: itemID("webdav", root.String(), relative), Title: title, Album: album, URL: entry.address.String(), Cover: albumCover})
		}
	}
	return items, errors.Join(failures...)
}

func prohibitsDownload(node *xmlNode) bool {
	if node == nil {
		return false
	}
	for _, name := range []string{"downloadable", "canDownload", "download"} {
		value := strings.ToLower(strings.TrimSpace(node.attribute(name)))
		if value == "false" || value == "0" || value == "no" {
			return true
		}
	}
	if strings.EqualFold(node.attribute("streamOnly"), "true") {
		return true
	}
	for _, name := range []string{"enclosure", "link", "content"} {
		for _, child := range node.all(name) {
			if prohibitsDownload(child) {
				return true
			}
		}
	}
	return false
}
