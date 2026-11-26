# shellcheck shell=bash

function install_cni_plugin() {
    grep -Fq 'path: /opt/cni/bin' "${pkg_path}/yaml/${calico_file}" ||
        error "calico yaml CNI bin hostPath not found"
    grep -Fq 'path: /etc/cni/net.d' "${pkg_path}/yaml/${calico_file}" ||
        error "calico yaml CNI conf hostPath not found"
    grep -Fq 'path: /var/lib/cni/networks' "${pkg_path}/yaml/${calico_file}" ||
        error "calico yaml CNI data hostPath not found"
    if sed -e "s#Placeholder_registry#${registry}#g" \
        -e "s#path: /opt/cni/bin#path: ${cni_bin_path}#g" \
        -e "s#path: /etc/cni/net.d#path: ${cni_conf_path}#g" \
        -e "s#path: /var/lib/cni/networks#path: ${cni_data_path}#g" \
        ${pkg_path}/yaml/${calico_file} | ${pkg_path}/bin/kubectl --kubeconfig ${run_path}/admin.kubeconfig apply -f -; then
        success "calico installed"
    fi

    wait_nodes_ready "${node_hostname[@]}"
}

function install_coredns() {
    if sed -e "s#Placeholder_registry#${registry}#g" \
        ${pkg_path}/yaml/${coredns_file} | ${pkg_path}/bin/kubectl --kubeconfig ${run_path}/admin.kubeconfig apply -f -; then
        success "coredns installed"
    fi
}

function install_metrics() {
    if sed -e "s#Placeholder_registry#${registry}#g" \
        ${pkg_path}/yaml/${metrics_file} | ${pkg_path}/bin/kubectl --kubeconfig ${run_path}/admin.kubeconfig apply -f -; then
        success "metrics-server installed"
    fi
}

function install_localpath() {
    if sed -e "s#Placeholder_registry#${registry}#g" \
        -e "s#Placeholder_local_path#${data_path}#g" \
        ${pkg_path}/yaml/${localpath_file} | ${pkg_path}/bin/kubectl --kubeconfig ${run_path}/admin.kubeconfig apply -f -; then
        success "local-path-provisioner installed"
    fi
}

