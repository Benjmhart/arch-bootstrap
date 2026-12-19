# audiobookshelf (fleet 77, Ben 2026-12-10: "yes to ... audiobookshelf"): audiobooks from media-center, tailnet-only at
# https://audiobooks.tail3f0ec6.ts.net (node "audiobooks", tag:svc). The audiobooks dirs that hold books (2026-12-13:
# seagate2 54, seagate 6, seagate3 4, barracuda 1; passport's is empty) are mounted read-only under /audiobooks/<drive>:
# one library with those four folders. seagate2/3's are 770 ben:jellyfin, read through group jellyfin (963). uid 0 with
# no capabilities on a read-only rootfs (the fresh docker volumes are root's). No podcasts: no such directory exists.
# First visit makes the root user (Ben). Data: volume audiobookshelf-config (SQLite; service-backup carries it);
# audiobookshelf-metadata holds covers, cache, streams (not backed up: rebuilt by a rescan).
job "audiobookshelf" {
  datacenters = ["home"]
  constraint {
    attribute = "${node.unique.name}"
    value     = "media-center"
  }
  update {
    health_check     = "task_states"
    min_healthy_time = "30s"
    healthy_deadline = "9m" # counts the image pull: cal's 308 MB took 4.5 min on media-center (fpush 2026-12-16 21:48 failed)
    auto_revert      = true
  }

  group "audiobookshelf" {
    restart {
      attempts = 3
      delay    = "30s"
    }
    task "audiobookshelf" {
      driver = "docker"
      config {
        image         = "ghcr.io/advplyr/audiobookshelf:2.39.0@sha256:2a75a62a6f03133ec03a9464f925269fb97c9ccc2d044a469641d79297cf10ed"
        volumes       = ["audiobookshelf-config:/config", "audiobookshelf-metadata:/metadata"]
        volume_driver = "local"
        mount {
          type     = "bind"
          source   = "/srv/media/seagate2/audiobooks"
          target   = "/audiobooks/seagate2"
          readonly = true
        }
        mount {
          type     = "bind"
          source   = "/srv/media/seagate3/audiobooks"
          target   = "/audiobooks/seagate3"
          readonly = true
        }
        mount {
          type     = "bind"
          source   = "/srv/media/seagate/audiobooks"
          target   = "/audiobooks/seagate"
          readonly = true
        }
        mount {
          type     = "bind"
          source   = "/srv/media/barracuda/audiobooks"
          target   = "/audiobooks/barracuda"
          readonly = true
        }
        mount {
          type   = "tmpfs"
          target = "/tmp"
          tmpfs_options {
            size = 67108864
          }
        }
        group_add       = ["963"]
        readonly_rootfs = true
        cap_drop        = ["ALL"]
        security_opt    = ["no-new-privileges"]
        pids_limit      = 256
      }
      env {
        HOST = "127.0.0.1" # only this namespace (the sidecar) reaches it
        PORT = "13378"     # not the image's 80: no capability to bind it
      }
      resources {
        cpu    = 500
        memory = 768
      }
    }
    task "cloudflared" {
      # Public route (fleet 93, Ben 2026-12-19: "Public, behind a login"): https://audiobooks.devproductive.dev through Cloudflare
      # Tunnel audiobookshelf e589824e (remotely managed: ingress set by micro over the API), behind Cloudflare Access (one-time PIN,
      # Ben's email only; the Access app existed before the DNS name). Connects out only; reaches only this namespace.
      driver = "docker"
      lifecycle {
        hook    = "poststart"
        sidecar = true
      }
      config {
        image           = "cloudflare/cloudflared:2026.12.0@sha256:cfe98613e211b393c5dd7dfd7adc4d302a16d87d7601b5f193edf343cc1e0254"
        args            = ["tunnel", "--no-autoupdate", "run"]
        network_mode    = "container:audiobookshelf-${NOMAD_ALLOC_ID}"
        readonly_rootfs = true
        cap_drop        = ["ALL"]
        security_opt    = ["no-new-privileges"]
        pids_limit      = 64
      }
      template {
        data        = "{{ with nomadVar \"nomad/jobs/audiobookshelf\" }}TUNNEL_TOKEN={{ .cf_tunnel_token }}{{ end }}"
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
        # Tailnet Lock: signed once (fpush's sign step, or `fleet sign audiobooks`); its key lives on this volume.
        volumes       = ["ts-audiobookshelf:/var/lib/tailscale"]
        volume_driver = "local"
        network_mode  = "container:audiobookshelf-${NOMAD_ALLOC_ID}"
        security_opt  = ["no-new-privileges"]
      }
      env {
        TS_HOSTNAME     = "audiobooks"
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
           "Web": {"$${TS_CERT_DOMAIN}:443": {"Handlers": {"/": {"Proxy": "http://127.0.0.1:13378"}}}}}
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
