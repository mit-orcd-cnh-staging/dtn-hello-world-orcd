#!/bin/bash

# Exit on error, on use of an unset variable, and on failures inside pipelines
set -euo pipefail

# ---- site configuration ------------------------------------------------
# Instance settings live in local_settings/site.conf (see site.conf.example).
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SITE_CONF="${SITE_CONF:-}"
if [ -z "$SITE_CONF" ]; then
    for candidate in "$SCRIPT_DIR/local_settings/site.conf" "$SCRIPT_DIR/site.conf"; do
        [ -f "$candidate" ] && SITE_CONF="$candidate" && break
    done
fi
if [ -z "$SITE_CONF" ] || [ ! -f "$SITE_CONF" ]; then
    echo "ERROR: site config not found." >&2
    echo "Copy local_settings/site.conf.example to local_settings/site.conf," >&2
    echo "place site.conf next to this script, or set SITE_CONF=/path/to/conf." >&2
    exit 1
fi
# shellcheck source=/dev/null
. "$SITE_CONF"
for var in HOST DOMAIN EMAIL APP_DIR; do
    if [ -z "${!var:-}" ]; then
        echo "ERROR: $var is not set in $SITE_CONF" >&2
        exit 1
    fi
done

# The single fully-qualified domain name served by this machine. The apex
# domain ($DOMAIN) has no A record pointing here, so it must not be included
# in the nginx server_name or the certificate request.
FQDN="${HOST}.${DOMAIN}"

# Resolve the invoking (non-root) user explicitly. If the script is run via
# "sudo ./script.sh", $USER would be "root", which would make the app and the
# systemd service run as root.
RUN_USER="${SUDO_USER:-$USER}"
if [ "$RUN_USER" = "root" ]; then
    echo "ERROR: run this script as a regular user (it uses sudo internally)." >&2
    exit 1
fi

# Prevent apt/debconf/needrestart from prompting interactively (Debian 12)
export DEBIAN_FRONTEND=noninteractive

echo "====== 1. Updating System Packages ======"
sudo apt-get update -y
sudo apt-get upgrade -y

echo "====== 2. Installing Prerequisites ======"
# Debian 12 requires python3-venv due to PEP 668 (externally-managed environments)
sudo apt-get install -y python3-pip python3-venv nginx certbot python3-certbot-nginx curl

echo "====== 3. Setting Up Flask Directory & Virtual Environment ======"
sudo mkdir -p "$APP_DIR"
sudo chown -R "$RUN_USER:$RUN_USER" "$APP_DIR"
cd "$APP_DIR"

python3 -m venv venv

echo "====== 4. Installing Flask and Gunicorn ======"
# Call the venv's pip directly; no need to activate/deactivate in a script
"$APP_DIR/venv/bin/pip" install --upgrade pip
"$APP_DIR/venv/bin/pip" install flask gunicorn

echo "====== 5. Creating Hello World Flask App ======"
cat << 'EOF' > app.py
from flask import Flask
app = Flask(__name__)

@app.route('/')
def hello_world():
    return '<h1>Flask Server is Running Securely!</h1>'

if __name__ == '__main__':
    app.run(host='0.0.0.0')
EOF

echo "====== 6. Configuring Systemd Service for Gunicorn ======"
sudo tee /etc/systemd/system/flaskapp.service > /dev/null <<EOF
[Unit]
Description=Gunicorn instance to serve Flask Application
After=network.target

[Service]
User=$RUN_USER
WorkingDirectory=$APP_DIR
# Prepend the venv rather than replacing PATH entirely
Environment="PATH=$APP_DIR/venv/bin:/usr/local/bin:/usr/bin:/bin"
ExecStart=$APP_DIR/venv/bin/gunicorn --workers 3 --bind 127.0.0.1:8000 app:app
Restart=always

[Install]
WantedBy=multi-user.target
EOF

echo "====== 7. Starting Gunicorn Service ======"
sudo systemctl daemon-reload
# "restart" (not "start") so re-running the script picks up code/unit changes;
# "enable" makes it start on boot.
sudo systemctl restart flaskapp
sudo systemctl enable flaskapp

echo "====== 8. Configuring Nginx Reverse Proxy ======"
sudo tee "/etc/nginx/sites-available/$FQDN" > /dev/null <<EOF
server {
    listen 80;
    server_name $FQDN;

    location / {
        proxy_pass http://127.0.0.1:8000;
        proxy_set_header Host \$host;
        proxy_set_header X-Real-IP \$remote_addr;
        proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto \$scheme;
    }
}
EOF

# Enable the Nginx configuration, validate it, then restart.
# Remove the site file from the previous run (named after the apex domain)
# so nginx doesn't end up with two configs claiming the same names.
sudo rm -f "/etc/nginx/sites-enabled/$DOMAIN" "/etc/nginx/sites-available/$DOMAIN"
sudo ln -sf "/etc/nginx/sites-available/$FQDN" /etc/nginx/sites-enabled/
sudo rm -f /etc/nginx/sites-enabled/default
sudo nginx -t
sudo systemctl restart nginx

echo "====== 9. Fetching Let's Encrypt SSL Certificate ======"
# Request a certificate for the subdomain only: the apex domain has no
# A/AAAA record pointing at this server, so including it makes Let's Encrypt
# validation fail. --redirect makes the HTTP->HTTPS redirect explicit.
sudo certbot --nginx -d "$FQDN" \
    --non-interactive --agree-tos --email "$EMAIL" --redirect

echo "====== 10. Reloading Nginx with Final SSL Setup ======"
# certbot --nginx already reloads nginx; this reload is a harmless belt-and-braces step
sudo systemctl reload nginx

echo "=================================================="
echo " Setup complete! Access your app at https://$FQDN"
echo "=================================================="
