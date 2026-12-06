# Kubernetes manifests — Northwind Bank

Self-contained manifests for running the app in any Kubernetes cluster (minikube, kind, k3d, Docker Desktop, or a real cluster).

## Files

| File | Purpose |
|------|---------|
| `00-namespace.yaml`              | `bank-demo` namespace |
| `10-postgres-secret.yaml`        | DB credentials + `DATABASE_URL` |
| `11-postgres-init-configmap.yaml`| Embedded `init.sql` + `seed.sql` mounted into Postgres' init dir |
| `12-postgres-statefulset.yaml`   | Postgres 16 StatefulSet + headless Service + 1Gi PVC |
| `20-backend.yaml`                | Express API Deployment + ClusterIP Service |
| `30-frontend.yaml`               | Nginx (static React + `/api` proxy) Deployment + LoadBalancer Service |
| `build-and-push.sh`              | Builds both images and pushes them to a Harbor registry |
| `harbor.env.example`             | Template for Harbor registry credentials (copy to `harbor.env`) |

## Build the images

The Deployments reference `depot.kube-system.svc/bank-demo/bank-backend:latest`
and `depot.kube-system.svc/bank-demo/bank-frontend:latest`, with
`imagePullPolicy: Always`. These references require a cluster configured
to resolve and trust that registry, and images pushed with the `latest` tag.
For local clusters without that registry, change the Deployment image fields to
`bank-backend:latest` and `bank-frontend:latest` before applying the manifests.
The frontend image must be rebuilt from `Dockerfile.prod` after changing its
container port or runtime user; the Service continues to expose port 80.
The pull policy checks the registry whenever a pod starts, rather than reusing
a stale cached `latest` image. Pushing an image alone does not restart running
pods. Prefer a unique image tag for each build and update the Deployment image
references to that tag.

```powershell
# From repo root
docker build -t bank-backend:latest  ./backend
docker build -t bank-frontend:latest -f ./frontend/Dockerfile.prod ./frontend
```

Then load the images into your local cluster:

```powershell
# minikube
minikube image load bank-backend:latest
minikube image load bank-frontend:latest

# kind
kind load docker-image bank-backend:latest
kind load docker-image bank-frontend:latest

# Docker Desktop Kubernetes: images are already visible, nothing to load
```

## Build and push to Harbor

For clusters that pull from a registry, use `build-and-push.sh`. It builds the
code and both container images, then pushes them to a Harbor project.

Credentials and registry settings live in a separate, gitignored file:

```sh
cp k8s/harbor.env.example k8s/harbor.env
# edit k8s/harbor.env with your registry host, project, and robot account
```

The file is sourced by a shell, so quote literal credentials with single
quotes, especially values containing `$`, spaces, or other shell characters.
Represent a single quote inside a value as `'\''`. Do not share the file or
credential values. Docker login reads the Harbor password from standard input
without prompting; a separate `sudo` prompt may appear when configuring trust.

If cluster nodes use a different address for the same registry, set
`HARBOR_PULL_REGISTRY` in `harbor.env` to that address. For example, with
VCF Regional Harbor, you might push using a reachable VIP in `HARBOR_REGISTRY`
and set `HARBOR_PULL_REGISTRY=depot.kube-system.svc`. The pull address must
refer to the same registry and be resolvable and trusted by the cluster nodes.
If unset, the script uses `HARBOR_REGISTRY` for both push and pull references.

Then build and push (tag defaults to the short git SHA):

```sh
./k8s/build-and-push.sh           # tag = git short SHA
./k8s/build-and-push.sh v1.2.3    # explicit tag
```

The images are pushed as
`<HARBOR_REGISTRY>/<HARBOR_PROJECT>/bank-backend:<tag>` and
`<HARBOR_REGISTRY>/<HARBOR_PROJECT>/bank-frontend:<tag>`. Update the `image:`
fields in `20-backend.yaml` / `30-frontend.yaml` accordingly (or use
`kubectl set image`; the script prints commands using `HARBOR_PULL_REGISTRY`
when configured). If the Harbor project is private, also create an image pull
secret for the pull registry address in the `bank-demo` namespace and reference
it from the Deployments.

### Updating an existing deployment

The build-and-push script only builds and pushes images; it does not deploy
them or edit the manifests. Its default Git-SHA tag is not `latest`, and
uncommitted source changes do not change that default tag.

Use a new, explicit tag for each build, then run the two `kubectl set image`
commands printed by the script. Wait for both rollouts:

```sh
./k8s/build-and-push.sh transfers-v1
# Run the backend and frontend "kubectl set image" commands printed above.
kubectl -n bank-demo rollout status deployment/backend
kubectl -n bank-demo rollout status deployment/frontend
```

Also update the `image:` fields in the manifests to those printed pull-image
references if you will apply the manifests again; otherwise a later apply
will restore their previous tags.

Alternatively, to keep using the manifests' `latest` references, explicitly
build that tag, apply the manifests, and restart both Deployments:

```sh
./k8s/build-and-push.sh latest
kubectl apply -f k8s/20-backend.yaml -f k8s/30-frontend.yaml
kubectl -n bank-demo rollout restart deployment/backend deployment/frontend
kubectl -n bank-demo rollout status deployment/backend
kubectl -n bank-demo rollout status deployment/frontend
```

This requires the configured Harbor project and pull registry to match the
manifests. Deleting and recreating Deployments is unnecessary; do not delete
Postgres or its PVC to update the application.

If the UI is still old, check the deployed tags and resolved image digests:

```sh
kubectl -n bank-demo get deployment backend frontend -o wide
kubectl -n bank-demo get pods -o custom-columns='NAME:.metadata.name,IMAGE:.spec.containers[*].image,IMAGE_ID:.status.containerStatuses[*].imageID'
kubectl -n bank-demo get service frontend
```

Confirm the browser is using that frontend Service address, then hard-refresh
the page. The Transfers navigation item is visible at desktop widths.

### Harbor with a self-signed certificate

If the registry presents a self-signed (or privately-signed) certificate,
`docker login`/`docker push` will fail with `x509: certificate signed by
unknown authority`. Two options:

**Trust the CA (preferred):** save the registry's CA certificate (PEM) and
point `HARBOR_CA_CERT` in `harbor.env` at it:

```sh
# e.g. fetch it from the Harbor UI, or:
openssl s_client -showcerts -connect harbor.example.com:443 </dev/null \
    | openssl x509 -outform PEM > k8s/harbor-ca.crt
```

```sh
# in k8s/harbor.env
HARBOR_CA_CERT=harbor-ca.crt
```

The script installs it to `/etc/docker/certs.d/<HARBOR_REGISTRY>/ca.crt` *and*
the system trust store (using `sudo` when needed), restarting the Docker
daemon if anything changed. Both are needed: recent Docker versions push
through containerd, whose registry auth-token request verifies TLS against the
system roots and ignores both `certs.d` and `insecure-registries`.

**Ignore certificates entirely (fallback):** set `HARBOR_INSECURE=true` in
`harbor.env`. The script then:

1. adds the registry to `insecure-registries` in `/etc/docker/daemon.json`
   (needed by the classic engine code paths), and
2. fetches the certificate the registry presents — via Harbor's
   `/api/v2.0/systeminfo/getcert` API, falling back to `openssl s_client` —
   and installs it like above (trust-on-first-use, needed by the containerd
   push path),

restarting the Docker daemon if anything changed. Re-runs are no-ops once
configured. On Docker Desktop the daemon can't be reconfigured from a script —
add the registry under Settings → Docker Engine instead:

```json
{ "insecure-registries": ["harbor.example.com"] }
```

`HARBOR_CA_CERT` and `HARBOR_INSECURE` are mutually exclusive; prefer the CA.

Note: the cluster's container runtime needs the same trust configured on each
node (or via your runtime's registry config) to *pull* the images.

## Deploy

Postgres uses the explicitly configured PVC in
[13-postgres-pvc.yaml](./13-postgres-pvc.yaml). Ensure its `storageClassName`
exists in your cluster, then apply it after
creating the namespace and before deploying the StatefulSet:

```powershell
kubectl get storageclass
kubectl apply -f k8s/00-namespace.yaml
kubectl apply -f k8s/13-postgres-pvc.yaml
```

The PVC name `data-postgres-0` matches the StatefulSet's `data` claim for its
first replica, so Postgres reuses this pre-created claim. This file is also
included in directory-wide applies. Apply it explicitly first as shown above
rather than relying on filename ordering to create it before the StatefulSet.

If `data-postgres-0` already exists, inspect it with
`kubectl -n bank-demo describe pvc data-postgres-0` first. Applying this
template may not be allowed to change its storage class; do not delete an
existing claim without checking for bound storage and preserving any data.

```powershell
kubectl apply -f k8s/00-namespace.yaml
kubectl -n bank-demo apply -f k8s/
```

Watch it come up:

```powershell
kubectl -n bank-demo get pods -w
```

The pod templates satisfy the Kubernetes restricted Pod Security standard.
Postgres runs as the Alpine image's UID/GID 70 and uses `fsGroup: 70` for
its data volume. The storage driver must support the required volume
permissions; existing data must be accessible to that user.

## Access the app

The frontend Service is exposed as a `LoadBalancer`. Check its external address:

```powershell
kubectl -n bank-demo get svc frontend
```

Open `http://<EXTERNAL-IP>` (or the reported hostname) once an address is
assigned. This requires a cluster with LoadBalancer support; on minikube, run
`minikube tunnel` if needed. If the external address remains `<pending>`,
configure a LoadBalancer implementation for your cluster or use port-forwarding.

If you previously deployed the Ingress, remove it separately; applying the
updated manifests does not delete existing resources:

```powershell
kubectl -n bank-demo delete ingress bank --ignore-not-found
```

**Port-forward alternative:**

```powershell
kubectl -n bank-demo port-forward svc/frontend 8080:80
```

Open http://localhost:8080.

## Tear down

```powershell
kubectl delete namespace bank-demo
```

This also removes the Postgres PVC.
