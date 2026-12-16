-- Self-test for prova-kubernetes's guarded tokens, offline tier: kubectl is a scripted double that
-- answers by argv, serving a key set and tokens made with prova-jwt. Every other command (openssl)
-- runs for real. docs/design/contract.md, "What is proven where".

local k8s = require("kubernetes")
local jwt = require("jwt")
local C = "docs/design/contract.md#"
local NEEDS = { "openssl" }
local ISSUER = "https://oic.example/tenant/cluster-a/"

local kp
local function key()
  kp = kp or jwt.keypair("RS256")
  return kp
end

local function mint(claims, signer)
  local c = { sub = "system:serviceaccount:kube-system:joiner", iss = ISSUER, aud = { "https://api.example" },
    exp = os.time() + 3600 }
  for k, v in pairs(claims or {}) do c[k] = v end
  return jwt.sign(c, { key = signer or key() })
end

-- Replace shell.run: kubectl calls go to `answer(argv)`, which returns { code?, stdout?, stderr? }
-- or a string to raise; anything else runs for real. Returns the kubectl call log.
local function fake_kubectl(t, answer)
  local real, calls = shell.run, {}
  shell.run = function(argv, opts)
    if type(argv) ~= "table" or argv[1] ~= "kubectl" then return real(argv, opts) end
    calls[#calls + 1] = { argv = argv, line = table.concat(argv, " "), opts = opts or {} }
    local r = answer(argv)
    if type(r) == "string" then error(r, 0) end
    r = r or { code = 1, stderr = "unexpected call" }
    return { code = r.code or 0, stdout = r.stdout or "", stderr = r.stderr or "",
      ok = function(self) return self.code == 0 end }
  end
  t:defer(function() shell.run = real end)
  return calls
end

-- A cluster: its discovery document, its key set, and a TokenRequest answer.
local function cluster(o)
  o = o or {}
  return function(argv)
    local line = table.concat(argv, " ")
    if line:find("get --raw /.well-known/openid-configuration", 1, true) then
      if o.discovery then return o.discovery end
      return { stdout = json.encode({ issuer = o.issuer or ISSUER, jwks_uri = "https://api.example/openid/v1/jwks" }) }
    elseif line:find("get --raw /openid/v1/jwks", 1, true) then
      return { stdout = json.encode(o.jwks or key().jwks) }
    elseif line:find("create token", 1, true) then
      if o.create then return o.create end
      return { stdout = json.encode({ kind = "TokenRequest", spec = { audiences = o.audiences or { "https://api.example" } },
        status = { token = o.token or mint() } }) }
    end
  end
end

local function target(extra)
  local tg = { context = "cluster-a", issuer = ISSUER }
  for k, v in pairs(extra or {}) do tg[k] = v end
  return tg
end
local OPTS = { namespace = "kube-system", service_account = "joiner" }

local function created(calls)
  for _, c in ipairs(calls) do
    if c.line:find("create token", 1, true) then return true end
  end
  return false
end

local function refused(t, f, ...)
  local ok, err = pcall(f, ...)
  t:expect(ok, "refused"):is_false()
  return tostring(err)
end

prova.test("the namespace exports the render and token halves", { covers = C .. "namespace" }, function(t)
  t:expect(type(k8s.helm.template)):equals("function")
  t:expect(type(k8s.helm.template_argv)):equals("function")
  t:expect(type(k8s.find)):equals("function")
  t:expect(type(k8s.preflight)):equals("function")
  t:expect(type(k8s.token)):equals("function")
  t:expect(type(k8s.capabilities.cluster)):equals("function")
  for _, name in ipairs({ "get", "list", "pods", "condition", "wait", "node" }) do
    t:expect(type(k8s[name]), name):equals("function")
  end
  t:expect(k8s.timeouts.kubectl):equals("60s")
end)

prova.test("every kubectl call names the context, the kubeconfig when set, and both timeouts", { requires = NEEDS, covers = C .. "token-pinned-argv" }, function(t)
  local calls = fake_kubectl(t, cluster())
  k8s.token(target({ kubeconfig = "/k/config" }), OPTS)
  k8s.token(target(), OPTS)
  t:expect(#calls, "kubectl calls"):equals(6)
  for i, c in ipairs(calls) do
    t:expect(c.argv[2], "call " .. i):equals("--context")
    t:expect(c.argv[3], "call " .. i):equals("cluster-a")
    t:expect(c.line, "call " .. i):contains("--request-timeout=30s")
    t:expect(c.opts.timeout, "call " .. i):equals("60s")
    t:expect(c.line:find("--kubeconfig /k/config", 1, true) ~= nil, "call " .. i .. " kubeconfig"):equals(i <= 3)
  end
  t:expect(calls[3].line):contains("create token joiner -n kube-system --duration 1h -o json")
end)

prova.test("a slow kubectl is cut off at timeouts.kubectl, and the capability reports false", { covers = C .. "token-bounded" }, function(t)
  local saved = k8s.timeouts.kubectl
  t:defer(function() k8s.timeouts.kubectl = saved end)
  k8s.timeouts.kubectl = "5s"
  local calls = fake_kubectl(t, function(argv) return "runtime error: shell.run timed out after 5s: kubectl" end)
  local err = refused(t, k8s.preflight, target())
  t:expect(err):contains('kubernetes: kubectl on context "cluster-a" timed out after 5s')
  t:expect(calls[1].opts.timeout):equals("5s")
  t:expect(k8s.capabilities.cluster(target())):is_false()
end)

prova.test("unknown or missing target and option keys raise before any kubectl runs", { covers = C .. "token-guard-first" }, function(t)
  local calls = fake_kubectl(t, cluster())
  refused(t, k8s.token, { context = "cluster-a" }, OPTS)
  refused(t, k8s.token, { issuer = ISSUER }, OPTS)
  refused(t, k8s.token, target({ server = "x" }), OPTS)
  refused(t, k8s.token, target(), { namespace = "kube-system" })
  refused(t, k8s.token, target(), { service_account = "joiner" })
  refused(t, k8s.token, target(), { namespace = "kube-system", service_account = "joiner", ttl = "1h" })
  refused(t, k8s.preflight, "cluster-a")
  local default = refused(t, k8s.token, target({ issuer = "https://kubernetes.default.svc.cluster.local" }), OPTS)
  t:expect(default):contains("pin the cluster's signing key too")
  t:expect(#calls, "kubectl calls"):equals(0)
end)

prova.test("a different issuer is refused before any token is created, both issuers quoted", { covers = C .. "token-guard-issuer" }, function(t)
  local calls = fake_kubectl(t, cluster({ issuer = "https://oic.example/tenant/customer-prod/" }))
  local err = refused(t, k8s.token, target(), OPTS)
  t:expect(err):contains('kubernetes: wrong cluster: context "cluster-a"\'s issuer is "https://oic.example/tenant/customer-prod/", the target pins "' .. ISSUER .. '"')
  t:expect(created(calls), "a token was created"):is_false()
  local slash = refused(t, k8s.preflight, target({ issuer = ISSUER:sub(1, -2) }))
  t:expect(slash, "a trailing slash is not ignored"):contains("wrong cluster")
end)

prova.test("a discovery answer that is not JSON is refused by name", { covers = C .. "token-guard-issuer" }, function(t)
  fake_kubectl(t, cluster({ discovery = { stdout = "<html>" } }))
  t:expect(refused(t, k8s.preflight, target())):contains('/.well-known/openid-configuration on context "cluster-a" is not JSON')
end)

prova.test("a discovery document without an issuer, or a forbidden read, is refused by name", { covers = C .. "token-guard-issuer" }, function(t)
  local answer = { stdout = json.encode({ jwks_uri = "x" }) }
  fake_kubectl(t, function(argv)
    if table.concat(argv, " "):find("openid-configuration", 1, true) then return answer end
  end)
  t:expect(refused(t, k8s.preflight, target())):contains("names no issuer")
  answer = { code = 1, stderr = 'Error from server (Forbidden): forbidden: User "me@example" cannot get path "/.well-known/openid-configuration"\n' }
  local err = refused(t, k8s.preflight, target())
  t:expect(err):contains("grant its identity the system:service-account-issuer-discovery role")
  answer = { code = 1, stderr = 'error: context "cluster-a" does not exist\n' }
  t:expect(refused(t, k8s.preflight, target())):contains('kubernetes: context "cluster-a" is not in the kubeconfig')
end)

prova.test("with a key pinned, a cluster publishing no matching key is refused as wrong or rotated", { requires = NEEDS, covers = C .. "token-guard-key" }, function(t)
  local calls = fake_kubectl(t, cluster())
  local mine = jwt.thumbprint(key().jwk)
  local err = refused(t, k8s.token, target({ key = "not-this-one" }), OPTS)
  t:expect(err):contains("wrong cluster (or its signing key rotated)")
  t:expect(err):contains("[" .. mine .. "]")
  t:expect(created(calls)):is_false()
  local tok = k8s.token(target({ key = { "an-old-key", mine } }), OPTS)
  t:expect(type(tok)):equals("string")
  t:expect(k8s.preflight(target({ key = mine })).thumbprints[1]):equals(mine)
end)

prova.test("the token is verified against the cluster's keys, issuer, audiences and subject", { requires = NEEDS, covers = C .. "token-verified" }, function(t)
  fake_kubectl(t, cluster({ token = mint(nil, jwt.keypair("RS256")) }))
  t:expect(refused(t, k8s.token, target(), OPTS)):contains("the minted token does not verify: jwt: ")
end)

prova.test("a token for another subject, issuer or audience does not verify", { requires = NEEDS, covers = C .. "token-verified" }, function(t)
  local tok
  fake_kubectl(t, function(argv) return cluster({ token = tok })(argv) end)
  tok = mint({ sub = "system:serviceaccount:kube-system:other" })
  t:expect(refused(t, k8s.token, target(), OPTS)):contains("jwt: claim sub")
  tok = mint({ iss = "https://elsewhere.example/" })
  t:expect(refused(t, k8s.token, target(), OPTS)):contains("jwt: issuer")
  tok = mint({ aud = { "someone-else" } })
  t:expect(refused(t, k8s.token, target(), OPTS)):contains("jwt: audience")
  tok = mint()
  local good, claims = k8s.token(target(), OPTS)
  t:expect(good):equals(tok)
  t:expect(claims.sub):equals("system:serviceaccount:kube-system:joiner")
end)

prova.test("requested audiences become --audience flags; the server's audiences are what verify", { requires = NEEDS, covers = C .. "token-mint" }, function(t)
  local calls = fake_kubectl(t, cluster({ audiences = { "vault" }, token = mint({ aud = { "vault" } }) }))
  k8s.token(target(), { namespace = "kube-system", service_account = "joiner", duration = "15m", audience = { "vault" } })
  t:expect(calls[3].line):contains("--duration 15m -o json --audience vault")
end)

prova.test("kubectl's refusal to create a token passes through", { requires = NEEDS, covers = C .. "token-mint" }, function(t)
  fake_kubectl(t, cluster({ create = { code = 1, stderr = "error: failed to create token: TokenRequest.authentication.k8s.io \"joiner\" is invalid: spec.expirationSeconds: Invalid value: 60: may not specify a duration less than 10 minutes\n" } }))
  local err = refused(t, k8s.token, target(), { namespace = "kube-system", service_account = "joiner", duration = "1m" })
  t:expect(err):contains('creating a token for kube-system/joiner on context "cluster-a" failed:')
  t:expect(err):contains("may not specify a duration less than 10 minutes")
end)

prova.test("no error carries the token, and no argv does", { requires = NEEDS, covers = C .. "token-no-leak" }, function(t)
  local foreign = mint(nil, jwt.keypair("RS256"))
  local wrong_sub = mint({ sub = "system:serviceaccount:x:y" })
  for _, tok in ipairs({ foreign, wrong_sub }) do
    local calls = fake_kubectl(t, cluster({ token = tok }))
    local err = refused(t, k8s.token, target(), OPTS)
    t:expect(err:find(tok, 1, true), "token in the error"):equals(nil)
    t:expect(err:find((tok:match("[^.]+$")), 1, true), "signature in the error"):equals(nil)
    for _, c in ipairs(calls) do t:expect(c.line:find(tok, 1, true), "token in argv"):equals(nil) end
  end
end)

-- Run `f` with GITHUB_ACTIONS set to `value` and stdout captured.
local function with_actions(value, f)
  local getenv, stdout, out = os.getenv, io.stdout, {}
  os.getenv = function(name)
    if name == "GITHUB_ACTIONS" then return value end
    return getenv(name)
  end
  io.stdout = { write = function(_, s) out[#out + 1] = s end, flush = function() end }
  local ok, res = pcall(f)
  os.getenv, io.stdout = getenv, stdout
  assert(ok, res)
  return res, table.concat(out)
end

prova.test("under GITHUB_ACTIONS the token is masked before it is returned, and not otherwise", { requires = NEEDS, covers = C .. "token-mask" }, function(t)
  fake_kubectl(t, cluster())
  local tok, out = with_actions("true", function() return k8s.token(target(), OPTS) end)
  t:expect(out):equals("::add-mask::" .. tok .. "\n")
  local _, quiet = with_actions(nil, function() return k8s.token(target(), OPTS) end)
  t:expect(quiet):equals("")
end)

prova.test("capabilities.cluster is true when preflight passes and false when it does not", { requires = NEEDS, covers = C .. "capability-cluster" }, function(t)
  fake_kubectl(t, cluster())
  t:expect(k8s.capabilities.cluster(target())):is_true()
  t:expect(k8s.capabilities.cluster(target({ issuer = "https://other.example/" }))):is_false()
  t:expect(k8s.capabilities.cluster(target({ key = "stale" }))):is_false()
end)

prova.test("issuer_match pins by an extended regex that must match the whole issuer", { requires = { "openssl", "grep" }, covers = C .. "token-guard-issuer" }, function(t)
  local calls = fake_kubectl(t, cluster())
  local tok = k8s.token({ context = "cluster-a", issuer_match = [[https://oic\.example/tenant/[a-z-]+/]] }, OPTS)
  t:expect(type(tok)):equals("string")
  t:expect(k8s.capabilities.cluster({ context = "cluster-a", issuer_match = [[oic\.example]] }), "a partial match is no match"):is_false()
  local before = #calls
  local err = refused(t, k8s.token, { context = "cluster-a", issuer_match = [[https://oic\.example/tenant/cluster-b/]] }, OPTS)
  t:expect(err):contains("wrong cluster")
  t:expect(err):contains("sha256 " .. hash.sha256(ISSUER))
  t:expect(err:find(ISSUER, 1, true), "the reported issuer is not quoted"):equals(nil)
  local minted = false
  for i = before + 1, #calls do minted = minted or calls[i].line:find("create token", 1, true) ~= nil end
  t:expect(minted, "a token was created"):is_false()
end)

prova.test("issuer_sha256 pins by the hash of the exact issuer", { requires = NEEDS, covers = C .. "token-guard-issuer" }, function(t)
  fake_kubectl(t, cluster())
  t:expect(type(k8s.token({ context = "cluster-a", issuer_sha256 = hash.sha256(ISSUER) }, OPTS))):equals("string")
  t:expect(k8s.capabilities.cluster({ context = "cluster-a", issuer_sha256 = hash.sha256(ISSUER):upper() }), "hex in any case"):is_true()
  local err = refused(t, k8s.token, { context = "cluster-a", issuer_sha256 = hash.sha256(ISSUER:sub(1, -2)) }, OPTS)
  t:expect(err):contains("which does not match issuer_sha256")
  t:expect(err:find(ISSUER, 1, true), "the reported issuer is not quoted"):equals(nil)
end)

prova.test("a target pins exactly one issuer form, and a malformed hash or regex is refused before kubectl", { requires = { "grep" }, covers = C .. "token-guard-first" }, function(t)
  local calls = fake_kubectl(t, cluster())
  local one = "exactly one of issuer, issuer_match or issuer_sha256"
  t:expect(refused(t, k8s.preflight, { context = "cluster-a", issuer = ISSUER, issuer_sha256 = hash.sha256(ISSUER) })):contains(one)
  t:expect(refused(t, k8s.preflight, { context = "cluster-a", issuer = ISSUER, issuer_match = ".*" })):contains(one)
  t:expect(refused(t, k8s.preflight, { context = "cluster-a" })):contains(one)
  t:expect(refused(t, k8s.preflight, { context = "cluster-a", issuer_sha256 = "abc" })):contains("64 hex characters")
  t:expect(refused(t, k8s.preflight, { context = "cluster-a", issuer_match = "(" })):contains("is not a valid extended regex")
  t:expect(#calls, "kubectl calls"):equals(0)
end)

prova.test("a cluster reporting the default issuer needs a key pin, whatever form the issuer pin takes", { requires = { "grep" }, covers = C .. "token-guard-first" }, function(t)
  local calls = fake_kubectl(t, cluster({ issuer = "https://kubernetes.default.svc.cluster.local" }))
  t:expect(refused(t, k8s.token, { context = "cluster-a", issuer_match = ".*" }, OPTS)):contains("pin the cluster's signing key too")
  t:expect(created(calls), "a token was created"):is_false()
end)
