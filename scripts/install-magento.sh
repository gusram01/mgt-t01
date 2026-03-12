#!/bin/sh
# =============================================================================
# install-magento.sh — Run INSIDE the php container via `make install`
# Mounted at /scripts/ (bind mount) — not part of the Magento source tree
#
# Prerequisites:
#   1. Magento source must be downloaded to /var/www/html first:
#      make shell
#      composer create-project --repository-url=https://repo.magento.com/ \
#        magento/project-community-edition=2.4.8-p4 /var/www/html
#
#   2. Marketplace auth keys must be available. Adobe ID is now required.
#      Sign in at: https://commercemarketplace.adobe.com
#      Navigate to: My Profile → Access Keys → Create a New Access Key
#      Store them in auth.json inside the project or ~/.composer/auth.json:
#        {
#          "http-basic": {
#            "repo.magento.com": {
#              "username": "<public-key>",
#              "password": "<private-key>"
#            }
#          }
#        }
# =============================================================================
set -e
# Note: setup:install may exit non-zero on the known Magento 2.4.8 schema
# ordering bug (sales_order_status_data_exporter_cl). The subsequent
# setup:upgrade call recovers from this by reprocessing missed schema.
# We temporarily relax set -e around setup:install for this reason.

MAGENTO_ROOT=/var/www/html
BASE_URL="${MAGENTO_BASE_URL:-http://magento.local/}"
REDIS_HOST="${REDIS_HOST:-redis}"
REDIS_PORT=6379
OPENSEARCH_HOST="${OPENSEARCH_HOST:-opensearch}"
MYSQL_HOST="${MYSQL_HOST:-mysql}"

# ---------------------------------------------------------------------------
# Verify required env vars are present
# ---------------------------------------------------------------------------
for VAR in MYSQL_DATABASE MYSQL_USER MYSQL_PASSWORD REDIS_PASSWORD MAGENTO_ADMIN_PASSWORD; do
    eval "VAL=\$$VAR"
    if [ -z "$VAL" ]; then
        echo "ERROR: \$$VAR is not set. Make sure .env is populated and the container was restarted after changes."
        exit 1
    fi
done

# ---------------------------------------------------------------------------
# Wait for MySQL
# ---------------------------------------------------------------------------
echo "==> Waiting for MySQL to accept connections..."
until php -r "
    try {
        new PDO('mysql:host=${MYSQL_HOST};dbname=${MYSQL_DATABASE}', '${MYSQL_USER}', '${MYSQL_PASSWORD}');
        echo 'ok';
    } catch (Exception \$e) { exit(1); }
" 2>/dev/null | grep -q ok; do
    echo "    MySQL not ready, retrying in 5s..."
    sleep 5
done
echo "==> MySQL is ready."

# ---------------------------------------------------------------------------
# Wait for OpenSearch
# ---------------------------------------------------------------------------
echo "==> Waiting for OpenSearch..."
until wget -qO- "http://${OPENSEARCH_HOST}:9200/_cluster/health" \
    | grep -qE '"status":"(green|yellow)"'; do
    echo "    OpenSearch not ready, retrying in 5s..."
    sleep 5
done
echo "==> OpenSearch is ready."

# ---------------------------------------------------------------------------
# Wait for Redis (plain TCP check — credentials written to env.php after install)
# ---------------------------------------------------------------------------
echo "==> Waiting for Redis..."
until php -r "
    \$s = @stream_socket_client(
        'tcp://' . (getenv('REDIS_HOST') ?: 'redis') . ':6379',
        \$errno, \$errstr, 3
    );
    if (!\$s) { exit(1); }
    fclose(\$s);
" 2>/dev/null; do
    echo "    Redis not ready, retrying in 5s..."
    sleep 5
done
echo "==> Redis is ready."

# ---------------------------------------------------------------------------
# Secure flags: only enable HTTPS when base URL uses https://
# --base-url-secure must be omitted entirely for HTTP installs — Magento
# rejects an http:// value for that parameter regardless of --use-secure.
# ---------------------------------------------------------------------------
if echo "$BASE_URL" | grep -q "^https://"; then
    USE_SECURE=1
    USE_SECURE_ADMIN=1
    SECURE_FLAGS="--base-url-secure=${BASE_URL} --use-secure=1 --use-secure-admin=1"
else
    USE_SECURE=0
    USE_SECURE_ADMIN=0
    SECURE_FLAGS="--use-secure=0 --use-secure-admin=0"
fi

# ---------------------------------------------------------------------------
# Run Magento setup:install
# ---------------------------------------------------------------------------
echo "==> Running Magento setup:install..."
echo "    Base URL:  $BASE_URL"
echo "    Use HTTPS: $USE_SECURE"
cd "$MAGENTO_ROOT"

# ---------------------------------------------------------------------------
# Step 1: Core installation — no Redis flags.
# Magento validates Redis connectivity at install time using its own PHP
# Redis client. Configuring Redis here causes auth failures that are hard
# to debug. We install with file-based cache/sessions and wire Redis after.
# ---------------------------------------------------------------------------
set +e
# shellcheck disable=SC2086
php bin/magento setup:install \
    --base-url="$BASE_URL" \
    $SECURE_FLAGS \
    --db-host="$MYSQL_HOST" \
    --db-name="${MYSQL_DATABASE}" \
    --db-user="${MYSQL_USER}" \
    --db-password="${MYSQL_PASSWORD}" \
    --search-engine=opensearch \
    --opensearch-host="$OPENSEARCH_HOST" \
    --opensearch-port=9200 \
    --opensearch-index-prefix=magento2 \
    --opensearch-enable-auth=0 \
    --admin-firstname="${MAGENTO_ADMIN_FIRSTNAME:-Admin}" \
    --admin-lastname="${MAGENTO_ADMIN_LASTNAME:-User}" \
    --admin-email="${MAGENTO_ADMIN_EMAIL:-admin@example.com}" \
    --admin-user="${MAGENTO_ADMIN_USER:-admin}" \
    --admin-password="${MAGENTO_ADMIN_PASSWORD}" \
    --backend-frontname="${MAGENTO_ADMIN_URI:-backend}" \
    --language="${MAGENTO_LANGUAGE:-en_US}" \
    --currency="${MAGENTO_CURRENCY:-USD}" \
    --timezone="${MAGENTO_TIMEZONE:-America/Chicago}" \
    --use-rewrites=1 \
    --cleanup-database
set -e

echo "==> Running setup:upgrade to complete any missed schema (fixes known 2.4.8 ordering bug)..."
php bin/magento setup:upgrade --keep-generated

# ---------------------------------------------------------------------------
# Ensure admin user exists.
# setup:install exits non-zero on the 2.4.8 schema bug before it reaches
# the data fixtures that create the admin account. setup:upgrade fixes schema
# but does not re-run data fixtures, so the admin user is never created.
# We create it explicitly here. If setup:install somehow completed cleanly
# and already created the user, admin:user:create exits 1 ("already exists")
# which we suppress — the existing credentials are still correct.
# ---------------------------------------------------------------------------
echo "==> Creating admin user (${MAGENTO_ADMIN_USER:-admin})..."
php bin/magento admin:user:create \
    --admin-user="${MAGENTO_ADMIN_USER:-admin}" \
    --admin-password="${MAGENTO_ADMIN_PASSWORD}" \
    --admin-email="${MAGENTO_ADMIN_EMAIL:-admin@example.com}" \
    --admin-firstname="${MAGENTO_ADMIN_FIRSTNAME:-Admin}" \
    --admin-lastname="${MAGENTO_ADMIN_LASTNAME:-User}" \
    || echo "    Admin user already exists — skipping creation."

# ---------------------------------------------------------------------------
# Step 2: Wire Redis for cache, sessions, and full-page cache.
# Written directly to app/etc/env.php via PHP — bypasses Magento's live
# Redis connection validator in setup:config:set (ConfigSetCommand.php),
# which rejects valid passwords due to its own client auth quirks.
# ---------------------------------------------------------------------------
echo "==> Writing Redis configuration to app/etc/env.php..."
php -r "
    \$envFile = '${MAGENTO_ROOT}/app/etc/env.php';
    \$env = include \$envFile;

    \$redisHost     = getenv('REDIS_HOST') ?: 'redis';
    \$redisPort     = '6379';
    \$redisPwd      = getenv('REDIS_PASSWORD');
    \$dbCache       = getenv('REDIS_DB_CACHE')      ?: '0';
    \$dbSession     = getenv('REDIS_DB_SESSION')    ?: '1';
    \$dbPageCache   = getenv('REDIS_DB_PAGE_CACHE') ?: '2';

    // Cache backend (default + page_cache)
    \$env['cache']['frontend']['default'] = [
        'backend' => 'Magento\\\\Framework\\\\Cache\\\\Backend\\\\Redis',
        'backend_options' => [
            'server'       => \$redisHost,
            'port'         => \$redisPort,
            'database'     => \$dbCache,
            'password'     => \$redisPwd,
            'compress_data'=> '1',
        ],
    ];
    \$env['cache']['frontend']['page_cache'] = [
        'backend' => 'Magento\\\\Framework\\\\Cache\\\\Backend\\\\Redis',
        'backend_options' => [
            'server'       => \$redisHost,
            'port'         => \$redisPort,
            'database'     => \$dbPageCache,
            'password'     => \$redisPwd,
            'compress_data'=> '0',
        ],
    ];

    // Sessions
    \$env['session'] = [
        'save' => 'redis',
        'redis' => [
            'host'      => \$redisHost,
            'port'      => \$redisPort,
            'password'  => \$redisPwd,
            'timeout'   => '2.5',
            'database'  => \$dbSession,
            'log_level' => '3',
        ],
    ];

    \$export = var_export(\$env, true);
    file_put_contents(\$envFile, \"<?php\\nreturn \" . \$export . \";\\n\");
    echo 'Redis configuration written to env.php' . PHP_EOL;
"

# ---------------------------------------------------------------------------
# Optionally disable Two-Factor Authentication.
# Magento 2.4 enables admin 2FA by default. Set MAGENTO_DISABLE_2FA=true in
# .env for local dev/lab environments where there is no mail server to deliver
# the 2FA setup email. Leave unset or set to false for VPS/production.
# ---------------------------------------------------------------------------
if [ "${MAGENTO_DISABLE_2FA:-false}" = "true" ]; then
    echo "==> Disabling Two-Factor Authentication (MAGENTO_DISABLE_2FA=true)..."
    php bin/magento module:disable Magento_TwoFactorAuth Magento_AdminAdobeImsTwoFactorAuth
fi

echo "==> Reindexing..."
php bin/magento indexer:reindex

echo "==> Switching to production mode..."
php bin/magento deploy:mode:set production

# Explicitly disable maintenance mode — deploy:mode:set skips this if maintenance
# was already enabled before it ran (e.g. from a prior failed install attempt).
echo "==> Disabling maintenance mode..."
php bin/magento maintenance:disable

echo "==> Flushing cache..."
php bin/magento cache:flush

echo ""
echo "==> Magento installation complete!"
echo "    URL:   ${BASE_URL}"
echo "    Admin: ${BASE_URL}${MAGENTO_ADMIN_URI:-backend}"
echo "    User:  ${MAGENTO_ADMIN_USER:-admin}"
