terraform {
  required_version = ">= 1.5.0"

  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "= 5.100.0"
    }
    helm = {
      source  = "hashicorp/helm"
      version = "= 2.17.0"
    }
    kubernetes = {
      source  = "hashicorp/kubernetes"
      version = "= 2.38.0"
    }
  }
}

variable "cluster_name" { type = string }
variable "region" { type = string }
variable "eks_version" { type = string }
variable "trino_chart_version" { type = string }
variable "trino_version" { type = string }
variable "worker_count" {
  type = number
  validation {
    condition     = var.worker_count >= 1 && var.worker_count <= 100
    error_message = "worker_count must be between 1 and 100."
  }
}
variable "worker_cpu" { type = string }
variable "worker_memory" { type = string }
variable "coordinator_cpu" { type = string }
variable "coordinator_memory" { type = string }
variable "instance_type" { type = string }
variable "aws_s3_bucket" {
  type = string
  validation {
    condition     = can(regex("^[a-z0-9][a-z0-9.-]{1,61}[a-z0-9]$", var.aws_s3_bucket))
    error_message = "aws_s3_bucket must be the name of an existing S3 bucket."
  }
}
variable "allowed_cidrs" {
  type = list(string)
  validation {
    condition     = length(var.allowed_cidrs) > 0 && !contains(var.allowed_cidrs, "0.0.0.0/0")
    error_message = "Set at least one restricted trusted IPv4 CIDR; public access from 0.0.0.0/0 is disabled."
  }
}

provider "aws" {
  region = var.region
}

data "aws_caller_identity" "current" {}
data "aws_s3_bucket" "warehouse" {
  bucket = var.aws_s3_bucket
}

data "aws_availability_zones" "available" {
  state = "available"
}

resource "aws_vpc" "cluster" {
  cidr_block           = "10.20.0.0/16"
  enable_dns_hostnames = true
  enable_dns_support   = true
  tags = {
    Name = "${var.cluster_name}-vpc"
  }
}

resource "aws_internet_gateway" "cluster" {
  vpc_id = aws_vpc.cluster.id
  tags   = { Name = "${var.cluster_name}-igw" }
}

resource "aws_route_table" "public" {
  vpc_id = aws_vpc.cluster.id
  route {
    cidr_block = "0.0.0.0/0"
    gateway_id = aws_internet_gateway.cluster.id
  }
  tags = { Name = "${var.cluster_name}-public" }
}

resource "aws_subnet" "public" {
  count                   = 2
  vpc_id                  = aws_vpc.cluster.id
  cidr_block              = cidrsubnet(aws_vpc.cluster.cidr_block, 8, count.index + 1)
  availability_zone       = data.aws_availability_zones.available.names[count.index]
  map_public_ip_on_launch = true
  tags = {
    Name                                            = "${var.cluster_name}-public-${count.index + 1}"
    "kubernetes.io/cluster/${var.cluster_name}"     = "shared"
    "kubernetes.io/role/elb"                       = "1"
  }
}

resource "aws_route_table_association" "public" {
  count          = 2
  subnet_id      = aws_subnet.public[count.index].id
  route_table_id = aws_route_table.public.id
}

resource "aws_iam_role" "eks_cluster" {
  name = "${local.resource_prefix}-eks-control-plane"
  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect = "Allow"
      Principal = { Service = "eks.amazonaws.com" }
      Action = "sts:AssumeRole"
    }]
  })
}

resource "aws_iam_role_policy_attachment" "eks_cluster" {
  role       = aws_iam_role.eks_cluster.name
  policy_arn = "arn:aws:iam::aws:policy/AmazonEKSClusterPolicy"
}

resource "aws_iam_role" "eks_nodes" {
  name = "${local.resource_prefix}-eks-nodes"
  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect = "Allow"
      Principal = { Service = "ec2.amazonaws.com" }
      Action = "sts:AssumeRole"
    }]
  })
}

resource "aws_iam_role_policy_attachment" "eks_nodes" {
  for_each = toset([
    "arn:aws:iam::aws:policy/AmazonEKSWorkerNodePolicy",
    "arn:aws:iam::aws:policy/AmazonEC2ContainerRegistryReadOnly",
    "arn:aws:iam::aws:policy/AmazonEKS_CNI_Policy",
  ])
  role       = aws_iam_role.eks_nodes.name
  policy_arn = each.value
}

resource "aws_iam_role" "trino_data_access" {
  name = "${local.resource_prefix}-trino-data"
  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect = "Allow"
      Principal = { Service = "pods.eks.amazonaws.com" }
      Action = ["sts:AssumeRole", "sts:TagSession"]
    }]
  })
}

resource "aws_iam_role_policy" "trino_data_access" {
  name = "${local.resource_prefix}-trino-data"
  role = aws_iam_role.trino_data_access.id
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Effect = "Allow"
        Action = [
          "glue:BatchCreatePartition", "glue:BatchDeletePartition", "glue:BatchGetPartition",
          "glue:CreateDatabase", "glue:CreatePartition", "glue:CreateTable", "glue:DeleteDatabase",
          "glue:DeletePartition", "glue:DeleteTable", "glue:GetDatabase", "glue:GetDatabases",
          "glue:GetPartition", "glue:GetPartitions", "glue:GetTable", "glue:GetTables",
          "glue:UpdateDatabase", "glue:UpdatePartition", "glue:UpdateTable"
        ]
        Resource = [
          "arn:aws:glue:${var.region}:${data.aws_caller_identity.current.account_id}:catalog",
          "arn:aws:glue:${var.region}:${data.aws_caller_identity.current.account_id}:database/*",
          "arn:aws:glue:${var.region}:${data.aws_caller_identity.current.account_id}:table/*/*"
        ]
      },
      {
        Effect = "Allow"
        Action = ["s3:GetBucketLocation", "s3:ListBucket", "s3:ListBucketMultipartUploads"]
        Resource = [data.aws_s3_bucket.warehouse.arn]
      },
      {
        Effect = "Allow"
        Action = [
          "s3:AbortMultipartUpload", "s3:DeleteObject", "s3:GetObject", "s3:ListMultipartUploadParts",
          "s3:PutObject"
        ]
        Resource = ["${data.aws_s3_bucket.warehouse.arn}/*"]
      }
    ]
  })
  lifecycle {
    precondition {
      condition     = data.aws_s3_bucket.warehouse.region == var.region
      error_message = "The configured S3 bucket must exist in the selected AWS region."
    }
  }
}

resource "aws_eks_cluster" "cluster" {
  name     = var.cluster_name
  role_arn = aws_iam_role.eks_cluster.arn
  version  = var.eks_version

  vpc_config {
    subnet_ids              = aws_subnet.public[*].id
    endpoint_private_access = true
    endpoint_public_access  = true
    public_access_cidrs     = var.allowed_cidrs
  }

  depends_on = [
    aws_iam_role_policy_attachment.eks_cluster,
    aws_route_table_association.public,
  ]
}

resource "aws_eks_node_group" "trino" {
  cluster_name    = aws_eks_cluster.cluster.name
  node_group_name = "${local.resource_prefix}-nodes"
  node_role_arn   = aws_iam_role.eks_nodes.arn
  subnet_ids      = aws_subnet.public[*].id
  instance_types  = [var.instance_type]

  scaling_config {
    # One additional node is reserved for the coordinator pod.
    desired_size = var.worker_count + 1
    min_size     = 1
    max_size     = var.worker_count + 2
  }

  depends_on = [aws_iam_role_policy_attachment.eks_nodes]
}

resource "aws_eks_addon" "pod_identity" {
  cluster_name = aws_eks_cluster.cluster.name
  addon_name   = "eks-pod-identity-agent"
}

resource "aws_eks_pod_identity_association" "trino" {
  cluster_name    = aws_eks_cluster.cluster.name
  namespace       = "default"
  service_account = "default"
  role_arn        = aws_iam_role.trino_data_access.arn

  depends_on = [aws_eks_addon.pod_identity]
}

data "aws_eks_cluster" "cluster" {
  name       = aws_eks_cluster.cluster.name
  depends_on = [aws_eks_cluster.cluster]
}

data "aws_eks_cluster_auth" "cluster" {
  name       = aws_eks_cluster.cluster.name
  depends_on = [aws_eks_cluster.cluster]
}

provider "kubernetes" {
  host                   = data.aws_eks_cluster.cluster.endpoint
  cluster_ca_certificate = base64decode(data.aws_eks_cluster.cluster.certificate_authority[0].data)
  token                  = data.aws_eks_cluster_auth.cluster.token
}

provider "helm" {
  kubernetes {
    host                   = data.aws_eks_cluster.cluster.endpoint
    cluster_ca_certificate = base64decode(data.aws_eks_cluster.cluster.certificate_authority[0].data)
    token                  = data.aws_eks_cluster_auth.cluster.token
  }
}

resource "helm_release" "trino" {
  name       = "trino"
  repository = "https://trinodb.github.io/charts"
  chart      = "trino"
  version    = var.trino_chart_version
  namespace  = "default"
  wait       = true
  timeout    = 1200

  values = [yamlencode({
    image = { tag = var.trino_version }
    server = { workers = var.worker_count }
    catalogs = {
      hive = local.hive_catalog_properties
    }
    coordinator = {
      resources = {
        requests = { cpu = var.coordinator_cpu, memory = var.coordinator_memory }
      }
    }
    worker = {
      resources = {
        requests = { cpu = var.worker_cpu, memory = var.worker_memory }
      }
    }
    service = {
      coordinator = {
        type                    = "LoadBalancer"
        loadBalancerSourceRanges = var.allowed_cidrs
      }
    }
  })]

  depends_on = [aws_eks_node_group.trino, aws_eks_pod_identity_association.trino,
    aws_iam_role_policy.trino_data_access]
}

locals {
  resource_prefix = substr(var.cluster_name, 0, 28)
  trino_major = tonumber(split(".", var.trino_version)[0])
  hive_catalog_properties = local.trino_major >= 481 ? join("\n", [
    "connector.name=hive",
    "hive.metastore=glue",
    "hive.non-managed-table-writes-enabled=true",
    "hive.metastore.glue.region=${var.region}",
    "hive.metastore.glue.default-warehouse-dir=s3://${var.aws_s3_bucket}/warehouse/",
    "fs.s3.enabled=true",
    "s3.region=${var.region}",
  ]) : join("\n", [
    "connector.name=hive",
    "hive.metastore=glue",
    "hive.non-managed-table-writes-enabled=true",
    "hive.metastore.glue.region=${var.region}",
    "hive.metastore.glue.default-warehouse-dir=s3://${var.aws_s3_bucket}/warehouse/",
    "fs.native-s3.enabled=true",
    "s3.region=${var.region}",
  ])
}

data "kubernetes_service" "trino" {
  metadata {
    name      = "trino"
    namespace = "default"
  }
  depends_on = [helm_release.trino]
}

output "endpoint" {
  value = try(data.kubernetes_service.trino.status[0].load_balancer[0].ingress[0].hostname,
    data.kubernetes_service.trino.status[0].load_balancer[0].ingress[0].ip, "")
}

output "eks_cluster_name" {
  value = aws_eks_cluster.cluster.name
}
