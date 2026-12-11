#!/usr/bin/env bash
# 推送镜像到 Harbor
set -euo pipefail

TAG="${1:-latest}"
REGISTRY="${REGISTRY:-192.168.44.30/jeepay}"
HARBOR_HOST="${REGISTRY%%/*}"

if [ -n "${HARBOR_USER:-}" ] && [ -n "${HARBOR_PASSWORD:-}" ]; then
  echo "$HARBOR_PASSWORD" | docker login "$HARBOR_HOST" -u "$HARBOR_USER" --password-stdin
fi

for name in jeepay-manager jeepay-merchant jeepay-payment \
            jeepay-ui-manager jeepay-ui-merchant jeepay-ui-cashier; do
  docker tag "$REGISTRY/$name:$TAG" "$REGISTRY/$name:latest" 2>/dev/null || true
  docker push "$REGISTRY/$name:$TAG"
  docker push "$REGISTRY/$name:latest"
  echo "  推送完成: $REGISTRY/$name:$TAG"
done
