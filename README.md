## 操作系统
* RockyLinux: 10
* RockyLinux: 9
* Debian: 13
* Ubuntu: 24.04
* Ubuntu: 22.04

## 文件及命令
* config.ini              集群配置文件
* deploy.sh install       集群部署
* deploy.sh addnode       集群添加节点
* deploy.sh plugin        可选插件管理(list/install/remove/status)
* uninstall.sh            集群卸载(仅初始节点)
* uninstall.sh all        集群卸载(含 addnode 节点)
* build.sh                离线包构建
* Vagrantfile             测试环境快速构建

## 目录结构
* deploy.sh/build.sh/uninstall.sh 为入口，仅负责参数解析与执行流程编排
* lib/ 按功能拆分函数库：common 输出与全局选项、remote 远程操作、preflight 预检、
  system 系统调优、certs 证书、control-plane 控制面组件、node 节点组件、addons 集群插件、
  build-* 构建阶段、uninstall 卸载阶段
* config.ini 被各脚本 source，脚本须在仓库根目录执行

## 节点要求
* 必需(缺失则中止安装): iptables socat ipset conntrack ip
* nftables: 仅kubeproxy_mode=nftables时必需，且内核需 >= 5.13，缺失会导致kube-proxy无法启动
* chrony: 可选，缺失仅告警并跳过时间同步
* deploy.sh install/addnode会预检以上依赖及kubeproxy_mode、内核版本
* 安装示例
  * rhel系: dnf install -y nftables iptables-nft socat ipset conntrack-tools iproute chrony
  * debian系: apt install -y nftables iptables socat ipset conntrack iproute2 chrony
  * 注: iproute/iproute2 提供二进制 ip

## 集群创建
* 拷贝文件到部署节点
* 修改config.ini文件中node_ip和node_hostname和其它配置
* kubeproxy_mode支持iptables、nftables、ipvs(默认iptables; nftables节点内核需 >= 5.13)
* 配置部署节点root免密登录所有节点
* 执行 ./deploy.sh install
* 与已有 Docker/containerd 共存时，K8s 使用独立的 `containerd-k8s.service`、
  `/usr/local/k8s-deploy/`、`/etc/containerd-k8s/config.toml` 和
  `/etc/containerd-k8s/certs.d/`；containerd/nerdctl、CNI 插件与配置均在该前缀内，
  不会改写系统默认的 `/etc/containerd/config.toml`，也不会覆盖 `/usr/local/bin`
  中的 containerd/nerdctl 或 `/opt/cni` 中的 CNI 插件；K8s containerd 只导入
  `/etc/containerd-k8s/conf.d/*.toml`

## bootstrap token
* config.ini中kube_token留空时，首次install自动生成随机token并保存到pki/kube_token
* 后续install/addnode复用该文件中的token，uninstall后文件删除，重新install会再生成
* 如需自定义token，在config.ini中显式设置kube_token即可（注意勿使用公开已知的值）

## 节点增加
* 修改config.ini文件中addnode_ip和addnode_hostname
* addnode列表必须非空、IP/主机名唯一且不得与初始节点重复
* 执行 ./deploy.sh addnode
* deploy.sh会等待所有新增节点进入Ready状态后才结束

## 可选插件
插件构建为target/下的独立离线包，按需安装到已部署完成的集群(当前内置 prometheus 监控栈、loki 日志栈、istio 服务网格、higress 云原生网关、cert-manager 证书管理、metallb 负载均衡、minio 对象存储、velero 备份恢复)
* 构建: build.sh 默认同时构建主包与config.ini中build_plugins指定的插件包，
  产物如 target/plugin-prometheus-v<版本>-<日期>-<架构>.tgz
* 安装: 将插件tgz拷贝到部署目录(k8s-deploy/)根目录解压，然后执行
  * ./deploy.sh plugin list                查看已解压插件及安装状态
  * ./deploy.sh plugin install prometheus  安装(幂等，可重复执行)
  * ./deploy.sh plugin status prometheus   查看Pod/PVC状态
  * ./deploy.sh plugin remove prometheus   卸载插件
* prometheus: Prometheus/Alertmanager/Grafana，数据通过local-path持久化；
  Grafana/Prometheus 为 ClusterIP，按安装结束时的提示使用 kubectl port-forward 访问。
* loki: promtail 采集 + loki 存储，独立 logging 命名空间；与 prometheus 插件
  同时安装时自动在 Grafana 注册 Loki 数据源。
* istio: istiod + ingress gateway(sidecar 注入模式)，独立 istio-system 命名空间；
  按需对业务命名空间执行 kubectl label ns <ns> istio-injection=enabled 启用注入。
* higress: 云原生网关(gateway + controller + console)，独立 higress-system 命名空间；
  gateway 为 NodePort，console 为 ClusterIP(默认账号 admin/higress，请登录后修改)。
* cert-manager: 证书管理控制器，独立 cert-manager 命名空间；自动签发与续期
  TLS 证书(支持 ACME/自签 CA 等 Issuer)，CRD 随插件一起安装。
* metallb: 裸金属 LoadBalancer 实现，独立 metallb-system 命名空间；L2 模式
  (frr-k8s 已关闭)，安装后需自行创建 IPAddressPool 与 L2Advertisement 资源
  分配对外暴露的 IP 段。
* minio: S3 兼容对象存储(standalone 单节点)，独立 minio 命名空间；
  数据通过 local-path 持久化，预创建 velero 备份桶；console 为 ClusterIP
  (默认账号 minioadmin/Minio@2026，请登录后修改)。
  注: 官方 minio/mc 开源镜像已下线，插件使用社区维护的 pgsty/minio 镜像。
* velero: 集群备份/恢复工具，独立 velero 命名空间；使用 aws 插件对接 minio
  S3 后端，kopia 做文件系统备份，启用 node agent。依赖 minio 插件，
  安装前会校验 minio 服务是否就绪。
* 注意: higress 与 istio 插件互斥(同属 istio 控制面体系且共用
  envoyfilters.networking.istio.io CRD)，安装时会被引擎拦截，需先卸载另一方。
* 注意: velero 依赖 minio，需先安装 minio 插件再安装 velero。
* 各插件使用独立命名空间，卸载互不影响；卸载集群时已安装插件会被自动优雅卸载。

## 卸载集群
* 执行 ./uninstall.sh       卸载初始节点(删除本机pki/、admin.kubeconfig、hosts)
* 执行 ./uninstall.sh all   同时卸载 addnode 节点
* 默认任一节点不可达时中止卸载；确需跳过不可达节点时使用 `./uninstall.sh --force`
  或 `./uninstall.sh all --force`，此时保留本机 PKI、kubeconfig 与插件状态
* 远端清理失败时返回非零并保留本机 PKI、kubeconfig 与插件状态，可检查 `logs/` 后重试

## 离线包构建
* docker环境
* 执行 ./build.sh           构建config.ini中arch指定架构
* 执行 ./build.sh x86_64    构建x86_64独立离线包
* 执行 ./build.sh aarch64   构建aarch64独立离线包
* 执行 ./build.sh all       构建所有架构独立离线包
* 离线包按架构独立存放在target目录下，包内已固化对应arch
* config.ini中build_plugins指定的可选插件会额外构建为target/plugin-<name>-*.tgz，
  留空()则只构建主包

## 软件列表(版本以config.ini为准)
* etcd                      3.6.15
* kubernetes                1.35.9
* containerd                (随nerdctl-full捆绑)
* nerdctl                   2.3.5
* cfssl                     1.6.5
* k9s                       0.51.0
* calico                    3.32.2
* coredns                   1.13.1
* metrics-server            0.9.0
* local-path-provisioner    0.0.36
* registry                  3.1.2   (私有镜像仓库, 部署于首节点:5000)
* haproxy                   3.2.16  (三master时的apiserver本地代理)
* pause                     3.10.1

## 部署模式
* 前三个节点部署为高可用控制面
* 少于三节点控制面采用非高可用部署
