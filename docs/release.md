# Release policy

Every job requires a self-hosted worker. A missing pool leaves the job queued.
Use disposable workers with a fresh filesystem and private Docker daemon.
Restrict runner groups to their intended repositories and trusted workflow
refs. Labels select capacity within those groups and do not grant access.

- Isolate public validation on `isolated-public-ci` with no internal network
  access, release credentials or persistent state.
- Build workload images on `runtime-image-build`. Publish reviewed images on
  `runtime-image-publish` and control images on `runtime-control-publish`.
- Stage candidates on `runtime-pack-stage`. Use `runtime-pack-verify` for
  read-only Linux and macOS verification, and `runtime-pack-release` for
  qualification. Only `runtime-pack-sign` signs the approved manifest.
  Keep the signer separate from builds, qualification and publication.
- Use Ubuntu 24.04 for Linux workers and macOS 26 for Darwin verification.
  Install the native dependencies before admitting a worker to a pool.

Pull-request workflows have read-only repository permissions and never receive
registry credentials. They validate contracts, lint shell, build changed matrix
entries without publishing, run native smoke tests for the host architecture,
and label any cross-architecture result as emulated.

Publication is restricted to the existing `runtime-release` environment and
the approved greenfield operator, `edhemphill` (user ID `1031878`). That operator
dispatches `main` and approves its protected jobs. The runtime verifier refuses
a rerun initiated by another user. The environment retains the pinned operator
as its sole required approver and permits that operator to approve its own
jobs. A second person is optional. Administrator bypass remains disabled,
and the verifier pins the environment identity and its exact main-only branch
policy. Image jobs rebuild a clean source revision, publish
by digest, and use GitHub OIDC to put build provenance beside the resulting OCI
manifest. Runtime-pack jobs verify that provenance before signing.

The separate ML-DSA-87 release-approval signature remains mandatory. Its key
must remain distinct from the pack-signing key, even when the approved operator
controls both roles. Every artifact digest, source revision, staging-run and
provenance check still applies. Source review and publication authorization are
separate; an approved source merge does not authorize uploading an unsigned
candidate or activating a release.

Dispatch candidate staging and workload publication from the revision being
reviewed. Their `source_sha` inputs must match the workflow commit. Both
workflows check this before checkout and use that commit for release tooling.

For workload publication, select `amd64`, `arm64`, or `both`. Each native
self-hosted build exercises the selected image offline and stages an OCI archive
with its source, platform, and the packaged runner's SHA-256 and SHA-512. Select
`verify_only` to exercise the build and save its evidence with read-only
permissions. The protected publisher authenticates the independently signed
ML-DSA-87 runner lock, checks every staged image and receipt, then publishes the
validated manifests by digest. A two-platform release indexes the exact tested
manifests. The publisher checks existing release tags for conflicts and reads
back every published digest before issuing the attested release report.

Tags are discovery aliases only. Runtime packs and handoff reports use immutable
OCI digests. A fork can publish images and keyless provenance under its own
identity but cannot issue an official Mitosu runtime-pack signature.

Do not claim byte-for-byte reproducibility or architecture support until CI has
produced the corresponding rebuild comparison or native smoke evidence.

The Runtime control preflight workflow checks the exact OpenShell commit in
`locks/openshell.json` on native Linux AMD64 and ARM64. It runs the release
TLS tests, builds the GNU supervisor and static musl sandbox, packages both
with the release Dockerfiles, compares the image contents to the staged
binaries, and runs each packaged executable with networking disabled.
The workflow runs on pull requests that change the lock or control image
workflows and uses read-only permissions. Protected publication repeats the
TLS and packaging checks on the same native self-hosted Linux runner
types and verifies registry digests. The index publisher runs on self-hosted
Linux AMD64. Both jobs require approval in the protected release environment.

## Runtime-pack release contract

The runtime-pack scripts implement the byte-level contract consumed by
`mitosuagent`:

- Both signing modes validate the exact `manifest.json` bytes against the
  schema-4 contract in `schemas/runtime-pack.schema.json`. The verifier
  rejects duplicate fields and requires SHA-512 alongside SHA-256 for each
  artifact and its optional compressed transport.
- `manifest.ml-dsa-87.sig` is a 4,627-byte ML-DSA-87 signature over
  `mitosu-runtime-pack-manifest-v1`, a zero byte, and the exact manifest bytes.
- `manifest.sig` is the lowercase-hex Ed25519 signature over the exact
  `manifest.json` bytes, without prehashing or JSON reformatting;
- schema 4 records the measured size, SHA-256, SHA-512, portable path, and
  executable bit for every bundled artifact. The compressed transport records
  its own size and both digests.
- every OCI input uses `repository@sha256:<digest>`;
- ACP workload image attestations match the agent's schema and are covered by
  the runtime-pack signature; and
- verification rehashes every artifact and rejects symlinks, undeclared files,
  path collisions, prefix overlap, signature changes, or handoff mismatches.

`scripts/sign-runtime-pack.sh` emits `release-handoff.json` with:

```json
{
  "schema_version": 1,
  "pack_id": "openshell-2026.10-linux-x86_64",
  "source": {
    "type": "https",
    "base_url": "https://downloads.example/mitosu/runtime/openshell-2026.10-linux-x86_64/"
  },
  "manifest_sha256": "<64 lowercase hex characters>",
  "public_key_hex": "<64 lowercase hex characters>"
}
```

Official new packs use an explicit GitHub Release download directory:
`https://github.com/mitosu-cloud/mitosu-runner-os-images/releases/download/runtime-pack-<pack_id>/`.
Schema 4 records each installed artifact's path, size, SHA-256, SHA-512 and
executable bit. The signed `transport` metadata carries the flat source path,
`zstd` compression type, compressed size and both digests. Build with
`--compression zstd` in
`scripts/assemble-runtime-pack.sh`. The source pack contains the compressed
payloads only; verification checks both representations. Each release asset
must be below GitHub's 2 GiB per-file limit.

The protected control-image workflow builds only the OpenShell revision in `locks/openshell.json`. Keep this revision aligned with the daemon's fork pin. The workflow tests the gateway and sandbox authentication paths on both Linux architectures, pulls each image by digest, and verifies its platform, source label, entrypoint, non-root user, and exact staged executable bytes before running its version command. The workflow runs both components with networking disabled and a read-only filesystem. It records the tested digests with the source revision, release identifier, and architecture. The workflows push each architecture manifest by digest. The publisher validates both proposed indexes against the smoke-test records before pushing either index by digest. It then fetches each index and compares its exact bytes before issuing the release report. The input and report field `release_tag` identify the report. Pull the images using its `index_reference` values.

Set `release` to `null` when selecting a new source revision. The repository
checks accept this pending state. Production signing requires the full report
for that revision. Download the report from the reviewed publication run.
With GitHub CLI and Docker Buildx available, prepare a candidate lock in a
separate file.

```sh
scripts/verify-runtime-image-provenance.sh --control-report report.json > proposed-lock.json
diff -u locks/openshell.json proposed-lock.json
```

The verifier checks both index references, verifies GitHub build provenance
by digest and matches each Linux AMD64 and ARM64 manifest to the digest
tested by the producer. It reads the child configurations by digest and
checks the platform, OpenShell repository and source revision. The command
prints the proposed lock only after both components pass. Compare the report
tag and attestation links with the reviewed workflow run before committing
the proposed contents to `locks/openshell.json`. The links are review aids.
The verifier establishes provenance independently through GitHub.

Supply the locked revision with `--openshell-source-revision` when assembling
the pack. Before signing, qualification matches the embedded driver revision
and both pack references to the reviewed lock and repeats the registry and
provenance checks. The daemon checks the signed revision before accepting
the pack or reopening it from its cache.

Production OpenShell packs must also contain
`openshell_driver_vm_provenance`. Protected validation requires provenance
schema 2, a clean source commit shared by the driver and its source-sensitive
embedded runtime, and an explicit fresh supervisor-bundle build. It locates
each declared compressed runtime payload inside the driver, verifies both its
compressed and expanded identity without executing candidate code, and
checks the actual platform and file type of the driver and embedded
components. The Linux sandbox, VM init and guest `umoci` must be static.
The supervisor and sandbox versions must identify the same source commit.
The supervisor must also contain the driver's
`--parent-liveness-stdin` contract. Reused or merely asserted embedded bytes are
rejected before the signing key is injected.

Build on native Apple Silicon or Linux AMD64 or ARM64. Use the OpenShell
checkout's pinned Rust toolchain, Zig and `cargo-zigbuild`, with `zstd` on
`PATH`. Supply a reviewed static Linux `umoci` for the guest and the reviewed libkrun
libraries for the OpenShell driver. On macOS, use signed `libkrun.dylib` and
`libkrunfw.5.dylib` from the native producer and set
`MITOSU_MACOS_APPLICATION_IDENTITY` to the Tlaloc Developer ID Application
identity. On Linux, supply `libkrun.so` and `libkrunfw.so.5` for the native
architecture. The separate VM host can have its own library build and binding.

```sh
python3 scripts/build-openshell-driver.py \
  --openshell-source "$OPENSHELL_CHECKOUT" \
  --libraries "$DRIVER_LIBKRUN_DIRECTORY" \
  --umoci "$UMOCI_BINARY" \
  --output "$DRIVER_OUTPUT"
```

The producer checks out the commit from `locks/openshell.json` in a temporary
directory with a fresh Cargo target directory. It fetches the locked
dependencies for the native host and the matching Linux musl guest, then
builds them offline using the locked source's supervisor bundle script.
Both guest binaries must be static. On Apple Silicon, the producer signs
the supervisor before embedding it and signs the final driver. It checks
all six embedded payloads on both platforms. Supply the resulting
`openshell-driver-vm` and `openshell-driver-vm-provenance.json` as the
`openshell_driver_vm` and `openshell_driver_vm_provenance` pack artifacts.
The subsequent protected workflow still checks the reviewed OCI references
and approved archive before signing the runtime pack.

Production packs include the OpenShell driver and the separate native
libkrun VM host and libraries. Include the scoped-sync binding for those
host and library bytes, and both attested Node and Python workload rootfs
images with their bindings. The embedded OpenShell libraries can use
a separate library build.

Set the protected workflow's `target_os` to `macos` for Apple Silicon.
Sign the native executables before assembling the pack so the bindings
identify the final bytes. Before the release signing job can run,
an Apple Silicon verifier checks the staged archive against both approved
hashes without running its payloads.
It requires a valid Tlaloc Developer ID Application signature and the
Hypervisor entitlement on both VM executables. It also checks the same
team's signature on the embedded supervisor, as well as standalone and
embedded `libkrun` and `libkrunfw`. Sign these components before compression
and embedding so the recorded hashes cover the bytes the hardened VM will load.
The verifier requests XML from `codesign` and requires the entitlement to be
boolean true. The native job also reads the packaged Node and Python ext4
filesystems using read-only `debugfs`. It compares each guest's image marker
with the attestation and checks the exact runner executable against the
ARM64 hybrid-transport lock. It also verifies the Linux ARM64 guest init is
a static executable with restricted permissions. The job
authenticates the rootfs bytes before inspection and never mounts the image
or runs guest code. Run `python3 scripts/verify-runner-images.py
verify-macos-rootfs /path/to/pack` with `zstd` and `debugfs` on PATH to
perform the same filesystem qualification during assembly.
For a local runner rehearsal, supply `--runner-lock /path/to/runner-candidate.json`
after verifying that lock against the staged OCI archive.

Set `target_os` to `linux` for AMD64 or ARM64. The qualification job runs
`verify-linux-rootfs /path/to/pack --runner-lock /path/to/verified-runner.json`
with the independently authenticated runner lock. It reads each ext4 image
without mounting it, checks the signed binding and marker, and verifies
that the packaged runner matches the locked hybrid-transport binary for
the selected architecture. It applies the same guest init checks for the
selected architecture. The signer uses one private copy of the
approved manifest for both detached signatures on either platform.

The agent authenticates transport bytes before bounded in-process expansion,
then verifies expanded bytes before atomic publication. Its storage admission
covers all expanded files plus the largest temporary compressed file and
metadata. Expansion accepts one zstd frame and a window no larger than 64 MiB.
No decompressor executable or resident service is needed on the agent machine.

GitHub public downloads may follow at most three HTTPS redirects, exclusively
to `release-assets.githubusercontent.com` or `objects.githubusercontent.com`.
Credentials, custom ports, login destinations, mutable `latest` aliases and
other redirect hosts are refused. Generic HTTPS directories keep redirects
disabled. Public consumers require no GitHub token. Existing schema 1/2 raw
packs and installer-owned absolute directories remain supported. Historical
Pages deployments remain untouched by this workflow; keep them available for
already-pinned configurations.

## Protected release environment

Use the existing GitHub environment `runtime-release` (ID `24126755831`) in
this public repository. Keep its custom deployment policy restricted to the
existing `main` branch policy (ID `62842762`, type `branch`) and administrator
bypass disabled. Keep `edhemphill` (user ID `1031878`, type `User`) as the sole
required approver and disable **Prevent self-review**. This preserves explicit
operator approval while allowing the same person to dispatch and approve;
a second reviewer is optional. The verifier rejects a different environment,
extra allowed branches, tag policies, a different required approver, another
dispatcher or another rerun author. Apply this live
policy only as part of an explicitly authorized release activation; the source
change alone does not modify the environment or publish artifacts.

The runner and workload image publishers and the runtime-pack signer verify
these settings before they handle registry credentials or signing keys.
Enable immutable releases in the repository settings. The runtime-pack workflow
checks that setting before it accepts a candidate. Provision both signing
secrets in the protected environment.

- environment secret `MITOSU_RUNTIME_PACK_SIGNING_KEY_PEM`, containing one
  persistent Ed25519 private key in PEM form.
- environment secret `MITOSU_RUNTIME_PACK_ML_DSA_87_SIGNING_KEY_PEM`, containing the independently generated ML-DSA-87 private key in PEM form.

The Linux validation, signing and publication jobs build the same checksum-pinned
OpenSSL release as repository CI in their private runner directories. Each job
checks that its executable can sign and verify with ML-DSA-87 before use. Set `MITOSU_RUNTIME_PACK_ML_DSA_87_PUBLIC_KEY_B64` in both jobs to the base64-encoded DER SubjectPublicKeyInfo of the approved ML-DSA-87 public key. Provision that public key in the consuming daemon build.

The raw 32-byte Ed25519 public key is checked in as 64 lowercase
hexadecimal characters at `release/runtime-pack-ed25519-public-key.hex`. Changing
the trust pin therefore requires source review and a new exact source revision;
an environment administrator cannot silently replace the private key and pin
together.

Generate the key on a trusted administrative machine and keep an encrypted
offline backup before installing the environment secret:

```sh
umask 077
openssl genpkey -algorithm ED25519 -out mitosu-runtime-pack-signing-key.pem
openssl pkey -in mitosu-runtime-pack-signing-key.pem \
  -pubout -outform DER -out mitosu-runtime-pack-public.der
tail -c 32 mitosu-runtime-pack-public.der | od -An -v -tx1 | tr -d '[:space:]'
```

Install that hexadecimal value at
`release/runtime-pack-ed25519-public-key.hex` in the same reviewed change that
introduces or rotates the environment secret.

The protected signing job writes the keys to owner-only files in a
private temporary directory outside the candidate and unsets the
environment values. The signer requires regular mode-`0400` or
mode-`0600` private key files owned by the signing user, each with
one link. It validates artifacts against a private manifest snapshot,
checks the approved manifest digest and both approved public keys,
then signs the same manifest bytes with both keys. The signing job
removes its temporary key directory before packaging. Public outputs
contain only `manifest.json`, `ed25519-public-key.hex`,
`manifest.sig`, `manifest.ml-dsa-87.sig`, `release-handoff.json`, compressed payloads and `SHA256SUMS`.

Establishing or rotating the official key requires an application release
decision because each deployed runtime-pack configuration pins both the public
key and exact manifest digest. For rotation, create and back up a new key,
commit its public key through review and publish it in an application/configuration
release, wait for that release to reach the intended machines, then replace the
environment secret. Never reuse a pack ID or release tag across keys. If a
key may be compromised, delete the environment secret immediately, disable
the release workflows, remove affected pack configuration from managed
machines, and issue a new key and pack ID. Existing signatures have no online
revocation mechanism.

## Protected runtime-pack workflow

The unsigned candidate is a tar archive whose only top-level directory is
`pack/`. It can be produced from an assembled pack with:

```sh
COPYFILE_DISABLE=1 tar -C /path/to/parent -czf candidate.tar.gz pack
sha256sum candidate.tar.gz
sha512sum candidate.tar.gz
```

On macOS, the environment setting keeps AppleDouble metadata entries out
of the candidate while preserving the packaged bytes.

Upload that archive to a **draft** release and pass its API asset URL to
`.github/workflows/stage-runtime-pack-candidate.yml`,
`https://api.github.com/repos/mitosu-cloud/mitosu-runner-os-images/releases/assets/ASSET_ID`.
GitHub requires push-capable access to private draft assets. Only the existing
protected `runtime-release` staging job fetches them, with its `GH_TOKEN`
through `gh api` for an exact same-repository asset URL. The token is scoped
to the download step. Pass both reviewed digests as `candidate_sha256` and
`candidate_sha512`. Staging on a fresh self-hosted Linux ARM64 runner checks
the declared length and both digests before uploading the exact bytes as a
one-day, uncompressed Actions artifact. Both digests are part of the artifact
name. Qualification and assembly select it from the exact approved staging run.
Retain the draft on failure and remove it after the final runtime release
succeeds.

After staging succeeds, dispatch `.github/workflows/runtime-pack-release.yml`
with the exact source SHA, `runtime-pack-<pack_id>` release tag, successful
candidate staging run ID, both candidate digests, the independent ML-DSA-87
approval, and the explicit GitHub Release download directory URL for that tag.
The protected workflow requires schema 4, flat compressed source paths, and
individual payloads below 2 GiB. A read-only self-hosted Linux ARM64 job
validates the reviewed source, release inputs and repository tests first.
The read-only qualification job checks candidate bytes and OCI provenance
on the dedicated ARM64 runner. It rejects path traversal, links, special
files, undeclared files, size or mode mismatches,
mutable or local OCI references, missing `openshell_driver_vm`, missing
OpenShell control images, and missing attested `ubuntu-26.04-node` or
`ubuntu-26.04-python` images for the selected guest architecture.

The macOS ARM64 native verifier checks both the Node and Python ext4 images
and their matching binding artifacts. Each binding must name the exact OCI
image, guest architecture, marker digest, expanded rootfs digest and tool UID
and GID used by the daemon. A candidate with a missing or mismatched binding
stops before protected signing. Supply the binding as
`runner_rootfs_<image-id>_aarch64_binding` alongside the corresponding disk.

Before signing, verify the SLSA build provenance for each immutable image
against its producer workflow. Workloads use the runner OS publication workflow.
OpenShell control images use the control-image workflow in this repository or
the runtime-image workflow in the OpenShell fork. The pack verifier requires
the attestation certificate's source ref to be `refs/heads/main`, the branch
allowed by both `runtime-release` environments. Producers verify their own
attestations against the workflow path and exact workflow revision before
emitting a release report.

Qualification checks SHA-256 and SHA-512 of the staged candidate archive.
It verifies an independent ML-DSA-87 approval binding both archive digests,
the manifest SHA-512, the release tag, the source revision and the staging
run ID. It checks the approved workload image and guest filesystem contents,
then stages the qualified manifest.

After approval in the protected release environment, a fresh self-hosted
Ubuntu ARM64 signer downloads that manifest and verifies the independent
approval again. Both signing keys sign the same approved manifest bytes.
The signing job uploads the two detached signatures, the public Ed25519
pin and the release handoff.

A read-only assembly job verifies both original archive digests, installs
the detached signatures and verifies the complete pack. Assembly and
publication always use dedicated self-hosted ARM64 workers with the
`runtime-pack-publish` label, regardless of bundle size. Each asset
must fit the GitHub per-file limit. The reassembled bundle is retained
for publication retries. The publisher verifies approval, the runner-lock
proof and both manifest signatures before publishing. It regenerates
`SHA256SUMS` from its private copy for GitHub attestation.
After signature, approval and inventory verification, it generates a private
SHA-512 inventory covering every release asset, including `SHA256SUMS`.
The handoff must name the approved release URL. The publisher checks GitHub's
SHA-256 upload receipts and streams each authenticated draft asset through
SHA-512 verification before making the release immutable. It compares each
anonymous public download directly with the verified bytes using bounded
HTTPS-only GitHub asset redirects. Only a successful result removes the
transient signed-output Actions artifact. The publisher refuses existing
tags and drafts. After a failed publication it can remove only the draft ID
created by that attempt. A public verification failure leaves the immutable
release and failed workflow as
evidence; it does not claim successful installation qualification.

### Qualify the shared model workload

For the Mac and Linux model matrix, assemble the macOS runtime pack with the
published multi-platform workload index as the OCI reference. Before
signing a macOS runtime pack, the protected job requires one distinct
Linux ARM64 image and one Linux x86-64 image in each workload index. It
reads both platform images by the approved index digest. The ARM64 marker
must match the approved manifest hash. The x86-64 marker must match the
approved workload profile and the ARM64 image's source revision and lock
digest. Both runner binaries must match their platform's transport lock.
The job inspects stopped containers. Linux runtime packs continue to
verify their selected platform.

The cloud model matrix obtains this exact index reference from the
dual-signed manifest. Its Linux preflight compares the local image's
marker with the signed ARM64 workload claims and compares its runner
executable with the x86-64 binary in the runner lock.

Use `scripts/verify-runtime-pack.sh --include-manifest` when a caller needs
those authenticated workload claims. The receipt includes the manifest
snapshot used for both signature checks.

### Approve the locked runner image

Prepare a proposed lock from the staged OCI archive and the reviewed source
revision before publication:

```sh
python3 scripts/verify-runner-images.py inspect-candidate "$RUNNER_OCI_ARCHIVE" \
  --source-revision "$RUNNER_SOURCE_SHA" > runner-candidate.json
python3 scripts/verify-runner-images.py extract-archive-runner "$RUNNER_OCI_ARCHIVE" \
  "$RUNNER_ARCH" ./runner-smoke --runner-lock runner-candidate.json
./runner-smoke check-transport
```

Run the extraction and handshake on Linux for both `amd64` and `arm64` in
isolated qualification environments. The handshakes must emit the transport
profile in the proposed lock. Review the candidate and commit that exact
lock as `locks/runner.json` before approving it.

Use an offline ML-DSA-87 key distinct from both the runtime-pack signer and
the candidate approval authority. After reviewing the immutable runner index
and the transport checks on both architectures, sign the exact committed lock
against the qualified OCI archive:

```sh
scripts/runner-lock-proof.sh sign locks/runner.json "$RUNNER_OCI_ARCHIVE" \
  "$RUNNER_LOCK_PUBLIC_DER" "$RUNNER_LOCK_PRIVATE_PEM"
```

The command requires a schema 2 runner lock. It verifies the archive's OCI
index by SHA-256 and checks both SHA-256 and SHA-512 for each platform's
executable before signing. Set `MITOSU_RUNNER_LOCK_ML_DSA_87_PROOF_B64` to the printed
signature and `MITOSU_RUNNER_LOCK_ML_DSA_87_PUBLIC_KEY_B64` to the independently
provisioned public DER in unwrapped base64. Both are public repository variables
used by the protected signer and publisher. Keep the private key offline.

Dispatch **Promote approved runner image** from the release source revision.
Upload the original runner OCI archive to a draft release in this repository.
Set `source_sha` to the workflow commit containing the approved lock and
`candidate_asset_url` to the draft asset's exact GitHub API URL. Supply
`candidate_sha256` and `candidate_sha512` for the original OCI archive.
The `runtime-release` environment protects publication. The workflow
verifies both archive digests and the independent ML-DSA-87 lock proof
before copying the approved image by digest to GHCR. It verifies both
platform manifests after upload. A separate job pulls the image using
read-only package access and checks both binaries against the lock again.

Grant this workflow repository write access under **Manage Actions access**
for the `mitosurunner` GHCR package if it already exists. Native workload
jobs pull the same digest using the repository's read-only workflow token.
The package can retain its configured visibility.
[GitHub package access settings](https://docs.github.com/en/packages/learn-github-packages/configuring-a-packages-access-control-and-visibility)

On the authenticated OCI publishing host, supply those values as
`RUNNER_LOCK_PROOF_B64` and `RUNNER_LOCK_PIN_B64`. Supply the public candidate
approval and pack signing pins as `APPROVAL_PIN_B64` and `PACK_PIN_B64`.
Run `scripts/publish-runner-image.sh "$RUNNER_OCI_ARCHIVE"` with Skopeo and
the approved registry login. Save the digest-qualified reference it returns.
The publisher writes only that reference and verifies both platform manifests
after copying. A retry uses the same digest.

The signer checks the packaged workload bytes against the verified lock. The
publisher verifies the lock again and checks each signed workload reference
against it. Any lock edit requires fresh approval.

### Approve the exact runtime-pack candidate

Provision the approval authority's public DER as unwrapped base64 in the
repository variable `MITOSU_RUNTIME_PACK_APPROVAL_ML_DSA_87_PUBLIC_KEY_B64`.
The authority keeps its private key outside the workflow. The approval public
key and the runtime-pack ML-DSA-87 public key must differ. The workflow verifies
both pins using the existing ML-DSA-capable OpenSSL installation.

Dispatch the workflow from the reviewed source revision. The workflow requires
the requested source SHA to match its own revision before it checks out code.
On the approval host, verify the reviewed source revision, staging run and
image evidence. Extract the exact candidate archive locally with
`scripts/extract-runtime-pack-candidate.py` and validate the extracted pack
against that source with `scripts/validate-production-runtime-pack.sh`.
Compute SHA-256 and SHA-512 from the same archive. Then sign:

```sh
scripts/runtime-pack-approval.sh sign "$SOURCE_SHA" "$RELEASE_TAG" \
  "$CANDIDATE_RUN_ID" "$CANDIDATE_SHA256" "$CANDIDATE_SHA512" \
  "$EXTRACTED/pack/manifest.json" "$APPROVAL_PUBLIC_DER" "$APPROVAL_PRIVATE_PEM"
```

Pass the printed base64 as `approval_b64` in the release dispatch, together with
the candidate's run ID and both digests. Keep the original approval for a retry
with the same inputs. A different candidate, staging run, source or tag needs
a new approval.

## Publication gates

The signed release job must stop unless all of the following are available:

1. supported tool and OpenShell control images published as immutable
   `mitosu-cloud` GHCR digests with GitHub build provenance;
2. native smoke evidence for every declared architecture;
3. signed marker attestations for the selected Node and Python workload images;
4. a checksum-pinned and executable `openshell_driver_vm` input for each host
   target;
5. the protected Ed25519 and ML-DSA-87 signing keys, their configured public pins,
   an ML-DSA-87 candidate approval, and a separately signed runner image lock; and
6. compressed GitHub Release asset delivery verified anonymously, or an
   installer-owned absolute directory for explicitly local installation.

The workflow implements these gates but does not by itself claim a production
release exists. Each release record must identify the exact image, driver,
manifest, hosting, and qualification evidence produced by the successful run.
