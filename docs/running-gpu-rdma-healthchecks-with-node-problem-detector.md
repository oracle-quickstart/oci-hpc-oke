# Running GPU and RDMA Health Checks with Node Problem Detector

> [!NOTE]
> If you deployed the monitoring stack using Terraform, Node Problem Detector is already installed and configured. Do not install a second copy manually. Terraform removes Node Problem Detector only after full add-on coverage is verified and `gpu_health_monitoring_remove_npd=true` is set.

Node Problem Detector (NPD) monitors node health and reports problems as Kubernetes node conditions and events. This guide explains the OKE-specific GPU and RDMA checks, their three-state result contract, and how to deploy the vendor-specific NPD releases manually.

## Overview

The deployment uses separate AMD and NVIDIA releases:

- `gpu-rdma-node-problem-detector-amd`
- `gpu-rdma-node-problem-detector-nvidia`

Each release has node affinity for its supported shapes and loads only the checks for that GPU vendor. A mixed-vendor cluster runs both releases.

The deployed image is multi-platform and supports `linux/amd64` and `linux/arm64`.

## Prerequisites

- An OKE cluster with supported GPU nodes
- `kubectl` access with permission to create cluster-scoped NPD resources
- Helm 3.8 or later
- `jq` for the status commands in this guide
- The `monitoring` namespace
- A local clone of this repository

Run all commands from the repository root.

## Health Checks

| Condition | Vendor | Description |
|---|---|---|
| `GpuCount` | AMD and NVIDIA | Verifies the expected GPU count |
| `GpuEcc` | AMD and NVIDIA | Checks uncorrectable GPU ECC errors |
| `GpuRowRemap` | NVIDIA | Checks row-remapping errors |
| `GpuBus` | AMD and NVIDIA | Checks for devices that have fallen off the PCIe bus |
| `GpuPcie` | AMD and NVIDIA | Checks GPU PCIe link width |
| `GpuFabricMgr` | NVIDIA | Checks Fabric Manager where required |
| `GpuBadPages` | AMD | Checks pending AMD GPU bad pages |
| `GpuXid` | NVIDIA | Checks kernel logs for NVIDIA XID errors |
| `NvlinkSpeed` | NVIDIA | Checks NVLink count and speed |
| `DcgmiHealth` | NVIDIA | Runs the DCGMI health check |
| `Rocminfo` | AMD | Validates ROCm discovery with `rocminfo` |
| `RdmaLink` | AMD and NVIDIA | Checks RDMA link state |
| `RdmaLinkFlapping` | AMD and NVIDIA | Checks RDMA link flapping |
| `RdmaWpaAuth` | AMD and NVIDIA | Checks RDMA interface authentication |
| `RdmaRttcc` | AMD and NVIDIA | Checks that RTTCC is disabled |
| `RdmaVfRoutes` | NVIDIA B300 and GB300 | Checks multi-plane RDMA VF addresses and routes |
| `RdmaVfCounters` | NVIDIA B300 and GB300 | Checks multi-plane RDMA VF error counters |
| `RdmaOvsMtu` | NVIDIA B300 and GB300 | Checks the OVS RDMA MTU on multi-plane nodes |
| `RdmaGidIndex` | AMD and NVIDIA | Checks that GID index 3 is RoCE v2 and matches each rail address |
| `RdmaOcaPlugins` | AMD and NVIDIA | Checks that the OCA RDMA Authentication and Auto-Configuration plugins are enabled |
| `GpuImex` | NVIDIA GB300 | Checks IMEX service readiness |
| `IpAddress` | AMD and NVIDIA | Checks required RDMA interface addresses |
| `OcaVersion` | AMD and NVIDIA | Checks the Oracle Cloud Agent version |
| `CpuProfile` | AMD and NVIDIA | Checks that online CPUs use the performance governor |
| `NodeHasPcieErrors` | AMD and NVIDIA | Monitors kernel logs for PCIe AER errors |

Some checks return a passing result when they do not apply to the current shape. The vendor-specific monitor configuration prevents AMD-only and NVIDIA-only checks from running on the wrong vendor.

Terraform reads the NVIDIA shape exclusions from `nvidia-shape-exclusions.yaml` and renders them into the NPD ConfigMap. The health-check wrapper stages this configuration with the shape-gate script. For a listed shape, the wrapper returns `OK` before it starts the related RDMA or NVLink command. NPD then sets the related problem condition to `False`. If the wrapper cannot read the shape or the applicable shape list, it returns `Unknown`.

The B300 and GB300 RDMA checks use OCI host metadata to identify multi-plane nodes. A `planes` value of `0` or `1` means a single-plane node. If the required metadata is unavailable or invalid, the check returns `Unknown`. Other GPU shapes do not depend on this metadata.

## Check Schedule

Checks run in two groups:

- Fast checks run every minute and cover GPU, PCIe, and common RDMA health.
- Slow checks run every five minutes and cover CPU profile, Oracle Cloud Agent version and RDMA plugins, NVLink, DCGMI, RDMA GID index, and multi-plane configuration where applicable.

NPD limits how many checks run at once to avoid overloading the node.

The exact monitor definitions are in:

- `terraform/files/node-problem-detector/values-amd.yaml`
- `terraform/files/node-problem-detector/nvidia-shape-exclusions.yaml`
- `terraform/files/node-problem-detector/values-nvidia.yaml.tftpl`

## Running with the GPU Health Monitoring Add-on

The OKE GPU Health Monitoring add-on is the main GPU health source when `deploy_gpu_health_monitoring` is `true` (the default). For the add-on, see [GPU Health Monitoring with the OKE Add-on](./gpu-health-monitoring-with-the-oke-add-on.md).

After verifying that the add-on checks every GPU node, set `gpu_health_monitoring_remove_npd=true` to remove NPD. The add-on checks a managed node pool with a supported shape. NVIDIA pools also need the NVIDIA GPU Operator. Otherwise NPD runs all of its checks. For the shape list, see [Supported Shapes](./gpu-health-monitoring-with-the-oke-add-on.md#supported-shapes).

Without NPD, two sources report GPU and RDMA faults:

- The DR-HPC passive checks of the Oracle Cloud Agent (OCA) Compute RDMA GPU Monitoring plugin. They run every 5 minutes. The add-on reports a result with action `REBOOT` as a fault. With a `NodeRepairConfig`, node auto repair then reboots the node.
- The OCA hardware events of the OCI Fault Management Service (FMS). The add-on shows an active FMS fault as an `hpcFault` signal in the `NodeHealthReport`. These signals do not start a reboot. When a Compute maintenance event matches the fault, node auto repair can stop or terminate the node. The `GPU Health Signal` alert reports them.

| NPD condition | Replacement |
|---|---|
| `GpuCount`, `Rocminfo` | `gpu_count` |
| `GpuBus` | `gpu_count`, `gpu_xid` |
| `GpuEcc` | `dram`, `sram`, `retired_pages` |
| `GpuRowRemap` | `remap` |
| `GpuXid` | `gpu_xid` |
| `GpuFabricMgr` | `fabricmanager`, `fabric` |
| `NvlinkSpeed` | `nvlink` |
| `GpuPcie` | `walk_pcie`, `pcie` |
| `RdmaLink` | `link`, `rdma_count` |
| `RdmaWpaAuth` | `auth` |
| `DcgmiHealth` | `dram`, `sram`, `nvlink_err` |
| `GpuBadPages` | `bad_page` |
| `RdmaLinkFlapping` | Partly. The FMS fault `FMSRDMA-0002-04` reports link flaps as an `hpcFault` signal. The DR-HPC check `rdma_link_flap` counts RDMA authentication failures, not link flaps. |
| `RdmaGidIndex` | Partly. `gid_index` accepts GID indexes 0 to 7. NPD checks that GID index 3 is RoCE v2 and matches the rail address. |
| `RdmaOcaPlugins` | Partly. `auth`, `link` and `gid_index` fail when the RDMA plugins do not work. |
| `OcaVersion` | Partly. An OCA that cannot run the health checks makes the add-on report `GpuHealthMonitoringUnavailable`. |

These NPD checks have no replacement:

| NPD check | Vendor | Notes |
|---|---|---|
| `RdmaRttcc` | AMD and NVIDIA | DR-HPC has `rttcc_status`, but it does not run on B300, and its action is `REBOOT`. |
| `IpAddress` | AMD and NVIDIA | FMS checks only the global IPv6 address of RDMA VFs, and only as a preview fault. |
| `CpuProfile` | AMD and NVIDIA | No check. |
| `RdmaVfRoutes`, `RdmaVfCounters`, `RdmaOvsMtu` | NVIDIA B300 and GB300 | No check. These checks apply only to multi-plane nodes. |
| `GpuImex` | NVIDIA GB300 | No check. |
| `NodeHasPcieErrors` | AMD and NVIDIA | The FMS PCIe AER faults are preview faults. DR-HPC `pcie_error` does not run on B300. |
| Kernel monitor (`KernelDeadlock`, `XfsShutdown`, `CperHardwareErrorFatal`, OOM kill, hung task, kernel oops, ext4 and I/O error events) | AMD and NVIDIA | No check. |
| Read-only file system monitor (`ReadonlyFilesystem`) | AMD and NVIDIA | No check. |

After verifying full add-on coverage and setting `gpu_health_monitoring_remove_npd=true`, Terraform does not deploy the NPD alerts and the NPD panels of the GPU Health Status dashboard. The `node_health_status` rule uses only the add-on conditions and the active `hpcFault` signals. The Command Center node issues history shows only the add-on condition.

NPD does not clear its node conditions when it is removed. The last NPD values stay on the nodes, and `kubectl describe node` still shows them. To remove them after NPD is gone, run:

```bash
NPD_CONDITIONS="CorruptDockerOverlay2 CperHardwareErrorFatal CpuProfile DcgmiHealth GpuBadPages GpuBus GpuCount GpuEcc GpuFabricMgr GpuImex GpuPcie GpuRowRemap GpuXid IpAddress KernelDeadlock NodeHasPcieErrors NvlinkSpeed OcaVersion RdmaGidIndex RdmaLink RdmaLinkFlapping RdmaOcaPlugins RdmaOvsMtu RdmaRttcc RdmaVfCounters RdmaVfRoutes RdmaWpaAuth ReadonlyFilesystem Rocminfo XfsShutdown"
PATCH=$(for c in ${NPD_CONDITIONS}; do printf '{"type":"%s","$patch":"delete"},' "${c}"; done)
for node in $(kubectl get nodes -o name); do
  kubectl patch "${node}" --subresource=status --type=strategic \
    -p "{\"status\":{\"conditions\":[${PATCH%,}]}}"
done
```

Run it only after NPD is removed. A running NPD adds its conditions again.

NPD also writes the `oke_npd_*.prom` files to `/var/lib/node_exporter/textfile_collector` on each GPU node. Terraform does not delete these files, so node-exporter keeps exporting the last `oke_npd_*` metrics. To remove these metrics, delete the files on each GPU node.

## Result Contract

The wrapper and Python health checker use three results:

| Exit code | Result | Node condition status |
|---:|---|---|
| `0` | The check passed or does not apply to the shape | `False` |
| `1` | The check ran and found a confirmed problem | `True` |
| `2` | The result is unavailable or unreliable | `Unknown` |

NPD conditions describe problems. Therefore, `False` means healthy.

Missing commands, timeouts inside Python, parsing failures, invalid output, and Python exceptions return Unknown instead of Healthy.

## Protected Execution and Logs

Each check runs in a private root-owned directory under:

```text
/var/lib/oke-npd/run
```

The wrapper reuses the Python runner at `/var/lib/oke-npd/bin/uv`, removes abandoned work directories, and does not execute code from shared `/tmp`.

The wrapper publishes the latest log for each check under:

```text
/var/log/oke-npd/latest-<check>.log
```

Examples:

```text
/var/log/oke-npd/latest-gpu-count.log
/var/log/oke-npd/latest-ecc-err.log
/var/log/oke-npd/latest-rdmalink-stat.log
```

Read a log directly on the GPU node:

```bash
sudo sed -n '1,160p' /var/log/oke-npd/latest-gpu-count.log
```

## Freshness Metrics

The wrapper publishes a heartbeat when a check starts and updates it with the final result when the check finishes.

The node-exporter textfile collector exposes:

```prometheus
oke_npd_check_last_run_timestamp_seconds{check="gpu-count"}
oke_npd_check_expected_interval_seconds{check="gpu-count"}
oke_npd_check_duration_seconds{check="gpu-count"}
oke_npd_check_status_code{check="gpu-count"}
```

Status codes are `0` for pass, `1` for fail, and `2` for Unknown.

The monitoring stack must configure node exporter with:

```text
--collector.textfile.directory=/host/root/var/lib/node_exporter/textfile_collector
```

Terraform configures this automatically. For a manual monitoring deployment, follow `docs/deploying-monitoring-stack-manually.md`.

## Manual Deployment

Create the namespace if it does not already exist:

```bash
kubectl create namespace monitoring --dry-run=client -o yaml | kubectl apply -f -
```

Install the release that matches the cluster's GPU vendor. Install both releases for a mixed-vendor cluster.

Skip NPD installation only after verifying complete add-on coverage and opting out of NPD.

### AMD

```bash
helm upgrade --install gpu-rdma-node-problem-detector-amd \
  oci://ghcr.io/deliveryhero/helm-charts/node-problem-detector \
  --version 2.4.2 \
  --namespace monitoring \
  --values terraform/files/node-problem-detector/values.yaml \
  --values terraform/files/node-problem-detector/values-amd.yaml \
  --wait
```

### NVIDIA

Render the NVIDIA values template from the shape-exclusion configuration:

```bash
printf '%s\n' 'local.npd_nvidia_values' | \
  terraform -chdir=terraform console -var='fss_ad=manual-render' | \
  sed '1d;$d' > /tmp/oke-npd-values-nvidia.yaml
```

```bash
helm upgrade --install gpu-rdma-node-problem-detector-nvidia \
  oci://ghcr.io/deliveryhero/helm-charts/node-problem-detector \
  --version 2.4.2 \
  --namespace monitoring \
  --values terraform/files/node-problem-detector/values.yaml \
  --values /tmp/oke-npd-values-nvidia.yaml \
  --wait
```

## Verify the Deployment

Check the releases and DaemonSets:

```bash
helm list -n monitoring | grep node-problem-detector
kubectl get daemonset -n monitoring | grep node-problem-detector
kubectl get pods -n monitoring \
  -l 'app.kubernetes.io/instance in (gpu-rdma-node-problem-detector-amd,gpu-rdma-node-problem-detector-nvidia)' \
  -o wide
```

Check the image and pulled digest:

```bash
kubectl get pods -n monitoring \
  -l 'app.kubernetes.io/instance in (gpu-rdma-node-problem-detector-amd,gpu-rdma-node-problem-detector-nvidia)' \
  -o json | jq -r '.items[] |
    [.metadata.name, .spec.nodeName, .spec.containers[0].image,
     .status.containerStatuses[0].imageID] | @tsv'
```

Wait for at least one complete monitor cycle before interpreting the conditions. Fast checks normally appear within one minute. Slow checks can take up to five minutes plus their execution time.

## View Node Conditions

View all conditions for one node:

```bash
kubectl describe node <node-name>
```

Show GPU and RDMA health conditions in a compact form:

```bash
kubectl get node <node-name> -o json | jq -r '
  .status.conditions[]
  | select(.type | test("^(CpuProfile|DcgmiHealth|Gpu|IpAddress|NodeHasPcieErrors|NvlinkSpeed|OcaVersion|Rdma|Rocminfo)"))
  | [.type, .status, .reason, .message, .lastTransitionTime]
  | @tsv'
```

Example:

```text
GpuCount       False    GpuCountHasNoIssues    Node has the expected number of GPUs
GpuEcc         Unknown  GpuEccHasNoIssues      ECC check failed: amd-smi returned invalid JSON
RdmaLink       True     RdmaLinkHasIssues      Healthcheck:: RDMA Link Error
```

Interpret the status as follows:

- `False`: the check ran and found no problem.
- `True`: the check confirmed a problem.
- `Unknown`: the check could not produce a reliable result.

## List Nodes with Failed or Unknown Checks

```bash
kubectl get nodes -o json | jq -r '
  .items[] as $node
  | $node.status.conditions[]
  | select(.type | test("^(CpuProfile|DcgmiHealth|Gpu|IpAddress|NodeHasPcieErrors|NvlinkSpeed|OcaVersion|Rdma|Rocminfo)"))
  | select(.status == "True" or .status == "Unknown")
  | [$node.metadata.name, $node.spec.providerID,
     $node.metadata.labels["oci.oraclecloud.com/host.serial_number"],
     .type, .status, .message]
  | @tsv'
```

## Verify Freshness Metrics

Port-forward Prometheus:

```bash
kubectl port-forward -n monitoring \
  service/kube-prometheus-stack-prometheus 9090:9090
```

In another terminal, query the check status and last-run timestamp:

```bash
curl -fsSG http://127.0.0.1:9090/api/v1/query \
  --data-urlencode 'query=oke_npd_check_status_code' | jq

curl -fsSG http://127.0.0.1:9090/api/v1/query \
  --data-urlencode 'query=oke_npd_check_last_run_timestamp_seconds' | jq
```

## Alert Behavior

Alerts distinguish between confirmed problems, checks that return `Unknown`, and checks that stop updating.

The `NPD Check Stale` alert fires when a check stops updating:

- Checks scheduled every minute become stale after five minutes.
- Checks scheduled every five minutes become stale after eleven minutes.

These windows allow enough time for checks to finish during normal scheduling delays.

Dashboards use Kubernetes GPU capacity to find GPU nodes, so nodes remain visible if NPD stops reporting. Each expected vendor check is tracked separately, allowing the stale alert to detect one missing check while other checks continue to run.

Command Center reports nodes as Failed, Healthy, or Unknown and includes applicable GPU and RDMA conditions in its history.

If a check hangs, its heartbeat stops and the stale alert detects it.

## Migrating from the Generic Release

Older deployments used one release named `gpu-rdma-node-problem-detector`.

Install and verify the vendor-specific release before removing the old release. For example, on AMD:

```bash
helm upgrade --install gpu-rdma-node-problem-detector-amd \
  oci://ghcr.io/deliveryhero/helm-charts/node-problem-detector \
  --version 2.4.2 \
  --namespace monitoring \
  --values terraform/files/node-problem-detector/values.yaml \
  --values terraform/files/node-problem-detector/values-amd.yaml \
  --wait

kubectl rollout status \
  daemonset/gpu-rdma-node-problem-detector-amd \
  -n monitoring --timeout=5m

helm uninstall gpu-rdma-node-problem-detector -n monitoring
```

Use the NVIDIA release and values file on NVIDIA clusters.

## Uninstalling

Uninstall the releases present in the cluster:

```bash
helm uninstall gpu-rdma-node-problem-detector-amd -n monitoring
helm uninstall gpu-rdma-node-problem-detector-nvidia -n monitoring
```

Node conditions written by NPD remain after you uninstall the release. Kubernetes does not remove custom conditions when NPD is deleted. They go away only when the node is replaced, or when you delete them with the command in [Running with the GPU Health Monitoring Add-on](#running-with-the-gpu-health-monitoring-add-on).
