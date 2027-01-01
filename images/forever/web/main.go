// forever-web — the Forever account sign-up website, Go port of the
// jibay442/forever_docker web service (FastAPI).
//
// Accounts are created by the worldserver itself through SOAP
// (`bnetaccount create`), exactly like from its console. The SOAP admin
// (a plain game account with GM level 3) is created/updated at startup,
// directly in the auth database, with the password from SOAP_PASSWORD.
//
// Env (defaults in brackets):
//
//	DB_HOST [mysql] DB_PORT [3306] DB_USER [trinity] DB_PASSWORD (required)
//	SOAP_URL [http://worldserver:7878/] SOAP_USER [FOREVERWEB] SOAP_PASSWORD (required)
//	SERVER_NAME [Forever] GAME_VERSION [1.60.1.71619]
//	WORLD_HOST [worldserver] WORLD_PORT [8085]
//	CA_CERT [/certs/ca.pem] DOWNLOADS_DIR [/downloads]
//	LAUNCHER_WINDOWS_URL LAUNCHER_LINUX_URL LAUNCHER_MAC_URL (direct redirects)
//	LAUNCHER_REPO [owner/repo] GITHUB_TOKEN (read-only PAT, optional)
//	SIGNUPS_PER_IP_PER_HOUR [3] LISTEN [:8000] PUBLIC_ADDRESS []
package main

import (
	"context"
	"database/sql"
	"embed"
	"errors"
	"flag"
	"html/template"
	"io/fs"
	"log/slog"
	"net"
	"net/http"
	"os"
	"os/signal"
	"path/filepath"
	"strconv"
	"strings"
	"sync"
	"syscall"
	"time"

	_ "github.com/go-sql-driver/mysql"
)

//go:embed templates static
var assets embed.FS

// ---------------------------------------------------------------- config

type config struct {
	dbHost, dbPort, dbUser, dbPassword string
	soapURL, soapUser, soapPassword    string
	worldHost                          string
	worldPort                          int
	serverName, gameVersion            string
	caCert                             string
	downloadsDir                       string
	launcherURLs                       map[string]string
	launcherRepo, githubToken          string
	signupsPerHour                     int
	listen                             string
	publicAddress                      string
}

func loadConfig() *config {
	return &config{
		dbHost:         envStr("DB_HOST", "mysql"),
		dbPort:         envStr("DB_PORT", "3306"),
		dbUser:         envStr("DB_USER", "trinity"),
		dbPassword:     os.Getenv("DB_PASSWORD"),
		soapURL:        envStr("SOAP_URL", "http://worldserver:7878/"),
		soapUser:       strings.ToUpper(envStr("SOAP_USER", "FOREVERWEB")),
		soapPassword:   os.Getenv("SOAP_PASSWORD"),
		worldHost:      envStr("WORLD_HOST", "worldserver"),
		worldPort:      envInt("WORLD_PORT", 8085),
		serverName:     envStr("SERVER_NAME", "Forever"),
		gameVersion:    envStr("GAME_VERSION", "1.60.1.71619"),
		caCert:         envStr("CA_CERT", "/certs/ca.pem"),
		downloadsDir:   envStr("DOWNLOADS_DIR", "/downloads"),
		launcherRepo:   os.Getenv("LAUNCHER_REPO"),
		githubToken:    os.Getenv("GITHUB_TOKEN"),
		signupsPerHour: envInt("SIGNUPS_PER_IP_PER_HOUR", 3),
		listen:         envStr("LISTEN", ":8000"),
		publicAddress:  os.Getenv("PUBLIC_ADDRESS"),
		launcherURLs: map[string]string{
			"windows": os.Getenv("LAUNCHER_WINDOWS_URL"),
			"linux":   os.Getenv("LAUNCHER_LINUX_URL"),
			"macos":   os.Getenv("LAUNCHER_MAC_URL"),
		},
	}
}

func envStr(key, def string) string {
	if v := os.Getenv(key); v != "" {
		return v
	}
	return def
}

func envInt(key string, def int) int {
	if v := os.Getenv(key); v != "" {
		if n, err := strconv.Atoi(v); err == nil {
			return n
		}
	}
	return def
}

// ---------------------------------------------------------------- DB

// openDB opens (and pings) the MySQL pool. The auth tables only exist once
// worldserver finished its first start, so callers retry.
func openDB(cfg *config) (*sql.DB, error) {
	dsn := cfg.dbUser + ":" + cfg.dbPassword + "@tcp(" + cfg.dbHost + ":" + cfg.dbPort + ")/" +
		"?timeout=5s&parseTime=true"
	conn, err := sql.Open("mysql", dsn)
	if err != nil {
		return nil, err
	}
	conn.SetMaxOpenConns(4)
	conn.SetConnMaxLifetime(5 * time.Minute)
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	if err := conn.PingContext(ctx); err != nil {
		conn.Close()
		return nil, err
	}
	return conn, nil
}

// ensureSOAPAdmin creates or refreshes the SOAP admin game account
// (GM level 3 on all realms) — same as the Python original.
func ensureSOAPAdmin(conn *sql.DB, user, password string) error {
	salt, verifier, err := gruntRegistration(user, password)
	if err != nil {
		return err
	}
	ctx := context.Background()
	var id int
	err = conn.QueryRowContext(ctx, `SELECT id FROM auth.account WHERE username = ?`, user).Scan(&id)
	switch {
	case err == sql.ErrNoRows:
		res, err := conn.ExecContext(ctx,
			`INSERT INTO auth.account (username, salt, verifier, email, reg_mail, joindate) VALUES (?, ?, ?, "", "", NOW())`,
			user, salt, verifier)
		if err != nil {
			return err
		}
		id64, err := res.LastInsertId()
		if err != nil {
			return err
		}
		id = int(id64)
	case err != nil:
		return err
	default:
		if _, err := conn.ExecContext(ctx,
			`UPDATE auth.account SET salt = ?, verifier = ? WHERE id = ?`, salt, verifier, id); err != nil {
			return err
		}
	}
	if _, err := conn.ExecContext(ctx, `DELETE FROM auth.account_access WHERE AccountID = ?`, id); err != nil {
		return err
	}
	_, err = conn.ExecContext(ctx,
		`INSERT INTO auth.account_access (AccountID, SecurityLevel, RealmID) VALUES (?, 3, -1)`, id)
	return err
}

// ---------------------------------------------------------------- status

type status struct {
	Online  bool `json:"online"`
	Players *int `json:"players"`
}

func (c *config) worldOnline() bool {
	conn, err := net.DialTimeout("tcp", net.JoinHostPort(c.worldHost, strconv.Itoa(c.worldPort)), 1500*time.Millisecond)
	if err != nil {
		return false
	}
	conn.Close()
	return true
}

func playersOnline(conn *sql.DB) (int, bool) {
	var n int
	err := conn.QueryRowContext(context.Background(),
		`SELECT COUNT(*) FROM characters.characters WHERE online = 1`).Scan(&n)
	if err != nil {
		slog.Warn("players_online failed", "err", err)
		return 0, false
	}
	return n, true
}

// ---------------------------------------------------------------- SOAP

type soapError struct{ msg string }

func (e *soapError) Error() string { return e.msg }

// soapCommand runs a worldserver console command over SOAP and returns the
// <result> text. Mirrors the Python original's response parsing.
func soapCommand(soapURL, user, password, command string) (string, error) {
	body := `<?xml version="1.0" encoding="utf-8"?>` +
		`<SOAP-ENV:Envelope xmlns:SOAP-ENV="http://schemas.xmlsoap.org/soap/envelope/" ` +
		`xmlns:ns1="urn:TC"><SOAP-ENV:Body><ns1:executeCommand>` +
		`<command>` + xmlEscape(command) + `</command>` +
		`</ns1:executeCommand></SOAP-ENV:Body></SOAP-ENV:Envelope>`
	req, err := http.NewRequestWithContext(context.Background(), http.MethodPost, soapURL, strings.NewReader(body))
	if err != nil {
		return "", &soapError{err.Error()}
	}
	req.Header.Set("Content-Type", "text/xml; charset=utf-8")
	req.SetBasicAuth(user, password)
	resp, err := (&http.Client{Timeout: 15 * time.Second}).Do(req)
	if err != nil {
		return "", &soapError{"worldserver unreachable"}
	}
	defer resp.Body.Close()
	text := htmlUnescape(readAll(resp.Body))
	if result := regexpFind(text, `(?s)<result>(.*?)</result>`); result != "" {
		return strings.TrimSpace(result), nil
	}
	if detail := regexpFind(text, `(?s)<detail>(.*?)</detail>`); detail != "" {
		return "", &soapError{strings.TrimSpace(detail)}
	}
	if fault := regexpFind(text, `(?s)<faultstring>(.*?)</faultstring>`); fault != "" {
		return "", &soapError{strings.TrimSpace(fault)}
	}
	return "", &soapError{"HTTP " + strconv.Itoa(resp.StatusCode)}
}

// ---------------------------------------------------------------- rate limit

type rateLimiter struct {
	mu    sync.Mutex
	hits  map[string][]time.Time
	perHr int
}

func newRateLimiter(perHr int) *rateLimiter {
	return &rateLimiter{hits: make(map[string][]time.Time), perHr: perHr}
}

func (r *rateLimiter) limited(ip string) bool {
	r.mu.Lock()
	defer r.mu.Unlock()
	now := time.Now()
	kept := make([]time.Time, 0, len(r.hits[ip]))
	for _, t := range r.hits[ip] {
		if now.Sub(t) < time.Hour {
			kept = append(kept, t)
		}
	}
	r.hits[ip] = kept
	return len(kept) >= r.perHr
}

func (r *rateLimiter) record(ip string) {
	r.mu.Lock()
	defer r.mu.Unlock()
	r.hits[ip] = append(r.hits[ip], time.Now())
}

// ---------------------------------------------------------------- downloads

// platform -> (name shown, preferred file suffixes)
var platforms = []struct {
	id       string
	name     string
	suffixes []string
}{
	{"windows", "Windows", []string{"-setup.exe", ".exe"}},
	{"linux", "Linux", []string{".appimage"}},
	{"macos", "macOS", []string{".dmg"}},
}

func suffixesFor(platform string) []string {
	for _, p := range platforms {
		if p.id == platform {
			return p.suffixes
		}
	}
	return nil
}

func pickName(names []string, suffixes []string) string {
	for _, suffix := range suffixes {
		var found []string
		for _, n := range names {
			if strings.HasSuffix(strings.ToLower(n), suffix) {
				found = append(found, n)
			}
		}
		if len(found) > 0 {
			// last lexicographic = newest-ish (same as sorted(...)[-1] in Python)
			for i := 1; i < len(found); i++ {
				for j := i; j > 0 && found[j] < found[j-1]; j-- {
					found[j], found[j-1] = found[j-1], found[j]
				}
			}
			return found[len(found)-1]
		}
	}
	return ""
}

type releaseCache struct {
	mu      sync.Mutex
	fetched bool
	at      time.Time
	assets  []releaseAsset
}

type releaseAsset struct {
	Name string `json:"name"`
	URL  string `json:"url"`
}

func (c *config) localFile(platform string) (string, string) {
	entries, err := os.ReadDir(c.downloadsDir)
	if err != nil {
		return "", ""
	}
	var names []string
	for _, e := range entries {
		if !e.IsDir() {
			names = append(names, e.Name())
		}
	}
	name := pickName(names, suffixesFor(platform))
	if name == "" {
		return "", ""
	}
	return name, filepath.Join(c.downloadsDir, name)
}

func (rc *releaseCache) get(repo, token, platform string) (releaseAsset, bool) {
	rc.mu.Lock()
	defer rc.mu.Unlock()
	if !rc.fetched || time.Since(rc.at) > 5*time.Minute {
		assets, err := fetchLatestRelease(repo, token)
		if err != nil {
			slog.Warn("launcher release fetch failed", "err", err)
		} else {
			rc.assets = assets
		}
		rc.fetched = true
		rc.at = time.Now()
	}
	var names []string
	for _, a := range rc.assets {
		names = append(names, a.Name)
	}
	name := pickName(names, suffixesFor(platform))
	if name == "" {
		return releaseAsset{}, false
	}
	for _, a := range rc.assets {
		if a.Name == name {
			return a, true
		}
	}
	return releaseAsset{}, false
}

// fetchLatestRelease asks the GitHub API for the newest release's assets.
func fetchLatestRelease(repo, token string) ([]releaseAsset, error) {
	req, err := http.NewRequestWithContext(context.Background(), http.MethodGet,
		"https://api.github.com/repos/"+repo+"/releases/latest", nil)
	if err != nil {
		return nil, err
	}
	req.Header.Set("Accept", "application/vnd.github+json")
	if token != "" {
		req.Header.Set("Authorization", "Bearer "+token)
	}
	resp, err := (&http.Client{Timeout: 10 * time.Second}).Do(req)
	if err != nil {
		return nil, err
	}
	defer resp.Body.Close()
	if resp.StatusCode != 200 {
		return nil, errors.New("HTTP " + strconv.Itoa(resp.StatusCode))
	}
	var payload struct {
		Assets []releaseAsset `json:"assets"`
	}
	if err := jsonNewDecoder(resp.Body).Decode(&payload); err != nil {
		return nil, err
	}
	return payload.Assets, nil
}

// ---------------------------------------------------------------- handlers

type server struct {
	cfg    *config
	pool   *sql.DB
	tmpl   *template.Template
	static fs.FS
	rl     *rateLimiter
	rel    releaseCache
}

func newServer(cfg *config, pool *sql.DB) (*server, error) {
	tmpl, err := template.New("index.html").Funcs(template.FuncMap{
		"json": jsonHTML,
		"itoa": strconv.Itoa,
		"deref": func(p *int) int {
			if p == nil {
				return 0
			}
			return *p
		},
		// p1 <float> — playtime with one decimal ("37.5")
		"p1": func(f float64) string { return strconv.FormatFloat(f, 'f', 1, 64) },
		// t <key> [<value>] — translated text; with a value, the single
		// {placeholder} is filled with it. Registered here (not a struct
		// field): Go templates cannot invoke function fields with arguments.
		"t": func(lang, key string, value ...string) template.HTML {
			v := ""
			if len(value) > 0 {
				v = value[0]
			}
			return translator(lang)(key, v)
		},
	}).ParseFS(assets, "templates/*.html")
	if err != nil {
		return nil, err
	}
	static, err := fs.Sub(assets, "static")
	if err != nil {
		return nil, err
	}
	return &server{
		cfg:    cfg,
		pool:   pool,
		tmpl:   tmpl,
		static: static,
		rl:     newRateLimiter(cfg.signupsPerHour),
	}, nil
}

func (s *server) routes() http.Handler {
	mux := http.NewServeMux()
	mux.Handle("GET /static/", http.StripPrefix("/static/", http.FileServer(http.FS(s.static))))
	mux.HandleFunc("GET /{$}", s.index)
	mux.HandleFunc("GET /api/status", s.apiStatus)
	mux.HandleFunc("GET /players", s.players)
	mux.HandleFunc("GET /api/activity", s.apiActivity)
	mux.HandleFunc("GET /download/{platform}", s.download)
	mux.HandleFunc("GET /forever_root_ca.crt", s.caCert)
	mux.HandleFunc("GET /healthz", s.healthz)
	mux.HandleFunc("POST /register", s.register)
	return mux
}

func (s *server) index(w http.ResponseWriter, r *http.Request) {
	st := s.currentStatus()
	s.render(w, r, http.StatusOK, pageData{Status: &st})
}

func (s *server) apiStatus(w http.ResponseWriter, _ *http.Request) {
	writeJSON(w, s.currentStatus())
}

// ---------------------------------------------------------------- activity

// activityRow: one player-visible battle.net account on /activity (a private
// realm's roster: last login and total playtime across all its game accounts).
type activityRow struct {
	Email      string  `json:"email"`
	BattleTag  string  `json:"battle_tag,omitempty"`
	Online     bool    `json:"online"`
	LastLogin  string  `json:"last_login"`     // empty = never logged in
	PlaytimeH  float64 `json:"playtime_hours"` // summed characters.totaltime
	Characters int     `json:"characters"`
}

func accountsActivity(pool *sql.DB) []activityRow {
	rows, err := pool.QueryContext(context.Background(),
		// totaltime is stored in SECONDS (TrinityCore) — report hours
		`SELECT b.email, b.battle_tag, b.online,
		        b.last_login,
		        IFNULL(SUM(c.totaltime), 0) / 3600,
		        COUNT(c.guid)
		 FROM auth.battlenet_accounts b
		 LEFT JOIN auth.account a ON a.battlenet_account = b.id
		 LEFT JOIN characters.characters c ON c.account = a.id
		 WHERE b.email NOT LIKE 'PBV2%'
		 GROUP BY b.id
		 ORDER BY b.online DESC, b.last_login IS NULL, b.last_login DESC, b.email`)
	if err != nil {
		slog.Warn("activity query failed", "err", err)
		return nil
	}
	defer rows.Close()
	var out []activityRow
	for rows.Next() {
		var r activityRow
		var tag, lastLogin sql.NullString
		if err := rows.Scan(&r.Email, &tag, &r.Online, &lastLogin, &r.PlaytimeH, &r.Characters); err != nil {
			slog.Warn("activity scan failed", "err", err)
			return nil
		}
		r.BattleTag = tag.String
		r.LastLogin = lastLogin.String
		out = append(out, r)
	}
	return out
}

// players renders the roster page (/players): every battle.net account with
// its characters. HTML only — scripts use /api/activity.
func (s *server) players(w http.ResponseWriter, r *http.Request) {
	var rows []activityRow
	if s.pool != nil {
		rows = accountsActivity(s.pool)
	}
	s.renderTemplate(w, r, http.StatusOK, "players.html", pageData{Activity: rows})
}

// apiActivity is the JSON variant of the roster for scripts.
func (s *server) apiActivity(w http.ResponseWriter, _ *http.Request) {
	if s.pool == nil {
		writeJSONErr(w, http.StatusServiceUnavailable, "database unavailable")
		return
	}
	rows := accountsActivity(s.pool)
	if rows == nil {
		rows = []activityRow{}
	}
	writeJSON(w, rows)
}

func (s *server) currentStatus() status {
	st := status{Online: s.cfg.worldOnline()}
	if s.pool != nil {
		if n, ok := playersOnline(s.pool); ok {
			st.Players = &n
		}
	}
	return st
}

func (s *server) healthz(w http.ResponseWriter, _ *http.Request) {
	writeJSON(w, map[string]bool{"ok": true})
}

func (s *server) caCert(w http.ResponseWriter, r *http.Request) {
	if _, err := os.Stat(s.cfg.caCert); err != nil {
		writeJSONErr(w, http.StatusNotFound, "no CA certificate")
		return
	}
	w.Header().Set("Content-Type", "application/x-x509-ca-cert")
	w.Header().Set("Content-Disposition", `attachment; filename="forever_root_ca.crt"`)
	http.ServeFile(w, r, s.cfg.caCert)
}

func (s *server) download(w http.ResponseWriter, r *http.Request) {
	platform := r.PathValue("platform")
	if suffixesFor(platform) == nil {
		writeJSONErr(w, http.StatusNotFound, "unknown platform")
		return
	}
	// 1. direct URL override
	if u := s.cfg.launcherURLs[platform]; u != "" {
		http.Redirect(w, r, u, http.StatusFound)
		return
	}
	// 2. local file
	if name, file := s.cfg.localFile(platform); name != "" {
		w.Header().Set("Content-Type", "application/octet-stream")
		w.Header().Set("Content-Disposition", `attachment; filename="`+name+`"`)
		http.ServeFile(w, r, file)
		return
	}
	// 3. latest GitHub release asset
	if s.cfg.launcherRepo != "" {
		if asset, ok := s.rel.get(s.cfg.launcherRepo, s.cfg.githubToken, platform); ok {
			if loc, ok := githubRedirect(r.Context(), asset, s.cfg.githubToken); ok {
				http.Redirect(w, r, loc, http.StatusFound)
				return
			}
		}
	}
	writeJSONErr(w, http.StatusNotFound, "launcher not available yet")
}

// githubRedirect follows the API asset URL to the signed download link the
// browser is sent to (GitHub answers with a 30x + Location).
func githubRedirect(ctx context.Context, asset releaseAsset, token string) (string, bool) {
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, asset.URL, nil)
	if err != nil {
		return "", false
	}
	req.Header.Set("Accept", "application/octet-stream")
	if token != "" {
		req.Header.Set("Authorization", "Bearer "+token)
	}
	client := &http.Client{Timeout: 10 * time.Second, CheckRedirect: func(*http.Request, []*http.Request) error {
		return http.ErrUseLastResponse
	}}
	resp, err := client.Do(req)
	if err != nil {
		slog.Warn("download redirect failed", "asset", asset.Name, "err", err)
		return "", false
	}
	defer resp.Body.Close()
	if loc := resp.Header.Get("Location"); loc != "" &&
		(resp.StatusCode == 301 || resp.StatusCode == 302 || resp.StatusCode == 303 || resp.StatusCode == 307) {
		return loc, true
	}
	slog.Warn("download redirect not usable", "status", resp.StatusCode, "asset", asset.Name)
	return "", false
}

type pageData struct {
	Lang         string
	Languages    [][2]string
	JSTexts      map[string]string
	ServerName   string
	GameVersion  string
	HasCA        bool
	AssetVersion string
	Downloads    []downloadItem
	Status       *status
	Created      string
	Error        string
	FormEmail    string
	Activity     []activityRow
}

type downloadItem struct {
	ID        string
	Name      string
	Available bool
}

func (s *server) downloads() []downloadItem {
	var out []downloadItem
	for _, p := range platforms {
		available := s.cfg.launcherURLs[p.id] != ""
		if !available {
			if name, _ := s.cfg.localFile(p.id); name != "" {
				available = true
			}
		}
		if !available && s.cfg.launcherRepo != "" {
			if _, ok := s.rel.get(s.cfg.launcherRepo, s.cfg.githubToken, p.id); ok {
				available = true
			}
		}
		out = append(out, downloadItem{ID: p.id, Name: p.name, Available: available})
	}
	return out
}

func (s *server) render(w http.ResponseWriter, r *http.Request, code int, d pageData) {
	s.renderTemplate(w, r, code, "index.html", d)
}

func (s *server) renderTemplate(w http.ResponseWriter, r *http.Request, code int, tmplName string, d pageData) {
	d.Lang = pickLanguage(r)
	d.Languages = languages
	d.JSTexts = jsTexts(d.Lang)
	d.ServerName = s.cfg.serverName
	d.GameVersion = s.cfg.gameVersion
	_, err := os.Stat(s.cfg.caCert)
	d.HasCA = err == nil
	d.AssetVersion = assetVersion
	d.Downloads = s.downloads()
	// Set-Cookie must be written before WriteHeader
	if lang := r.URL.Query().Get("lang"); lang != "" && texts[lang] != nil {
		http.SetCookie(w, &http.Cookie{
			Name:     "lang",
			Value:    lang,
			MaxAge:   365 * 24 * 3600,
			SameSite: http.SameSiteLaxMode,
			Path:     "/",
		})
	}
	w.Header().Set("Content-Type", "text/html; charset=utf-8")
	w.WriteHeader(code)
	if err := s.tmpl.ExecuteTemplate(w, tmplName, d); err != nil {
		slog.Error("render failed", "err", err)
	}
}

func (s *server) register(w http.ResponseWriter, r *http.Request) {
	if err := r.ParseForm(); err != nil {
		s.render(w, r, http.StatusBadRequest, pageData{Error: "err_email", FormEmail: r.FormValue("email")})
		return
	}
	email := strings.TrimSpace(r.FormValue("email"))
	form := pageData{FormEmail: email}

	fail := func(msg string, code int) {
		form.Error = msg
		s.render(w, r, code, form)
	}

	if r.FormValue("website") != "" { // honeypot field, invisible to humans
		fail("err_refused", http.StatusBadRequest)
		return
	}
	if !emailRe.MatchString(email) || len(email) > 320 {
		fail("err_email", http.StatusBadRequest)
		return
	}
	password := r.FormValue("password")
	if !passwordRe.MatchString(password) {
		fail("err_password", http.StatusBadRequest)
		return
	}
	if password != r.FormValue("confirm") {
		fail("err_mismatch", http.StatusBadRequest)
		return
	}
	ip := clientIP(r)
	if s.rl.limited(ip) {
		fail("err_rate", http.StatusTooManyRequests)
		return
	}

	result, err := soapCommand(s.cfg.soapURL, s.cfg.soapUser, s.cfg.soapPassword,
		"bnetaccount create "+email+" "+password)
	if err != nil {
		msg := err.Error()
		slog.Warn("signup failed", "email", email, "ip", ip, "err", msg)
		if strings.Contains(strings.ToLower(msg), "already exist") {
			fail("err_exists", http.StatusConflict)
			return
		}
		fail("err_server", http.StatusServiceUnavailable)
		return
	}
	if !strings.Contains(strings.ToLower(result), "created") {
		slog.Warn("signup: unexpected answer", "email", email, "result", result)
		fail("err_server", http.StatusServiceUnavailable)
		return
	}

	s.rl.record(ip)
	slog.Info("account created", "email", email, "ip", ip)
	form.Created = email
	s.render(w, r, http.StatusOK, form)
}

// clientIP takes the real client address from X-Forwarded-For (the gateway
// appends it at the end), else the socket peer.
func clientIP(r *http.Request) string {
	if fwd := r.Header.Get("X-Forwarded-For"); fwd != "" {
		parts := strings.Split(fwd, ",")
		return strings.TrimSpace(parts[len(parts)-1])
	}
	host, _, err := net.SplitHostPort(r.RemoteAddr)
	if err != nil {
		return r.RemoteAddr
	}
	return host
}

// ---------------------------------------------------------------- main

func main() {
	listen := flag.String("addr", "", "listen address (overrides LISTEN env)")
	flag.Parse()

	cfg := loadConfig()
	if *listen != "" {
		cfg.listen = *listen
	}
	if cfg.dbPassword == "" || cfg.soapPassword == "" {
		slog.Error("DB_PASSWORD and SOAP_PASSWORD are required")
		os.Exit(1)
	}

	// The pool is opened lazily-retried in the background; sql.Open itself
	// does not connect, so this never blocks startup.
	pool, _ := openDB(cfg)

	srv, err := newServer(cfg, pool)
	if err != nil {
		slog.Error("template setup failed", "err", err)
		os.Exit(1)
	}

	// bootstrap: wait for the auth database, then create/refresh the SOAP admin
	go func() {
		conn := pool
		for {
			if conn == nil {
				var err error
				conn, err = openDB(cfg)
				if err != nil {
					slog.Info("waiting for the auth database", "err", err)
					time.Sleep(10 * time.Second)
					continue
				}
				srv.pool = conn
			}
			if err := ensureSOAPAdmin(conn, cfg.soapUser, cfg.soapPassword); err != nil {
				slog.Warn("SOAP admin setup failed, retrying", "err", err)
				conn.Close()
				srv.pool = nil
				conn = nil
				time.Sleep(10 * time.Second)
				continue
			}
			slog.Info("SOAP admin account ready", "user", cfg.soapUser)
			return
		}
	}()

	httpSrv := &http.Server{
		Addr:              cfg.listen,
		Handler:           srv.routes(),
		ReadHeaderTimeout: 10 * time.Second,
	}
	go func() {
		slog.Info("forever-web serving", "addr", cfg.listen)
		if err := httpSrv.ListenAndServe(); err != nil && !errors.Is(err, http.ErrServerClosed) {
			slog.Error("listen failed", "err", err)
			os.Exit(1)
		}
	}()

	stop := make(chan os.Signal, 1)
	signal.Notify(stop, os.Interrupt, syscall.SIGTERM)
	<-stop
	slog.Info("shutting down")
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	_ = httpSrv.Shutdown(ctx)
}
