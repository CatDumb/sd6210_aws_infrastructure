terraform {
  required_version = ">= 1.5"
  required_providers {
    aws = { source = "hashicorp/aws", version = "~> 6.0" }
  }
  # shortcut: local state file, move to an S3 backend if more than one person runs this
}

provider "aws" {
  region              = var.region
  allowed_account_ids = ["726510511705"] # personal account only; refuses to run against the work account
  default_tags { tags = { Project = var.name } }
}

data "aws_availability_zones" "available" { state = "available" }

# ---------- VPC ----------
module "vpc" {
  source  = "terraform-aws-modules/vpc/aws"
  version = "~> 6.0"

  name            = var.name
  cidr            = "10.0.0.0/16"
  azs             = slice(data.aws_availability_zones.available.names, 0, 2)
  public_subnets  = ["10.0.1.0/24", "10.0.2.0/24"]
  private_subnets = ["10.0.11.0/24", "10.0.12.0/24"]

  enable_nat_gateway = true
  single_nat_gateway = true # one NAT instead of one per AZ: cheaper, fine for an assignment

  # let EKS place public LoadBalancers in public subnets
  public_subnet_tags  = { "kubernetes.io/role/elb" = 1 }
  private_subnet_tags = { "kubernetes.io/role/internal-elb" = 1 }
}

# ---------- ECR ----------
resource "aws_ecr_repository" "app" {
  for_each             = toset(["frontend", "backend"])
  name                 = each.key
  image_tag_mutability = "MUTABLE"
  force_delete         = true # so terraform destroy works with images still inside
  image_scanning_configuration { scan_on_push = true }
}

# ---------- EKS ----------
module "eks" {
  source  = "terraform-aws-modules/eks/aws"
  version = "~> 21.0"

  name                   = var.name
  kubernetes_version     = var.kubernetes_version
  vpc_id                 = module.vpc.vpc_id
  subnet_ids             = module.vpc.private_subnets
  endpoint_public_access = true

  enable_cluster_creator_admin_permissions = true

  addons = {
    vpc-cni            = { before_compute = true }
    kube-proxy         = {}
    coredns            = {}
    aws-ebs-csi-driver = {} # needed for Mongo/Prometheus PersistentVolumes
  }

  eks_managed_node_groups = {
    default = {
      instance_types = [var.node_instance_type]
      min_size       = 1
      max_size       = 3
      desired_size   = 3 # t3.medium fits ~17 pods; 3 nodes leave room for app + monitoring + Argo CD
      iam_role_additional_policies = {
        # EBS CSI driver uses the node role
        ebs = "arn:aws:iam::aws:policy/service-role/AmazonEBSCSIDriverPolicy"
      }
      metadata_options = {
        http_endpoint               = "enabled"
        http_tokens                 = "required"
        http_put_response_hop_limit = 2
      }
    }
  }

  # Jenkins EC2 role may run kubectl against the cluster (Part 1 deploy stage)
  access_entries = {
    jenkins = {
      principal_arn = aws_iam_role.jenkins.arn
      policy_associations = {
        admin = {
          policy_arn   = "arn:aws:eks::aws:cluster-access-policy/AmazonEKSClusterAdminPolicy"
          access_scope = { type = "cluster" }
        }
      }
    }
  }
}

# ---------- Jenkins EC2 ----------
data "aws_ami" "ubuntu" {
  most_recent = true
  owners      = ["099720109477"] # Canonical
  filter {
    name   = "name"
    values = ["ubuntu/images/hvm-ssd-gp3/ubuntu-noble-24.04-amd64-server-*"]
  }
}

resource "aws_iam_role" "jenkins" {
  name = "${var.name}-jenkins"
  assume_role_policy = jsonencode({
    Version   = "2012-10-17"
    Statement = [{ Effect = "Allow", Action = "sts:AssumeRole", Principal = { Service = "ec2.amazonaws.com" } }]
  })
}

resource "aws_iam_role_policy_attachment" "jenkins_ecr" {
  role       = aws_iam_role.jenkins.name
  policy_arn = "arn:aws:iam::aws:policy/AmazonEC2ContainerRegistryPowerUser"
}

resource "aws_iam_role_policy" "jenkins_eks" {
  name = "eks-describe"
  role = aws_iam_role.jenkins.id
  policy = jsonencode({
    Version   = "2012-10-17"
    Statement = [{ Effect = "Allow", Action = "eks:DescribeCluster", Resource = module.eks.cluster_arn }]
  })
}

resource "aws_iam_instance_profile" "jenkins" {
  name = "${var.name}-jenkins"
  role = aws_iam_role.jenkins.name
}

resource "aws_key_pair" "jenkins" {
  key_name   = "${var.name}-jenkins"
  public_key = file(pathexpand(var.ssh_public_key_path))
}

resource "aws_security_group" "jenkins" {
  name   = "${var.name}-jenkins"
  vpc_id = module.vpc.vpc_id

  ingress {
    description = "SSH from your IP only"
    from_port   = 22
    to_port     = 22
    protocol    = "tcp"
    cidr_blocks = [var.ssh_cidr]
  }
  ingress {
    description = "Jenkins UI + GitHub webhook"
    from_port   = 8080
    to_port     = 8080
    protocol    = "tcp"
    cidr_blocks = ["0.0.0.0/0"]
  }
  egress {
    from_port   = 0
    to_port     = 0
    protocol    = "-1"
    cidr_blocks = ["0.0.0.0/0"]
  }
}

# Jenkins reaches the EKS private endpoint, so the cluster must accept 443 from it
resource "aws_vpc_security_group_ingress_rule" "eks_from_jenkins" {
  description                  = "Jenkins kubectl to EKS API"
  security_group_id            = module.eks.cluster_security_group_id
  referenced_security_group_id = aws_security_group.jenkins.id
  ip_protocol                  = "tcp"
  from_port                    = 443
  to_port                      = 443
}

resource "aws_instance" "jenkins" {
  ami                    = data.aws_ami.ubuntu.id
  instance_type          = var.jenkins_instance_type
  subnet_id              = module.vpc.public_subnets[0]
  vpc_security_group_ids = [aws_security_group.jenkins.id]
  iam_instance_profile   = aws_iam_instance_profile.jenkins.name
  key_name               = aws_key_pair.jenkins.key_name
  user_data              = file("${path.module}/../scripts/install_jenkins_docker.sh")

  associate_public_ip_address = true
  root_block_device {
    volume_size = 30 # Docker images of the app need room
    volume_type = "gp3"
  }
  tags = { Name = "${var.name}-jenkins" }

  # user_data runs only on first boot; updating it would stop the instance and change its public IP
  lifecycle { ignore_changes = [user_data] }
}
