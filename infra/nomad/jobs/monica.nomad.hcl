# monica (orchestrator 2026-12-18, Ben yes): personal CRM (monicahq, AGPL) at https://monica.tail3f0ec6.ts.net,
# tailnet-only (node "monica", tag:svc). 4.1.2 = the latest stable (6.0 is a preview). Same shape as ghostfolio: one
# network namespace owned by the mariadb task (127.0.0.1 only), the tailscale sidecar serves monica's apache.
# Ben registers the first account (sign-up is otherwise off) and enters the people himself: no agent puts personal data
# in. Mail is off (MAIL_MAILER=log): Monica's reminders are email-only and it has no ntfy option, so they stay off.
# No Nomad variable: the init task makes APP_KEY and the database password once on volume monica-secrets.
# Data: monica-mariadb (raw), monica-storage (uploads); an hourly mariadb-dump into monica-dumps. service-backup carries
# monica-dumps, monica-storage and monica-secrets (APP_KEY decrypts what Monica encrypts).
# Rehearsed 2026-12-18 on media-center with plain docker: /register 200 after 55 s, migrations done, ~190 MiB, dump ok.
job "monica" {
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

  group "monica" {
    restart {
      attempts = 5
      delay    = "30s"
    }
    task "init" {
      driver = "docker"
      lifecycle {
        hook = "prestart"
      }
      config {
        image         = "alpine:3.25.1"
        entrypoint    = ["/bin/sh", "-c"]
        # once: a second run keeps both (a new APP_KEY would lose what Monica encrypted)
        args          = ["umask 077; [ -s /s/app_key ] || printf 'base64:%s' \"$(head -c 32 /dev/urandom | base64)\" > /s/app_key; [ -s /s/db_password ] || head -c 32 /dev/urandom | base64 | tr -d '/+=' > /s/db_password; chown 33:33 /s/app_key; chown 999:999 /s/db_password; chmod 644 /s/db_password"]
        volumes       = ["monica-secrets:/s"]
        volume_driver = "local"
        security_opt  = ["no-new-privileges"]
      }
      resources {
        cpu    = 50
        memory = 32
      }
    }
    task "mariadb" {
      driver = "docker"
      lifecycle {
        hook    = "prestart"
        sidecar = true
      }
      config {
        image         = "mariadb:11.8.10"
        args          = ["--bind-address=127.0.0.1"]
        volumes       = ["monica-mariadb:/var/lib/mysql", "monica-secrets:/s:ro"]
        volume_driver = "local"
        security_opt  = ["no-new-privileges"]
        pids_limit    = 256
      }
      env {
        MARIADB_RANDOM_ROOT_PASSWORD = "1"
        MARIADB_DATABASE             = "monica"
        MARIADB_USER                 = "monica"
        MARIADB_PASSWORD_FILE        = "/s/db_password"
      }
      resources {
        cpu    = 200
        memory = 384
      }
    }
    task "monica" {
      driver = "docker"
      config {
        image        = "monica:4.1.2-apache"
        network_mode = "container:mariadb-${NOMAD_ALLOC_ID}"
        # the image's own entrypoint (migrations, then apache) with the init task's secrets in the environment
        entrypoint   = ["/bin/sh", "-c"]
        args         = ["export APP_KEY=\"$(cat /s/app_key)\" DB_PASSWORD=\"$(cat /s/db_password)\"; exec entrypoint.sh apache2-foreground"]
        volumes       = ["monica-secrets:/s:ro", "monica-storage:/var/www/html/storage"]
        volume_driver = "local"   # without it both are empty task-dir folders, not the Docker volumes (fpush 12-19)
        security_opt = ["no-new-privileges"]
        pids_limit   = 256
      }
      env {
        APP_ENV             = "production"
        APP_URL             = "https://monica.devproductive.dev"
        APP_FORCE_URL       = "true"
        APP_TRUSTED_PROXIES = "*" # only the tailscale sidecar reaches it
        APP_DISABLE_SIGNUP  = "true"
        DB_HOST             = "127.0.0.1"
        DB_DATABASE         = "monica"
        DB_USERNAME         = "monica"
        MAIL_MAILER         = "log"
        CHECK_VERSION       = "false"
      }
      resources {
        cpu    = 300
        memory = 384
      }
    }
    task "db-dump" {
      driver = "docker"
      lifecycle {
        hook    = "poststart"
        sidecar = true
      }
      config {
        image         = "mariadb:11.8.10"
        network_mode  = "container:mariadb-${NOMAD_ALLOC_ID}"
        entrypoint    = ["/bin/sh", "-c"]
        # hourly; service-backup (23:15) tars the newest. Restore: mariadb -u monica -p monica < monica.dump
        args          = ["umask 077; sleep 120; while :; do MYSQL_PWD=\"$(cat /s/db_password)\" mariadb-dump -h 127.0.0.1 -u monica --single-transaction monica > /dumps/monica.dump.tmp && mv /dumps/monica.dump.tmp /dumps/monica.dump || echo mariadb-dump failed; sleep 3600; done"]
        volumes       = ["monica-dumps:/dumps", "monica-secrets:/s:ro"]
        volume_driver = "local"
        security_opt  = ["no-new-privileges"]
      }
      resources {
        cpu    = 100
        memory = 128
      }
    }
    task "cloudflared" {
      # Public route (fleet 93, Ben 2026-12-19: "Public, behind a login"): https://monica.devproductive.dev through Cloudflare
      # Tunnel monica af4972d0 (remotely managed: ingress set by micro over the API), behind Cloudflare Access (one-time PIN,
      # Ben's email only; the Access app existed before the DNS name). Connects out only; reaches only this namespace.
      driver = "docker"
      lifecycle {
        hook    = "poststart"
        sidecar = true
      }
      config {
        image           = "cloudflare/cloudflared:2026.12.0@sha256:cfe98613e211b393c5dd7dfd7adc4d302a16d87d7601b5f193edf343cc1e0254"
        args            = ["tunnel", "--no-autoupdate", "run"]
        network_mode    = "container:mariadb-${NOMAD_ALLOC_ID}"
        readonly_rootfs = true
        cap_drop        = ["ALL"]
        security_opt    = ["no-new-privileges"]
        pids_limit      = 64
      }
      template {
        data        = "{{ with nomadVar \"nomad/jobs/monica\" }}TUNNEL_TOKEN={{ .cf_tunnel_token }}{{ end }}"
        destination = "secrets/cf.env"
        env         = true
      }
      resources {
        cpu    = 50
        memory = 64 # RSS 34 MB, peak 48 MB (cal's and umami's on media-center, 2026-12-19)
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
        # Tailnet Lock: signed once (fpush's sign step, or `fleet sign monica`); its key lives on this volume.
        volumes       = ["ts-monica:/var/lib/tailscale"]
        volume_driver = "local"
        network_mode  = "container:mariadb-${NOMAD_ALLOC_ID}"
        security_opt  = ["no-new-privileges"]
      }
      env {
        TS_HOSTNAME     = "monica"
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
           "Web": {"$${TS_CERT_DOMAIN}:443": {"Handlers": {"/": {"Proxy": "http://127.0.0.1:80"}}}}}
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
