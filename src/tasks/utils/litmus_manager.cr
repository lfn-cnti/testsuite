module LitmusManager

  # renovate: datasource=github-tags depName=litmuschaos/chaos-charts
  Version = "3.31.0"
  # Where the fault templates come from; CNTI_TESTSUITE_CHAOS_CHARTS_URL names
  # a mirror of the chaos-charts tree (the same layout, faults/kubernetes/...).
  CHAOS_CHARTS_ENV = "CNTI_TESTSUITE_CHAOS_CHARTS_URL"
  CHAOS_CHARTS = "https://raw.githubusercontent.com/litmuschaos/chaos-charts/#{Version}"

  # Without a trailing slash: the fault paths are appended with their own.
  def self.chaos_charts : String
    (ENV[CHAOS_CHARTS_ENV]?.presence || CHAOS_CHARTS).rstrip('/')
  end

  # Raised when a fault's template could not be fetched (after the network
  # retries) or its experiment could not be applied: the test has nothing to
  # inject and ends ERROR with this message, not "Unexpected error occurred"
  # (#2832, #2806).
  class FaultInstallError < Exception
    def initialize(fault : String, step : String, reason : String)
      super("litmus fault #{fault} could not be #{step}: #{reason}")
    end
  end

  # Raised when an experiment's verdict cannot be read, even after retries:
  # the experiment's outcome is unknown, so the test ends ERROR with this
  # message rather than recording a failure the CNF did not have.
  class VerdictReadError < Exception
  end
  NODE_LABEL = "kubernetes.io/hostname"
  #https://raw.githubusercontent.com/litmuschaos/chaos-operator/v2.14.x/deploy/operator.yaml
  LITMUS_OPERATOR = "https://litmuschaos.github.io/litmus/litmus-operator-v#{LitmusManager::Version}.yaml"
  # The faults the workload tests install. airgap_prepare fetches their
  # manifests so a disconnected run can install them from the bundle.
  FAULTS = [
    "disk-fill",
    "pod-delete",
    "pod-dns-error",
    "pod-io-stress",
    "pod-memory-hog",
    "pod-network-corruption",
    "pod-network-duplication",
    "pod-network-latency",
  ]

  # for node drain; live with the chaos templates, not in the CWD
  def self.downloaded_operator_file : String
    File.join(chaos_manifests_path, "litmus-operator-downloaded.yaml")
  end

  # The operator manifest to apply. Online it is the released URL, as before;
  # offline it is the bundle's cached copy written next to the experiments.
  def self.operator_manifest : String
    return LITMUS_OPERATOR unless Offline.enabled?
    path = downloaded_operator_file
    download_file(LITMUS_OPERATOR, path)
    use_local_images(path)
  end

  # The released manifests pull every pod image, which fails on a cluster that
  # cannot reach a registry even when the images were loaded into its nodes.
  # Rewrite that policy in the copy the offline run applies, keeping the
  # bundle's original manifest untouched.
  def self.use_local_images(path : String) : String
    return path unless Offline.enabled?
    content = File.read(path)
    patched = content.gsub(OFFLINE_PULL_POLICY, "\\1imagePullPolicy: IfNotPresent")
    # The pod-dns-error fault omits imagePullPolicy, and the chaos runner then
    # defaults it to Always, so its experiment job waits for a pull that cannot
    # happen offline. Add the policy to each image that omits one, leaving the
    # policies of the other images alone.
    patched = patched.gsub(OFFLINE_MISSING_PULL_POLICY, "\\0\\1imagePullPolicy: IfNotPresent\n")
    File.write(path, patched) if patched != content
    path
  end

  def self.modified_operator_file : String
    File.join(chaos_manifests_path, "litmus-operator-modified.yaml")
  end

  LITMUS_NAMESPACE = "litmus"
  LITMUS_K8S_DOMAIN = "litmuschaos.io"
  OFFLINE_PULL_POLICY = /^(\s*)imagePullPolicy:\s*["']?Always["']?\s*$/m
  OFFLINE_MISSING_PULL_POLICY = /^([ \t]*)image:[ \t]*["']?([^"'\s]+)["']?[^\n]*\n(?![ \t]*imagePullPolicy:)/m

  # Label pair that selects exactly the pods of `resource`, so a chaos engine
  # appinfo targets this workload and not every pod sharing a broad selector.
  # A selector like app.kubernetes.io/instance=<release> matches a whole Helm
  # release, which made pod-io-stress stress a random free5gc pod instead of
  # the tested deployment. When several selector labels exist, the first pair
  # whose value is carried by exactly the resource's own pods (owner-ref match)
  # wins. Falls back to the first selector label pair -- the historical
  # behavior -- when no pair resolves uniquely or when there is a single one,
  # and returns nil when the resource owns no pod at all.
  def self.resource_target_label(resource : NamedTuple(kind: String, name: String, namespace: String)) : {String, String}?
    logger = Log.for("LitmusManager.resource_target_label")
    selector_labels = KubectlClient::Get.resource_spec_labels(resource[:kind], resource[:name], resource[:namespace])
    labels = selector_labels.as_h?
    unless labels && !labels.empty?
      logger.info { "No selector label for #{resource[:kind]}/#{resource[:name]}; targeting app.kubernetes.io/name=#{resource[:name]}" }
      return {"app.kubernetes.io/name", resource[:name]}
    end

    # Whatever the number of selector labels, the workload's own pods are
    # resolved first: a single label used to be returned at once, so a
    # workload that owns no pod was targeted by it, and litmus injected into
    # whatever pods carry it, another workload's among them (#2897).
    ordered = labels.to_a

    # The owned pods come from one pod list and, for a Deployment, one
    # ReplicaSet list, matched through ownerReferences: walking the
    # descendant tree costs several namespace-wide lists per pod, and its
    # snapshot of the pods could disagree with the list the labels are
    # matched against.
    workload = KubectlClient::Get.resource(resource[:kind], resource[:name], resource[:namespace])
    workload_uid = workload.dig?("metadata", "uid").try(&.as_s?)
    unless workload_uid
      logger.warn { "#{resource[:kind]}/#{resource[:name]} could not be read; falling back to #{ordered[0][0]}=#{ordered[0][1]}" }
      return {ordered[0][0].to_s, ordered[0][1].as_s}
    end
    items, owned = owned_pods(resource, workload_uid)

    # A workload that should run pods but shows none was caught between a
    # pod's deletion and its replacement: it is listed once more, and if
    # it still shows none it keeps the historical fallback rather than
    # being taken for idle.
    if owned.empty? && expects_pods?(resource[:kind], workload)
      sleep 2.seconds
      items, owned = owned_pods(resource, workload_uid)
      if owned.empty?
        logger.warn { "#{resource[:kind]}/#{resource[:name]} should run pods but none is listed; falling back to #{ordered[0][0]}=#{ordered[0][1]}" }
        return {ordered[0][0].to_s, ordered[0][1].as_s}
      end
    end
    owned_size = owned.size

    # A workload that owns no pod (scaled to zero, or a backend that never
    # came up) has nothing to target: a broad fallback selector would stress
    # a random pod of the release instead.
    if owned_size == 0
      logger.warn { "#{resource[:kind]}/#{resource[:name]} owns no pod; nothing to target" }
      return nil
    end

    ordered.each do |key, value|
      key_s = key.to_s
      value_s = value.as_s
      matching = items.count do |pod|
        pod.dig?("metadata", "labels", key_s).try(&.as_s?) == value_s
      end
      if matching == owned_size
        logger.info { "Targeting #{resource[:kind]}/#{resource[:name]} with #{key_s}=#{value_s} (#{matching} pod(s))" }
        return {key_s, value_s}
      end
    end

    logger.warn { "No uniquely selecting label for #{resource[:kind]}/#{resource[:name]}; falling back to #{ordered[0][0]}=#{ordered[0][1]}" }
    {ordered[0][0].to_s, ordered[0][1].as_s}
  end

  # The namespace's pods and those of them the workload owns: directly (a
  # StatefulSet's or DaemonSet's pods) or through a ReplicaSet it owns (a
  # Deployment's).
  private def self.owned_pods(resource, workload_uid : String) : {Array(JSON::Any), Array(JSON::Any)}
    items = KubectlClient::Get.resource("pods", namespace: resource[:namespace]).dig?("items").try(&.as_a) || [] of JSON::Any
    replicasets = [] of JSON::Any
    if resource[:kind].downcase == "deployment"
      replicasets = KubectlClient::Get.resource("replicasets", namespace: resource[:namespace]).dig?("items").try(&.as_a) || [] of JSON::Any
    end
    {items, owned_pod_items(workload_uid, replicasets, items)}
  end

  # The pods whose controller is the workload with `workload_uid` or one of
  # the given ReplicaSets that the workload controls.
  def self.owned_pod_items(workload_uid : String, replicasets : Array(JSON::Any), pods : Array(JSON::Any)) : Array(JSON::Any)
    owners = Set{workload_uid}
    replicasets.each do |rs|
      uid = rs.dig?("metadata", "uid").try(&.as_s?)
      owners << uid if uid && controller_uid(rs) == workload_uid
    end
    pods.select { |pod| (uid = controller_uid(pod)) && owners.includes?(uid) }
  end

  private def self.controller_uid(object : JSON::Any) : String?
    refs = object.dig?("metadata", "ownerReferences").try(&.as_a?) || [] of JSON::Any
    ref = refs.find { |r| r["controller"]?.try(&.as_bool?) } || refs.first?
    ref.try(&.dig?("uid")).try(&.as_s?)
  end

  # Whether the workload is meant to run pods now: a Deployment or
  # StatefulSet with replicas (1 when unset), a DaemonSet with nodes to run on.
  def self.expects_pods?(kind : String, workload : JSON::Any) : Bool
    case kind.downcase
    when "daemonset"
      (workload.dig?("status", "desiredNumberScheduled").try(&.as_i?) || 0) > 0
    else
      (workload.dig?("spec", "replicas").try(&.as_i?) || 1) > 0
    end
  end

  # Node the workload identified by `deployment_label=deployment_value` sits on,
  # or nil when it has no pod scheduled anywhere.
  # Node of the workload matching `selector` (a `k=v[,k=v...]` label selector).
  def self.get_workload_node_name(selector : String, namespace) : String?
    scheduled_pod_node_name(namespace, selector)
  end

  # Node of the pod matching `selector`, or nil when none is scheduled.
  #
  # Terminating pods are excluded. They are still listed by `kubectl get pods` and
  # their phase is still Running, so only the deletion timestamp distinguishes
  # them -- and the node one of them names is a node its workload is already
  # leaving, which sends the caller to the wrong node moments later.
  #
  # A pod that is scheduled but still starting does count: it is already bound to
  # its node. A Running pod is preferred when the selector matches several.
  private def self.scheduled_pod_node_name(namespace : String, selector : String) : String?
    logger = Log.for("scheduled_pod_node_name")
    pods = KubectlClient::Get.resource("pods", namespace: namespace, selector: selector)
    items = pods.dig?("items").try(&.as_a) || [] of JSON::Any
    scheduled_pods = items.select do |pod|
      pod.dig?("metadata", "deletionTimestamp").nil? && pod.dig?("spec", "nodeName")
    end
    pod = scheduled_pods.find { |p| p.dig?("status", "phase").try(&.as_s) == "Running" } || scheduled_pods.first?
    node_name = pod.try(&.dig?("spec", "nodeName")).try(&.as_s)
    logger.info { "Selector '#{selector}' in #{namespace} namespace matched #{items.size} pod(s), #{scheduled_pods.size} of them scheduled and not terminating; node: #{node_name || "none"}" }
    node_name
  end

  private def self.get_status_info(chaos_resource, test_name, output_format, namespace) : {Int32, String}
    status_code, status_response, _ = read_status_info(chaos_resource, test_name, output_format, namespace)
    {status_code, status_response}
  end

  # The read with kubectl's stderr, for a caller that reports why it failed.
  private def self.read_status_info(chaos_resource, test_name, output_format, namespace) : {Int32, String, String}
    status_cmd = "kubectl get #{chaos_resource}.#{LITMUS_K8S_DOMAIN} #{test_name} -n #{namespace} -o '#{output_format}'"
    Log.info { "Getting litmus status info: #{status_cmd}" }
    status_code = ProcessExit.code(Process.run("#{status_cmd}", shell: true, output: status_response = IO::Memory.new, error: stderr = IO::Memory.new))
    status_response = status_response.to_s
    Log.info { "status_code: #{status_code}, response: #{status_response}" }
    {status_code, status_response, stderr.to_s.strip}
  end

  private def self.get_status_info_until(chaos_resource, test_name, output_format, timeout, namespace, status : String? = nil, &block)
    started = Time.utc
    last_tick = started
    repeat_with_timeout(timeout: timeout, errormsg: "Litmus response timed-out") do
      if status
        elapsed = (Time.utc - started).to_i
        # Every poll on a TTY (the line rewrites itself); every 30 s when piped,
        # so CI logs get a heartbeat without a line per poll.
        if STDOUT.tty? || (Time.utc - last_tick) >= 30.seconds
          StatusLine.update "#{status} (#{elapsed}s of #{timeout}s)..."
          last_tick = Time.utc
        end
      end
      status_code, status_response = get_status_info(chaos_resource, test_name, output_format, namespace)
      status_code == 0 && yield status_response
    end
  end

  # Name of the chaos engine of one experiment on one workload. The suffix
  # is random and long enough to be unique: a number below 99 repeated within
  # a run, and the second test then reused the engine of the first (#2670).
  def self.engine_name(workload_name : String) : String
    "#{workload_name}-#{Random::Secure.hex(4)}"
  end

  ## wait_for_test will wait for the completion of litmus test
  # Returns false when litmus skipped the experiment: the runner found no
  # experiment to run (ChaosExperiment missing, its job not created, ...), so
  # there is no experiment pod and never a ChaosResult. Waiting for the
  # verdict then would only cost the timeout (#2731).
  def self.wait_for_test(test_name, chaos_experiment_name, args, namespace : String = "default") : Bool
    chaos_result_name = "#{test_name}-#{chaos_experiment_name}"
    Log.info { "wait_for_test: #{chaos_result_name}" }
    # A stop while the experiment runs deletes the engine, and with it the
    # fault litmus injected (#2713).
    RunStop.register("chaosengine #{test_name} in #{namespace}") { delete_engine(test_name, namespace) }
    status = "Waiting for the #{chaos_experiment_name} chaos experiment to finish"
    StatusLine.push "#{status}..."

    skipped = false
    get_status_info_until("chaosengine", test_name, "json", LITMUS_CHAOS_TEST_TIMEOUT, namespace, status) do |raw_engine|
      if skipped_experiment?(raw_engine)
        skipped = true
        true
      else
        ["completed", "stopped"].includes?(engine_status(raw_engine))
      end
    end

    if skipped
      Log.for("LitmusManager.wait_for_test").warn { "#{chaos_result_name}: litmus skipped the experiment, not waiting for a verdict" }
    else
      get_status_info_until("chaosresults", chaos_result_name, "jsonpath={.status.experimentStatus.verdict}", GENERIC_OPERATION_TIMEOUT, namespace, "Waiting for the #{chaos_experiment_name} verdict") do |verdict|
        verdict != "Awaited"
      end
    end
    StatusLine.pop
    !skipped
  end

  def self.engine_status(raw_engine : String) : String?
    JSON.parse(raw_engine).dig?("status", "engineStatus").try(&.as_s?)
  rescue JSON::ParseException
    nil
  end

  # The runner pod of an experiment the engine reports as skipped, nil when
  # no experiment is skipped (or the JSON is not an engine).
  def self.skipped_experiment?(raw_engine : String) : String?
    experiments = JSON.parse(raw_engine).dig?("status", "experiments").try(&.as_a?) || return nil
    skipped = experiments.find { |e| e["status"]?.try(&.as_s?) == "Skipped" } || return nil
    skipped["runner"]?.try(&.as_s?) || "#{JSON.parse(raw_engine).dig?("metadata", "name").try(&.as_s?)}-runner"
  rescue JSON::ParseException
    nil
  end

  # Why litmus skipped: the runner records it as an event on the engine
  # (reason ExperimentSkipped, ExperimentNotFound, JobCreationError, ...) and
  # in its own log, and the ChaosExperiment it looked for may be missing.
  # Every line is collected, none is required: this runs on a cluster where
  # something already went wrong.
  def self.skip_diagnostics(engine_name : String, runner : String, chaos_experiment_name : String, namespace : String) : Array(String)
    lines = [] of String
    begin
      events = KubectlClient::Get.resource("events", namespace: namespace)
      lines.concat(skip_events(events, engine_name, runner))
    rescue ex : KubectlClient::ShellCMD::K8sClientCMDException
      lines << "events of #{namespace} not readable: #{ex.message.to_s.lines.first?}"
    end
    begin
      KubectlClient::Get.resource("chaosexperiment.#{LITMUS_K8S_DOMAIN}", chaos_experiment_name, namespace)
      lines << "ChaosExperiment #{chaos_experiment_name} exists in #{namespace}"
    rescue KubectlClient::ShellCMD::NotFoundError
      lines << "ChaosExperiment #{chaos_experiment_name} not found in #{namespace}"
    rescue ex : KubectlClient::ShellCMD::K8sClientCMDException
      lines << "ChaosExperiment #{chaos_experiment_name}: #{ex.message.to_s.lines.first?}"
    end
    begin
      log = KubectlClient::Utils.logs(runner, namespace: namespace, options: "--tail=15")[:output].to_s.strip
      lines << "runner #{runner} log: #{log.empty? ? "(empty)" : log.lines.map(&.strip).join(" | ")}"
    rescue ex : KubectlClient::ShellCMD::K8sClientCMDException
      lines << "runner #{runner} log not available: #{ex.message.to_s.lines.first?}"
    end
    lines
  end

  # The events about the engine or its runner, newest last, as "reason: message".
  def self.skip_events(events : JSON::Any, engine_name : String, runner : String) : Array(String)
    items = events.dig?("items").try(&.as_a?) || [] of JSON::Any
    about = items.select do |e|
      name = e.dig?("involvedObject", "name").try(&.as_s?) || ""
      name == engine_name || name == runner
    end
    about = about.sort_by { |e| (e["lastTimestamp"]? || e["eventTime"]? || e.dig?("metadata", "creationTimestamp")).try(&.as_s?) || "" }
    about.map do |e|
      "event #{e.dig?("involvedObject", "kind").try(&.as_s?)}/#{e.dig?("involvedObject", "name").try(&.as_s?)}: #{e["reason"]?.try(&.as_s?)}: #{(e["message"]?.try(&.as_s?) || "").lines.first?.to_s.strip}"
    end.last(6)
  end

  # Experiments litmus skipped in the test under way, "<experiment> on
  # <target>: <why>"; read and cleared by the test's verdict.
  @@skipped_experiments = [] of String

  def self.take_skipped : Array(String)
    skipped = @@skipped_experiments
    @@skipped_experiments = [] of String
    skipped
  end

  # Helper pods the cluster's admission control denies (#2938). The faults
  # whose helper reaches the target through the node's container runtime pin
  # that helper to the target's node with spec.nodeName, and a cluster may
  # deny exactly that: Sylva's ValidatingAdmissionPolicy
  # restrict-node-selection denies every pod that sets nodeName outside
  # kube-system. The fault is then never injected, so the CNF is not what
  # failed: the test is not applicable on that cluster, with the reason.

  # The image the helpers run, the faults' LIB_IMAGE default.
  HELPER_IMAGE = "litmuschaos.docker.scarf.sh/litmuschaos/go-runner:#{Version}"

  # A pod like the helper as far as scheduling and identity go, for a
  # server-side dry run: running as the fault's service account, as litmus's
  # helper does, and pinned to `node` with nodeName, or left to the scheduler
  # when `node` is nil. Nothing else of the helper (privileges, host mounts)
  # is copied, so a denial of the pinned pod alone is about the pinning.
  def self.helper_probe_pod(namespace : String, node : String?, service_account : String) : JSON::Any
    spec = {
      "serviceAccountName" => service_account,
      "containers"         => [{"name" => "probe", "image" => HELPER_IMAGE}],
    } of String => Array(Hash(String, String)) | String
    spec["nodeName"] = node if node
    JSON.parse({
      "apiVersion" => "v1",
      "kind"       => "Pod",
      "metadata"   => {"name" => "cnti-litmus-helper-probe", "namespace" => namespace},
      "spec"       => spec,
    }.to_json)
  end

  # Whether one line of an API error is an admission denial: `<resource>
  # is forbidden: <reason>` (a ValidatingAdmissionPolicy, whose default
  # reason is Forbidden, Pod Security, a quota), `admission webhook
  # "<name>" denied the request: <reason>` (a webhook, with or without
  # that prefix), or `<resource> is invalid: : ValidatingAdmissionPolicy
  # '<name>' ... denied request: <message>` (a policy that sets reason
  # Invalid); any other "is invalid" is a malformed pod, not a denial. Not
  # RBAC refusing the caller
  # (`User "<name>" cannot create resource "pods"`, or cannot impersonate
  # the service account), nor a webhook that could not be called (`failed
  # calling webhook`): those say nothing about the helper. A policy's own
  # message may say "cannot create resource" too, so RBAC is matched by its
  # wording around the user.
  RBAC_REFUSAL = /User "[^"]*" cannot [a-z]+ resource "/

  def self.admission_denial_line?(line : String) : Bool
    return false if line.matches?(RBAC_REFUSAL) || line.includes?("failed calling webhook")
    line.includes?(" is forbidden: ") ||
      line.matches?(/admission webhook "[^"]*" denied the request/) ||
      (line.includes?("ValidatingAdmissionPolicy") && line.includes?("denied request"))
  end

  def self.admission_denial?(message : String) : Bool
    message.lines.any? { |line| admission_denial_line?(line) }
  end

  # What admission said, without kubectl's and the API server's prefixes:
  # `Error from server (Forbidden): pods "x" is forbidden: <reason>` gives
  # `<reason>`, and so do `The pods "x" is invalid: : <reason>` (a policy
  # with reason Invalid) and `Error from server: error when creating
  # "<file>": admission webhook ...` (the webhook's own words kept). The denial's line, not a `Warning:` kubectl
  # prints before it (Pod Security in warn mode); the first line when no
  # line is a denial.
  def self.admission_reason(message : String) : String
    lines = message.strip.lines.map(&.strip)
    line = lines.find { |l| admission_denial_line?(l) } || lines.first? || ""
    line = line.sub(/^Error from server( \([^)]*\))?:\s*/, "")
    line = line.sub(/^error when creating "[^"]*":\s*/, "")
    line = line.sub(/^.*? is (forbidden|invalid):[\s:]*/, "")
    if start = line.index(/admission webhook "/)
      line = line[start..]
    end
    line
  end

  # The admission denial of a helper pod that litmus reported in a
  # ChaosResult's errorOutput, nil for any other outcome. litmus-go words a
  # failed helper creation as "unable to create helper pod: <API error>"; the
  # API error is a denial as admission_denial_line? reads it. Any other
  # failure (an invalid helper, RBAC, an unreachable webhook) is not
  # reported here.
  def self.helper_creation_denial(raw_chaos_result : String) : String?
    reason = JSON.parse(raw_chaos_result).dig?("status", "experimentStatus", "errorOutput", "reason").try(&.as_s?)
    return nil unless reason
    if helper = (JSON.parse(reason) rescue nil)
      reason = helper.dig?("reason").try(&.as_s?) || reason
    end
    return nil unless reason.includes?("unable to create helper pod:")
    api_error = reason.split("unable to create helper pod:", 2).last
    admission_denial?(api_error) ? admission_reason(api_error) : nil
  rescue JSON::ParseException
    nil
  end

  # Why the cluster would deny a helper pinned to `node` in `namespace`, or
  # nil when it would not or when that cannot be told: the pinned probe is
  # dry-run first and, only when it is denied, the same probe left to the
  # scheduler. Both are sent as the fault's service account, which creates
  # the helper in litmus, so a policy that exempts it or judges the requester
  # sees what it would see then; the fault's RBAC must be installed. When
  # the suite may not impersonate it, that is no denial, and the experiment
  # runs as before. Only an admission denial of the pinned probe alone is
  # reported; when both are denied something else about the probe is refused
  # (an image policy, say), and any other error (a timeout, the API server
  # unreachable) tells nothing. In both cases the experiment runs as before.
  def self.helper_admission_denial(namespace : String, node : String, service_account : String) : String?
    requester = "system:serviceaccount:#{namespace}:#{service_account}"
    pinned_admitted, pinned_message = dry_run_probe(helper_probe_pod(namespace, node, service_account), requester)
    return nil if pinned_admitted
    return nil unless admission_denial?(pinned_message)
    scheduled_admitted, _ = dry_run_probe(helper_probe_pod(namespace, nil, service_account), requester)
    return nil unless scheduled_admitted
    admission_reason(pinned_message)
  end

  private def self.dry_run_probe(pod : JSON::Any, requester : String) : {Bool, String}
    manifest = File.tempfile("cnti-litmus-helper-probe", ".json")
    begin
      pod.to_json(manifest)
      manifest.flush
      cmd = "kubectl create --dry-run=server --as=#{Process.quote_posix(requester)} -f #{Process.quote_posix(manifest.path)}"
      result = KubectlClient::ShellCMD.run(cmd, Log.for("LitmusManager.helper_admission_denial"))
      {result[:status].success?, result[:error].presence || result[:output]}
    ensure
      manifest.close
      manifest.delete
    end
  end

  # Workloads of the test under way whose helper the cluster denies,
  # "<target>: <reason>"; read and cleared by the test's verdict, with the
  # dry runs' results per namespace, node and service account.
  @@helper_denials = [] of String
  @@helper_denial_by_node = {} of {String, String, String} => String?

  def self.take_helper_denials : Array(String)
    denials = @@helper_denials
    @@helper_denials = [] of String
    @@helper_denial_by_node = {} of {String, String, String} => String?
    denials
  end

  # After a helper-based fault is installed for a workload (its service
  # account and RBAC with it) and before its experiment: true, with the
  # reason recorded, when the cluster denies the helper. The dry run is done
  # on the node of the workload's pod, as the fault's service account
  # (`<fault>-sa`, the engine's chaosServiceAccount), once per namespace,
  # node and fault in a test, as a policy can judge any of them; a workload
  # without a scheduled pod is left to the experiment.
  def self.helper_denied?(resource, target_label : {String, String}, fault : String, task_name : String, result : CNFManager::TestCaseResult? = nil) : Bool
    namespace = resource[:namespace]
    node = get_workload_node_name("#{target_label[0]}=#{target_label[1]}", namespace)
    return false unless node
    service_account = "#{fault}-sa"
    key = {namespace, node, service_account}
    unless @@helper_denial_by_node.has_key?(key)
      @@helper_denial_by_node[key] = helper_admission_denial(namespace, node, service_account)
    end
    denial = @@helper_denial_by_node[key]
    return false unless denial
    record_helper_denial("#{resource[:kind]}/#{resource[:name]} in #{namespace}", denial, task_name, result)
    true
  end

  def self.record_helper_denial(target : String, denial : String, task_name : String, result : CNFManager::TestCaseResult? = nil)
    message = "#{target}: the cluster denies litmus's helper pod, so #{task_name} injected nothing: #{denial}"
    Log.for(task_name).warn { message }
    result.try(&.append_description(message))
    @@helper_denials << "#{target}: #{denial}"
  end

  # Workloads of the test under way that the fault could not be applied to,
  # for a reason that is Litmus's, not the CNF's: "<target>: not tested,
  # <reason>"; read and cleared by the test's verdict.
  @@not_tested = [] of String

  def self.record_not_tested(target : String, reason : String, task_name : String, result : CNFManager::TestCaseResult? = nil)
    message = "#{target}: not tested, #{reason}"
    Log.for(task_name).warn { message }
    result.try(&.append_description(message))
    @@not_tested << message
  end

  def self.take_not_tested : Array(String)
    not_tested = @@not_tested
    @@not_tested = [] of String
    not_tested
  end

  ## check_chaos_verdict will check the verdict of chaosexperiment
  # Every run leaves one details line: the experiment, the workload it ran
  # on, the verdict, the pods litmus targeted and how long the engine ran,
  # so a pass is auditable and a failure names the pod (#2601).
  def self.check_chaos_verdict(chaos_result_name, chaos_experiment_name, args,
                               namespace : String = "default",
                               result : CNFManager::TestCaseResult? = nil,
                               target : String? = nil,
                               not_tested_reason : Proc(String, String?)? = nil) : Bool
    logger = Log.for("LitmusManager.check_chaos_verdict")
    # A read that failed (kubectl killed, the API server briefly away) says
    # nothing about the experiment: it is retried, and if it keeps failing
    # the run ends as a command error, never as a failed experiment. The
    # engine is deleted first, as after any verdict.
    engine_name = chaos_result_name.to_s.rchop("-#{chaos_experiment_name}")
    verdict_code, verdict, verdict_error = 1, "", ""
    3.times do |attempt|
      sleep 2.seconds if attempt > 0
      verdict_code, verdict, verdict_error = read_status_info("chaosresult", chaos_result_name, "jsonpath={.status.experimentStatus.verdict}", namespace)
      break if verdict_code == 0
    end
    unless verdict_code == 0
      delete_engine(engine_name, namespace)
      cause = verdict_error.lines.last?.try(&.strip).presence
      raise VerdictReadError.new("the verdict of chaosresult #{chaos_result_name} in #{namespace} could not be read (kubectl exit code #{verdict_code}#{cause ? ": #{cause}" : ""})")
    end
    passed = verdict == "Pass"

    status_code, raw_chaos_result = get_status_info("chaosresult", chaos_result_name, "json", namespace)
    raw_chaos_result = "" unless status_code == 0
    status_code, raw_engine = get_status_info("chaosengine", engine_name, "json", namespace)
    raw_engine = "" unless status_code == 0

    # Litmus skipped the experiment: nothing was injected, so the CNF was not
    # tested and the verdict is not its own. The test ends as an error with
    # the reason litmus gave (#2731).
    if (runner = skipped_experiment?(raw_engine))
      why = skip_diagnostics(engine_name, runner, chaos_experiment_name.to_s, namespace)
      summary = "#{chaos_experiment_name}#{target ? " on #{target}" : ""}: skipped by litmus, no experiment ran; #{chaos_run_summary(raw_chaos_result, raw_engine)}"
      logger.error { "#{chaos_result_name}: #{summary}; #{why.join("; ")}" }
      result.try do |r|
        r.append_description("Litmus #{summary}")
        why.each { |line| r.append_description("  #{line}") }
      end
      @@skipped_experiments << "#{chaos_experiment_name}#{target ? " on #{target}" : ""}#{why.first?.try { |w| " (#{w})" }}"
      delete_engine(engine_name, namespace)
      return false
    end

    # The cluster denied the helper pod a check before the experiment did not
    # foresee (a webhook, Pod Security, a quota): nothing was injected, so the
    # workload is not failed; the test's verdict says why (#2938).
    if !passed && (denial = helper_creation_denial(raw_chaos_result))
      record_helper_denial(target || chaos_result_name.to_s, denial, chaos_experiment_name.to_s, result)
      delete_engine(engine_name, namespace)
      return true
    end

    # A caller that knows a failure of Litmus's own for its fault (disk_fill:
    # the helper's file cannot be created) names it with not_tested_reason;
    # such a run leaves the workload not tested instead of failed. Any other
    # failure, an injection error included, is the CNF's.
    if !passed && (why = not_tested_reason.try &.call(raw_chaos_result))
      record_not_tested(target || chaos_result_name.to_s, "Litmus could not inject #{chaos_experiment_name}: #{why}", chaos_experiment_name.to_s, result)
      delete_engine(engine_name, namespace)
      return true
    end

    # The chaosresult knows *why*: surface its failStep and failed probes into
    # the test's details and the error log, instead of discarding them at a log
    # level no CI run has enabled. A verdict without its reason cost a full
    # afternoon of inference the one time node_drain flaked (#2445-adjacent).
    failure = passed ? nil : chaos_failure_summary(raw_chaos_result)
    summary = "#{chaos_experiment_name}#{target ? " on #{target}" : ""}: verdict #{verdict}#{failure ? " -- #{failure}" : ""}; #{chaos_run_summary(raw_chaos_result, raw_engine)}"

    passed ? logger.info { "#{chaos_result_name}: #{summary}" } : logger.error { "#{chaos_result_name}: #{summary}" }
    result.try(&.append_description("Litmus #{summary}"))
    delete_engine(engine_name, namespace)
    passed
  end

  # The engine has done its work once the verdict is read. Left behind, the
  # engines of a run pile up in the CNF's namespace, with their runner pods.
  def self.delete_engine(engine_name : String, namespace : String)
    RunStop.done("chaosengine #{engine_name} in #{namespace}")
    KubectlClient::Delete.resource("chaosengine.#{LITMUS_K8S_DOMAIN}", engine_name, namespace)
  rescue ex : KubectlClient::ShellCMD::K8sClientCMDException
    Log.for("LitmusManager.delete_engine").warn { "chaosengine #{engine_name} in #{namespace} not deleted: #{ex.message.to_s.lines.first?}" }
  end

  # What litmus reports having targeted (chaosresult status.history.targets:
  # the app the engine was pointed at, by name and kind, with its chaos
  # status) and how long the engine ran (its creation to the experiment's
  # last update), as one phrase for the details line.
  def self.chaos_run_summary(raw_chaos_result : String, raw_engine : String) : String
    targets = [] of String
    begin
      JSON.parse(raw_chaos_result).dig?("status", "history", "targets").try(&.as_a?).try &.each do |t|
        name = t["name"]?.try(&.as_s?)
        next if name.nil? || name.empty?
        kind = t["kind"]?.try(&.as_s?)
        status = t["chaosStatus"]?.try(&.as_s?)
        targets << "#{kind ? "#{kind} " : ""}#{name}#{status ? " (#{status})" : ""}"
      end
    rescue JSON::ParseException
    end
    duration = nil.as(Int64?)
    begin
      engine = JSON.parse(raw_engine)
      created = engine.dig?("metadata", "creationTimestamp").try(&.as_s?)
      finished = engine.dig?("status", "experiments").try(&.as_a?).try(&.compact_map { |e| e["lastUpdateTime"]?.try(&.as_s?) }.max?)
      duration = (Time.parse_rfc3339(finished) - Time.parse_rfc3339(created)).total_seconds.to_i64 if created && finished
    rescue JSON::ParseException | Time::Format::Error
    end
    what = targets.empty? ? "target not recorded by litmus" : "target #{targets.join(", ")}"
    duration ? "#{what}, engine ran #{duration} s" : what
  end

  # Distills a chaosresult JSON into the line a human needs: the step that
  # failed and every probe that did not pass. Returns nil when the payload
  # holds no such detail (or is not JSON at all).
  # Why the helper could not inject the fault, when the chaosresult's error is
  # an injection error (CHAOS_INJECT_ERROR); nil for any other outcome.
  def self.inject_error(raw_chaos_result : String) : String?
    return nil if raw_chaos_result.empty?
    code = JSON.parse(raw_chaos_result).dig?("status", "experimentStatus", "errorOutput", "errorCode").try(&.as_s?)
    return nil unless code == "CHAOS_INJECT_ERROR"
    chaos_failure_summary(raw_chaos_result) || code
  rescue JSON::ParseException
    nil
  end

  def self.chaos_failure_summary(raw_chaos_result : String) : String?
    json = JSON.parse(raw_chaos_result)
    parts = [] of String

    fail_step = json.dig?("status", "experimentStatus", "failStep").try(&.as_s?)
    parts << "failStep: #{fail_step}" if fail_step && !fail_step.empty? && fail_step != "N/A"

    # An experiment that could not run says why in errorOutput; its reason is
    # the helper's own report, as JSON in a string.
    if error = json.dig?("status", "experimentStatus", "errorOutput")
      code = error.dig?("errorCode").try(&.as_s?)
      reason = error.dig?("reason").try(&.as_s?)
      if reason
        begin
          helper = JSON.parse(reason)
          phase = helper.dig?("phase").try(&.as_s?)
          why = helper.dig?("reason").try(&.as_s?)
          reason = "#{why}#{phase ? " (#{phase})" : ""}" if why
        rescue JSON::ParseException
        end
      end
      parts << "error #{[code, reason].compact.reject(&.empty?).join(": ")}" if code || reason
    end

    json.dig?("status", "probeStatuses").try(&.as_a?).try &.each do |probe|
      probe_verdict = probe.dig?("status", "verdict").try(&.as_s?)
      next if probe_verdict.nil? || probe_verdict == "Passed"
      name = probe.dig?("name").try(&.as_s?) || "unnamed"
      description = probe.dig?("status", "description").try(&.as_s?)
      parts << "probe #{name}: #{probe_verdict}#{description ? " (#{description})" : ""}"
    end

    parts.empty? ? nil : parts.join("; ")
  rescue JSON::ParseException
    nil
  end

  # Whether a chaos test that injected into no workload is not applicable:
  # only when some workloads could not be injected for a reason of the
  # cluster or the image (`uninjectable`: a read-only root file system for
  # pod_dns_error, a memory-backed one for pod_io_stress) and nothing failed.
  # A finding elsewhere (a workload litmus cannot target by label) still fails
  # the test through chaos_verdict (#2910).
  def self.not_applicable_uninjected?(passed : Bool, injected : Int32, uninjectable : Int32) : Bool
    passed && injected == 0 && uninjectable > 0
  end

  # Name of the first application container a root-filesystem fault
  # (disk_fill's `dd`, pod_io_stress's `fio`, pod_dns_error's rewrite of
  # /etc/resolv.conf) can be injected into, or nil when every container mounts
  # a read-only root file system. The litmus helpers write into the target
  # container's root file system, so a read-only one makes the injection fail
  # in ChaosInject ("Read-only file system" / "exit status 1"); and they
  # default to the pod's first container, so the engine must name a writable
  # one explicitly. With a read-only root file system the runtime mounts
  # /etc/resolv.conf read-only too.
  def self.filesystem_fault_target(containers : JSON::Any) : String?
    containers.as_a.each do |container|
      read_only = container.dig?("securityContext", "readOnlyRootFilesystem").try(&.as_bool?)
      return container["name"].as_s unless read_only == true
    end
    nil
  end

  # Size disk_fill writes into a target container that has no ephemeral-storage
  # limit. litmus-go's disk-fill helper fills FILL_PERCENTAGE of the container's
  # limit; without one it fills EPHEMERAL_STORAGE_MEBIBYTES, and left empty that
  # is 0, so the helper writes nothing and the run passes (#2897).
  DISK_FILL_MEBIBYTES = 500

  # The ephemeral-storage limit of the named container, or nil when it sets none.
  def self.ephemeral_storage_limit(containers : JSON::Any, name : String) : String?
    container = containers.as_a.find { |c| c["name"]?.try(&.as_s?) == name }
    container.try(&.dig?("resources", "limits", "ephemeral-storage")).try(&.to_s)
  end

  # Where litmus-go's disk-fill helper (3.31.0) writes, inside the target
  # container's root; the path is fixed in the helper.
  DISK_FILL_DIRECTORY = "/home"
  DISK_FILL_FILE      = "#{DISK_FILL_DIRECTORY}/diskfill"

  # What disk_fill reads from a running pod of the workload before the fault:
  # whether the target container has DISK_FILL_DIRECTORY, without which the
  # helper fails to inject and nothing is filled, and the container's
  # ephemeral-storage limit as admitted, which a namespace's LimitRange can
  # set when the workload's template has none. has_home and limit_known are
  # nil and false when they could not be read; notes say why.
  record DiskFillTarget, has_home : Bool?, limit : String?, limit_known : Bool, notes : Array(String)

  def self.disk_fill_target(resource, namespace : String, container_name : String) : DiskFillTarget
    logger = Log.for("LitmusManager.disk_fill_target")
    found = ready_container_on_node(resource, namespace, container_name)
    # A CNF installed without waiting may have no ready pod yet: the probe
    # waits for the workload as the fault would need it anyway.
    unless found
      KubectlClient::Wait.resource_wait_for_install(resource[:kind], resource[:name], wait_count: POD_READINESS_TIMEOUT, namespace: namespace)
      found = ready_container_on_node(resource, namespace, container_name)
    end
    unless found
      return DiskFillTarget.new(nil, nil, false, ["no ready pod runs container #{container_name}, so neither its #{DISK_FILL_DIRECTORY} directory nor its ephemeral-storage limit was checked"])
    end
    pid_on_node, node, pod_name = found
    notes = [] of String

    limit, limit_known = nil, false
    begin
      if containers = KubectlClient::Get.resource("pod", pod_name, namespace).dig?("spec", "containers")
        limit, limit_known = ephemeral_storage_limit(containers, container_name), true
      end
    rescue ex : KubectlClient::ShellCMD::K8sClientCMDException
      logger.warn { "pod #{pod_name} in #{namespace} not read: #{ex.message}" }
    end
    notes << "pod #{pod_name} could not be read, so container #{container_name}'s ephemeral-storage limit is not known" unless limit_known

    node_name = node.dig?("metadata", "name").try(&.as_s?) || "?"
    has_home = begin
      # A container that exited after its PID was read has no root to look
      # into: that is unknown, not a missing directory.
      probe = ClusterTools.exec_by_node("sh -c 'r=/proc/#{pid_on_node}/root; if [ ! -d $r/ ]; then echo gone; elif [ -d $r#{DISK_FILL_DIRECTORY} ]; then echo present; else echo absent; fi'", node)
      case probe[:output].strip
      when "present" then true
      when "absent"  then false
      end
    rescue ex
      logger.warn { "#{DISK_FILL_DIRECTORY} probe of container #{container_name} on node #{node_name} failed: #{ex.message}" }
      nil
    end
    notes << "whether container #{container_name} has #{DISK_FILL_DIRECTORY} could not be checked on node #{node_name}" if has_home.nil?
    DiskFillTarget.new(has_home, limit, limit_known, notes)
  end

  # The helper's injection error when its dd could not create DISK_FILL_FILE,
  # which no probe can rule out ahead (a container restarted on an image
  # without the directory); nil for any other outcome, a dd that fails while
  # writing (a full disk, a target that dies under the load) included.
  def self.disk_fill_missing_directory(raw_chaos_result : String) : String?
    inject = inject_error(raw_chaos_result)
    return nil unless inject
    inject.includes?("#{DISK_FILL_FILE}': No such file or directory") ? inject : nil
  end

  # The node-side PID, node and pod of the named container in the first ready
  # pod of the workload, or nil when no ready pod runs it.
  private def self.ready_container_on_node(resource, namespace : String, container_name : String) : {String, JSON::Any, String}?
    found : {String, JSON::Any, String}? = nil
    ClusterTools.all_containers_by_resource?(resource, namespace, include_proctree: false) do |_, pid_on_node, node, _, container_status, pod_name|
      next unless container_status.dig?("name").try(&.as_s?) == container_name
      found = {pid_on_node.to_s, node, pod_name.to_s}
      break
    end
    found
  end

  # litmus-go 3.31.0 returns before its revert when the helper's dd fails, so
  # a partly written DISK_FILL_FILE stays in the container and keeps using its
  # storage. It is removed from the container in every pod of the workload;
  # the pods it was found in are returned.
  # Every running container counts, ready or not: a partial fill may be
  # what made the container unready.
  def self.remove_disk_fill_leftovers(resource, namespace : String, container_name : String) : Array(String)
    logger = Log.for("LitmusManager.remove_disk_fill_leftovers")
    removed = [] of String
    workload = KubectlClient::Get.resource(resource[:kind], resource[:name], namespace)
    KubectlClient::Get.pods_by_resource_labels(workload, namespace).each do |pod|
      pod_name = pod.dig?("metadata", "name").try(&.as_s?) || "?"
      # A pod that cannot be looked into does not lose the removals made in
      # the others.
      begin
        status = (pod.dig?("status", "containerStatuses").try(&.as_a?) || [] of JSON::Any).find { |c| c["name"]?.try(&.as_s?) == container_name }
        next unless status && status.dig?("state", "running")
        container_id = status.dig?("containerID").try(&.as_s?)
        node = KubectlClient::Get.nodes_by_pod(pod).first?
        next unless container_id && node
        pid = ClusterTools.pid_or_reason(container_id, node)
        unless (pid_on_node = pid[:pid])
          logger.warn { "#{DISK_FILL_FILE} not checked in container #{container_name} of pod #{pod_name}: #{pid[:reason]}" }
          next
        end
        rm = ClusterTools.exec_by_node("sh -c 'f=/proc/#{pid_on_node}/root#{DISK_FILL_FILE}; if [ -e $f ]; then rm -f $f && echo removed; fi; true'", node)
        removed << pod_name if rm[:output].includes?("removed")
      rescue ex
        logger.warn { "#{DISK_FILL_FILE} not checked in container #{container_name} of pod #{pod_name}: #{ex.message}" }
      end
    end
    removed
  rescue ex
    Log.for("LitmusManager.remove_disk_fill_leftovers").warn { "#{DISK_FILL_FILE} not checked in container #{container_name}: #{ex.message}" }
    [] of String
  end

  # Host socket paths through which the litmus chaos helpers reach a container
  # runtime, most common first. Distributions move the containerd socket: k3s
  # and RKE2 keep it under /run/k3s, microk8s under its snap directory.
  RUNTIME_SOCKET_CANDIDATES = {
    "docker"     => ["/var/run/docker.sock"],
    "containerd" => ["/run/containerd/containerd.sock", "/run/k3s/containerd/containerd.sock", "/var/snap/microk8s/common/run/containerd.sock"],
    "crio"       => ["/var/run/crio/crio.sock"],
  }

  # Overrides the detected socket path for clusters that keep it elsewhere. A
  # cluster property, so an environment variable and not the CNF's config.
  RUNTIME_SOCKET_ENV = "CNTI_TESTSUITE_CONTAINER_RUNTIME_SOCKET"

  # Runtime name the litmus helpers understand, from a node's
  # containerRuntimeVersion (e.g. "containerd://2.0.2"), or nil.
  def self.runtime_name(container_runtime : String) : String?
    case container_runtime.split("://", 2).first.strip.downcase
    when "docker"        then "docker"
    when "containerd"    then "containerd"
    when "crio", "cri-o" then "crio"
    end
  end

  # Runtime name and its usual socket path, or nil for a runtime the helpers
  # do not understand; the caller should skip rather than ship containerd
  # defaults into an incompatible cluster.
  def self.runtime_socket_for(container_runtime : String) : {String, String}?
    name = runtime_name(container_runtime)
    name ? {name, RUNTIME_SOCKET_CANDIDATES[name].first} : nil
  end

  # The cluster's runtime name, from the first node whose runtime the helpers
  # understand, or nil when none of them is.
  def self.detect_runtime(runtimes : Array(String) = KubectlClient::Get.container_runtimes) : String?
    name = runtimes.compact_map { |runtime| runtime_name(runtime) }.first?
    Log.for("LitmusManager.detect_runtime").warn { "Unsupported container runtime(s) for chaos injection: #{runtimes.join(", ")}" } unless name
    name
  end

  # Host path of the runtime's socket: the environment override when set,
  # otherwise the first candidate that exists on a node, probed through the
  # cluster-tools DaemonSet, which mounts the node's root file system at
  # /host. Nil when none is found.
  def self.detect_runtime_socket(runtime : String) : String?
    logger = Log.for("LitmusManager.detect_runtime_socket")
    if (override = ENV[RUNTIME_SOCKET_ENV]?) && !override.empty?
      logger.info { "Using #{RUNTIME_SOCKET_ENV}=#{override} for #{runtime}" }
      return override
    end

    candidates = RUNTIME_SOCKET_CANDIDATES[runtime]
    node = KubectlClient::Get.schedulable_nodes_list.first?
    unless node
      logger.warn { "No schedulable node to probe for the #{runtime} socket" }
      return nil
    end
    probe = "sh -c 'for p in #{candidates.join(" ")}; do [ -S \"/host$p\" ] && echo \"$p\" && exit 0; done; exit 1'"
    found = ClusterTools.exec_by_node(probe, node)[:output].strip
    if found.empty?
      logger.warn { "No #{runtime} socket on #{node.dig?("metadata", "name")} among #{candidates.join(", ")}; set #{RUNTIME_SOCKET_ENV}" }
      return nil
    end
    logger.info { "#{runtime} socket found at #{found}" }
    found
  end

  # Host directories where a runtime keeps one directory per container, the
  # CONTAINER_PATH under which disk_fill's helper fills the target's
  # directory; most common first. Distributions move containerd's root: k3s
  # and RKE2 keep it under /var/lib/rancher (behind the same socket path),
  # microk8s under its snap directory.
  CONTAINER_PATH_CANDIDATES = {
    "docker"     => ["/var/lib/docker/containers/"],
    "containerd" => [
      "/var/lib/containerd/io.containerd.grpc.v1.cri/containers/",
      "/var/lib/rancher/k3s/agent/containerd/io.containerd.grpc.v1.cri/containers/",
      "/var/lib/rancher/rke2/agent/containerd/io.containerd.grpc.v1.cri/containers/",
      "/var/snap/microk8s/common/var/lib/containerd/io.containerd.grpc.v1.cri/containers/",
    ],
    "crio" => ["/var/lib/containers/storage/overlay-containers/"],
  }

  # Overrides the detected container directory, for a runtime whose root is
  # configured elsewhere. A cluster property, like the socket.
  CONTAINER_PATH_ENV = "CNTI_TESTSUITE_CONTAINER_PATH"

  # Host directory of the runtime's containers: the environment override when
  # set, otherwise the first candidate that exists on a node, probed through
  # cluster-tools as the socket is. Nil when none is found.
  def self.detect_container_path(runtime : String) : String?
    logger = Log.for("LitmusManager.detect_container_path")
    if (override = ENV[CONTAINER_PATH_ENV]?) && !override.empty?
      logger.info { "Using #{CONTAINER_PATH_ENV}=#{override} for #{runtime}" }
      return override
    end

    candidates = CONTAINER_PATH_CANDIDATES[runtime]
    node = KubectlClient::Get.schedulable_nodes_list.first?
    unless node
      logger.warn { "No schedulable node to probe for the #{runtime} container directory" }
      return nil
    end
    probe = "sh -c 'for p in #{candidates.join(" ")}; do [ -d \"/host$p\" ] && echo \"$p\" && exit 0; done; exit 1'"
    found = ClusterTools.exec_by_node(probe, node)[:output].strip
    if found.empty?
      logger.warn { "No #{runtime} container directory on #{node.dig?("metadata", "name")} among #{candidates.join(", ")}; set #{CONTAINER_PATH_ENV}" }
      return nil
    end
    logger.info { "#{runtime} container directory found at #{found}" }
    found
  end

  def self.chaos_manifests_path
    Log.info {"chaos_manifests_path"}
    chaos_manifests = "#{tools_path}/chaos-experiments"
    if !Dir.exists?(chaos_manifests)
      FileUtils.mkdir_p(chaos_manifests)
    end
    chaos_manifests
  end

  # Install a LitmusChaos fault into the CNF's namespace: the ChaosExperiment
  # from chaos-charts at LitmusManager::Version, and the fault's service
  # account, role and binding embedded in the binary. Returns the path of the
  # downloaded experiment manifest.
  def self.install_fault(fault : String, namespace : String, task_name : String) : String
    url = "#{chaos_charts}/faults/kubernetes/#{fault}/fault.yaml"
    # The templates are applied with the suite's cluster credentials, so they
    # come only over HTTPS: a mirror at any other scheme is refused.
    unless url.downcase.starts_with?("https://")
      raise FaultInstallError.new(fault, "downloaded from #{url_without_credentials(url)}", "#{CHAOS_CHARTS_ENV} must be an https:// URL")
    end
    # The local directory first, outside the rescue: a directory that cannot
    # be created is a problem of the machine the suite runs on, not a fault
    # that could not be installed.
    chaos_manifests_path
    experiment_path = begin
      download_template(url, "#{task_name}_experiment.yaml")
    rescue ex : File::Error
      # Writing the template on this machine failed (a directory that is not
      # writable): the machine's problem, raised as it is, not as a fault
      # that could not be installed.
      raise ex
    rescue ex : Exception
      raise FaultInstallError.new(fault, "downloaded from #{url_without_credentials(url)}", ex.message.to_s.lines.first?.to_s.strip)
    end
    begin
      KubectlClient::Apply.file(experiment_path, namespace: namespace)
    rescue ex : KubectlClient::ShellCMD::K8sClientCMDException
      raise FaultInstallError.new(fault, "applied in namespace #{namespace}", apply_error(ex))
    end

    rbac_path = "#{chaos_manifests_path}/#{task_name}_rbac.yaml"
    File.write(rbac_path, LITMUS_RBAC[fault].gsub("namespace: default", "namespace: #{namespace}"))
    begin
      KubectlClient::Apply.file(rbac_path)
    rescue ex : KubectlClient::ShellCMD::K8sClientCMDException
      raise FaultInstallError.new(fault, "given its RBAC in namespace #{namespace}", apply_error(ex))
    end

    experiment_path
  end

  # The line of a failed kubectl apply that names the error, or its first line.
  private def self.apply_error(ex : Exception) : String
    lines = ex.message.to_s.lines.map(&.strip)
    lines.find { |l| l =~ /error/i } || lines.first? || ""
  end

  def self.download_template(url, filename)
    Log.info {"download_template url, filename: #{url_without_credentials(url)}, #{filename}"}
    cmp = chaos_manifests_path()
    filepath = "#{cmp}/#{filename}"
    Log.info {"filepath: #{filepath}"}

    download_file(url, filepath)
    use_local_images(filepath)

    filepath
  end

  # The node-side pid of the container named container_name that runs the
  # workload resource, paired with the node it runs on, or nil when no ready
  # pod of that resource has that container.
  def self.target_container_on_node(resource, namespace : String, container_name : String) : {String, JSON::Any}?
    found : {String, JSON::Any}? = nil
    ClusterTools.all_containers_by_resource?(resource, namespace, include_proctree: false) do |_, container_pid_on_node, node, _, container_status, _|
      next unless container_status.dig?("name").try(&.as_s?) == container_name
      found = {container_pid_on_node, node}
      break
    end
    found
  end

  # Type of the filesystem stress-ng writes to inside the target container,
  # which is the container's own root filesystem unless the engine is given a
  # VOLUME_MOUNT_PATH. /proc/<pid>/root resolves the path into the target
  # container's mount namespace, bypassing the container's own binaries, which
  # a minimal image may not have. Nil when the probe fails.
  def self.container_root_filesystem(container_pid_on_node : String, node : JSON::Any) : String?
    stat = ClusterTools.exec_by_node("stat -f -c '%T' /proc/#{container_pid_on_node}/root", node)
    return nil unless stat[:status].success?
    fs_type = stat[:output].strip
    fs_type.empty? ? nil : fs_type
  rescue error : Exception
    logger = Log.for("LitmusManager.container_root_filesystem")
    logger.warn { "filesystem probe of container #{container_pid_on_node} on node #{node.dig?("metadata", "name")} failed: #{error.message}" }
    nil
  end

  # Why pod_io_stress cannot judge a container whose root filesystem is of this
  # type, or nil when it can. On a memory-backed tmpfs root there is no disk
  # I/O to stress: the file is charged to the container's memory limit as
  # shmem, so a bounded write would stress memory and a pass would say nothing
  # about the property the test is named for.
  def self.pod_io_stress_memory_backed_reason(container_name : String, fs_type : String) : String?
    return nil unless fs_type == "tmpfs"
    "#{container_name} root filesystem is memory backed (tmpfs), so the io stress file would be charged to its memory limit instead of stressing I/O"
  end

  # Whether pod_io_stress can judge one workload resource, and why not when it
  # cannot. The probe only guards the memory-backed case, so a probe that
  # cannot establish the filesystem type is permissive: the fault is injected
  # as before and the reason is recorded, rather than losing a disk-backed
  # cluster to a failed `stat`.
  record PodIoStressTarget, applicable : Bool, reason : String?

  def self.pod_io_stress_target(resource, namespace : String, container_name : String) : PodIoStressTarget
    logger = Log.for("LitmusManager.pod_io_stress_target")

    target = target_container_on_node(resource, namespace, container_name)
    unless target
      reason = "#{container_name} has no ready pod to probe, so its root filesystem type is unknown; the io stress is injected as before"
      logger.warn { reason }
      return PodIoStressTarget.new(true, reason)
    end
    pid_on_node, node = target

    fs_type = container_root_filesystem(pid_on_node, node)
    unless fs_type
      reason = "#{container_name} root filesystem could not be read on #{node.dig?("metadata", "name")}; the io stress is injected as before"
      logger.warn { reason }
      return PodIoStressTarget.new(true, reason)
    end

    if reason = pod_io_stress_memory_backed_reason(container_name, fs_type)
      logger.warn { reason }
      return PodIoStressTarget.new(false, reason)
    end

    PodIoStressTarget.new(true, nil)
  end
end
