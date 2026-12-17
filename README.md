# prova-kubernetes

Kubernetes for [Prova](https://github.com/prova-rs/prova): render charts with no cluster, and mint
guarded ServiceAccount tokens from a live one.

In Prova a **package** is one `prova.toml`-rooted unit; it can act as a **plugin** (exports a
namespace) and a **suite** (runs its own proofs). This repo is such a package — author the plugin in
`init.lua`, prove it in `proofs/`, ship both.

## Use it


Declare it in your project's `prova.toml`, pinned to a released tag:

```toml
[dependencies]
kubernetes = { git = "https://github.com/prova-rs/prova-kubernetes", tag = "v1" }
```

Then `require` it in a test.

## Render checks with no cluster

`helm.template` runs `helm template` and returns the rendered documents decoded, so a check on what
a chart renders is a shape match that runs in seconds, not a grep behind a cluster's setup:

```lua
local k8s = require("kubernetes")

prova.test("the etcd StatefulSet carries its quota flag", { requires = { "helm" } }, function(t)
  local docs = k8s.helm.template{ chart = "./chart", values = { quotaBytes = 8589934592 } }
  local sts = k8s.find(docs, { kind = "StatefulSet", name = "release-etcd" })[1]
  t:expect(sts):matches({
    spec = { template = { spec = { containers = { { args = { "--quota-backend-bytes=8589934592" } } } } } },
  })
end)

prova.test("no policy is rendered by default", { requires = { "helm" } }, function(t)
  local docs = k8s.helm.template{ chart = "./chart" }
  t:expect(#k8s.find(docs, { apiVersion = "kyverno.io/v1" })):equals(0)
end)
```

`:matches` with a table checks a subset: every field the shape names must be there, and a mismatch
names its path. The same pattern reads a live cluster: `kubectl get -o yaml`, then `yaml.decode`, then
`:matches(shape)`.

Options: `chart` (required), `release` (default `"release"`), `namespace`, `values` (a table, passed
as YAML after `values_files`, so it wins), `values_files`, `set`, `show_only`, `kube_version`,
`api_versions`, `include_crds`, `cwd`, `timeout` (default `"120s"`), `helm` (the binary).
`helm.template_argv(opts)` returns the argv without running it. `find(docs, where)` filters by `kind`,
`apiVersion`, `name` and `namespace`.

## Mint a guarded ServiceAccount token

`token` mints a short-lived token through the TokenRequest API, the call `kubectl create token`
makes. It only does so once `preflight` has confirmed that the context reaches the cluster you
pinned. A kubeconfig that also holds other clusters' contexts, such as a customer's production
cluster, can't be minted against by a typo, a stale current-context or a renamed context.

Pin the cluster once, in your project's local package, and nowhere else:

```lua
local k8s = require("kubernetes")

local playground = {
  context = "playground",                                          -- every kubectl call names it
  issuer  = "https://eastus.oic.prod-aks.azure.com/<tenant>/<id>/", -- compared exactly
}

local token, claims = k8s.token(playground, {
  namespace = "kube-system", service_account = "node-joiner", duration = "1h",
})
```

**Pinning the issuer without writing it down:** an AKS issuer URL carries the Azure tenant and
cluster IDs. To keep those out of a public repo, use one of these instead of `issuer`:
- `issuer_match`: a POSIX extended regex the issuer must match in full, for example
  `https://westus2\.oic\.prod-aks\.azure\.com/[0-9a-f-]{36}/00000000-1111-[0-9a-f-]+/`. Keep it specific
  enough to match only your cluster. A pattern that matches any AKS cluster in a region matches
  every customer cluster in that region too.
- `issuer_sha256`: the SHA-256, as hex, of the exact issuer URL. It's as strict as `issuer`, and
  reveals nothing.

With either one, a refusal names the issuer the cluster reported only by its SHA-256.

**The guard:**
- `preflight` reads the cluster's `/.well-known/openid-configuration` with the context's own
  credentials, and refuses unless its `issuer` is the pinned one.
- On AKS, EKS and GKE the issuer URL is unique per cluster and survives signing-key rotation.
- Self-managed and kind clusters all default to `https://kubernetes.default.svc.cluster.local`.
  For those, also pin `key`: the RFC 7638 thumbprint of a signing key, or a list of them. The
  matching key changes whenever the cluster rotates it. A target that pins only that default
  issuer is refused.

**Before returning:**
- `token` verifies the token with [prova-jwt](https://github.com/prova-rs/prova-jwt) against the
  cluster's published keys, its issuer, the audiences the server set, and
  `sub = system:serviceaccount:<namespace>:<service_account>`.
- It returns `token, claims`.
- In GitHub Actions it writes `::add-mask::` first.
- No error ever carries the token.

**What the identity needs:**
- `create` on `serviceaccounts/token` for that ServiceAccount.
- Read access to the issuer discovery URLs, which the `system:service-account-issuer-discovery`
  role grants. By default Kubernetes binds that role only to ServiceAccounts, so a user or CI
  identity may need a binding. The error says so when the read is refused.

**Bounded:** every kubectl call carries `--request-timeout=30s` and is cut off after
`timeouts.kubectl` (default `"60s"`). So an exec-plugin login that prompts or hangs ends with an
error instead of hanging the run.

**In a lane:** `k8s.capabilities.cluster(target)` is true when the guard passes. Declare it in
`[capabilities]` and put it in a lane's `must_run`, so a lane that needs the cluster fails loudly
where it's unreachable.

## Read a live cluster

The same pinned target reads the cluster. The reads are read-only by construction: they run
`kubectl get` and nothing else, after the target's preflight, which runs once per target per run.

```lua
local n = k8s.node(target, "aks-flex-1")               -- the Node, or nil
n.status.nodeInfo.kubeletVersion                        -- fields: the snapshot
n:condition("Ready")                                    -- "True" | "False" | "Unknown" | nil
n:wait{ condition = "Ready", timeout = "5m" }           -- live
n:pods{ namespace = "kube-system" }                     -- live; always scoped to this node
n:wait("pod", { namespace = "kube-system", selector = "k8s-app=cilium", condition = "Ready" })

k8s.get(target, "configmap", "kube-root-ca.crt", { namespace = "kube-system" })
k8s.list(target, "node", { selector = "kubernetes.azure.com/mode=system" })
k8s.pods(target, { selector = "app=web" })              -- summary rows, cluster-wide
k8s.wait(target, "pod", { namespace = "web", selector = "app=web", condition = "Ready" })
```

**How they're layered:** `get` and `list` are the only reads that reach the cluster:
- `pods` is `list` over pods, summarized as `{ namespace, name, owner_kind, owner, phase, ready,
  restarts }`;
- `node` is `get`, with methods attached;
- `wait` polls `get` or `list`, and on timeout names each object still short of the condition,
  with its status and reason;
- a node's `pods` and `wait("pod", …)` join `spec.nodeName=<node>` into the caller's field selector.

To leave completed pods out of a wait, select them out:
`field_selector = "status.phase!=Succeeded"`.

## Write, narrowly: exec, and a namespace the run owns

Two kinds of write, and nothing else. A proof can exec into a pod, and create, fill and delete a
namespace it made itself. It never touches cluster-scoped objects or other namespaces.

```lua
local ns = k8s.namespace(ctx, target, { name_prefix = "netcheck" })   -- deleted when ctx's scope ends
ns:apply(manifest_yaml)                                 -- namespaced objects only, into ns.name
k8s.wait(target, "pod", { namespace = ns.name, selector = "app=probe", condition = "Ready" })

k8s.exec(target, { namespace = ns.name, pod = "probe" }, { "curl", "-s", "http://web" })
k8s.node(target, name):pods({ namespace = "kube-system", selector = "k8s-app=cilium" })[1]
  :run({ "cilium-dbg", "status", "-o", "json" })          -- a pod row is a runner

k8s.node(target, name):run({ "ip", "route" }, { namespace = ns })     -- on the node itself
```

**How each one is bounded:**
- **The namespace:** `k8s.namespace` uses `kubectl create`, so it never adopts an existing
  namespace. It labels it `app.kubernetes.io/managed-by: prova-kubernetes`, and deletes it at
  scope end.
- **`apply`:** refuses cluster-scoped kinds and objects that name another namespace, before
  anything reaches the cluster.
- **`exec`:** drops `--request-timeout`, which would cut a stream off, and is bounded by
  `timeouts.exec` (`"5m"`).
- **A node's `run`:** goes through the cluster (API server to kubelet), not ssh. It runs a
  privileged `kubectl debug node` pod (`--profile=sysadmin`, `chroot /host`), only in a namespace
  `k8s.namespace` made in this run, and removes the pod when it finishes.

## Develop

```bash
prova                        # run the self-test in proofs/ (hermetic by default)
prova plugin lint init.lua   # check the plugin conforms to the namespacing grammar
```


The **Test** workflow runs the self-test on every push; the **Release** workflow (dispatched
manually) tags the next version so consumers can pin `prova-rs/prova-kubernetes@vX.Y.Z`.

MIT licensed.

