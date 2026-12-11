#!/usr/bin/env bash
# 更新 K8s 中的镜像版本并等待滚动完成
set -euo pipefail

TAG="${TAG:?请指定 TAG，例如 TAG=v1.0.0 bash scripts/deploy-k8s.sh}"
REGISTRY="${REGISTRY:-192.168.44.30/jeepay}"
NS="${NAMESPACE:-jeepay}"

for m in manager merchant payment; do
  kubectl -n "$NS" set image "deploy/$m" "$m=$REGISTRY/jeepay-$m:$TAG"
done
for p in manager merchant cashier; do
  kubectl -n "$NS" set image "deploy/ui-$p" "$p=$REGISTRY/jeepay-ui-$p:$TAG"
done

for m in manager merchant payment; do
  kubectl -n "$NS" rollout status "deploy/$m" --timeout=240s
done

kubectl -n "$NS" get pods -o wide
