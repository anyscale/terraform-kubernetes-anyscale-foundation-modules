# Anyscale on AKS — Reference Deployment

One `terraform apply` stands up a new AKS cluster and registers it as an **Anyscale cloud on the Azure-hosted control plane** (`https://console.azure.anyscale.com`) — infrastructure, cloud registration, operator, and gateway in a single pass.

The default path uses only **GA Azure surface**. Preview features (DACS, managed GPU drivers, node auto-provisioning, App Insights OTLP) are strictly opt-in flags.

## What gets deployed

| Type | Resource | File |
|---|---|---|
| Azure infra | Resource group, VNet, AKS node subnet (`Microsoft.Storage` service endpoint) | `main.tf` |
| Azure infra | Storage account (**HNS / ADLS Gen2**, TLS 1.2, OAuth-default) + private blob container; optional Premium NFS account | `main.tf` |
| Azure infra | AKS cluster — Azure CNI **overlay + Cilium**, workload identity, system pool; CPU on-demand/spot pools; opt-in GPU on-demand/spot pools | `aks.tf` |
| DACS (opt-in preview) | DACS co-located on the on-demand CPU pool, with matching prerequisite tolerations and the managed extension | `aks.tf`, `dacs.tf` |
| Azure infra | User-assigned identity + federated credential + `Storage Blob Data Contributor` | `identity.tf` |
| Azure infra | ACR + kubelet `AcrPull` + operator `AcrPush` / `Container Registry Tasks Contributor` (image builder) | `acr.tf` |
| Anyscale | `Anyscale.Platform/clouds` + `clouds/cloudResources/default` (native azapi) | `anyscale.tf` |
| Anyscale | `Anyscale.AKS.Operator` marketplace extension (Entra workload-identity auth) | `anyscale.tf` |
| In-cluster | Envoy Gateway Helm release + `EnvoyProxy` (public LB with **deterministic DNS label**) + `GatewayClass eg` + 3-listener `Gateway` | `gateway.tf` |
| In-cluster | NVIDIA GPU operator (default `gpu_driver_mode = "operator"`, only when GPU pools exist) | `gpu.tf` |
| Observability | Azure Monitor workspace + managed Prometheus DCE/DCR/recording rules; Log Analytics + Container Insights (`enable_monitoring`, default on) | `monitoring.tf`, `prometheus.tf` |

### Deterministic gateway hostname

The gateway's LB service carries `service.beta.kubernetes.io/azure-dns-label-name: <cldrsrc-id>`, so its public hostname is known **at plan time**:

```
<cldrsrc-id-hyphenated>.<region>.cloudapp.azure.com
```

That hostname is baked directly into the operator extension's `networking.gateway.hostname` — no LB polling, no isolated kubeconfig, no `az k8s-extension update` follow-up. (A polling fallback exists only behind `internal_gateway = true`, where a private LB IP must be read back from the Gateway status.)

## Feature switches

| Variable | Default | Effect |
|---|---|---|
| `enable_monitoring` | `true` | Managed Prometheus + Container Insights + omsagent addon (GA) |
| `enable_otlp_app_insights` | `false` | App Insights OTLP logs/metrics/traces endpoints (**preview** API) |
| `gpu_driver_mode` | `"operator"` | `"operator"` = NVIDIA GPU operator chart (GA); `"managed"` = AKS-installed drivers (requires the `ManagedGPUExperiencePreview` feature) |
| `enable_node_auto_provisioning` | `false` | NAP / managed Karpenter via azapi patch + GPU NodePool (**preview**; needs `NodeAutoProvisioningPreview`) |
| `internal_gateway` | `false` | Internal Standard LB — VNet-only data plane; falls back to LB polling |
| `enable_nfs` | `false` | Premium NFS FileStorage account locked to the node subnet |
| `enable_acr` | `true` | Customer-owned ACR + pull/push/tasks role assignments |
| `register_anyscale_resource_provider` | `true` | Register the `Anyscale.Platform` RP on the subscription (one-time) |
| `accept_anyscale_platform_agreement` | `true` | Accept the `Anyscale.Platform` subscription agreement (one-time) — **consents on your behalf**, see `variables.tf` |
| `install_operator_extension` | `true` | `false` skips the AKS extension so you can `helm install` the operator yourself |
| `enable_dacs` | `false` | Co-locate DACS on the on-demand CPU pool and install the managed extension (**preview**); retains at least two shared CPU nodes by default |

## Subscription onboarding

`Anyscale.Platform/clouds` cannot be created until the subscription has the
resource provider registered **and** the Anyscale agreement accepted. Both are
one-time, per-subscription, and both are on by default:

```
register_anyscale_resource_provider → az provider register --namespace Anyscale.Platform
accept_anyscale_platform_agreement  → PUT  Anyscale.Platform/agreements/default  {"properties":{}}
```

The agreement step checks current status first, accepts only if needed, then
polls until `Active` (acceptance is not immediately consistent). Set either to
`false` if your org does these centrally or requires human sign-off — the cloud
resource carries a precondition that fails the plan with the exact `az` command
to run if the agreement still isn't `Active`.

Both API versions are pinned by `var.anyscale_platform` (`clouds_api_version`,
`agreements_api_version`) and default to `2026-09-01`, the GA version.

## Prerequisites

- **Azure CLI** logged in (`./azure-login.sh`), **Terraform >= 1.5**, **kubectl** (only needed for `internal_gateway = true`), and the **Anyscale CLI** for verification.
- A subscription with these resource providers registered: `Anyscale.Platform`, `Microsoft.Authorization`, `Microsoft.ContainerRegistry`, `Microsoft.ContainerService`, `Microsoft.Insights`, `Microsoft.ManagedIdentity`, `Microsoft.Monitor`, `Microsoft.Network`, `Microsoft.OperationalInsights`, `Microsoft.Resources`, `Microsoft.Storage`
  (`az provider register --namespace <name>`; the azurerm provider is configured with `resource_provider_registrations = "none"`).
- An [Anyscale-supported region](https://learn.microsoft.com/azure/anyscale-on-azure/supported-regions) — `./select-region.sh` scans quota and writes `azure_location` for you.
- Preview features only if you opt in:
  ```bash
  az feature register --namespace Microsoft.ContainerService --name ManagedGPUExperiencePreview   # gpu_driver_mode = "managed"
  az feature register --namespace Microsoft.ContainerService --name NodeAutoProvisioningPreview   # enable_node_auto_provisioning = true
  ```

## Deploy

```bash
./azure-login.sh                 # ① authenticate + pick subscription
./select-region.sh               # ② quota-scan → write azure_location to terraform.tfvars
./select-gpu.sh                  # ③ optional: opt into GPU pools
cp terraform.tfvars.example terraform.tfvars   # fill in azure_subscription_id etc.

terraform init
terraform plan
terraform apply                  # ④ infra → cloud registration → operator + gateway, one apply
```

### Helper scripts

| Script | Purpose |
|---|---|
| `azure-login.sh` | Azure CLI sign-in and subscription selection |
| `select-region.sh` | Scan subscription quota across Anyscale-supported regions and write `azure_location` |
| `select-gpu.sh` | Opt into GPU pools by writing a `gpu_pool_configs` block (no GPU pools by default) |
| `scan-regional-quotas.sh` | Standalone CPU/GPU quota report (the engine behind `select-region.sh`) |
| `diagnose-head-pod.sh` | Post-deploy triage when a Ray head pod won't schedule |

## Verify

```bash
az aks get-credentials -g $(terraform output -raw azure_resource_group_name) \
                       -n $(terraform output -raw azure_aks_cluster_name)
kubectl get po -A                # operator + envoy-gateway pods Running

export ANYSCALE_HOST=https://console.azure.anyscale.com
anyscale login
anyscale cloud list              # the cloud from `terraform output anyscale_cloud_cli_name`
```

> **`--cloud` is not the cloud's Azure name.** The Anyscale control plane registers the cloud under its **full ARM resource ID, lowercased**, so `anyscale job submit --cloud <anyscale_cloud_name>` returns `404 ... Cloud with name ... does not exist`. Pass `--cloud "$(terraform output -raw anyscale_cloud_cli_name)"` instead.

To prove the cloud runs work end to end, submit the sample job. It queues more work than the head can take, waits (up to 15 minutes) for the cluster autoscaler to bring up a worker node, pins a task to it, and exits non-zero if no worker joins:

```bash
cd sample-workload
anyscale job submit -f job.yaml \
  --cloud "$(cd .. && terraform output -raw anyscale_cloud_cli_name)" --wait
```

A job submitted in the first couple of minutes after `apply` can fail with `No CPU instance types found for this cloud` while the operator registers instance types with the control plane. Retry.

A summary of every ID you need lands in `anyscale-aks-cloud.yaml` (gitignored) after apply. If a workspace pod won't schedule, run `./diagnose-head-pod.sh`.

## Optional DACS managed extension

Distributed accelerator for cloud storage (DACS) is a managed preview that caches Azure Blob reads. The integration is disabled by default and shares the existing on-demand CPU pool with Anyscale; it doesn't create a dedicated cache node pool. It installs the managed extension, not a Cache resource or an Anyscale client. Installing it doesn't make Ray or Anyscale storage reads use DACS automatically. Like the other components in this example, [dacs.tf](dacs.tf) declares its resource directly; it doesn't call a child module.

> **Caution:** The managed prerequisite DaemonSet can format local NVMe data disks on nodes labeled `dacs.azure.com/processing-unit=cpu`. Confirm those disks are dedicated to DACS before enabling the extension. DACS assumes a single trusted cluster; don't treat it as isolation for untrusted tenants.

Use AKS 1.35 or later in Azure public cloud. Terraform enforces this minimum before installing the DACS extension; the version constraint doesn't apply when DACS is disabled. Set the existing `cpu_vm_size` input to a Linux size with local NVMe data disks, such as `Standard_L16s_v3`; the default `Standard_D8s_v5` has no local NVMe data disks. Check regional SKU availability, quota, and CPU, memory, disk, and network headroom for Ray and cache servers together. Choose the NVMe SKU before the base deployment when possible; changing an existing CPU pool's SKU can rotate nodes and requires a reviewed maintenance plan.

When DACS is enabled, Terraform labels the `cpu16` on-demand pool with `dacs.azure.com/processing-unit=cpu` and retains at least `dacs_min_cpu_nodes` shared nodes, defaulting to two. The pool keeps autoscaling enabled with its existing maximum of ten and retains `node.anyscale.com/capacity-type=ON_DEMAND:NoSchedule`. The extension waits for this pool update. Its configuration sets `cacheServerPrereq.tolerations[0]` to match that exact key, value, and effect. GPU and spot pools aren't labeled for DACS.

Co-location shares compute, not disk ownership: the selected local NVMe data disks must be dedicated to DACS. Confirm this before setting disk consent. No storage roles or Ray workload configuration are added. Keep the CPU minimum at least as large as the desired Cache server count; shared-pool scaling and node replacement can discard ephemeral cache contents and require new Blob reads.

First deploy the base Anyscale stack with `enable_dacs=false` (the default) by following [Deploy](#deploy). Once that apply completes, use the Azure CLI `k8s-extension` extension to verify the versions available for the created cluster:

```bash
az k8s-extension extension-types list-versions-by-cluster \
  --subscription <azure_subscription_id> \
  --resource-group "$(terraform output -raw azure_resource_group_name)" \
  --cluster-name "$(terraform output -raw azure_aks_cluster_name)" \
  --cluster-type managedClusters --extension-type microsoft.distributedaccelerator
```

After you verify the extension version and review the disk-preparation, access, capacity, and cost requirements, opt in:

```hcl
enable_dacs               = true
dacs_nvme_disks_confirmed = true
cpu_vm_size               = "Standard_L16s_v3"
dacs_min_cpu_nodes        = 2
dacs_extension_version    = "0.1.0"
```

Review and apply the shared CPU-pool changes and extension. The plan must not add a dedicated cache pool or remove the Anyscale capacity taint:

```bash
terraform init
terraform validate
terraform plan -out=reviewed.tfplan
terraform apply reviewed.tfplan
```

Protect plan/state files and keep provider installations outside synced workspaces. Never set disk confirmation merely to make a plan pass. This full-stack example creates AKS and Anyscale resources; matching the names of an existing cluster doesn't adopt it. For an existing deployment, manage only the extension in a separate root with its existing AKS resource ID and the same prerequisite configuration settings. Keep pool labels, capacity, and taints in the owning infrastructure configuration; preserve its other labels. No DACS helper module is required.

The extension uses name `distributedaccelerator`, type `microsoft.distributedaccelerator`, namespace `kube-system`, and a pinned version. Changing the version forces extension replacement in AzureRM; review upgrades separately and remove dependent Cache resources first. Don't install another controller, prerequisite chart, or Arc connection.

After apply, require ARM state `Succeeded`, record `currentVersion`, and verify `deployment/dacs-manager`, the Cache CRD, and `daemonset/dacs-prereq`. Confirm that the deployed DaemonSet contains the matching on-demand toleration. Require a Ready prerequisite pod on every labeled on-demand CPU node and a desired count equal to the current labeled-node count, not just the configured minimum; verify the mount at `/var/lib/ssd/cacheserver` on each node. A zero-desired DaemonSet isn't a pass. The nullable outputs `dacs_extension_resource_id` and `dacs_current_version` report the extension ID and Azure-reported installed version.

Provision a Cache in a separate stage after its CRD exists. Prerequisite tolerations aren't inherited by cache-server pods: configure the matching entry in `Cache.spec.tolerations` as well. An authorized administrator must first verify that the installed managed CRD exposes this field:

```bash
kubectl explain cache.spec.tolerations --api-version=storage.azure.com/v1
```

If that field isn't available, stop and use the supported managed-release upgrade path; don't assume the API preserves an unsupported field or edit the managed Helm release directly. After creating a `dacs-cache-system` namespace, a small two-server evaluation Cache can use:

```yaml
apiVersion: storage.azure.com/v1
kind: Cache
metadata:
  name: anyscale-cache
  namespace: dacs-cache-system
spec:
  scaling:
    static:
      numServers: 2
  serverSizeInGB: 64
  serverThreads: 8
  cpuLimit: 2
  memoryLimitMB: 4096
  nodeSelectorKey: dacs.azure.com/processing-unit
  nodeSelectorValue: cpu
  tolerations:
    - key: node.anyscale.com/capacity-type
      operator: Equal
      value: ON_DEMAND
      effect: NoSchedule
  storage:
    hostPath:
      nodeCacheFolderPath: /var/lib/ssd/cacheserver
```

Application integration is separate from Terraform provisioning. Follow the [DACS quickstart](https://learn.microsoft.com/en-us/azure/storage/container-storage/distributed-accelerator-for-cloud-storage-quickstart) for client installation, a runnable Python read example, and cache-path verification. Adapt the example to your Anyscale Ray task or actor using Anyscale Workload Identity.

For a native DACS client inside an Anyscale Ray pod, preserve the injected `AZURE_CLIENT_ID`, `AZURE_TENANT_ID`, and `AZURE_FEDERATED_TOKEN_FILE` and use the client's Azure Identity SDK authentication path. Set `CACHE_DISCOVERY_URL` and `CACHE_SERVER_PORT` for the Cache. Don't replace the Anyscale workload identity with the standalone quickstart's kubelet identity or force `MSI_ENDPOINT` and `MSI_SECRET` while using workload identity. The workload identity needs Blob read access to the application-data container; keep any additional data-role assignment scoped to that container.

These are evaluation settings, not workload presets. Adjust the count and limits for free CPU, memory, and NVMe capacity alongside Ray workloads; the quickstart's three-server example requires three eligible nodes. Plan any Terraform Kubernetes manifest resource only after CRD establishment. Verify that the Cache and server pods preserve the requested toleration. Before claiming application integration, use an approved client/image and require checksum-valid reads, positive client cache hits, and increasing successful server Download counters. Faster reads alone can result from Blob fallback. Configuration acceptance or chart rendering alone doesn't establish managed propagation or taint-aware scheduler/scaler correctness for the selected release.

Delete dependent Cache resources while the controller still runs before disabling DACS or destroying its resources. Setting `enable_dacs=false` removes the extension and DACS pool label and restores the on-demand CPU minimum to zero; it doesn't delete the shared CPU pool or change its configured SKU or taint. Cache data on local NVMe is ephemeral, and removing the extension alone doesn't securely erase it. See the [DACS managed quickstart](https://learn.microsoft.com/azure/storage/container-storage/distributed-accelerator-for-cloud-storage-quickstart) for current requirements and verification. This Terraform example targets the underlying extension resource; it doesn't establish official Terraform support or production readiness for the preview.

## Destroy

```bash
terraform destroy
```

Destroy ordering is handled automatically: a destroy-time hook deletes the Anyscale cloud (child `cloudResources` first, retrying while the control plane drains sessions) **while the operator is still installed**, before the extension and cluster are torn down — otherwise the Anyscale RP returns 409 and wedges the resource group.

## Production readiness

This example optimizes for a fast, single-command first deploy. The BYO VNet (`main.tf`) is the prerequisite for the network-isolation steps below and is already in place. Before running real workloads:

| Evaluation default | Hardening step |
|---|---|
| Public AKS API server | `private_cluster_enabled = true` + private DNS zone (requires runner network line-of-sight), or at minimum `api_server_access_profile.authorized_ip_ranges` |
| Public gateway LB | `internal_gateway = true` (VNet-only data plane) |
| Public storage / ACR endpoints | Private endpoints; ACR needs `acr_sku = "Premium"` |
| Cluster-admin cert auth for in-cluster providers | Entra-only auth + `kubelogin` exec plugin; disable local accounts |
| Local Terraform state | Remote backend (e.g. the `azurerm` backend with a state storage account) |
| LRS storage, single zone, Free-tier AKS SLA | ZRS/GRS replication, zone-redundant pools, `sku_tier = "Standard"` |

## License

Apache License 2.0 — see [`LICENSE`](LICENSE) and [`NOTICE`](NOTICE). This deployment is derived from and adapts two upstream examples: [anyscale/terraform-kubernetes-anyscale-foundation-modules](https://github.com/anyscale/terraform-kubernetes-anyscale-foundation-modules) (Apache 2.0) and [pauldotyu/awesome-aks](https://github.com/pauldotyu/awesome-aks) (MIT).
