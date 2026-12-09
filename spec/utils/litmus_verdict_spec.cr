require "../spec_helper"

describe "LitmusManager.chaos_failure_summary" do
  it "extracts the failStep and every non-passing probe", tags: ["points"] do
    raw = {
      status: {
        experimentStatus: {verdict: "Fail", failStep: "AUT: Running check failed"},
        probeStatuses:    [
          {name: "app-ready", status: {verdict: "Failed", description: "pod not ready after chaos"}},
          {name: "node-back", status: {verdict: "Passed"}},
        ],
      },
    }.to_json

    summary = LitmusManager.chaos_failure_summary(raw).not_nil!
    summary.should contain("failStep: AUT: Running check failed")
    summary.should contain("probe app-ready: Failed (pod not ready after chaos)")
    summary.should_not contain("node-back")
  end

  it "reports why an experiment could not run", tags: ["points"] do
    helper = {source: "pod-dns-error-helper-vwv22", errorCode: "CONTAINER_RUNTIME_ERROR", phase: "PreChaos", reason: "no running target container found"}.to_json
    raw = {status: {experimentStatus: {verdict: "Error", errorOutput: {errorCode: "CONTAINER_RUNTIME_ERROR", reason: helper}}}}.to_json
    LitmusManager.chaos_failure_summary(raw).should eq("error CONTAINER_RUNTIME_ERROR: no running target container found (PreChaos)")

    plain = {status: {experimentStatus: {verdict: "Error", errorOutput: {errorCode: "NON_USER_FRIENDLY_ERROR", reason: "err: exit status 1"}}}}.to_json
    LitmusManager.chaos_failure_summary(plain).should eq("error NON_USER_FRIENDLY_ERROR: err: exit status 1")
  end

  it "names every engine differently", tags: ["points"] do
    names = (1..200).map { LitmusManager.engine_name("upf") }
    names.uniq.size.should eq(200)
    names.first.should match(/^upf-[0-9a-f]{8}$/)
  end

  it "returns nil when there is no detail to report", tags: ["points"] do
    LitmusManager.chaos_failure_summary({status: {experimentStatus: {failStep: "N/A"}}}.to_json).should be_nil
    LitmusManager.chaos_failure_summary("{}").should be_nil
    LitmusManager.chaos_failure_summary("not json at all").should be_nil
  end

  it "names the target litmus recorded and the engine's run time", tags: ["points"] do
    chaos_result = {status: {history: {targets: [{name: "coredns-coredns", kind: "deployment", chaosStatus: "targeted"}]}}}.to_json
    engine = {metadata: {creationTimestamp: "2026-09-24T10:00:00Z"}, status: {experiments: [{lastUpdateTime: "2026-09-24T10:01:05Z"}]}}.to_json
    LitmusManager.chaos_run_summary(chaos_result, engine).should eq "target deployment coredns-coredns (targeted), engine ran 65 s"
  end

  it "says when litmus recorded no target and the engine is gone", tags: ["points"] do
    LitmusManager.chaos_run_summary("{}", "").should eq "target not recorded by litmus"
  end
end

describe "LitmusManager skipped experiments" do
  engine = {
    metadata: {name: "amf-915fea25"},
    status:   {engineStatus: "completed", experiments: [{name: "disk-fill", runner: "amf-915fea25-runner", status: "Skipped", verdict: "Fail", experimentPod: "N/A"}]},
  }.to_json
  ran = {status: {engineStatus: "completed", experiments: [{name: "disk-fill", runner: "amf-1-runner", status: "Completed", verdict: "Pass"}]}}.to_json

  it "names the runner of an experiment litmus skipped", tags: ["points"] do
    LitmusManager.skipped_experiment?(engine).should eq("amf-915fea25-runner")
    LitmusManager.skipped_experiment?(ran).should be_nil
    LitmusManager.skipped_experiment?("{}").should be_nil
    LitmusManager.skipped_experiment?("not json").should be_nil
  end

  it "reads the engine status", tags: ["points"] do
    LitmusManager.engine_status(engine).should eq("completed")
    LitmusManager.engine_status({status: {engineStatus: "initialized"}}.to_json).should eq("initialized")
    LitmusManager.engine_status("").should be_nil
  end

  it "keeps the events about the engine and its runner, oldest first", tags: ["points"] do
    events = JSON.parse({
      items: [
        {involvedObject: {kind: "ChaosEngine", name: "amf-915fea25"}, reason: "ExperimentSkipped", message: "Experiment Job creation failed, skipping Chaos Experiment: disk-fill\nmore", lastTimestamp: "2026-10-04T06:19:38Z"},
        {involvedObject: {kind: "Pod", name: "other-pod"}, reason: "Pulled", message: "irrelevant", lastTimestamp: "2026-10-04T06:19:00Z"},
        {involvedObject: {kind: "Pod", name: "amf-915fea25-runner"}, reason: "Scheduled", message: "Successfully assigned", lastTimestamp: "2026-10-04T06:13:10Z"},
      ],
    }.to_json)
    lines = LitmusManager.skip_events(events, "amf-915fea25", "amf-915fea25-runner")
    lines.should eq([
      "event Pod/amf-915fea25-runner: Scheduled: Successfully assigned",
      "event ChaosEngine/amf-915fea25: ExperimentSkipped: Experiment Job creation failed, skipping Chaos Experiment: disk-fill",
    ])
  end

  it "hands the skipped experiments over once", tags: ["points"] do
    LitmusManager.take_skipped.should eq([] of String)
  end
end

describe "LitmusManager helper pods denied by admission (#2938)" do
  vap = %(pods "pod-network-latency-helper-x7k2p" is forbidden: ValidatingAdmissionPolicy 'restrict-node-selection' with binding 'restrict-node-selection-binding' denied request: Setting the nodeName field is prohibited.)

  it "reads the denial litmus reports for a helper it could not create", tags: ["points"] do
    raw = {status: {experimentStatus: {verdict: "Fail", errorOutput: {errorCode: "GENERIC_ERROR", reason: "unable to create helper pod: #{vap}"}}}}.to_json
    LitmusManager.helper_creation_denial(raw).should eq "ValidatingAdmissionPolicy 'restrict-node-selection' with binding 'restrict-node-selection-binding' denied request: Setting the nodeName field is prohibited."
  end

  it "reads the ChaosResult of a pod-network-latency run whose helper a ValidatingAdmissionPolicy denied", tags: ["points"] do
    # As recorded on kind (Kubernetes v1.37.0) with go-runner 3.34.0 and a
    # policy that sets no reason of its own: the default reason, Forbidden.
    raw = {status: {experimentStatus: {phase: "Error", verdict: "Error", errorOutput: {errorCode: "GENERIC_ERROR", reason: %({"errorCode":"GENERIC_ERROR","phase":"ChaosInject","reason":"unable to create helper pod: pods \\"pod-network-latency-helper-pt8eyq\\" is forbidden: ValidatingAdmissionPolicy 'restrict-node-selection' with binding 'restrict-node-selection-binding' denied request: Setting the nodeName field is prohibited."})}}}}.to_json
    LitmusManager.helper_creation_denial(raw).should eq "ValidatingAdmissionPolicy 'restrict-node-selection' with binding 'restrict-node-selection-binding' denied request: Setting the nodeName field is prohibited."
  end

  it "reads the denial of a ValidatingAdmissionPolicy with reason Invalid", tags: ["points"] do
    invalid = %(unable to create helper pod: Pod "pod-memory-hog-helper-q1w2e" is invalid: : ValidatingAdmissionPolicy 'restrict-node-selection' with binding 'restrict-node-selection-binding' denied request: Setting the nodeName field is prohibited.)
    raw = {status: {experimentStatus: {verdict: "Fail", errorOutput: {errorCode: "GENERIC_ERROR", reason: invalid}}}}.to_json
    LitmusManager.helper_creation_denial(raw).should eq "ValidatingAdmissionPolicy 'restrict-node-selection' with binding 'restrict-node-selection-binding' denied request: Setting the nodeName field is prohibited."
    other = {status: {experimentStatus: {verdict: "Fail", errorOutput: {errorCode: "GENERIC_ERROR", reason: %(unable to create helper pod: Pod "h" is invalid: spec.containers[0].image: Required value)}}}}.to_json
    LitmusManager.helper_creation_denial(other).should be_nil
  end

  it "reads a webhook's denial, which carries no resource prefix", tags: ["points"] do
    webhook = %(unable to create helper pod: admission webhook "validate.kyverno.svc-fail" denied the request: policy Pod/cnti-default/h for resource violation: restrict-node-selection: Setting the nodeName field is prohibited.)
    raw = {status: {experimentStatus: {verdict: "Fail", errorOutput: {errorCode: "GENERIC_ERROR", reason: webhook}}}}.to_json
    LitmusManager.helper_creation_denial(raw).should eq %(admission webhook "validate.kyverno.svc-fail" denied the request: policy Pod/cnti-default/h for resource violation: restrict-node-selection: Setting the nodeName field is prohibited.)
  end

  it "does not take RBAC or an unreachable webhook for a denial", tags: ["points"] do
    rbac = {status: {experimentStatus: {verdict: "Fail", errorOutput: {errorCode: "GENERIC_ERROR", reason: %(unable to create helper pod: pods is forbidden: User "system:serviceaccount:cnti-default:pod-network-latency-sa" cannot create resource "pods" in API group "" in the namespace "cnti-default")}}}}.to_json
    LitmusManager.helper_creation_denial(rbac).should be_nil
    unreachable = {status: {experimentStatus: {verdict: "Fail", errorOutput: {errorCode: "GENERIC_ERROR", reason: %(unable to create helper pod: Internal error occurred: failed calling webhook "validate.kyverno.svc-fail": context deadline exceeded)}}}}.to_json
    LitmusManager.helper_creation_denial(unreachable).should be_nil
  end

  it "tells RBAC from a policy whose own message says it cannot create the resource", tags: ["points"] do
    policy = %(The Pod "cnti-litmus-helper-probe" is invalid: : ValidatingAdmissionPolicy 'no-pinning' with binding 'b' denied request: cannot create resource pods with spec.nodeName)
    LitmusManager.admission_denial?(policy).should be_true
    impersonation = %(Error from server (Forbidden): users "system:serviceaccount:cnti-default:pod-network-latency-sa" is forbidden: User "ci" cannot impersonate resource "serviceaccounts" in API group "" in the namespace "cnti-default")
    LitmusManager.admission_denial?(impersonation).should be_false
  end

  it "reads it when litmus wraps it in the helper's JSON report", tags: ["points"] do
    helper = {source: "pod-dns-error-runner", errorCode: "GENERIC_ERROR", reason: %(unable to create helper pod: pods "h" is forbidden: admission webhook "validate.kyverno.svc" denied the request: no nodeName)}.to_json
    raw = {status: {experimentStatus: {verdict: "Error", errorOutput: {errorCode: "GENERIC_ERROR", reason: helper}}}}.to_json
    LitmusManager.helper_creation_denial(raw).should eq %(admission webhook "validate.kyverno.svc" denied the request: no nodeName)
  end

  it "ignores any other failure", tags: ["points"] do
    other_helper = {status: {experimentStatus: {verdict: "Fail", errorOutput: {errorCode: "GENERIC_ERROR", reason: "unable to create helper pod: the server was unable to return a response in the time allotted"}}}}.to_json
    LitmusManager.helper_creation_denial(other_helper).should be_nil
    probe = {status: {experimentStatus: {verdict: "Fail", failStep: "AUT: Running check failed"}}}.to_json
    LitmusManager.helper_creation_denial(probe).should be_nil
    LitmusManager.helper_creation_denial("not json").should be_nil
  end

  it "strips kubectl's and the API server's prefixes from a dry run's error", tags: ["points"] do
    LitmusManager.admission_reason("Error from server (Forbidden): error when creating \"/tmp/p.json\": #{vap}\n").should eq "ValidatingAdmissionPolicy 'restrict-node-selection' with binding 'restrict-node-selection-binding' denied request: Setting the nodeName field is prohibited."
    LitmusManager.admission_reason(%(The Pod "cnti-litmus-helper-probe" is invalid: : ValidatingAdmissionPolicy 'cnti-spec-restrict-node-selection' with binding 'b' denied request: Setting the nodeName field is prohibited.)).should eq "ValidatingAdmissionPolicy 'cnti-spec-restrict-node-selection' with binding 'b' denied request: Setting the nodeName field is prohibited."
    LitmusManager.admission_reason(%(Error from server: error when creating "/tmp/p.json": admission webhook "validate.kyverno.svc-fail" denied the request: no nodeName)).should eq %(admission webhook "validate.kyverno.svc-fail" denied the request: no nodeName)
    LitmusManager.admission_reason("something else").should eq "something else"
  end

  it "takes the denial's line, not a warning kubectl prints before it", tags: ["points"] do
    stderr = "Warning: would violate PodSecurity \"restricted:latest\": allowPrivilegeEscalation != false\nError from server (Forbidden): error when creating \"/tmp/p.json\": pods \"cnti-litmus-helper-probe\" is forbidden: ValidatingAdmissionPolicy 'restrict-node-selection' with binding 'b' denied request: Setting the nodeName field is prohibited.\n"
    LitmusManager.admission_denial?(stderr).should be_true
    LitmusManager.admission_reason(stderr).should eq "ValidatingAdmissionPolicy 'restrict-node-selection' with binding 'b' denied request: Setting the nodeName field is prohibited."
    LitmusManager.admission_denial?("Warning: would violate PodSecurity\nUnable to connect to the server: dial tcp: i/o timeout").should be_false
  end

  it "builds the probe as the fault's service account, pinned to a node or left to the scheduler", tags: ["points"] do
    pinned = LitmusManager.helper_probe_pod("ocudu", "worker-1", "pod-network-latency-sa")
    pinned.dig("metadata", "namespace").should eq "ocudu"
    pinned.dig("spec", "nodeName").should eq "worker-1"
    pinned.dig("spec", "serviceAccountName").should eq "pod-network-latency-sa"
    pinned.dig("spec", "containers", 0, "image").as_s.should start_with "litmuschaos.docker.scarf.sh/litmuschaos/go-runner:"
    LitmusManager.helper_probe_pod("ocudu", nil, "pod-network-latency-sa").dig?("spec", "nodeName").should be_nil
  end
end

describe "LitmusManager.not_applicable_uninjected? (#2910)" do
  it "is not applicable when nothing could be injected and nothing failed", tags: ["points"] do
    LitmusManager.not_applicable_uninjected?(true, 0, 2).should be_true
  end

  it "keeps a failure elsewhere, a workload litmus cannot target by label among them", tags: ["points"] do
    LitmusManager.not_applicable_uninjected?(false, 0, 2).should be_false
  end

  it "judges a run that injected into some workload, or found none it could not inject", tags: ["points"] do
    LitmusManager.not_applicable_uninjected?(true, 1, 2).should be_false
    LitmusManager.not_applicable_uninjected?(true, 0, 0).should be_false
  end
end
