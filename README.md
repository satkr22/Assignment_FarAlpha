# FarAlpha - Flask & MongoDB on Kubernetes

**Author:** Satyam Kumar  
**Docker Hub:** [satkr22/flask-mongodb](https://hub.docker.com/r/satkr22/flask-mongodb)

A Flask REST API deployed on Minikube with authenticated MongoDB, persistent storage, service discovery, resource management and CPU-based horizontal autoscaling.

| Method | Endpoint | Description |
|---|---|---|
| GET | `/` | Welcome message and current time |
| POST | `/data` | Insert a JSON document |
| GET | `/data` | Retrieve stored documents |

## Architecture

```mermaid
flowchart LR
    U["Client"] --> S["Flask NodePort Service"]
    S --> F["Flask Deployment: 2–5 pods"]
    H["HPA: 70% CPU"] -.-> F
    F --> M["MongoDB ClusterIP Service"]
    M --> D["MongoDB StatefulSet"]
    K["Secret"] -.-> F
    K -.-> D
    D --> P["PVC → PV: 2 GiB"]
```

## 1. Setup and Docker image

**Prerequisites:** Docker, Minikube, kubectl, Bash, curl and OpenSSL. Developed using WSL2, Minikube v1.39.0 and Kubernetes v1.37.0.

For local Python development, use an isolated virtual environment to avoid dependency conflicts:

```bash
python3 -m venv .venv
source .venv/bin/activate
pip install -r requirements.txt
```

Build and publish the Flask image:

```bash
docker build -t flask-mongodb:1.0 .
docker login
docker tag flask-mongodb:1.0 YOUR_USERNAME/flask-mongodb:1.0
docker push YOUR_USERNAME/flask-mongodb:1.0
```

The Dockerfile installs the Python dependencies and starts Flask on port 5000. The published image can also be pulled directly.

## 2. Kubernetes deployment

Start Minikube and enable Metrics Server for CPU-based autoscaling.

```bash
minikube start --driver=docker --cpus=4 --memory=4096
kubectl config use-context minikube
kubectl config set-context --current --namespace=default
minikube addons enable metrics-server

# Use the published image, or build it locally as above.
docker pull satkr22/flask-mongodb:1.0
docker tag satkr22/flask-mongodb:1.0 flask-mongodb:1.0
minikube image load flask-mongodb:1.0
```

### Create MongoDB credentials

Run once for a fresh deployment. Keep the original secret when reusing the database volume.

```bash
(
  umask 077
  if [ ! -f k8s/secret.yaml ]; then
    ROOT_PASSWORD=$(openssl rand -hex 16)
    APP_PASSWORD=$(openssl rand -hex 16)
    kubectl create secret generic mongodb-secret \
      --from-literal=root-username=admin \
      --from-literal=root-password="$ROOT_PASSWORD" \
      --from-literal=app-username=flaskuser \
      --from-literal=app-password="$APP_PASSWORD" \
      --from-literal=mongodb-uri="mongodb://flaskuser:${APP_PASSWORD}@mongodb:27017/flask_db?authSource=flask_db" \
      --dry-run=client -o yaml > k8s/secret.yaml
  fi
)
kubectl apply -f k8s/secret.yaml
```

Do not commit `k8s/secret.yaml`. The generated manifest is excluded through `.gitignore`.

### Deploy the database and API

```bash
kubectl apply -f k8s/mongodb-pv.yaml -f k8s/mongodb-pvc.yaml
kubectl apply -f k8s/mongodb-configmap.yaml -f k8s/mongodb-service.yaml
kubectl apply -f k8s/mongodb-statefulset.yaml
kubectl rollout status statefulset/mongodb

kubectl apply -f k8s/flask-deployment.yaml -f k8s/flask-service.yaml
kubectl rollout status deployment/flask
kubectl apply -f k8s/flask-hpa.yaml

kubectl get deployments,statefulsets,pods,svc,pv,pvc,hpa
```

Access Flask locally through port forwarding:

```bash
kubectl port-forward service/flask 8080:5000
```

In another terminal:

```bash
curl http://localhost:8080/
curl -X POST http://localhost:8080/data \
  -H 'Content-Type: application/json' \
  -d '{"name":"Satyam","environment":"Kubernetes"}'
curl http://localhost:8080/data
```

Alternatively, use `minikube service flask --url` to access the NodePort Service.

## 3. Design decisions

| Resource | Purpose and rationale |
|---|---|
| Deployment | Runs at least two stateless Flask replicas and replaces failed pods. |
| StatefulSet | Gives MongoDB a stable pod identity, unlike interchangeable Deployment replicas. |
| ClusterIP + headless Service | Provides internal database access and stable StatefulSet DNS identities without exposing MongoDB externally. |
| NodePort Service | Exposes Flask locally without requiring an Ingress or cloud load balancer. |
| PV + PVC | Mounts 2 GiB of declared node-local storage at `/data/db`. Explicit binding demonstrates both resources; Retain avoids automatic reclamation. |
| Secret + ConfigMap | Separates credentials and non-sensitive initialization configuration. The application receives a database-specific read/write user instead of administrator access. |
| HPA + Metrics Server | Adjusts Flask replicas from two to five based on measured CPU utilization, rather than manual scaling. |

**DNS resolution:** CoreDNS resolves the MongoDB Service name `mongodb` to its ClusterIP. Since both applications run in the default namespace, Flask can use the short service name instead of a changing pod IP. The full name is normally `mongodb.default.svc.cluster.local`. PyMongo consumes the authenticated connection URI through the `MONGODB_URI` environment variable from the Secret; credentials are never hardcoded. The headless service supports stable database pod identities.

**Resource management:** Both Flask and MongoDB use the following per-container settings:

| Resource | Request | Limit |
|---|---:|---:|
| CPU | 200m (0.2 core) | 500m (0.5 core) |
| Memory | 250M | 500M |

Requests guide scheduling. CPU limits restrict usage through throttling; exceeding memory limits can lead to OOM termination. HTTP probes check Flask availability, and a TCP readiness probe checks MongoDB connectivity.

## 4. Testing and results

Run the automated test suite covering API operations, DNS, authentication, persistence and pod recovery:

```bash
mkdir -p evidence
set -o pipefail
bash tests/test.sh 2>&1 | tee evidence/test-results.txt

# Optional load test; start with two idle Flask replicas.
bash tests/test.sh --load 2>&1 | tee evidence/full-test-results.txt
```

The suite inserts a test record, verifies unauthenticated database reads are rejected, recreates pods and checks the record survives. Run it only against the assignment cluster.

### Observed HPA results

Target CPU utilization is 70% of the CPU request, or approximately 140m per pod. Minimum replicas: 2; maximum: 5.

| HPA age | CPU utilization | Replicas |
|---|---:|---:|
| 53s | 1% | 2 |
| 70s | 17% | 2 |
| 2m05s | 240% | 2 |
| 2m20s | 240% | 4 |
| 2m33s | 240% | 5 |
| 3m | 221% | 5 |

**Result:** Scale-up passed, from two to five replicas under concurrent HTTP requests. Peak utilization was 240% relative to the request (approximately 480m CPU per pod). Other test outcomes should be verified from the generated test log; scale-down has not been recorded here.

Use `kubectl get hpa -w` and `kubectl top pods` to monitor scaling. Stop the load generator after testing and allow time for scale-down stabilization.

## 5. Limitations and cleanup

This is a single-node demonstration, not a production HA deployment. MongoDB uses node-local storage, Secrets are not encrypted by base64, and Flask uses its development server. Production would require durable storage, database redundancy, stronger secret management, TLS and a production WSGI server.

To pause the local environment, run `minikube stop`. Deleting the cluster may destroy node-local database data; back up the data and retain the original credentials first.
