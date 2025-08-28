#!/usr/bin/env bash
set -Eeuo pipefail

# ==============================================
# Elastic Stack All-in-One (Elasticsearch + Kibana + Logstash)
# Auto-detects Ubuntu 22.04 (Jammy) and 24.04 (Noble)
# Installs latest 8.x from Elastic APT repo
# ==============================================

LOG_FILE="/var/log/elastic-onetime-setup.log"
mkdir -p "$(dirname "$LOG_FILE")"
exec > >(tee -a "$LOG_FILE") 2>&1

bail() { echo "ERROR: $*" >&2; exit 1; }
need_root() { [[ $EUID -eq 0 ]] || bail "Run as root (sudo)."; }
randpass() { tr -dc 'A-Za-z0-9!@#%^+=' </dev/urandom | head -c 24; echo; }
exists() { command -v "$1" >/dev/null 2>&1; }

need_root

echo "=== Elastic Stack All-in-One Installer (Ubuntu auto-detect) ==="
UBU_VER="$(lsb_release -rs 2>/dev/null || grep VERSION_ID /etc/os-release | cut -d\" -f2 || echo "")"
UBU_CODENAME="$(lsb_release -cs 2>/dev/null || grep VERSION_CODENAME /etc/os-release | cut -d= -f2 || echo "")"
echo "Detected Ubuntu: ${UBU_VER:-unknown} (${UBU_CODENAME:-unknown})"
case "$UBU_VER" in
  22.04*|24.04*) : ;; # supported
  *) echo "Warning: this script is built for Ubuntu 22.04 or 24.04; continuing anyway..." ;;
esac
echo

# ---- Interactive clarifying questions ----
read -rp "Elasticsearch/Kibana bind address [0.0.0.0 for any, or specific IP] (default 0.0.0.0): " BIND_ADDR
BIND_ADDR="${BIND_ADDR:-0.0.0.0}"

read -rp "Set Elasticsearch JVM heap to 50% of system memory [Y/n]: " HEAP_AUTO
HEAP_AUTO="${HEAP_AUTO:-Y}"

read -rp "Open firewall (ufw) for Kibana(5601), Beats(5044), Syslog TCP(5141), Syslog UDP(5140)? [y/N]: " UFW_OPEN
UFW_OPEN="${UFW_OPEN:-N}"

read -rp "Kibana server.publicBaseUrl (e.g., https://siem.example.com or http://IP:5601) [optional]: " KIBANA_PUBLIC_URL
KIBANA_PUBLIC_URL="${KIBANA_PUBLIC_URL:-}"

echo ">>> Updating APT and installing prerequisites..."
export DEBIAN_FRONTEND=noninteractive
apt-get update -y
# Jammy/Noble differences around gnupg are handled by metapackages
apt-get install -y apt-transport-https ca-certificates curl gnupg gnupg2 lsb-release jq coreutils procps

# ---- Add Elastic APT repo (8.x stable) ----
echo ">>> Adding Elastic APT repository..."
install -d /usr/share/keyrings
curl -fsSL "https://artifacts.elastic.co/GPG-KEY-elasticsearch" \
  | gpg --dearmor -o /usr/share/keyrings/elastic-archive-keyring.gpg

echo "deb [signed-by=/usr/share/keyrings/elastic-archive-keyring.gpg] https://artifacts.elastic.co/packages/8.x/apt stable main" \
  > /etc/apt/sources.list.d/elastic-8.x.list

apt-get update -y

# ---- Install packages ----
echo ">>> Installing Elasticsearch, Kibana, and Logstash (latest 8.x)..."
apt-get install -y elasticsearch kibana logstash

# ---- Kernel & system settings ----
echo ">>> Configuring vm.max_map_count and limits..."
sysctl -w vm.max_map_count=262144 >/dev/null
if ! grep -q '^vm.max_map_count=262144' /etc/sysctl.conf; then
  echo 'vm.max_map_count=262144' >> /etc/sysctl.conf
fi

if ! grep -q '^elasticsearch - nofile' /etc/security/limits.conf; then
  cat >> /etc/security/limits.conf <<'LIM'
elasticsearch - nofile 65535
elasticsearch - nproc  4096
LIM
fi

# ---- Configure Elasticsearch ----
ES_YML="/etc/elasticsearch/elasticsearch.yml"
HTTP_CA="/etc/elasticsearch/certs/http_ca.crt"

echo ">>> Writing Elasticsearch config..."
install -d -m 0750 -o root -g elasticsearch /etc/elasticsearch /etc/elasticsearch/certs /var/lib/elasticsearch /var/log/elasticsearch

cat > "$ES_YML" <<EOF
cluster.name: es-single
node.name: $(hostname -s)
path.data: /var/lib/elasticsearch
path.logs: /var/log/elasticsearch
network.host: ${BIND_ADDR}
discovery.type: single-node
xpack.security.enabled: true
# In 8.x, TLS & security are enabled by default; keep package defaults for certs.
EOF

# JVM heap to 50% (cap 31g)
if [[ "${HEAP_AUTO^^}" == "Y" ]]; then
  echo ">>> Sizing JVM heap automatically (50% of RAM, <=31g)..."
  MEM_KB=$(grep MemTotal /proc/meminfo | awk '{print $2}')
  HEAP_MB=$(( (MEM_KB/2)/1024 ))
  (( HEAP_MB > 31744 )) && HEAP_MB=31744
  install -d /etc/elasticsearch/jvm.options.d
  cat > /etc/elasticsearch/jvm.options.d/heap.options <<EOF
-Xms${HEAP_MB}m
-Xmx${HEAP_MB}m
EOF
fi

systemctl daemon-reload
systemctl enable --now elasticsearch

echo ">>> Waiting for Elasticsearch API to respond..."
# Give ES up to ~3 minutes (usually < 60s on fresh install)
for i in {1..90}; do
  if curl -ksS --connect-timeout 2 https://localhost:9200 >/dev/null 2>&1; then
    break
  fi
  sleep 2
done

# ---- Get or set 'elastic' superuser password ----
echo ">>> Setting 'elastic' superuser password..."
ELASTIC_PASS="$(/usr/share/elasticsearch/bin/elasticsearch-reset-password -u elastic -s || true)"
if [[ -z "${ELASTIC_PASS}" ]]; then
  # Fallback path if the helper didn't return a value for some reason
  ELASTIC_PASS="$(randpass)"
  echo "WARNING: reset helper did not return a password; generated fallback one."
  # We cannot set the password via API until we authenticate; try the helper again
  if OUT=$(/usr/share/elasticsearch/bin/elasticsearch-reset-password -u elastic -s 2>/dev/null); then
    ELASTIC_PASS="$(echo "$OUT" | tr -d '\r' | tail -n 1 | awk '{print $NF}')"
  fi
fi
ELASTIC_PASS="$(echo "$ELASTIC_PASS" | tr -d '\r' | tail -n 1 | awk '{print $NF}')"
[[ -z "$ELASTIC_PASS" ]] && bail "Could not determine 'elastic' password; see $LOG_FILE"

# ---- Configure Kibana ----
KB_YML="/etc/kibana/kibana.yml"
echo ">>> Configuring Kibana..."
install -d -o kibana -g kibana /etc/kibana/certs

if [[ -f "$HTTP_CA" ]]; then
  cp -f "$HTTP_CA" /etc/kibana/certs/http_ca.crt
  chown kibana:kibana /etc/kibana/certs/http_ca.crt
fi

cat > "$KB_YML" <<EOF
server.host: "0.0.0.0"
elasticsearch.hosts: ["https://localhost:9200"]
elasticsearch.username: "elastic"
elasticsearch.password: "${ELASTIC_PASS}"
elasticsearch.ssl.certificateAuthorities: ["/etc/kibana/certs/http_ca.crt"]
EOF
[[ -n "$KIBANA_PUBLIC_URL" ]] && echo "server.publicBaseUrl: \"${KIBANA_PUBLIC_URL}\"" >> "$KB_YML"

systemctl enable --now kibana

# ---- Create Logstash writer role & user ----
echo ">>> Creating 'logstash_writer' role and user in Elasticsearch..."
LS_USER="logstash_writer"
LS_PASS="$(randpass)"

CA_OPT="-k"
[[ -f "$HTTP_CA" ]] && CA_OPT="--cacert $HTTP_CA"

curl -sS $CA_OPT -u "elastic:${ELASTIC_PASS}" -X PUT "https://localhost:9200/_security/role/logstash_writer" \
  -H 'Content-Type: application/json' -d '{
  "cluster": ["monitor","manage_index_templates","manage_ilm"],
  "indices": [
    { "names": ["logs-*","filebeat-*","syslog-*"], "privileges": ["create_index","write","create","auto_configure","view_index_metadata"] }
  ]
}' >/dev/null

curl -sS $CA_OPT -u "elastic:${ELASTIC_PASS}" -X POST "https://localhost:9200/_security/user/${LS_USER}" \
  -H 'Content-Type: application/json' -d "{
  \"password\": \"${LS_PASS}\",
  \"roles\": [\"logstash_writer\"],
  \"full_name\": \"Logstash Output Writer\"
}" >/dev/null || true

# ---- Configure Logstash (inputs, basic filter, output) ----
echo ">>> Configuring Logstash..."
install -d /etc/logstash/conf.d

cat > /etc/logstash/conf.d/01-beats-input.conf <<'EOF'
input {
  beats {
    port => 5044
  }
}
EOF

cat > /etc/logstash/conf.d/02-syslog-input.conf <<'EOF'
input {
  tcp {
    port => 5141
    codec => cef { delimiter => "\n" }
  }
  udp {
    port => 5140
  }
}
EOF

cat > /etc/logstash/conf.d/30-filters.conf <<'EOF'
filter {
  if [fileset][module] == "system" {
    grok {
      match => { "message" => "%{SYSLOGTIMESTAMP:syslog_timestamp} %{HOSTNAME:syslog_hostname} %{DATA:syslog_program}(?:\[%{POSINT:syslog_pid}\])?: %{GREEDYDATA:syslog_message}" }
      overwrite => [ "message" ]
    }
    date {
      match => [ "syslog_timestamp", "MMM  d HH:mm:ss", "MMM dd HH:mm:ss" ]
    }
  }
}
EOF

cat > /etc/logstash/conf.d/99-output.conf <<EOF
output {
  elasticsearch {
    hosts => ["https://localhost:9200"]
    user  => "${LS_USER}"
    password => "${LS_PASS}"
    ssl_certificate_authorities => ["/etc/kibana/certs/http_ca.crt"]
    index => "logs-%{+YYYY.MM.dd}"
  }
  stdout { codec => rubydebug }
}
EOF

# Ensure Logstash can read the CA
chown -R logstash:logstash /etc/kibana/certs
chmod 640 /etc/kibana/certs/http_ca.crt || true

systemctl enable --now logstash

# ---- Optional firewall (ufw) ----
if [[ "${UFW_OPEN^^}" == "Y" ]]; then
  echo ">>> Opening ports via ufw..."
  apt-get install -y ufw || true
  ufw allow OpenSSH >/dev/null 2>&1 || true
  ufw allow 5601/tcp >/dev/null 2>&1 || true   # Kibana
  ufw allow 5044/tcp >/dev/null 2>&1 || true   # Beats
  ufw allow 5141/tcp >/dev/null 2>&1 || true   # Syslog TCP
  ufw allow 5140/udp >/dev/null 2>&1 || true   # Syslog UDP
  ufw --force enable || true
fi

# ---- Client onboarding snippets ----
ONBOARD_DIR="/opt/elastic-onboarding"
install -d "$ONBOARD_DIR"

SERVER_IP="$(hostname -I | awk '{print $1}')"
[[ -z "$SERVER_IP" ]] && SERVER_IP="127.0.0.1"

cat > "${ONBOARD_DIR}/filebeat-client.yml" <<EOF
# Copy to Linux/Windows sender and set host to this server IP/DNS if needed.
filebeat.inputs:
  - type: filestream
    id: system-logs
    enabled: true
    paths:
      - /var/log/*.log

output.logstash:
  hosts: ["${SERVER_IP}:5044"]
EOF

cat > "${ONBOARD_DIR}/rsyslog-client.conf" <<EOF
# /etc/rsyslog.d/60-remote.conf
# Send all syslog to this Logstash server
*.* @@${SERVER_IP}:5141   # TCP
*.* @${SERVER_IP}:5140    # UDP
EOF

# ---- Final checks & summary ----
echo ">>> Service status (first lines):"
systemctl --no-pager --full status elasticsearch | sed -n '1,12p' || true
systemctl --no-pager --full status kibana        | sed -n '1,12p' || true
systemctl --no-pager --full status logstash      | sed -n '1,12p' || true

echo
echo "==================== SETUP COMPLETE ===================="
echo "Ubuntu:              ${UBU_VER} (${UBU_CODENAME})"
echo "Elasticsearch URL:   https://${SERVER_IP}:9200"
[[ -f "$HTTP_CA" ]] && echo "HTTP CA cert:        $HTTP_CA"
echo "elastic password:    ${ELASTIC_PASS}"
echo "Kibana URL:          http://${SERVER_IP}:5601"
[[ -n "$KIBANA_PUBLIC_URL" ]] && echo "Kibana publicBaseUrl: ${KIBANA_PUBLIC_URL}"
echo
echo "Logstash listening:  Beats 5044 (tcp), Syslog 5141 (tcp), 5140 (udp)"
echo "Logstash ES user:    ${LS_USER}"
echo "Logstash ES pass:    ${LS_PASS}"
echo
echo "Client snippets:"
echo " - ${ONBOARD_DIR}/filebeat-client.yml"
echo " - ${ONBOARD_DIR}/rsyslog-client.conf"
echo "========================================================"
