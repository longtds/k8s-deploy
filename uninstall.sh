#!/bin/bash
# shellcheck disable=SC2087,SC2086,SC2206,SC2016,SC1091,SC2154

for f in lib/common.sh config.ini lib/remote.sh lib/plugin.sh lib/uninstall.sh; do
    if [ -f "$f" ]; then
        source "$f"
    else
        echo "file $f not found."
        exit 1
    fi
done

set +e
if [ ${#node_ip[@]} -ge 3 ]; then
    master_node=(${node_ip[0]} ${node_ip[1]} ${node_ip[2]})
else
    master_node=(${node_ip[0]})
fi

# 插件清单渲染需替换镜像占位符, 与 deploy.sh 保持一致
registry=${node_ip[0]}:5000

usage() {
    echo "Usage: ./uninstall.sh [all] [--force]"
}

scope=initial
force=0
for arg in "$@"; do
    case "${arg}" in
    all) scope=all ;;
    --force) force=1 ;;
    -h | --help)
        usage
        exit 0
        ;;
    *)
        usage
        exit 1
        ;;
    esac
done

if [ "${scope}" == "all" ]; then
    allnode_ip=("${node_ip[@]}" "${addnode_ip[@]}")
else
    allnode_ip=("${node_ip[@]}")
fi

# 默认任一节点不可达即中止; --force 才跳过不可达节点, 并保留本地凭据/状态
online_ip=()
unreachable_ip=()
for ip in "${allnode_ip[@]}"; do
    if ssh -i "${ssh_key}" -p "${ssh_port}" -o ConnectTimeout=5 -o StrictHostKeyChecking=no \
        -o BatchMode=yes "${ssh_user}@${ip}" true 2>/dev/null; then
        online_ip+=("${ip}")
    else
        unreachable_ip+=("${ip}")
    fi
done

if [ ${#unreachable_ip[@]} -gt 0 ] && [ ${force} -eq 0 ]; then
    echo "unreachable nodes: ${unreachable_ip[*]}"
    echo "uninstall aborted; fix connectivity or rerun with --force to skip them"
    exit 2
fi

allnode_ip=("${online_ip[@]}")
partial=0
if [ ${#unreachable_ip[@]} -gt 0 ]; then
    partial=1
    printf 'unreachable: %s\n' "${unreachable_ip[*]}" >"${run_path}/.uninstall-incomplete"
    echo "skip unreachable nodes: ${unreachable_ip[*]} (local PKI/state will be kept)"
fi

if [ ${#allnode_ip[@]} -eq 0 ]; then
    echo "no reachable nodes, remote uninstall not performed"
    exit 2
fi

export KUBECONFIG=${run_path}/admin.kubeconfig
uninstall_rc=0

# 先优雅卸载已安装的可选插件(如 prometheus 的 admission webhook/CRD), 避免通用强删挂起
plugins_remove_all

delete_resource
delete_service "${allnode_ip[@]}"
kill_process "${allnode_ip[@]}"
delete_config "${allnode_ip[@]}"
delete_bin "${allnode_ip[@]}"
kill_process "${allnode_ip[@]}"
umount_path "${allnode_ip[@]}"
delete_data "${allnode_ip[@]}"
if [ ${partial} -eq 1 ]; then
    warn "partial uninstall: local PKI, kubeconfig and plugin state preserved"
    exit 3
fi

if [ ${uninstall_rc} -ne 0 ]; then
    warn "uninstall failed with remote cleanup errors; local PKI/state preserved, see logs under ${run_path}/logs"
    exit 4
fi

delete_local
