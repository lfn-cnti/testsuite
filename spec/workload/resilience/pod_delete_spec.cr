require "../../spec_helper"
require "colorize"
require "../../../src/tasks/utils/utils.cr"
require "file_utils"
require "sam"

describe "Resilience pod delete Chaos" do
  before_all do
    result = ShellCmd.run_testsuite("setup")
    result[:status].success?.should be_true
  end


  it "'pod_delete' A 'Good' CNF should not crash when pod delete occurs", tags: ["pod_delete"]  do
    begin
      ShellCmd.cnf_install("--cnf-config sample-cnfs/sample-coredns-cnf/cnti-testsuite.yaml")
      result = ShellCmd.run_testsuite("pod_delete")
      result[:status].success?.should be_true
      (/(PASSED).*(pod_delete chaos test passed)/ =~ result[:output]).should_not be_nil
      (/> Litmus pod-delete on Deployment\/coredns-coredns in cnti-default: verdict Pass; target (deployment coredns-coredns|pod coredns-coredns-\S+) \((targeted|reverted)\)/ =~ result[:output]).should_not be_nil
      verify_task_result("pod_delete", "passed")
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

  it "'pod_delete' ends as an error with the reason when the fault template cannot be fetched", tags: ["pod_delete"] do
    begin
      ShellCmd.cnf_install("--cnf-config sample-cnfs/sample-coredns-cnf/cnti-testsuite.yaml")
      # A chaos-charts mirror that does not answer, and one network attempt.
      result = ShellCmd.run_testsuite("pod_delete", cmd_prefix: "CNTI_TESTSUITE_CHAOS_CHARTS_URL=https://127.0.0.1:9 CNTI_TESTSUITE_NETWORK_RETRY_ATTEMPTS=1")
      result[:status].exit_code.should eq(2)
      (/ERROR.*pod_delete not run: litmus fault pod-delete could not be downloaded from https:\/\/127\.0\.0\.1:9\/faults\/kubernetes\/pod-delete\/fault\.yaml: / =~ result[:output]).should_not be_nil
      verify_task_result("pod_delete", "error")
      # Nothing of the CNF was touched: no chaos annotation, no engine.
      deployment = KubectlClient::Get.resource("deployment", "coredns-coredns", DEFAULT_CNF_NAMESPACE)
      deployment.dig?("metadata", "annotations", "litmuschaos.io/chaos").should be_nil
    ensure
      result = ShellCmd.cnf_uninstall()
      result[:status].success?.should be_true
    end
  end

  it "'pod_delete' targets each Deployment by a label that selects only its own pods", tags: ["pod_delete"] do
    begin
      ShellCmd.cnf_install("--cnf-config sample-cnfs/sample-shared-selector/cnti-testsuite.yaml")
      result = ShellCmd.run_testsuite("pod_delete", cmd_prefix: "CNTI_TESTSUITE_LOG_LEVEL=info")
      result[:status].success?.should be_true
      # The shared first pair app.kubernetes.io/instance=shared must not be used.
      (/Targeting Deployment\/shared-a with app.kubernetes.io\/name=shared-a \(1 pod\(s\)\)/ =~ result[:output]).should_not be_nil
      (/Targeting Deployment\/shared-b with app.kubernetes.io\/name=shared-b \(1 pod\(s\)\)/ =~ result[:output]).should_not be_nil
      (/No uniquely selecting label/ =~ result[:output]).should be_nil
      verify_task_result("pod_delete", "passed")
    ensure
      result = ShellCmd.cnf_uninstall()
      result[:status].success?.should be_true
      result = ShellCmd.run_testsuite("setup:uninstall_litmus")
      result[:status].success?.should be_true
    end
  end

  it "'pod_delete' leaves out a workload with a single selector label that owns no pod", tags: ["pod_delete"] do
    begin
      ShellCmd.cnf_install("--cnf-config sample-cnfs/sample-single-label-no-pods/cnti-testsuite.yaml")
      result = ShellCmd.run_testsuite("pod_delete", cmd_prefix: "CNTI_TESTSUITE_LOG_LEVEL=info")
      result[:status].success?.should be_true
      # The idle Deployment's only label also selects the running one's pod (#2897).
      (/Deployment\/single-label-idle in single-label-no-pods owns no pod, pod_delete has nothing to target/ =~ result[:output]).should_not be_nil
      (/Targeting Deployment\/single-label-running with app=single-label \(1 pod\(s\)\)/ =~ result[:output]).should_not be_nil
      verify_task_result("pod_delete", "passed")
    ensure
      result = ShellCmd.cnf_uninstall()
      result[:status].success?.should be_true
      result = ShellCmd.run_testsuite("setup:uninstall_litmus")
      result[:status].success?.should be_true
    end
  end

  it "'pod_delete' runs one experiment per workload, not one per container", tags: ["pod_delete"] do
    begin
      # One Deployment with two containers (#2897).
      ShellCmd.cnf_install("--cnf-config sample-cnfs/sample-mixed-rootfs/cnti-testsuite.yaml")
      result = ShellCmd.run_testsuite("pod_delete")
      result[:status].success?.should be_true
      verify_task_result("pod_delete", "passed")
      yaml = YAML.parse(File.read(CNFManager::Points::Results.latest))
      item = yaml["items"].as_a.find { |i| i["name"].as_s == "pod_delete" }.not_nil!
      runs = item["details"].as_a.map(&.as_s).count { |d| d =~ /^Litmus pod-delete on Deployment\/mixed-rootfs in mixed-rootfs: verdict/ }
      runs.should eq(1)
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
