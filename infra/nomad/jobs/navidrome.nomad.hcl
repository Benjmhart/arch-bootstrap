# navidrome (fleet 77, Ben 2026-12-10: Navidrome "intriguing", set up as a trial): music streaming (web, Subsonic apps)
# from the collection on media-center, tailnet-only at https://music.tail3f0ec6.ts.net (node "music", tag:svc). Music is
# mounted read-only: /srv/media/seagate2/music (~150 GB) and seagate3/music (the other drives' music dirs are empty,
# 2026-12-13). Those dirs are 770 ben:jellyfin, so the app reads them through group jellyfin (963). It runs as uid 0
# with no capabilities on a read-only rootfs: uid 0 only because the fresh docker volume is root's (no chown step).
# First visit makes the admin user (Ben). Data: volume navidrome-data (SQLite; service-backup carries it); its image and
# transcoding cache on navidrome-cache (not backed up).
job "navidrome" {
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

  group "navidrome" {
    restart {
      attempts = 3
      delay    = "30s"
    }
    task "navidrome" {
      driver = "docker"
      config {
        image           = "deluan/navidrome:0.65.0@sha256:9e53a54af883627d7c4ca54a7a11c804e4b89844544eb715656fa93badce0ce4"
        volumes         = ["navidrome-data:/data", "navidrome-cache:/cache"]
        volume_driver   = "local"
        mount {
          type     = "bind"
          source   = "/srv/media/seagate2/music"
          target   = "/music/seagate2"
          readonly = true
        }
        mount {
          type     = "bind"
          source   = "/srv/media/seagate3/music"
          target   = "/music/seagate3"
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
        ND_ADDRESS                = "127.0.0.1" # only this namespace (the sidecar) reaches it
        ND_CACHEFOLDER            = "/cache"
        ND_ENABLEINSIGHTSCOLLECTOR = "false"
      }
      resources {
        cpu    = 500
        memory = 512
      }
    }
    task "cloudflared" {
      # Public route (fleet 93, Ben 2026-12-19: "Public, behind a login"): https://music.devproductive.dev through Cloudflare
      # Tunnel navidrome 0303db8f (remotely managed: ingress set by micro over the API), behind Cloudflare Access (one-time PIN,
      # Ben's email only; the Access app existed before the DNS name). Connects out only; reaches only this namespace.
      driver = "docker"
      lifecycle {
        hook    = "poststart"
        sidecar = true
      }
      config {
        image           = "cloudflare/cloudflared:2026.12.0@sha256:cfe98613e211b393c5dd7dfd7adc4d302a16d87d7601b5f193edf343cc1e0254"
        args            = ["tunnel", "--no-autoupdate", "run"]
        network_mode    = "container:navidrome-${NOMAD_ALLOC_ID}"
        readonly_rootfs = true
        cap_drop        = ["ALL"]
        security_opt    = ["no-new-privileges"]
        pids_limit      = 64
      }
      template {
        data        = "{{ with nomadVar \"nomad/jobs/navidrome\" }}TUNNEL_TOKEN={{ .cf_tunnel_token }}{{ end }}"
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
        # Tailnet Lock: signed once (fpush's sign step, or `fleet sign music`); its key lives on this volume.
        volumes       = ["ts-navidrome:/var/lib/tailscale"]
        volume_driver = "local"
        network_mode  = "container:navidrome-${NOMAD_ALLOC_ID}"
        security_opt  = ["no-new-privileges"]
      }
      env {
        TS_HOSTNAME     = "music"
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
           "Web": {"$${TS_CERT_DOMAIN}:443": {"Handlers": {"/": {"Proxy": "http://127.0.0.1:4533"}}}}}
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
