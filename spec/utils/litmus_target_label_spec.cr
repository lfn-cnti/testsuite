require "../spec_helper"
require "../../src/tasks/utils/litmus_manager.cr"

# The pods a chaos test may target are the workload's own, matched through
# ownerReferences in one pod list (#2897): directly for a StatefulSet or
# DaemonSet, through a ReplicaSet the workload controls for a Deployment.
describe "LitmusManager.owned_pod_items" do
  owner = ->(uid : String) { %("ownerReferences": [{"uid": "#{uid}", "controller": true}]) }
  replicasets = JSON.parse(%([
    {"metadata": {"uid": "rs-web", #{owner.call("dep-web")}}},
    {"metadata": {"uid": "rs-other", #{owner.call("dep-other")}}}
  ])).as_a
  pods = JSON.parse(%([
    {"metadata": {"name": "web-1", "uid": "p1", #{owner.call("rs-web")}}},
    {"metadata": {"name": "web-2", "uid": "p2", #{owner.call("rs-web")}}},
    {"metadata": {"name": "other-1", "uid": "p3", #{owner.call("rs-other")}}},
    {"metadata": {"name": "db-0", "uid": "p4", #{owner.call("sts-db")}}},
    {"metadata": {"name": "bare", "uid": "p5"}}
  ])).as_a

  it "finds a Deployment's pods through its ReplicaSets", tags: ["points"] do
    LitmusManager.owned_pod_items("dep-web", replicasets, pods).map(&.dig("metadata", "name").as_s).should eq(["web-1", "web-2"])
  end

  it "finds a StatefulSet's pods directly", tags: ["points"] do
    LitmusManager.owned_pod_items("sts-db", [] of JSON::Any, pods).map(&.dig("metadata", "name").as_s).should eq(["db-0"])
  end

  it "finds nothing for a workload that owns no pod", tags: ["points"] do
    LitmusManager.owned_pod_items("dep-idle", replicasets, pods).should be_empty
  end
end

# Showing no pod is taken for idle only when the workload is not meant to
# run any; otherwise the pods are listed again.
describe "LitmusManager.expects_pods?" do
  it "follows a Deployment's or StatefulSet's replicas, 1 when unset", tags: ["points"] do
    LitmusManager.expects_pods?("Deployment", JSON.parse(%({"spec": {"replicas": 0}}))).should be_false
    LitmusManager.expects_pods?("StatefulSet", JSON.parse(%({"spec": {"replicas": 3}}))).should be_true
    LitmusManager.expects_pods?("Deployment", JSON.parse(%({"spec": {}}))).should be_true
  end

  it "follows a DaemonSet's desired number of scheduled pods", tags: ["points"] do
    LitmusManager.expects_pods?("DaemonSet", JSON.parse(%({"status": {"desiredNumberScheduled": 0}}))).should be_false
    LitmusManager.expects_pods?("DaemonSet", JSON.parse(%({"status": {"desiredNumberScheduled": 2}}))).should be_true
  end
end
