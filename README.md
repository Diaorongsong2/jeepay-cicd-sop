# Jeepay 聚合支付平台 · 全流程部署与 CI/CD

> GitHub：https://github.com/Diaorongsong2/jeepay-cicd-sop
> Gitee：https://gitee.com/moshen_moshen/jeepay-cicd-sop

```bash
# 克隆（两个平台内容一致，任选其一）
git clone https://github.com/Diaorongsong2/jeepay-cicd-sop.git
git clone https://gitee.com/moshen_moshen/jeepay-cicd-sop.git
```

一套可直接落地的 jeepay（3.2.0）部署方案，覆盖 **Docker Compose 单机部署** 与 **Kubernetes 集群部署** 两条路线，配套 Jenkins / GitLab CI 流水线。

所有命令都在 Rocky Linux 9.4 + K8s 1.32.13 的实机上跑通过，文中每个报错都能在第 11 章找到原文和处理办法。

## 项目结构

```
.
├── docs/
│   └── Jeepay-CICD-SOP.md      # 主文档：2500 行 12 章完整操作日志（架构 → 环境初始化 → 组件部署 → 本地验证 → GitLab → Jenkins → Docker/K8s 双部署 → 高可用 → 可观测性 → 混沌工程 → 运维规范 → 排障手册）
├── ci/
│   └── Jenkinsfile             # 构建/扫描/推送/部署/冒烟/自动回滚
├── .gitlab-ci.yml              # 与 Jenkinsfile 等价的 GitLab CI 版本
├── docker/
│   └── Dockerfile.hardened     # 非 root 运行的生产加固镜像示例
├── images/                     # 文档截图（运营平台、Grafana、Prometheus）
├── scripts/
│   ├── build-images.sh         # 统一镜像构建入口
│   ├── push-images.sh          # 推送 Harbor
│   ├── deploy-k8s.sh           # set image + 等待滚动
│   ├── rollback.sh             # 批量回滚
│   └── load-images-to-nodes.sh # 无仓库时 docker save | ssh docker load
└── k8s/
    ├── 00-namespace.yaml
    ├── 01-secret.example.yaml  # 密钥模板（真实值不提交，见 .gitignore）
    ├── 02-local-path.yaml      # 存储插件 + 默认 StorageClass
    ├── 03-mysql.yaml           # StatefulSet + PVC + init.sql 自动导入
    ├── 04-redis.yaml
    ├── 05-rocketmq.yaml        # namesrv + broker + broker.conf
    ├── 06-apps.yaml            # 三个后端 Deployment（含安全上下文）
    ├── 07-ui.yaml              # 三个前端 + NodePort
    ├── 08-deploy.sh            # 生成 ConfigMap 并按序 apply
    ├── 09-images.sh            # 镜像分发到节点
    ├── 14-ha.sh                # 多副本 + PDB + HPA
    ├── 15-production.yaml      # 资源配额 / LimitRange / 网络策略 / 优先级
    ├── 16-ingress.yaml         # Ingress + TLS（生产入口）
    ├── 17-backup-cronjob.yaml  # MySQL 每日备份，保留 7 天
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

访问：运营平台 `:9227`、商户系统 `:9228`、收银台 `:9226`。默认账号 `jeepay`，初始口令见官方文档——**部署后第一件事就是改掉它**。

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
Grafana `:30300`（账号密码由 Secret 注入，首次登录必须修改）、Prometheus `:30090`。

## 生产环境加固

仓库按生产标准组织，不是 demo：密钥不入库、资源有配额、网络有策略、数据有备份、镜像有扫描门禁。

| 项 | 落地文件 | 说明 |
| --- | --- | --- |
| 密钥管理 | `k8s/01-secret.example.yaml` | 真实密码用 `kubectl create secret` 生成，`01-secret.yaml` 已被 gitignore |
| 资源配额 | `k8s/15-production.yaml` | ResourceQuota + LimitRange + PriorityClass |
| 网络策略 | `k8s/15-production.yaml` | 默认拒绝，逐条放行 DNS / 中间件 / 后端 / 前端 |
| 容器安全 | `k8s/06-apps.yaml`、`07-ui.yaml` | 禁止提权、drop ALL capabilities、seccomp、不挂 SA token |
| 非 root 运行 | `docker/Dockerfile.hardened` | UID 10001 构建，配合 `runAsNonRoot: true` |
| 入口与 TLS | `k8s/16-ingress.yaml` | Ingress + 强制 HTTPS，替代 NodePort |
| 数据备份 | `k8s/17-backup-cronjob.yaml` | 每日 03:00 全量备份，保留 7 天 |
| 镜像扫描 | `ci/Jenkinsfile` | Trivy 扫 HIGH/CRITICAL，`--exit-code 1` 阻断发布 |

详细清单与上线 Checklist 见主文档第 12 章。

## 三个容易被忽略的前提

1. **JDK 必须是 17。** jeepay master 分支已升级到 Spring Boot 3.3.7，pom 里 `<java.version>17</java.version>`，用 JDK 8 编译会报 `类文件具有错误的版本 61.0, 应为 52.0`。
2. **上游 Dockerfile 的基础镜像是 arm64。** `swr.cn-south-1.myhuaweicloud.com/jeepay/eclipse-temurin:17-jre` 和 `mysql:8` 都是，x86 机器直接构建会报 `exec format error`。构建时显式传 `--build-arg BASE_IMAGE=eclipse-temurin:17-jre`，MySQL 用官方 `mysql:8`。
3. **K8s 的 NodePort 别用 127.0.0.1 测。** kube-proxy 是 ipvs 模式，VIP 只绑节点真实 IP。

详细步骤、参数含义、报错原文见 [docs/Jeepay-CICD-SOP.md](docs/Jeepay-CICD-SOP.md)。

## 文档目录

| 章节 | 内容 |
| --- | --- |
| 1 | 部署架构与环境规划（节点表 / 技术栈 / 端口 / 流程） |
| 2 | 前置环境初始化（防火墙 SELinux 时间 / Docker / swap 内核参数 / 磁盘） |
| 3 | 核心组件部署（Docker Agent / GitLab / Jenkins / Harbor / K8s 验证） |
| 4 | 本地 jeepay 代码验证（JDK17 Maven Node MySQL Redis MQ / 编译 / 功能验证） |
| 5 | GitLab 代码托管与分支管理（分支规范 / 保护分支 / Webhook） |
| 6 | Jenkins CI/CD 流水线（插件 / 工具 / 凭据 / Agent / Jenkinsfile 全文 / 运行验证） |
| 7 | 容器化部署（Docker Compose 单机 + K8s 中间件与业务服务） |
| 8 | 效果展示（访问入口 / 资源现状 / 功能清单 / 表结构） |
| 9 | 生产级高可用（副本打散 / PDB / HPA / 优雅停机 / MySQL 主从 / Redis 哨兵 / DLedger / VIP） |
| 10 | 全链路可观测性（三层指标 / 日志方案 / 三级告警 / Prometheus+Grafana 接入） |
| 11 | 混沌工程与故障演练（8 个场景 / 标准化流程 / 验收标准） |
| 12 | 生产运维管理规范（变更 / 容量 / 灾备 / 安全加固 / 排障手册） |
