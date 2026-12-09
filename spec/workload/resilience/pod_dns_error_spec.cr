require "../../spec_helper"
require "colorize"
require "../../../src/tasks/utils/utils.cr"
require "file_utils"
require "sam"

describe "Resilience pod dns error Chaos" do
  before_all do
    result = ShellCmd.run_testsuite("setup")
    result[:status].success?.should be_true
  end


  it "'pod_dns_error' A 'Good' CNF should not crash when pod dns error occurs", tags: ["pod_dns_error"]  do
    begin
      ShellCmd.cnf_install("--cnf-config example-cnfs/envoy/cnti-testsuite.yaml")
      result = ShellCmd.run_testsuite("pod_dns_error")
      result[:status].success?.should be_true
      # The kind cluster runs containerd; the fault must run there, not be skipped.
      (/(PASSED).*(pod_dns_error chaos test passed)/ =~ result[:output]).should_not be_nil
      (/> Litmus pod-dns-error on Deployment\/envoy in .*: verdict Pass; target (deployment envoy|pod envoy-\S+) \((targeted|reverted)\)/ =~ result[:output]).should_not be_nil
      verify_task_result("pod_dns_error", "passed")
      
      latest_results = CNFManager::Points::Results.latest
      File.exists?(latest_results).should be_true
      yaml = YAML.parse(File.read(latest_results))
      item = yaml["items"].as_a.find { |i| i["name"].as_s == "pod_dns_error" }
      item.should_not be_nil
      (item.not_nil!["status"].as_s == "skipped" || item.not_nil!["status"].as_s == "passed").should be_true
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

  it "'pod_dns_error' is not applicable when every container has a read-only root file system", tags: ["pod_dns_error"] do
    begin
      ShellCmd.cnf_install("--cnf-config sample-cnfs/sample-readonly-rootfs/cnti-testsuite.yaml")
      result = ShellCmd.run_testsuite("pod_dns_error")
      result[:status].success?.should be_true
      (/(N\/A).*(pod_dns_error not applicable: every workload has only containers with a read-only root file system)/ =~ result[:output]).should_not be_nil
      verify_task_result("pod_dns_error", "na")
      # Nothing was injected: no engine ran.
      (/Litmus pod-dns-error on .*: verdict/ =~ result[:output]).should be_nil
    ensure
      result = ShellCmd.cnf_uninstall()
      result[:status].success?.should be_true
      result = ShellCmd.run_testsuite("setup:uninstall_litmus")
      result[:status].success?.should be_true
    end
  end

  it "'pod_dns_error' fails on a workload litmus cannot target, though the other one could not be injected", tags: ["pod_dns_error"] do
    begin
      ShellCmd.cnf_install("--cnf-config sample-cnfs/sample-readonly-and-unlabeled/cnti-testsuite.yaml")
      result = ShellCmd.run_testsuite("pod_dns_error")
      # Not N/A: the finding on the untargetable workload decides the verdict.
      (/(FAILED).*(pod_dns_error chaos test failed)/ =~ result[:output]).should_not be_nil
      (/pod_dns_error not applicable/ =~ result[:output]).should be_nil
      verify_task_result("pod_dns_error", "failed")

      yaml = YAML.parse(File.read(CNFManager::Points::Results.latest))
      item = yaml["items"].as_a.find { |i| i["name"].as_s == "pod_dns_error" }.not_nil!
      item["details"].as_a.map(&.as_s).any? { |d| d =~ /^Deployment\/readonly-rootfs in \S+: every container has a read-only root file system/ }.should be_true
      impacted = item["impacted_resources"].as_a.map { |r| r["name"].as_s }
      impacted.should contain("expression-selector")
    ensure
      result = ShellCmd.cnf_uninstall()
      result[:status].success?.should be_true
      result = ShellCmd.run_testsuite("setup:uninstall_litmus")
      result[:status].success?.should be_true
    end
  end

  it "'pod_dns_error' injects into the writable container when the first one is read-only", tags: ["pod_dns_error"] do
    begin
      ShellCmd.cnf_install("--cnf-config sample-cnfs/sample-mixed-rootfs/cnti-testsuite.yaml")
      result = ShellCmd.run_testsuite("pod_dns_error")
      result[:status].success?.should be_true
      (/(PASSED).*(pod_dns_error chaos test passed)/ =~ result[:output]).should_not be_nil
      verify_task_result("pod_dns_error", "passed")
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
