require "../spec_helper"
require "../../src/tasks/utils/litmus_manager.cr"
require "../../src/tasks/utils/chaos_templates.cr"

# disk_fill and pod_io_stress write into the target container's root file
# system, and litmus defaults to the pod's first container. The helper names a
# writable container for the engine, or nil when every container is read-only.
describe "LitmusManager.filesystem_fault_target" do
  it "is nil when every container mounts a read-only root file system", tags: ["disk_fill", "pod_io_stress"] do
    containers = JSON.parse(<<-JSON)
      [
        {"name": "mongodb", "securityContext": {"readOnlyRootFilesystem": true}},
        {"name": "sidecar", "securityContext": {"readOnlyRootFilesystem": true}}
      ]
    JSON
    LitmusManager.filesystem_fault_target(containers).should be_nil
  end

  it "names the writable container even when it is not the first one", tags: ["disk_fill", "pod_io_stress"] do
    containers = JSON.parse(<<-JSON)
      [
        {"name": "mongodb", "securityContext": {"readOnlyRootFilesystem": true}},
        {"name": "amf", "securityContext": {"allowPrivilegeEscalation": false}}
      ]
    JSON
    LitmusManager.filesystem_fault_target(containers).should eq("amf")
  end

  it "names a container that has no securityContext at all", tags: ["disk_fill", "pod_io_stress"] do
    containers = JSON.parse(<<-JSON)
      [
        {"name": "amf"}
      ]
    JSON
    LitmusManager.filesystem_fault_target(containers).should eq("amf")
  end

  it "names a container that explicitly keeps the root file system writable", tags: ["disk_fill", "pod_io_stress"] do
    containers = JSON.parse(<<-JSON)
      [
        {"name": "webui", "securityContext": {"readOnlyRootFilesystem": false}}
      ]
    JSON
    LitmusManager.filesystem_fault_target(containers).should eq("webui")
  end

  it "is nil for an empty container list", tags: ["disk_fill", "pod_io_stress"] do
    LitmusManager.filesystem_fault_target(JSON.parse("[]")).should be_nil
  end
end

# Without an ephemeral-storage limit litmus fills EPHEMERAL_STORAGE_MEBIBYTES,
# so disk_fill sets it only for a target container that has no limit.
describe "LitmusManager.ephemeral_storage_limit" do
  it "is the named container's limit", tags: ["disk_fill"] do
    containers = JSON.parse(<<-JSON)
      [
        {"name": "sidecar"},
        {"name": "amf", "resources": {"limits": {"memory": "1Gi", "ephemeral-storage": "2Gi"}}}
      ]
    JSON
    LitmusManager.ephemeral_storage_limit(containers, "amf").should eq("2Gi")
  end

  it "is nil when the named container limits other resources only", tags: ["disk_fill"] do
    containers = JSON.parse(<<-JSON)
      [
        {"name": "amf", "resources": {"limits": {"memory": "1Gi"}}},
        {"name": "sidecar", "resources": {"limits": {"ephemeral-storage": "2Gi"}}}
      ]
    JSON
    LitmusManager.ephemeral_storage_limit(containers, "amf").should be_nil
  end

  it "is nil when the named container has no resources", tags: ["disk_fill"] do
    containers = JSON.parse(%([{"name": "amf"}]))
    LitmusManager.ephemeral_storage_limit(containers, "amf").should be_nil
  end
end

# Left empty, EPHEMERAL_STORAGE_MEBIBYTES makes litmus fill nothing in a
# container without a limit (#2897): the engine always carries the size.
describe "ChaosTemplates::DiskFill" do
  it "sets FILL_PERCENTAGE and a non-empty EPHEMERAL_STORAGE_MEBIBYTES", tags: ["disk_fill"] do
    engine = YAML.parse(ChaosTemplates::DiskFill.new("t", "disk-fill", "ns", "deployment", "app", "x", target_container: "amf").to_s)
    env = engine.dig("spec", "experiments", 0, "spec", "components", "env").as_a
    value = ->(name : String) { env.find { |e| e["name"].as_s == name }.try(&.["value"].as_s) }
    value.call("FILL_PERCENTAGE").should eq("80")
    value.call("EPHEMERAL_STORAGE_MEBIBYTES").should eq(LitmusManager::DISK_FILL_MEBIBYTES.to_s)
    value.call("EPHEMERAL_STORAGE_MEBIBYTES").should_not eq("0")
    value.call("DISK_FILL_PERCENTAGE").should be_nil
  end
end

# disk_fill leaves a workload not tested, instead of failed, when the helper
# could not inject the fault: the chaosresult of the CI run on CoreDNS, whose
# image has no /home for the helper's file.
describe "LitmusManager.inject_error" do
  inject_error_result = <<-JSON
    {"status": {"experimentStatus": {"phase": "Error", "verdict": "Error", "failStep": "N/A",
      "errorOutput": {"errorCode": "CHAOS_INJECT_ERROR",
        "reason": "{\\"source\\":\\"disk-fill-helper-xmtv4\\",\\"errorCode\\":\\"CHAOS_INJECT_ERROR\\",\\"phase\\":\\"ChaosInject\\",\\"reason\\":\\"dd: failed to open '/proc/4870/root/home/diskfill': No such file or directory\\\\n\\"}"}}}}
  JSON

  it "is the helper's reason for an injection error", tags: ["disk_fill"] do
    reason = LitmusManager.inject_error(inject_error_result).not_nil!
    reason.should contain("CHAOS_INJECT_ERROR")
    reason.should contain("dd: failed to open '/proc/4870/root/home/diskfill'")
  end

  it "is nil for a failed experiment that was injected", tags: ["disk_fill"] do
    failed = %({"status": {"experimentStatus": {"verdict": "Fail", "failStep": "AUT: Running", "errorOutput": {"errorCode": "STATUS_CHECKS_ERROR", "reason": "pod not ready"}}}})
    LitmusManager.inject_error(failed).should be_nil
  end

  it "is nil for an empty or unparsable chaosresult", tags: ["disk_fill"] do
    LitmusManager.inject_error("").should be_nil
    LitmusManager.inject_error("not json").should be_nil
  end
end

# Only the helper's failure to create its file leaves a workload not tested;
# a dd that fails while writing is a failure under the load, the CNF's.
describe "LitmusManager.disk_fill_missing_directory" do
  missing_home = <<-JSON
    {"status": {"experimentStatus": {"phase": "Error", "verdict": "Error", "failStep": "N/A",
      "errorOutput": {"errorCode": "CHAOS_INJECT_ERROR",
        "reason": "{\\"source\\":\\"disk-fill-helper-xmtv4\\",\\"errorCode\\":\\"CHAOS_INJECT_ERROR\\",\\"phase\\":\\"ChaosInject\\",\\"reason\\":\\"dd: failed to open '/proc/4870/root/home/diskfill': No such file or directory\\\\n\\"}"}}}}
  JSON
  disk_full = <<-JSON
    {"status": {"experimentStatus": {"phase": "Error", "verdict": "Error", "failStep": "N/A",
      "errorOutput": {"errorCode": "CHAOS_INJECT_ERROR",
        "reason": "{\\"source\\":\\"disk-fill-helper-r2bcw\\",\\"errorCode\\":\\"CHAOS_INJECT_ERROR\\",\\"phase\\":\\"ChaosInject\\",\\"reason\\":\\"dd: error writing '/proc/4364/root/home/diskfill': No space left on device\\\\n41+0 records in\\\\n40+0 records out\\\\n\\"}"}}}}
  JSON

  it "is the helper's reason when dd could not create /home/diskfill", tags: ["disk_fill"] do
    LitmusManager.disk_fill_missing_directory(missing_home).not_nil!.should contain("/home/diskfill': No such file or directory")
  end

  it "is nil when dd failed while writing, such as on a full disk", tags: ["disk_fill"] do
    LitmusManager.disk_fill_missing_directory(disk_full).should be_nil
  end

  it "is nil for a failed experiment that was injected", tags: ["disk_fill"] do
    failed = %({"status": {"experimentStatus": {"verdict": "Fail", "errorOutput": {"errorCode": "STATUS_CHECKS_ERROR", "reason": "pod not ready"}}}})
    LitmusManager.disk_fill_missing_directory(failed).should be_nil
  end
end
