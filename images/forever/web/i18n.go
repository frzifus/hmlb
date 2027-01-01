package main

import (
	"html"
	"html/template"
	"net/http"
	"strings"
)

// Website texts in English (default) and German. The language comes from
// ?lang= (remembered in a cookie), then the cookie, then the browser's
// Accept-Language, then English.

var languages = [][2]string{{"en", "EN"}, {"de", "DE"}}

const defaultLang = "en"

var texts = map[string]map[string]string{
	"en": {
		"html_title":        "{server} · WoW Forever",
		"meta_description":  "Create your account to play on {server}.",
		"nav_account":       "Account",
		"nav_play":          "Play",
		"nav_news":          "News",
		"status_unknown":    "Server status…",
		"status_online":     "Online",
		"status_offline":    "Offline",
		"players_one":       "{n} player",
		"players_many":      "{n} players",
		"pitch_label":       "Private server for friends",
		"pitch_title":       "Join the {server} realm",
		"pitch_text":        "World of Warcraft Forever {version}, with our launcher that sets everything up and logs you in automatically.",
		"download_launcher": "Download the launcher",
		"download_for":      "Download for {os}",
		"how_to_play":       "How to play",
		"created_title":     "Account created",
		"created_text":      "Log in to the launcher with <strong>{email}</strong> and your password.",
		"another_account":   "Create another account",
		"signup_title":      "Create an account",
		"signup_hint":       "Free, in a few seconds.",
		"email":             "E-mail address",
		"email_placeholder": "you@example.com",
		"password":          "Password",
		"password_rule":     "8 to 64 characters, no spaces or accents",
		"confirm":           "Confirm the password",
		"signup_button":     "Create my account",
		"signup_note":       "The e-mail is only your login, no message is ever sent.",
		"steps_label":       "In three steps",
		"step1_title":       "Install the game",
		"step1_text":        "World of Warcraft Forever <strong>{version}</strong> (beta) from Battle.net.",
		"step2_title":       "Download the launcher",
		"step2_text":        "It sets everything up: server address, certificate, automatic login.",
		"soon":              "soon",
		"step3_title":       "Play",
		"step3_text":        "Log in to the launcher with your account and click <strong>Play</strong>.",
		"mac_note":          "<strong>On Mac</strong>: the app is not signed by Apple. Drag it to <em>Applications</em>, then run this command once in the Terminal:",
		"copy":              "Copy",
		"copied":            "Copied",
		"news_label":        "The blog",
		"news1_tag":         "Server",
		"news1":             "Welcome to {server}, the server for friends",
		"news2_tag":         "Launcher",
		"news2":             "New launcher: automatic login, Linux, Windows and Mac",
		"news3_tag":         "Coming soon",
		"news3":             "The blog is coming: news will show up here and in the launcher",
		"footer":            "Unofficial private server · World of Warcraft is a trademark of Blizzard Entertainment.",
		"activity_label":    "Roster",
		"activity_title":    "Activity",
		"activity_hint":     "Players of our private realm.",
		"activity_account":  "Account",
		"activity_online":   "Online",
		"activity_last":     "Last login",
		"activity_playtime": "Play time",
		"activity_chars":    "Characters",
		"activity_never":    "never",
		"activity_hours":    "{n} h",
		"activity_empty":    "No accounts yet — be the first.",
		"players_title":     "Players · {server}",
		"players_meta":      "All players of the {server} realm.",
		"players_heading":   "Players",
		"nav_home":          "Home",
		"err_refused":       "Sign-up refused.",
		"err_email":         "Invalid e-mail address.",
		"err_password":      "The password must be 8 to 64 characters, with no spaces or accents.",
		"err_mismatch":      "The two passwords do not match.",
		"err_rate":          "Too many sign-ups from your address, try again in an hour.",
		"err_exists":        "An account already exists with this address.",
		"err_server":        "The server could not create the account, try again later.",
	},
	"de": {
		"html_title":        "{server} · WoW Forever",
		"meta_description":  "Erstelle dein Konto, um auf {server} zu spielen.",
		"nav_account":       "Konto",
		"nav_play":          "Spielen",
		"nav_news":          "Neuigkeiten",
		"status_unknown":    "Serverstatus…",
		"status_online":     "Online",
		"status_offline":    "Offline",
		"players_one":       "{n} Spieler",
		"players_many":      "{n} Spieler",
		"pitch_label":       "Privater Server für Freunde",
		"pitch_title":       "Betrete den Realm {server}",
		"pitch_text":        "World of Warcraft Forever {version}, mit unserem Launcher, der alles einrichtet und dich automatisch einloggt.",
		"download_launcher": "Launcher herunterladen",
		"download_for":      "Herunterladen für {os}",
		"how_to_play":       "So spielt ihr",
		"created_title":     "Konto erstellt",
		"created_text":      "Melde dich im Launcher mit <strong>{email}</strong> und deinem Passwort an.",
		"another_account":   "Weiteres Konto erstellen",
		"signup_title":      "Konto erstellen",
		"signup_hint":       "Kostenlos, in wenigen Sekunden.",
		"email":             "E-Mail-Adresse",
		"email_placeholder": "du@beispiel.de",
		"password":          "Passwort",
		"password_rule":     "8 bis 64 Zeichen, keine Leerzeichen oder Sonderzeichen jenseits von ASCII",
		"confirm":           "Passwort bestätigen",
		"signup_button":     "Konto erstellen",
		"signup_note":       "Die E-Mail ist nur dein Login, es wird nie eine Nachricht gesendet.",
		"steps_label":       "In drei Schritten",
		"step1_title":       "Spiel installieren",
		"step1_text":        "World of Warcraft Forever <strong>{version}</strong> (Beta) über Battle.net.",
		"step2_title":       "Launcher herunterladen",
		"step2_text":        "Er richtet alles ein: Serveradresse, Zertifikat, automatischer Login.",
		"soon":              "bald",
		"step3_title":       "Spielen",
		"step3_text":        "Melde dich im Launcher mit deinem Konto an und klicke auf <strong>Spielen</strong>.",
		"mac_note":          "<strong>Auf dem Mac</strong>: Die App ist nicht von Apple signiert. Ziehe sie in <em>Programme</em> und führe einmal diesen Befehl im Terminal aus:",
		"copy":              "Kopieren",
		"copied":            "Kopiert",
		"news_label":        "Der Blog",
		"news1_tag":         "Server",
		"news1":             "Willkommen auf {server}, dem Server für Freunde",
		"news2_tag":         "Launcher",
		"news2":             "Neuer Launcher: automatischer Login, Linux, Windows und Mac",
		"news3_tag":         "Demnächst",
		"news3":             "Der Blog kommt: Neuigkeiten erscheinen hier und im Launcher",
		"footer":            "Inoffizieler privater Server · World of Warcraft ist eine Marke von Blizzard Entertainment.",
		"activity_label":    "Spielerspiegel",
		"activity_title":    "Aktivität",
		"activity_hint":     "Spieler unseres privaten Realms.",
		"activity_account":  "Konto",
		"activity_online":   "Online",
		"activity_last":     "Letzter Login",
		"activity_playtime": "Spielzeit",
		"activity_chars":    "Charaktere",
		"activity_never":    "nie",
		"activity_hours":    "{n} Std.",
		"activity_empty":    "Noch keine Konten — sei der Erste.",
		"players_title":     "Spieler · {server}",
		"players_meta":      "Alle Spieler des Realms {server}.",
		"players_heading":   "Spieler",
		"nav_home":          "Startseite",

		"err_refused":  "Registrierung abgelehnt.",
		"err_email":    "Ungültige E-Mail-Adresse.",
		"err_password": "Das Passwort muss 8 bis 64 Zeichen lang sein, ohne Leerzeichen.",
		"err_mismatch": "Die beiden Passwörter stimmen nicht überein.",
		"err_rate":     "Zu viele Registrierungen von deiner Adresse, versuche es in einer Stunde wieder.",
		"err_exists":   "Mit dieser Adresse existiert bereits ein Konto.",
		"err_server":   "Der Server konnte das Konto nicht erstellen, versuche es später wieder.",
	},
}

// jsKeys: texts the page script needs.
var jsKeys = []string{
	"status_online", "status_offline", "players_one", "players_many", "download_for", "copy", "copied",
	"activity_title", "activity_hint", "activity_account", "activity_online",
	"activity_last", "activity_playtime", "activity_never", "activity_hours", "activity_empty",
}

func pickLanguage(r *http.Request) string {
	if code := r.URL.Query().Get("lang"); code != "" {
		if texts[code] != nil {
			return code
		}
	}
	if cookie, err := r.Cookie("lang"); err == nil && texts[cookie.Value] != nil {
		return cookie.Value
	}
	for _, part := range strings.Split(r.Header.Get("Accept-Language"), ",") {
		code := strings.TrimSpace(strings.SplitN(part, ";", 2)[0])
		if len(code) >= 2 {
			code = strings.ToLower(code[:2])
			if texts[code] != nil {
				return code
			}
		}
	}
	return defaultLang
}

// translator returns a func that fills {server}/{version}/{email}/{n}/{os}
// placeholders into a text. The value is HTML-escaped (same as Markup.format
// in the Python original: the texts hold markup, the values are user data).
// Single-value signature — Go templates cannot call variadic functions.
func translator(lang string) func(string, string) template.HTML {
	langTexts := texts[lang]
	return func(key, value string) template.HTML {
		tmpl := langTexts[key]
		if tmpl == "" {
			tmpl = texts[defaultLang][key]
		}
		// replace every {placeholder} with the escaped value — each text has
		// at most one placeholder, so a single value suffices
		return template.HTML(strings.NewReplacer(
			"{server}", html.EscapeString(value),
			"{version}", html.EscapeString(value),
			"{email}", html.EscapeString(value),
			"{n}", html.EscapeString(value),
			"{os}", html.EscapeString(value),
		).Replace(tmpl))
	}
}

func jsTexts(lang string) map[string]string {
	out := make(map[string]string, len(jsKeys))
	for _, k := range jsKeys {
		out[k] = texts[lang][k]
	}
	return out
}
