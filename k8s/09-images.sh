#!/bin/bash
# 把镜像分发到各节点（集群用 cri-dockerd，节点上 docker load 即可）
IMGS="mysql:8 \
swr.cn-south-1.myhuaweicloud.com/jeepay/redis:6.2.14 \
swr.cn-south-1.myhuaweicloud.com/jeepay/rocketmq:5.3.1 \
rancher/local-path-provisioner:v0.0.30 \
jeepay-manager:3.2.0 jeepay-merchant:3.2.0 jeepay-payment:3.2.0 \
jeepay-ui-manager:latest jeepay-ui-merchant:latest jeepay-ui-cashier:latest"
NODES="192.168.44.26 192.168.44.27"
for img in $IMGS; do
  docker image inspect "$img" >/dev/null 2>&1 || { echo "本地缺失: $img"; continue; }
  for n in $NODES; do
    docker save "$img" | ssh -o StrictHostKeyChecking=no root@$n docker load >/dev/null 2>&1 \
      && echo "  $img -> $n" || echo "  FAIL $img -> $n"
  done
done
echo "分发完成"
