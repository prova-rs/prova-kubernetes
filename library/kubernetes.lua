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

---@type { kubectl: string }       # each kubectl call's wall-clock bound, default "60s"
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

return kubernetes
