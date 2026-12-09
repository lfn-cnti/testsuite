require "../../spec_helper"
require "colorize"
require "../../../src/tasks/utils/utils.cr"
require "file_utils"
require "sam"

# Sylva's ValidatingAdmissionPolicy restrict-node-selection, bound to the
# sample CNF's namespace only: pods that set spec.nodeName are denied, as
# litmus's helper pods do (#2938).
RESTRICT_NODE_SELECTION = <<-YAML
  apiVersion: admissionregistration.k8s.io/v1
  kind: ValidatingAdmissionPolicy
  metadata:
    name: cnti-spec-restrict-node-selection
  spec:
    failurePolicy: Fail
    matchConstraints:
      resourceRules:
      - apiGroups: [""]
        apiVersions: ["v1"]
        operations: ["CREATE"]
        resources: ["pods"]
    validations:
    - expression: "!has(object.spec.nodeName)"
      message: "Setting the nodeName field is prohibited."
  ---
  apiVersion: admissionregistration.k8s.io/v1
  kind: ValidatingAdmissionPolicyBinding
  metadata:
    name: cnti-spec-restrict-node-selection
  spec:
    policyName: cnti-spec-restrict-node-selection
    validationActions: [Deny]
    matchResources:
      namespaceSelector:
        matchLabels:
          kubernetes.io/metadata.name: cnti-default
  YAML

describe "Resilience Pod Network Latency Chaos" do
  before_all do
    result = ShellCmd.run_testsuite("setup")
    result[:status].success?.should be_true
  end


  it "'pod_network_latency' A 'Good' CNF should not crash when network latency occurs", tags: ["pod_network_latency"]  do
    begin
      ShellCmd.cnf_install("--cnf-config sample-cnfs/sample-coredns-cnf/cnti-testsuite.yaml")
      result = ShellCmd.run_testsuite("pod_network_latency")
      result[:status].success?.should be_true
      (/(PASSED).*(pod_network_latency chaos test passed)/ =~ result[:output]).should_not be_nil
      (/> Litmus pod-network-latency on Deployment\/coredns-coredns in cnti-default: verdict Pass; target (deployment coredns-coredns|pod coredns-coredns-\S+) \((targeted|reverted)\)/ =~ result[:output]).should_not be_nil
      verify_task_result("pod_network_latency", "passed")
    rescue ex
      # Raise back error to ensure test fails.
      # The ensure block will uninstall the CNF and Litmus.
      raise "Test failed with #{ex.message}"
    ensure
      result = ShellCmd.cnf_uninstall()
      result[:status].success?.should be_true
      result = ShellCmd.run_testsuite("setup:uninstall_litmus")
      result[:status].success?.should be_true
    end
  end

  it "'pod_network_latency' is not applicable when the cluster denies litmus's helper pod", tags: ["pod_network_latency"] do
    begin
      ShellCmd.cnf_install("--cnf-config sample-cnfs/sample-coredns-cnf/cnti-testsuite.yaml")
      path = "/tmp/cnti-spec-restrict-node-selection-#{Process.pid}.yml"
      File.write(path, RESTRICT_NODE_SELECTION)
      begin
        ShellCmd.run("kubectl apply -f #{path}", force_output: true)[:status].success?.should be_true
        # The policy takes a moment to be served.
        sleep 3.seconds
        result = ShellCmd.run_testsuite("pod_network_latency")
        result[:status].success?.should be_true
        (/(N\/A).*(pod_network_latency not applicable: the cluster denies litmus's helper pod, nothing was injected on 1 of 1 workload\(s\): Deployment\/coredns-coredns in cnti-default: ValidatingAdmissionPolicy 'cnti-spec-restrict-node-selection' .*Setting the nodeName field is prohibited)/ =~ result[:output]).should_not be_nil
        verify_task_result("pod_network_latency", "na")
        # Nothing was injected: no engine was created for the workload.
        (/verdict (Pass|Fail)/ =~ result[:output]).should be_nil
      ensure
        ShellCmd.run("kubectl delete -f #{path} --ignore-not-found", force_output: true)
        File.delete?(path)
      end
    ensure
      result = ShellCmd.cnf_uninstall()
      result[:status].success?.should be_true
      result = ShellCmd.run_testsuite("setup:uninstall_litmus")
      result[:status].success?.should be_true
    end
  end

  after_all do
    result = ShellCmd.run_testsuite("uninstall_all")
  end
end
