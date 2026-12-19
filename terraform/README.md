# Isolated EKS on AWS: Terraform

Purpose: a private-only EKS cluster running an NGINX "Hello World" page, deployed entirely with
Terraform, in a VPC that has **no internet path of any kind** (no IGW, NAT, public subnets or
public IPs).

> **Verification status.** Nothing has been applied to AWS. "Validated" below means checked locally
> without AWS credentials; it says nothing about runtime behaviour.

| Locally validated | Not verified (needs a real deployment) |
|---|---|
| `terraform fmt`, `init -backend=false` and `validate` for both roots | Node bootstrap with no internet; S3 endpoint policy completeness |
| Conditional module logic via `terraform test` with a mocked AWS provider (hop limit, endpoints, node policies, add-on gating, VPC CNI identity) | VPC CNI working with a Pod Identity role (and the fallback switch) |
| `shellcheck` and `bash -n` (including macOS bash 3.2) on all scripts | Admin instance registering with SSM; `aws eks get-token` on the admin host |
| Readiness/retry logic against a stubbed `kubectl` (transient failures, partial readiness, permanent failure) | Application pods starting under the restricted profile with a read-only root filesystem |
| Offline provider mirror: `providers mirror` honours the lock file and `init` works with the registry excluded (tested on the local platform) | Container Insights: add-on version, configuration schema and the images it pulls |
| Pinned images and tool versions exist upstream (nginx, CloudWatch agent/operator, Fluent Bit for amd64 and arm64; Terraform and kubectl checksums) | Everything else about runtime behaviour, cost and timing |
| Git ignore rules checked with a throwaway repository | |

See [Limitations, assumptions and unverified areas](#limitations-assumptions-and-unverified-areas).

## Contents

1. [Architecture](#architecture)
2. [Repository layout](#repository-layout)
3. [Prerequisites and permissions](#prerequisites-and-permissions)
4. [Deploy end to end](#deploy-end-to-end)
5. [How each part works](#how-each-part-works) (state, image mirroring, offline Terraform, SSM deployment)
6. [Configuration reference](#configuration-reference)
7. [Verification](#verification)
8. [Observability](#observability)
9. [Destroy](#destroy)
10. [Security decisions and trade-offs](#security-decisions-and-trade-offs)
11. [Cost](#cost)
12. [Limitations, assumptions and unverified areas](#limitations-assumptions-and-unverified-areas)
13. [Extension (not implemented): internet-facing ALB](#extension-not-implemented-internet-facing-alb)

## Architecture

```mermaid
flowchart LR
  subgraph operator["Operator machine (internet + AWS credentials)"]
    scripts["scripts/deploy.sh"]
    docker["Docker: pull public image"]
  end

  subgraph aws["AWS account / region"]
    s3state[("S3 state bucket<br/>versioned, encrypted")]
    subgraph vpc["VPC 10.0.0.0/16: private subnets only, 3 AZs, no IGW/NAT"]
      subgraph endpoints["VPC endpoints (private DNS)"]
        ifaces["Interface: ecr.api, ecr.dkr, ec2, eks, eks-auth,<br/>sts, ssm, ssmmessages<br/>(+ logs if Container Insights)"]
        s3gw["Gateway: s3 (with policy)"]
      end
      admin["Admin EC2 (SSM only)<br/>terraform + kubectl from bundle"]
      eks["EKS control plane<br/>private endpoint only"]
      nodes["Managed node group<br/>3 nodes / 3 AZs"]
    end
    ecr[("Private ECR<br/>scan on push, immutable tags")]
    artifacts[("S3 artifact bucket<br/>bundles, SSM output")]
    ssm["Systems Manager<br/>Run Command"]
  end

  scripts -- "1 bootstrap / apply infra" --> s3state
  docker -- "2 push mirrored images" --> ecr
  scripts -- "3 upload bundle" --> artifacts
  scripts -- "4 SSM send-command" --> ssm
  ssm -.-> admin
  admin -- "5 get bundle" --> s3gw
  admin -- "6 terraform apply (kubernetes provider)" --> eks
  nodes -- "pull images" --> ifaces
  nodes -- "image layers" --> s3gw
  eks --- nodes
```

Key properties:

- **Control plane** has a private endpoint only. Two security groups apply to its network interfaces:
  - the **EKS-created cluster security group** (`eks-cluster-sg-<name>-<id>`). EKS attaches it to the control plane ENIs **and** to the managed nodes (the node launch template sets no security group). Its default rule allows all traffic from itself, which is what lets nodes reach the API and the control plane reach the kubelets;
  - the **additional security group** `<name>-cluster-api`, passed in `vpc_config.security_group_ids`. EKS attaches it to the control plane ENIs **only** (not to nodes). Its sole ingress rule admits the admin instance's security group on 443.

  So nodes reach the API through the cluster security group, and the admin host through the additional one. Nothing else in the VPC is allowed in.
- **Nodes and the admin host** have no route to the internet. Everything they need goes through VPC endpoints.
- **Images** are mirrored from public registries into private ECR by a machine that does have internet access. A fully isolated VPC cannot reach public registries, which is the reason mirroring exists. No NAT or IGW is used as a workaround.
  An ECR pull-through cache was considered but not used: explicit mirroring gives pinned versions, an architecture check, digest-pinned deployments and a reviewable manifest, and keeps one mechanism for every image.
- **The application Terraform runs inside the VPC** on the admin instance, started remotely via SSM Run Command, using only files from a private S3 bucket.

## Repository layout

```
terraform/
├── README.md
├── modules/
│   ├── infrastructure/          # VPC, endpoints, ECR, EKS, nodes, admin host, observability
│   │   ├── network.tf  endpoints.tf  storage.tf  ecr.tf  eks.tf  admin.tf  observability.tf
│   │   ├── main.tf  variables.tf  outputs.tf  versions.tf
│   │   └── tests/configuration.tftest.hcl   # offline logic checks (mocked provider)
│   └── application/             # Namespace, ConfigMap, Deployment, Service (kubernetes provider only)
├── infrastructure/              # Root 1: own S3 state key (infrastructure/terraform.tfstate)
├── application/                 # Root 2: own S3 state key (application/terraform.tfstate)
└── scripts/
    ├── deploy.sh                # Orchestrates the whole deployment
    ├── destroy.sh               # Ordered teardown
    ├── mirror-image.sh          # Public registry -> private ECR (digest-pinned)
    ├── bootstrap-state.sh       # Creates the S3 state bucket (AWS CLI, not Terraform)
    ├── prepare-bundle.sh        # Builds + uploads the offline bundle
    ├── remote-run.sh            # Runs ON the admin host (apply / destroy / verify)
    └── common.sh                # Shared helpers (config, Terraform wrappers, SSM runner)
```

Both roots commit `.terraform.lock.hcl` (hashes for darwin/linux, amd64/arm64).

## Prerequisites and permissions

Operator machine (macOS or Linux, bash ≥ 3.2):

| Tool | Why |
|---|---|
| Terraform ≥ 1.10 | S3-native state locking (`use_lockfile`), no DynamoDB |
| AWS CLI v2 | Bootstrap, SSM, waiters |
| Docker (daemon running) | Pull/tag/push mirrored images |
| `curl`, `tar`, `unzip` | Download and verify Terraform and kubectl for the bundle |
| Internet access | Terraform registry, `public.ecr.aws`, `releases.hashicorp.com`, `dl.k8s.io` |

AWS permissions for the operator (a dedicated deployment role; this is broad, as it creates IAM roles and networking):
EC2/VPC (VPCs, subnets, endpoints, security groups, instances, launch templates), EKS (clusters, node groups, add-ons, access entries, Pod Identity),
IAM (create/attach/pass roles and instance profiles), ECR, S3 (state + artifact buckets and policies),
CloudWatch Logs, SSM (`SendCommand`, `GetCommandInvocation`, `DescribeInstanceInformation`, and `GetParameter` for the AL2023 AMI parameter),
and `sts:GetCallerIdentity`. Scope the role to the account used for this deployment.

The deployer's own principal is **not** automatically a cluster admin (`bootstrap_cluster_creator_admin_permissions = false`). Add human administrators via `cluster_admin_principal_arns` if they need API access (they still need network access to the private endpoint, e.g. via the admin host).

## Deploy end to end

```bash
export AWS_REGION=eu-west-1          # any region with >= 3 usable AZs
# optional: export NAME=clarity-eks   (prefix; default clarity-eks)
cp terraform/infrastructure/terraform.tfvars.example terraform/infrastructure/terraform.tfvars   # optional
terraform/scripts/deploy.sh
```

To review a plan first: run `scripts/bootstrap-state.sh`, copy `infrastructure/backend.hcl.example` to `backend.hcl` (git-ignored) with your bucket, then `terraform init -backend-config=backend.hcl` and `terraform plan -var region=... -var name=... -var state_bucket_name=...` in `infrastructure/`.

`deploy.sh` is idempotent and performs, in order:

| # | Step | Where it runs |
|---|---|---|
| 1 | Create/update the S3 state bucket | Operator, AWS CLI |
| 2 | Apply **only** the ECR repositories (`-target`), then refresh outputs so the image manifest reflects the current configuration | Operator |
| 3 | Mirror all images (app, plus add-on images if enabled) into private ECR; record digests | Operator (Docker) |
| 4 | Only if Container Insights is enabled: read-only preflight of the add-on's configuration schema | Operator |
| 5 | Full infrastructure apply (VPC, endpoints, EKS, nodes, admin host, add-ons) | Operator |
| 6 | Wait: cluster active, node group active, admin instance status OK, admin instance Online in SSM | Operator |
| 7 | Build the offline bundle and upload it to the artifact bucket | Operator |
| 8 | Application `terraform apply` on the admin host via SSM Run Command | Admin host |
| 9 | Verification via SSM Run Command | Admin host |

Failures are reported accurately: the SSM runner distinguishes "not started yet" from real errors, polls to a terminal state, and on any status other than `Success` prints stdout, stderr and the S3 location of the full output, then exits non-zero. No interactive SSH or SSM session is needed.

**Why images are mirrored before the full apply.** Add-ons and workloads reference ECR images by tag. If Terraform created or updated them before the images existed (for example after bumping an image version on a re-run), they would point at tags that are not there yet and hang until the add-on times out. Step 2 therefore creates only the repositories; `terraform apply -target` is normally discouraged, and it is used here deliberately for this one prerequisite. A targeted apply does not refresh outputs, so a refresh-only apply publishes the up-to-date manifest before mirroring. Every other apply is untargeted. The behaviour (a targeted apply leaves the add-on untouched; refresh-only updates the output) was checked locally with a scratch configuration, not against AWS.

## How each part works

### Terraform state

- Separate state objects: `infrastructure/terraform.tfstate` and `application/terraform.tfstate` in one S3 bucket, with `use_lockfile = true` (S3 conditional writes; no DynamoDB).
- The bucket is created by `scripts/bootstrap-state.sh` using the AWS CLI **before** Terraform runs, which avoids the "state bucket managed by the state it stores" circular dependency. It enables: BucketOwnerEnforced, full public access block, versioning, SSE-S3 (AES256, bucket key), TLS-only bucket policy, 90-day noncurrent-version expiry, and tags.
- Optional restriction: set `STATE_ALLOWED_PRINCIPAL_ARNS` (comma-separated, wildcards allowed) and the script adds a deny-all-others policy. The admin role (`<NAME>-admin`) is auto-included so the admin host can use the state. Include your own operator role, or you will lock yourself out. Check the policy carefully before applying it in an account where you are not the owner of the bucket's data.
- The admin instance role can access only `application/*` state objects, read `bundles/*`, and write `ssm-output/*`. It cannot read infrastructure state.
- **Passing infrastructure outputs to the application:** `prepare-bundle.sh` writes `application/infrastructure.auto.tfvars.json` (region, cluster name, endpoint, CA data, digest-pinned image) into the bundle. This avoids `terraform_remote_state`, which would give the admin host read access to the more sensitive infrastructure state. None of these values are secrets.

### Image mirroring

`scripts/mirror-image.sh` (run by `deploy.sh` and safe to re-run) reads the manifest from `terraform output image_mirror_manifest`, logs in to ECR, then for each image:

1. If the architecture-qualified tag already exists in ECR (tags are immutable) it reuses that digest.
2. Otherwise `docker pull --platform linux/<arch>`, verifies the pulled image architecture matches the nodes, tags, pushes, and reads the digest from ECR.
3. Prints and records `registry/repo@sha256:...`. The application deploys **by digest**.

Images (versions are pinned; no `latest`; tags are stored as `<tag>-<arch>`):

| Image | Default |
|---|---|
| NGINX | `public.ecr.aws/nginx/nginx-unprivileged:1.30.6` (official NGINX image, non-root, port 8080) |
| CloudWatch agent / operator, Fluent Bit | pinned in `mirrored_images`; mirrored only when the opt-in Container Insights add-on is enabled (see [Observability](#observability) for what is not covered) |

The `architecture` variable (`amd64` default, or `arm64`) selects node AMI type, instance types, admin AMI, image platform and the Terraform/kubectl binaries together, so they cannot disagree.

### Offline Terraform on the admin host

The admin instance cannot reach the Terraform registry or GitHub. `prepare-bundle.sh` (internet side) builds `bundle.tgz`:

```
clarity-bundle/
├── bin/terraform, bin/kubectl        # linux/<arch>, sha256-verified against HashiCorp / Kubernetes checksums
├── terraform-providers/              # `terraform providers mirror -platform=linux_<arch>` (kubernetes provider only)
├── terraform/application/, modules/application/   # incl. .terraform.lock.hcl and infrastructure.auto.tfvars.json
├── deploy.env                        # region, cluster, state bucket, expected node count
└── remote-run.sh
```

- The mirror honours the committed lock file, so the provider version is pinned and hash-verified at `init`.
- On the host, `remote-run.sh` writes a CLI config with a `filesystem_mirror` and `direct { exclude = [...] }`, so Terraform **cannot** fall back to the registry; `CHECKPOINT_DISABLE=1` stops the version check call.
- The application root only needs the `kubernetes` provider, which keeps the bundle small. The `aws` CLI is used for `aws eks get-token`; it is preinstalled on Amazon Linux 2023.
- The bundle is uploaded to `s3://<artifact bucket>/bundles/<sha256>/bundle.tgz` and downloaded over the S3 gateway endpoint.

### SSM-based deployment

`deploy.sh` sends one `AWS-RunShellScript` command that: downloads the bundle, **verifies its SHA-256**, unpacks it and runs `remote-run.sh apply` (then `verify`). `remote-run.sh` configures kubectl, waits for the API (retrying through temporary connectivity failures), then for `apply`/`verify` waits until the expected number of nodes are `Ready` (also retried; a failed `kubectl` call counts as "not yet" and the last error is reported on timeout), runs `terraform init` against the application state key, and applies. Timeouts: `API_TIMEOUT_SECONDS` (300) and `NODE_TIMEOUT_SECONDS` (900). The Kubernetes provider authenticates with `aws eks get-token` via `exec`, so every Terraform API call gets a fresh short-lived token and long applies do not expire.

## Configuration reference

Set in `terraform/infrastructure/terraform.tfvars` (see the `.example`). `region`, `name`, `state_bucket_name` are supplied by the scripts.

| Variable | Default | Notes |
|---|---|---|
| `architecture` | `amd64` | `amd64` or `arm64`; drives AMI, instance types, image platform, binaries |
| `kubernetes_version` | `1.36` | Listed on the [EKS Kubernetes versions page](https://docs.aws.amazon.com/eks/latest/userguide/kubernetes-versions.html) at time of writing; re-check before use |
| `vpc_cidr` | `10.0.0.0/16` | |
| `availability_zone_count` | `3` | 2 to 6 |
| `private_subnet_cidrs` | `[]` | Empty: a /24 per AZ carved from `vpc_cidr` |
| `node_instance_types` | `t3.medium` / `t4g.medium` | By architecture |
| `node_desired_size` / `min` / `max` | `3` / `3` / `4` | |
| `cluster_admin_principal_arns` | `[]` | Extra cluster-admin IAM principals (the admin host is always included) |
| `admin_instance_type` | `t3.small` / `t4g.small` | |
| `log_retention_days` | `30` | Control plane log group |
| `enable_container_insights` | `false` | Opt-in, unverified: mirrors add-on images, adds the `logs` endpoint, installs the add-on, and raises the IMDS hop limit to 2. See [Observability](#observability) |
| `vpc_cni_pod_identity` | `true` | VPC CNI permissions via a Pod Identity role; `false` falls back to the CNI policy on the node role |
| `node_imds_hop_limit` | `null` | `null` = 1, or 2 when Container Insights is enabled; an explicit 1 or 2 overrides |
| `force_delete_storage` | `true` | Lets destroy remove non-empty ECR repos and the artifact bucket |

Module-only variables (in `modules/infrastructure/variables.tf`): `cluster_log_types`, `addon_versions`, `mirrored_images`, `node_disk_size_gb`, `admin_ami_id`, `admin_root_volume_gb`.

Application (`terraform/application/terraform.tfvars`, optional): `namespace` (`hello-world`), `replicas` (3), `greeting` (`Hello World from Clarity EKS`).

## Verification

`remote-run.sh verify` (run automatically as step 9) checks, on the admin host:

- Deployment rollout completes and `readyReplicas` equals the replica count.
- The Service type is `ClusterIP`.
- Pods are spread over as many AZs as there are node AZs (up to the replica count).
- The page returns the greeting, fetched through `kubectl port-forward` plus `curl` (the application is not exposed outside the cluster).
- Informational only (never fails the run): if Container Insights is installed, its pods are listed and a warning is printed when any is not `Running`.

Application details: dedicated namespace enforcing the Pod Security `restricted` profile; ConfigMap-served HTML; 3 replicas; readiness and liveness probes; CPU/memory requests and limits; zone topology spread (`DoNotSchedule`, `maxSkew: 1`); non-root UID 101, read-only root filesystem, all capabilities dropped, RuntimeDefault seccomp, no service account token mounted; a config checksum annotation rolls pods when the page changes.

To inspect manually without SSH: `aws ssm start-session --target <admin_instance_id>` (optional; not used by the automation).

### Local checks (no AWS credentials needed)

```bash
terraform fmt -recursive -check terraform
terraform -chdir=terraform/infrastructure init -backend=false && terraform -chdir=terraform/infrastructure validate
terraform -chdir=terraform/application    init -backend=false && terraform -chdir=terraform/application    validate
terraform -chdir=terraform/modules/infrastructure init -backend=false && terraform -chdir=terraform/modules/infrastructure test
shellcheck -x --source-path=SCRIPTDIR terraform/scripts/*.sh
```

`terraform test` uses a mocked AWS provider and only checks the module's conditional logic. It creates a git-ignored `.terraform` directory and lock file inside the module; do not commit them (the lock file is ignored).

## Observability

- **Control plane logs** (api, audit, authenticator, controllerManager, scheduler) to `/aws/eks/<name>/cluster`, with `log_retention_days`. The log group is created by Terraform before the cluster so retention applies from the start.
- **EC2 metrics**: standard instance metrics are collected by CloudWatch automatically. Like control plane logs, they need no VPC endpoint and no add-on, so this basic observability works with Container Insights off (the default). No `monitoring` endpoint is created because nothing here calls `PutMetricData`; add it if you publish custom metrics.
- **Container Insights (opt-in, `enable_container_insights = true`; compatibility NOT established)**: the `amazon-cloudwatch-observability` EKS add-on with an EKS Pod Identity role (`CloudWatchAgentServerPolicy`), its images mirrored to private ECR and selected through `configuration_values`. It is off by default because I could not establish, without AWS API access, that it works in the isolated VPC:
  - *Established locally:* the four pinned images exist upstream for amd64 and arm64, and their repository names match the Helm chart.
  - *Not established:* that the pinned tags match the add-on version AWS selects for the cluster version; that the add-on's configuration schema accepts the `repositoryDomainMap` overrides; and that it pulls no other image. The current upstream chart also enables kube-state-metrics and node-exporter (pulled from `registry.k8s.io` / other public registries) and other components that this stack does not mirror, which would fail to start without internet access.
  - *Endpoints it needs:* `logs` (created only when enabled), `eks-auth` (Pod Identity), `ec2` and `sts` (already present). Whether anything else is required is unverified.
  - *Guard rails when enabled:* `deploy.sh` runs a read-only preflight (`aws eks describe-addon-versions` / `describe-addon-configuration`) that stops if the schema lacks the override keys and warns if the add-on includes kube-state-metrics or node-exporter. `verify` reports unhealthy add-on pods without failing the application check.
  - *If you enable it:* check `kubectl -n amazon-cloudwatch get pods` for `ImagePullBackOff`, and mirror any additional image into `mirrored_images` (and override its repository) before relying on it.
- Container Insights log groups (`/aws/containerinsights/<cluster>/...`) are created at runtime by the agent; `destroy.sh` deletes them.

## Destroy

```bash
terraform/scripts/destroy.sh            # prompts: type the cluster name to confirm
terraform/scripts/destroy.sh --yes      # non-interactive
terraform/scripts/destroy.sh --delete-state   # also delete the state bucket and ALL versions (irreversible)
```

Order: (1) destroy the application via SSM on the admin host (aborts if the admin host is not reachable, so application state is never stranded; `--skip-app` overrides). This step needs a reachable API but **not** healthy worker nodes: on `destroy`, `remote-run.sh` waits only for the API and does not require all nodes to be `Ready`. Limitation: pods on a node that is truly down can stay `Terminating` and delay namespace deletion until the node is replaced or the pods are force-deleted. If the bundle is no longer in S3 it is rebuilt without Docker, taking the application image reference from ECR, (2) destroy infrastructure (ECR repos and the artifact bucket are force-deleted because `force_delete_storage = true`), (3) delete Container Insights log groups the agent created, (4) optionally delete the versioned state bucket. **State is retained by default**, so a failed destroy can always be retried.

## Security decisions and trade-offs

| Decision | Rationale / trade-off |
|---|---|
| Private EKS endpoint only; admitted clients are the nodes (cluster security group) and the admin host (additional security group) | No public attack surface. Trade-off: all cluster operations go through the admin host |
| Admin host is SSM-only (no public IP, no SSH ingress, IMDSv2, encrypted EBS) | No inbound path at all; access is IAM-authenticated and logged |
| Admin host gets `AmazonEKSClusterAdminPolicy` | It runs Terraform that creates namespaces/workloads. Cluster-admin is broad; a namespace-scoped policy would fit this application, but a general admin host needs more. Narrow it if the host is only used for this app |
| S3 gateway endpoint policy | Restricts to ECR layer storage, SSM-managed buckets, and the state/artifact buckets only |
| Interface endpoints use the default (full-access) endpoint policy | They are restricted by security group (443 from the VPC CIDR) only. Per-service policies are possible but add maintenance; documented as a hardening step |
| State encrypted with SSE-S3, not a customer KMS key | Simpler, no KMS endpoint/permissions needed. Switch to SSE-KMS if you need key-level audit |
| ECR uses the AWS-managed KMS key, immutable tags, scan on push, lifecycle policy | Immutability is why tags carry the architecture and digests are pinned |
| Node IMDSv2 required; hop limit 1 by default | A hop limit of 1 stops pods from reaching the node role's credentials. Node-level components that need IMDS are host-networked (kube-proxy, VPC CNI, Pod Identity agent) and unaffected. **Documented exception:** opt-in Container Insights runs Fluent Bit in regular pods that call IMDSv2, so enabling it raises the limit to 2 (the CloudWatch agent itself is host-networked). With 2, any pod can reach the node role; mitigated by keeping that role minimal (worker + ECR pull-only). Override with `node_imds_hop_limit`. Unverified: that nothing else in the cluster needs IMDS from a pod. The admin host uses 1 |
| VPC CNI gets its AWS permissions through EKS Pod Identity (`<name>-vpc-cni` role, `AmazonEKS_CNI_Policy`), not the node role | AWS recommends Pod Identity for add-on permissions ([docs](https://docs.aws.amazon.com/eks/latest/userguide/add-ons-iam.html)), so ENI/IP management is limited to the `aws-node` service account. Trade-off: `aws-node` now depends on the Pod Identity agent and the `eks-auth` endpoint at start-up, so a fault there can keep nodes `NotReady`. Unverified at runtime; set `vpc_cni_pod_identity = false` to put the policy back on the node role |
| Namespace enforces Pod Security `restricted`, NGINX runs as UID 101 with read-only root FS | Uses the `nginx-unprivileged` build because the standard image needs root |
| VPC default security group emptied; admin security group has no ingress | Least privilege by default. (This is the VPC's default group, unrelated to the EKS-created cluster security group described above.) |

## Cost

Approximate, list-price, region-dependent; **verify on the AWS pricing pages**. Running costs accrue while deployed:

- 8 interface endpoints x 3 AZs = 24 endpoint ENIs (about 175 USD/month; a 9th, `logs`, is added only with Container Insights), plus data processing. This is the largest line item and the main price of full isolation.
- EKS control plane: about 73 USD/month.
- 3 x `t3.medium` nodes (about 90 USD/month) and a `t3.small` admin host (about 15 USD/month).
- EBS (4 x 30 GB gp3), ECR storage, S3, CloudWatch Logs (usage-based; plus Container Insights metrics if enabled).

Tear down when finished. Reduce cost with `availability_zone_count = 2` or smaller nodes.

## Limitations, assumptions and unverified areas

Not verified because nothing has been deployed:

- Offline node bootstrap (node group becoming `ACTIVE`, nodes joining), including that the S3 endpoint policy covers every bucket the ECR/SSM/EKS agents need. If pulls or SSM registration fail, check the policy first.
- SSM registration of the admin instance through the VPC endpoints.
- VPC CNI with a Pod Identity role: that `aws-node` obtains credentials promptly after nodes join and nodes reach `Ready`. This is the riskiest bootstrap change; use `vpc_cni_pod_identity = false` if it fails.
- Container Insights (opt-in): see [Observability](#observability). Compatibility of add-on version, configuration schema and images is not established; it is off by default for that reason.
- Pods that need IMDS: with the default hop limit of 1 nothing in the application stack is expected to, but this is untested.
- `terraform apply -target` (ECR repositories) followed by `-refresh-only`, and the full flow of `deploy.sh`, against real state.
- NGINX (`nginx-unprivileged`) behaviour with a read-only root filesystem under `/tmp` emptyDir (config derived from the image's Dockerfile; not run in a cluster).
- The Kubernetes provider `exec` flow on the admin host, and end-to-end SSM output handling for long runs.
- The restrictive state-bucket policy option and `destroy.sh --delete-state`, which were written but never executed.

Assumptions and limitations:

- `AWS_REGION` has at least three opt-in-not-required AZs; the account has quota for the VPC endpoints and instances.
- Docker is required on the operator machine; Windows is not supported by the scripts.
- The admin AMI is the latest AL2023 AMI at first apply and is then ignored (`ignore_changes = [ami]`) to avoid replacing the host on every apply. Replace the instance deliberately to update it.
- No pull-through cache, NAT, IGW or public registry access is used anywhere in the VPC. Anything that needs a new public image must be added to `mirrored_images` and re-mirrored.
- Single route table for all private subnets, as there is nothing to route outside the VPC.
- Core add-on versions default to the version AWS publishes for the chosen Kubernetes version (not the newest). Image tags in `mirrored_images` are pinned separately and are not derived from the add-on version.
- A single AWS account and region; no multi-environment layout or CI pipeline is included.

## Extension (not implemented): internet-facing ALB

Exposing the app to the internet is **not** part of this implementation and **requires changing the isolated design**. A typical extension would add: public subnets in each AZ with an Internet Gateway and a public route table; an internet-facing Application Load Balancer in the public subnets, installed through the AWS Load Balancer Controller (which needs its own images mirrored, an IAM role and the `elasticloadbalancing` endpoint); an ACM certificate and an HTTPS listener doing TLS termination, with HTTP redirected to HTTPS; security groups that allow 443 from the internet to the ALB only, and the ALB to the pods on port 8080 only; and the Service/Ingress changed from `ClusterIP`. Nodes would stay in private subnets. This reintroduces an internet path (the IGW) and a public attack surface, so it should be reviewed (WAF, logging, certificate management) before adoption.
