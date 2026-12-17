# actual (fleet 77, Ben 2026-12-10): tailnet-only at https://budget.tail3f0ec6.ts.net. No published port: a tailscale sidecar
# shares the app's network namespace and serves its port over HTTPS as node "budget" (tag:svc, reaches nothing).
# Needs: tailnet HTTPS certificates on; the Nomad variable nomad/jobs ts_svc_key (reusable, pre-approved (not ephemeral: Tailnet Lock signs each node once),
# tag:svc auth key; Ben makes it). Data: docker named volume actual on media-center (pinned there).
job "actual" {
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

  group "actual" {
    restart {
      attempts = 3
      delay    = "30s"
    }
    task "actual" {
      driver = "docker"
      config {
        image        = "actualbudget/actual-server:26.12.0-alpine"
        volumes      = ["actual:/data"]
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
        image        = "tailscale/tailscale:v1.106.5"
        # Tailnet Lock: a node must be signed once (micro: tailscale lock sign); its key lives on this volume so
        # a restart or reschedule on media-center keeps the signed node (not ephemeral).
        volumes      = ["ts-actual:/var/lib/tailscale"]
        volume_driver = "local" # a docker named volume; without it Nomad mounts <alloc>/<task>/<name>, lost with the alloc
        network_mode = "container:actual-${NOMAD_ALLOC_ID}"
        security_opt = ["no-new-privileges"]
      }
      env {
        TS_HOSTNAME     = "budget"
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
           "Web": {"$${TS_CERT_DOMAIN}:443": {"Handlers": {"/": {"Proxy": "http://127.0.0.1:5006"}}}}}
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
