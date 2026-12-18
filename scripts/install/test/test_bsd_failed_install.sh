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

# Tests what a failed new install on the BSDs and SunOS leaves for the next run. Before the
# package is copied in, the install removes the user it created, so a rerun creates it
# again. Once the user owns files in the install directory, it keeps the user: removing it
# would leave those files to a UID that a rerun can't reuse, and the rerun's copy into them
# would fail. A new install also refuses an install directory with files when the user
# doesn't exist, since the user can't own them. Commands that would change the host are
# shell functions.
# Usage: test_bsd_failed_install.sh [path-to-install_unix.sh]
SCRIPT=${1:-$(dirname "$0")/../install_unix.sh}
WORK=$(mktemp -d)
sed '$d' "$SCRIPT" > "$WORK/lib.sh"   # drop trailing main "$@"
SERVICE_DIR=$(dirname "$SCRIPT")/../../service
pass=0; fail=0
ok() { pass=$((pass+1)); echo "PASS $1"; }
ko() { fail=$((fail+1)); echo "FAIL $1"; }

full=dynatrace-bindplane-otel-collector

# make_package <os> <file> writes a package with the binary and the service template of <os>.
make_package() {
  _pkg="$WORK/pkg-$1"
  mkdir -p "$_pkg/install"
  echo bin > "$_pkg/$full"
  echo "receivers:" > "$_pkg/config.yaml"
  case "$1" in
    SunOS) cp "$SERVICE_DIR/sunos/$full.xml" "$_pkg/install/" ;;
    *) cp "$SERVICE_DIR/bsd/dynatrace_bindplane_otel_collector.rc.subr" "$_pkg/install/" ;;
  esac
  (cd "$_pkg" && tar -czf "$2" .)
}
make_package FreeBSD "$WORK/freebsd.tar.gz"
make_package SunOS "$WORK/sunos.tar.gz"
echo "not a package" > "$WORK/broken.tar.gz"

# install <case> <os> <package> <failure>
# Runs install_bsd for a new install as dbdot, with the user and group databases, chown and
# the privilege drop stubbed. A file stands for the user, so it exists once created. <failure>
# says where the install fails: "after" fails it after install_bsd, as a service that
# doesn't start does; "none" leaves it to install_bsd. Prints the log of the user commands.
install() {
  _dir="$WORK/$1"
  mkdir -p "$_dir"
  printf 'root:*:0:0::0:0:Charlie &:/root:/bin/sh\n' > "$_dir/passwd"
  printf 'wheel:*:0:root\n' > "$_dir/group"
  : > "$_dir/log"
  _fail=""
  if [ "$4" = after ]; then _fail='error_exit "$LINENO" "Failed to start service"'; fi
  sh -c ". '$WORK/lib.sh'; OS_TYPE=$2; build=full; set_build
    DBDOT_UNPRIVILEGED=true; DBDOT_USER=dbdot; DBDOT_GROUP=dbdot; DBDOT_SKIP_RUNTIME_USER_CREATION=false
    DBDOT_CONFIG_HOME='$_dir/home'; BSD_RC_SCRIPT='$_dir/rc'; SUNOS_MANIFEST='$_dir/manifest.xml'
    TMP_DIR='$_dir'; package_out_file_path='$3'
    BSD_PASSWD_FILE='$_dir/passwd'; BSD_GROUP_FILE='$_dir/group'
    id() { [ -f '$_dir/user' ]; }
    bsd_group_exists() { [ -f '$_dir/group-made' ]; }
    pw() { echo \"pw \$*\" >> '$_dir/log'
      case \$1 in useradd) : > '$_dir/user' ;; userdel) rm -f '$_dir/user' ;; groupadd) : > '$_dir/group-made' ;; esac; }
    useradd() { echo \"useradd \$*\" >> '$_dir/log'; : > '$_dir/user'; }
    userdel() { echo \"userdel \$*\" >> '$_dir/log'; rm -f '$_dir/user'; }
    groupadd() { echo \"groupadd \$*\" >> '$_dir/log'; : > '$_dir/group-made'; }
    passwd() { :; }
    chown() { :; }
    run_as_collector() { \"\$@\"; }
    svccfg() { [ \"\$1\" = validate ]; }
    bsd_setup_privileges() { :; }
    install_bsd > /dev/null 2>&1
    $_fail" > "$_dir/out" 2>&1
  cat "$_dir/log"
}

# A failure before anything is copied in removes the user the install created
log=$(install early-freebsd FreeBSD "$WORK/broken.tar.gz" none)
case "$log" in
  *"pw useradd dbdot"*"pw userdel dbdot"*) ok early-failure-removes-user-freebsd ;;
  *) ko early-failure-removes-user-freebsd; echo "$log" | sed 's/^/  /' ;;
esac
log=$(install early-sunos SunOS "$WORK/broken.tar.gz" none)
case "$log" in
  *"useradd "*"userdel dbdot"*) ok early-failure-removes-user-sunos ;;
  *) ko early-failure-removes-user-sunos; echo "$log" | sed 's/^/  /' ;;
esac

# A failure once the user owns the copied files keeps the user
log=$(install late-freebsd FreeBSD "$WORK/freebsd.tar.gz" after)
case "$log" in
  *userdel*) ko late-failure-keeps-user-freebsd; echo "$log" | sed 's/^/  /' ;;
  *"pw useradd dbdot"*) ok late-failure-keeps-user-freebsd ;;
  *) ko late-failure-keeps-user-freebsd; echo "$log" | sed 's/^/  /'; sed 's/^/  /' "$WORK/late-freebsd/out" ;;
esac
if [ -f "$WORK/late-freebsd/home/$full" ]; then ok late-failure-copied-freebsd; else ko late-failure-copied-freebsd; fi
# On SunOS the SMF import fails after the copy
log=$(install late-sunos SunOS "$WORK/sunos.tar.gz" none)
case "$log" in
  *userdel*) ko late-failure-keeps-user-sunos; echo "$log" | sed 's/^/  /' ;;
  *"useradd "*) ok late-failure-keeps-user-sunos ;;
  *) ko late-failure-keeps-user-sunos; echo "$log" | sed 's/^/  /'; sed 's/^/  /' "$WORK/late-sunos/out" ;;
esac
if [ -f "$WORK/late-sunos/home/$full" ]; then ok late-failure-copied-sunos; else ko late-failure-copied-sunos; fi

# leftover <os> refuses or accepts a new install into a directory with a file, when the
# runtime user doesn't exist.
leftover() {
  _dir="$WORK/leftover-$1"
  mkdir -p "$_dir/home"
  : > "$_dir/home/$full"
  sh -c ". '$WORK/lib.sh'; OS_TYPE=$1; build=full; set_build
    DBDOT_CONFIG_HOME='$_dir/home'; RUN_USER=dbdot-test-no-such-user
    id() { return 1; }
    bsd_check_leftover_files" 2>&1
}
for os in FreeBSD SunOS; do
  msg=$(leftover $os)
  case "$msg" in
    *"$WORK/leftover-$os/home holds files that dbdot-test-no-such-user doesn't own, such as $WORK/leftover-$os/home/$full"*) ok "leftover-without-user-refused-$os" ;;
    *) ko "leftover-without-user-refused-$os"; echo "$msg" | sed 's/^/  /' ;;
  esac
done
# An empty install directory is not a leftover
mkdir -p "$WORK/empty-home"
if sh -c ". '$WORK/lib.sh'; OS_TYPE=FreeBSD; build=full; set_build
    DBDOT_CONFIG_HOME='$WORK/empty-home'; RUN_USER=dbdot-test-no-such-user
    id() { return 1; }
    bsd_check_leftover_files" > /dev/null 2>&1; then
  ok leftover-empty-dir-accepted
else
  ko leftover-empty-dir-accepted
fi

rm -rf "$WORK"
echo "pass=$pass fail=$fail"; [ $fail -eq 0 ]
