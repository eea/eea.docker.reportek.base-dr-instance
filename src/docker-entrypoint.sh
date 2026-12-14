#!/bin/bash
set -e

# ============================================================================
# Docker Entrypoint for Reportek Zope Instance
# ============================================================================

ZOPE_HOME=${ZOPE_HOME:-/opt/zope}
ZOPE_USER=${ZOPE_USER:-zope-www}
ZOPE_UID=${ZOPE_UID:-1000}
ZOPE_GID=${ZOPE_GID:-1000}

# ============================================================================
# Helper Functions
# ============================================================================

log() {
    echo "[$(date +'%Y-%m-%d %H:%M:%S')] $*"
}

error() {
    echo "[$(date +'%Y-%m-%d %H:%M:%S')] ERROR: $*" >&2
}

# ============================================================================
# User/Permission Setup
# ============================================================================

setup_permissions() {
    log "Setting up permissions for UID:GID = $ZOPE_UID:$ZOPE_GID"

    # Only attempt to modify users and chown if running as root
    if [ "$(id -u)" = "0" ]; then
        # Update user/group IDs if needed
        if [ "$(id -u $ZOPE_USER)" != "$ZOPE_UID" ]; then
            usermod -u $ZOPE_UID $ZOPE_USER 2>/dev/null || true
        fi

        if [ "$(id -g $ZOPE_USER)" != "$ZOPE_GID" ]; then
            groupmod -g $ZOPE_GID zope-www 2>/dev/null || true
        fi

        # Ensure proper ownership of var directory
        chown -R $ZOPE_UID:$ZOPE_GID $ZOPE_HOME/var
    else
        log "Running as non-root user. Skipping usermod and chown."
    fi
}

# ============================================================================
# Admin User Setup
# ============================================================================

setup_admin_user() {
    local admin_user=${ZOPE_ADMIN_USER:-admin}
    local inituser_file="$ZOPE_HOME/inituser"

    if [ -f "$inituser_file" ]; then
        return 0
    fi

    # Zope reads inituser from its instance home only: with a read-only root
    # filesystem it cannot be written there
    if [ -n "${ZOPE_ADMIN_PASSWORD:-}" ] && [ ! -w "$ZOPE_HOME" ]; then
        error "$ZOPE_HOME is not writable (read-only root filesystem): not creating the initial admin user"
        return 0
    fi

    # There is no default password: without ZOPE_ADMIN_PASSWORD no initial admin user is created # betterleaks:allow (reads the variable, no literal)
    if [ -z "${ZOPE_ADMIN_PASSWORD:-}" ]; then
        log "ZOPE_ADMIN_PASSWORD is not set. Not creating an initial admin user."
        return 0
    fi

    log "Creating initial admin user: $admin_user"
    # Create inituser file with hashed password (values are passed as environment variables, not interpolated)
    ZOPE_ADMIN_USER="$admin_user" $ZOPE_HOME/bin/python -c "
import binascii
import os
from hashlib import sha1
user = os.environ['ZOPE_ADMIN_USER']
password = os.environ['ZOPE_ADMIN_PASSWORD']  # betterleaks:allow (reads the variable, no literal)
hash = '{SHA}' + binascii.b2a_base64(sha1(password.encode()).digest()).decode().strip()
print(f'{user}:{hash}')
" > "$inituser_file"
    if [ "$(id -u)" = "0" ]; then
        chown $ZOPE_UID:$ZOPE_GID "$inituser_file"
    fi
}

# ============================================================================
# ZODB Setup
# ============================================================================

setup_zodb() {
    local zodb_conf="$ZOPE_HOME/etc/zodb.conf"
    local cache_size=${ZODB_CACHE_SIZE:-50000}
    local shared_blob_dir=${ZEO_SHARED_BLOB_DIR:-off}
    local zeo_client_cache_size=${ZEO_CLIENT_CACHE_SIZE:-128MB}
    # Optional per-thread memory cap for the ZODB object cache; unset keeps the
    # object-count limit only
    local cache_size_bytes_line=""
    if [ -n "$ZODB_CACHE_SIZE_BYTES" ]; then
        cache_size_bytes_line="    cache-size-bytes $ZODB_CACHE_SIZE_BYTES"
    fi
    local zeo_blob_cache_line=""
    if [ -n "$ZEO_CLIENT_BLOB_CACHE_SIZE" ]; then
        zeo_blob_cache_line="        blob-cache-size $ZEO_CLIENT_BLOB_CACHE_SIZE"
    fi

    if [ ! -w "$ZOPE_HOME/etc" ]; then
        error "$ZOPE_HOME/etc is not writable: with a read-only root filesystem, mount a writable copy of the image's $ZOPE_HOME/etc there (e.g. an emptyDir filled by an init container: cp -R $ZOPE_HOME/etc/. <dir>/)"
        exit 1
    fi

    log "Generating ZODB configuration at $zodb_conf"

    if [ -n "$RELSTORAGE_DSN" ]; then
        log "RELSTORAGE_DSN is set. Configuring RelStorage (PostgreSQL)..."
        cat <<EOF > "$zodb_conf"
<zodb_db main>
    cache-size $cache_size
${cache_size_bytes_line:+$cache_size_bytes_line
}    <relstorage>
        <postgresql>
            dsn $RELSTORAGE_DSN
        </postgresql>
        shared-blob-dir $shared_blob_dir
        blob-dir $ZOPE_HOME/var/blobstorage
    </relstorage>
    mount-point /
</zodb_db>
EOF
    elif [ -n "$ZEO_ADDRESS" ]; then
        log "ZEO_ADDRESS is set to $ZEO_ADDRESS. Configuring ZEO Client (cache-size=$zeo_client_cache_size${ZEO_CLIENT_BLOB_CACHE_SIZE:+, blob-cache-size=$ZEO_CLIENT_BLOB_CACHE_SIZE})..."
        cat <<EOF > "$zodb_conf"
<zodb_db main>
    cache-size $cache_size
${cache_size_bytes_line:+$cache_size_bytes_line
}    <zeoclient>
        server $ZEO_ADDRESS
        storage 1
        name zeostorage
        var $ZOPE_HOME/var
        cache-size $zeo_client_cache_size
        blob-dir $ZOPE_HOME/var/blobstorage
        shared-blob-dir $shared_blob_dir
${zeo_blob_cache_line:+$zeo_blob_cache_line
}    </zeoclient>
    mount-point /
</zodb_db>
EOF
    else
        log "Neither RELSTORAGE_DSN nor ZEO_ADDRESS set. Configuring local FileStorage..."
        cat <<EOF > "$zodb_conf"
<zodb_db main>
    cache-size $cache_size
${cache_size_bytes_line:+$cache_size_bytes_line
}    <filestorage>
        path $ZOPE_HOME/var/filestorage/Data.fs
        blob-dir $ZOPE_HOME/var/blobstorage
    </filestorage>
    mount-point /
</zodb_db>
EOF
    fi

    if [ "$(id -u)" = "0" ]; then
        chown $ZOPE_UID:$ZOPE_GID "$zodb_conf"
    fi
}

# ============================================================================
# Main Entry Point
# ============================================================================

main() {
    local command=$1
    shift || true

    # Setup permissions
    setup_permissions

    # Setup admin user if needed
    setup_admin_user

    # Generate ZODB configuration dynamically based on env vars
    setup_zodb

    # Generate WSGI configuration dynamically based on env vars
    log "Setting Waitress threads to ${ZOPE_THREADS:-4}"
    sed -i "s/^threads = .*/threads = ${ZOPE_THREADS:-4}/g" "$ZOPE_HOME/etc/zope.ini"

    local event_log_level=${EVENT_LOG_LEVEL:-INFO}
    local access_log_level=${ACCESS_LOG_LEVEL:-WARN}
    log "Setting EVENT_LOG_LEVEL to $event_log_level and ACCESS_LOG_LEVEL to $access_log_level"
    sed -i "s/^level = EVENT_LOG_LEVEL_MARKER/level = $event_log_level/g" "$ZOPE_HOME/etc/zope.ini"
    sed -i "s/^level = ACCESS_LOG_LEVEL_MARKER/level = $access_log_level/g" "$ZOPE_HOME/etc/zope.ini"

    # Generate Zope configuration dynamically based on env vars
    local zope_debug_mode=${ZOPE_DEBUG_MODE:-off}
    local zope_verbose_security=${ZOPE_VERBOSE_SECURITY:-off}
    # XML-RPC is off by default since Zope 6.2; Zope 5 had it on, so keep it on
    local zope_enable_xmlrpc=${ZOPE_ENABLE_XMLRPC:-on}
    # verbose-security only works with the python implementation (it is silently
    # ignored with C), so default to python when it is on and C otherwise
    local zope_security_policy=${ZOPE_SECURITY_POLICY:-C}
    if [ -z "$ZOPE_SECURITY_POLICY" ] && [ "$zope_verbose_security" = "on" ]; then
        zope_security_policy=python
    fi
    log "Setting debug-mode to $zope_debug_mode, verbose-security to $zope_verbose_security, security-policy-implementation to $zope_security_policy and enable-xmlrpc to $zope_enable_xmlrpc"
    sed -i "s/^debug-mode DEBUG_MODE_MARKER/debug-mode $zope_debug_mode/g" "$ZOPE_HOME/etc/zope.conf"
    sed -i "s/^security-policy-implementation SECURITY_POLICY_MARKER/security-policy-implementation $zope_security_policy/g" "$ZOPE_HOME/etc/zope.conf"
    sed -i "s/^verbose-security VERBOSE_SECURITY_MARKER/verbose-security $zope_verbose_security/g" "$ZOPE_HOME/etc/zope.conf"
    sed -i "s/^enable-xmlrpc XMLRPC_MARKER/enable-xmlrpc $zope_enable_xmlrpc/g" "$ZOPE_HOME/etc/zope.conf"

    case "$command" in
        start|fg)
            log "Starting Zope instance"
            if [ "$(id -u)" = "0" ]; then
                exec gosu $ZOPE_USER $ZOPE_HOME/bin/runwsgi $ZOPE_HOME/etc/zope.ini
            else
                exec $ZOPE_HOME/bin/runwsgi $ZOPE_HOME/etc/zope.ini
            fi
            ;;

        console)
            log "Starting Zope console"
            if [ "$(id -u)" = "0" ]; then
                exec gosu $ZOPE_USER $ZOPE_HOME/bin/zconsole debug $ZOPE_HOME/etc/zope.conf "$@"
            else
                exec $ZOPE_HOME/bin/zconsole debug $ZOPE_HOME/etc/zope.conf "$@"
            fi
            ;;

        debug)
            log "Starting Zope in debug mode"
            if [ "$(id -u)" = "0" ]; then
                exec gosu $ZOPE_USER $ZOPE_HOME/bin/zconsole debug $ZOPE_HOME/etc/zope.conf "$@"
            else
                exec $ZOPE_HOME/bin/zconsole debug $ZOPE_HOME/etc/zope.conf "$@"
            fi
            ;;

        adduser)
            log "Adding Zope user"
            if [ "$(id -u)" = "0" ]; then
                exec gosu $ZOPE_USER $ZOPE_HOME/bin/addzopeuser "$@"
            else
                exec $ZOPE_HOME/bin/addzopeuser "$@"
            fi
            ;;

        test|tests)
            log "Running tests iteratively over modules in src/"
            # Handle testing dynamically replicating legacy bin/test loop sequences
            for i in $(ls $ZOPE_HOME/src); do
                # Auto exclude non-package directories representing backup folders or configs (hyphens are invalid in python imports)
                if [ ! -d "$ZOPE_HOME/src/$i" ] || [ ! -f "$ZOPE_HOME/src/$i/setup.py" ] || [[ "$i" == *"-"* ]]; then
                    echo "============================================================="
                    echo "Auto: Skipping tests for: $i                                 "
                    continue
                fi

                # Manual exclude tests
                if [ ! -z "$EXCLUDE" ] && [[ $EXCLUDE == *"$i"* ]]; then
                    echo "============================================================="
                    echo "Manual: Skipping tests for: $i                               "
                    continue
                fi

                echo "============================================================="
                echo "Running tests for:                                           "
                echo "                                                             "
                echo "    $i                                                       "
                echo "                                                             "

                if [ "$(id -u)" = "0" ]; then
                    gosu $ZOPE_USER $ZOPE_HOME/bin/zope-testrunner --test-path $ZOPE_HOME/src/$i -v -vv -s $i || true
                else
                    $ZOPE_HOME/bin/zope-testrunner --test-path $ZOPE_HOME/src/$i -v -vv -s $i || true
                fi
            done
            ;;

        coverage)
            TARGET_PKG="${GIT_NAME:-Products.Reportek}"
            log "Running coverage tracking exclusively over $TARGET_PKG"
            cd $ZOPE_HOME/src/$TARGET_PKG
            if [ "$(id -u)" = "0" ]; then
                gosu $ZOPE_USER $ZOPE_HOME/bin/coverage run $ZOPE_HOME/bin/zope-testrunner --test-path $(pwd) -v -vv -s $TARGET_PKG --xml=$(pwd)
                gosu $ZOPE_USER $ZOPE_HOME/bin/coverage xml -i --include="*/$TARGET_PKG/*"
            else
                $ZOPE_HOME/bin/coverage run $ZOPE_HOME/bin/zope-testrunner --test-path $(pwd) -v -vv -s $TARGET_PKG --xml=$(pwd)
                $ZOPE_HOME/bin/coverage xml -i --include="*/$TARGET_PKG/*"
            fi
            exit 0
            ;;

        zopepy|python)
            log "Starting Python interpreter"
            if [ "$(id -u)" = "0" ]; then
                exec gosu $ZOPE_USER $ZOPE_HOME/bin/python "$@"
            else
                exec $ZOPE_HOME/bin/python "$@"
            fi
            ;;

        shell|bash)
            log "Starting bash shell as $ZOPE_USER"
            if [ "$(id -u)" = "0" ]; then
                exec gosu $ZOPE_USER /bin/bash "$@"
            else
                exec /bin/bash "$@"
            fi
            ;;

        help|--help|-h)
            cat <<EOF
Reportek Zope Docker Container

Usage: docker run [options] reportek [command]

Commands:
  start       Start Zope (default)
  fg          Start Zope in foreground mode (same as start)
  console     Start Zope debug console
  debug       Start Zope debugger
  adduser     Add a Zope user
  test|tests  Execute Zope tests iterating over modules in src/
  coverage    Run explicitly tracked coverage metrics parsing Products.Reportek
  python      Run Python interpreter
  shell       Start bash shell as zope user
  help        Show this help message

Environment Variables:
  ZOPE_HOME            Zope installation directory (default: /opt/zope)
  ZOPE_USER            User to run Zope as (default: zope-www)
  ZOPE_UID             UID for Zope user (default: 1000)
  ZOPE_GID             GID for Zope group (default: 1000)
  ZOPE_ADMIN_USER      Admin username (default: admin)
  ZOPE_ADMIN_PASSWORD  Initial admin password (no default, no initial admin user without it)

Examples:
  docker run reportek start
  docker run reportek console
  docker run reportek python myscript.py
  docker run reportek shell

EOF
            ;;

        *)
            if [ -n "$command" ]; then
                log "Running custom command: $command $*"
                if [ "$(id -u)" = "0" ]; then
                    exec gosu $ZOPE_USER "$command" "$@"
                else
                    exec "$command" "$@"
                fi
            else
                log "No command specified, starting Zope"
                if [ "$(id -u)" = "0" ]; then
                    exec gosu $ZOPE_USER $ZOPE_HOME/bin/runwsgi $ZOPE_HOME/etc/zope.ini
                else
                    exec $ZOPE_HOME/bin/runwsgi $ZOPE_HOME/etc/zope.ini
                fi
            fi
            ;;
    esac
}

# Run main function with all arguments
main "$@"
