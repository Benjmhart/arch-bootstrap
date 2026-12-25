# cal (fleet 77, Ben 2026-12-10: "i'd like a self-hosted cal.diy at a minimum"): cal.diy at https://cal.devproductive.dev
# (Cloudflare Tunnel, cloudflared sidecar) and, tailnet-only, https://cal.tail3f0ec6.ts.net.
# Image: ghcr.io/benjmhart/cal.diy, built and patched by github.com/Benjmhart/cal-diy-image (upstream ae027bb + the open
# upstream security PRs; boot-tested and Trivy-gated in its CI), pinned by digest.
# One network namespace, owned by the postgres task: postgres and cal listen on 127.0.0.1 only (not on the docker
# bridge), the tailscale sidecar (node "cal", tag:public: reaches nothing on the tailnet) serves cal's port over HTTPS.
# Funnel was on 2026-12-12 (after Ben made the admin and signups were disabled: feature flag disable-signup) until the
# tunnel replaced it the same day. Needs: the Nomad variable nomad/jobs ts_public_key (Ben made it) and nomad/jobs/cal
# (db_password, nextauth_secret, encryption_key, cron_api_key; written by micro; optional google_api_credentials,
# the OAuth web client JSON, turns on Google Calendar via seed-app-store; optional smtp_host, smtp_port, smtp_user,
# smtp_password, email_from turn on booking mail: none set, cal sends no mail at all, 2026-12-23). Data: docker volume cal-postgres; an
# hourly pg_dump into volume cal-dumps, which service-backup carries (the raw cluster files are not backed up).
# Known failure lines, scanned daily by tools/nomad-logscan (fleet-health; fleet 39, Ben 2026-12-23):
# log-fail: SEND_BOOKING_CONFIRMATION_ERROR
# log-fail: spawn /usr/sbin/sendmail ENOENT
# smoke-http: cal 3000 /auth/login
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
    healthy_deadline = "9m" # counts the image pull: cal's 308 MB took 4.5 min on media-center (fpush 2026-12-16 21:48 failed)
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
        image        = "ghcr.io/benjmhart/cal.diy@sha256:705bd2104ecff2019923d0465e2f684e7a6e70fee6ed6551b9900a2036047b74"
        network_mode = "container:postgres-${NOMAD_ALLOC_ID}"
        security_opt = ["no-new-privileges"]
        pids_limit   = 512
      }
      env {
        HOSTNAME                  = "127.0.0.1" # Next's server binds here: only this namespace (the sidecar) reaches it
        PORT                      = "3000"
        DATABASE_HOST             = "127.0.0.1:5432"
        NEXT_PUBLIC_WEBAPP_URL    = "https://cal.devproductive.dev"
        NEXT_PUBLIC_WEBSITE_URL   = "https://cal.devproductive.dev"
        NEXTAUTH_URL              = "https://cal.devproductive.dev"
        ALLOWED_HOSTNAMES         = "\"cal.devproductive.dev\",\"cal.tail3f0ec6.ts.net\""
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
          {{ with .google_api_credentials }}GOOGLE_API_CREDENTIALS='{{ . }}'{{ end }}
          {{ if .smtp_password }}EMAIL_SERVER_HOST={{ .smtp_host }}
          EMAIL_SERVER_PORT={{ .smtp_port }}
          EMAIL_SERVER_USER={{ .smtp_user }}
          EMAIL_SERVER_PASSWORD={{ .smtp_password }}
          EMAIL_FROM={{ .email_from }}
          EMAIL_FROM_NAME=Ben Hart{{ end }}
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
    task "cloudflared" {
      # Public route (fleet 77, Ben 2026-12-12: subdomains approved): Cloudflare Tunnel cal 1a763426, remotely managed (ingress
      # cal.devproductive.dev -> http://127.0.0.1:3000, set by micro over the API). Connects out only; reaches only this namespace.
      # Stopgap since 2026-12-25 (Ben, decide fleet 77; cal-diy-security findings 2026-12-24): before that route, ingress
      # passes ^/api/auth/callback/credentials$ and answers 404 for (?i)^/+api/+auth/+(signin|callback)(/|$) (magic-link
      # sign-in) and (?i)^/+api/+integrations/+intercom(/|$) (reflected XSS). Drop them once the patched cal-diy-image
      # digest runs here; the config before is micro ~/.local/state/fleet/cal-tunnel-config-pre-allowlist-20261225.json.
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
        data        = "{{ with nomadVar \"nomad/jobs/cal\" }}TUNNEL_TOKEN={{ .cf_tunnel_token }}{{ end }}"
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
        # Tailnet only: Funnel off since the tunnel (2026-12-12). disable-signup on: POST /api/auth/signup -> 403.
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
