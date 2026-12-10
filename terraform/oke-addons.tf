# Copyright (c) 2025 Oracle Corporation and/or its affiliates.
# Licensed under the Universal Permissive License v 1.0 as shown at https://oss.oracle.com/licenses/upl

locals {
  deploy_coredns_addon_override = local.total_worker_nodes > 50

  nvidia_gpu_operator_namespace         = "gpu-operator"
  nvidia_dcgm_exporter_metrics_config   = lookup(var.nvidia_gpu_operator_configuration, "dcgmExporter.config.name", "metrics-config")
  nvidia_dcgm_exporter_metrics_filename = "dcgm-metrics.csv"
  nvidia_dcgm_exporter_metrics          = file("${path.module}/files/nvidia-gpu-operator/${local.nvidia_dcgm_exporter_metrics_filename}")
  # Deploy the operator only when an enabled pool has NVIDIA GPUs.
  deploy_nvidia_gpu_operator_addon = var.deploy_nvidia_gpu_operator && local.has_nvidia_gpu

  configure_nvidia_dcgm_metrics = alltrue([
    local.deploy_nvidia_gpu_operator_addon,
    lookup(var.nvidia_gpu_operator_configuration, "dcgmExporter.enabled", "true") == "true",
    local.nvidia_dcgm_exporter_metrics_config != "",
  ])
  nvidia_dcgm_exporter_metrics_env = jsonencode(concat(
    [
      for env in try(jsondecode(lookup(var.nvidia_gpu_operator_configuration, "dcgmExporter.env", "[]")), []) : env
      if try(env.name, "") != "DCGM_EXPORTER_COLLECTORS"
    ],
    [{
      name  = "DCGM_EXPORTER_COLLECTORS"
      value = "/etc/dcgm-exporter/${local.nvidia_dcgm_exporter_metrics_filename}"
    }]
  ))
  nvidia_dcgm_exporter_service_monitor_additional_labels = try(
    jsondecode(lookup(var.nvidia_gpu_operator_configuration, "dcgmExporter.serviceMonitor.additionalLabels", "")),
    { release = "kube-prometheus-stack" },
  )
  nvidia_dcgm_exporter_service_monitor_default_relabelings = [
    {
      action       = "replace"
      sourceLabels = ["__meta_kubernetes_pod_node_name"]
      targetLabel  = "hostname"
    },
    {
      action       = "replace"
      sourceLabels = ["__meta_kubernetes_node_label_node_kubernetes_io_instance_type"]
      targetLabel  = "instance_shape"
    },
    {
      action       = "replace"
      sourceLabels = ["__meta_kubernetes_node_label_oci_oraclecloud_com_host_serial_number"]
      targetLabel  = "host_serial_number"
    },
    {
      action       = "replace"
      sourceLabels = ["__meta_kubernetes_node_label_displayName"]
      targetLabel  = "oci_name"
    }
  ]
  nvidia_dcgm_exporter_service_monitor_relabelings = try(
    jsondecode(lookup(var.nvidia_gpu_operator_configuration, "dcgmExporter.serviceMonitor.relabelings", "")),
    local.nvidia_dcgm_exporter_service_monitor_default_relabelings,
  )
  nvidia_dcgm_exporter_service_monitor_interval     = lookup(var.nvidia_gpu_operator_configuration, "dcgmExporter.serviceMonitor.interval", "15s")
  nvidia_dcgm_exporter_service_monitor_honor_labels = lookup(var.nvidia_gpu_operator_configuration, "dcgmExporter.serviceMonitor.honorLabels", "false") == "true"
  nvidia_dcgm_exporter_service_monitor_manifest = yamlencode({
    apiVersion = "monitoring.coreos.com/v1"
    kind       = "ServiceMonitor"
    metadata = {
      # Must not be named "nvidia-dcgm-exporter": the GPU operator deletes a
      # ServiceMonitor with that name when dcgmExporter.serviceMonitor.enabled
      # is false, which the addon configuration sets below.
      name      = "nvidia-dcgm-exporter-oke"
      namespace = local.nvidia_gpu_operator_namespace
      labels    = local.nvidia_dcgm_exporter_service_monitor_additional_labels
    }
    spec = {
      attachMetadata = {
        node = true
      }
      selector = {
        matchLabels = {
          app = "nvidia-dcgm-exporter"
        }
      }
      namespaceSelector = {
        matchNames = [local.nvidia_gpu_operator_namespace]
      }
      endpoints = [
        {
          port          = "gpu-metrics"
          path          = "/metrics"
          interval      = local.nvidia_dcgm_exporter_service_monitor_interval
          scrapeTimeout = local.nvidia_dcgm_exporter_service_monitor_interval
          honorLabels   = local.nvidia_dcgm_exporter_service_monitor_honor_labels
          relabelings   = local.nvidia_dcgm_exporter_service_monitor_relabelings
          # The workload labels change with every pod on a GPU and multiply the
          # DCGM series. No dashboard or alert uses them. They arrive as exported_*
          # only while honorLabels is false.
          metricRelabelings = [
            {
              action = "labeldrop"
              regex  = "exported_(pod|container|namespace)"
            }
          ]
        }
      ]
    }
  })
  nvidia_dcgm_exporter_metrics_addon_configurations = local.configure_nvidia_dcgm_metrics ? {
    "dcgmExporter.config.name"                     = local.nvidia_dcgm_exporter_metrics_config
    "dcgmExporter.env"                             = local.nvidia_dcgm_exporter_metrics_env
    "dcgmExporter.serviceMonitor.enabled"          = "false"
    "dcgmExporter.serviceMonitor.interval"         = local.nvidia_dcgm_exporter_service_monitor_interval
    "dcgmExporter.serviceMonitor.additionalLabels" = jsonencode(local.nvidia_dcgm_exporter_service_monitor_additional_labels)
    "dcgmExporter.serviceMonitor.relabelings"      = jsonencode(local.nvidia_dcgm_exporter_service_monitor_relabelings)
  } : {}

  coredns_addon_configurations = [
    {
      key   = "minReplica"
      value = tostring(min(3, max(1, var.worker_ops_pool_size)))
    },
    {
      key   = "nodesPerReplica"
      value = "8"
    },
    {
      key   = "coreDnsContainerResources"
      value = jsonencode({ requests = { cpu = "200m", memory = "300Mi" }, limits = { memory = "1Gi" } })
    },
    {
      key   = "tolerations"
      value = jsonencode([{ key = "nvidia.com/gpu", operator = "Exists" }, { key = "amd.com/gpu", operator = "Exists" }])
    }
  ]

  deploy_amd_gpu_operator_addon = var.deploy_amd_gpu_operator && local.has_amd_gpu

  amd_gpu_operator_device_plugin_override    = try(jsondecode(var.amd_gpu_operator_configuration["devicePlugin"]), {})
  amd_gpu_operator_controller_override       = try(jsondecode(var.amd_gpu_operator_configuration["controllerManager"]), {})
  amd_gpu_operator_metrics_exporter_override = try(jsondecode(var.amd_gpu_operator_configuration["metricsExporter"]), {})
  amd_device_metrics_exporter_enabled        = try(tobool(local.amd_gpu_operator_metrics_exporter_override.enable), true)

  # The operator image is amd64 only. Without an amd64 system or CPU pool, the
  # controller can only run on the tainted AMD GPU nodes.
  amd_gpu_operator_has_amd64_pool = anytrue([
    var.worker_ops_pool_size > 0 && !can(regex("^(VM|BM)\\.Standard\\.(A1|A2|Ampere)\\.", var.worker_ops_shape)),
    var.worker_cpu_enabled && var.worker_cpu_pool_size > 0 && !can(regex("^(VM|BM)\\.Standard\\.(A1|A2|Ampere)\\.", var.worker_cpu_shape)),
  ])

  # ServiceMonitor settings come from metricsExporter.prometheus.serviceMonitor,
  # like dcgmExporter.serviceMonitor.* for NVIDIA.
  amd_device_metrics_exporter_service_monitor                  = try(local.amd_gpu_operator_metrics_exporter_override.prometheus.serviceMonitor, {})
  amd_device_metrics_exporter_service_monitor_labels           = try(local.amd_device_metrics_exporter_service_monitor.labels, { release = "kube-prometheus-stack" })
  amd_device_metrics_exporter_service_monitor_interval         = try(local.amd_device_metrics_exporter_service_monitor.interval, "30s")
  amd_device_metrics_exporter_service_monitor_honor_labels     = try(tobool(local.amd_device_metrics_exporter_service_monitor.honorLabels), true)
  amd_device_metrics_exporter_service_monitor_honor_timestamps = try(tobool(local.amd_device_metrics_exporter_service_monitor.honorTimestamps), true)
  amd_device_metrics_exporter_service_monitor_default_relabelings = [
    {
      action       = "replace"
      sourceLabels = ["__meta_kubernetes_pod_node_name"]
      targetLabel  = "hostname"
    },
    {
      action       = "replace"
      sourceLabels = ["__meta_kubernetes_node_label_oci_oraclecloud_com_host_serial_number"]
      targetLabel  = "host_serial_number"
    },
    {
      action       = "replace"
      sourceLabels = ["__meta_kubernetes_node_label_node_kubernetes_io_instance_type"]
      targetLabel  = "instance_shape"
    },
  ]
  amd_device_metrics_exporter_service_monitor_relabelings = try(
    local.amd_device_metrics_exporter_service_monitor.relabelings,
    local.amd_device_metrics_exporter_service_monitor_default_relabelings,
  )

  amd_gpu_operator_namespace                   = "kube-amd-gpu"
  amd_device_metrics_exporter_metrics_config   = "metrics-config"
  amd_device_metrics_exporter_metrics_filename = "config.json"
  amd_device_metrics_exporter_metrics = jsonencode({
    CommonConfig = {
      MetricsFieldPrefix = "amd_"
    }
  })
  configure_amd_device_metrics = alltrue([
    local.deploy_amd_gpu_operator_addon,
    local.amd_device_metrics_exporter_enabled,
    !can(local.amd_gpu_operator_metrics_exporter_override.config),
  ])

  amd_gpu_operator_addon_configurations = [
    for k, v in merge(
      var.amd_gpu_operator_configuration,
      {
        skipNodeFeatureDiscoveryDependencyCheck = tostring(var.amd_gpu_operator_skip_nfd_dependency_check)
        devicePlugin = jsonencode(merge(
          {
            enableDevicePlugin      = true
            enableNodeLabeller      = true
            devicePluginTolerations = [{ operator = "Exists", effect = "NoSchedule" }]
            nodeLabellerTolerations = [{ operator = "Exists", effect = "NoSchedule" }]
          },
          local.amd_gpu_operator_device_plugin_override,
          {
            devicePluginArguments = merge(
              { resource_naming_strategy = "single" },
              try(local.amd_gpu_operator_device_plugin_override.devicePluginArguments, {}),
            )
          },
        ))
        controllerManager = jsonencode(merge(
          local.amd_gpu_operator_controller_override,
          {
            nodeSelector = merge(
              try(local.amd_gpu_operator_controller_override.nodeSelector, {}),
              { "kubernetes.io/arch" = "amd64" },
            )
          },
          local.amd_gpu_operator_has_amd64_pool ? {} : {
            tolerations = concat(
              try(local.amd_gpu_operator_controller_override.tolerations, []),
              [{ key = "amd.com/gpu", operator = "Exists", effect = "NoSchedule" }],
            )
          },
        ))
        # Terraform manages the ServiceMonitor, as it does for NVIDIA.
        metricsExporter = jsonencode(merge(
          {
            enable      = true
            serviceType = "ClusterIP"
            port        = 5000
            config      = { name = local.amd_device_metrics_exporter_metrics_config }
            tolerations = [{ operator = "Exists", effect = "NoSchedule" }]
          },
          local.amd_gpu_operator_metrics_exporter_override,
          {
            prometheus = merge(
              try(local.amd_gpu_operator_metrics_exporter_override.prometheus, {}),
              { serviceMonitor = merge(local.amd_device_metrics_exporter_service_monitor, { enable = false }) },
            )
          },
        ))
      },
    ) : { key = k, value = v }
  ]

  amd_device_metrics_exporter_service_monitor_manifest = yamlencode({
    apiVersion = "monitoring.coreos.com/v1"
    kind       = "ServiceMonitor"
    metadata = {
      name      = "amd-device-metrics-exporter-oke"
      namespace = local.amd_gpu_operator_namespace
      labels    = local.amd_device_metrics_exporter_service_monitor_labels
    }
    spec = {
      attachMetadata = {
        node = true
      }
      namespaceSelector = {
        matchNames = [local.amd_gpu_operator_namespace]
      }
      # The DeviceConfig name is not fixed, so match the Service label suffix.
      selector = {
        matchExpressions = [{
          key      = "app.kubernetes.io/service"
          operator = "Exists"
        }]
      }
      endpoints = [{
        port            = "exporter-port"
        path            = "/metrics"
        interval        = local.amd_device_metrics_exporter_service_monitor_interval
        honorLabels     = local.amd_device_metrics_exporter_service_monitor_honor_labels
        honorTimestamps = local.amd_device_metrics_exporter_service_monitor_honor_timestamps
        relabelings = concat(
          [{
            action    = "keep"
            separator = ";"
            regex     = ".+-metrics-exporter;metrics-exporter"
            sourceLabels = [
              "__meta_kubernetes_service_label_app_kubernetes_io_service",
              "__meta_kubernetes_pod_label_app_kubernetes_io_name",
            ]
          }],
          local.amd_device_metrics_exporter_service_monitor_relabelings,
        )
        # The workload labels change with every pod on a GPU and multiply the
        # AMD series. No dashboard or alert uses them. They are pod, namespace and
        # container with honorLabels true, and exported_* without it.
        metricRelabelings = [{
          action = "labeldrop"
          regex  = "(exported_)?(pod|namespace|container)"
        }]
      }]
    }
  })

  amd_gpu_plugin_shapes       = ["BM.GPU.MI300X.8", "BM.GPU.MI355X-v1.8", "BM.GPU.MI355X.8"]
  deploy_amd_gpu_plugin_addon = !var.deploy_amd_gpu_operator && local.has_amd_gpu

  has_amd_gpu = (
    (var.worker_rdma_enabled && contains(local.amd_gpu_plugin_shapes, var.worker_rdma_shape)) ||
    (var.worker_gpu_enabled && contains(local.amd_gpu_plugin_shapes, var.worker_gpu_shape))
  )
  has_nvidia_gpu = (
    (var.worker_rdma_enabled && can(regex("GPU", coalesce(var.worker_rdma_shape, ""))) && !contains(local.amd_gpu_plugin_shapes, var.worker_rdma_shape)) ||
    (var.worker_gpu_enabled && can(regex("GPU", coalesce(var.worker_gpu_shape, ""))) && !contains(local.amd_gpu_plugin_shapes, var.worker_gpu_shape)) ||
    (var.worker_gmc_enabled && can(regex("GPU", coalesce(var.worker_gmc_shape, ""))))
  )
  # Only when at least one pool gets a config. Without a config, the add-on checks no node and its alerts stay in NoData.
  deploy_gpu_health_monitoring_addon = var.deploy_gpu_health_monitoring && length(local.gpu_health_monitoring_configs) > 0

  # GPU shapes with health check rules in the add-on (FMS rule bundle of Oracle Cloud Agent 1.64.0).
  gpu_health_check_shapes = [
    "BM.GPU.A100-v2.8", "BM.GPU.B200.8", "BM.GPU.B300.8", "BM.GPU.B300.HS.8", "BM.GPU.B4.8",
    "BM.GPU.GB200-v2.4", "BM.GPU.GB200-v3.4", "BM.GPU.GB200.4", "BM.GPU.GB300.4", "BM.GPU.H100.8",
    "BM.GPU.H100T.8", "BM.GPU.H200-LM.8", "BM.GPU.H200.8", "BM.GPU.L40S-NC.4", "BM.GPU.L40S.4",
    "BM.GPU.MI300X.8", "BM.GPU.MI355X-v1.8", "BM.GPU.MI355X.8", "BM.GPU.RTXPRO.8", "BM.GPU4.8",
  ]
  # The add-on monitors only the nodes that a config selects. One config per GPU pool shape with health check
  # rules, because the add-on rejects configs that select the same node. Self-managed pools (GPU memory cluster,
  # cluster network) are left out, because the add-on does not check self-managed nodes. NVIDIA pools need the GPU
  # Operator, because the add-on does not monitor nodes without the nvidia.com/gpu.present label.
  gpu_health_monitoring_shapes = toset([
    for s in [
      var.worker_gpu_enabled ? var.worker_gpu_shape : "",
      var.worker_rdma_enabled && !var.worker_rdma_use_cluster_network ? var.worker_rdma_shape : "",
    ] : s if contains(local.gpu_health_check_shapes, s) && (contains(local.amd_gpu_plugin_shapes, s) || local.deploy_nvidia_gpu_operator_addon)
  ])
  gpu_health_monitoring_shape_regex = replace(join("|", sort(tolist(local.gpu_health_monitoring_shapes))), ".", "[.]")
  gpu_health_monitoring_configs = {
    for s in local.gpu_health_monitoring_shapes : s => yamlencode({
      apiVersion = "oci.oraclecloud.com/v1beta1"
      kind       = "GpuHealthMonitoringConfig"
      metadata = {
        name   = format("gpu-health-monitoring-%s", replace(lower(s), ".", "-"))
        labels = { "app.kubernetes.io/managed-by" = "oci-hpc-oke" }
      }
      spec = {
        enabled = true
        nodeSelector = {
          matchLabels = { "node.kubernetes.io/instance-type" = s }
        }
      }
    })
  }
  # The add-on repairs a node only when exactly one NodeRepairConfig selects it, so one config per monitored shape.
  gpu_node_repair_configs = {
    for s in local.gpu_health_monitoring_shapes : s => yamlencode({
      apiVersion = "oci.oraclecloud.com/v1beta1"
      kind       = "NodeRepairConfig"
      metadata = {
        name   = format("gpu-node-repair-%s", replace(lower(s), ".", "-"))
        labels = { "app.kubernetes.io/managed-by" = "oci-hpc-oke" }
      }
      spec = {
        nodeSelector = {
          matchLabels = { "node.kubernetes.io/instance-type" = s }
        }
        policy = {
          dryRun                      = var.gpu_health_monitoring_node_repair_dry_run
          evictionGracePeriodMinutes  = 60
          forceActionAfterGracePeriod = false
          maxUnhealthyNodeThreshold   = "10%"
          maximumParallelNodeRepairs  = 1
          pauseBeforeRepair           = false
        }
      }
    })
  }
  # Remove NPD only after the user verifies live coverage and opts in. Each GPU pool must be a managed node pool with a supported
  # shape. NVIDIA nodes must run the GPU Operator, which sets the nvidia.com/gpu.present label that the add-on needs.
  # A CPU RDMA pool does not run NPD, so it is not checked.
  npd_removed = var.gpu_health_monitoring_remove_npd && local.deploy_gpu_health_monitoring_addon && (!local.has_nvidia_gpu || local.deploy_nvidia_gpu_operator_addon) && alltrue([
    !var.worker_rdma_enabled || !can(regex("GPU", coalesce(var.worker_rdma_shape, ""))) || (!var.worker_rdma_use_cluster_network && contains(local.gpu_health_check_shapes, var.worker_rdma_shape)),
    !var.worker_gpu_enabled || contains(local.gpu_health_check_shapes, var.worker_gpu_shape),
    !var.worker_gmc_enabled,
  ])
  # NPD conditions per GPU vendor, for the node health recording rules.
  npd_amd_conditions    = "CpuProfile|GpuBadPages|GpuBus|GpuCount|GpuEcc|GpuPcie|IpAddress|OcaVersion|RdmaGidIndex|RdmaLink|RdmaLinkFlapping|RdmaOcaPlugins|RdmaRttcc|RdmaWpaAuth|Rocminfo"
  npd_nvidia_conditions = "CpuProfile|DcgmiHealth|GpuBus|GpuCount|GpuEcc|GpuFabricMgr|GpuImex|GpuPcie|GpuRowRemap|GpuXid|IpAddress|NvlinkSpeed|OcaVersion|RdmaGidIndex|RdmaLink|RdmaLinkFlapping|RdmaOcaPlugins|RdmaOvsMtu|RdmaRttcc|RdmaVfCounters|RdmaVfRoutes|RdmaWpaAuth"
  npd_nvidia_shape_exclusions = yamldecode(
    file("${path.module}/files/node-problem-detector/nvidia-shape-exclusions.yaml")
  )
  npd_nvidia_values = templatefile("${path.module}/files/node-problem-detector/values-nvidia.yaml.tftpl", {
    non_rdma_shapes   = local.npd_nvidia_shape_exclusions.non_rdma
    non_nvlink_shapes = local.npd_nvidia_shape_exclusions.non_nvlink
  })

  managed_addon_gate_enabled = anytrue([
    var.deploy_node_feature_discovery,
    local.deploy_amd_gpu_operator_addon,
    local.deploy_nvidia_gpu_operator_addon,
    var.deploy_nvidia_network_operator,
    local.deploy_gpu_health_monitoring_addon,
  ])

  managed_addon_non_gpu_pool_ids = compact([
    lookup(module.oke.worker_pool_ids, "oke-system", null),
    var.worker_cpu_enabled ? lookup(module.oke.worker_pool_ids, "oke-cpu", null) : null,
  ])

  # When a CDI-capable device list strategy is selected, override the device plugin
  # environment so it stops passing bare GPU UUIDs (envvar) and instead generates the
  # workload CDI spec and passes devices via CRI. Required for CDI to actually work;
  # see the nvidia_gpu_operator_device_list_strategy variable.
  nvidia_gpu_operator_device_plugin_env = jsonencode([
    { name = "PASS_DEVICE_SPECS", value = "true" },
    { name = "FAIL_ON_INIT_ERROR", value = "true" },
    { name = "DEVICE_LIST_STRATEGY", value = var.nvidia_gpu_operator_device_list_strategy },
    { name = "DEVICE_ID_STRATEGY", value = "uuid" },
    { name = "NVIDIA_VISIBLE_DEVICES", value = "all" },
    { name = "NVIDIA_DRIVER_CAPABILITIES", value = "all" },
  ])

  nvidia_gpu_operator_device_plugin_configurations = var.nvidia_gpu_operator_device_list_strategy != "envvar" ? {
    "devicePlugin.env" = local.nvidia_gpu_operator_device_plugin_env
  } : {}

  nvidia_gpu_operator_addon_configurations = [
    for k, v in merge(
      var.nvidia_gpu_operator_configuration,
      local.nvidia_dcgm_exporter_metrics_addon_configurations,
      local.nvidia_gpu_operator_device_plugin_configurations,
      {
        disableNvidiaGpuPlugin                  = tostring(var.nvidia_gpu_operator_disable_plugin)
        "cdi.enabled"                           = tostring(var.nvidia_gpu_operator_cdi_enabled)
        "cdi.default"                           = tostring(var.nvidia_gpu_operator_cdi_default)
        "toolkit.enabled"                       = tostring(var.nvidia_gpu_operator_toolkit_enabled)
        skipNodeFeatureDiscoveryDependencyCheck = tostring(var.nvidia_gpu_operator_skip_nfd_dependency_check)
        "migManager.enabled"                    = tostring(var.nvidia_gpu_operator_mig_manager_enabled)
        "mig.strategy"                          = var.nvidia_gpu_operator_mig_strategy
      }
    ) : { key = k, value = v }
  ]
  nvidia_gpu_operator_rollout_trigger = sha256(jsonencode({
    version        = var.nvidia_gpu_operator_addon_version
    configurations = local.nvidia_gpu_operator_addon_configurations
  }))

  # Terraform replaces a map variable's default when the caller supplies any
  # value. Merge the required SR-IOV default back in so unrelated configuration
  # overrides do not silently disable the VF resources. An explicit caller
  # value still wins.
  nvidia_network_operator_configuration_effective = merge(
    { "sriovNetworkOperator.enabled" = "true" },
    var.nvidia_network_operator_configuration,
  )

  # The NVIDIA network-operator defaults its NicClusterPolicy DaemonSets (multus,
  # cni-plugins, nv-ipam-node) to tolerate only nvidia.com/gpu. AMD GPU nodes are
  # tainted amd.com/gpu=present:NoSchedule, so without this the CNI DaemonSets
  # never schedule there and SR-IOV VF attachment silently fails. Tolerate both;
  # an explicit var override still wins.
  nvidia_network_operator_addon_configurations = [
    for k, v in merge(
      {
        "nicClusterPolicy.tolerations" = jsonencode([
          { key = "nvidia.com/gpu", operator = "Exists" },
          { key = "amd.com/gpu", operator = "Exists" },
        ])
      },
      local.nvidia_network_operator_configuration_effective,
    ) : { key = k, value = v }
  ]
}

resource "kubectl_manifest" "gpu_operator_namespace" {
  count = alltrue([local.configure_nvidia_dcgm_metrics, local.deploy_from_local || local.deploy_from_orm]) ? 1 : 0

  apply_only = true
  yaml_body = yamlencode({
    apiVersion = "v1"
    kind       = "Namespace"
    metadata = {
      name = local.nvidia_gpu_operator_namespace
    }
  })

  depends_on = [
    module.oke,
    terraform_data.wait_for_non_gpu_workers,
  ]
}

resource "kubectl_manifest" "nvidia_dcgm_exporter_metrics" {
  count = alltrue([local.configure_nvidia_dcgm_metrics, local.deploy_from_local || local.deploy_from_orm]) ? 1 : 0

  yaml_body = yamlencode({
    apiVersion = "v1"
    kind       = "ConfigMap"
    metadata = {
      name      = local.nvidia_dcgm_exporter_metrics_config
      namespace = local.nvidia_gpu_operator_namespace
    }
    data = {
      (local.nvidia_dcgm_exporter_metrics_filename) = local.nvidia_dcgm_exporter_metrics
    }
  })

  depends_on = [kubectl_manifest.gpu_operator_namespace]
}

resource "null_resource" "nvidia_dcgm_exporter_metrics_via_operator" {
  count = alltrue([local.configure_nvidia_dcgm_metrics, local.deploy_from_operator]) ? 1 : 0

  triggers = {
    metrics_md5     = md5(local.nvidia_dcgm_exporter_metrics)
    config_name     = local.nvidia_dcgm_exporter_metrics_config
    config_key      = local.nvidia_dcgm_exporter_metrics_filename
    namespace       = local.nvidia_gpu_operator_namespace
    bastion_host    = module.oke.bastion_public_ip
    bastion_user    = local.bastion_user
    ssh_private_key = tls_private_key.stack_key.private_key_openssh
    operator_host   = module.oke.operator_private_ip
    operator_user   = local.operator_user
    metrics_target  = "/tmp/${local.nvidia_dcgm_exporter_metrics_filename}"
  }

  connection {
    bastion_host        = self.triggers.bastion_host
    bastion_user        = self.triggers.bastion_user
    bastion_private_key = self.triggers.ssh_private_key
    host                = self.triggers.operator_host
    user                = self.triggers.operator_user
    private_key         = self.triggers.ssh_private_key
    timeout             = "40m"
    type                = "ssh"
  }

  provisioner "file" {
    content     = local.nvidia_dcgm_exporter_metrics
    destination = self.triggers.metrics_target
  }

  provisioner "remote-exec" {
    inline = [
      "export OCI_CLI_AUTH=instance_principal",
      "export PYTHONWARNINGS=\"ignore:the 'strict' parameter::urllib3.poolmanager\"",
      "export PATH=$PATH:/usr/local/bin:/home/${self.triggers.operator_user}/bin",
      "kubectl create namespace ${self.triggers.namespace} --dry-run=client -o yaml | kubectl apply -f -",
      "kubectl create configmap ${self.triggers.config_name} --namespace ${self.triggers.namespace} --from-file=${self.triggers.config_key}=${self.triggers.metrics_target} --dry-run=client -o yaml | kubectl apply -f -",
      "rm -f ${self.triggers.metrics_target}",
    ]
  }

  provisioner "remote-exec" {
    when = destroy
    inline = [
      "export OCI_CLI_AUTH=instance_principal",
      "export PYTHONWARNINGS=\"ignore:the 'strict' parameter::urllib3.poolmanager\"",
      "export PATH=$PATH:/usr/local/bin:/home/${self.triggers.operator_user}/bin",
      "kubectl delete configmap ${self.triggers.config_name} --namespace ${self.triggers.namespace} --ignore-not-found",
    ]
  }

  lifecycle {
    ignore_changes = [
      triggers["bastion_host"],
      triggers["bastion_user"],
      triggers["ssh_private_key"],
      triggers["operator_host"],
      triggers["operator_user"],
    ]
  }

  depends_on = [
    module.oke,
    terraform_data.wait_for_non_gpu_workers,
  ]
}

resource "kubectl_manifest" "amd_gpu_operator_namespace" {
  count = alltrue([local.configure_amd_device_metrics, local.deploy_from_local || local.deploy_from_orm]) ? 1 : 0

  apply_only = true
  yaml_body = yamlencode({
    apiVersion = "v1"
    kind       = "Namespace"
    metadata = {
      name = local.amd_gpu_operator_namespace
    }
  })

  depends_on = [
    module.oke,
    terraform_data.wait_for_non_gpu_workers,
  ]
}

resource "kubectl_manifest" "amd_device_metrics_exporter_metrics" {
  count = alltrue([local.configure_amd_device_metrics, local.deploy_from_local || local.deploy_from_orm]) ? 1 : 0

  yaml_body = yamlencode({
    apiVersion = "v1"
    kind       = "ConfigMap"
    metadata = {
      name      = local.amd_device_metrics_exporter_metrics_config
      namespace = local.amd_gpu_operator_namespace
    }
    data = {
      (local.amd_device_metrics_exporter_metrics_filename) = local.amd_device_metrics_exporter_metrics
    }
  })

  depends_on = [kubectl_manifest.amd_gpu_operator_namespace]
}

resource "null_resource" "amd_device_metrics_exporter_metrics_via_operator" {
  count = alltrue([local.configure_amd_device_metrics, local.deploy_from_operator]) ? 1 : 0

  triggers = {
    metrics_md5     = md5(local.amd_device_metrics_exporter_metrics)
    config_name     = local.amd_device_metrics_exporter_metrics_config
    config_key      = local.amd_device_metrics_exporter_metrics_filename
    namespace       = local.amd_gpu_operator_namespace
    bastion_host    = module.oke.bastion_public_ip
    bastion_user    = local.bastion_user
    ssh_private_key = tls_private_key.stack_key.private_key_openssh
    operator_host   = module.oke.operator_private_ip
    operator_user   = local.operator_user
    metrics_target  = "/tmp/amd-device-metrics-exporter-${local.amd_device_metrics_exporter_metrics_filename}"
  }

  connection {
    bastion_host        = self.triggers.bastion_host
    bastion_user        = self.triggers.bastion_user
    bastion_private_key = self.triggers.ssh_private_key
    host                = self.triggers.operator_host
    user                = self.triggers.operator_user
    private_key         = self.triggers.ssh_private_key
    timeout             = "40m"
    type                = "ssh"
  }

  provisioner "file" {
    content     = local.amd_device_metrics_exporter_metrics
    destination = self.triggers.metrics_target
  }

  provisioner "remote-exec" {
    inline = [
      "set -e",
      "export OCI_CLI_AUTH=instance_principal",
      "export PYTHONWARNINGS=\"ignore:the 'strict' parameter::urllib3.poolmanager\"",
      "export PATH=\"$PATH:/usr/local/bin:/home/${self.triggers.operator_user}/bin\"",
      "bash -o pipefail -c 'kubectl create namespace ${self.triggers.namespace} --dry-run=client -o yaml | kubectl apply -f -'",
      "bash -o pipefail -c 'kubectl create configmap ${self.triggers.config_name} --namespace ${self.triggers.namespace} --from-file=${self.triggers.config_key}=${self.triggers.metrics_target} --dry-run=client -o yaml | kubectl apply -f -'",
      "rm -f ${self.triggers.metrics_target}",
    ]
  }

  provisioner "remote-exec" {
    when = destroy
    inline = [
      "set -e",
      "export OCI_CLI_AUTH=instance_principal",
      "export PYTHONWARNINGS=\"ignore:the 'strict' parameter::urllib3.poolmanager\"",
      "export PATH=\"$PATH:/usr/local/bin:/home/${self.triggers.operator_user}/bin\"",
      "kubectl delete configmap ${self.triggers.config_name} --namespace ${self.triggers.namespace} --ignore-not-found",
    ]
  }

  lifecycle {
    ignore_changes = [
      triggers["bastion_host"],
      triggers["bastion_user"],
      triggers["ssh_private_key"],
      triggers["operator_host"],
      triggers["operator_user"],
    ]
  }

  depends_on = [
    module.oke,
    terraform_data.wait_for_non_gpu_workers,
  ]
}

resource "oci_containerengine_addon" "coredns" {
  count = local.deploy_coredns_addon_override ? 1 : 0

  addon_name = "CoreDNS"
  cluster_id = module.oke.cluster_id

  override_existing                = true
  remove_addon_resources_on_delete = true

  dynamic "configurations" {
    for_each = local.coredns_addon_configurations

    content {
      key   = configurations.value.key
      value = configurations.value.value
    }
  }

  depends_on = [module.oke]
}

resource "oci_containerengine_addon" "amd_gpu_plugin" {
  count = local.deploy_amd_gpu_plugin_addon ? 1 : 0

  addon_name = "AmdGpuPlugin"
  cluster_id = module.oke.cluster_id

  override_existing                = true
  remove_addon_resources_on_delete = true

  depends_on = [module.oke]
}

resource "terraform_data" "wait_for_non_gpu_workers" {
  count = local.managed_addon_gate_enabled ? 1 : 0

  input = {
    region             = var.region
    profile            = var.oci_profile != null ? var.oci_profile : ""
    oci_auth           = var.oci_auth != null ? var.oci_auth : ""
    worker_pool_ids    = join(" ", local.managed_addon_non_gpu_pool_ids)
    wait_timeout_secs  = 1800
    poll_interval_secs = 20
  }

  provisioner "local-exec" {
    interpreter = ["/bin/bash", "-c"]
    command     = <<-EOT
      set -euo pipefail

      export PATH="$PATH:/usr/local/bin"
      export PYTHONWARNINGS="ignore:the 'strict' parameter::urllib3.poolmanager"

      if [ -n "${self.input.oci_auth}" ]; then
        export OCI_CLI_AUTH="${self.input.oci_auth}"
      fi

      profile="${self.input.profile}"
      region="${self.input.region}"
      timeout_secs="${self.input.wait_timeout_secs}"
      poll_interval_secs="${self.input.poll_interval_secs}"
      pool_ids="${self.input.worker_pool_ids}"

      if [ -z "$pool_ids" ]; then
        echo "No non-GPU worker pools were found for add-on gating."
        exit 1
      fi

      profile_args=()
      if [ -n "$profile" ]; then
        profile_args=(--profile "$profile")
      fi

      deadline=$((SECONDS + timeout_secs))
      while [ "$SECONDS" -lt "$deadline" ]; do
        active_nodes=0

        for pool_id in $pool_ids; do
          count=$(
            oci ce node-pool get \
              --node-pool-id "$pool_id" \
              --region "$region" \
              "$${profile_args[@]}" \
              2>/dev/null | \
              python3 -c 'import json, sys; data = json.load(sys.stdin).get("data", {}); print(sum(1 for node in data.get("nodes", []) if node.get("lifecycle-state") == "ACTIVE"))' \
              || echo 0
          )

          active_nodes=$((active_nodes + count))
        done

        if [ "$active_nodes" -gt 0 ]; then
          echo "Detected $active_nodes ACTIVE non-GPU worker node(s)."
          exit 0
        fi

        echo "Waiting for at least one ACTIVE non-GPU worker node..."
        sleep "$poll_interval_secs"
      done

      echo "Timed out waiting for an ACTIVE node in the system/CPU worker pools." >&2
      exit 1
    EOT
  }

  depends_on = [module.oke]
}

resource "oci_containerengine_addon" "node_feature_discovery" {
  count = var.deploy_node_feature_discovery ? 1 : 0

  addon_name = "NodeFeatureDiscovery"
  cluster_id = module.oke.cluster_id

  override_existing                = true
  remove_addon_resources_on_delete = true

  depends_on = [
    module.oke,
    terraform_data.wait_for_non_gpu_workers,
  ]
}

# Reports GPU faults as node conditions and enables the Compute RDMA GPU Monitoring plugin on GPU nodes.
resource "oci_containerengine_addon" "gpu_health_monitoring" {
  count = local.deploy_gpu_health_monitoring_addon ? 1 : 0

  addon_name = "GpuHealthMonitoring"
  cluster_id = module.oke.cluster_id
  # No version means OKE updates the add-on automatically.
  version = var.gpu_health_monitoring_addon_version == "automatic" ? null : var.gpu_health_monitoring_addon_version

  override_existing                = true
  remove_addon_resources_on_delete = true

  depends_on = [
    module.oke,
    terraform_data.wait_for_non_gpu_workers,
  ]
}

# Without a GpuHealthMonitoringConfig, the add-on deploys no fault monitor and checks no node.
resource "kubectl_manifest" "gpu_health_monitoring_config" {
  for_each = alltrue([local.deploy_gpu_health_monitoring_addon, local.deploy_from_local || local.deploy_from_orm]) ? local.gpu_health_monitoring_configs : {}

  yaml_body = each.value
  # On delete, wait until the add-on clears its finalizer, before the add-on itself is removed.
  wait = true

  depends_on = [oci_containerengine_addon.gpu_health_monitoring]
}

# Lets the add-on reboot, stop or terminate a faulty node. OKE creates the CRD with the enhanced cluster.
resource "kubectl_manifest" "gpu_node_repair_config" {
  for_each = alltrue([local.deploy_gpu_health_monitoring_addon, local.deploy_from_local || local.deploy_from_orm]) ? local.gpu_node_repair_configs : {}

  yaml_body = each.value
  wait      = true

  depends_on = [oci_containerengine_addon.gpu_health_monitoring]
}

# No destroy step, so a changed config is applied in place and not deleted first.
resource "null_resource" "gpu_health_monitoring_config_via_operator" {
  count = alltrue([local.deploy_gpu_health_monitoring_addon, local.deploy_from_operator, length(local.gpu_health_monitoring_configs) > 0]) ? 1 : 0

  triggers = {
    cluster_id      = module.oke.cluster_id
    config_md5      = md5(join("---\n", concat(values(local.gpu_health_monitoring_configs), values(local.gpu_node_repair_configs))))
    bastion_host    = module.oke.bastion_public_ip
    bastion_user    = local.bastion_user
    ssh_private_key = tls_private_key.stack_key.private_key_openssh
    operator_host   = module.oke.operator_private_ip
    operator_user   = local.operator_user
    config_target   = "/tmp/gpu-health-monitoring-config.yaml"
  }

  connection {
    bastion_host        = self.triggers.bastion_host
    bastion_user        = self.triggers.bastion_user
    bastion_private_key = self.triggers.ssh_private_key
    host                = self.triggers.operator_host
    user                = self.triggers.operator_user
    private_key         = self.triggers.ssh_private_key
    timeout             = "40m"
    type                = "ssh"
  }

  provisioner "file" {
    content     = join("---\n", concat(values(local.gpu_health_monitoring_configs), values(local.gpu_node_repair_configs)))
    destination = self.triggers.config_target
  }

  provisioner "remote-exec" {
    inline = [
      "set -e",
      "export OCI_CLI_AUTH=instance_principal",
      "export PYTHONWARNINGS=\"ignore:the 'strict' parameter::urllib3.poolmanager\"",
      "export PATH=$PATH:/usr/local/bin:/home/${self.triggers.operator_user}/bin",
      # kubectl wait fails at once when the add-on has not created the CRD yet.
      "for i in $(seq 1 30); do kubectl get crd gpuhealthmonitoringconfigs.oci.oraclecloud.com >/dev/null 2>&1 && break; sleep 10; done",
      "kubectl wait --for condition=established --timeout=300s crd/gpuhealthmonitoringconfigs.oci.oraclecloud.com",
      "for i in $(seq 1 30); do kubectl get crd noderepairconfigs.oci.oraclecloud.com >/dev/null 2>&1 && break; sleep 10; done",
      "kubectl wait --for condition=established --timeout=300s crd/noderepairconfigs.oci.oraclecloud.com",
      "kubectl apply -f ${self.triggers.config_target}",
      # Delete the configs of pool shapes that are gone.
      "kubectl get gpuhealthmonitoringconfig -l app.kubernetes.io/managed-by=oci-hpc-oke -o name | grep -vxF ${join(" ", [for y in values(local.gpu_health_monitoring_configs) : "-e gpuhealthmonitoringconfig.oci.oraclecloud.com/${yamldecode(y).metadata.name}"])} | xargs -r kubectl delete --timeout=5m",
      "kubectl get noderepairconfig -l app.kubernetes.io/managed-by=oci-hpc-oke -o name | grep -vxF ${join(" ", [for y in values(local.gpu_node_repair_configs) : "-e noderepairconfig.oci.oraclecloud.com/${yamldecode(y).metadata.name}"])} | xargs -r kubectl delete --timeout=5m",
      "rm -f ${self.triggers.config_target}",
    ]
  }

  lifecycle {
    ignore_changes = [
      triggers["bastion_host"],
      triggers["bastion_user"],
      triggers["ssh_private_key"],
      triggers["operator_host"],
      triggers["operator_user"],
    ]
  }

  depends_on = [oci_containerengine_addon.gpu_health_monitoring]
}

# Deletes the configs when the add-on is removed. It runs before the add-on is removed, so the add-on can clear its finalizer.
resource "null_resource" "gpu_health_monitoring_config_cleanup_via_operator" {
  count = alltrue([local.deploy_gpu_health_monitoring_addon, local.deploy_from_operator, length(local.gpu_health_monitoring_configs) > 0]) ? 1 : 0

  triggers = {
    cluster_id      = module.oke.cluster_id
    bastion_host    = module.oke.bastion_public_ip
    bastion_user    = local.bastion_user
    ssh_private_key = tls_private_key.stack_key.private_key_openssh
    operator_host   = module.oke.operator_private_ip
    operator_user   = local.operator_user
  }

  connection {
    bastion_host        = self.triggers.bastion_host
    bastion_user        = self.triggers.bastion_user
    bastion_private_key = self.triggers.ssh_private_key
    host                = self.triggers.operator_host
    user                = self.triggers.operator_user
    private_key         = self.triggers.ssh_private_key
    timeout             = "40m"
    type                = "ssh"
  }

  provisioner "remote-exec" {
    when = destroy
    inline = [
      "export OCI_CLI_AUTH=instance_principal",
      "export PYTHONWARNINGS=\"ignore:the 'strict' parameter::urllib3.poolmanager\"",
      "export PATH=$PATH:/usr/local/bin:/home/${self.triggers.operator_user}/bin",
      "kubectl delete noderepairconfig -l app.kubernetes.io/managed-by=oci-hpc-oke --ignore-not-found --timeout=5m",
      "kubectl delete gpuhealthmonitoringconfig -l app.kubernetes.io/managed-by=oci-hpc-oke --ignore-not-found --timeout=5m",
    ]
    # The CRD is gone when the add-on was removed outside Terraform. Do not block the destroy.
    on_failure = continue
  }

  lifecycle {
    ignore_changes = [
      triggers["bastion_host"],
      triggers["bastion_user"],
      triggers["ssh_private_key"],
      triggers["operator_host"],
      triggers["operator_user"],
    ]
  }

  depends_on = [oci_containerengine_addon.gpu_health_monitoring]
}

resource "oci_containerengine_addon" "nvidia_gpu_operator" {
  count = local.deploy_nvidia_gpu_operator_addon ? 1 : 0

  addon_name = "NvidiaGpuOperator"
  cluster_id = module.oke.cluster_id

  override_existing                = true
  remove_addon_resources_on_delete = true
  version                          = var.nvidia_gpu_operator_addon_version

  dynamic "configurations" {
    for_each = local.nvidia_gpu_operator_addon_configurations

    content {
      key   = configurations.value.key
      value = configurations.value.value
    }
  }

  depends_on = [
    module.oke,
    terraform_data.wait_for_non_gpu_workers,
    kubectl_manifest.nvidia_dcgm_exporter_metrics,
    null_resource.nvidia_dcgm_exporter_metrics_via_operator,
    oci_containerengine_addon.node_feature_discovery,
  ]
}

resource "oci_containerengine_addon" "amd_gpu_operator" {
  count = local.deploy_amd_gpu_operator_addon ? 1 : 0

  addon_name = "AmdGpuOperator"
  cluster_id = module.oke.cluster_id

  override_existing                = true
  remove_addon_resources_on_delete = true
  version                          = var.amd_gpu_operator_addon_version

  dynamic "configurations" {
    for_each = local.amd_gpu_operator_addon_configurations

    content {
      key   = configurations.value.key
      value = configurations.value.value
    }
  }

  # Remove the AmdGpuPlugin addon before installing its replacement.
  depends_on = [
    module.oke,
    terraform_data.wait_for_non_gpu_workers,
    kubectl_manifest.amd_device_metrics_exporter_metrics,
    null_resource.amd_device_metrics_exporter_metrics_via_operator,
    oci_containerengine_addon.node_feature_discovery,
    oci_containerengine_addon.amd_gpu_plugin,
  ]
}

# The GPU operator's container-toolkit installs the NVIDIA runtime and runs
# "systemctl restart crio" on each GPU node. That restart tears down the
# networking of pods the prior crio wired (nv-ipam controller/node), stranding
# them. Gate the network operator install on the toolkit rollout so nv-ipam pods
# are wired by the already-restarted crio. Operator path polls the daemonset;
# local/ORM has no shell so it waits a fixed buffer.
resource "null_resource" "wait_for_gpu_operator_toolkit" {
  count = alltrue([
    local.deploy_nvidia_gpu_operator_addon,
    var.nvidia_gpu_operator_toolkit_enabled,
    var.deploy_nvidia_network_operator,
    local.deploy_from_operator,
  ]) ? 1 : 0

  triggers = {
    bastion_host                 = module.oke.bastion_public_ip
    bastion_user                 = local.bastion_user
    ssh_private_key              = tls_private_key.stack_key.private_key_openssh
    operator_host                = module.oke.operator_private_ip
    operator_user                = local.operator_user
    gpu_operator_rollout_trigger = local.nvidia_gpu_operator_rollout_trigger
  }

  connection {
    bastion_host        = self.triggers.bastion_host
    bastion_user        = self.triggers.bastion_user
    bastion_private_key = self.triggers.ssh_private_key
    host                = self.triggers.operator_host
    user                = self.triggers.operator_user
    private_key         = self.triggers.ssh_private_key
    timeout             = "40m"
    type                = "ssh"
  }

  provisioner "remote-exec" {
    inline = [
      "export PATH=$PATH:/usr/local/bin:/home/${self.triggers.operator_user}/bin",
      "export OCI_CLI_AUTH=instance_principal",
      "export PYTHONWARNINGS=\"ignore:the 'strict' parameter::urllib3.poolmanager\"",
      "for i in $(seq 1 30); do if [ -f ~/.kube/config ] && timeout 10 kubectl cluster-info >/dev/null 2>&1; then echo 'Kubeconfig is ready!'; break; else echo \"Waiting for kubeconfig... ($i/30)\"; sleep 10; fi; done",
      "if ! timeout 30 kubectl cluster-info >/dev/null 2>&1; then echo 'ERROR: Kubeconfig not available after 5 minutes!'; exit 1; fi",
      "for i in $(seq 1 60); do if kubectl -n ${local.nvidia_gpu_operator_namespace} get daemonset nvidia-container-toolkit-daemonset >/dev/null 2>&1; then echo 'GPU toolkit daemonset is present.'; break; else echo \"Waiting for GPU toolkit daemonset... ($i/60)\"; sleep 10; fi; done",
      "if ! kubectl -n ${local.nvidia_gpu_operator_namespace} get daemonset nvidia-container-toolkit-daemonset >/dev/null 2>&1; then echo 'ERROR: GPU toolkit daemonset not available after 10 minutes!'; exit 1; fi",
      "echo 'Waiting for GPU toolkit rollout (crio restart) to settle...'; kubectl -n ${local.nvidia_gpu_operator_namespace} rollout status daemonset/nvidia-container-toolkit-daemonset --timeout=900s",
    ]
  }

  lifecycle {
    ignore_changes = [
      triggers["bastion_host"],
      triggers["bastion_user"],
      triggers["ssh_private_key"],
      triggers["operator_host"],
      triggers["operator_user"],
    ]
  }

  depends_on = [
    module.oke,
    oci_containerengine_addon.nvidia_gpu_operator,
  ]
}

resource "time_sleep" "wait_for_gpu_operator_toolkit" {
  count = alltrue([
    local.deploy_nvidia_gpu_operator_addon,
    var.nvidia_gpu_operator_toolkit_enabled,
    var.deploy_nvidia_network_operator,
    local.deploy_from_local || local.deploy_from_orm,
  ]) ? 1 : 0

  create_duration = "300s"

  triggers = {
    gpu_operator_rollout_trigger = local.nvidia_gpu_operator_rollout_trigger
  }

  depends_on = [
    module.oke,
    oci_containerengine_addon.nvidia_gpu_operator,
  ]
}

resource "oci_containerengine_addon" "nvidia_network_operator" {
  count = var.deploy_nvidia_network_operator ? 1 : 0

  addon_name = "NvidiaNetworkOperator"
  cluster_id = module.oke.cluster_id

  override_existing                = true
  remove_addon_resources_on_delete = true
  version                          = var.nvidia_network_operator_addon_version

  dynamic "configurations" {
    for_each = local.nvidia_network_operator_addon_configurations

    content {
      key   = configurations.value.key
      value = configurations.value.value
    }
  }

  depends_on = [
    module.oke,
    terraform_data.wait_for_non_gpu_workers,
    oci_containerengine_addon.node_feature_discovery,
    null_resource.wait_for_gpu_operator_toolkit,
    time_sleep.wait_for_gpu_operator_toolkit,
  ]
}
