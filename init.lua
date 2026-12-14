-- prova-kubernetes: Kubernetes helpers for Prova that need no cluster.
--
--   local k8s = require("kubernetes")
--   local docs = k8s.helm.template{ chart = "./chart", values = { replicaCount = 3 } }
--   local sts = k8s.find(docs, { kind = "StatefulSet", name = "release-etcd" })[1]
--   t:expect(sts):matches({ spec = { replicas = 3 } })
--
-- `helm.template` runs `helm template` (no cluster, no kubeconfig) and hands back the rendered
-- documents decoded, so a render check (a flag on a StatefulSet, "no policy of this kind rendered")
-- runs in seconds as a shape match instead of a grep behind a cluster's setup. Rows that call it
-- gate on `requires = { "helm" }`.

local kubernetes = { helm = {} }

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

return kubernetes
