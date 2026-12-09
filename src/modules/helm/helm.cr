require "digest/sha256"
require "../kubectl_client"
require "../net_retry"
require "../process_exit"
require "./utils.cr"

module Helm
  Log = ::Log.for("Helm")

  alias CMDResult = NamedTuple(status: Process::Status, output: String, error: String)

  # What a logged helm command or helm_values must not show, since the run's
  # debug log is kept and uploaded with the results (run_log.cr):
  # - the values of --set, --set-string, --set-json and --set-literal;
  #   --set-file names files and is kept as written;
  # - the credentials in a URL (a chart or a values file): its userinfo and
  #   its query values.
  # The text is split into words the way the shell splits it, so neither
  # quotes nor backslash escapes can carry part of a value past the masking.
  SET_VALUE_FLAG   = /\A--set(?:-string|-json|-literal)?\z/
  SET_VALUE_INLINE = /\A(?<flag>--set(?:-string|-json|-literal)?)=(?<arg>.*)\z/m
  # The key of a key=value pair as Helm writes it (a.b[0].c, escaped dots).
  SET_KEY         = /\A(?<key>[A-Za-z0-9_.\[\]\/\\-]+)=/
  # The userinfo is everything in the authority up to its last @, which a
  # password may contain; the authority ends at the first / ? or #.
  URL_USERINFO    = %r{(?<scheme>[A-Za-z][A-Za-z0-9+.-]*://)[^/?#\s]*@}
  URL_QUERY_VALUE = /(?<name>[?&][^=&\s#]+=)[^&\s#]*/

  # *text* with the value of every key=value of a --set flag replaced by ***,
  # and URLs without their userinfo and query values.
  def self.redact_for_log(text : String) : String
    words = Process.parse_arguments_posix(text)
    redacted = [] of String
    flag = nil
    words.each do |word|
      if pending = flag
        redacted << mask_set_argument(pending, word)
        flag = nil
      elsif word.matches?(SET_VALUE_FLAG)
        redacted << word
        flag = word
      elsif inline = word.match(SET_VALUE_INLINE)
        redacted << "#{inline["flag"]}=#{mask_set_argument(inline["flag"], inline["arg"])}"
      else
        redacted << redact_urls(word)
      end
    end
    redacted.join(" ") { |word| word.matches?(/[\s'"\\]/) ? Process.quote_posix(word) : word }
  rescue ArgumentError
    # An unclosed quote: nothing from the first --set on is shown.
    head, set, _ = text.partition("--set")
    redact_urls(head) + (set.empty? ? "" : "--set ... (rest not logged: unbalanced quotes)")
  end

  # The keys of a --set argument with their values masked. --set and
  # --set-string take comma-separated pairs (a comma escaped with a
  # backslash is part of the value); --set-json and --set-literal take one
  # key and a value that may hold anything, commas and key-like text
  # included, so only the leading key is kept.
  private def self.mask_set_argument(flag : String, arg : String) : String
    pairs = flag.in?("--set", "--set-string") ? arg.split(/(?<!\\),/) : [arg]
    keys = pairs.compact_map { |pair| pair.match(SET_KEY).try { |m| "#{m["key"]}=***" } }
    keys.empty? ? "***" : keys.join(",")
  end

  private def self.redact_urls(text : String) : String
    return text unless text.includes?("://")
    text.gsub(URL_USERINFO) { "#{$~["scheme"]}***@" }.gsub(URL_QUERY_VALUE) { "#{$~["name"]}***" }
  end

  module ShellCMD
    # logger should have method name (any other scopes, if necessary) that is calling attached using .for() method.
    def self.run(cmd, logger : ::Log = Log, force_output = false, stdin : String? = nil) : CMDResult
      logger = logger.for("cmd")
      logger.debug { "command: #{Helm.redact_for_log(cmd)}" }

      input_io = stdin ? IO::Memory.new(stdin) : nil

      status = if input_io
        Process.run(
          cmd,
          shell: true,
          input: input_io,                     # ← send secrets via STDIN
          output: output = IO::Memory.new,
          error:  stderr = IO::Memory.new
        )
      else
        Process.run(
          cmd,
          shell: true,
          output: output = IO::Memory.new,
          error:  stderr = IO::Memory.new
        )
      end

      if force_output == false
        logger.trace { "output: #{output}" }
      else
        logger.info { "output: #{output}" }
      end

      # Don't have to output log line if stderr is empty
      if stderr.to_s.size > 1
        logger.warn { "stderr: #{stderr}" }
      end

      {status: status, output: output.to_s, error: stderr.to_s}
    end

    def self.raise_exc_on_error(&)
      result = yield
      unless result[:status].success?
        # Add new cases to this switch if needed
        case
        when /#{RELEASE_NOT_FOUND}/.match(result[:error])
          raise ReleaseNotFound.new(result[:error], result[:status])
        when /#{REPO_NOT_FOUND}/i.match(result[:error])
          raise RepoNotFound.new(result[:error], result[:status])
        when /#{CANNOT_REUSE_RELEASE_NAME}/i.match(result[:error])
          raise CannotReuseReleaseNameError.new(result[:error], result[:status])
        else
          raise HelmCMDException.new(result[:error], result[:status])
        end
      end
      result
    end

    class HelmCMDException < Exception
      MSG_TEMPLATE = "helm CMD failed, exit code: %s, error: %s"

      def initialize(message : String?, exit_code : Int32, cause : Exception? = nil)
        super(MSG_TEMPLATE % {exit_code, message}, cause)
      end

      # A command killed by a signal is named by the signal.
      def initialize(message : String?, status : Process::Status, cause : Exception? = nil)
        super("helm CMD failed, #{ProcessExit.describe(status)}, error: #{message}", cause)
      end
    end

    class ReleaseNotFound < HelmCMDException
    end

    class RepoNotFound < HelmCMDException
    end

    class CannotReuseReleaseNameError < HelmCMDException
    end
  end

  def self.generate_manifest(release_name : String, namespace : String) : String
    logger = Log.for("generate_manifest")
    logger.info { "Generating manifest from installed CNF: #{release_name}" }

    resp = ShellCMD.raise_exc_on_error { ShellCMD.run("#{Binary.get} get manifest #{release_name} --namespace #{namespace}") }
    logger.info { "Manifest was generated successfully" } if resp[:status].success? && !resp[:output].empty?
    resp[:output]
  end

  def self.workload_resource_by_kind(ymls : Array(YAML::Any), kind : String) : Array(YAML::Any)
    logger = Log.for("workload_resource_by_kind")
    logger.debug { "kind: #{kind}" }
    logger.debug { "ymls: #{ymls.size} resource(s)" }

    resources = ymls.select { |x| x["kind"]? == kind }.reject! do |x|
      # reject resources that contain the 'helm.sh/hook: test' annotation
      x.dig?("metadata", "annotations", "helm.sh/hook")
    end

    resources
  end

  def self.all_workload_resources(yml : Array(YAML::Any), default_namespace : String = "default") : Array(YAML::Any)
    resources = KubectlClient::WORKLOAD_RESOURCES.map { |_, v| Helm.workload_resource_by_kind(yml, v) }.flatten
    # This patch works around a Helm behaviour https://github.com/helm/helm/issues/10737
    #
    # The below map block inserts "metadata.namespace" key into resources that do not specify a namespace.
    # The parsed resource YAML comes from "helm template" command.
    #
    # The "helm template" command ONLY renders the helm chart with variables substituted.
    #
    # The YAML output by "helm template" command would only contain the namespace for the resources if:
    #   1. The helm chart has hardcoded namespaces.
    #   2. OR The helm chart contains a Go variable like below:
    #      namespace: {{ .Release.Namespace }}
    #
    # If none of the above are present,
    # then the "-n <namespace>" argument passed to "helm template" command is not used anywhere in the output.

    # Below is a scenario that causes an issue for cnf_setup:
    #
    # 0: CNF has helm chart that does not specify namespace for the resources in the YAML chart.
    #
    # 1. User mentions "helm_install_namespace: hello-world" in CNF config.
    #
    # 2. cnf_setup installs the Helm chart with "-n hello-world" namespace flag.
    #
    # 3. cnf_setup calls the CNFManager.cnf_workload_resources helper to fetch YAMLs
    #    The YAMLs are from the "helm template" output.
    #    And these now do not contain namespace for any resources due to [0] mentioned above.
    #
    # 4. cnf_setup calls KubectlClient::Get.resource_wait_for_install assuming the resource is in the default namespace.
    #    Since the resource does not exist, the cnf_setup loops until timeout waiting for install.
    #
    # Similarly, any test that uses the CNFManager helpers to look for resources in the CNF,
    # would also assume default namespace.
    #
    # To resolve the issue, we insert the namespace into the resource YAMLs being returned.
    resources_with_namespace = resources.map do |resource|
      ensure_resource_with_namespace(resource, default_namespace)
    end
    Log.for("all_workload_resources").debug do
      resources_with_namespace.map { |r| "#{r["kind"]?}/#{r.dig?("metadata", "name")} in #{r.dig?("metadata", "namespace")}" }.join(", ")
    end
    resources_with_namespace
  end

  def self.ensure_resource_with_namespace(resource : YAML::Any, default_namespace : String) : YAML::Any
    if resource.dig?("metadata", "namespace") != nil
      resource
    else
      # Required workaround because we cannot assign a key or mutate YAML::Any

      # Step-1: Convert resource to Hash(YAML::Any, YAML::Any)
      resource = resource.as_h

      # Step-2: Convert metadata from YAML:Any to a Hash(YAML::Any, YAML::Any)
      metadata = resource["metadata"].as_h

      # Step-3: The key in the hash is of type YAML::Any.
      # So convert the string "namespace" to YAML.
      namespace_yaml_key = YAML.parse("namespace".to_yaml)

      # Step-4: Convert default namespace to YAML and assign it to the namespace key
      metadata[namespace_yaml_key] = YAML.parse(default_namespace.to_yaml)

      # Step-5: Convert the "metadata" key name to YAML::Any
      metadata_yaml_key = YAML.parse("metadata".to_yaml)

      # Step-6: Set the metadata on the resource
      resource[metadata_yaml_key] = YAML.parse(metadata.to_yaml)
      resource = YAML.parse(resource.to_yaml)
      resource
    end
  end

  def self.workload_resource_kind_names(
    resources : Array(YAML::Any),
    default_namespace : String = "default"
  ) : Array(NamedTuple(kind: String, name: String, namespace: String))
    resource_names = resources.map do |x|
      namespace = (x.dig?("metadata", "namespace") || default_namespace).to_s
      {
        kind:      x["kind"].as_s,
        name:      x["metadata"]["name"].as_s,
        namespace: namespace,
      }
    end
    Log.for("workload_resource_kind_names").debug { "resource names: #{resource_names}" }
    resource_names
  end

  private def self.tls_flags(
    ca_file : String? = nil,
    cert_file : String? = nil,
    key_file : String? = nil
  ) : String
    flags = [] of String
    flags << "--ca-file '#{ca_file}'"   if ca_file && !ca_file.empty?
    flags << "--cert-file '#{cert_file}'" if cert_file && !cert_file.empty?
    flags << "--key-file '#{key_file}'"   if key_file && !key_file.empty?
    flags.join(" ")
  end

  def self.registry_login(
    host : String,
    username : String? = nil,
    password : String? = nil,   # token or password; sent via STDIN
    ca_file : String? = nil,
    cert_file : String? = nil,
    key_file : String? = nil,
    insecure : Bool = false,
    plain_http : Bool = false
  ) : Bool
    logger = Log.for("registry_login")

    # If no creds are supplied, assume pre-login
    unless (username && !username.empty?) || (password && !password.empty?)
      logger.debug { "Skipping registry login for #{host}: no credentials provided (assuming pre-login)" }
      return true
    end

    cmd = "#{Binary.get} registry login #{host}"
    cmd = "#{cmd} --username '#{username}'" if username && !username.empty?
    cmd = "#{cmd} --password-stdin"          if password && !password.empty?

    f_tls = tls_flags(ca_file, cert_file, key_file)
    cmd = "#{cmd} #{f_tls}" unless f_tls.empty?
    cmd = "#{cmd} --insecure"    if insecure
    cmd = "#{cmd} --plain-http" if plain_http

    resp = nil
    begin
      resp = ShellCMD.raise_exc_on_error { ShellCMD.run(cmd, logger, false, stdin: password) }
    rescue ex : ShellCMD::HelmCMDException
      logger.error { "Registry login failed for #{host}: #{ex.message}" }
    end

    resp ? resp[:status].success? : false
  end

  def self.helm_repo_add(
    helm_repo_name : String,
    helm_repo_url  : String,
    username : String? = nil,
    password : String? = nil,
    ca_file : String? = nil,
    cert_file : String? = nil,
    key_file : String? = nil,
    insecure_skip_tls_verify : Bool = false,
    pass_credentials : Bool = false
  ) : Bool
    logger = Log.for("helm_repo_add")
    logger.info { "Adding helm repository: #{helm_repo_name}" }

    cmd = "#{Binary.get} repo add #{helm_repo_name} #{helm_repo_url}"
    cmd = "#{cmd} --username '#{username}'" if username && !username.empty?
    cmd = "#{cmd} --password-stdin"         if password && !password.empty?

    f_tls = tls_flags(ca_file, cert_file, key_file)
    cmd = "#{cmd} #{f_tls}" unless f_tls.empty?
    cmd = "#{cmd} --insecure-skip-tls-verify" if insecure_skip_tls_verify
    cmd = "#{cmd} --pass-credentials"         if pass_credentials

    resp = nil
    begin
      resp = NetRetry.with_retries("helm repo add #{helm_repo_name}", logger) do
        ShellCMD.raise_exc_on_error { ShellCMD.run(cmd, logger, false, stdin: password) }
      end
    rescue ex : ShellCMD::RepoNotFound
      logger.error { "Failed to add helm repository '#{helm_repo_name}': #{ex.message}" }
    rescue ex : ShellCMD::HelmCMDException
      # Some Helm versions print "already exists" with non-zero or on stderr;
      # treat that specific text as success.
      output = resp ? "#{resp[:output]} #{resp[:error]}" : ex.message
      if output =~ /already exists/i
        logger.info { "Helm repo '#{helm_repo_name}' already exists; continuing." }
        return true
      else
        logger.error { "Repo add failed for '#{helm_repo_name}': #{ex.message}" }
        return false
      end
    end

    return false if resp.nil?

    added = /has been added|already exists/i
    added.matches?(resp[:output]) ||
      added.matches?(resp[:error]) ||
      resp[:status].success?
  end

  def self.chart_name(helm_chart_repo) : String
    helm_chart_repo.split("/").last
  end

  def self.template(
    release_name : String,
    helm_chart_or_directory : String,
    output_file : String = "cnfs/temp_template.yml",
    namespace : String? = nil,
    values : String? = nil
  ) : CMDResult
    logger = Log.for("template")

    cmd = "#{Binary.get} template"
    cmd = "#{cmd} -n #{namespace}" if namespace
    cmd = "#{cmd} #{release_name}"
    cmd = "#{cmd} #{values}" if values
    cmd = "#{cmd} #{helm_chart_or_directory} > #{output_file}"

    ShellCMD.raise_exc_on_error { ShellCMD.run(cmd, logger) }
  end

  # the way values currently work is they are combined with the chart
  # (e.g. coredns --values FILENAME.yaml
  # or
  # coredns --set test.value.test=new_value --set test.value.anothertest=new_value)
  def self.install(
    release_name : String, 
    helm_chart : String,
    namespace : String? = nil,
    create_namespace = false,
    values = nil
  ) : CMDResult
    logger = Log.for("install")
    logger.info { "Installing helm chart: #{helm_chart}" }
    logger.debug { "Values: #{values.try { |v| redact_for_log(v) }}" }

    cmd = "#{Binary.get} install #{release_name} #{helm_chart}"
    cmd = "#{cmd} -n #{namespace}" if namespace
    cmd = "#{cmd} --create-namespace" if create_namespace
    cmd = "#{cmd} #{values}" if values

    # A remote chart reference is fetched by this command, so it is as
    # network-bound as a pull; the transient filter keeps chart/values errors
    # failing immediately.
    NetRetry.with_retries("helm install #{helm_chart}", logger) do
      ShellCMD.raise_exc_on_error { ShellCMD.run(cmd, logger) }
    end
  end

  # Moves the release to the chart at `chart` (a directory or a packaged
  # chart) with the given values: `helm upgrade`.
  def self.upgrade(release_name : String, chart : String, namespace : String? = nil, values : String? = nil) : CMDResult
    logger = Log.for("upgrade")
    logger.info { "Upgrading release #{release_name} to #{chart}" }
    cmd = "#{Binary.get} upgrade #{release_name} #{chart}"
    cmd = "#{cmd} -n #{namespace}" if namespace
    cmd = "#{cmd} #{values}" if values
    ShellCMD.raise_exc_on_error { ShellCMD.run(cmd, logger) }
  end

  # Rolls the release back to its previous revision (or to `revision`).
  def self.rollback(release_name : String, namespace : String? = nil, revision : Int32? = nil) : CMDResult
    logger = Log.for("rollback")
    logger.info { "Rolling release #{release_name} back#{revision ? " to revision #{revision}" : ""}" }
    cmd = "#{Binary.get} rollback #{release_name}"
    cmd = "#{cmd} #{revision}" if revision
    cmd = "#{cmd} -n #{namespace}" if namespace
    ShellCMD.raise_exc_on_error { ShellCMD.run(cmd, logger) }
  end

  # Refreshes the local index of one repository; false when that failed.
  def self.repo_update(repo_name : String) : Bool
    logger = Log.for("repo_update")
    ShellCMD.run("#{Binary.get} repo update #{repo_name}", logger)[:status].success?
  end

  # Every version of a chart its repository lists, newest first, with the
  # app version each ships; nil when the repository could not be searched.
  alias ChartVersion = NamedTuple(version: String, app_version: String?)

  def self.chart_versions(repo_name : String, chart_name : String) : Array(ChartVersion)?
    logger = Log.for("chart_versions")
    full_name = "#{repo_name}/#{chart_name}"
    resp = ShellCMD.run("#{Binary.get} search repo #{full_name} --versions -o json", logger)
    return nil unless resp[:status].success?
    entries = JSON.parse(resp[:output]).as_a? || return nil
    entries.compact_map do |e|
      next unless e["name"]?.try(&.as_s?) == full_name
      version = e["version"]?.try(&.as_s?) || next
      {version: version, app_version: e["app_version"]?.try(&.as_s?)}
    end
  rescue JSON::ParseException
    nil
  end

  # The release `name` in `namespace` as `helm status` reports it (chart,
  # version, status), or nil when there is no such release.
  # The release as `helm list` reports it (name, namespace, chart as
  # name-version, app_version, status, ...), or nil when no release of that
  # name exists in the namespace. `helm status -o json` leaves the chart
  # metadata out, so the list entry is the one place with chart and status.
  def self.release_status(name : String, namespace : String) : JSON::Any?
    logger = Log.for("release_status")
    resp = ShellCMD.run("#{Binary.get} list -n #{namespace} -o json --filter '^#{Regex.escape(name)}$'", logger)
    return nil unless resp[:status].success? && !resp[:output].strip.empty?
    JSON.parse(resp[:output]).as_a?.try(&.find { |r| r["name"]? == name })
  rescue JSON::ParseException
    nil
  end

  def self.uninstall(release_name : String, namespace : String? = nil, wait : Bool = false) : CMDResult
    logger = Log.for("uninstall")
    logger.info { "Uninstalling helm chart: #{release_name}" }

    cmd = "#{Binary.get} uninstall #{release_name}"
    cmd = "#{cmd} -n #{namespace}" if namespace
    cmd = "#{cmd} --wait" if wait
  
    ShellCMD.raise_exc_on_error { ShellCMD.run(cmd, logger) }
  end

  def self.pull(
    helm_repo_name : String,
    helm_chart_name : String,
    version : String? = nil,
    destination : String? = nil,
    untar : Bool = true
  ) : CMDResult
    logger = Log.for("pull")
    full_chart_name = helm_repo_name.empty? ? helm_chart_name : "#{helm_repo_name}/#{helm_chart_name}"
    logger.info { "Pulling helm chart: #{full_chart_name}" }

    cmd = "#{Binary.get} pull #{full_chart_name}"
    cmd = "#{cmd} --version #{version}" if version
    cmd = "#{cmd} --untar" if untar
    cmd = "#{cmd} --destination #{destination}" if destination

    NetRetry.with_retries("helm pull #{full_chart_name}", logger) do
      ShellCMD.raise_exc_on_error { ShellCMD.run(cmd, logger) }
    end
  end

  def self.pull_oci(
    oci_address : String,
    version : String? = nil,
    destination : String? = nil,
    untar : Bool = true,
    ca_file : String? = nil,
    cert_file : String? = nil,
    key_file : String? = nil,
    insecure_skip_tls_verify : Bool = false,
    plain_http : Bool = false
  ) : CMDResult
    logger = Log.for("pull_oci")
    logger.info { "Pulling helm chart from OCI registry: #{oci_address}" }

    cmd = "#{Binary.get} pull #{oci_address}"
    cmd = "#{cmd} --version #{version}"         if version
    cmd = "#{cmd} --untar"                      if untar
    cmd = "#{cmd} --destination #{destination}" if destination
    cmd = "#{cmd} --ca-file '#{ca_file}'"       if ca_file  && !ca_file.empty?
    cmd = "#{cmd} --cert-file '#{cert_file}'"   if cert_file && !cert_file.empty?
    cmd = "#{cmd} --key-file '#{key_file}'"     if key_file  && !key_file.empty?
    cmd = "#{cmd} --insecure-skip-tls-verify"   if insecure_skip_tls_verify
    cmd = "#{cmd} --plain-http"                 if plain_http

    NetRetry.with_retries("helm pull #{oci_address}", logger) do
      ShellCMD.raise_exc_on_error { ShellCMD.run(cmd, logger) }
    end
  end

  # Create a new chart directory
  alias ChartDependency = NamedTuple(name: String, version: String, repository: String)

  # The dependencies a chart declares: Chart.yaml's `dependencies` (apiVersion
  # v2), or requirements.yaml for an apiVersion v1 chart.
  def self.chart_dependencies(chart_dir : String) : Array(ChartDependency)
    source = [File.join(chart_dir, "Chart.yaml"), File.join(chart_dir, "requirements.yaml")].find { |f| File.exists?(f) && File.read(f).includes?("dependencies:") }
    return [] of ChartDependency unless source
    deps = YAML.parse(File.read(source)).dig?("dependencies").try(&.as_a?) || [] of YAML::Any
    deps.map do |dep|
      {name: dep["name"]?.try(&.as_s?) || "", version: dep["version"]?.try(&.to_s) || "", repository: dep["repository"]?.try(&.as_s?) || ""}
    end.reject(&.[:name].empty?)
  end

  # The declared dependencies not present in the chart's charts/ directory:
  # unpacked as charts/<name> or charts/<name>-<version> (a vendored subchart
  # often keeps the version in its directory name, as free5gc's mongodb-15.6.0
  # does), or packaged as charts/<name>-<version>.tgz.
  def self.missing_dependencies(chart_dir : String) : Array(ChartDependency)
    charts = File.join(chart_dir, "charts")
    entries = Dir.exists?(charts) ? Dir.children(charts) : [] of String
    chart_dependencies(chart_dir).reject do |dep|
      entries.any? { |entry| entry == dep[:name] || entry.matches?(/^#{Regex.escape(dep[:name])}-\d/) }
    end
  end

  # Fetches a chart's missing dependencies into its charts/ directory: adds the
  # HTTP repositories they come from under generated names (OCI and file://
  # dependencies need none), then `helm dependency build` when a lock file
  # pins them, `helm dependency update` otherwise.
  def self.build_dependencies(chart_dir : String) : CMDResult
    logger = Log.for("build_dependencies")
    chart_dependencies(chart_dir).map(&.[:repository]).uniq.each do |repo|
      next unless repo.starts_with?("http://") || repo.starts_with?("https://")
      helm_repo_add("cnti-dep-#{Digest::SHA256.hexdigest(repo)[0, 10]}", repo)
    end
    locked = File.exists?(File.join(chart_dir, "Chart.lock")) || File.exists?(File.join(chart_dir, "requirements.lock"))
    cmd = "#{Binary.get} dependency #{locked ? "build" : "update"} #{chart_dir}"
    NetRetry.with_retries("helm dependency #{locked ? "build" : "update"} #{chart_dir}", logger) do
      ShellCMD.raise_exc_on_error { ShellCMD.run(cmd, logger) }
    end
  end

  def self.create_chart(path : String) : CMDResult
    logger = Log.for("create_chart")

    cmd = "#{Binary.get} create #{path}"

    ShellCMD.raise_exc_on_error { ShellCMD.run(cmd, logger) }
  end

  # Package a chart
  def self.package_chart(chart_dir : String, destination : String, version : String? = nil) : CMDResult
    logger = Log.for("package_chart")

    cmd = "#{Binary.get} package #{chart_dir} -d #{destination}"
    cmd = "#{cmd} --version #{version}" if version && !version.empty?

    ShellCMD.raise_exc_on_error { ShellCMD.run(cmd, logger) }
  end

  # Push a packaged chart to an OCI repo
  def self.push_oci(
    tgz_path : String,
    oci_repo : String,
    plain_http : Bool = false,
    ca_file : String? = nil,
    cert_file : String? = nil,
    key_file : String? = nil
  ) : CMDResult
    logger = Log.for("push_oci")

    cmd = "#{Binary.get} push #{tgz_path} #{oci_repo}"
    cmd = "#{cmd} --plain-http"                         if plain_http
    cmd = "#{cmd} --ca-file '#{ca_file}'"               if ca_file  && !ca_file.empty?
    cmd = "#{cmd} --cert-file '#{cert_file}'"           if cert_file && !cert_file.empty?
    cmd = "#{cmd} --key-file '#{key_file}'"             if key_file  && !key_file.empty?

    ShellCMD.raise_exc_on_error { ShellCMD.run(cmd, logger) }
  end

  class ManifestGenerationError < Exception
    def initialize(stderr : String)
      super("✖ ERROR: generating manifest was not successfull.\nHelm stderr --> #{stderr}")
    end
  end
end
