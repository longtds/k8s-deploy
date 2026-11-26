# shellcheck shell=bash

# 分发离线系统依赖包到节点 /tmp/k8s-deps, 必须先于 install_deps/check_node_pkg 执行
# 旧版本离线包(未构建 deps 目录)时跳过, 不阻断部署
function sync_deps() {
    if [ ! -d "${pkg_path}/deps" ]; then
        warn "${pkg_path}/deps not found, skip offline deps sync (nodes must have required packages preinstalled)"
        return 0
    fi

    for host in "$@"; do
        if remote_exec "${host}" "rm -rf /tmp/k8s-deps" &&
            remote_cp "${pkg_path}/deps" "${host}:/tmp/k8s-deps" -r; then
            success "${host} ${pkg_path}/deps copied"
        fi
    done
}

function sync_pkg() {
    args=("$@")
    num=$#

    command1="mkdir -p ${runtime_path} && tar xf /tmp/${nerdctl_file} -C ${runtime_path}"
    command2="mkdir -p ${bin_path} && cp -f /tmp/k8s-bin/* ${bin_path}/ && rm -rf /tmp/k8s-bin"

    for ((i = 0; i < num; i++)); do
        if remote_exec ${args[${i}]} "rm -rf /tmp/k8s-bin" &&
            remote_cp "${pkg_path}/bin" "${args[${i}]}:/tmp/k8s-bin" -r &&
            remote_exec ${args[${i}]} "${command2}"; then
            success "${args[${i}]} ${pkg_path}/bin copied"
        fi

        if remote_cp "${pkg_path}/image/${haproxy_file}" "${args[${i}]}:/tmp/${haproxy_file}"; then
            success "${args[${i}]} ${haproxy_file} copied"
        fi

        if remote_cp "${pkg_path}/tgz/${nerdctl_file}" "${args[${i}]}:/tmp/${nerdctl_file}"; then
            remote_exec "${args[${i}]}" "${command1}"
            success "${args[${i}]} ${nerdctl_file} copied"
        fi
    done

    if remote_cp "${pkg_path}/image/${registry_file}" "${master_node[0]}:/tmp/${registry_file}"; then
        success "${master_node[0]} ${registry_file} copied"
    fi
}

# 仅首节点导入核心镜像数据; 用远端摘要戳避免 addnode/重复 install 重复解包
function sync_registry_data() {
    local host=${node_ip[0]}
    local remote_tar="/tmp/${image_file}"
    local local_sum remote_sum remote_stamp

    local_sum=$(sha256sum "${pkg_path}/image/${image_file}" | awk '{print $1}')
    remote_stamp=$(remote_capture "${host}" \
        "if [ -f ${registry_stamp_path} ] && [ -d ${registry_data_path}/blobs ]; then cat ${registry_stamp_path}; fi" |
        tail -n 1)
    if [ "${remote_stamp}" == "${local_sum}" ]; then
        remote_exec "${host}" "rm -f ${remote_tar}"
        note "core images already imported, skip registry data sync"
        return 0
    fi

    remote_cp "${pkg_path}/image/${image_file}" "${host}:${remote_tar}"
    remote_sum=$(remote_capture "${host}" "sha256sum ${remote_tar} | awk '{print \$1}'" | tail -n 1)
    [ "${remote_sum}" == "${local_sum}" ] ||
        error "${host}:${remote_tar} checksum mismatch"

    h2 "sync core images to registry"
    # 先停 registry, 避免运行中写入存储目录
    remote_exec "${host}" \
        "CONTAINERD_ADDRESS=${containerd_socket} ${runtime_bin_path}/nerdctl rm -f registry >/dev/null 2>&1 || true"
    remote_exec "${host}" "mkdir -p ${registry_data_path} $(dirname "${registry_stamp_path}") && \
tar xf ${remote_tar} -C ${registry_data_path} --strip-components=1 && \
printf '%s\n' '${local_sum}' >${registry_stamp_path} && \
rm -f ${remote_tar}"
    success "${host} core images imported"
}

