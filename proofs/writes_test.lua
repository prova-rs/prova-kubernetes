-- Self-test for prova-kubernetes's writes, offline tier: exec, scoped namespaces and a node's run,
-- against a kubectl double answering by argv. docs/design/contract.md, "What is proven where".

local k8s = require("kubernetes")
local C = "docs/design/contract.md#"
local ISSUER = "https://oic.example/tenant/cluster-w/"
local TARGET = { context = "cluster-w", issuer = ISSUER }

-- Replace shell.run: kubectl calls go to `answer(argv, line, opts)`; anything else runs for real.
local function fake_kubectl(t, answer)
  local real, calls = shell.run, {}
  shell.run = function(argv, opts)
    if type(argv) ~= "table" or argv[1] ~= "kubectl" then return real(argv, opts) end
    local line = table.concat(argv, " ")
    calls[#calls + 1] = { argv = argv, line = line, opts = opts or {} }
    local r
    if line:find("get --raw /.well-known/openid-configuration", 1, true) then
      r = { stdout = json.encode({ issuer = ISSUER }) }
    elseif line:find("get --raw /openid/v1/jwks", 1, true) then
      r = { stdout = json.encode({ keys = {} }) }
    else
      r = answer(argv, line, opts or {}) or { code = 0 }
    end
    return { code = r.code or 0, stdout = r.stdout or "", stderr = r.stderr or "", ok = function(self) return self.code == 0 end }
  end
  t:defer(function() shell.run = real end)
  return calls
end

local function find(calls, needle)
  for _, c in ipairs(calls) do if c.line:find(needle, 1, true) then return c end end
end

local function count(calls, needle)
  local n = 0
  for _, c in ipairs(calls) do if c.line:find(needle, 1, true) then n = n + 1 end end
  return n
end

local function refused(t, f, ...)
  local ok, err = pcall(f, ...)
  t:expect(ok, "refused"):is_false()
  return tostring(err)
end

local function recording_scope()
  local deferred = {}
  return { defer = function(_, fn) deferred[#deferred + 1] = fn end }, function()
    for i = #deferred, 1, -1 do deferred[i]() end
  end
end

local API_RESOURCES = "namespaces   ns   v1   false   Namespace\nclusterroles      rbac.authorization.k8s.io/v1   false   ClusterRole\nnodes   no   v1   false   Node\n"

prova.test("exec runs argv in a pod as kubectl exec, unbounded by --request-timeout, and raises with its output", { covers = C .. "writes-exec" }, function(t)
  local calls = fake_kubectl(t, function(_, line)
    if line:find(" exec ", 1, true) and line:find("fail", 1, true) then
      return { code = 3, stderr = "broke\ncommand terminated with exit code 3\n" }
    end
    return { stdout = "  out\n" }
  end)
  t:expect(k8s.exec(TARGET, { namespace = "ns1", pod = "p", container = "c" }, { "echo", "it's" })):equals("out")
  local c = find(calls, " exec ")
  t:expect(c.line):contains("exec p -n ns1 -c c -- echo it's")
  t:expect(c.line:find("--request-timeout", 1, true), "a stream is not cut at 30s"):is_nil()
  t:expect(c.opts.timeout):equals("5m")
  k8s.exec(TARGET, { namespace = "ns1", pod = "p" }, { "true" }, { timeout = "20s" })
  t:expect(calls[#calls].opts.timeout):equals("20s")
  local err = refused(t, k8s.exec, TARGET, { namespace = "ns1", pod = "p" }, { "fail" })
  t:expect(err):contains("exec in ns1/p on context \"cluster-w\" exited 3:")
  t:expect(err):contains("broke")
  refused(t, k8s.exec, TARGET, { namespace = "ns1", pod = "--all" }, { "true" })
  refused(t, k8s.exec, TARGET, { namespace = "ns1", pod = "p" }, {})
  refused(t, k8s.exec, TARGET, { namespace = "ns1", pod = "p", node = "x" }, { "true" })
end)

prova.test("a pod row runs argv as exec in that pod", { covers = C .. "writes-exec" }, function(t)
  local calls = fake_kubectl(t, function(_, line)
    if line:find(" get pod ", 1, true) then
      return { stdout = json.encode({ items = { { metadata = { namespace = "ns1", name = "web-1" }, status = { phase = "Running" } } } }) }
    end
    return { stdout = "hi\n" }
  end)
  local row = k8s.pods(TARGET, { namespace = "ns1" })[1]
  t:expect(rawget(row, "run"), "run is not a field"):is_nil()
  t:expect(row:run({ "echo", "hi" }, { container = "app" })):equals("hi")
  t:expect(calls[#calls].line):contains("exec web-1 -n ns1 -c app -- echo hi")
end)

prova.test("a namespace is created fresh with its labels and deleted when the scope ends", { covers = C .. "writes-namespace" }, function(t)
  local calls = fake_kubectl(t, function() return { stdout = "ok" } end)
  local scope, teardown = recording_scope()
  local ns = k8s.namespace(scope, TARGET, { name_prefix = "netcheck", labels = { team = "flex" } })
  t:expect(ns.name):matches("^netcheck%-[a-z]+$")
  local create = find(calls, " create -f -")
  t:expect(create, "created, never applied: an existing namespace is never adopted"):never():is_nil()
  local body = json.decode(create.opts.stdin)
  t:expect(body.kind):equals("Namespace")
  t:expect(body.metadata.name):equals(ns.name)
  t:expect(body.metadata.labels):equals({ ["app.kubernetes.io/managed-by"] = "prova-kubernetes", team = "flex" })
  t:expect(count(calls, "delete namespace"), "not deleted before the scope ends"):equals(0)
  teardown()
  t:expect(calls[#calls].line):contains("delete namespace " .. ns.name .. " --wait=false --ignore-not-found")
  refused(t, k8s.namespace, scope, TARGET, { name_prefix = "Bad_Prefix" })
  refused(t, k8s.namespace, scope, TARGET, { name_prefix = "trailing-" })
  refused(t, k8s.namespace, TARGET, { name_prefix = "x" })
end)

prova.test("apply admits only namespaced objects in its namespace, sent on stdin with -n", { covers = C .. "writes-namespace" }, function(t)
  local calls = fake_kubectl(t, function(_, line)
    if line:find("api-resources", 1, true) then return { stdout = API_RESOURCES } end
    return { stdout = "configmap/one created" }
  end)
  local scope = recording_scope()
  local ns = k8s.namespace(scope, { context = "cluster-w", issuer = ISSUER, kubeconfig = "/apply" })
  t:expect(ns:apply("apiVersion: v1\nkind: ConfigMap\nmetadata:\n  name: one\n---\napiVersion: v1\nkind: ConfigMap\nmetadata:\n  name: two\n"))
    :equals("configmap/one created")
  local apply = find(calls, " apply -n " .. ns.name .. " -f -")
  t:expect(#yaml.decode_all(apply.opts.stdin), "both documents sent"):equals(2)
  local before = count(calls, " apply ")
  t:expect(refused(t, ns.apply, ns, { apiVersion = "rbac.authorization.k8s.io/v1", kind = "ClusterRole", metadata = { name = "x" } }))
    :contains("ClusterRole is cluster-scoped")
  t:expect(refused(t, ns.apply, ns, { apiVersion = "v1", kind = "ConfigMap", metadata = { name = "x", namespace = "kube-system" } }))
    :contains("names namespace kube-system")
  t:expect(refused(t, ns.apply, ns, "kind: [unclosed")):contains("not YAML")
  t:expect(count(calls, " apply "), "nothing applied after a refusal"):equals(before)
  ns:apply({ apiVersion = "v1", kind = "ConfigMap", metadata = { name = "three" } })
  t:expect(count(calls, "api-resources"), "the cluster's kinds are read once per target"):equals(1)
end)

prova.test("a node's run is a debug pod in an owned namespace, chrooted to the host, then removed", { covers = C .. "writes-node-run" }, function(t)
  local phase, code = "Succeeded", 0
  local calls = fake_kubectl(t, function(_, line)
    if line:find("get node node-a -o json", 1, true) then
      return { stdout = json.encode({ kind = "Node", metadata = { name = "node-a" }, status = {} }) }
    elseif line:find(" debug node/", 1, true) then
      return { stdout = "Creating debugging pod node-debugger-node-a-x7k2p with container debugger on node node-a.\n" }
    elseif line:find("get pod node-debugger-node-a-x7k2p", 1, true) then
      return { stdout = json.encode({ status = { phase = phase, containerStatuses = { { state = { terminated = { exitCode = code } } } } } }) }
    elseif line:find(" logs ", 1, true) then
      return { stdout = "ID=ubuntu\n" }
    end
    return { stdout = "" }
  end)
  local scope = recording_scope()
  local ns = k8s.namespace(scope, TARGET)
  local n = k8s.node(TARGET, "node-a")
  t:expect(n:run({ "cat", "/etc/os-release" }, { namespace = ns })):equals("ID=ubuntu")
  t:expect(find(calls, " debug ").line)
    :contains("debug node/node-a -n " .. ns.name .. " --profile=sysadmin --image=busybox:1.37 -- chroot /host cat /etc/os-release")
  t:expect(calls[#calls].line, "the debug pod is removed"):contains("delete pod node-debugger-node-a-x7k2p -n " .. ns.name)
  phase, code = "Failed", 7
  t:expect(refused(t, n.run, n, { "false" }, { namespace = ns })):contains("run on node node-a exited 7")
  t:expect(calls[#calls].line, "removed after a failure too"):contains("delete pod node-debugger-node-a-x7k2p")
  local before = count(calls, " debug ")
  t:expect(refused(t, n.run, n, { "true" }, { namespace = { name = "default" } })):contains("give it opts.namespace from k8s.namespace")
  refused(t, n.run, n, { "true" })
  t:expect(count(calls, " debug "), "no debug pod outside an owned namespace"):equals(before)
end)
