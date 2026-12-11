#!/bin/bash
# 应用层高可用：多副本 + 跨节点打散 + 中断预算 + 自动扩缩
set -e
NS=jeepay

for app in manager merchant payment ui-manager ui-merchant ui-payment; do
  echo "--- $app: 2 副本 + 跨节点打散 ---"
  kubectl -n $NS patch deploy $app --type merge -p "{
    \"spec\": {
      \"replicas\": 2,
      \"template\": {
        \"spec\": {
          \"topologySpreadConstraints\": [
            {
              \"maxSkew\": 1,
              \"topologyKey\": \"kubernetes.io/hostname\",
              \"whenUnsatisfiable\": \"ScheduleAnyway\",
              \"labelSelector\": {\"matchLabels\": {\"app\": \"$app\"}}
            }
          ]
        }
      }
    }
  }"
done

cat <<'YAML' | kubectl apply -f -
apiVersion: policy/v1
kind: PodDisruptionBudget
metadata:
  name: manager-pdb
  namespace: jeepay
spec:
  minAvailable: 1
  selector:
    matchLabels: {app: manager}
---
apiVersion: policy/v1
kind: PodDisruptionBudget
metadata:
  name: merchant-pdb
  namespace: jeepay
spec:
  minAvailable: 1
  selector:
    matchLabels: {app: merchant}
---
apiVersion: policy/v1
kind: PodDisruptionBudget
metadata:
  name: payment-pdb
  namespace: jeepay
spec:
  minAvailable: 1
  selector:
    matchLabels: {app: payment}
---
apiVersion: autoscaling/v2
kind: HorizontalPodAutoscaler
metadata:
  name: payment-hpa
  namespace: jeepay
spec:
  scaleTargetRef:
    apiVersion: apps/v1
    kind: Deployment
    name: payment
  minReplicas: 2
  maxReplicas: 4
  metrics:
    - type: Resource
      resource:
        name: cpu
        target:
          type: Utilization
          averageUtilization: 70
---
apiVersion: autoscaling/v2
kind: HorizontalPodAutoscaler
metadata:
  name: manager-hpa
  namespace: jeepay
spec:
  scaleTargetRef:
    apiVersion: apps/v1
    kind: Deployment
    name: manager
  minReplicas: 2
  maxReplicas: 3
  metrics:
    - type: Resource
      resource:
        name: cpu
        target:
          type: Utilization
          averageUtilization: 70
YAML

echo "--- 等待副本就绪 ---"
kubectl -n $NS rollout status deploy/manager --timeout=240s
kubectl -n $NS rollout status deploy/merchant --timeout=240s
kubectl -n $NS rollout status deploy/payment --timeout=240s
kubectl -n $NS get pods -o wide
