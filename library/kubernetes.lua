---@meta kubernetes
--- prova-kubernetes: Kubernetes for Prova. Render charts with no cluster, and mint guarded
--- ServiceAccount tokens from a live one.
---
--- Editor-only type stub for `require("kubernetes")`: completion and signatures for consumers,
--- nothing at runtime. Kept in step with init.lua.

local kubernetes = {}

---@class kubernetes.TemplateOpts
---@field chart string               # a chart path, or a reference helm can resolve (required)
---@field release? string            # default "release"
---@field namespace? string
---@field values? table              # passed as YAML on stdin, after values_files, so it wins
---@field values_files? string|string[]
---@field set? table<string, any>    # `{ ["a.b"] = v }`, as `--set a.b=v`
---@field show_only? string|string[] # template paths, as `--show-only`
---@field kube_version? string
---@field api_versions? string|string[]
---@field include_crds? boolean
---@field cwd? string
---@field timeout? string            # default "120s"
---@field helm? string               # the binary, default "helm"

kubernetes.helm = {}

--- Render a chart with `helm template` (no cluster, no kubeconfig) and return its documents,
--- decoded, in order, an empty document left out. Raises on a failed render with helm's error.
--- Gate a row that calls it on `requires = { "helm" }`.
---@param opts kubernetes.TemplateOpts
---@return table[]
function kubernetes.helm.template(opts) end

--- The `helm template` argv `helm.template` runs for `opts`, without running it.
---@param opts kubernetes.TemplateOpts
---@return string[]
function kubernetes.helm.template_argv(opts) end

---@class kubernetes.Where
---@field kind? string
---@field apiVersion? string
---@field name? string       # metadata.name
---@field namespace? string  # metadata.namespace

--- The documents matching every field of `where`; an empty `where` matches all.
---@param docs table[]
---@param where? kubernetes.Where
---@return table[]
function kubernetes.find(docs, where) end

---@class kubernetes.Target
---@field context string            # the kube context; every kubectl call names it
---@field issuer? string            # the cluster's ServiceAccount issuer URL, compared exactly; or
---@field issuer_match? string      # a POSIX extended regex the issuer must match in full; or
---@field issuer_sha256? string     # the hex SHA-256 of the exact issuer URL (exactly one of the three)
---@field key? string|string[]      # RFC 7638 signing-key thumbprint(s); pin one where the issuer is not unique
---@field kubeconfig? string        # default: kubectl's own resolution

---@class kubernetes.TokenOpts
---@field namespace string
---@field service_account string
---@field duration? string          # default "1h"; Kubernetes refuses under 10m
---@field audience? string|string[] # default: the API server's audiences

---@class kubernetes.Preflight
---@field context string
---@field issuer string
---@field jwks table                # the cluster's published key set
---@field thumbprints string[]      # RFC 7638 thumbprints of its keys

---@type { kubectl: string, exec: string }   # wall-clock bounds: each kubectl call ("60s"); exec and a node's run ("5m")
kubernetes.timeouts = {}

--- Confirm `target.context` reaches the pinned cluster: its ServiceAccount issuer, and with
--- `target.key`, a published signing key. Raises `kubernetes: wrong cluster ...` otherwise.
---@param target kubernetes.Target
---@return kubernetes.Preflight
function kubernetes.preflight(target) end

--- Mint a ServiceAccount token on the pinned cluster after `preflight` passes, verified with
--- prova-jwt (key set, issuer, audiences, subject) before it is returned. Masked in a GitHub
--- Actions log. Returns the token and its verified claims.
---@param target kubernetes.Target
---@param opts kubernetes.TokenOpts
---@return string token
---@return table claims
function kubernetes.token(target, opts) end

kubernetes.capabilities = {}

--- The `cluster` capability: `preflight(target)` passes.
---@param target kubernetes.Target
---@return boolean
function kubernetes.capabilities.cluster(target) end

---@class kubernetes.Selection
---@field namespace? string
---@field all_namespaces? boolean   # list only; pods is cluster-wide without a namespace
---@field selector? string          # -l
---@field field_selector? string    # --field-selector

---@class kubernetes.WaitOpts: kubernetes.Selection
---@field name? string              # wait on this object; otherwise on every match (at least one)
---@field condition string          # e.g. "Ready"
---@field status? string            # default "True"
---@field timeout? string           # default "5m"
---@field every? string             # default "10s"

---@class kubernetes.PodRow
---@field namespace string
---@field name string
---@field owner_kind? string
---@field owner? string
---@field phase string
---@field ready? "True"|"False"|"Unknown"
---@field restarts integer
local PodRow = {}
--- `kubernetes.exec` in this pod.
---@param argv string[]
---@param opts? { container?: string, timeout?: string }
---@return string
function PodRow:run(argv, opts) end

---@class kubernetes.Node: table    # the Node as the API answers it (a snapshot); methods read live
local Node = {}
--- A condition's status (and reason) from this snapshot.
---@return string|nil status, string|nil reason
function Node:condition(type) end
--- `kubernetes.pods` with spec.nodeName=<this node> always joined into the field selector.
---@param opts? kubernetes.Selection
---@return kubernetes.PodRow[]
function Node:pods(opts) end
--- `wait(opts)` waits on this node; `wait(kind, opts)` on that kind scheduled on this node.
---@param kind_or_opts string|kubernetes.WaitOpts
---@param opts? kubernetes.WaitOpts
function Node:wait(kind_or_opts, opts) end
--- Run argv on the node itself through a privileged debug pod (chroot /host) in a namespace
--- `kubernetes.namespace` made in this run; returns stdout and removes the pod.
---@param argv string[]
---@param opts { namespace: kubernetes.Namespace, image?: string, timeout?: string }
---@return string
function Node:run(argv, opts) end

--- One object, decoded, or nil when the cluster has none by that name. Runs `kubectl get` only.
---@param target kubernetes.Target
---@param kind string
---@param name string
---@param opts? { namespace?: string }
---@return table|nil
function kubernetes.get(target, kind, name, opts) end

--- Every object of `kind` the selection matches, decoded.
---@param target kubernetes.Target
---@param kind string
---@param opts? kubernetes.Selection
---@return table[]
function kubernetes.list(target, kind, opts) end

--- One summary row per pod, cluster-wide unless a namespace is given (`list` over pods).
---@param target kubernetes.Target
---@param opts? kubernetes.Selection
---@return kubernetes.PodRow[]
function kubernetes.pods(target, opts) end

--- A condition's status ("True"|"False"|"Unknown") and reason on any object, or nil.
---@param obj table
---@param type string
---@return string|nil status, string|nil reason
function kubernetes.condition(obj, type) end

--- Wait until `condition` has `status` on the named object, or on every match of the selection.
---@param target kubernetes.Target
---@param kind string
---@param opts kubernetes.WaitOpts
function kubernetes.wait(target, kind, opts) end

--- The Node, or nil: its fields a snapshot, its methods live reads.
---@param target kubernetes.Target
---@param name string
---@return kubernetes.Node|nil
function kubernetes.node(target, name) end

---@type { debug: string }                   # the image a node's run uses, default "busybox:1.37"
kubernetes.images = {}

---@class kubernetes.Namespace
---@field name string
local Namespace = {}
--- Apply YAML text, one object or a list of objects into this namespace: namespaced kinds only,
--- none naming another namespace. Returns kubectl's output.
---@param manifest string|table
---@return string
function Namespace:apply(manifest) end
--- Delete it now (the scope's deletion then finds nothing).
function Namespace:delete() end

--- Run argv in a pod's container: stdout, trimmed; raises with the exit code and output.
---@param target kubernetes.Target
---@param where { namespace: string, pod: string, container?: string }
---@param argv string[]
---@param opts? { timeout?: string }
---@return string
function kubernetes.exec(target, where, argv, opts) end

--- A namespace this run owns: created fresh, deleted when ctx's scope ends.
---@param ctx prova.Context
---@param target kubernetes.Target
---@param opts? { name_prefix?: string, labels?: table<string, string> }
---@return kubernetes.Namespace
function kubernetes.namespace(ctx, target, opts) end

return kubernetes
