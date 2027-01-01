# Join Forever-Klimlive

Server: `battlenet.klimlive.de` — Accounts & downloads: <https://forever.klimlive.de>

Download from the site first: **`ca.pem`** (server certificate) and **`forever-launcher-win-x64.exe`**.

## The one server-config table (needed in step "Add server" below)

| Field | Value |
|---|---|
| Name | `Forever-Klimlive` |
| Address | `battlenet.klimlive.de` (no port!) |
| Portal name | `trinity.actual.battle.net` |
| Public key | `02596F0D0C061A8B30745988FD72C59E29EC367FB0F341F28E0F08D037BAFC69` |
| Region group | `8` |

---

## 1. Windows

1. Install the **Battle.net launcher**, install **WoW Forever**.
   Check version: game folder → `_forever_/.build.info` → `1.60.1.71619`.
2. Download `forever-launcher-win-x64.exe` → move it into the game folder
   (`...\World of Warcraft\`).
3. Download `ca.pem` → double-click → *Install Certificate* → *Local Machine* →
   *Trusted Root Certification Authorities*.
4. Edit `C:\Windows\System32\drivers\etc\hosts` (Notepad **as Administrator**), add:
   ```
   127.0.0.1  trinity.actual.battle.net
   ```
5. Open the launcher → **Add…** → table above → **Add server** → **PLAY**.
6. Log in with an account from <https://forever.klimlive.de>. Done.

## 2. SteamOS / Steam (native, Proton)

1. Steam → install the game (same client; version check as above).
   Note your prefix path: `~/.local/share/Steam/steamapps/compatdata/<APPID>/pfx`.
2. Download `forever-launcher-win-x64.exe` into the game folder.
3. Trust CA system-wide:
   ```sh
   sudo cp ca.pem /etc/pki/ca-trust/source/anchors/forever-ca.crt
   sudo update-ca-trust
   ```
   …and inside the Proton prefix (game's own TLS store):
   ```sh
   WINEPREFIX="<pfx path>" wine reg import ca-steam.reg    # ca.reg from the site
   ```
4. Hosts line:
   ```sh
   echo '127.0.0.1 trinity.actual.battle.net' | sudo tee -a /etc/hosts
   ```
5. Launch via the launcher exe (add to Steam as a non-Steam game with the same Proton
   runtime as the game), **Add…** → table → **PLAY** → log in.

## 3. Steam Flatpak (Bazzite/Fedora like the admin)

The Steam sandbox blocks the launcher's own certificate & hosts automation — all of
steps 3–4 are manual, once.

1. Game + launcher folder: `~/.var/app/com.valvesoftware.Steam/.local/share/Steam/
   steamapps/compatdata/<APPID>/pfx/drive_c/Program Files (x86)/World of Warcraft/`.
   Put the launcher exe there.
2. Hosts line (**host** system, not in the sandbox):
   ```sh
   echo '127.0.0.1 trinity.actual.battle.net' | sudo tee -a /etc/hosts
   ```
3. Trust CA system-wide (same as §2.3 above).
4. Trust CA inside the Proton prefix — must run against the **live** wineserver:
   ```sh
   # with the game folder visible in the container:
   flatpak run --command=bash com.valvesoftware.Steam
   wine reg import 'C:\tmp_ca\ca.reg'        # ca.reg copied to the prefix C:\tmp_ca\
   ```
   If the window trick fails, use the admin's script:
   `clusters/homelab/apps/forever/scripts/import-ca-into-prefix.sh`.
5. Launch the launcher from Steam like the game. **Add…** → table → **PLAY** → log in.

---

## Troubleshooting

| Symptom | Fix |
|---|---|
| Error `BLZ51914003` / "connection interrupted" | hosts line missing/wrong, or `ca.pem` not trusted (system **and** Proton prefix) |
| Launcher says "no connection" | only its own probe — ignore it; the game may still connect |
| Cert warning `trinity.actual.battle.net` | CA not trusted in the *prefix* (Flatpak/Proton only) |
| TLS OK, instant disconnect | launcher must run *before* the game; fully restart both |
