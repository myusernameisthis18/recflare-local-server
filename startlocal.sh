#!/usr/bin/env bash
# RecFlare im Heimnetz: installiert, richtet ein und startet alles.
# Benutzung:  bash ~/Downloads/start.sh      (ohne sudo davor)
set -euo pipefail
DIR="$HOME/recflare/server"
MODEL="gemma3:4b"      # Ollama-Modell fuer Roomie
die() { echo; echo "FEHLER: $*" >&2; exit 1; }
[ "$(id -u)" != 0 ] || die "Bitte ohne sudo starten."

IP=$(hostname -I | awk '{print $1}')
[ -n "$IP" ] || die "Kein Netzwerk."
case "$IP" in 10.0.2.*) die "VM steht auf NAT. In VirtualBox auf 'Netzwerkbruecke' stellen." ;; esac
sudo -v

echo "== Programme pruefen"
sudo apt-get update -qq
sudo apt-get install -y -qq git curl jq unzip python3 gpg apt-transport-https >/dev/null
if ! command -v node >/dev/null || [ "$(node -p 'process.versions.node.split(".")[0]')" -lt 22 ]; then
    sudo apt-get remove -y nodejs nodejs-doc libnode72 2>/dev/null || true
    curl -fsSL https://deb.nodesource.com/setup_22.x | sudo -E bash -
    sudo apt-get install -y nodejs
fi
command -v pnpm >/dev/null || sudo npm install -g pnpm@10.14.0
command -v bun  >/dev/null || sudo npm install -g bun
if ! command -v caddy >/dev/null; then
    curl -1sLf https://dl.cloudsmith.io/public/caddy/stable/gpg.key | sudo gpg --yes --dearmor -o /usr/share/keyrings/caddy-stable-archive-keyring.gpg
    curl -1sLf https://dl.cloudsmith.io/public/caddy/stable/debian.deb.txt | sudo tee /etc/apt/sources.list.d/caddy-stable.list >/dev/null
    sudo apt-get update -qq
    sudo apt-get install -y caddy
fi
caddy list-modules | grep -q dns.providers.duckdns || sudo caddy add-package github.com/caddy-dns/duckdns

echo "== RecFlare holen"
[ -d "$DIR/.git" ] || git clone https://github.com/recflare/server "$DIR"
cd "$DIR"
mkdir -p selfhost
cat > selfhost/selfhost.py <<'SELFHOST_PY'
#!/usr/bin/env python3
"""RecFlare lokal ohne Cloudflare-Konto starten (wrangler/workerd im Local-Mode).

Im Repo-Wurzelordner ausfuehren:
  python3 selfhost/selfhost.py setup   # Configs, Secrets, Datenbank
  python3 selfhost/selfhost.py run     # Server starten (Port 8787)
Einstellungen: selfhost/selfhost.env
"""
import base64, json, os, re, secrets, shutil, subprocess, sys
from pathlib import Path

ROOT = Path.cwd()
HERE = Path(__file__).resolve().parent
STATE = ROOT / ".selfhost-state"          # Datenbank + Uploads: DAS sichern!
CFG = "wrangler.selfhost.jsonc"
PORT = "8787"
FILE_PORT = 8788   # liefert die static/-Ordner an die Worker

def jsonc(path):
    s = path.read_text()
    s = re.sub(r'("(?:\\.|[^"\\])*")|//[^\n]*|/\*.*?\*/', lambda m: m[1] or "", s, flags=re.S)
    s = re.sub(r'("(?:\\.|[^"\\])*")|,(?=\s*[}\]])', lambda m: m[1] or "", s)
    return json.loads(s)

def settings():
    f = HERE / "selfhost.env"
    if not f.exists():
        sys.exit(f"{f} fehlt")
    out = {}
    extra = HERE / "ollama.env"   # OLLAMA
    for line in (f.read_text() + "\n" + (extra.read_text() if extra.exists() else "")).splitlines():
        line = line.strip()
        if line and not line.startswith("#") and "=" in line:
            k, v = line.split("=", 1)
            out[k.strip()] = v.strip().strip("'\"")
    if not out.get("DOMAIN"):
        sys.exit("DOMAIN in selfhost.env setzen")
    return out

def apps():
    return sorted(p.parent.name for p in (ROOT / "apps").glob("*/wrangler.jsonc")
                  if p.parent.name != "mono")

def wrangler():
    return str(ROOT / "apps" / "mono" / "node_modules" / ".bin" / "wrangler")

def sh(args, cwd, **kw):
    env = dict(os.environ, CI="true", WRANGLER_SEND_METRICS="false")
    return subprocess.run(args, cwd=cwd, env=env, **kw)

def asset_entry(app, main, assets):
    """Ersatz fuer das ASSETS-Binding: Dateien kommen vom lokalen Dateiserver."""
    first = json.dumps(assets.get("run_worker_first", False))
    spa = json.dumps(assets.get("not_found_handling") == "single-page-application")
    return f"""import handler from '{main}'

const base = 'http://127.0.0.1:{FILE_PORT}/{app}'
const workerFirst = {first}
const spa = {spa}

async function load(input, init) {{
	const req = new Request(input, init)
	const headers = {{}}
	for (const h of ['if-none-match', 'if-modified-since']) {{
		const v = req.headers.get(h)
		if (v) headers[h] = v
	}}
	const method = req.method === 'HEAD' ? 'HEAD' : 'GET'
	const res = await fetch(base + new URL(req.url).pathname, {{ method, headers }})
	if (res.status === 404 && spa) return fetch(base + '/index.html', {{ method }})
	return res
}}

const ASSETS = {{ fetch: load }}
const goesToWorker = (path) =>
	workerFirst === true ||
	(Array.isArray(workerFirst) &&
		workerFirst.some((p) => (p.endsWith('*') ? path.startsWith(p.slice(0, -1)) : path === p)))

export default {{
	async fetch(request, env, ctx) {{
		const path = new URL(request.url).pathname
		if ((request.method === 'GET' || request.method === 'HEAD') && !goesToWorker(path)) {{
			const res = await load(request)
			if (res.ok || res.status === 304) return res
		}}
		return handler.fetch(request, {{ ...env, ASSETS }}, ctx)
	}},
	scheduled(event, env, ctx) {{
		return handler.scheduled?.(event, {{ ...env, ASSETS }}, ctx)
	}},
}}
"""

def serve_files():
    import http.server, threading
    dirs = {}
    for a in apps():
        assets = jsonc(ROOT / "apps" / a / "wrangler.jsonc").get("assets")
        if assets:
            d = ROOT / "apps" / a
            dirs[a] = d / "dist" / "client" if a == "www" else d / assets["directory"]

    class Files(http.server.SimpleHTTPRequestHandler):
        def translate_path(self, path):
            app, _, rest = path.lstrip("/").partition("/")
            if app not in dirs:
                return "/nonexistent"
            self.directory = str(dirs[app])
            return super().translate_path("/" + rest)

        def send_head(self):
            p = self.translate_path(self.path)
            if os.path.isdir(p) and not os.path.isfile(os.path.join(p, "index.html")):
                self.send_error(404)   # keine Weiterleitung auf Ordnerlisten
                return None
            return super().send_head()

        def list_directory(self, path):
            self.send_error(404)

        def log_message(self, *args):
            pass

    server = http.server.ThreadingHTTPServer(("127.0.0.1", FILE_PORT), Files)
    threading.Thread(target=server.serve_forever, daemon=True).start()

def write_configs():
    env = settings()
    for a in apps():
        d = ROOT / "apps" / a
        c = jsonc(d / "wrangler.jsonc")
        c.pop("routes", None)
        v = c.setdefault("vars", {})
        hidden = {n for _, n in needed_secrets()}
        v.update({k: val for k, val in env.items() if val and k not in hidden})
        v["NAME"] = a
        if a != "www":
            # Lokales workerd lehnt Konstanten-Exporte im Einstiegsmodul ab:
            # deshalb nur Handler + Durable-Object-Klassen weiterreichen.
            main = "./" + c["main"].removeprefix("./").removesuffix(".ts")
            entry = f"import handler from '{main}'\nexport default handler\n"
            for b in c.get("durable_objects", {}).get("bindings", []):
                if not b.get("script_name"):
                    entry += f"export {{ {b['class_name']} }} from '{main}'\n"
            assets = c.pop("assets", None)
            if assets:
                entry = entry.replace("export default handler\n", "")
                entry = entry.replace(f"import handler from '{main}'\n", asset_entry(a, main, assets), 1)
            (d / "selfhost-entry.ts").write_text(entry)
            c["main"] = "selfhost-entry.ts"
        (d / CFG).write_text(json.dumps(c, indent=2))
    # Router: verteilt nach Subdomain auf die einzelnen Worker (Service Bindings).
    r = ROOT / "selfhost-router"
    r.mkdir(exist_ok=True)
    crons = {a.upper(): c for a in apps()
             if (c := jsonc(ROOT / "apps" / a / "wrangler.jsonc").get("triggers", {}).get("crons"))}
    names = {a: jsonc(ROOT / "apps" / a / "wrangler.jsonc")["name"] for a in apps()}
    (r / "router.js").write_text('''export default {
  fetch(request, env) {
    const url = new URL(request.url)
    let sub = url.hostname.split('.')[0]
    if (url.hostname === env.DOMAIN) sub = 'ns'
    if (sub === 'studiocdn') sub = 'cdn'
    const target = env[sub.toUpperCase()]
    if (!target || typeof target.fetch !== 'function') return new Response('unknown service', { status: 404 })
    return target.fetch(request)
  },
  async scheduled(event, env) {
    for (const [name, crons] of Object.entries(JSON.parse(env.CRONS))) {
      if (crons.includes(event.cron)) await env[name].scheduled({ cron: event.cron })
    }
  },
}
''')
    (r / CFG).write_text(json.dumps({
        "name": "router", "main": "router.js", "compatibility_date": "2026-06-16",
        "compatibility_flags": ["service_binding_extra_handlers"],
        "vars": {"DOMAIN": env["DOMAIN"], "CRONS": json.dumps(crons)},
        "triggers": {"crons": sorted({c for v in crons.values() for c in v})},
        "services": [{"binding": a.upper(), "service": n} for a, n in names.items()],
    }, indent=2))

def needed_secrets():
    found = set()
    for a in apps():
        for s in jsonc(ROOT / "apps" / a / "wrangler.jsonc").get("secrets_store_secrets", []):
            found.add((a, s["secret_name"]))
    return found

def link_state():
    # Admin-CLI und catalog-load nutzen apps/<x>/.wrangler/state -> dieselbe DB
    STATE.mkdir(exist_ok=True)
    for a in apps():
        link = ROOT / "apps" / a / ".wrangler" / "state"
        if link.is_symlink():
            continue
        if link.exists():
            shutil.move(str(link), f"{link}.alt")
        link.parent.mkdir(exist_ok=True)
        link.symlink_to(STATE)

def write_caddyfile():
    d = settings()["DOMAIN"]
    hosts = [d, f"ns.{d}", f"studiocdn.{d}"] + [f"{a}.{d}" for a in apps() if a != "ns"]
    (HERE / "Caddyfile").write_text(", ".join(hosts) + f""" {{
    # Wranglers Debug-API (voller Datenbankzugriff) niemals oeffentlich machen
    @intern path /cdn-cgi /cdn-cgi/*
    respond @intern 404
    reverse_proxy 127.0.0.1:{PORT} {{
        header_up CF-Connecting-IP {{remote_host}}
    }}
}}
""")

def setup():
    write_configs()
    link_state()
    write_caddyfile()
    env = settings()
    done = set()
    for a, name in sorted(needed_secrets()):
        if name in done:
            continue
        done.add(name)
        marker = STATE / f".secret-{name}"
        if marker.exists():
            continue
        if env.get(name):
            value = env[name]
        elif name in ("JWT_SECRET", "ROOMIE_KEY_ENCRYPTION_KEY"):
            value = base64.b64encode(secrets.token_bytes(32)).decode()
        else:
            value = "off"   # optionale Dienste bleiben aus
        p = sh([wrangler(), "secrets-store", "secret", "create", "local", "--name", name,
                "--scopes", "workers", "--persist-to", str(STATE), "-c", CFG],
               ROOT / "apps" / a, input=value + "\n", text=True, capture_output=True)
        if p.returncode:
            sys.exit(f"Secret {name} fehlgeschlagen:\n{p.stdout}{p.stderr}")
        STATE.mkdir(exist_ok=True)
        marker.touch()
        if name == "JWT_SECRET":
            key = STATE / "jwt_secret.txt"
            key.touch(mode=0o600)
            key.write_text(value + "\n")
        print("Secret angelegt:", name)
    # Migrationen; wiederholen, falls eine auf Tabellen eines anderen Workers wartet
    pending = [a for a in apps() if (ROOT / "apps" / a / "migrations").is_dir()]
    while pending:
        failed, errors = [], ""
        for a in pending:
            p = sh([wrangler(), "d1", "migrations", "apply", "recflare", "--local",
                    "--persist-to", str(STATE), "-c", CFG],
                   ROOT / "apps" / a, capture_output=True, text=True)
            if p.returncode:
                failed.append(a); errors = p.stdout[-2000:] + p.stderr[-2000:]
            else:
                print("Migriert:", a)
        if len(failed) == len(pending):
            sys.exit(f"Migration fehlgeschlagen: {failed}\n{errors}")
        pending = failed
    print("Baue Web-Panel ...")
    if sh(["pnpm", "run", "build"], ROOT / "apps" / "www").returncode:
        sys.exit("www-Build fehlgeschlagen")
    print("Setup fertig.")

def run():
    write_configs()
    link_state()
    write_caddyfile()
    import threading, time, urllib.parse, urllib.request
    args = [wrangler(), "dev", "-c", str(ROOT / "selfhost-router" / CFG)]
    for a in apps():
        d = ROOT / "apps" / a
        cfg = d / CFG
        if a == "www":   # Vite-Build liefert eine eigene Config
            built = list((d / "dist").glob("*/wrangler.json"))
            if built:
                c = json.loads(built[0].read_text())
                c.setdefault("vars", {}).update(jsonc(cfg)["vars"])
                cfg = built[0].parent / "wrangler.selfhost.json"
                c.pop("routes", None)
                assets = c.pop("assets", None)
                if assets:
                    (built[0].parent / "selfhost-entry.js").write_text(
                        asset_entry("www", "./index.js", assets))
                    c["main"] = "selfhost-entry.js"
                cfg.write_text(json.dumps(c))
        args += ["-c", str(cfg)]
    args += ["--ip", "127.0.0.1", "--port", PORT, "--persist-to", str(STATE),
             "--show-interactive-dev-session=false"]
    def cron():   # lokal feuert wrangler keine Crons von selbst
        opener = urllib.request.build_opener(urllib.request.ProxyHandler({}))
        tick = 0
        while True:
            time.sleep(300)
            tick += 1
            jobs = ["*/5 * * * *"]
            now = time.gmtime()
            if now.tm_hour >= 5 and tick:   # Tages-/Wochenjobs
                for expr, weekday in (("30 4 * * *", None), ("0 5 * * 1", 6)):
                    mark = STATE / f".cron-{expr.split()[1]}-{expr[-1] == '1'}"
                    day = time.strftime("%Y-%m-%d", now)
                    if (weekday is None or now.tm_wday == weekday) and (
                            not mark.exists() or mark.read_text() != day):
                        mark.write_text(day); jobs.append(expr)
            for job in jobs:
                try:
                    opener.open(f"http://127.0.0.1:{PORT}/cdn-cgi/local/scheduled?cron="
                                + urllib.parse.quote(job), timeout=60).read()
                except Exception as e:
                    print("Cron fehlgeschlagen:", job, e, flush=True)
    env = dict(os.environ, CI="true", WRANGLER_SEND_METRICS="false")
    serve_files()
    child = subprocess.Popen(args, env=env)
    threading.Thread(target=cron, daemon=True).start()
    try:
        sys.exit(child.wait())
    except KeyboardInterrupt:
        child.wait()

if __name__ == "__main__":
    {"setup": setup, "run": run}.get(sys.argv[1] if len(sys.argv) > 1 else "", lambda: sys.exit(__doc__))()
SELFHOST_PY

echo "== Anpassungen (RR+, Community Board, Roomie)"
python3 - "$DIR" <<'PATCH_PY'
import json, sys
from pathlib import Path
root = Path(sys.argv[1])
UNTIL = "Date.UTC(2028, 1, 22, 23, 59, 59)"   # RR+ fuer alle bis 22.02.2028

def patch(rel, marker, changes):
    p = root / rel
    s = p.read_text()
    if marker in s:
        return print("schon da:", rel)
    for old, new, count, skip in changes:
        if s.count(old) != count:
            return print("WARNUNG:", rel, "sieht anders aus, nicht geaendert:", old[:60])
        cut = 0
        for _ in range(skip):
            cut = s.index(old, cut) + len(old)
        s = s[:cut] + s[cut:].replace(old, new)
    p.write_text(s)
    print("angepasst:", rel)

patch("apps/auth/src/auth.app.ts", "2028, 1, 22", [
    ("roleAccount.hasPlus === true", f"Date.now() < {UNTIL} || roleAccount.hasPlus === true", 1, 0),
    ("roleAccount?.hasPlus === true", f"Date.now() < {UNTIL} || roleAccount?.hasPlus === true", 1, 0),
])
patch("apps/econ/src/econ.app.ts", "2028, 1, 22", [
    ("ExpirationDate: expires.toISOString(),",
     f"ExpirationDate: (now.getTime() < {UNTIL} ? new Date({UNTIL}) : expires).toISOString(),", 1, 0),
])

board = root / "apps/api/static/community-board.json"
data = json.loads(board.read_text())
data["CurrentAnnouncement"] = {"Message": "Welcome to RecWave", "MoreInfoUrl": "https://voxelvalt.de"}
board.write_text(json.dumps(data, indent=2) + "\n")
print("angepasst: community-board.json")

HELPER = """// OLLAMA: leitet die OpenAI-Anfrage an ein lokales Ollama um
function ollama(env: { OLLAMA_URL?: string; OLLAMA_MODEL?: string; OPENAI?: Fetcher }) {
\tconst base = env.OLLAMA_URL
\tif (!base) return env.OPENAI
\treturn {
\t\tfetch: (input: RequestInfo | URL, init?: RequestInit) => {
\t\t\tconst body = JSON.parse(String(init?.body))
\t\t\tbody.model = env.OLLAMA_MODEL
\t\t\tbody.max_tokens = body.max_completion_tokens
\t\t\tdelete body.max_completion_tokens
\t\t\treturn fetch(base + new URL(String(input)).pathname, {
\t\t\t\tmethod: 'POST',
\t\t\t\theaders: { 'content-type': 'application/json' },
\t\t\t\tbody: JSON.stringify(body),
\t\t\t\tsignal: AbortSignal.timeout(120_000),
\t\t\t})
\t\t},
\t}
}

const aiRefusal = """
KEY = "const apiKey = await openStoredKey(c, id)\n\t\t\tif (apiKey === null) {"
patch("apps/ai/src/ai.app.ts", "OLLAMA", [
    ("const aiRefusal = ", HELPER, 1, 0),
    ("if (!(await keyOnFile(c, id))) {\n\t\t\t\treturn c.json(aiRefusal(",
     "if (!c.env.OLLAMA_URL && !(await keyOnFile(c, id))) {\n\t\t\t\treturn c.json(aiRefusal(", 2, 0),
    # die erste Stelle ist die Sprach-Session: die bleibt bei OpenAI
    (KEY, "const apiKey = c.env.OLLAMA_URL ? 'ollama' : await openStoredKey(c, id)\n\t\t\tif (apiKey === null) {", 3, 1),
    ("await askModel(\n\t\t\t\tc.env.OPENAI,", "await askModel(\n\t\t\t\tollama(c.env),", 2, 0),
])
patch("apps/ai/src/context.ts", "OLLAMA", [
    ("OPENAI?: Fetcher\n", "OPENAI?: Fetcher\n\tOLLAMA_URL?: string\n\tOLLAMA_MODEL?: string\n", 1, 0),
])
PATCH_PY

echo "== Ollama"
command -v ollama >/dev/null || curl -fsSL https://ollama.com/install.sh | sh
sudo systemctl enable --now ollama 2>/dev/null || true
for _ in $(seq 30); do curl -fs http://127.0.0.1:11434/api/version >/dev/null && break; sleep 1; done
[ -f selfhost/ollama.env ] && MODEL=$(sed -n 's/^OLLAMA_MODEL=//p' selfhost/ollama.env)
ollama show "$MODEL" >/dev/null 2>&1 || ollama pull "$MODEL" || echo "WARNUNG: Modell $MODEL nicht geladen, Roomie antwortet noch nicht."
printf 'OLLAMA_URL=http://127.0.0.1:11434\nOLLAMA_MODEL=%s\n' "$MODEL" > selfhost/ollama.env

CONF=selfhost/start.conf
if [ ! -f "$CONF" ]; then
    echo; echo "== Einmalige Fragen"
    read -rp "DuckDNS-Name (ohne .duckdns.org): " NAME
    read -rp "DuckDNS-Token: " TOKEN
    read -rp "Tachyon-Port (Enter = keiner): " TPORT
    read -rp "Photon Realtime App-ID (Enter = spaeter): " PRT
    read -rp "Photon Voice App-ID (Enter = spaeter): " PVO
    read -rp "Photon Chat App-ID (Enter = spaeter): " PCH
    NAME=${NAME%.duckdns.org}
    (umask 077; printf 'NAME=%q\nTOKEN=%q\nTPORT=%q\nPRT=%q\nPVO=%q\nPCH=%q\n' \
        "$NAME" "$TOKEN" "$TPORT" "$PRT" "$PVO" "$PCH" > "$CONF")
fi
. "$CONF"

echo "== DuckDNS auf $IP setzen"
[ "$(curl -fsS "https://www.duckdns.org/update?domains=$NAME&token=$TOKEN&ip=$IP")" = OK ] \
    || die "DuckDNS lehnt Name/Token ab. Loesche $DIR/$CONF und starte neu."

cat > selfhost/selfhost.env <<CFG
DOMAIN=$NAME.duckdns.org
TACHYON_HOST_PORT=${TPORT:+$IP:$TPORT}
PHOTON_REALTIME_APP_ID=$PRT
PHOTON_VOICE_APP_ID=$PVO
PHOTON_CHAT_APP_ID=$PCH
PHOTON_REGION=eu
ROLLOUT_GAME_VERSIONS=off
CFG
(umask 077; cat > selfhost/Caddyfile.lokal <<CFG
$NAME.duckdns.org, *.$NAME.duckdns.org {
    tls {
        dns duckdns $TOKEN
        resolvers 8.8.8.8
    }
    @intern path /cdn-cgi /cdn-cgi/*
    respond @intern 404
    reverse_proxy 127.0.0.1:8787 {
        header_up CF-Connecting-IP {remote_host}
    }
}
CFG
)

if [ ! -f selfhost/.fertig ]; then
    echo "== Erste Einrichtung (dauert etwas)"
    pnpm install
    python3 selfhost/selfhost.py setup
    bun runx catalog load
    bun runx admin cai-load
    touch selfhost/.fertig
fi

echo "== Start"
for p in 8787 8788; do
    ! curl -s -o /dev/null --noproxy '*' "http://127.0.0.1:$p/" || die "Port $p belegt. Laeuft der Server noch? Dort erst Strg+C."
done
sudo systemctl disable --now caddy 2>/dev/null || true
sudo caddy stop 2>/dev/null || true
sudo caddy start --config selfhost/Caddyfile.lokal --adapter caddyfile
trap 'sudo caddy stop' EXIT
echo
echo "Nameserver fuers Spiel: https://ns.$NAME.duckdns.org"
echo "Beenden mit Strg+C."
echo
python3 selfhost/selfhost.py run
