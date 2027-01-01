package main

import (
	"crypto/rand"
	"crypto/sha1"
	"encoding/hex"
	"encoding/json"
	"html"
	"html/template"
	"io"
	"math/big"
	"net/http"
	"regexp"
	"strings"
)

// ---------------------------------------------------------------- validation

var (
	// TrinityCore splits console arguments on spaces; keep passwords to
	// printable ASCII without spaces.
	passwordRe = regexp.MustCompile(`^[\x21-\x7E]{8,64}$`)
	emailRe    = regexp.MustCompile(`^[A-Za-z0-9._%+-]{1,64}@[A-Za-z0-9.-]{1,190}\.[A-Za-z]{2,24}$`)
)

// ---------------------------------------------------------------- SRP6 (GruntSRP6, AccountMgr game accounts)
// v = g ^ SHA1(salt || SHA1(UPPER(user) ":" UPPER(pass))) mod N, little-endian.
// Same generator N as the worldserver binary.

var srpN, _ = new(big.Int).SetString("894B645E89E1535BBDAD5B8B290650530801B18EBFBF5E8FAB3C82872A3E9BB7", 16)

const srpG = 7

func gruntRegistration(username, password string) (salt, verifier []byte, err error) {
	salt = make([]byte, 32)
	if _, err := rand.Read(salt); err != nil {
		return nil, nil, err
	}
	inner := sha1.Sum([]byte(strings.ToUpper(username) + ":" + strings.ToUpper(password)))
	combined := append(salt, inner[:]...)
	sum := sha1.Sum(combined)
	x := new(big.Int).SetBytes(reverse(sum[:]))
	v := new(big.Int).Exp(big.NewInt(srpG), x, srpN)
	// 32 bytes, little-endian: pad the big-endian value on the left, then reverse
	be := make([]byte, 32)
	b := v.Bytes()
	copy(be[32-len(b):], b)
	return salt, reverse(be), nil
}

func reverse(b []byte) []byte {
	out := make([]byte, len(b))
	for i, v := range b {
		out[len(b)-1-i] = v
	}
	return out
}

// ---------------------------------------------------------------- SOAP helpers

func xmlEscape(s string) string {
	return strings.NewReplacer(
		"&", "&amp;", "<", "&lt;", ">", "&gt;",
		`"`, "&quot;", "'", "&apos;",
	).Replace(s)
}

func htmlUnescape(s string) string { return html.UnescapeString(s) }

func readAll(r io.Reader) string {
	b, _ := io.ReadAll(io.LimitReader(r, 1<<20))
	return string(b)
}

func regexpFind(s, pattern string) string {
	re := regexp.MustCompile(pattern)
	if m := re.FindStringSubmatch(s); m != nil {
		return m[1]
	}
	return ""
}

// ---------------------------------------------------------------- JSON helpers

func jsonHTML(v any) template.HTML {
	b, err := json.Marshal(v)
	if err != nil {
		return template.HTML("null")
	}
	// html/template escapes the JSON for the JS context automatically; the
	// explicit escaping here would double-escape quotes (\u0026#34;)
	return template.HTML(b)
}

func jsonNewDecoder(r io.Reader) *json.Decoder { return json.NewDecoder(r) }

func writeJSON(w http.ResponseWriter, v any) {
	w.Header().Set("Content-Type", "application/json")
	_ = json.NewEncoder(w).Encode(v)
}

func writeJSONErr(w http.ResponseWriter, code int, msg string) {
	w.Header().Set("Content-Type", "application/json")
	w.WriteHeader(code)
	_ = json.NewEncoder(w).Encode(map[string]string{"error": msg})
}

// ---------------------------------------------------------------- asset version

// assetVersion busts the stylesheet cache after an update (hash of style.css,
// computed at startup).
var assetVersion string

func init() {
	b, err := assets.ReadFile("static/style.css")
	if err != nil {
		return
	}
	h := sha1.Sum(b)
	assetVersion = hex.EncodeToString(h[:])[:10]
}
