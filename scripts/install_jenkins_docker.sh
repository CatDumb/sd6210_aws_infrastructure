#!/bin/bash
# Runs once as EC2 user_data (root) on Ubuntu 24.04. Log: /var/log/cloud-init-output.log
set -euxo pipefail

apt-get update
apt-get install -y ca-certificates curl gnupg unzip fontconfig openjdk-21-jre

# Docker
install -m 0755 -d /etc/apt/keyrings
curl -fsSL https://download.docker.com/linux/ubuntu/gpg -o /etc/apt/keyrings/docker.asc
echo "deb [arch=amd64 signed-by=/etc/apt/keyrings/docker.asc] https://download.docker.com/linux/ubuntu $(. /etc/os-release && echo "$VERSION_CODENAME") stable" > /etc/apt/sources.list.d/docker.list

# Jenkins LTS
curl -fsSL https://pkg.jenkins.io/debian-stable/jenkins.io-2023.key -o /etc/apt/keyrings/jenkins.asc
echo "deb [signed-by=/etc/apt/keyrings/jenkins.asc] https://pkg.jenkins.io/debian-stable binary/" > /etc/apt/sources.list.d/jenkins.list

apt-get update
apt-get install -y docker-ce docker-ce-cli containerd.io docker-buildx-plugin jenkins

# Jenkins builds images, so it needs the docker group
usermod -aG docker jenkins
usermod -aG docker ubuntu
systemctl enable --now docker
systemctl restart jenkins

# AWS CLI v2 (ECR login, EKS kubeconfig) and kubectl (Part 1 deploy stage)
curl -fsSL https://awscli.amazonaws.com/awscli-exe-linux-x86_64.zip -o /tmp/awscli.zip
unzip -q /tmp/awscli.zip -d /tmp && /tmp/aws/install
curl -fsSL -o /usr/local/bin/kubectl "https://dl.k8s.io/release/$(curl -fsSL https://dl.k8s.io/release/stable.txt)/bin/linux/amd64/kubectl"
chmod +x /usr/local/bin/kubectl
