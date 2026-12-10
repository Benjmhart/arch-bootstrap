# FlareSolverr for Jackett (station-maintenance fleet 76). Jackett reads http://127.0.0.1:8191 and keeps its state on
# media-center, so this stays there on loopback until Jackett joins it as one group that can move.
job "flaresolverr" {
  datacenters = ["home"]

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
        ports = ["http"]
      }
      env {
        LOG_LEVEL = "info"
      }
      resources {
        cpu    = 500
        memory = 1024
      }
    }
  }
}
