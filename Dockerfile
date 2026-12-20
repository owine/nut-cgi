# Multi-stage build for minimal runtime image
FROM alpine:3.25.1@sha256:deacde40308b959536d03736c06b3d40e090189155a25fe244ec5c606cf9dc2e AS builder

# NUT release to build from source, and the SHA256 of its release tarball.
# NUT_VERSION is the upstream git tag, v prefix included: Renovate's
# github-release-attachments datasource looks the release up by this exact
# tag, so a bare "2.8.5" 404s (the tag is v2.8.5).
# The digest is committed rather than fetched alongside the tarball: upstream's
# release assets are mutable, so a .sha256 downloaded from the same release
# would accept a tarball replaced after review. Renovate updates both values
# together (github-release-attachments datasource); review them as a pair.
ARG NUT_VERSION=v2.8.5
ARG NUT_SHA256=18bf32e59eb764b13da3c4fa70384926d7fa584cb31d2fe7f137a570633eeec1

# Install build dependencies for NUT compilation
# Note: autoconf/automake/libtool are NOT needed — release tarballs ship pre-generated configure
# Package versions are pinned to Alpine 3.25 repository versions
RUN apk add --no-cache \
    build-base=0.5-r4 \
    gd-dev=2.3.3-r10 \
    curl=8.24.0-r0

# Download, verify against the pinned checksum, and extract NUT source
WORKDIR /build
# The tarball and its top-level directory are named without the v prefix.
RUN nut="nut-${NUT_VERSION#v}" && \
    curl -fsSL --proto '=https' "https://github.com/networkupstools/nut/releases/download/${NUT_VERSION}/${nut}.tar.gz" -o "${nut}.tar.gz" && \
    echo "${NUT_SHA256}  ${nut}.tar.gz" > "${nut}.tar.gz.sha256" && \
    sha256sum -c "${nut}.tar.gz.sha256" && \
    tar -xzf "${nut}.tar.gz" && \
    mv "${nut}" nut && \
    rm "${nut}.tar.gz" "${nut}.tar.gz.sha256"

# Build NUT with CGI support
WORKDIR /build/nut
RUN ./configure \
    --prefix=/usr \
    --sysconfdir=/etc/nut \
    --with-cgi \
    --with-cgibindir=/usr/lib/cgi-bin/nut \
    --with-htmlpath=/usr/share/nut/html \
    --with-all=no \
    --without-ssl \
    --without-nss \
    --without-openssl \
    --disable-static \
    --datadir=/usr/share/nut \
    --with-user=nut \
    --with-group=nut && \
    # Build only CGI programs and their dependencies (skip drivers, server, tools, etc.)
    make -j"$(nproc)" -C include && \
    make -j"$(nproc)" -C common && \
    make -j"$(nproc)" -C clients && \
    # Install only the components we need
    make -C common install DESTDIR=/build/rootfs && \
    make -C clients install DESTDIR=/build/rootfs && \
    make -C conf install DESTDIR=/build/rootfs && \
    make -C data install DESTDIR=/build/rootfs && \
    # Strip debug symbols from binaries for smaller image
    find /build/rootfs/usr/lib -name '*.so*' -type f -exec strip --strip-unneeded {} \; 2>/dev/null || true && \
    find /build/rootfs/usr/lib/cgi-bin -type f -exec strip --strip-unneeded {} \; 2>/dev/null || true && \
    # Copy sample HTML templates to /etc/nut (where CGI programs expect them)
    cp /build/rootfs/etc/nut/upsstats.html.sample /build/rootfs/etc/nut/upsstats.html && \
    cp /build/rootfs/etc/nut/upsstats-single.html.sample /build/rootfs/etc/nut/upsstats-single.html && \
    # shellcheck disable=SC2015
    cp /build/rootfs/etc/nut/upsset.conf.sample /build/rootfs/etc/nut/upsset.conf 2>/dev/null || true

# Strip NUT's hotlinked W3C validator badges from every upsstats template.
# They violate our img-src CSP and render broken; their check/referer links are
# already dead because we send Referrer-Policy: no-referrer. Covers the .sample
# files too, so activating a modern template later stays CSP-clean.
# The script fails the build if upstream reflows the markup past its matcher.
COPY --chmod=0755 strip-w3c-badges.sh /usr/local/bin/strip-w3c-badges.sh
RUN /usr/local/bin/strip-w3c-badges.sh /build/rootfs/etc/nut/upsstats*.html*

# ============================================================================
# Runtime Stage - Minimal footprint
# ============================================================================
FROM alpine:3.25.1@sha256:deacde40308b959536d03736c06b3d40e090189155a25fe244ec5c606cf9dc2e

# Image metadata
LABEL org.opencontainers.image.title="nut-cgi" \
      org.opencontainers.image.description="Network UPS Tools CGI interface with lighttpd on Alpine Linux" \
      org.opencontainers.image.vendor="owine" \
      org.opencontainers.image.source="https://github.com/owine/nut-cgi" \
      org.opencontainers.image.licenses="MIT"

# Install runtime dependencies
# Package versions are pinned to Alpine 3.25 repository versions.
# Direct deps (lighttpd, curl, gd) are pinned. Other transitive packages are left
# to apk, which installs the repo's current build.
#
# APK_CLOSURE is a cache key, not a setting: CI passes a hash of the package
# set this `apk add` resolves to today (see build.yml). The RUN below doesn't
# change when only a transitive package gets a new build (e.g. a CVE fix), so
# without the key a cached layer would keep shipping the old version. A changed
# value re-runs this RUN and the steps after it; the builder stage stays cached.
# Empty for local builds, which keep plain layer caching.
ARG APK_CLOSURE=
# Temporary pull-forward pins for CVE-2026-124747: alpine:3.25.1 ships busybox
# 1.38.0-r9, and the fix is in r12 (r13 also fixes CVE-2026-38753 and -38755).
# busybox-binsh and ssl_client require the exact busybox version, so all three
# move together. Drop them once the base ships >= r13 (r12 would bring back
# CVE-2026-38755); the apk-pin-satisfied issue will flag when that happens.
RUN apk add --no-cache \
    lighttpd=1.4.85-r0 \
    curl=8.24.0-r0 \
    gd=2.3.3-r10 \
    busybox=1.38.0-r13 \
    busybox-binsh=1.38.0-r13 \
    ssl_client=1.38.0-r13 && \
    # Verify installations
    lighttpd -v && \
    curl --version

# Copy compiled NUT binaries, libraries, and CGI programs from builder
COPY --from=builder /build/rootfs/usr/lib/*.so* /usr/lib/
COPY --from=builder /build/rootfs/usr/cgi-bin /usr/lib/cgi-bin/nut
COPY --from=builder /build/rootfs/usr/share/nut /usr/share/nut
COPY --from=builder /build/rootfs/etc/nut /etc/nut

# Create non-root user with fixed UID/GID for default operation
# UID 1000 is standard for first user, ensures compatibility
RUN addgroup -g 1000 nut && \
    adduser -D -u 1000 -G nut -h /home/nut nut

# Disable default unconfigured site
RUN rm -f /etc/lighttpd/conf.d/*-unconfigured.conf

# Configure lighttpd: set document root, index file, PID location, logging, and CGI
# hadolint ignore=SC2016
RUN sed -i 's|^server.document-root.*|server.document-root = "/usr/lib/cgi-bin/nut"|' /etc/lighttpd/lighttpd.conf && \
    sed -i 's|^index-file.names.*|index-file.names = ( "upsstats.cgi" )|' /etc/lighttpd/lighttpd.conf && \
    sed -i 's|^server.pid-file.*|server.pid-file = "/tmp/lighttpd.pid"|' /etc/lighttpd/lighttpd.conf && \
    # Configure logging to stderr/stdout (Docker/read-only filesystem compatible)
    sed -i 's|^server.errorlog.*|server.errorlog = "/dev/stderr"|' /etc/lighttpd/lighttpd.conf && \
    sed -i 's|^accesslog.filename.*|accesslog.filename = "/dev/stdout"|' /etc/lighttpd/lighttpd.conf && \
    # Ensure mod_cgi.conf is included (uncomment if needed)
    sed -i 's|^#.*\(include.*mod_cgi.conf.*\)|\1|' /etc/lighttpd/lighttpd.conf && \
    # Add CGI configuration
    echo '' >> /etc/lighttpd/lighttpd.conf && \
    echo '# CGI configuration for nut' >> /etc/lighttpd/lighttpd.conf && \
    echo 'cgi.assign = ( ".cgi" => "" )' >> /etc/lighttpd/lighttpd.conf && \
    # Performance tuning for resource-constrained environments
    echo '' >> /etc/lighttpd/lighttpd.conf && \
    echo '# Performance tuning for CGI workload' >> /etc/lighttpd/lighttpd.conf && \
    echo 'server.max-connections = 16    # Limit concurrent connections (default: 1024)' >> /etc/lighttpd/lighttpd.conf && \
    echo 'server.max-keep-alive-requests = 4  # Keep-alive requests per connection' >> /etc/lighttpd/lighttpd.conf && \
    echo 'server.max-worker = 2          # Worker processes for CGI (default: 4)' >> /etc/lighttpd/lighttpd.conf && \
    echo 'server.max-fds = 128           # Max file descriptors (default: 1024)' >> /etc/lighttpd/lighttpd.conf && \
    # Security headers
    echo '' >> /etc/lighttpd/lighttpd.conf && \
    echo '# Security headers' >> /etc/lighttpd/lighttpd.conf && \
    echo 'server.modules += ( "mod_setenv" )' >> /etc/lighttpd/lighttpd.conf && \
    echo 'setenv.add-response-header = (' >> /etc/lighttpd/lighttpd.conf && \
    echo '  "X-Content-Type-Options" => "nosniff",' >> /etc/lighttpd/lighttpd.conf && \
    echo '  "X-Frame-Options" => "DENY",' >> /etc/lighttpd/lighttpd.conf && \
    echo '  "Referrer-Policy" => "no-referrer"' >> /etc/lighttpd/lighttpd.conf && \
    echo ')' >> /etc/lighttpd/lighttpd.conf && \
    # CSP lives in its own directive so the entrypoint can replace or drop that
    # single line for CSP_POLICY, without disturbing the headers above it.
    echo '' >> /etc/lighttpd/lighttpd.conf && \
    echo '# Content-Security-Policy (override at runtime with the CSP_POLICY env var)' >> /etc/lighttpd/lighttpd.conf && \
    echo "setenv.add-response-header += ( \"Content-Security-Policy\" => \"default-src 'self'; img-src 'self' data:; style-src 'self' 'unsafe-inline'; form-action 'self'; base-uri 'none'\" )" >> /etc/lighttpd/lighttpd.conf && \
    # Hide server version and disable directory listing
    echo 'server.tag = ""' >> /etc/lighttpd/lighttpd.conf && \
    echo 'dir-listing.activate = "disable"' >> /etc/lighttpd/lighttpd.conf && \
    # Block upsset.cgi by default (administrative interface - security risk)
    echo '' >> /etc/lighttpd/lighttpd.conf && \
    echo '# Block upsset.cgi by default (use ENABLE_UPSSET=true to allow)' >> /etc/lighttpd/lighttpd.conf && \
    echo '$HTTP["url"] =~ "^/upsset\.cgi" { url.access-deny = ("") }' >> /etc/lighttpd/lighttpd.conf && \
    # Reject HTML metacharacters in the raw query string. upsstats.cgi prints the
    # host, template_list and template_single parameters into its HTML error pages
    # without escaping, so a crafted link could place markup on this origin.
    # No legitimate parameter (host, ups@host:port, json, treemode, ...) uses them.
    echo '' >> /etc/lighttpd/lighttpd.conf && \
    echo '# Reject markup in query strings (upsstats.cgi reflects some parameters unescaped)' >> /etc/lighttpd/lighttpd.conf && \
    echo '$HTTP["querystring"] =~ "(?i)[<>\"]|%3c|%3e|%22" { url.access-deny = ("") }' >> /etc/lighttpd/lighttpd.conf

# Make NUT config directory world-readable for --user UID override compatibility
RUN chmod 755 /etc/nut && \
    # Ensure CGI binaries are executable
    chmod 755 /usr/lib/cgi-bin/nut/*.cgi

# Copy health check and entrypoint scripts with execute permissions for any user
COPY --chmod=0755 healthcheck.sh /healthcheck.sh
COPY --chmod=0755 entrypoint.sh /entrypoint.sh

# Switch to non-root user for runtime (the nut user/group created above).
# Numeric so Kubernetes runAsNonRoot can verify it without reading /etc/passwd.
# Can be overridden with docker run --user <uid>:<gid>
USER 1000:1000

# NOTE: This container exposes plain HTTP on port 80.
# For production use, deploy behind a reverse proxy (e.g., Traefik, nginx)
# that provides TLS termination and authentication.
EXPOSE 80

# Health check using enhanced script
# - interval=30s: Check every 30 seconds
# - timeout=10s: Allow 10s for CGI processing
# - start-period=15s: Grace period for container initialization
# - retries=3: Require 3 consecutive failures before unhealthy
HEALTHCHECK --interval=30s --timeout=10s --start-period=15s --retries=3 \
    CMD ["/healthcheck.sh"]

# Run via entrypoint (handles ENABLE_UPSSET env var)
ENTRYPOINT ["/entrypoint.sh"]
