# Jeepay 聚合支付平台 · 全流程部署与 CI/CD

一套可直接落地的 jeepay（3.2.0）部署方案，覆盖 **Docker Compose 单机部署** 与 **Kubernetes 集群部署** 两条路线，配套 Jenkins / GitLab CI 流水线。

所有命令都在 Rocky Linux 9.4 + K8s 1.32.13 的实机上跑通过，文中每个报错都能在第 11 章找到原文和处理办法。

## 项目结构

```
.
├── docs/
│   └── Jeepay-CICD-SOP.md      # 主文档：架构规划 → 环境初始化 → CI/CD → 双路线部署 → 排障
├── ci/
│   └── Jenkinsfile             # 声明式流水线（构建/推送/部署/冒烟/自动回滚）
├── .gitlab-ci.yml              # 与 Jenkinsfile 等价的 GitLab CI 版本
├── scripts/
│   ├── build-images.sh         # 统一镜像构建入口
│   ├── push-images.sh          # 推送 Harbor
│   ├── deploy-k8s.sh           # set image + 等待滚动
│   ├── rollback.sh             # 批量回滚
│   └── load-images-to-nodes.sh # 无仓库时 docker save | ssh docker load
└── k8s/
    ├── 00-namespace.yaml
    ├── 01-secret.yaml
    ├── 02-local-path.yaml      # 存储插件 + 默认 StorageClass
    ├── 03-mysql.yaml           # StatefulSet + PVC + init.sql 自动导入
    ├── 04-redis.yaml
    ├── 05-rocketmq.yaml        # namesrv + broker + broker.conf
    ├── 06-apps.yaml            # 三个后端 Deployment
    ├── 07-ui.yaml              # 三个前端 + NodePort
    ├── 08-deploy.sh            # 生成 ConfigMap 并按序 apply
    ├── 09-images.sh            # 镜像分发到节点
    ├── 14-ha.sh                # 多副本 + PDB + HPA
    └── monitoring/             # metrics-server / Prometheus / Grafana
```

## 快速开始

### 一、Docker Compose

```bash
# 1. 编译（必须 JDK 17）
mvn clean install -DskipTests -Dmaven.test.skip=true

# 2. 构建 6 个镜像（BASE_IMAGE 显式指定，避开上游 arm64 基础镜像）
bash scripts/build-images.sh latest

# 3. 起服务
cd docker && docker compose up -d && docker compose ps
```

访问：运营平台 `:9227`、商户系统 `:9228`、收银台 `:9226`，账号 `jeepay` / `jeepay123`。

### 二、Kubernetes

```bash
kubectl apply -f k8s/00-namespace.yaml -f k8s/01-secret.yaml
kubectl apply -f k8s/02-local-path.yaml
kubectl apply -f k8s/03-mysql.yaml -f k8s/04-redis.yaml -f k8s/05-rocketmq.yaml

bash k8s/09-images.sh        # 无私有仓库时把镜像灌进节点
bash k8s/08-deploy.sh        # 应用配置与业务编排
bash k8s/14-ha.sh            # 双副本 + PDB + HPA

# 监控
kubectl apply -f k8s/monitoring/
```

访问：`http://<节点IP>:30227`（运营）、`:30228`（商户）、`:30226`（收银台）；
Grafana `:30300`（admin / jeepay123）、Prometheus `:30090`。

## 三个容易被忽略的前提

1. **JDK 必须是 17。** jeepay master 分支已升级到 Spring Boot 3.3.7，pom 里 `<java.version>17</java.version>`，用 JDK 8 编译会报 `类文件具有错误的版本 61.0, 应为 52.0`。
2. **上游 Dockerfile 的基础镜像是 arm64。** `swr.cn-south-1.myhuaweicloud.com/jeepay/eclipse-temurin:17-jre` 和 `mysql:8` 都是，x86 机器直接构建会报 `exec format error`。构建时显式传 `--build-arg BASE_IMAGE=eclipse-temurin:17-jre`，MySQL 用官方 `mysql:8`。
3. **K8s 的 NodePort 别用 127.0.0.1 测。** kube-proxy 是 ipvs 模式，VIP 只绑节点真实 IP。

详细步骤、参数含义、报错原文见 [docs/Jeepay-CICD-SOP.md](docs/Jeepay-CICD-SOP.md)。
