# Running RDMA (Remote Direct Memory Access) GPU Workloads on OKE

This guide provides instructions for deploying and managing GPU workloads with RDMA connectivity on Oracle Cloud Infrastructure Kubernetes Engine (OKE). OKE is a fully-managed, scalable, and highly available Kubernetes service that enables you to deploy containerized applications to the cloud.

## Supported Operating Systems
- Ubuntu 22.04
- Ubuntu 24.04
- Oracle Linux 8 (except for the GPU with RDMA & GPU Memory Cluster worker pools)

## Required Policies
The following policies are required. The OCI Resource Manager stack will create them for you if you have the necessary permissions. If you don't have the permissions, please refer to the policy documentation below.

- [Policy Configuration for Cluster Creation and Deployment](https://docs.oracle.com/en-us/iaas/Content/ContEng/Concepts/contengpolicyconfig.htm)
- [Creating a Dynamic Group and a Policy for Self-Managed Nodes](https://docs.oracle.com/en-us/iaas/Content/ContEng/Tasks/contengdynamicgrouppolicyforselfmanagednodes.htm)

## Deploying an OKE Cluster with GPUs and RDMA Connectivity

You will need a CPU pool and a GPU pool. The OCI Resource Manager stack deploys a system worker pool by default, and you can choose to deploy additional CPU/GPU worker pools.

> [!NOTE]  
> Use the images listed in [Images to Use for Worker Nodes](./docs/worker-node-images.md) for **all** worker pools in the cluster (system, CPU, GPU, and RDMA). These images include GPU drivers, the Lustre client, and other components required by this stack.

### Deploy the Cluster
You can easily deploy the cluster with the **Deploy to Oracle Cloud** button below, which uses OCI Resource Manager. If you prefer deploying with Terraform locally, you can use the templates in the [terraform directory](./terraform/).

[![Deploy to Oracle Cloud](https://oci-resourcemanager-plugin.plugins.oci.oraclecloud.com/latest/deploy-to-oracle-cloud.svg)](https://cloud.oracle.com/resourcemanager/stacks/create?zipUrl=https://github.com/oracle-quickstart/oci-hpc-oke/releases/latest/download/oke-gpu-rdma-quickstart.zip)

### Confidential Computing for GPU workers

For a GPU with RDMA worker pool on `BM.GPU.B200.8` or `BM.GPU.B300.8`,
select **Use Cluster Network** in the pool's advanced options, then select
**Enable Confidential Computing**. With Terraform, set
`worker_rdma_enabled`, `worker_rdma_use_cluster_network`, and
`worker_rdma_confidential_compute` to `true`. Choose an Ubuntu-based custom
image compatible with the shape and confidential computing.

Memory encryption defaults to off and is set at worker launch. To change
encryption for existing workers, launch replacement workers. See
[OCI Confidential Computing](https://docs.oracle.com/en-us/iaas/Content/Compute/References/confidential_compute.htm).

After deployment, open a GPU worker instance in OCI Compute. Under
**Launch options**, confirm that **Confidential computing** is **Enabled**.

### Access the Cluster

You can [access the cluster locally](https://docs.oracle.com/en-us/iaas/Content/ContEng/Tasks/contengdownloadkubeconfigfile.htm) by downloading the `kubeconfig` file.

Alternatively, the template deploys an `operator` instance with the kubeconfig pre-configured and tools like Helm and k9s pre-installed. You can find the SSH command to access the operator node under the **Application information** tab in the OCI Resource Manager stack.

You can also access the cluster directly from your local machine via the OCI Bastion Service. The template creates a bastion service and provides a ready-to-run command under the **Application information** tab. See [Accessing a Private OKE Cluster via OCI Bastion Service](docs/accessing-private-oke-cluster-via-oci-bastion-service.md) for details.

![Application Information Tab](./docs/images/rms-operator-ssh-command.png)

### Verify Node Availability

Wait until all nodes are ready in the cluster:

```sh
kubectl get nodes

NAME           STATUS     ROLES    AGE     VERSION
10.0.103.73    Ready      <none>   2d23h   v1.35.2
10.0.127.206   Ready      node     2d3h    v1.35.2
10.0.127.32    Ready      node     2d3h    v1.35.2
10.0.83.93     Ready      <none>   2d23h   v1.35.2
10.0.96.82     Ready      node     2d23h   v1.35.2
```

### Using RDMA Network Interfaces in Manifests

To use the RDMA interfaces in your pods, see [Using RDMA Network Interfaces in Manifests](./docs/using-rdma-network-interfaces-in-manifests.md) for the required manifest sections and complete examples using `hostNetwork` or SR-IOV virtual functions.

## Optional: Deploy Kueue & MPI Operator to Run NCCL Tests

See [Running NCCL and RCCL Tests](./docs/running-nccl-rccl-tests.md) for deployment steps and the test manifests for each network type and shape.

## Documentation

See the [documentation index](./docs/README.md) for guides on health checks, running NCCL/RCCL tests, RDMA networking, the Slurm Operator, and more.

## Contributing

This project welcomes contributions from the community. Before submitting a pull request, please [review our contribution guide](./CONTRIBUTING.md).

## Security

Please consult the [security guide](./SECURITY.md) for our responsible security vulnerability disclosure process.
