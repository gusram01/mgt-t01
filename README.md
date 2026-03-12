# mgt-t01 — Magento 2.4.x Docker Lab

A self-contained Docker Compose stack for running Magento 2.4.x locally and on a Dokploy-managed VPS (Traefik reverse proxy). Built for hands-on learning — everything is tuned for a small 2 CPU / 4 GB RAM VPS.

---

## Stack

| Service | Image | Role |
|---|---|---|
| `php` | PHP 8.3-FPM Alpine (custom) | Application runtime |
| `cron` | same as `php` | Magento cron jobs |
| `nginx` | nginx:1.27-alpine | Web server / Traefik entry point |
| `mysql` | mysql:8.0 | Database |
| `redis` | redis:7-alpine | Cache (DB 0), sessions (DB 1), full-page cache (DB 2) |
| `opensearch` | opensearchproject/opensearch:2.19 | Catalog search |
| `varnish` | varnish:7.7-alpine | Full-page cache layer *(optional, `cache` profile)* |
| `rabbitmq` | rabbitmq:4.1-management-alpine | Async message queue *(optional, `queue` profile)* |
| `mailpit` | axllent/mailpit | Local mail catcher *(optional, `dev` profile)* |

### Why single Redis instance?
Three logical databases give full isolation between cache, sessions, and full-page cache while saving ~200 MB RAM compared to three separate containers — important on a small VPS.

### Why OpenSearch security disabled?
Single-node internal container. Configuring TLS certificates adds friction with no security benefit when the service is not exposed outside the Docker network.

### Why a separate `cron` container?
Process separation: cron logs go to its own stdout stream, restarts don't affect PHP-FPM, and the container shares the same image and volumes as `php` with no extra overhead.

---

## File Structure

```
mgt-t01/
├── compose.yaml              # Full service graph
├── .env.example              # All tuneable variables — copy to .env
├── .env                      # Your local secrets (gitignored)
├── .gitignore
├── Makefile                  # Convenience targets
├── docker/
│   ├── php/
│   │   ├── Dockerfile        # Multi-stage build (builder → runtime)
│   │   ├── php.ini
│   │   ├── php-fpm.conf
│   │   └── opcache.ini
│   ├── nginx/
│   │   ├── nginx.conf        # Worker / gzip / buffer tuning
│   │   └── magento.conf      # Magento rewrites, FastCGI upstream
│   └── varnish/
│       └── default.vcl       # PURGE/BAN support, UTM strip
└── scripts/
    └── install-magento.sh    # Runs inside php container
```

---

## Prerequisites

- Docker Engine 24+ and Docker Compose v2
- 4 GB RAM available (2 GB minimum for local dev with optional services off)
- For VPS deployment: Dokploy instance with Traefik already running on the `dokploy-network` external network

---

## Quick Start

### 1. Configure environment

```bash
cp .env.example .env
```

Open `.env` and set at minimum:

| Variable | Description |
|---|---|
| `APP_DOMAIN` | Your domain or a local hostname (e.g. `magento.local`) |
| `MYSQL_ROOT_PASSWORD` | MySQL root password |
| `MYSQL_PASSWORD` | Magento DB user password |
| `REDIS_PASSWORD` | Redis auth password |
| `MAGENTO_ADMIN_PASSWORD` | Magento admin panel password |

For local development, add your domain to `/etc/hosts`:
```
127.0.0.1  magento.local
```

### 2. Build the PHP image

```bash
make build
```

### 3. Start core services

```bash
make up
```

This starts: `php`, `cron`, `nginx`, `mysql`, `redis`, `opensearch`.

Wait until all containers report `(healthy)`:
```bash
docker compose ps
```

OpenSearch takes the longest — allow up to 90 seconds for its health check to pass.

### 4. Download Magento source

You need free Marketplace auth keys before this step. Adobe acquired Magento, so an **Adobe ID is now required**:

1. Sign in at **[commercemarketplace.adobe.com](https://commercemarketplace.adobe.com)** (create a free Adobe ID if you don't have one)
2. Go to top-right profile menu → **My Profile → Access Keys → Create a New Access Key**
3. The **public key** is your Composer username; the **private key** is your Composer password

```bash
make shell   # opens a shell inside the php container

composer create-project \
  --repository-url=https://repo.magento.com/ \
  magento/project-community-edition=2.4.8-p4 \
  /var/www/html
# Enter your public key as username, private key as password when prompted

exit
```

### 5. Run the Magento installer

```bash
make install
```

The script (`scripts/install-magento.sh`) does the following:

- Validates that all required env vars are present — fails early with a clear message if any are missing
- Waits for MySQL, OpenSearch, and Redis to be ready via TCP checks
- Detects `http://` vs `https://` in `MAGENTO_BASE_URL` and sets `--use-secure` flags accordingly — no manual adjustment needed for local vs VPS
- Runs `setup:install` (core install, no Redis flags — avoids Magento's live Redis validator)
- Runs `setup:upgrade --keep-generated` to recover from the known 2.4.8 schema ordering bug
- Explicitly creates the admin user via `admin:user:create` — required because the 2.4.8 schema bug causes `setup:install` to exit before reaching the data fixtures that create the admin account; `setup:upgrade` fixes schema but does not re-run data fixtures
- Writes Redis cache, page cache, and session config **directly to `app/etc/env.php`** via PHP — bypasses `setup:config:set`'s live connection validator, which rejects valid credentials due to an internal client quirk
- Runs reindex, switches to production mode, disables maintenance mode, and flushes cache

### 6. Two-Factor Authentication

Magento 2.4 requires 2FA for admin login. On first login it will try to send a setup email. Make sure your mail server (or Mailpit) is configured, or disable 2FA for non-production environments:

```bash
make 2fa-disable   # sets MAGENTO_DISABLE_2FA=true in .env for next install
```

`make install` handles this automatically when `MAGENTO_DISABLE_2FA=true` is in `.env`.

### 7. Access the store

- **Storefront:** `https://<APP_DOMAIN>/`
- **Admin panel:** `https://<APP_DOMAIN>/<MAGENTO_ADMIN_URI>/` (default: `backend`)

---

## Local Development

This section covers running the stack entirely on your machine without Traefik or a real domain. Nginx is exposed directly on `localhost` ports, and a local hostname is resolved via `/etc/hosts` or a local DNS tool.

### How it differs from VPS deployment

| | Local | VPS (Dokploy) |
|---|---|---|
| TLS | None — HTTP only | Traefik + Let's Encrypt |
| Domain resolution | `/etc/hosts` or local DNS | Real DNS records |
| Port exposure | Nginx bound to host ports | Only Traefik port 80/443 exposed |
| Traefik network | Not needed | Required |

Because there is no Traefik locally, the `traefik` external network referenced in `compose.yaml` must be created manually (or the stack will refuse to start):

```bash
docker network create dokploy-network
```

This only needs to be done once. The network stays idle locally — nothing uses it — but its existence satisfies the Compose config.

### Step 1 — Environment

```bash
cp .env.example .env
```

Set these values in `.env` for local use:

```dotenv
APP_DOMAIN=magento.local
MAGENTO_BASE_URL=http://magento.local/

# Use simple passwords locally — you are not exposed to the internet
MYSQL_ROOT_PASSWORD=root
MYSQL_PASSWORD=magento
REDIS_PASSWORD=redis
MAGENTO_ADMIN_PASSWORD=Admin123!
```

> `MAGENTO_BASE_URL` must use `http://` locally since there is no TLS termination.

### Step 2 — Local domain resolution

Pick one of the two approaches below.

#### Option A — `/etc/hosts` (simplest)

Add a single line to `/etc/hosts`:

```bash
sudo sh -c 'echo "127.0.0.1  magento.local" >> /etc/hosts'
```

To also catch the mail subdomain used by Mailpit:

```bash
sudo sh -c 'echo "127.0.0.1  mail.magento.local" >> /etc/hosts'
```

Verify:
```bash
ping -c1 magento.local   # should resolve to 127.0.0.1
```

#### Option B — dnsmasq (resolves all `*.local` subdomains automatically)

Useful if you run multiple projects and want wildcard resolution without editing `/etc/hosts` for every subdomain.

**macOS:**
```bash
brew install dnsmasq

# Route all *.local to loopback
echo "address=/.local/127.0.0.1" >> $(brew --prefix)/etc/dnsmasq.conf

# Start dnsmasq as a system service
sudo brew services start dnsmasq

# Tell macOS to use dnsmasq for .local domains
sudo mkdir -p /etc/resolver
sudo sh -c 'echo "nameserver 127.0.0.1" > /etc/resolver/local'
```

**Linux (systemd-resolved):**
```bash
sudo apt install dnsmasq   # or dnf install dnsmasq

echo "address=/.local/127.0.0.1" | sudo tee -a /etc/dnsmasq.conf
sudo systemctl restart dnsmasq
```

After either option, `magento.local` and `mail.magento.local` resolve to your machine without any further `/etc/hosts` changes.

### Step 3 — Expose ports on the host

`compose.yaml` does not publish any ports (Traefik handles routing on VPS). For local access, add port mappings with an override file.

Create `compose.override.yaml` in the project root:

```yaml
services:
  nginx:
    ports:
      - "80:80"
  mailpit:
    ports:
      - "8025:8025"
```

Docker Compose automatically merges `compose.override.yaml` with `compose.yaml`, so no flags are needed.

With this file in place:

- **Magento storefront / admin** → `http://magento.local/`
- **Mailpit mail catcher** → `http://mail.magento.local:8025/` *(only when `dev` profile is active)*

> Locally there is no Traefik to route by hostname on port 80, so Mailpit must be accessed on its own port (8025) rather than via a subdomain on port 80. On VPS, Traefik routes `mail.<APP_DOMAIN>` to Mailpit automatically.

> `compose.override.yaml` is gitignored-friendly: add it to `.gitignore` if you do not want to commit local port overrides.

### Step 4 — Build and start

```bash
make build
make up          # or: make up-dev  to also start Mailpit
```

Check all services are healthy:
```bash
docker compose ps
```

OpenSearch takes the longest (up to 90 s). Wait until every service shows `(healthy)` before proceeding.

### Step 5 — Download Magento source

Adobe acquired Magento — an **Adobe ID is now required** to get auth keys:

1. Sign in at **[commercemarketplace.adobe.com](https://commercemarketplace.adobe.com)**
2. Go to **My Profile → Access Keys → Create a New Access Key**
3. Public key = Composer username · Private key = Composer password

```bash
make shell

composer create-project \
  --repository-url=https://repo.magento.com/ \
  magento/project-community-edition=2.4.8-p4 \
  /var/www/html
# Enter your public key as username, private key as password when prompted

exit
```

### Step 6 — Install Magento

```bash
make install
```

The script reads all values from `.env`, verifies that required variables are set, waits for MySQL, OpenSearch, and Redis, then runs `setup:install`. Because `MAGENTO_BASE_URL` is `http://` for local dev, the script automatically sets `--use-secure=0`. Redis configuration (cache, sessions, full-page cache) is written directly to `app/etc/env.php` via PHP rather than through `setup:config:set`, which avoids a known validator bug in Magento 2.4.8 that rejects valid Redis passwords.

### Step 7 — Two-Factor Authentication

Magento 2.4 enables admin 2FA by default. `make install` automatically disables it when `MAGENTO_DISABLE_2FA=true` is set in `.env` (the default in `.env.example`). This is safe for a local lab with no public exposure.

On a VPS, remove or set `MAGENTO_DISABLE_2FA=false` and use the Makefile targets to manage it:

```bash
make 2fa-disable   # turn off (dev/lab)
make 2fa-enable    # turn back on (production)
```

Both `Magento_TwoFactorAuth` and its dependent `Magento_AdminAdobeImsTwoFactorAuth` are disabled/enabled together.

### Step 8 — Switch to developer mode (recommended locally)

Production mode requires running `make di-compile` and `make static-content` after every code change. Developer mode regenerates files on demand:

```bash
make deploy-mode-dev
```

### Step 9 — Access the store

Open your browser:

- **Storefront:** `http://magento.local/`
- **Admin panel:** `http://magento.local/backend/`
- **Mailpit:** `http://mail.magento.local:8025/` *(only if `dev` profile is active; port 8025 required locally — no Traefik)*

---

## Optional Profiles

Enable optional services by passing profiles to `docker compose`:

```bash
# Start with Mailpit (local mail catcher)
make up-dev

# Start everything (Varnish + RabbitMQ + Mailpit)
make up-full
```

Or manually:
```bash
docker compose --profile cache --profile queue --profile dev up -d
```

### Mailpit
Catches all outgoing email from Magento. UI available at `https://mail.<APP_DOMAIN>/`.

### Varnish
Adds a full-page cache layer in front of Nginx. When active, its Traefik router uses `priority: 10` to win routing over the Nginx router for the same domain. Magento must be configured to use Varnish as its cache application (`Stores → Config → Advanced → System → Full Page Cache`).

### RabbitMQ
Required if you want to explore Magento's async consumer system (bulk operations, inventory updates). Management UI is available on port `15672` inside the internal network.

> **RabbitMQ 4.1 note:** Version 4.x requires **quorum queues** — classic mirrored queues are removed. For a fresh install this is transparent, but it is a breaking change if you are migrating data from RabbitMQ 3.x.

---

## Makefile Reference

Run `make help` to list all targets. Key ones:

| Target | Description |
|---|---|
| `make up` | Start core services |
| `make up-dev` | Start core + mailpit |
| `make up-full` | Start all profiles |
| `make down` | Stop containers (volumes preserved) |
| `make build` | Build PHP image |
| `make install` | Run Magento setup:install |
| `make setup` | setup:upgrade + di:compile + static-content:deploy |
| `make shell` | Shell into php container as `magento` user |
| `make shell-mysql` | MySQL shell |
| `make cache-flush` | Flush Magento caches |
| `make reindex` | Run all indexers |
| `make deploy-mode-dev` | Switch to developer mode |
| `make deploy-mode-prod` | Switch to production mode |
| `make di-compile` | Run DI compilation |
| `make static-content` | Deploy static content |
| `make backup-db` | Dump DB to `backups/` |
| `make restore-db FILE=…` | Restore a DB dump |
| `make composer CMD="…"` | Run Composer inside php container |
| `make maintenance-on/off` | Toggle maintenance mode |
| `make 2fa-disable` | Disable admin 2FA (dev/lab) |
| `make 2fa-enable` | Re-enable admin 2FA (production) |
| `make fix-permissions` | Fix file permissions in php container |

---

## Traefik / Dokploy Integration

`nginx` (and `varnish` when active) join both the internal `bridge` network and the external `traefik` network. The `traefik.docker.network` label is set explicitly — this is required when a container sits on multiple networks so Traefik knows which IP to use.

Traffic flow:

```
Internet → Traefik (TLS termination) → Nginx → PHP-FPM
                                     ↗
                          Varnish (if cache profile active)
```

Traefik handles HTTPS and Let's Encrypt certificates. Nginx receives plain HTTP from Traefik with the `X-Forwarded-Proto: https` header, which is mapped to the `HTTPS` FastCGI parameter so Magento knows the connection is secure.

---

## RAM Budget

Tuned for a 4 GB VPS with ~1 GB reserved for the OS, Dokploy, and Traefik:

| Service | Limit |
|---|---|
| php | 768 MB |
| cron | 384 MB |
| mysql | 512 MB |
| opensearch | 768 MB (384 MB JVM heap) |
| redis | 256 MB |
| nginx | 128 MB |
| **Core total** | **~2.8 GB** |

All limits are set via `.env` variables and can be adjusted without editing `compose.yaml`.

---

## PHP Image

The Dockerfile uses a two-stage build to keep the final image lean:

- **Stage 1 (`builder`)** — installs Alpine `-dev` packages, `linux-headers` (required by the `sockets` extension), and build tools, then compiles all PHP extensions and PECL redis.
- **Stage 2 (`runtime`)** — copies only the compiled `.so` files and installs only runtime shared libraries. No compilers or headers in the final image.

Extensions compiled: `bcmath ctype dom fileinfo ftp gd intl mbstring opcache pdo_mysql simplexml soap sockets xsl zip redis`

> `sodium` is not in this list because it is statically compiled into PHP 8.3 and enabled by default — installing it again via `docker-php-ext-install` would fail.

> PHP 8.3 is required for Magento 2.4.8. PHP 8.2 is not supported for new installations.

The container runs as a non-root `magento` user (uid 1000).

---

## Volumes

All persistent data uses named Docker volumes (no bind mounts for data directories):

| Volume | Contents |
|---|---|
| `mysql-data` | MySQL data directory |
| `opensearch-data` | OpenSearch indices |
| `redis-data` | Redis AOF / RDB (disabled by default — Redis is ephemeral cache) |
| `magento-src` | Entire Magento source tree, including `var/`, `generated/`, `pub/` |
| `rabbitmq-data` | RabbitMQ data (queue profile) |

A single `magento-src` volume holds the full Magento tree. Nginx mounts it read-only. The `scripts/` directory is a host bind mount at `/scripts` (not part of the Magento source).
