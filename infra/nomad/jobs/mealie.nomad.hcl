# mealie (orchestrator 2026-12-18, Ben yes: "Mealie beside Grocy"): recipes, meal plans and shopping lists at
# https://mealie.tail3f0ec6.ts.net, tailnet-only (node "mealie", tag:svc). Same shape as grocy; mealie binds 127.0.0.1,
# so only the tailscale sidecar in its namespace reaches it. Ships with login changeme@example.com / MyPassword: Ben
# changes it at the first visit; sign-up is off (he invites anyone else). Data: volume mealie-data (SQLite + recipe
# pictures; service-backup carries it).
job "mealie" {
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

  group "mealie" {
    restart {
      attempts = 3
      delay    = "30s"
    }
    task "mealie" {
      driver = "docker"
      config {
        image         = "ghcr.io/mealie-recipes/mealie:v3.33.0"
        volumes       = ["mealie-data:/app/data"]
        volume_driver = "local"
        security_opt  = ["no-new-privileges"]
        pids_limit    = 256
      }
      env {
        API_HOST     = "127.0.0.1" # not HOST: mealie reads API_HOST (HOST alone left it on ::, rehearsed 2026-12-18)
        PUID         = "1000"
        PGID         = "1000"
        TZ           = "America/Toronto"
        BASE_URL     = "https://mealie.devproductive.dev"
        ALLOW_SIGNUP = "false"
      }
      resources {
        cpu    = 300
        memory = 768
      }
    }
    task "cloudflared" {
      # Public route (fleet 93, Ben 2026-12-19: "Public, behind a login"): https://mealie.devproductive.dev through Cloudflare
      # Tunnel mealie 0db3ace4 (remotely managed: ingress set by micro over the API), behind Cloudflare Access (one-time PIN,
      # Ben's email only; the Access app existed before the DNS name). Connects out only; reaches only this namespace.
      driver = "docker"
      lifecycle {
        hook    = "poststart"
        sidecar = true
      }
      config {
        image           = "cloudflare/cloudflared:2026.12.0@sha256:cfe98613e211b393c5dd7dfd7adc4d302a16d87d7601b5f193edf343cc1e0254"
        args            = ["tunnel", "--no-autoupdate", "run"]
        network_mode    = "container:mealie-${NOMAD_ALLOC_ID}"
        readonly_rootfs = true
        cap_drop        = ["ALL"]
        security_opt    = ["no-new-privileges"]
        pids_limit      = 64
      }
      template {
        data        = "{{ with nomadVar \"nomad/jobs/mealie\" }}TUNNEL_TOKEN={{ .cf_tunnel_token }}{{ end }}"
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
        # Tailnet Lock: signed once (fpush's sign step, or `fleet sign mealie`); its key lives on this volume.
        volumes       = ["ts-mealie:/var/lib/tailscale"]
        volume_driver = "local"
        network_mode  = "container:mealie-${NOMAD_ALLOC_ID}"
        security_opt  = ["no-new-privileges"]
      }
      env {
        TS_HOSTNAME     = "mealie"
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
           "Web": {"$${TS_CERT_DOMAIN}:443": {"Handlers": {"/": {"Proxy": "http://127.0.0.1:9000"}}}}}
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
