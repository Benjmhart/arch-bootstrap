# changedetection (fleet 77, Ben 2026-12-10): tailnet-only at https://changes.tail3f0ec6.ts.net. No published port: a tailscale sidecar
# shares the app's network namespace and serves its port over HTTPS as node "changes" (tag:svc, reaches nothing).
# Needs: tailnet HTTPS certificates on; the Nomad variable nomad/jobs ts_svc_key (reusable, pre-approved (not ephemeral: Tailnet Lock signs each node once),
# tag:svc auth key; Ben makes it). Data: docker named volume changedetection on surfboard (pinned there; moved off media-center 2026-12-16, Ben: "move to
# surfboard": its Chrome kept hitting media-center's memory). Nightly copy: service-backup's surfboard group.
job "changedetection" {
  datacenters = ["home"]
  constraint {
    attribute = "${node.unique.name}"
    value     = "surfboard"
  }
  # A new image that won't stay up rolls back to the last good version on its own (fleet 78: weekly image bumps).
  update {
    health_check     = "task_states"
    min_healthy_time = "30s"
    healthy_deadline = "9m" # counts the image pull: cal's 308 MB took 4.5 min on media-center (fpush 2026-12-16 21:48 failed)
    auto_revert      = true
  }

  group "changedetection" {
    restart {
      attempts = 3
      delay    = "30s"
    }
    task "changedetection" {
      driver = "docker"
      config {
        image        = "ghcr.io/dgtlmoon/changedetection.io:0.71.3"
        volumes      = ["changedetection:/datastore"]
        volume_driver = "local" # a docker named volume; without it Nomad mounts <alloc>/<task>/<name>, lost with the alloc
        security_opt = ["no-new-privileges"]
        pids_limit   = 512
      }
      env {
        BASE_URL              = "https://changes.tail3f0ec6.ts.net"
        PLAYWRIGHT_DRIVER_URL = "ws://127.0.0.1:3000" # the browser task below, same network namespace
      }
      resources {
        cpu    = 500
        memory     = 512 # used ~124 MB on surfboard 2026-12-16; 768 left no room for service-backup's surfboard task (256)
        memory_max = 1024 # burst (oversubscription, tools/fleet nomad_jobs)
      }
    }
    # Chrome for pages that refuse plain fetchers (the RAM shops: 403/503). Ben 2026-12-10 (decide, fleet 77): "Yes,
    # add it". No SYS_ADMIN (upstream: "might be needed"; Nomad does not allow it by default): add only if Chrome fails.
    task "browser" {
      driver = "docker"
      lifecycle {
        hook    = "poststart"
        sidecar = true
      }
      config {
        image        = "dgtlmoon/sockpuppetbrowser:0.0.5"
        network_mode = "container:changedetection-${NOMAD_ALLOC_ID}"
        security_opt = ["no-new-privileges"]
      }
      env {
        # One Chrome in 1 GiB: surfboard is NOMAD_SMALL (Nomad sees 2048 MB there in all; Ben), and 768 + 2048 + 128 never
        # placed (2026-12-16 20:16, blocked: memory). 2 Chromes hit 1 GiB on media-center (fleet 39).
        MAX_CONCURRENT_CHROME_PROCESSES = "1"
      }
      resources {
        cpu        = 1000
        memory     = 1024
        memory_max = 2048 # burst: the 2 GiB it had before the move (oversubscription, tools/fleet nomad_jobs)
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
        volumes      = ["ts-changedetection:/var/lib/tailscale"]
        volume_driver = "local" # a docker named volume; without it Nomad mounts <alloc>/<task>/<name>, lost with the alloc
        network_mode = "container:changedetection-${NOMAD_ALLOC_ID}"
        security_opt = ["no-new-privileges"]
      }
      env {
        TS_HOSTNAME     = "changes"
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
           "Web": {"$${TS_CERT_DOMAIN}:443": {"Handlers": {"/": {"Proxy": "http://127.0.0.1:5000"}}}}}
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
