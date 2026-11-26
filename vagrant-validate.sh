#!/bin/bash
# shellcheck disable=SC2086,SC2206,SC1091,SC2154
#
# Vagrant 集群部署验证脚本
#
# 用法:
#   ./vagrant-validate.sh [选项]
#
# 选项:
#   --skip-build    跳过构建, 直接使用 target/ 下已有的离线包
#   --no-destroy    验证结束后不销毁 VM (默认验证完即 vagrant destroy)
#   --test-addnode  验证 addnode 流程 (会额外启动 node4/node5)
#   --test-uninstall 验证 uninstall 流程 (install 后执行卸载再重装)
#   --debug         开启 deploy.sh 远程 DEBUG 日志
#   --proxy URL     构建代理 (如 http://127.0.0.1:10808)
#   -h, --help      显示帮助
#
# 流程:
#   1. 前置检查 (vagrant/libvirt/构建包)
#   2. 构建离线包 (可跳过)
#   3. vagrant up 启动三节点
#   4. 等待节点就绪 (含内核升级重启)
#   5. 拷贝离线包到 node1
#   6. 远程执行 deploy.sh install
#   7. 集群健康检查 (节点/Pod/DNS/存储/etcd/metrics)
#   8. (可选) addnode / uninstall 验证
#   9. 清理

set -euo pipefail

# ==================== 配置 ====================

REPO_DIR="$(cd "$(dirname "$0")" && pwd)"
NODE1_IP="192.168.121.11"
NODE2_IP="192.168.121.12"
NODE3_IP="192.168.121.13"
ALL_NODE_IPS=("${NODE1_IP}" "${NODE2_IP}" "${NODE3_IP}")
ADDNODE_IPS=("192.168.121.14" "192.168.121.15")
ALL_VAGRANT_IPS=("${ALL_NODE_IPS[@]}")
K8S_REGISTRY="${NODE1_IP}:5000"
K8S_DOMAIN=$(sed -n 's/^domain=//p' "${REPO_DIR}/config.ini" 2>/dev/null | head -1)
ADDNODE_HOSTNAMES=("node4.${K8S_DOMAIN:-k8s.local}" "node5.${K8S_DOMAIN:-k8s.local}")
BUSYBOX_IMAGE="${K8S_REGISTRY}/k8s/busybox:latest"
SSH_USER="root"
SSH_PORT="22"
SSH_KEY="${HOME}/.ssh/id_ed25519"
SSH_OPTS="-i ${SSH_KEY} -p ${SSH_PORT} -o ConnectTimeout=10 -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR"

# 超时(秒): 等待 VM 就绪 / 部署完成 / 健康检查
VM_READY_TIMEOUT=300
KERNEL_REBOOT_WAIT=120
DEPLOY_TIMEOUT=1800
HEALTH_TIMEOUT=900
ADDNODE_VM_READY_TIMEOUT=180

# ==================== 选项解析 ====================

SKIP_BUILD=0
NO_DESTROY=0
TEST_ADDNODE=0
TEST_UNINSTALL=0
DEBUG_FLAG=""
BUILD_PROXY=""

while [[ $# -gt 0 ]]; do
    case "$1" in
    --skip-build)    SKIP_BUILD=1; shift ;;
    --no-destroy)    NO_DESTROY=1; shift ;;
    --test-addnode)  TEST_ADDNODE=1; shift ;;
    --test-uninstall) TEST_UNINSTALL=1; shift ;;
    --debug)         DEBUG_FLAG="DEBUG=1"; shift ;;
    --proxy)         BUILD_PROXY="$2"; shift 2 ;;
    -h|--help)
        sed -n '2,/^$/p' "$0" | sed 's/^# \?//'
        exit 0 ;;
    *) echo "unknown option: $1"; exit 1 ;;
    esac
done

if [ ${TEST_ADDNODE} -eq 1 ]; then
    export K8S_VAGRANT_ADDNODE=1
    ALL_VAGRANT_IPS+=("${ADDNODE_IPS[@]}")
fi

# ==================== 日志 ====================

BOLD='\033[1m'; RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'; BLUE='\033[0;34m'; NC='\033[0m'
log()  { printf "${BOLD}${BLUE}[$(date +%H:%M:%S)]${NC} $*\n" >&2; }
ok()   { printf "${GREEN}[$(date +%H:%M:%S)] ✔ $*${NC}\n" >&2; }
warn() { printf "${YELLOW}[$(date +%H:%M:%S)] ⚠ $*${NC}\n" >&2; }
fail() { printf "${RED}[$(date +%H:%M:%S)] ✖ $*${NC}\n" >&2; }
die()  { fail "$*"; exit 1; }

# ==================== 前置检查 ====================

step_prerequisites() {
    log "前置检查"

    command -v vagrant >/dev/null 2>&1 || die "vagrant not found"
    command -v ssh >/dev/null 2>&1 || die "ssh not found"
    [ -f "${SSH_KEY}" ] || die "SSH key not found: ${SSH_KEY} (run: ssh-keygen -t ed25519 -N '' -f ${SSH_KEY})"

    # Vagrantfile 存在
    [ -f "${REPO_DIR}/Vagrantfile" ] || die "Vagrantfile not found in ${REPO_DIR}"

    # 检查 libvirt provider (vagrant-libvirt)
    if ! vagrant provider-list 2>/dev/null | grep -q libvirt; then
        if ! vagrant plugin list 2>/dev/null | grep -q vagrant-libvirt; then
            warn "vagrant-libvirt plugin not detected; if vagrant up fails, install it: vagrant plugin install vagrant-libvirt"
        fi
    fi

    ok "prerequisites check passed"
}

# ==================== 构建 ====================

step_build() {
    if [ ${SKIP_BUILD} -eq 1 ]; then
        log "跳过构建, 查找已有离线包"
        local pkg
        pkg=$(ls -t "${REPO_DIR}"/target/kubernetes-v*.tgz 2>/dev/null | head -1)
        [ -n "${pkg}" ] || die "no prebuilt package found in target/ (run without --skip-build or run ./build.sh first)"
        BUILT_TGZ="${pkg}"
        ok "using prebuilt package: ${BUILT_TGZ}"
        return
    fi

    log "构建离线包"
    cd "${REPO_DIR}"

    if [ -n "${BUILD_PROXY}" ]; then
        export http_proxy="${BUILD_PROXY}" https_proxy="${BUILD_PROXY}"
        log "using proxy: ${BUILD_PROXY}"
    fi

    # 清理旧构建戳, 确保完整重建
    rm -rf "${REPO_DIR}/build" "${REPO_DIR}/pkg/.stamps"

    bash ./build.sh 2>&1 | tee /tmp/vagrant-validate-build.log
    local pkg
    pkg=$(ls -t "${REPO_DIR}"/target/kubernetes-v*.tgz 2>/dev/null | head -1)
    [ -n "${pkg}" ] || die "build failed: no .tgz found in target/"
    BUILT_TGZ="${pkg}"
    ok "build completed: ${BUILT_TGZ}"
}

# ==================== Vagrant 启动 ====================

step_vagrant_up() {
    log "启动 Vagrant 集群 (${#ALL_VAGRANT_IPS[@]} 节点)"
    cd "${REPO_DIR}"
    vagrant destroy -f 2>/dev/null || true
    vagrant up 2>&1 | tee /tmp/vagrant-validate-up.log

    # Vagrantfile 可能在 provision 中升级内核并 reboot
    # 等待所有节点 SSH 可达
    log "等待节点 SSH 可达 (最长 ${VM_READY_TIMEOUT}s)"
    wait_for_ssh "${ALL_VAGRANT_IPS[@]}" "${VM_READY_TIMEOUT}"

    # 检测是否发生了内核升级重启, 额外等待
    local rebooted=0
    for ip in "${ALL_VAGRANT_IPS[@]}"; do
        # provision 脚本输出 "kernel upgraded" 时会 reboot; 检查 uptime
        local uptime_str
        uptime_str=$(ssh ${SSH_OPTS} ${SSH_USER}@${ip} 'cat /proc/uptime' 2>/dev/null | awk '{print $1}')
        if [ -n "${uptime_str}" ]; then
            local secs=${uptime_str%.*}
            if [ ${secs} -lt ${KERNEL_REBOOT_WAIT} ]; then
                rebooted=1
                log "${ip} 最近重启 (uptime ${secs}s), 可能是内核升级, 等待稳定..."
            fi
        fi
    done

    if [ ${rebooted} -eq 1 ]; then
        sleep 30
        wait_for_ssh "${ALL_VAGRANT_IPS[@]}" 60
    fi

    ok "all ${#ALL_VAGRANT_IPS[@]} nodes are SSH reachable"

    # 验证 node1 可免密登录其他节点 (deploy.sh 依赖)
    log "验证 node1 → 其他节点 SSH 免密"
    for peer in "${ALL_VAGRANT_IPS[@]}"; do
        if [ "${peer}" == "${NODE1_IP}" ]; then
            continue
        fi
        if ! ssh ${SSH_OPTS} ${SSH_USER}@${NODE1_IP} \
            "ssh -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null ${SSH_USER}@${peer} 'echo ok'" 2>/dev/null | grep -q ok; then
            die "node1 cannot passwordless-SSH to ${peer}; check Vagrantfile provision"
        fi
    done
    ok "node1 cluster SSH key works"
}

# ==================== Docker 共存标记 ====================

# 在部署前启动 Docker 标记容器, 部署后验证仍存活
step_docker_marker() {
    log "启动 Docker 标记容器 (deploy 前)"
    for ip in "${ALL_VAGRANT_IPS[@]}"; do
        # 用节点自身的 sleep + 动态库现场构造镜像, 避免依赖 Docker Hub
        if ssh ${SSH_OPTS} ${SSH_USER}@${ip} 'bash -s' <<'REMOTE'
set -euo pipefail
root=/tmp/k8s-docker-marker
rm -rf "${root}"
mkdir -p "${root}/bin"
sleep_bin=$(command -v sleep)
cp -L "${sleep_bin}" "${root}/bin/sleep"
while IFS= read -r lib; do
    [ -n "${lib}" ] || continue
    mkdir -p "${root}$(dirname "${lib}")"
    cp -L "${lib}" "${root}${lib}"
done < <(ldd "${sleep_bin}" 2>/dev/null | awk '{for (i=1; i<=NF; i++) if ($i ~ /^\//) print $i}' | sort -u)
tar -C "${root}" -cf - . | docker import - k8s-coexist-test:local >/dev/null
docker rm -f k8s-coexist-test >/dev/null 2>&1 || true
docker run -d --name k8s-coexist-test --restart always k8s-coexist-test:local /bin/sleep 36000 >/dev/null
docker ps --filter name=k8s-coexist-test --format "{{.Names}} {{.Status}}"
REMOTE
        then
            ok "${ip}: Docker marker started"
        else
            warn "${ip}: Docker marker failed, continuing anyway"
        fi
    done
}

# ==================== 部署 ====================

step_deploy() {
    log "拷贝离线包到 node1"
    local remote_dir="/root"
    scp ${SSH_OPTS} "${BUILT_TGZ}" ${SSH_USER}@${NODE1_IP}:${remote_dir}/k8s-deploy.tgz

    log "解压并执行 deploy.sh install (超时 ${DEPLOY_TIMEOUT}s)"
    local deploy_cmd="cd ${remote_dir} && rm -rf k8s-deploy && tar xzf k8s-deploy.tgz && cd k8s-deploy && ${DEBUG_FLAG} ./deploy.sh install"

    # 用 timeout 包裹, 避免 deploy.sh 内部卡死
    if ! ssh ${SSH_OPTS} ${SSH_USER}@${NODE1_IP} "timeout ${DEPLOY_TIMEOUT} bash -lc '${deploy_cmd}'" 2>&1 | tee /tmp/vagrant-validate-deploy.log; then
        fail "deploy.sh install failed"
        # 拉取关键诊断信息
        log "拉取节点状态诊断..."
        ssh ${SSH_OPTS} ${SSH_USER}@${NODE1_IP} 'cd ~/k8s-deploy && export KUBECONFIG=~/k8s-deploy/admin.kubeconfig 2>/dev/null; /usr/local/bin/kubectl get node -o wide 2>/dev/null || true; /usr/local/bin/kubectl get pod -A 2>/dev/null || true; systemctl status kubelet --no-pager 2>/dev/null | tail -20 || true; journalctl -u kubelet --no-pager -n 30 2>/dev/null || true' 2>/dev/null || true
        die "deployment failed, see /tmp/vagrant-validate-deploy.log"
    fi
    ok "deploy.sh install completed"
}

# ==================== 健康检查 ====================

step_health_check() {
    log "集群健康检查 (超时 ${HEALTH_TIMEOUT}s)"

    # 封装: 在 node1 上用 kubectl 执行命令
    kubectl() {
        ssh ${SSH_OPTS} ${SSH_USER}@${NODE1_IP} "cd /root/k8s-deploy && KUBECONFIG=/root/k8s-deploy/admin.kubeconfig /usr/local/bin/kubectl $*" 2>/dev/null
    }
    # 封装: 在 node1 上用 etcdctl 执行命令
    etcdctl() {
        ssh ${SSH_OPTS} ${SSH_USER}@${NODE1_IP} "cd /root/k8s-deploy && ETCDCTL_API=3 /usr/local/bin/etcdctl --cacert=/etc/kubernetes/pki/etcd-ca.pem --cert=/etc/kubernetes/pki/etcd.pem --key=/etc/kubernetes/pki/etcd-key.pem $*" 2>/dev/null
    }

    local errors=0

    # --- 1. 节点状态 ---
    log "[1/8] 检查节点 Ready 状态"
    local node_ready
    node_ready=$(kubectl get node --no-headers 2>/dev/null | awk '$2 ~ /^Ready/ {count++} END {print count+0}')
    if [ "${node_ready}" -eq 3 ]; then
        ok "3 nodes all Ready"
    else
        fail "expected 3 Ready nodes, got ${node_ready}"
        kubectl get node -o wide 2>/dev/null || true
        errors=$((errors + 1))
    fi

    # --- 2. Pod 状态 ---
    log "[2/8] 检查所有 Pod Running"
    local not_running
    not_running=$(kubectl get pod -A --no-headers 2>/dev/null | awk '$4 != "Running" && $4 != "Completed" {print}')
    if [ -z "${not_running}" ]; then
        ok "all pods Running"
    else
        fail "pods not Running:"
        printf '%s\n' "${not_running}" | head -20
        errors=$((errors + 1))
    fi

    # --- 3. etcd 集群健康 ---
    log "[3/8] 检查 etcd 集群健康"
    local etcd_out
    etcd_out=$(etcdctl endpoint health --endpoints=https://${NODE1_IP}:2379,https://${NODE2_IP}:2379,https://${NODE3_IP}:2379 2>/dev/null || true)
    local etcd_ok
    etcd_ok=$(echo "${etcd_out}" | grep -c 'is healthy')
    if [ "${etcd_ok}" -eq 3 ]; then
        ok "etcd cluster: 3/3 endpoints healthy"
    else
        fail "etcd not fully healthy (${etcd_ok}/3):"
        printf '%s\n' "${etcd_out}"
        errors=$((errors + 1))
    fi

    # --- 4. CoreDNS ---
    log "[4/8] 检查 CoreDNS 解析"
    local coredns_pods
    coredns_pods=$(kubectl get pod -n kube-system -l k8s-app=kube-dns --no-headers 2>/dev/null | awk '$4 == "Running" {count++} END {print count+0}')
    if [ "${coredns_pods}" -ge 1 ]; then
        ok "CoreDNS pods Running (${coredns_pods})"
    else
        fail "no CoreDNS pod Running"
        errors=$((errors + 1))
    fi

    # DNS 解析测试: 创建临时 pod 执行 nslookup
    log "  DNS 解析测试..."
    if kubectl run dns-test --image="${BUSYBOX_IMAGE}" --image-pull-policy=IfNotPresent \
        --restart=Never --command -- sleep 60 2>/dev/null; then
        local nslookup_out
        if kubectl wait --for=condition=Ready pod/dns-test --timeout=120s >/dev/null 2>&1; then
            nslookup_out=$(kubectl exec dns-test -- nslookup kubernetes.default 2>/dev/null || true)
        fi
        if echo "${nslookup_out:-}" | grep -q 'Name:.*kubernetes.default'; then
            ok "DNS resolution: kubernetes.default resolved"
        else
            fail "DNS resolution failed"
            errors=$((errors + 1))
        fi
        kubectl delete pod dns-test --force --grace-period=0 2>/dev/null || true
    else
        warn "could not create dns-test pod, skipping DNS resolution test"
    fi

    # --- 5. Calico / CNI ---
    log "[5/8] 检查 Calico CNI"
    local calico_pods
    calico_pods=$(kubectl get pod -n kube-system -l k8s-app=calico-node --no-headers 2>/dev/null | awk '$4 == "Running" {count++} END {print count+0}')
    if [ "${calico_pods}" -eq 3 ]; then
        ok "Calico node pods Running (3/3)"
    else
        fail "expected 3 Calico pods, got ${calico_pods}"
        kubectl get pod -n kube-system -l k8s-app=calico-node 2>/dev/null || true
        errors=$((errors + 1))
    fi

    # 跨节点 Pod 通信测试
    log "  跨节点 Pod 通信测试..."
    if kubectl apply -f - <<YAML 2>/dev/null
apiVersion: apps/v1
kind: Deployment
metadata:
  name: nettest
  labels:
    app: nettest
spec:
  replicas: 3
  selector:
    matchLabels:
      app: nettest
  template:
    metadata:
      labels:
        app: nettest
    spec:
      affinity:
        podAntiAffinity:
          requiredDuringSchedulingIgnoredDuringExecution:
          - labelSelector:
              matchLabels:
                app: nettest
            topologyKey: kubernetes.io/hostname
      containers:
      - name: nettest
        image: ${BUSYBOX_IMAGE}
        command: ["sleep", "3600"]
YAML
    then
        if kubectl rollout status deploy/nettest --timeout=180s >/dev/null 2>&1; then
            local nettest_lines node_count src_pod dst_ip
            nettest_lines=$(kubectl get pods -l app=nettest -o wide --no-headers 2>/dev/null || true)
            node_count=$(printf '%s\n' "${nettest_lines}" | awk '$3 == "Running" {print $7}' | sort -u | wc -l)
            if [ "${node_count}" -ne 3 ]; then
                fail "nettest pods not distributed across 3 nodes"
                errors=$((errors + 1))
            else
                src_pod=$(printf '%s\n' "${nettest_lines}" | awk '$3 == "Running" {print $1; exit}')
                dst_ip=$(printf '%s\n' "${nettest_lines}" | awk '$3 == "Running" {n++; if (n == 2) {print $6; exit}}')
                if [ -n "${src_pod}" ] && [ -n "${dst_ip}" ] &&
                    kubectl exec "${src_pod}" -- ping -c 1 -W 2 "${dst_ip}" >/dev/null 2>&1; then
                    ok "cross-node pod networking OK (${src_pod} -> ${dst_ip})"
                else
                    fail "cross-node pod ping failed (${src_pod:-?} -> ${dst_ip:-?})"
                    errors=$((errors + 1))
                fi
            fi
        else
            fail "nettest deployment did not become 3/3 Ready"
            kubectl get pods -l app=nettest -o wide 2>/dev/null || true
            errors=$((errors + 1))
        fi
        kubectl delete deploy nettest --force --grace-period=0 2>/dev/null || true
    else
        fail "could not create nettest deployment"
        errors=$((errors + 1))
    fi

    # --- 6. metrics-server ---
    log "[6/8] 检查 metrics-server"
    local metrics_pods
    metrics_pods=$(kubectl get pod -n kube-system -l k8s-app=metrics-server --no-headers 2>/dev/null | awk '$4 == "Running" {count++} END {print count+0}')
    if [ "${metrics_pods}" -ge 1 ]; then
        ok "metrics-server pod Running"
    else
        fail "metrics-server not Running"
        errors=$((errors + 1))
    fi

    # kubectl top node (需要 metrics-server 就绪, 可能需额外等待)
    log "  等待 metrics 数据可用..."
    local top_ok=0
    for _ in $(seq 1 12); do
        if kubectl top node 2>/dev/null | grep -q 'CPU'; then
            top_ok=1; break
        fi
        sleep 10
    done
    if [ ${top_ok} -eq 1 ]; then
        ok "kubectl top node works"
    else
        warn "kubectl top node not ready yet (metrics-server may still be initializing)"
    fi

    # --- 7. local-path provisioner ---
    log "[7/8] 检查 local-path-provisioner + PVC"
    local localpath_pods
    localpath_pods=$(kubectl get pod -n local-path-storage --no-headers 2>/dev/null | awk '$4 == "Running" {count++} END {print count+0}')
    if [ "${localpath_pods}" -ge 1 ]; then
        ok "local-path-provisioner Running"
    else
        fail "local-path-provisioner not Running"
        errors=$((errors + 1))
    fi

    # PVC 动态制备测试
    log "  PVC 动态制备测试..."
    if kubectl apply -f - <<'YAML' 2>/dev/null
apiVersion: v1
kind: PersistentVolumeClaim
metadata:
  name: pvc-test
spec:
  accessModes: ["ReadWriteOnce"]
  storageClassName: local-path
  resources:
    requests:
      storage: 1Mi
YAML
    then
        local pv_bound=0
        for _ in $(seq 1 12); do
            local pvc_status
            pvc_status=$(kubectl get pvc pvc-test --no-headers 2>/dev/null | awk '{print $2}')
            if [ "${pvc_status}" == "Bound" ]; then
                pv_bound=1; break
            fi
            sleep 5
        done
        if [ ${pv_bound} -eq 1 ]; then
            ok "PVC pvc-test bound (dynamic provisioning OK)"
        else
            fail "PVC pvc-test not bound within 60s"
            kubectl get pvc pvc-test 2>/dev/null || true
            errors=$((errors + 1))
        fi
        kubectl delete pvc pvc-test --force --grace-period=0 2>/dev/null || true
    else
        warn "could not create test PVC, skipping dynamic provisioning test"
    fi

    # --- 8. HA apiserver 负载均衡 ---
    log "[8/8] 检查 HA apiserver 负载均衡 (127.0.0.1:8443)"
    local ha_ok=0
    for ip in "${ALL_NODE_IPS[@]}"; do
        local healthz
        healthz=$(ssh ${SSH_OPTS} ${SSH_USER}@${ip} 'curl -sk --connect-timeout 5 https://127.0.0.1:8443/healthz 2>/dev/null || echo "FAIL"' 2>/dev/null)
        if [ "${healthz}" == "ok" ]; then
            ha_ok=$((ha_ok + 1))
        else
            warn "${ip} haproxy healthz: ${healthz}"
        fi
    done
    if [ ${ha_ok} -eq 3 ]; then
        ok "HA apiserver: 3/3 nodes healthz=ok"
    else
        fail "HA apiserver: ${ha_ok}/3 nodes healthy"
        errors=$((errors + 1))
    fi

    # --- 9. Docker 共存验证 ---
    log "[9/9] Docker 与 k8s containerd 共存验证"
    local docker_ok=0
    for ip in "${ALL_NODE_IPS[@]}"; do
        # Docker daemon 活跃
        if ssh ${SSH_OPTS} ${SSH_USER}@${ip} 'systemctl is-active --quiet docker && docker ps --filter name=k8s-coexist-test --format "{{.Status}}" 2>/dev/null | grep -q Up' 2>/dev/null; then
            docker_ok=$((docker_ok + 1))
            ok "${ip}: Docker daemon + marker container still running"
        else
            fail "${ip}: Docker compromised or marker container lost"
            ssh ${SSH_OPTS} ${SSH_USER}@${ip} 'echo "=== docker status ==="; systemctl status docker --no-pager 2>/dev/null | head -10; echo "=== docker ps ==="; docker ps -a 2>/dev/null | head -5; echo "=== containerd services ==="; systemctl list-units --type=service | grep containerd 2>/dev/null' 2>/dev/null || true
            errors=$((errors + 1))
        fi
    done
    # k8s 独立 containerd/service/config 验证
    local k8s_ctrd_ok
    k8s_ctrd_ok=$(ssh ${SSH_OPTS} ${SSH_USER}@${NODE1_IP} \
        'systemctl is-active --quiet containerd-k8s &&
         systemctl cat containerd-k8s | grep -Fq -- "--config=/etc/containerd-k8s/config.toml" &&
         grep -Fq "/etc/containerd-k8s/certs.d" /etc/containerd-k8s/config.toml &&
         grep -Fq "/etc/containerd-k8s/conf.d" /etc/containerd-k8s/config.toml &&
         ! grep -Fq "/etc/containerd/conf.d" /etc/containerd-k8s/config.toml &&
         grep -Fq "/usr/local/k8s-deploy/libexec/cni" /etc/containerd-k8s/config.toml &&
         grep -Fq "/etc/containerd-k8s/cni/net.d" /etc/containerd-k8s/config.toml &&
         test -x /usr/local/k8s-deploy/bin/containerd &&
         ls /var/lib/containerd-k8s/ 2>/dev/null | head -1 | grep -q . && echo OK || echo FAIL' 2>/dev/null)
    if [ "${k8s_ctrd_ok}" == "OK" ]; then
        ok "k8s containerd 服务、配置、运行时与 CNI 目录隔离正常"
    else
        fail "k8s containerd isolation broken"
        errors=$((errors + 1))
    fi
    echo
    if [ ${errors} -eq 0 ]; then
        ok "==================== 健康检查全部通过 ===================="
    else
        fail "健康检查有 ${errors} 项失败"
        log "节点详情:"
        kubectl get node -o wide 2>/dev/null | head -10
        log "Pod 概览:"
        kubectl get pod -A 2>/dev/null | head -20
    fi

    return ${errors}
}

# ==================== Addnode 验证 ====================

step_test_addnode() {
    log "=== addnode 验证 ==="

    log "在 node1 执行 ./deploy.sh addnode (node4/node5)"
    if ! ssh ${SSH_OPTS} ${SSH_USER}@${NODE1_IP} \
        "cd /root/k8s-deploy && timeout ${DEPLOY_TIMEOUT} ./deploy.sh addnode" 2>&1 |
        tee /tmp/vagrant-validate-addnode.log; then
        fail "deploy.sh addnode failed, see /tmp/vagrant-validate-addnode.log"
        return 1
    fi

    local node_lines ready
    node_lines=$(ssh ${SSH_OPTS} ${SSH_USER}@${NODE1_IP} \
        'cd /root/k8s-deploy && KUBECONFIG=/root/k8s-deploy/admin.kubeconfig /usr/local/bin/kubectl get node --no-headers' 2>/dev/null)
    ready=$(printf '%s\n' "${node_lines}" | awk '$2 ~ /^Ready/ {count++} END {print count+0}')
    if [ "${ready}" -ne "${#ALL_VAGRANT_IPS[@]}" ]; then
        fail "expected ${#ALL_VAGRANT_IPS[@]} Ready nodes after addnode, got ${ready}"
        printf '%s\n' "${node_lines}"
        return 1
    fi

    local hostname
    for hostname in "${ADDNODE_HOSTNAMES[@]}"; do
        if ! printf '%s\n' "${node_lines}" | awk -v n="${hostname}" '$1 == n && $2 ~ /^Ready/ {found=1} END {exit !found}'; then
            fail "${hostname} not Ready after addnode"
            return 1
        fi
    done

    for ip in "${ADDNODE_IPS[@]}"; do
        if ! ssh ${SSH_OPTS} ${SSH_USER}@${ip} \
            'systemctl is-active --quiet containerd-k8s &&
             systemctl is-active --quiet docker &&
             docker ps --filter name=k8s-coexist-test --format "{{.Status}}" 2>/dev/null | grep -q Up &&
             test -x /usr/local/k8s-deploy/bin/containerd && echo OK' 2>/dev/null | grep -q OK; then
            fail "${ip} isolated runtime or Docker coexistence is broken"
            return 1
        fi
    done

    ok "addnode 完成: node4/node5 Ready，独立 containerd 与 Docker 共存正常"
    return 0
}

# ==================== Uninstall 验证 ====================

step_test_uninstall() {
    log "=== uninstall 验证 ==="
    local failures=0 uninstall_arg="" residual
    if [ ${TEST_ADDNODE} -eq 1 ]; then
        uninstall_arg=" all"
    fi

    log "在 node1 执行 ./uninstall.sh${uninstall_arg}"
    if ! ssh ${SSH_OPTS} ${SSH_USER}@${NODE1_IP} \
        "cd /root/k8s-deploy && ./uninstall.sh${uninstall_arg}" 2>&1 |
        tee /tmp/vagrant-validate-uninstall.log; then
        fail "uninstall.sh 返回非零, 检查 /tmp/vagrant-validate-uninstall.log"
        failures=$((failures + 1))
    fi

    log "验证卸载后残留"
    for ip in "${ALL_VAGRANT_IPS[@]}"; do
        if ! residual=$(ssh ${SSH_OPTS} ${SSH_USER}@${ip} 'bash -s' 2>/dev/null <<'REMOTE'
found=0
if pgrep -f '^(/usr/local/bin/(kubelet|kube-apiserver|kube-controller-manager|kube-scheduler|kube-proxy|etcd)|/usr/local/k8s-deploy/bin/containerd)' >/dev/null 2>&1; then
    echo "PROCESS"
    found=1
fi
for p in /etc/kubernetes /var/lib/etcd /var/lib/kubelet /usr/local/k8s-deploy \
    /etc/containerd-k8s /var/lib/containerd-k8s /run/containerd-k8s \
    /var/lib/registry /var/lib/k8s-deploy /etc/sysctl.d/k8s.conf \
    /etc/security/limits.d/kubernetes.conf /etc/systemd/system.conf.d/kubernetes.conf \
    /etc/modules-load.d/kubernetes.conf; do
    [ ! -e "${p}" ] || { echo "PATH:${p}"; found=1; }
done
for u in kubelet kube-proxy containerd-k8s kube-apiserver kube-controller-manager kube-scheduler etcd; do
    f="/etc/systemd/system/${u}.service"
    [ ! -e "${f}" ] || { echo "UNIT:${f}"; found=1; }
done
exit "${found}"
REMOTE
        ); then
            if [ -n "${residual}" ]; then
                fail "${ip} 卸载后仍有残留:"
                printf '%s\n' "${residual}"
            else
                fail "${ip} 残留检查 SSH 执行失败"
            fi
            failures=$((failures + 1))
        fi
    done

    if [ ${failures} -eq 0 ]; then
        ok "uninstall 清理干净"
    fi

    # 重新部署, 确认集群可恢复
    log "重新执行 deploy.sh install"
    if ssh ${SSH_OPTS} ${SSH_USER}@${NODE1_IP} "cd /root/k8s-deploy && timeout ${DEPLOY_TIMEOUT} ./deploy.sh install" 2>&1 | tee /tmp/vagrant-validate-reinstall.log; then
        ok "重新部署成功, 集群恢复"
        sleep 15
        local health_rc=0
        step_health_check || health_rc=$?
        if [ ${health_rc} -ne 0 ]; then
            fail "重新部署后健康检查失败"
            failures=$((failures + 1))
        fi
    else
        fail "重新部署失败"
        failures=$((failures + 1))
    fi

    return ${failures}
}

# ==================== 清理 ====================

step_cleanup() {
    if [ ${NO_DESTROY} -eq 1 ]; then
        log "--no-destroy: 保留 VM, 跳过清理"
        log "可手动登录: ssh ${SSH_OPTS} ${SSH_USER}@${NODE1_IP}"
        log "手动销毁: cd ${REPO_DIR} && vagrant destroy -f"
        return
    fi

    log "销毁 Vagrant VM"
    cd "${REPO_DIR}"
    vagrant destroy -f 2>/dev/null || true
    ok "VM 已销毁"
}

# ==================== 工具函数 ====================

# 用法: wait_for_ssh <ip1> [ip2...] <timeout_sec>
wait_for_ssh() {
    local timeout="${@: -1}"
    local ips=("${@:1:$#-1}")
    local elapsed=0
    local all_ok=0
    while [ ${elapsed} -lt ${timeout} ]; do
        all_ok=1
        for ip in "${ips[@]}"; do
            if ! ssh ${SSH_OPTS} ${SSH_USER}@${ip} 'true' 2>/dev/null; then
                all_ok=0
                break
            fi
        done
        if [ ${all_ok} -eq 1 ]; then
            return 0
        fi
        sleep 5
        elapsed=$((elapsed + 5))
    done
    die "SSH unreachable after ${timeout}s for nodes: ${ips[*]}"
}

# 脚本中断时清理
trap 'die "interrupted by signal"' INT TERM
trap step_cleanup EXIT

# ==================== 主流程 ====================

main() {
    echo
    log "==================== Vagrant 集群部署验证 ===================="
    log "仓库: ${REPO_DIR}"
    log "节点: ${ALL_VAGRANT_IPS[*]}"
    log "选项: skip-build=${SKIP_BUILD} no-destroy=${NO_DESTROY} addnode=${TEST_ADDNODE} uninstall=${TEST_UNINSTALL} debug=${DEBUG_FLAG}"
    echo

    step_prerequisites
    step_build
    step_vagrant_up
    step_docker_marker
    step_deploy

    HEALTH_RC=0
    step_health_check || HEALTH_RC=$?

    if [ ${TEST_ADDNODE} -eq 1 ]; then
        step_test_addnode || HEALTH_RC=$((HEALTH_RC + 1))
    fi

    if [ ${TEST_UNINSTALL} -eq 1 ]; then
        step_test_uninstall || HEALTH_RC=$((HEALTH_RC + 1))
    fi

    echo
    if [ ${HEALTH_RC} -eq 0 ]; then
        ok "==================== 验证通过 ===================="
    else
        fail "==================== 验证失败 (${HEALTH_RC} 项检查未通过) ===================="
    fi

    exit ${HEALTH_RC}
}

main "$@"
