# ghostfolio (orchestrator 2026-12-18, Ben yes): net worth and holdings at https://ghostfolio.tail3f0ec6.ts.net,
# tailnet-only (node "ghostfolio", tag:svc). Same shape as umami: one network namespace owned by the postgres task,
# postgres, redis and ghostfolio on 127.0.0.1, the tailscale sidecar serves ghostfolio's port. It fetches prices itself
# (Yahoo by default) over the docker bridge. Ben signs up first (the first user is the admin) and enters his holdings
# himself: no financial data from agents. Then, in Admin Control, he turns user sign-up off.
# No Nomad variable of its own: postgres and redis take connections only from 127.0.0.1 in this namespace (trust, no
# password), and the app's two secrets (ACCESS_TOKEN_SALT, JWT_SECRET_KEY) are made once by the init task on volume
# ghostfolio-secrets. Losing the salt locks Ben out of his account (his security token stops matching), so
# service-backup carries that volume with the hourly pg_dump in ghostfolio-dumps. Data: volume ghostfolio-postgres.
job "ghostfolio" {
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

  group "ghostfolio" {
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
        # once: a second run keeps the file (the salt must never change)
        args          = ["f=/s/gf.env; [ -s $f ] || { umask 077; printf 'ACCESS_TOKEN_SALT=%s\\nJWT_SECRET_KEY=%s\\n' $(head -c 48 /dev/urandom | base64 | tr -d '/+=') $(head -c 48 /dev/urandom | base64 | tr -d '/+=') > $f; }; chown 1000:1000 $f; chmod 600 $f"]
        volumes       = ["ghostfolio-secrets:/s"]
        volume_driver = "local"
        security_opt  = ["no-new-privileges"]
      }
      resources {
        cpu    = 50
        memory = 32
      }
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
        volumes       = ["ghostfolio-postgres:/var/lib/postgresql/data"]
        volume_driver = "local"
        security_opt  = ["no-new-privileges"]
        pids_limit    = 256
      }
      env {
        POSTGRES_USER             = "ghostfolio"
        POSTGRES_DB               = "ghostfolio"
        POSTGRES_HOST_AUTH_METHOD = "trust" # 127.0.0.1 in this namespace only (see the header)
      }
      resources {
        cpu    = 200
        memory = 256
      }
    }
    task "redis" {
      driver = "docker"
      # poststart, not prestart: two prestart sidecars start in any order, and redis joining postgres's namespace
      # before it exists is an unrecoverable Driver Failure (fleet-control nomad-smoke, 2 of 3 runs, 2026-12-18).
      # ghostfolio retries redis: started without it, it reconnected cache and bull queues once redis came up
      # (docker rehearsal on beast-arch 2026-12-18, health OK).
      lifecycle {
        hook    = "poststart"
        sidecar = true
      }
      config {
        image        = "redis:8.6.10-alpine"
        args         = ["redis-server", "--bind", "127.0.0.1", "--save", "", "--appendonly", "no"] # a cache: nothing kept
        network_mode = "container:postgres-${NOMAD_ALLOC_ID}"
        security_opt = ["no-new-privileges"]
        pids_limit   = 64
      }
      resources {
        cpu    = 100
        memory = 128
      }
    }
    task "ghostfolio" {
      driver = "docker"
      config {
        image        = "ghostfolio/ghostfolio:3.106.0"
        network_mode = "container:postgres-${NOMAD_ALLOC_ID}"
        # the image's own entrypoint (migrate, seed, node main) with the init task's secrets in the environment
        entrypoint   = ["/bin/sh", "-c"]
        args         = ["set -a; . /s/gf.env; set +a; exec /ghostfolio/entrypoint.sh"]
        volumes       = ["ghostfolio-secrets:/s:ro"]
        volume_driver = "local"   # without it Nomad binds an empty task-dir folder named ghostfolio-secrets (fpush 12-19)
        security_opt = ["no-new-privileges"]
        pids_limit   = 512
      }
      env {
        HOST         = "127.0.0.1"
        PORT         = "3333"
        REDIS_HOST   = "127.0.0.1"
        REDIS_PORT   = "6379"
        DATABASE_URL = "postgresql://ghostfolio@127.0.0.1:5432/ghostfolio?connect_timeout=300" # waits for postgres
        ROOT_URL     = "https://ghostfolio.devproductive.dev"
        TZ           = "America/Toronto"
      }
      resources {
        cpu    = 500
        memory = 1024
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
        # hourly; service-backup (23:15) tars the newest. -Fc: restore with pg_restore -d ghostfolio --clean.
        args          = ["umask 077; while :; do pg_dump -h 127.0.0.1 -U ghostfolio -Fc ghostfolio > /dumps/ghostfolio.dump.tmp && mv /dumps/ghostfolio.dump.tmp /dumps/ghostfolio.dump || echo pg_dump failed; sleep 3600; done"]
        volumes       = ["ghostfolio-dumps:/dumps"]
        volume_driver = "local"
        security_opt  = ["no-new-privileges"]
      }
      resources {
        cpu    = 100
        memory = 128
      }
    }
    task "cloudflared" {
      # Public route (fleet 93, Ben 2026-12-19: "Public, behind a login"): https://ghostfolio.devproductive.dev through Cloudflare
      # Tunnel ghostfolio ad6f4115 (remotely managed: ingress set by micro over the API), behind Cloudflare Access (one-time PIN,
      # Ben's email only; the Access app existed before the DNS name). Connects out only; reaches only this namespace.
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
        data        = "{{ with nomadVar \"nomad/jobs/ghostfolio\" }}TUNNEL_TOKEN={{ .cf_tunnel_token }}{{ end }}"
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
        # Tailnet Lock: signed once (fpush's sign step, or `fleet sign ghostfolio`); its key lives on this volume.
        volumes       = ["ts-ghostfolio:/var/lib/tailscale"]
        volume_driver = "local"
        network_mode  = "container:postgres-${NOMAD_ALLOC_ID}"
        security_opt  = ["no-new-privileges"]
      }
      env {
        TS_HOSTNAME     = "ghostfolio"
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
           "Web": {"$${TS_CERT_DOMAIN}:443": {"Handlers": {"/": {"Proxy": "http://127.0.0.1:3333"}}}}}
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
