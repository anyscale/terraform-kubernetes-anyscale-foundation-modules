resource "azurerm_kubernetes_cluster_extension" "dacs" {
  count = var.enable_dacs ? 1 : 0

  name              = "distributedaccelerator"
  cluster_id        = azurerm_kubernetes_cluster.aks.id
  extension_type    = "microsoft.distributedaccelerator"
  release_namespace = "kube-system"
  version           = var.dacs_extension_version

  configuration_settings = {
    "cacheServerPrereq.tolerations[0].key"      = "node.anyscale.com/capacity-type"
    "cacheServerPrereq.tolerations[0].operator" = "Equal"
    "cacheServerPrereq.tolerations[0].value"    = "ON_DEMAND"
    "cacheServerPrereq.tolerations[0].effect"   = "NoSchedule"
  }

  timeouts {
    create = "30m"
    delete = "30m"
  }

  depends_on = [azurerm_kubernetes_cluster_node_pool.ondemand_cpu]
}

moved {
  from = module.dacs[0].azurerm_kubernetes_cluster_extension.dacs
  to   = azurerm_kubernetes_cluster_extension.dacs[0]
}
