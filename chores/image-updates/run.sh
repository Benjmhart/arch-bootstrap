#!/usr/bin/env python3
"""image-updates -- weekly on micro: each image in infra/nomad/jobs/*.nomad.hcl against its registry's tags (Docker Hub,
GHCR, Codeberg, anonymously). A newer release of the same flavour (v-prefix, as many version numbers, the same suffix: -alpine
stays -alpine; no latest, rc or beta) is written to ~/.local/state/image-updates.md with its release notes and whether
they mention a security fix. fleet 39, Ben 2026-12-10 ("Image updates"). Never commits: the fpush pre-flight prints
"image updates available: N", and an agent applies a bump through arch-bootstrap-dev and fpush.
--bump (fleet 78, Ben 2026-12-11): also write each newer tag into the job files, for that agent to read the notes and
commit; the jobs' update{auto_revert} rolls back an image that won't stay up."""
import glob, json, os, re, sys, time, urllib.request

JOBS = os.environ.get("IMAGE_UPDATES_JOBS") or os.path.join(os.path.dirname(os.path.realpath(__file__)), "../../infra/nomad/jobs")
REPORT = os.environ.get("IMAGE_UPDATES_REPORT") or os.path.expanduser("~/.local/state/image-updates.md")
VER = re.compile(r"^(v?)(\d+(?:\.\d+)*)(.*)$")
SECURITY = re.compile(r"\b(security|CVE-\d{4}-\d+|vulnerab\w*)", re.I)


def get(url, token=None):
    req = urllib.request.Request(url, headers={"User-Agent": "image-updates", **({"Authorization": f"Bearer {token}"} if token else {})})
    with urllib.request.urlopen(req, timeout=20) as r:
        return json.load(r), r.headers.get("Link", "")


def flavour(tag):
    m = VER.match(tag)
    if not m:   # latest, nightly: no version
        return None
    return (m.group(1), m.group(2).count("."), m.group(3)), tuple(int(x) for x in m.group(2).split("."))


def newest(cur, tags, major=False):
    """The newest tag of cur's flavour that is newer than cur, else None. Same suffix, so 1.2 never takes 1.3-rc1.
    major: stay within cur's major version (a database: a new major needs a dump and restore, not a bump)."""
    f = flavour(cur)
    if not f:
        return None
    best = None
    for t in tags:
        g = flavour(t)
        if g and g[0] == f[0] and g[1] > f[1] and (not major or g[1][0] == f[1][0]) and (best is None or g[1] > best[1]):
            best = (t, g[1])
    return best and best[0]


def split(ref):  # "ghcr.io/o/r:1.2" -> ("ghcr.io", "o/r", "1.2"); "python:3.13" -> ("docker.io", "library/python", ...)
    name, tag = ref.split("@")[0].rsplit(":", 1)   # a digest pin (tag@sha256:...) is checked by its tag
    host, _, path = name.partition("/")
    if "." not in host:
        host, path = "docker.io", name if "/" in name else "library/" + name
    return host, path, tag


def tags(host, path):
    if host == "docker.io":   # recent tags first; ponytail: one page of 100, a release older than that is not news
        return [t["name"] for t in get(f"https://hub.docker.com/v2/repositories/{path}/tags?page_size=100&ordering=last_updated")[0]["results"]]
    if host in TOKEN:
        tok = get(TOKEN[host].format(path=path))[0]["token"]
        out, url = [], f"https://{host}/v2/{path}/tags/list?n=1000"
        while url:
            body, link = get(url, tok)
            out += body.get("tags") or []
            m = re.search(r"<([^>]+)>;\s*rel=\"next\"", link)
            url = m and f"https://{host}" + m.group(1)
        return out
    raise ValueError(f"registry {host} not supported")


# Anonymous pull tokens; codeberg.org for Forgejo (fleet 92).
TOKEN = {"ghcr.io": "https://ghcr.io/token?scope=repository:{path}:pull",
         "codeberg.org": "https://codeberg.org/v2/token?scope=repository:{path}:pull&service=container_registry"}


def digest(host, path, tag):
    """The manifest digest the registry serves for tag (the multi-arch index where there is one)."""
    reg, auth = ("registry-1.docker.io", f"https://auth.docker.io/token?service=registry.docker.io&scope=repository:{path}:pull") \
        if host == "docker.io" else (host, TOKEN[host].format(path=path))
    req = urllib.request.Request(f"https://{reg}/v2/{path}/manifests/{tag}", method="HEAD", headers={
        "Authorization": f"Bearer {get(auth)[0]['token']}", "Accept": ", ".join(f"application/vnd.{t}+json" for t in (
            "oci.image.index.v1", "docker.distribution.manifest.list.v2", "oci.image.manifest.v1", "docker.distribution.manifest.v2"))})
    with urllib.request.urlopen(req, timeout=20) as r:
        return r.headers["Docker-Content-Digest"]


def notes(host, path, tag):
    """(link, security mention) from the GitHub release named like the tag, guessing the repo from the image path."""
    if path.startswith("library/"):
        return f"https://hub.docker.com/_/{path[8:]}", ""
    ver = VER.match(tag)
    for t in dict.fromkeys([tag, ver.group(1) + ver.group(2), "v" + ver.group(2), ver.group(2)]):
        try:
            r = get(f"https://api.github.com/repos/{path}/releases/tags/{t}")[0]
        except Exception:
            continue
        m = SECURITY.search(r.get("body") or "")
        return r["html_url"], m and r["body"][max(0, m.start() - 60):m.end() + 60].replace("\n", " ").strip()
    return (f"https://hub.docker.com/r/{path}/tags?name={tag}" if host == "docker.io" else f"https://github.com/{path}/pkgs/container/{path.split('/')[-1]}"), ""


def main():
    refs = {}
    for f in sorted(glob.glob(os.path.join(JOBS, "*.nomad.hcl"))):
        for ref in re.findall(r'^\s*image\s*=\s*"([^"]+)"', open(f).read(), re.M):
            refs.setdefault(ref, {})[os.path.basename(f)] = 1   # a dict keeps the order, once per file
    lines, errors = [], []
    for ref, files in refs.items():
        try:
            host, path, cur = split(ref)
            new = newest(cur, tags(host, path), major=path.rsplit("/", 1)[-1] in ("postgres", "mariadb", "mysql"))
            # a digest pin (tag@sha256:...) stays pinned: the new tag with its own digest (2026-12-13: was the old digest cut short)
            bumped = new and ref.split("@")[0][:-len(cur)] + new + ("@" + digest(host, path, new) if "@" in ref and "--bump" in sys.argv else "")
        except Exception as e:
            errors.append(f"- {ref}: not checked ({e})")
            continue
        if new:
            if "--bump" in sys.argv:
                for f in files:
                    p = os.path.join(JOBS, f)
                    text = open(p).read()   # read before open(p, "w") truncates it
                    open(p, "w").write(text.replace(f'"{ref}"', f'"{bumped}"'))
            link, sec = notes(host, path, new)
            lines.append(f"- {', '.join(files)}: {ref} -> {new}  notes: {link}" + (f"\n  SECURITY: ...{sec}..." if sec else ""))
    n = len(lines)
    os.makedirs(os.path.dirname(REPORT), exist_ok=True)
    with open(REPORT, "w") as out:
        out.write(f"# Image updates: {n} (checked {time.strftime('%Y-%m-%d %H:%M')} by chores/image-updates on {os.uname().nodename})\n\n"
                  "Newer release tags of the same flavour for infra/nomad/jobs. Apply a bump in arch-bootstrap-dev, push, fpush.\n\n"
                  + "\n".join(lines + errors) + "\n")
    print(f"{n} image update(s) of {len(refs)}" + (f", {len(errors)} not checked" if errors else "") + f": {REPORT}")
    return 1 if refs and len(errors) == len(refs) else 0


if __name__ == "__main__":
    sys.exit(main())
