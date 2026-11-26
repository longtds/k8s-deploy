# shellcheck shell=bash

# remote_exec_soft 失败时只记录, 由 uninstall.sh 汇总为最终退出码
function uninstall_soft() {
    if remote_exec_soft "$@"; then
        return 0
    fi
    uninstall_rc=1
    return 1
}

function delete_resource() {
    deployments=$(kubectl get deploy --all-namespaces -o jsonpath='{range .items[*]}{.metadata.namespace}/{.metadata.name}{"\n"}{end}')
    statefulsets=$(kubectl get sts --all-namespaces -o jsonpath='{range .items[*]}{.metadata.namespace}/{.metadata.name}{"\n"}{end}')
    daemonsets=$(kubectl get ds --all-namespaces -o jsonpath='{range .items[*]}{.metadata.namespace}/{.metadata.name}{"\n"}{end}')
    replicasets=$(kubectl get rs --all-namespaces -o jsonpath='{range .items[*]}{.metadata.namespace}/{.metadata.name}{"\n"}{end}')

    if [ -n "$replicasets" ]; then
        for REPLICASET in ${replicasets}; do
            NAMESPACE=$(echo $REPLICASET | cut -d/ -f1)
            NAME=$(echo $REPLICASET | cut -d/ -f2)
            kubectl delete replicaset $NAME -n $NAMESPACE
        done
    fi

    if [ -n "$deployments" ]; then
        for DEPLOYMENT in ${deployments}; do
            NAMESPACE=$(echo $DEPLOYMENT | cut -d/ -f1)
            NAME=$(echo $DEPLOYMENT | cut -d/ -f2)
            kubectl delete deployment $NAME -n $NAMESPACE
        done
    fi

    if [ -n "$statefulsets" ]; then
        for STATEFULSET in ${statefulsets}; do
            NAMESPACE=$(echo $STATEFULSET | cut -d/ -f1)
            NAME=$(echo $STATEFULSET | cut -d/ -f2)
            kubectl delete statefulset $NAME -n $NAMESPACE
        done
    fi

    if [ -n "$daemonsets" ]; then
        for DAEMONSET in ${daemonsets}; do
            NAMESPACE=$(echo $DAEMONSET | cut -d/ -f1)
            NAME=$(echo $DAEMONSET | cut -d/ -f2)
            kubectl delete daemonset $NAME -n $NAMESPACE
        done
    fi

    max_retry=10
    retry_count=0
    # 用 --no-headers 避免匹配表头 "NAMESPACE" 导致死循环; 仅在仍有 Pod 行时继续等待
    while [ -n "$(kubectl get po -A --no-headers 2>/dev/null)" ]; do
        kubectl get po -A
        sleep 5
        retry_count=$((retry_count + 1))
        if [ ${retry_count} -ge ${max_retry} ]; then
            # 优雅删除超时: kubelet 失联时 Pod 会卡在 Terminating, 强制删除打破 finalizer
            kubectl delete pod --all --all-namespaces --force --grace-period=0 2>/dev/null
            kubectl delete pvc --all --all-namespaces 2>/dev/null
            kubectl delete pv --all --all-namespaces 2>/dev/null
            kubectl delete sc --all --all-namespaces 2>/dev/null
            # calico 等 CRD 自带 finalizer, apiserver 下线后无法完成, 先清空 finalizer 再删除
            kubectl patch crd --all -p '{"metadata":{"finalizers":[]}}' --type=merge 2>/dev/null
            kubectl delete crd --all --all-namespaces 2>/dev/null
            # 宽限一轮后仍有残留则跳出, 防止卸载死循环
            sleep 5
            if [ -n "$(kubectl get po -A --no-headers 2>/dev/null)" ]; then
                warn "some pods still exist after force delete, skip pod cleanup"
                break
            fi
        fi
    done
}

function delete_service() {
    args=("$@")
    num=$#

    if uninstall_soft ${master_node[0]} "if CONTAINERD_ADDRESS=${containerd_socket} ${runtime_bin_path}/nerdctl ps | grep registry; then CONTAINERD_ADDRESS=${containerd_socket} ${runtime_bin_path}/nerdctl rm -f registry; fi"; then
        success "removed registry on ${master_node[0]}"
    fi

    command1="rm ${systemd_path}/{kubelet.service,kube-proxy.service} -rf
rm /etc/systemd/system/${containerd_service}.service -rf
systemctl daemon-reload"

    for ((i = 0; i < num; i++)); do
        if uninstall_soft ${args[${i}]} "if CONTAINERD_ADDRESS=${containerd_socket} ${runtime_bin_path}/nerdctl ps | grep apiproxy; then CONTAINERD_ADDRESS=${containerd_socket} ${runtime_bin_path}/nerdctl rm -f apiproxy; fi"; then
            success "removed apiproxy on ${args[${i}]}"
        fi

        if uninstall_soft ${args[${i}]} "if systemctl cat kubelet.service >/dev/null 2>&1; then systemctl stop kubelet; fi"; then
            success "stoped kubelet on ${args[${i}]}"
        fi

        if uninstall_soft ${args[${i}]} "if systemctl cat ${containerd_service}.service >/dev/null 2>&1; then systemctl stop ${containerd_service}; fi"; then
            success "stoped containerd on ${args[${i}]}"
        fi

        if uninstall_soft ${args[${i}]} "${command1}"; then
            success "delete services on ${args[${i}]}"
        fi
    done

    command2="rm ${systemd_path}/{kube-apiserver.service,kube-controller-manager.service,kube-scheduler.service,etcd.service} -rf
systemctl daemon-reload"

    for i in "${master_node[@]}"; do
        if uninstall_soft ${i} "if systemctl cat kube-scheduler.service >/dev/null 2>&1; then systemctl stop kube-scheduler; fi"; then
            success "stoped kube-scheduler on ${i}"
        fi

        if uninstall_soft ${i} "if systemctl cat kube-controller-manager.service >/dev/null 2>&1; then systemctl stop kube-controller-manager; fi"; then
            success "stoped kube-controller-manager on ${i}"
        fi

        if uninstall_soft ${i} "if systemctl cat kube-apiserver.service >/dev/null 2>&1; then systemctl stop kube-apiserver; fi"; then
            success "stoped kube-apiserver on ${i}"
        fi

        if uninstall_soft ${i} "if systemctl cat etcd.service >/dev/null 2>&1; then systemctl stop etcd; fi"; then
            success "stoped etcd on ${i}"
        fi

        if uninstall_soft ${i} "rm ~/.kube -rf"; then
            success "deleted kubeconfig on ${i}"
        fi

        if uninstall_soft ${i} "${command2}"; then
            success "delete services on ${i}"
        fi
    done
}

function delete_config() {
    args=("$@")
    num=$#

    command="rm ${conf_path} -rf
rm ${containerd_config_dir} -rf
rm /etc/sysctl.d/k8s.conf /etc/sysctl.d/kubernetes.conf -f
rm /etc/security/limits.d/kubernetes.conf -f
rm /etc/systemd/system.conf.d/kubernetes.conf -f
rm /etc/modules-load.d/kubernetes.conf -rf"
    for ((i = 0; i < num; i++)); do
        if uninstall_soft ${args[${i}]} "${command}"; then
            success "deleted configs on ${args[${i}]}"
        fi
    done
}

function delete_bin() {
    args=("$@")
    num=$#

    command="rm ${runtime_path} -rf
rm ${bin_path}/{kube-apiserver,kube-controller-manager,kube-scheduler,kubelet,kube-proxy,kubectl,k9s,cfssl,cfssljson,etcd,etcdctl} -rf"
    for ((i = 0; i < num; i++)); do
        if uninstall_soft ${args[${i}]} "${command}"; then
            success "deleted bin files on ${args[${i}]}"
        fi
    done
}

function kill_process() {
    args=("$@")
    num=$#

    # 精确匹配本工具部署的二进制全路径, 避免 `ps | grep kube` 误杀同名无关进程或 grep 自身
    # pkill 无匹配返回 1, 整体用 || true 容忍
    command="for p in \
${bin_path}/kube-apiserver ${bin_path}/kube-controller-manager ${bin_path}/kube-scheduler \
${bin_path}/kubelet ${bin_path}/kube-proxy ${bin_path}/etcd ${bin_path}/etcdctl ${bin_path}/cfssl; do
    pkill -9 -f \"^\${p}\" 2>/dev/null || true
done
pkill -9 -f \"^${runtime_path}/\" 2>/dev/null || true
true"
    for ((i = 0; i < num; i++)); do
        if uninstall_soft ${args[${i}]} "${command}"; then
            success "killed containerd and kube process on ${args[${i}]}"
        fi
    done
}

function umount_path() {
    args=("$@")
    num=$#

    command="for mount in \$(df | grep -F '/var/lib/kubelet' | awk '{print \$6}');do umount \$mount;done
for mount in \$(df | grep -F '${containerd_root}' | awk '{print \$6}');do umount \$mount;done"
    for ((i = 0; i < num; i++)); do
        if uninstall_soft ${args[${i}]} "${command}"; then
            success "umounted paths on ${args[${i}]}"
        fi
    done
}

function delete_data() {
    args=("$@")
    num=$#

    for ((i = 0; i < num; i++)); do
        if uninstall_soft ${args[${i}]} "rm ${conf_path} -rf"; then
            success "deleted cfg_path on ${args[${i}]}"
        fi

        if uninstall_soft ${args[${i}]} "rm ${etcd_data_path} -rf"; then
            success "deleted etcd_data_path on ${args[${i}]}"
        fi

        if uninstall_soft ${args[${i}]} "rm ${registry_data_path} -rf"; then
            success "deleted registry_path on ${args[${i}]}"
        fi

        if uninstall_soft ${args[${i}]} "rm ${containerd_root} -rf"; then
            success "deleted containerd data on ${args[${i}]}"
        fi

        if uninstall_soft ${args[${i}]} "rm ${containerd_state} -rf"; then
            success "deleted containerd state on ${args[${i}]}"
        fi

        if uninstall_soft ${args[${i}]} "rm $(dirname "${registry_stamp_path}") -rf"; then
            success "deleted registry stamp on ${args[${i}]}"
        fi

        if uninstall_soft ${args[${i}]} "rm /var/lib/kubelet -rf"; then
            success "deleted kubelet data on ${args[${i}]}"
        fi
    done
}

function delete_local() {
    if [ -d ${run_path}/pki ]; then
        rm ${run_path}/pki -rf && success "deleted pki dir on localhost"
    fi

    if [ -f ${run_path}/admin.kubeconfig ]; then
        rm ${run_path}/admin.kubeconfig -f && success "deleted kubeconfig on localhost"
    fi

    if [ -f ${run_path}/hosts ]; then
        rm ${run_path}/hosts -f && success "deleted hosts on localhost"
    fi

    if [ -d ${run_path}/.plugin-stamps ]; then
        rm ${run_path}/.plugin-stamps -rf && success "deleted plugin stamps on localhost"
    fi

    rm -f "${run_path}/.uninstall-incomplete"
}

