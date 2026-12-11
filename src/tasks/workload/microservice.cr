# coding: utf-8
require "sam"
require "file_utils"
require "colorize"
require "totem"
require "../../modules/docker_client"
require "halite"
require "totem"
require "../../modules/k8s_netstat"
require "../../modules/kernel_introspection"
require "../../modules/k8s_kernel_introspection"
require "../utils/utils.cr"
require "../utils/stop_outcome.cr"

desc "The CNF test suite checks to see if CNFs follows microservice principles"
category_task "microservice", ["reasonable_image_size", "reasonable_startup_time", "single_process_type", "service_discovery", "shared_database", "specialized_init_system", "system_init_not_used", "sig_term_handled", "zombie_handled"]

STRACE_WAIT_BUFFER = 3

# crictl's request timeout for a stop. The CRI client's deadline for
# StopContainer is this timeout plus the grace period: crictl's default (2 s)
# leaves a busy runtime too little time to kill the container and report its
# exit, and the call fails though the stop signal was sent. 120 s is the
# kubelet's own default (--runtime-request-timeout).
CRI_STOP_REQUEST_TIMEOUT = "120s"

enum StraceAttachResult
  Attached
  NotPermitted
  NoSuchProcess
end

# How long shared_database watches each database's connections, and how
# often it samples them; TIME_WAIT entries keep a client visible for about
# a minute after it disconnects.
SHARED_DATABASE_OBSERVATION_SECONDS = 60
SHARED_DATABASE_SAMPLE_INTERVAL_SECONDS = 5

alias WorkloadRef = NamedTuple(kind: String, name: String, namespace: String)

def workload_label(ref : WorkloadRef) : String
  "#{ref[:kind]}/#{ref[:name]} in #{ref[:namespace]}"
end

desc "Does each service of the CNF have its own database?"
scored_task "shared_database",
  deps: ["setup:install_cluster_tools"],
  emoji: "💾" do |t, args|
  CNFManager::Task.task_runner(args, task: t) do |args, config, result|
    # Databases among the CNF's own workloads (#2597): MariaDB/MySQL,
    # PostgreSQL, MongoDB, Redis, Cassandra and etcd, by image name or port.
    databases = [] of NamedTuple(ref: WorkloadRef, container: String, kind: String, port: Int32)
    CNFManager.workload_resource_test(args, config, check_containers: false) do |resource, containers, _|
      containers.as_a.each do |container|
        if db = Netstat::Database.detect(container)
          databases << {ref: resource, container: container["name"].as_s, kind: db[:name], port: db[:port]}
        end
      end
      true
    end
    if databases.empty?
      result.na("No database workload found in the CNF")
      next
    end

    # Pods of every CNF workload: the clients whose connections are read. A
    # workload counts as a service when a Service of the CNF selects its
    # pods; other clients (jobs, batch workers) are reported but do not make
    # the database shared.
    pods_of = {} of WorkloadRef => Array(JSON::Any)
    CNFManager.resource_refs(args, config, WORKLOAD_RESOURCE_KIND_NAMES) do |ref|
      live = KubectlClient::Get.resource(ref[:kind], ref[:name], ref[:namespace])
      pods_of[ref] = KubectlClient::Get.pods_by_resource_labels(live, ref[:namespace])
    end
    service_backed = Set(WorkloadRef).new
    CNFManager.resource_refs(args, config, ["service"]) do |svc|
      selector = KubectlClient::Get.resource(svc[:kind], svc[:name], svc[:namespace]).dig?("spec", "selector").try(&.as_h?)
      next if selector.nil? || selector.empty?
      pods_of.each do |ref, pods|
        next unless ref[:namespace] == svc[:namespace]
        service_backed << ref unless KubectlClient::Get.pods_by_labels(pods, selector).empty?
      end
    end

    shared = 0
    databases.each do |db|
      label = "#{workload_label(db[:ref])} (#{db[:kind]} in container #{db[:container]}, port #{db[:port]})"
      # Where a client's socket can point at this database: its pods on the
      # database port, and the cluster IPs of the Services selecting those
      # pods, on each of their ports. A client connects to the Service, and
      # the translation to a pod happens outside its namespace, so its own
      # connection table shows the cluster IP.
      db_pods = pods_of[db[:ref]]? || [] of JSON::Any
      endpoints = Set(String).new
      db_pods.each do |pod|
        (pod.dig?("status", "podIPs").try(&.as_a?) || [] of JSON::Any).each { |ip| endpoints << "#{ip["ip"]}:#{db[:port]}" if ip["ip"]? }
      end
      (KubectlClient::Get.resource("services", namespace: db[:ref][:namespace])["items"]?.try(&.as_a?) || [] of JSON::Any).each do |svc|
        selector = svc.dig?("spec", "selector").try(&.as_h?)
        next if selector.nil? || selector.empty? || KubectlClient::Get.pods_by_labels(db_pods, selector).empty?
        ips = (svc.dig?("spec", "clusterIPs").try(&.as_a?) || [] of JSON::Any).compact_map(&.as_s?).reject { |ip| ip == "None" }
        (svc.dig?("spec", "ports").try(&.as_a?) || [] of JSON::Any).each do |port|
          ips.each { |ip| endpoints << "#{ip}:#{port["port"]}" }
        end
      end

      # Connections are read on the client side: a client that closes first
      # leaves a TIME_WAIT entry in its own namespace for a minute, while the
      # server side forgets the connection at once, so the database's pods
      # would show nothing between two requests. Every pod of every other
      # workload is sampled; watching stops once each workload has been seen.
      others = pods_of.keys.reject { |ref| ref == db[:ref] }
      clients = [] of NamedTuple(ref: WorkloadRef, pod: String, node: String, pid: Int64)
      others.each do |ref|
        pods_of[ref].each do |pod|
          pod_name = pod.dig("metadata", "name").as_s
          status = (pod.dig?("status", "containerStatuses").try(&.as_a?) || [] of JSON::Any).find { |c| c.dig?("state", "running") }
          container_id = status.try(&.dig?("containerID")).try(&.as_s?)
          node = pod.dig?("spec", "nodeName").try(&.as_s?)
          next if container_id.nil? || node.nil?
          pid = Netstat::K8s.container_pid(node, container_id)
          if pid.nil?
            result.append_description("#{workload_label(ref)}: could not find the process of pod #{pod_name} on node #{node}, its connections were not read")
            next
          end
          clients << {ref: ref, pod: pod_name, node: node, pid: pid}
        end
      end

      seen = {} of WorkloadRef => Set(String)
      rounds = SHARED_DATABASE_OBSERVATION_SECONDS // SHARED_DATABASE_SAMPLE_INTERVAL_SECONDS
      rounds.times do |round|
        clients.each do |client|
          next if seen.has_key?(client[:ref])
          connected = Netstat::K8s.connections(client[:node], client[:pid]).any? do |conn|
            endpoints.includes?("#{Netstat.address_ip(conn[:foreign_address])}:#{Netstat.address_port(conn[:foreign_address])}")
          end
          (seen[client[:ref]] ||= Set(String).new) << client[:pod] if connected
        end
        break if others.all? { |ref| seen.has_key?(ref) }
        sleep(SHARED_DATABASE_SAMPLE_INTERVAL_SECONDS.seconds) if round + 1 < rounds
      end

      services = seen.keys.select { |ref| service_backed.includes?(ref) }.sort_by { |ref| workload_label(ref) }
      non_services = seen.keys - services
      summary = [] of String
      summary << "services connected: #{services.map { |r| workload_label(r) }.join(", ")}" unless services.empty?
      summary << "other clients: #{non_services.map { |r| workload_label(r) }.join(", ")}" unless non_services.empty?
      summary << "no CNF workload connected in #{SHARED_DATABASE_OBSERVATION_SECONDS} s" if seen.empty?
      result.append_description("#{label}: #{summary.join("; ")}")

      next if services.size < 2
      shared += 1
      names = services.map { |r| workload_label(r) }.join(", ")
      result.add_impacted_resource(db[:ref][:kind], db[:ref][:name], db[:ref][:namespace], container: db[:container],
        reason: "#{db[:kind]} shared by #{services.size} services: #{names}")
      services.each do |svc|
        result.add_impacted_resource(svc[:kind], svc[:name], svc[:namespace],
          reason: "connects to the #{db[:kind]} of #{workload_label(db[:ref])}, shared with #{services.reject { |r| r == svc }.map { |r| workload_label(r) }.join(", ")}")
      end
    end

    if shared == 0
      result.passed("No shared database found 🖥️")
    else
      result.append_remediation("Give each service its own database (or its own schema with no cross-service access) and expose the data through the owning service's API instead of a shared [integration database](https://martinfowler.com/bliki/IntegrationDatabase.html).")
      result.failed("Found #{shared} database(s) shared by more than one service (ভ_ভ) ރ")
    end
  end
end

# Default limit for reasonable_startup_time; a CNF changes it with
# startup_time_max_seconds in the common section of cnti-testsuite.yaml.
REASONABLE_STARTUP_TIME_MAX_SECONDS = 30

# Seconds from the moment a pod's last container started running to the
# moment the pod reported Ready, read from the pod's status: image pulls and
# scheduling are excluded, the application's own start-up is what remains.
# Nil when the pod has no running container or never became Ready.
def pod_startup_seconds(pod : JSON::Any) : Float64?
  ready = (pod.dig?("status", "conditions").try(&.as_a?) || [] of JSON::Any).find { |c| c["type"]? == "Ready" && c["status"]? == "True" }
  ready_at = ready.try(&.dig?("lastTransitionTime")).try(&.as_s?)
  started = (pod.dig?("status", "containerStatuses").try(&.as_a?) || [] of JSON::Any).compact_map { |c| c.dig?("state", "running", "startedAt").try(&.as_s?) }
  return nil if ready_at.nil? || started.empty?
  started_at = started.map { |t| Time.parse_rfc3339(t) }.max
  seconds = (Time.parse_rfc3339(ready_at) - started_at).total_seconds
  seconds < 0 ? 0.0 : seconds
end

desc "Does the CNF have a reasonable startup time (#{REASONABLE_STARTUP_TIME_MAX_SECONDS} seconds unless startup_time_max_seconds is set)?"
scored_task "reasonable_startup_time" do |t, args|
  CNFManager::Task.task_runner(args, task: t) do |args, config, result|
    # The start-up time is measured on the CNF's own pods, per workload
    # resource, as the slowest pod's time from container start to Ready.
    # The limit is a documented number, in the config, not a value fitted to
    # a disk benchmark (#2596).
    limit = config.common.startup_time_max_seconds || REASONABLE_STARTUP_TIME_MAX_SECONDS
    slow = 0
    applicable = 0
    task_response = CNFManager.workload_resource_test(args, config, check_containers: false) do |resource, _, _, live|
      # The time to Ready: a Job's pod runs to completion and is never Ready.
      next true if CNFManager.batch_workload_listed?(resource, result, t.name)
      applicable += 1
      pods = KubectlClient::Get.pods_by_resource_labels(live, namespace: resource[:namespace])
      if pods.empty?
        result.append_description("#{resource[:kind]}/#{resource[:name]} in #{resource[:namespace]}: no pod to measure")
        next true
      end
      slowest = nil.as(Tuple(String, Float64)?)
      pods.each do |pod|
        name = pod.dig("metadata", "name").as_s
        seconds = pod_startup_seconds(pod)
        if seconds.nil?
          result.add_impacted_resource(resource[:kind], resource[:name], resource[:namespace], pod: name,
            reason: "never reported Ready (phase #{pod.dig?("status", "phase")})")
          slow += 1
          next
        end
        slowest = {name, seconds} if slowest.nil? || seconds > slowest[1]
      end
      next false if slowest.nil?
      pod_name, seconds = slowest
      result.append_description("#{resource[:kind]}/#{resource[:name]} in #{resource[:namespace]}: slowest pod #{pod_name} Ready #{seconds.round(1)} s after its containers started (limit #{limit} s)")
      if seconds > limit
        result.add_impacted_resource(resource[:kind], resource[:name], resource[:namespace], pod: pod_name,
          reason: "Ready #{seconds.round(1)} s after its containers started, over the #{limit} s limit")
        slow += 1
        false
      else
        true
      end
    end

    if applicable == 0
      result.na("Every workload of the CNF runs to completion (a Job or CronJob), it has no startup to Ready to measure")
    elsif task_response
      result.passed("CNF had a reasonable startup time 🚀")
    else
      result.append_remediation("Move work out of the start-up path (lazy initialisation, pre-built caches, smaller images), gate readiness on what the service needs rather than on a fixed initial delay, and use a startupProbe for genuinely slow starters.")
      result.failed("CNF had #{slow} workload(s) over the #{limit} s startup limit 🐢")
    end
  end
end

# Returns the maximum allowed compressed image size in bytes. The default is
# REASONABLE_IMAGE_SIZE_MAX_MB; only image_size_max_mb in the common section of
# cnti-testsuite.yaml changes it, so the verdict is reproducible from the
# config alone.
def reasonable_image_size_bytes(config) : Int64
  (config.common.image_size_max_mb || REASONABLE_IMAGE_SIZE_MAX_MB).to_i64 * 1_000_000
end

def image_size_in_mb(bytes : Int64) : String
  (bytes / 1_000_000.0).round(1).to_s
end

# Pulls fqdn_image into the dockerd pod and returns its gzipped size in bytes.
# Raises on any failure so callers can treat the image as unmeasurable. Every
# step is checked: Dockerd.exec does not raise on a failed command, and a
# leftover archive from the previous image would otherwise be measured in
# place of one that could not be pulled.
def docker_image_compressed_size(fqdn_image : String) : Int64
  Dockerd.exec!("rm -f /tmp/image.tar /tmp/image.tar.gz")
  Dockerd.exec!("docker pull #{fqdn_image}")
  Dockerd.exec!("docker save #{fqdn_image} -o /tmp/image.tar")
  Dockerd.exec!("gzip -f /tmp/image.tar")
  output = Dockerd.exec!("wc -c /tmp/image.tar.gz")[:output].to_s
  Dockerd.exec("rm -f /tmp/image.tar.gz")
  compressed_size = output.split.first?.try(&.to_i64?)
  raise "unexpected `wc -c` output: #{output.inspect}" unless compressed_size
  Log.info { "compressed_size: #{fqdn_image} = '#{compressed_size}'" }
  compressed_size
end

def docker_image_pull_auth(resource, object, image_secrets_config_path)
  image_pull_secrets = CNFManager.pod_spec_of(object).try(&.["imagePullSecrets"]?)
  if image_pull_secrets
    auths = image_pull_secrets.as_a.map { |secret|
      Log.debug { "image pull secret: #{secret["name"]}" }
      secret_data = KubectlClient::Get.resource("Secret", "#{secret["name"]}", resource[:namespace]).dig?("data")
      if secret_data
        dockerconfigjson = Base64.decode_string("#{secret_data[".dockerconfigjson"]}")
        dockerconfigjson.gsub(%({"auths":{),"")[0..-3]
        # parsed_dockerconfigjson = JSON.parse(dockerconfigjson)
        # parsed_dockerconfigjson["auths"].to_json.gsub("{","").gsub("}", "")
      else
        # JSON.parse(%({}))
        ""
      end
    }
    if auths
      str_auths = %({"auths":{#{auths.reduce("") { | acc, x|
      acc + x.to_s + ","
    }[0..-2]}}})
      Log.debug { "constructed docker auths config for #{auths.size} secret(s)" }
    end
    File.write(image_secrets_config_path, str_auths)
    Dockerd.exec("mkdir -p /root/.docker/")
    KubectlClient::Utils.copy_to_pod("dockerd", image_secrets_config_path, "/root/.docker/config.json", namespace: TESTSUITE_NAMESPACE)
  end
end

def image_fqdn(image_url, image_registry_fqdns) : String
  image_url_parts = image_url.split("/")
  image_host = image_url_parts[0]

  # If FQDN mapping is available for the registry,
  # replace the host in the fqdn_image
  fqdn_image = image_url
  if !image_registry_fqdns.nil? && !image_registry_fqdns.empty?
    if image_registry_fqdns[image_host]?
      image_url_parts[0] = image_registry_fqdns[image_host]
      fqdn_image = image_url_parts.join("/")
    end
  end

  fqdn_image
end

desc "Are the CNF's container images under the size limit (#{REASONABLE_IMAGE_SIZE_MAX_MB} MB unless image_size_max_mb is set)?"
scored_task "reasonable_image_size",
  type: CNFManager::TestType::Bonus,
  emoji: "⚖👀" do |t, args|
  CNFManager::Task.task_runner(args, task: t) do |args, config, result|
    if Offline.enabled?
      result.skipped("Offline mode: the image size is measured by pulling the image from its registry")
      next
    end

    docker_insecure_registries = config.common.docker_insecure_registries || [] of String
    unless Dockerd.install(docker_insecure_registries)
      result.skipped("Skipping reasonable_image_size: Dockerd tool failed to install")
      next
    end

    max_size = reasonable_image_size_bytes(config)
    max_mb = max_size // 1_000_000
    Log.for(t.name).info { "max_size: #{max_size} (#{max_mb} MB)" }

    image_secrets_config_path = File.join(CNF_TEMP_FILES_DIR, "config.json")
    measured_images = {} of String => Bool
    oversized_images = [] of String
    inspected_targets = 0

    task_response = CNFManager.workload_resource_test(args, config) do |resource, container, _, object|

      # Only measure pod-styled containers; skip anything else without failing.
      unless WORKLOAD_RESOURCE_KIND_NAMES.includes?(resource[:kind].downcase) && container.as_h["image"]?
        next true
      end

      image_url = container.as_h["image"].as_s
      fqdn_image = image_fqdn(image_url, config.common.image_registry_fqdns)
      inspected_targets += 1

      # Reuse a previous measurement for duplicate images.
      if measured_images.has_key?(fqdn_image)
        next measured_images[fqdn_image]
      end

      # Registry auth may be required to pull the image.
      docker_image_pull_auth(resource, object, image_secrets_config_path)

      begin
        compressed_size = docker_image_compressed_size(fqdn_image)
      rescue ex
        Log.for(t.name).warn { "Could not measure #{fqdn_image}: #{ex.message}".colorize(:yellow) }
        next true
      end

      size_ok = compressed_size < max_size
      measured_images[fqdn_image] = size_ok

      size_mb = image_size_in_mb(compressed_size)
      if size_ok
        result.append_description("image #{fqdn_image} = #{size_mb} MB (limit #{max_mb} MB)")
        if compressed_size >= max_size * 4 // 5
          result.append_description("WARNING: image #{fqdn_image} is within 80% of the #{max_mb} MB limit")
        end
      else
        result.append_description("image #{fqdn_image} = #{size_mb} MB exceeds the #{max_mb} MB limit")
        oversized_images << fqdn_image
      end

      size_ok
    end

    if inspected_targets == 0 || measured_images.empty?
      result.skipped("Could not measure the size of any container image")
    elsif task_response && oversized_images.empty?
      result.passed("Image size is good 🐜")
    else
      result.failed("Image size too large 🦖: #{oversized_images.join(", ")}")
    end
  end
end

desc "Do the containers in a pod have only one process type?"
scored_task "single_process_type",
  type: CNFManager::TestType::Essential,
  emoji: "⚖👀" do |t, args|
  CNFManager::Task.task_runner(args, task: t) do |args, config, result|
    fail_msgs = Set(String).new
    ignored_init_msgs = Set(String).new
    checked_process_types = [] of String
    # Containers the test could not read, with the reason (#2824).
    not_inspected = [] of String
    resources_checked = false
    test_passed = true

    CNFManager.resource_refs(args, config, WORKLOAD_RESOURCE_KIND_NAMES) do |resource_named_tuple|
      kind = resource_named_tuple[:kind]
      name = resource_named_tuple[:name]
      namespace = resource_named_tuple[:namespace]

      # Iterate over every container and verify there is only one application process type.
      ClusterTools.all_containers_by_resource?(resource_named_tuple, namespace, only_container_pids:true, not_inspected: not_inspected) do |container_id, container_pid_on_node, node, container_proctree_statuses, container_status|
        container_name = container_status["name"]?
        next if container_proctree_statuses.empty?
        resources_checked = true

        root_pid = container_pid_on_node.strip

        # The container's own init/supervisor process (PID 1, whose host pid ==
        # container_pid_on_node) is not an application process type, regardless of
        # which init binary it uses. A specialized init system (tini/dumb-init/s6) is
        # also excused wherever it appears in the tree, and when PID 1 is one, so is
        # the init's own supervision tree (s6-supervise and the other s6-* helpers).
        # Whatever remains is the set of application process types -- more than one
        # means the container runs multiple process types.
        root_is_specialized_init = container_proctree_statuses.any? do |status|
          status["Pid"].strip == root_pid && SPECIALIZED_INIT_SYSTEMS.includes?(status["Name"].strip)
        end
        app_process_types = container_proctree_statuses.reject do |status|
          process_name = status["Name"].strip
          status["Pid"].strip == root_pid ||
            SPECIALIZED_INIT_SYSTEMS.includes?(process_name) ||
            (root_is_specialized_init && InitSystems.init_system_process?(process_name))
        end.map { |status| status["Name"].strip }.uniq

        Log.for(t.name).info { "container '#{container_name}' application process types: #{app_process_types}" }
        if app_process_types.size <= 1
          checked_process_types << "#{kind}/#{name} container #{container_name}: #{app_process_types.empty? ? "no application process besides PID 1" : "process type #{app_process_types.first}"}"
        end

        # When the container's init process (PID 1) is a real init/supervisor that is
        # NOT one of the recommended specialized init systems, record that we saw it and
        # are deliberately not counting it against this test. Whether the init system is
        # a specialized one is scored separately by the specialized_init_system test.
        root_status = container_proctree_statuses.find { |status| status["Pid"].strip == root_pid }
        if root_status
          root_name = root_status["Name"].strip
          init_cmd = root_status["cmdline"]?.try do |cmd|
            cmd.split("\0").join(" ").gsub("\n", "\\n").strip
          end
          init_cmd = root_name if init_cmd.nil? || init_cmd.empty?
          if !SPECIALIZED_INIT_SYSTEMS.includes?(root_name) && app_process_types.any? { |ptype| ptype != root_name }
            ignored_init_msgs.add?(
              "Container `#{container_name}` in `#{kind}`: `#{name}` (namespace: `#{namespace}`) " \
              "uses non-specialized init system `#{init_cmd}` as its init process (PID 1). " \
              "This is not counted against single_process_type; whether the init system is a " \
              "recommended one is evaluated by the specialized_init_system test."
            )
          end
        end

        if app_process_types.size > 1
          proc_list = container_proctree_statuses.map do |proc|
            proc_name = proc["Name"]?
            proc_pid  = proc["Pid"]?
            proc_ppid = proc["PPid"]?
            proc_cmd = proc["cmdline"]?.try do |cmd|
              cmd.split("\0").join(" ").gsub("\n", "\\n").strip
            end || "N/A"
            "NAME=#{proc_name}, PID=#{proc_pid}, PPID=#{proc_ppid}, CMD=#{proc_cmd}"
          end.join("\n")

          result.add_impacted_resource(kind, name, namespace, container: container_name.to_s,
            reason: "#{app_process_types.size} process types: #{app_process_types.join(", ")}")
          fail_msg = "Container `#{container_name}` in `#{kind}`: `#{name}` (namespace: `#{namespace}`) has multiple process types.\n"
          fail_msg += "Running processes detected:\n"
          fail_msg += "#{proc_list}"

          fail_msgs.add?(fail_msg)
          test_passed = false
        end
      end
    end

    # Report every non-specialized init system that was found and ignored, so the
    # decision is visible in both stdout and the results file.
    ignored_init_msgs.each { |msg| result.append_description(msg) }
    not_inspected.each { |line| result.append_description("Not inspected: #{line}") }

    if resources_checked
      if test_passed
        checked_process_types.each { |line| result.append_description(line) }
        result.passed("Only one process type used")
      else
        fail_msgs.each { |msg| result.append_description(msg) }
        result.failed("More than one process type used")
      end
    else
      result.skipped(inspection_skip_message("Process types not checked", not_inspected))
    end
  end
end


desc "Are the zombie processes handled?"
scored_task "zombie_handled",
  type: CNFManager::TestType::Essential,
  emoji: "⚖👀" do |t, args|
  CNFManager::Task.task_runner(args, task: t) do |args, config, result|
    injection_failures = [] of String
    probed_containers = [] of String
    not_inspected = [] of String
    # A probe needs a running container to enter. The test before this one,
    # sig_term_handled, terminates the CNF's PID 1 and the pod restarts; an
    # enumeration that finds no container at all is retried for the readiness
    # budget rather than taken as an answer (#2576). Nothing is probed twice:
    # the retry only happens while both lists are still empty.
    repeat_with_timeout(timeout: POD_READINESS_TIMEOUT, errormsg: "No running container of the CNF could be found to probe", delay: 5) do
      not_inspected.clear
      CNFManager.resource_refs(args, config, WORKLOAD_RESOURCE_KIND_NAMES) do |resource|
        ClusterTools.all_containers_by_resource?(resource, resource[:namespace], include_proctree: false, not_inspected: not_inspected) do |container_id, container_pid_on_node, node|
          # The probe runs from cluster-tools' own filesystem inside the container's PID
          # namespace, so nothing is written into the container: a read-only root
          # filesystem or a distroless image is probed like any other. /zombie forks a
          # child that execs /sleep and exits at once, so the child is orphaned onto the
          # container's PID 1 - the process under test - and is found later by its PPid.
          probe_command = "nsenter --target #{container_pid_on_node} --pid -- /zombie"
          cmd_result = ClusterTools.exec_by_node(probe_command, node)
          if cmd_result[:status].success?
            probed_containers << "#{resource[:kind]}/#{resource[:name]} container #{container_id.to_s[0, 12]}"
          else
            Log.for(t.name).error { "zombie probe could not be started in container #{container_id} (#{resource[:kind]}/#{resource[:name]}): #{probe_command}: #{cmd_result[:error]}" }
            injection_failures << "#{resource[:kind]}/#{resource[:name]} container #{container_id}: `#{probe_command}` failed"
          end
        end
      end
      !(probed_containers.empty? && injection_failures.empty?)
    end

    # Listed whatever the outcome: a container that could not be inspected is
    # in the details next to a verdict on the others.
    not_inspected.each { |line| result.append_description("Not inspected: #{line}") }

    unless injection_failures.empty?
      injection_failures.each { |failure| result.append_description(failure) }
      result.skipped("Zombie reaping not checked: the zombie probe could not be started in every container")
      next
    end

    # The guard above covers a probe that was attempted and failed. This one
    # covers the case where nothing could be attempted: a verdict needs at
    # least one probed container, so an empty list is never a pass.
    if probed_containers.empty?
      result.skipped(inspection_skip_message("Zombie reaping not checked", not_inspected))
      next
    end

    # The probe's child runs /sleep and then exits, orphaned onto PID 1. This
    # window is part of the test: it lets the child finish and gives PID 1 the
    # chance to reap it, so a zombie still found afterwards is one PID 1 did not
    # reap. A waiter can't shorten it: there is no event for "would have reaped".
    sleep(Time::Span.new(seconds: 10))

    pods_to_restart = Set(Tuple(String, String)).new
    containers_to_restart = Set(Tuple(String, JSON::Any)).new
    task_response = CNFManager.workload_resource_test(args, config, check_containers:false ) do |resource, _, _|
      ClusterTools.all_containers_by_resource?(resource, resource[:namespace], only_container_pids: true, include_zombies: true) do | container_id, container_pid_on_node, node, container_proctree_statuses, container_status, pod_name| 

        zombies = container_proctree_statuses.map do |status|
          Log.for(t.name).debug { "status: #{status}" }
          Log.for(t.name).info { "status cmdline: #{status["cmdline"]}" }
          status_name = status["Name"].strip
          current_pid = status["Pid"].strip
          state = status["State"].strip
          Log.for(t.name).info { "pid: #{current_pid}" }
          Log.for(t.name).info { "status name: #{status_name}" }
          Log.for(t.name).info { "state: #{state}" }
          Log.for(t.name).info { "(state =~ /zombie/): #{(state =~ /zombie/)}" }
          if (state =~ /zombie/) != nil
            parent_pid = status["PPid"]?.try(&.strip)
            result.add_impacted_resource("Pod", pod_name.as_s, resource[:namespace], container: container_status["name"].as_s,
              reason: "process #{status_name} (pid #{current_pid}, parent #{parent_pid}) is a zombie: state #{state}")
            containers_to_restart << {container_id, node}
            pods_to_restart << {pod_name.as_s, resource[:namespace]}
            true
          else 
            nil
          end
        end
        Log.for(t.name).info { "zombies.all?(nil): #{zombies.all?(nil)}" }
        zombies.all?(nil)
      end
    end

    # Each pod's restart count before the kill: the restart has registered
    # once it rises, and only then is waiting for Ready meaningful (a pod can
    # still report Ready for a moment after its container was killed).
    restarts_before = pods_to_restart.to_h { |pod| {pod, pod_restart_count(*pod)} }

    containers_to_restart.each do |container_id, node|
      Log.for(t.name).info { "Shutting down container #{container_id}" }
      # Through the CRI, so it works on containerd and CRI-O alike: a stop
      # with no grace is a kill.
      ClusterTools.exec_by_node("crictl --timeout #{CRI_STOP_REQUEST_TIMEOUT} stop --timeout 0 #{ClusterTools.parse_container_id(container_id)}", node)
    end

    pods_to_restart.each do |pod_name, namespace|
      Log.for(t.name).info { "Waiting for pod #{pod_name} in namespace #{namespace} to restart and become Ready..." }
      before = restarts_before[{pod_name, namespace}]
      repeat_with_timeout(timeout: GENERIC_OPERATION_TIMEOUT, errormsg: "Pod #{pod_name} in #{namespace} did not restart within #{GENERIC_OPERATION_TIMEOUT}s", delay: 1) do
        pod_restart_count(pod_name, namespace) > before
      end
      KubectlClient::Wait.wait_for_resource_availability("pod", pod_name, namespace, GENERIC_OPERATION_TIMEOUT)
    end

    if task_response
      result.append_description("Zombie probe started in #{probed_containers.size} container(s): #{probed_containers.join("; ")}")
      result.passed("Zombie handled")
    else
      result.failed("Zombie not handled")
    end
  end
end

# The restarts of all of a pod's containers together; -1 when the pod can't
# be read, so any count read later counts as a change.
def pod_restart_count(pod_name : String, namespace : String) : Int32
  pod = KubectlClient::Get.resource("pod", pod_name, namespace)
  statuses = pod.dig?("status", "containerStatuses").try(&.as_a?) || [] of JSON::Any
  statuses.sum { |s| s.dig?("restartCount").try(&.as_i?) || 0 }
rescue
  -1
end

# Attach strace to a PID in background, following all threads
def attach_strace(pid : String, node : JSON::Any)
  main_log_path = "/tmp/#{pid}-strace.#{pid}"

  # Start strace in background for all threads
  # Using timeout here is a small hack to avoid endless strace execution on unexpected failures
  cmd = "timeout #{GENERIC_OPERATION_TIMEOUT}s strace -ff -p #{pid} -o /tmp/#{pid}-strace"
  ClusterTools.exec_by_node_bg(cmd, node)

  # Ensure strace logging begins
  unless repeat_with_timeout(10, "Waiting for strace log file for PID #{pid} timed out", delay: 1) do
    result = ClusterTools.exec_by_node("ls /tmp | grep #{pid}-strace.#{pid} || true", node)
    !result[:output].strip.empty?
  end
    return StraceAttachResult::NoSuchProcess
  end

  # Read only the main process log
  contents = ClusterTools.exec_by_node("cat #{main_log_path} || true", node)[:output]
  return StraceAttachResult::NoSuchProcess if contents.empty? ||
                                              contents.includes?("No such process") ||
                                              contents.includes?("ptrace(PTRACE_SEIZE)")
  return StraceAttachResult::NotPermitted if contents.includes?("Operation not permitted")

  StraceAttachResult::Attached
end

# Waits up to `seconds` for every pid in `pids` to terminate on `node`, polling
# once a second, and returns the pids still alive when the window closes. A
# zombie has terminated: it only awaits its parent's wait(), which is the
# zombie_handled test's concern, not this one's.
def wait_for_processes_to_exit(pids : Array(String), node : JSON::Any, seconds : Int32) : Array(String)
  survivors = pids
  started = Time.utc
  loop do
    # No quotes inside: the probe travels through a local shell and kubectl exec.
    probe = survivors.map { |p| "s=$(grep -m1 ^State: /proc/#{p}/status 2>/dev/null | cut -f2 | cut -c1); [ -n \"$s\" ] && [ \"$s\" != Z ] && echo #{p}" }.join("; ")
    output = ClusterTools.exec_by_node("sh -c '#{probe}; true'", node)[:output]
    survivors = output.split("\n").map(&.strip).reject(&.empty?)
    break if survivors.empty? || Time.utc - started >= seconds.seconds
    sleep 1.second
  end
  survivors
end

TERMINATION_SIGNALS = StopOutcome::TERMINATION_SIGNALS

# How a traced process ended, from its strace logs (one file per thread):
# the termination signal it was sent, if any, and the signal it was killed
# with, if it did not exit on its own ("+++ killed by SIGKILL +++").
def strace_termination(pid : String, node : JSON::Any) : NamedTuple(signal: String?, killed_by: String?)
  result = ClusterTools.exec_by_node("ls /tmp | grep #{pid}-strace || true", node)
  files = result[:output].split("\n").reject(&.empty?).map { |f| "/tmp/#{f}" }
  if files.empty?
    Log.warn { "No strace log files found for PID #{pid} on node." }
    return {signal: nil, killed_by: nil}
  end
  signal = nil
  killed_by = nil
  begin
    files.each do |file|
      contents = ClusterTools.exec_by_node("cat #{file} || true", node)[:output]
      next if contents.empty?
      signal ||= contents.scan(/^--- (SIG[A-Z0-9]+) /m).map(&.[1]).find { |name| TERMINATION_SIGNALS.includes?(name) }
      killed_by ||= contents.match(/\+\+\+ killed by (SIG[A-Z0-9]+)/).try(&.[1])
    end
    Log.info { "PID #{pid}: termination signal #{signal || "none"}, killed by #{killed_by || "nothing"}" }
    {signal: signal, killed_by: killed_by}
  ensure
    ClusterTools.exec_by_node("rm -f /tmp/#{pid}-strace*", node)
  end
end

# A child that only keeps the container alive is not the workload (#2821):
# the shell that ran it exits on its stop signal, the kernel ends the
# keep-alive with SIGKILL, and nothing that mattered was killed. Recognised
# by name, and by the arguments where the name alone says nothing.
KEEP_ALIVE_PROCESSES = ["sleep", "pause"]

def keep_alive_process?(info : Hash(String, String)) : Bool
  name = info["Name"].to_s.strip
  args = info["cmdline"]?.to_s.split('\0').reject(&.empty?)
  return true if KEEP_ALIVE_PROCESSES.includes?(name)
  return true if name == "tail" && (args.includes?("-f") || args.includes?("-F")) && args.includes?("/dev/null")
  return true if name == "cat" && (args.size <= 1 || args[1..] == ["-"])
  false
end

# The signal the runtime sends the container to stop it, as the kubelet
# would: the stop signal in the container's runtime config (the kubelet
# passes lifecycle.stopSignal there, on a cluster whose ContainerStopSignals
# gate is on), else the image's STOPSIGNAL, else SIGTERM. For the details;
# the runtime decides on its own, so the pod spec alone is not read: a
# lifecycle.stopSignal the cluster ignores is not what the container gets.
def container_stop_signal(pod : JSON::Any, container_name : String, short_id : String, node : JSON::Any) : String
  inspect = ClusterTools.exec_by_node("crictl inspect #{short_id}", node)
  info = inspect[:status].success? ? JSON.parse(inspect[:output]) : nil
  runtime = info.try { |i| i.dig?("info", "config", "stopSignal") || i.dig?("info", "config", "stop_signal") }.try(&.as_s?)
  return runtime if runtime && !runtime.empty?
  image = info.try(&.dig?("status", "image", "image")).try(&.as_s?)
  if image
    inspecti = ClusterTools.exec_by_node("crictl inspecti #{image}", node)
    if inspecti[:status].success?
      signal = JSON.parse(inspecti[:output]).dig?("info", "imageSpec", "config", "StopSignal").try(&.as_s?)
      return signal if signal && !signal.empty?
    end
  end
  "SIGTERM"
rescue JSON::ParseException
  "SIGTERM"
end

# How long to wait for the container's exit once the judged processes are
# gone: the rest of the grace period, when the runtime kills the container at
# the latest, and a buffer for the runtime to record it.
OUTCOME_BUFFER_SECONDS = 15

def outcome_wait_seconds(grace_seconds : Int32, elapsed_seconds : Float64) : Int32
  {(grace_seconds - elapsed_seconds).ceil.to_i, 0}.max + OUTCOME_BUFFER_SECONDS
end

# A failed `crictl inspect` that says the container does not exist: the
# runtime answered with the CRI NotFound status, so the stopped container
# was already removed, and its exit code with it. Any other failure ("sh: crictl: not found", an exec
# error, kubectl's own "container not found" for the helper pod) says
# nothing about the container.
def container_not_found?(inspect_failure : String) : Bool
  inspect_failure.includes?("code = NotFound")
end

# The container's state after the runtime stopped it: exited or not, its
# exit code (137 is the runtime's SIGKILL at the end of the grace period),
# and, when the outcome cannot be known, why. A container removed before
# its exit code was read, or one whose state the runtime reports as unknown
# until the deadline, is inconclusive: neither a pass nor still running.
def container_outcome(short_id : String, node : JSON::Any, wait_seconds : Int32) : NamedTuple(exited: Bool, exit_code: Int32?, error: String?)
  started = Time.utc
  error = nil
  loop do
    inspect = ClusterTools.exec_by_node("crictl inspect #{short_id}", node)
    if inspect[:status].success?
      begin
        status = JSON.parse(inspect[:output])["status"]?
        state = status.try(&.["state"]?).try(&.as_s?)
        if state == "CONTAINER_EXITED"
          return {exited: true, exit_code: status.try(&.["exitCode"]?).try(&.as_i?), error: nil}
        end
        error = state == "CONTAINER_UNKNOWN" ? "the runtime reports the container's state as unknown" : nil
      rescue JSON::ParseException
        error = "crictl inspect returned no readable status"
      end
    else
      failure = "#{inspect[:error]}\n#{inspect[:output]}"
      # The container stopped, but how is gone with it: a PID 1 the runtime
      # killed would look the same as one that exited on its own.
      return {exited: false, exit_code: nil, error: "the container was removed before its exit code could be read"} if container_not_found?(failure)
      error = failure.lines.map(&.strip).reject(&.empty?).first? || "crictl inspect failed"
    end
    return {exited: false, exit_code: nil, error: error} if (Time.utc - started).total_seconds >= wait_seconds
    sleep 1.second
  end
end

desc "Are the SIGTERM signals handled?"
scored_task "sig_term_handled",
  type: CNFManager::TestType::Essential,
  emoji: "⚖👀" do |t, args|
  logger = ::Log.for(t.name)

  CNFManager::Task.task_runner(args, task: t) do |args, config, result|
    # We'll store any failures (or skips) in this array:
    failed_containers = [] of NamedTuple(
      namespace: String,
      pod: String,
      container: String,
      test_status: String,
      test_reason: String | Nil
    )

    # Containers that could not be judged, with the reason; they never count
    # against the CNF.
    skipped_containers = [] of NamedTuple(pod: String, container: String, reason: String)
    checked_containers = [] of String
    judged_any = false

    #Track already tested pods
    tested_pods = Set(String).new

    # Iterate over all resources
    applicable = 0
    task_response = CNFManager.workload_resource_test(args, config, check_containers: false) do |resource, _, _, resource_yaml|
      # A Job's process is its work: ending it changes the Job's outcome, and
      # a finished one has nothing left to signal.
      next true if CNFManager.batch_workload_listed?(resource, result, t.name)
      applicable += 1

      pods = [] of JSON::Any
      begin
        pods = KubectlClient::Get.pods_by_resource_labels(resource_yaml, resource[:namespace])
      rescue ex: KubectlClient::ShellCMD::NotFoundError
        logger.error { "Failed to retrieve pods for #{resource[:kind]}/#{resource[:name]}: #{ex.message}" }
        next false
      end

      # Every pod and every container is judged and reported; the verdicts are
      # combined afterwards, so one run shows the whole picture.
      pods.map do |pod|
        pod_name      = pod.dig("metadata", "name").as_s
        pod_namespace = pod.dig("metadata", "namespace").as_s

        # Skip already tested pods
        pod_unique_id = "#{pod_namespace}/#{pod_name}"
        if tested_pods.includes?(pod_unique_id)
          logger.info { "Skipping already tested pod: #{pod_unique_id}" }
          next true
        end

        KubectlClient::Wait.wait_for_resource_availability("pod", pod_name, pod_namespace, GENERIC_OPERATION_TIMEOUT)

        status = pod["status"]
        next true unless status["containerStatuses"]?

        # The window a process gets to act on SIGTERM is the one the kubelet
        # would give it: the pod's grace period.
        grace_seconds = pod.dig?("spec", "terminationGracePeriodSeconds").try(&.as_i) || 30
        grace_seconds = {grace_seconds, GENERIC_OPERATION_TIMEOUT}.min

        pod_passed = status["containerStatuses"].as_a.map do |c_stat|
          c_name = c_stat["name"].as_s
          # The container as it is now: stopping an earlier container of this
          # pod can restart this one too, under a new container ID (#2802).
          live_statuses = begin
            KubectlClient::Get.resource("pod", pod_name, pod_namespace).dig?("status", "containerStatuses").try(&.as_a?)
          rescue KubectlClient::ShellCMD::NotFoundError
            nil
          end
          c_stat = live_statuses.try(&.find { |s| s["name"]?.try(&.as_s?) == c_name }) || c_stat
          skip = ->(reason : String) do
            logger.info { "Skipping #{pod_name}/#{c_name}: #{reason}" }
            skipped_containers << {pod: pod_name, container: c_name, reason: reason}
            true
          end

          unless c_stat["ready"].as_bool
            state = c_stat["state"]?.try(&.as_h?).try(&.keys.first?)
            detail = c_stat.dig?("state", "waiting", "reason").try(&.as_s?) || c_stat.dig?("state", "terminated", "reason").try(&.as_s?)
            next skip.call("container not ready#{state ? " (#{state}#{detail ? ": #{detail}" : ""})" : ""}")
          end

          # Find the container's host PID
          c_id = c_stat["containerID"].as_s
          node = KubectlClient::Get.nodes_by_pod(pod).first?
          next skip.call("the pod's node (#{pod.dig?("spec", "nodeName").try(&.as_s?) || "none"}) could not be found") unless node
          looked_up = ClusterTools.pid_or_reason(c_id, node)
          pid = looked_up[:pid]
          next skip.call(looked_up[:reason].to_s) if pid.nil?

          # The container's processes, threads excluded (Tgid != Pid means a thread).
          pids           = KernelIntrospection::K8s::Node.pids(node)
          proc_statuses  = KernelIntrospection::K8s::Node.all_statuses_by_pids(pids, node)
          process_tree   = KernelIntrospection::K8s::Node.proctree_by_pid(pid, node, proc_statuses)
          non_threads = process_tree.select do |info|
            tgid = info["Tgid"].to_s.strip
            cpid = info["Pid"].to_s.strip
            tgid.empty? || (tgid == cpid)
          end

          # What is judged: a lone PID 1 is judged itself; a PID 1 with children
          # is a supervisor, and its children are judged instead - SIGTERM sent to
          # the supervisor must reach them and they must act on it.
          judged = non_threads.map { |info| info["Pid"].to_s.strip }
          supervised = judged.size > 1
          judged = judged.reject { |cpid| cpid == pid } if supervised
          # When PID 1 is a specialized init system, its own processes are not the
          # workload (as in single_process_type): s6-overlay ends its supervision
          # tree (s6-supervise and the other s6-* helpers) itself, with SIGTERM and
          # then SIGKILL, once the services it runs have stopped. The services are
          # judged.
          root_is_specialized_init = non_threads.any? do |info|
            info["Pid"].to_s.strip == pid && SPECIALIZED_INIT_SYSTEMS.includes?(info["Name"].to_s.strip)
          end
          init_own = [] of String
          if supervised && root_is_specialized_init
            init_own = non_threads.select { |info| InitSystems.init_system_process?(info["Name"].to_s) }
                                  .map { |info| info["Pid"].to_s.strip }
                                  .reject { |cpid| cpid == pid }
            judged -= init_own
          end
          # A keep-alive child is not the workload; when nothing else is left
          # under PID 1, PID 1 is judged itself, as a lone PID 1 is (#2821).
          keep_alive = non_threads.select { |info| info["Pid"].to_s.strip != pid && keep_alive_process?(info) }
          keep_alive_pids = keep_alive.map { |info| info["Pid"].to_s.strip }
          judged -= keep_alive_pids
          judged = [pid] if judged.empty? && supervised
          names = non_threads.to_h { |info| {info["Pid"].to_s.strip, info["Name"].to_s.strip} }
          next skip.call("no process to judge") if judged.empty?

          # strace is evidence, not the verdict: for a supervised child it shows
          # whether the signal was forwarded at all. A tracer that cannot attach
          # (ptrace restrictions) leaves the outcome check to decide alone.
          traced = [] of String
          judged.dup.each do |cpid|
            case attach_strace(cpid, node)
            when StraceAttachResult::Attached
              traced << cpid
            when StraceAttachResult::NotPermitted
              logger.info { "strace not permitted for PID #{cpid}; judging by outcome only." }
            when StraceAttachResult::NoSuchProcess
              logger.info { "Process #{cpid} is gone already; not judged." }
              judged.delete(cpid)
            end
          end
          next skip.call("no process to judge") if judged.empty?
          sleep(Time::Span.new(seconds: STRACE_WAIT_BUFFER)) unless traced.empty?

          short_id = ClusterTools.parse_container_id(c_id)
          stop_signal = container_stop_signal(pod, c_name, short_id, node)
          checked_containers << "#{pod_name}/#{c_name}: PID 1 #{pid}#{supervised ? " (supervisor)" : ""}, judged pid(s) #{judged.join(", ")}#{init_own.empty? ? "" : ", init's own pid(s) not judged #{init_own.join(", ")}"}#{keep_alive_pids.empty? ? "" : ", keep-alive pid(s) not judged #{keep_alive_pids.map { |k| "#{k} (#{names[k]?})" }.join(", ")}"}, stop signal #{stop_signal}, grace #{grace_seconds}s"
          # The stop is the runtime's, the same CRI call the kubelet makes: the
          # container's stop signal, then SIGKILL when the grace period is over.
          # The judged processes are watched meanwhile, so the survivors are
          # known by pid when the kill comes (#2825).
          stopped_at = Time.utc
          # The stop's error goes to a file on the node: a stop that failed
          # sent no signal, and says nothing about the container.
          stop_error_file = "/tmp/cnti-stop-#{short_id}.err"
          stop = ClusterTools.exec_by_node_bg("sh -c 'crictl --timeout #{CRI_STOP_REQUEST_TIMEOUT} stop --timeout #{grace_seconds} #{short_id} 2>#{stop_error_file}'", node)
          survivors = wait_for_processes_to_exit(judged, node, grace_seconds)
          # The container exits by the end of the grace period at the latest:
          # the runtime kills it then. Its exit is waited for that long, so a
          # PID 1 that outlives its children is caught too.
          outcome = container_outcome(short_id, node, outcome_wait_seconds(grace_seconds, (Time.utc - stopped_at).total_seconds))
          stopped_in = (Time.utc - stopped_at).total_seconds
          # The stop returns by the end of the grace period; it is not waited
          # for beyond the outcome, only read when it is over.
          stop_failure = nil
          if stop[:process].terminated?
            stop_status = stop[:process].wait
            unless stop_status.success?
              stop_error = ClusterTools.exec_by_node("cat #{stop_error_file}", node)[:output].lines.map(&.strip).reject(&.empty?).first?
              # Without crictl's own error the failure may be the local
              # kubectl exec's, which says nothing of what the runtime did.
              stop_failure = if stop_error
                               "the runtime could not stop the container: #{stop_error}"
                             else
                               "the stop command on the node failed (#{ProcessExit.describe(stop_status)}) without an error from crictl; whether the runtime stopped the container is not known"
                             end
            end
          end
          ClusterTools.exec_by_node("rm -f #{stop_error_file}", node)
          sleep(Time::Span.new(seconds: STRACE_WAIT_BUFFER)) unless traced.empty?
          # PID 1 is gone, so kubelet restarts the container. Give the pod the
          # readiness budget to come back before moving on: the next test
          # (zombie_handled) needs a running container to probe (#2576).
          KubectlClient::Wait.wait_for_resource_availability("pod", pod_name, pod_namespace, POD_READINESS_TIMEOUT)

          # The verdict is the outcome: a process still running failed; a process
          # killed with SIGKILL, or one that crashed (SIGABRT, SIGSEGV), did not
          # shut down. strace says how a process that exited was stopped: the
          # signal it was sent, or none (a supervisor may use a control socket
          # or a pipe instead); one with no handler for that signal ended on its
          # default action, which is stopping too (StopOutcome.killed?).
          endings = traced.to_h { |cpid| {cpid, strace_termination(cpid, node)} }
          survivors = StopOutcome.survivors_after_runtime_kill(survivors, endings, outcome[:exit_code])
          killed = endings.compact_map { |cpid, ending| ending[:killed_by].try { |sig| "#{cpid} (#{names[cpid]?}, killed with #{sig})" if StopOutcome.killed?(sig) } unless survivors.includes?(cpid) }
          stopped = judged.reject { |cpid| survivors.includes?(cpid) || StopOutcome.killed?(endings[cpid]?.try(&.[:killed_by])) }.map do |cpid|
            ending = endings[cpid]?
            if by = ending.try(&.[:killed_by])
              "#{cpid} stopped by #{by} (no handler: its default action)"
            else
              signal = ending.try(&.[:signal])
              "#{cpid} stopped #{signal ? "with #{signal}" : "without a signal in its trace"}"
            end
          end
          container_line = if outcome[:exited]
                             "container stopped in #{stopped_in.round(1)} s#{outcome[:exit_code].try { |c| " (exit code #{c})" }}"
                           elsif outcome[:error]
                             "container state unknown after the stop: #{outcome[:error]}"
                           else
                             "container still running #{stopped_in.round(1)} s after the stop"
                           end
          # A container the runtime had to kill at the end of the grace period
          # (exit code 137) failed on the kubelet's own terms, whoever survived.
          killed_by_runtime = outcome[:exit_code] == 137
          checked_containers[-1] += ": #{(stopped + [container_line]).join("; ")}"
          logger.info { "#{pod_name}/#{c_name}: judged #{judged}, survivors after #{grace_seconds}s: #{survivors}, killed: #{killed}, stopped: #{stopped}, #{container_line}" }
          if stop_failure
            # No stop signal was sent, so neither a survivor nor a running
            # container says anything about the CNF.
            checked_containers.pop
            next skip.call(stop_failure)
          end
          still_running = !outcome[:exited] && outcome[:error].nil?
          if survivors.empty? && killed.empty? && !killed_by_runtime && outcome[:exited]
            judged_any = true
            true
          elsif survivors.empty? && killed.empty? && !killed_by_runtime && !still_running
            # Nothing failed, but the container's exit could not be confirmed.
            checked_containers.pop
            skip.call("could not confirm the container stopped: #{outcome[:error]}")
          else
            judged_any = true
            reason = [] of String
            reason << "still running #{grace_seconds}s after #{stop_signal}: #{survivors.map { |p| "#{p} (#{names[p]?})" }.join(", ")}" unless survivors.empty?
            reason << "killed instead of stopped: #{killed.join(", ")}" unless killed.empty?
            reason << "the container did not stop within the grace period and was killed (exit code 137)" if killed_by_runtime && survivors.empty?
            reason << "the container was still running #{stopped_in.round(1)} s after #{stop_signal}, past its #{grace_seconds}s grace period" if still_running && survivors.empty?
            failed_containers << {
              namespace: pod_namespace,
              pod: pod_name,
              container: c_name,
              test_status: "failed",
              test_reason: reason.join("; ")
            }
            false
          end
        end.all?

        #put tested pod ID into checking list
        tested_pods << pod_unique_id

        #return bool
        pod_passed
      end.all?
    end

    skipped_containers.each do |info|
      result.append_description("Pod: #{info[:pod]}, Container: #{info[:container]}, Result: skipped, Reason: #{info[:reason]}")
    end

    if applicable == 0
      result.na("Every workload of the CNF runs to completion (a Job or CronJob), SIGTERM handling does not apply")
    elsif task_response && !judged_any
      result.skipped(inspection_skip_message("Sig Term handling not checked", skipped_containers.map { |info| "#{info[:pod]}/#{info[:container]}: #{info[:reason]}" }))
    elsif task_response
      checked_containers.each { |line| result.append_description("Checked #{line}") }
      result.passed("Sig Term handled")
    else
      failed_containers.each do |info|
        result.add_impacted_resource("Pod", info[:pod], info[:namespace], container: info[:container], reason: info[:test_reason].to_s)
      end
      result.failed("Sig Term not handled")
    end
  end
end

desc "Is every workload resource of the CNF exposed by a Service?"
scored_task "service_discovery",
  type: CNFManager::TestType::Bonus,
  emoji: "⚖👀" do |t, args|
  CNFManager::Task.task_runner(args, task: t) do |args, config, result|
    # The CNF's Services with their live selectors. Judged per workload
    # resource against its pod template labels, so the verdict names each
    # workload nothing exposes instead of passing on the first match (#2593).
    services = [] of NamedTuple(name: String, namespace: String, selector: Hash(String, JSON::Any))
    CNFManager.resource_refs(args, config, ["service"]) do |service|
      selector = KubectlClient::Get.resource("service", service[:name], service[:namespace]).dig?("spec", "selector").try(&.as_h?)
      # A Service without a selector (an ExternalName or a manually endpointed one) exposes no pod by label.
      services << {name: service[:name], namespace: service[:namespace], selector: selector} if selector && !selector.empty?
    rescue KubectlClient::ShellCMD::NotFoundError
      Log.for(t.name).warn { "Service #{service[:name]} in #{service[:namespace]} is in the manifest but not in the cluster" }
    end

    unexposed = 0
    applicable = 0
    task_response = CNFManager.workload_resource_test(args, config, check_containers: false) do |resource, _, _, live|
      # A Job's pod takes no requests, no Service needs to reach it.
      next true if CNFManager.batch_workload_listed?(resource, result, t.name)
      applicable += 1
      labels = (live.dig?("spec", "template", "metadata", "labels") || live.dig?("metadata", "labels")).try(&.as_h?) || {} of String => JSON::Any
      exposing = services.select do |service|
        service[:namespace] == resource[:namespace] &&
          service[:selector].all? { |key, value| labels[key]? == value }
      end
      if exposing.empty?
        result.add_impacted_resource(resource[:kind], resource[:name], resource[:namespace], reason: "no Service of the CNF selects its pods")
        unexposed += 1
        false
      else
        result.append_description("#{resource[:kind]}/#{resource[:name]} in #{resource[:namespace]}: exposed by Service #{exposing.map(&.[:name]).join(", ")}")
        true
      end
    end

    if applicable == 0
      result.na("Every workload of the CNF runs to completion (a Job or CronJob), a Service does not apply")
    elsif task_response
      result.passed("Every workload resource of the CNF is exposed by a Service")
    else
      result.append_remediation("Expose each workload that serves traffic through a Service whose selector matches its pod labels. A workload that serves no ports, or is reached only through the host network or a secondary interface, fails this test when no Service selects its pods: record the failure as a known result (cnti-testsuite compare --expected FILE, or the expected_results input of the CNTi GitHub Action and GitLab component), or leave the test out with --skip service_discovery. A known result covers the whole test, so check the details of later runs for other workloads.")
      result.failed("#{unexposed} workload resource(s) of the CNF are not exposed by a Service")
    end
  end
end

desc "To check if the CNF uses a specialized init system"
scored_task "specialized_init_system",
  type: CNFManager::TestType::Essential,
  deps: ["setup:install_cluster_tools"],
  emoji: "🚀" do |t, args|
  CNFManager::Task.task_runner(args, task: t) do |args, config, result|
    error_occurred    = false
    resources_checked = false
    checked_inits     = [] of String
    not_inspected     = [] of String

    task_response = CNFManager.workload_resource_test(args, config, check_containers: false) do |resource, _, _, yaml|
      Log.for(t.name).info { "Checking #{resource[:kind]}/#{resource[:name]} in #{resource[:namespace]}" }

      # Try to list pods for this resource; on error => mark skip
      pods = begin
        KubectlClient::Get.pods_by_resource_labels(yaml, resource[:namespace])
      rescue ex
        result.append_description("Could not list pods for #{resource[:kind]}/#{resource[:name]}: #{ex.message}")
        error_occurred = true
        next false
      end

      resources_checked = true

      # Every pod is inspected and reported; the verdict comes afterwards.
      pods.map do |pod|
        pod_name = pod.dig("metadata", "name").as_s
        # A Job's pod that has finished (or not started) has no init process
        # to read; it is listed, and the running ones are judged.
        phase = pod.dig?("status", "phase").try(&.as_s?) || "Unknown"
        if CNFManager.batch_workload?(resource) && phase != "Running"
          not_inspected << "#{resource[:kind]}/#{resource[:name]} pod #{pod_name}: pod is #{phase}, its init process cannot be read"
          next true
        end
        Log.for(t.name).info { "Inspecting pod #{pod_name}" }

        results = InitSystems.scan(pod)

        # Scan error => skip this resource
        if results.nil?
          result.append_description("Error scanning init system in pod #{pod_name}")
          error_occurred = true
          next false
        end

        results.reject(&.inspected).each do |info|
          not_inspected << "#{info.kind}/#{info.name} container #{info.container}: PID 1 could not be read: #{info.reason}"
        end
        results.select(&.specialized).each do |info|
          checked_inits << "#{info.kind}/#{info.name} container #{info.container}: init '#{info.init_cmd}'"
        end
        failed = results.select(&.inspected).reject(&.specialized)

        # No failures => this pod passes
        if failed.empty?
          next true
        end

        # Report failures
        failed.each do |info|
          result.add_impacted_resource(info.kind.to_s, info.name.to_s, info.namespace.to_s, container: info.container.to_s, reason: "'#{info.init_cmd}' as init process")
        end

        # mark this resource as failing
        next false
      end.all?(true)
    end

    not_inspected.each { |line| result.append_description("Not inspected: #{line}") }
    if error_occurred
      result.skipped("Init systems not checked: the CNF's pods could not be listed, see the details")
    elsif !resources_checked
      result.skipped("Init systems not checked: the CNF has no workload with pods to inspect")
    elsif checked_inits.empty? && task_response
      # No container's PID 1 was read, whether listed as not inspected or
      # because the workloads have no pods: nothing to pass on (#2898), as
      # system_init_not_used does.
      result.skipped(inspection_skip_message("Init systems not checked", not_inspected))
    elsif !task_response
      result.failed("Containers do not use specialized init systems (ভ_ভ) ރ")
    else
      checked_inits.each { |line| result.append_description(line) }
      result.passed("Containers use specialized init systems 🖥️")
    end
  end
end

desc "To check that no container of the CNF runs an operating-system init as its PID 1"
scored_task "system_init_not_used",
  type: CNFManager::TestType::Normal,
  deps: ["setup:install_cluster_tools"],
  emoji: "🧰" do |t, args|
  CNFManager::Task.task_runner(args, task: t) do |args, config, result|
    error_occurred    = false
    resources_checked = false
    checked_inits     = [] of String
    not_inspected     = [] of String

    task_response = CNFManager.workload_resource_test(args, config, check_containers: false) do |resource, _, _, yaml|
      Log.for(t.name).info { "Checking #{resource[:kind]}/#{resource[:name]} in #{resource[:namespace]}" }

      pods = begin
        KubectlClient::Get.pods_by_resource_labels(yaml, resource[:namespace])
      rescue ex
        result.append_description("Could not list pods for #{resource[:kind]}/#{resource[:name]}: #{ex.message}")
        error_occurred = true
        next false
      end

      resources_checked = true

      # Every pod is inspected and reported, as by specialized_init_system;
      # the verdict comes afterwards.
      pods.map do |pod|
        pod_name = pod.dig("metadata", "name").as_s
        phase = pod.dig?("status", "phase").try(&.as_s?) || "Unknown"
        if CNFManager.batch_workload?(resource) && phase != "Running"
          not_inspected << "#{resource[:kind]}/#{resource[:name]} pod #{pod_name}: pod is #{phase}, its init process cannot be read"
          next true
        end

        results = InitSystems.scan(pod, executable: true)
        if results.nil?
          result.append_description("Error scanning init system in pod #{pod_name}")
          error_occurred = true
          next false
        end

        results.reject(&.inspected).each do |info|
          not_inspected << "#{info.kind}/#{info.name} container #{info.container}: PID 1 could not be read: #{info.reason}"
        end
        inspected = results.select(&.inspected)
        failed = inspected.select { |info| InitSystems.system_init?(info.exe, info.applet) }
        (inspected - failed).each do |info|
          checked_inits << "#{info.kind}/#{info.name} container #{info.container}: PID 1 runs '#{info.exe}'"
        end
        next true if failed.empty?

        failed.each do |info|
          result.add_impacted_resource(info.kind.to_s, info.name.to_s, info.namespace.to_s, container: info.container.to_s,
            reason: "PID 1 is the operating-system init '#{info.exe}' (started as '#{info.init_cmd}')")
        end
        next false
      end.all?(true)
    end

    not_inspected.each { |line| result.append_description("Not inspected: #{line}") }
    if error_occurred
      result.skipped("Init systems not checked: the CNF's pods could not be listed, see the details")
    elsif !resources_checked
      result.skipped("Init systems not checked: the CNF has no workload with pods to inspect")
    elsif checked_inits.empty? && task_response
      # No container's PID 1 was read, whether listed as not inspected or
      # because the workloads have no pods: nothing to pass on.
      result.skipped(inspection_skip_message("Init systems not checked", not_inspected))
    elsif !task_response
      result.failed("Containers run an operating-system init as their PID 1")
    else
      checked_inits.each { |line| result.append_description(line) }
      result.passed("No container runs an operating-system init as its PID 1")
    end
  end
end

# The skip line of a test that could read none of the CNF's containers: how
# many were not inspected, and the reasons when they are few, else a pointer
# to the details (#2824).
def inspection_skip_message(prefix : String, not_inspected : Array(String)) : String
  return "#{prefix}: no container of the CNF could be inspected" if not_inspected.empty?
  reasons = not_inspected.map { |line| line.partition(": ")[2].presence || line }.uniq
  summary = reasons.size <= 2 ? reasons.join("; ") : "see the details"
  "#{prefix}: #{not_inspected.size} container(s) could not be inspected: #{summary}"
end
