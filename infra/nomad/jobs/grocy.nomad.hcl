# grocy (fleet 77, Ben 2026-12-10: "i would try grocy"): groceries and household stock at
# https://grocy.tail3f0ec6.ts.net, tailnet-only (node "grocy", tag:svc). Image: linuxserver's (grocy's own docker repo
# is archived and points there), from GHCR, which chores/image-updates reads (tag 4.7.1 = v4.7.1-ls354 on 2026-12-13).
# Its s6 init starts as root and runs nginx/php as PUID, so it keeps docker's default capabilities and a writable
# rootfs. Ships with login admin/admin: Ben changes it at the first visit. Data: volume grocy (SQLite + uploaded
# pictures; service-backup carries it).
job "grocy" {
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

  group "grocy" {
    restart {
      attempts = 3
      delay    = "30s"
    }
    task "grocy" {
      driver = "docker"
      config {
        image         = "ghcr.io/linuxserver/grocy:4.7.1@sha256:93975fb6e86b4580ed0306160e604ef32e05779ad4462175bbc28d6da88bef81"
        volumes       = ["grocy:/config"]
        volume_driver = "local"
        security_opt  = ["no-new-privileges"]
        pids_limit    = 256
      }
      env {
        PUID = "1000"
        PGID = "1000"
        TZ   = "America/Toronto"
      }
      resources {
        cpu    = 300
        memory = 256
      }
    }
    task "cloudflared" {
      # Public route (fleet 93, Ben 2026-12-19: "Public, behind a login"): https://grocy.devproductive.dev through Cloudflare
      # Tunnel grocy 76d6066c (remotely managed: ingress set by micro over the API), behind Cloudflare Access (one-time PIN,
      # Ben's email only; the Access app existed before the DNS name). Connects out only; reaches only this namespace.
      driver = "docker"
      lifecycle {
        hook    = "poststart"
        sidecar = true
      }
      config {
        image           = "cloudflare/cloudflared:2026.12.0@sha256:cfe98613e211b393c5dd7dfd7adc4d302a16d87d7601b5f193edf343cc1e0254"
        args            = ["tunnel", "--no-autoupdate", "run"]
        network_mode    = "container:grocy-${NOMAD_ALLOC_ID}"
        readonly_rootfs = true
        cap_drop        = ["ALL"]
        security_opt    = ["no-new-privileges"]
        pids_limit      = 64
      }
      template {
        data        = "{{ with nomadVar \"nomad/jobs/grocy\" }}TUNNEL_TOKEN={{ .cf_tunnel_token }}{{ end }}"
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
        # Tailnet Lock: signed once (fpush's sign step, or `fleet sign grocy`); its key lives on this volume.
        volumes       = ["ts-grocy:/var/lib/tailscale"]
        volume_driver = "local"
        network_mode  = "container:grocy-${NOMAD_ALLOC_ID}"
        security_opt  = ["no-new-privileges"]
      }
      env {
        TS_HOSTNAME     = "grocy"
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
           "Web": {"$${TS_CERT_DOMAIN}:443": {"Handlers": {"/": {"Proxy": "http://127.0.0.1:80"}}}}}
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
