# Copyright (c) 2025 Oracle Corporation and/or its affiliates.
# Licensed under the Universal Permissive License v 1.0 as shown at https://oss.oracle.com/licenses/upl

resource "helm_release" "node_problem_detector_amd" {
  count      = alltrue([var.install_monitoring, var.install_node_problem_detector_kube_prometheus_stack, local.has_amd_gpu, !local.npd_removed, local.deploy_from_local || local.deploy_from_orm]) ? 1 : 0
  depends_on = [helm_release.prometheus]
  namespace  = var.monitoring_namespace
  name       = "gpu-rdma-node-problem-detector-amd"
  chart      = "node-problem-detector"
  repository = "oci://ghcr.io/deliveryhero/helm-charts"
  version    = var.node_problem_detector_chart_version
  values = [
    file("${path.module}/files/node-problem-detector/values.yaml"),
    file("${path.module}/files/node-problem-detector/values-amd.yaml"),
  ]
  create_namespace  = true
  recreate_pods     = true
  force_update      = true
  dependency_update = true
  wait              = false
  max_history       = 1
}

resource "helm_release" "node_problem_detector_nvidia" {
  count      = alltrue([var.install_monitoring, var.install_node_problem_detector_kube_prometheus_stack, local.has_nvidia_gpu, !local.npd_removed, local.deploy_from_local || local.deploy_from_orm]) ? 1 : 0
  depends_on = [helm_release.prometheus]
  namespace  = var.monitoring_namespace
  name       = "gpu-rdma-node-problem-detector-nvidia"
  chart      = "node-problem-detector"
  repository = "oci://ghcr.io/deliveryhero/helm-charts"
  version    = var.node_problem_detector_chart_version
  values = [
    file("${path.module}/files/node-problem-detector/values.yaml"),
    file("${path.module}/files/node-problem-detector/values-nvidia.yaml"),
  ]
  set = [
    {
      name  = "env[0].name"
      value = "OKE_NPD_NVIDIA_NON_RDMA_SHAPES_B64"
    },
    {
      name  = "env[0].value"
      value = base64encode(jsonencode(var.node_problem_detector_nvidia_non_rdma_shapes))
      type  = "string"
    },
    {
      name  = "env[1].name"
      value = "OKE_NPD_NVIDIA_NON_NVLINK_SHAPES_B64"
    },
    {
      name  = "env[1].value"
      value = base64encode(jsonencode(var.node_problem_detector_nvidia_non_nvlink_shapes))
      type  = "string"
    },
  ]
  create_namespace  = true
  recreate_pods     = true
  force_update      = true
  dependency_update = true
  wait              = false
  max_history       = 1
}
