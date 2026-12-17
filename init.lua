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

local kubernetes = { helm = {}, capabilities = {}, timeouts = { kubectl = "60s", exec = "5m" },
  images = { debug = "busybox:1.37" } }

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

-- kubectl against the target only: its context and kubeconfig named, bounded twice over. A
-- streaming call (exec) drops --request-timeout, which would cut a long command off, and keeps
-- the wall-clock bound.
local function kubectl(target, args, opts)
  opts = opts or {}
  local timeout = opts.timeout or kubernetes.timeouts.kubectl
  local argv = { "kubectl", "--context", target.context }
  if target.kubeconfig then
    argv[#argv + 1] = "--kubeconfig"
    argv[#argv + 1] = target.kubeconfig
  end
  if not opts.streaming then argv[#argv + 1] = "--request-timeout=30s" end
  for _, a in ipairs(args) do argv[#argv + 1] = a end
  local ok, res = pcall(shell.run, argv, { timeout = timeout, stdin = opts.stdin })
  if not ok then
    if tostring(res):find("timed out", 1, true) then
      fail(string.format("kubectl on context %q timed out after %s (a login that prompts or hangs ends here)",
        target.context, timeout))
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

---------------------------------------------------------------------------------------------------
-- Read-only cluster reads. Everything below runs kubectl's `get` through `list` or `get`, and
-- nothing else: pods, node and wait are built on those two.

local READ_OPTS = { namespace = true, all_namespaces = true, selector = true, field_selector = true }
local WAIT_OPTS = { name = true, namespace = true, all_namespaces = true, selector = true, field_selector = true,
  condition = true, status = true, timeout = true, every = true }
local checked = {}
-- Namespaces k8s.namespace created in this run, and each target's cluster-scoped kinds.
local owned = {}
local cluster_kinds = {}
local function trimmed(s) return ((s or ""):gsub("^%s+", ""):gsub("%s+$", "")) end
local function scoped_ns(target, name) return target.context .. "\0" .. tostring(target.kubeconfig) .. "\0" .. name end

-- Preflight once per target per run: the reads below poll, and the guard need not repeat per poll.
local function guarded(target)
  check_target(target)
  local id = table.concat({ target.context, tostring(target.kubeconfig), tostring(target.issuer),
    tostring(target.issuer_match), tostring(target.issuer_sha256),
    type(target.key) == "table" and table.concat(target.key, ",") or tostring(target.key) }, "\0")
  if not checked[id] then
    kubernetes.preflight(target)
    checked[id] = true
  end
end

-- An argument that could be read as a kubectl flag is refused, whatever its source.
local function word(what, v)
  if type(v) ~= "string" or v == "" then fail(what .. " is a non-empty string") end
  if v:sub(1, 1) == "-" then fail(string.format("%s %q starts with '-', which kubectl would read as a flag", what, v)) end
  return v
end

local function check_opts(what, opts, allowed)
  if opts == nil then return {} end
  if type(opts) ~= "table" then fail(what .. " takes an options table") end
  for k in pairs(opts) do
    if not allowed[k] then fail(string.format("unknown %s option %s", what, tostring(k))) end
  end
  return opts
end

local function read(target, args, what)
  local res = kubectl(target, args)
  if not res:ok() then
    local err = refused(target, res)
    if err:find("NotFound", 1, true) or err:find("not found", 1, true) then return nil end
    if err:lower():find("forbidden", 1, true) then
      fail(string.format("context %q may not %s: its identity lacks RBAC for it", target.context, what))
    end
    fail(string.format("%s on context %q failed: %s", what, target.context, err))
  end
  local ok, body = pcall(json.decode, res.stdout)
  if not ok or type(body) ~= "table" then fail(string.format("%s on context %q answered no JSON", what, target.context)) end
  return body
end

--- One object, decoded, or nil when the cluster has none by that name.
function kubernetes.get(target, kind, name, opts)
  opts = check_opts("get", opts, { namespace = true })
  guarded(target)
  local args = { "get", word("kind", kind), word("name", name), "-o", "json" }
  if opts.namespace then
    args[#args + 1] = "-n"
    args[#args + 1] = word("namespace", opts.namespace)
  end
  return read(target, args, "get " .. kind .. " " .. name)
end

--- Every object of `kind` the selection matches, decoded.
--- opts: namespace | all_namespaces, selector (-l), field_selector (--field-selector).
function kubernetes.list(target, kind, opts)
  opts = check_opts("list", opts, READ_OPTS)
  if opts.namespace and opts.all_namespaces then fail("list takes namespace or all_namespaces, not both") end
  guarded(target)
  local args = { "get", word("kind", kind), "-o", "json" }
  if opts.namespace then
    args[#args + 1] = "-n"
    args[#args + 1] = word("namespace", opts.namespace)
  elseif opts.all_namespaces then
    args[#args + 1] = "-A"
  end
  if opts.selector then
    args[#args + 1] = "-l"
    args[#args + 1] = word("selector", opts.selector)
  end
  if opts.field_selector then
    args[#args + 1] = "--field-selector"
    args[#args + 1] = word("field_selector", opts.field_selector)
  end
  local body = read(target, args, "list " .. kind)
  return body and body.items or {}
end

--- A condition's status on any object: "True", "False", "Unknown", or nil when it has none.
function kubernetes.condition(obj, type_)
  if type(obj) ~= "table" or type(obj.status) ~= "table" then return nil end
  for _, c in ipairs(obj.status.conditions or {}) do
    if c.type == type_ then return c.status, c.reason end
  end
  return nil
end

--- One row per pod the selection matches: namespace, name, owner_kind, owner, phase, ready, restarts.
--- Without a namespace, the whole cluster.
function kubernetes.pods(target, opts)
  opts = check_opts("pods", opts, READ_OPTS)
  local sel = { selector = opts.selector, field_selector = opts.field_selector }
  if opts.namespace then sel.namespace = opts.namespace else sel.all_namespaces = true end
  local rows = {}
  for _, p in ipairs(kubernetes.list(target, "pod", sel)) do
    local meta, status = p.metadata or {}, p.status or {}
    local owner = (meta.ownerReferences or {})[1] or {}
    local restarts = 0
    for _, c in ipairs(status.containerStatuses or {}) do restarts = restarts + (c.restartCount or 0) end
    local row = { namespace = meta.namespace, name = meta.name, owner_kind = owner.kind, owner = owner.name,
      phase = status.phase, ready = kubernetes.condition(p, "Ready"), restarts = restarts }
    rows[#rows + 1] = setmetatable(row, { __index = {
      --- exec in this pod: opts.container, opts.timeout.
      run = function(self, argv, run_opts)
        run_opts = check_opts("run", run_opts, { container = true, timeout = true })
        return kubernetes.exec(target, { namespace = self.namespace, pod = self.name, container = run_opts.container },
          argv, { timeout = run_opts.timeout })
      end,
    } })
  end
  return rows
end

local function label(obj)
  local meta = obj.metadata or {}
  return meta.namespace and (meta.namespace .. "/" .. tostring(meta.name)) or tostring(meta.name)
end

--- Wait until a condition holds: on the object `opts.name`, or on every object a selection matches
--- (at least one). opts: name | namespace, all_namespaces, selector, field_selector; condition
--- (required); status (default "True"); timeout (default "5m"); every (default "10s"). On timeout,
--- the error names what has not got there and its last status.
function kubernetes.wait(target, kind, opts)
  opts = check_opts("wait", opts, WAIT_OPTS)
  word("condition", opts.condition)
  local want, timeout, every = opts.status or "True", opts.timeout or "5m", opts.every or "10s"
  local behind, broke
  local function poll()
    local objs
    if opts.name then
      local one = kubernetes.get(target, kind, opts.name, { namespace = opts.namespace })
      objs = one and { one } or {}
      if not one then behind = { kind .. " " .. opts.name .. " does not exist" } return false end
    else
      objs = kubernetes.list(target, kind, { namespace = opts.namespace, all_namespaces = opts.all_namespaces,
        selector = opts.selector, field_selector = opts.field_selector })
      if #objs == 0 then behind = { "no " .. kind .. " matches" } return false end
    end
    behind = {}
    for _, o in ipairs(objs) do
      local st, reason = kubernetes.condition(o, opts.condition)
      if st ~= want then
        behind[#behind + 1] = string.format("%s: %s=%s%s", label(o), opts.condition, tostring(st), reason and (" (" .. reason .. ")") or "")
      end
    end
    return #behind == 0
  end
  -- prova.retry treats a raise as "not yet", so a read that fails outright (forbidden, the wrong
  -- cluster, an unknown kind) stops the wait here and is raised as itself, not polled to a bare
  -- timeout.
  local function settled()
    local ok, done = pcall(poll)
    if ok then return done end
    broke = done
    return true
  end
  local ok = pcall(prova.retry, settled, { timeout = timeout, every = every })
  if broke ~= nil then error(broke, 0) end
  if not ok then
    local shown = {}
    for i = 1, math.min(#(behind or {}), 10) do shown[i] = behind[i] end
    fail(string.format("%s %s=%s not reached within %s: %s%s", kind, opts.condition, want, timeout,
      table.concat(shown, "; "), #(behind or {}) > 10 and string.format(" (and %d more)", #behind - 10) or ""))
  end
end

--- A Node, as the API answers it, or nil. Its fields are that snapshot; its methods read live:
---   n:condition(type)          from the snapshot
---   n:pods(opts)               k8s.pods with spec.nodeName=<node> always joined in
---   n:wait(opts)               k8s.wait on this node
---   n:wait("pod", opts)        k8s.wait on the pods on this node
function kubernetes.node(target, name)
  local n = kubernetes.get(target, "node", name)
  if not n then return nil end
  local on_node = "spec.nodeName=" .. name
  local function scoped(opts)
    local o = {}
    for k, v in pairs(opts or {}) do o[k] = v end
    o.field_selector = o.field_selector and (on_node .. "," .. o.field_selector) or on_node
    return o
  end
  local methods = {
    --- Run argv on the node itself, through the cluster (a privileged `kubectl debug node` pod
    --- that chroots into the host), in a namespace this run owns; returns stdout and removes the pod.
    run = function(_, argv, opts)
      opts = check_opts("run", opts, { namespace = true, image = true, timeout = true })
      local ns = opts.namespace
      if type(ns) ~= "table" or type(ns.name) ~= "string" or not owned[scoped_ns(target, ns.name)] then
        fail("a node's run starts a privileged debug pod: give it opts.namespace from k8s.namespace(ctx, target)")
      end
      if type(argv) ~= "table" or #argv == 0 then fail("run takes an argv table") end
      local args = { "debug", "node/" .. word("node", name), "-n", ns.name, "--profile=sysadmin",
        "--image=" .. word("image", opts.image or kubernetes.images.debug), "--", "chroot", "/host" }
      for _, a in ipairs(argv) do args[#args + 1] = tostring(a) end
      local res = kubectl(target, args)
      local said = (res.stdout or "") .. (res.stderr or "")
      if not res:ok() then fail(string.format("debug node %s on context %q failed: %s", name, target.context, first_line(said))) end
      local pod = said:match("pod (%S+) with container")
      if not pod then fail(string.format("debug node %s named no pod: %s", name, first_line(said))) end
      local finished, phase, code
      local waited = pcall(prova.retry, function()
        local p = kubernetes.get(target, "pod", pod, { namespace = ns.name })
        phase = p and p.status and p.status.phase
        local cs = p and p.status and (p.status.containerStatuses or {})[1]
        code = cs and cs.state and cs.state.terminated and cs.state.terminated.exitCode
        finished = phase == "Succeeded" or phase == "Failed"
        return finished
      end, { timeout = opts.timeout or kubernetes.timeouts.exec, every = "2s" })
      local logs = kubectl(target, { "logs", pod, "-n", ns.name })
      kubectl(target, { "delete", "pod", pod, "-n", ns.name, "--wait=false", "--ignore-not-found" })
      if not waited or not finished then
        fail(string.format("run on node %s did not finish within %s (pod %s/%s was %s)", name,
          opts.timeout or kubernetes.timeouts.exec, ns.name, pod, tostring(phase)))
      end
      if phase ~= "Succeeded" then
        fail(string.format("run on node %s exited %s:\n%s", name, tostring(code), trimmed((logs.stdout or "") .. (logs.stderr or ""))))
      end
      return trimmed(logs.stdout)
    end,
    condition = function(self, type_) return kubernetes.condition(self, type_) end,
    pods = function(_, opts) return kubernetes.pods(target, scoped(check_opts("pods", opts, READ_OPTS))) end,
    wait = function(_, kind_or_opts, opts)
      if type(kind_or_opts) == "string" then
        -- A name reads through get, which takes no field selector, so it could match an object on
        -- another node: on a node, wait(kind, ...) waits on a selection.
        if opts and opts.name ~= nil then
          fail("on a node, wait(kind, opts) waits on a selection, not a name: use k8s.wait with name, or a selector")
        end
        local o = scoped(check_opts("wait", opts, WAIT_OPTS))
        if not o.namespace then o.all_namespaces = true end
        return kubernetes.wait(target, kind_or_opts, o)
      end
      local o = {}
      for k, v in pairs(check_opts("wait", kind_or_opts, WAIT_OPTS)) do o[k] = v end
      o.name = name
      return kubernetes.wait(target, "node", o)
    end,
  }
  return setmetatable(n, { __index = methods })
end

---------------------------------------------------------------------------------------------------
-- Writes. Exactly two kinds: exec into a pod, and objects inside a namespace this run created
-- (which it deletes at scope end). Nothing here touches an object the run did not make.



local function write(target, args, what, opts)
  local res = kubectl(target, args, opts)
  if not res:ok() then
    local err = refused(target, res)
    if err:lower():find("forbidden", 1, true) then
      fail(string.format("context %q may not %s: its identity lacks RBAC for it", target.context, what))
    end
    fail(string.format("%s on context %q failed: %s", what, target.context, err))
  end
  return trimmed(res.stdout)
end

--- Run argv in a pod's container; returns its stdout, trimmed, and raises with its output on a
--- non-zero exit. where: { namespace, pod, container? }. opts.timeout defaults to timeouts.exec.
function kubernetes.exec(target, where, argv, opts)
  where = check_opts("exec", where, { namespace = true, pod = true, container = true })
  opts = check_opts("exec", opts, { timeout = true })
  if type(argv) ~= "table" or #argv == 0 then fail("exec takes an argv table") end
  guarded(target)
  local ns, pod = word("namespace", where.namespace), word("pod", where.pod)
  local args = { "exec", pod, "-n", ns }
  if where.container then
    args[#args + 1] = "-c"
    args[#args + 1] = word("container", where.container)
  end
  args[#args + 1] = "--"
  for _, a in ipairs(argv) do args[#args + 1] = tostring(a) end
  local res = kubectl(target, args, { streaming = true, timeout = opts.timeout or kubernetes.timeouts.exec })
  if not res:ok() then
    refused(target, res)
    fail(string.format("exec in %s/%s on context %q exited %s:\n%s", ns, pod, target.context, tostring(res.code),
      trimmed((res.stderr or "") .. (res.stdout or ""))))
  end
  return trimmed(res.stdout)
end


-- The kinds the cluster serves outside any namespace, read once per target.
local function cluster_scoped(target)
  local key = target.context .. "\0" .. tostring(target.kubeconfig)
  if not cluster_kinds[key] then
    local out = write(target, { "api-resources", "--namespaced=false", "--no-headers" }, "list cluster-scoped kinds")
    local kinds = {}
    for line in out:gmatch("[^\n]+") do
      local kind = line:match("(%S+)%s*$")
      if kind then kinds[kind] = true end
    end
    cluster_kinds[key] = kinds
  end
  return cluster_kinds[key]
end

local function documents(manifest)
  if type(manifest) == "string" then
    local ok, docs = pcall(yaml.decode_all, manifest)
    if not ok then fail("apply: the manifest is not YAML: " .. first_line(tostring(docs))) end
    return docs
  elseif type(manifest) == "table" and manifest.kind then
    return { manifest }
  elseif type(manifest) == "table" then
    return manifest
  end
  fail("apply takes a manifest: YAML text, one object, or a list of objects")
end

-- A DNS label: lowercase letters, digits and '-', starting and ending alphanumeric.
local function dns_label(s)
  return type(s) == "string" and s:match("^[a-z0-9][-a-z0-9]*$") ~= nil and s:sub(-1) ~= "-"
end

--- A namespace this run owns: created now (never an existing one adopted), deleted when `ctx`'s
--- scope ends. Returns { name, apply(manifest), delete() }; apply admits only namespaced objects
--- in it. opts: name_prefix (default "prova"), labels.
function kubernetes.namespace(ctx, target, opts)
  opts = check_opts("namespace", opts, { name_prefix = true, labels = true })
  if type(ctx) ~= "table" and type(ctx) ~= "userdata" then
    fail("namespace takes a context first: its scope deletes the namespace")
  end
  local prefix = opts.name_prefix or "prova"
  if not dns_label(prefix) or #prefix > 48 then
    fail("name_prefix is lowercase letters, digits and '-', at most 48 characters")
  end
  local labels = { ["app.kubernetes.io/managed-by"] = "prova-kubernetes" }
  for k, v in pairs(opts.labels or {}) do
    if type(k) ~= "string" or type(v) ~= "string" then fail("labels map strings to strings") end
    labels[k] = v
  end
  guarded(target)
  local suffix = {}
  for i = 1, 8 do suffix[i] = string.char(("a"):byte() + math.random(0, 25)) end
  local name = prefix .. "-" .. table.concat(suffix)
  write(target, { "create", "-f", "-" }, "create namespace " .. name,
    { stdin = json.encode({ apiVersion = "v1", kind = "Namespace", metadata = { name = name, labels = labels } }) })
  owned[scoped_ns(target, name)] = true
  ctx:defer(function()
    local res = kubectl(target, { "delete", "namespace", name, "--wait=false", "--ignore-not-found" })
    if not res:ok() then
      io.stderr:write(string.format("kubernetes: could not delete namespace %s on context %q: %s\n", name, target.context,
        first_line(res.stderr)))
    end
  end)

  local ns = { name = name }
  --- Apply a manifest into this namespace: namespaced objects only, none naming another namespace.
  function ns:apply(manifest)
    local docs = documents(manifest)
    local scoped = cluster_scoped(target)
    for i, d in ipairs(docs) do
      if type(d) ~= "table" or type(d.kind) ~= "string" then fail(string.format("apply: document %d has no kind", i)) end
      if scoped[d.kind] then
        fail(string.format("apply: %s is cluster-scoped; a namespace's apply takes namespaced objects only", d.kind))
      end
      local meta = type(d.metadata) == "table" and d.metadata or {}
      if meta.namespace ~= nil and meta.namespace ~= name then
        fail(string.format("apply: %s %s names namespace %s, not %s", d.kind, tostring(meta.name), tostring(meta.namespace), name))
      end
    end
    return write(target, { "apply", "-n", name, "-f", "-" }, "apply into " .. name, { stdin = yaml.encode_all(docs) })
  end
  --- Delete it now, without waiting; the scope's deletion then finds nothing to do.
  function ns:delete()
    write(target, { "delete", "namespace", name, "--wait=false", "--ignore-not-found" }, "delete namespace " .. name)
  end
  return ns
end

--- The `cluster` capability: `preflight(target)` passes.
function kubernetes.capabilities.cluster(target)
  return (pcall(kubernetes.preflight, target))
end

return kubernetes
