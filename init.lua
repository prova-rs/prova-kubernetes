-- prova-kubernetes: Kubernetes for Prova. Render charts with no cluster, and mint guarded
-- ServiceAccount tokens from a live one.
--
--   local k8s = require("kubernetes")
--   local docs = k8s.helm.template{ chart = "./chart", values = { replicaCount = 3 } }
--   local sts = k8s.find(docs, { kind = "StatefulSet", name = "release-etcd" })[1]
--   t:expect(sts):matches({ spec = { replicas = 3 } })
--
--   local token = k8s.token({ context = "playground", issuer = "https://…/" },
--     { namespace = "kube-system", service_account = "node-joiner" })
--
-- `helm.template` runs `helm template` (no cluster, no kubeconfig) and hands back the rendered
-- documents decoded, so a render check (a flag on a StatefulSet, "no policy of this kind rendered")
-- runs in seconds as a shape match instead of a grep behind a cluster's setup. Rows that call it
-- gate on `requires = { "helm" }`.
--
-- `token` mints only after `preflight` has confirmed the context reaches the pinned cluster: its
-- ServiceAccount issuer, and optionally a signing key. docs/design/contract.md is the spec.

local kubernetes = { helm = {}, capabilities = {}, timeouts = { kubectl = "60s" } }

local function list(v)
  if v == nil then return {} end
  if type(v) == "table" then return v end
  return { v }
end

--- The `helm template` argv for `opts`, without running it: what `helm.template` runs, for a row
--- that checks the flags with no helm installed. `values` (a table) is not in the argv: it goes on
--- stdin as YAML, read by `-f -` after every `values_files` entry, so it wins over them, as a later
--- `-f` does in helm.
function kubernetes.helm.template_argv(opts)
  assert(type(opts) == "table" and type(opts.chart) == "string",
    "helm.template{ chart = <path or reference>, ... }: the chart is required")
  local argv = { opts.helm or "helm", "template", opts.release or "release", opts.chart }
  local function add(...) for _, a in ipairs({ ... }) do argv[#argv + 1] = a end end
  if opts.namespace then add("--namespace", opts.namespace) end
  for _, f in ipairs(list(opts.values_files)) do add("--values", f) end
  if opts.values ~= nil then add("--values", "-") end
  local keys = {}
  for k in pairs(opts.set or {}) do keys[#keys + 1] = k end
  table.sort(keys)
  for _, k in ipairs(keys) do add("--set", k .. "=" .. tostring(opts.set[k])) end
  for _, s in ipairs(list(opts.show_only)) do add("--show-only", s) end
  if opts.kube_version then add("--kube-version", opts.kube_version) end
  for _, v in ipairs(list(opts.api_versions)) do add("--api-versions", v) end
  if opts.include_crds then add("--include-crds") end
  return argv
end

--- Render `opts.chart` with `helm template` and return its documents, decoded, in order (an empty
--- document left out). Raises on a failed render, carrying helm's own error.
---
--- opts: chart (required: a path, or a reference helm can resolve); release (default "release");
--- namespace; values (a table, passed as YAML); values_files (paths); set (`{ ["a.b"] = v }`, as
--- `--set`); show_only (a template path or a list); kube_version; api_versions; include_crds;
--- cwd; timeout (default "120s"); helm (the binary, default "helm").
function kubernetes.helm.template(opts)
  local argv = kubernetes.helm.template_argv(opts)
  local run = { timeout = opts.timeout or "120s", cwd = opts.cwd }
  if opts.values ~= nil then run.stdin = yaml.encode(opts.values) end
  local res = shell.run(argv, run)
  if not res:ok() then
    error("helm template " .. opts.chart .. " failed (exit " .. tostring(res.code) .. "):\n"
      .. (res.stderr ~= "" and res.stderr or res.stdout), 2)
  end
  -- An empty document (a template that rendered only a comment) decodes to `json.null`.
  local docs = {}
  for _, doc in ipairs(yaml.decode_all(res.stdout)) do
    if doc ~= json.null then docs[#docs + 1] = doc end
  end
  return docs
end

--- The documents in `docs` that match every field of `where`: `kind`, `apiVersion`, `name` and
--- `namespace` (the last two read from `metadata`). An empty `where` matches every document.
function kubernetes.find(docs, where)
  where = where or {}
  local found = {}
  for _, doc in ipairs(docs) do
    -- An empty `metadata:` decodes to json.null, which is truthy: anything not a table reads as {}.
    local meta = type(doc) == "table" and type(doc.metadata) == "table" and doc.metadata or {}
    if type(doc) == "table"
      and (where.kind == nil or doc.kind == where.kind)
      and (where.apiVersion == nil or doc.apiVersion == where.apiVersion)
      and (where.name == nil or meta.name == where.name)
      and (where.namespace == nil or meta.namespace == where.namespace) then
      found[#found + 1] = doc
    end
  end
  return found
end

---------------------------------------------------------------------------------------------------
-- Guarded ServiceAccount tokens

local TARGET_KEYS = { context = true, issuer = true, issuer_match = true, issuer_sha256 = true, key = true,
  kubeconfig = true }
local ISSUER_PINS = { "issuer", "issuer_match", "issuer_sha256" }
local TOKEN_OPTS = { namespace = true, service_account = true, duration = true, audience = true }
local DISCOVERY_ROLE = "system:service-account-issuer-discovery"
-- Every self-managed and kind cluster defaults to this issuer, so alone it identifies none of them.
local DEFAULT_ISSUER = "https://kubernetes.default.svc.cluster.local"

local function fail(msg)
  error("kubernetes: " .. msg, 0)
end

local function nonempty(v)
  return type(v) == "string" and v ~= ""
end

local function first_line(s)
  return ((s or ""):match("[^\n]+") or ""):gsub("%s+$", "")
end

-- Whether `issuer` matches the POSIX extended regex `pattern` in full. grep -E behaves alike on
-- macOS and Linux; Lua has no regex. The pattern is not secret, so it may ride in argv.
local function regex_full_match(pattern, issuer)
  local res = shell.run({ "grep", "-Eqx", "--", pattern }, { stdin = issuer .. "\n", timeout = "10s" })
  if res.code == 0 then return true end
  if res.code == 1 then return false end
  fail(string.format("issuer_match %q is not a valid extended regex: %s", pattern, first_line(res.stderr)))
end

local function check_target(target)
  if type(target) ~= "table" then fail("a target is a table: { context, issuer|issuer_match|issuer_sha256, key?, kubeconfig? }") end
  for k in pairs(target) do
    if not TARGET_KEYS[k] then fail("unknown target key " .. tostring(k)) end
  end
  if not nonempty(target.context) then fail("a target names its context") end
  local pins = {}
  for _, k in ipairs(ISSUER_PINS) do
    if target[k] ~= nil then
      if not nonempty(target[k]) then fail("target." .. k .. " is a non-empty string") end
      pins[#pins + 1] = k
    end
  end
  if #pins ~= 1 then
    fail("a target pins its cluster's ServiceAccount issuer with exactly one of issuer, issuer_match or issuer_sha256")
  end
  if target.issuer_sha256 and not target.issuer_sha256:match("^" .. string.rep("%x", 64) .. "$") then
    fail("issuer_sha256 is 64 hex characters: the SHA-256 of the issuer URL, exactly as the cluster reports it")
  end
  if target.issuer_match then regex_full_match(target.issuer_match, "") end
  if target.issuer and target.issuer:gsub("/+$", "") == DEFAULT_ISSUER and target.key == nil then
    fail(DEFAULT_ISSUER .. " is every self-managed cluster's default issuer; pin the cluster's signing key too (target.key)")
  end
end

-- Whether the cluster's reported issuer satisfies the target's pin. With issuer_match or
-- issuer_sha256 the reported issuer is never quoted in an error: those pins exist to keep it out
-- of view, so a refusal names its hash.
local function check_issuer(target, reported)
  local ok, pinned
  if target.issuer then
    ok, pinned = reported == target.issuer, string.format("the target pins %q", target.issuer)
  elseif target.issuer_match then
    ok, pinned = regex_full_match(target.issuer_match, reported), string.format("which does not match issuer_match %q", target.issuer_match)
  else
    ok, pinned = hash.sha256(reported) == target.issuer_sha256:lower(), "which does not match issuer_sha256 " .. target.issuer_sha256
  end
  if ok then return end
  local shown = target.issuer and string.format("%q", reported) or ("sha256 " .. hash.sha256(reported))
  fail(string.format("wrong cluster: context %q's issuer is %s, %s", target.context, shown, pinned))
end

-- kubectl against the target only: its context and kubeconfig named, bounded twice over.
local function kubectl(target, args)
  local argv = { "kubectl", "--context", target.context }
  if target.kubeconfig then
    argv[#argv + 1] = "--kubeconfig"
    argv[#argv + 1] = target.kubeconfig
  end
  argv[#argv + 1] = "--request-timeout=30s"
  for _, a in ipairs(args) do argv[#argv + 1] = a end
  local ok, res = pcall(shell.run, argv, { timeout = kubernetes.timeouts.kubectl })
  if not ok then
    if tostring(res):find("timed out", 1, true) then
      fail(string.format("kubectl on context %q timed out after %s (a login that prompts or hangs ends here)",
        target.context, kubernetes.timeouts.kubectl))
    end
    fail("kubectl on context " .. string.format("%q", target.context) .. " did not run: " .. first_line(tostring(res)))
  end
  return res
end

local function refused(target, res, what)
  local err = first_line(res.stderr ~= "" and res.stderr or res.stdout)
  if err:find("does not exist", 1, true) and err:lower():find("context", 1, true) then
    fail(string.format("context %q is not in the kubeconfig", target.context))
  end
  return err
end

local function get_raw(target, path)
  local res = kubectl(target, { "get", "--raw", path })
  if not res:ok() then
    local err = refused(target, res)
    if err:lower():find("forbidden", 1, true) then
      fail(string.format("context %q may not read %s: grant its identity the %s role (by default only ServiceAccounts hold it)",
        target.context, path, DISCOVERY_ROLE))
    end
    fail(string.format("reading %s on context %q failed: %s", path, target.context, err))
  end
  local ok, body = pcall(json.decode, res.stdout)
  if not ok or type(body) ~= "table" then
    fail(string.format("%s on context %q is not JSON", path, target.context))
  end
  return body
end

--- Confirm `target.context` reaches the pinned cluster: its ServiceAccount issuer, and with
--- `target.key`, a published signing key. Returns { context, issuer, jwks, thumbprints }.
function kubernetes.preflight(target)
  check_target(target)
  local jwt = require("jwt")
  local discovery = get_raw(target, "/.well-known/openid-configuration")
  if not nonempty(discovery.issuer) then
    fail(string.format("the discovery document on context %q names no issuer", target.context))
  end
  check_issuer(target, discovery.issuer)
  if discovery.issuer:gsub("/+$", "") == DEFAULT_ISSUER and target.key == nil then
    fail(DEFAULT_ISSUER .. " is every self-managed cluster's default issuer; pin the cluster's signing key too (target.key)")
  end
  local jwks = get_raw(target, "/openid/v1/jwks")
  if type(jwks.keys) ~= "table" then
    fail(string.format("/openid/v1/jwks on context %q is not a key set", target.context))
  end
  local thumbprints = {}
  for _, k in ipairs(jwks.keys) do
    local ok, tp = pcall(jwt.thumbprint, k)
    if ok then thumbprints[#thumbprints + 1] = tp end
  end
  if target.key ~= nil then
    local pinned = {}
    for _, p in ipairs(list(target.key)) do pinned[p] = true end
    local matched = false
    for _, tp in ipairs(thumbprints) do
      if pinned[tp] then matched = true end
    end
    if not matched then
      fail(string.format("wrong cluster (or its signing key rotated): context %q publishes keys [%s], the target pins [%s]",
        target.context, table.concat(thumbprints, ", "), table.concat(list(target.key), ", ")))
    end
  end
  return { context = target.context, issuer = discovery.issuer, jwks = jwks, thumbprints = thumbprints }
end

--- Mint a ServiceAccount token on the pinned cluster, verified before it is returned.
--- opts: namespace, service_account (required); duration (default "1h"); audience (string or list).
--- Returns token, claims.
function kubernetes.token(target, opts)
  check_target(target)
  if type(opts) ~= "table" then fail("token takes { namespace, service_account, duration?, audience? }") end
  for k in pairs(opts) do
    if not TOKEN_OPTS[k] then fail("unknown token option " .. tostring(k)) end
  end
  if not nonempty(opts.namespace) then fail("token needs a namespace") end
  if not nonempty(opts.service_account) then fail("token needs a service_account") end
  local jwt = require("jwt")
  local pre = kubernetes.preflight(target)

  local args = { "create", "token", opts.service_account, "-n", opts.namespace,
    "--duration", opts.duration or "1h", "-o", "json" }
  for _, a in ipairs(list(opts.audience)) do
    args[#args + 1] = "--audience"
    args[#args + 1] = a
  end
  local res = kubectl(target, args)
  if not res:ok() then
    fail(string.format("creating a token for %s/%s on context %q failed: %s",
      opts.namespace, opts.service_account, target.context, refused(target, res)))
  end
  local ok, request = pcall(json.decode, res.stdout)
  local token = ok and type(request) == "table" and type(request.status) == "table" and request.status.token
  if not nonempty(token) then
    fail(string.format("kubectl create token on context %q answered no TokenRequest", target.context))
  end
  local audiences = type(request.spec) == "table" and request.spec.audiences
  if type(audiences) ~= "table" or #audiences == 0 then
    fail(string.format("the TokenRequest on context %q names no audiences", target.context))
  end

  local vok, claims = pcall(jwt.verify, token, {
    jwks = pre.jwks, issuer = pre.issuer, audience = audiences,
    claims = { sub = "system:serviceaccount:" .. opts.namespace .. ":" .. opts.service_account },
  })
  if not vok then fail("the minted token does not verify: " .. tostring(claims)) end
  if os.getenv("GITHUB_ACTIONS") == "true" then
    io.stdout:write("::add-mask::" .. token .. "\n")
    io.stdout:flush()
  end
  return token, claims
end

--- The `cluster` capability: `preflight(target)` passes.
function kubernetes.capabilities.cluster(target)
  return (pcall(kubernetes.preflight, target))
end

return kubernetes
