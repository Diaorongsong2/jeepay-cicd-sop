#!/bin/bash
set -e
cd /root/build/jeepay
echo "--- ConfigMap: SQL 与业务配置 ---"
kubectl -n jeepay create configmap jeepay-sql \
  --from-file=init.sql=docs/sql/init.sql \
  --from-file=patch.sql=docs/sql/patch.sql \
  --dry-run=client -o yaml | kubectl apply -f -
for s in manager merchant payment; do
  kubectl -n jeepay create configmap ${s}-conf \
    --from-file=application.yml=conf/${s}/application.yml \
    --dry-run=client -o yaml | kubectl apply -f -
done
cd k8s
echo "--- apply 编排 ---"
kubectl apply -f 01-secret.yaml -f 03-mysql.yaml -f 04-redis.yaml -f 05-rocketmq.yaml -f 06-apps.yaml -f 07-ui.yaml
echo "--- 等待 ---"
sleep 10
kubectl -n jeepay get pods -o wide
