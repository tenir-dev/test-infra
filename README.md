# Tenir test infrastructure

One command makes what you need on GCP to try [Tenir](https://github.com/tenir-dev/tenir) on a real cluster: a cluster, a registry and a bucket. Another command removes all of it. Tenir's maintainers use it for the onboarding test; anyone can use it to follow Tenir's [quickstart](https://github.com/tenir-dev/tenir/blob/main/docs/quickstart.md) on GKE.

| What | Details |
| --- | --- |
| A GKE cluster | Standard, in one zone, with one `e2-standard-8` node by default, or [two `e2-standard-4` nodes](#two-nodes) |
| An Artifact Registry repository | For Docker images, with one key that pushes and one that only reads |
| A Cloud Storage bucket | For sandbox snapshots, with a pair of S3-compatible keys |
| A network and service accounts | For this run only |

Every name ends in the run's own six characters, so two runs never collide. Everything that takes labels has `purpose=tenir-test` and `ephemeral=true`.

## Before you start

You need:

1. **A GCP project with billing on.** The simplest role is Owner. The scripts turn on the APIs they need, and leave them on.
2. **Permission to make service account keys.** Google blocks them by default in many organizations, including the one it makes for a new Gmail account. See [Troubleshooting](#troubleshooting).
3. **The tools:** `tofu` 1.8 or newer, `jq`, `kubectl`, `curl`, `gcloud`, and Google's cluster sign-in plugin:

   ```bash
   gcloud components install gke-gcloud-auth-plugin
   ```

4. **A sign-in, which you run yourself.** It opens a browser:

   ```bash
   gcloud auth application-default login
   ```

   It saves a file under `~/.config/gcloud`. The scripts and the cluster sign-in read that file, and never the macOS keychain. In the browser, choose the account that owns the project.

## Deploy

```bash
./deploy.sh --project <project-id> --region <region> --zone <zone>
```

It shows the plan and asks before it makes anything; `--yes` skips the question. `PROJECT`, `REGION` and `ZONE` in the environment work too. `--spot` uses cheaper nodes that Google may stop at any time. `--nodes <n>` and `--machine-type <type>` set how many nodes and of what size: one `e2-standard-8` by default.

The nodes keep the number, type and kind of the first deploy: GKE would make the cluster anew to change them, so a run again with other ones is refused, and a run again with none of these flags keeps them. To change another default, edit `variables.tf`. GKE retires old versions: if it refuses `kubernetes_version`, put a newer 1.37 version there.

At the end it prints the room left on each node and in total, and, on each node, its kernel and the paths the test relies on. Read the warnings, if any.

### Two nodes

```bash
./deploy.sh --project <project-id> --region <region> --zone <zone> --nodes 2 --machine-type e2-standard-4
```

Two nodes test what one node hides: the platform's pods spread across nodes, and Agent Substrate's node agent, `atelet`, and the nodes' image sign-in on each of them. `e2-standard-4` is chosen so that the platform fits on the two nodes together and on neither alone:

- Each node has 4 CPUs, of which GKE keeps 80m, and 16 GB, of which it keeps about 2.6 GiB, before its own pods ask for some of the rest. Two have about 6 CPUs free, as Tenir's quickstart asks, and Tenir's preflight check `platform/room` passes: `tenir onboard`'s charter asks for 4950m and about 5.7 GiB.
- One node has about 3 CPUs free, less than the platform's 4950m, so its pods must spread. Agent Substrate's database, the largest pod, asks 2010m and 1056 MiB, and fits on either node. Tenir's preflight adds the nodes together and does not check that; `deploy.sh` warns when no node has room for the database.
- Two `e2-standard-4` cost what one `e2-standard-8` costs: see [Cost](#cost).

On 2026-12-09, in `europe-west1-b` with GKE 1.37.3, `deploy.sh` measured 3392m CPU and 12.5 GiB free on one node, 3203m and 12.3 GiB on the other: 6595m and 24.8 GiB in all. Both ran kernel 6.18 with PSI on, and had both image sign-in paths. `tenir preflight` found 6607m free and passed `platform/room`.

To see where the pods landed: `kubectl get pods -A -o wide`. The NODE column names each pod's node.

### Disk quota

Agent Substrate's database claims 500 GiB by default. The nodes' disks and the default StorageClass, `tenir-test`, are `pd-balanced`, which count against the region's SSD quota: 250 GB in a new project, and two nodes' disks take 200 GB of it. `deploy.sh` also makes `tenir-test-standard`, of `pd-standard` disks, which that quota does not count. Give it to Tenir for the database:

```bash
tenir onboard ... --database-storage-class tenir-test-standard
```

Both classes label their disks with the run, so `destroy.sh` finds them. A new project also allows 8 `E2` CPUs in each region, which one cluster of two `e2-standard-4` takes: two such clusters at once need two regions, or a higher quota.

## Use it with Tenir

`deploy.sh` ends by printing the commands, ready to copy, in two forms, since Tenir 0.8.2 changed how onboarding takes the registry and the bucket:

- **Tenir 0.8.1 and earlier:** one `tenir onboard` command, which reads the credential files itself.
- **Tenir 0.8.2 and later:** Tenir reads no credential file. First the `kubectl` commands that make the Secrets from the files: `tenir-registry-push` and `tenir-registry-read` in `tenir-system`, and `snapshot-keys` in `ate-system`. Then `tenir copy-images`, which copies the release's images into the registry with the push file. Then `tenir onboard`, which names the registry as where it pushes and as the mirror the cluster pulls from, the Secrets by their names, and Agent Substrate's settings for the bucket.

It also prints the maintainers' `suite/onboard.sh` test, which needs `<owner>/<name>`, the record repository, filled in. The suite takes the files in every release, and in 0.8.2 makes the Secrets itself. The same values are in `out/test-inputs.env`, as `name=value` lines a shell can `source`:

| Name | In 0.8.1 | In 0.8.2 | What it is |
| --- | --- | --- | --- |
| `kubeconfig` | `--kubeconfig` | `--kubeconfig` | The cluster's kubeconfig file |
| `context` | `--context` | `--context` | Its context |
| `registry` | `--registry` | `--registry`, `--mirror`, `tenir copy-images --to` | `<region>-docker.pkg.dev/<project>/<repository>` |
| `registry_auth_file` | `--registry-auth` | The Secret `push_secret`; `tenir copy-images --registry-config` | A Docker configuration that pushes |
| `registry_read_auth_file` | `--registry-read-auth` | The Secret `read_secret` | A Docker configuration that only reads |
| `snapshot_endpoint` | `--snapshot-endpoint` | `--snapshot-plugin-env AWS_ENDPOINT_URL=` | `https://storage.googleapis.com` |
| `snapshot_bucket` | `--snapshot-bucket` | `--snapshot-setting storage.snapshotLocation=s3://<bucket>/` and `storage.bucketName=` | The bucket |
| `snapshot_region` | `--snapshot-region` | `--snapshot-plugin-env AWS_REGION=` | Its region. Cloud Storage [accepts any value](https://docs.cloud.google.com/storage/docs/authentication/signatures) here and recommends this one. |
| `snapshot_keys_file` | `--snapshot-keys` | The Secret `snapshot_secret` | `AWS_ACCESS_KEY_ID=` and `AWS_SECRET_ACCESS_KEY=` |
| `image_credential_provider_config` | `--image-credential-provider-config` | the same | Where a GKE node keeps its image sign-in settings |
| `image_credential_provider_bin_dir` | `--image-credential-provider-bin-dir` | the same | Where the node keeps the program that signs in |
| `push_secret` | | `--push-secret`, its default | `tenir-registry-push`, in `tenir-system` |
| `read_secret` | | `--read-secret` | `tenir-registry-read`, in `tenir-system` |
| `snapshot_secret` | | `--snapshot-secret` | `snapshot-keys`, in `ate-system` |

Snapshots through Cloud Storage's S3 interface fail today with `403 SignatureDoesNotMatch`, in Agent Substrate's object-store plugin: see [tenir#184](https://github.com/tenir-dev/tenir/issues/184).

The test may run with a different `PATH`, so the kubeconfig names the plugin and the sign-in file by their full paths. Deploy on the machine that runs the test.

## Destroy

```bash
./destroy.sh
```

**Run it from the same checkout as the deploy.** OpenTofu keeps its list of what it made in `state/`, in that checkout and nowhere else. Without that folder, you have to remove everything by hand.

It asks first; a test session that is done runs `./destroy.sh --yes`. It removes the cluster, the registry, the bucket with its contents, the network, the service accounts and their keys, then `out/` and `state/`. It also removes the disks that the test's volumes leave behind, which GKE keeps when a cluster goes. If it stops part way, run it again.

## Cost

About **$0.42 an hour** with one node, or $0.32 if Google's [monthly credit](https://cloud.google.com/kubernetes-engine/pricing) for one zonal cluster is free to use. With [two nodes](#two-nodes), about **$0.44 an hour**, or $0.34 with the credit. Checked on 2026-12-02, and for two nodes on 2026-12-09:

| What | One node, $ per hour | Two nodes, $ per hour | Source |
| --- | --- | --- | --- |
| Cluster fee | 0.10 | 0.10 | [GKE pricing](https://cloud.google.com/kubernetes-engine/pricing) |
| The nodes, on demand | 0.268, one `e2-standard-8` | 0.268, two `e2-standard-4` at 0.134 | A price list by a third party, for [`e2-standard-8`](https://gcloud-compute.com/e2-standard-8.html) and [`e2-standard-4`](https://gcloud-compute.com/e2-standard-4.html): Google's own page could not be read by a script |
| A 100 GB disk for each node, and the test's volumes, about 20 GB | 0.016 | 0.030 | Assumed: $0.10 a GB each month |
| Agent Substrate's database, 500 GiB of `pd-standard` | 0.027 | 0.027 | Assumed: $0.04 a GB each month |
| A public address for each node | 0.005 | 0.010 | Assumed |
| Registry, bucket and traffic | under 0.01 | under 0.01 | Assumed: 5 GB of images, kept for hours |

These are prices for `us-central1`. Other regions cost more. Spot nodes cost roughly half as much or less, and their price moves.

## Why it is built this way

- **Room.** Tenir needs about 6 CPUs and 8 GiB free. [GKE keeps](https://docs.cloud.google.com/kubernetes-engine/docs/concepts/plan-node-sizes) 90m of the 8 CPUs (6% of the first, 1% of the second, 0.5% of the next two, 0.25% of the last four) and about 2.2 GiB of the 32, and its own pods ask for some of the rest; logging and monitoring are off to leave more. On 2026-12-02, in `europe-west1-b` with GKE 1.37.2, `deploy.sh` measured 7.2 CPUs and 28 GiB free. It measures again on every deploy, on each node and in total, and warns below 6 CPUs or 8 GiB in total, or when no node has room for Agent Substrate's database. For two nodes, see [Two nodes](#two-nodes).
- **Kubernetes 1.37, Rapid channel.** Agent Substrate v1.0.0 supports 1.36 and 1.37, and Google's setup for it on GKE [asks for 1.37](https://github.com/ai-on-gke/substrate-gke/blob/main/docs/manual-gke-setup.md). On 2026-12-02 only Rapid offers it.
- **Dataplane V2.** It enforces network policies, the only guard of AX's server.
- **Registry access for `atelet`.** Agent Substrate's node agent signs in as its own workload, not as the node, so both may read the registry.
- **Node paths.** The two image sign-in paths are the ones in Agent Substrate v1.0.0's own manifests for GKE (`manifests/ate-install/atelet.yaml`). `deploy.sh` looks for them on every node, and found both on 2026-12-02.

## Troubleshooting

**`Caller does not have required permission to use project` (`USER_PROJECT_DENIED`).** The account of `gcloud auth application-default login` cannot use the project. It is often another of your Google accounts than the one `gcloud` itself uses: a new account's project is often named "My First Project", whichever account it belongs to, so check the project id. Sign both in as the owner, then check:

```bash
gcloud auth login <owner's email> --force --update-adc
gcloud auth application-default set-quota-project <project-id>
```

**`Key creation is not allowed on this service account` (`iam.disableServiceAccountKeyCreation`).** Your organization blocks keys. The deploy made everything but the keys, and the cluster already costs money. Someone with the role Organization Policy Administrator can allow keys in this project alone; an Organization Administrator can grant themselves that role first, and should remove it after:

```bash
gcloud resource-manager org-policies disable-enforce iam.disableServiceAccountKeyCreation --project=<project-id>
```

Then run `deploy.sh` again. The bucket's key can be refused for up to ten minutes after the registry's keys are accepted: run it again until it passes. Once the test is done and `destroy.sh` has run, block keys again:

```bash
gcloud resource-manager org-policies delete iam.disableServiceAccountKeyCreation --project=<project-id>
```

**`gke-gcloud-auth-plugin is needed`.** Homebrew's `gcloud` keeps the plugin in its own folder; the scripts look there too. Otherwise install it with `gcloud components install gke-gcloud-auth-plugin`.

## The EKS check

A workflow you run by hand, [`eks-check`](.github/workflows/eks-check.yml), answers one question: does Agent Substrate v1.0.1 come up on Amazon EKS 1.37 and take one gVisor sandbox through start, suspend and resume? It makes one small cluster with `eksctl`, installs Agent Substrate with upstream's own installer, measures, and always removes everything. Its files are in [`aws/eks-check/`](aws/eks-check/).

It answers four unknowns, each with yes, no or not measured and the line of evidence, in the run's summary:

1. Do the node's kernel and settings suit the sandboxes? Linux 6.7 or newer, or 6.6.23 or newer, and `fs.inotify.max_user_instances` 65536 and `max_user_watches` 1048576.
2. Are network policies enforced? A deny-all policy must block a request that went through before it.
3. Does Agent Substrate's node agent, `atelet`, pull a private image from ECR as its own Kubernetes service account? The node's role may not pull from the check's repository, and a plain pod shows that the node itself is refused.
4. Does a suspend write a snapshot to a real S3 bucket, and a resume read it back? A second sandbox, made from a tag of the first one's snapshot, has never run on any node, so its memory can only come from the bucket.

The summary also gives the Kubernetes version, the `certificates.k8s.io` APIs the cluster serves, and what `tenir preflight` 0.9.0 says of the bare cluster. The output of each measuring command is in the run's artifact, `eks-check`, with the account's number taken out.

Upstream's manifests are GKE's in three places, so the check changes them before it installs and keeps the change as `substrate-changes.diff`: `atelet` mounts the node's credential provider from `/etc/eks/image-credential-provider`, the object-store plugins use S3 in place of GCS, and the router's `PodMonitoring`, a kind only GKE defines, is left out.

### Once, before the first run

1. **In an AWS account that holds nothing else**, deploy [`aws/eks-check/role.yaml`](aws/eks-check/role.yaml) with CloudFormation, in the region where the check will run. It makes the role the workflow takes, the five roles the cluster hands to its own parts, the permissions boundary those five carry, and a budget alarm that writes an email and stops nothing. The workflow's role can make and change no role: it only hands those five over, so a run can leave no new role, user or key behind. Say `CreateGitHubProvider=false` if the account already has GitHub's sign-in provider. The named roles need `CAPABILITY_NAMED_IAM`:

   ```bash
   aws cloudformation deploy --stack-name tenir-eks-check --template-file aws/eks-check/role.yaml \
     --capabilities CAPABILITY_NAMED_IAM --parameter-overrides BudgetEmail=<your email>
   ```

2. **Create the environment `eks-check`** in the repository's settings, before any branch holds the workflow: GitHub makes an environment that a workflow names first with no protection at all. Under "Deployment branches and tags", choose "Selected branches and tags" and add `main` alone. Add a required reviewer, and leave "Allow administrators to bypass configured protection rules" off. The role trusts that environment alone, by the repository's and its owner's numeric ids, so a repository of the same name made later does not match.
3. **Set one secret and one variable**, from the stack's outputs: the secret `EKS_CHECK_ROLE_ARN` on the environment `eks-check`, and the repository variable `EKS_CHECK_REGION`. The role's ARN is a secret only to keep the account's number out of this public repository's logs. The workflow holds no key: it takes the role through GitHub's OIDC sign-in.

### Run it

Actions, `eks-check`, Run workflow, with mode `check`. A reviewer approves the run. By our estimate, which no run has measured yet, it takes about an hour, of which `eksctl` takes about 20 minutes to make the cluster and 10 to 15 to remove it. One run at a time: a second waits for the first, and a third takes the waiting one's place.

### What it costs

About **$0.60 an hour**, so about $0.60 a run. This is an estimate from AWS's list prices for `us-east-1` as we know them, not checked against the price list and not yet measured by a run; other regions cost the same or more.

| What | $ per hour |
| --- | --- |
| The EKS cluster fee | 0.10 |
| One on-demand `m7i.2xlarge` node, 8 vCPUs, amd64 | about 0.40 |
| The node's 100 GB disk and Agent Substrate's 500 GiB database volume, both gp3 | about 0.07 |
| Public addresses, the bucket, the repository and traffic | under 0.02 |

There is no NAT gateway, since the node sits in a public subnet, and no load balancer.

### After a dead run

Teardown runs at the end of every run, even a failed one, then looks for what is left and fails if anything is. If a run was cancelled or timed out before its teardown finished, run the workflow again with mode `teardown-only`. It removes the cluster and its CloudFormation stacks, the Pod Identity associations, the disks the volumes left, the ECR repository and the bucket, emptied first. The roles stay, since the stack of `role.yaml` made them and they cost nothing: delete that stack when the account is no longer used for the check. A run with mode `check` refuses to start while the cluster, the bucket or the repository of an earlier run is still there.

## What is never pushed

Everything under `out/` and `state/` is secret: `state/` holds the keys too. `.gitignore` covers both folders, and key files by name. `./check.sh` verifies that and the code without any credentials, here and in the `validate` workflow.

## Contributing and security

Pull requests are welcome. Sign off each commit (`git commit -s`), as Tenir's [contributing guide](https://github.com/tenir-dev/tenir/blob/main/CONTRIBUTING.md) asks. Report a security problem privately, as Tenir's [security policy](https://github.com/tenir-dev/tenir/blob/main/SECURITY.md) says, never in a public issue.
