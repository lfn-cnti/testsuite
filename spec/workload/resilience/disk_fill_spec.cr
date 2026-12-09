require "../../spec_helper"
require "colorize"
require "../../../src/tasks/utils/utils.cr"
require "file_utils"
require "sam"

describe "Resilience Disk Fill Chaos" do
  before_all do
    result = ShellCmd.run_testsuite("setup")
    result[:status].success?.should be_true
  end


  it "'disk_fill' does not test a container without /home, where litmus writes its file", tags: ["disk_fill"]  do
    begin
      # The coredns image is built from scratch: it has no /home, so litmus's
      # helper cannot create its file there and nothing would be filled.
      ShellCmd.cnf_install("--cnf-config sample-cnfs/sample-coredns-cnf/cnti-testsuite.yaml --skip-wait-for-install")
      result = ShellCmd.run_testsuite("disk_fill")
      result[:status].success?.should be_true
      (/(SKIPPED).*(disk_fill: 1 of 1 workload\(s\) not tested)/ =~ result[:output]).should_not be_nil
      result[:output].should contain("Deployment/coredns-coredns in cnti-default: not tested, container coredns has no /home directory, where Litmus's disk-fill helper writes its file")
      result[:output].should_not contain("Litmus disk-fill on Deployment/coredns-coredns")
      verify_task_result("disk_fill", "skipped")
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

  it "'disk_fill' passes without injecting when every container has a read-only root file system", tags: ["disk_fill"] do
    begin
      ShellCmd.cnf_install("--cnf-config sample-cnfs/sample-zombie-readonly-rootfs/cnti-testsuite.yaml")
      result = ShellCmd.run_testsuite("disk_fill")
      result[:status].success?.should be_true
      (/(PASSED).*(disk_fill chaos test passed: every container has a read-only root file system)/ =~ result[:output]).should_not be_nil
      verify_task_result("disk_fill", "passed")

      yaml = YAML.parse(File.read(CNFManager::Points::Results.latest))
      item = yaml["items"].as_a.find { |i| i["name"].as_s == "disk_fill" }.not_nil!
      item["details"].as_a.map(&.as_s).any? { |d| d =~ /^Deployment\/zombie-readonly-rootfs in \S+: every container has a read-only root file system/ }.should be_true
      item["impacted_resources"]?.should be_nil
    ensure
      result = ShellCmd.cnf_uninstall()
      result[:status].success?.should be_true
      result = ShellCmd.run_testsuite("setup:uninstall_litmus")
      result[:status].success?.should be_true
    end
  end

  it "'disk_fill' injects into the writable container when the first one is read-only", tags: ["disk_fill"] do
    begin
      ShellCmd.cnf_install("--cnf-config sample-cnfs/sample-mixed-rootfs/cnti-testsuite.yaml")
      result = ShellCmd.run_testsuite("disk_fill")
      result[:status].success?.should be_true
      (/(PASSED).*(disk_fill chaos test passed)/ =~ result[:output]).should_not be_nil
      # The size each fill is given, read from the running pods: 80 % of a
      # limit, or a fixed size without one, which litmus otherwise leaves at 0.
      result[:output].should contain("Deployment/mixed-rootfs in mixed-rootfs: container writable has an ephemeral-storage limit of 100Mi, disk_fill fills 80 % of it")
      result[:output].should contain("Deployment/no-limit in mixed-rootfs: container writable has no ephemeral-storage limit, disk_fill writes 500 MiB into it")
      (/> Litmus disk-fill on Deployment\/mixed-rootfs in mixed-rootfs: verdict Pass/ =~ result[:output]).should_not be_nil
      (/> Litmus disk-fill on Deployment\/no-limit in mixed-rootfs: verdict Pass/ =~ result[:output]).should_not be_nil
      result[:output].should_not contain("removed the partly written")
      verify_task_result("disk_fill", "passed")
    ensure
      result = ShellCmd.cnf_uninstall()
      result[:status].success?.should be_true
      result = ShellCmd.run_testsuite("setup:uninstall_litmus")
      result[:status].success?.should be_true
    end
  end

  it "'disk_fill' is not applicable to a bare Pod, which litmus cannot target", tags: ["disk_fill"] do
    begin
      ShellCmd.cnf_install("--cnf-config sample-cnfs/sample-immutable-fs/cnti-testsuite.yaml")
      result = ShellCmd.run_testsuite("disk_fill")
      (/(N\/A).*(disk_fill not applicable: no Deployment, StatefulSet or DaemonSet for litmus to target)/ =~ result[:output]).should_not be_nil
      verify_task_result("disk_fill", "na")

      yaml = YAML.parse(File.read(CNFManager::Points::Results.latest))
      item = yaml["items"].as_a.find { |i| i["name"].as_s == "disk_fill" }.not_nil!
      item["details"].as_a.map(&.as_s).any?(&.starts_with?("Pod/nginx in cnfspace: litmus cannot target a Pod")).should be_true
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
