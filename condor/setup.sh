#!/bin/bash
# condor/setup.sh ROLE CM TARBALL [RUNNER_TGZ] -- as root, from arch-bootstrap's setup_condor (station-maintenance fleet 64).
# ROLE cm (central manager + submit + execute: beast-arch), execute, or submit (submit only: media-center, fleet 64).
# CM = the central manager's tailnet address.
# TARBALL = the HTCondor tarball, already signature- and checksum-checked by the caller. RUNNER_TGZ = the GitHub Actions
# runner (checked too): execute hosts run CI as the `ci` user from /opt/actions-runner.
# Changes only what differs, and never restarts a running condor (that would evict its jobs): config changes go in by
# condor_reconfig. Prints one line per change; nothing when all is current.
set -euo pipefail
role=$1 cm=$2 tgz=$3 rtgz=${4:-}
here=$(cd "$(dirname "$0")" && pwd) h=$(uname -n) me=$(tailscale ip -4)
said() { echo "condor: $*"; }
# put FILE MODE (content on stdin): write when different; exit 1 = unchanged
put() { local t; t=$(mktemp); cat > "$t"; if cmp -s "$t" "$1"; then rm -f "$t"; return 1; fi
  install -D -m "$2" "$t" "$1"; rm -f "$t"; said "wrote $1"; }

# 1. the release: /opt/<top>, /opt/condor -> it. awk, not head: head SIGPIPEs tar under pipefail (2026-12-04).
top=$(tar -tzf "$tgz" | awk -F/ 'NR == 1 {print $1}')
[ -d "/opt/$top" ] || { tar -xzf "$tgz" -C /opt; said "installed $top"; }
[ "$(readlink /opt/condor)" = "/opt/$top" ] || { ln -sfn "/opt/$top" /opt/condor; said "/opt/condor -> $top"; }
# condor_startd/starter need libselinux.so.1, which Arch lacks; the tarball carries one (2026-12-04).
ldconfig -p | grep -q '^[[:space:]]*libselinux\.so\.1 ' \
  || ln -sfn /opt/condor/usr/x86_64/utils/lib/libselinux.so.1 /opt/condor/usr/lib64/condor/libselinux.so.1
for b in /opt/condor/usr/bin/condor_*; do [ "$(readlink "/usr/local/bin/${b##*/}")" = "$b" ] || ln -sfn "$b" /usr/local/bin/; done
id condor >/dev/null 2>&1 || { useradd --system --user-group --home-dir /var/lib/condor --shell "$(command -v nologin || echo /usr/bin/nologin)" condor; said "user condor"; }
ex=/var/lib/condor/execute   # surfboard's scratch was on its games HDD (sdb) until that drive failed, 2026-12-07 12:21
# A /home of its own (beast-arch: / is a 49 GB LV beside a 1.8 TB /home): job scratch and the ci user's caches go there.
# 2026-12-05 beast-arch's / fell to 4 GB free and every CI job (request_disk 10 GB) stopped matching.
cih=/var/lib/ci fjh=/var/lib/fleetjob
if [ "$ex" = /var/lib/condor/execute ] && [ "$(stat -f -c %i /home)" != "$(stat -f -c %i /var/lib)" ]; then
  ex=/home/condor/execute; cih=/home/ci fjh=/home/fleetjob
fi
install -d -o condor -g condor /var/log/condor /var/lib/condor /var/lib/condor/spool /var/lock/condor "$ex"
install -d -m 755 /etc/condor/config.d; install -d -m 700 /etc/condor/tokens.d /etc/condor/passwords.d

# 2. the CI account and runner (execute hosts; beast-arch is one too). docker: nihongo's tests start a postgres service
# container, root-equivalent, as Ben accepted for the runner user (2026-10-08; again 2026-12-04).
ci=no
ncis=1; [ "$h" = beast-arch ] && ncis=3
# The memory CI may use here, in MB: HTCondor's slots and ci.slice must agree on it (fleet 64, 2026-12-07). HTCondor
# offered beast-arch's whole 32 GB (3 x 12 GB jobs) while ci.slice's MemoryHigh held CI at 10G, so two Rust builds were
# reclaimed into swap for hours (load 360) instead of failing, and the schedd, in ci.slice too, stalled with them
# (condor_q, condor_submit and condor_rm timed out). Now HTCondor hands out cimem (2 x 12 GB jobs; one while Ben is at
# the desk) and each job's own hard limit (memory.max = request_memory) is what stops it; ci.slice's MemoryHigh sits
# 2 GB above as a backstop.
# Memory order (fleet 79, Ben 2026-12-11): the desktop first, served services second, CI last. Per host, GB: RAM minus
# a desk reserve (user.slice MemoryLow) minus a services reserve (system.slice MemoryLow; media-center's Nomad jobs,
# limits ~6.9 GB) minus 1 for the kernel leaves CI's share (cimem). ponytail: fixed numbers; tune here from PSI.
deskgb=; deskmin=; svcgb=; cimem=
case $h in
  beast-arch) deskgb=10 deskmin=4 cimem=20480 ;;   # 31 GB: was 24576 until fleet 79
  surfboard) deskgb=12 cimem=18432 ;;    # 31 GB, games in user.slice
  carbon) deskgb=6 cimem=8192 ;;         # 15 GB laptop: HTCondor offered all of it, in system.slice (6.6 GB seen)
  media-center) svcgb=7 ;;               # 16 GB, submit only: Nomad's containers (docker scopes in system.slice)
esac
if [ -n "$rtgz" ]; then
  ci=yes
  id ci >/dev/null 2>&1 || { useradd --system --create-home --home-dir "$cih" --shell /bin/bash ci; said "user ci"; }
  if [ "$(getent passwd ci | cut -d: -f6)" != "$cih" ]; then   # move it (caches: cargo, mise, npm), only while ci is idle
    if pgrep -u ci -x Runner.Listener >/dev/null || pgrep -u ci -x Runner.Worker >/dev/null; then
      echo "ci home stays on $(getent passwd ci | cut -d: -f6): a CI job is running; run setup again later"
    else
      systemctl stop ci-condor.service 2>/dev/null || true; pkill -u ci || true; sleep 1   # set -e: both fail when idle
      usermod -d "$cih" -m ci && said "ci home -> $cih"
    fi
  fi
  # Not in docker (Ben 2026-12-18, beast-arch 161: "Yes, now"): the docker group is root, and a branch's own ci.yml
  # picks this runner, so any pushed branch was root on the host. CI has no containers now (ci-sandbox says why): GitLab
  # jobs use the custom executor (ci-gitlab-job), and nihongo-smash runs Postgres from the host package.
  id -nG ci | grep -qw docker && { gpasswd -d ci docker >/dev/null; said "ci left docker (root-equivalent)"; }
  rv=$(basename "$rtgz" .tar.gz); rv=${rv##*-}
  if [ "$(cat /opt/actions-runner/.version 2>/dev/null)" != "$rv" ]; then
    rm -rf /opt/actions-runner.new; mkdir -p /opt/actions-runner.new; tar -xzf "$rtgz" -C /opt/actions-runner.new
    echo "$rv" > /opt/actions-runner.new/.version; rm -rf /opt/actions-runner; mv /opt/actions-runner.new /opt/actions-runner
    said "actions runner $rv"
  fi
  chmod 644 /opt/actions-runner/.version   # root's umask made it 600, and ci-runner-job copies the whole folder as ci
  put /usr/local/lib/ci/ci-sandbox 755 < "$here/../ci/ci-sandbox" || true   # every CI job's sandbox (beast-arch 161)
  put /usr/local/lib/ci/ci-runner-job 755 < "$here/../ci/ci-runner-job" || true
  put /usr/local/lib/ci/ci-gitlab-job 755 < "$here/../ci/ci-gitlab-job" || true   # GitLab jobs (fleet 64, 2026-12-05)
  # ci-condor (on the cm) hands GitLab jobs this host's project-runner token (glrt-, from gitlab-runner's own config);
  # never printed. Absent: GitLab lines in the repos file just log an error.
  if [ "$role" = cm ] && [ -r /etc/gitlab-runner/config.toml ]; then
    glt=$(sed -n 's/^ *token = "\(glrt-[^"]*\)".*/\1/p' /etc/gitlab-runner/config.toml | head -1)
    if [ -n "$glt" ] && [ "$(cat /etc/ci-condor/gitlab-runner-token 2>/dev/null)" != "$glt" ]; then
      install -d -m 755 /etc/ci-condor
      printf '%s\n' "$glt" | install -m 600 -o ci -g ci /dev/stdin /etc/ci-condor/gitlab-runner-token && said "gitlab runner token for ci-condor"
    fi
  fi
  command -v rustup >/dev/null && ! runuser -u ci -- rustup default >/dev/null 2>&1 && { runuser -u ci -- rustup -q default stable; said "ci: rust stable"; }
fi

# 2b. the job user (fleet 85, Ben 2026-12-14: "jobs should be sandboxed, but can keep a cache between runs"): every job
# but CI's runs as fleetjob, not as its owner, so an agent's fleet-run command cannot reach ben's files (/home/ben is
# 700). Its home keeps the caches between runs (fleet-run's cargo targets, rustup toolchains). No docker group.
# ponytail: media-center's jobs (UID domain media) run as fleetjob too and could leave something in its caches for a
# later fleet-run job; a separate user per UID domain if that host's jobs ever do more than encodes.
if [ "$role" != submit ]; then
  id fleetjob >/dev/null 2>&1 || { useradd --system --create-home --home-dir "$fjh" --shell "$(command -v nologin || echo /usr/bin/nologin)" fleetjob; said "user fleetjob"; }
  chmod 700 "$fjh"
  command -v rustup >/dev/null && ! runuser -u fleetjob -- rustup default >/dev/null 2>&1 && { runuser -u fleetjob -- rustup -q default stable; said "fleetjob: rust stable"; }
  # fleet-run --vm (fleet 97, Ben 2026-12-22): the job's command in a throwaway KVM guest. tools/fleet-vm/image builds
  # the guest (no root) on beast-arch, which has the live ISO; the submitting user keeps /var/lib/fleet-vm current
  # with rsync (fleetjob only reads it). FleetVM below needs /dev/kvm, qemu and that folder.
  if [ -e /dev/kvm ] && [ ! -e /etc/condor/cloud-node ] && command -v qemu-system-x86_64 >/dev/null; then
    put /usr/local/lib/fleet-vm/run 755 < "$here/../tools/fleet-vm/run" || true
    if [ -n "${SUDO_USER:-}" ] && [ ! -d /var/lib/fleet-vm ]; then
      install -d -m 755 -o "$SUDO_USER" -g "$SUDO_USER" /var/lib/fleet-vm; said "/var/lib/fleet-vm for $SUDO_USER"
    fi
  fi
  # A cloud node (AlmaLinux, no rustup package): build tools from dnf, Rust from rustup-init into fleetjob's home,
  # checked against its published sha256 (fleet 82: az1 had no compiler at all, 2026-12-14).
  if [ -e /etc/condor/cloud-node ] && command -v dnf >/dev/null; then
    rpm -q git gcc clang >/dev/null 2>&1 || { dnf install -y -q git gcc clang >/dev/null && said "cloud: git gcc clang" || said "cloud: FAILED dnf install git gcc clang"; }
    # mold: castiron links with it (.cargo/config.toml); only EPEL has it for AlmaLinux 10
    rpm -q mold >/dev/null 2>&1 || { dnf install -y -q epel-release >/dev/null && dnf install -y -q mold >/dev/null && said "cloud: mold (EPEL)" || said "cloud: FAILED dnf install mold (EPEL)"; }
    # CI here too (Ben 2026-12-19, fleet 82: "yes. set it up use RPM fusion"; castiron only, the repos line's `cloud`):
    # ci-sandbox's bwrap/pasta/nft; ffmpeg, which castiron's tests run, only from RPM Fusion on EL (needs EPEL + CRB);
    # mise, which installs castiron's pinned rust/node/deno/pnpm into ~ci, a pinned release checked against its sha256.
    rpm -q bubblewrap passt nftables >/dev/null 2>&1 || { dnf install -y -q bubblewrap passt nftables >/dev/null && said "cloud: bubblewrap passt nftables" || said "cloud: FAILED dnf install bubblewrap passt nftables"; }
    if ! rpm -q ffmpeg >/dev/null 2>&1; then
      dnf config-manager --set-enabled crb >/dev/null 2>&1 || true
      rpm -q rpmfusion-free-release >/dev/null 2>&1 || dnf install -y -q "https://mirrors.rpmfusion.org/free/el/rpmfusion-free-release-$(rpm -E %rhel).noarch.rpm" >/dev/null || said "cloud: FAILED RPM Fusion release"
      dnf install -y -q ffmpeg >/dev/null && said "cloud: ffmpeg (RPM Fusion)" || said "cloud: FAILED dnf install ffmpeg"
    fi
    # bwrap with --overlay-src (ci-sandbox's ~ci overlay; bubblewrap 0.11+): EL10 ships 0.10.0, so upstream's release,
    # pinned and checked, built into /usr/local/bin, which ci-sandbox prefers (fleet-run 16811 on az1, 2026-12-23)
    bv=0.13.1 bsum=0e85c8702248b8dd64144f594147553650cdd0e4c951690345faace79c217c4d
    if [ "$(/usr/local/bin/bwrap --version 2>/dev/null)" != "bubblewrap $bv" ]; then
      t=$(mktemp -d)
      { rpm -q meson ninja-build libcap-devel >/dev/null 2>&1 || dnf install -y -q meson ninja-build libcap-devel >/dev/null; } &&
        curl -fsSL -o "$t/b.tar.xz" "https://github.com/containers/bubblewrap/releases/download/v$bv/bubblewrap-$bv.tar.xz" &&
        echo "$bsum  $t/b.tar.xz" | sha256sum -c --quiet && tar -C "$t" -xf "$t/b.tar.xz" &&
        (cd "$t/bubblewrap-$bv" && meson setup _b -Dselinux=disabled -Dman=disabled -Dtests=false >/dev/null && ninja -C _b >/dev/null) &&
        install -m 755 "$t/bubblewrap-$bv/_b/bwrap" /usr/local/bin/bwrap && said "cloud: bwrap $bv" || said "cloud: bwrap $bv FAILED (deps, download, checksum or build)"
      rm -rf "$t"
    fi
    mv=2026.12.10 msum=9de5b9bcd0b7e06762581ec0294a6b3bca49da30833a63256287a6ef87572470
    if [ "$(/usr/local/bin/mise --version 2>/dev/null | cut -d' ' -f1)" != "$mv" ]; then
      t=$(mktemp)
      curl -fsSL -o "$t" "https://github.com/jdx/mise/releases/download/v$mv/mise-v$mv-linux-x64" && echo "$msum  $t" | sha256sum -c --quiet &&
        install -m 755 "$t" /usr/local/bin/mise && said "cloud: mise $mv" || said "cloud: mise FAILED (download or checksum)"
      rm -f "$t"
    fi
    if [ ! -x "$fjh/.cargo/bin/rustup" ]; then
      u=https://static.rust-lang.org/rustup/dist/x86_64-unknown-linux-gnu/rustup-init t=$(mktemp -d)
      curl -fsSL -o "$t/rustup-init" "$u" && curl -fsSL "$u.sha256" | awk '{print $1"  rustup-init"}' > "$t/sum" &&
        (cd "$t" && sha256sum -c --quiet sum) && chmod 755 "$t" "$t/rustup-init" &&
        runuser -u fleetjob -- env HOME="$fjh" "$t/rustup-init" -y -q --no-modify-path --profile minimal --default-toolchain stable >/dev/null &&
        said "fleetjob: rustup + stable (cloud)" || said "fleetjob: rustup-init FAILED (checksum or download): no Rust here"
      rm -rf "$t"
    fi
    # --profile minimal has no clippy/rustfmt: bench-desk lint jobs failed "not installed" on az1 (2026-12-23)
    if [ -x "$fjh/.cargo/bin/rustup" ] && ! runuser -u fleetjob -- env HOME="$fjh" "$fjh/.cargo/bin/rustup" component list --installed 2>/dev/null | grep -q '^rustfmt'; then
      runuser -u fleetjob -- env HOME="$fjh" "$fjh/.cargo/bin/rustup" -q component add clippy rustfmt >/dev/null 2>&1 &&
        said "fleetjob: clippy + rustfmt (cloud)" || said "fleetjob: clippy/rustfmt FAILED"
    fi
  fi
fi

# 3. config. Policy: the person at the machine first (desk-busy). Other jobs suspend at once; CI jobs never do: a stopped
# runner stops heart-beating and GitHub fails the job, so they keep running inside ci.slice, whose hold (game-priority:
# 2 CPUs, 8G, 10M disk) keeps the desk and games first. One CI job per host (CiSlots), as surfboard's one-at-a-time rule.
sed 's#^RELEASE_DIR *=.*#RELEASE_DIR = /opt/condor/usr#; s#^LOCAL_CONFIG_DIR *=.*#LOCAL_CONFIG_DIR = /etc/condor/config.d#' \
  /opt/condor/etc/condor/condor_config | put /etc/condor/condor_config 644 && changed=1 || true
{
  echo "# Written by arch-bootstrap (condor/setup.sh, station-maintenance fleet 64). Edit there, not here."
  echo "CONDOR_HOST = $cm"; echo "NETWORK_INTERFACE = $me"; echo "USE_SHARED_PORT = True"
  if [ "$role" = submit ]; then
    # Isolated (Ben 2026-12-10): media-center's jobs run as nobody on the execute hosts (another UID_DOMAIN than
    # theirs), so its torrent client, which runs as ben there, cannot reach ben's account elsewhere. Its daemons check
    # tokens against its own key (MEDIA): the pool's key never leaves beast-arch. Its pool token is scoped to a schedd
    # (ADVERTISE_SCHEDD/MASTER, READ): it cannot pose as an execute host and receive CI jobs.
    # ponytail: holds against a user-level compromise; root on media-center could still forge a job's UID domain.
    echo "UID_DOMAIN = media"; echo "SEC_TOKEN_ISSUER_KEY = MEDIA"
  else echo "UID_DOMAIN = fleet"; echo "TRUST_UID_DOMAIN = True"; echo "SOFT_UID_DOMAIN = True"; fi
  echo "FILESYSTEM_DOMAIN = \$(FULL_HOSTNAME)"; echo "EXECUTE = $ex"
  if [ "$role" = cm ]; then echo "use role:get_htcondor_central_manager"; echo "use role:submit"; echo "use role:execute"
  elif [ "$role" = submit ]; then echo "use role:get_htcondor_submit"
  else echo "use role:get_htcondor_execute"; fi
  [ "$role" = submit ] || echo "use FEATURE : PartitionableSlot"
  # Owner is the schedd's, from the submitter's authenticated identity: a job cannot claim "ci" by setting an attribute.
  [ "$role" = submit ] || { echo 'STARTER_ALLOW_RUNAS_OWNER = (TARGET.Owner =?= "ci")'; echo "NOBODY_SLOT_USER = fleetjob"; }   # SLOT1_USER missed dynamic slots: jobs ran as nobody (az1, 2026-12-14)
  echo "FleetHost = \"$h\""; echo "HasKVM = $([ -e /dev/kvm ] && echo True || echo False)"
  echo "HasTestVMs = $([ "$h" = surfboard ] && echo True || echo False)"; echo "HasCI = $([ $ci = yes ] && echo True || echo False)"
  echo "FleetVM = $([ -x /usr/local/lib/fleet-vm/run ] && [ -s /var/lib/fleet-vm/image.raw ] && echo True || echo False)"   # fleet-run --vm; the image, not just its dir: carbon advertised an empty one (2026-12-24); a host sees its first image at the next setup
  # CI jobs at once (each asks 4 CPUs, 8 GB): beast-arch (16 CPUs) ran three repo runners side by side before HTCondor;
  # one slot made every repo's jobs queue behind each other (2026-12-04, fleet 64). The laptops: one.
  echo "MACHINE_RESOURCE_CiSlots = $ncis"
  # The RX 580 for queued GPU jobs (fleet-run --gpu: request_Rx580 = 1), only while nobody is at the desk: it drives
  # Ben's screens (fleet 82, Ben 2026-12-13). /dev/dri/renderD128 is 0666, so a job as ben or nobody can open it.
  [ "$h" = beast-arch ] && echo "MACHINE_RESOURCE_Rx580 = 1"
  [ -n "$cimem" ] && echo "MEMORY = $cimem"
  echo "STARTD_ATTRS = \$(STARTD_ATTRS) FleetHost HasKVM HasTestVMs HasCI FleetVM"
  cat <<'POL'
STARTD_CRON_JOBLIST = $(STARTD_CRON_JOBLIST) DESK
STARTD_CRON_DESK_EXECUTABLE = /bin/cat
STARTD_CRON_DESK_ARGS = /run/condor-desk/busy
STARTD_CRON_DESK_PERIOD = 5s
STARTD_CRON_DESK_MODE = periodic
FleetTimer = (time() - EnteredCurrentActivity)
# A GPU job (request_Rx580) starts only with the desk idle and is vacated, not suspended, the moment it is not: a
# stopped process would keep its VRAM while Ben games (fleet 82, Ben 2026-12-13). Vacated = back to the queue.
FleetGpuJob = ((TARGET.RequestRx580 > 0) =?= True)
WANT_SUSPEND = (TARGET.IsCI =!= True) && ($(FleetGpuJob) =!= True)
WANT_VACATE = True
# At the desk (soft busy): CI starts only while no other CI job runs here (TotalSlotCiSlots - CiSlots = in use), so a
# present Ben shares the machine with one CI job, not three (fleet 39, Ben 2026-12-07; beast-arch load 377 at 21:17).
# Agents' builds and tests (fleet-run, +FleetRun) start at the desk too, as CI does, and suspend only for a hard reason (a
# game): they run in ci.slice under the same memory budget and yield the CPU to Ben (fleet 64, Ben 2026-12-07: "let's
# get this working": agents' heavy work goes through HTCondor, so it waits for the desk no more than CI does).
# CI at the desk only if it asks for at most DeskCiMemMB (ci-condor's request_memory: 1.5x the repo's peak): Ben
# 2026-12-17 (beast-arch 82, after the 11:13 stall): "ci can run, but only tasks that won't compete with my user session
# for memory". Bigger CI jobs wait for an idle desk or go to a host nobody is at.
DeskCiMemMB = 4096
START = ((DeskBusy =!= True) || ((DeskHard =!= True) && ((TARGET.FleetRun =?= True) || ((TARGET.IsCI =?= True) && ((TotalSlotCiSlots - CiSlots) < 1) && (TARGET.RequestMemory <= $(DeskCiMemMB)))))) && ((DeskBusy =!= True) || ($(FleetGpuJob) =!= True))
SUSPEND = (DeskBusy =?= True) && (TARGET.IsCI =!= True) && ((TARGET.FleetRun =!= True) || (DeskHard =?= True))
CONTINUE = (DeskBusy =!= True) && ($(FleetTimer) > 300)
PREEMPT = ((Activity == "Suspended") && ($(FleetTimer) > 1800)) || ((DeskBusy =?= True) && $(FleetGpuJob))
KILL = (Activity == "Vacating") && ($(FleetTimer) > 600)
MAXJOBRETIREMENTTIME = ifThenElse(TARGET.IsCI =?= True, 7200, 0)
POL
  # A cloud node (tools/cloud-condor) is a bare AlmaLinux box: no cargo, godot, ffmpeg, git or docker (az1, 2026-12-14).
  # It takes jobs asked for by name (fleet-run --host NAME sets FleetHostWanted) and Rust jobs (fleet-run sets FleetRust
  # for a cargo command in a repo with a Cargo.toml; Ben 2026-12-14, fleet 82: "Rust jobs automatically"). Nothing else:
  # it has no Godot or ffmpeg, and the negotiator, which prefers hosts with no desk, would send those there to fail.
  # CI jobs too when their repos line says `cloud` (ci-condor +CiCloud; Ben 2026-12-19: castiron).
  [ -e /etc/condor/cloud-node ] && echo 'START = ($(START)) && ((TARGET.FleetHostWanted =?= FleetHost) || (TARGET.FleetRust =?= true) || (TARGET.CiCloud =?= true))'
  # Ben's sessions may remove any job, CI's included, without sudo (fleet 64, Ben 2026-12-07, option a: agents clear a
  # stuck queue themselves instead of waiting for his `sudo condor_rm`).
  # Where a job goes (fleet 79, Ben 2026-12-11: "prefer idle machines, or where there isn't a user actively working"):
  # a host nobody is at first (DeskBusy, from desk-busy), then the least loaded per CPU, then HTCondor's defaults
  # (an unclaimed slot, the smallest fit). Before: beast-arch, the desk, ran 52 % of a week's jobs (3789 of 7244).
  # `if`, not `a && b`: the group's status is the pipeline's under pipefail, and a false last test there skipped
  # `changed=1`, so execute hosts never got condor_reconfig from 2026-12-07 to 12-12 (fleet 79; tests/stage-steps).
  if [ "$role" = cm ]; then echo 'NEGOTIATOR_PRE_JOB_RANK = (100000000 * (DeskBusy =!= True)) - (5000000 * TotalLoadAvg / TotalCpus) + (10000000 * My.Rank) + (1000000 * (RemoteOwner =?= UNDEFINED)) - (100000 * Cpus) - Memory'; fi
  # one running CI job per repo (ci/ci-condor tags each job ci.<repo>; Ben 2026-12-18, beast-arch 161)
  if [ "$role" = cm ]; then echo 'CONCURRENCY_LIMIT_DEFAULT_CI = 1'; fi
  if [ "$role" = cm ] && [ -n "${SUDO_USER:-}" ]; then echo "QUEUE_SUPER_USERS = root, condor, $SUDO_USER"; fi
} | put /etc/condor/config.d/50-fleet.conf 644 && changed=1 || true
# A job the stalled schedd will not kill (2026-12-07: condor_rm left 790/791 running): ci-kill-slot SLOT writes that
# slot's cgroup.kill. Only job slots (slot1_N), only their processes; Ben's user may run it without a password.
put /usr/local/lib/ci/ci-kill-slot 755 <<'K' || true
#!/bin/sh
# ci-kill-slot SLOT (e.g. slot1_2): kill every process of that HTCondor job slot here (arch-bootstrap condor/setup.sh)
case $1 in slot1_[0-9]|slot1_[0-9][0-9]) ;; *) echo "usage: ci-kill-slot slot1_N" >&2; exit 2 ;; esac
n=0; for c in /sys/fs/cgroup/ci.slice/condor.service/htcondor/*_"$1"@*.slice /sys/fs/cgroup/system.slice/condor.service/htcondor/*_"$1"@*.slice; do
  [ -e "$c/cgroup.kill" ] || continue; echo 1 > "$c/cgroup.kill" && n=$((n + 1)) && echo "killed $c"; done
[ $n -gt 0 ] || { echo "no cgroup for $1" >&2; exit 1; }
K
if [ -n "${SUDO_USER:-}" ]; then
  k=$(mktemp); echo "$SUDO_USER ALL=(root) NOPASSWD: /usr/local/lib/ci/ci-kill-slot" > "$k"
  if visudo -cqf "$k"; then cmp -s "$k" /etc/sudoers.d/40-ci-kill-slot || { install -m 440 "$k" /etc/sudoers.d/40-ci-kill-slot; said "sudoers: $SUDO_USER may run ci-kill-slot"; }
  else echo "condor: sudoers line for ci-kill-slot failed visudo: left out"; fi; rm -f "$k"
fi

# 4. units
put /usr/local/lib/condor-desk-busy 755 < "$here/desk-busy" && desk=1 || desk=
put /etc/systemd/system/condor-desk.service 644 <<'U' && units=1 || true
# Written by arch-bootstrap (condor/setup.sh): the desk signal for HTCondor (/run/condor-desk/busy)
[Unit]
Description=HTCondor desk signal: the person at this machine first (fleet 64)
[Service]
ExecStart=/bin/sh /usr/local/lib/condor-desk-busy
Restart=always
RestartSec=10
[Install]
WantedBy=multi-user.target
U
# ci.slice on every execute host (fleet 79): carbon's condor ran in system.slice at full CPU/IO weight. Only where none
# is installed: beast-arch's and surfboard's own ci.slice predate this (fleet 39, surfboard 10) and their loops tune them.
[ "$role" = submit ] || [ -e /etc/systemd/system/ci.slice ] || { put /etc/systemd/system/ci.slice 644 < "$here/../ci/ci.slice" && units=1 || true; }
[ -n "$deskgb" ] && printf '%s\n' "# Written by arch-bootstrap (condor/setup.sh): the desk's memory, reclaimed last (fleet 79)" \
  "[Slice]" "MemoryLow=${deskgb}G" ${deskmin:+"MemoryMin=${deskmin}G"} | put /etc/systemd/system/user.slice.d/50-desk-memory.conf 644 && units=1 || true
# The desk reserve is shared out by usage (memory_recursiveprot), so the agents' slice took most of it: on 2026-12-24
# beast-arch's login session (session-N.scope: Xorg, xmonad, browsers) had 4.7G in swap (station-maintenance
# beast-arch 82). 4G of it goes to each login session first; the prefix drop-in reaches every session-N.scope, and it
# works only below a user.slice MemoryLow, so it lives here. ssh sessions get it too, up to what they use.
# deskmin: MemoryLow is only a soft limit (MGLRU puts such a group off once, then reclaims it): on 2026-12-26 beast-arch's
# session lost 94 MB in 5 s at 2.5G of its 4G. MemoryMin is never reclaimed; it too needs the ancestor's.
[ -n "$deskgb" ] && printf '%s\n' "# Written by arch-bootstrap (condor/setup.sh): 4G of the desk reserve for each login session (beast-arch 82)" \
  "[Scope]" "MemoryLow=$(( deskgb < 4 ? deskgb : 4 ))G" ${deskmin:+"MemoryMin=${deskmin}G"} | put /etc/systemd/system/session-.scope.d/50-desk-memory.conf 644 && units=1 || true
[ -n "$svcgb" ] && printf '%s\n' "# Written by arch-bootstrap (condor/setup.sh): served services' memory, reclaimed last (fleet 79)" \
  "[Slice]" "MemoryLow=${svcgb}G" | put /etc/systemd/system/system.slice.d/50-services-memory.conf 644 && units=1 || true
# Wants=, not Requires=: systemd passes a restart of a Required unit on, so restarting the desk loop (when desk-busy
# changes) restarted condor and would kill its jobs (2026-12-04, fleet 64).
{ sed 's#^ExecStart=.*#ExecStart=/opt/condor/usr/sbin/condor_master -f#; s#^EnvironmentFile=.*#Environment=CONDOR_CONFIG=/etc/condor/condor_config#' \
    /opt/condor/usr/lib/systemd/system/condor.service |
  sed 's#^\[Unit\]#[Unit]\nWants=condor-desk.service\nAfter=condor-desk.service#' |
  if [ -e /etc/systemd/system/ci.slice ]; then sed 's#^\[Service\]#[Service]\nSlice=ci.slice#'; else cat; fi
} | put /etc/systemd/system/condor.service 644 && units=1 || true
[ -n "$cimem" ] && [ -e /etc/systemd/system/ci.slice ] && printf '%s\n' "# Written by arch-bootstrap (condor/setup.sh): above HTCondor's MEMORY ($cimem MB), a backstop only (fleet 64)" \
  "[Slice]" "MemoryHigh=$((cimem / 1024 + 2))G" | put /etc/systemd/system/ci.slice.d/condor-memory.conf 644 && units=1 || true
# A GCE cloud node powers off after 15 idle minutes (Ben 2026-12-20, fleet 95: "shut down after 15 idle minutes. start
# automatically"): a guest poweroff leaves a GCE VM TERMINATED, billed for its disk only. GCE only: on Azure (az1) a
# guest poweroff leaves the VM "Stopped" and still billed; only a deallocate from outside stops that.
# Idle = no condor_starter (one runs per job). /run is tmpfs, so each boot gets its own 15 minutes.
if [ -e /etc/condor/cloud-node ] && grep -qx 'Google Compute Engine' /sys/class/dmi/id/product_name 2>/dev/null; then
  put /usr/local/sbin/cloud-idle-off 755 <<'S' && units=1 || true
#!/bin/sh
# Written by arch-bootstrap (condor/setup.sh, fleet 95): power off after 15 minutes with no HTCondor job.
f=/run/cloud-idle-since
if pgrep -x condor_starter >/dev/null || [ ! -e $f ]; then touch $f; exit 0; fi
[ $(( $(date +%s) - $(stat -c %Y $f) )) -ge 900 ] && logger -t cloud-idle-off "15 idle minutes: poweroff" && systemctl poweroff
exit 0
S
  printf '%s\n' "[Unit]" "Description=power off a cloud node after 15 idle minutes (fleet 95)" "[Service]" "Type=oneshot" \
    "ExecStart=/usr/local/sbin/cloud-idle-off" | put /etc/systemd/system/cloud-idle-off.service 644 && units=1 || true
  printf '%s\n' "[Unit]" "Description=check for an idle cloud node every minute (fleet 95)" "[Timer]" "OnBootSec=1min" \
    "OnUnitActiveSec=1min" "[Install]" "WantedBy=timers.target" | put /etc/systemd/system/cloud-idle-off.timer 644 && units=1 || true
  idleoff=1
fi
[ -n "${units:-}" ] && systemctl daemon-reload
[ -n "${idleoff:-}" ] && { systemctl is-enabled -q cloud-idle-off.timer || { systemctl enable -q --now cloud-idle-off.timer; said "cloud-idle-off.timer"; }; }
[ -n "$desk" ] && systemctl is-active -q condor-desk && systemctl restart condor-desk   # the loop only, not condor
systemctl is-enabled -q condor-desk || systemctl enable -q --now condor-desk
if ! systemctl is-active -q condor; then
  [ -s /etc/condor/tokens.d/fleet-pool ] || [ "$role" = cm ] || said "no pool token yet (/etc/condor/tokens.d/fleet-pool): this host joins once it has one"
  systemctl enable -q --now condor; said "started"
elif [ -n "${changed:-}" ] && [ "$role" = submit ]; then
  /opt/condor/usr/sbin/condor_reconfig >/dev/null && said "reconfigured"
elif [ -n "${changed:-}" ]; then
  /opt/condor/usr/sbin/condor_reconfig >/dev/null && said "reconfigured (jobs keep running)"
  # A new or changed machine resource (CiSlots) needs the startd restarted: only while it runs no job, else at the next idle fpush.
  if [ "$(/opt/condor/usr/bin/condor_status -direct "slot1@$h" -af TotalSlotCiSlots 2>/dev/null)" != "$ncis" ] ||
     { [ -n "$cimem" ] && [ "$(/opt/condor/usr/bin/condor_status -direct "slot1@$h" -af TotalSlotMemory 2>/dev/null)" != "$cimem" ]; }; then
    if /opt/condor/usr/bin/condor_status -direct "slot1@$h" -af State 2>/dev/null | grep -q Claimed; then /opt/condor/usr/sbin/condor_restart -peaceful -startd >/dev/null && said "startd restarts for CiSlots once its jobs finish (peaceful)"
    else /opt/condor/usr/sbin/condor_restart -startd >/dev/null && said "startd restarted for CiSlots (no jobs)"; fi
  fi
fi
