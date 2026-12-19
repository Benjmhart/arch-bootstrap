# forgejo (fleet 92, Ben 2026-12-17: "i would also like to host a gitea instance", picked Forgejo, the community fork):
# a git forge, tailnet-only at https://git.tail3f0ec6.ts.net (node "git", tag:svc). Git over HTTPS only: the tailnet
# grants Ben's machines tcp:443 to tag:svc and nothing else, so no SSH (DISABLE_SSH; adding it needs a policy grant).
# SQLite; INSTALL_LOCK skips the web installer. The first account registered became the admin (benjmhart, 2026-12-18);
# sign-up is closed since (DISABLE_REGISTRATION); more users only by the admin. Rootless image (uid 1000). Data: volumes forgejo-data (repos,
# SQLite) and forgejo-config (app.ini with the generated secret keys: needed to read 2FA and tokens after a restore);
# service-backup carries both.
job "forgejo" {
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

  group "forgejo" {
    restart {
      attempts = 3
      delay    = "30s"
    }
    task "forgejo" {
      driver = "docker"
      config {
        image         = "codeberg.org/forgejo/forgejo:17.0.3-rootless"
        volumes       = ["forgejo-data:/var/lib/gitea", "forgejo-config:/etc/gitea"]
        volume_driver = "local" # a docker named volume; without it Nomad mounts <alloc>/<task>/<name>, lost with the alloc
        security_opt  = ["no-new-privileges"]
        pids_limit    = 512
      }
      env {
        FORGEJO__database__DB_TYPE       = "sqlite3"
        FORGEJO__server__DOMAIN          = "git.tail3f0ec6.ts.net"
        FORGEJO__server__ROOT_URL        = "https://git.tail3f0ec6.ts.net/"
        FORGEJO__server__HTTP_ADDR       = "127.0.0.1"
        FORGEJO__server__HTTP_PORT       = "3000"
        FORGEJO__server__DISABLE_SSH     = "true"
        FORGEJO__server__START_SSH_SERVER = "false"
        FORGEJO__security__INSTALL_LOCK  = "true"
        FORGEJO__service__REQUIRE_SIGNIN_VIEW = "true"
        FORGEJO__service__DISABLE_REGISTRATION = "true" # Ben's admin account exists (benjmhart, 2026-12-18)
        FORGEJO__log__LEVEL              = "Warn"
      }
      resources {
        cpu    = 500
        memory = 512
      }
    }
    task "cloudflared" {
      # Public route (fleet 93, Ben 2026-12-19: "Public, behind a login"): https://git.devproductive.dev through Cloudflare
      # Tunnel forgejo 652edada (remotely managed: ingress set by micro over the API), behind Cloudflare Access (one-time PIN,
      # Ben's email only; the Access app existed before the DNS name). Connects out only; reaches only this namespace.
      driver = "docker"
      lifecycle {
        hook    = "poststart"
        sidecar = true
      }
      config {
        image           = "cloudflare/cloudflared:2026.12.0@sha256:cfe98613e211b393c5dd7dfd7adc4d302a16d87d7601b5f193edf343cc1e0254"
        args            = ["tunnel", "--no-autoupdate", "run"]
        network_mode    = "container:forgejo-${NOMAD_ALLOC_ID}"
        readonly_rootfs = true
        cap_drop        = ["ALL"]
        security_opt    = ["no-new-privileges"]
        pids_limit      = 64
      }
      template {
        data        = "{{ with nomadVar \"nomad/jobs/forgejo\" }}TUNNEL_TOKEN={{ .cf_tunnel_token }}{{ end }}"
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
        # Tailnet Lock: a node must be signed once (fpush signs it); its key lives on this volume so a restart or
        # reschedule on media-center keeps the signed node (not ephemeral).
        volumes       = ["ts-forgejo:/var/lib/tailscale"]
        volume_driver = "local"
        network_mode  = "container:forgejo-${NOMAD_ALLOC_ID}"
        security_opt  = ["no-new-privileges"]
      }
      env {
        TS_HOSTNAME     = "git"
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
