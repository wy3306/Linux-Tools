#!/usr/bin/env bash
# Rootful Docker cleanup on RPM-based or Debian-based Linux. Bash 4+.
# Re-enter Bash if invoked with sh, and disable POSIX mode before parsing Bash syntax.
if [ -z "${BASH_VERSION:-}" ]; then
  exec /bin/bash "$0" "$@"
fi
set +o posix
if (( BASH_VERSINFO[0] < 4 )); then
  printf '%s\n' 'Bash 4 or newer is required.' >&2
  exit 1
fi
# Bash 4.0-4.3 can treat empty arrays as unset under nounset.
set -Eeo pipefail
shopt -s nullglob
apply=0; runtime=0
for a in "$@"; do
  case "$a" in
    --apply) apply=1;;
    --with-runtime) runtime=1;;
    -h|--help) echo "Usage: sudo bash $0 [--apply] [--with-runtime]"; exit 0;;
    *) echo "Unknown option: $a" >&2; exit 2;;
  esac
done
[[ $EUID == 0 ]] || { echo 'Run as root.' >&2; exit 1; }
log(){ printf '[%s] %s\n' "$(date +%T)" "$*"; }
run(){ printf '  '; printf '%q ' "$@"; printf '\n'; if ((apply)); then "$@"; fi; }
warn(){ log "WARNING: $*" >&2; }
command -v systemctl >/dev/null || { warn 'systemd required'; exit 1; }
command -v findmnt >/dev/null || { warn 'findmnt required'; exit 1; }
command -v realpath >/dev/null || { warn 'realpath required'; exit 1; }
declare -A roots=() paths=() units=() packages=() dirs=() custom_configs=()
add_path(){ [[ -e $1 || -L $1 ]] && paths["$1"]=1 || :; }
add_root(){ [[ $1 == /* && $1 != / ]] && roots["$1"]=1 || :; }
add_dir(){ [[ $1 == /* && -d $1 ]] && dirs["$1"]=1 || :; }
log 'Discovering Docker files, package ownership, services and data roots'
add_root /var/lib/docker
add_root /home/docker
# Query only the local Unix socket; never act on a remote Docker context.
if command -v docker >/dev/null && [[ -S /run/docker.sock ]] && command -v timeout >/dev/null; then
  v=$(timeout 8 env -u DOCKER_CONTEXT -u DOCKER_HOST docker -H unix:///run/docker.sock info --format '{{.DockerRootDir}}' 2>/dev/null || :)
  [[ -n $v ]] && add_root "$v"
fi
# Parse config file and running dockerd arguments (also supports a custom config-file).
py=$(command -v python3 || :); [[ -n $py ]] || { [[ ! -x /usr/libexec/platform-python ]] || py=/usr/libexec/platform-python; }
if [[ -n $py ]]; then
  while IFS=$'\t' read -r kind value; do
    case "$kind" in root) add_root "$value";; config) custom_configs["$value"]=1;; dir) add_dir "$value";; esac
  done < <("$py" - <<'PY'
import glob,json,os,shlex,subprocess
configs={'/etc/docker/daemon.json'}
def parse(args):
    for i,arg in enumerate(args):
        for key,typ in [('--data-root','root'),('--graph','root'),('-g','root'),('--config-file','config')]:
            val = args[i+1] if arg==key and i+1<len(args) else arg[len(key)+1:] if arg.startswith(key+'=') else None
            if val and val.startswith('/') and '\n' not in val and '\t' not in val:
                if typ=='config': configs.add(val)
                else: print(typ+'\t'+val)
for f in glob.glob('/proc/[0-9]*/comm'):
    try:
        if open(f).read().strip()!='dockerd': continue
        base=os.path.dirname(f)
        exe=os.readlink(base+'/exe')
        if exe.startswith('/') and not exe.endswith(' (deleted)'): print('dir\t'+os.path.dirname(exe))
        parse(open(base+'/cmdline','rb').read().decode(errors='replace').rstrip('\0').split('\0'))
    except OSError: pass
try:
    s=subprocess.check_output(['systemctl','cat','docker.service'],stderr=subprocess.DEVNULL,universal_newlines=True)
    for line in s.replace('\\\n',' ').splitlines():
        if line.strip().startswith('ExecStart='):
            args=shlex.split(line.strip().split('=',1)[1]); parse(args)
            if args and args[0].lstrip('-+!@').startswith('/'):
                print('dir\t'+os.path.dirname(args[0].lstrip('-+!@')))
except (OSError,ValueError,subprocess.CalledProcessError): pass
for f in configs:
    if not os.path.isfile(f): continue
    try:
        obj=json.load(open(f)); print('config\t'+f)
        for k in ('data-root','graph'):
            val=obj.get(k)
            if isinstance(val,str) and val.startswith('/') and '\n' not in val and '\t' not in val: print('root\t'+val)
    except (ValueError,OSError): pass
PY
)
else
  warn 'Python unavailable: daemon.json and custom service arguments not parsed; review residuals manually.'
fi
# Do not remove containerd/runc by default: they can be shared with other runtimes.
if ((runtime)); then
  if pgrep -x kubelet >/dev/null || pgrep -x crio >/dev/null || pgrep -x k3s >/dev/null || pgrep -x podman >/dev/null || [[ -d /etc/kubernetes/manifests || -d /var/lib/rancher/k3s ]] || command -v podman >/dev/null; then
    warn 'Possible Kubernetes/CRI-O/Podman usage detected; refusing shared-runtime cleanup.'; exit 1
  fi
  if command -v ctr >/dev/null && [[ -S /run/containerd/containerd.sock ]]; then
    ns=$(timeout 5 ctr --address /run/containerd/containerd.sock namespaces list -q 2>/dev/null || echo __unknown__)
    if grep -qvE '^(moby|plugins\.moby|[[:space:]]*)$' <<< "$ns"; then warn "Other or unknown containerd namespaces: $ns"; exit 1; fi
  fi
  add_root /var/lib/containerd
fi
for d in /usr/bin /usr/sbin /usr/local/bin /usr/local/sbin /bin /sbin /root/bin /opt/docker /opt/docker/bin /usr/local/docker /usr/local/docker/bin /usr/local/libexec/docker /usr/libexec/docker /usr/local/lib/docker /usr/lib/docker /usr/lib64/docker /usr/local/lib/docker/cli-plugins /usr/local/libexec/docker/cli-plugins /usr/lib/docker/cli-plugins /usr/libexec/docker/cli-plugins /root/.docker/cli-plugins; do add_dir "$d"; done
IFS=: read -ra path_dirs <<< "$PATH"
for d in "${path_dirs[@]}"; do add_dir "$d"; done
names=(docker dockerd docker-current dockerd-current docker-latest dockerd-latest docker-proxy docker-proxy-current docker-init docker-compose docker-buildx docker-scan docker-rootlesskit dockerd-rootless.sh dockerd-rootless-setuptool.sh docker-runc docker-containerd docker-containerd-ctr docker-containerd-shim)
if ((runtime)); then names+=(containerd containerd-shim containerd-shim-runc-v1 containerd-shim-runc-v2 ctr runc); fi
for d in "${!dirs[@]}"; do
  for n in "${names[@]}"; do add_path "$d/$n"; done
done
# Locate exact-name binaries in common custom install trees; never delete arbitrary name matches.
for d in /opt /usr/local; do
  [[ -d $d ]] || continue
  while IFS= read -r -d '' p; do
    for n in "${names[@]}"; do
      if [[ ${p##*/} == "$n" && ( -x $p || -L $p ) ]]; then add_path "$p"; break; fi
    done
  done < <(find "$d" -xdev \( -type d \( -name .git -o -name overlay2 -o -name volumes -o -name node_modules \) -prune \) -o \( -type f -o -type l \) -print0 2>/dev/null)
done
unit_names=(docker.socket docker.service docker-latest.socket docker-latest.service)
if ((runtime)); then unit_names+=(containerd.service); fi
for u in "${unit_names[@]}"; do
  frag=$(systemctl show "$u" -p FragmentPath 2>/dev/null | sed -n 's/^FragmentPath=//p' || :)
  [[ $frag == /* ]] && add_path "$frag"
  if [[ -n $frag ]] || systemctl is-active --quiet "$u" || systemctl is-enabled --quiet "$u" 2>/dev/null; then units["$u"]=1; fi
  for d in /etc/systemd/system /run/systemd/system /usr/lib/systemd/system /lib/systemd/system /usr/local/lib/systemd/system; do
    add_path "$d/$u"; add_path "$d/$u.d"
    for p in "$d"/*.wants/"$u" "$d"/*.requires/"$u"; do add_path "$p"; done
  done
done
for p in /etc/docker /etc/sysconfig/docker /etc/sysconfig/docker-storage /etc/sysconfig/docker-network /etc/sysconfig/docker-storage-setup /etc/default/docker /etc/init.d/docker /etc/init.d/docker-latest /etc/yum.repos.d/docker-ce.repo /etc/yum.repos.d/docker.repo /etc/apt/sources.list.d/docker.list /etc/apt/sources.list.d/docker.sources /etc/apt/keyrings/docker.asc /etc/apt/keyrings/docker.gpg /run/docker /run/docker.sock /run/docker.pid /var/log/docker /var/log/docker.log /usr/share/bash-completion/completions/docker /usr/share/zsh/site-functions/_docker /usr/share/fish/vendor_completions.d/docker.fish; do add_path "$p"; done
if ((runtime)); then for p in /etc/containerd /run/containerd; do add_path "$p"; done; fi
for p in "${!custom_configs[@]}"; do
  if [[ ${p##*/} == daemon.json && ( $p == */docker/* || $p == /etc/docker/daemon.json ) ]]; then add_path "$p"; else warn "Custom config requires manual review: $p"; fi
done
# Exact package allowlist avoids unrelated packages (e.g. docker client libraries).
allowed='^(docker|docker-ce|docker-ce-cli|docker-ce-rootless-extras|docker-ee|docker-ee-cli|docker-engine|docker-engine-selinux|docker-ce-selinux|docker-selinux|docker-client|docker-client-latest|docker-common|docker-latest|docker-latest-logrotate|docker-logrotate|docker-compose|docker-compose-v2|docker-compose-plugin|docker-buildx|docker-buildx-plugin|docker-scan-plugin|docker.io)$'
if ((runtime)); then allowed="${allowed%\$}|^(containerd|containerd.io|runc)$"; fi
pm=''
if command -v rpm >/dev/null && { command -v dnf >/dev/null || command -v yum >/dev/null; }; then
  pm=$(command -v dnf || command -v yum)
  while IFS= read -r p; do [[ $p =~ $allowed ]] && packages["$p"]=1 || :; done < <(rpm -qa --qf '%{NAME}\n')
elif command -v dpkg-query >/dev/null && command -v apt-get >/dev/null; then
  pm=$(command -v apt-get)
  while IFS=$'\t' read -r p status; do [[ $status == 'ii '* || $status == 'rc '* ]] || continue; [[ ${p%%:*} =~ $allowed ]] && packages["$p"]=1 || :; done < <(dpkg-query -W -f='${binary:Package}\t${db:Status-Abbrev}\n')
fi
# Prevent recursive deletion of mount points or directories containing mounts.
mount_guard(){
  local p=$1 m
  while IFS= read -r m; do
    [[ $m == "$p" || $m == "$p/"* ]] && return 1
  done < <(findmnt -rn -o TARGET --raw | while IFS= read -r x; do printf '%b\n' "$x"; done)
  return 0
}
owner(){
  if command -v rpm >/dev/null && rpm -qf "$1" >/dev/null 2>&1; then rpm -qf --qf '%{NAME}\n' "$1"; return; fi
  if command -v dpkg-query >/dev/null; then dpkg-query -S "$1" 2>/dev/null | cut -d: -f1 || :; fi
}
remove_path(){
  local p=$1 own canonical
  [[ -e $p || -L $p ]] || return 0
  own=$(owner "$p")
  if [[ -n $own ]]; then warn "Skipping package-owned path: $p ($own)"; return 0; fi
  if [[ -d $p && ! -L $p ]]; then
    canonical=$(realpath -e -- "$p") || return 0
    if ! mount_guard "$canonical"; then warn "Skipping mounted directory: $p"; return 0; fi
    run rm -rf --one-file-system -- "$p"
  else run rm -f -- "$p"; fi
}
# Only accept known defaults or custom data roots with Docker on-disk signatures.
remove_root(){
  local p=$1 c n count=0
  [[ -e $p || -L $p ]] || return 0
  [[ ! -L $p && -d $p ]] || { warn "Skipping symlink/non-directory data root: $p"; return 0; }
  c=$(realpath -e -- "$p") || return 0
  [[ $p == "$c" ]] || { warn "Skipping noncanonical data root: $p -> $c"; return 0; }
  case "$c" in /|/home|/data|/var|/var/lib|/usr|/usr/local|/opt|/root|/etc|/run|/tmp|/mnt|/srv|/boot|/dev|/proc|/sys|/home/admin|/data/1|/data/log1|/log/1) warn "Protected path: $c"; return 0;; esac
  if [[ $c != /var/lib/docker && $c != /var/lib/containerd ]]; then
    for n in containers image volumes overlay2 network buildkit; do [[ ! -d $c/$n ]] || count=$((count+1)); done
    if ((count<2)); then warn "Custom data root lacks sufficient Docker signatures: $c"; return 0; fi
  fi
  remove_path "$c"
}
log "Mode: $([[ $apply == 1 ]] && echo DELETE || echo PREVIEW)"
for p in "${!roots[@]}"; do log "Data-root candidate: $p"; done
if ((apply)); then log 'Stopping Docker services (containers will be interrupted)'; fi
for u in "${unit_names[@]}"; do
  [[ ${units[$u]+yes} ]] || continue
  run systemctl stop "$u"
  if systemctl is-enabled --quiet "$u" 2>/dev/null; then run systemctl disable "$u"; fi
done
# A binary install may run dockerd manually rather than under systemd.
if ((apply)) && pgrep -x dockerd >/dev/null; then
  while IFS= read -r pid; do
    uid=$(awk '/^Uid:/{print $2}' "/proc/$pid/status" 2>/dev/null || :)
    if [[ $uid == 0 ]]; then run kill -TERM "$pid"; else warn "Non-root or unknown dockerd PID $pid; stop its owning service manually."; fi
  done < <(pgrep -x dockerd)
  for ((i=0;i<30;i++)); do pgrep -x dockerd >/dev/null || break; sleep 1; done
  if pgrep -x dockerd >/dev/null; then warn 'dockerd still running; no files deleted.'; exit 1; fi
fi
if ((apply)) && ps -eo args | grep -E '[c]ontainerd-shim[^ ]* .*[-]namespace[= ]moby([[:space:]]|$)' >/dev/null; then
  warn 'Docker container shims still running (possible live-restore); stop containers before retrying. No files deleted.'; exit 1
fi
if ((apply && runtime)) && pgrep -x containerd >/dev/null; then warn 'containerd still running; stop the owning service before retrying.'; exit 1; fi
if [[ -n ${packages[*]-} ]]; then
  if [[ $pm == */apt-get ]]; then run "$pm" purge -y "${!packages[@]}"; else run "$pm" remove -y --setopt=clean_requirements_on_remove=0 "${!packages[@]}"; fi
fi
for p in "${!roots[@]}"; do remove_root "$p"; done
for p in "${!paths[@]}"; do remove_path "$p"; done
run systemctl daemon-reload
if ((apply)) && command -v ip >/dev/null && ip link show docker0 >/dev/null 2>&1; then run ip link delete docker0; fi
log 'Verification / remaining items:'
for n in "${names[@]}"; do command -v "$n" || :; done
pgrep -a -x dockerd || :
pgrep -a -x containerd || :
log 'Finished. No host-wide firewall flush, bind-mount source deletion, or user-home credential cleanup performed.'
if ((!apply)); then log 'Preview only. Add --apply to execute.'; fi
