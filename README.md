# FarAlpha - Flask and MongoDB on Kubernetes

**Author:** Satyam Kumar  
**Assignment:** DevOps Intern - Kubernetes deployment

## 1. Overview

This project containerizes the provided Flask API and deploys it alongside an authenticated MongoDB database in a local Minikube Kubernetes cluster. The Flask application is stateless and runs with a minimum of two replicas. MongoDB runs as a single-instance StatefulSet with persistent storage. Kubernetes manages internal networking, workload reconciliation, CPU/memory allocation and horizontal autoscaling.

The objectives are to demonstrate a reproducible deployment, authenticated database access, persistence across pod recreation, internal service discovery and automatic scaling in response to CPU utilization.

### API endpoints

| Method | Endpoint | Description |
|---|---|---|
| GET | `/` | Returns a welcome message and current date/time |
| POST | `/data` | Inserts a JSON document into the `flask_db.data` collection |
| GET | `/data` | Returns stored documents without MongoDB's internal `_id` field |

## 2. Architecture

```mermaid
flowchart TD
    Client["Local client / curl"] -->|"NodePort 30080 or port-forward"| FS["Flask Service :5000"]
    FS --> F1["Flask Pod 1"]
    FS --> F2["Flask Pod 2"]
    FS --> FN["Additional pods, up to 5"]
    HPA["HPA: 2–5 replicas, 70% CPU"] -.-> F1
    HPA -.-> F2
    HPA -.-> FN
    MS["Metrics Server"] --> HPA
    F1 -->|"Authenticated URI"| DB["MongoDB ClusterIP Service :27017"]
    F2 --> DB
    FN --> DB
    DB --> M["MongoDB StatefulSet: mongodb-0"]
    HS["Headless Service"] -.-> M
    S["Kubernetes Secret"] -.-> M
    S -.-> F1
    S -.-> F2
    S -.-> FN
    C["ConfigMap: init.js"] -.-> M
    M -->|"/data/db"| PVC["PersistentVolumeClaim"]
    PVC --> PV["PersistentVolume: 2 GiB"]
    PV --> Disk["Minikube node: /data/faralpha-mongodb"]
```

A normal ClusterIP Service provides a stable database endpoint for Flask, while the headless MongoDB Service governs StatefulSet network identity. Metrics Server supplies resource usage measurements to the HPA controller. MongoDB is not exposed through a NodePort or LoadBalancer.

## 3. Repository layout

```text
FarAlpha/
├── app.py
├── requirements.txt
├── Dockerfile
├── .dockerignore
├── .gitignore
├── README.md
├── k8s/
│   ├── secret.yaml                 # Generated locally; excluded from Git
│   ├── mongodb-pv.yaml
│   ├── mongodb-pvc.yaml
│   ├── mongodb-configmap.yaml
│   ├── mongodb-service.yaml
│   ├── mongodb-statefulset.yaml
│   ├── flask-deployment.yaml
│   ├── flask-service.yaml
│   └── flask-hpa.yaml
├── tests/
│   └── test.sh
└── evidence/                       # Optional test logs and screenshots
```

## 4. Prerequisites and environment

The project uses Docker, Minikube, kubectl, Bash, curl and OpenSSL. The test environment is Ubuntu under WSL2 with Docker Desktop providing the Docker engine.

Versions recorded during the assignment:

| Component | Version |
|---|---|
| Minikube | v1.39.0 |
| Kubernetes server | v1.37.0 |
| kubectl client | v1.38.0 |
| Flask | 2.0.2 |
| Werkzeug | 2.0.3 |
| PyMongo | 3.12.0 |
| Flask base image | python:3.10-slim |
| MongoDB image | mongo:7.0 |

The Python dependencies match the assignment's specified versions. The MongoDB image is versioned rather than using the floating `latest` tag. For production, dependency versions should be reviewed and updated.

Installation references:

- [Minikube](https://minikube.sigs.k8s.io/docs/start/)
- [kubectl for Linux](https://kubernetes.io/docs/tasks/tools/install-kubectl-linux/)

## 5. Local API setup (Part 1)

From the repository root:

```bash
python3 -m venv .venv
source .venv/bin/activate
pip install -r requirements.txt
```

A virtual environment isolates project-specific packages from system Python and other applications, making dependencies easier to reproduce and preventing version conflicts.

Start a temporary local MongoDB container. This is an unauthenticated development-only instance bound to loopback, separate from the authenticated Kubernetes deployment.

```bash
docker run -d --name mongodb-local \
  -p 127.0.0.1:27017:27017 mongo:7.0

export MONGODB_URI="mongodb://localhost:27017/"
python app.py
```

In another terminal:

```bash
curl http://localhost:5000/
curl -X POST http://localhost:5000/data \
  -H 'Content-Type: application/json' \
  -d '{"sampleKey":"sampleValue"}'
curl http://localhost:5000/data
```

Expected POST response (HTTP 201):

```json
{"status":"Data inserted"}
```

Expected GET response (HTTP 200):

```json
[{"sampleKey":"sampleValue"}]
```

Existing database records may also appear. Stop the local Flask process with Ctrl+C and stop the temporary containers when they are no longer needed. This local database is not the data source for Kubernetes.

## 6. Build and publish the Flask image

The Dockerfile uses a slim Python base image, installs the dependencies from `requirements.txt`, copies the application, documents port 5000 and launches Flask.

Build and inspect the image:

```bash
docker build -t flask-mongodb:1.0 .
docker images flask-mongodb
```

Optionally test the container locally with the temporary MongoDB container:

```bash
docker network create flask-network
docker network connect flask-network mongodb-local
docker run -d --name flask-local \
  --network flask-network \
  -p 127.0.0.1:5000:5000 \
  -e MONGODB_URI=mongodb://mongodb-local:27017/ \
  flask-mongodb:1.0
curl http://localhost:5000/
curl http://localhost:5000/data
```

If Flask is already running on port 5000 or the network/container exists, stop the earlier process or reuse the existing network before executing these commands.

### Push to Docker Hub

Replace the placeholder with the Docker Hub namespace used for the image:

```bash
DOCKERHUB_USER="YOUR_DOCKERHUB_USERNAME"
docker login
docker tag flask-mongodb:1.0 "${DOCKERHUB_USER}/flask-mongodb:1.0"
docker push "${DOCKERHUB_USER}/flask-mongodb:1.0"
```

The image was reported as pushed during the assignment. A reviewer can either build locally as above or pull the published image using its actual Docker Hub name and tag. For the latter workflow:

```bash
docker pull "${DOCKERHUB_USER}/flask-mongodb:1.0"
docker tag "${DOCKERHUB_USER}/flask-mongodb:1.0" flask-mongodb:1.0
```

If the repository is private, the reviewer needs authorized registry access.

## 7. Deploy to Minikube (Part 2)

Run all commands from the repository root, using the `default` namespace.

### 7.1 Start the cluster

```bash
minikube start --driver=docker --cpus=4 --memory=4096 --nodes=1
kubectl config use-context minikube
kubectl config set-context --current --namespace=default
minikube addons enable metrics-server
kubectl get nodes
kubectl get pods -n kube-system
```

Wait for the node to become Ready and Metrics Server to become available. Check metrics with `kubectl top nodes`.

Load the Flask image into Minikube:

```bash
minikube image load flask-mongodb:1.0
minikube image ls | grep flask-mongodb
```

The supplied Deployment uses `flask-mongodb:1.0` with `imagePullPolicy: IfNotPresent`, so a locally loaded image is sufficient. Alternatively, after creating the Deployment, change the container image to the actual published name using:

```bash
kubectl set image deployment/flask \
  flask="${DOCKERHUB_USER}/flask-mongodb:1.0"
kubectl rollout status deployment/flask
```

A registry-based deployment should also update the image reference in the manifest for subsequent deployments.

### 7.2 Generate database credentials

Generate the Secret once for a fresh instance. Do not regenerate it while reusing an initialized MongoDB data directory; preserve the original credentials or rotate database users explicitly.

```bash
(
  umask 077
  if [ -e k8s/secret.yaml ]; then
    echo "Existing secret.yaml retained"
  else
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
  chmod 600 k8s/secret.yaml
)
kubectl apply -f k8s/secret.yaml
```

Ensure that `k8s/secret.yaml` is excluded from Git. This command provides a reproducible way to create the Secret manifest without exposing real credentials in the repository.

Kubernetes Secrets keep credentials separate from application source code and permit controlled injection into containers. Their default base64 representation is not encryption. Production deployments need appropriate RBAC, encryption at rest, secret rotation and secure external secret management.

### 7.3 Deploy MongoDB

```bash
kubectl apply -f k8s/mongodb-pv.yaml
kubectl apply -f k8s/mongodb-pvc.yaml
kubectl apply -f k8s/mongodb-configmap.yaml
kubectl apply -f k8s/mongodb-service.yaml
kubectl apply -f k8s/mongodb-statefulset.yaml

kubectl get pv,pvc
kubectl rollout status statefulset/mongodb --timeout=180s
kubectl get pods -l app=mongodb
```

The PV and PVC should be Bound, and the MongoDB pod should be Ready.

The StatefulSet mounts persistent storage at `/data/db`. Its initialization script runs on a fresh data directory and creates a database-specific application user. The StatefulSet enables MongoDB authentication, uses the official image's administrator initialization variables and supplies the application user's credentials via the Secret.

### 7.4 Deploy Flask and autoscaling

```bash
kubectl apply -f k8s/flask-deployment.yaml
kubectl apply -f k8s/flask-service.yaml
kubectl rollout status deployment/flask --timeout=180s

kubectl apply -f k8s/flask-hpa.yaml

kubectl get deployments,statefulsets,pods,svc,pvc,hpa
kubectl top pods
```

Two Flask pods and one MongoDB pod are expected at idle, with up to five Flask replicas under load. CPU metrics can initially appear as unknown until Metrics Server collects data.

### 7.5 Access the API

For a convenient WSL-compatible access method:

```bash
kubectl port-forward service/flask 8080:5000
```

Keep the forwarding process open. From another terminal:

```bash
curl http://localhost:8080/
curl -X POST http://localhost:8080/data \
  -H 'Content-Type: application/json' \
  -d '{"name":"Satyam","environment":"Kubernetes"}'
curl http://localhost:8080/data
```

The NodePort Service also provides local access through:

```bash
minikube service flask --url
```

Use the returned URL; on Docker-based environments, the command may need to remain running. The Flask service listens internally on port 5000 and exposes node port 30080. MongoDB uses only internal Services on port 27017.

## 8. Kubernetes DNS and service discovery

Pod IP addresses can change when pods are recreated. A Service provides a stable endpoint that selects matching pods using labels, and Kubernetes maintains the corresponding endpoint information.

CoreDNS is the cluster DNS server. A normal Service receives a DNS record resolving to its ClusterIP. The fully qualified MongoDB Service name in the default namespace is normally:

```text
mongodb.default.svc.cluster.local
```

Flask and MongoDB are in the same namespace, so Flask can use the short name `mongodb`. The pod's DNS search domains expand the short name into the service domain. The connection uses:

```text
mongodb://flaskuser:<password>@mongodb:27017/flask_db?authSource=flask_db
```

This URI is injected as `MONGODB_URI` from `mongodb-secret`. PyMongo uses the user and password in the URI to authenticate to the `flask_db` database; there are no hardcoded credentials in the Flask source. The original URI-based connection interface supports this configuration without an authentication-specific code rewrite.

The headless Service `mongodb-headless` has no ClusterIP and provides DNS discovery of its underlying pod endpoints, including the stable StatefulSet identity `mongodb-0.mongodb-headless.default.svc.cluster.local`. Flask uses the normal ClusterIP Service instead for a stable client endpoint.

Verify DNS from inside the Flask deployment:

```bash
kubectl exec deployment/flask -- python -c \
  'import socket; print(socket.gethostbyname("mongodb"))'
kubectl get service mongodb
```

The resolved IP should equal the Service ClusterIP.

## 9. Storage and authentication

| Resource | Purpose |
|---|---|
| PV | Represents 2 GiB of declared storage capacity at a node-local path |
| PVC | Binds to the named PV and allows the StatefulSet to mount storage |
| StatefulSet | Maintains the MongoDB instance and stable pod identity |
| Secret | Supplies database credentials and connection URI |
| ConfigMap | Supplies a non-confidential user initialization script |

The explicit PV/PVC binding uses an empty storage class to avoid dynamic provisioning. The hostPath directory is `/data/faralpha-mongodb` on the Minikube node, not inside the Flask container. Its lifecycle is independent of MongoDB pod replacement. The Retain reclaim policy prevents automatic reclamation when the claim is released; manual recovery and cleanup may be required. A hostPath PV's capacity is descriptive and does not enforce a filesystem quota.

MongoDB uses separate administrator and application accounts. The Flask user receives only the readWrite role on flask_db. The administrator is not needed by the Flask application. The MongoDB ClusterIP and headless Services do not create an external database endpoint; Kubernetes networking policies would additionally be needed to restrict which workloads can connect.

## 10. Resource management

Both Flask and MongoDB containers use the requested sample values:

| Resource | Request | Limit |
|---|---:|---:|
| CPU | 200m (0.2 core) | 500m (0.5 core) |
| Memory | 250M (250 MB) | 500M (500 MB) |

Requests are used by the scheduler to allocate workloads based on available resources. CPU requests also influence proportional CPU allocation under contention. CPU limits can cause throttling; memory limits can cause a container to be terminated for exceeding its permitted memory usage.

The MongoDB StatefulSet limits the WiredTiger cache to 0.25 GB to help accommodate the specified memory limit. This local sample configuration is not sized for a production workload.

Flask uses HTTP readiness and liveness probes on the root endpoint. MongoDB uses a TCP readiness probe. These verify endpoint availability, not complete database functionality, which is tested separately through API operations.

## 11. Horizontal Pod Autoscaler

The HPA targets the Flask Deployment with:

- Minimum replicas: 2
- Maximum replicas: 5
- Average CPU utilization target: 70%
- API: autoscaling/v2

CPU utilization is measured relative to requests, not limits. With a 200m CPU request per pod, the target is approximately 140m average usage per pod.

A simplified calculation is:

```text
desiredReplicas = ceil(currentReplicas × currentUtilization / targetUtilization)
```

The result is bounded by the minimum and maximum replicas and influenced by tolerance, metric availability and stabilization policies. Metrics Server supplies CPU usage measurements. The HPA increases or decreases the Deployment replica count based on those measurements.

Inspect the HPA:

```bash
kubectl get hpa -w
kubectl top pods
```

## 12. Testing and evidence

The automated Bash suite in `tests/test.sh` checks Kubernetes readiness, root/POST/GET API operations, DNS resolution, unauthorized database access, persistent data after MongoDB pod recreation and Flask workload recovery. A unique marker identifies the inserted test record.

Run the regular suite and save its output:

```bash
mkdir -p evidence
chmod +x tests/test.sh
set -o pipefail
./tests/test.sh 2>&1 | tee evidence/test-results.txt
```

The suite intentionally inserts test records and deletes application pods to verify recovery. Use it only on the assignment cluster. It runs its API requests inside Kubernetes and does not require port forwarding.

The suite can also generate concurrent HTTP requests against the Flask Service. Ensure the previous load generator has stopped and the HPA has returned to two replicas before running:

```bash
./tests/test.sh --load 2>&1 | tee evidence/full-test-results.txt
```

If independently testing the HPA:

```bash
kubectl run load-generator --image=busybox:1.36 --restart=Never -- \
  /bin/sh -c 'for i in $(seq 1 10); do (while true; do wget -q -O /dev/null http://flask:5000/; done) & done; wait'
kubectl get hpa -w
```

Stop the load generator after observing scale-up:

```bash
kubectl delete pod load-generator
```

Monitor the HPA for scale-down. The default stabilization behavior means downscaling may take several minutes. The optional automated load test checks scale-up, not a full observed scale-down cycle.

### Observed autoscaling results

The following values were recorded from the actual `kubectl get hpa -w` output during the assignment. The time column is HPA resource age, not absolute test time.

| HPA age | CPU utilization / target | Replicas |
|---|---:|---:|
| 53s | 1% / 70% | 2 |
| 70s | 17% / 70% | 2 |
| 2m05s | 240% / 70% | 2 |
| 2m20s | 240% / 70% | 4 |
| 2m33s | 240% / 70% | 5 |
| 3m | 221% / 70% | 5 |

**Result:** Scale-up passed. The HPA increased Flask replicas from two to four and then to the configured maximum of five. Peak sampled utilization was 240% of CPU requests (approximately 480m CPU per pod on average for a 200m request). The workload remained constrained by the five-replica maximum.

### Remaining verification record

The expected results below are not assertions of observed success; attach the generated test log and update the status using the actual run.

| Scenario | Expected result | Recorded status |
|---|---|---|
| Cluster startup | Minikube node Ready | Observed |
| HPA scale-up | Two to five replicas under load | Passed |
| Root and data endpoints | Correct HTTP response and stored record | See test log after execution |
| DNS | MongoDB name resolves to ClusterIP | See test log after execution |
| Authentication | Unauthenticated read rejected | See test log after execution |
| Database persistence | Unique test record survives pod replacement | See test log after execution |
| Flask recovery | Deployment recovers after pod deletion | See test log after execution |
| HPA scale-down | Returns to two after sustained low load | Not yet recorded |

No additional test failures are asserted without a recorded output. During startup, Metrics Server may take time to begin reporting metrics, and HPA does not scale instantaneously. These are normal operational considerations, not evidence of unsuccessful tests.

## 13. Design choices and alternatives

| Design choice | Rationale and alternatives |
|---|---|
| Minikube with Docker driver | Reproducible lightweight local cluster; avoids cloud and multi-node setup for this assignment. Docker Desktop Kubernetes or kind would also work. |
| Flask Deployment | The stateless API can be replicated and replaced. A StatefulSet would add unnecessary stable identity. |
| MongoDB StatefulSet | Provides stable identity for the database. A single-instance database Deployment with a PVC can also retain data, but StatefulSet is appropriate for the assignment. |
| ClusterIP for MongoDB | Stable internal connectivity; a NodePort or LoadBalancer would create unnecessary external database access. |
| NodePort for Flask | Simple local exposure without requiring an Ingress controller or cloud load balancer. Port forwarding is convenient for WSL testing. |
| Static PV and PVC | Explicitly demonstrates both storage resources; dynamic provisioning is a useful alternative for larger environments. |
| Secret and ConfigMap | Separate credentials from non-sensitive configuration and source code. |
| Database-specific application user | Limits Flask permissions to the required database rather than using administrator credentials. |
| HPA rather than manual scaling | Automatically adjusts replica count to CPU demand. |
| Versioned images | Avoids unintentional dependency/image changes caused by using the latest tag. |
| Readiness and liveness probes | Helps avoid routing requests to unready Flask pods and enables recovery from an unresponsive server. |

## 14. Troubleshooting

```bash
kubectl get pods
kubectl describe pod mongodb-0
kubectl logs mongodb-0
kubectl logs deployment/flask
kubectl describe hpa flask-hpa
kubectl get events --sort-by=.metadata.creationTimestamp
```

- **ImagePullBackOff:** Verify the exact image tag and run `minikube image load flask-mongodb:1.0`, or use a reachable published registry image.
- **PVC Pending:** Verify the PV name, access mode, requested capacity and empty storage class.
- **Authentication failure:** Verify the application user, authentication database and original Secret. Database initialization scripts only run when the data directory is fresh.
- **HPA unknown:** Verify Metrics Server readiness, resource requests and `kubectl top pods`.
- **No scale-up:** Increase controlled HTTP concurrency and allow time for metric collection; the root endpoint is inexpensive to execute.
- **Local access failure:** Try port forwarding and ensure the chosen port is unused.

## 15. Cleanup and limitations

Stop any running load generators and local port-forward processes. To remove workloads while keeping the PV/PVC and original credential file:

```bash
kubectl delete -f k8s/flask-hpa.yaml
kubectl delete -f k8s/flask-deployment.yaml
kubectl delete -f k8s/flask-service.yaml
kubectl delete -f k8s/mongodb-statefulset.yaml
kubectl delete -f k8s/mongodb-service.yaml
kubectl delete -f k8s/mongodb-configmap.yaml
```

Retain the original Secret and PVC for a later redeployment. Do not remove data or regenerate credentials inadvertently. `minikube stop` stops the cluster; deleting the Minikube VM/container may destroy node-local database files, so back up data before deleting the cluster.

This is an educational single-node deployment, not a production high-availability system. MongoDB uses one instance and node-local storage; no database replication, backup policy, TLS or network policy has been configured. The Flask development server is appropriate for demonstrating this assignment but a production WSGI server should be used for a real service. Resource limits and autoscaling thresholds are the assignment's sample settings rather than production measurements.

## 16. References

- [Kubernetes Deployments](https://kubernetes.io/docs/concepts/workloads/controllers/deployment/)
- [Kubernetes StatefulSets](https://kubernetes.io/docs/concepts/workloads/controllers/statefulset/)
- [Services](https://kubernetes.io/docs/concepts/services-networking/service/)
- [DNS for Services and Pods](https://kubernetes.io/docs/concepts/services-networking/dns-pod-service/)
- [Persistent Volumes](https://kubernetes.io/docs/concepts/storage/persistent-volumes/)
- [Secrets](https://kubernetes.io/docs/concepts/configuration/secret/)
- [Resource Management](https://kubernetes.io/docs/concepts/configuration/manage-resources-containers/)
- [Horizontal Pod Autoscaling](https://kubernetes.io/docs/concepts/workloads/autoscaling/horizontal-pod-autoscale/)
- [Official MongoDB container image](https://hub.docker.com/_/mongo)
