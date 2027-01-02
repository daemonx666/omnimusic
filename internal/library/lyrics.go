package library

import (
	"bytes"
	"strings"
	"unicode/utf8"

	"golang.org/x/text/encoding/simplifiedchinese"
)

// DecodeLyricFile is shared by the automatic scanner and the manual picker.
// A BOM takes precedence. For older Chinese LRC files, GB18030 also handles
// the GBK repertoire. Never save a lossy decode as a successful match.
func DecodeLyricFile(data []byte) string {
	if len(data) == 0 || len(data) > maxLyrics {
		return ""
	}
	var text string
	switch {
	case bytes.HasPrefix(data, []byte{0xff, 0xfe}), bytes.HasPrefix(data, []byte{0xfe, 0xff}):
		if len(data)%2 != 0 {
			return ""
		}
		text = decodeText(data, 3)
	case utf8.Valid(data):
		text = strings.TrimPrefix(string(data), "\ufeff")
	default:
		decoded, err := simplifiedchinese.GB18030.NewDecoder().Bytes(data)
		if err != nil {
			return ""
		}
		text = string(decoded)
	}
	text = strings.TrimRight(text, "\x00")
	if len(text) > maxLyrics || strings.ContainsAny(text, "\x00\ufffd") {
		return ""
	}
	return text
}
