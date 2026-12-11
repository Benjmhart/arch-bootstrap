# uptime-kuma (fleet 77, Ben 2026-12-10: "uptime kuma is a yes"): tailnet-only at https://status.tail3f0ec6.ts.net. No published port: a tailscale sidecar
# shares the app's network namespace and serves its port over HTTPS as node "status" (tag:monitor: reaches only the services' 443 and Nomad 4646).
# Needs: tailnet HTTPS certificates on; the Nomad variable nomad/jobs ts_monitor_key (a
# tag:monitor OAuth client secret; Ben makes it). Data: docker named volume uptime-kuma on media-center (pinned there).
job "uptime-kuma" {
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

  group "uptime-kuma" {
    restart {
      attempts = 3
      delay    = "30s"
    }
    task "uptime-kuma" {
      driver = "docker"
      config {
        image        = "louislam/uptime-kuma:2.5.13"
        volumes      = ["uptime-kuma:/app/data"]
        volume_driver = "local" # a docker named volume; without it Nomad mounts <alloc>/<task>/<name>, lost with the alloc
        security_opt = ["no-new-privileges"]
        pids_limit   = 512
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
        image        = "tailscale/tailscale:v1.106.4"
        # Tailnet Lock: a node must be signed once (micro: tailscale lock sign); its key lives on this volume so
        # a restart or reschedule on media-center keeps the signed node (not ephemeral).
        volumes      = ["ts-uptime-kuma:/var/lib/tailscale"]
        volume_driver = "local" # a docker named volume; without it Nomad mounts <alloc>/<task>/<name>, lost with the alloc
        network_mode = "container:uptime-kuma-${NOMAD_ALLOC_ID}"
        security_opt = ["no-new-privileges"]
      }
      env {
        TS_HOSTNAME      = "status"
        TS_EXTRA_ARGS    = "--advertise-tags=tag:monitor"
        TS_STATE_DIR     = "/var/lib/tailscale"
        TS_USERSPACE     = "true"
        TS_SERVE_CONFIG  = "/local/serve.json"
        TS_SOCKS5_SERVER = "localhost:1055" # monitors reach the tailnet through it: proxy socks5h://localhost:1055
      }
      template {
        data        = "{{ with nomadVar \"nomad/jobs\" }}TS_AUTHKEY={{ .ts_monitor_key }}{{ end }}"
        destination = "secrets/ts.env"
        env         = true
      }
      template {
        data        = <<-JSON
          {"TCP": {"443": {"HTTPS": true}},
           "Web": {"$${TS_CERT_DOMAIN}:443": {"Handlers": {"/": {"Proxy": "http://127.0.0.1:3001"}}}}}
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
