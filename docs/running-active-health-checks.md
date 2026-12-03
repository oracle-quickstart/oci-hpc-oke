# Running Active Health Checks for GPU Nodes (Preview)

> [!NOTE]  
> This is a preview feature. Additional tests are being actively developed and added.

Active health checks provide automated, periodic validation of GPU & RDMA functionality on OKE nodes. These checks run as CronJobs that test GPU nodes during idle periods and apply labels indicating the health status of each node.

## Overview

### Available Health Check Types

Five types of active health checks are available:

1. **NCCL Tests** - Multi-node GPU communication tests using NVIDIA NCCL (NVIDIA GPUs)
2. **RCCL Tests** - Multi-node GPU communication tests using AMD RCCL (AMD GPUs)
3. **GPU Fryer** - Single-node GPU stress testing (NVIDIA GPUs)
4. **RVS** - Single-node GPU validation using ROCm Validation Suite (AMD GPUs)
5. **DCGM Diagnostics** - Host-level GPU diagnostics using NVIDIA DCGM (NVIDIA GPUs)

### How It Works

Each health check runs as a CronJob that:
- Identifies idle GPU nodes that have not been tested today (UTC date)
- Executes the appropriate test workload
- Applies labels to the tested nodes with pass, fail or timeout results and timestamps
- Automatically cleans up completed test jobs after 5 minutes

## Prerequisites

- OKE cluster with GPU nodes
- NVIDIA GPU driver R580 or later on the GPU nodes. The NCCL test image uses CUDA 13.
- kubectl access with cluster-admin privileges
- Kueue installed
- MPI Operator installed (for NCCL and RCCL tests)
- Monitoring namespace (or permission to create it)

## Architecture

### Common Features

All health checks share these characteristics:

- **Low Priority**: Each check has its own PriorityClass (`active-health-checks-<check>-low`, for example `active-health-checks-nccl-tests-low`) so production workloads can preempt the tests
- **Idle Node Selection**: Only test nodes that are schedulable (not cordoned), Ready, and have zero GPU allocation. Finished pods (Succeeded or Failed) do not count.
- **Unhealthy GPUs**: If a node has fewer allocatable than total GPUs, the device plugin reports an unhealthy GPU. DCGM still tests such a node. GPU Fryer, RVS, NCCL and RCCL skip it, because their test needs every GPU.
- **Daily Testing**: Skip nodes already tested today (based on UTC date)
- **Automatic Labeling**: Apply result labels and timestamps only to the nodes that ran the test
- **Preemption**: Production workloads can preempt a test. A preempted test is not a node failure. If a preempted DCGM, RVS or GPU Fryer test pod fails, the Job replaces it. If it stops without a test result, the result is `timeout`. For NCCL and RCCL, a preempted or moved worker gives the result `timeout`.
- **Self-Cleaning**: Test Jobs auto-delete 5 minutes after completion. The NCCL and RCCL appliers delete their MPIJob when they finish.
- **Failed Tests**: When a test fails, the applier labels the nodes, prints the end of the test output into its own log, and exits with an error. The CronJob keeps the last failed applier run, so the log stays available. The failed run also triggers the `KubeJobFailed` alert of kube-prometheus-stack.
- **No Retries**: A failed applier run is not retried, and the NCCL and RCCL launcher runs only once, so one run never starts two tests
- **Timeouts**: If a test does not finish in time, the applier deletes it and labels the nodes `timeout`. The next run then tests other nodes.
- **Schedule**: NCCL, RCCL, RVS and DCGM run every hour. GPU Fryer runs every 2 minutes. Configure it with the `schedule` field.
- **Kueue Objects**: The NCCL and RCCL checks create their own ResourceFlavors, ClusterQueues and LocalQueues. Their names start with `active-health-checks-`, so they do not conflict with the NCCL and RCCL test manifests in this repository.

### Node Labels

Each health check applies two labels to tested nodes:

| Health Check | Result Label | Timestamp Label |
|--------------|----------------|-----------------|
| NCCL Tests | `oke.oraclecloud.com/active-health-checks-nccl-tests` | `oke.oraclecloud.com/active-health-checks-nccl-tests-last-run` |
| RCCL Tests | `oke.oraclecloud.com/active-health-checks-rccl-tests` | `oke.oraclecloud.com/active-health-checks-rccl-tests-last-run` |
| GPU Fryer | `oke.oraclecloud.com/active-health-checks-gpu-fryer` | `oke.oraclecloud.com/active-health-checks-gpu-fryer-last-run` |
| RVS | `oke.oraclecloud.com/active-health-checks-rvs` | `oke.oraclecloud.com/active-health-checks-rvs-last-run` |
| DCGM Diagnostics | `oke.oraclecloud.com/active-health-checks-dcgm-diag` | `oke.oraclecloud.com/active-health-checks-dcgm-diag-last-run` |

Label values:
- Result: `pass`, `fail`, or `timeout` (the test did not finish, for example because it was preempted or never started)
- Timestamp: ISO 8601 format with hyphens, e.g., `2025-10-01T14-30-00Z`

## RBAC Permissions

All five health checks use the same RBAC configuration from `active-health-checks-rbac.yaml`. The health check manifests do not contain RBAC objects, so apply this manifest first.

- **ServiceAccount**: `active-health-checks-runner` (in `monitoring` namespace)
- **Role**: `active-health-checks-runner` (in `monitoring` namespace)
- **ClusterRole**: `active-health-checks-runner-role`

The Role allows the health check jobs to:
- Create and delete the test Jobs and MPIJobs in the `monitoring` namespace
- Create the Kueue LocalQueues and the ComputeDomain for the NCCL and RCCL tests
- Read test pod logs and events, and manage the RVS ConfigMaps

The ClusterRole allows the health check jobs to:
- Read pods in all namespaces to determine GPU allocation
- List nodes and label them with test results
- Create the Kueue ResourceFlavors and ClusterQueues for the NCCL and RCCL tests, and change only those objects

## Deployment

### Step 1: Install Prerequisites

Install Kueue and MPI Operator (required for NCCL tests):

```bash
helm install kueue oci://registry.k8s.io/kueue/charts/kueue --version="0.20.5" --create-namespace --namespace=kueue-system

kubectl apply --server-side -f https://raw.githubusercontent.com/kubeflow/mpi-operator/v0.8.2/deploy/v2beta1/mpi-operator.yaml
```

### Step 2: Deploy Active Health Checks

Deploy the shared RBAC first:

```bash
kubectl apply -f https://raw.githubusercontent.com/oracle-quickstart/oci-hpc-oke/refs/heads/main/manifests/active-health-checks/active-health-checks-rbac.yaml
```

Then deploy the health check CronJobs:

**For NVIDIA GPU clusters:**
```bash
kubectl apply -f https://raw.githubusercontent.com/oracle-quickstart/oci-hpc-oke/refs/heads/main/manifests/active-health-checks/active-health-checks-nccl-tests.yaml
kubectl apply -f https://raw.githubusercontent.com/oracle-quickstart/oci-hpc-oke/refs/heads/main/manifests/active-health-checks/active-health-checks-gpu-fryer.yaml
kubectl apply -f https://raw.githubusercontent.com/oracle-quickstart/oci-hpc-oke/refs/heads/main/manifests/active-health-checks/active-health-checks-dcgm-diag.yaml
```

**For AMD GPU clusters:**
```bash
kubectl apply -f https://raw.githubusercontent.com/oracle-quickstart/oci-hpc-oke/refs/heads/main/manifests/active-health-checks/active-health-checks-rccl-tests.yaml
kubectl apply -f https://raw.githubusercontent.com/oracle-quickstart/oci-hpc-oke/refs/heads/main/manifests/active-health-checks/active-health-checks-rvs.yaml
```

### Step 3: Verify Deployment

Check that the CronJobs have been created:

```bash
kubectl get cronjobs -n monitoring
```

**Example output (NVIDIA GPU clusters):**

```
NAME                                       SCHEDULE      SUSPEND   ACTIVE   LAST SCHEDULE   AGE
active-health-checks-dcgm-diag-applier     0 * * * *     False     0        <none>          10s
active-health-checks-gpu-fryer-applier     */2 * * * *   False     0        <none>          10s
active-health-checks-nccl-tests-applier    0 * * * *     False     0        <none>          10s
```

**Example output (AMD GPU clusters):**

```
NAME                                       SCHEDULE      SUSPEND   ACTIVE   LAST SCHEDULE   AGE
active-health-checks-rccl-tests-applier    0 * * * *     False     0        <none>          10s
active-health-checks-rvs-applier           0 * * * *     False     0        <none>          10s
```

## Node Selection Logic

All health checks follow this selection process:

1. **Find GPU Nodes**: Query nodes with appropriate GPU label
   - NVIDIA tests: `nvidia.com/gpu=true` label
   - AMD tests: `amd.com/gpu=true` label
   - Skip nodes that are cordoned or not Ready
   - Except for DCGM, skip nodes that have fewer allocatable than total GPUs
2. **Check Idle Status**: Calculate GPU usage from the requests of running and pending pods
   - Only nodes with 0 GPU allocation are considered
3. **Check Last Run**: Parse `*-last-run` timestamp label
   - Skip nodes tested today (same UTC date)
4. **Select Nodes**:
   - NCCL/RCCL: Pick the first shape that has a test and 2 or more candidate nodes. The two workers can run only on these candidate nodes.
   - GPU Fryer: Pick 1 node
   - RVS: Pick 1 node
   - DCGM: Pick 1 node. The test pod requests all allocatable GPUs of the node, so no other GPU pod can start there during the diagnostics. The diagnostics still test every GPU on the host.

This ensures:
- Production workloads are not disrupted
- Each node is tested at most once per day
- Tests run on available capacity

The NCCL test supports these shapes: BM.GPU4.8, BM.GPU.A100-v2.8, BM.GPU.B4.8, BM.GPU.H100.8, BM.GPU.H200.8, BM.GPU.B200.8, BM.GPU.GB200.4 and BM.GPU.GB200-v2.4. The RCCL test supports BM.GPU.MI300X.8. The applier skips nodes of other shapes.

DCGM, RVS and GPU Fryer test one node per run. With the hourly schedule, DCGM and RVS can test at most 24 nodes per day.

## Monitoring Health Check Results

### View Node Labels

Check the health status labels on a specific node:

```bash
kubectl get node <node-name> --show-labels | grep active-health-checks
```

View all nodes with their health check labels:

**For NVIDIA GPU nodes:**
```bash
kubectl get nodes -o custom-columns=NAME:.metadata.name,NCCL:.metadata.labels.oke\.oraclecloud\.com/active-health-checks-nccl-tests,GPU_FRYER:.metadata.labels.oke\.oraclecloud\.com/active-health-checks-gpu-fryer,DCGM:.metadata.labels.oke\.oraclecloud\.com/active-health-checks-dcgm-diag
```

**For AMD GPU nodes:**
```bash
kubectl get nodes -o custom-columns=NAME:.metadata.name,RCCL:.metadata.labels.oke\.oraclecloud\.com/active-health-checks-rccl-tests,RVS:.metadata.labels.oke\.oraclecloud\.com/active-health-checks-rvs
```

### Identify Failed Nodes

List nodes that have failed any health check:

```bash
# NVIDIA GPU nodes
kubectl get nodes -l oke.oraclecloud.com/active-health-checks-nccl-tests=fail -o wide
kubectl get nodes -l oke.oraclecloud.com/active-health-checks-gpu-fryer=fail -o wide
kubectl get nodes -l oke.oraclecloud.com/active-health-checks-dcgm-diag=fail -o wide

# AMD GPU nodes
kubectl get nodes -l oke.oraclecloud.com/active-health-checks-rccl-tests=fail -o wide
kubectl get nodes -l oke.oraclecloud.com/active-health-checks-rvs=fail -o wide
```

### View Health Check Job Logs

Check the logs of recent health check jobs:

```bash
# List recent jobs
kubectl get jobs -n monitoring

# View logs from a specific job
kubectl logs -n monitoring job/<job-name>
```

## Manual Test Execution

To manually trigger a health check outside the regular schedule:

```bash
# Create a one-off job from the CronJob
# NVIDIA GPU tests
kubectl create job -n monitoring manual-nccl-test --from=cronjob/active-health-checks-nccl-tests-applier
kubectl create job -n monitoring manual-fryer-test --from=cronjob/active-health-checks-gpu-fryer-applier
kubectl create job -n monitoring manual-dcgm-test --from=cronjob/active-health-checks-dcgm-diag-applier

# AMD GPU tests
kubectl create job -n monitoring manual-rccl-test --from=cronjob/active-health-checks-rccl-tests-applier
kubectl create job -n monitoring manual-rvs-test --from=cronjob/active-health-checks-rvs-applier
```

To run a test immediately on a specific node, you can temporarily modify the node labels to remove the last-run timestamp:

```bash
# For NVIDIA nodes
kubectl label node <node-name> oke.oraclecloud.com/active-health-checks-nccl-tests-last-run-

# For AMD nodes
kubectl label node <node-name> oke.oraclecloud.com/active-health-checks-rccl-tests-last-run-
kubectl label node <node-name> oke.oraclecloud.com/active-health-checks-rvs-last-run-
```

The next CronJob execution will then select this node for testing.

## Configuration

### Adjusting Test Schedule

By default, NCCL, RCCL, RVS and DCGM run every hour (`0 * * * *`), and GPU Fryer runs every 2 minutes (`*/2 * * * *`). To modify the schedule:

1. Edit the CronJob:
   ```bash
   kubectl edit cronjob active-health-checks-nccl-tests-applier -n monitoring
   ```

2. Update the `schedule` field to your desired cron expression.

### Customizing Test Parameters

Each health check manifest can be customized with different parameters:
- **NCCL Tests**: Number of nodes, GPU count, NCCL parameters
- **RCCL Tests**: Number of nodes, GPU count, RCCL parameters
- **GPU Fryer**: Stress duration, temperature thresholds
- **RVS**: Test recipe, iterations, timeout, validation tests
- **DCGM Diagnostics**: Diagnostic level, specific tests to run

Download and modify the manifests locally before applying them for custom configurations.

### Setting a Minimum Bandwidth

By default, the NCCL and RCCL checks pass when the test finishes without errors. To also fail a test with low bandwidth, set a minimum bus bandwidth for a shape on the applier CronJob. The variable name is `MIN_BUSBW_GBPS_` followed by the shape name in capitals, with dots and dashes replaced by underscores. The applier compares the value with the out-of-place busbw of the largest message size in the test output.

```bash
kubectl set env cronjob/active-health-checks-nccl-tests-applier -n monitoring MIN_BUSBW_GBPS_BM_GPU_B4_8=170
```

Choose the value from a known good run on your nodes. For example, a BM.GPU.B4.8 test on two nodes gave about 189 GB/s at 4 GiB.

## Suspending Health Checks

To temporarily disable health checks (e.g., during maintenance):

```bash
# Suspend a specific health check
kubectl patch cronjob active-health-checks-nccl-tests-applier -n monitoring -p '{"spec":{"suspend":true}}'

# Resume the health check
kubectl patch cronjob active-health-checks-nccl-tests-applier -n monitoring -p '{"spec":{"suspend":false}}'
```

## Upgrading From an Earlier Version

The current NCCL test image uses CUDA 13, so the GPU nodes need driver R580 or later. Check the driver before you upgrade.

Apply `active-health-checks-rbac.yaml` first, then the health check manifests. Earlier versions left objects that the current version does not use. Delete them after the upgrade, at a time when no health check runs:

```bash
# Kueue objects without the active-health-checks- prefix
kubectl get resourceflavors,clusterqueues -o name | grep -E '/bm-gpu.*-(nccl|rccl)-tests-queue$|/bm-gpu-(gb200-4|4-8|h100-8|a100-v2-8|b200-8|b4-8|h200-8|gb200-v2.4|mi300x-8)$'
kubectl get localqueues -n monitoring -o name | grep -v '/active-health-checks-'

# Finished MPIJobs of earlier versions, which were never deleted
kubectl get mpijobs -n monitoring -o name | grep '/active-health-checks-'

# ComputeDomain of the earlier BM.GPU.GB200-v2.4 test
kubectl get computedomains -n monitoring -o name | grep 'bm-gpu-gb200-v2.4-nccl-tests-compute-domain'

# Python script of the earlier GPU Fryer applier
kubectl delete configmap -n monitoring active-health-checks-gpu-fryer-script --ignore-not-found
```

Check the listed objects before you delete them with `kubectl delete`. The repository NCCL and RCCL test manifests use the same unprefixed names, so do not delete objects that those tests still use.

The GPU Fryer applier no longer uses the environment variables of the earlier Python applier (`GPU_FRYER_IMAGE`, `TEST_DURATION_SECONDS`, `MAX_WAIT_ITERATIONS` and others). Change these values in the manifest instead.

## Uninstalling

To remove active health checks:

**For NVIDIA GPU clusters:**
```bash
kubectl delete -f https://raw.githubusercontent.com/oracle-quickstart/oci-hpc-oke/refs/heads/main/manifests/active-health-checks/active-health-checks-nccl-tests.yaml
kubectl delete -f https://raw.githubusercontent.com/oracle-quickstart/oci-hpc-oke/refs/heads/main/manifests/active-health-checks/active-health-checks-gpu-fryer.yaml
kubectl delete -f https://raw.githubusercontent.com/oracle-quickstart/oci-hpc-oke/refs/heads/main/manifests/active-health-checks/active-health-checks-dcgm-diag.yaml
```

**For AMD GPU clusters:**
```bash
kubectl delete -f https://raw.githubusercontent.com/oracle-quickstart/oci-hpc-oke/refs/heads/main/manifests/active-health-checks/active-health-checks-rccl-tests.yaml
kubectl delete -f https://raw.githubusercontent.com/oracle-quickstart/oci-hpc-oke/refs/heads/main/manifests/active-health-checks/active-health-checks-rvs.yaml
```

Delete the shared RBAC last:

```bash
kubectl delete -f https://raw.githubusercontent.com/oracle-quickstart/oci-hpc-oke/refs/heads/main/manifests/active-health-checks/active-health-checks-rbac.yaml
```

> [!NOTE]
> Node labels applied by health checks will remain after uninstalling. To remove them, manually delete the labels from each node.
