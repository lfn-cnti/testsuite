require "colorize"
require "log"

module Kubescape

  # Scan output lives with the tool, not in the working directory.
  RESULTS_FILE = "#{tools_path}/kubescape/kubescape_results.json"
  # The allcontrols framework of the pinned regolibrary release, downloaded
  # at setup: every control with its rules embedded.
  CONTROLS_FILE = "#{tools_path}/kubescape/allcontrols.json"

  # The scan did not produce a report: kubescape failed, or the report it
  # was to write is missing. The message carries kubescape's own reason.
  class ScanError < Exception; end

  #kubescape scan framework nsa --exclude-namespaces kube-system,kube-public
  def self.scan(cli : String? = nil, control_id : String? = nil, namespace : String? = nil)
    StatusLine.push "Running the Kubescape cluster scan..."
    default_options = "--format json --format-version=v1"
    output_file = RESULTS_FILE
    exclude_namespaces = EXCLUDE_NAMESPACES.join(",")

    namespace_option = "--exclude-namespaces #{exclude_namespaces}"
    namespace_option = "--include-namespaces #{namespace}" if namespace

    if control_id != nil
      output_file = control_results_file(control_id)
      cli = "control #{control_id} --use-from #{control_policy_file(control_id.to_s)} --output #{output_file} #{default_options} #{namespace_option}"
    elsif cli == nil
      cli = "framework nsa --use-from #{tools_path}/kubescape/nsa.json --output #{output_file} #{default_options} #{namespace_option}"
    end
    # A report left by an earlier run must not pass for this one.
    File.delete?(output_file)
    cmd = "#{Setup::KUBESCAPE_BINARY} scan #{cli}"
    Log.info { "scan command: #{cmd}" }
    status = Process.run(
      cmd,
      shell: true,
      output: output = IO::Memory.new,
      error: stderr = IO::Memory.new
    )
    Log.info { "output: #{output.to_s}" }
    Log.info { "stderr: #{stderr.to_s}" }
    StatusLine.pop
    unless status.success? && File.exists?(output_file) && File.size(output_file) > 0
      reason = stderr.to_s.lines.map(&.strip).find(&.starts_with?("Error:")) || "#{ProcessExit.describe(status)}, no report written to #{output_file}"
      raise ScanError.new("kubescape scan #{cli.to_s.split(" --").first}: #{reason}")
    end
    {status: status, output: output.to_s, error: stderr.to_s}
  rescue ex : ScanError
    StatusLine.pop
    raise ex
  end

  # One control's policy as kubescape's --use-from wants it: kubescape takes
  # a single control object, not a framework, so the control is extracted
  # from the allcontrols framework next to it, rules included. Raises when
  # the framework is missing (setup did not run) or does not know the control.
  def self.control_policy_file(control_id : String) : String
    path = "#{tools_path}/kubescape/#{control_id}.json"
    return path if File.exists?(path) && File.size(path) > 0
    unless File.exists?(CONTROLS_FILE)
      raise ScanError.new("#{CONTROLS_FILE} is missing: run setup to download the kubescape controls")
    end
    framework = File.open(CONTROLS_FILE) { |f| JSON.parse(f) }
    control = (framework["controls"]?.try(&.as_a?) || [] of JSON::Any).find { |c| c["controlID"]? == control_id }
    raise ScanError.new("control #{control_id} is not in the kubescape allcontrols framework #{CONTROLS_FILE}") if control.nil?
    File.write(path, control.to_json)
    path
  end

  def self.parse(results_file = RESULTS_FILE)
    Log.info { "kubescape parse" }
    unless File.exists?(results_file) && File.size(results_file) > 0
      raise ScanError.new("no kubescape report at #{results_file}: the scan did not run or failed")
    end
    results_json = File.open(results_file) do |f| 
      JSON.parse(f)
    end
    if results_json["controlReports"]?
        results_json["controlReports"]
    else
      EMPTY_JSON
    end
  end

  def self.test_by_test_name(results_json, test_name)
    Log.info { "kubescape test_by_test_name" }

    resp= results_json.as_a.find {|test|test["name"]==test_name}
    if resp
      resp
    else
      EMPTY_JSON_ARRAY
    end
  end

  def self.parse_test_report(test_json : JSON::Any)
    # Abstracted this function into a different class below.
    test_report = TestReportParser.new(report_json: test_json)
    test_report.parse()
  end

  def self.filter_cnf_resources(test_report : TestReport, resource_keys : Array(String)) : TestReport
    failed_resources = test_report.failed_resources.select do |resource|
      CNFManager.resources_includes?(resource_keys, resource.kind, resource.name, resource.namespace)
    end
    test_report.failed_resources = failed_resources
    test_report
  end

  def self.control_results_file(control_id)
    "#{tools_path}/kubescape/kubescape_#{control_id}_results.json"
  end

  class TestReportParser
    def initialize(report_json : JSON::Any)
      @report_json = report_json
      @test_resources = [] of TestResource
    end

    def parse
      test_json = @report_json.as_h

      test_json["ruleReports"].as_a.map do |rule_report|
        rule_name = rule_report["name"].as_s
        unless rule_report["ruleResponses"] == nil
          rule_report.as_h["ruleResponses"].as_a.map do |rule_response|
            parse_rule_response(rule_response, rule_name)
          end
        end
      end

      remediation = test_json.dig?("remediation")
      test_report = TestReport.new(
        name: test_json.dig("name").as_s,
        remediation: remediation ? remediation.as_s : remediation,
        failed_resources: @test_resources
      )

      return test_report
    end

    def parse_rule_response(rule_response : JSON::Any, rule_name : String)
      k8s_objects = rule_response.dig("alertObject", "k8sApiObjects")

      return if k8s_objects == nil
  
      alert_message = rule_response.dig?("alertMessage")
      # Where in the object the rule failed: failedPaths/reviewPaths/deletePaths
      # name the field, fixPaths name it with the value to set. Any of them may
      # be null in a given response, so they are merged. Rules whose fix is to
      # remove the field (credentials in env, C-0012) report it only in
      # deletePaths since kubescape 4.0.13; its v1 report carries that field
      # from the release after 4.0.16 (kubescape/kubescape#4103).
      paths = [] of String
      fixes = {} of String => String
      ["failedPaths", "reviewPaths", "deletePaths"].each do |key|
        rule_response.dig?(key).try(&.as_a?).try &.each { |path| paths << path.as_s }
      end
      rule_response.dig?("fixPaths").try(&.as_a?).try &.each do |fix|
        path = fix.dig?("path").try(&.as_s?) || next
        paths << path
        fixes[path] = fix.dig?("value").try(&.as_s?) || ""
      end
      k8s_objects.as_a.map do |k8s_obj|
        test_resource = parse_rule_response_k8s_object(k8s_obj, rule_name: rule_name, response_alert: alert_message)
        test_resource.paths = paths.uniq
        test_resource.fixes = fixes
        @test_resources.push(test_resource)
      end
    end

    def parse_rule_response_k8s_object(k8s_obj : JSON::Any, rule_name : String, response_alert : (JSON::Any | Nil)) : TestResource
      kind = k8s_obj["kind"].as_s

      # If object is a cluster-wide resource then name is directly under root key.
      name = parse_k8s_object_name(
        k8s_obj.dig?("name"),
        k8s_obj.dig?("metadata", "name")
      )

      namespace = parse_k8s_object_namespace(k8s_obj.dig?("metadata", "namespace"))

      alert_message = nil
      if response_alert.responds_to?(:as_s?) && response_alert.as_s.size > 0
        alert_message = response_alert.as_s
      else
        alert_message = get_alert_message(name: name, kind: kind, namespace: namespace)
      end

      TestResource.new(
        rule_name: rule_name,
        kind: kind,
        name: name,
        namespace: namespace,
        alert_message: alert_message
      )
    end

    ###
    # Construct custom alert message
    # Used if rule response alert message is an empty string

    def get_alert_message(name : String, kind : String, namespace : Nil)
      "Failed resource: #{kind} #{name}"
    end

    def get_alert_message(name : String, kind : String, namespace : String)
      "Failed resource: #{kind} #{name} in #{namespace} namespace"
    end

    def parse_k8s_object_name(name : Nil, metadata_name : JSON::Any) : String
      metadata_name.as_s
    end

    def parse_k8s_object_name(name : JSON::Any, metadata_name : Nil) : String
      name.as_s
    end

    # Use empty string if name and metadata_name are not valid values
    def parse_k8s_object_name(name, metadata_name) : String
      ""
    end

    def parse_k8s_object_namespace(namespace : JSON::Any)
      namespace.as_s
    end

    def parse_k8s_object_namespace(namespace : Nil)
      nil
    end
  end

  struct TestReport
    property name
    property remediation
    property failed_resources

    def initialize(@name : String, @remediation : String | Nil, @failed_resources : Array(TestResource))
    end
  end

  struct TestResource
    property rule_name
    property kind
    property name
    property namespace
    property alert_message
    # Fields the rule failed on (kubescape failedPaths/reviewPaths/deletePaths/fixPaths),
    # and the value fixPaths suggests for each, when it does.
    property paths : Array(String) = [] of String
    property fixes : Hash(String, String) = {} of String => String

    def initialize(@rule_name : String, @kind : String, @name : String, @namespace : String | Nil, @alert_message : String | Nil)
    end

    # One line per failed field: "<path>" plus the suggested value when
    # kubescape gives a real one ("YOUR_VALUE" is its placeholder for "set it").
    def reason_for(path : String) : String
      value = fixes[path]?
      if value && !value.empty? && value != "YOUR_VALUE"
        "#{path} should be #{value}"
      elsif fixes.has_key?(path)
        "#{path} is not set"
      else
        path
      end
    end

    # A container-scoped path: a Pod's spec.containers[1], a workload's
    # spec.template.spec.containers[1], a CronJob's
    # spec.jobTemplate.spec.template.spec.containers[1].
    CONTAINER_PATH = /^spec\.(?:jobTemplate\.spec\.)?(?:template\.spec\.)?(containers|initContainers|ephemeralContainers)\[(\d+)\]/

    # The container a path like spec.template.spec.containers[1].x refers to,
    # by name, looked up in the live object; nil when the path is not
    # container-scoped or the object cannot be read.
    def container_for(path : String) : String?
      return nil unless path.matches?(CONTAINER_PATH)
      TestResource.container_named_by(KubectlClient::Get.resource(kind, name, namespace), path)
    rescue
      nil
    end

    # The name of the container `path` refers to in `object`, or nil.
    def self.container_named_by(object : JSON::Any, path : String) : String?
      match = path.match(CONTAINER_PATH)
      return nil unless match
      pod_spec = KubectlClient::Get.pod_spec_of(object)
      pod_spec.try(&.dig?(match[1])).try(&.as_a?).try(&.[match[2].to_i]?).try(&.dig?("name")).try(&.as_s?)
    end
  end

  # Records every failed resource of a report into `result`: one entry per
  # failed field when kubescape names the fields (with the container, when
  # the field is a container's), otherwise one entry with the alert message.
  #
  # Some controls fail on a condition that no single field expresses, and the
  # fields kubescape names are then only its suggested fix (#2660). Such a
  # test passes `finding`, the condition in words: it is recorded once per
  # container instead of the fields.
  def self.report_failed_resources(test_report : TestReport, result, finding : String? = nil)
    test_report.failed_resources.each do |r|
      if finding
        containers = r.paths.map { |path| r.container_for(path) }.uniq
        containers = [nil] if containers.empty?
        containers.each do |container|
          result.add_impacted_resource(r.kind, r.name, r.namespace, container: container, reason: finding)
        end
      elsif r.paths.empty?
        result.add_impacted_resource(r.kind, r.name, r.namespace, reason: r.alert_message)
      else
        r.paths.each do |path|
          result.add_impacted_resource(r.kind, r.name, r.namespace, container: r.container_for(path), reason: r.reason_for(path))
        end
      end
    end
  end

  # Values that switch a behaviour on or off. A variable like
  # ALLOW_EMPTY_PASSWORD=yes matches the scanner's list of sensitive names,
  # but it stores no credential (#2659).
  SWITCH_VALUES = ["", "yes", "no", "true", "false", "on", "off"]

  CREDENTIAL_SETTING = /(?:^|[_.-])(?:PASSWORD|PASSWD|PASSPHRASE|TOKEN|SECRET|CREDENTIAL|(?:API|ACCESS|PRIVATE)[_.-]?KEY)[_.-](AUDIENCES?|TTL|EXPIRATION|LIFETIME|PATH|FILE|DIR|URL|ENDPOINT|HEADER|NAME|KEY[_.-]ID)\z/i

  private def self.credential_setting?(name : String, value : String) : Bool
    match = CREDENTIAL_SETTING.match(name)
    return false unless match
    case match[1].upcase
    when "HEADER"
      # A header name has no whitespace or colon. Keep a header value as
      # a finding, even if the variable has a configuration-style name.
      value.matches?(/\A[a-zA-Z0-9!#$%&'*+.^_`|~-]+\z/)
    when "URL", "ENDPOINT"
      # Keep URLs with user info, query strings, or fragments as findings.
      !value.includes?('@') && !value.includes?('?') && !value.includes?('#')
    else
      true
    end
  end

  # What the credentials control (C-0012) found in `object`, by the paths it
  # names: `findings` are the variables and ConfigMap keys that hold a value,
  # by name and never with the value; `switches` are those the scanner
  # matched by name whose value is only a switch. `settings` are named
  # credential-related settings. An unresolved path stays a finding.
  def self.credential_findings(object : JSON::Any?, paths : Array(String))
    findings = [] of NamedTuple(container: String?, reason: String)
    switches = [] of String
    settings = [] of String
    seen = Set(String).new
    paths.each do |path|
      if object && (match = path.match(/^((.*(?:containers|initContainers|ephemeralContainers)\[\d+\])\.env\[\d+\])/))
        variable = dig_path(object, match[1])
        name = variable.try(&.dig?("name")).try(&.as_s?)
        if variable && name
          # the scanner names a variable twice, by its name and by its value
          next unless seen.add?(match[1])
          container = dig_path(object, match[2]).try(&.dig?("name")).try(&.as_s?)
          value = variable.dig?("value").try(&.as_s?) || ""
          if SWITCH_VALUES.includes?(value.downcase)
            switches << "environment variable #{name}#{container ? " of container #{container}" : ""}"
          elsif credential_setting?(name, value)
            settings << "environment variable #{name}#{container ? " of container #{container}" : ""}"
          else
            findings << {container: container, reason: "environment variable #{name} holds a value (#{match[1]})"}
          end
          next
        end
      elsif object && (match = path.match(/^data\[(.+)\]$/) || path.match(/^data\.(.+)$/))
        key = match[1]
        if value = object.dig?("data", key).try(&.as_s?)
          next unless seen.add?(path)
          if SWITCH_VALUES.includes?(value.downcase)
            switches << "key #{key}"
          elsif credential_setting?(key, value)
            settings << "key #{key}"
          else
            findings << {container: nil, reason: "key #{key} holds a value (#{path})"}
          end
          next
        end
      end
      findings << {container: nil, reason: path} if seen.add?(path)
    end
    {findings: findings, switches: switches, settings: settings}
  end

  # Value at a kubescape path like spec.template.spec.containers[0].env[1].
  def self.dig_path(object : JSON::Any, path : String) : JSON::Any?
    current : JSON::Any? = object
    path.scan(/([^.\[\]]+)|\[(\d+)\]/) do |token|
      break unless current
      current = token[1]? ? current.dig?(token[1]) : current.as_a?.try(&.[token[2].to_i]?)
    end
    current
  end
end
