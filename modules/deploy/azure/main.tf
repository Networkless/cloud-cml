#
# This file is part of Cisco Modeling Labs
# Copyright (c) 2019-2024, Cisco Systems, Inc.
# All rights reserved.
#

locals {
  num_computes = var.options.cfg.cluster.enable_cluster ? var.options.cfg.cluster.number_of_compute_nodes : 0
  compute_hostnames = [
    for i in range(1, local.num_computes + 1) :
    format("%s-%d", var.options.cfg.cluster.compute_hostname_prefix, i)
  ]

  # late binding required as the token is only known within the module
  vars = templatefile("${path.module}/../data/vars.sh", {
    cfg = merge(
      var.options.cfg,
      { sas_token = data.azurerm_storage_account_sas.cml.sas }
    )
    }
  )

  cml_config_controller = templatefile("${path.module}/../data/virl2-base-config.yml", {
    hostname      = var.options.cfg.common.controller_hostname,
    is_controller = true
    is_compute    = !var.options.cfg.cluster.enable_cluster || var.options.cfg.cluster.allow_vms_on_controller
    cfg = merge(
      var.options.cfg,
      { sas_token = data.azurerm_storage_account_sas.cml.sas }
    )
    }
  )

  cml_config_compute = [for compute_hostname in local.compute_hostnames : templatefile("${path.module}/../data/virl2-base-config.yml", {
    hostname      = compute_hostname,
    is_controller = false,
    is_compute    = true,
    cfg = merge(
      var.options.cfg,
      { sas_token = data.azurerm_storage_account_sas.cml.sas }
    )
    }
  )]

  # Ensure there's no tabs in the template file! Also ensure that the list of
  # reference platforms has no single quotes in the file names or keys (should
  # be reasonable, but you never know...)
  cloud_config = templatefile("${path.module}/../data/cloud-config.txt", {
    vars          = local.vars
    cml_config    = local.cml_config_controller
    cfg           = var.options.cfg
    cml           = var.options.cml
    common        = var.options.common
    copyfile      = var.options.copyfile
    del           = var.options.del
    interface_fix = var.options.interface_fix
    extras        = var.options.extras
    hostname      = var.options.cfg.common.controller_hostname
    path          = path.module
  })

  cloud_config_compute = [for i in range(0, local.num_computes) : templatefile("${path.module}/../data/cloud-config.txt", {
    vars          = local.vars
    cml_config    = local.cml_config_compute[i]
    cfg           = var.options.cfg
    cml           = var.options.cml
    common        = var.options.common
    copyfile      = var.options.copyfile
    del           = var.options.del
    interface_fix = var.options.interface_fix
    extras        = var.options.extras
    hostname      = local.compute_hostnames[i]
    path          = path.module
  })]
}

# this references an existing resource group
data "azurerm_resource_group" "cml" {
  name = var.options.cfg.azure.resource_group
}

# this references an existing storage account within the resource group
data "azurerm_storage_account" "cml" {
  name                = var.options.cfg.azure.storage_account
  resource_group_name = data.azurerm_resource_group.cml.name
}

data "azurerm_storage_account_sas" "cml" {
  connection_string = data.azurerm_storage_account.cml.primary_connection_string
  https_only        = true
  signed_version    = "2022-11-02"

  resource_types {
    service   = true
    container = true
    object    = true
  }

  services {
    blob  = true
    queue = false
    table = false
    file  = false
  }

  start  = timestamp()
  expiry = timeadd(timestamp(), "1h")

  permissions {
    read    = true
    write   = false
    delete  = false
    list    = true
    add     = false
    create  = false
    update  = false
    process = false
    tag     = false
    filter  = false
  }
}

# ============================================================
# Security groups
# ============================================================

resource "azurerm_network_security_group" "cml" {
  name                = "cml-sg-${var.options.rand_id}"
  location            = data.azurerm_resource_group.cml.location
  resource_group_name = data.azurerm_resource_group.cml.name
}

resource "azurerm_network_security_rule" "cml_std" {
  name                        = "cml-std-in"
  priority                    = 100
  direction                   = "Inbound"
  access                      = "Allow"
  protocol                    = "Tcp"
  source_port_range           = "*"
  destination_port_ranges     = [22, 80, 443, 1122, 9090]
  source_address_prefix       = "*"
  destination_address_prefix  = "*"
  resource_group_name         = data.azurerm_resource_group.cml.name
  network_security_group_name = azurerm_network_security_group.cml.name
}

resource "azurerm_network_security_rule" "cml_patty_tcp" {
  count                       = var.options.cfg.common.enable_patty ? 1 : 0
  name                        = "patty-tcp-in"
  priority                    = 200
  direction                   = "Inbound"
  access                      = "Allow"
  protocol                    = "Tcp"
  source_port_range           = "*"
  destination_port_range      = "2000-7999"
  source_address_prefix       = "*"
  destination_address_prefix  = "*"
  resource_group_name         = data.azurerm_resource_group.cml.name
  network_security_group_name = azurerm_network_security_group.cml.name
}

resource "azurerm_network_security_rule" "cml_patty_udp" {
  count                       = var.options.cfg.common.enable_patty ? 1 : 0
  name                        = "patty-udp-in"
  priority                    = 300
  direction                   = "Inbound"
  access                      = "Allow"
  protocol                    = "Udp"
  source_port_range           = "*"
  destination_port_range      = "2000-7999"
  source_address_prefix       = "*"
  destination_address_prefix  = "*"
  resource_group_name         = data.azurerm_resource_group.cml.name
  network_security_group_name = azurerm_network_security_group.cml.name
}

# Separate NSG for the cluster subnet — permit all intra-VNet traffic so CML
# nodes can reach each other on the cluster interface (eth1) without restriction.
resource "azurerm_network_security_group" "cml_cluster" {
  count               = var.options.cfg.cluster.enable_cluster ? 1 : 0
  name                = "cml-cluster-sg-${var.options.rand_id}"
  location            = data.azurerm_resource_group.cml.location
  resource_group_name = data.azurerm_resource_group.cml.name
}

resource "azurerm_network_security_rule" "cml_cluster_inbound" {
  count                       = var.options.cfg.cluster.enable_cluster ? 1 : 0
  name                        = "cluster-inbound"
  priority                    = 100
  direction                   = "Inbound"
  access                      = "Allow"
  protocol                    = "*"
  source_port_range           = "*"
  destination_port_range      = "*"
  source_address_prefix       = "10.0.0.0/16"
  destination_address_prefix  = "*"
  resource_group_name         = data.azurerm_resource_group.cml.name
  network_security_group_name = azurerm_network_security_group.cml_cluster[0].name
}

# ============================================================
# Virtual network and subnets
# ============================================================

resource "azurerm_virtual_network" "cml" {
  name                = "cml-network-${var.options.rand_id}"
  address_space       = ["10.0.0.0/16"]
  location            = data.azurerm_resource_group.cml.location
  resource_group_name = data.azurerm_resource_group.cml.name
}

# Controller subnet — public-facing, holds the controller's primary NIC (eth0)
resource "azurerm_subnet" "cml" {
  name                 = "internal"
  resource_group_name  = data.azurerm_resource_group.cml.name
  virtual_network_name = azurerm_virtual_network.cml.name
  address_prefixes     = ["10.0.2.0/24"]
}

# Private subnet for compute nodes — no public IPs, outbound via NAT gateway
resource "azurerm_subnet" "cml_compute" {
  count                = local.num_computes > 0 ? 1 : 0
  name                 = "cml-compute-${var.options.rand_id}"
  resource_group_name  = data.azurerm_resource_group.cml.name
  virtual_network_name = azurerm_virtual_network.cml.name
  address_prefixes     = ["10.0.3.0/24"]
}

# Dedicated subnet for cluster inter-node communication (eth1 on all nodes)
resource "azurerm_subnet" "cml_cluster" {
  count                = var.options.cfg.cluster.enable_cluster ? 1 : 0
  name                 = "cml-cluster-${var.options.rand_id}"
  resource_group_name  = data.azurerm_resource_group.cml.name
  virtual_network_name = azurerm_virtual_network.cml.name
  address_prefixes     = ["10.0.4.0/24"]
}

resource "azurerm_subnet_network_security_group_association" "cml_cluster" {
  count                     = var.options.cfg.cluster.enable_cluster ? 1 : 0
  subnet_id                 = azurerm_subnet.cml_cluster[0].id
  network_security_group_id = azurerm_network_security_group.cml_cluster[0].id
}

# ============================================================
# NAT gateway — gives compute nodes outbound internet access
# without requiring individual public IPs
# ============================================================

resource "azurerm_public_ip" "cml_nat" {
  count               = local.num_computes > 0 ? 1 : 0
  name                = "cml-nat-ip-${var.options.rand_id}"
  resource_group_name = data.azurerm_resource_group.cml.name
  location            = data.azurerm_resource_group.cml.location
  allocation_method   = "Static"
  sku                 = "Standard"
}

resource "azurerm_nat_gateway" "cml_compute" {
  count               = local.num_computes > 0 ? 1 : 0
  name                = "cml-nat-gw-${var.options.rand_id}"
  resource_group_name = data.azurerm_resource_group.cml.name
  location            = data.azurerm_resource_group.cml.location
  sku_name            = "Standard"
}

resource "azurerm_nat_gateway_public_ip_association" "cml_compute" {
  count                = local.num_computes > 0 ? 1 : 0
  nat_gateway_id       = azurerm_nat_gateway.cml_compute[0].id
  public_ip_address_id = azurerm_public_ip.cml_nat[0].id
}

resource "azurerm_subnet_nat_gateway_association" "cml_compute" {
  count          = local.num_computes > 0 ? 1 : 0
  subnet_id      = azurerm_subnet.cml_compute[0].id
  nat_gateway_id = azurerm_nat_gateway.cml_compute[0].id
}

# ============================================================
# Public IP for the controller
# ============================================================

resource "azurerm_public_ip" "cml" {
  name                = "cml-pub-ip-${var.options.rand_id}"
  resource_group_name = data.azurerm_resource_group.cml.name
  location            = data.azurerm_resource_group.cml.location
  allocation_method   = "Dynamic"
}

# ============================================================
# Network interfaces — controller
# ============================================================

# eth0: internet-facing NIC on the controller
resource "azurerm_network_interface" "cml" {
  name                = "cml-nic-${var.options.rand_id}"
  location            = data.azurerm_resource_group.cml.location
  resource_group_name = data.azurerm_resource_group.cml.name

  ip_configuration {
    name                          = "internal"
    subnet_id                     = azurerm_subnet.cml.id
    private_ip_address_allocation = "Dynamic"
    public_ip_address_id          = azurerm_public_ip.cml.id
  }
}

resource "azurerm_network_interface_security_group_association" "cml" {
  network_interface_id      = azurerm_network_interface.cml.id
  network_security_group_id = azurerm_network_security_group.cml.id
}

# eth1: cluster NIC on the controller — only created when clustering is enabled.
# interface_fix.py assigns the second NIC (higher route-metric) as cluster_interface.
resource "azurerm_network_interface" "cml_controller_cluster" {
  count               = var.options.cfg.cluster.enable_cluster ? 1 : 0
  name                = "cml-controller-cluster-nic-${var.options.rand_id}"
  location            = data.azurerm_resource_group.cml.location
  resource_group_name = data.azurerm_resource_group.cml.name

  ip_configuration {
    name                          = "cluster"
    subnet_id                     = azurerm_subnet.cml_cluster[0].id
    private_ip_address_allocation = "Dynamic"
  }
}

# ============================================================
# Network interfaces — compute nodes
# ============================================================

# eth0: private NIC — outbound via the NAT gateway, no public IP
resource "azurerm_network_interface" "cml_compute" {
  count               = local.num_computes
  name                = "cml-compute-${count.index + 1}-nic-${var.options.rand_id}"
  location            = data.azurerm_resource_group.cml.location
  resource_group_name = data.azurerm_resource_group.cml.name

  ip_configuration {
    name                          = "internal"
    subnet_id                     = azurerm_subnet.cml_compute[0].id
    private_ip_address_allocation = "Dynamic"
  }
}

resource "azurerm_network_interface_security_group_association" "cml_compute" {
  count                     = local.num_computes
  network_interface_id      = azurerm_network_interface.cml_compute[count.index].id
  network_security_group_id = azurerm_network_security_group.cml.id
}

# eth1: cluster NIC — same cluster subnet as the controller
resource "azurerm_network_interface" "cml_compute_cluster" {
  count               = local.num_computes
  name                = "cml-compute-${count.index + 1}-cluster-nic-${var.options.rand_id}"
  location            = data.azurerm_resource_group.cml.location
  resource_group_name = data.azurerm_resource_group.cml.name

  ip_configuration {
    name                          = "cluster"
    subnet_id                     = azurerm_subnet.cml_cluster[0].id
    private_ip_address_allocation = "Dynamic"
  }
}

# ============================================================
# Virtual machines
# ============================================================

resource "azurerm_linux_virtual_machine" "cml" {
  name                = var.options.cfg.common.controller_hostname
  resource_group_name = data.azurerm_resource_group.cml.name
  location            = data.azurerm_resource_group.cml.location

  # https://learn.microsoft.com/en-us/azure/virtual-machines/ddv4-ddsv4-series
  # (Ddv4 series supports nested virtualisation required by CML)
  size = var.options.cfg.azure.size

  # uncomment this block for diagnostics and serial console access to the VM
  # boot_diagnostics {
  # }

  admin_username = "ubuntu"

  # The first NIC in this list is the primary. When clustering is enabled the
  # cluster NIC (eth1) is appended so interface_fix.py can identify it by its
  # higher route-metric and set it as cluster_interface in virl2-base-config.yml.
  network_interface_ids = var.options.cfg.cluster.enable_cluster ? [
    azurerm_network_interface.cml.id,
    azurerm_network_interface.cml_controller_cluster[0].id,
  ] : [
    azurerm_network_interface.cml.id,
  ]

  admin_ssh_key {
    username   = "ubuntu"
    public_key = data.azurerm_ssh_public_key.cml.public_key
  }

  os_disk {
    caching              = "ReadWrite"
    storage_account_type = "Standard_LRS"
    disk_size_gb         = var.options.cfg.common.disk_size
  }

  # https://canonical-azure.readthedocs-hosted.com/en/latest/azure-explanation/daily-vs-release-images/
  source_image_reference {
    publisher = "Canonical"
    offer     = "0001-com-ubuntu-server-focal"
    sku       = "20_04-lts"
    version   = "latest"
  }

  custom_data = data.cloudinit_config.azure_ud.rendered
}

resource "azurerm_linux_virtual_machine" "cml_compute" {
  count               = local.num_computes
  name                = local.compute_hostnames[count.index]
  resource_group_name = data.azurerm_resource_group.cml.name
  location            = data.azurerm_resource_group.cml.location

  size = var.options.cfg.azure.size_compute

  admin_username = "ubuntu"

  # eth0 (primary, NAT outbound) must be listed first so the controller's
  # public IP NIC remains the primary on the controller; eth1 becomes the
  # cluster interface picked up by interface_fix.py.
  network_interface_ids = [
    azurerm_network_interface.cml_compute[count.index].id,
    azurerm_network_interface.cml_compute_cluster[count.index].id,
  ]

  admin_ssh_key {
    username   = "ubuntu"
    public_key = data.azurerm_ssh_public_key.cml.public_key
  }

  os_disk {
    caching              = "ReadWrite"
    storage_account_type = "Standard_LRS"
    disk_size_gb         = var.options.cfg.cluster.compute_disk_size
  }

  source_image_reference {
    publisher = "Canonical"
    offer     = "0001-com-ubuntu-server-focal"
    sku       = "20_04-lts"
    version   = "latest"
  }

  # Computes must start after the controller so CML cluster join succeeds
  depends_on = [azurerm_linux_virtual_machine.cml]

  custom_data = data.cloudinit_config.azure_ud_compute[count.index].rendered
}

# ============================================================
# SSH key and cloud-init data sources
# ============================================================

data "azurerm_ssh_public_key" "cml" {
  name                = var.options.cfg.common.key_name
  resource_group_name = data.azurerm_resource_group.cml.name
}

data "cloudinit_config" "azure_ud" {
  gzip          = true
  base64_encode = true # always true if gzip is true

  part {
    filename     = "cloud-config.yaml"
    content_type = "text/cloud-config"

    content = local.cloud_config
  }
}

data "cloudinit_config" "azure_ud_compute" {
  gzip          = true
  base64_encode = true # always true if gzip is true
  count         = local.num_computes

  part {
    filename     = "cloud-config.yaml"
    content_type = "text/cloud-config"

    content = local.cloud_config_compute[count.index]
  }
}
