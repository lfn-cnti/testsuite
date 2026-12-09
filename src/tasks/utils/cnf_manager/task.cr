require "totem"
require "colorize"
require "../../../modules/helm"
require "uuid"
require "./points.cr"

module CNFManager
  module Task
    @@logger : ::Log = Log.for("Task")

    FAILURE_CODE          = 1
    CRITICAL_FAILURE_CODE = 2

    def self.ensure_cnf_installed!
      cnf_installed = CNFManager.cnf_installed?
      @@logger.for("ensure_cnf_installed!").info { "Is CNF installed: #{cnf_installed}" }

      unless cnf_installed
        stdout_failure("You must install a CNF first.")
        exit FAILURE_CODE
      end
    end

    def self.task_runner(args, task : Sam::Task? = nil, check_cnf_installed = true,
                         &block : (Sam::Args, CNFInstall::Config::Config, CNFManager::TestCaseResult) -> (
                           String | Colorize::Object(String) | CNFManager::TestCaseResult?)
    )
      CNFManager::Points::Results.ensure_results_file!
      ensure_cnf_installed!() if check_cnf_installed

      # The test runs against the config given on the command line, else the
      # installed CNF's (cnf_install allows one at a time), else without a CNF.
      unless check_cnf_config(args)
        if config = CNFManager.cnf_config_list(false).first?
          args = Sam::Args.new(args.named, args.raw)
          args.named["cnf-config"] = config
        end
      end
      single_task_runner(args, task, &block)
    end

    # The namespaces whose pods and events are captured when a test fails:
    # its CNF's workloads' and its impacted resources'.
    def self.diagnostic_namespaces(args, config, result) : Array(String)
      namespaces = result.result_impacted_resources.compact_map(&.["namespace"]?)
      if args.named["cnf-config"]? && (result.status.failed? || result.status.error?)
        begin
          CNFManager.resource_refs(args, config, WORKLOAD_RESOURCE_KIND_NAMES) { |ref| namespaces << ref[:namespace] }
        rescue ex
          @@logger.for("diagnostic_namespaces").warn { "CNF namespaces not read: #{ex.message}" }
        end
      end
      namespaces.uniq
    end

    # TODO give example for calling
    def self.single_task_runner(args, task : Sam::Task? = nil, 
                                &block : (Sam::Args, CNFInstall::Config::Config, CNFManager::TestCaseResult) -> (
                                  String | Colorize::Object(String) | CNFManager::TestCaseResult?)
    )
      logger = @@logger.for("task_runner")
      logger.debug { "Run task with args #{args.inspect}" }

      # tests that run without a CNF have no cnf-config
      if args.named["cnf-config"]?
        config = CNFInstall::Config.parse_cnf_config_from_file(args.named["cnf-config"].as(String))
      else
        yaml_string = <<-YAML
          config_version: v2
          deployments:
            helm_dirs:
              - name: "no-cnf-dummy-deployment"
                helm_directory: ""
          YAML
        config = CNFInstall::Config.parse_cnf_config_from_yaml(yaml_string)
      end

      result = CNFManager::TestCaseResult.empty
      result.set_start_time()
      # Every entry logged while the test runs carries its name, so the run's
      # debug log can be cut per test (run_log.cr).
      Log.with_context do
        if task
          result.set_testcase(task.as(Sam::Task).name.as(String))
          Log.context.set(test: result.testcase)
          logger.for(result.testcase).info { "Starting test" }
          stdout_info("🎬 Testing: [#{result.testcase}]")
          # A stop (SIGTERM, SIGINT) records the test under way as an error.
          RunStop.current = result
        end

        begin
          yield args, config, result
        rescue ex : CNFManager::NoWorkloadResources
          # One clear verdict per test, not a failure about the test's subject.
          logger.warn { "#{result.testcase}: #{ex.message}" }
          result.na("#{result.testcase} not applicable: #{ex.message}")
        rescue ex : Kubescape::ScanError
          # The scanner did not deliver: say so with its reason, not a trace.
          logger.error { "#{result.testcase}: #{ex.message}" }
          result.error("Kubescape scan failed: #{ex.message}")
        rescue ex : Kyverno::AuditError
          # Kyverno did not deliver (its policies could not be downloaded, its
          # CLI printed no report): the test could not judge the CNF, so an
          # error with the reason, as for a Litmus fault (#2891).
          logger.error { "#{result.testcase}: #{ex.message}" }
          result.error("#{result.testcase} not run: #{ex.message}")
        rescue ex : LitmusManager::FaultInstallError
          # The fault to inject is not there (its template could not be fetched,
          # its experiment not applied): the test could not judge the CNF, and
          # nothing of the CNF was touched. An error, as the suite failed, with
          # the reason (#2832); a skip would cost the CNF the test (#2806).
          logger.error { "#{result.testcase}: #{ex.message}" }
          result.error("#{result.testcase} not run: #{ex.message}")
        rescue ex : LitmusManager::VerdictReadError
          logger.error { "#{result.testcase}: #{ex.message}" }
          result.error("#{result.testcase} not judged: #{ex.message}")
        rescue ex
          result.error("Unexpected error occurred")
          logger.error { ex.message }
          ex.backtrace.each do |x|
            logger.error { x }
          end
        ensure
          result.set_end_time()
          # A failure that brought no remediation of its own gets the one the
          # test documentation gives, so every failed item says what to do.
          if result.status.failed? && result.result_remediation.empty?
            if remedy = DocRemediation.for(result.testcase)
              result.append_remediation(remedy)
            end
          end
          # A failure or an error is captured while the cluster still shows it.
          FailureDiagnostics.capture(result, diagnostic_namespaces(args, config, result))
          # Recording the result is what drives the run's exit code: the summary
          # (recomputed on every upsert) derives it from the item outcomes.
          upsert_decorated_task(result)
          RunStop.current = nil
        end
      end

      # todo lax mode, never returns 1
      if args.raw.includes? "strict"
        if result.status == CNFManager::ResultStatus::Error || result.status == CNFManager::ResultStatus::Failed
          logger.fatal { "Strict mode exception. Stopping execution." }
          stdout_failure "Test Suite failed in strict mode. Stopping execution."
          if CNFManager::Points.failed_required_tasks.size > 0
            stdout_failure "Failed required tasks: #{CNFManager::Points.failed_required_tasks.inspect}"
          end
          # A strict stop ends the run on purpose: finalize the results file so it
          # carries a verdict, then exit with the code matching this item.
          CNFManager::Points.finalize_results!
          exit_code = result.status == CNFManager::ResultStatus::Error ? CRITICAL_FAILURE_CODE : FAILURE_CODE
          exit exit_code
        end
      end
    end
  end
end
