# Tenir test infrastructure

One command makes what you need on GCP to try [Tenir](https://github.com/tenir-dev/tenir) on a real cluster: a cluster, a registry and a bucket. Another command removes all of it. Tenir's maintainers use it for the onboarding test; anyone can use it to follow Tenir's [quickstart](https://github.com/tenir-dev/tenir/blob/main/docs/quickstart.md) on GKE.

| What | Details |
| --- | --- |
| A GKE cluster | Standard, in one zone, with one `e2-standard-8` node by default |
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

It shows the plan and asks before it makes anything; `--yes` skips the question. `PROJECT`, `REGION` and `ZONE` in the environment work too. `--spot` uses cheaper nodes that Google may stop at any time.

To change another default, such as the node's size, edit `variables.tf`. GKE retires old versions: if it refuses `kubernetes_version`, put a newer 1.37 version there.

At the end it checks the room left on the node, the kernel and the node's paths, and prints what it found. Read the warnings, if any.

## Use it with Tenir

`deploy.sh` ends by printing two lines, ready to copy: the `tenir onboard` command of Tenir's quickstart, and the maintainers' `suite/onboard.sh` test, which needs `<owner>/<name>`, the record repository, filled in. The same values are in `out/test-inputs.env`, as `name=value` lines a shell can `source`:

| Name | Goes to | What it is |
| --- | --- | --- |
| `kubeconfig` | `--kubeconfig` | The cluster's kubeconfig file |
| `context` | `--context` | Its context |
| `registry` | `--registry` | `<region>-docker.pkg.dev/<project>/<repository>` |
| `registry_auth_file` | `--registry-auth` | A Docker configuration that pushes |
| `registry_read_auth_file` | `--registry-read-auth` | A Docker configuration that only reads |
| `snapshot_endpoint` | `--snapshot-endpoint` | `https://storage.googleapis.com` |
| `snapshot_bucket` | `--snapshot-bucket` | The bucket |
| `snapshot_region` | `--snapshot-region` | Its region. Cloud Storage [accepts any value](https://docs.cloud.google.com/storage/docs/authentication/signatures) here and recommends this one. |
| `snapshot_keys_file` | `--snapshot-keys` | `AWS_ACCESS_KEY_ID=` and `AWS_SECRET_ACCESS_KEY=` |
| `image_credential_provider_config` | `--image-credential-provider-config` | Where a GKE node keeps its image sign-in settings |
| `image_credential_provider_bin_dir` | `--image-credential-provider-bin-dir` | Where the node keeps the program that signs in |

The test may run with a different `PATH`, so the kubeconfig names the plugin and the sign-in file by their full paths. Deploy on the machine that runs the test.

## Destroy

```bash
./destroy.sh
```

**Run it from the same checkout as the deploy.** OpenTofu keeps its list of what it made in `state/`, in that checkout and nowhere else. Without that folder, you have to remove everything by hand.

It asks first; a test session that is done runs `./destroy.sh --yes`. It removes the cluster, the registry, the bucket with its contents, the network, the service accounts and their keys, then `out/` and `state/`. It also removes the disks that the test's volumes leave behind, which GKE keeps when a cluster goes. If it stops part way, run it again.

## Cost

About **$0.39 an hour**, or $0.29 if Google's [monthly credit](https://cloud.google.com/kubernetes-engine/pricing) for one zonal cluster is free to use. Checked on 2026-12-02:

| What | $ per hour | Source |
| --- | --- | --- |
| Cluster fee | 0.10 | [GKE pricing](https://cloud.google.com/kubernetes-engine/pricing) |
| One `e2-standard-8`, on demand | 0.268 | [A price list by a third party](https://gcloud-compute.com/e2-standard-8.html): Google's own page could not be read by a script |
| 100 GB disk and the test's volumes, about 120 GB | 0.016 | Assumed: $0.10 a GB each month |
| One public address | 0.005 | Assumed |
| Registry, bucket and traffic | under 0.01 | Assumed: 5 GB of images, kept for hours |

These are prices for `us-central1`. Other regions cost more. Spot nodes cost roughly half as much or less, and their price moves.

## Why it is built this way

- **Room.** Tenir needs about 6 CPUs and 8 GiB free. [GKE keeps](https://docs.cloud.google.com/kubernetes-engine/docs/concepts/plan-node-sizes) 90m of the 8 CPUs (6% of the first, 1% of the second, 0.5% of the next two, 0.25% of the last four) and about 2.2 GiB of the 32, and its own pods ask for some of the rest; logging and monitoring are off to leave more. On 2026-12-02, in `europe-west1-b` with GKE 1.37.2, `deploy.sh` measured 7.2 CPUs and 28 GiB free. It measures again on every deploy and warns below 6 CPUs or 8 GiB.
- **Kubernetes 1.37, Rapid channel.** Agent Substrate v1.0.0 supports 1.36 and 1.37, and Google's setup for it on GKE [asks for 1.37](https://github.com/ai-on-gke/substrate-gke/blob/main/docs/manual-gke-setup.md). On 2026-12-02 only Rapid offers it.
- **Dataplane V2.** It enforces network policies, the only guard of AX's server.
- **Registry access for `atelet`.** Agent Substrate's node agent signs in as its own workload, not as the node, so both may read the registry.
- **Node paths.** The two image sign-in paths are the ones in Agent Substrate v1.0.0's own manifests for GKE (`manifests/ate-install/atelet.yaml`). `deploy.sh` looks for them on a node, and found both on 2026-12-02.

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

## What is never pushed

Everything under `out/` and `state/` is secret: `state/` holds the keys too. `.gitignore` covers both folders, and key files by name. `./check.sh` verifies that and the code without any credentials, here and in the `validate` workflow.

## Contributing and security

Pull requests are welcome. Sign off each commit (`git commit -s`), as Tenir's [contributing guide](https://github.com/tenir-dev/tenir/blob/main/CONTRIBUTING.md) asks. Report a security problem privately, as Tenir's [security policy](https://github.com/tenir-dev/tenir/blob/main/SECURITY.md) says, never in a public issue.
