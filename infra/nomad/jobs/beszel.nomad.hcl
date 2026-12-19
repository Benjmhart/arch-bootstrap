# beszel (fleet 39/77, Ben 2026-12-10: "lets set up beszel"): the hub of Beszel (CPU, memory, disk, temperature, history
# for every host) at https://beszel.tail3f0ec6.ts.net, tailnet-only. Node "beszel" is tag:monitor, beside Kuma: every
# host already reaches tag:monitor 443 (secrets tailnet_access.json), so the agents connect OUT to the hub over
# WebSocket (HUB_URL + TOKEN + KEY; no SSH port on the agents) with no policy change. The hub listens on 127.0.0.1 only;
# the tailscale sidecar shares its network namespace. Needs: nomad/jobs ts_monitor_key. Data: docker volume beszel-data
# (PocketBase SQLite; service-backup carries it). First visit makes the admin user (Ben), then the universal token and
# public key go into secrets for the agents (bootstrap).
job "beszel" {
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

  group "beszel" {
    restart {
      attempts = 3
      delay    = "30s"
    }
    task "beszel" {
      driver = "docker"
      config {
        image         = "henrygd/beszel:0.21.2"
        args          = ["serve", "--http=127.0.0.1:8090"]
        volumes       = ["beszel-data:/beszel_data"]
        volume_driver = "local" # a docker named volume; without it Nomad mounts <alloc>/<task>/<name>, lost with the alloc
        security_opt  = ["no-new-privileges"]
        pids_limit    = 256
      }
      env {
        APP_URL = "https://beszel.devproductive.dev"
      }
      resources {
        cpu    = 300
        memory = 256
      }
    }
    task "cloudflared" {
      # Public route (fleet 93, Ben 2026-12-19: "Public, behind a login"): https://beszel.devproductive.dev through Cloudflare
      # Tunnel beszel 23d2bfbc (remotely managed: ingress set by micro over the API), behind Cloudflare Access (one-time PIN,
      # Ben's email only; the Access app existed before the DNS name). Connects out only; reaches only this namespace.
      driver = "docker"
      lifecycle {
        hook    = "poststart"
        sidecar = true
      }
      config {
        image           = "cloudflare/cloudflared:2026.12.0@sha256:cfe98613e211b393c5dd7dfd7adc4d302a16d87d7601b5f193edf343cc1e0254"
        args            = ["tunnel", "--no-autoupdate", "run"]
        network_mode    = "container:beszel-${NOMAD_ALLOC_ID}"
        readonly_rootfs = true
        cap_drop        = ["ALL"]
        security_opt    = ["no-new-privileges"]
        pids_limit      = 64
      }
      template {
        data        = "{{ with nomadVar \"nomad/jobs/beszel\" }}TUNNEL_TOKEN={{ .cf_tunnel_token }}{{ end }}"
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
        # Tailnet Lock: signed once on micro (Ben's sign script, decisions.md 2026-12-11); its key lives on this volume.
        volumes       = ["ts-beszel:/var/lib/tailscale"]
        volume_driver = "local"
        network_mode  = "container:beszel-${NOMAD_ALLOC_ID}"
        security_opt  = ["no-new-privileges"]
      }
      env {
        TS_HOSTNAME     = "beszel"
        TS_EXTRA_ARGS   = "--advertise-tags=tag:monitor"
        TS_STATE_DIR    = "/var/lib/tailscale"
        TS_USERSPACE    = "true"
        TS_SERVE_CONFIG = "/local/serve.json"
      }
      template {
        data        = "{{ with nomadVar \"nomad/jobs\" }}TS_AUTHKEY={{ .ts_monitor_key }}{{ end }}"
        destination = "secrets/ts.env"
        env         = true
      }
      template {
        data        = <<-JSON
          {"TCP": {"443": {"HTTPS": true}},
           "Web": {"$${TS_CERT_DOMAIN}:443": {"Handlers": {"/": {"Proxy": "http://127.0.0.1:8090"}}}}}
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
