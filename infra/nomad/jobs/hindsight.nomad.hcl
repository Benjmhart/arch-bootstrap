# hindsight (fleet 39, Ben 2026-12-14: "go ahead with hindsight and set up the nomad job", LLM "just claude-code for now"):
# agent memory server (github.com/vectorize-io/hindsight, MIT) at https://hindsight.tail3f0ec6.ts.net, tailnet-only
# (node "hindsight", tag:svc: Ben's machines reach its 443, it reaches nothing). / is the web UI; /mcp/<bank>/ (MCP) and
# /v1/ (REST) are the API. Same shape as umami: one network namespace owned by the postgres task, everything on
# 127.0.0.1, the tailscale sidecar serves it.
# LLM: provider claude-code with a `claude setup-token` token of Ben's subscription (Nomad var nomad/jobs/hindsight
# claude_token; usage counts against his plan). Hindsight's docs call this provider personal-use, not for servers: Ben
# chose it knowing that (2026-12-14). Embeddings and reranker run locally in the image (torch, CPU).
# No UI access key: tailnet-only like the other tag:svc jobs (Ben won't script the vault, 2026-12-13).
# Needs: nomad/jobs ts_svc_key; nomad/jobs/hindsight (db_password, claude_token; written by micro's setup script).
# Data: docker volume hindsight-postgres; an hourly pg_dump into hindsight-dumps, which service-backup carries.
job "hindsight" {
  datacenters = ["home"]
  constraint {
    attribute = "${node.unique.name}"
    value     = "media-center"
  }
  # A new image that won't stay up rolls back to the last good version on its own (fleet 78: weekly image bumps).
  update {
    health_check      = "task_states"
    min_healthy_time  = "30s"
    healthy_deadline  = "10m" # first start runs the migrations and loads the local models
    progress_deadline = "15m"
    auto_revert       = true
  }

  group "hindsight" {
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
        image         = "pgvector/pgvector:0.8.7-pg17@sha256:b513c48566e4777cd3370451400000c78eda6a08131d68f4c31d4a76f27bd8fd"
        args          = ["-c", "listen_addresses=127.0.0.1"]
        volumes       = ["hindsight-postgres:/var/lib/postgresql/data"]
        volume_driver = "local"
        security_opt  = ["no-new-privileges"]
        pids_limit    = 256
      }
      env {
        POSTGRES_USER = "hindsight"
        POSTGRES_DB   = "hindsight"
      }
      template {
        data        = "{{ with nomadVar \"nomad/jobs/hindsight\" }}POSTGRES_PASSWORD={{ .db_password }}{{ end }}"
        destination = "secrets/pg.env"
        env         = true
      }
      resources {
        cpu    = 300
        memory = 384
      }
    }
    task "hindsight" {
      driver = "docker"
      config {
        image        = "ghcr.io/vectorize-io/hindsight:1.3.2@sha256:ca6b4698ea4ce9f1df45cd539fa3f558939ac4a6e6917af0f4c5c0603ec94272"
        network_mode = "container:postgres-${NOMAD_ALLOC_ID}"
        security_opt = ["no-new-privileges"]
        pids_limit   = 512
      }
      env {
        HINDSIGHT_API_HOST             = "127.0.0.1"
        HINDSIGHT_API_HEALTH_URL       = "http://127.0.0.1:8888/health"
        HINDSIGHT_CP_HOSTNAME          = "127.0.0.1"
        HINDSIGHT_CP_DATAPLANE_API_URL = "http://127.0.0.1:8888"
        HINDSIGHT_API_LLM_PROVIDER     = "claude-code"
      }
      template {
        data        = <<-ENV
          {{ with nomadVar "nomad/jobs/hindsight" }}
          HINDSIGHT_API_DATABASE_URL=postgresql://hindsight:{{ .db_password }}@127.0.0.1:5432/hindsight
          HINDSIGHT_API_LLM_API_KEY={{ .claude_token }}
          {{ end }}
        ENV
        destination = "secrets/hindsight.env"
        env         = true
      }
      resources {
        cpu    = 1000
        memory = 2048 # torch + the local embedding and reranker models; media-center had 3090 MB unallocated (2026-12-14)
      }
    }
    task "pg-dump" {
      driver = "docker"
      lifecycle {
        hook    = "poststart"
        sidecar = true
      }
      config {
        image         = "pgvector/pgvector:0.8.7-pg17@sha256:b513c48566e4777cd3370451400000c78eda6a08131d68f4c31d4a76f27bd8fd"
        network_mode  = "container:postgres-${NOMAD_ALLOC_ID}"
        entrypoint    = ["/bin/sh", "-c"]
        # hourly; service-backup (23:15) tars the newest. -Fc: restore with pg_restore -d hindsight --clean.
        args          = ["umask 077; while :; do pg_dump -h 127.0.0.1 -U hindsight -Fc hindsight > /dumps/hindsight.dump.tmp && mv /dumps/hindsight.dump.tmp /dumps/hindsight.dump || echo pg_dump failed; sleep 3600; done"]
        volumes       = ["hindsight-dumps:/dumps"]
        volume_driver = "local"
        security_opt  = ["no-new-privileges"]
      }
      template {
        data        = "{{ with nomadVar \"nomad/jobs/hindsight\" }}PGPASSWORD={{ .db_password }}{{ end }}"
        destination = "secrets/pg.env"
        env         = true
      }
      resources {
        cpu    = 100
        memory = 128
      }
    }
    task "cloudflared" {
      # Public route (fleet 93, Ben 2026-12-19: "Public, behind a login"): https://hindsight.devproductive.dev through Cloudflare
      # Tunnel hindsight 72dc6b8f (remotely managed: ingress set by micro over the API), behind Cloudflare Access (one-time PIN,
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
        data        = "{{ with nomadVar \"nomad/jobs/hindsight\" }}TUNNEL_TOKEN={{ .cf_tunnel_token }}{{ end }}"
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
        # Tailnet Lock: signed once (fpush's sign step, or `fleet sign hindsight`); its key lives on this volume.
        volumes       = ["ts-hindsight:/var/lib/tailscale"]
        volume_driver = "local"
        network_mode  = "container:postgres-${NOMAD_ALLOC_ID}"
        security_opt  = ["no-new-privileges"]
      }
      env {
        TS_HOSTNAME     = "hindsight"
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
        # The grants open only 443: the UI at /, the API's two prefixes beside it.
        data        = <<-JSON
          {"TCP": {"443": {"HTTPS": true}},
           "Web": {"$${TS_CERT_DOMAIN}:443": {"Handlers": {
             "/":     {"Proxy": "http://127.0.0.1:9999"},
             "/mcp/": {"Proxy": "http://127.0.0.1:8888/mcp/"},
             "/v1/":  {"Proxy": "http://127.0.0.1:8888/v1/"}}}}}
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
