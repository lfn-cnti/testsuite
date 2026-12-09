require "../spec_helper"
require "../../src/tasks/utils/kubescape.cr"

# In-process, no cluster: the parser keeps the fields kubescape names and the
# reasons built from them.
private RESPONSE = <<-JSON
{
  "name": "Ensure CPU limits are set",
  "remediation": "Set resources.limits.cpu for every container.",
  "ruleReports": [{
    "name": "resources-cpu-limits",
    "ruleResponses": [{
      "alertMessage": "",
      "alertObject": {"k8sApiObjects": [{"apiVersion": "apps/v1", "kind": "Deployment", "metadata": {"name": "web", "namespace": "shop"}}]},
      "failedPaths": null,
      "reviewPaths": null,
      "fixPaths": [
        {"path": "spec.template.spec.containers[0].resources.limits.cpu", "value": "YOUR_VALUE"},
        {"path": "spec.template.spec.securityContext.runAsNonRoot", "value": "true"}
      ]
    }, {
      "alertMessage": "hostPath volume is mounted",
      "alertObject": {"k8sApiObjects": [{"apiVersion": "v1", "kind": "Pod", "metadata": {"name": "tool", "namespace": "shop"}}]},
      "failedPaths": ["spec.volumes[0].hostPath"],
      "reviewPaths": null,
      "fixPaths": null
    }]
  }]
}
JSON

# A credentials rule as kubescape after 4.0.16 reports it in v1: the fields to
# remove only under deletePaths (kubescape/kubescape#4103).
private DELETE_ONLY = <<-JSON
{
  "name": "Applications credentials in configuration files",
  "remediation": "Use Kubernetes secrets instead of plain values.",
  "ruleReports": [{
    "name": "rule-credentials-in-env-var",
    "ruleResponses": [{
      "alertMessage": "Deployment: coredns has sensitive information in environment variables",
      "alertObject": {"k8sApiObjects": [{"apiVersion": "apps/v1", "kind": "Deployment", "metadata": {"name": "coredns", "namespace": "default"}}]},
      "failedPaths": null,
      "reviewPaths": null,
      "fixPaths": null,
      "deletePaths": ["spec.template.spec.containers[0].env[0].name", "spec.template.spec.containers[0].env[0].value"]
    }]
  }]
}
JSON

describe "Kubescape report parsing" do
  it "keeps the fields a rule reports only as fields to delete", tags: ["points"] do
    report = Kubescape.parse_test_report(JSON.parse(DELETE_ONLY))
    report.failed_resources.size.should eq(1)
    report.failed_resources[0].paths.should eq(["spec.template.spec.containers[0].env[0].name", "spec.template.spec.containers[0].env[0].value"])
  end

  it "keeps the failed fields and suggested values, and phrases them", tags: ["points"] do
    report = Kubescape.parse_test_report(JSON.parse(RESPONSE))
    report.remediation.should eq("Set resources.limits.cpu for every container.")
    report.failed_resources.size.should eq(2)

    web = report.failed_resources[0]
    web.kind.should eq("Deployment")
    web.paths.should eq(["spec.template.spec.containers[0].resources.limits.cpu", "spec.template.spec.securityContext.runAsNonRoot"])
    web.reason_for("spec.template.spec.containers[0].resources.limits.cpu").should eq("spec.template.spec.containers[0].resources.limits.cpu is not set")
    web.reason_for("spec.template.spec.securityContext.runAsNonRoot").should eq("spec.template.spec.securityContext.runAsNonRoot should be true")

    tool = report.failed_resources[1]
    tool.paths.should eq(["spec.volumes[0].hostPath"])
    tool.reason_for("spec.volumes[0].hostPath").should eq("spec.volumes[0].hostPath")
    tool.alert_message.should eq("hostPath volume is mounted")
  end

  it "records the finding once per container when the test names it", tags: ["points"] do
    report = Kubescape.parse_test_report(JSON.parse(RESPONSE))
    result = CNFManager::TestCaseResult.empty
    Kubescape.report_failed_resources(report, result, finding: "no hardening is defined")
    result.result_impacted_resources.map { |e| e["reason"] }.uniq.should eq(["no hardening is defined"])
    result.result_impacted_resources.map { |e| e["name"] }.uniq.should eq(["web", "tool"])
    result.result_impacted_resources.none? { |e| e["reason"].to_s.includes?("spec.") }.should be_true
  end

  it "records one impacted entry per failed field", tags: ["points"] do
    report = Kubescape.parse_test_report(JSON.parse(RESPONSE))
    result = CNFManager::TestCaseResult.empty
    Kubescape.report_failed_resources(report, result)
    reasons = result.result_impacted_resources.map { |e| e["reason"] }
    reasons.should eq([
      "spec.template.spec.containers[0].resources.limits.cpu is not set",
      "spec.template.spec.securityContext.runAsNonRoot should be true",
      "spec.volumes[0].hostPath",
    ])
    result.result_impacted_resources.map { |e| e["name"] }.should eq(["web", "web", "tool"])
  end

  it "names the variables that hold a credential and leaves out plain switches", tags: ["points"] do
    object = JSON.parse(<<-JSON)
    {
      "spec": {"template": {"spec": {"containers": [{
        "name": "mongodb",
        "env": [
          {"name": "BITNAMI_DEBUG", "value": "false"},
          {"name": "ALLOW_EMPTY_PASSWORD", "value": "yes"},
          {"name": "MONGODB_ROOT_PASSWORD", "value": "hunter2"}
        ]
      }]}}}
    }
    JSON
    paths = [
      "spec.template.spec.containers[0].env[1].name",
      "spec.template.spec.containers[0].env[1].value",
      "spec.template.spec.containers[0].env[2].name",
      "spec.template.spec.containers[0].env[2].value",
    ]
    credentials = Kubescape.credential_findings(object, paths)
    credentials[:switches].should eq(["environment variable ALLOW_EMPTY_PASSWORD of container mongodb"])
    credentials[:findings].should eq([
      {container: "mongodb", reason: "environment variable MONGODB_ROOT_PASSWORD holds a value (spec.template.spec.containers[0].env[2])"},
    ])
    credentials[:findings].none? { |f| f[:reason].includes?("hunter2") }.should be_true
  end

  it "describes qualified settings and keeps credential values as findings", tags: ["points"] do
    object = JSON.parse(<<-'JSON')
    {
      "spec": {"containers": [{"name": "keda", "env": [
        {"name": "KEDA_SERVICE_ACCOUNT_TOKEN_AUDIENCES", "value": "[\"api\"]"},
        {"name": "SERVICE_TOKEN_FILE", "value": "/run/service/token"},
        {"name": "SERVICE_TOKEN", "value": "example-opaque-value"},
        {"name": "SERVICE_TOKEN_FILE_PASSWORD", "value": "example-password"},
        {"name": "SERVICE_TOKEN_HEADER", "value": "Bearer example-value"}
      ]}]}
    }
    JSON
    paths = (0..4).map { |index| "spec.containers[0].env[#{index}].value" }
    paths << "spec.containers[0].env[0].name"
    credentials = Kubescape.credential_findings(object, paths)
    credentials[:settings].should eq([
      "environment variable KEDA_SERVICE_ACCOUNT_TOKEN_AUDIENCES of container keda",
      "environment variable SERVICE_TOKEN_FILE of container keda",
    ])
    credentials[:findings].size.should eq(3)
    credentials[:findings].all? { |finding| !finding[:reason].includes?("example-") }.should be_true
  end

  it "recognizes ConfigMap setting keys while keeping URLs with embedded credentials", tags: ["points"] do
    object = JSON.parse(%({"data":{"token.ttl":"300","secret_name":"db","token_url":"https://example.test/token","token_endpoint":"https://example.test/token?token=example-value"}}))
    credentials = Kubescape.credential_findings(object, ["data.token.ttl", "data[secret_name]", "data[token_url]", "data[token_endpoint]"])
    credentials[:settings].should eq(["key token.ttl", "key secret_name", "key token_url"])
    credentials[:findings].map { |finding| finding[:reason] }.should eq(["key token_endpoint holds a value (data[token_endpoint])"])
  end

  it "keeps a variable the scanner names when the object does not have it", tags: ["points"] do
    object = JSON.parse(%({"spec": {"template": {"spec": {"containers": [{"name": "app", "env": []}]}}}}))
    paths = ["spec.template.spec.containers[0].env[3].name", "spec.template.spec.containers[0].env[3].value"]
    Kubescape.credential_findings(object, paths)[:findings].map { |f| f[:reason] }.should eq(paths)
  end

  it "reads ConfigMap keys and keeps a path it cannot resolve", tags: ["points"] do
    object = JSON.parse(%({"data": {"db_password": "hunter2", "use_password": "true"}}))
    credentials = Kubescape.credential_findings(object, ["data[db_password]", "data[use_password]", "data[gone]"])
    credentials[:switches].should eq(["key use_password"])
    credentials[:findings].map { |f| f[:reason] }.should eq(["key db_password holds a value (data[db_password])", "data[gone]"])
    Kubescape.credential_findings(nil, ["spec.containers[0].env[0].name"])[:findings].map { |f| f[:reason] }.should eq(["spec.containers[0].env[0].name"])
  end

  it "names the container a path refers to in a Pod, a Deployment and a CronJob", tags: ["points"] do
    pod = JSON.parse(%({"kind": "Pod", "spec": {"containers": [{"name": "app"}, {"name": "sidecar"}]}}))
    Kubescape::TestResource.container_named_by(pod, "spec.containers[1].securityContext.runAsNonRoot").should eq("sidecar")
    deployment = JSON.parse(%({"kind": "Deployment", "spec": {"template": {"spec": {"initContainers": [{"name": "init"}], "containers": [{"name": "app"}]}}}}))
    Kubescape::TestResource.container_named_by(deployment, "spec.template.spec.initContainers[0].securityContext").should eq("init")
    cronjob = JSON.parse(%({"kind": "CronJob", "spec": {"jobTemplate": {"spec": {"template": {"spec": {"containers": [{"name": "task"}]}}}}}}))
    Kubescape::TestResource.container_named_by(cronjob, "spec.jobTemplate.spec.template.spec.containers[0].securityContext.runAsNonRoot").should eq("task")
    Kubescape::TestResource.container_named_by(cronjob, "spec.jobTemplate.spec.template.spec.securityContext.runAsNonRoot").should be_nil
  end
end
