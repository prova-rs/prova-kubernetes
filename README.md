# prova-kubernetes

Kubernetes helpers for [Prova](https://github.com/prova-rs/prova) that need no cluster.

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

## Develop

```bash
prova                        # run the self-test in proofs/ (hermetic by default)
prova plugin lint init.lua   # check the plugin conforms to the namespacing grammar
```


The **Test** workflow runs the self-test on every push; the **Release** workflow (dispatched
manually) tags the next version so consumers can pin `prova-rs/prova-kubernetes@vX.Y.Z`.

MIT licensed.

