#!/usr/bin/env bash

set -euo pipefail

MARKER="test-$(date +%s)"

echo "========================================"
echo " Flask-MongoDB Kubernetes Test Suite"
echo "========================================"

# Test 1: Check Kubernetes resources
echo -e "\n[TEST 1] Kubernetes resources"

kubectl get deployments,statefulsets,pods,svc,pvc,hpa

kubectl rollout status deployment/flask --timeout=120s
kubectl rollout status statefulset/mongodb --timeout=120s

echo "[PASS] Application workloads are ready"


# Helper function for API testing inside the cluster
test_api() {
    kubectl exec -i deployment/flask -- python - "$MARKER" "$1" <<'PY'
import urllib.request
import json
import sys

marker = sys.argv[1]
mode = sys.argv[2]
base_url = "http://flask:5000"

if mode == "insert":
    with urllib.request.urlopen(base_url, timeout=10) as response:
        assert response.status == 200
        assert "Welcome to the Flask app" in response.read().decode()

    payload = json.dumps({
        "test_id": marker,
        "test": "kubernetes-integration"
    }).encode()

    request = urllib.request.Request(
        base_url + "/data",
        data=payload,
        headers={"Content-Type": "application/json"},
        method="POST"
    )

    with urllib.request.urlopen(request, timeout=15) as response:
        assert response.status == 201
        print("Data inserted:", marker)

with urllib.request.urlopen(base_url + "/data", timeout=15) as response:
    assert response.status == 200
    records = json.loads(response.read())

assert any(record.get("test_id") == marker for record in records), \
    "Test record not found"

print("Test record retrieved:", marker)
PY
}


# Test 2: API operations
echo -e "\n[TEST 2] Flask API operations"

test_api insert

echo "[PASS] GET /, POST /data and GET /data"


# Test 3: DNS resolution
echo -e "\n[TEST 3] Kubernetes DNS resolution"

DNS_IP=$(kubectl exec deployment/flask -- python -c \
    'import socket; print(socket.gethostbyname("mongodb"))')

SERVICE_IP=$(kubectl get service mongodb \
    -o jsonpath='{.spec.clusterIP}')

echo "Resolved IP: $DNS_IP"
echo "Service IP:  $SERVICE_IP"

if [[ "$DNS_IP" == "$SERVICE_IP" ]]; then
    echo "[PASS] MongoDB DNS resolution"
else
    echo "[FAIL] DNS addresses do not match"
    exit 1
fi


# Test 4: MongoDB authentication
echo -e "\n[TEST 4] MongoDB authentication"

if OUTPUT=$(kubectl exec mongodb-0 -- mongosh \
    --host mongodb flask_db --quiet \
    --eval 'db.data.findOne()' 2>&1); then

    echo "[FAIL] Unauthenticated query succeeded"
    exit 1

else
    echo "$OUTPUT"

    if echo "$OUTPUT" | grep -Eqi \
        'requires authentication|unauthorized|not authorized'; then

        echo "[PASS] Unauthenticated access denied"

    else
        echo "[FAIL] Unexpected database error"
        exit 1
    fi
fi


# Test 5: Database persistence
echo -e "\n[TEST 5] MongoDB data persistence"

echo "Deleting MongoDB pod..."

kubectl delete pod mongodb-0

kubectl wait --for=create pod/mongodb-0 --timeout=120s

kubectl wait --for=condition=Ready \
    pod/mongodb-0 --timeout=180s

echo "MongoDB pod recreated"

PERSISTED=false

for attempt in $(seq 1 12); do
    if test_api retrieve; then
        PERSISTED=true
        break
    fi

    echo "Waiting for database connectivity..."
    sleep 5
done

if [[ "$PERSISTED" != "true" ]]; then
    echo "[FAIL] Persistence test failed"
    exit 1
fi

echo "[PASS] Data survived MongoDB pod restart"


# Test 6: Flask self-healing
echo -e "\n[TEST 6] Flask pod self-healing"

POD=$(kubectl get pods -l app=flask \
    -o jsonpath='{.items[0].metadata.name}')

echo "Deleting pod: $POD"

kubectl delete pod "$POD"

sleep 5

kubectl rollout status deployment/flask --timeout=180s

kubectl get pods -l app=flask

test_api retrieve

echo "[PASS] Flask workload recovered"


# Optional Test 7: Horizontal Pod Autoscaling
if [[ "${1:-}" == "--load" ]]; then

    echo -e "\n[TEST 7] Horizontal Pod Autoscaling"

    INITIAL=$(kubectl get deployment flask \
        -o jsonpath='{.spec.replicas}')

    if [[ "$INITIAL" != "2" ]]; then
        echo "Wait until Flask returns to 2 replicas."
        echo "Current desired replicas: $INITIAL"
        exit 1
    fi

    GENERATOR="load-generator-test-$$"

    trap 'kubectl delete pod "$GENERATOR" \
        --ignore-not-found --wait=false' EXIT

    kubectl run "$GENERATOR" \
        --image=busybox:1.36 \
        --restart=Never \
        -- /bin/sh -c '
        for i in $(seq 1 10); do
            (
                while true; do
                    wget -q -O /dev/null http://flask:5000/
                done
            ) &
        done
        wait
        '

    echo "Generating concurrent HTTP requests..."

    SCALED=false

    for attempt in $(seq 1 24); do
        kubectl get hpa flask-hpa

        REPLICAS=$(kubectl get deployment flask \
            -o jsonpath='{.spec.replicas}')

        if [[ "$REPLICAS" -gt 2 && "$REPLICAS" -le 5 ]]; then
            SCALED=true
            echo "[PASS] Scaled from 2 to $REPLICAS replicas"
        fi

        if [[ "$REPLICAS" -eq 5 ]]; then
            break
        fi

        sleep 10
    done

    if [[ "$SCALED" != "true" ]]; then
        echo "[FAIL] Scaling not observed within test duration"
        exit 1
    fi

else
    echo -e "\n[SKIP] Load test. Run with --load to enable."
fi

echo -e "\n========================================"
echo " All executed tests passed"
echo "========================================"