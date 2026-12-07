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

# Tests the BSD privilege setup of install_unix.sh: the SUDO_CMD the printed commands use,
# the sudo-then-doas lookup the collector user's updater makes, the sudoers drop-in, and the
# guarded edits of doas.conf and OpenBSD's /etc/sudoers. The system files are files in a
# temporary directory, and sudo, visudo and doas are shell functions.
# Usage: test_bsd_privesc.sh [path-to-install_unix.sh]
SCRIPT=${1:-$(dirname "$0")/../install_unix.sh}
WORK=$(mktemp -d)
sed '$d' "$SCRIPT" > "$WORK/lib.sh"   # drop trailing main "$@"
pass=0; fail=0
ok() { pass=$((pass+1)); echo "PASS $1"; }
ko() { fail=$((fail+1)); echo "FAIL $1"; }
check() { if [ "$2" = "$3" ]; then ok "$1"; else ko "$1 (got '$2', want '$3')"; fi; }
me=$(id -u)

# lib <os> <commands>: runs commands with the library loaded for the full build on <os>, for
# the dbdot user, with the system files in $WORK and the files owned by the test user.
lib() {
  sh -c ". '$WORK/lib.sh'; trap - EXIT; OS_TYPE=$1; build=full; set_build
    RUN_USER=dbdot; RUN_GROUP=dbdot; COLLECTOR_USER=dbdot; COLLECTOR_GROUP=dbdot; DBDOT_UNPRIVILEGED=true
    BSD_ROOT_UID=$me; BSD_SUDOERS_DIR='$WORK/sudoers.d'; BSD_SUDOERS='$WORK/sudoers'; BSD_DOAS_CONF='$WORK/doas.conf'
    run_as_collector() { \"\$@\"; }
    $2"
}

# SUDO_CMD names the tool that ran the script, for the commands it prints: sudo or doas, or
# empty in a root shell, whichever tools are installed. Linux keeps sudo.
sudo_cmd() {
  env -u SUDO_USER -u DOAS_USER $3 sh -c ". '$WORK/lib.sh'; OS_TYPE=$1
    bsd_find_tool() { case \"\$1\" in sudo) [ '$2' = sudo ] && echo /usr/local/bin/sudo ;; doas) [ '$2' = doas ] && echo /usr/bin/doas ;; esac; }
    set_sudo_cmd; echo \"[\$SUDO_CMD]\"" 2>/dev/null
}
check sudo-cmd-linux             "$(sudo_cmd Linux none)"                  "[sudo]"
check sudo-cmd-root-shell-none   "$(sudo_cmd FreeBSD none)"                "[]"
check sudo-cmd-root-shell-doas   "$(sudo_cmd OpenBSD doas)"                "[]"
check sudo-cmd-root-shell-sudo   "$(sudo_cmd NetBSD sudo)"                 "[]"
check sudo-cmd-via-doas          "$(sudo_cmd OpenBSD sudo DOAS_USER=me)"   "[doas]"
check sudo-cmd-via-sudo          "$(sudo_cmd OpenBSD doas SUDO_USER=me)"   "[sudo]"

# The lookup the collector user makes, as the updater will: sudo only when sudo -n -l allows
# the exact command, else doas when installed, else nothing.
lookup() {
  sh -c ". '$WORK/lib.sh'; OS_TYPE=OpenBSD
    bsd_find_tool() { case \"\$1\" in sudo) [ '$1' = no ] || echo /usr/local/bin/sudo ;; doas) [ '$2' = yes ] && echo /usr/bin/doas ;; esac; }
    bsd_sudo_allows() { [ '$1' = allows ]; }
    bsd_priv_lookup /usr/sbin/rcctl stop svc && echo \"[\$BSD_PRIV_TOOL]\" || echo none" 2>/dev/null
}
check lookup-sudo-allows        "$(lookup allows yes)"  "[/usr/local/bin/sudo]"
check lookup-sudo-denies-doas   "$(lookup denies yes)"  "[/usr/bin/doas]"
check lookup-no-sudo-doas       "$(lookup no yes)"      "[/usr/bin/doas]"
check lookup-neither            "$(lookup no no)"       "none"

# The rules: the exact service commands, by absolute path, one per action
check rules-freebsd "$(lib FreeBSD 'bsd_priv_commands')" "/usr/sbin/service dynatrace_bindplane_otel_collector start
/usr/sbin/service dynatrace_bindplane_otel_collector stop
/usr/sbin/service dynatrace_bindplane_otel_collector restart"
check rules-openbsd "$(lib OpenBSD 'bsd_priv_commands')" "/usr/sbin/rcctl start dynatrace_bindplane_otel_collector
/usr/sbin/rcctl stop dynatrace_bindplane_otel_collector
/usr/sbin/rcctl restart dynatrace_bindplane_otel_collector"

# The sudoers drop-in is written even when sudo is not installed, so sudo works once added
rm -rf "$WORK/sudoers.d"
lib FreeBSD 'bsd_install_sudoers' > /dev/null 2>&1
want='Defaults:dbdot !requiretty
dbdot ALL=(root) NOPASSWD: /usr/sbin/service dynatrace_bindplane_otel_collector start
dbdot ALL=(root) NOPASSWD: /usr/sbin/service dynatrace_bindplane_otel_collector stop
dbdot ALL=(root) NOPASSWD: /usr/sbin/service dynatrace_bindplane_otel_collector restart'
check sudoers-dropin-no-sudo "$(grep -v '^#' "$WORK/sudoers.d/dynatrace-bindplane-otel-collector" 2>/dev/null)" "$want"
check sudoers-dropin-mode "$(ls -l "$WORK/sudoers.d/dynatrace-bindplane-otel-collector" 2>/dev/null | cut -c1-10)" "-r--r-----"
# A drop-in visudo rejects is never installed, and the old one stays
lib FreeBSD 'bsd_find_tool() { [ "$1" = visudo ] && echo visudo_stub; }; visudo_stub() { return 1; }; bsd_install_sudoers' > /dev/null 2>&1
check sudoers-invalid-kept "$(grep -c NOPASSWD "$WORK/sudoers.d/dynatrace-bindplane-otel-collector")" 3
check sudoers-invalid-no-stage "$(ls -A "$WORK/sudoers.d" | tr '\n' ' ')" "dynatrace-bindplane-otel-collector "

# doas: the block goes at the end, an old block is replaced, and removing it gives back the
# admin's file byte for byte. A file doas -C rejects, or one others could write, is never installed.
printf 'permit nopass keepenv :wheel\n' > "$WORK/doas.conf"; chmod 0644 "$WORK/doas.conf"
cp "$WORK/doas.conf" "$WORK/doas.orig"
doas_ok='bsd_find_tool() { [ "$1" = doas ] && echo doas_stub; }; doas_stub() { [ "$1" = -C ] || return 1; grep -q permitt "$2" && return 1; return 0; }'
lib OpenBSD "$doas_ok; bsd_install_doas" > /dev/null 2>&1
lib OpenBSD "$doas_ok; bsd_install_doas" > /dev/null 2>&1
want='permit nopass keepenv :wheel
# BEGIN dynatrace-bindplane-otel-collector (managed by install_unix.sh, do not edit)
permit nopass dbdot as root cmd /usr/sbin/rcctl args start dynatrace_bindplane_otel_collector
permit nopass dbdot as root cmd /usr/sbin/rcctl args stop dynatrace_bindplane_otel_collector
permit nopass dbdot as root cmd /usr/sbin/rcctl args restart dynatrace_bindplane_otel_collector
# END dynatrace-bindplane-otel-collector'
check doas-block "$(cat "$WORK/doas.conf")" "$want"
check doas-mode-kept "$(ls -l "$WORK/doas.conf" | cut -c1-10)" "-rw-r--r--"
check doas-no-stage "$(find "$WORK" -maxdepth 1 -name '.doas*' | wc -l | tr -d ' ')" 0
cp "$WORK/doas.conf" "$WORK/doas.with-block"
lib OpenBSD "$doas_ok; doas_stub() { return 1; }; RUN_USER=other; bsd_install_doas" > /dev/null 2>&1
if cmp -s "$WORK/doas.conf" "$WORK/doas.with-block"; then ok doas-invalid-live-untouched; else ko doas-invalid-live-untouched; fi
chmod 0664 "$WORK/doas.conf"
lib OpenBSD "$doas_ok; RUN_USER=other; bsd_install_doas" > /dev/null 2>&1
if grep -q 'permit nopass other' "$WORK/doas.conf"; then ko doas-group-writable-refused; else ok doas-group-writable-refused; fi
chmod 0644 "$WORK/doas.conf"
lib OpenBSD "$doas_ok; bsd_remove_doas" > /dev/null 2>&1
if cmp -s "$WORK/doas.conf" "$WORK/doas.orig"; then ok doas-remove-byte-identical; else ko doas-remove-byte-identical; fi
# A missing doas.conf is created root-only-writable, since the packaged doas ships none
rm -f "$WORK/doas.conf"
lib FreeBSD "$doas_ok; bsd_install_doas" > /dev/null 2>&1
check doas-created "$(grep -c '^permit nopass dbdot as root cmd /usr/sbin/service args dynatrace_bindplane_otel_collector' "$WORK/doas.conf" 2>/dev/null)" 3
check doas-created-mode "$(ls -l "$WORK/doas.conf" 2>/dev/null | cut -c1-10)" "-rw-r--r--"
# Without doas nothing is created
rm -f "$WORK/doas.conf"
lib FreeBSD 'bsd_find_tool() { return 1; }; bsd_install_doas' > /dev/null 2>&1
check doas-absent-no-file "$(ls "$WORK/doas.conf" 2>/dev/null)" ""

# With neither tool installed, the sudoers drop-in is already written, so installing sudo is
# enough. OpenBSD's sudoers only gets its includedir line from the installer, so it says to
# run the installer again there. doas always needs the installer to add its rules.
msg=$(lib FreeBSD 'bsd_find_tool() { return 1; }; bsd_check_priv' 2>&1)
case "$msg" in
  *reinstalled* | *"run the installer again so /etc/sudoers"*) ko "no-tool-freebsd-sudo-enough ($msg)" ;;
  *"installing sudo is enough"*"doas"*"installer again"*) ok no-tool-freebsd-sudo-enough ;;
  *) ko "no-tool-freebsd-sudo-enough ($msg)" ;;
esac
msg=$(lib OpenBSD 'bsd_find_tool() { return 1; }; bsd_check_priv' 2>&1)
case "$msg" in
  *reinstalled*) ko "no-tool-openbsd-include ($msg)" ;;
  *"run the installer again so /etc/sudoers"*"@includedir"*) ok no-tool-openbsd-include ;;
  *) ko "no-tool-openbsd-include ($msg)" ;;
esac

# OpenBSD's sudoers has no includedir line: the install adds one in a marked block, only to an
# existing /etc/sudoers, and only when visudo accepts the result.
visudo_ok='bsd_find_tool() { [ "$1" = visudo ] && echo visudo_stub; }; visudo_stub() { return 0; }'
printf 'root ALL=(ALL) SETENV: ALL\n' > "$WORK/sudoers"; chmod 0440 "$WORK/sudoers"; cp "$WORK/sudoers" "$WORK/sudoers.orig"
lib OpenBSD "$visudo_ok; bsd_include_sudoers_d" > /dev/null 2>&1
lib OpenBSD "$visudo_ok; bsd_include_sudoers_d" > /dev/null 2>&1
check include-added-once "$(grep -c "^@includedir $WORK/sudoers.d\$" "$WORK/sudoers")" 1
check include-mode-kept "$(ls -l "$WORK/sudoers" | cut -c1-10)" "-r--r-----"
# The block stays while a drop-in of either build is left
lib OpenBSD "$visudo_ok; bsd_install_sudoers; bsd_remove_sudoers_include" > /dev/null 2>&1
check include-kept-while-dropin "$(grep -c "^@includedir $WORK/sudoers.d\$" "$WORK/sudoers")" 1
rm -f "$WORK/sudoers.d"/dynatrace-bindplane-otel-collector*
lib OpenBSD "$visudo_ok; bsd_remove_sudoers_include" > /dev/null 2>&1
if cmp -s "$WORK/sudoers" "$WORK/sudoers.orig"; then ok include-remove-byte-identical; else ko include-remove-byte-identical; fi
lib OpenBSD 'bsd_find_tool() { [ "$1" = visudo ] && echo visudo_stub; }; visudo_stub() { return 1; }; bsd_include_sudoers_d' > /dev/null 2>&1
if cmp -s "$WORK/sudoers" "$WORK/sudoers.orig"; then ok include-invalid-live-untouched; else ko include-invalid-live-untouched; fi
rm -f "$WORK/sudoers"; printf 'root ALL=(ALL) SETENV: ALL\n@includedir %s\n' "$WORK/sudoers.d" > "$WORK/sudoers"; cp "$WORK/sudoers" "$WORK/sudoers.has"
lib OpenBSD "$visudo_ok; bsd_include_sudoers_d" > /dev/null 2>&1
if cmp -s "$WORK/sudoers" "$WORK/sudoers.has"; then ok include-already-present; else ko include-already-present; fi
rm -f "$WORK/sudoers"
lib OpenBSD "$visudo_ok; bsd_include_sudoers_d" > /dev/null 2>&1
check include-no-sudoers-not-created "$(ls "$WORK/sudoers" 2>/dev/null)" ""

rm -rf "$WORK"
echo "pass=$pass fail=$fail"; [ $fail -eq 0 ]
