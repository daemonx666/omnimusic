package catalog

import (
	"context"
	"crypto/sha256"
	"database/sql"
	"encoding/hex"
	"errors"
	"net/url"
	"os"
	"path/filepath"
	"strings"
)

const maxLegacyTreeRows = 20000

var ErrLegacyTreeLimit = errors.New("previous SAF document index exceeds 20000 rows")

// LegacyTreeDocuments reads only dataDir/music.sqlite. Its keys are the exact
// lower-case SHA256 document identities previously stored by MusicTree, never
// filenames or inferred paths. token is the original external-storage tree URI,
// without @tree:. No document provider, audio file, or artwork is opened here.
// Missing databases and schemas without files.stamp return an empty mapping.
func LegacyTreeDocuments(ctx context.Context, dataDir, token string) (map[string]string, error) {
	empty := map[string]string{}
	if err := ctx.Err(); err != nil {
		return nil, err
	}
	if !validLegacyTreeToken(token) || !filepath.IsAbs(dataDir) {
		return nil, ErrLegacyLocation
	}
	dataDir = filepath.Clean(dataDir)
	directory, err := os.Lstat(dataDir)
	if errors.Is(err, os.ErrNotExist) {
		return empty, nil
	}
	if err != nil {
		return nil, err
	}
	if !directory.IsDir() || directory.Mode()&os.ModeSymlink != 0 {
		return nil, ErrLegacyLocation
	}
	file := filepath.Join(dataDir, "music.sqlite")
	if err := validateExplicitLegacyFile(file); err != nil {
		if errors.Is(err, os.ErrNotExist) {
			return empty, nil
		}
		return nil, err
	}
	db, err := connect(file, "mode=ro&_pragma=query_only(1)&_pragma=trusted_schema(0)&_pragma=busy_timeout(2500)")
	if err != nil {
		return nil, err
	}
	defer db.Close()
	tx, err := db.BeginTx(ctx, &sql.TxOptions{ReadOnly: true})
	if err != nil {
		return nil, err
	}
	defer tx.Rollback()
	var kind string
	err = tx.QueryRowContext(ctx, "SELECT type FROM sqlite_schema WHERE name='files'").Scan(&kind)
	if errors.Is(err, sql.ErrNoRows) {
		return empty, nil
	}
	if err != nil {
		return nil, err
	}
	if kind != "table" {
		return nil, ErrLegacyLocation
	}
	schema, err := tx.QueryContext(ctx, "PRAGMA table_info(files)")
	if err != nil {
		return nil, err
	}
	columns := map[string]bool{}
	for schema.Next() {
		var index, notNull, primary int
		var name, typ string
		var defaultValue any
		if err := schema.Scan(&index, &name, &typ, &notNull, &defaultValue, &primary); err != nil {
			schema.Close()
			return nil, err
		}
		columns[strings.ToLower(name)] = true
		if len(columns) > 64 {
			schema.Close()
			return nil, ErrLegacyLocation
		}
	}
	if err := errors.Join(schema.Err(), schema.Close()); err != nil {
		return nil, err
	}
	if !columns["root"] || !columns["track"] || !columns["stamp"] {
		return empty, nil
	}
	sum := sha256.Sum256([]byte(token))
	tree := hex.EncodeToString(sum[:])
	// Only the final 130 ASCII characters can hold |<tree>:<document>. Avoid
	// materializing a corrupt oversized stamp or track label from the old file.
	rows, err := tx.QueryContext(ctx, "SELECT CASE WHEN length(track)<=512 THEN track ELSE NULL END, substr(stamp,-130) FROM files WHERE root=? LIMIT ?", "@tree:"+token, maxLegacyTreeRows+1)
	if err != nil {
		return nil, err
	}
	out := map[string]string{}
	ambiguous := map[string]bool{}
	count := 0
	for rows.Next() {
		count++
		if count > maxLegacyTreeRows {
			rows.Close()
			return nil, ErrLegacyTreeLimit
		}
		var track, stamp sql.NullString
		if err := rows.Scan(&track, &stamp); err != nil {
			rows.Close()
			return nil, err
		}
		if !stamp.Valid {
			continue
		}
		_, suffix, ok := strings.CutLast(stamp.String, "|")
		if !ok {
			continue
		}
		storedTree, document, ok := strings.Cut(suffix, ":")
		if !ok || storedTree != tree || !lowerSHA256(document) {
			continue
		}
		if ambiguous[document] {
			continue
		}
		if !track.Valid || !validLegacyReference(track.String) {
			delete(out, document)
			ambiguous[document] = true
			continue
		}
		if existing, ok := out[document]; ok && existing != track.String {
			delete(out, document)
			ambiguous[document] = true
			continue
		}
		out[document] = track.String
	}
	if err := errors.Join(rows.Err(), rows.Close()); err != nil {
		return nil, err
	}
	if err := tx.Commit(); err != nil {
		return nil, err
	}
	return out, nil
}
func lowerSHA256(value string) bool {
	if len(value) != 64 {
		return false
	}
	for _, character := range value {
		if !(character >= '0' && character <= '9' || character >= 'a' && character <= 'f') {
			return false
		}
	}
	return true
}
func validLegacyTreeToken(token string) bool {
	if token == "" || len(token) > 8192 || strings.ContainsAny(token, "\x00\r\n\\?#") {
		return false
	}
	parsed, err := url.Parse(token)
	if err != nil || parsed.Scheme != "content" || parsed.Host != "com.android.externalstorage.documents" || parsed.User != nil || parsed.Opaque != "" || parsed.RawQuery != "" || parsed.Fragment != "" {
		return false
	}
	document, ok := strings.CutPrefix(parsed.EscapedPath(), "/tree/")
	if !ok || document == "" || strings.Contains(document, "/") {
		return false
	}
	decoded, err := url.PathUnescape(document)
	if err != nil || strings.ContainsAny(decoded, "\x00\r\n\\") {
		return false
	}
	volume, _, ok := strings.Cut(decoded, ":")
	return ok && volume != "" && !strings.ContainsAny(volume, "/:")
}
