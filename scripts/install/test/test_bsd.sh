#!/bin/sh
# Copyright  Dynatrace LLC
#
# Licensed under the Apache License, Version 2.0 (the "License");
# you may not use this file except in compliance with the License.
# You may obtain a copy of the License at
#
#      http://www.apache.org/licenses/LICENSE-2.0
#
# Unless required by applicable law or agreed to in writing, software
# distributed under the License is distributed on an "AS IS" BASIS,
# WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
# See the License for the specific language governing permissions and
# limitations under the License.

# Tests the install_unix.sh BSD path (FreeBSD, OpenBSD, NetBSD, DragonFly BSD): the
# names and download URL of each build, the architecture mapping, the package type,
# the rc.d script the install writes, the runtime user it picks, the user it creates,
# and the commands it prints. Commands that would change the host are shell functions.
# Usage: test_bsd.sh [path-to-install_unix.sh]
SCRIPT=${1:-$(dirname "$0")/../install_unix.sh}
WORK=$(mktemp -d)
sed '$d' "$SCRIPT" > "$WORK/lib.sh"   # drop trailing main "$@"
RC_DIR=$(dirname "$SCRIPT")/../../service/bsd
pass=0; fail=0
ok() { pass=$((pass+1)); echo "PASS $1"; }
ko() { fail=$((fail+1)); echo "FAIL $1"; }

# check <name> <got> <want>
check() { if [ "$2" = "$3" ]; then ok "$1"; else ko "$1 (got '$2', want '$3')"; fi; }

full=dynatrace-bindplane-otel-collector
slim=dynatrace-bindplane-otel-collector-slim

# Names, service and download URL of each build on each BSD
names() {
  DBDOT_CONFIG_HOME='' sh -c ". '$WORK/lib.sh'; OS_TYPE=$1; build=$2; set_build
    version=1.2.3; os_arch=$3; set_package_type; set_download_urls; set_file_names
    echo \"\$PACKAGE_NAME \$BSD_SERVICE \$package_type \$collector_download_url \${package_out_file_path##*/}\"" 2>&1
}
for os in FreeBSD:freebsd OpenBSD:openbsd NetBSD:netbsd DragonFly:dragonfly; do
  u=${os%%:*} l=${os#*:}
  check "names-full-$l" "$(names "$u" full amd64)" \
    "$full dynatrace_bindplane_otel_collector bsd https://dbdot.bindplane.com/v1.2.3/$full-v1.2.3-$l-amd64.tar.gz $full-v1.2.3-$l-amd64.tar.gz"
  check "names-slim-$l" "$(names "$u" slim arm64)" \
    "$slim dynatrace_bindplane_otel_collector_slim bsd https://dbdot.bindplane.com/v1.2.3/$slim-v1.2.3-$l-arm64.tar.gz $slim-v1.2.3-$l-arm64.tar.gz"
done

# Architecture mapping from uname -p, which names the CPU on every BSD (uname -m names the
# board on NetBSD and OpenBSD arm). An empty <want> means set_os_arch must fail.
arch() {
  sh -c ". '$WORK/lib.sh'; OS_TYPE=$1
    uname() { case \"\$1\" in -p) echo $2 ;; -m) echo evbarm ;; *) echo $1 ;; esac; }
    set_os_arch > /dev/null; echo \"\$os_arch\"" 2>/dev/null
}
check arch-freebsd-amd64   "$(arch FreeBSD amd64)"     amd64
check arch-freebsd-aarch64 "$(arch FreeBSD aarch64)"   arm64
check arch-freebsd-armv7   "$(arch FreeBSD armv7)"     arm
check arch-netbsd-x86_64   "$(arch NetBSD x86_64)"     amd64
check arch-netbsd-earmv7hf "$(arch NetBSD earmv7hf)"   arm
check arch-netbsd-aarch64  "$(arch NetBSD aarch64)"    arm64
check arch-openbsd-riscv64 "$(arch OpenBSD riscv64)"   riscv64
check arch-dragonfly       "$(arch DragonFly x86_64)"  amd64
check arch-freebsd-i386    "$(arch FreeBSD i386)"      ""

# The full collector's text segment is larger than the fixed 128 MB MAXTSIZ of
# OpenBSD/arm and NetBSD/evbarm, so armv7 on those two gets only the slim build.
build_arch() {
  # error_exit kills the whole shell, so read the outcome from its exit status
  if sh -c ". '$WORK/lib.sh'; OS_TYPE=$1; build=$2; os_arch=$3; check_build_arch" > /dev/null 2>&1; then echo ok; else echo refused; fi
}
check build-arch-openbsd-arm-full  "$(build_arch OpenBSD full arm)"   refused
check build-arch-openbsd-arm-slim  "$(build_arch OpenBSD slim arm)"   ok
check build-arch-openbsd-arm64     "$(build_arch OpenBSD full arm64)" ok
check build-arch-netbsd-arm-full   "$(build_arch NetBSD full arm)"    refused
check build-arch-netbsd-arm-slim   "$(build_arch NetBSD slim arm)"    ok
check build-arch-netbsd-arm64      "$(build_arch NetBSD full arm64)"  ok
check build-arch-freebsd-arm-full  "$(build_arch FreeBSD full arm)"   ok
msg=$(sh -c ". '$WORK/lib.sh'; OS_TYPE=OpenBSD; build=full; os_arch=arm; check_build_arch" 2>&1)
case "$msg" in *"--build slim"*) ok build-arch-openbsd-arm-message ;; *) ko "build-arch-openbsd-arm-message (got '$msg')" ;; esac
msg=$(sh -c ". '$WORK/lib.sh'; OS_TYPE=NetBSD; build=full; os_arch=arm; check_build_arch" 2>&1)
case "$msg" in *"NetBSD armv7"*"--build slim"*) ok build-arch-netbsd-arm-message ;; *) ko "build-arch-netbsd-arm-message (got '$msg')" ;; esac

# Supported OS and arch checks accept the BSDs
os_ok=$(sh -c ". '$WORK/lib.sh'; uname() { case \"\$1\" in -s) echo OpenBSD ;; -p) echo amd64 ;; *) echo amd64 ;; esac; }
  OS_TYPE=OpenBSD; os_check > /dev/null && os_arch_check > /dev/null && echo yes" 2>/dev/null)
check os-and-arch-check-openbsd "$os_ok" yes

# The rc.d script the install writes from the packaged template, for the build and user
render() {
  os=$1 tmpl=$2
  sh -c ". '$WORK/lib.sh'; OS_TYPE=$os; build=$3; DBDOT_CONFIG_HOME=$4; set_build
    RUN_USER=$5; RUN_GROUP=$6; bsd_render_rc_script '$RC_DIR/$tmpl' '$WORK/rc-out'" > /dev/null 2>&1 || return 1
  cat "$WORK/rc-out"
}
out=$(render FreeBSD dynatrace_bindplane_otel_collector.rc.subr slim /opt/$slim dbdot dbdot)
case "$out" in
  *"# PROVIDE: dynatrace_bindplane_otel_collector_slim"*'name="dynatrace_bindplane_otel_collector_slim"'*"home=\"/opt/$slim\""*"binary=\"\${home}/$slim\""*'run_user="dbdot"'*'run_group="dbdot"'*) ok rc-render-slim-freebsd ;;
  *) ko rc-render-slim-freebsd; echo "$out" | sed 's/^/  /' | head -30 ;;
esac
# rc.subr starts the command from ${name}_chdir, so the default must follow the rendered name
# or the slim collector starts in / and can't read logging.yaml
render FreeBSD dynatrace_bindplane_otel_collector.rc.subr slim /opt/$slim dbdot dbdot > /dev/null
chdir=$(sed -e 's|^\. /etc/rc.subr$|load_rc_config() { :; }; run_rc_command() { :; }|' "$WORK/rc-out" > "$WORK/rc-out-src" &&
  sh -c ". '$WORK/rc-out-src' x; eval echo \"\\\${\${name}_chdir}\"" 2>/dev/null)
check rc-chdir-follows-name "$chdir" "/opt/$slim"
# On NetBSD the start, stop and status commands are the script's own functions, which must
# exist under the slim build's name too
cmds=$(sh -c "uname() { echo NetBSD; }; . '$WORK/rc-out-src' x
  for c in \"\$start_cmd\" \"\$stop_cmd\" \"\$status_cmd\"; do command -v \"\$c\" > /dev/null && echo \"ok \$c\" || echo \"missing \$c\"; done" 2>/dev/null)
case "$cmds" in
  *missing* | "") ko "rc-netbsd-cmds-defined ($cmds)" ;;
  *) ok rc-netbsd-cmds-defined ;;
esac
out=$(render OpenBSD dynatrace_bindplane_otel_collector.openbsd full /srv/dbdot root wheel)
case "$out" in
  *'home="/srv/dbdot"'*"daemon=\"\${home}/$full\""*'run_user="root"'*) ok rc-render-full-openbsd-root ;;
  *) ko rc-render-full-openbsd-root; echo "$out" | sed 's/^/  /' | head -30 ;;
esac
# A template missing an expected line is refused rather than installed half-rendered
printf '#!/bin/sh\nname="x"\n' > "$WORK/bad-template"
if sh -c ". '$WORK/lib.sh'; OS_TYPE=FreeBSD; build=full; set_build; RUN_USER=dbdot; RUN_GROUP=dbdot
    bsd_render_rc_script '$WORK/bad-template' '$WORK/rc-bad'" > /dev/null 2>&1; then
  ko rc-render-refuses-bad-template
else
  ok rc-render-refuses-bad-template
fi

# The runtime user: a new install runs as DBDOT_USER, an existing install keeps its user,
# and an explicit change of user is refused, as on Linux. An existing rc.d script without a
# run_user line ran as root. <rc content> "none" means no rc.d script. An empty <want>
# means bsd_resolve_runtime must refuse.
runtime() {
  name=$1 rc=$2 unpriv=$3 want=$4
  if [ "$rc" = none ]; then rm -f "$WORK/rc-installed"; else printf '%s\n' "$rc" > "$WORK/rc-installed"; fi
  got=$(DBDOT_UNPRIVILEGED=$unpriv sh -c ". '$WORK/lib.sh'; OS_TYPE=FreeBSD; build=full; set_build
    BSD_RC_SCRIPT='$WORK/rc-installed'; bsd_resolve_runtime > /dev/null; echo \"\$DBDOT_UNPRIVILEGED \$RUN_USER \$RUN_GROUP\"" 2>/dev/null)
  rc_exit=$?
  if { [ -z "$want" ] && [ $rc_exit -ne 0 ]; } || { [ -n "$want" ] && [ $rc_exit -eq 0 ] && [ "$got" = "$want" ]; }; then ok "runtime-$name"
  else ko "runtime-$name (rc=$rc_exit, got '$got', want '$want')"; fi
}
runtime new-default            none                  ""    "true dbdot dbdot"
runtime new-root               none                  false "false root wheel"
runtime new-other-value        none                  maybe "false root wheel"
runtime keep-legacy-root       'name="x"'            ""    "false root wheel"
runtime keep-root              'run_user="root"'     ""    "false root wheel"
runtime keep-user              'run_user="dbdot"'    ""    "true dbdot dbdot"
runtime refuse-root-to-user    'run_user="root"'     true  ""
runtime refuse-user-to-root    'run_user="dbdot"'    false ""
runtime refuse-other-user      'run_user="someone"'  true  ""

# Each BSD reads the installer settings from its native place: the rc.conf.d file that
# load_rc_config reads on FreeBSD, NetBSD and DragonFly, and /etc/<package>.conf on OpenBSD,
# which has no rc.conf.d. Linux keeps /etc/default.
settings() {
  sh -c ". '$WORK/lib.sh'; OS_TYPE=$1; build=$2; set_build; echo \"\$SETTINGS_FILE\"" 2>&1
}
check settings-freebsd        "$(settings FreeBSD full)"   /etc/rc.conf.d/dynatrace_bindplane_otel_collector
check settings-netbsd         "$(settings NetBSD full)"    /etc/rc.conf.d/dynatrace_bindplane_otel_collector
check settings-dragonfly-slim "$(settings DragonFly slim)" /etc/rc.conf.d/dynatrace_bindplane_otel_collector_slim
check settings-openbsd        "$(settings OpenBSD full)"   /etc/$full.conf
check settings-openbsd-slim   "$(settings OpenBSD slim)"   /etc/$slim.conf
check settings-linux          "$(settings Linux full)"     /etc/default/$full

# The refusal names the settings file, which the BSDs don't ship, so it says to create it.
# sudo and doas drop the caller's environment.
printf 'run_user="root"\n' > "$WORK/rc-installed"
msg=$(DBDOT_UNPRIVILEGED=true sh -c ". '$WORK/lib.sh'; OS_TYPE=FreeBSD; build=full; set_build
  BSD_RC_SCRIPT='$WORK/rc-installed'; bsd_resolve_runtime" 2>&1)
case "$msg" in
  *"DBDOT_UNPRIVILEGED=false in /etc/rc.conf.d/dynatrace_bindplane_otel_collector"*"reads its settings from /etc/rc.conf.d/dynatrace_bindplane_otel_collector"*"Create the file, and /etc/rc.conf.d,"*) ok runtime-refuse-names-settings-file ;;
  *) ko runtime-refuse-names-settings-file; echo "$msg" | sed 's/^/  /' ;;
esac
msg=$(DBDOT_UNPRIVILEGED=true sh -c ". '$WORK/lib.sh'; OS_TYPE=OpenBSD; build=full; set_build
  BSD_RC_SCRIPT='$WORK/rc-installed'; bsd_resolve_runtime" 2>&1)
case "$msg" in
  *"DBDOT_UNPRIVILEGED=false in /etc/$full.conf"*"reads its settings from /etc/$full.conf. Create the file if it is missing."*) ok runtime-refuse-names-settings-file-openbsd ;;
  *) ko runtime-refuse-names-settings-file-openbsd; echo "$msg" | sed 's/^/  /' ;;
esac
mkdir -p "$WORK/home-left"; : > "$WORK/home-left/config.yaml"
msg=$(sh -c ". '$WORK/lib.sh'; OS_TYPE=NetBSD; build=full; set_build
  DBDOT_CONFIG_HOME='$WORK/home-left'; RUN_USER=nobody; bsd_check_leftover_files" 2>&1)
case "$msg" in
  *"DBDOT_UNPRIVILEGED=false in /etc/rc.conf.d/dynatrace_bindplane_otel_collector"*"reads its settings from /etc/rc.conf.d/dynatrace_bindplane_otel_collector"*) ok leftover-names-settings-file ;;
  *) ko leftover-names-settings-file; echo "$msg" | sed 's/^/  /' ;;
esac

# The user the install creates: pw on FreeBSD and DragonFly, useradd with a free system UID
# on OpenBSD and NetBSD, in OpenBSD's daemon login class. The account has no login shell, and
# its home is the install directory.
mkuser() {
  os=$1
  printf 'root:*:0:0::0:0:Charlie &:/root:/bin/sh\n_x:*:999:999::0:0:x:/var/empty:/sbin/nologin\n' > "$WORK/passwd"
  printf 'wheel:*:0:root\n_y:*:998:\n' > "$WORK/group"
  : > "$WORK/mkuser-log"
  # trap - EXIT: the install keeps a created user only once it succeeds
  sh -c ". '$WORK/lib.sh'; trap - EXIT; OS_TYPE=$os; build=full; set_build; RUN_USER=dbdot; RUN_GROUP=dbdot
    BSD_PASSWD_FILE='$WORK/passwd'; BSD_GROUP_FILE='$WORK/group'
    id() { return 1; }
    pw() { echo \"pw \$*\" >> '$WORK/mkuser-log'; }
    groupadd() { echo \"groupadd \$*\" >> '$WORK/mkuser-log'; }
    useradd() { echo \"useradd \$*\" >> '$WORK/mkuser-log'; }
    bsd_group_exists() { return 1; }
    bsd_create_user > /dev/null; echo \"created_bsd_user=\$created_bsd_user\" >> '$WORK/mkuser-log'" > /dev/null 2>&1
  cat "$WORK/mkuser-log"
}
check mkuser-freebsd "$(mkuser FreeBSD)" "pw groupadd dbdot
pw useradd dbdot -g dbdot -d /opt/$full -s /usr/sbin/nologin -c DBDOT collector -w no
created_bsd_user=true"
check mkuser-dragonfly "$(mkuser DragonFly)" "pw groupadd dbdot
pw useradd dbdot -g dbdot -d /opt/$full -s /usr/sbin/nologin -c DBDOT collector -w no
created_bsd_user=true"
# 999 is taken in passwd and 998 in group, so both get 997
check mkuser-openbsd "$(mkuser OpenBSD)" "groupadd -g 997 dbdot
useradd -u 997 -g dbdot -L daemon -d /opt/$full -s /sbin/nologin -c DBDOT collector dbdot
created_bsd_user=true"
check mkuser-netbsd "$(mkuser NetBSD)" "groupadd -g 997 dbdot
useradd -u 997 -g dbdot -d /opt/$full -s /sbin/nologin -c DBDOT collector dbdot
created_bsd_user=true"

# The service commands the install prints
results() {
  sh -c ". '$WORK/lib.sh'; OS_TYPE=$1; SVC_PRE=$2; build=$3; set_build; version=1.2.3
    SUDO_CMD=doas; display_results" 2>/dev/null
}
out=$(results FreeBSD service full)
case "$out" in
  *"doas service dynatrace_bindplane_otel_collector start"*"doas service dynatrace_bindplane_otel_collector status"*"install_unix.sh -r --build full"*) ok results-freebsd ;;
  *) ko results-freebsd; echo "$out" | sed 's/^/  /' ;;
esac
out=$(results OpenBSD rcctl slim)
case "$out" in
  *"doas rcctl start dynatrace_bindplane_otel_collector_slim"*"doas rcctl check dynatrace_bindplane_otel_collector_slim"*"tail -F /opt/$slim/log/collector.log"*) ok results-openbsd ;;
  *) ko results-openbsd; echo "$out" | sed 's/^/  /' ;;
esac
# In a root shell the commands have no prefix
out=$(sh -c ". '$WORK/lib.sh'; OS_TYPE=NetBSD; SVC_PRE=service; build=full; set_build; version=1.2.3; SUDO_CMD=; display_results" 2>/dev/null)
case "$out" in
  *"doas "* | *"sudo "*) ko results-root-shell-no-prefix; echo "$out" | sed 's/^/  /' ;;
  *"Start Command:      "*"service dynatrace_bindplane_otel_collector start"*) ok results-root-shell-no-prefix ;;
  *) ko results-root-shell-no-prefix; echo "$out" | sed 's/^/  /' ;;
esac

rm -rf "$WORK"
echo "pass=$pass fail=$fail"; [ $fail -eq 0 ]
