# homepage (fleet 77, Ben 2026-12-10 "homepage/heimdall/homarr", 2026-12-11 "2 and 3 please"): one page linking every
# hosted service, at https://home.tail3f0ec6.ts.net, tailnet-only (node "home", tag:svc like budget and changes). Links
# only, no widgets: widgets would need this node to reach the others (a grant from tag:svc), and the links are what
# Ben asked for. Config is this file (templates below); Homepage writes its defaults and logs beside them in local/config.
job "homepage" {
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

  group "homepage" {
    restart {
      attempts = 3
      delay    = "30s"
    }
    task "homepage" {
      driver = "docker"
      config {
        image        = "ghcr.io/gethomepage/homepage:v2.10.0"
        volumes      = ["local/config:/app/config"]
        security_opt = ["no-new-privileges"]
        pids_limit   = 256
      }
      env {
        HOSTNAME               = "127.0.0.1" # only this namespace (the sidecar) reaches it
        PORT                   = "3000"
        HOMEPAGE_ALLOWED_HOSTS = "home.tail3f0ec6.ts.net,home.devproductive.dev"
      }
      template {
        destination = "local/config/settings.yaml"
        data        = <<-YAML
          title: Fleet
          theme: dark
          color: slate
          headerStyle: clean
          hideVersion: true
        YAML
      }
      template {
        destination = "local/config/services.yaml"
        data        = <<-YAML
          - Fleet:
              - Beszel:
                  href: https://beszel.devproductive.dev
                  description: CPU, memory, disk, temperature of every machine
              - Uptime Kuma:
                  href: https://status.devproductive.dev
                  description: is each service up
          - Services:
              - Cal:
                  href: https://cal.devproductive.dev
                  description: bookings
              - Actual Budget:
                  href: https://budget.devproductive.dev
                  description: budget
              - changedetection.io:
                  href: https://changes.devproductive.dev
                  description: watched pages
              - Umami:
                  href: https://stats.devproductive.dev
                  description: site analytics
              - Stirling PDF:
                  href: https://pdf.devproductive.dev
                  description: "PDF tools: merge, split, OCR, convert"
              - Audiobookshelf:
                  href: https://audiobooks.devproductive.dev
                  description: audiobooks
              - Grocy:
                  href: https://grocy.devproductive.dev
                  description: groceries and household stock
              - Mealie:
                  href: https://mealie.devproductive.dev
                  description: recipes, meal plans, shopping lists
              - Ghostfolio:
                  href: https://ghostfolio.devproductive.dev
                  description: net worth and holdings
              - Monica:
                  href: https://monica.devproductive.dev
                  description: "people: contacts, notes, reminders"
              - Navidrome:
                  href: https://music.devproductive.dev
                  description: music (trial)
              - Forgejo:
                  href: https://git.devproductive.dev
                  description: git forge
        YAML
      }
      resources {
        cpu    = 200
        memory = 256
      }
    }
    task "cloudflared" {
      # Public route (fleet 93, Ben 2026-12-19: "Public, behind a login"): https://home.devproductive.dev through Cloudflare
      # Tunnel homepage 4b510ea2 (remotely managed: ingress set by micro over the API), behind Cloudflare Access (one-time PIN,
      # Ben's email only; the Access app existed before the DNS name). Connects out only; reaches only this namespace.
      driver = "docker"
      lifecycle {
        hook    = "poststart"
        sidecar = true
      }
      config {
        image           = "cloudflare/cloudflared:2026.12.0@sha256:cfe98613e211b393c5dd7dfd7adc4d302a16d87d7601b5f193edf343cc1e0254"
        args            = ["tunnel", "--no-autoupdate", "run"]
        network_mode    = "container:homepage-${NOMAD_ALLOC_ID}"
        readonly_rootfs = true
        cap_drop        = ["ALL"]
        security_opt    = ["no-new-privileges"]
        pids_limit      = 64
      }
      template {
        data        = "{{ with nomadVar \"nomad/jobs/homepage\" }}TUNNEL_TOKEN={{ .cf_tunnel_token }}{{ end }}"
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
        # Tailnet Lock: signed once on micro (`fleet sign home`); its key lives on this volume.
        volumes       = ["ts-home:/var/lib/tailscale"]
        volume_driver = "local"
        network_mode  = "container:homepage-${NOMAD_ALLOC_ID}"
        security_opt  = ["no-new-privileges"]
      }
      env {
        TS_HOSTNAME     = "home"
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
           "Web": {"$${TS_CERT_DOMAIN}:443": {"Handlers": {"/": {"Proxy": "http://127.0.0.1:3000"}}}}}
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
