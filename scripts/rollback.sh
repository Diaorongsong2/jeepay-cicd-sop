#!/usr/bin/env bash
# 批量回滚到上一版本
set -uo pipefail

NS="${NAMESPACE:-jeepay}"
TARGETS="${*:-manager merchant payment}"

for m in $TARGETS; do
  echo ">>> 回滚 deploy/$m"
  kubectl -n "$NS" rollout undo "deploy/$m" || echo "  回滚失败: $m"
  kubectl -n "$NS" rollout status "deploy/$m" --timeout=180s || true
done

kubectl -n "$NS" get pods
