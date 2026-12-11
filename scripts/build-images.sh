#!/usr/bin/env bash
# 统一镜像构建入口：Jenkins / GitLab CI / 本地手工 共用
set -euo pipefail

TAG="${1:-latest}"
REGISTRY="${REGISTRY:-jeepay}"
BASE_IMAGE="eclipse-temurin:17-jre"
LIST="manager merchant payment"
UI_LIST="manager merchant cashier"

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"

echo ">>> 构建后端镜像 (tag=$TAG)"
for m in $LIST; do
  # 必须显式传 BASE_IMAGE，上游 Dockerfile 默认值指向 arm64 镜像
  docker build --build-arg BASE_IMAGE="$BASE_IMAGE" \
    -t "$REGISTRY/jeepay-$m:$TAG" -t "$REGISTRY/jeepay-$m:latest" "./jeepay-$m"
done

echo ">>> 构建前端镜像 (tag=$TAG)"
for p in $UI_LIST; do
  docker build --build-arg PLATFORM="$p" \
    -t "$REGISTRY/jeepay-ui-$p:$TAG" -t "$REGISTRY/jeepay-ui-$p:latest" ../jeepay-ui
done

echo ">>> 完成"
docker images | grep -E "jeepay-(manager|merchant|payment|ui)" | head -12
