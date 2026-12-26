# FlareSolverr for Jackett (station-maintenance fleet 76). Jackett reads http://127.0.0.1:8191 and keeps its state on
# media-center, so this stays there on loopback until Jackett joins it as one group that can move.
job "flaresolverr" {
  datacenters = ["home"]

  # A new image that won't stay up rolls back to the last good version on its own (fleet 78: weekly image bumps).
  update {
    health_check     = "task_states"
    min_healthy_time = "30s"
    healthy_deadline = "9m" # counts the image pull: cal's 308 MB took 4.5 min on media-center (fpush 2026-12-16 21:48 failed)
    auto_revert      = true
  }

  group "flaresolverr" {
    constraint {
      attribute = "${node.unique.name}"
      value     = "media-center"
    }

    network {
      port "http" {
        static       = 8191
        host_network = "loopback"
      }
    }

    task "flaresolverr" {
      driver = "docker"
      config {
        image = "ghcr.io/flaresolverr/flaresolverr:v3.5.2"
        ports        = ["http"]
        security_opt = ["no-new-privileges"]   # like every other job (fleet 78)
      }
      env {
        LOG_LEVEL = "info"
      }
      resources {
        cpu    = 500
        # 2 GB (Ben 2026-12-26, fleet 39): a Chromium per search hit the 1 GB limit (13 kills 12-25 15:11 to 12-26 00:29).
        # media-center then has ~18 MB left to reserve: any other job there that grows needs this one or another cut.
        memory = 2048
      }
    }
  }
}
