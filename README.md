# sd6210_aws_infrastructure

AWS part of the SD6210 assignment, in `ap-southeast-1`. The app code and the `Jenkinsfile` are in
[sd6210_msa](https://github.com/CatDumb/sd6210_msa).

| Path | What it does |
|---|---|
| `terraform/` | VPC, ECR, a 3-node EKS cluster and the Jenkins EC2 host |
| `scripts/` | Installs Jenkins, Docker, AWS CLI and kubectl on the Jenkins host at first boot |
| `k8s/base/` | Frontend, backend and Mongo, shared by both overlays |
| `k8s/cluster/` | Default `gp3` StorageClass |
| `k8s/overlays/msa-jenkins/` | Deployed directly by Jenkins |
| `k8s/overlays/msa-gitops/` | Deployed by Argo CD. Image Updater commits new image tags here |
| `k8s/argocd/` | Argo CD, Image Updater and their configuration |
| `monitoring/values.yaml` | Prometheus and Grafana, scraping the Todo backend in `msa-gitops` |

## Before you start

- AWS CLI signed in to your account, plus Terraform, kubectl and helm.
- An SSH key at `~/.ssh/id_ed25519.pub`, or set `ssh_public_key_path`.
- The AWS account ID is fixed in `terraform/main.tf`, `k8s/overlays/`, `k8s/argocd/` and the `Jenkinsfile` in sd6210_msa.
  Change it there to use another account.

## 1. Create the infrastructure

This starts costing money.

```
cd terraform
terraform init
terraform apply -var ssh_cidr=<your public IP>/32
aws eks update-kubeconfig --region ap-southeast-1 --name sd6210
kubectl get nodes
```

## 2. Jenkins: build and deploy to `msa-jenkins`

1. Open the `jenkins_url` output and finish the Jenkins setup with the suggested plugins and the GitHub plugin.
2. Create a Pipeline job: "Pipeline script from SCM", repository `https://github.com/CatDumb/sd6210_msa.git`, branch `main`.
   Tick "GitHub hook trigger for GITScm polling".
3. In sd6210_msa on GitHub, add a webhook to `http://<jenkins-ip>:8080/github-webhook/`, content type `application/json`.
4. Run the job once by hand. After that, each push to `main` builds and deploys.

Jenkins signs in to ECR and EKS with its EC2 role, so it stores no AWS keys.

## 3. GitOps: Argo CD deploys `msa-gitops`

Run step 2 first: it pushes the images and creates the StorageClass. Then, from the repo root:

```
kubectl apply --server-side -k k8s/argocd/install
kubectl -n argocd create secret generic git-creds --from-literal=username=<github user> --from-literal=password=<github token>
kubectl apply -k k8s/argocd/apps
```

The token needs read and write access to the contents of this repo only. Never commit it.

When Jenkins pushes a new image, Image Updater commits its tag to `k8s/overlays/msa-gitops/kustomization.yaml` and Argo CD
deploys that commit.

## 4. Monitoring

Run from the repo root:

```
helm upgrade --install kube-prometheus-stack kube-prometheus-stack --repo https://prometheus-community.github.io/helm-charts --version 96.9.2 -n monitoring --create-namespace -f monitoring/values.yaml
kubectl -n monitoring port-forward svc/kube-prometheus-stack-prometheus 9090:9090
kubectl -n monitoring port-forward svc/kube-prometheus-stack-grafana 3002:80
```

Run each port-forward in its own terminal. The Grafana user is `admin`. Its password is in the secret
`kube-prometheus-stack-grafana`, key `admin-password`.

## Clean up

From the repo root, delete the namespaces before the cluster. Otherwise their load balancers and disks stay in AWS and keep costing money.

```
kubectl delete -k k8s/argocd/apps
kubectl delete namespace msa-gitops msa-jenkins monitoring
cd terraform
terraform destroy -var ssh_cidr=<your public IP>/32
```

Then delete the GitHub token and the webhook.
