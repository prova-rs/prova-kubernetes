# Contract

This document states what `prova-kubernetes` guarantees to the projects that depend on it. It is
the package's spec.

Each normative statement carries a `<!-- claim: id -->` anchor. A proof in `proofs/` names the claims
it proves with `covers`. `prova attest` fails on a claim that no passing proof covers, and `prova
specs backfill` fails on a proof that no claim backs.

## What is proven where

The package has two halves:
- rendering charts, which needs no cluster;
- minting ServiceAccount tokens from a live cluster, behind a guard.

The proofs come in three groups:
- **`proofs/kubernetes_test.lua`** proves the render half. It is hermetic and needs only `helm`.
- **`proofs/token_test.lua`** proves the token half against a stubbed `kubectl`, so it needs only
  `openssl`.
- **`proofs/cluster_test.lua`** proves the token half against a real cluster: one disposable kind
  cluster per run. It needs `docker`, `kind`, `kubectl` and `openssl`, and skips where any is
  missing.

No proof touches a cluster it didn't create.

## The namespace

<!-- claim: namespace -->
`require("kubernetes")` returns a table with `helm.template`, `helm.template_argv`, `find`,
`preflight`, `token`, `capabilities.cluster` and `timeouts`.

## Rendering, with no cluster

<!-- claim: helm-template -->
`helm.template(opts)` runs `helm template` with no cluster and no kubeconfig, and returns the
rendered documents decoded, in order. It leaves out documents that render empty, and raises
carrying helm's own error when the render fails.

<!-- claim: helm-template-argv -->
`helm.template_argv(opts)` is the argv `helm.template` runs, with every option spelled as helm's
flag. `values` goes on stdin as YAML after every `values_files` entry, so it wins over them.

<!-- claim: find -->
`find(docs, where)` returns the documents that match every field of `where`: `kind`,
`apiVersion`, `name` and `namespace`. A document with empty or missing metadata counts as unnamed,
and never fails the search.

## Guarded ServiceAccount tokens

A **target** names one cluster:
- `context` (required);
- exactly one issuer pin:
  - `issuer`: the cluster's ServiceAccount issuer URL, compared exactly;
  - `issuer_match`: a POSIX extended regex the issuer must match in full;
  - `issuer_sha256`: the SHA-256, as hex, of the exact issuer URL;
- `key` (optional): one RFC 7638 thumbprint, or a list;
- `kubeconfig` (optional).

<!-- claim: token-pinned-argv -->
Every `kubectl` call names the target's `--context`, and `--kubeconfig` when the target sets one.
It never relies on the current context. Each call also carries `--request-timeout=30s`.

<!-- claim: token-bounded -->
Each `kubectl` call is cut off after `timeouts.kubectl` (default `"60s"`). An exec-plugin login
that prompts or hangs ends there with an error. It doesn't hang the run.

<!-- claim: token-guard-first -->
`token(target, opts)` checks the target and options first, and each of these raises before any
`kubectl` runs:
- an unknown key;
- a missing `context`, `namespace` or `service_account`;
- anything but exactly one issuer pin;
- an `issuer_sha256` that isn't 64 hex characters;
- an `issuer_match` that isn't a valid extended regex. So does a
target that pins only the default issuer, `https://kubernetes.default.svc.cluster.local`, without
a `key`, because every self-managed and kind cluster shares that issuer. A cluster that reports
that issuer to an `issuer_match` or `issuer_sha256` pin without a `key` is refused the same way,
before anything is minted. It then
runs `preflight(target)`, and creates nothing unless the guard passes.

<!-- claim: token-guard-issuer -->
`preflight(target)` reads `/.well-known/openid-configuration` with the context's own credentials.
If its `issuer` fails the target's pin, it raises `kubernetes: wrong cluster`. With `issuer`, the
error quotes both. With `issuer_match` or `issuer_sha256`, it names the reported issuer only by its
SHA-256, since those pins exist to keep the issuer out of view. An
answer that isn't JSON, or names no issuer, raises by name. So does a refused read, which names the
`system:service-account-issuer-discovery` role the identity needs. It returns `{ context, issuer,
jwks, thumbprints }`.

<!-- claim: token-guard-key -->
With `key` set, at least one key published at `/openid/v1/jwks` must have a pinned thumbprint.
Otherwise `preflight` raises `kubernetes: wrong cluster (or its signing key rotated)`, listing the
thumbprints it saw.

<!-- claim: token-mint -->
`token` mints with `kubectl create token <service_account> -n <namespace> --duration <duration>`,
plus one `--audience` per requested audience. `duration` defaults to `"1h"`. kubectl's refusal,
such as a duration under 10m, passes through.

<!-- claim: token-verified -->
Before returning, `token` verifies the token with prova-jwt:
- against the key set and issuer that `preflight` read;
- for the audiences the server set;
- with `sub` equal to `system:serviceaccount:<namespace>:<service_account>`.

It returns `token, claims`.

<!-- claim: token-no-leak -->
No error that `preflight` or `token` raises carries a token, and no `kubectl` argv contains one.

<!-- claim: token-mask -->
When `GITHUB_ACTIONS` is `"true"`, `token` writes `::add-mask::<token>` to stdout before returning,
so the job log hides it.

<!-- claim: capability-cluster -->
`capabilities.cluster(target)` is true when `preflight(target)` passes, and false otherwise, for any
reason: a wrong cluster, no session, or a timeout. A lane can put it in `must_run`.
