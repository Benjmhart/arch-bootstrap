# cal (fleet 77, Ben 2026-12-10: "i'd like a self-hosted cal.diy at a minimum"): cal.diy at https://cal.tail3f0ec6.ts.net.
# Image: ghcr.io/benjmhart/cal.diy, built and patched by github.com/Benjmhart/cal-diy-image (upstream ae027bb + the open
# upstream security PRs; boot-tested and Trivy-gated in its CI), pinned by digest.
# One network namespace, owned by the postgres task: postgres and cal listen on 127.0.0.1 only (not on the docker
# bridge), the tailscale sidecar (node "cal", tag:public: reaches nothing on the tailnet) serves cal's port over HTTPS.
# Funnel (the internet) is ON since 2026-12-12, after Ben made the admin account (/auth/setup) and signups were
# disabled (feature flag disable-signup). Needs: the Nomad variable nomad/jobs ts_public_key (Ben made it) and nomad/jobs/cal
# (db_password, nextauth_secret, encryption_key, cron_api_key; written by micro). Data: docker volume cal-postgres; an
# hourly pg_dump into volume cal-dumps, which service-backup carries (the raw cluster files are not backed up).
job "cal" {
  datacenters = ["home"]
  constraint {
    attribute = "${node.unique.name}"
    value     = "media-center"
  }
  # A new image that won't stay up rolls back to the last good version on its own (fleet 78: weekly image bumps).
  update {
    health_check     = "task_states"
    min_healthy_time = "30s"
    healthy_deadline = "5m"
    auto_revert      = true
  }

  group "cal" {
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
        volumes       = ["cal-postgres:/var/lib/postgresql/data"]
        volume_driver = "local" # a docker named volume; without it Nomad mounts <alloc>/<task>/<name>, lost with the alloc
        security_opt  = ["no-new-privileges"]
        pids_limit    = 256
      }
      env {
        POSTGRES_USER = "cal"
        POSTGRES_DB   = "cal"
      }
      template {
        data        = "{{ with nomadVar \"nomad/jobs/cal\" }}POSTGRES_PASSWORD={{ .db_password }}{{ end }}"
        destination = "secrets/pg.env"
        env         = true
      }
      resources {
        cpu    = 300
        memory = 256
      }
    }
    task "cal" {
      driver = "docker"
      config {
        image        = "ghcr.io/benjmhart/cal.diy:ae027bb70e694e2d2c44569f398d6cbcee0389b1-53866ad@sha256:97dff94d5f543760b1e2bef439692e9fdc464a48e0df5bab1e8a6794beffbec6"
        network_mode = "container:postgres-${NOMAD_ALLOC_ID}"
        security_opt = ["no-new-privileges"]
        pids_limit   = 512
      }
      env {
        HOSTNAME                  = "127.0.0.1" # Next's server binds here: only this namespace (the sidecar) reaches it
        PORT                      = "3000"
        DATABASE_HOST             = "127.0.0.1:5432"
        NEXT_PUBLIC_WEBAPP_URL    = "https://cal.tail3f0ec6.ts.net"
        NEXT_PUBLIC_WEBSITE_URL   = "https://cal.tail3f0ec6.ts.net"
        NEXTAUTH_URL              = "https://cal.tail3f0ec6.ts.net"
        ALLOWED_HOSTNAMES         = "\"cal.tail3f0ec6.ts.net\""
        CALCOM_TELEMETRY_DISABLED = "1"
        NODE_OPTIONS              = "--max-old-space-size=1024"
      }
      template {
        data        = <<-ENV
          {{ with nomadVar "nomad/jobs/cal" }}
          DATABASE_URL=postgresql://cal:{{ .db_password }}@127.0.0.1:5432/cal
          DATABASE_DIRECT_URL=postgresql://cal:{{ .db_password }}@127.0.0.1:5432/cal
          NEXTAUTH_SECRET={{ .nextauth_secret }}
          CALENDSO_ENCRYPTION_KEY={{ .encryption_key }}
          CRON_API_KEY={{ .cron_api_key }}
          {{ end }}
        ENV
        destination = "secrets/cal.env"
        env         = true
      }
      resources {
        cpu    = 1000
        memory = 1536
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
        # hourly; service-backup (23:15) tars the newest. -Fc: restore with pg_restore -d cal --clean.
        args          = ["umask 077; while :; do pg_dump -h 127.0.0.1 -U cal -Fc cal > /dumps/cal.dump.tmp && mv /dumps/cal.dump.tmp /dumps/cal.dump || echo pg_dump failed; sleep 3600; done"]
        volumes       = ["cal-dumps:/dumps"]
        volume_driver = "local"
        security_opt  = ["no-new-privileges"]
      }
      template {
        data        = "{{ with nomadVar \"nomad/jobs/cal\" }}PGPASSWORD={{ .db_password }}{{ end }}"
        destination = "secrets/pg.env"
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
        image         = "tailscale/tailscale:v1.106.4"
        # Tailnet Lock: a node must be signed once (micro: tailscale lock sign); its key lives on this volume.
        volumes       = ["ts-cal:/var/lib/tailscale"]
        volume_driver = "local"
        network_mode  = "container:postgres-${NOMAD_ALLOC_ID}"
        security_opt  = ["no-new-privileges"]
      }
      env {
        TS_HOSTNAME     = "cal"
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
        # Funnel on (Ben 2026-12-12 errand 7383: admin made; disable-signup on: POST /api/auth/signup answers 403 "Signup is disabled", checked from micro; the /signup page still draws its form).
        data        = <<-JSON
          {"TCP": {"443": {"HTTPS": true}},
           "Web": {"$${TS_CERT_DOMAIN}:443": {"Handlers": {"/": {"Proxy": "http://127.0.0.1:3000"}}}},
           "AllowFunnel": {"$${TS_CERT_DOMAIN}:443": true}}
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
