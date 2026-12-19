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
    healthy_deadline = "9m" # counts the image pull: cal's 308 MB took 4.5 min on media-center (fpush 2026-12-16 21:48 failed)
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
    task "cloudflared" {
      # Public route (fleet 93, Ben 2026-12-19: "Public, behind a login"): https://status.devproductive.dev through Cloudflare
      # Tunnel uptime-kuma 9754090b (remotely managed: ingress set by micro over the API), behind Cloudflare Access (one-time PIN,
      # Ben's email only; the Access app existed before the DNS name). Connects out only; reaches only this namespace.
      driver = "docker"
      lifecycle {
        hook    = "poststart"
        sidecar = true
      }
      config {
        image           = "cloudflare/cloudflared:2026.12.0@sha256:cfe98613e211b393c5dd7dfd7adc4d302a16d87d7601b5f193edf343cc1e0254"
        args            = ["tunnel", "--no-autoupdate", "run"]
        network_mode    = "container:uptime-kuma-${NOMAD_ALLOC_ID}"
        readonly_rootfs = true
        cap_drop        = ["ALL"]
        security_opt    = ["no-new-privileges"]
        pids_limit      = 64
      }
      template {
        data        = "{{ with nomadVar \"nomad/jobs/uptime-kuma\" }}TUNNEL_TOKEN={{ .cf_tunnel_token }}{{ end }}"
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
        image        = "tailscale/tailscale:v1.106.5"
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
    # AutoKuma (fleet 39, Ben 2026-12-12 "Reliability: all four", item 4): one Kuma monitor per job that has a tailnet
    # name (TS_HOSTNAME), from the files below; fpush's pre-flight warns when a job's name has no file here. It logs in
    # as Kuma's admin (nomad/jobs kuma_user, kuma_password), in Kuma's network namespace like the tailscale sidecar.
    # Proxy 1 = socks5h://localhost:1055 (MagicDNS names resolve); notification 1 ("uptime kuma ntfy") = Ben's alerts,
    # by id: notification_name_list takes only AutoKuma's own ids (a hand-made name skips the monitor: 2026-12-12).
    # A file removed: its monitor goes after a day (on_delete).
    task "autokuma" {
      driver = "docker"
      lifecycle {
        hook    = "poststart"
        sidecar = true
      }
      config {
        image         = "ghcr.io/bigboot/autokuma:2.0.0"
        volumes       = ["autokuma:/data"]
        volume_driver = "local" # a docker named volume: AutoKuma keeps which monitors it made (v1.0.0+)
        network_mode  = "container:uptime-kuma-${NOMAD_ALLOC_ID}"
        security_opt  = ["no-new-privileges"]
      }
      env {
        AUTOKUMA__KUMA__URL                = "http://127.0.0.1:3001"
        AUTOKUMA__DOCKER__ENABLED          = "false"
        AUTOKUMA__STATIC_MONITORS          = "/local/monitors"
        AUTOKUMA__ON_DELETE                = "delete"
        AUTOKUMA__DELETE_GRACE_PERIOD      = "86400"
      }
      template {
        data        = "{{ with nomadVar \"nomad/jobs\" }}AUTOKUMA__KUMA__USERNAME={{ .kuma_user }}\nAUTOKUMA__KUMA__PASSWORD={{ .kuma_password }}{{ end }}"
        destination = "secrets/kuma.env"
        env         = true
      }
      template {
        data        = <<-JSON
          {"type": "http", "name": "budget.tail3f0ec6.ts.net", "url": "https://budget.tail3f0ec6.ts.net", "interval": 60,
           "proxy_id": 1, "notification_id_list": {"1": true} }
        JSON
        destination = "local/monitors/budget.json"
      }
      template { # micro's nightly backup: chore-run pings it on an ok run (micro's ~/.config/fleet/chore-push), so a
        # missed or failed night alarms by the next morning (Ben 2026-12-18, fleet 39 Q3: 2 failed nights of 7, both found
        # late). Token in the job's own variable: a change to nomad/jobs would restart every job that reads it.
        data        = <<-JSON
          {"type": "push", "name": "chore backup (micro)", "interval": 93600,
           "push_token": "{{ with nomadVar "nomad/jobs/uptime-kuma" }}{{ .backup_push_token }}{{ end }}",
           "notification_id_list": {"1": true} }
        JSON
        destination = "local/monitors/backup-micro.json"
      }
      template {
        data        = <<-JSON
          {"type": "http", "name": "prices.tail3f0ec6.ts.net", "url": "https://prices.tail3f0ec6.ts.net", "interval": 60,
           "proxy_id": 1, "notification_id_list": {"1": true} }
        JSON
        destination = "local/monitors/prices.json"
      }
      template {
        data        = <<-JSON
          {"type": "http", "name": "beszel.tail3f0ec6.ts.net", "url": "https://beszel.tail3f0ec6.ts.net", "interval": 60,
           "proxy_id": 1, "notification_id_list": {"1": true} }
        JSON
        destination = "local/monitors/beszel.json"
      }
      template {
        data        = <<-JSON
          {"type": "http", "name": "cal.tail3f0ec6.ts.net", "url": "https://cal.tail3f0ec6.ts.net", "interval": 60,
           "proxy_id": 1, "notification_id_list": {"1": true} }
        JSON
        destination = "local/monitors/cal.json"
      }
      template {
        data        = <<-JSON
          {"type": "http", "name": "changes.tail3f0ec6.ts.net", "url": "https://changes.tail3f0ec6.ts.net", "interval": 60,
           "proxy_id": 1, "notification_id_list": {"1": true} }
        JSON
        destination = "local/monitors/changes.json"
      }
      template {
        data        = <<-JSON
          {"type": "http", "name": "home.tail3f0ec6.ts.net", "url": "https://home.tail3f0ec6.ts.net", "interval": 60,
           "proxy_id": 1, "notification_id_list": {"1": true} }
        JSON
        destination = "local/monitors/home.json"
      }
      template {
        data        = <<-JSON
          {"type": "http", "name": "umami.tail3f0ec6.ts.net", "url": "https://umami.tail3f0ec6.ts.net", "interval": 60,
           "proxy_id": 1, "notification_id_list": {"1": true} }
        JSON
        destination = "local/monitors/umami.json"
      }
      template {
        # Public route (Cloudflare Tunnel, fleet 77): no proxy, so it checks the path visitors take.
        data        = <<-JSON
          {"type": "http", "name": "cal.devproductive.dev", "url": "https://cal.devproductive.dev", "interval": 60,
           "notification_id_list": {"1": true} }
        JSON
        destination = "local/monitors/cal-public.json"
      }
      template {
        # Public route (Cloudflare Tunnel, fleet 77): no proxy, so it checks the path visitors take.
        data        = <<-JSON
          {"type": "http", "name": "stats.devproductive.dev", "url": "https://stats.devproductive.dev", "interval": 60,
           "notification_id_list": {"1": true} }
        JSON
        destination = "local/monitors/stats-public.json"
      }
      template {
        data        = <<-JSON
          {"type": "http", "name": "pdf.tail3f0ec6.ts.net", "url": "https://pdf.tail3f0ec6.ts.net", "interval": 60,
           "proxy_id": 1, "notification_id_list": {"1": true} }
        JSON
        destination = "local/monitors/pdf.json"
      }
      template {
        data        = <<-JSON
          {"type": "http", "name": "audiobooks.tail3f0ec6.ts.net", "url": "https://audiobooks.tail3f0ec6.ts.net", "interval": 60,
           "proxy_id": 1, "notification_id_list": {"1": true} }
        JSON
        destination = "local/monitors/audiobooks.json"
      }
      template {
        data        = <<-JSON
          {"type": "http", "name": "grocy.tail3f0ec6.ts.net", "url": "https://grocy.tail3f0ec6.ts.net", "interval": 60,
           "proxy_id": 1, "notification_id_list": {"1": true} }
        JSON
        destination = "local/monitors/grocy.json"
      }
      template {
        data        = <<-JSON
          {"type": "http", "name": "hindsight.tail3f0ec6.ts.net", "url": "https://hindsight.tail3f0ec6.ts.net", "interval": 60,
           "proxy_id": 1, "notification_id_list": {"1": true} }
        JSON
        destination = "local/monitors/hindsight.json"
      }
      template {
        data        = <<-JSON
          {"type": "http", "name": "music.tail3f0ec6.ts.net", "url": "https://music.tail3f0ec6.ts.net", "interval": 60,
           "proxy_id": 1, "notification_id_list": {"1": true} }
        JSON
        destination = "local/monitors/music.json"
      }
      template {
        data        = <<-JSON
          {"type": "http", "name": "mealie.tail3f0ec6.ts.net", "url": "https://mealie.tail3f0ec6.ts.net", "interval": 60,
           "proxy_id": 1, "notification_id_list": {"1": true} }
        JSON
        destination = "local/monitors/mealie.json"
      }
      template {
        data        = <<-JSON
          {"type": "http", "name": "ghostfolio.tail3f0ec6.ts.net", "url": "https://ghostfolio.tail3f0ec6.ts.net", "interval": 60,
           "proxy_id": 1, "notification_id_list": {"1": true} }
        JSON
        destination = "local/monitors/ghostfolio.json"
      }
      template {
        data        = <<-JSON
          {"type": "http", "name": "monica.tail3f0ec6.ts.net", "url": "https://monica.tail3f0ec6.ts.net/login", "interval": 60,
           "proxy_id": 1, "notification_id_list": {"1": true} }
        JSON
        destination = "local/monitors/monica.json"
      }
      template {
        data        = <<-JSON
          {"type": "http", "name": "git.tail3f0ec6.ts.net", "url": "https://git.tail3f0ec6.ts.net", "interval": 60,
           "proxy_id": 1, "notification_id_list": {"1": true} }
        JSON
        destination = "local/monitors/git.json"
      }

      template {
        # CI heartbeat (Ben 2026-12-18): arch-bootstrap chores/ci-dead pushes up/down every 15 min from beast-arch
        # (its URL in beast-arch's ~/.config/fleet/ci-push; token = Nomad var nomad/jobs/uptime-kuma ci_push_token).
        data        = <<-JSON
          {"type": "push", "name": "CI", "interval": 1800,
           "push_token": "{{ with nomadVar "nomad/jobs/uptime-kuma" }}{{ .ci_push_token }}{{ end }}",
           "notification_id_list": {"1": true} }
        JSON
        destination = "local/monitors/ci.json"
      }
      template {
        data        = <<-JSON
          {"type": "http", "name": "status.tail3f0ec6.ts.net", "url": "https://status.tail3f0ec6.ts.net", "interval": 60,
           "proxy_id": 1, "notification_id_list": {"1": true} }
        JSON
        destination = "local/monitors/status.json"
      }
      resources {
        cpu    = 100
        memory = 128
      }
    }
  }
}
