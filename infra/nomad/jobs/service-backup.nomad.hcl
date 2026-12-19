# service-backup (fleet 77, Ben 2026-12-10 "1, 2, 4, go"): nightly copies of the hosted services' data volumes into
# media-center's ~/service-backups, which micro's restic backup of media-center's $HOME (chores/backup) carries to Drive.
# One <volume>-<YYYYmmdd-HHMM, UTC>.tar.gz per volume, mode 600, owned by ben; KEEP_DAYS days kept here (restic keeps history).
# SQLite files are copied with SQLite's online backup API (consistent while the app runs); everything else as files.
# Not the ts-* volumes: tailscale node keys are credentials (chores/backup/excludes: reissued, never restored).
# Restore one: tar -xzf ~/service-backups/<vol>-<stamp>.tar.gz -C /tmp/x (contents under <vol>/), stop the job, copy
# into the docker volume (docker run --rm -v <vol>:/dst -v /tmp/x/<vol>:/src:ro alpine cp -a /src/. /dst/), start it.
locals {
  backup_py = <<-PY
    import os, shutil, sqlite3, sys, tarfile, tempfile, time
    src, out, keep = os.environ.get("SRC", "/src"), os.environ.get("OUT", "/out"), int(os.environ.get("KEEP_DAYS", "7"))
    uid, gid = (int(x) for x in os.environ.get("OWNER", "1000:1000").split(":"))
    stamp, failed = time.strftime("%Y%m%d-%H%M"), 0
    os.umask(0o077)
    for vol in sorted(os.listdir(src)):
        try:
            if vol.endswith("-dumps"):  # the jobs' hourly pg_dump sidecars: a stalled one must not ship old dumps quietly
                for f in os.listdir(os.path.join(src, vol)):
                    age = (time.time() - os.path.getmtime(os.path.join(src, vol, f))) / 3600
                    if f.endswith(".dump") and age > 2:
                        raise RuntimeError(f"{f} is {age:.0f} h old: its pg-dump task is stuck (no copy made, fleet-health flags it)")
            with tempfile.TemporaryDirectory() as tmp:  # not in out: a killed run leaves nothing there
                dst = os.path.join(tmp, vol)
                shutil.copytree(os.path.join(src, vol), dst, symlinks=True,
                                ignore=shutil.ignore_patterns("*-wal", "*-shm", "*-journal"))
                dbs = 0
                for root, _, files in os.walk(dst):
                    for f in files:
                        p = os.path.join(root, f)
                        with open(p, "rb") as fh:
                            if fh.read(16) != b"SQLite format 3\0":
                                continue
                        os.remove(p)  # the plain copy may be torn: replace it with an online backup
                        live = sqlite3.connect(os.path.join(src, vol, os.path.relpath(p, dst)))
                        copy = sqlite3.connect(p)
                        live.backup(copy)
                        ok = copy.execute("pragma integrity_check").fetchone()[0]
                        copy.close(); live.close()
                        if ok != "ok":
                            raise RuntimeError(f"{p}: integrity_check {ok}")
                        dbs += 1
                name = os.path.join(out, f"{vol}-{stamp}.tar.gz")
                with open(name + ".part", "wb") as fh:
                    os.fchown(fh.fileno(), uid, gid)  # first, so even a torn .part is ben's (restic reads as ben)
                    with tarfile.open(fileobj=fh, mode="w:gz") as t:
                        t.add(dst, arcname=vol)
                os.rename(name + ".part", name)
                print(f"ok    {vol}: {os.path.basename(name)} ({os.path.getsize(name)} B, {dbs} sqlite)")
        except Exception as e:
            print(f"FAIL  {vol}: {e}"); failed = 1
    cut = time.time() - keep * 86400
    for f in os.listdir(out):
        p = os.path.join(out, f)
        if f.endswith((".tar.gz", ".part")) and os.path.getmtime(p) < cut:
            os.remove(p); print(f"old   {f} removed")
    sys.exit(failed)
  PY
}
job "service-backup" {
  datacenters = ["home"]
  type        = "batch"
  periodic {
    crons            = ["15 23 * * *"] # before micro's backup (chore-backup.timer: daily, up to 1 h after midnight)
    time_zone        = "America/Toronto"
    prohibit_overlap = true
  }
  group "backup" {
    constraint {
      attribute = "${node.unique.name}"
      value     = "media-center"
    }
    restart {
      attempts = 0
    }
    reschedule {
      attempts  = 0
      unlimited = false
    }
    task "backup" {
      driver = "docker"
      config {
        image   = "python:3.15-alpine"
        command = "python3"
        args    = ["-I", "/local/backup.py"]
        mount {
          type   = "volume"
          source = "actual"
          target = "/src/actual"
        }
        mount {
          type   = "volume"
          source = "uptime-kuma"
          target = "/src/uptime-kuma"
        }
        mount {
          type   = "volume"
          source = "beszel-data"
          target = "/src/beszel-data"
        }
        mount {
          type   = "volume"
          source = "cal-dumps" # cal's hourly pg_dump (the job "cal"), not its raw Postgres files
          target = "/src/cal-dumps"
        }
        mount {
          type   = "volume"
          source = "umami-dumps" # umami's hourly pg_dump (the job "umami")
          target = "/src/umami-dumps"
        }
        mount {
          type   = "volume"
          source = "hindsight-dumps" # hindsight's hourly pg_dump (the job "hindsight")
          target = "/src/hindsight-dumps"
        }
        mount {
          type   = "volume"
          source = "audiobookshelf-config"
          target = "/src/audiobookshelf-config"
        }
        mount {
          type   = "volume"
          source = "grocy"
          target = "/src/grocy"
        }
        mount {
          type   = "volume"
          source = "navidrome-data"
          target = "/src/navidrome-data"
        }
        mount {
          type   = "volume"
          source = "forgejo-data" # repos + SQLite (the job "forgejo")
          target = "/src/forgejo-data"
        }
        mount {
          type   = "volume"
          source = "forgejo-config" # app.ini with its secret keys
          target = "/src/forgejo-config"
        }
        volumes      = ["/home/ben/service-backups:/out"] # docker creates it if missing
        security_opt = ["no-new-privileges"]
      }
      env {
        KEEP_DAYS = "7"
        OWNER     = "1000:1000"
      }
      template {
        destination = "local/backup.py"
        data        = local.backup_py
      }
      resources {
        cpu    = 200
        memory = 256
      }
    }
  }
  group "surfboard" { # the volumes that live on surfboard (changedetection); micro's chores/backup pulls ~/service-backups
    constraint {
      attribute = "${node.unique.name}"
      value     = "surfboard"
    }
    restart {
      attempts = 0
    }
    reschedule {
      attempts  = 0
      unlimited = false
    }
    task "backup" {
      driver = "docker"
      config {
        image   = "python:3.15-alpine"
        command = "python3"
        args    = ["-I", "/local/backup.py"]
        mount {
          type   = "volume"
          source = "changedetection"
          target = "/src/changedetection"
        }
        volumes      = ["/home/ben/service-backups:/out"] # docker creates it if missing
        security_opt = ["no-new-privileges"]
      }
      env {
        KEEP_DAYS = "7"
        OWNER     = "1000:1000"
      }
      template {
        destination = "local/backup.py"
        data        = local.backup_py
      }
      resources {
        cpu    = 200
        memory = 256
      }
    }
  }
  group "beast-arch" { # the volumes that live on beast-arch (mealie, ghostfolio, monica, algo-buying: media-center had no memory for
    # them, Ben 2026-12-18); micro's chores/backup carries beast-arch's $HOME, ~/service-backups with it
    constraint {
      attribute = "${node.unique.name}"
      value     = "beast-arch"
    }
    restart {
      attempts = 0
    }
    reschedule {
      attempts  = 0
      unlimited = false
    }
    task "backup" {
      driver = "docker"
      config {
        image   = "python:3.15-alpine"
        command = "python3"
        args    = ["-I", "/local/backup.py"]
        mount {
          type   = "volume"
          source = "mealie-data" # SQLite + recipe pictures (the job "mealie")
          target = "/src/mealie-data"
        }
        mount {
          type   = "volume"
          source = "ghostfolio-dumps" # ghostfolio's hourly pg_dump (the job "ghostfolio")
          target = "/src/ghostfolio-dumps"
        }
        mount {
          type   = "volume"
          source = "ghostfolio-secrets" # its ACCESS_TOKEN_SALT: lost, Ben's login stops working
          target = "/src/ghostfolio-secrets"
        }
        mount {
          type   = "volume"
          source = "monica-dumps" # monica's hourly mariadb-dump (the job "monica")
          target = "/src/monica-dumps"
        }
        mount {
          type   = "volume"
          source = "monica-storage" # uploaded photos and documents
          target = "/src/monica-storage"
        }
        mount {
          type   = "volume"
          source = "monica-secrets" # APP_KEY: decrypts what Monica encrypted
          target = "/src/monica-secrets"
        }
        mount {
          type   = "volume"
          source = "algo-buying" # SQLite price snapshots (the job "algo-buying")
          target = "/src/algo-buying"
        }
        volumes      = ["/home/ben/service-backups:/out"] # docker creates it if missing
        security_opt = ["no-new-privileges"]
      }
      env {
        KEEP_DAYS = "7"
        OWNER     = "1000:1000"
      }
      template {
        destination = "local/backup.py"
        data        = local.backup_py
      }
      resources {
        cpu    = 200
        memory = 256
      }
    }
  }
}
