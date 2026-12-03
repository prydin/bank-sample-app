#!/bin/sh
# Build the backend and frontend images and push them to a Harbor registry.
#
# Usage: ./build-and-push.sh [tag]
#
#   tag   Image tag to use (default: short git SHA, or "latest" if git is
#         unavailable).
#
# Registry settings and credentials are read from harbor.env next to this
# script (see harbor.env.example). The images are built with their Dockerfiles
# (backend/Dockerfile and frontend/Dockerfile.prod), which also compile the
# TypeScript code, and are pushed as:
#
#   <HARBOR_REGISTRY>/<HARBOR_PROJECT>/bank-backend:<tag>
#   <HARBOR_REGISTRY>/<HARBOR_PROJECT>/bank-frontend:<tag>
#
# Set HARBOR_PULL_REGISTRY when cluster nodes use a different address for the
# same registry. The printed deployment commands use that address; it defaults
# to HARBOR_REGISTRY.
#
# If Harbor uses a self-signed certificate, set HARBOR_CA_CERT in harbor.env
# to the path of its CA certificate (PEM), or set HARBOR_INSECURE=true to
# skip verification entirely (the script then fetches whatever certificate
# the registry presents and trusts it, and adds the registry to the daemon's
# insecure-registries). Either way the certificate is installed into
# /etc/docker/certs.d/<registry>/ and the system trust store (the containerd-
# backed push path verifies auth-token requests against the system roots),
# and the Docker daemon is restarted when anything changed. sudo may be
# required. Prefer HARBOR_CA_CERT.

set -eu
set +x

# Run relative to this script's directory so it works from any cwd.
DIR=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
ROOT=$(CDPATH= cd -- "$DIR/.." && pwd)

ENV_FILE="$DIR/harbor.env"
if [ ! -f "$ENV_FILE" ]; then
    echo "Error: $ENV_FILE not found." >&2
    echo "Copy $DIR/harbor.env.example to harbor.env and fill in your values." >&2
    exit 1
fi

# shellcheck disable=SC1090
. "$ENV_FILE"

for var in HARBOR_REGISTRY HARBOR_PROJECT HARBOR_USERNAME HARBOR_PASSWORD; do
    eval "val=\${$var:-}"
    if [ -z "$val" ]; then
        echo "Error: $var is not set in $ENV_FILE." >&2
        exit 1
    fi
done

set -x
SUDO=""
if [ "$(id -u)" -ne 0 ]; then
    SUDO="sudo"
fi

if [ "${HARBOR_INSECURE:-false}" = "true" ] && [ -n "${HARBOR_CA_CERT:-}" ]; then
    echo "Error: set either HARBOR_CA_CERT or HARBOR_INSECURE in $ENV_FILE, not both." >&2
    exit 1
fi

# Optional: trust a self-signed / private CA for this registry.
NEED_RESTART=0

# Install a CA/server certificate (PEM) everywhere Docker needs it:
#  - /etc/docker/certs.d/<registry>/ca.crt for the classic engine push path
#  - the system trust store, because the containerd-backed push path (default
#    in recent Docker) fetches registry auth tokens with the system roots and
#    honors neither certs.d nor insecure-registries for that request.
install_registry_ca() {
    ca_src="$1"

    cert_file="/etc/docker/certs.d/$HARBOR_REGISTRY/ca.crt"
    if cmp -s "$ca_src" "$cert_file" 2>/dev/null; then
        echo "Registry CA already present in $cert_file."
    else
        echo "Installing registry CA to $cert_file (may prompt for sudo)..."
        $SUDO mkdir -p "$(dirname "$cert_file")"
        $SUDO cp "$ca_src" "$cert_file"
        NEED_RESTART=1
    fi

    sys_name="harbor-$(printf '%s' "$HARBOR_REGISTRY" | tr ':' '-').crt"
    if command -v update-ca-certificates >/dev/null 2>&1; then  # Debian/Ubuntu
        sys_file="/usr/local/share/ca-certificates/$sys_name"
        update_cmd="update-ca-certificates"
    elif command -v update-ca-trust >/dev/null 2>&1; then       # RHEL/Fedora
        sys_file="/etc/pki/ca-trust/source/anchors/$sys_name"
        update_cmd="update-ca-trust extract"
    else
        echo "Error: neither update-ca-certificates nor update-ca-trust found;" >&2
        echo "cannot add the registry CA to the system trust store." >&2
        exit 1
    fi
    if cmp -s "$ca_src" "$sys_file" 2>/dev/null; then
        echo "Registry CA already present in system trust store ($sys_file)."
    else
        echo "Adding registry CA to system trust store ($sys_file)..."
        $SUDO cp "$ca_src" "$sys_file"
        $SUDO $update_cmd >/dev/null
        NEED_RESTART=1
    fi
}

restart_docker() {
    echo "Restarting Docker daemon..."
    if ! { $SUDO systemctl restart docker 2>/dev/null || $SUDO service docker restart 2>/dev/null; }; then
        echo "Error: could not restart the Docker daemon automatically." >&2
        echo "Restart it manually and re-run this script." >&2
        exit 1
    fi
}

if [ -n "${HARBOR_CA_CERT:-}" ]; then
    # Resolve a relative path against the harbor.env location.
    case "$HARBOR_CA_CERT" in
        /*) ;;
        *) HARBOR_CA_CERT="$DIR/$HARBOR_CA_CERT" ;;
    esac
    if [ ! -f "$HARBOR_CA_CERT" ]; then
        echo "Error: HARBOR_CA_CERT is set but $HARBOR_CA_CERT does not exist." >&2
        exit 1
    fi
    install_registry_ca "$HARBOR_CA_CERT"
fi

# Optional: skip certificate verification entirely. Docker enforces TLS trust
# in the daemon, not the CLI, so the registry must be listed in the daemon's
# insecure-registries. Configure it here if it isn't already.
registry_is_insecure() {
    if ! insecure_registries=$(docker info --format '{{range $name, $cfg := .RegistryConfig.IndexConfigs}}{{if not $cfg.Secure}}{{$name}}{{"\n"}}{{end}}{{end}}'); then
        echo "Error: cannot query the Docker daemon as the current user." >&2
        echo "Fix Docker access or run the entire script using the intended Docker context." >&2
        exit 1
    fi
    printf '%s\n' "$insecure_registries" | grep -qxF "$HARBOR_REGISTRY"
}

if [ "${HARBOR_INSECURE:-false}" = "true" ]; then
    echo "WARNING: HARBOR_INSECURE=true -- certificate verification for $HARBOR_REGISTRY is disabled." >&2
    if registry_is_insecure; then
        echo "Docker daemon already treats $HARBOR_REGISTRY as an insecure registry."
    else
        DAEMON_JSON=/etc/docker/daemon.json
        if ! command -v python3 >/dev/null 2>&1; then
            echo "Error: python3 is required to update $DAEMON_JSON automatically." >&2
            echo "Add \"$HARBOR_REGISTRY\" to \"insecure-registries\" in $DAEMON_JSON" >&2
            echo "(or Docker Desktop > Settings > Docker Engine), restart Docker, and re-run." >&2
            exit 1
        fi
        echo "Adding $HARBOR_REGISTRY to insecure-registries in $DAEMON_JSON (may prompt for sudo)..."
        $SUDO python3 -c '
import json, os, sys
path, registry = sys.argv[1], sys.argv[2]
cfg = {}
if os.path.exists(path):
    with open(path) as f:
        cfg = json.load(f)
regs = cfg.setdefault("insecure-registries", [])
if registry not in regs:
    regs.append(registry)
with open(path, "w") as f:
    json.dump(cfg, f, indent=2)
    f.write("\n")
' "$DAEMON_JSON" "$HARBOR_REGISTRY"
        NEED_RESTART=1
    fi

    # insecure-registries alone is not enough on Docker with the containerd
    # image store: the push auth-token request still verifies TLS against the
    # system roots. Fetch whatever certificate the registry presents (trust on
    # first use) and install it, so pushes work without manual cert handling.
    TOFU_CERT=$(mktemp)
    trap 'rm -f "$TOFU_CERT"' EXIT
    if curl -fsk --max-time 15 "https://$HARBOR_REGISTRY/api/v2.0/systeminfo/getcert" -o "$TOFU_CERT" 2>/dev/null \
        && openssl x509 -in "$TOFU_CERT" -noout 2>/dev/null; then
        echo "Fetched registry CA from Harbor's getcert API."
    else
        case "$HARBOR_REGISTRY" in
            *:*) HOSTPORT="$HARBOR_REGISTRY" ;;
            *)   HOSTPORT="$HARBOR_REGISTRY:443" ;;
        esac
        # Keep the last certificate of the presented chain (the closest thing
        # to a CA the server offers).
        openssl s_client -showcerts -connect "$HOSTPORT" </dev/null 2>/dev/null \
            | awk '/BEGIN CERTIFICATE/{on=1;c=""} on{c=c $0 ORS} /END CERTIFICATE/{on=0;last=c} END{printf "%s", last}' \
            > "$TOFU_CERT"
        if ! openssl x509 -in "$TOFU_CERT" -noout 2>/dev/null; then
            echo "Error: could not obtain the certificate presented by $HARBOR_REGISTRY." >&2
            exit 1
        fi
        echo "Fetched certificate presented by $HARBOR_REGISTRY."
    fi
    install_registry_ca "$TOFU_CERT"
fi

if [ "$NEED_RESTART" -eq 1 ]; then
    restart_docker
    if [ "${HARBOR_INSECURE:-false}" = "true" ] && ! registry_is_insecure; then
        echo "Error: Docker daemon still does not list $HARBOR_REGISTRY as insecure." >&2
        echo "On Docker Desktop, add \"$HARBOR_REGISTRY\" to \"insecure-registries\" under" >&2
        echo "Settings > Docker Engine, Apply & Restart, then re-run." >&2
        exit 1
    fi
fi

TAG="${1:-$(git -C "$ROOT" rev-parse --short HEAD 2>/dev/null || echo latest)}"

BACKEND_IMAGE="$HARBOR_REGISTRY/$HARBOR_PROJECT/bank-backend:$TAG"
FRONTEND_IMAGE="$HARBOR_REGISTRY/$HARBOR_PROJECT/bank-frontend:$TAG"
PULL_REGISTRY="${HARBOR_PULL_REGISTRY:-$HARBOR_REGISTRY}"
BACKEND_PULL_IMAGE="$PULL_REGISTRY/$HARBOR_PROJECT/bank-backend:$TAG"
FRONTEND_PULL_IMAGE="$PULL_REGISTRY/$HARBOR_PROJECT/bank-frontend:$TAG"

echo "Building $BACKEND_IMAGE..."
docker build -t "$BACKEND_IMAGE" "$ROOT/backend"

echo "Building $FRONTEND_IMAGE..."
docker build -t "$FRONTEND_IMAGE" -f "$ROOT/frontend/Dockerfile.prod" "$ROOT/frontend"

echo "Logging in to $HARBOR_REGISTRY..."
set +x
printf '%s' "$HARBOR_PASSWORD" | docker login "$HARBOR_REGISTRY" -u "$HARBOR_USERNAME" --password-stdin
set -x

echo "Pushing $BACKEND_IMAGE..."
docker push "$BACKEND_IMAGE"

echo "Pushing $FRONTEND_IMAGE..."
docker push "$FRONTEND_IMAGE"

docker logout "$HARBOR_REGISTRY" >/dev/null

echo
echo "Done. Pushed:"
echo "  $BACKEND_IMAGE"
echo "  $FRONTEND_IMAGE"
echo
echo "Update k8s/20-backend.yaml and k8s/30-frontend.yaml to reference these"
echo "images, or patch in place:"
echo "  kubectl -n bank-demo set image deploy/backend  backend=$BACKEND_PULL_IMAGE"
echo "  kubectl -n bank-demo set image deploy/frontend frontend=$FRONTEND_PULL_IMAGE"
