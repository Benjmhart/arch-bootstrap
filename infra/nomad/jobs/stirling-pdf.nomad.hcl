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
    healthy_deadline = "5m"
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
        image         = "stirlingtools/stirling-pdf:3.6.0@sha256:e24e3c603598dd45ca54a50d6e82a8cafb211e7bd3bc1e4530e404d4d8f8d6b1"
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
    task "tailscale" {
      driver = "docker"
      lifecycle {
        hook    = "poststart"
        sidecar = true
      }
      config {
        image         = "tailscale/tailscale:v1.106.4"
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
