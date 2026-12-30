terraform {
  required_version = ">= 1.5.0"
  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "= 5.100.0"
    }
  }
}

variable "cluster_name" { type = string }
variable "region" { type = string }
variable "trino_version" { type = string }
variable "instance_type" { type = string }
variable "aws_s3_bucket" {
  type = string
  validation {
    condition     = can(regex("^[a-z0-9][a-z0-9.-]{1,61}[a-z0-9]$", var.aws_s3_bucket))
    error_message = "aws_s3_bucket must be a valid S3 bucket name."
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
data "aws_availability_zones" "available" {
  state = "available"
}
data "aws_s3_bucket" "warehouse" {
  bucket = var.aws_s3_bucket
}
data "aws_ami" "amazon_linux" {
  most_recent = true
  owners      = ["137112412989"]

  filter {
    name   = "name"
    values = ["al2023-ami-2023.*-x86_64"]
  }
  filter {
    name   = "architecture"
    values = ["x86_64"]
  }
  filter {
    name   = "virtualization-type"
    values = ["hvm"]
  }
  filter {
    name   = "root-device-type"
    values = ["ebs"]
  }
}

locals {
  resource_prefix = substr(var.cluster_name, 0, 28)
  hive_catalog = base64encode(templatefile("${path.module}/templates/hive.properties.tftpl", {
    region = var.region
    bucket = var.aws_s3_bucket
  }))
  iceberg_catalog = base64encode(templatefile("${path.module}/templates/iceberg.properties.tftpl", {
    region = var.region
    bucket = var.aws_s3_bucket
  }))
  tpch_catalog = base64encode(file("${path.module}/templates/tpch.properties"))
}

resource "aws_vpc" "trino" {
  cidr_block           = "10.20.0.0/16"
  enable_dns_hostnames = true
  enable_dns_support   = true
  tags                 = { Name = "${var.cluster_name}-vpc" }
}

resource "aws_internet_gateway" "trino" {
  vpc_id = aws_vpc.trino.id
  tags   = { Name = "${var.cluster_name}-igw" }
}

resource "aws_subnet" "trino" {
  vpc_id                  = aws_vpc.trino.id
  cidr_block              = "10.20.1.0/24"
  availability_zone       = data.aws_availability_zones.available.names[0]
  map_public_ip_on_launch = true
  tags                    = { Name = "${var.cluster_name}-public" }
}

resource "aws_route_table" "public" {
  vpc_id = aws_vpc.trino.id
  route {
    cidr_block = "0.0.0.0/0"
    gateway_id = aws_internet_gateway.trino.id
  }
  tags = { Name = "${var.cluster_name}-public" }
}

resource "aws_route_table_association" "public" {
  subnet_id      = aws_subnet.trino.id
  route_table_id = aws_route_table.public.id
}

resource "aws_security_group" "trino" {
  name        = "${local.resource_prefix}-trino"
  description = "Restrict Trino HTTP access to configured trusted CIDRs"
  vpc_id      = aws_vpc.trino.id

  dynamic "ingress" {
    for_each = var.allowed_cidrs
    content {
      description = "Trino HTTP from ${ingress.value}"
      from_port   = 8080
      to_port     = 8080
      protocol    = "tcp"
      cidr_blocks = [ingress.value]
    }
  }

  egress {
    from_port   = 0
    to_port     = 0
    protocol    = "-1"
    cidr_blocks = ["0.0.0.0/0"]
  }

  tags = { Name = "${var.cluster_name}-trino" }
}

resource "aws_iam_role" "trino_ec2" {
  name = "${local.resource_prefix}-trino-ec2"
  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Principal = { Service = "ec2.amazonaws.com" }
      Action    = "sts:AssumeRole"
    }]
  })
}

resource "aws_iam_role_policy_attachment" "ssm" {
  role       = aws_iam_role.trino_ec2.name
  policy_arn = "arn:aws:iam::aws:policy/AmazonSSMManagedInstanceCore"
}

resource "aws_iam_role_policy" "trino_data_access" {
  name = "${local.resource_prefix}-trino-data"
  role = aws_iam_role.trino_ec2.id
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
        Effect   = "Allow"
        Action   = ["s3:GetBucketLocation", "s3:ListBucket", "s3:ListBucketMultipartUploads"]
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

resource "aws_iam_instance_profile" "trino" {
  name = "${local.resource_prefix}-trino"
  role = aws_iam_role.trino_ec2.name
}

resource "aws_instance" "trino" {
  ami                         = data.aws_ami.amazon_linux.id
  instance_type               = var.instance_type
  subnet_id                   = aws_subnet.trino.id
  vpc_security_group_ids      = [aws_security_group.trino.id]
  iam_instance_profile        = aws_iam_instance_profile.trino.name
  associate_public_ip_address = true
  user_data = templatefile("${path.module}/templates/bootstrap.sh.tftpl", {
    trino_version   = var.trino_version
    hive_catalog    = local.hive_catalog
    iceberg_catalog = local.iceberg_catalog
    tpch_catalog    = local.tpch_catalog
  })
  user_data_replace_on_change = true

  metadata_options {
    http_endpoint               = "enabled"
    http_tokens                 = "required"
    http_put_response_hop_limit = 2
  }

  root_block_device {
    volume_type           = "gp3"
    volume_size           = 30
    encrypted             = true
    delete_on_termination = true
  }

  depends_on = [
    aws_iam_role_policy_attachment.ssm,
    aws_iam_role_policy.trino_data_access,
    aws_route_table_association.public,
  ]

  tags = { Name = "${var.cluster_name}-trino" }
}

output "endpoint" {
  value = "http://${aws_instance.trino.public_dns}:8080"
}

output "instance_id" {
  value = aws_instance.trino.id
}
