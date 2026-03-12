vcl 4.1;

import std;

# ---------------------------------------------------------------------------
# Backend: Nginx
# ---------------------------------------------------------------------------
backend default {
    .host = "nginx";
    .port = "80";
    .connect_timeout = 60s;
    .first_byte_timeout = 300s;
    .between_bytes_timeout = 60s;
}

# ---------------------------------------------------------------------------
# ACL: hosts allowed to send PURGE / BAN requests (RFC1918)
# ---------------------------------------------------------------------------
acl purge_acl {
    "localhost";
    "127.0.0.1";
    "10.0.0.0"/8;
    "172.16.0.0"/12;   # Docker bridge networks fall here
    "192.168.0.0"/16;
}

# ---------------------------------------------------------------------------
# vcl_recv: incoming request handling
# ---------------------------------------------------------------------------
sub vcl_recv {

    # Health check passthrough
    if (req.url == "/health") {
        return (pass);
    }

    # PURGE: single-object invalidation
    if (req.method == "PURGE") {
        if (!client.ip ~ purge_acl) {
            return (synth(403, "PURGE not allowed from " + client.ip));
        }
        return (purge);
    }

    # BAN: tag-based cache invalidation (Magento uses X-Magento-Tags)
    if (req.method == "BAN") {
        if (!client.ip ~ purge_acl) {
            return (synth(403, "BAN not allowed from " + client.ip));
        }
        if (req.http.X-Magento-Tags-Pattern) {
            ban("obj.http.X-Magento-Tags ~ " + req.http.X-Magento-Tags-Pattern);
            return (synth(200, "Ban added"));
        }
        return (synth(400, "X-Magento-Tags-Pattern header required"));
    }

    # Pass Magento admin and checkout — never cache these
    if (req.url ~ "^/(index\.php/)?(admin|backend|checkout|customer/account|wishlist|compare|review)") {
        return (pass);
    }

    # Strip UTM and other tracking query params to improve cache hit rate
    set req.url = regsuball(req.url, "[?&](utm_source|utm_medium|utm_campaign|utm_term|utm_content|gclid|fbclid|mc_eid|ref)=[^&]*", "");
    set req.url = regsub(req.url, "\?&", "?");
    set req.url = regsub(req.url, "\?$", "");

    # Normalise URL (remove marketing session cookies that pollute cache)
    set req.http.Cookie = regsuball(req.http.Cookie, "utm_[^=]+=([^;]+);?\s*", "");

    # Remove cookies for static assets
    if (req.url ~ "\.(ico|jpg|jpeg|png|gif|svg|webp|css|js|woff|woff2|ttf|eot)(\?.*)?$") {
        unset req.http.Cookie;
        return (hash);
    }

    # Only GET/HEAD can be cached
    if (req.method != "GET" && req.method != "HEAD") {
        return (pass);
    }

    # If no cookies remain, cache the request
    if (!req.http.Cookie) {
        return (hash);
    }

    return (pass);
}

# ---------------------------------------------------------------------------
# vcl_hash: include the protocol so HTTP and HTTPS are separate cache entries
# ---------------------------------------------------------------------------
sub vcl_hash {
    hash_data(req.url);
    if (req.http.host) {
        hash_data(req.http.host);
    } else {
        hash_data(server.ip);
    }
    if (req.http.X-Forwarded-Proto) {
        hash_data(req.http.X-Forwarded-Proto);
    }
    return (lookup);
}

# ---------------------------------------------------------------------------
# vcl_backend_response: set TTL and strip upstream Set-Cookie for cacheable
# ---------------------------------------------------------------------------
sub vcl_backend_response {
    # Tag objects with Magento cache tags for ban-based invalidation
    if (beresp.http.X-Magento-Tags) {
        set beresp.http.X-Magento-Tags = beresp.http.X-Magento-Tags;
    }

    # Honour Cache-Control from Magento; fall back to 1h
    if (!beresp.http.Cache-Control) {
        set beresp.ttl = 1h;
    }

    # Do not cache error responses longer than 10s
    if (beresp.status >= 500) {
        set beresp.ttl = 10s;
        set beresp.uncacheable = true;
        return (deliver);
    }

    # Remove Set-Cookie for cacheable responses so Varnish will store them
    if (beresp.ttl > 0s && beresp.http.Cache-Control !~ "private|no-store|no-cache") {
        unset beresp.http.Set-Cookie;
    }

    return (deliver);
}

# ---------------------------------------------------------------------------
# vcl_deliver: add debug headers and strip internal tags before delivery
# ---------------------------------------------------------------------------
sub vcl_deliver {
    # Debug: HIT/MISS indicator
    if (obj.hits > 0) {
        set resp.http.X-Cache = "HIT";
        set resp.http.X-Cache-Hits = obj.hits;
    } else {
        set resp.http.X-Cache = "MISS";
    }

    # Strip Magento cache tags from public responses (internal use only)
    unset resp.http.X-Magento-Tags;

    return (deliver);
}
