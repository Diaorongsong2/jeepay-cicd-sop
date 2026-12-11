# Jeepay 聚合支付平台 全流程部署与 CI/CD 操作手册

**文档版本**：V1.0

**记录人**：刁荣松

**核心项目**：jeepay（聚合支付系统，3.2.0，Spring Boot 3.3.7）

**部署目标**：本地验证 → GitLab 托管 → Jenkins 自动化构建 → Harbor 镜像存储 → K8s 容器化上线，同时保留 Docker Compose 单机部署路径，两条路线共用同一套镜像与配置

**部署环境**：应用构建机与 K8s 节点均为 Rocky Linux 9.4 x86_64

**项目说明**：jeepay 是一款开源的聚合支付平台，由三个后端服务（运营平台 manager、商户系统 merchant、支付网关 payment）、三个 Vue3 前端 SPA 与三个中间件（MySQL、Redis、RocketMQ）组成，共 10 个工作负载。后端为多模块 Maven 工程，前端在独立仓库中维护，构建链路长、依赖多，是检验 CI/CD 设计是否合理的合适样本。

**文档定位**：面向生产落地的一体化操作手册，覆盖环境初始化、源码编译、镜像构建、CI/CD 流水线、Docker Compose 与 Kubernetes 双路线部署、高可用与可观测性、以及生产加固清单。文中每条命令均在实机执行验证，报错原文与排查过程见第 11 章，上线前自检项见第 12.11 节。

[TOC]

---

# **1. 部署架构与环境规划**

## **1.1 节点架构表**

说明：所有节点需提前完成系统初始化（关闭防火墙、SELinux、时间同步），确保处于同一网段且能互 ping。本节地址为实验环境实际使用的地址，生产环境按需替换。

| 节点 IP | 节点角色 | 部署组件 | 核心作用 | 硬件配置 |
| --- | --- | --- | --- | --- |
| 192.168.44.25 | K8s Master | kube-apiserver、etcd、kubelet、cri-dockerd | 集群控制面，同时承接部分业务 Pod | 4C 8G / 62G |
| 192.168.44.26 | K8s Node1 | kubelet、kube-proxy、cri-dockerd | 工作节点，承载 jeepay 业务 | 4C 4G / 60G |
| 192.168.44.27 | K8s Node2 | kubelet、kube-proxy、cri-dockerd | 工作节点，承载有状态服务 | 2C 4G / 60G |
| 192.168.44.10 | Docker Agent | Docker、Maven、JDK17、Node.js、Git | 配合 Jenkins 执行后端/前端构建与镜像打包 | 2C 4G / 40G |
| 192.168.44.23 | Jenkins | Jenkins 2.426.3、Docker | CI/CD 流水线调度、镜像推送 | 2C 4G / 40G |
| 192.168.44.24 | GitLab | GitLab 16.0.0 | 代码托管、分支管理、Webhook 触发 | 2C 4G / 40G |
| 192.168.44.30 | Harbor | Harbor 2.8.3、Docker-Compose | 私有镜像仓库，存放 jeepay 全部镜像 | 2C 4G / 40G |

> 实验环境的 3 个 K8s 节点跑在单台 16G 物理机的 VMware 里，因此 Master 的 `control-plane:NoSchedule` 污点被移除，让控制面也承接业务（见 9.1）。生产环境请保持污点，并保证至少 3 个 worker。

## **1.2 技术栈清单**

| 技术/组件 | 版本 | 核心用途 |
| --- | --- | --- |
| JDK | **17**（必须） | jeepay 3.2.0 基于 Spring Boot 3.3.7，pom 中 `release=17`，JDK 8 无法编译 |
| Maven | 3.9.16 | 多模块工程依赖管理与打包 |
| Node.js | 20 | jeepay-ui 三个 SPA 的构建环境 |
| MySQL | 8.0 | jeepaydb 业务库，共 23 张表 |
| Redis | 6.2.14 | 缓存、分布式锁 |
| RocketMQ | 5.3.1 | 支付回调、异步通知的消息队列（namesrv + broker） |
| Docker | 29.x | 镜像构建、Docker Compose 部署 |
| cri-dockerd | 0.3.x | K8s 通过 Docker 运行时拉取本地镜像 |
| Kubernetes | 1.32.13 | 容器编排，ipvs 模式 |
| Jenkins | 2.426.3 | 自动化流水线 |
| GitLab | 16.0.0 | 代码托管 |
| Harbor | 2.8.3 | 私有镜像仓库 |
| Prometheus + Grafana | 2.54.1 / 11.2.0 | 指标采集与看板 |

## **1.3 服务与端口规划**

| 服务 | 容器端口 | Docker Compose 映射 | K8s 暴露方式 |
| --- | --- | --- | --- |
| jeepay-payment（支付网关） | 9216 | 9216 | ClusterIP + NodePort(前端入口) |
| jeepay-manager（运营平台后端） | 9217 | 9217 | ClusterIP |
| jeepay-merchant（商户系统后端） | 9218 | 9218 | ClusterIP |
| jeepay-ui-payment（收银台） | 80 | 9226 | NodePort 30226 |
| jeepay-ui-manager（运营平台前端） | 80 | 9227 | NodePort 30227 |
| jeepay-ui-merchant（商户系统前端） | 80 | 9228 | NodePort 30228 |
| MySQL | 3306 | 13306 | ClusterIP |
| Redis | 6379 | 6380 | ClusterIP |
| RocketMQ namesrv | 9876 | 9876 | ClusterIP |
| RocketMQ broker | 10909/10911/10912 | 10909-10912 | ClusterIP |
| Prometheus | 9090 | — | NodePort 30090 |
| Grafana | 3000 | — | NodePort 30300 |

---

# **2. 前置环境初始化（所有节点必做）**

## **2.1 基础优化**

```bash
# 关闭防火墙与 SELinux（实验环境；生产请改为放行端口策略）
systemctl stop firewalld && systemctl disable firewalld
setenforce 0
sed -i 's/^SELINUX=enforcing/SELINUX=disabled/' /etc/selinux/config

# 时间同步
yum install -y chrony && systemctl enable --now chronyd

# 基础工具
dnf install -y wget vim net-tools tar unzip git curl
```

## **2.2 主机名与 hosts**

```bash
# 各节点分别执行，示例为 master
hostnamectl set-hostname k8s-master

# 全部节点写入同一份 hosts，K8s 与中间件都依赖域名解析
cat >> /etc/hosts <<'EOF'
192.168.44.25 k8s-master
192.168.44.26 k8s-node1
192.168.44.27 k8s-node2
192.168.44.30 harbor
EOF
```

> jeepay 的 `application.yml` 里数据库地址写的是 `mysql`、缓存写的是 `redis`、MQ 写的是 `rocketmq-namesrv`。**K8s 里把这些 Service 命名成同名即可直接复用配置**，无需改代码。

## **2.3 关闭 swap 与内核参数（K8s 节点必做）**

```bash
swapoff -a && sed -i '/swap/s/^/#/' /etc/fstab
cat > /etc/modules-load.d/k8s.conf <<'EOF'
overlay
br_netfilter
EOF
modprobe overlay && modprobe br_netfilter
cat > /etc/sysctl.d/k8s.conf <<'EOF'
net.bridge.bridge-nf-call-iptables = 1
net.bridge.bridge-nf-call-ip6tables = 1
net.ipv4.ip_forward = 1
EOF
sysctl --system
```

## **2.4 Docker 安装（统一用阿里云源）**

```bash
dnf install -y dnf-plugins-core
dnf config-manager --add-repo https://mirrors.aliyun.com/docker-ce/linux/centos/docker-ce.repo

# Rocky 的 releasever 可能是 9.4 这种小版本号，仓库目录只有 9，必须固定
sed -i 's/\$releasever/9/g' /etc/yum.repos.d/docker-ce.repo

dnf install -y docker-ce docker-ce-cli containerd.io \
    docker-buildx-plugin docker-compose-plugin

mkdir -p /etc/docker
cat > /etc/docker/daemon.json <<'EOF'
{
  "registry-mirrors": ["https://docker.m.daocloud.io"],
  "insecure-registries": ["192.168.44.30"],
  "log-driver": "json-file",
  "log-opts": { "max-size": "100m", "max-file": "3" }
}
EOF

systemctl daemon-reload && systemctl enable --now docker
docker version && docker compose version
```

> 只保留一个确认可用的加速源。配置多个时 Docker 会按顺序试，前面那个 DNS 挂了会直接报错中断，不会自动跳到下一个。

---

# **3. 核心组件部署（按节点执行）**

## **3.1 Docker Agent 构建机（192.168.44.10）**

构建机承担 `mvn package` 与 `npm run build`，**JDK 版本必须与 pom 对齐**。

### **3.1.1 安装 JDK 17**

```bash
dnf install -y java-17-openjdk java-17-openjdk-devel
JH=$(dirname "$(dirname "$(readlink -f /usr/lib/jvm/java-17-openjdk/bin/javac)")")
cat > /etc/profile.d/java.sh <<EOF
export JAVA_HOME=$JH
export PATH=\$JAVA_HOME/bin:/usr/local/apache-maven-3.9.16/bin:\$PATH
EOF
source /etc/profile.d/java.sh && java -version
```

### **3.1.2 安装 Maven 3.9.16**

```bash
cd /usr/local
wget https://mirrors.aliyun.com/apache/maven/maven-3/3.9.16/binaries/apache-maven-3.9.16-bin.tar.gz
tar -zxf apache-maven-3.9.16-bin.tar.gz
ln -sf /usr/local/apache-maven-3.9.16/bin/mvn /usr/local/bin/mvn

mkdir -p ~/.m2
cat > ~/.m2/settings.xml <<'EOF'
<settings>
  <mirrors>
    <mirror>
      <id>aliyun</id>
      <mirrorOf>central</mirrorOf>
      <url>https://maven.aliyun.com/repository/public</url>
    </mirror>
  </mirrors>
</settings>
EOF
mvn -v
```

> 镜像站上 3.8.8 已下架，只剩 3.9.x 和 3.10.x；3.10 要求 JDK 17 以上，3.9.16 是还能兼容 JDK 8 的最后一档。

### **3.1.3 安装 Node.js 20（前端构建）**

```bash
dnf module install -y nodejs:20
npm config set registry https://registry.npmmirror.com
node -v && npm -v
```

## **3.2 GitLab（192.168.44.24）**

```bash
docker run -d --name gitlab --restart always \
  -p 443:443 -p 80:80 -p 2222:22 \
  -v /srv/gitlab/config:/etc/gitlab \
  -v /srv/gitlab/logs:/var/log/gitlab \
  -v /srv/gitlab/data:/var/opt/gitlab \
  gitlab/gitlab-ce:16.0.0-ce.0

# 初始 root 密码，24 小时后自动清理
docker exec -it gitlab grep 'Password:' /etc/gitlab/initial_root_password
```

浏览器访问 `http://192.168.44.24`，用 `root` + 上面的密码登录，新建项目 `jeepay`。

## **3.3 Jenkins（192.168.44.23）**

```bash
docker run -d --name jenkins --restart always \
  -p 8080:8080 -p 50000:50000 \
  -v /srv/jenkins:/var/jenkins_home \
  -v /var/run/docker.sock:/var/run/docker.sock \
  -v /usr/bin/docker:/usr/bin/docker \
  jenkins/jenkins:2.426.3-lts

docker exec jenkins cat /var/jenkins_home/secrets/initialAdminPassword
```

必装插件：`GitLab`、`Docker Pipeline`、`Kubernetes CLI`、`Pipeline: Stage View`、`Blue Ocean`。

三条凭据（Manage Credentials）：

| ID | 类型 | 用途 |
| --- | --- | --- |
| `gitlab-token` | Username with password | 拉取 GitLab 代码 |
| `harbor-cred` | Username with password | 推送镜像到 Harbor |
| `kubeconfig` | Secret file | 部署到 K8s |

## **3.4 Harbor（192.168.44.30）**

```bash
cd /opt && wget https://github.com/goharbor/harbor/releases/download/v2.8.3/harbor-offline-installer-v2.8.3.tgz
tar -zxf harbor-offline-installer-v2.8.3.tgz -C /opt
cd /opt/harbor
cp harbor.yml.tmpl harbor.yml
# 修改 hostname: 192.168.44.30，注释掉 https 段
./install.sh
```

新建项目 `jeepay`，访问级别设为公开（或给 Jenkins 单独建机器人账号）。

## **3.5 K8s 集群状态验证（Master 执行）**

```bash
kubectl get nodes -o wide
kubectl get pods -n kube-system
kubectl get sc
```

本集群为 `kubeadm` 三节点，运行时是 `cri-dockerd`（`docker://29.3.1`）。**这一点很关键：宿主机 docker 里 `docker load` 过的镜像，Pod 可以直接用，不需要私有仓库中转。**

---

# **4. 源码准备与本地验证**

## **4.1 代码结构**

```bash
git clone https://gitee.com/jeequan/jeepay.git
cd jeepay && tree -L 1
```

```
jeepay-core            # 公共模型与工具
jeepay-service         # 业务服务层
jeepay-components      # oss / mq 等组件
jeepay-manager         # 运营平台（后端，9217）
jeepay-merchant        # 商户系统（后端，9218）
jeepay-payment         # 支付网关（后端，9216）
jeepay-z-codegen       # 代码生成器
conf/                  # 三个服务的 application.yml
docs/sql/              # init.sql + patch.sql，MySQL 首次启动自动导入
docker-compose.yml
```

## **4.2 编译打包**

```bash
cd jeepay
mvn clean install -DskipTests -Dmaven.test.skip=true
```

产物（文件名必须与 Dockerfile 里的 COPY 路径一致）：

```
jeepay-manager/target/jeepay-manager.jar    102M
jeepay-merchant/target/jeepay-merchant.jar  102M
jeepay-payment/target/jeepay-payment.jar    141M
```

> 用 `install` 而不是 `package`：多模块工程中途某个模块失败时，只有 `install` 过才能用 `mvn -rf :模块名` 续建。

## **4.3 前端构建**

前端在独立仓库 `jeepay-ui` 中，包含 `jeepay-ui-manager`、`jeepay-ui-merchant`、`jeepay-ui-cashier` 三个 Vue3 工程：

```bash
git clone https://gitee.com/jeequan/jeepay-ui.git
cd jeepay-ui/jeepay-ui-manager
npm install --registry=https://registry.npmmirror.com
npm run build     # 产物在 dist/
```

## **4.4 本地功能验证**

启动 MySQL（导入 `docs/sql/init.sql` 与 `patch.sql`）、Redis、RocketMQ 后，在 IDEA 中启动三个 `*Application`，验证：

- 运营平台 http://localhost:9227 → 账号 `jeepay` / 密码 `jeepay123`（超管，**官方默认口令，上线前必须修改**）
- 商户系统 http://localhost:9228 → 需先在运营平台创建商户用户，默认密码 `jeepay666`
- 收银台 http://localhost:9226

---

# **5. GitLab 代码托管与分支管理**

## **5.1 推送代码**

```bash
git remote remove origin
git remote add origin http://192.168.44.24/root/jeepay.git
git add .
git commit -m "feat: jeepay 3.2.0 初始化"
git push -u origin master
```

## **5.2 分支规范**

| 分支 | 用途 | 触发行为 |
| --- | --- | --- |
| `master` | 生产分支，只接受 MR | 构建 + 推镜像 + 部署生产 |
| `develop` | 集成分支 | 构建 + 推镜像，不部署 |
| `feature/*` | 功能分支 | 只编译校验，产物不推仓库 |
| `hotfix/*` | 紧急修复 | 构建 + 推镜像 + 部署 + 打 tag |

## **5.3 Webhook 配置**

GitLab 项目 → Settings → Webhooks：

- URL：`http://192.168.44.23:8080/project/jeepay`
- Trigger：Push events、Merge request events
- Secret token：与 Jenkins 任务里配置的一致

---

# **6. Jenkins CI/CD 流水线**

## **6.1 流水线设计**

```
拉取代码 → 后端编译 → 前端构建 → 打 6 个镜像 → Trivy 扫描（门禁）
        → 推送 Harbor → 更新 K8s 镜像 → 等待滚动完成 → 冒烟验证 → 失败自动回滚
```

## **6.2 完整 Jenkinsfile**

见仓库 `ci/Jenkinsfile`，核心阶段说明：

| 阶段 | 动作 | 失败影响 |
| --- | --- | --- |
| Checkout | 拉取指定分支，记录 `GIT_COMMIT` 短哈希作为镜像 tag | 中止 |
| Build Backend | `mvn -B clean package -DskipTests` | 中止 |
| Build Frontend | 三个 SPA 分别 `npm ci && npm run build` | 中止 |
| Build Images | 并行构建 3 个后端 + 3 个前端镜像，两次打 tag（`build-<sha>` 与 `latest`） | 中止 |
| **Scan Images** | Trivy 扫 HIGH/CRITICAL，`--exit-code 1` | **阻断，不推仓库** |
| Push Images | 推送到 `harbor/jeepay/*` | 中止 |
| Deploy | `kubectl set image` + `rollout status` | 触发回滚 |
| Smoke Test | `curl` 三个前端入口，断言 200 | 触发回滚 |
| Rollback | `kubectl rollout undo` 到上一个 revision | — |

**镜像 tag 用 commit 短哈希，不用 `latest`**。`latest` 只作为「当前版本」的别名存在，回滚和排查都必须能定位到具体提交。

## **6.3 关键脚本**

`scripts/build-images.sh`：统一构建入口，被 Jenkinsfile 和本地手工构建共用
`scripts/push-images.sh`：推 Harbor，自动补 tag
`scripts/deploy-k8s.sh`：`kubectl set image` 并等待滚动完成
`scripts/rollback.sh`：按 Deployment 逐个 `rollout undo`
`scripts/load-images-to-nodes.sh`：**没有 Harbor 时**用 `docker save | ssh docker load` 把镜像灌到各节点

## **6.4 构建参数化**

| 参数 | 默认值 | 说明 |
| --- | --- | --- |
| `BRANCH` | `master` | 构建分支 |
| `REGISTRY` | `192.168.44.30/jeepay` | 镜像仓库前缀 |
| `DEPLOY_ENV` | `k8s` | `k8s` / `docker` / `none` |
| `SKIP_TESTS` | `true` | 是否跳过单测 |

---

# **7. 部署方式一：Docker Compose（单机）**

适合快速验证与演示环境，一条命令起 10 个容器。

## **7.1 前置修正（两个必改点）**

**第一，基础镜像架构。** 华为云 SWR 上 `swr.cn-south-1.myhuaweicloud.com/jeepay/` 目录下有两个镜像是 **arm64**，在 x86 机器上会报 `exec /bin/sh: exec format error`：

| 镜像 | 架构 | 处理 |
| --- | --- | --- |
| `jeepay/eclipse-temurin:17-jre` | arm64 ❌ | 三个后端 Dockerfile 的 `ARG BASE_IMAGE` 改为 `eclipse-temurin:17-jre` |
| `jeepay/mysql:8` | arm64 ❌ | `.env` 加一行 `MYSQL_IMAGE=mysql:8` |
| `jeepay/redis:6.2.14` | amd64 ✅ | 不动 |
| `jeepay/rocketmq:5.3.1` | amd64 ✅ | 不动 |

**第二，磁盘。** 全量镜像约 2.5G，MySQL 数据卷与 Maven 仓库另算，根分区建议 ≥ 30G。

## **7.2 构建与启动**

```bash
# 后端
mvn clean install -DskipTests -Dmaven.test.skip=true

# 三个后端镜像（显式传 BASE_IMAGE，避免 Dockerfile 默认值指向 arm64）
for m in manager merchant payment; do
  docker build --build-arg BASE_IMAGE=eclipse-temurin:17-jre \
    -t jeepay-$m:latest ./jeepay-$m
done

# 三个前端镜像
cd ../jeepay-ui
for p in manager merchant cashier; do
  docker build --build-arg PLATFORM=$p -t jeepay-ui-$p:latest .
done

# 启动
cd ../jeepay
docker compose up -d
docker compose ps
```

## **7.3 验证**

```bash
docker compose ps                        # 10 个容器全部 healthy
docker exec jeepay-mysql mysql -uroot -p"$MYSQL_ROOT_PASSWORD" \
  -e "select count(*) from information_schema.tables where table_schema='jeepaydb';"
# 期望 23
curl -s -o /dev/null -w '%{http_code}\n' http://127.0.0.1:9227/
```

---

# **8. 部署方式二：Kubernetes**

编排文件在 `k8s/` 目录，全部为原生 YAML，不依赖 Helm，顺序即文件名顺序。

## **8.1 命名空间与凭据**

```bash
kubectl apply -f k8s/00-namespace.yaml

# 密钥不要走 YAML 提交，直接由命令生成（详见 12.1）
kubectl -n jeepay create secret generic jeepay-db \
  --from-literal=MYSQL_ROOT_PASSWORD="$(openssl rand -base64 24)" \
  --from-literal=MYSQL_USER=jeepay \
  --from-literal=MYSQL_PASSWORD="$(openssl rand -base64 24)"
```

## **8.2 存储**

集群默认没有 StorageClass，MySQL/Redis/RocketMQ 的 PVC 会永远 Pending：

```bash
kubectl apply -f k8s/02-local-path.yaml
kubectl get sc     # local-path (default)
```

两处必改，否则 local-path-provisioner 起不来：

1. ConfigMap `local-path-config` 必须包含 `helperPod.yaml`，否则报
   `invalid empty flag helper-pod-file ... helperPod.yaml is not exist`
2. ClusterRole 必须给 `pods` 的 `create/delete/patch/update` 权限，否则 PVC 报
   `cannot create resource "pods"`

## **8.3 中间件**

```bash
kubectl apply -f k8s/03-mysql.yaml      # StatefulSet + Service + PVC + init.sql 挂载
kubectl apply -f k8s/04-redis.yaml
kubectl apply -f k8s/05-rocketmq.yaml   # namesrv Deployment + broker StatefulSet
```

MySQL 首次启动会自动执行 `/docker-entrypoint-initdb.d/` 下的 `init.sql` 与 `patch.sql`，即 ConfigMap `jeepay-sql`。

## **8.4 业务服务**

```bash
bash k8s/08-deploy.sh      # 生成 ConfigMap + apply 应用编排 + 等待就绪
```

`08-deploy.sh` 做了三件事：

1. 用 `conf/{manager,merchant,payment}/application.yml` 生成三个 ConfigMap
2. 用 `docs/sql/*.sql` 生成 `jeepay-sql` ConfigMap
3. `kubectl apply` 应用编排并 `wait`

## **8.5 编排里的三个关键决定**

| 决策 | 原因 |
| --- | --- |
| `initContainer` 轮询 `mysqladmin ping` | K8s 没有 `depends_on`，用 init 容器模拟 `condition: service_healthy` |
| 健康检查用 `tcpSocket` | temurin 基础镜像不保证有 `curl`，compose 里的 `curl` 探针照搬会失败 |
| 后端 `strategy: Recreate` | 单副本 + RWO 本地盘，滚动更新会出现两个 Pod 抢同一块卷，卡在 ContainerCreating |

## **8.6 镜像分发（无私有仓库时）**

集群运行时是 cri-dockerd，直接灌进节点 docker 即可：

```bash
bash k8s/09-images.sh      # docker save | ssh node docker load
```

## **8.7 验证**

```bash
kubectl -n jeepay get pods -o wide
kubectl -n jeepay get pvc

# 注意：ipvs 模式下 NodePort 只绑节点 IP，用 127.0.0.1 测会一直失败
for p in 30226 30227 30228; do
  printf "%s -> " $p
  curl -s -o /dev/null -w '%{http_code}\n' http://192.168.44.26:$p/
done
```

---

# **9. 高可用与可观测性**

## **9.1 应用层高可用**

```bash
bash k8s/14-ha.sh
```

做四件事：

- 六个服务扩到 **2 副本**，`topologySpreadConstraints`（`maxSkew: 1`、`ScheduleAnyway`）跨节点打散
- 三个后端加 **PDB**（`minAvailable: 1`），保证 `kubectl drain` 时业务不中断
- manager / payment 配 **HPA**，CPU 70% 触发，2→3 副本
- 移除 master 的 `control-plane:NoSchedule` 污点（实验环境内存不足时的权衡）

## **9.2 监控**

```bash
kubectl apply -f k8s/monitoring/10-metrics-server.yaml
kubectl apply -f k8s/monitoring/11-monitoring.yaml
kubectl apply -f k8s/monitoring/12-prometheus.yaml
kubectl apply -f k8s/monitoring/13-grafana.yaml
```

| 组件 | 版本 | 暴露 |
| --- | --- | --- |
| metrics-server | v0.7.2 | 供 `kubectl top` 与 HPA 使用 |
| Prometheus | v2.54.1 | NodePort 30090，7 天保留 |
| Grafana | 11.2.0 | NodePort 30300，账号密码由 Secret `grafana-admin` 注入，首次登录必须改 |
| node-exporter | v1.8.2 | DaemonSet，hostNetwork，9100 |
| kube-state-metrics | v2.13.0 | 集群对象状态 |

**Grafana 数据源 provisioning 必须显式写 `uid: prometheus`**，否则 Grafana 自动生成随机 uid，看板 JSON 里写死的 uid 对不上，所有面板报 `datasource not found`。

---

# **10. 发布、回滚与排障**

## **10.1 标准发布流程**

```bash
# 1. 镜像推仓库
bash scripts/push-images.sh v1.0.0

# 2. 更新部署
TAG=v1.0.0 bash scripts/deploy-k8s.sh

# 3. 观察
kubectl -n jeepay rollout status deploy/manager --timeout=180s
kubectl -n jeepay get pods -w

# 4. 冒烟
curl -sf http://192.168.44.26:30227/ >/dev/null && echo OK
```

## **10.2 回滚**

```bash
bash scripts/rollback.sh          # 全部回退到上一 revision
kubectl -n jeepay rollout undo deploy/payment --to-revision=3   # 指定版本
```

## **10.3 排障速查**

| 现象 | 定位命令 | 常见原因 |
| --- | --- | --- |
| Pod `ImagePullBackOff` | `kubectl describe pod` | 镜像没推到 Harbor / 节点没 `docker load` |
| Pod `Pending` | `kubectl describe pod` → Events | PVC 未绑定、资源不足、污点未容忍 |
| `ContainerCreating` 长时间不动 | `kubectl describe pod` | RWO 卷被其他 Pod 占用 |
| `CrashLoopBackOff` | `kubectl logs --previous` | 配置错误、依赖服务不可达 |
| 502 / 页面白屏 | `kubectl logs deploy/ui-manager` | `BACKEND_HOST` 指向错误 |
| `exec format error` | `docker image inspect --format '{{.Architecture}}'` | 拉到了 arm64 镜像 |

---

# **11. 附录：本次落地踩到的坑**

按发生顺序，全部为报错原文，可直接按关键字搜索。

## **11.1 构建阶段**

**（1）`JAVA_HOME is not defined correctly`**
Maven 启动脚本自己在 `JAVA_HOME` 后拼 `/bin/java`，写成 `.../bin/java` 会变成双重路径。`JAVA_HOME` 必须指向 JDK 根目录。

**（2）`类文件具有错误的版本 61.0, 应为 52.0`**
61 = Java 17，52 = Java 8。jeepay master 分支已升级到 Spring Boot 3.3.7，pom 中 `<java.version>17</java.version>`，**必须用 JDK 17 编译**。官方文档仍写 JDK 1.8，属于文档滞后。

**（3）`设备上没有空间`（No space left on device）**
构建到 `jeepay-payment` 阶段失败。原因是根分区 17G 被 12.64GB 的 Docker 镜像占满。清理顺序：`yum clean all` → `docker builder prune` → `journalctl --vacuum-time=2d` → 删除无用镜像（**不要 `docker image prune -a`**，会把你刚拉的基础镜像一起删掉）。根治用 LVM 扩容：`lvextend -l +100%FREE /dev/mapper/rl-root && xfs_growfs /`。

**（4）`/target/jeepay-payment.jar: not found`**
Docker 构建找不到 jar，说明上一步 `mvn` 没真正成功。先 `ls */target/*.jar` 确认产物，再检查 `.dockerignore` 是否排除了 `target`。

## **11.2 镜像阶段**

**（5）`exec /bin/sh: exec format error`**
基础镜像架构与宿主不符。`docker buildx imagetools inspect` 或 `docker image inspect --format '{{.Os}}/{{.Architecture}}'` 确认。SWR 上 jeepay 目录的 `eclipse-temurin:17-jre` 与 `mysql:8` 均为 arm64。

**（6）`No such image` 但 layer 已下载完**
containerd 镜像存储下的偶发现象，重试一次 `docker pull` 即可。

## **11.3 部署阶段**

**（7）`mvn` 未找到 → `yum install mvn` 未匹配**
包名是 `maven` 不是 `mvn`；且源里的 3.0.5 太老，建议二进制安装。

**（8）k8s PVC 一直 Pending**
先看 `kubectl get events`。本次遇到两个连续问题：缺 `helperPod.yaml`、ClusterRole 缺 `pods create` 权限。

**（9）NodePort `curl 127.0.0.1:30227` 返回 000**
kube-proxy 为 ipvs 模式，VIP 只绑节点真实 IP，必须用 `http://<节点IP>:30227` 访问。

**（10）Grafana 所有面板 `datasource not found`**
provisioning 时未指定 `uid`，与实际分配的随机 uid 不符。

## **11.4 结论**

1. **JDK 版本必须以 pom 为准**，不能只看官方文档。`<java.version>` 是什么就装什么。
2. **引入第三方镜像前先查架构**，一条 `docker image inspect` 能省掉半天排查。
3. **国内环境不要依赖单一公共仓库**，`registry.k8s.io` 基本不可达，华为云 `swr.cn-north-4.myhuaweicloud.com/ddn-k8s/` 是目前最稳的中转。
4. **Compose 到 K8s 不是逐行翻译**：启动顺序、健康检查方式、存储访问模式，三处都必须重新设计。
5. **镜像 tag 用 commit 哈希**，`latest` 只做别名，否则回滚时无法定位版本。

---

# **12. 生产环境加固清单**

前面 11 章是「能跑起来」，本章是「能上生产」。按此清单逐项核对，缺一项就在上线评审里被卡一项。

## **12.1 密钥与凭证管理**

**绝不允许**：把真实密码写进 YAML 提交到仓库。仓库里的 `k8s/01-secret.example.yaml` 只保留 `CHANGE_ME` 占位符，`k8s/01-secret.yaml` 已被 `.gitignore` 排除。

**基础做法**（适合中小规模）：

```bash
kubectl -n jeepay create secret generic jeepay-db \
  --from-literal=MYSQL_ROOT_PASSWORD="$(openssl rand -base64 24)" \
  --from-literal=MYSQL_USER=jeepay \
  --from-literal=MYSQL_PASSWORD="$(openssl rand -base64 24)"
```

**严格做法**（等保 / 审计要求）：

| 要求 | 落地手段 |
| --- | --- |
| 密钥不落磁盘明文 | External Secrets Operator 从 Vault / KMS 拉取 |
| Git 里可审计 | SealedSecrets，密钥密文随代码走 |
| etcd 落盘加密 | `EncryptionConfiguration` + `--encryption-provider-config` |
| 定期轮换 | 每季度轮换一次，轮换后 `kubectl rollout restart` |
| 最小可见 | RBAC 限制 `get secrets` 只给 SRE 组，禁止给开发者 |

## **12.2 资源配额与限制**

`k8s/15-production.yaml` 已定义：

- **ResourceQuota**：命名空间级上限（requests 6C/10Gi，limits 12C/20Gi，PVC 10 个），防止单个业务把整集群吃干
- **LimitRange**：给没写 `resources` 的容器兜底（默认 100m/128Mi），避免出现 BestEffort Pod 被优先驱逐
- **PriorityClass**：有状态服务 100000，节点资源紧张时优先驱逐无状态副本，而不是把 MySQL 干掉

Java 服务的堆参数建议用 `JAVA_TOOL_OPTIONS="-XX:MaxRAMPercentage=70"`，让 JVM 按容器 limit 自动算堆，不要写死 `-Xmx512m`——写死后改 limit 不生效，容器被杀时 JVM 还以为自己很宽裕。

## **12.3 网络策略**

`15-production.yaml` 里是「默认拒绝 + 逐条放行」四层：

1. `default-deny-all`：命名空间内所有 Pod 的入站和出站全部拒绝
2. `allow-dns`：**必须放行**，否则 Pod 解析不到 `mysql`/`redis`，全部起不来
3. 中间件按调用方白名单放行：MySQL 3306 只给三个后端，Redis 6379 同理，RocketMQ 只给后端和 broker 互访
4. 后端 9216-9218 只给三个前端和 `ingress-nginx` 命名空间

> 上线前用 `kubectl run tmp --rm -it --image=busybox -- nc -zv mysql 3306` 做正反双向验证，别只看 YAML 写没写。

## **12.4 容器安全上下文**

`06-apps.yaml` / `07-ui.yaml` 中所有容器已加：

```yaml
securityContext:
  allowPrivilegeEscalation: false
  capabilities:
    drop: ["ALL"]
  seccompProfile:
    type: RuntimeDefault
```

同时 `automountServiceAccountToken: false`，业务 Pod 不需要访问 API Server，就不该拿到 token。

**上游镜像是 root 运行的**，要真正做 `runAsNonRoot: true`，需要换构建方式——`docker/Dockerfile.hardened` 提供了一个非 root 版本（UID 10001），配合以下配置：

```yaml
securityContext:
  runAsNonRoot: true
  runAsUser: 10001
  runAsGroup: 10001
  readOnlyRootFilesystem: true
```

注意 `readOnlyRootFilesystem: true` 需要把日志目录挂 emptyDir，否则应用写不了日志直接崩。

## **12.5 入口与 TLS**

生产不要用 NodePort（端口散落、无域名、无证书）。`16-ingress.yaml` 提供 Ingress + TLS 版本，三个子域分别对应运营/商户/收银台，`ssl-redirect: true` 强制跳转。

前置依赖：ingress-nginx（或企业已有网关）+ cert-manager 自动签发，或由运维统一挂企业证书 Secret `jeepay-tls`。

## **12.6 有状态服务的数据保护**

`17-backup-cronjob.yaml`：每天 03:00 `mysqldump --single-transaction` 全量备份，gzip 压缩，保留 7 天。

生产还需要补三件事：

1. **异地副本**：备份文件同步到对象存储（OSS/S3/MinIO），本机盘坏了要有第二份
2. **恢复演练**：每季度真恢复一次到测试库，验证备份可用。**没演练过的备份等于没有备份**
3. **RocketMQ 与 Redis**：Redis 开 AOF（已配 `--appendonly yes`）；RocketMQ 的 commitlog 在 PVC 上，需按 `fileReservedTime` 评估容量

## **12.7 发布策略与变更流程**

| 策略 | 适用场景 | 代价 |
| --- | --- | --- |
| `Recreate`（当前） | 单副本 + RWO 本地盘 | 有秒级中断 |
| `RollingUpdate` | 多副本 + 共享存储（RWX） | 需 `maxUnavailable: 0, maxSurge: 1` |
| 蓝绿 | 支付类核心链路 | 双倍资源 |
| 金丝雀 | 有灰度流量调度能力时 | 需网关或 Service Mesh 支持 |

**变更流程**：需求 → 分支开发 → MR + Code Review → CI 构建与扫描 → 测试环境验证 → **变更评审（含回滚方案）** → 生产发布（低峰期）→ 观察 30 分钟 → 关闭变更单。紧急变更走 hotfix 分支，事后 24 小时内补评审。

## **12.8 可观测性与告警阈值**

| 指标 | 阈值 | 级别 | 处理 |
| --- | --- | --- | --- |
| 节点 CPU 使用率 | > 85% 持续 10min | P2 | 扩容或迁 Pod |
| 节点内存使用率 | > 90% 持续 5min | P1 | 立即排查，防 OOM |
| 节点磁盘可用 | < 15% | P1 | 清理日志 / 扩容 |
| Pod 重启次数 | 5min 内 > 3 次 | P1 | 看 `logs --previous` |
| Pod 未就绪副本 | 任一服务为 0 | P0 | 立即回滚 |
| 接口 5xx 比例 | > 1% 持续 5min | P0 | 立即回滚 |
| RocketMQ 堆积 | > 10000 条 | P2 | 检查消费者 |
| 备份任务失败 | 任意一次 | P2 | 次日必须补齐 |

已有的 Prometheus 指标可直接建告警规则；未接入 Alertmanager 前，先用 Grafana 的 Alert 面板顶着。

## **12.9 镜像与供应链安全**

- **禁止 `latest` 上生产**：tag 用 commit 短哈希，`latest` 仅作本地别名
- **构建即扫描**：Jenkinsfile 的 `Scan Images` 阶段用 Trivy 扫 HIGH/CRITICAL，`--exit-code 1` 直接中断流水线
- **镜像来源固定**：只允许从 Harbor 拉取，节点上禁止 `docker pull` 公网镜像
- **`imagePullPolicy: Always`**：同名 tag 覆盖时也能拉到新镜像（当前模板用 `IfNotPresent` 是因为离线分发场景，接入 Harbor 后应改回 `Always`）

## **12.10 集群侧基线**

| 项 | 要求 |
| --- | --- |
| 控制面污点 | **保持 `NoSchedule`**，业务不上控制面（本文 9.1 移除污点仅为实验环境内存妥协） |
| etcd | 3 节点起步，快照每日备份到外部存储 |
| 审计日志 | 开启 apiserver audit，保留 90 天 |
| RBAC | 按角色绑定，禁止 `cluster-admin` 给业务账号 |
| 准入控制 | 开启 PodSecurity `restricted`（先 `warn` 观察再 `enforce`） |
| 版本 | 跟随社区小版本，每年至少一次大版本升级演练 |

## **12.11 上线前 Checklist**

```
[ ] 密钥来自 Secret，仓库里只有 CHANGE_ME
[ ] 所有 Deployment 设置了 requests/limits
[ ] 三个后端 POD 至少 2 副本且分布在不同节点
[ ] PDB 已建，drain 演练不中断
[ ] 网络策略已生效，越权访问被拒绝（实测）
[ ] 镜像 tag 为版本号，不是 latest
[ ] Trivy 扫描无 HIGH/CRITICAL
[ ] Ingress + HTTPS 可用，HTTP 自动跳转
[ ] 备份 CronJob 跑通，且做过一次恢复演练
[ ] 监控面板有数据，告警规则已配置
[ ] 回滚脚本可用，且演练过一次
[ ] 变更单已评审，回滚方案已确认
```
