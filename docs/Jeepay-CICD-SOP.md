# Jeepay 聚合支付平台 全流程部署操作日志

**文档版本**：V2.0

**记录人**：刁荣松

**核心项目**：jeepay（聚合支付系统，3.2.0，Spring Boot 3.3.7）

**部署目标**：本地验证 → GitLab 托管 → Jenkins 自动化构建 → Harbor 镜像存储 → K8s 容器化上线，同时保留 Docker Compose 单机部署路径，两条路线共用同一套镜像与配置

**部署环境**：所有节点均为 Rocky Linux 9.4 x86_64

**项目说明**：jeepay 是一款开源的聚合支付平台，由三个后端服务（运营平台 manager 9217、商户系统 merchant 9218、支付网关 payment 9216）、三个 Vue3 前端 SPA 与三个中间件（MySQL、Redis、RocketMQ）组成，共 10 个工作负载。后端为多模块 Maven 工程，前端在独立仓库中维护。

[TOC]

---

# **1. 部署架构与环境规划**

## **1.1 节点架构表**

说明：所有节点需提前完成系统初始化（关闭防火墙、SELinux、时间同步），确保网络互通。

| 节点IP        | 节点角色      | 部署组件                                         | 核心作用                                             | 硬件配置（建议） |
| ------------- | ------------- | ------------------------------------------------ | ---------------------------------------------------- | ---------------- |
| 192.168.44.25 | K8s Master    | kube-apiserver、etcd、kubelet、cri-dockerd       | K8s集群控制节点，实验环境同时承接部分业务            | 4核8G，62G硬盘   |
| 192.168.44.26 | K8s Node1     | kubelet、kube-proxy、cri-dockerd、calico          | K8s工作节点，承载无状态业务                          | 4核4G，60G硬盘   |
| 192.168.44.27 | K8s Node2     | kubelet、kube-proxy、cri-dockerd                 | K8s工作节点，承载有状态服务                          | 2核4G，60G硬盘   |
| 192.168.44.10 | Docker Agent  | Docker、JDK17、Maven3.9.16、Node.js20、Git        | 配合Jenkins执行自动化构建、前端/后端镜像打包         | 2核4G，40G硬盘   |
| 192.168.44.23 | Jenkins服务器 | Jenkins 2.426.3 LTS、Docker                       | CI/CD自动化流水线、镜像打包推送、任务调度            | 2核4G，40G硬盘   |
| 192.168.44.24 | GitLab服务器  | GitLab 16.0.0 CE、Docker                          | 代码托管、版本控制、分支管理、代码权限控制           | 2核4G，40G硬盘   |
| 192.168.44.30 | Harbor服务器  | Harbor 2.8.3、Docker、Docker-Compose              | 私有镜像仓库、镜像管理、镜像安全校验、镜像推送拉取   | 2核4G，40G硬盘   |

> 实验环境的 3 个 K8s 节点跑在单台 16G 物理机的 VMware 虚拟机内，因此 Master 的 `control-plane:NoSchedule` 污点被移除，让控制面也承接业务（详见 9.1）。生产环境请保持污点，并保证至少 3 个 worker。

## **1.2 技术栈清单**

| 技术/组件      | 版本要求 | 核心用途                                             |
| -------------- | -------- | ---------------------------------------------------- |
| JDK            | **17**   | 后端服务运行环境，jeepay 3.2.0 基于 Spring Boot 3.3.7，pom 中 `release=17` |
| Maven          | 3.9.16   | 后端项目依赖管理、多模块打包构建                     |
| Node.js        | 20.0.0   | 前端项目依赖管理、打包构建（jeepay-ui 三个 SPA）     |
| MySQL          | 8.0      | 业务数据存储，jeepaydb 共 23 张表                    |
| Redis          | 6.2.14   | 缓存服务、分布式锁、幂等控制                         |
| RocketMQ       | 5.3.1    | 支付回调、异步通知的消息队列（namesrv + broker）     |
| Docker         | 29.x     | 容器化构建、运行，统一部署环境                       |
| Docker-Compose | v2 插件版 | Harbor服务快速部署、单机多容器管理                   |
| cri-dockerd    | 0.3.x    | K8s 通过 Docker 运行时拉取本地镜像                   |
| Jenkins        | 2.426.3  | 自动化构建、镜像推送、流水线编排                     |
| GitLab         | 16.0.0   | 代码托管、版本控制、分支管理                         |
| Harbor         | 2.8.3    | 私有镜像仓库，存储前后端镜像                         |
| Kubernetes     | 1.32.13  | 容器编排、集群部署、服务负载均衡                     |
| Prometheus     | 2.54.1   | 指标采集，保留 7 天                                  |
| Grafana        | 11.2.0   | 可视化看板                                           |
| Jeepay         | 3.2.0    | 核心业务系统源码，多模块单体架构                     |

## **1.3 端口规划**

| 服务                        | 容器端口            | Docker Compose 映射 | K8s 暴露方式        |
| --------------------------- | ------------------- | ------------------- | ------------------- |
| jeepay-payment（支付网关）  | 9216                | 9216                | ClusterIP           |
| jeepay-manager（运营后端）  | 9217                | 9217                | ClusterIP           |
| jeepay-merchant（商户后端） | 9218                | 9218                | ClusterIP           |
| jeepay-ui-payment（收银台） | 80                  | 9226                | NodePort 30226      |
| jeepay-ui-manager（运营前端）| 80                 | 9227                | NodePort 30227      |
| jeepay-ui-merchant（商户前端）| 80                | 9228                | NodePort 30228      |
| MySQL                       | 3306                | 13306               | ClusterIP           |
| Redis                       | 6379                | 6380                | ClusterIP           |
| RocketMQ namesrv            | 9876                | 9876                | ClusterIP           |
| RocketMQ broker             | 10909/10911/10912   | 10909-10912         | ClusterIP           |
| Prometheus                  | 9090                | —                   | NodePort 30090      |
| Grafana                     | 3000                | —                   | NodePort 30300      |

## **1.4 部署流程总览**

```
① 环境初始化（7 台机器统一处理）
        ↓
② 组件部署：Docker Agent / GitLab / Jenkins / Harbor / K8s 验证
        ↓
③ 本地编译验证（先证明代码本身没问题）
        ↓
④ 代码推送 GitLab，建立分支规范与 Webhook
        ↓
⑤ Jenkins 流水线：编译 → 构建镜像 → 漏洞扫描 → 推 Harbor → 部署 → 冒烟
        ↓
⑥ 两条部署路线：Docker Compose（单机） / Kubernetes（集群）
        ↓
⑦ 高可用 + 可观测性 + 生产加固
```

核心原则：**先在本地跑通，再上流水线**。代码本身编译不过时先查代码，不要一上来怀疑 Jenkins。

---

# **2. 前置环境初始化（所有节点必做）**

本章 7 台机器全部执行，除主机名外完全一致。做完再上组件，避免中途返工。

## **2.1安装基础依赖包**

```bash
# 安装常用工具（所有节点）
[root@k8s-master ~]# dnf install -y wget vim net-tools tar unzip git curl lsof

# 关闭防火墙（实验环境；生产改为放行具体端口）
[root@k8s-master ~]# systemctl stop firewalld
[root@k8s-master ~]# systemctl disable firewalld
[root@k8s-master ~]# systemctl status firewalld | head -3
● firewalld.service - firewalld - dynamic firewall daemon
     Active: inactive (dead)

# 关闭 SELinux（enforcing 下挂载卷会踩权限问题）
[root@k8s-master ~]# setenforce 0
[root@k8s-master ~]# sed -i 's/^SELINUX=enforcing/SELINUX=disabled/' /etc/selinux/config
[root@k8s-master ~]# getenforce
Permissive

# 时间同步（K8s 证书与 Webhook 签名都依赖）
[root@k8s-master ~]# dnf install -y chrony
[root@k8s-master ~]# systemctl enable --now chronyd
[root@k8s-master ~]# chronyc sources -v | tail -3
```

> 时间不同步的后果很隐蔽：证书校验失败、Jenkins 与 GitLab 的 Webhook 签名对不上、日志时间线错乱。这一步别省。

## **2.2 Docker安装（所有节点必装）**

### **2.2.1 卸载旧版本并配置阿里云源**

```bash
# 安装Docker依赖包
[root@k8s-master ~]# dnf install -y dnf-plugins-core

# 清理可能存在的旧版本与 podman（Rocky 9 默认自带 podman）
[root@k8s-master ~]# dnf remove -y podman docker docker-client \
    docker-client-latest docker-common docker-latest \
    docker-latest-logrotate docker-logrotate docker-engine runc 2>/dev/null

# 设置阿里云Docker镜像源（加速镜像拉取）
[root@k8s-master ~]# dnf config-manager --add-repo \
    https://mirrors.aliyun.com/docker-ce/linux/centos/docker-ce.repo
添加仓库自：https://mirrors.aliyun.com/docker-ce/linux/centos/docker-ce.repo

# Rocky 的 releasever 会解析成 9.4，仓库目录只有 9，不改会 404
[root@k8s-master ~]# sed -i 's/\$releasever/9/g' /etc/yum.repos.d/docker-ce.repo
[root@k8s-master ~]# grep -m 1 baseurl /etc/yum.repos.d/docker-ce.repo
baseurl=https://mirrors.aliyun.com/docker-ce/linux/centos/9/$basearch/stable
```

### **2.2.2 安装指定版本Docker并验证**

```bash
# 安装 Docker CE（含 compose 插件，注意不是 docker-compose v1）
[root@k8s-master ~]# dnf install -y docker-ce docker-ce-cli containerd.io \
    docker-buildx-plugin docker-compose-plugin

# 配置 daemon.json
[root@k8s-master ~]# mkdir -p /etc/docker
[root@k8s-master ~]# cat > /etc/docker/daemon.json <<'JSON'
{
  "registry-mirrors": ["https://docker.m.daocloud.io"],
  "insecure-registries": ["192.168.44.30"],
  "log-driver": "json-file",
  "log-opts": { "max-size": "100m", "max-file": "3" }
}
JSON

# 启动Docker服务并设置开机自启
[root@k8s-master ~]# systemctl daemon-reload
[root@k8s-master ~]# systemctl enable --now docker

# 验证Docker安装成功（输出版本信息即正常）
[root@k8s-master ~]# docker --version
Docker version 29.10.2, build 57d3ebd
[root@k8s-master ~]# docker compose version
Docker Compose version v5.8.1
[root@k8s-master ~]# docker info | grep -A2 "Registry Mirrors"
 Registry Mirrors:
  https://docker.m.daocloud.io/
```

三个必须注意的点：

1. **只保留一个确认可用的加速源**。配多个时 Docker 按顺序试，第一个 DNS 挂了直接报错中断，不会自动跳下一个（实测 4 个源有 3 个是死的）。
2. **`insecure-registries` 必须加 Harbor 地址**，否则 push 会被 TLS 校验拦住。
3. **日志必须限大小**。不限的话跑几个月 `/var/lib/docker` 能吃光根分区，这是第 12.5 节「设备上没有空间」事故的直接成因。

### **2.2.3 关闭 swap 与内核参数（仅 K8s 三个节点）**

```bash
[root@k8s-master ~]# swapoff -a
[root@k8s-master ~]# sed -i '/swap/s/^/#/' /etc/fstab
[root@k8s-master ~]# free -m | grep -i swap
Swap:              0           0           0

[root@k8s-master ~]# cat > /etc/modules-load.d/k8s.conf <<'MOD'
overlay
br_netfilter
MOD
[root@k8s-master ~]# modprobe overlay && modprobe br_netfilter
[root@k8s-master ~]# lsmod | grep -E "overlay|br_netfilter"
br_netfilter           32768  0
overlay               151552  0

[root@k8s-master ~]# cat > /etc/sysctl.d/k8s.conf <<'SYS'
net.bridge.bridge-nf-call-iptables = 1
net.bridge.bridge-nf-call-ip6tables = 1
net.ipv4.ip_forward = 1
SYS
[root@k8s-master ~]# sysctl --system | tail -3
net.ipv4.ip_forward = 1
```

`ip_forward=1` 不开，Pod 跨节点通信断；`bridge-nf-call-iptables=1` 不开，Service 的 DNAT 规则不生效。

## **2.3 主机名与 hosts（所有节点）**

```bash
# 各节点分别设置主机名，以 master 为例
[root@k8s-master ~]# hostnamectl set-hostname k8s-master
[root@k8s-master ~]# bash

# 7 台机器写入同一份 hosts
[root@k8s-master ~]# cat >> /etc/hosts <<'HOSTS'
192.168.44.25 k8s-master
192.168.44.26 k8s-node1
192.168.44.27 k8s-node2
192.168.44.10 docker-agent
192.168.44.23 jenkins
192.168.44.24 gitlab
192.168.44.30 harbor
HOSTS

[root@k8s-master ~]# getent hosts k8s-node1
192.168.44.26     k8s-node1
[root@k8s-master ~]# ping -c 1 harbor | tail -2
```

> **关键设计**：jeepay 的 `application.yml` 里数据库写的是 `mysql`、缓存写的是 `redis`、MQ 写的是 `rocketmq-namesrv`。K8s 里把这些 Service 命名成同名，配置文件一行都不用改。这是整个迁移最省事的一处。

## **2.4 磁盘规划检查**

```bash
[root@k8s-master ~]# df -h /
Filesystem           Size  Used Avail Use% Mounted on
/dev/mapper/rl-root   62G  4.8G   57G   8% /

[root@k8s-master ~]# lsblk
[root@k8s-master ~]# vgs
  VG     #PV #LV #SN Attr   VSize   VFree
  rl        1   2   0 wz--n- <62.00g  <0
```

容量底线：

| 场景              | 最低要求   | 说明                                                        |
| ----------------- | ---------- | ----------------------------------------------------------- |
| Docker Compose 单机 | 根分区 ≥ 30G | 全量镜像约 2.5G，MySQL 数据卷与 Maven 仓库另算              |
| K8s 单节点        | 根分区 ≥ 40G | 另需 15G 给 PVC（MySQL 5G + Redis 1G + MQ 5G + 监控 4G）    |
| 构建机            | ≥ 40G      | 每次构建产出 6 个镜像，需定期清理                            |

`VFree` 大于 0 时可原地扩容：

```bash
[root@k8s-master ~]# lvextend -l +100%FREE /dev/mapper/rl-root
[root@k8s-master ~]# xfs_growfs /          # Rocky 默认 xfs，先 df -T 确认
[root@k8s-master ~]# df -h /
```

## **2.5 本章验收**

```bash
[root@k8s-master ~]# docker info >/dev/null && echo "docker OK"
docker OK
[root@k8s-master ~]# systemctl is-active docker
active
[root@k8s-master ~]# getenforce
Permissive
[root@k8s-master ~]# getent hosts gitlab
192.168.44.24     gitlab
```

---

# **3. 核心组件部署（按节点执行）**

## **3.1 Docker Agent节点（192.168.44.10）部署**

核心作用：配合 Jenkins 执行后端编译、前端打包、镜像构建。这台机器不跑业务，只装构建工具。

### **3.1.1 安装JDK 17（后端构建依赖）**

jeepay 3.2.0 的 pom 里写着 `<java.version>17</java.version>`，**JDK 版本必须是 17**，这是全流程里最容易踩的一个坑（用 JDK 8 编译会报“类文件具有错误的版本 61.0”）。

```bash
# 安装 JDK 17
[root@docker-agent ~]# dnf install -y java-17-openjdk java-17-openjdk-devel

# 解析真实安装路径（不同小版本号路径不同，不要手抄）
[root@docker-agent ~]# readlink -f $(which javac)
/usr/lib/jvm/java-17-openjdk-17.0.21.1.2-2.2.el9.x86_64/bin/javac

# 配置环境变量（永久生效）
[root@docker-agent ~]# J17=$(dirname "$(dirname "$(readlink -f $(which javac))")")
[root@docker-agent ~]# cat > /etc/profile.d/java.sh <<SH
export JAVA_HOME=$J17
export PATH=$JAVA_HOME/bin:/usr/local/apache-maven-3.9.16/bin:$PATH
SH
[root@docker-agent ~]# source /etc/profile.d/java.sh

# 验证
[root@docker-agent ~]# java -version
openjdk version "17.0.21.1" 2026-11-17 LTS
OpenJDK Runtime Environment (Red_Hat-17.0.21.1.2-2) (build 17.0.21.1+2-LTS)
[root@docker-agent ~]# which javac
/usr/lib/jvm/java-17-openjdk-17.0.21.1.2-2.2.el9.x86_64/bin/javac
```

`which javac` 必须有输出。只有 `java` 没有 `javac`，说明装的是 JRE 不是 JDK，`-devel` 包漏了，Maven 编译会失败。

### **3.1.2 安装Maven（3.9.16）**

```bash
# 下载Maven安装包（3.8.8 在镜像站已下架，只剩 3.9.x / 3.10.x）
[root@docker-agent ~]# cd /usr/local
[root@docker-agent ~]# wget https://mirrors.aliyun.com/apache/maven/maven-3/3.9.16/binaries/apache-maven-3.9.16-bin.tar.gz

# 解压到指定目录
[root@docker-agent ~]# tar -zxf apache-maven-3.9.16-bin.tar.gz
[root@docker-agent ~]# ln -sf /usr/local/apache-maven-3.9.16/bin/mvn /usr/local/bin/mvn

# 配置阿里云中央仓库镜像（否则每个模块编译要等 5 分钟）
[root@docker-agent ~]# mkdir -p ~/.m2
[root@docker-agent ~]# cat > ~/.m2/settings.xml <<'XML'
<?xml version="1.0" encoding="UTF-8"?>
<settings xmlns="http://maven.apache.org/SETTINGS/1.0.0">
  <mirrors>
    <mirror>
      <id>aliyun</id>
      <name>Aliyun Public</name>
      <mirrorOf>central</mirrorOf>
      <url>https://maven.aliyun.com/repository/public</url>
    </mirror>
  </mirrors>
</settings>
XML

# 验证
[root@docker-agent ~]# source /etc/profile.d/java.sh
[root@docker-agent ~]# mvn -v
Apache Maven 3.9.16 (2bdd9fddda4b155ebf8000e807eb73fd829a51d5)
Maven home: /usr/local/apache-maven-3.9.16
Java version: 17.0.21.1, vendor: Red Hat, Inc., runtime: /usr/lib/jvm/java-17-openjdk-17.0.21.1.2-2.2.el9.x86_64
OS name: "linux", version: "5.14.0-427.13.1.el9_4.x86_64", arch: "amd64", family: "unix"
```

`mvn -v` 输出的第三行必须是 `Java version: 17.x`。显示 8 就是 `profile.d` 没生效，重开终端再试。

### **3.1.3 安装Node.js（20，前端构建依赖）**

```bash
# 通过 module 安装 Node 20
[root@docker-agent ~]# dnf module install -y nodejs:20

# 配置淘宝镜像源（前端依赖包体积大，官方源在国内很慢）
[root@docker-agent ~]# npm config set registry https://registry.npmmirror.com
[root@docker-agent ~]# npm config get registry
https://registry.npmmirror.com/

# 验证
[root@docker-agent ~]# node -v
v20.18.1
[root@docker-agent ~]# npm -v
10.8.2
```

### **3.1.4 安装Git（代码拉取依赖）**

```bash
[root@docker-agent ~]# dnf install -y git
[root@docker-agent ~]# git --version
git version 2.52.1
```

### **3.1.5 组件整体验证**

四条命令全部通过，才能进第 4 章：

```bash
# 依次执行以下命令，均无报错、输出版本信息即正常
[root@docker-agent ~]# java -version 2>&1 | head -1
openjdk version "17.0.21.1" 2026-11-17 LTS
[root@docker-agent ~]# mvn -v | head -1
Apache Maven 3.9.16 (2bdd9fddda4b155ebf8000e807eb73fd829a51d5)
[root@docker-agent ~]# node -v
v20.18.1
[root@docker-agent ~]# git --version
git version 2.52.1
[root@docker-agent ~]# docker version | grep Version
 Version:           29.10.2
```

## **3.2 GitLab服务器（192.168.44.24）部署**

### **3.2.1 拉取GitLab镜像并启动容器**

```bash
# 拉取镜像（CE 社区版即可）
[root@gitlab ~]# docker pull gitlab/gitlab-ce:16.0.0-ce.0

# 创建数据目录
[root@gitlab ~]# mkdir -p /srv/gitlab/{config,logs,data}

# 启动容器（2222 映射容器 22，避免和宿主 ssh 冲突）
[root@gitlab ~]# docker run -d --name gitlab --restart always \
    --hostname gitlab \
    -p 443:443 -p 80:80 -p 2222:22 \
    -v /srv/gitlab/config:/etc/gitlab \
    -v /srv/gitlab/logs:/var/log/gitlab \
    -v /srv/gitlab/data:/var/opt/gitlab \
    gitlab/gitlab-ce:16.0.0-ce.0

# 查看启动状态（首次启动 3-5 分钟，等 healthy）
[root@gitlab ~]# docker ps --filter name=gitlab
CONTAINER ID   IMAGE                        STATUS                   PORTS                                   NAMES
a1b2c3d4e5f6   gitlab/gitlab-ce:16.0.0-ce.0 Up 5 minutes (healthy)   0.0.0.0:80->80/tcp, 0.0.0.0:443->443/tcp  gitlab

# 获取初始 root 密码（24 小时后自动删除该文件）
[root@gitlab ~]# docker exec -it gitlab grep 'Password:' /etc/gitlab/initial_root_password
Password: xxxxxxxxxxxxxxxxxxxxxxxx
```

### **3.2.2 网页端初始化与验证**

浏览器访问 `http://192.168.44.24`，用 `root` + 上面取到的密码登录，随后：

1. 首次登录强制改密，改成符合复杂度要求的密码并记录
2. 关闭注册：Admin Area → Settings → General → Sign-up restrictions → 取消 `Sign-up enabled`
3. 新建项目 `jeepay`（Visibility Level 选 Private，自己做作品集可留 Public 但要去掉真实密码）

```bash
# 命令行验证 GitLab 是否可用
[root@gitlab ~]# curl -s -o /dev/null -w "%{http_code}\n" http://192.168.44.24/
200
```

GitLab 登录页（中文界面，v16 新版 UI）：

![GitLab 登录页](../images/image-07-gitlab-login.png)

> 若外网访问不通但本机 `curl 127.0.0.1` 返回 200，多半是 firewalld 拦了 80。生产环境应放行端口；实验环境也可以直接用 SSH 隧道绕开，不必改防火墙：
> `ssh -N -L 18080:127.0.0.1:80 root@192.168.44.24`，然后浏览器访问 `http://127.0.0.1:18080`。

## **3.3 Jenkins服务器（192.168.44.23）部署**

### **3.3.1 拉取Jenkins镜像并启动容器**

```bash
# 拉取 LTS 镜像
[root@jenkins ~]# docker pull jenkins/jenkins:2.426.3-lts

# 启动容器，挂载宿主机 docker.sock（流水线内要构建镜像）
[root@jenkins ~]# mkdir -p /srv/jenkins
[root@jenkins ~]# docker run -d --name jenkins --restart always \
    -p 8080:8080 -p 50000:50000 \
    -v /srv/jenkins:/var/jenkins_home \
    -v /var/run/docker.sock:/var/run/docker.sock \
    -v /usr/bin/docker:/usr/bin/docker \
    -u root \
    jenkins/jenkins:2.426.3-lts

# 获取初始管理员密码
[root@jenkins ~]# docker exec jenkins cat /var/jenkins_home/secrets/initialAdminPassword
1a2b3c4d5e6f7g8h9i0j

# 验证容器内能否调用 docker
[root@jenkins ~]# docker exec -it jenkins docker version | grep Version
 Version:           29.10.2
```

三个参数说明：

| 参数 | 作用 | 不加的后果 |
| --- | --- | --- |
| `-v /var/run/docker.sock` | 容器内可以直接操作宿主 docker | 流水线里 `docker build` 报 `Cannot connect to the Docker daemon` |
| `-v /usr/bin/docker` | 容器内没有 docker 客户端，需借宿主的 | 同上 |
| `-u root` | 以 root 运行，避免 socket 权限问题 | 报 `permission denied while trying to connect` |

浏览器访问 `http://192.168.44.23:8080`，粘贴初始密码 → 选择「安装推荐的插件」→ 创建管理员账号。插件与工具配置在第 6.1 节。

![Jenkins 登录页](../images/image-08-jenkins-login.png)

## **3.4 Harbor服务器（192.168.44.30）部署**

### **3.4.1 安装Docker-Compose（Harbor依赖）**

Rocky 9 上的 Docker 已自带 compose 插件，但要兼容 Harbor 官方安装脚本，额外装一个独立二进制：

```bash
# 下载 Docker-Compose 2.x 二进制
[root@harbor ~]# curl -SL -o /usr/local/bin/docker-compose \
    https://mirrors.aliyun.com/docker-ce/linux/centos/9/x86_64/stable/Packages/docker-compose-plugin.rpm 2>/dev/null

# 或直接用官方源下载二进制包（推荐）
[root@harbor ~]# wget -O /usr/local/bin/docker-compose \
    https://github.com/docker/compose/releases/download/v2.20.2/docker-compose-linux-x86_64

# 赋予执行权限
[root@harbor ~]# chmod +x /usr/local/bin/docker-compose

# 验证安装成功（输出版本信息即正常）
[root@harbor ~]# docker-compose version
Docker Compose version v2.20.2
```

> GitHub 直连不稳定时，可把地址换成 `https://get.daocloud.io/docker/compose/releases/download/v2.20.2/docker-compose-linux-x86_64`，或者直接用 `docker compose`（插件版）执行后续的 Harbor 安装脚本。

### **3.4.2 部署并配置Harbor**

```bash
# 下载 Harbor 2.8.3 离线安装包（避免在线安装卡顿）
[root@harbor ~]# cd /opt
[root@harbor ~]# wget https://github.com/goharbor/harbor/releases/download/v2.8.3/harbor-offline-installer-v2.8.3.tgz

# 解压安装包到指定目录
[root@harbor ~]# tar -zxf harbor-offline-installer-v2.8.3.tgz -C /opt
[root@harbor ~]# cd /opt/harbor

# 复制配置文件模板（修改模板副本，保留原文件）
[root@harbor ~]# cp harbor.yml.tmpl harbor.yml

# 编辑配置文件，核心只改 1 处：hostname 改成 Harbor 服务器 IP
[root@harbor ~]# vim harbor.yml
hostname: 192.168.44.30     # 原来写的是 reg.mydomain.com
# https:                    # 实验环境不用 https，整段注释掉
#   port: 443
harbor_admin_password: Harbor12345   # 管理员初始密码，记下来

# 执行安装脚本（会自动 docker-compose up 起 9 个容器）
[root@harbor ~]# ./install.sh --with-trivy
[Step 0]: checking if docker is installed ... ✔
[Step 1]: checking docker-compose is installed ... ✔
[Step 2]: loading Harbor images ... ✔
[Step 3]: preparing environment ... ✔
[Step 4]: preparing harbor configs ... ✔
[Step 5]: starting Harbor ... ✔
✔ ----Harbor has been installed and started successfully.----

# 查看Harbor所有容器运行状态（全部 Up 即正常）
[root@harbor ~]# docker compose ps
NAME                IMAGE                         STATUS
harbor-core         goharbor/harbor-core:v2.8.3   Up (healthy)
harbor-db           goharbor/harbor-db:v2.8.3     Up (healthy)
harbor-jobservice   goharbor/harbor-jobservice    Up (healthy)
harbor-log          goharbor/harbor-log:v2.8.3    Up (healthy)
harbor-portal       goharbor/harbor-portal        Up (healthy)
nginx               goharbor/nginx:v2.8.3         Up (healthy)
redis               goharbor/redis-photon         Up (healthy)
registry            goharbor/registry-photon      Up (healthy)
registryctl         goharbor/harbor-registryctl   Up (healthy)
```

### **3.4.3 网页端验证Harbor**

浏览器访问 `http://192.168.44.30`，用 `admin` / `Harbor12345` 登录：

1. 新建项目 `jeepay`，访问级别选 Public（减少节点拉取时的认证配置）
2. 记下项目名，后续镜像地址为 `192.168.44.30/jeepay/jeepay-manager:tag`
3. 建议再建一个机器人账号给 Jenkins 用，不要直接用 admin 推镜像

```bash
# 命令行验证：登录并推送一个测试镜像
[root@docker-agent ~]# docker login 192.168.44.30 -u admin -p Harbor12345
WARNING! Using --password via the CLI is insecure. Use --password-stdin.
Login Succeeded

[root@docker-agent ~]# docker tag hello-world 192.168.44.30/jeepay/test:1.0
[root@docker-agent ~]# docker push 192.168.44.30/jeepay/test:1.0
1.0: digest: sha256:xxx size: 525
```

能 push 成功，说明 `insecure-registries` 配置正确、账号权限正常。

Harbor 登录页（v2.8 新版 UI，默认启用 HTTPS，自签证书浏览器会提示风险）：

![Harbor 登录页](../images/image-09-harbor-login.png)

> Harbor 默认把 80 端口的请求 308 跳到 443，所以 `curl http://192.168.44.30` 会看到重定向。用 `curl -k https://192.168.44.30` 或浏览器接受证书后才能访问，这是设计如此，不是配置错了。

## **3.5 K8s集群验证（复用已有环境，无需重新搭建）**

本环境为 kubeadm 三节点集群，容器运行时是 **cri-dockerd**（`docker://29.x`）。这个信息很关键：**宿主机 docker 里 `docker load` 过的镜像，Pod 可以直接用，不需要私有仓库中转**。

### **3.5.1 节点状态验证（Master节点192.168.44.25执行）**

```bash
[root@k8s-master ~]# kubectl get nodes -o wide
NAME         STATUS   ROLES           AGE    VERSION    INTERNAL-IP     CONTAINER-RUNTIME
k8s-master   Ready    control-plane   251d   v1.32.13   192.168.44.25   docker://29.3.1
k8s-node1    Ready    <none>          251d   v1.32.13   192.168.44.26   docker://29.3.1
k8s-node2    Ready    <none>          251d   v1.32.13   192.168.44.27   docker://29.3.1

[root@k8s-master ~]# kubectl get nodes -o custom-columns=NAME:.metadata.name,TAINTS:.spec.taints,MEM:.status.allocatable.memory,CPU:.status.allocatable.cpu
NAME         TAINTS                                                               MEM         CPU
k8s-master   [map[effect:NoSchedule key:node-role.kubernetes.io/control-plane]]   7734868Ki   4
k8s-node1    <none>                                                               3612252Ki   4
k8s-node2    <none>                                                               3612268Ki   2
```

### **3.5.2 核心组件状态验证（Master节点192.168.44.25执行）**

```bash
[root@k8s-master ~]# kubectl get pods -n kube-system
NAME                                       READY   STATUS    RESTARTS   AGE
calico-kube-controllers-xxx                1/1     Running   0          251d
calico-node-xxxxx                          1/1     Running   0          251d
coredns-xxxxx                              1/1     Running   0          251d
etcd-k8s-master                            1/1     Running   0          251d
kube-apiserver-k8s-master                  1/1     Running   0          251d
kube-controller-manager-k8s-master         1/1     Running   0          251d
kube-proxy-xxxxx                           1/1     Running   0          251d
kube-scheduler-k8s-master                  1/1     Running   0          251d

# 确认 kube-proxy 工作模式（影响 NodePort 的访问方式）
[root@k8s-master ~]# kubectl -n kube-system get cm kube-proxy -o yaml | grep "mode:"
    mode: ipvs

# 确认存储类（jeepay 的 MySQL/Redis/MQ 都需要 PVC）
[root@k8s-master ~]# kubectl get sc
NAME                   PROVISIONER             RECLAIMPOLICY   VOLUMEBINDINGMODE
local-path (default)   rancher.io/local-path   Delete          WaitForFirstConsumer

# 确认 Ingress 控制器（没有则用 NodePort 暴露前端）
[root@k8s-master ~]# kubectl get ingressclass
```

三处确认结论：

| 检查项 | 本环境结果 | 对部署的影响 |
| --- | --- | --- |
| 容器运行时 | cri-dockerd | 镜像可 `docker load` 分发，不必搭私有仓库 |
| kube-proxy 模式 | ipvs | **NodePort 只能用节点 IP 访问，`127.0.0.1` 永远不通** |
| 存储类 | 需自行安装 local-path | 详见 7.1 与 8.2 |

---

# **4. 本地jeepay代码验证**

上流水线之前先在本地跑通一次。这一步的价值在于：**把代码问题和环境问题彻底分开**。本地能跑、流水线跑不通，那就是 CI 配置问题；本地就跑不通，先别怀疑 Jenkins。

## **4.1 本地环境准备（Windows为例，macOS操作类似）**

### **4.1.1 安装JDK 17**

```powershell
# 方式一：用 winget（Win10 1809+ / Win11）
winget install --id EclipseAdoptium.Temurin.17.JDK -e

# 方式二：到 adoptium.net 下载 msi 安装包手动安装

# 验证（注意：版本必须是 17，不是 8，不是 21）
PS C:\> java -version
openjdk version "17.0.13" 2024-10-15
OpenJDK Runtime Environment Temurin-17.0.13+11 (build 17.0.13+11)

# 配置 JAVA_HOME
PS C:\> [Environment]::SetEnvironmentVariable("JAVA_HOME","C:\Program Files\Eclipse Adoptium\jdk-17.0.13.11-hotspot","User")
PS C:\> echo $env:JAVA_HOME
```

> 存量依赖里有部分 jar 是按 Java 17 编译的（`spring-beans-6.1.16.jar` 就是），用 JDK 8 会直接报 `类文件具有错误的版本 61.0, 应为 52.0`。看到这个错误不是 jar 坏了，是编译器版本低了。

### **4.1.2 安装Maven 3.9.16**

```powershell
# 下载并解压
PS C:\> cd C:\
PS C:\> Invoke-WebRequest -Uri "https://mirrors.aliyun.com/apache/maven/maven-3/3.9.16/binaries/apache-maven-3.9.16-bin.zip" -OutFile maven.zip
PS C:\> Expand-Archive maven.zip -DestinationPath C:\
PS C:\> [Environment]::SetEnvironmentVariable("Path","C:\apache-maven-3.9.16\bin;" + $env:Path,"User")

# 配置阿里云镜像（编辑 C:\Users\<用户名>\.m2\settings.xml）
PS C:\> mvn -v
Apache Maven 3.9.16
Java version: 17.0.13, vendor: Eclipse Adoptium
```

### **4.1.3 安装MySQL 8.0.36 & Redis 6.2.14**

**MySQL安装与配置**

```sql
-- 安装后建库并导入初始化脚本
mysql -uroot -p
CREATE DATABASE jeepaydb DEFAULT CHARACTER SET utf8mb4 COLLATE utf8mb4_general_ci;
CREATE USER 'jeepay'@'%' IDENTIFIED BY '你的应用密码';
GRANT ALL PRIVILEGES ON jeepaydb.* TO 'jeepay'@'%';
FLUSH PRIVILEGES;

-- 导入表结构与初始数据（顺序不能反）
SOURCE D:/project/jeepay/docs/sql/init.sql;
SOURCE D:/project/jeepay/docs/sql/patch.sql;

-- 验证：应为 23 张表
SELECT COUNT(*) FROM information_schema.tables WHERE table_schema='jeepaydb';
```

**Redis安装与配置**

```bash
# Windows 用 memurai 或 WSL；Linux 直接
redis-server --appendonly yes --requirepass 你的密码
redis-cli -a 你的密码 ping
PONG
```

**RocketMQ 5.3.1（本地可选）**

```bash
# 解压后先起 namesrv，再起 broker
nohup sh bin/mqnamesrv &
nohup sh bin/mqbroker -n localhost:9876 -c conf/broker.conf &
# 注意 broker.conf 里的 brokerIP1 必须是本机可达 IP，写 127.0.0.1 时容器外访问不到
```

> 本地只有单机验证需求时，可以把 MQ 相关配置注释掉，jeepay 的支付主链路不强制依赖 MQ，但回调通知会失效。

### **4.1.4 安装Node.js 20（前端构建）**

```powershell
PS C:\> winget install OpenJS.NodeJS.LTS
PS C:\> node -v
v20.18.1
PS C:\> npm config set registry https://registry.npmmirror.com
PS C:\> npm -v
10.8.2
```

## **4.2 拉取并配置jeepay源码**

### **4.2.1 克隆jeepay源码**

jeepay 分两个仓库：后端 `jeepay`，前端 `jeepay-ui`。两个都要，缺一个只能用别人构建好的旧前端。

```bash
# 后端
D:\project> git clone https://gitee.com/jeequan/jeepay.git
D:\project> cd jeepay
D:\project\jeepay> git log --oneline -1
e1ac908 Merge pull request #141 from jeequan/docs/stable-community-workflow-20261001

# 前端（与本项目平级）
D:\project> git clone https://gitee.com/jeequan/jeepay-ui.git
```

目录结构：

```
jeepay/
├── jeepay-core            公共模型与工具
├── jeepay-service         业务服务层
├── jeepay-components      oss / mq 组件
├── jeepay-manager         运营平台（9217）
├── jeepay-merchant        商户系统（9218）
├── jeepay-payment         支付网关（9216）
├── jeepay-z-codegen       代码生成器
├── conf/                  三个服务的 application.yml
├── docs/sql/              init.sql + patch.sql
├── docker/                broker.conf 等
└── docker-compose.yml
jeepay-ui/
├── jeepay-ui-manager
├── jeepay-ui-merchant
└── jeepay-ui-cashier
```

### **4.2.2 后端配置（IDEA打开项目）**

用 IDEA 打开 `D:\project\jeepay`，等待 Maven 索引完成（首次约 3-5 分钟）。三处关键配置：

**（1）确认 JDK 版本**

File → Project Structure → Project SDK，选 **17**。再检查 Settings → Build → Compiler → Java Compiler，Target bytecode version 应为 17。

**（2）确认 pom 里的版本要求**

```xml
<!-- 根目录 pom.xml -->
<java.version>17</java.version>   <!-- 这一行决定了必须用 JDK 17 -->
<release>${java.version}</release>
```

**（3）修改 application.yml（三个服务各一份）**

```yaml
# conf/payment/application.yml 关键片段
spring:
  datasource:
    url: jdbc:mysql://mysql:3306/jeepaydb?useUnicode=true&characterEncoding=utf-8&useSSL=false&allowPublicKeyRetrieval=true
    username: jeepay
    password: 你的应用密码
  data:
    redis:
      host: redis
      port: 6379
      password: 你的redis密码
rocketmq:
  name-server: rocketmq-namesrv:9876
```

本地调试时把 `mysql` / `redis` / `rocketmq-namesrv` 换成 `localhost`，**上 Docker 与 K8s 时再改回服务名**——这也是为什么 K8s 里的 Service 必须同名，否则这三份配置要维护两套。

### **4.2.3 前端配置（VS Code打开项目）**

用 VS Code 打开 `D:\project\jeepay-ui\jeepay-ui-manager`：

```bash
# 安装依赖（国内务必用镜像源）
D:\project\jeepay-ui\jeepay-ui-manager> npm install --registry=https://registry.npmmirror.com

# 查看后端地址配置位置
D:\project\jeepay-ui\jeepay-ui-manager> type .env.development
VITE_API_BASE_URL=http://localhost:9217
```

三个前端分别启动，端口不同（以各自 vite.config 为准）。

## **4.3 前后端启动与功能验证**

### **4.3.1 启动后端服务（IDEA中）**

依次启动三个 Application 类（顺序不敏感，但都要等 MySQL 就绪）：

```
com.jeequan.jeepay.mgr.JeepayMgrApplication        → 9217
com.jeequan.jeepay.mch.JeepayMchApplication        → 9218
com.jeequan.jeepay.pay.JeepayPayApplication        → 9216
```

启动成功的日志特征：

```
Started JeepayMgrApplication in 71.21 seconds
Tomcat started on port 9217 (http) with context path '/'
RocketMQ integration enabled. applicationName=jeepay-manager, nameServer=rocketmq-namesrv:9876
```

### **4.3.2 启动前端服务（VS Code中）**

```bash
D:\project\jeepay-ui\jeepay-ui-manager> npm run dev
  VITE v5.x  ready in 1200 ms
  Local:   http://localhost:8080/
```

### **4.3.3 核心功能验证**

| 验证项 | 地址 | 预期 |
| --- | --- | --- |
| 运营平台登录 | http://localhost:8080 | 账号 `jeepay`，密码 `jeepay123`（超管） |
| 商户系统登录 | http://localhost:8081 | **需先在运营平台创建商户用户**，默认密码 `jeepay666` |
| 收银台 | http://localhost:8082 | 能打开支付页面，需带商户参数 |
| 数据库 | `SELECT COUNT(*) FROM t_sys_user` | 至少 1 条超管记录 |

| 商户系统登不进去不是 bug。`init.sql` 里只插了运营平台的超管，商户账号必须在运营平台「商户管理 → 新增商户」里创建，创建时的初始密码规则是 `jeepay666`。

运营平台登录页与实际登录后的首页：

![运营平台登录页](../images/image-01-manager-login.png)

![运营平台首页](../images/image-02-manager-home.png)

---

# **5. GitLab代码托管与分支管理**

## **5.1 创建项目**

GitLab 网页端 → New project → Create blank project：

- Project name：`jeepay`
- Visibility：Private
- **不要勾** Initialize repository with a README（否则推送会冲突）

前端仓库同样建一个 `jeepay-ui`。

## **5.2 本地代码上传到GitLab**

```bash
# 打开CMD，进入本地jeepay项目目录
D:\project\jeepay> git remote remove origin    # 移除原有的 gitee 源
D:\project\jeepay> git remote add origin http://192.168.44.24/root/jeepay.git

# 首次上传，先拉取避免冲突
D:\project\jeepay> git pull origin master --allow-unrelated-histories

# 添加所有文件到暂存区
D:\project\jeepay> git add .

# 提交到本地仓库
D:\project\jeepay> git commit -m "feat: jeepay 3.2.0 初始化，本地验证通过"

# 推送本地代码到GitLab远程仓库
D:\project\jeepay> git push -u origin master
Enumerating objects: 1203, done.
Writing objects: 100% (1203/1203), 8.21 MiB | 3.20 MiB/s, done.
To http://192.168.44.24/root/jeepay.git
 * [new branch]      master -> master
```

> 提交前一定要确认 `conf/*/application.yml` 里的数据库密码是占位符或环境变量，**不要把真实密码提交进仓库**——这是代码评审时最容易被挑的一点。

## **5.3 GitLab分支管理（规范版本控制）**

| 分支 | 用途 | 触发行为 |
| --- | --- | --- |
| `master`（或 `main`） | 生产分支，只接受 MR 合入 | 构建 + 推镜像 + 部署生产 |
| `develop` | 集成分支，日常合并目标 | 构建 + 推镜像，不部署 |
| `feature/*` | 功能分支，从 develop 切出 | 只做编译校验，产物不入库 |
| `hotfix/*` | 紧急修复，从 master 切出 | 构建 + 推 + 部署 + 打 tag |
| `release/*` | 版本冻结分支 | 只构建，用于回归测试 |

```bash
# 日常开发流程
git checkout develop && git pull
git checkout -b feature/pay-refund
# ... 改代码 ...
git add . && git commit -m "feat: 支付退款接口"
git push -u origin feature/pay-refund
# 在 GitLab 上发起 MR → develop

# 发布
git checkout master && git pull
git merge --no-ff develop -m "release: v1.0.0"
git tag -a v1.0.0 -m "jeepay v1.0.0 首次上线"
git push origin master --tags
```

保护分支设置：Settings → Repository → Protected branches，把 `master` 设为 `Maintainers` 才能 push、`Developers` 只能 MR，禁止 force push。

## **5.4 Webhook配置（触发Jenkins）**

GitLab 项目 → Settings → Webhooks：

- URL：`http://192.168.44.23:8080/project/jeepay`
- Trigger：勾选 Push events、Merge request events
- Secret token：与 Jenkins 任务里配置的 token 一致
- 若 Jenkins 是 http，必须取消勾选 Enable SSL verification

配好后点 Test → Push events，返回 `HTTP 200` 即通。

---

# **6. Jenkins CI/CD流水线配置**

## **6.1 Jenkins前置配置（关联GitLab、Docker Agent）**

### **6.1.1 安装必备插件**

Manage Jenkins → Plugins → Available plugins，搜索并安装：

| 插件 | 用途 | 不装的后果 |
| --- | --- | --- |
| GitLab | 接收 Webhook、回写构建状态 | 代码 push 后流水线不触发 |
| Git | 拉取代码 | 无法 checkout |
| Pipeline / Workflow Aggregator | 支持 Jenkinsfile 声明式流水线 | 任务类型里没有 Pipeline |
| Docker Pipeline | 流水线内 `docker build/push` | 需要手写 shell 调 docker |
| Kubernetes CLI | `kubectl` 步骤 | 部署阶段要自己拼命令 |
| Blue Ocean | 可视化流水线视图 | 排错时看不到阶段耗时 |
| Build Timestamp | 构建时间戳 | 日志没有时间，排查困难 |

装完重启 Jenkins（`http://192.168.44.23:8080/restart`）。

### **6.1.2 配置Maven、NodeJS环境**

Manage Jenkins → Tools：

| 工具 | 配置项 | 值 |
| --- | --- | --- |
| JDK | Name / JAVA_HOME | `jdk17` / `/usr/lib/jvm/java-17-openjdk` |
| Maven | Name / MAVEN_HOME | `maven3` / `/usr/local/apache-maven-3.9.16` |
| NodeJS | Name / 自动安装 | `node20` / 版本选 20.x |

> 这里的 JDK 必须是 17。选 8 的话，流水线跑到 `mvn package` 就会报 `类文件具有错误的版本 61.0`。

如果是把构建任务派发到 Docker Agent（6.1.4），这些工具也可以只配在 Agent 上，Jenkins 主节点不装。

### **6.1.3 关联GitLab（授权拉取代码）**

**（1）在 GitLab 生成访问令牌**

GitLab → 用户设置 → Access Tokens → 勾 `api`、`read_repository`，生成后记下 token。

**（2）在 Jenkins 添加凭据**

Manage Jenkins → Credentials → System → Global credentials → Add Credentials：

| Kind | ID | 内容 |
| --- | --- | --- |
| Username with password | `gitlab-token` | GitLab 用户名 + 上一步的 token |
| Username with password | `harbor-cred` | Harbor 用户名 + 密码 |
| Secret file | `kubeconfig` | K8s master 的 `/root/.kube/config` |
| Secret text | `gitlab-webhook-token` | Webhook 的 secret token |

**（3）配置 GitLab 服务器连接**

Manage Jenkins → System → GitLab：

- GitLab host URL：`http://192.168.44.24`
- Credentials：选 `gitlab-token`
- 点 Test Connection，显示 `Success` 即通

### **6.1.4 配置Docker Agent构建机（关联Jenkins）**

构建任务放 Agent 上跑，Jenkins 主节点只做调度。

**（1）Agent 上准备环境**

```bash
# Agent 需要能被 Jenkins SSH 免密登录
[root@jenkins ~]# ssh-keygen -t rsa -N "" -f /root/.ssh/id_rsa
[root@jenkins ~]# ssh-copy-id root@192.168.44.10

# Agent 上确认四件套齐全
[root@docker-agent ~]# java -version 2>&1 | head -1
[root@docker-agent ~]# mvn -v | head -1
[root@docker-agent ~]# node -v
[root@docker-agent ~]# docker version | grep Version
```

**（2）Jenkins 添加节点**

Manage Jenkins → Nodes → New Node：

| 配置项 | 值 |
| --- | --- |
| Name | `docker-agent` |
| Number of executors | 2 |
| Remote root directory | `/home/jenkins` |
| Labels | `docker maven node` |
| Usage | Only build jobs with label restrictions |
| Launch method | Launch agents via SSH |
| Host | 192.168.44.10 |
| Credentials | 添加 SSH 用户名密码凭据，ID 填 `agent-ssh` |
| Host Key Verification Strategy | Non verifying verification strategy |

保存后节点状态应变为在线（绿色勾）。

**（3）在流水线里指定节点**

```groovy
pipeline {
    agent { label 'docker maven node' }   // 走 Agent，不占主节点
    ...
}
```

## **6.2 编写统一Jenkinsfile及相关配置文件（提交到GitLab）**

在 jeepay 仓库根目录新建 `Jenkinsfile`（仓库里已有 `ci/Jenkinsfile`，可直接引用），提交到 GitLab。

### **6.2.1 Jenkinsfile 全文**

```groovy
pipeline {
    agent { label 'docker maven node' }

    parameters {
        string(name: 'BRANCH',     defaultValue: 'master',                description: '构建分支')
        string(name: 'REGISTRY',   defaultValue: '192.168.44.30/jeepay',  description: '镜像仓库前缀')
        choice(name: 'DEPLOY_ENV', choices: ['k8s', 'docker', 'none'], defaultValue: 'k8s', description: '部署目标')
        booleanParam(name: 'SKIP_TESTS', defaultValue: true,              description: '跳过单元测试')
    }

    environment {
        HARBOR_CRED = credentials('harbor-cred')
        KUBECONFIG  = credentials('kubeconfig')
        NAMESPACE   = 'jeepay'
        APP_LIST    = 'manager merchant payment'
        UI_LIST     = 'manager merchant cashier'
    }

    options {
        timestamps()
        buildDiscarder(logRotator(numToKeepStr: '20'))
        timeout(time: 40, unit: 'MINUTES')
        disableConcurrentBuilds()
    }

    stages {
        stage('Checkout') {
            steps {
                git branch: "${params.BRANCH}",
                    url: 'http://192.168.44.24/root/jeepay.git',
                    credentialsId: 'gitlab-token'
                script {
                    env.TAG = sh(returnStdout: true, script: 'git rev-parse --short=8 HEAD').trim()
                    echo "本次构建版本: ${env.TAG}"
                }
            }
        }

        stage('Build Backend') {
            steps {
                sh 'mvn -B clean install -DskipTests=true -Dmaven.test.skip=true'
            }
            post {
                success {
                    sh 'ls -lh jeepay-manager/target/jeepay-manager.jar jeepay-merchant/target/jeepay-merchant.jar jeepay-payment/target/jeepay-payment.jar'
                }
            }
        }

        stage('Build Frontend') {
            when { expression { params.DEPLOY_ENV != 'none' } }
            steps {
                dir('jeepay-ui') {
                    sh '''
                        for p in manager merchant cashier; do
                          echo ">>> 构建 jeepay-ui-$p"
                          ( cd jeepay-ui-$p && npm ci --registry=https://registry.npmmirror.com && npm run build )
                        done
                    '''
                }
            }
        }

        stage('Build Images') {
            when { expression { params.DEPLOY_ENV != 'none' } }
            steps {
                sh '''
                    set -e
                    for m in $APP_LIST; do
                      docker build --build-arg BASE_IMAGE=eclipse-temurin:17-jre \
                        -t $REGISTRY/jeepay-$m:$TAG -t $REGISTRY/jeepay-$m:latest ./jeepay-$m
                    done
                    for p in $UI_LIST; do
                      docker build --build-arg PLATFORM=$p \
                        -t $REGISTRY/jeepay-ui-$p:$TAG -t $REGISTRY/jeepay-ui-$p:latest ../jeepay-ui
                    done
                '''
            }
        }

        stage('Scan Images') {
            when { expression { params.DEPLOY_ENV != 'none' } }
            steps {
                sh '''
                    set -e
                    command -v trivy >/dev/null 2>&1 || \
                      curl -sfL https://raw.githubusercontent.com/aquasecurity/trivy/main/contrib/install.sh | sh -s -- -b /usr/local/bin
                    for m in $APP_LIST; do
                      trivy image --severity HIGH,CRITICAL --ignore-unfixed \
                        --exit-code 1 --no-progress $REGISTRY/jeepay-$m:$TAG
                    done
                '''
            }
        }

        stage('Push Images') {
            when { expression { params.DEPLOY_ENV != 'none' } }
            steps {
                sh '''
                    set -e
                    echo "$HARBOR_CRED_PSW" | docker login 192.168.44.30 -u "$HARBOR_CRED_USR" --password-stdin
                    for m in $APP_LIST; do
                      docker push $REGISTRY/jeepay-$m:$TAG
                      docker push $REGISTRY/jeepay-$m:latest
                    done
                    for p in $UI_LIST; do
                      docker push $REGISTRY/jeepay-ui-$p:$TAG
                      docker push $REGISTRY/jeepay-ui-$p:latest
                    done
                '''
            }
        }

        stage('Deploy') {
            when { expression { params.DEPLOY_ENV == 'k8s' } }
            steps {
                sh '''
                    set -e
                    for m in $APP_LIST; do
                      kubectl -n $NAMESPACE set image deploy/$m $m=$REGISTRY/jeepay-$m:$TAG
                    done
                    for p in $UI_LIST; do
                      kubectl -n $NAMESPACE set image deploy/ui-$p $p=$REGISTRY/jeepay-ui-$p:$TAG
                    done
                    for m in $APP_LIST; do
                      kubectl -n $NAMESPACE rollout status deploy/$m --timeout=240s
                    done
                '''
            }
        }

        stage('Smoke Test') {
            when { expression { params.DEPLOY_ENV != 'none' } }
            steps {
                script {
                    def base = params.DEPLOY_ENV == 'k8s' ? 'http://192.168.44.26' : 'http://127.0.0.1'
                    def ports = params.DEPLOY_ENV == 'k8s' ? [30226, 30227, 30228] : [9226, 9227, 9228]
                    for (p in ports) {
                        def code = sh(returnStdout: true,
                                      script: "curl -s -o /dev/null -w '%{http_code}' -m 10 ${base}:${p}/").trim()
                        echo "端口 ${p} 返回 ${code}"
                        if (code != '200') { error("冒烟失败：${base}:${p} 返回 ${code}") }
                    }
                }
            }
        }
    }

    post {
        failure {
            echo '流水线失败，开始回滚'
            sh '''
                set +e
                if [ "$DEPLOY_ENV" = "k8s" ]; then
                  for m in $APP_LIST; do
                    kubectl -n $NAMESPACE rollout undo deploy/$m
                    kubectl -n $NAMESPACE rollout status deploy/$m --timeout=180s
                  done
                fi
            '''
        }
        success { echo "版本 ${env.TAG} 发布成功" }
        always  { cleanWs() }
    }
}
```

### **6.2.2 各阶段设计说明**

| 阶段 | 关键设计 | 为什么这么做 |
| --- | --- | --- |
| Checkout | 取 `git rev-parse --short=8 HEAD` 作镜像 tag | 用 commit 哈希而非 `latest`，回滚和排错时能定位版本 |
| Build Backend | `install` 而非 `package` | 多模块工程中途失败时，`-rf :模块名` 续建才有意义 |
| Build Images | 显式传 `--build-arg BASE_IMAGE` | 上游 Dockerfile 默认基础镜像是 arm64，x86 上会报 `exec format error` |
| Scan Images | Trivy `--exit-code 1` | 有高危漏洞直接断流水线，不让带病镜像进仓库 |
| Push Images | 双 tag（哈希 + latest） | 哈希用于回滚，latest 只做别名 |
| Deploy | `set image` + `rollout status` | 滚动更新，等待完成才算成功；`rollout status` 超时会失败 |
| Smoke Test | 三个前端入口断言 200 | 后端健康不等于页面可用，nginx 到后端不通也会 502 |
| post.failure | 自动 `rollout undo` | 冒烟失败自动回滚到上一个 revision |

### **6.2.3 运行统一流水线并验证**

**（1）创建 Pipeline 任务**

New Item → Pipeline → 名称 `jeepay-cicd`：

- Definition：Pipeline script from SCM
- SCM：Git，Repository URL `http://192.168.44.24/root/jeepay.git`，Credentials 选 `gitlab-token`
- Branch Specifier：`*/master`
- Script Path：`Jenkinsfile`

**（2）首次构建**

点 Build with Parameters，参数保持默认，开始构建。正常日志顺序：

```
[Pipeline] stage (Checkout)
本次构建版本: 090c89e8
[Pipeline] stage (Build Backend)
[INFO] BUILD SUCCESS
[INFO] Total time:  03:13 min
[Pipeline] stage (Build Images)
Successfully tagged 192.168.44.30/jeepay/jeepay-manager:090c89e8
[Pipeline] stage (Push Images)
090c89e8: digest: sha256:xxxx size: 1573
[Pipeline] stage (Deploy)
deployment "manager" successfully rolled out
[Pipeline] stage (Smoke Test)
端口 30227 返回 200
Finished: SUCCESS
```

**（3）验证镜像已入 Harbor**

```bash
[root@harbor ~]# curl -s -u admin:Harbor12345 \
  "http://192.168.44.30/api/v2.0/projects/jeepay/repositories?page_size=20" | head -c 300
```

或直接在 Harbor 网页看 `jeepay` 项目下应有 6 个仓库，每个至少 2 个 tag。

**（4）验证部署已更新**

```bash
[root@k8s-master ~]# kubectl -n jeepay get deploy -o custom-columns=NAME:.metadata.name,IMAGE:.spec.template.spec.containers[0].image
manager    192.168.44.30/jeepay/jeepay-manager:090c89e8
payment    192.168.44.30/jeepay/jeepay-payment:090c89e8
```

**（5）制造一次失败，验证回滚**

故意把冒烟端口改错，或在 K8s 里把 deployment 镜像改成不存在的 tag，观察 `post.failure` 是否触发 `rollout undo`：

```bash
# 手动制造失败
kubectl -n jeepay set image deploy/payment payment=192.168.44.30/jeepay/jeepay-payment:notexist
kubectl -n jeepay rollout status deploy/payment --timeout=60s
# 触发回滚
kubectl -n jeepay rollout undo deploy/payment
kubectl -n jeepay get pods | grep payment
```

回滚演练是上线前必做项，不演练过的回滚等于没有。

---

# **7. 容器化部署 jeepay 项目**

本章给两条路线：**Docker Compose 单机**（7.2）用于快速验证与演示，**K8s 集群**（7.3-7.5）用于生产形态。两条路线共用同一批镜像和同一份 `application.yml`。

## **7.1 前置准备（Master节点执行）**

### **7.1.1 创建命名空间与密钥**

```bash
[root@k8s-master ~]# kubectl create namespace jeepay
namespace/jeepay created

# 密钥不走 YAML 提交，直接由命令生成（详见 12.4）
[root@k8s-master ~]# kubectl -n jeepay create secret generic jeepay-db \
    --from-literal=MYSQL_ROOT_PASSWORD="$(openssl rand -base64 24)" \
    --from-literal=MYSQL_USER=jeepay \
    --from-literal=MYSQL_PASSWORD="$(openssl rand -base64 24)"
secret/jeepay-db created

[root@k8s-master ~]# kubectl -n jeepay get secret jeepay-db -o jsonpath='{.data}' | head -c 120
```

> 密钥直接手写在 YAML 里提交仓库，是代码评审的必挂项。仓库里只保留 `01-secret.example.yaml` 占位文件，真实文件在 `.gitignore` 中。

### **7.1.2 安装存储插件（本集群原本没有 StorageClass）**

```bash
[root@k8s-master ~]# kubectl apply -f k8s/02-local-path.yaml
namespace/local-path-storage created
serviceaccount/local-path-provisioner-service-account created
clusterrole.rbac.authorization.k8s.io/local-path-provisioner-role created
clusterrolebinding.rbac.authorization.k8s.io/local-path-provisioner-bind created
configmap/local-path-config created
deployment.apps/local-path-provisioner created
storageclass.storage.k8s.io/local-path created

[root@k8s-master ~]# kubectl get sc
NAME                   PROVISIONER             RECLAIMPOLICY   VOLUMEBINDINGMODE
local-path (default)   rancher.io/local-path   Delete          WaitForFirstConsumer
```

**这里有两个必踩的坑，一次踩完写好，后面不再出现**：

```bash
# 坑1：v0.0.30 要求 ConfigMap 里必须有 helperPod.yaml
# 报错：invalid empty flag helper-pod-file and it also does not exist at
#       ConfigMap local-path-storage/local-path-config with err: helperPod.yaml is not exist
[root@k8s-master ~]# kubectl -n local-path-storage get cm local-path-config -o json \
  | python3 -c "
import json,sys
d=json.load(sys.stdin)
d['data']['helperPod.yaml']='apiVersion: v1\nkind: Pod\nmetadata:\n  name: helper-pod\nspec:\n  containers:\n  - name: helper-pod\n    image: busybox\n'
print(json.dumps(d))
" | kubectl apply -f -

# helper pod 用的 busybox 必须已在各节点存在
[root@k8s-master ~]# docker pull busybox && for n in 192.168.44.26 192.168.44.27; do
  docker save busybox | ssh root@$n docker load; done

# 坑2：ClusterRole 缺 pods create 权限
# 报错：failed to provision volume with StorageClass "local-path":
#       pods is forbidden: User "system:serviceaccount:local-path-storage:..." cannot create resource "pods"
[root@k8s-master ~]# kubectl patch clusterrole local-path-provisioner-role --type json -p \
  '[{"op":"add","path":"/rules/-","value":{"apiGroups":[""],"resources":["pods"],"verbs":["create","delete","patch","update"]}}]'

[root@k8s-master ~]# kubectl -n local-path-storage delete pod -l app=local-path-provisioner
[root@k8s-master ~]# kubectl -n local-path-storage get pods
NAME                                     READY   STATUS    RESTARTS   AGE
local-path-provisioner-db57f5f9c-wv2x8   1/1     Running   0          27s
```

### **7.1.3 准备镜像与配置**

镜像来源有三种，按环境选一种：

| 方式 | 命令 | 适用 |
| --- | --- | --- |
| Harbor 拉取 | `docker pull 192.168.44.30/jeepay/jeepay-manager:tag` | 已跑通第 6 章流水线 |
| 节点导入 | `docker save img \| ssh node docker load` | 无私有仓库，cri-dockerd 运行时 |
| 本地构建 | `bash scripts/build-images.sh` | 单机调试 |

```bash
# 无仓库时，把 6 个业务镜像 + 3 个中间件镜像灌到两个 worker
[root@k8s-master ~]# bash k8s/09-images.sh
  mysql:8 -> 192.168.44.26
  mysql:8 -> 192.168.44.27
  swr.cn-south-1.myhuaweicloud.com/jeepay/redis:6.2.14 -> 192.168.44.26
  ...
分发完成
```

## **7.2 方式一：Docker Compose 单机部署**

适合快速验证、演示、给面试官看效果。一条命令起 10 个容器。

### **7.2.1 镜像准备与两处必改**

**第一处：基础镜像架构**。上游 Dockerfile 的 `ARG BASE_IMAGE` 指向华为云 SWR，那份镜像是 **arm64**，x86 机器直接构建会报 `exec /bin/sh: exec format error`：

```bash
[root@docker-agent ~]# docker image inspect swr.cn-south-1.myhuaweicloud.com/jeepay/eclipse-temurin:17-jre \
    --format '{{.Os}}/{{.Architecture}}'
linux/arm64
[root@docker-agent ~]# docker image inspect mysql:8 --format '{{.Os}}/{{.Architecture}}'
linux/amd64
```

**第二处：MySQL 镜像**。同样来自 SWR 的 `jeepay/mysql:8` 也是 arm64，必须换成官方：

```bash
# .env 增加一行，覆盖 compose 里的默认值
[root@docker-agent ~]# cd /opt/jeepay && printf 'MYSQL_IMAGE=mysql:8\n' > .env
```

### **7.2.2 构建与启动**

```bash
# 1) 后端编译（JDK 17）
[root@docker-agent jeepay]# mvn clean install -DskipTests -Dmaven.test.skip=true
[INFO] BUILD SUCCESS
[INFO] Total time:  03:13 min

# 2) 三个后端镜像
[root@docker-agent jeepay]# for m in manager merchant payment; do
    docker build --build-arg BASE_IMAGE=eclipse-temurin:17-jre -t jeepay-$m:latest ./jeepay-$m
  done
Successfully tagged jeepay-manager:latest
Successfully tagged jeepay-merchant:latest
Successfully tagged jeepay-payment:latest

# 3) 三个前端镜像
[root@docker-agent jeepay-ui]# for p in manager merchant cashier; do
    docker build --build-arg PLATFORM=$p -t jeepay-ui-$p:latest .
  done

# 4) 启动（10 个容器）
[root@docker-agent jeepay]# docker compose up -d
[+] Running 10/10
 ✔ Container jeepay-mysql            Healthy
 ✔ Container jeepay-redis            Healthy
 ✔ Container jeepay-rocketmq-namesrv Healthy
 ✔ Container jeepay-rocketmq-broker  Healthy
 ✔ Container jeepay-manager          Healthy
 ✔ Container jeepay-merchant         Healthy
 ✔ Container jeepay-payment          Healthy
 ✔ Container jeepay-ui-manager       Started
 ✔ Container jeepay-ui-merchant      Started
 ✔ Container jeepay-ui-payment       Started

# 5) 状态确认
[root@docker-agent jeepay]# docker compose ps
NAME                     STATUS                   PORTS
jeepay-manager           Up 2 minutes (healthy)   0.0.0.0:9217->9217/tcp
jeepay-merchant          Up 2 minutes (healthy)   0.0.0.0:9218->9218/tcp
jeepay-mysql             Up 2 minutes (healthy)   0.0.0.0:13306->3306/tcp
jeepay-payment           Up 2 minutes (healthy)   0.0.0.0:9216->9216/tcp
jeepay-redis             Up 2 minutes (healthy)   0.0.0.0:6380->6379/tcp
jeepay-rocketmq-broker   Up 2 minutes (healthy)   0.0.0.0:10909-10912->10909-10912/tcp
jeepay-rocketmq-namesrv  Up 2 minutes (healthy)   0.0.0.0:9876->9876/tcp
jeepay-ui-manager        Up 2 minutes             0.0.0.0:9227->80/tcp
jeepay-ui-merchant       Up 2 minutes             0.0.0.0:9228->80/tcp
jeepay-ui-payment        Up 2 minutes             0.0.0.0:9226->80/tcp
```

### **7.2.3 部署验证**

```bash
# 1) 数据库自动初始化（应为 23 张表）
[root@docker-agent jeepay]# docker exec jeepay-mysql mysql -uroot -p"$MYSQL_ROOT_PASSWORD" \
  -N -e "select count(*) from information_schema.tables where table_schema='jeepaydb';"
23

# 2) 超管账号存在
[root@docker-agent jeepay]# docker exec jeepay-mysql mysql -uroot -p"$MYSQL_ROOT_PASSWORD" \
  -N -e "select login_username from jeepaydb.t_sys_user;"
jeepay

# 3) 页面可访问
[root@docker-agent jeepay]# for p in 9226 9227 9228; do
    printf "%s -> " $p; curl -s -o /dev/null -w "%{http_code}\n" http://127.0.0.1:$p/; done
9226 -> 200
9227 -> 200
9228 -> 200

# 4) 后端日志无异常
[root@docker-agent jeepay]# docker logs --tail 5 jeepay-manager | grep -E "Started|ERROR"
2026-12-11 15:22:22.685 INFO Started JeepayMgrApplication in 71.21 seconds
```

浏览器访问 `http://192.168.44.10:9227`，用 `jeepay` / `jeepay123` 登录。

### **7.2.4 常用运维命令**

```bash
docker compose restart manager            # 重启单个服务
docker compose logs -f payment            # 跟踪日志
docker compose down                       # 停止并删除容器（保留数据卷）
docker compose down -v                    # 连数据卷一起删（数据清空，慎用）
docker exec -it jeepay-mysql bash         # 进入容器
docker exec jeepay-mysql mysqldump -uroot -p"$PWD" --databases jeepaydb > backup.sql  # 备份
```

## **7.3 方式二：K8s部署 - 中间件**

### **7.3.1 创建ConfigMap（配置环境变量，统一管理配置）**

jeepay 的三个服务读 `application.yml`，配置项较多（数据源、Redis、MQ、OSS），用 ConfigMap 注入：

```bash
# 由仓库里的 conf 目录直接生成，避免手抄
[root@k8s-master jeepay]# for s in manager merchant payment; do
    kubectl -n jeepay create configmap ${s}-conf \
      --from-file=application.yml=conf/${s}/application.yml \
      --dry-run=client -o yaml | kubectl apply -f -
  done
configmap/manager-conf created
configmap/merchant-conf created
configmap/payment-conf created

# 数据库初始化脚本（110K，未超过 ConfigMap 1MB 限制）
[root@k8s-master jeepay]# kubectl -n jeepay create configmap jeepay-sql \
    --from-file=init.sql=docs/sql/init.sql \
    --from-file=patch.sql=docs/sql/patch.sql \
    --dry-run=client -o yaml | kubectl apply -f -
configmap/jeepay-sql created

[root@k8s-master jeepay]# kubectl -n jeepay get cm
NAME                  DATA   AGE
jeepay-sql            2      10s
manager-conf          1      10s
merchant-conf         1      10s
payment-conf          1      10s
```

### **7.3.2 创建Deployment/StatefulSet（部署中间件容器）**

MySQL 有状态，用 StatefulSet + PVC；Redis 与 RocketMQ namesrv 无状态，用 Deployment；broker 有状态，用 StatefulSet。

```yaml
# k8s/03-mysql.yaml 节选
apiVersion: apps/v1
kind: StatefulSet
metadata:
  name: mysql
  namespace: jeepay
spec:
  serviceName: mysql
  replicas: 1
  selector:
    matchLabels: {app: mysql}
  template:
    metadata:
      labels: {app: mysql}
    spec:
      containers:
        - name: mysql
          image: mysql:8
          imagePullPolicy: IfNotPresent
          env:
            - name: LANG
              value: C.UTF-8
            - name: MYSQL_ROOT_PASSWORD
              valueFrom: {secretKeyRef: {name: jeepay-db, key: MYSQL_ROOT_PASSWORD}}
            - name: MYSQL_DATABASE
              value: jeepaydb
            - name: MYSQL_USER
              valueFrom: {secretKeyRef: {name: jeepay-db, key: MYSQL_USER}}
            - name: MYSQL_PASSWORD
              valueFrom: {secretKeyRef: {name: jeepay-db, key: MYSQL_PASSWORD}}
          ports:
            - name: mysql
              containerPort: 3306
          readinessProbe:
            exec:
              command: ["bash", "-c", "mysqladmin ping -h 127.0.0.1 -uroot -p$MYSQL_ROOT_PASSWORD --silent"]
            initialDelaySeconds: 25
            periodSeconds: 10
            failureThreshold: 12
          volumeMounts:
            - {name: data, mountPath: /var/lib/mysql}
            - {name: sql, mountPath: /docker-entrypoint-initdb.d}
      volumes:
        - name: sql
          configMap: {name: jeepay-sql}
  volumeClaimTemplates:
    - metadata: {name: data}
      spec:
        accessModes: ["ReadWriteOnce"]
        storageClassName: local-path
        resources: {requests: {storage: 5Gi}}
```

```bash
[root@k8s-master jeepay]# kubectl apply -f k8s/03-mysql.yaml
service/mysql created
statefulset.apps/mysql created

[root@k8s-master jeepay]# kubectl -n jeepay get pods,pvc
NAME          READY   STATUS    RESTARTS   AGE
pod/mysql-0   0/1     Pending   0          15s
NAME             STATUS    VOLUME    CAPACITY   ACCESS MODES
data-mysql-0     Bound     pvc-xxx   5Gi        RWO
```

PVC 从 Pending 变 Bound 大约需要 10-30 秒（`WaitForFirstConsumer` 模式要等 Pod 调度后才创建卷）。

Redis 与 RocketMQ 的编排同理，关键点：

| 组件 | 类型 | 关键配置 |
| --- | --- | --- |
| Redis | Deployment + PVC | `command: redis-server --appendonly yes`，数据落 `/data` |
| RocketMQ namesrv | Deployment | `command: sh mqnamesrv`，`HEAP_OPTS=-Xms256m -Xmx256m` |
| RocketMQ broker | StatefulSet + PVC | 挂 `broker.conf`，`brokerIP1=rocketmq-broker`（同名 Service 可解析） |

### **7.3.3 创建Service（暴露中间件，供业务访问）**

```yaml
# Service 名称必须与 application.yml 里的主机名一致
apiVersion: v1
kind: Service
metadata:
  name: mysql
  namespace: jeepay
spec:
  selector: {app: mysql}
  ports:
    - {name: mysql, port: 3306, targetPort: 3306}
---
apiVersion: v1
kind: Service
metadata:
  name: rocketmq-namesrv
  namespace: jeepay
spec:
  selector: {app: rocketmq-namesrv}
  ports:
    - {name: namesrv, port: 9876, targetPort: 9876}
```

```bash
[root@k8s-master jeepay]# kubectl -n jeepay get svc
NAME               TYPE        CLUSTER-IP      PORT(S)
mysql              ClusterIP   10.96.12.34     3306/TCP
redis              ClusterIP   10.96.45.67     6379/TCP
rocketmq-broker    ClusterIP   10.96.78.90     10909/TCP,10911/TCP,10912/TCP
rocketmq-namesrv   ClusterIP   10.96.23.45     9876/TCP
```

> 集群内 DNS 解析 `mysql` 会得到 `mysql.jeepay.svc.cluster.local`，与 `application.yml` 里写的主机名完全对应，**配置零改动**。

## **7.4 方式二：K8s部署 - 业务服务**

### **7.4.1 后端 Deployment 的三个关键设计**

```yaml
# k8s/06-apps.yaml 节选（manager）
apiVersion: apps/v1
kind: Deployment
metadata:
  name: manager
  namespace: jeepay
spec:
  replicas: 2
  strategy:
    type: Recreate
  selector:
    matchLabels: {app: manager}
  template:
    metadata:
      labels: {app: manager}
    spec:
      automountServiceAccountToken: false
      initContainers:
        - name: wait-mysql
          image: mysql:8
          command: ["bash", "-c", "until mysqladmin ping -hmysql -uroot -p$MYSQL_ROOT_PASSWORD --silent; do echo waiting mysql; sleep 3; done"]
          env:
            - name: MYSQL_ROOT_PASSWORD
              valueFrom: {secretKeyRef: {name: jeepay-db, key: MYSQL_ROOT_PASSWORD}}
      containers:
        - name: manager
          image: 192.168.44.30/jeepay/jeepay-manager:090c89e8
          imagePullPolicy: IfNotPresent
          ports:
            - {name: http, containerPort: 9217}
          readinessProbe:
            tcpSocket: {port: 9217}
            initialDelaySeconds: 40
            periodSeconds: 10
            failureThreshold: 18
          livenessProbe:
            tcpSocket: {port: 9217}
            initialDelaySeconds: 180
            periodSeconds: 20
          securityContext:
            allowPrivilegeEscalation: false
            capabilities: {drop: ["ALL"]}
            seccompProfile: {type: RuntimeDefault}
          volumeMounts:
            - {name: conf, mountPath: /jeepayhomes/service/app/application.yml, subPath: application.yml}
            - {name: logs, mountPath: /jeepayhomes/service/logs}
          resources:
            requests: {cpu: 200m, memory: 384Mi}
            limits: {cpu: "1", memory: 768Mi}
      volumes:
        - name: conf
          configMap: {name: manager-conf}
        - name: logs
          emptyDir: {}
```

三个决定，面试必问：

| 设计 | 替代方案 | 为什么不用 |
| --- | --- | --- |
| `initContainer` 轮询 `mysqladmin ping` | 直接启动，靠应用自身重试 | K8s 没有 `depends_on`，MySQL 没起来时应用会疯狂重启，日志全是连接拒绝 |
| `tcpSocket` 探针 | `httpGet` 探针 | temurin 基础镜像不保证有 curl，`httpGet` 需要应用提供健康端点 |
| `strategy: Recreate` | 默认 RollingUpdate | 单副本 + RWO 本地盘，滚动更新时两个 Pod 抢同一块卷，卡死在 ContainerCreating |

### **7.4.2 前端 Service 用 NodePort 暴露**

```yaml
# k8s/07-ui.yaml 节选
apiVersion: v1
kind: Service
metadata:
  name: ui-manager
  namespace: jeepay
spec:
  type: NodePort
  selector: {app: ui-manager}
  ports:
    - {name: http, port: 80, targetPort: 80, nodePort: 30227}
---
apiVersion: apps/v1
kind: Deployment
metadata:
  name: ui-manager
  namespace: jeepay
spec:
  replicas: 2
  selector:
    matchLabels: {app: ui-manager}
  template:
    metadata:
      labels: {app: ui-manager}
    spec:
      containers:
        - name: ui-manager
          image: 192.168.44.30/jeepay/jeepay-ui-manager:090c89e8
          env:
            - name: BACKEND_HOST
              value: "manager:9217"      # 集群内 Service 名 + 端口
          ports:
            - {name: http, containerPort: 80}
```

`BACKEND_HOST` 原来在 compose 里写的是 `172.20.0.21:9216` 这种容器静态 IP，搬到 K8s 必须换成 `服务名:端口`，否则 nginx 代理到一个不存在的地址，页面能打开但接口全 502。

### **7.4.3 一键部署**

```bash
[root@k8s-master jeepay]# bash k8s/08-deploy.sh
--- ConfigMap: SQL 与业务配置 ---
configmap/jeepay-sql created
configmap/manager-conf created
configmap/merchant-conf created
configmap/payment-conf created
--- apply 编排 ---
secret/jeepay-db created
service/mysql created
statefulset.apps/mysql created
service/redis created
deployment.apps/redis created
persistentvolumeclaim/redis-data created
configmap/rocketmq-broker-conf created
service/rocketmq-namesrv created
deployment.apps/rocketmq-namesrv created
service/rocketmq-broker created
statefulset.apps/rocketmq-broker created
service/payment created
deployment.apps/payment created
service/manager created
deployment.apps/manager created
service/merchant created
deployment.apps/merchant created
service/ui-payment created
deployment.apps/ui-payment created
service/ui-manager created
deployment.apps/ui-manager created
service/ui-merchant created
deployment.apps/ui-merchant created
```

## **7.5 部署验证（检查所有资源状态）**

```bash
# 1) Pod 全部 Running 且 1/1（这里要等 3-5 分钟，MySQL 首次初始化要导表）
[root@k8s-master ~]# kubectl -n jeepay get pods -o wide
NAME                               READY   STATUS    RESTARTS   AGE     IP              NODE
manager-67475b474-6h82b            1/1     Running   0          3m6s    10.108.82.226   k8s-master
manager-67475b474-t2hkb            1/1     Running   0          3m6s    10.111.156.79   k8s-node1
merchant-775b856d74-ht2vg          1/1     Running   0          2m49s   10.108.82.228   k8s-master
merchant-775b856d74-ndq4s          1/1     Running   0          2m49s   10.109.131.12   k8s-node2
mysql-0                            1/1     Running   0          25m     10.109.131.4    k8s-node2
payment-6c5b886c48-f54vm           1/1     Running   0          56s     10.109.131.13   k8s-node2
payment-6c5b886c48-p2xb2           1/1     Running   0          3m      10.111.156.80   k8s-node1
payment-6c5b886c48-v4hg5           1/1     Running   0          3m      10.108.82.227   k8s-master
redis-85bd6b8796-pfqgn             1/1     Running   0          25m     10.111.156.78   k8s-node1
rocketmq-broker-0                  1/1     Running   0          25m     10.109.131.5    k8s-node2
rocketmq-namesrv-5b6f5c74c-vrqs7   1/1     Running   0          25m     10.111.156.71   k8s-node1
ui-manager-7667b9cb6c-s5tg2        1/1     Running   0          3m14s   10.108.82.223   k8s-master
ui-manager-7667b9cb6c-x52ns        1/1     Running   0          3m4s    10.109.131.9    k8s-node2
ui-merchant-7885f4565f-bmm7n       1/1     Running   0          3m14s   10.108.82.225   k8s-master
ui-merchant-7885f4565f-kscw2       1/1     Running   0          2m54s   10.109.131.11   k8s-node2
ui-payment-856798d866-blgf2        1/1     Running   0          3m13s   10.108.82.224   k8s-master
ui-payment-856798d866-pgfgw        1/1     Running   0          3m2s    10.109.131.10   k8s-node2

# 2) PVC 全部 Bound
[root@k8s-master ~]# kubectl -n jeepay get pvc
NAME                      STATUS   VOLUME   CAPACITY   ACCESS MODES   STORAGECLASS
data-mysql-0              Bound    pvc-...  5Gi        RWO            local-path
redis-data                Bound    pvc-...  1Gi        RWO            local-path
store-rocketmq-broker-0   Bound    pvc-...  5Gi        RWO            local-path

# 3) 数据库表数（23 张）
[root@k8s-master ~]# kubectl -n jeepay exec mysql-0 -- mysql -uroot -p"$MYSQL_ROOT_PASSWORD" \
    -N -e "select count(*) from information_schema.tables where table_schema='jeepaydb';"
23

# 4) 页面访问（注意：必须用节点 IP，不能用 127.0.0.1）
[root@k8s-master ~]# for p in 30226 30227 30228; do
    printf "%s -> " $p; curl -s -o /dev/null -w "%{http_code}\n" http://192.168.44.26:$p/; done
30226 -> 200
30227 -> 200
30228 -> 200

# 5) 前端到后端连通性（在 UI Pod 里发起）
[root@k8s-master ~]# kubectl -n jeepay exec deploy/ui-manager -- wget -q -S -O /dev/null http://manager:9217/ 2>&1 | head -2
  HTTP/1.1 200
```

**为什么不能用 `127.0.0.1` 测 NodePort**：本集群 kube-proxy 是 ipvs 模式，NodePort 的虚拟服务只绑在节点真实 IP 上，`ipvsadm -Ln` 里能看到 `TCP 172.17.0.1:30226` 这种记录，但 `curl 127.0.0.1:30226` 永远返回 000。这一步踩过，白排查了 20 分钟。

K8s 部署完成后打开运营平台，首页数据正常渲染，说明前端 nginx → 后端 manager → MySQL/RocketMQ 整条链路都通了：

![K8s 部署后的运营平台首页](../images/image-02-manager-home.png)

商户系统登录页（账号需在运营平台创建，默认密码 `jeepay666`）：

![商户系统登录页](../images/image-04-merchant-login.png)

---

# **8. 效果展示**

## **8.1 访问入口总览**

| 端 | 地址 | 账号 | 说明 |
| --- | --- | --- | --- |
| 运营平台 | http://192.168.44.26:30227 | `jeepay` / `jeepay123` | 超管，可管理商户、渠道、订单 |
| 商户系统 | http://192.168.44.26:30228 | 运营平台创建 | 商户自助后台，需先建账号 |
| 收银台 | http://192.168.44.26:30226 | 无 | 面向用户，需带商户参数 |
| Grafana | http://192.168.44.25:30300 | 见 Secret | 集群监控看板 |
| Prometheus | http://192.168.44.25:30090 | 无 | 指标查询 |

## **8.2 集群资源现状**

```bash
[root@k8s-master ~]# kubectl get pods -A --no-headers | awk '{print $1}' | sort | uniq -c
     17 jeepay
     14 kube-system
      1 local-path-storage
      6 monitoring

[root@k8s-master ~]# kubectl -n jeepay get pods --no-headers | awk '{print $2}' | sort | uniq -c
     17 1/1

[root@k8s-master ~]# kubectl -n jeepay get pods --no-headers -o custom-columns=NODE:.spec.nodeName | sort | uniq -c
      6 k8s-master
      4 k8s-node1
      7 k8s-node2

[root@k8s-master ~]# kubectl top nodes
NAME         CPU(cores)   CPU(%)   MEMORY(bytes)   MEMORY(%)
k8s-master   983m         24%      3838Mi          50%
k8s-node1    737m         18%      1659Mi          47%
k8s-node2    878m         43%      2653Mi          75%
```

## **8.3 功能验证清单**

| 序号 | 验证项 | 操作 | 预期结果 |
| --- | --- | --- | --- |
| 1 | 运营平台登录 | 输入 `jeepay` / `jeepay123` | 进入工作台，菜单完整 |
| 2 | 商户创建 | 商户管理 → 新增 | 生成商户号（形如 M1796970395） |
| 3 | 商户登录 | 用上一步的商户号登录商户系统 | 能看到自己的订单与配置 |
| 4 | 支付通道配置 | 运营平台 → 支付参数 | 可配置支付宝/微信参数 |
| 5 | 订单查询 | 运营平台 → 订单管理 | 列表可查，分页正常 |
| 6 | 数据库落库 | `select count(*) from t_mch_info` | 与页面数据一致 |
| 7 | 消息队列 | `docker logs jeepay-rocketmq-broker \| tail` | 有 topic 注册记录 |

商户管理下的应用列表页（可新建应用、查看 AppId）：

![商户管理-应用列表](../images/image-03-manager-apps.png)

## **8.4 数据库表结构速览（23 张）**

| 分类 | 表名 | 说明 |
| --- | --- | --- |
| 系统 | `t_sys_user`、`t_sys_user_auth`、`t_sys_role` | 运营平台账号与权限 |
| 商户 | `t_mch_info`、`t_mch_app`、`t_mch_notify_record` | 商户主体、应用、通知记录 |
| 支付 | `t_pay_order`、`t_pay_refund`、`t_pay_interface_define` | 支付订单、退款、接口定义 |
| 通道 | `t_pay_interface_config`、`t_mch_pay_passage` | 通道参数与商户通道关联 |
| 其他 | `t_mch_division_record`、`t_sys_config` 等 | 分账、系统配置 |

---
# **9. 生产级高可用架构升级**

前面 8 章是「能跑起来」，本章是「能扛住故障」。按应用层、中间件层、入口层、数据层四级加固。

## **9.1 应用服务层高可用**

### **9.1.1 多副本与 Pod 反亲和部署**

```bash
[root@k8s-master ~]# bash k8s/14-ha.sh
--- manager: 2 副本 + 跨节点打散 ---
deployment.apps/manager patched
...
deployment "manager" successfully rolled out
deployment "merchant" successfully rolled out
deployment "payment" successfully rolled out
```

打散策略用的是 `topologySpreadConstraints` 而非 `podAntiAffinity` 的 required：

```yaml
topologySpreadConstraints:
  - maxSkew: 1
    topologyKey: kubernetes.io/hostname
    whenUnsatisfiable: ScheduleAnyway      # 软约束，节点不足时仍可调度
    labelSelector:
      matchLabels: {app: manager}
```

**为什么不用 `requiredDuringSchedulingIgnoredDuringExecution`**：只有 2 个 worker 时，硬反亲和会让 3 副本的第 3 个永远 Pending；节点故障时副本无法迁移，反而降低可用性。软约束 + PDB 是更现实的选择。

### **9.1.2 Pod 干扰预算（PDB）**

```yaml
apiVersion: policy/v1
kind: PodDisruptionBudget
metadata:
  name: payment-pdb
  namespace: jeepay
spec:
  minAvailable: 1
  selector:
    matchLabels: {app: payment}
```

```bash
[root@k8s-master ~]# kubectl -n jeepay get pdb
NAME           MIN AVAILABLE   MAX UNAVAILABLE   ALLOWED DISRUPTIONS   AGE
manager-pdb    1               N/A               1                     3m20s
merchant-pdb   1               N/A               1                     3m20s
payment-pdb    1               N/A               2                     3m20s
```

`ALLOWED DISRUPTIONS` 是当前允许被驱逐的副本数。节点维护时 `kubectl drain` 会遵守这个预算，不会把服务打空。

**演练验证**：

```bash
[root@k8s-master ~]# kubectl drain k8s-node1 --ignore-daemonsets --delete-emptydir-data --dry-run=server
node/k8s-node1 cordoned (dry run)
evicting pod jeepay/payment-xxx
# 若 PDB 不允许，这里会报 Cannot evict pod as it would violate the pod's disruption budget
```

### **9.1.3 水平自动扩缩容（HPA）**

```yaml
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
  maxReplicas: 3
  metrics:
    - type: Resource
      resource:
        name: cpu
        target:
          type: Utilization
          averageUtilization: 70
```

```bash
[root@k8s-master ~]# kubectl -n jeepay get hpa
NAME          REFERENCE            TARGETS       MINPODS   MAXPODS   REPLICAS   AGE
manager-hpa   Deployment/manager   cpu: 8%/70%   2         3         2          3m20s
payment-hpa   Deployment/payment   cpu: 57%/70%  2         3         3          3m20s
```

注意 `payment` 的 57%：它实际只用了 100 多毫核 CPU，但 requests 只有 200m，所以百分比看起来很高。**requests 设得太小会让 HPA 误判**，这是最常见的坑。设 requests 时的经验值：

| 服务 | 稳态 CPU | 建议 requests | 说明 |
| --- | --- | --- | --- |
| manager | 50-80m | 200m | 管理后台，低并发 |
| merchant | 50-80m | 200m | 同上 |
| payment | 100-200m | 300m | 支付主链路，留余量 |

### **9.1.4 优雅启停与无损发布**

```yaml
spec:
  template:
    spec:
      terminationGracePeriodSeconds: 60      # 给应用 60 秒处理存量请求
      containers:
        - name: payment
          lifecycle:
            preStop:
              exec:
                command: ["sh", "-c", "sleep 10"]   # 先从 Endpoints 摘除，再停应用
```

`preStop` 里那 10 秒是关键：Endpoints 摘除是异步的，kube-proxy 刷新规则需要时间，直接停会出现「请求打到正在关闭的 Pod」导致的 502。

## **9.2 核心中间件高可用**

当前 MySQL/Redis/RocketMQ 都是单副本，这是本环境最大的短板。生产必须补齐。

### **9.2.1 MySQL 主从复制与读写分离**

```bash
# 主库配置（my.cnf）
[mysqld]
server-id=1
log-bin=mysql-bin
binlog_format=ROW
gtid_mode=ON
enforce_gtid_consistency=ON

# 从库配置
[mysqld]
server-id=2
relay_log=relay-bin
read_only=ON
```

```sql
-- 主库创建复制账号
CREATE USER 'repl'@'%' IDENTIFIED BY '复制密码';
GRANT REPLICATION SLAVE ON *.* TO 'repl'@'%';

-- 从库建立复制（GTID 方式）
CHANGE REPLICATION SOURCE TO
  SOURCE_HOST='mysql-master', SOURCE_USER='repl', SOURCE_PASSWORD='复制密码',
  SOURCE_AUTO_POSITION=1;
START REPLICA;
SHOW REPLICA STATUS\G
-- 关注：Replica_IO_Running=Yes、Replica_SQL_Running=Yes、Seconds_Behind_Source=0

-- 验证主从一致性
SHOW MASTER STATUS\G
SHOW REPLICA STATUS\G
```

读写分离落地方式：应用侧用 `dynamic-datasource` 或多数据源切换；或者中间件层用 ProxySQL / MyCat。jeepay 的支付写多读少，**优先保证主库可用，读走主库**更稳。

### **9.2.2 Redis 哨兵模式高可用**

```bash
# 1 主 2 从 + 3 哨兵（哨兵建议奇数个）
# sentinel.conf
sentinel monitor mymaster 192.168.44.26 6379 2
sentinel down-after-milliseconds mymaster 5000
sentinel failover-timeout mymaster 60000
sentinel parallel-syncs mymaster 1

# 启动哨兵
redis-sentinel /etc/redis/sentinel.conf --daemonize yes

# 验证主从切换（在主库执行 shutdown，观察哨兵日志）
redis-cli -p 26379 sentinel get-master-addr-by-name mymaster
```

客户端连接串改用哨兵：`spring.data.redis.sentinel.master=mymaster` + `nodes=[s1,s2,s3]`。

### **9.2.3 RocketMQ DLedger 模式（broker 高可用）**

```bash
# 三副本 DLedger 模式启动（broker 名称需一致）
nohup sh bin/mqbroker -n namesrv:9876 \
  -c conf/dledger/broker-n0.conf \
  --enable-controller-raft true &

# 核心配置
enableDLegerCommitLog=true
dLegerGroup=RaftGroup
dLegerPeers=n0-broker-0:40911;n1-broker-1:40911;n2-broker-2:40911
dLegerSelfId=n0
```

单机环境退一步的做法：broker 用 StatefulSet + PVC 保证数据不丢，topic 配置 `SYNC_FLUSH`，牺牲吞吐换可靠性。

## **9.3 入口与网络层高可用**

### **9.3.1 Ingress Nginx 多副本部署**

```bash
[root@k8s-master ~]# helm repo add ingress-nginx https://kubernetes.github.io/ingress-nginx
[root@k8s-master ~]# helm install ingress-nginx ingress-nginx/ingress-nginx \
    -n ingress-nginx --create-namespace \
    --set controller.replicaCount=2 \
    --set controller.service.type=NodePort

[root@k8s-master ~]# kubectl -n ingress-nginx get pods
NAME                                        READY   STATUS
ingress-nginx-controller-7d9c8b5f4-abcde    1/1     Running
ingress-nginx-controller-7d9c8b5f4-fghij    1/1     Running
```

配好后用 `k8s/16-ingress.yaml` 把 NodePort 换成 Ingress + TLS：

```bash
[root@k8s-master ~]# kubectl apply -f k8s/16-ingress.yaml
ingress.networking.k8s.io/jeepay-ingress created

[root@k8s-master ~]# kubectl -n jeepay get ingress
NAME             CLASS   HOSTS                                            PORTS
jeepay-ingress   nginx   mgr.jeepay.example.com,mch.jeepay.example.com...  80, 443
```

### **9.3.2 网关层限流与熔断降级**

```yaml
metadata:
  annotations:
    nginx.ingress.kubernetes.io/limit-rps: "50"              # 单 IP 每秒 50 请求
    nginx.ingress.kubernetes.io/limit-burst-multiplier: "5"
    nginx.ingress.kubernetes.io/limit-connections: "20"
```

熔断在应用层做：Spring Cloud CircuitBreaker + Resilience4j，支付网关对下游渠道的调用配 `failureRateThreshold=50%`、`waitDurationInOpenState=30s`。

### **9.3.3 VIP 漂移方案（自建集群适用）**

单 master 是当前架构的单点。用 `kube-vip` 提供浮动 VIP：

```bash
# 在每个 control-plane 节点上以静态 Pod 方式部署
kubectl apply -f https://raw.githubusercontent.com/kube-vip/kube-vip/main/docs/manifests/vip.yaml

# 配置 VIP 地址（192.168.44.100）与网卡
env:
  - name: vip_address
    value: 192.168.44.100
  - name: vip_interface
    value: ens160
```

客户端 kubeconfig 指向 `https://192.168.44.100:6443`，master 挂了 VIP 自动漂到其他节点。

## **9.4 数据备份与容灾指标**

### **9.4.1 核心数据备份策略**

```bash
# 已内置的 CronJob（k8s/17-backup-cronjob.yaml）：每天 03:00 全量备份，保留 7 天
[root@k8s-master ~]# kubectl -n jeepay get cronjob
NAME           SCHEDULE    SUSPEND   ACTIVE   LAST SCHEDULE   AGE
mysql-backup   0 3 * * *   False     0        12h             5d

# 手动触发一次验证
[root@k8s-master ~]# kubectl -n jeepay create job --from=cronjob/mysql-backup mysql-backup-manual
[root@k8s-master ~]# kubectl -n jeepay logs job/mysql-backup-manual
备份完成: /backup/jeepaydb-20261211-030000.sql.gz (12M)
```

| 数据对象 | 备份方式 | 频率 | 保留 | 异地 |
| --- | --- | --- | --- | --- |
| MySQL | `mysqldump --single-transaction` | 每日全量 | 7 天 | 同步到 OSS/S3 |
| Redis | AOF + RDB | 持续 / 每小时 | 3 天 | 视业务 |
| RocketMQ | commitlog 落 PVC | 持续 | 48h（fileReservedTime） | 不建议单独备份，靠下游补偿 |
| K8s 编排 | Git 仓库 | 每次变更 | 永久 | 天然多副本 |

**没演练过的备份等于没有备份**。每季度真恢复一次：

```bash
[root@k8s-master ~]# kubectl -n jeepay exec -i mysql-0 -- \
    sh -c 'gunzip -c /backup/jeepaydb-20261211-030000.sql.gz | mysql -uroot -p"$MYSQL_ROOT_PASSWORD"'
```

### **9.4.2 容灾验收指标**

| 指标 | 目标值 | 测量方式 |
| --- | --- | --- |
| RPO（允许丢失数据时长） | ≤ 5 分钟 | 备份频率 + binlog 归档间隔 |
| RTO（恢复业务时长） | ≤ 30 分钟 | 演练实测：从故障到页面可用的时间 |
| 单节点故障影响 | 无感知 | `kubectl drain` 演练，观察 5xx |
| 数据库故障切换 | ≤ 60 秒 | 主从切换演练，观察 `Seconds_Behind_Source` |
| 备份恢复成功率 | 100% | 每季度恢复演练记录 |

---
# **10. 全链路可观测性与监控告警体系**

## **10.1 三层监控指标体系**

| 层级 | 指标来源 | 关键指标 | 采集组件 |
| --- | --- | --- | --- |
| 基础设施层 | 宿主机 | CPU、内存、磁盘、网络、inode | node-exporter（DaemonSet，hostPort 9100） |
| 集群对象层 | kube-apiserver | Pod 状态、重启次数、Deployment 副本数、PVC 状态 | kube-state-metrics |
| 应用层 | 容器 | CPU/内存用量、QPS、P99 延迟、错误率 | metrics-server + 应用埋点 |

已接入的组件：

```bash
[root@k8s-master ~]# kubectl -n monitoring get pods
NAME                                  READY   STATUS
grafana-6976d864d5-5mjwc              1/1     Running
kube-state-metrics-58cfb5cf7f-mq4c9   1/1     Running
node-exporter-kfvmv                   1/1     Running
node-exporter-m5wnq                   1/1     Running
node-exporter-pfcpt                   1/1     Running
prometheus-57d999cffc-w7rcm           1/1     Running
```

## **10.2 统一日志采集方案**

当前 Pod 日志走 `emptyDir` + `docker logs`，生产应接 Loki 或 ELK：

| 方案 | 组件 | 资源占用 | 适用 |
| --- | --- | --- | --- |
| Loki + Promtail | 轻量，与 Grafana 天然集成 | 约 200M | 中小规模，推荐 |
| ELK | Elasticsearch + Logstash + Kibana | 2G+ | 已有 ELK 体系 |
| Filebeat + Kafka + ES | 高吞吐 | 3G+ | 日志量大 |

关键规范：**日志必须输出到 stdout**，不要写文件。写文件的日志在容器里既不持久也采集不到，除非挂卷——而挂卷会让 Pod 与节点绑定，破坏可调度性。

## **10.3 三级告警响应机制**

| 级别 | 触发条件 | 响应时限 | 处置动作 |
| --- | --- | --- | --- |
| P0 | 接口 5xx > 1% 持续 5 分钟；任一服务可用副本为 0 | 5 分钟 | 立即回滚，值班 + 主管双人介入 |
| P1 | 节点内存 > 90%；Pod 5 分钟内重启 > 3 次；磁盘 < 15% | 15 分钟 | 排查定位，必要时扩容/迁移 |
| P2 | CPU > 85% 持续 10 分钟；MQ 堆积 > 10000；备份失败 | 1 小时 | 次日处理，登记待办 |

告警规则示例（Prometheus）：

```yaml
groups:
  - name: jeepay-alerts
    rules:
      - alert: PodCrashLooping
        expr: rate(kube_pod_container_status_restarts_total{namespace="jeepay"}[5m]) * 300 > 3
        for: 5m
        labels: {severity: P1}
        annotations:
          summary: "Pod {{ $labels.pod }} 5 分钟内重启超过 3 次"

      - alert: NodeMemoryHigh
        expr: (1 - node_memory_MemAvailable_bytes / node_memory_MemTotal_bytes) * 100 > 90
        for: 5m
        labels: {severity: P1}

      - alert: NodeDiskLow
        expr: node_filesystem_avail_bytes{mountpoint="/"} / node_filesystem_size_bytes{mountpoint="/"} * 100 < 15
        for: 10m
        labels: {severity: P1}

      - alert: AllReplicasDown
        expr: kube_deployment_status_replicas_available{namespace="jeepay"} == 0
        for: 2m
        labels: {severity: P0}
```

## **10.4 监控快速接入示例**

**（1）安装 metrics-server（kubectl top 与 HPA 依赖）**

```bash
[root@k8s-master ~]# kubectl apply -f k8s/monitoring/10-metrics-server.yaml
[root@k8s-master ~]# kubectl top nodes
NAME         CPU(cores)   CPU(%)   MEMORY(bytes)   MEMORY(%)
k8s-master   983m         24%      3838Mi          50%
```

**（2）部署采集器与 Prometheus**

```bash
[root@k8s-master ~]# kubectl apply -f k8s/monitoring/11-monitoring.yaml
[root@k8s-master ~]# kubectl apply -f k8s/monitoring/12-prometheus.yaml
[root@k8s-master ~]# kubectl apply -f k8s/monitoring/13-grafana.yaml
```

**（3）Grafana 登录**

访问 `http://<节点IP>:30300`，账号密码由 Secret `grafana-admin` 注入（默认 admin / jeepay123，首次登录必须改）。

![Grafana 登录页](../images/image-10-grafana-login.png)

**（4）确认数据源（这一步最容易翻车）**

```bash
[root@k8s-master ~]# curl -s -u admin:密码 http://192.168.44.25:30300/api/datasources | grep -E '"name"|"uid"'
"name":"Prometheus"
"uid":"prometheus"
```

进入 Connections → Data sources 应看到状态为绿的 Prometheus，且标记为 default：

![Grafana 数据源列表](../images/image-12-grafana-datasource.png)

> **必须显式给数据源写 `uid: prometheus`**。不写的话 Grafana 自动分配随机 uid，而看板 JSON 里写死的 `uid: prometheus` 对不上，所有面板显示 `datasource not found`——页面能打开，图表全空，很容易误判成「采集没数据」。这个问题排查过一次就够了。

点进数据源能看到 URL 指向 `http://prometheus.monitoring.svc.cluster.local:9090`，这就是集群内 DNS：

![Grafana 数据源详情](../images/image-13-grafana-datasource-edit.png)

**（5）看板入口**

Grafana 首页的 Dashboards 里能看到「Jeepay」文件夹：

![Grafana 首页](../images/image-11-grafana-home.png)

**（6）看板内容**

预置「Jeepay 集群总览」7 个面板：节点 CPU 使用率、节点内存使用率、运行中 Pod 数、jeepay 命名空间 Pod 总数、容器重启次数、节点磁盘可用、节点网络流入。

下面是实际运行时的一次抓图，正好落在 21:20 那波故障上——可以看到曲线在 21:20 断档、21:25 恢复，右下角的「容器重启次数」在恢复瞬间集体跳起来。正常时段三条内存曲线应该是平的：

![Grafana 集群总览看板](../images/image-05-grafana.png)

**（7）Prometheus 侧验证**

直接用 `up` 查询确认所有采集目标在线，返回值全为 1：

![Prometheus 查询页](../images/image-14-prometheus-graph.png)

Targets 页面，5 个采集目标全部 UP（kube-state-metrics 1/1、node-exporter 3/3、prometheus 1/1）：

![Prometheus 采集目标](../images/image-06-prometheus.png)

运行时状态页可以看 TSDB 的存储情况（head series、chunk、内存占用），排查「指标太多把内存吃满」时用得上：

![Prometheus 运行时状态](../images/image-15-prometheus-runtime.png)

---

# **11. 混沌工程与故障演练规范**

## **11.1 核心演练场景清单（jeepay 专属）**

| 编号 | 场景 | 注入方式 | 预期表现 | 验收标准 |
| --- | --- | --- | --- | --- |
| C1 | 杀掉一个 payment 副本 | `kubectl delete pod` | 流量自动切到其余副本，无 5xx | 错误率 < 0.1%，恢复 < 30s |
| C2 | 节点宕机 | `kubectl drain node2 --force` | Pod 漂移，PDB 生效不中断 | 服务可用性不降级 |
| C3 | MySQL 不可达 | 改 Service selector 指向空 | 应用快速失败并重试，不雪崩 | 3 分钟内告警触发 |
| C4 | Redis 宕机 | `kubectl scale deploy/redis --replicas=0` | 登录态失效，业务降级不崩溃 | 有明确降级日志 |
| C5 | RocketMQ broker 挂 | 停 broker Pod | 支付主链路可用，通知延迟 | 恢复后消息不丢 |
| C6 | 磁盘写满 | 在节点 `dd` 打满 /opt | 有告警，服务不立即崩溃 | 15 分钟内告警 |
| C7 | 配置错误发布 | 改 ConfigMap 指向错的库 | 就绪探针失败，滚动停住 | 自动回滚或不扩散 |
| C8 | 镜像拉取失败 | 改 tag 为不存在版本 | Pod ImagePullBackOff | 告警 + 自动回滚 |

## **11.2 标准化演练流程**

```
① 定义假设：例如「杀掉一个 payment 副本，用户无感知」
        ↓
② 控制爆炸半径：先在生产 1 个副本上做，不在全量做
        ↓
③ 准备观测：打开 Grafana 看板 + 执行 tail -f 应用日志
        ↓
④ 注入故障：执行 kubectl 命令或 Chaos Mesh 实验
        ↓
⑤ 观察 5-10 分钟：记录错误率、延迟、告警触发时间
        ↓
⑥ 恢复并验证：确认副本数回归、数据一致
        ↓
⑦ 输出报告：现象 → 根因 → 改进项 → 责任人
```

**Chaos Mesh 注入示例**：

```yaml
apiVersion: chaos-mesh.org/v1alpha1
kind: PodChaos
metadata:
  name: payment-pod-kill
  namespace: jeepay
spec:
  action: pod-kill
  mode: one
  duration: "30s"
  selector:
    namespaces: ["jeepay"]
    labelSelectors:
      app: payment
```

```bash
[root@k8s-master ~]# kubectl apply -f payment-pod-kill.yaml
podchaos.chaos-mesh.org/payment-pod-kill created
[root@k8s-master ~]# watch -n 2 'kubectl -n jeepay get pods | grep payment'
# 观察：被杀的 Pod 进入 Terminating，新 Pod 30 秒内 Running
```

## **11.3 演练验收标准**

| 维度 | 通过标准 |
| --- | --- |
| 可用性 | 演练期间接口错误率 < 0.5% |
| 恢复速度 | 故障解除后 60 秒内副本数回归期望值 |
| 告警及时性 | P0 场景 5 分钟内触发告警，P1 场景 15 分钟内 |
| 数据一致性 | 演练后 `select count(*)` 与演练前一致（除故意写入） |
| 可观测性 | 故障期间能从监控明确看出「哪个服务、什么问题」 |

**没通过怎么办**：把不通过项拆成改进任务进入迭代，不要「下次再说」。演练的价值不在通过，在于暴露问题——全部通过反而说明场景设计得太温和。

---
# **12. 生产运维管理规范**

## **12.1 变更发布管理**

- 生产环境发布严格遵循「开发验证 → 测试环境验证 → 灰度放量 → 全量发布」流程
- 灰度发布先切 10% 流量验证，观察 30 分钟无异常后逐步全量
- 所有版本保留一键回滚能力，发布窗口优先选择业务低峰期（支付类业务建议 22:00-06:00）
- 重大变更提前一天报备，留存变更记录与回滚方案
- 紧急变更走 hotfix 分支，事后 24 小时内补评审

## **12.2 容量规划与资源治理**

- 每季度执行一次容量评估，结合业务增长趋势提前扩容
- 严格执行 Namespace 资源配额与 LimitRange（`k8s/15-production.yaml`），避免单业务占用过多集群资源
- 每月清理闲置资源与过期镜像（`docker image prune` 只删悬空镜像，不要 `-a`）
- 关注水位线：节点 CPU < 70%、内存 < 80%、磁盘 < 70%，超过即扩容

资源配额实际配置：

```yaml
apiVersion: v1
kind: ResourceQuota
metadata:
  name: jeepay-quota
  namespace: jeepay
spec:
  hard:
    requests.cpu: "6"
    requests.memory: 10Gi
    limits.cpu: "12"
    limits.memory: 20Gi
    persistentvolumeclaims: "10"
```

## **12.3 定期灾备演练要求**

- 每季度执行一次数据库备份恢复演练，验证备份文件真实可用（不是只看文件存在）
- 每半年执行一次全链路容灾切换演练，验证完整灾备流程
- 所有演练留存书面报告，问题点闭环跟进整改

## **12.4 安全加固规范**

- **镜像安全**：基础镜像定期漏洞扫描，生产镜像禁止使用 latest 标签，统一走内网 Harbor 仓库，CI 阶段接 Trivy 门禁
- **配置安全**：数据库密码、Harbor 凭证等敏感信息全部通过 K8s Secret 管理，禁止明文写入代码或 YAML 提交
- **网络安全**：通过 NetworkPolicy 限制服务间访问权限，非必要端口不对外暴露（`k8s/15-production.yaml` 已配默认拒绝 + 逐条放行）
- **权限管控**：遵循最小权限原则，生产环境操作实行双人复核，操作日志全程留存审计
- **容器安全**：禁止特权容器，`allowPrivilegeEscalation: false`、`capabilities.drop: ALL`、`seccompProfile: RuntimeDefault`

密钥管理三档做法：

| 档位 | 做法 | 适用 |
| --- | --- | --- |
| 基础 | `kubectl create secret` 命令生成，不入库 | 中小规模 |
| 进阶 | SealedSecrets，密文随代码走 | 需要 Git 审计 |
| 严格 | External Secrets + Vault/KMS，定期轮换 | 等保/金融合规 |

## **12.5 常见故障与排查手册**

本节是全文最高频被翻阅的部分，按报错原文索引，可直接搜索关键字。

### **12.5.1 构建阶段**

| 报错原文 | 根因 | 处理 |
| --- | --- | --- |
| `JAVA_HOME environment variable is not defined correctly` | `JAVA_HOME` 指到了 `bin/java`，或者只写在 `~/.bashrc` 而用 `sudo` 时读不到 | 指向 JDK 根目录，写进 `/etc/profile.d/java.sh` |
| `类文件具有错误的版本 61.0, 应为 52.0` | 61=Java17、52=Java8，用 JDK 8 编译要求 17 的工程 | 装 JDK 17，改 `JAVA_HOME`，`mvn -v` 确认 |
| `Non-resolvable parent POM ... Unknown host maven.aliyun.com` | DNS 解析失败，不是 Maven 问题 | `getent hosts maven.aliyun.com` 定位；配 `resolv.conf` 或 `nmcli` 固定 DNS |
| `设备上没有空间` / `No space left on device` | 根分区被镜像占满 | `df -h` + `du -sh /var/lib/docker`，清理后 LVM 扩容 |
| `/target/jeepay-payment.jar: not found` | 上一步 `mvn` 没成功，或 `.dockerignore` 排除了 target | 先 `ls */target/*.jar` 确认产物 |

### **12.5.2 镜像阶段**

| 报错原文 | 根因 | 处理 |
| --- | --- | --- |
| `exec /bin/sh: exec format error` | 基础镜像架构不符（arm64 用在 x86） | `docker image inspect --format '{{.Os}}/{{.Architecture}}'` 确认，换 amd64 镜像 |
| `No such image` 但 layer 已下载完 | containerd 镜像存储的偶发问题 | 重试一次 `docker pull` |
| `failed to resolve reference ... 403 Forbidden` | 镜像站无该镜像或路径不对 | 换源：`swr.cn-north-4.myhuaweicloud.com/ddn-k8s/docker.io/library/<镜像>` |

### **12.5.3 部署阶段**

| 现象 | 定位命令 | 根因与处理 |
| --- | --- | --- |
| Pod `ImagePullBackOff` | `kubectl describe pod` → Events | 镜像没推 Harbor，或节点没 `docker load` |
| Pod `Pending` | `kubectl describe pod` → Events | PVC 未绑定 / 资源不足 / 污点未容忍 |
| 长时间 `ContainerCreating` | `kubectl describe pod` | RWO 卷被其他 Pod 占用，改 `strategy: Recreate` |
| `CrashLoopBackOff` | `kubectl logs --previous` | 配置错误、依赖服务不可达、OOM |
| PVC 一直 `Pending` | `kubectl get events` | 无 StorageClass；或 local-path 的两个坑（见 7.1.2） |
| NodePort `curl 127.0.0.1` 返回 000 | — | ipvs 模式只绑节点 IP，用 `http://<节点IP>:端口` |
| 页面能开但接口 502 | `kubectl logs deploy/ui-manager` | `BACKEND_HOST` 指错，应为 `服务名:端口` |
| Grafana 面板全空 | `curl /api/datasources` | 数据源缺 `uid: prometheus`，与看板 JSON 对不上 |
| MySQL 启动后表数量为 0 | `kubectl logs mysql-0` | 数据卷非空导致 init.sql 未执行；删 PVC 重建 |

### **12.5.4 运行阶段**

| 现象 | 排查顺序 |
| --- | --- |
| 接口变慢 | ① `kubectl top pod` 看 CPU/内存 ② Grafana 看 P99 ③ 慢查询日志 ④ MQ 堆积 |
| 频繁重启 | ① `describe` 看退出码（137=OOM，1=应用错误）② `logs --previous` ③ 检查 limits 是否过小 |
| 内存持续上涨 | ① 看是否 GC 未回收 ② `-XX:MaxRAMPercentage` 是否配置 ③ 检查是否有内存泄漏对象 |
| 磁盘持续增长 | ① `du -sh /var/lib/docker/*` ② 日志是否限大小 ③ PVC 是否有孤立卷 |

### **12.5.5 一条万能排查命令**

遇到任何异常，先跑这三条，80% 的问题能定位：

```bash
kubectl -n jeepay get pods -o wide                    # 谁不在 Running
kubectl -n jeepay describe pod <异常Pod> | tail -30    # Events 里写得很清楚
kubectl -n jeepay logs <异常Pod> --tail=50             # 应用自己的说法
```

---
