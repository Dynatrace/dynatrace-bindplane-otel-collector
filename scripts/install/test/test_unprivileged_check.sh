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

# Tests for install_unix.sh unprivileged_check, which warns when the collector
# will run as an unprivileged user but sudo is missing.
# Usage: test_unprivileged_check.sh [path-to-install_unix.sh]
# Sources the script with main stripped, on a PATH of symlinks without sudo and
# visudo, plus stubs for them when the case has sudo.
SCRIPT=${1:-$(dirname "$0")/../install_unix.sh}
WORK=$(mktemp -d)
sed '$d' "$SCRIPT" > "$WORK/lib.sh"   # drop trailing main "$@"
pass=0; fail=0

bin="$WORK/bin"; mkdir -p "$bin" "$WORK/sudo"
for p in $(IFS=:; for d in $PATH; do printf '%s\n' "$d"/*; done); do
  [ -e "$p" ] && [ ! -e "$bin/${p##*/}" ] || continue   # first match on PATH wins, like the shell
  case "${p##*/}" in sudo|visudo) continue ;; esac
  ln -s "$p" "$bin/${p##*/}"
done
for t in sudo visudo; do printf '#!/bin/sh\n' > "$WORK/sudo/$t"; chmod +x "$WORK/sudo/$t"; done

# run_case <name> <SVC_PRE> <DBDOT_UNPRIVILEGED or unset> <unit: no|bare|user> <drop-in: no|user> <sudo: yes|no> <expect: warn|check|skip>
# unit and drop-in are the User= they set, or "no" when there is none. A
# "bare" unit has no User=, so systemd runs it as root.
# warn: checks for sudo and warns, check: checks for sudo without a warning, skip: no check.
# A user written as "sp:name" gets spaces around "=", and one written as
# "tr:name" a trailing space. systemd accepts both.
user_line() {
  case "$1" in
    sp:*) printf 'User = %s' "${1#sp:}" ;;
    tr:*) printf 'User=%s ' "${1#tr:}" ;;
    *) printf 'User=%s' "$1" ;;
  esac
}

run_case() {
  name=$1 svc=$2 value=$3 unit=$4 dropin=$5 sudo=$6 want=$7
  dir="$WORK/$name"; mkdir -p "$dir"
  case "$unit" in
    no) ;;
    bare) printf '[Service]\nType=simple\n' > "$dir/unit" ;;
    *) printf '[Service]\n%s\n' "$(user_line "$unit")" > "$dir/unit" ;;
  esac
  [ "$dropin" != no ] && printf '[Service]\n%s\n' "$(user_line "$dropin")" > "$dir/dropin"
  path="$bin"
  [ "$sudo" = yes ] && path="$WORK/sudo:$path"
  set_value="unset DBDOT_UNPRIVILEGED"
  [ "$value" != unset ] && set_value="DBDOT_UNPRIVILEGED='$value'"
  # Set the value after sourcing install_unix.sh, which reads the host's
  # package override files.
  out=$(unset TERM; PATH="$path" "$bin/sh" -c "
    . '$WORK/lib.sh'
    $set_value
    build='${case_build:-full}'
    SVC_PRE='$svc'
    SYSTEMD_UNIT_PATH='$dir/unit'
    SYSTEMD_USER_DROPIN_PATH='$dir/dropin'
    unprivileged_check
  " 2>&1); rc=$?
  got=skip
  case "$out" in *"checking for sudo"*) got=check ;; esac
  case "$out" in *"sudo is not installed"*) got=warn ;; esac
  if [ $rc -eq 0 ] && [ "$got" = "$want" ]; then
    pass=$((pass+1)); echo "PASS $name"
  else
    fail=$((fail+1)); echo "FAIL $name (rc=$rc, got $got, want $want)"; printf '%s\n' "$out" | tail -3
  fi
}

# Releases that ran the collector as root by default wrote User=root in the
# unit, and the drop-in for other users. Later ones write DBDOT_USER in the
# unit, and the drop-in with User=root for root installs.
#        name                  SVC_PRE   value  unit  dropin sudo expect
run_case new-default-no-sudo   systemctl unset  no    no     no   warn
run_case new-default-sudo      systemctl unset  no    no     yes  check
run_case old-root-default      systemctl unset  root  no     no   skip
run_case old-bare-unit-default systemctl unset  bare  no     no   skip
run_case old-user-default      systemctl unset  root  dbdot  no   warn
run_case root-install-default  systemctl unset  dbdot root   no   skip
run_case root-install-trailing systemctl unset  dbdot tr:root no  skip
run_case user-install-default  systemctl unset  dbdot no     no   warn
run_case user-install-spaced   systemctl unset  sp:dbdot no  no   warn
run_case user-install-sudo     systemctl unset  dbdot no     yes  check
run_case true-no-sudo          systemctl true   root  no     no   warn
run_case false-no-sudo         systemctl false  no    no     no   skip
run_case sysv-default          service   unset  no    no     no   skip
run_case sysv-true             service   true   no    no     no   skip
# The slim package still runs the collector as root, so the check skips it.
case_build=slim
run_case slim-default          systemctl unset  no    no     no   skip
run_case slim-true             systemctl true   no    no     no   skip
case_build=full
[ -n "$KEEP" ] || rm -rf "$WORK"
echo "pass=$pass fail=$fail"; [ $fail -eq 0 ]
