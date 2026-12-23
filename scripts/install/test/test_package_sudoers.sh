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

# Tests for install_sudoers in the package's postinstall.sh, which writes the
# sudoers drop-in that remote updates need.
# Usage: test_package_sudoers.sh [path-to-install_unix.sh]
# The package scripts are found next to install_unix.sh, in ../package. The
# function runs with set -e, as the script does, with the drop-in and the
# systemctl path moved into a temporary directory, and with stubs for
# systemctl, chown and visudo, so the test runs unprivileged.
SCRIPT=${1:-$(dirname "$0")/../install_unix.sh}
PKG=$(dirname "$SCRIPT")/../package
WORK=$(mktemp -d)
pass=0; fail=0

for f in remove_sudoers install_sudoers; do
  sed -n "/^$f() {\$/,/^}\$/p" "$PKG/postinstall.sh"
done | sed -e 's#{{\.ProjectName}}#dynatrace-bindplane-otel-collector#g' \
  -e 's#^  systemctl_paths=.*#  systemctl_paths="$ROOT/systemctl"#' > "$WORK/lib.sh"

# The visudo stub accepts every file, only files without requiretty as sudo-rs
# does, or no file.
mkdir -p "$WORK/stub"
printf '#!/bin/sh\n' > "$WORK/stub/systemctl"
printf '#!/bin/sh\n' > "$WORK/stub/chown"
cat > "$WORK/stub/visudo" << 'EOF'
#!/bin/sh
case "$VISUDO" in
  all) exit 0 ;;
  sudo-rs) ! grep -q requiretty "$2" ;;
  *) exit 1 ;;
esac
EOF
chmod +x "$WORK/stub/systemctl" "$WORK/stub/chown" "$WORK/stub/visudo"

# run_case <name> <VISUDO> <expect>
# expect is "exit" for an install that fails and leaves no file, or
# "<lines with requiretty> <rules>" counted in the drop-in.
run_case() {
  name=$1 visudo=$2; shift 2; want=$*
  ROOT="$WORK/$name"; mkdir -p "$ROOT/sudoers.d"
  cp "$WORK/stub/systemctl" "$ROOT/systemctl"
  file="$ROOT/sudoers.d/dynatrace-bindplane-otel-collector"
  if ROOT="$ROOT" VISUDO="$visudo" PATH="$WORK/stub:$PATH" sh -c "
    set -e
    DBDOT_USER=dbdot
    sudoers_file='$file'
    . '$WORK/lib.sh'
    install_sudoers
  " > "$ROOT/out" 2>&1; then
    got="$(grep -c requiretty "$file") $(grep -c '^dbdot ALL=(root) NOPASSWD: ' "$file")"
  else
    got="exit"
    [ -z "$(ls "$ROOT/sudoers.d")" ] || got="exit with files left"
  fi
  if [ "$got" = "$want" ]; then
    pass=$((pass+1)); echo "PASS $name"
  else
    fail=$((fail+1)); echo "FAIL $name (got '$got', want '$want')"; tail -3 "$ROOT/out"
  fi
}

#        name    VISUDO  expect
run_case sudo    all     2 2
run_case sudo-rs sudo-rs 0 2
run_case invalid none    exit

[ -n "$KEEP" ] || rm -rf "$WORK"
echo "pass=$pass fail=$fail"; [ $fail -eq 0 ]
