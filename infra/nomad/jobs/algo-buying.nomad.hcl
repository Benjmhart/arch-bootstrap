# algo-buying (Ben 2026-12-18 via orchestrator: "host on media-center for now but long-term cloudflare will be the host";
# moved to beast-arch 2026-12-19, Ben: media-center's internet goes out through cryptostorm and the chains' Akamai answers
# that exit 403 on every page, so no refresh ever cached a price; beast-arch's home line gets 200s):
# grocery price search PWA + scrapers (github.com/Benjmhart/algo-buying, private), tailnet-only at
# https://prices.tail3f0ec6.ts.net (node "prices", tag:svc). No public route until the app has anonymous accounts.
# Code: the prestart task fetches the pinned commit REF over ssh with a READ-ONLY deploy key (Nomad var
# nomad/jobs/algo-buying deploy_key, written by micro; the repo's deploy key is titled "media-center nomad (read-only)").
# A new app version = bump REF here and fpush. Node runs src/server.ts directly (no npm deps), as uid 1000, read-only
# rootfs, no capabilities; binds 127.0.0.1 (the sidecar serves it). Its built-in 6-hourly scraper fetches the grocery
# chains' sites over HTTPS (outbound only).
# Data: docker volume algo-buying (SQLite: every price snapshot is kept on purpose); service-backup carries it.
job "algo-buying" {
  datacenters = ["home"]
  constraint {
    attribute = "${node.unique.name}"
    value     = "beast-arch"
  }
  update {
    health_check     = "task_states"
    min_healthy_time = "30s"
    healthy_deadline = "9m" # counts the image pull: cal's 308 MB took 4.5 min on media-center (fpush 2026-12-16 21:48 failed)
    auto_revert      = true
  }

  group "algo-buying" {
    restart {
      attempts = 3
      delay    = "30s"
    }
    task "fetch" {
      driver = "docker"
      lifecycle {
        hook = "prestart"
      }
      config {
        image      = "alpine/git:v2.54.1"
        entrypoint = ["/bin/sh", "-euc"]
        args = [<<-SH
          rm -rf /alloc/data/app && mkdir -p /alloc/data/app && cd /alloc/data/app
          git init -q && git fetch -q --depth 1 git@github.com:Benjmhart/algo-buying.git "$REF" && git checkout -q FETCH_HEAD
          rm -rf .git && chown 1000:1000 /data
        SH
        ]
        volumes       = ["algo-buying:/data"]
        volume_driver = "local"
        security_opt  = ["no-new-privileges"]
        pids_limit    = 128
      }
      env {
        REF             = "c869fd05ee0263f66d219faf785a60d8492a1649"
        GIT_SSH_COMMAND = "ssh -i /secrets/deploy_key -o IdentitiesOnly=yes -o UserKnownHostsFile=/local/known_hosts"
      }
      template {
        data        = "{{ with nomadVar \"nomad/jobs/algo-buying\" }}{{ .deploy_key }}{{ end }}\n"
        destination = "secrets/deploy_key"
        perms       = "0400"
      }
      template {
        data        = "github.com ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIOMqqnkVzrm0SdG6UOoqKLsabgH5C9okWi0dh2l9GKJl\n"
        destination = "local/known_hosts"
      }
      resources {
        cpu    = 200
        memory = 128
      }
    }
    task "algo-buying" {
      driver = "docker"
      user   = "1000:1000" # task level: the docker driver config has no user
      config {
        image           = "node:22.24.0-alpine"
        command         = "node"
        args            = ["--experimental-strip-types", "/alloc/data/app/src/server.ts"]
        work_dir        = "/alloc/data/app"
        volumes         = ["algo-buying:/data"]
        volume_driver   = "local"
        mount {
          type   = "tmpfs"
          target = "/tmp"
          tmpfs_options {
            size = 67108864
          }
        }
        readonly_rootfs = true
        cap_drop        = ["ALL"]
        security_opt    = ["no-new-privileges"]
        pids_limit      = 256
      }
      env {
        PORT    = "8787"
        DB_PATH = "/data/prices.sqlite"
      }
      resources {
        cpu    = 500
        memory = 512
      }
    }
    task "tailscale" {
      driver = "docker"
      lifecycle {
        hook    = "poststart"
        sidecar = true
      }
      config {
        image         = "tailscale/tailscale:v1.106.5"
        volumes       = ["ts-algo-buying:/var/lib/tailscale"]
        volume_driver = "local"
        network_mode  = "container:algo-buying-${NOMAD_ALLOC_ID}"
        security_opt  = ["no-new-privileges"]
      }
      env {
        TS_HOSTNAME     = "prices"
        TS_EXTRA_ARGS   = "--advertise-tags=tag:svc"
        TS_STATE_DIR    = "/var/lib/tailscale"
        TS_USERSPACE    = "true"
        TS_SERVE_CONFIG = "/local/serve.json"
      }
      template {
        data        = "{{ with nomadVar \"nomad/jobs\" }}TS_AUTHKEY={{ .ts_svc_key }}{{ end }}"
        destination = "secrets/ts.env"
        env         = true
      }
      template {
        data        = <<-JSON
          {"TCP": {"443": {"HTTPS": true}},
           "Web": {"$${TS_CERT_DOMAIN}:443": {"Handlers": {"/": {"Proxy": "http://127.0.0.1:8787"}}}}}
        JSON
        destination = "local/serve.json"
      }
      resources {
        cpu    = 100
        memory = 128
      }
    }
  }
}
