# changedetection (fleet 77, Ben 2026-12-10): tailnet-only at https://changes.tail3f0ec6.ts.net. No published port: a tailscale sidecar
# shares the app's network namespace and serves its port over HTTPS as node "changes" (tag:svc, reaches nothing).
# Needs: tailnet HTTPS certificates on; the Nomad variable nomad/jobs ts_svc_key (reusable, ephemeral, pre-approved,
# tag:svc auth key; Ben makes it). Data: docker volume changedetection on media-center (pinned there).
job "changedetection" {
  datacenters = ["home"]
  constraint {
    attribute = "${node.unique.name}"
    value     = "media-center"
  }
  group "changedetection" {
    restart {
      attempts = 3
      delay    = "30s"
    }
    task "changedetection" {
      driver = "docker"
      config {
        image        = "ghcr.io/dgtlmoon/changedetection.io:0.71.1"
        volumes      = ["changedetection:/datastore"]
        security_opt = ["no-new-privileges"]
        pids_limit   = 512
      }
      env {
        BASE_URL = "https://changes.tail3f0ec6.ts.net"
      }
      resources {
        cpu    = 500
        memory = 768
      }
    }
    task "tailscale" {
      driver = "docker"
      lifecycle {
        hook    = "poststart"
        sidecar = true
      }
      config {
        image        = "tailscale/tailscale:v1.106.4"
        network_mode = "container:changedetection-${NOMAD_ALLOC_ID}"
        security_opt = ["no-new-privileges"]
      }
      env {
        TS_HOSTNAME     = "changes"
        TS_EXTRA_ARGS   = "--advertise-tags=tag:svc"
        TS_STATE_DIR    = "/alloc/data/tailscale"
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
           "Web": {"$${TS_CERT_DOMAIN}:443": {"Handlers": {"/": {"Proxy": "http://127.0.0.1:5000"}}}}}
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
