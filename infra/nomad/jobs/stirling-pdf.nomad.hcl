# stirling-pdf (fleet 77, Ben 2026-12-10: "yes to stirling pdf"): PDF tools (merge, split, OCR, convert) at
# https://pdf.tail3f0ec6.ts.net, tailnet-only (node "pdf", tag:svc). No login: the tailnet is the gate. The image's
# init starts as root, chowns its dirs and drops to stirlingpdfuser (uid 1000) itself, so it keeps docker's default
# capabilities and a writable rootfs. Files are processed and returned, not kept. Data: volume stirling-pdf (settings.yml
# only; not backed up: nothing Ben makes lives there).
job "stirling-pdf" {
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

  group "stirling-pdf" {
    restart {
      attempts = 3
      delay    = "30s"
    }
    task "stirling-pdf" {
      driver = "docker"
      config {
        image         = "stirlingtools/stirling-pdf:3.6.1@sha256:50d14668b3354152f5f8ed50be3daef98225cf6266a9531c131f15f580281055"
        volumes       = ["stirling-pdf:/configs"]
        volume_driver = "local"
        security_opt  = ["no-new-privileges"]
        pids_limit    = 512
      }
      env {
        SERVER_ADDRESS         = "127.0.0.1" # only this namespace (the sidecar) reaches it
        SECURITY_ENABLELOGIN   = "false"
        SYSTEM_ENABLEANALYTICS = "false"
      }
      resources {
        cpu    = 1000
        memory = 2048 # Java + LibreOffice + OCR; the image sizes its heap from this limit
      }
    }
    task "cloudflared" {
      # Public route (fleet 93, Ben 2026-12-19: "Public, behind a login"): https://pdf.devproductive.dev through Cloudflare
      # Tunnel stirling-pdf edd69d2f (remotely managed: ingress set by micro over the API), behind Cloudflare Access (one-time PIN,
      # Ben's email only; the Access app existed before the DNS name). Connects out only; reaches only this namespace.
      driver = "docker"
      lifecycle {
        hook    = "poststart"
        sidecar = true
      }
      config {
        image           = "cloudflare/cloudflared:2026.12.0@sha256:cfe98613e211b393c5dd7dfd7adc4d302a16d87d7601b5f193edf343cc1e0254"
        args            = ["tunnel", "--no-autoupdate", "run"]
        network_mode    = "container:stirling-pdf-${NOMAD_ALLOC_ID}"
        readonly_rootfs = true
        cap_drop        = ["ALL"]
        security_opt    = ["no-new-privileges"]
        pids_limit      = 64
      }
      template {
        data        = "{{ with nomadVar \"nomad/jobs/stirling-pdf\" }}TUNNEL_TOKEN={{ .cf_tunnel_token }}{{ end }}"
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
        # Tailnet Lock: signed once (fpush's sign step, or `fleet sign pdf`); its key lives on this volume.
        volumes       = ["ts-stirling-pdf:/var/lib/tailscale"]
        volume_driver = "local"
        network_mode  = "container:stirling-pdf-${NOMAD_ALLOC_ID}"
        security_opt  = ["no-new-privileges"]
      }
      env {
        TS_HOSTNAME     = "pdf"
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
           "Web": {"$${TS_CERT_DOMAIN}:443": {"Handlers": {"/": {"Proxy": "http://127.0.0.1:8080"}}}}}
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
