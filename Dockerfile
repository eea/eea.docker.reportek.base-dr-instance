# syntax=docker/dockerfile:1
# Docker Hardened Images (DHI) - Requires: docker login dhi.io
# See: https://docs.docker.com/dhi/

ARG PYTHON_VERSION=3.12
ARG DEBIAN_VERSION=debian13

# ============================================================================
# Builder Stage - Uses -dev variant with build tools
# ============================================================================
FROM dhi.io/python:${PYTHON_VERSION}-${DEBIAN_VERSION}-dev AS builder

COPY --from=dhi.io/uv:0 /uv /usr/local/bin/uv

ENV PYTHONUNBUFFERED=1 \
    PYTHONDONTWRITEBYTECODE=1 \
    UV_COMPILE_BYTECODE=1 \
    ZOPE_HOME=/opt/zope \
    ZOPE_UID=1000 \
    ZOPE_GID=1000

ENV ZIP_CACHE_PATH=${ZOPE_HOME}/var

# Build dependencies: python-ldap is compiled from source
# The egress proxy only allows HTTPS, switch the apt sources shipped by the base image to it
RUN sed -i 's|http://|https://|g' /etc/apt/sources.list.d/*.sources && \
    apt-get update && \
    apt-get install -y --no-install-recommends \
    build-essential \
    ca-certificates \
    libldap2-dev \
    libsasl2-dev \
    zlib1g-dev && \
    rm -rf /var/lib/apt/lists/*

# Create virtual environment
RUN uv venv $ZOPE_HOME

# Copy and install requirements
COPY requirements.txt $ZOPE_HOME/
RUN uv pip install --python=$ZOPE_HOME/bin/python \
        --index-url https://pypi.org/simple \
        --find-links https://eggrepo.eea.europa.eu/simple/ \
        -r $ZOPE_HOME/requirements.txt && \
    # Patch PlonePAS to use Image.LANCZOS instead of Image.ANTIALIAS (removed in recent versions of Pillow)
    sed -i 's/Image\.ANTIALIAS/Image.LANCZOS/g' \
        $ZOPE_HOME/lib/python3.12/site-packages/Products/PlonePAS/config.py && \
    # Patch pas.plugins.ldap to close the <link>
    sed -i 's|></link>|/>|g' \
        $ZOPE_HOME/lib/python3.12/site-packages/pas/plugins/ldap/zmi/manage_plugin.pt

# Write now what Zope would write into site-packages at startup (the .mo files
# of the translations, the mime types cache), for a read-only root filesystem.
# Images that install more packages run it again after their install.
COPY src/precompile-caches.py $ZOPE_HOME/bin/
RUN $ZOPE_HOME/bin/python $ZOPE_HOME/bin/precompile-caches.py

# Create directory structure
RUN mkdir -p $ZOPE_HOME/etc \
    $ZOPE_HOME/var/filestorage \
    $ZOPE_HOME/var/blobstorage \
    $ZOPE_HOME/var/cache \
    $ZOPE_HOME/var/log

# Copy configuration files
COPY src/zope.ini $ZOPE_HOME/etc/
COPY src/zope.conf $ZOPE_HOME/etc/
COPY src/site.zcml $ZOPE_HOME/etc/

# Pre-compile translation files
ENV zope_i18n_compile_mo_files=true

# ============================================================================
# Runtime Stage - Uses -dev variant (runtime variant has no shell)
# ============================================================================
FROM dhi.io/python:${PYTHON_VERSION}-${DEBIAN_VERSION}-dev AS runtime

ENV PYTHONUNBUFFERED=1 \
    PYTHONDONTWRITEBYTECODE=1 \
    ZOPE_HOME=/opt/zope \
    ZOPE_UID=1000 \
    ZOPE_GID=1000

ENV ZIP_CACHE_PATH=${ZOPE_HOME}/var

# Runtime dependencies: only the libraries python-ldap links against. Nothing
# else is installed: no curl, wget, git, cron, gosu, procps, and no document
# tools (conversions are done by the local-converters service).
# The egress proxy only allows HTTPS, switch the apt sources shipped by the base image to it
RUN sed -i 's|http://|https://|g' /etc/apt/sources.list.d/*.sources && \
    apt-get update && \
    apt-get install -y --no-install-recommends \
    libldap2 \
    libsasl2-2 && \
    rm -rf /var/lib/apt/lists/*

# The Zope user, written directly so that the passwd package (useradd) is not needed
RUN echo "zope-www:x:${ZOPE_GID}:" >> /etc/group && \
    echo "zope-www:x:${ZOPE_UID}:${ZOPE_GID}::/home/zope-www:/bin/bash" >> /etc/passwd && \
    mkdir -p /home/zope-www && \
    chown ${ZOPE_UID}:${ZOPE_GID} /home/zope-www

# Configure OpenLDAP
RUN mkdir -p /etc/ldap && \
    echo "TLS_CACERT /etc/ssl/certs/ca-certificates.crt" > /etc/ldap/ldap.conf && \
    echo "REFERRALS off" >> /etc/ldap/ldap.conf

# Copy installation from builder
COPY --from=builder --chown=${ZOPE_UID}:${ZOPE_GID} $ZOPE_HOME $ZOPE_HOME

# Copy entrypoint
COPY src/docker-entrypoint.sh /
RUN chmod +x /docker-entrypoint.sh

# Environment
ENV zope_i18n_compile_mo_files=true \
    ZOPE_HOME=/opt/zope

WORKDIR $ZOPE_HOME
EXPOSE 8080

# Python, as the image has no netcat (Kubernetes uses its own probes)
HEALTHCHECK --interval=1m --timeout=5s --start-period=1m \
    CMD ["/opt/zope/bin/python", "-c", "import socket; socket.create_connection(('127.0.0.1', 8080), 5).close()"]

ENTRYPOINT ["/docker-entrypoint.sh"]
CMD ["start"]

USER zope-www
