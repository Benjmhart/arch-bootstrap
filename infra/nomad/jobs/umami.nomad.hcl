# umami (fleet 77, Ben 2026-12-10 "umami for my own domains", 2026-12-11 "2 and 3 please"): web analytics for Ben's own
# sites at https://stats.devproductive.dev (Cloudflare Tunnel, cloudflared sidecar; tracker: /script.js there) and,
# tailnet-only, https://umami.tail3f0ec6.ts.net. Same shape as cal: one network namespace owned by the postgres task, postgres
# and umami on 127.0.0.1 only, the tailscale sidecar (node "umami", tag:public: reaches nothing) serves umami's port.
# Funnel was on 2026-12-12 (after Ben replaced the default login admin/umami, errand b6aa) until the tunnel replaced it. Needs: nomad/jobs ts_public_key and nomad/jobs/umami
# (db_password, app_secret; written by micro). Data: docker volume umami-postgres; an hourly pg_dump into umami-dumps,
# which service-backup carries.
job "umami" {
  datacenters = ["home"]
  constraint {
    attribute = "${node.unique.name}"
    value     = "media-center"
  }
  update {
    health_check     = "task_states"
    min_healthy_time = "30s"
    healthy_deadline = "9m" # counts the image pull: cal's 308 MB took 4.5 min on media-center (fpush 2026-12-16 21:48 failed)
    auto_revert      = true
  }

  group "umami" {
    restart {
      attempts = 5
      delay    = "30s"
    }
    task "postgres" {
      driver = "docker"
      lifecycle {
        hook    = "prestart"
        sidecar = true
      }
      config {
        image         = "postgres:17.12-alpine"
        args          = ["-c", "listen_addresses=127.0.0.1"]
        volumes       = ["umami-postgres:/var/lib/postgresql/data"]
        volume_driver = "local"
        security_opt  = ["no-new-privileges"]
        pids_limit    = 256
      }
      env {
        POSTGRES_USER = "umami"
        POSTGRES_DB   = "umami"
      }
      template {
        data        = "{{ with nomadVar \"nomad/jobs/umami\" }}POSTGRES_PASSWORD={{ .db_password }}{{ end }}"
        destination = "secrets/pg.env"
        env         = true
      }
      resources {
        cpu    = 200
        memory = 256
      }
    }
    task "umami" {
      driver = "docker"
      config {
        image        = "ghcr.io/umami-software/umami:3.5.1"
        network_mode = "container:postgres-${NOMAD_ALLOC_ID}"
        # The image's scripts/start-docker.sh, except that it forces HOSTNAME=0.0.0.0 (checked 2026-12-11 on 3.5.1):
        # this binds 127.0.0.1, so only this namespace (the sidecar) reaches umami, not the docker bridge.
        entrypoint   = ["/bin/sh", "-c"]
        args         = ["export PATH=$PWD/node_modules/.bin:$PATH; node scripts/check-db.js && node scripts/update-tracker.js && HOSTNAME=127.0.0.1 exec node server.js"]
        security_opt = ["no-new-privileges"]
        pids_limit   = 512
      }
      env {
        PORT              = "3000"
        DISABLE_TELEMETRY = "1"
      }
      template {
        data        = <<-ENV
          {{ with nomadVar "nomad/jobs/umami" }}
          DATABASE_URL=postgresql://umami:{{ .db_password }}@127.0.0.1:5432/umami
          APP_SECRET={{ .app_secret }}
          {{ end }}
        ENV
        destination = "secrets/umami.env"
        env         = true
      }
      resources {
        cpu    = 500
        memory = 768
      }
    }
    task "pg-dump" {
      driver = "docker"
      lifecycle {
        hook    = "poststart"
        sidecar = true
      }
      config {
        image         = "postgres:17.12-alpine"
        network_mode  = "container:postgres-${NOMAD_ALLOC_ID}"
        entrypoint    = ["/bin/sh", "-c"]
        # hourly; service-backup (23:15) tars the newest. -Fc: restore with pg_restore -d umami --clean.
        args          = ["umask 077; while :; do pg_dump -h 127.0.0.1 -U umami -Fc umami > /dumps/umami.dump.tmp && mv /dumps/umami.dump.tmp /dumps/umami.dump || echo pg_dump failed; sleep 3600; done"]
        volumes       = ["umami-dumps:/dumps"]
        volume_driver = "local"
        security_opt  = ["no-new-privileges"]
      }
      template {
        data        = "{{ with nomadVar \"nomad/jobs/umami\" }}PGPASSWORD={{ .db_password }}{{ end }}"
        destination = "secrets/pg.env"
        env         = true
      }
      resources {
        cpu    = 100
        memory = 128
      }
    }
    task "cloudflared" {
      # Public route (fleet 77, Ben 2026-12-12: subdomains approved): Cloudflare Tunnel umami bcb3ce67, remotely managed (ingress
      # stats.devproductive.dev -> http://127.0.0.1:3000, set by micro over the API). Connects out only; reaches only this namespace.
      driver = "docker"
      lifecycle {
        hook    = "poststart"
        sidecar = true
      }
      config {
        image           = "cloudflare/cloudflared:2026.12.0@sha256:cfe98613e211b393c5dd7dfd7adc4d302a16d87d7601b5f193edf343cc1e0254"
        args            = ["tunnel", "--no-autoupdate", "run"]
        network_mode    = "container:postgres-${NOMAD_ALLOC_ID}"
        readonly_rootfs = true
        cap_drop        = ["ALL"]
        security_opt    = ["no-new-privileges"]
        pids_limit      = 64
      }
      template {
        data        = "{{ with nomadVar \"nomad/jobs/umami\" }}TUNNEL_TOKEN={{ .cf_tunnel_token }}{{ end }}"
        destination = "secrets/cf.env"
        env         = true
      }
      resources {
        cpu    = 100
        memory = 128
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
        # Tailnet Lock: signed once on micro (`fleet sign umami`); its key lives on this volume.
        volumes       = ["ts-umami:/var/lib/tailscale"]
        volume_driver = "local"
        network_mode  = "container:postgres-${NOMAD_ALLOC_ID}"
        security_opt  = ["no-new-privileges"]
      }
      env {
        TS_HOSTNAME     = "umami"
        TS_EXTRA_ARGS   = "--advertise-tags=tag:public"
        TS_STATE_DIR    = "/var/lib/tailscale"
        TS_USERSPACE    = "true"
        TS_SERVE_CONFIG = "/local/serve.json"
      }
      template {
        data        = "{{ with nomadVar \"nomad/jobs\" }}TS_AUTHKEY={{ .ts_public_key }}{{ end }}"
        destination = "secrets/ts.env"
        env         = true
      }
      template {
        # Tailnet only: Funnel off since the tunnel (2026-12-12).
        data        = <<-JSON
          {"TCP": {"443": {"HTTPS": true}},
           "Web": {"$${TS_CERT_DOMAIN}:443": {"Handlers": {"/": {"Proxy": "http://127.0.0.1:3000"}}}}}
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
