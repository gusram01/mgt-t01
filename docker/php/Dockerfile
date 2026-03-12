# =============================================================================
# Stage 1 — builder: compile PHP extensions with Alpine build dependencies
# =============================================================================
FROM php:8.3-fpm-alpine AS builder

RUN apk add --no-cache \
    autoconf \
    freetype-dev \
    g++ \
    gcc \
    icu-dev \
    libjpeg-turbo-dev \
    libpng-dev \
    libwebp-dev \
    libxml2-dev \
    libxslt-dev \
    libzip-dev \
    linux-headers \
    make \
    oniguruma-dev \
    openssl-dev \
    pkgconfig \
    zlib-dev

# Configure GD with freetype + jpeg + webp
RUN docker-php-ext-configure gd \
    --with-freetype \
    --with-jpeg \
    --with-webp

# Install all required Magento PHP extensions
# sodium is already bundled and enabled in PHP 8.3 — do not pass to docker-php-ext-install
RUN docker-php-ext-install -j"$(nproc)" \
    bcmath \
    ctype \
    dom \
    fileinfo \
    ftp \
    gd \
    intl \
    mbstring \
    opcache \
    pdo_mysql \
    simplexml \
    soap \
    sockets \
    xsl \
    zip

# PECL: redis extension
RUN pecl install redis && docker-php-ext-enable redis

# =============================================================================
# Stage 2 — runtime: lean image with only runtime libraries
# =============================================================================
FROM php:8.3-fpm-alpine AS runtime

# Runtime libraries (no -dev, no build tools)
RUN apk add --no-cache \
    freetype \
    icu-libs \
    libjpeg-turbo \
    libpng \
    libsodium \
    libwebp \
    libxml2 \
    libxslt \
    libzip \
    oniguruma \
    shadow \
    unzip

# Copy compiled extensions from builder
COPY --from=builder /usr/local/lib/php/extensions/ /usr/local/lib/php/extensions/
COPY --from=builder /usr/local/etc/php/conf.d/ /usr/local/etc/php/conf.d/

# Composer 2
COPY --from=composer:2 /usr/bin/composer /usr/bin/composer

# PHP config files
COPY php.ini /usr/local/etc/php/php.ini
COPY opcache.ini /usr/local/etc/php/conf.d/opcache.ini
COPY php-fpm.conf /usr/local/etc/php-fpm.d/www.conf

# Create magento user (uid 1000) and set workdir
RUN useradd -u 1000 -ms /bin/sh magento \
    && mkdir -p /var/www/html \
    && chown -R magento:magento /var/www/html

WORKDIR /var/www/html

USER magento

EXPOSE 9000

CMD ["php-fpm", "-F"]
