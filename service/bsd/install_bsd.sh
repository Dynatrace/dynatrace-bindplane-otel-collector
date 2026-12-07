#!/bin/sh
# Copyright Dynatrace LLC
#
# Licensed under the Apache License, Version 2.0 (the "License");
# you may not use this file except in compliance with the License.
# You may obtain a copy of the License at
#
#     http://www.apache.org/licenses/LICENSE-2.0
#
# Unless required by applicable law or agreed to in writing, software
# distributed under the License is distributed on an "AS IS" BASIS,
# WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
# See the License for the specific language governing permissions and
# limitations under the License.

# Install or upgrade the collector on FreeBSD, DragonFly, NetBSD or OpenBSD. Run as root.
# usage: install_bsd.sh <dir holding collector, rc scripts, config/, plugins/>
# Env: ENDPOINT (OpAMP ws URL), SECRET_KEY, LABELS (optional). manager.yaml is written only on first install.
set -e
SRC=$1
H=/opt/dynatrace-bindplane-otel-collector
N=dynatrace_bindplane_otel_collector
OS=$(uname -s)
svc() { if [ "$OS" = OpenBSD ]; then a=$1; [ "$a" = status ] && a=check; rcctl "$a" $N; else /etc/rc.d/$N "one$1" 2>/dev/null || /etc/rc.d/$N "$1"; fi; }
[ -x /etc/rc.d/$N ] && svc stop || true
mkdir -p $H/storage $H/log $H/plugins
cp "$SRC/collector" $H/dynatrace-bindplane-otel-collector.new
chmod 0755 $H/dynatrace-bindplane-otel-collector.new
mv $H/dynatrace-bindplane-otel-collector.new $H/dynatrace-bindplane-otel-collector
[ -f $H/config.yaml ] || cp "$SRC/config.yaml" $H/config.yaml
cp "$SRC/logging.yaml" $H/logging.yaml
cp "$SRC"/plugins/* $H/plugins/
[ -f "$SRC/VERSION.txt" ] && cp "$SRC/VERSION.txt" $H/
if [ ! -f $H/manager.yaml ]; then
	[ -n "$ENDPOINT" ] || { echo "ENDPOINT required on first install" >&2; exit 1; }
	umask 077
	printf 'endpoint: "%s"\n' "$ENDPOINT" > $H/manager.yaml
	[ -n "$LABELS" ] && printf 'labels: "%s"\n' "$LABELS" >> $H/manager.yaml
	[ -n "$SECRET_KEY" ] && printf 'secret_key: "%s"\n' "$SECRET_KEY" >> $H/manager.yaml
	umask 022
fi
chmod 0600 $H/manager.yaml
if [ "$OS" = OpenBSD ]; then
	install -m 0555 "$SRC/$N.openbsd" /etc/rc.d/$N
	rcctl enable $N
else
	install -m 0555 "$SRC/$N.rc.subr" /etc/rc.d/$N
	case "$OS" in
	NetBSD) grep -q "^$N=" /etc/rc.conf || echo "$N=YES" >> /etc/rc.conf ;;
	*) grep -q "^${N}_enable=" /etc/rc.conf || echo "${N}_enable=YES" >> /etc/rc.conf ;;
	esac
fi
svc start
sleep 5
svc status
