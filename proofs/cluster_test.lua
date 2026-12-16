-- Self-test for prova-kubernetes's guarded tokens against a real cluster: one disposable kind
-- cluster for this file, deleted at teardown. No proof here touches any other cluster.
-- docs/design/contract.md, "What is proven where".

local k8s = require("kubernetes")
local jwt = require("jwt")
local C = "docs/design/contract.md#"
local NEEDS = { "docker", "kind", "kubectl", "openssl" }

local function run(argv, opts)
  local res = shell.run(argv, { timeout = (opts and opts.timeout) or "60s", stdin = opts and opts.stdin })
  if not res:ok() and not (opts and opts.may_fail) then
    error(table.concat(argv, " ") .. " failed:\n" .. res.stderr .. res.stdout, 0)
  end
  return res
end

local cluster = prova.fixture("cluster", Scope.File, function(ctx)
  local name = string.format("prova-k8s-%d-%04d", os.time() % 100000, math.random(0, 9999))
  local dir = fs.tempdir()
  local kc = dir .. "/kubeconfig"
  ctx:defer(function()
    local res = shell.run({ "kind", "delete", "cluster", "--name", name, "--kubeconfig", kc }, { timeout = "120s" })
    pcall(fs.remove_all, dir)
    assert(res:ok(), "kind delete cluster " .. name .. " failed; it may be left behind:\n" .. res.stderr)
  end)
  run({ "kind", "create", "cluster", "--name", name, "--kubeconfig", kc, "--wait", "120s" }, { timeout = "300s" })
  local context = "kind-" .. name
  local function kubectl(args, opts)
    local argv = { "kubectl", "--context", context, "--kubeconfig", kc }
    for _, a in ipairs(args) do argv[#argv + 1] = a end
    return run(argv, opts)
  end
  kubectl({ "create", "serviceaccount", "minted", "-n", "default" })
  local issuer = json.decode(kubectl({ "get", "--raw", "/.well-known/openid-configuration" }).stdout).issuer
  local jwks = json.decode(kubectl({ "get", "--raw", "/openid/v1/jwks" }).stdout)
  return {
    name = name, dir = dir, kubeconfig = kc, context = context, kubectl = kubectl,
    target = { context = context, kubeconfig = kc, issuer = issuer, key = jwt.thumbprint(jwks.keys[1]) },
  }
end)

local OPTS = { namespace = "default", service_account = "minted" }

local function spy_kubectl(t)
  local real, lines = shell.run, {}
  shell.run = function(argv, opts)
    if type(argv) == "table" and argv[1] == "kubectl" then lines[#lines + 1] = table.concat(argv, " ") end
    return real(argv, opts)
  end
  t:defer(function() shell.run = real end)
  return lines
end

local function minted_any(lines)
  for _, l in ipairs(lines) do
    if l:find("create token", 1, true) then return true end
  end
  return false
end

local function refused(t, f, ...)
  local ok, err = pcall(f, ...)
  t:expect(ok, "refused"):is_false()
  return tostring(err)
end

prova.test("a token is minted for the ServiceAccount and verifies: subject, issuer, audience, expiry", { requires = NEEDS, covers = C .. "token-mint" }, function(t)
  local c = t:use(cluster)
  local tok, claims = k8s.token(c.target, OPTS)
  t:expect(claims.sub):equals("system:serviceaccount:default:minted")
  t:expect(claims.iss):equals(c.target.issuer)
  local left = claims.exp - os.time()
  t:expect(left > 3600 - 120 and left <= 3600 + 60, "expires in about an hour, not " .. left .. "s"):is_true()
  local again = jwt.verify(tok, { jwks = k8s.preflight(c.target).jwks, issuer = c.target.issuer, audience = claims.aud })
  t:expect(again.sub):equals(claims.sub)
end)

prova.test("a requested audience and duration are the token's", { requires = NEEDS, covers = C .. "token-verified" }, function(t)
  local c = t:use(cluster)
  local _, claims = k8s.token(c.target, { namespace = "default", service_account = "minted", duration = "15m", audience = "vault" })
  local aud = type(claims.aud) == "table" and claims.aud or { claims.aud }
  t:expect(aud):equals({ "vault" })
  local left = claims.exp - os.time()
  t:expect(left > 900 - 120 and left <= 900 + 60, "expires in about 15m, not " .. left .. "s"):is_true()
end)

prova.test("a wrong issuer pin or a wrong key pin is refused, and no token is minted", { requires = NEEDS, covers = C .. "token-guard-first" }, function(t)
  local c = t:use(cluster)
  local lines = spy_kubectl(t)
  local wrong_issuer = {}
  for k, v in pairs(c.target) do wrong_issuer[k] = v end
  wrong_issuer.issuer = "https://oic.example/tenant/somewhere-else/"
  t:expect(refused(t, k8s.token, wrong_issuer, OPTS)):contains("kubernetes: wrong cluster")
  local wrong_key = {}
  for k, v in pairs(c.target) do wrong_key[k] = v end
  wrong_key.key = "Q2fNHhGG1yDWkM6jwhHUUj3D4Dthfv5wXLzW6QNRcq0"
  t:expect(refused(t, k8s.token, wrong_key, OPTS)):contains("kubernetes: wrong cluster (or its signing key rotated)")
  t:expect(#lines > 0, "kubectl ran"):is_true()
  t:expect(minted_any(lines), "a token was minted"):is_false()
end)

prova.test("a context the kubeconfig does not have is refused by name", { requires = NEEDS, covers = C .. "token-guard-first" }, function(t)
  local c = t:use(cluster)
  local err = refused(t, k8s.token, { context = "kind-nowhere", kubeconfig = c.kubeconfig, issuer = c.target.issuer, key = c.target.key }, OPTS)
  t:expect(err):contains('kubernetes: context "kind-nowhere" is not in the kubeconfig')
end)

prova.test("a duration under 10m is refused with kubectl's reason", { requires = NEEDS, covers = C .. "token-mint" }, function(t)
  local c = t:use(cluster)
  local err = refused(t, k8s.token, c.target, { namespace = "default", service_account = "minted", duration = "1m" })
  t:expect(err):contains("creating a token for default/minted")
  t:expect(err:lower()):contains("10 minutes")
end)

prova.test("capabilities.cluster is true for the right pin and false for a wrong one", { requires = NEEDS, covers = C .. "capability-cluster" }, function(t)
  local c = t:use(cluster)
  t:expect(k8s.capabilities.cluster(c.target)):is_true()
  local other = {}
  for k, v in pairs(c.target) do other[k] = v end
  other.issuer = "https://elsewhere.example/"
  t:expect(k8s.capabilities.cluster(other)):is_false()
end)

prova.test("an identity that cannot read discovery is told which role it needs", { requires = NEEDS, covers = C .. "token-guard-issuer" }, function(t)
  local c = t:use(cluster)
  c.kubectl({ "create", "serviceaccount", "limited", "-n", "default" })
  local view = json.decode(c.kubectl({ "config", "view", "--raw", "--minify", "-o", "json" }).stdout)
  local limited_token = c.kubectl({ "create", "token", "limited", "-n", "default" }).stdout:gsub("%s+$", "")
  local kc = c.dir .. "/limited.kubeconfig"
  fs.write(kc, json.encode({
    apiVersion = "v1", kind = "Config", ["current-context"] = "limited",
    clusters = { { name = "kind", cluster = view.clusters[1].cluster } },
    users = { { name = "limited", user = { token = limited_token } } },
    contexts = { { name = "limited", context = { cluster = "kind", user = "limited" } } },
  }))
  -- ServiceAccounts read discovery through this default binding; without it, the read is a 403.
  c.kubectl({ "delete", "clusterrolebinding", "system:service-account-issuer-discovery" })
  t:defer(function()
    c.kubectl({ "create", "clusterrolebinding", "system:service-account-issuer-discovery",
      "--clusterrole=system:service-account-issuer-discovery", "--group=system:serviceaccounts" })
  end)
  local target = { context = "limited", kubeconfig = kc, issuer = c.target.issuer, key = c.target.key }
  local err = refused(t, k8s.token, target, OPTS)
  t:expect(err):contains("grant its identity the system:service-account-issuer-discovery role")
  t:expect(err:find(limited_token, 1, true), "the limited token is not in the error"):equals(nil)
end)

prova.test("issuer_match and issuer_sha256 pin the real cluster as issuer does", { requires = NEEDS, covers = C .. "token-guard-issuer" }, function(t)
  local c = t:use(cluster)
  local by_hash = { context = c.context, kubeconfig = c.kubeconfig, issuer_sha256 = hash.sha256(c.target.issuer), key = c.target.key }
  local _, claims = k8s.token(by_hash, OPTS)
  t:expect(claims.iss):equals(c.target.issuer)
  local by_regex = { context = c.context, kubeconfig = c.kubeconfig, issuer_match = [[https://kubernetes\.default\.svc(\.cluster\.local)?]], key = c.target.key }
  t:expect(k8s.capabilities.cluster(by_regex)):is_true()
end)

prova.test("reads against a real cluster: the node, its pods, a ConfigMap, and waits on conditions", { requires = NEEDS, covers = C .. "reads-node" }, function(t)
  local c = t:use(cluster)
  local nodes = k8s.list(c.target, "node")
  t:expect(#nodes >= 1, "the cluster lists its nodes"):is_true()
  local name = nodes[1].metadata.name
  local n = k8s.node(c.target, name)
  t:expect(n.metadata.name):equals(name)
  n:wait({ condition = "Ready", timeout = "2m", every = "2s" })
  t:expect(k8s.node(c.target, name):condition("Ready")):equals("True")
  t:expect(k8s.node(c.target, "no-such-node")):is_nil()

  n:wait("pod", { namespace = "kube-system", selector = "k8s-app=kube-proxy", condition = "Ready", timeout = "2m", every = "2s" })
  local proxies = n:pods({ namespace = "kube-system", selector = "k8s-app=kube-proxy" })
  t:expect(#proxies):equals(1)
  t:expect(proxies[1].owner_kind):equals("DaemonSet")
  t:expect(proxies[1].ready):equals("True")
  local everywhere = k8s.pods(c.target)
  local coredns = false
  for _, p in ipairs(everywhere) do coredns = coredns or p.name:find("^coredns") ~= nil end
  t:expect(coredns, "pods is cluster-wide"):is_true()

  local ca = k8s.get(c.target, "configmap", "kube-root-ca.crt", { namespace = "kube-system" })
  t:expect(ca.data["ca.crt"]):contains("BEGIN CERTIFICATE")
  t:expect(k8s.get(c.target, "configmap", "absent", { namespace = "kube-system" })):is_nil()
end)
