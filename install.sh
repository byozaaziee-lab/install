#!/bin/bash
set -e
DOMAIN_PANEL="zeachilles.duckdns.org"
DOMAIN_WINGS="zieenexo.duckdns.org"
DB_PASS="admin"
EMAIL="admin@${DOMAIN_PANEL}"

echo "=== [1/6] Install dependencies ==="
apt update && apt upgrade -y
apt install -y software-properties-common curl apt-transport-https ca-certificates gnupg lsb-release

LC_ALL=C.UTF-8 add-apt-repository -y ppa:ondrej/php
curl -sS https://packages.sury.org/php/README.txt | bash -x
curl -LsS https://downloads.mariadb.com/MariaDB/mariadb_repo_setup | bash
curl -fsSL https://packages.redis.io/gpg | gpg --dearmor -o /usr/share/keyrings/redis-archive-keyring.gpg
echo "deb [signed-by=/usr/share/keyrings/redis-archive-keyring.gpg] https://packages.redis.io/deb $(lsb_release -cs) main" | tee /etc/apt/sources.list.d/redis.list
apt update
apt install -y php8.3 php8.3-{common,cli,gd,mysql,mbstring,bcmath,xml,fpm,curl,zip,intl,sqlite3} \
  mariadb-server nginx tar unzip git redis-server cron composer certbot python3-certbot-nginx

echo "=== [2/6] Install Panel ==="
mkdir -p /var/www/pterodactyl && cd /var/www/pterodactyl
curl -Lo panel.tar.gz https://github.com/pterodactyl/panel/releases/latest/download/panel.tar.gz
tar -xzvf panel.tar.gz && chmod -R 755 storage/* bootstrap/cache/
cp .env.example .env
composer install --no-dev --optimize-autoloader --no-interaction

mysql -u root <<EOF
CREATE USER 'pterodactyl'@'127.0.0.1' IDENTIFIED BY '${DB_PASS}';
CREATE DATABASE panel;
GRANT ALL PRIVILEGES ON panel.* TO 'pterodactyl'@'127.0.0.1' WITH GRANT OPTION;
FLUSH PRIVILEGES;
EOF

php artisan key:generate --force
php artisan p:environment:setup --author="${EMAIL}" --url="https://${DOMAIN_PANEL}" --timezone=Asia/Jakarta --cache=redis --session=redis --queue=redis --redis-host=localhost --redis-pass= --redis-port=6379 --settings-ui=true
php artisan p:environment:database --host=127.0.0.1 --port=3306 --database=panel --username=pterodactyl --password="${DB_PASS}"
php artisan migrate --seed --force
php artisan p:user:make --email="${EMAIL}" --username=admin --name-first=Admin --name-last=Admin --password=admin --admin=1

chown -R www-data:www-data /var/www/pterodactyl/*
(crontab -l 2>/dev/null; echo '* * * * * php /var/www/pterodactyl/artisan schedule:run >> /dev/null 2>&1') | crontab -

cat > /etc/systemd/system/pteroq.service <<EOF
[Unit]
Description=Pterodactyl Queue Worker
After=redis-server.service
[Service]
User=www-data
Group=www-data
Restart=always
ExecStart=/usr/bin/php /var/www/pterodactyl/artisan queue:work --queue=high,standard,low --sleep=3 --tries=3
[Install]
WantedBy=multi-user.target
EOF
systemctl enable --now pteroq.service

echo "=== [3/6] Nginx + SSL Panel ==="
rm -f /etc/nginx/sites-enabled/default
cat > /etc/nginx/sites-available/pterodactyl.conf <<EOF
server {
    listen 80;
    server_name ${DOMAIN_PANEL};
    root /var/www/pterodactyl/public;
    index index.php;
    client_max_body_size 100m;
    client_body_timeout 120s;
    sendfile off;
    location / { try_files \$uri \$uri/ /index.php?\$query_string; }
    location ~ \.php\$ {
        fastcgi_split_path_info ^(.+\.php)(/.+)\$;
        fastcgi_pass unix:/run/php/php8.3-fpm.sock;
        fastcgi_index index.php;
        include fastcgi_params;
        fastcgi_param PHP_VALUE "upload_max_filesize = 100M \n post_max_size=100M";
        fastcgi_param SCRIPT_FILENAME \$document_root\$fastcgi_script_name;
        fastcgi_param HTTP_PROXY "";
        fastcgi_intercept_errors off;
        fastcgi_buffer_size 16k;
        fastcgi_buffers 4 16k;
        fastcgi_connect_timeout 300;
        fastcgi_send_timeout 300;
        fastcgi_read_timeout 300;
    }
    location ~ /\.ht { deny all; }
}
EOF
ln -sf /etc/nginx/sites-available/pterodactyl.conf /etc/nginx/sites-enabled/pterodactyl.conf
nginx -t && systemctl restart nginx
certbot --nginx -d "${DOMAIN_PANEL}" --non-interactive --agree-tos -m "${EMAIL}" --redirect

echo "=== [4/6] Bikin Location + Node + Allocation ==="
php artisan tinker --execute="
\$loc = \App\Models\Location::firstOrCreate(['short'=>'main'],['long'=>'Main Location']);
\$node = \App\Models\Node::create([
  'name'=>'Node-1','location_id'=>\$loc->id,'fqdn'=>'${DOMAIN_WINGS}','scheme'=>'https',
  'behind_proxy'=>false,'memory'=>99999,'memory_overallocate'=>-1,'disk'=>99999,'disk_overallocate'=>-1,
  'upload_size'=>1024,'daemon_sftp'=>2022,'daemon_listen'=>443
]);
\App\Models\Allocation::create(['node_id'=>\$node->id,'ip'=>'0.0.0.0','port'=>443]);
echo \$node->id;
" > /tmp/node_id.txt
NODE_ID=$(tail -1 /tmp/node_id.txt | tr -d '[:space:]')

echo "=== [5/6] Install Docker + Wings ==="
curl -sSL https://get.docker.com/ | CHANNEL=stable bash
systemctl enable --now docker

systemctl stop nginx
certbot certonly --standalone -d "${DOMAIN_WINGS}" --non-interactive --agree-tos -m "${EMAIL}"
systemctl start nginx

mkdir -p /etc/pterodactyl
php artisan p:node:configuration "${NODE_ID}" > /etc/pterodactyl/config.yml

curl -L -o /usr/local/bin/wings "https://github.com/pterodactyl/wings/releases/latest/download/wings_linux_amd64"
chmod u+x /usr/local/bin/wings

cat > /etc/systemd/system/wings.service <<'EOF'
[Unit]
Description=Pterodactyl Wings Daemon
After=docker.service
Requires=docker.service
PartOf=docker.service
[Service]
User=root
WorkingDirectory=/etc/pterodactyl
LimitNOFILE=4096
PIDFile=/var/run/wings/daemon.pid
ExecStart=/usr/local/bin/wings
Restart=on-failure
StartLimitInterval=180
StartLimitBurst=30
RestartSec=5
[Install]
WantedBy=multi-user.target
EOF
systemctl enable --now wings

echo "=== [6/6] SELESAI ==="
echo "Panel : https://${DOMAIN_PANEL}"
echo "Login : admin / admin"
echo "Cek node hijau di: https://${DOMAIN_PANEL}/admin/nodes/view/${NODE_ID}"
