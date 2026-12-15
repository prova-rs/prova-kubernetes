-- Self-test for prova-kubernetes. `require("kubernetes")` resolves to THIS package (prova.toml
-- declares it as a path dependency at "."), so the suite proves it the way a consumer uses it.
-- Hermetic: `helm template` needs no cluster and no network. Rows that run helm gate on it.
local k8s = require("kubernetes")
local C = "docs/design/contract.md#"

--- A small chart: a StatefulSet whose replicas and one container flag come from values, and a
--- policy rendered only when `policy.enabled`.
local function chart(t)
  local dir = t:tempdir() .. "/store"
  fs.mkdir(dir .. "/templates")
  fs.write(dir .. "/Chart.yaml", "apiVersion: v2\nname: store\nversion: 0.1.0\n")
  fs.write(dir .. "/values.yaml", "replicas: 1\nquotaBytes: 2147483648\npolicy:\n  enabled: false\n")
  fs.write(dir .. "/templates/statefulset.yaml", [[
apiVersion: apps/v1
kind: StatefulSet
metadata:
  name: {{ .Release.Name }}-etcd
  namespace: {{ .Release.Namespace }}
spec:
  replicas: {{ .Values.replicas }}
  template:
    spec:
      containers:
        - name: etcd
          args: ["--quota-backend-bytes={{ .Values.quotaBytes | int64 }}"]
]])
  fs.write(dir .. "/templates/policy.yaml", [[
{{- if .Values.policy.enabled }}
apiVersion: kyverno.io/v1
kind: ClusterPolicy
metadata:
  name: {{ .Release.Name }}-require-labels
{{- end }}
]])
  return dir
end

prova.test("template renders a chart with no cluster and hands back its documents decoded", { requires = { "helm" }, covers = C .. "helm-template" }, function(t)
  local docs = k8s.helm.template{ chart = chart(t), release = "orders", namespace = "data" }
  t:expect(#docs, "the empty policy document left out"):equals(1)
  t:expect(docs[1]):matches({
    kind = "StatefulSet",
    metadata = { name = "orders-etcd", namespace = "data" },
    spec = { replicas = 1, template = { spec = { containers = { { args = { "--quota-backend-bytes=2147483648" } } } } } },
  })
end)

prova.test("values, values files and --set reach the render, a values table winning over a file", { requires = { "helm" }, covers = C .. "helm-template" }, function(t)
  local dir = chart(t)
  local file = t:tempdir() .. "/ha.yaml"
  fs.write(file, "replicas: 5\npolicy:\n  enabled: true\n")
  local docs = k8s.helm.template{ chart = dir, values_files = { file }, values = { replicas = 3 } }
  t:expect(k8s.find(docs, { kind = "StatefulSet" })[1].spec.replicas, "the table over the file"):equals(3)
  t:expect(#k8s.find(docs, { apiVersion = "kyverno.io/v1" }), "the file's policy.enabled"):equals(1)
  local set = k8s.helm.template{ chart = dir, set = { replicas = 7 } }
  t:expect(set[1].spec.replicas):equals(7)
end)

prova.test("show_only renders one template, and find answers 'none of this kind rendered'", { requires = { "helm" }, covers = C .. "find" }, function(t)
  local dir = chart(t)
  local docs = k8s.helm.template{ chart = dir, values = { policy = { enabled = true } }, show_only = "templates/policy.yaml" }
  t:expect(#docs):equals(1)
  t:expect(docs[1].kind):equals("ClusterPolicy")
  local all = k8s.helm.template{ chart = dir }
  t:expect(#k8s.find(all, { apiVersion = "kyverno.io/v1" }), "no policy rendered by default"):equals(0)
  t:expect(#k8s.find(all, { kind = "StatefulSet", name = "release-etcd" })):equals(1)
  t:expect(#k8s.find(all, { kind = "StatefulSet", name = "other" })):equals(0)
end)

prova.test("a document that renders empty is left out, and every document after it kept", { requires = { "helm" }, covers = C .. "helm-template" }, function(t)
  local dir = chart(t)
  fs.write(dir .. "/templates/aaa-notes.yaml", "# notes only, no resource\n---\napiVersion: v1\nkind: ConfigMap\nmetadata:\n  name: notes\n")
  local docs = k8s.helm.template{ chart = dir }
  t:expect(#docs, "the ConfigMap and the StatefulSet, the empty documents left out"):equals(2)
  t:expect(docs[1].kind):equals("ConfigMap")
  t:expect(docs[2].kind):equals("StatefulSet")
end)

prova.test("find reads a document with an empty metadata as unnamed, never failing the search", { covers = C .. "find" }, function(t)
  local docs = yaml.decode_all("kind: ConfigMap\nmetadata:\n---\nkind: ConfigMap\nmetadata:\n  name: wanted\n")
  local found = k8s.find(docs, { name = "wanted" })
  t:expect(#found):equals(1)
  t:expect(found[1].metadata.name):equals("wanted")
  t:expect(#k8s.find(docs, { kind = "ConfigMap" }), "the unnamed one still matches by kind"):equals(2)
end)

prova.test("a failed render raises with helm's own error", { requires = { "helm" }, covers = C .. "helm-template" }, function(t)
  local dir = chart(t)
  fs.write(dir .. "/templates/broken.yaml", "{{ .Values.nope.deeper }}\n")
  local ok, err = pcall(k8s.helm.template, { chart = dir })
  t:expect(ok):equals(false)
  t:expect(tostring(err)):contains("helm template " .. dir .. " failed")
  t:expect(tostring(err), "helm's message carried"):contains("nil pointer")
end)

prova.test("template_argv spells every option as helm's flag, values on stdin after the files", { covers = C .. "helm-template-argv" }, function(t)
  t:expect(k8s.helm.template_argv{
    chart = "./c", release = "r", namespace = "ns", values_files = { "a.yaml" }, values = {},
    set = { b = 2, a = "x" }, show_only = { "templates/s.yaml" }, kube_version = "1.30.0",
    api_versions = "monitoring.coreos.com/v1", include_crds = true,
  }):equals({
    "helm", "template", "r", "./c", "--namespace", "ns", "--values", "a.yaml", "--values", "-",
    "--set", "a=x", "--set", "b=2", "--show-only", "templates/s.yaml", "--kube-version", "1.30.0",
    "--api-versions", "monitoring.coreos.com/v1", "--include-crds",
  })
  local ok, err = pcall(k8s.helm.template_argv, {})
  t:expect(ok):equals(false)
  t:expect(tostring(err)):contains("the chart is required")
end)
