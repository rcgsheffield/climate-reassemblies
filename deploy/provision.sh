#!/usr/bin/env bash
# Set up an Ubuntu 24.04 LTS server to host the Climate ReAssemblies site
# with nginx and PHP-FPM, deployed by GitHub Actions. See deploy/README.md.
#
# Run as root from a clone of the repository; safe to run again:
#
#   sudo SERVER_NAME=example.org LETSENCRYPT_EMAIL=you@example.org \
#        DEPLOY_PUBKEY="ssh-ed25519 AAAA... github-actions" ./deploy/provision.sh
#
# Settings (environment variables). Those marked * are saved in
# /etc/climate-reassemblies/deploy.conf and reused when the script runs again.
#   SERVER_NAME*        Host name(s) of the site, space-separated; the first is
#                       the main one. Required on the first run.
#   LETSENCRYPT_EMAIL*  Get a Let's Encrypt certificate, registered to this
#                       address. Leave unset to skip, or to use your own:
#   TLS_CERT_FILE*      Certificate chain and private key to use for HTTPS.
#   TLS_KEY_FILE*       Default: Let's Encrypt's files for the first host name.
#   REBOOT_TIME*        When to reboot after updates that need it. Default 04:00.
#   KEEP_RELEASES*      Releases to keep for rolling back. Default 5.
#   DEPLOY_PUBKEY       Public SSH key that GitHub Actions deploys with. It can
#                       only run the deploy command.
#   CONFIGURE_FIREWALL  "no" to leave the firewall alone. Default "yes".
#   UPGRADE_PACKAGES    "no" to skip upgrading installed packages. Default "yes".
set -euo pipefail

APP=climate-reassemblies
CONFIG_DIR="/etc/$APP"
CONFIG_FILE="$CONFIG_DIR/deploy.conf"
APP_ROOT="/srv/$APP"
# The PHP version in Ubuntu 24.04, which gets security updates from Ubuntu
PHP_VERSION=8.3
PHP_FPM_SERVICE="php$PHP_VERSION-fpm"
# Runs deployments, and owns the releases
DEPLOY_USER=deploy
# Runs PHP, and owns the files Kirby writes
PHP_USER="$APP"
REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TEMPLATES="$REPO_DIR/deploy"

log() { printf '\n==> %s\n' "$*"; }
die() { echo "error: $*" >&2; exit 1; }

[[ $EUID -eq 0 ]] || die "run this script as root (sudo)"
# shellcheck source=/dev/null
source /etc/os-release
[[ "$ID" == ubuntu && "$VERSION_ID" == 24.04 ]] \
  || echo "warning: written for Ubuntu 24.04, this is $PRETTY_NAME" >&2

# Saved settings, overridden by the environment
env_server_name="${SERVER_NAME:-}"
env_email="${LETSENCRYPT_EMAIL:-}"
env_cert="${TLS_CERT_FILE:-}"
env_key="${TLS_KEY_FILE:-}"
env_reboot="${REBOOT_TIME:-}"
env_keep="${KEEP_RELEASES:-}"
if [[ -f "$CONFIG_FILE" ]]; then
  # shellcheck source=/dev/null
  source "$CONFIG_FILE"
fi
SERVER_NAME="${env_server_name:-${SERVER_NAME:-}}"
LETSENCRYPT_EMAIL="${env_email:-${LETSENCRYPT_EMAIL:-}}"
REBOOT_TIME="${env_reboot:-${REBOOT_TIME:-04:00}}"
KEEP_RELEASES="${env_keep:-${KEEP_RELEASES:-5}}"
CONFIGURE_FIREWALL="${CONFIGURE_FIREWALL:-yes}"
UPGRADE_PACKAGES="${UPGRADE_PACKAGES:-yes}"
DEPLOY_PUBKEY="${DEPLOY_PUBKEY:-}"

[[ -n "$SERVER_NAME" ]] || die "set SERVER_NAME to the site's host name"
[[ "$SERVER_NAME" =~ ^[A-Za-z0-9.\ -]+$ ]] || die "SERVER_NAME has unexpected characters"
[[ "$REBOOT_TIME" =~ ^[0-2][0-9]:[0-5][0-9]$ ]] || die "REBOOT_TIME must look like 04:00"
[[ "$KEEP_RELEASES" =~ ^[1-9][0-9]*$ ]] || die "KEEP_RELEASES must be a positive number"
PRIMARY_HOST="${SERVER_NAME%% *}"
TLS_CERT_FILE="${env_cert:-${TLS_CERT_FILE:-/etc/letsencrypt/live/$PRIMARY_HOST/fullchain.pem}}"
TLS_KEY_FILE="${env_key:-${TLS_KEY_FILE:-/etc/letsencrypt/live/$PRIMARY_HOST/privkey.pem}}"

export DEBIAN_FRONTEND=noninteractive
export NEEDRESTART_MODE=a

# Wait for automatic updates that are already running, rather than failing
apt_get() { apt-get -o DPkg::Lock::Timeout=900 "$@"; }

log "Installing packages"
apt_get update -q
if [[ "$UPGRADE_PACKAGES" == yes ]]; then
  apt_get -yq -o Dpkg::Options::=--force-confold full-upgrade
fi
apt_get install -yq --no-install-recommends \
  nginx \
  "php$PHP_VERSION-fpm" "php$PHP_VERSION-curl" "php$PHP_VERSION-gd" \
  "php$PHP_VERSION-intl" "php$PHP_VERSION-mbstring" "php$PHP_VERSION-xml" \
  "php$PHP_VERSION-zip" \
  unattended-upgrades apt-listchanges needrestart \
  certbot python3-certbot-nginx \
  ufw fail2ban curl git

log "Saving settings in $CONFIG_FILE"
install -d -m 755 "$CONFIG_DIR"
{
  echo "# Written by deploy/provision.sh. Edit, then run it again to apply."
  printf 'SERVER_NAME=%q\n' "$SERVER_NAME"
  printf 'LETSENCRYPT_EMAIL=%q\n' "$LETSENCRYPT_EMAIL"
  printf 'TLS_CERT_FILE=%q\n' "$TLS_CERT_FILE"
  printf 'TLS_KEY_FILE=%q\n' "$TLS_KEY_FILE"
  printf 'REBOOT_TIME=%q\n' "$REBOOT_TIME"
  printf 'KEEP_RELEASES=%q\n' "$KEEP_RELEASES"
  printf 'APP_ROOT=%q\n' "$APP_ROOT"
  printf 'PHP_FPM_SERVICE=%q\n' "$PHP_FPM_SERVICE"
} > "$CONFIG_FILE.tmp"
chmod 644 "$CONFIG_FILE.tmp"
mv "$CONFIG_FILE.tmp" "$CONFIG_FILE"

log "Configuring automatic updates"
sed "s/@REBOOT_TIME@/$REBOOT_TIME/" "$TEMPLATES/system/52climate-reassemblies-upgrades" \
  > /etc/apt/apt.conf.d/52climate-reassemblies-upgrades
install -D -m 644 "$TEMPLATES/system/needrestart.conf" \
  /etc/needrestart/conf.d/50-climate-reassemblies.conf
# Install updates in the early morning, so that a reboot, if one is needed,
# happens at REBOOT_TIME the same night
install -d /etc/systemd/system/apt-daily-upgrade.timer.d
cat > /etc/systemd/system/apt-daily-upgrade.timer.d/50-climate-reassemblies.conf <<'EOF'
[Timer]
OnCalendar=
OnCalendar=*-*-* 02:00
RandomizedDelaySec=30m
EOF
systemctl daemon-reload
systemctl enable --now unattended-upgrades.service apt-daily.timer apt-daily-upgrade.timer

log "Creating users"
if ! id "$PHP_USER" &> /dev/null; then
  useradd --system --user-group --no-create-home --home-dir /nonexistent \
    --shell /usr/sbin/nologin "$PHP_USER"
fi
if ! id "$DEPLOY_USER" &> /dev/null; then
  useradd --system --user-group --create-home --shell /bin/bash "$DEPLOY_USER"
fi
# No password, but not locked, so SSH key logins work
usermod -p '*' "$DEPLOY_USER"

log "Creating $APP_ROOT"
install -d -o "$DEPLOY_USER" -g "$DEPLOY_USER" -m 755 "$APP_ROOT" "$APP_ROOT/releases"
install -d -o root -g root -m 755 "$APP_ROOT/shared" "$APP_ROOT/shared/site"
# Written by PHP. Only media/ is served by nginx directly.
install -d -o "$PHP_USER" -g "$PHP_USER" -m 755 "$APP_ROOT/shared/media"
install -d -o "$PHP_USER" -g "$PHP_USER" -m 750 \
  "$APP_ROOT/shared/content" "$APP_ROOT/shared/site/accounts" "$APP_ROOT/shared/site/cache" \
  "$APP_ROOT/shared/site/sessions" "$APP_ROOT/shared/site/config"

if [[ -z "$(find "$APP_ROOT/shared/content" -mindepth 1 -print -quit)" ]]; then
  log "Copying content from $REPO_DIR/content"
  cp -a "$REPO_DIR/content/." "$APP_ROOT/shared/content/"
  chown -R "$PHP_USER:$PHP_USER" "$APP_ROOT/shared/content"
else
  echo "shared/content already has content: leaving it alone"
fi

log "Configuring PHP-FPM"
sed "s/@PHP_VERSION@/$PHP_VERSION/" "$TEMPLATES/php/climate-reassemblies.conf" \
  > "/etc/php/$PHP_VERSION/fpm/pool.d/$APP.conf"
"php-fpm$PHP_VERSION" -t
systemctl enable "$PHP_FPM_SERVICE"
systemctl restart "$PHP_FPM_SERVICE"

write_nginx_site() {
  local site="/etc/nginx/sites-available/$APP"
  if [[ -f "$TLS_CERT_FILE" && -f "$TLS_KEY_FILE" ]]; then
    cat > "$site" <<EOF
# Written by deploy/provision.sh
server {
    listen 80;
    listen [::]:80;
    server_name $SERVER_NAME;

    # Certbot's nginx plugin answers certificate challenges before this
    return 301 https://\$host\$request_uri;
}

server {
    listen 443 ssl http2;
    listen [::]:443 ssl http2;
    server_name $SERVER_NAME;

    ssl_certificate $TLS_CERT_FILE;
    ssl_certificate_key $TLS_KEY_FILE;
    ssl_protocols TLSv1.2 TLSv1.3;
    ssl_session_cache shared:SSL:10m;
    ssl_session_timeout 1d;

    add_header Strict-Transport-Security "max-age=31536000" always;

    include snippets/$APP.conf;
}
EOF
  else
    cat > "$site" <<EOF
# Written by deploy/provision.sh. Serves HTTP only until there is a certificate.
server {
    listen 80;
    listen [::]:80;
    server_name $SERVER_NAME;

    include snippets/$APP.conf;
}
EOF
  fi
  ln -sfn "$site" "/etc/nginx/sites-enabled/$APP"
  nginx -t
  systemctl reload nginx
}

log "Configuring nginx"
sed "s|@APP_ROOT@|$APP_ROOT|" "$TEMPLATES/nginx/$APP.conf" > "/etc/nginx/snippets/$APP.conf"
rm -f /etc/nginx/sites-enabled/default
systemctl enable --now nginx
write_nginx_site

if [[ -n "$LETSENCRYPT_EMAIL" && ! -f "$TLS_CERT_FILE" ]]; then
  log "Getting a Let's Encrypt certificate"
  domains=()
  for host in $SERVER_NAME; do domains+=(-d "$host"); done
  # certonly: the nginx plugin answers the challenge without editing the
  # configuration. Certbot's timer renews the certificate and reloads nginx.
  certbot certonly --nginx --non-interactive --agree-tos --email "$LETSENCRYPT_EMAIL" \
    --cert-name "$PRIMARY_HOST" --deploy-hook 'systemctl reload nginx' "${domains[@]}"
  write_nginx_site
fi

log "Installing the deploy command"
install -m 755 "$TEMPLATES/bin/$APP-deploy" "/usr/local/bin/$APP-deploy"
sudoers="/etc/sudoers.d/$APP-deploy"
echo "$DEPLOY_USER ALL=(root) NOPASSWD: /usr/bin/systemctl reload $PHP_FPM_SERVICE" > "$sudoers.tmp"
chmod 440 "$sudoers.tmp"
visudo -cqf "$sudoers.tmp"
mv "$sudoers.tmp" "$sudoers"

if [[ -n "$DEPLOY_PUBKEY" ]]; then
  ssh_dir="/home/$DEPLOY_USER/.ssh"
  install -d -o "$DEPLOY_USER" -g "$DEPLOY_USER" -m 700 "$ssh_dir"
  touch "$ssh_dir/authorized_keys"
  key_line="restrict,command=\"/usr/local/bin/$APP-deploy\" $DEPLOY_PUBKEY"
  grep -qxF "$key_line" "$ssh_dir/authorized_keys" || echo "$key_line" >> "$ssh_dir/authorized_keys"
  chown "$DEPLOY_USER:$DEPLOY_USER" "$ssh_dir/authorized_keys"
  chmod 600 "$ssh_dir/authorized_keys"
fi

if [[ "$CONFIGURE_FIREWALL" == yes ]]; then
  log "Configuring the firewall"
  # Allow the port(s) SSH listens on, so enabling the firewall can't lock us out
  for port in $(sshd -T 2> /dev/null | awk '$1 == "port" { print $2 }'); do
    ufw allow "$port/tcp" comment SSH
  done
  ufw allow 80/tcp comment HTTP
  ufw allow 443/tcp comment HTTPS
  ufw --force enable
fi
systemctl enable --now fail2ban

if [[ ! -L "$APP_ROOT/current" ]]; then
  log "Deploying the checked-out commit"
  git_repo=(git -c "safe.directory=$REPO_DIR" -C "$REPO_DIR")
  "${git_repo[@]}" archive --format=tar.gz HEAD \
    | sudo -u "$DEPLOY_USER" "/usr/local/bin/$APP-deploy" deploy "$("${git_repo[@]}" rev-parse HEAD)"
fi

log "Done"
if [[ -f "$TLS_CERT_FILE" ]]; then
  echo "The site is at https://$PRIMARY_HOST/"
else
  echo "The site is at http://$PRIMARY_HOST/ (no HTTPS certificate yet)"
fi
echo "Settings: $CONFIG_FILE"
echo "Deploy status: sudo -u $DEPLOY_USER /usr/local/bin/$APP-deploy status"
