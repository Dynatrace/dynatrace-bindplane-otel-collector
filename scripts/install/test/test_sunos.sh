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

# Tests the install_unix.sh SunOS path (Oracle Solaris 11.4 and illumos): the names and
# download URL per OS, the architecture check, the package type, the SMF manifest the
# install writes, the runtime user it picks, the user it creates, the sudoers rules, and the
# commands it prints. Commands that would change the host are shell functions.
# Usage: test_sunos.sh [path-to-install_unix.sh]
SCRIPT=${1:-$(dirname "$0")/../install_unix.sh}
WORK=$(mktemp -d)
sed '$d' "$SCRIPT" > "$WORK/lib.sh"   # drop trailing main "$@"
SMF_DIR=$(dirname "$SCRIPT")/../../service/sunos
pass=0; fail=0
ok() { pass=$((pass+1)); echo "PASS $1"; }
ko() { fail=$((fail+1)); echo "FAIL $1"; }

# check <name> <got> <want>
check() { if [ "$2" = "$3" ]; then ok "$1"; else ko "$1 (got '$2', want '$3')"; fi; }

full=dynatrace-bindplane-otel-collector
fmri=svc:/application/$full:default

# Names, package type and download URL on each SunOS. uname -o tells illumos from Solaris.
names() {
  DBDOT_CONFIG_HOME='' sh -c ". '$WORK/lib.sh'; OS_TYPE=SunOS
    uname() { case \"\$1\" in -o) echo $1 ;; *) echo SunOS ;; esac; }
    build=full; set_build; version=1.2.3; os_arch=amd64; set_package_type; set_download_urls; set_file_names
    echo \"\$PACKAGE_NAME \$SUNOS_FMRI \$package_type \$collector_download_url \${package_out_file_path##*/}\"" 2>&1
}
check names-solaris "$(names Solaris)" \
  "$full $fmri smf https://dbdot.bindplane.com/v1.2.3/$full-v1.2.3-solaris-amd64.tar.gz $full-v1.2.3-solaris-amd64.tar.gz"
check names-illumos "$(names illumos)" \
  "$full $fmri smf https://dbdot.bindplane.com/v1.2.3/$full-v1.2.3-illumos-amd64.tar.gz $full-v1.2.3-illumos-amd64.tar.gz"

# uname -p says i386 on 64-bit SunOS, so the kernel's ISA comes from isainfo -k. Go builds
# SunOS for amd64 only. An empty <want> means set_os_arch must fail.
arch() {
  sh -c ". '$WORK/lib.sh'; OS_TYPE=SunOS
    uname() { case \"\$1\" in -p) echo i386 ;; -m) echo i86pc ;; *) echo SunOS ;; esac; }
    isainfo() { echo $1; }
    set_os_arch > /dev/null; echo \"\$os_arch\"" 2>/dev/null
}
check arch-sunos-amd64 "$(arch amd64)" amd64
check arch-sunos-sparc "$(arch sparcv9)" ""

# Only the full build is released for SunOS
build_arch() {
  if sh -c ". '$WORK/lib.sh'; OS_TYPE=SunOS; build=$1; os_arch=amd64; check_build_arch" > /dev/null 2>&1; then echo ok; else echo refused; fi
}
check build-arch-sunos-full "$(build_arch full)" ok
check build-arch-sunos-slim "$(build_arch slim)" refused

# Supported OS and arch checks accept SunOS
os_ok=$(sh -c ". '$WORK/lib.sh'; uname() { case \"\$1\" in -s) echo SunOS ;; -p) echo i386 ;; *) echo SunOS ;; esac; }
  isainfo() { echo amd64; }
  OS_TYPE=SunOS; os_check > /dev/null && os_arch_check > /dev/null && echo yes" 2>/dev/null)
check os-and-arch-check-sunos "$os_ok" yes

# SunOS keeps service defaults in /etc/default, as Linux does
check settings-sunos "$(sh -c ". '$WORK/lib.sh'; OS_TYPE=SunOS; build=full; set_build; echo \"\$SETTINGS_FILE\"" 2>&1)" /etc/default/$full

# The manifest the install writes from the packaged template, for the install directory and user
render() {
  sh -c ". '$WORK/lib.sh'; OS_TYPE=SunOS; build=full; DBDOT_CONFIG_HOME=$1; set_build
    RUN_USER=$2; RUN_GROUP=$3; sunos_render_manifest '$SMF_DIR/$full.xml' '$WORK/smf-out'" > /dev/null 2>&1 || return 1
  cat "$WORK/smf-out"
}
out=$(render /srv/dbdot dbdot dbdot)
case "$out" in
  *"<service_bundle type=\"manifest\" name=\"$full\">"*"<service name=\"application/$full\" type=\"service\" version=\"1\">"*"exec=\"/srv/dbdot/$full --config /srv/dbdot/config.yaml\""*'working_directory="/srv/dbdot"'*'<method_credential user="dbdot" group="dbdot"/>'*'"BINDPLANE_COLLECTOR_HOME" value="/srv/dbdot"'*'"BINDPLANE_COLLECTOR_STORAGE" value="/srv/dbdot/storage"'*'name="duration" type="astring" value="child"'*) ok smf-render-dbdot ;;
  *) ko smf-render-dbdot; echo "$out" | sed 's/^/  /' | head -60 ;;
esac
out=$(render /opt/$full root root)
case "$out" in
  *'<method_credential user="root" group="root"/>'*) ok smf-render-root ;;
  *) ko smf-render-root; echo "$out" | sed 's/^/  /' | head -60 ;;
esac
# The rendered manifest keeps the indentation of the template
check smf-render-indent "$(render /srv/dbdot dbdot dbdot | grep -c '^ *<method_credential user="dbdot"')" 1
# A path that would break the XML attribute is refused
if render "/srv/a\\'b" dbdot dbdot > /dev/null 2>&1; then ko smf-render-refuses-quote; else ok smf-render-refuses-quote; fi
if render "/srv/a\\&b" dbdot dbdot > /dev/null 2>&1; then ko smf-render-refuses-amp; else ok smf-render-refuses-amp; fi
# A template missing an expected line is refused rather than installed half-rendered
printf '<service_bundle type="manifest" name="x">\n' > "$WORK/bad-template"
if sh -c ". '$WORK/lib.sh'; OS_TYPE=SunOS; build=full; set_build; RUN_USER=dbdot; RUN_GROUP=dbdot
    sunos_render_manifest '$WORK/bad-template' '$WORK/smf-bad'" > /dev/null 2>&1; then
  ko smf-render-refuses-bad-template
else
  ok smf-render-refuses-bad-template
fi
[ -e "$WORK/smf-bad" ] && ko smf-render-bad-leaves-nothing || ok smf-render-bad-leaves-nothing

# The runtime user: a new install runs as DBDOT_USER, an existing install keeps the user its
# manifest runs as, and a change of user is refused. A manifest without a method_credential
# ran as root, whose group on SunOS is root.
runtime() {
  name=$1 smf=$2 unpriv=$3 want=$4
  if [ "$smf" = none ]; then rm -f "$WORK/smf-installed"; else printf '%s\n' "$smf" > "$WORK/smf-installed"; fi
  got=$(DBDOT_UNPRIVILEGED=$unpriv sh -c ". '$WORK/lib.sh'; OS_TYPE=SunOS; build=full; set_build
    SUNOS_MANIFEST='$WORK/smf-installed'; bsd_resolve_runtime > /dev/null; echo \"\$DBDOT_UNPRIVILEGED \$RUN_USER \$RUN_GROUP\"" 2>/dev/null)
  rc_exit=$?
  if { [ -z "$want" ] && [ $rc_exit -ne 0 ]; } || { [ -n "$want" ] && [ $rc_exit -eq 0 ] && [ "$got" = "$want" ]; }; then ok "runtime-$name"
  else ko "runtime-$name (rc=$rc_exit, got '$got', want '$want')"; fi
}
runtime new-default         none                                                  ""    "true dbdot dbdot"
runtime new-root            none                                                  false "false root root"
runtime keep-legacy-root    '<exec_method name="start"/>'                         ""    "false root root"
runtime keep-root           '        <method_credential user="root" group="root"/>' ""    "false root root"
runtime keep-user           '        <method_credential user="dbdot" group="dbdot"/>' "" "true dbdot dbdot"
runtime refuse-user-to-root '        <method_credential user="dbdot" group="dbdot"/>' false ""
msg=$(DBDOT_UNPRIVILEGED=true sh -c ". '$WORK/lib.sh'; OS_TYPE=SunOS; build=full; set_build
  printf '<x/>\n' > '$WORK/smf-installed'; SUNOS_MANIFEST='$WORK/smf-installed'; bsd_resolve_runtime" 2>&1)
case "$msg" in
  *"set by $WORK/smf-installed"*"DBDOT_UNPRIVILEGED=false in /etc/default/$full"*) ok runtime-refuse-names-manifest-and-settings ;;
  *) ko runtime-refuse-names-manifest-and-settings; echo "$msg" | sed 's/^/  /' ;;
esac

# A new unprivileged install refuses an install directory holding files the runtime user
# doesn't own. Solaris find has no -mindepth, so the check must not depend on it: find here
# fails on -mindepth as Solaris find does. The directory itself doesn't count.
leftover() {
  sh -c ". '$WORK/lib.sh'; OS_TYPE=SunOS; build=full; set_build
    find() { for a in \"\$@\"; do [ \"\$a\" = -mindepth ] && { echo 'find: bad option -mindepth' >&2; return 1; }; done; command find \"\$@\"; }
    DBDOT_CONFIG_HOME='$1'; RUN_USER='$2'; bsd_check_leftover_files" > /dev/null 2>&1 && echo ok || echo refused
}
me_user=$(id -un)
mkdir -p "$WORK/home-mine" "$WORK/home-left"; : > "$WORK/home-mine/config.yaml"; : > "$WORK/home-left/config.yaml"
check leftover-own-files-ok      "$(leftover "$WORK/home-mine" "$me_user")" ok
check leftover-other-files-refused "$(leftover "$WORK/home-left" nobody)" refused

# The user the install creates: groupadd and useradd with a free system ID, no login shell,
# and the install directory as home. useradd locks the account, and PAM then refuses it sudo,
# so passwd -N leaves it with no password instead.
mkuser() {
  printf 'root:x:0:0:Super-User:/root:/usr/bin/bash\nx:x:999:999::/:/usr/bin/false\n' > "$WORK/passwd"
  printf 'root::0:\ny::998:\n' > "$WORK/group"
  : > "$WORK/mkuser-log"
  sh -c ". '$WORK/lib.sh'; trap - EXIT; OS_TYPE=SunOS; build=full; set_build; RUN_USER=dbdot; RUN_GROUP=dbdot
    BSD_PASSWD_FILE='$WORK/passwd'; BSD_GROUP_FILE='$WORK/group'
    id() { return 1; }
    groupadd() { echo \"groupadd \$*\" >> '$WORK/mkuser-log'; }
    useradd() { echo \"useradd \$*\" >> '$WORK/mkuser-log'; }
    passwd() { echo \"passwd \$*\" >> '$WORK/mkuser-log'; }
    bsd_create_user > /dev/null; echo \"created_bsd_user=\$created_bsd_user\" >> '$WORK/mkuser-log'" > /dev/null 2>&1
  cat "$WORK/mkuser-log"
}
check mkuser-sunos "$(mkuser)" "groupadd -g 997 dbdot
useradd -u 997 -g dbdot -d /opt/$full -s /usr/bin/false -c DBDOT collector dbdot
passwd -N dbdot
created_bsd_user=true"

# The commands the collector user may run as root through sudo: stop, start and restart of
# its own service instance, by absolute path, in the sudoers.d folder sudo reads on SunOS
check priv-commands-sunos "$(sh -c ". '$WORK/lib.sh'; OS_TYPE=SunOS; build=full; set_build; bsd_priv_commands" 2>&1)" \
"/usr/sbin/svcadm disable -s -t $fmri
/usr/sbin/svcadm enable -s -t $fmri
/usr/sbin/svcadm restart $fmri"
check sudoers-dir-sunos  "$(sh -c ". '$WORK/lib.sh'; OS_TYPE=SunOS; bsd_sudoers_dir" 2>&1)"  /etc/sudoers.d
check sudoers-file-sunos "$(sh -c ". '$WORK/lib.sh'; OS_TYPE=SunOS; bsd_sudoers_file" 2>&1)" /etc/sudoers

# SmartOS zones (and pkgsrc on other illumos) have no /usr/bin/sudo. Their sudo is pkgsrc's in
# /opt/local, which reads /opt/local/etc/sudoers and its sudoers.d. The folder follows the sudo found.
pkgsrc_sudo='bsd_find_tool() { [ "$1" = sudo ] && echo /opt/local/bin/sudo; }'
check sudoers-dir-sunos-pkgsrc  "$(sh -c ". '$WORK/lib.sh'; OS_TYPE=SunOS; $pkgsrc_sudo; bsd_sudoers_dir" 2>&1)"  /opt/local/etc/sudoers.d
check sudoers-file-sunos-pkgsrc "$(sh -c ". '$WORK/lib.sh'; OS_TYPE=SunOS; $pkgsrc_sudo; bsd_sudoers_file" 2>&1)" /opt/local/etc/sudoers
# The real lookup knows the pkgsrc paths
case "$(sed -n '/^bsd_find_tool()/,/^}/p' "$SCRIPT")" in
  *'/opt/local/bin/sudo'*'/opt/local/sbin/visudo'*) ok find-tool-pkgsrc-sudo ;;
  *) ko find-tool-pkgsrc-sudo ;;
esac

# The drop-in escapes the colons of the FMRI, which sudoers reads as separators in a command's
# arguments, so visudo accepts it
dropin=$(sh -c ". '$WORK/lib.sh'; trap - EXIT; OS_TYPE=SunOS; build=full; set_build; RUN_USER=dbdot
  BSD_ROOT_UID=$(id -u); BSD_SUDOERS_DIR='$WORK/sudoers.d'; bsd_find_tool() { return 1; }
  bsd_install_sudoers > /dev/null 2>&1; cat '$WORK/sudoers.d/$full'" 2>&1)
case "$dropin" in
  *'dbdot ALL=(root) NOPASSWD: /usr/sbin/svcadm restart svc\:/application/'"$full"'\:default'*) ok sudoers-escapes-fmri ;;
  *) ko sudoers-escapes-fmri; echo "$dropin" | sed 's/^/  /' ;;
esac
if command -v visudo > /dev/null 2>&1; then
  if visudo -cf "$WORK/sudoers.d/$full" > /dev/null 2>&1; then ok sudoers-visudo-accepts; else ko sudoers-visudo-accepts; visudo -cf "$WORK/sudoers.d/$full"; fi
fi

# The installer names the tool that ran it: sudo, or nothing in a root shell or under pfexec
sudo_cmd() { env -u SUDO_USER -u DOAS_USER $1 sh -c ". '$WORK/lib.sh'; OS_TYPE=SunOS; set_sudo_cmd; echo \"[\$SUDO_CMD]\"" 2>/dev/null; }
check sudo-cmd-sunos-root "$(sudo_cmd)" "[]"
check sudo-cmd-sunos-sudo "$(sudo_cmd SUDO_USER=me)" "[sudo]"

# The service commands the install prints
out=$(sh -c ". '$WORK/lib.sh'; OS_TYPE=SunOS; SVC_PRE=svcadm; build=full; set_build; version=1.2.3
    SUDO_CMD=sudo; display_results" 2>/dev/null)
case "$out" in
  *"sudo svcadm enable $fmri"*"sudo svcadm disable $fmri"*"svcs -l $fmri"*"sudo tail -f /opt/$full/log/collector.log"*"install_unix.sh -r --build full"*) ok results-sunos ;;
  *) ko results-sunos; echo "$out" | sed 's/^/  /' ;;
esac

# Oracle Solaris sed, /usr/bin and /usr/xpg4/bin alike, has no -r. The output functions must
# still print, without the indenting filter, as on AIX. Here sed refuses -r as Solaris sed does.
mkdir -p "$WORK/oldsed"
cat > "$WORK/oldsed/sed" <<'SED'
#!/bin/sh
for a in "$@"; do [ "$a" = -r ] && { echo 'sed: illegal option -- r' >&2; exit 2; }; done
exec /usr/bin/sed "$@"
SED
chmod +x "$WORK/oldsed/sed"
out=$(PATH="$WORK/oldsed:$PATH" sh -c ". '$WORK/lib.sh'; OS_TYPE=SunOS; info 'hello sunos'" 2>&1)
case "$out" in
  *"hello sunos"*) ok output-without-sed-r ;;
  *) ko "output-without-sed-r (got '$out')" ;;
esac

# Uninstall on Oracle Solaris removes the manifest and lets manifest-import delete the service:
# svccfg delete would mask a manifest-delivered service, and a reinstall would then import
# nothing. illumos has no masking, so it deletes the service with svccfg.
uninst() {
  : > "$WORK/smf-log"; : > "$WORK/mf"
  sh -c ". '$WORK/lib.sh'; trap - EXIT; OS_TYPE=SunOS; build=full; set_build; SUNOS_MANIFEST='$WORK/mf'
    uname() { case \"\$1\" in -o) echo $1 ;; *) echo SunOS ;; esac; }
    bsd_remove_privileges() { :; }
    gone=false
    svcs() { echo \"svcs \$*\" >> '$WORK/smf-log'; [ \$gone = false ] || return 1; case \"\$*\" in *state*) echo online ;; esac; }
    svcadm() { echo \"svcadm \$*\" >> '$WORK/smf-log'; case \"\$*\" in *manifest-import*) gone=true ;; esac; }
    svccfg() { echo \"svccfg \$*\" >> '$WORK/smf-log'; gone=true; }
    sleep() { :; }
    sunos_uninstall_service > /dev/null; [ -e '$WORK/mf' ] && echo 'manifest kept' >> '$WORK/smf-log'" > /dev/null 2>&1
  grep -E '^(svcadm|svccfg)|manifest kept' "$WORK/smf-log"
}
check uninstall-solaris "$(uninst Solaris)" "svcadm disable -s $fmri
svcadm restart svc:/system/manifest-import:default"
check uninstall-illumos "$(uninst illumos)" "svcadm disable -s $fmri
svccfg delete -f svc:/application/$full"

# After the import the install waits until SMF has the manifest's user and command: Oracle
# Solaris imports a manifest in /lib/svc/manifest in the background, through manifest-import.
imported() {
  sh -c ". '$WORK/lib.sh'; trap - EXIT; OS_TYPE=SunOS; build=full; DBDOT_CONFIG_HOME=/opt/x; set_build; RUN_USER=dbdot
    echo 0 > '$WORK/svcprop-n'
    # svcprop runs in a command substitution, so the call count lives in a file
    svcprop() { n=\$((\$(cat '$WORK/svcprop-n') + 1)); echo \$n > '$WORK/svcprop-n'; [ \$n -gt $1 ] || return 1
      case \"\$*\" in *start/user*) echo $2 ;; *start/exec*) echo '/opt/x/$full --config /opt/x/config.yaml' ;; esac; }
    sleep() { :; }
    sunos_wait_imported && echo ready || echo timeout" 2>/dev/null
}
check wait-imported-later    "$(imported 6 dbdot)" ready
check wait-imported-old-user "$(imported 0 root)"  timeout

# The SmartOS global zone boots from a ramdisk: a user added to /etc is gone after a reboot, and
# useradd fails. The collector runs as root there, from a manifest in /opt/custom/smf, which
# SmartOS imports at every boot. A SmartOS zone keeps its /etc, so it installs like other illumos.
smartos="uname() { case \"\$1\" in -o) echo illumos ;; -v) echo joyent_20261207T202507Z ;; *) echo SunOS ;; esac; }"
smf_path() {
  sh -c ". '$WORK/lib.sh'; OS_TYPE=SunOS; uname() { case \"\$1\" in -v) echo $1 ;; *) echo SunOS ;; esac; }
    zonename() { echo $2; }; build=full; set_build; echo \"\$SUNOS_MANIFEST\"" 2>&1
}
check smf-path-smartos-global "$(smf_path joyent_20261207T202507Z global)" "/opt/custom/smf/$full.xml"
check smf-path-smartos-zone   "$(smf_path joyent_20261207T202507Z web01)"  "/lib/svc/manifest/site/$full.xml"
check smf-path-illumos-global "$(smf_path illumos-a1b2c3 global)"          "/lib/svc/manifest/site/$full.xml"

smartos_runtime() {
  DBDOT_UNPRIVILEGED=$1 sh -c ". '$WORK/lib.sh'; OS_TYPE=SunOS; $smartos; zonename() { echo $2; }
    build=full; set_build; SUNOS_MANIFEST='$WORK/none'; bsd_resolve_runtime; echo \"\$DBDOT_UNPRIVILEGED \$RUN_USER \$RUN_GROUP\"" 2>&1
}
check runtime-smartos-global-default "$(smartos_runtime '' global)"    "false root root"
check runtime-smartos-global-root    "$(smartos_runtime false global)" "false root root"
check runtime-smartos-zone-default   "$(smartos_runtime '' web01)"     "true dbdot dbdot"
case "$(smartos_runtime true global)" in
  *"SmartOS global zone"*"root"*) ok runtime-smartos-global-refuses-user ;;
  *) ko runtime-smartos-global-refuses-user ;;
esac

# The SMF repository is rebuilt at every boot, so the manifest itself enables the service. The
# first import must not, since manager.yaml isn't written yet. An upgrade imports it as it is.
smartos_render() {
  sh -c ". '$WORK/lib.sh'; OS_TYPE=SunOS; $smartos; zonename() { echo $1; }; build=full; set_build
    RUN_USER=root; RUN_GROUP=root; sunos_render_manifest '$SMF_DIR/$full.xml' '$WORK/smf-gz'" > /dev/null 2>&1
  sed -n 's/^ *<create_default_instance enabled="\(.*\)"\/>$/\1/p' "$WORK/smf-gz"
}
check smf-enabled-smartos-zone   "$(smartos_render web01)"  false
check smf-enabled-smartos-global "$(smartos_render global)" true
# Go looks for CA certificates in none of the places SmartOS keeps its bundle, so the manifest
# names the file. Without it the collector trusts no server. Other SunOS systems don't get it.
smartos_render global > /dev/null
check smf-ca-file-smartos-global "$(grep -c '^ *<envvar name="SSL_CERT_FILE" value="/etc/openssl/cert.pem"/>$' "$WORK/smf-gz")" 1
if command -v xmllint > /dev/null 2>&1; then
  if xmllint --noout --nonet "$WORK/smf-gz" 2>/dev/null; then ok smf-smartos-well-formed; else ko smf-smartos-well-formed; fi
fi
smartos_render web01 > /dev/null
check smf-ca-file-smartos-zone "$(grep -c SSL_CERT_FILE "$WORK/smf-gz")" 0
smartos_render global > /dev/null
smartos_import() {
  : > "$WORK/import-log"
  sh -c ". '$WORK/lib.sh'; trap - EXIT; OS_TYPE=SunOS; $smartos; zonename() { echo global; }; build=full; set_build
    TMP_DIR='$WORK'; SUNOS_MANIFEST='$WORK/smf-gz'; sunos_state() { echo '$1'; }
    svccfg() { sed -n 's/^ *<create_default_instance enabled=\"\(.*\)\"\/>\$/\1/p' \"\$2\" >> '$WORK/import-log'; }
    sunos_import_manifest" > /dev/null 2>&1
  cat "$WORK/import-log"
}
check import-smartos-new-disabled    "$(smartos_import '')"     false
check import-smartos-upgrade-enabled "$(smartos_import online)" true

# SmartOS's perl is a stub that only prints how to get perl, and root has no user to drop to
check run-as-root-sunos "$(sh -c ". '$WORK/lib.sh'; OS_TYPE=SunOS; COLLECTOR_USER=root; COLLECTOR_GROUP=root
  run_as_collector /bin/sh -c 'echo ran \"\$1\"' sh it" 2>&1)" "ran it"

# The packaged manifest is well-formed XML, when xmllint is there to check it
if command -v xmllint > /dev/null 2>&1; then
  if xmllint --noout --nonet "$SMF_DIR/$full.xml" 2>/dev/null; then ok smf-template-well-formed; else ko smf-template-well-formed; fi
fi

rm -rf "$WORK"
echo "pass=$pass fail=$fail"; [ $fail -eq 0 ]
