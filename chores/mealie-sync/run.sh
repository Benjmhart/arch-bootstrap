#!/usr/bin/env -S python3 -I
# mealie-sync -- Saturdays where the Hermes VM lives (beast-arch): the week's Hermes meal-plan report into Mealie
# (orchestrator 2026-12-19, after Ben's Mealie first login; the meal-plan job is Ben's 12-18 decide d8e426e1).
# Pull, not push: beast-arch reads the report over the VM's ssh (as hermes-quiet does) and calls Mealie's API, which it
# already reaches (tag:svc 443). The VM keeps no tailnet or LAN access and never holds the Mealie token. Each dinner
# (the report's ```json block, schema.org Recipe objects; station-maintenance hermes-setup/mkskills.sh) becomes a
# recipe by Mealie's own JSON-LD import, then a dinner on the days after the run; the list becomes one shopping list.
# Token: ~/.config/mealie/token (0600, Ben's, from $OPS/beast-arch-mealie-token-*.sh). One report is imported once
# (state file); a report with no json block is an error (the skill changed, or the model ignored it).
import json, os, re, subprocess, sys, urllib.request, datetime

BASE = os.environ.get("MEALIE_URL", "https://mealie.tail3f0ec6.ts.net")
HOME = os.environ["HOME"]
TOKEN = os.path.join(HOME, ".config/mealie/token")
JOB = "263b8fbe2a1a"   # Hermes cron id of meal-plan
STATE = os.path.join(os.environ.get("XDG_STATE_HOME", HOME + "/.local/state"), "chores/mealie-sync.done")
SSH = ["ssh", "-F", HOME + "/.local/share/pve/ssh_config", "-o", "BatchMode=yes", "-o", "ConnectTimeout=10", "hermes"]


def api(method, path, body=None):
    req = urllib.request.Request(BASE + path, method=method, data=None if body is None else json.dumps(body).encode(),
                                 headers={"Authorization": "Bearer " + tok, "Content-Type": "application/json"})
    with urllib.request.urlopen(req, timeout=60) as r:
        return json.loads(r.read() or "null")


def block(text):
    """The report's last ```json fenced block, parsed."""
    found = re.findall(r"```json\s*\n(.*?)\n```", text, re.S)
    return json.loads(found[-1]) if found else None


if __name__ == "__main__":
    if not os.path.exists(TOKEN):
        print("no Mealie token yet (~/.config/mealie/token)"); sys.exit(0)
    tok = open(TOKEN).read().strip()
    src = sys.argv[1] if len(sys.argv) > 1 else None   # a local report file: rehearsal
    if src:
        name, text = os.path.basename(src), open(src).read()
    else:
        ls = subprocess.run(SSH + [f"ls -t ~/.hermes/cron/output/{JOB}/*.md | head -1"], capture_output=True, text=True, timeout=60)
        name = os.path.basename(ls.stdout.strip())
        if not name:
            print(f"no meal-plan report on the VM ({ls.stderr.strip()[:120]})"); sys.exit(1)
        done = open(STATE).read().split() if os.path.exists(STATE) else []
        if name in done:
            print(f"{name} already in Mealie"); sys.exit(0)
        text = subprocess.run(SSH + [f"cat ~/.hermes/cron/output/{JOB}/{name}"], capture_output=True, text=True,
                              timeout=60, check=True).stdout
    data = block(text)
    if not data or not data.get("recipes"):
        print(f"{name}: no json block with recipes"); sys.exit(1)
    run_day = datetime.date.fromisoformat(name[:10]) if re.match(r"\d{4}-\d\d-\d\d", name) else datetime.date.today()
    planned = 0
    for i, recipe in enumerate(data["recipes"]):
        slug = api("POST", "/api/recipes/create/html-or-json", {"data": json.dumps(recipe), "includeTags": False})
        rid = api("GET", f"/api/recipes/{slug}")["id"]
        day = run_day + datetime.timedelta(days=i + 1)
        api("POST", "/api/households/mealplans", {"date": day.isoformat(), "entryType": "dinner", "recipeId": rid})
        planned += 1
    items = [s for s in data.get("shopping", []) if isinstance(s, str) and s.strip()]
    if items:
        lst = api("POST", "/api/households/shopping/lists", {"name": f"Flyer sales, week of {run_day.isoformat()}"})
        api("POST", "/api/households/shopping/items/create-bulk",
            [{"shoppingListId": lst["id"], "note": s, "quantity": 0, "position": n} for n, s in enumerate(items)])
    if not src:
        os.makedirs(os.path.dirname(STATE), exist_ok=True)
        open(STATE, "a").write(name + "\n")
    print(f"{name}: {planned} dinners from {run_day + datetime.timedelta(days=1)}, {len(items)} shopping items in Mealie")
