// Package importer adapts native file pickers to durable local library tracks.
// Files and Directory perform disk I/O and must run outside the engine goroutine.
package importer

import (
	"context"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"io/fs"
	"os"
	"path"
	"path/filepath"
	"slices"
	"strings"

	"github.com/daemonx666/omnimusic/internal/library"
	"github.com/nsgo-dev/nsgo/core"
)

// Limits apply to private copies only; directly referenced desktop libraries
// remain unlimited. A cancellation is checked between reader operations.
const (
	MaxFileBytes      int64 = 1 << 30
	MaxBatchBytes     int64 = 4 << 30
	MaxStoreBytes     int64 = 8 << 30
	MaxEntries              = 10000
	maxCompanionBytes int64 = 16 << 20
)

// Serial copying prevents competing imports in this process from exceeding the
// storage budget. UI cancellation also works while waiting for this gate.
var importGate = make(chan struct{}, 1)

func enter(ctx context.Context) (func(), error) {
	select {
	case <-ctx.Done():
		return nil, ctx.Err()
	case importGate <- struct{}{}:
		return func() { <-importGate }, nil
	}
}

type failures struct {
	errors []error
	count  int
}

func (f *failures) add(err error) {
	if err != nil {
		f.count++
		if len(f.errors) < 16 {
			f.errors = append(f.errors, err)
		}
	}
}
func (f *failures) err() error {
	out := slices.Clone(f.errors)
	if f.count > len(out) {
		out = append(out, fmt.Errorf("另有 %d 个导入错误", f.count-len(out)))
	}
	return errors.Join(out...)
}

type source struct {
	origin string
	name   string
	size   int64
	open   func() (io.ReadCloser, error)
}
type entry struct {
	Name   string `json:"name"`
	Size   int64  `json:"size"`
	SHA256 string `json:"sha256"`
}

func audioName(name string) bool {
	switch strings.ToLower(path.Ext(name)) {
	case ".mp3", ".m4a", ".aac", ".flac", ".ogg", ".opus", ".wav", ".alac", ".mp4":
		return true
	}
	return false
}
func companionName(name string) bool {
	switch strings.ToLower(path.Ext(name)) {
	case ".lrc", ".cue", ".jpg", ".jpeg", ".png":
		return true
	}
	return false
}
func validName(name string, nested bool) bool {
	if !fs.ValidPath(name) || name == "." || strings.ContainsAny(name, "\\:\x00") || (!nested && strings.Contains(name, "/")) {
		return false
	}
	parts := strings.Split(name, "/")
	if len(parts) > 64 {
		return false
	}
	for _, part := range parts {
		if len(part) > 240 || strings.TrimRight(part, " .") != part {
			return false
		}
		base := strings.ToUpper(strings.SplitN(part, ".", 2)[0])
		if base == "CON" || base == "PRN" || base == "AUX" || base == "NUL" || len(base) == 4 && (strings.HasPrefix(base, "COM") || strings.HasPrefix(base, "LPT")) && base[3] >= '1' && base[3] <= '9' {
			return false
		}
	}
	return true
}

// Files references permanent local paths directly. Temporary files and pathless
// files become app-private durable copies. Include sidecar files in a pathless
// file selection to retain lyrics and artwork, or select their whole directory.
// Successfully imported tracks may accompany a non-nil partial-failure error.
func Files(ctx context.Context, files []core.File, dataDir string) ([]library.Track, error) {
	if err := ctx.Err(); err != nil {
		return nil, err
	}
	var out []library.Track
	var errs failures
	var copies []source
	seen := map[string]bool{}
	for _, file := range files {
		if err := ctx.Err(); err != nil {
			errs.add(err)
			return out, errs.err()
		}
		name := file.Name
		if name == "" {
			name = filepath.Base(file.Path)
		}
		if !validName(name, false) {
			errs.add(fmt.Errorf("文件名不安全：%q", name))
			continue
		}
		if !audioName(name) && !companionName(name) {
			errs.add(fmt.Errorf("不支持的导入文件：%s", name))
			continue
		}
		if file.Path != "" && !file.Temporary {
			if !audioName(name) {
				continue
			} // Read resolves local siblings itself.
			absolute, err := filepath.Abs(file.Path)
			if err != nil {
				errs.add(err)
				continue
			}
			if seen[absolute] {
				continue
			}
			seen[absolute] = true
			track, err := library.Read(absolute, filepath.Join(dataDir, "covers"))
			if err != nil {
				errs.add(fmt.Errorf("%s：%w", name, err))
				continue
			}
			out = append(out, track)
			continue
		}
		file := file
		copies = append(copies, source{origin: file.Path, name: name, size: file.Size, open: file.Open})
		if file.Temporary && file.Path != "" && audioName(name) {
			// Mobile pickers sometimes preserve sidecars in their staging folder.
			copies = append(copies, localCompanions(file.Path, name)...)
		}
	}
	if len(copies) > 0 {
		tracks, err := persist(ctx, copies, dataDir)
		out = append(out, tracks...)
		errs.add(err)
	}
	if len(out) == 0 && len(files) > 0 && errs.err() == nil {
		errs.add(errors.New("所选文件中没有可导入的音频"))
	}
	return unique(out), errs.err()
}

func localCompanions(audioPath, displayName string) []source {
	parent := filepath.Dir(audioPath)
	list, err := os.ReadDir(parent)
	if err != nil {
		return nil
	} // Sidecars are optional; the audio still imports.
	originalStem := strings.TrimSuffix(filepath.Base(audioPath), filepath.Ext(audioPath))
	displayStem := strings.TrimSuffix(displayName, filepath.Ext(displayName))
	var out []source
	for _, item := range list {
		if !item.Type().IsRegular() || !companionName(item.Name()) {
			continue
		}
		stem := strings.TrimSuffix(item.Name(), filepath.Ext(item.Name()))
		name := item.Name()
		if strings.EqualFold(stem, originalStem) {
			name = displayStem + filepath.Ext(name)
		} else if !strings.EqualFold(stem, "cover") && !strings.EqualFold(stem, "folder") && !strings.EqualFold(stem, "front") && !strings.EqualFold(stem, "album") {
			continue
		}
		if !validName(name, false) {
			continue
		}
		full := filepath.Join(parent, item.Name())
		out = append(out, source{origin: full, name: name, size: -1, open: func() (io.ReadCloser, error) { return os.Open(full) }})
	}
	return out
}

// Directory references a permanent local directory, or recursively copies an
// Android SAF/pathless directory. Only audio, LRC and artwork are copied; nested
// folder relationships survive process restarts without reopening the SAF grant.
func Directory(ctx context.Context, dir core.Directory, dataDir string) ([]library.Track, error) {
	if err := ctx.Err(); err != nil {
		return nil, err
	}
	if dir.Path != "" {
		return library.Scan(ctx, dir.Path, filepath.Join(dataDir, "covers"))
	}
	var sources []source
	var errs failures
	count := 0
	var walk func(string, int) error
	walk = func(parent string, depth int) error {
		if err := ctx.Err(); err != nil {
			return err
		}
		if depth > 64 {
			return errors.New("目录层级超过 64 层")
		}
		entries, err := dir.ReadDir(parent)
		if err != nil {
			return fmt.Errorf("读取目录 %s：%w", parent, err)
		}
		for _, item := range entries {
			count++
			if count > MaxEntries {
				return fmt.Errorf("目录项目超过 %d 个", MaxEntries)
			}
			if err := ctx.Err(); err != nil {
				return err
			}
			if !validName(item.Name(), false) {
				errs.add(fmt.Errorf("忽略不安全文件名：%q", item.Name()))
				continue
			}
			name := path.Join(parent, item.Name())
			if !validName(name, true) {
				errs.add(fmt.Errorf("忽略不安全相对路径：%q", name))
				continue
			}
			if item.Type()&fs.ModeSymlink != 0 {
				continue
			}
			if item.IsDir() {
				if err := walk(name, depth+1); err != nil {
					errs.add(err)
					if ctx.Err() != nil {
						return ctx.Err()
					}
				}
				continue
			}
			if !item.Type().IsRegular() || (!audioName(name) && !companionName(name)) {
				continue
			}
			info, err := item.Info()
			if err != nil {
				errs.add(fmt.Errorf("%s：%w", name, err))
				continue
			}
			if !info.Mode().IsRegular() {
				continue
			}
			sources = append(sources, source{name: name, size: info.Size(), open: func() (io.ReadCloser, error) { return dir.Open(name) }})
		}
		return nil
	}
	if err := walk(".", 0); err != nil {
		errs.add(err)
	}
	if ctx.Err() != nil {
		return nil, errs.err()
	}
	tracks, err := persist(ctx, sources, dataDir)
	errs.add(err)
	return tracks, errs.err()
}

func unique(tracks []library.Track) []library.Track {
	seen := map[string]bool{}
	out := make([]library.Track, 0, len(tracks))
	for _, track := range tracks {
		key := fmt.Sprintf("%s\x00%d:%d", track.Path, track.CueStartMS, track.CueEndMS)
		if !seen[key] {
			seen[key] = true
			out = append(out, track)
		}
	}
	return out
}

func secureDirectory(name string) error {
	info, err := os.Lstat(name)
	if os.IsNotExist(err) {
		if err = os.Mkdir(name, 0700); err != nil && !os.IsExist(err) {
			return err
		}
		info, err = os.Lstat(name)
	}
	if err != nil {
		return err
	}
	if !info.IsDir() || info.Mode()&os.ModeSymlink != 0 {
		return fmt.Errorf("导入目录必须是实际目录：%s", name)
	}
	return nil
}

func storeRoot(dataDir string) (string, error) {
	if dataDir == "" {
		return "", errors.New("未设置应用数据目录")
	}
	if err := os.MkdirAll(dataDir, 0700); err != nil {
		return "", err
	}
	base, err := filepath.EvalSymlinks(dataDir)
	if err != nil {
		return "", err
	}
	base, err = filepath.Abs(base)
	if err != nil {
		return "", err
	}
	root := filepath.Join(base, "imports")
	if err := secureDirectory(root); err != nil {
		return "", err
	}
	if err := secureDirectory(filepath.Join(root, "objects")); err != nil {
		return "", err
	}
	return root, nil
}

func usedBytes(ctx context.Context, root string) (int64, error) {
	var used int64
	count := 0
	err := filepath.WalkDir(root, func(name string, item fs.DirEntry, walkErr error) error {
		if err := ctx.Err(); err != nil {
			return err
		}
		if walkErr != nil {
			return walkErr
		}
		count++
		if count > MaxEntries*4 {
			return errors.New("导入存储项目数量超过限制")
		}
		if item.Type()&os.ModeSymlink != 0 {
			return fmt.Errorf("导入存储中存在符号链接：%s", filepath.Base(name))
		}
		if item.IsDir() {
			return nil
		}
		info, err := item.Info()
		if err != nil {
			return err
		}
		if !info.Mode().IsRegular() {
			return errors.New("导入存储存在非常规文件")
		}
		if info.Size() > MaxStoreBytes-used {
			return errors.New("导入存储已达到 8 GiB 上限")
		}
		used += info.Size()
		return nil
	})
	return used, err
}

type checkedReader struct {
	ctx    context.Context
	reader io.Reader
}

func (r checkedReader) Read(data []byte) (int, error) {
	if err := r.ctx.Err(); err != nil {
		return 0, err
	}
	return r.reader.Read(data)
}

func copySource(ctx context.Context, src source, stage string, limit int64) (result entry, err error) {
	if !validName(src.name, true) {
		return result, errors.New("不安全的导入相对路径")
	}
	if companionName(src.name) {
		limit = min(limit, maxCompanionBytes)
	} else {
		limit = min(limit, MaxFileBytes)
	}
	if limit <= 0 || src.size > limit {
		return result, errors.New("文件超过单文件、批次或可用导入空间上限")
	}
	input, err := src.open()
	if err != nil {
		return result, err
	}
	inputClosed := false
	defer func() {
		if !inputClosed {
			err = errors.Join(err, input.Close())
		}
	}()
	destination := filepath.Join(stage, filepath.FromSlash(src.name))
	if err := os.MkdirAll(filepath.Dir(destination), 0700); err != nil {
		return result, err
	}
	output, err := os.OpenFile(destination+".partial", os.O_CREATE|os.O_EXCL|os.O_WRONLY, 0600)
	if err != nil {
		return result, err
	}
	hash := sha256.New()
	n, copyErr := io.Copy(io.MultiWriter(output, hash), io.LimitReader(checkedReader{ctx, input}, limit+1))
	if n > limit {
		copyErr = errors.Join(copyErr, errors.New("读取过程中超过导入大小上限"))
	}
	if src.size > 0 && n != src.size {
		copyErr = errors.Join(copyErr, errors.New("文件长度与选择时不同，请重新选择"))
	}
	if copyErr == nil {
		copyErr = output.Sync()
	}
	inputClosed = true
	copyErr = errors.Join(copyErr, output.Close(), input.Close(), ctx.Err())
	if copyErr != nil {
		removeErr := os.Remove(destination + ".partial")
		if os.IsNotExist(removeErr) {
			removeErr = nil
		}
		return result, errors.Join(copyErr, removeErr)
	}
	if err := os.Rename(destination+".partial", destination); err != nil {
		return result, errors.Join(err, os.Remove(destination+".partial"))
	}
	return entry{Name: src.name, Size: n, SHA256: hex.EncodeToString(hash.Sum(nil))}, nil
}

func persist(ctx context.Context, sources []source, dataDir string) (tracks []library.Track, err error) {
	if len(sources) == 0 {
		return nil, errors.New("目录中没有可导入的音频")
	}
	if len(sources) > MaxEntries {
		return nil, fmt.Errorf("选择的文件超过 %d 个", MaxEntries)
	}
	release, err := enter(ctx)
	if err != nil {
		return nil, err
	}
	defer release()
	root, err := storeRoot(dataDir)
	if err != nil {
		return nil, err
	}
	used, err := usedBytes(ctx, root)
	if err != nil {
		return nil, err
	}
	stage, err := os.MkdirTemp(root, "pending-")
	if err != nil {
		return nil, err
	}
	// Only this invocation's uncommitted, private staging directory is removed.
	// Sources and existing committed objects are never changed or deleted.
	defer func() {
		if stage != "" {
			err = errors.Join(err, os.RemoveAll(stage))
		}
	}()
	var errs failures
	var entries []entry
	seen := map[string]bool{}
	origins := map[string]string{}
	var copied int64
	for _, src := range sources {
		if err := ctx.Err(); err != nil {
			errs.add(err)
			return nil, errs.err()
		}
		key := strings.ToLower(src.name)
		if seen[key] {
			if src.origin != "" && origins[key] == src.origin {
				continue
			}
			errs.add(fmt.Errorf("文件名重复，保留第一个：%s", src.name))
			continue
		}
		seen[key] = true
		origins[key] = src.origin
		item, copyErr := copySource(ctx, src, stage, min(MaxBatchBytes-copied, MaxStoreBytes-used-copied))
		if copyErr != nil {
			errs.add(fmt.Errorf("复制 %s：%w", src.name, copyErr))
			if validName(src.name, true) {
				if _, pendingErr := os.Lstat(filepath.Join(stage, filepath.FromSlash(src.name)) + ".partial"); pendingErr == nil {
					return nil, errs.err()
				}
			}
			continue
		}
		entries = append(entries, item)
		copied += item.Size
	}
	if ctx.Err() != nil {
		errs.add(ctx.Err())
		return nil, errs.err()
	}
	// Failed .partial files never enter either the manifest or the published
	// directory. Remove only the exact scratch files this invocation created.
	for _, src := range sources {
		pending := filepath.Join(stage, filepath.FromSlash(src.name)) + ".partial"
		if validName(src.name, true) {
			if removeErr := os.Remove(pending); removeErr != nil && !os.IsNotExist(removeErr) {
				errs.add(removeErr)
				return nil, errs.err()
			}
		}
	}
	preflight, scanErr := library.Scan(ctx, stage, filepath.Join(dataDir, "covers"))
	errs.add(scanErr)
	if len(preflight) == 0 {
		errs.add(errors.New("没有可用音频完成导入"))
		return nil, errs.err()
	}
	if ctx.Err() != nil {
		errs.add(ctx.Err())
		return nil, errs.err()
	}
	validAudio := map[string]bool{}
	for _, track := range preflight {
		validAudio[track.Path] = true
	}
	retained := entries[:0]
	for _, item := range entries {
		name := filepath.Join(stage, filepath.FromSlash(item.Name))
		if audioName(item.Name) && !validAudio[name] {
			if removeErr := os.Remove(name); removeErr != nil {
				return nil, errors.Join(errs.err(), removeErr)
			}
			copied -= item.Size
			continue
		}
		retained = append(retained, item)
	}
	entries = retained
	slices.SortFunc(entries, func(a, b entry) int { return strings.Compare(a.Name, b.Name) })
	manifest, marshalErr := json.Marshal(entries)
	if marshalErr != nil {
		return nil, errors.Join(errs.err(), marshalErr)
	}
	if int64(len(manifest)) > MaxStoreBytes-used-copied {
		return nil, errors.Join(errs.err(), errors.New("导入清单超过剩余空间上限"))
	}
	digest := sha256.Sum256(manifest)
	final := filepath.Join(root, "objects", hex.EncodeToString(digest[:]))
	if info, statErr := os.Lstat(final); statErr == nil {
		if !info.IsDir() || info.Mode()&os.ModeSymlink != 0 {
			return nil, errors.New("重复导入目标不是实际目录")
		}
		if verifyErr := verify(ctx, final, entries); verifyErr != nil {
			return nil, errors.Join(errs.err(), verifyErr)
		}
		tracks, scanErr = library.Scan(ctx, final, filepath.Join(dataDir, "covers"))
		return tracks, errors.Join(errs.err(), scanErr)
	} else if !os.IsNotExist(statErr) {
		return nil, errors.Join(errs.err(), statErr)
	}
	manifestFile, writeErr := os.OpenFile(filepath.Join(stage, "manifest.json"), os.O_CREATE|os.O_EXCL|os.O_WRONLY, 0600)
	if writeErr != nil {
		return nil, errors.Join(errs.err(), writeErr)
	}
	_, writeErr = manifestFile.Write(manifest)
	if writeErr == nil {
		writeErr = manifestFile.Sync()
	}
	writeErr = errors.Join(writeErr, manifestFile.Close(), ctx.Err())
	if writeErr != nil {
		return nil, errors.Join(errs.err(), writeErr)
	}
	if renameErr := os.Rename(stage, final); renameErr != nil {
		return nil, errors.Join(errs.err(), renameErr)
	}
	for i := range preflight {
		relative, relErr := filepath.Rel(stage, preflight[i].Path)
		if relErr != nil {
			return nil, errors.Join(errs.err(), relErr)
		}
		preflight[i].Path = filepath.Join(final, relative)
		if preflight[i].CueSheet != "" {
			cueRelative, cueErr := filepath.Rel(stage, preflight[i].CueSheet)
			if cueErr != nil {
				return nil, errors.Join(errs.err(), cueErr)
			}
			preflight[i].CueSheet = filepath.Join(final, cueRelative)
		}
	}
	stage = "" // Committed objects survive cancellation and future invocations.
	return preflight, errs.err()
}

func verify(ctx context.Context, dir string, entries []entry) error {
	for _, item := range entries {
		if err := ctx.Err(); err != nil {
			return err
		}
		name := filepath.Join(dir, filepath.FromSlash(item.Name))
		info, err := os.Lstat(name)
		if err != nil {
			return err
		}
		if !info.Mode().IsRegular() || info.Size() != item.Size {
			return fmt.Errorf("已有导入副本损坏：%s", item.Name)
		}
		file, err := os.Open(name)
		if err != nil {
			return err
		}
		hash := sha256.New()
		_, readErr := io.Copy(hash, checkedReader{ctx, file})
		readErr = errors.Join(readErr, file.Close())
		if readErr != nil {
			return readErr
		}
		if hex.EncodeToString(hash.Sum(nil)) != item.SHA256 {
			return fmt.Errorf("已有导入副本校验失败：%s", item.Name)
		}
	}
	return nil
}
