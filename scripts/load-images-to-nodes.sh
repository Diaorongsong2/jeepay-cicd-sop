#!/usr/bin/env bash
# 没有私有仓库时，把镜像直接灌进各节点（集群运行时为 cri-dockerd 时有效）
set -euo pipefail

TAG="${1:-latest}"
NODES="${NODES:-192.168.44.26 192.168.44.27}"

IMGS="mysql:8
swr.cn-south-1.myhuaweicloud.com/jeepay/redis:6.2.14
swr.cn-south-1.myhuaweicloud.com/jeepay/rocketmq:5.3.1
jeepay-manager:$TAG
jeepay-merchant:$TAG
jeepay-payment:$TAG
jeepay-ui-manager:$TAG
jeepay-ui-merchant:$TAG
jeepay-ui-cashier:$TAG"

for img in $IMGS; do
  docker image inspect "$img" >/dev/null 2>&1 || { echo "跳过（本地不存在）: $img"; continue; }
  for n in $NODES; do
    docker save "$img" | ssh -o StrictHostKeyChecking=no "root@$n" docker load >/dev/null
    echo "  $img -> $n"
  done
done

echo ">>> 分发完成"
