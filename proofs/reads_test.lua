-- Self-test for prova-kubernetes's read-only cluster reads, offline tier: kubectl is a scripted
-- double answering by argv. docs/design/contract.md, "What is proven where".

local k8s = require("kubernetes")
local C = "docs/design/contract.md#"
local ISSUER = "https://oic.example/tenant/cluster-a/"
local TARGET = { context = "cluster-a", issuer = ISSUER }

local function node_obj(name, ready, reason)
  return { kind = "Node", metadata = { name = name, labels = { role = "worker" } },
    status = { conditions = { { type = "Ready", status = ready, reason = reason } }, nodeInfo = { kubeletVersion = "v1.36.0" } } }
end

local function pod_obj(ns, name, node, phase, ready, owner)
  return { kind = "Pod", metadata = { namespace = ns, name = name, labels = owner and { ["k8s-app"] = owner } or {},
    ownerReferences = owner and { { kind = "DaemonSet", name = owner } } or nil },
    spec = { nodeName = node },
    status = { phase = phase, conditions = { { type = "Ready", status = ready, reason = ready ~= "True" and "ContainersNotReady" or nil } },
      containerStatuses = { { restartCount = 2 }, { restartCount = 1 } } } }
end

-- Replace shell.run: kubectl calls go to `answer(argv, line)`, returning { code?, stdout?, stderr? }.
local function fake_kubectl(t, answer)
  local real, calls = shell.run, {}
  shell.run = function(argv, opts)
    if type(argv) ~= "table" or argv[1] ~= "kubectl" then return real(argv, opts) end
    local line = table.concat(argv, " ")
    calls[#calls + 1] = { argv = argv, line = line, opts = opts or {} }
    local r
    if line:find("get --raw /.well-known/openid-configuration", 1, true) then
      local other = argv[3] == "cluster-b"
      r = { stdout = json.encode({ issuer = other and "https://oic.example/tenant/cluster-b/" or ISSUER }) }
    elseif line:find("get --raw /openid/v1/jwks", 1, true) then
      r = { stdout = json.encode({ keys = {} }) }
    else
      r = answer(argv, line) or { code = 1, stderr = "unexpected call" }
    end
    return { code = r.code or 0, stdout = r.stdout or "", stderr = r.stderr or "", ok = function(self) return self.code == 0 end }
  end
  t:defer(function() shell.run = real end)
  return calls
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

-- A cluster with two nodes and three pods, answering get and list by what the argv asks.
local function cluster(state)
  state = state or {}
  local nodes = state.nodes or { ["node-a"] = node_obj("node-a", "True"), ["node-b"] = node_obj("node-b", "False", "KubeletNotReady") }
  local pods = state.pods or {
    pod_obj("kube-system", "cilium-x", "node-a", "Running", "True", "cilium"),
    pod_obj("kube-system", "cilium-y", "node-b", "Running", "False", "cilium"),
    pod_obj("default", "app-1", "node-a", "Pending", "False"),
  }
  return function(argv, line)
    if line:find(" get node ", 1, true) and not line:find(" -o json -", 1, true) then
      local name = line:match(" get node (%S+) %-o json")
      if name then
        if nodes[name] then return { stdout = json.encode(nodes[name]) } end
        return { code = 1, stderr = 'Error from server (NotFound): nodes "' .. name .. '" not found\n' }
      end
    end
    if line:find(" get pod ", 1, true) then
      local items = {}
      local node = line:match("spec%.nodeName=([^,%s]+)")
      local ns = line:match(" %-n (%S+)")
      if not ns and not line:find(" %-A") then ns = "default" end
      local lk, lv = line:match(" %-l ([^=%s]+)=(%S+)")
      for _, p in ipairs(pods) do
        local keep = (not node or p.spec.nodeName == node) and (not ns or p.metadata.namespace == ns)
          and (not lk or p.metadata.labels[lk] == lv)
        if keep then items[#items + 1] = p end
      end
      return { stdout = json.encode({ items = items }) }
    end
    if line:find(" get node ", 1, true) then
      local items = {}
      for _, n in pairs(nodes) do items[#items + 1] = n end
      return { stdout = json.encode({ items = items }) }
    end
  end
end

prova.test("reads run only kubectl get, naming the context and bounded twice", { covers = C .. "reads-are-gets" }, function(t)
  local calls = fake_kubectl(t, cluster())
  k8s.get(TARGET, "node", "node-a")
  k8s.list(TARGET, "node")
  k8s.pods(TARGET)
  k8s.node(TARGET, "node-a"):pods()
  k8s.wait(TARGET, "node", { name = "node-a", condition = "Ready", timeout = "2s", every = "100ms" })
  t:expect(#calls > 0):is_true()
  for i, c in ipairs(calls) do
    t:expect(c.argv[2], "call " .. i):equals("--context")
    t:expect(c.argv[3], "call " .. i):equals("cluster-a")
    t:expect(c.argv[4], "call " .. i):equals("--request-timeout=30s")
    t:expect(c.argv[5], "call " .. i .. " verb"):equals("get")
    t:expect(c.opts.timeout, "call " .. i):equals("60s")
  end
end)

prova.test("preflight runs once per target, before the first read, and a wrong cluster reads nothing", { covers = C .. "reads-preflight" }, function(t)
  local calls = fake_kubectl(t, cluster())
  local target = { context = "cluster-a", issuer = ISSUER, kubeconfig = "/once/per/target" }
  k8s.get(target, "node", "node-a")
  k8s.list(target, "node")
  k8s.pods(target)
  t:expect(count(calls, "openid-configuration"), "one preflight for three reads"):equals(1)
  local before = #calls
  local wrong = { context = "cluster-a", issuer = "https://oic.example/tenant/elsewhere/" }
  t:expect(refused(t, k8s.get, wrong, "node", "node-a")):contains("wrong cluster")
  for i = before + 1, #calls do
    t:expect(calls[i].line:find(" get node ", 1, true), "a read after a refused preflight"):is_nil()
  end
end)

prova.test("get answers nil for a missing object, names a forbidden read, and passes other errors' first line", { covers = C .. "reads-get" }, function(t)
  local answer = { code = 1, stderr = 'Error from server (Forbidden): nodes is forbidden: User "x" cannot get resource\n' }
  fake_kubectl(t, function(_, line)
    if line:find("node-a", 1, true) then return { stdout = json.encode(node_obj("node-a", "True")) } end
    if line:find("ghost", 1, true) then return { code = 1, stderr = 'Error from server (NotFound): nodes "ghost" not found\n' } end
    return answer
  end)
  t:expect(k8s.get(TARGET, "node", "node-a").metadata.name):equals("node-a")
  t:expect(k8s.get(TARGET, "node", "ghost")):is_nil()
  t:expect(k8s.node(TARGET, "ghost")):is_nil()
  t:expect(refused(t, k8s.get, TARGET, "node", "locked")):contains("lacks RBAC")
  answer = { code = 1, stderr = "error: the server doesn't have a resource type \"nodez\"\nmore\n" }
  local err = refused(t, k8s.get, TARGET, "nodez", "x")
  t:expect(err):contains("the server doesn't have a resource type")
  t:expect(err:find("more", 1, true), "only the first line"):is_nil()
end)

prova.test("a kind, name, namespace or selector that kubectl would read as a flag is refused before kubectl", { covers = C .. "reads-get" }, function(t)
  local calls = fake_kubectl(t, cluster())
  refused(t, k8s.get, TARGET, "--raw", "x")
  refused(t, k8s.get, TARGET, "node", "-o")
  refused(t, k8s.get, TARGET, "configmap", "x", { namespace = "--all-namespaces" })
  refused(t, k8s.list, TARGET, "pod", { selector = "-A" })
  refused(t, k8s.list, TARGET, "pod", { namespace = "a", all_namespaces = true })
  refused(t, k8s.list, TARGET, "pod", { verb = "delete" })
  t:expect(count(calls, " get pod "), "no list ran"):equals(0)
end)

prova.test("list passes the selection through as kubectl's flags", { covers = C .. "reads-list" }, function(t)
  local calls = fake_kubectl(t, cluster())
  k8s.list(TARGET, "pod", { namespace = "kube-system", selector = "k8s-app=cilium", field_selector = "status.phase=Running" })
  k8s.list(TARGET, "pod", { all_namespaces = true })
  local pods = {}
  for _, c in ipairs(calls) do if c.line:find(" get pod ", 1, true) then pods[#pods + 1] = c.line end end
  t:expect(pods[1]):contains("get pod -o json -n kube-system -l k8s-app=cilium --field-selector status.phase=Running")
  t:expect(pods[2]):contains("get pod -o json -A")
end)

prova.test("condition reads any object's status.conditions, with its reason", { covers = C .. "reads-condition" }, function(t)
  local st, reason = k8s.condition(node_obj("n", "False", "KubeletNotReady"), "Ready")
  t:expect(st):equals("False")
  t:expect(reason):equals("KubeletNotReady")
  t:expect(k8s.condition(pod_obj("ns", "p", "n", "Running", "True"), "Ready")):equals("True")
  t:expect(k8s.condition(node_obj("n", "True"), "MemoryPressure")):is_nil()
  t:expect(k8s.condition({}, "Ready")):is_nil()
  t:expect(k8s.condition(nil, "Ready")):is_nil()
end)

prova.test("pods is list over pods, one summary row each, cluster-wide unless a namespace is given", { covers = C .. "reads-pods" }, function(t)
  local calls = fake_kubectl(t, cluster())
  local rows = k8s.pods(TARGET)
  t:expect(#rows):equals(3)
  t:expect(rows[1]):equals({ namespace = "kube-system", name = "cilium-x", owner_kind = "DaemonSet", owner = "cilium",
    phase = "Running", ready = "True", restarts = 3 })
  t:expect(calls[#calls].line):contains("get pod -o json -A")
  k8s.pods(TARGET, { namespace = "default" })
  t:expect(calls[#calls].line):contains("get pod -o json -n default")
end)

prova.test("a node is its snapshot; its methods are not fields, and its pods never leave the node", { covers = C .. "reads-node" }, function(t)
  local calls = fake_kubectl(t, cluster())
  local n = k8s.node(TARGET, "node-a")
  t:expect(n.status.nodeInfo.kubeletVersion):equals("v1.36.0")
  t:expect(n:condition("Ready")):equals("True")
  t:expect(rawget(n, "pods"), "methods are not fields"):is_nil()
  t:expect(json.encode(n):find("pods", 1, true), "nor are they encoded"):is_nil()
  local mine = n:pods()
  t:expect(#mine):equals(2)
  for _, p in ipairs(mine) do t:expect(p.name):never():equals("cilium-y") end
  n:pods({ namespace = "kube-system", field_selector = "spec.nodeName=node-b" })
  local line = calls[#calls].line
  t:expect(line):contains("--field-selector spec.nodeName=node-a,spec.nodeName=node-b")
  t:expect(line):contains("-n kube-system")
end)

prova.test("wait holds a condition on a named object or on every match, and names what lags on timeout", { covers = C .. "reads-wait" }, function(t)
  fake_kubectl(t, cluster())
  k8s.wait(TARGET, "node", { name = "node-a", condition = "Ready", timeout = "2s", every = "100ms" })
  local err = refused(t, k8s.wait, TARGET, "node", { name = "node-b", condition = "Ready", timeout = "1s", every = "200ms" })
  t:expect(err):contains("node Ready=True not reached within 1s: node-b: Ready=False (KubeletNotReady)")
  t:expect(refused(t, k8s.wait, TARGET, "node", { name = "ghost", condition = "Ready", timeout = "1s", every = "200ms" }))
    :contains("node ghost does not exist")
  local pods = refused(t, k8s.wait, TARGET, "pod", { all_namespaces = true, condition = "Ready", timeout = "1s", every = "200ms" })
  t:expect(pods):contains("kube-system/cilium-y: Ready=False (ContainersNotReady)")
  t:expect(pods):contains("default/app-1: Ready=False")
  t:expect(pods:find("cilium-x", 1, true), "a ready pod is not named"):is_nil()
  t:expect(refused(t, k8s.wait, TARGET, "pod", { selector = "app=none", namespace = "nowhere", condition = "Ready", timeout = "1s", every = "200ms" }))
    :contains("pod Ready=True not reached within 1s: no pod matches")
  refused(t, k8s.wait, TARGET, "node", { name = "node-a" })
end)

prova.test("on a node, wait() waits on the node and wait(kind, opts) on what is scheduled there", { covers = C .. "reads-wait" }, function(t)
  local calls = fake_kubectl(t, cluster())
  local a = k8s.node(TARGET, "node-a")
  a:wait({ condition = "Ready", timeout = "2s", every = "100ms" })
  t:expect(calls[#calls].line):contains("get node node-a -o json")
  a:wait("pod", { namespace = "kube-system", selector = "k8s-app=cilium", condition = "Ready", timeout = "2s", every = "100ms" })
  t:expect(calls[#calls].line):contains("--field-selector spec.nodeName=node-a")
  local b = k8s.node(TARGET, "node-b")
  t:expect(refused(t, b.wait, b, "pod", { condition = "Ready", timeout = "1s", every = "200ms" })):contains("cilium-y")
end)

prova.test("a read that fails outright stops a wait at once and is raised as itself", { covers = C .. "reads-wait" }, function(t)
  fake_kubectl(t, function()
    return { code = 1, stderr = 'Error from server (Forbidden): nodes is forbidden: User "x" cannot list resource "nodes"\n' }
  end)
  local started = os.time()
  local err = refused(t, k8s.wait, TARGET, "node", { condition = "Ready", timeout = "30s", every = "200ms" })
  t:expect(err):contains("lacks RBAC")
  t:expect(err:find("not reached within", 1, true), "not reported as a timeout"):is_nil()
  t:expect(os.time() - started < 10, "well inside the 30s timeout"):is_true()

  local wrong = { context = "cluster-a", issuer = "https://oic.example/tenant/elsewhere/" }
  started = os.time()
  t:expect(refused(t, k8s.wait, wrong, "node", { name = "node-a", condition = "Ready", timeout = "30s", every = "200ms" }))
    :contains("wrong cluster")
  t:expect(os.time() - started < 10, "the refused preflight is not polled"):is_true()
end)

prova.test("on a node, wait(kind) without a namespace covers every namespace, and refuses a name", { covers = C .. "reads-wait" }, function(t)
  local calls = fake_kubectl(t, cluster())
  local b = k8s.node(TARGET, "node-b")
  local err = refused(t, b.wait, b, "pod", { condition = "Ready", timeout = "1s", every = "200ms" })
  t:expect(err, "a kube-system pod is waited on with no namespace given"):contains("kube-system/cilium-y")
  t:expect(calls[#calls].line):contains(" -A")
  t:expect(refused(t, b.wait, b, "pod", { name = "cilium-x", namespace = "kube-system", condition = "Ready" }))
    :contains("waits on a selection, not a name")
end)

prova.test("two targets that differ only in context each get their own preflight", { covers = C .. "reads-preflight" }, function(t)
  local calls = fake_kubectl(t, cluster())
  local a = { context = "cluster-a", issuer = ISSUER, kubeconfig = "/two/contexts" }
  local b = { context = "cluster-b", issuer = ISSUER, kubeconfig = "/two/contexts" }
  k8s.get(a, "node", "node-a")
  local before = #calls
  t:expect(refused(t, k8s.get, b, "node", "node-a"), "cluster-b is another cluster"):contains("wrong cluster")
  local preflights = 0
  for i = before + 1, #calls do
    if calls[i].line:find("openid-configuration", 1, true) then preflights = preflights + 1 end
    t:expect(calls[i].line:find(" get node ", 1, true), "no read on the refused context"):is_nil()
  end
  t:expect(preflights, "the second context is checked, not served from the first's cache"):equals(1)
end)
