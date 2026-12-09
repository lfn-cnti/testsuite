require "../spec_helper"
require "colorize"
require "../../src/tasks/utils/utils.cr"
require "file_utils"
require "sam"

describe "Microservice" do
  before_all do
    Log.info { "Running testsuite setup" }
    result = ShellCmd.run_testsuite("setup")
    process_result = result[:status].success?
    Log.info(&.emit("Testsuite setup process result", process_result: process_result))
    process_result.should be_true
  end

  it "'shared_database' should be N/A when the CNF has no database", tags: ["shared_database1"]  do
    begin
      ShellCmd.cnf_install("--cnf-config sample-cnfs/sample_coredns/cnti-testsuite.yaml")
      result = ShellCmd.run_testsuite("shared_database")
      result[:status].success?.should be_true
      (/(N\/A).*(No database workload found in the CNF)/ =~ result[:output]).should_not be_nil
      verify_task_result("shared_database", "na")
    ensure
      result = ShellCmd.cnf_uninstall()
      result[:status].success?.should be_true
    end
  end

  it "'shared_database' should pass if no database is used by two microservices", tags: ["shared_database2"]  do
    begin
      ShellCmd.cnf_install("--cnf-config sample-cnfs/sample-statefulset-cnf/cnti-testsuite.yaml")
      result = ShellCmd.run_testsuite("shared_database")
      result[:status].success?.should be_true
      (/(PASSED).*(No shared database found)/ =~ result[:output]).should_not be_nil
      (/> StatefulSet\/test-mariadb in cnfspace \(MariaDB\/MySQL in container mariadb, port 3306\): services connected: Deployment\/test-wordpress in cnfspace/ =~ result[:output]).should_not be_nil
      verify_task_result("shared_database", "passed")
    ensure
      result = ShellCmd.cnf_uninstall()
      result[:status].success?.should be_true
    end
  end

  it "'shared_database' should pass if one service connects to a database but other non-service connections are made to the database", tags: ["shared_database3"]  do
    begin
      ShellCmd.cnf_install("--cnf-config sample-cnfs/sample-multi-db-connections-exempt/cnti-testsuite.yaml")
      result = ShellCmd.run_testsuite("shared_database")
      result[:status].success?.should be_true
      (/(PASSED).*(No shared database found)/ =~ result[:output]).should_not be_nil
      (/other clients: Deployment\/test-wordpress2 in cnfspace/ =~ result[:output]).should_not be_nil
      verify_task_result("shared_database", "passed")
    ensure
      result = ShellCmd.cnf_uninstall()
      result[:status].success?.should be_true
    end
  end

  it "'shared_database' should fail if two services on the cluster connect to the same database", tags: ["shared_database_flaky"]  do
    begin
      ShellCmd.cnf_install("--cnf-config sample-cnfs/ndn-multi-db-connections-fail/cnti-testsuite.yaml")
      result = ShellCmd.run_testsuite("shared_database")
      result[:status].exit_code.should eq(1)
      (/(FAILED).*(Found 1 database\(s\) shared by more than one service)/ =~ result[:output]).should_not be_nil
      (/impacted: StatefulSet\/test-mariadb in wordpress \(container mariadb\): MariaDB\/MySQL shared by 2 services: Deployment\/test-wordpress in wordpress, Deployment\/test-wordpress2 in wordpress/ =~ result[:output]).should_not be_nil
      verify_task_result("shared_database", "failed")
    ensure
      result = ShellCmd.cnf_uninstall()
      result[:status].success?.should be_true
      KubectlClient::Delete.resource("pvc", "data-test-mariadb-0", "wordpress")
    end
  end

  it "'shared_database' should be N/A when the shared database on the cluster is not part of the CNF", tags: ["shared_database4"]  do
    begin
      ShellCmd.cnf_install("--cnf-config sample-cnfs/sample_coredns")
      KubectlClient::Apply.namespace(DEFAULT_CNF_NAMESPACE)
      ShellCmd.run("kubectl label namespace #{DEFAULT_CNF_NAMESPACE} pod-security.kubernetes.io/enforce=privileged", "Label.namespace")
      Helm.install("multi-db", "sample-cnfs/ndn-multi-db-connections-fail/wordpress/", DEFAULT_CNF_NAMESPACE)
      KubectlClient::Wait.resource_wait_for_install(kind: "Deployment", resource_name: "multi-db-wordpress", wait_count: 180, namespace: DEFAULT_CNF_NAMESPACE)
      KubectlClient::Wait.resource_wait_for_install(kind: "Deployment", resource_name: "multi-db-wordpress2", wait_count: 180, namespace: DEFAULT_CNF_NAMESPACE)
      result = ShellCmd.run_testsuite("shared_database")
      result[:status].success?.should be_true
      (/(N\/A).*(No database workload found in the CNF)/ =~ result[:output]).should_not be_nil
      verify_task_result("shared_database", "na")
    ensure
      Helm.uninstall("multi-db", DEFAULT_CNF_NAMESPACE)
      KubectlClient::Delete.resource("pvc", "data-multi-db-mariadb-0")
      result = ShellCmd.cnf_uninstall()
      result[:status].success?.should be_true
    end
  end

  it "'single_process_type' should pass if the containers in the cnf have only one process type", tags: ["process_check"]  do
    begin
      ShellCmd.cnf_install("--cnf-config sample-cnfs/sample_coredns")
      result = ShellCmd.run_testsuite("single_process_type")
      result[:status].success?.should be_true
      (/(PASSED).*(Only one process type used)/ =~ result[:output]).should_not be_nil
      (/> [A-Za-z]+\/.* container .*: (process type |no application process)/ =~ result[:output]).should_not be_nil
      verify_task_result("single_process_type", "passed")
    ensure
      result = ShellCmd.cnf_uninstall()
      result[:status].success?.should be_true
    end
  end

  it "'single_process_type' should pass if a container uses a non-specialized init system supervising a single process type", tags: ["process_check"]  do
    begin
      ShellCmd.cnf_install("--cnf-config sample-cnfs/sample-nonspecialized-init")
      result = ShellCmd.run_testsuite("single_process_type")
      result[:status].success?.should be_true
      (/(PASSED).*(Only one process type used)/ =~ result[:output]).should_not be_nil
      (/uses non-specialized init system/ =~ result[:output]).should_not be_nil
      verify_task_result("single_process_type", "passed")
    ensure
      result = ShellCmd.cnf_uninstall()
      result[:status].success?.should be_true
    end
  end

  it "'single_process_type' should pass if a container runs one process type under s6-overlay, whose helpers are the init", tags: ["process_check"]  do
    begin
      ShellCmd.cnf_install("--cnf-config sample-cnfs/sample-s6-init")
      result = ShellCmd.run_testsuite("single_process_type")
      result[:status].success?.should be_true
      (/(PASSED).*(Only one process type used)/ =~ result[:output]).should_not be_nil
      (/> Deployment\/s6-nginx container web: process type nginx/ =~ result[:output]).should_not be_nil
      verify_task_result("single_process_type", "passed")
    ensure
      result = ShellCmd.cnf_uninstall()
      result[:status].success?.should be_true
    end
  end

  it "'single_process_type' should say why a container could not be inspected when it skips", tags: ["process_check"]  do
    begin
      ShellCmd.cnf_install("--cnf-config ./sample-cnfs/sample-not-started/cnti-testsuite.yaml --skip-wait-for-install")
      # The image pull has to have failed once, so the container's state says why.
      repeat_with_timeout(timeout: 120, errormsg: "the pod never reported its pull failure", delay: 3) do
        pods = KubectlClient::Get.pods_by_resource_labels(KubectlClient::Get.resource("deployment", "not-started", DEFAULT_CNF_NAMESPACE), DEFAULT_CNF_NAMESPACE)
        pods.any? { |pod| (pod.dig?("status", "containerStatuses").try(&.as_a?) || [] of JSON::Any).any? { |c| c.dig?("state", "waiting", "reason").try(&.as_s?).to_s =~ /ErrImagePull|ImagePullBackOff/ } }
      end
      result = ShellCmd.run_testsuite("single_process_type")
      (/SKIPPED.*Process types not checked: 1 container\(s\) could not be inspected: not started \((ErrImagePull|ImagePullBackOff)\)/ =~ result[:output]).should_not be_nil
      (/> Not inspected: Deployment\/not-started pod not-started-\S+ container app: not started \((ErrImagePull|ImagePullBackOff)\)/ =~ result[:output]).should_not be_nil
      verify_task_result("single_process_type", "skipped")
    ensure
      result = ShellCmd.cnf_uninstall()
    end
  end

  it "'single_process_type' should fail if the containers in the cnf have more than one process type", tags: ["process_check"]  do
    begin
      ShellCmd.cnf_install("--cnf-config sample-cnfs/k8s-multiple-processes")
      result = ShellCmd.run_testsuite("single_process_type")
      result[:status].exit_code.should eq(1)
      (/(FAILED).*(More than one process type used)/ =~ result[:output]).should_not be_nil
      (/impacted: [A-Za-z]+\/.* in .* \(container .+\): \d+ process types: /=~ result[:output]).should_not be_nil
      verify_task_result("single_process_type", "failed")
    ensure
      result = ShellCmd.cnf_uninstall()
      result[:status].success?.should be_true
    end
  end

  it "'single_process_type' should fail if the containers in the cnf have more than one process type and in a pod", tags: ["process_check"]  do
    begin
      ShellCmd.cnf_install("--cnf-config sample-cnfs/sample-multiple-processes")
      result = ShellCmd.run_testsuite("single_process_type")
      result[:status].exit_code.should eq(1)
      (/(FAILED).*(More than one process type used)/ =~ result[:output]).should_not be_nil
      (/impacted: [A-Za-z]+\/.* in .* \(container .+\): \d+ process types: /=~ result[:output]).should_not be_nil
      verify_task_result("single_process_type", "failed")
    ensure
      result = ShellCmd.cnf_uninstall()
      result[:status].success?.should be_true
    end
  end

  it "'reasonable_startup_time' should pass if the cnf has a reasonable startup time(helm_directory)", tags: ["reasonable_startup_time"]  do
    begin
      ShellCmd.cnf_install("--cnf-config sample-cnfs/sample_coredns")
      result = ShellCmd.run_testsuite("reasonable_startup_time")
      result[:status].success?.should be_true
      (/(PASSED).*(CNF had a reasonable startup time)/ =~ result[:output]).should_not be_nil
      (/> Deployment\/coredns-coredns in .*: slowest pod coredns-coredns-\S+ Ready [\d.]+ s after its containers started \(limit 30 s\)/ =~ result[:output]).should_not be_nil
      verify_task_result("reasonable_startup_time", "passed")
    ensure
      result = ShellCmd.cnf_uninstall()
      result[:status].success?.should be_true
    end
  end

  it "'reasonable_startup_time' should fail if the cnf doesn't has a reasonable startup time(helm_directory)", tags: ["reasonable_startup_time"] do
    ShellCmd.cnf_install("--cnf-config sample-cnfs/sample_envoy_slow_startup/cnti-testsuite.yaml")
    begin
      result = ShellCmd.run_testsuite("reasonable_startup_time")
      result[:status].exit_code.should eq(1)
      (/(FAILED).*(CNF had 1 workload\(s\) over the 30 s startup limit)/ =~ result[:output]).should_not be_nil
      (/impacted: Deployment\/envoy in .* \(pod envoy-\S+\): Ready [\d.]+ s after its containers started, over the 30 s limit/ =~ result[:output]).should_not be_nil
      verify_task_result("reasonable_startup_time", "failed")
    ensure
      result = ShellCmd.cnf_uninstall()
      result[:status].success?.should be_true
    end
  end

  it "'reasonable_startup_time' should take its limit from startup_time_max_seconds in the config", tags: ["reasonable_startup_time"] do
    ShellCmd.cnf_install("--cnf-config sample-cnfs/sample_envoy_slow_startup/cnti-testsuite-relaxed.yaml")
    begin
      result = ShellCmd.run_testsuite("reasonable_startup_time")
      (/(PASSED).*(CNF had a reasonable startup time)/ =~ result[:output]).should_not be_nil
      (/\(limit 120 s\)/ =~ result[:output]).should_not be_nil
      verify_task_result("reasonable_startup_time", "passed")
    ensure
      result = ShellCmd.cnf_uninstall()
    end
  end

  it "'reasonable_image_size' should pass if image is smaller than 5gb, when using a protected image", tags: ["reasonable_image_size"]  do
    # If github secrets are loaded correctly - use protected coredns
    # TODO: fix protected image repo
    #if ENV["PROTECTED_DOCKERHUB_USERNAME"]? && ENV["PROTECTED_DOCKERHUB_PASSWORD"]? && ENV["PROTECTED_DOCKERHUB_EMAIL"]? && ENV["PROTECTED_IMAGE_REPO"]? &&
    #   !ENV["PROTECTED_DOCKERHUB_USERNAME"].to_s.empty? && !ENV["PROTECTED_DOCKERHUB_PASSWORD"].to_s.empty? &&
    #   !ENV["PROTECTED_DOCKERHUB_EMAIL"].to_s.empty? && !ENV["PROTECTED_IMAGE_REPO"].to_s.empty?
    # cnf = "./sample-cnfs/sample_coredns_protected"
    #else
    cnf = "./sample-cnfs/sample-coredns-cnf"
    #end
    ShellCmd.cnf_install("--cnf-config #{cnf}")
    result = ShellCmd.run_testsuite("reasonable_image_size")
    result[:status].success?.should be_true
    (/Image size is good/ =~ result[:output]).should_not be_nil
    verify_task_result("reasonable_image_size", "passed")
  ensure
    result = ShellCmd.cnf_uninstall()
  end

  it "'reasonable_image_size' should fail if an image is larger than the configured limit", tags: ["reasonable_image_size"] do
    ShellCmd.cnf_install("--cnf-config ./sample-cnfs/ndn-reasonable-image-size --skip-wait-for-install")
    result = ShellCmd.run_testsuite("reasonable_image_size")
    result[:status].exit_code.should eq(1)
    (/Image size too large/ =~ result[:output]).should_not be_nil
    verify_task_result("reasonable_image_size", "failed")
  ensure
    result = ShellCmd.cnf_uninstall()
  end

  it "'reasonable_image_size' should report the measured size against the limit from cnti-testsuite.yaml", tags: ["reasonable_image_size"] do
    ShellCmd.cnf_install("--cnf-config ./sample-cnfs/sample-coredns-image-size-limit")
    result = ShellCmd.run_testsuite("reasonable_image_size")
    result[:status].exit_code.should eq(1)
    verify_task_result("reasonable_image_size", "failed")

    yaml = YAML.parse(File.read(CNFManager::Points::Results.latest))
    item = yaml["items"].as_a.find { |i| i["name"].as_s == "reasonable_image_size" }.not_nil!
    details = item["details"].as_a.map(&.as_s)
    details.any? { |d| d =~ /^image \S+ = \d+\.\d MB exceeds the 1 MB limit$/ }.should be_true
  ensure
    result = ShellCmd.cnf_uninstall()
  end

  it "'reasonable_image_size' should skip when no image can be measured", tags: ["reasonable_image_size"] do
    ShellCmd.cnf_install("--cnf-config ./sample-cnfs/sample-unpullable-image --skip-wait-for-install")
    result = ShellCmd.run_testsuite("reasonable_image_size")
    (/Could not measure the size of any container image/ =~ result[:output]).should_not be_nil
    verify_task_result("reasonable_image_size", "skipped")
  ensure
    result = ShellCmd.cnf_uninstall()
  end

  it "'specialized_init_system' should skip when the CNF's workloads have no pods", tags: ["specialized_init_system"] do
    # A Deployment scaled to zero: no container's PID 1 can be read, so there
    # is nothing to pass (#2898).
    ShellCmd.cnf_install("--cnf-config sample-cnfs/sample_pod_owner_no_pods/cnti-testsuite.yaml")
    result = ShellCmd.run_testsuite("specialized_init_system")
    (/Init systems not checked: no container of the CNF could be inspected/ =~ result[:output]).should_not be_nil
    verify_task_result("specialized_init_system", "skipped")
  ensure
    result = ShellCmd.cnf_uninstall()
  end

  it "'specialized_init_system' should fail if pods do not use specialized init systems", tags: ["specialized_init_system"] do
    ShellCmd.cnf_install("--cnf-config ./sample-cnfs/sample-coredns-cnf")
    result = ShellCmd.run_testsuite("specialized_init_system")
    (/Containers do not use specialized init systems/ =~ result[:output]).should_not be_nil

    latest_results = CNFManager::Points::Results.latest
    File.exists?(latest_results).should be_true
    yaml = YAML.parse(File.read(latest_results))
    item = yaml["items"].as_a.find { |i| i["name"].as_s == "specialized_init_system" }
    item.should_not be_nil
    item.not_nil!["status"].as_s.should eq("failed")
  ensure
    result = ShellCmd.cnf_uninstall()
  end

  it "'specialized_init_system' should pass if pods use specialized init systems", tags: ["specialized_init_system"] do
    ShellCmd.cnf_install("--cnf-config ./sample-cnfs/sample-init-systems")
    result = ShellCmd.run_testsuite("specialized_init_system")
    result[:status].success?.should be_true
    (/Containers use specialized init systems/ =~ result[:output]).should_not be_nil
    (/> Pod\/.* container .*: init '/ =~ result[:output]).should_not be_nil
    (/> Pod\/catatonit-sample container sleep: init '.*catatonit/ =~ result[:output]).should_not be_nil
  ensure
    result = ShellCmd.cnf_uninstall()
  end

  it "'system_init_not_used' should fail if a container runs systemd as its PID 1", tags: ["system_init_not_used"] do
    ShellCmd.cnf_install("--cnf-config ./sample-cnfs/sample-system-init-systemd")
    result = ShellCmd.run_testsuite("system_init_not_used")
    (/Containers run an operating-system init as their PID 1/ =~ result[:output]).should_not be_nil
    (/Pod\/system-init-systemd-.* \(container systemd\): PID 1 is the operating-system init '\/usr\/lib\/systemd\/systemd' \(started as '\/sbin\/init'\)/ =~ result[:output]).should_not be_nil
    verify_task_result("system_init_not_used", "failed")
  ensure
    result = ShellCmd.cnf_uninstall()
  end

  it "'system_init_not_used' should fail if a container runs BusyBox init as its PID 1", tags: ["system_init_not_used"] do
    ShellCmd.cnf_install("--cnf-config ./sample-cnfs/sample-system-init-busybox")
    result = ShellCmd.run_testsuite("system_init_not_used")
    (/Containers run an operating-system init as their PID 1/ =~ result[:output]).should_not be_nil
    (/\(container busybox-init\): PID 1 is the operating-system init '\/bin\/init'/ =~ result[:output]).should_not be_nil
    verify_task_result("system_init_not_used", "failed")
  ensure
    result = ShellCmd.cnf_uninstall()
  end

  it "'system_init_not_used' should pass if containers run the application or a container init as PID 1", tags: ["system_init_not_used"] do
    ShellCmd.cnf_install("--cnf-config ./sample-cnfs/sample-init-systems")
    result = ShellCmd.run_testsuite("system_init_not_used")
    result[:status].success?.should be_true
    (/No container runs an operating-system init as its PID 1/ =~ result[:output]).should_not be_nil
    # s6-overlay is started as /init, a script: PID 1 ends up as s6-svscan.
    (/> Pod\/nginx-s6-overlay-sample container nginx-dumb-init: PID 1 runs '.*s6-svscan'/ =~ result[:output]).should_not be_nil
    verify_task_result("system_init_not_used", "passed")
  ensure
    result = ShellCmd.cnf_uninstall()
  end

  it "'specialized_init_system' should include label-selected resources", tags: ["labels"] do
    begin
      ShellCmd.cnf_install("--cnf-config ./sample-cnfs/sample-operator/cnti-testsuite.yaml")
      result = ShellCmd.run_testsuite("specialized_init_system")
      result[:status].exit_code.should eq(1)

      latest_results = CNFManager::Points::Results.latest
      File.exists?(latest_results).should be_true
      yaml = YAML.parse(File.read(latest_results))
      item = yaml["items"].as_a.find { |i| i["name"].as_s == "specialized_init_system" }
      item.should_not be_nil
      item.not_nil!["status"].as_s.should eq("failed")

      impacted = item.not_nil!["impacted_resources"].as_a
      (impacted.any? { |r| r["kind"].as_s == "Pod" && (/demo-labeled-[a-z0-9-]+/ =~ r["name"].as_s) && r["container"].as_s == "app" && (/as init process/ =~ r["reason"].as_s) }).should be_true
      (impacted.any? { |r| r["kind"].as_s == "Pod" && (/demo-owned-[a-z0-9-]+/ =~ r["name"].as_s) && r["container"].as_s == "app" && (/as init process/ =~ r["reason"].as_s) }).should be_true

      (/(FAILED).*(Containers do not use specialized init systems)/ =~ result[:output]).should_not be_nil
    ensure
      result = ShellCmd.cnf_uninstall()
    end
  end

  it "'service_discovery' should pass if any containers in the cnf are exposed as a service", tags: ["service_discovery"]  do
    begin
      ShellCmd.cnf_install("--cnf-config sample-cnfs/sample_coredns")
      result = ShellCmd.run_testsuite("service_discovery")
      result[:status].success?.should be_true
      (/(PASSED).*(Every workload resource of the CNF is exposed by a Service)/ =~ result[:output]).should_not be_nil
      (/> Deployment\/coredns-coredns in .*: exposed by Service coredns-coredns/ =~ result[:output]).should_not be_nil
      verify_task_result("service_discovery", "passed")
    ensure
      result = ShellCmd.cnf_uninstall()
      result[:status].success?.should be_true
    end
  end

  it "'service_discovery' should fail if no containers in the cnf are exposed as a service", tags: ["service_discovery"]  do
    begin
      ShellCmd.cnf_install("--cnf-config ./sample-cnfs/sample-ndn-privileged")
      result = ShellCmd.run_testsuite("service_discovery")
      result[:status].exit_code.should eq(1)
      (/(FAILED).*(workload resource\(s\) of the CNF are not exposed by a Service)/ =~ result[:output]).should_not be_nil
      (/impacted: .* in .*: no Service of the CNF selects its pods/ =~ result[:output]).should_not be_nil
      verify_task_result("service_discovery", "failed")
    ensure
      result = ShellCmd.cnf_uninstall()
      result[:status].success?.should be_true
    end
  end

  it "'service_discovery' should name the workload a Service does not reach, even when another is exposed", tags: ["service_discovery"] do
    begin
      # k8s-non-helm: a Deployment behind a Service, and a bare Pod nothing selects.
      ShellCmd.cnf_install("--cnf-config ./sample-cnfs/k8s-non-helm --skip-wait-for-install")
      result = ShellCmd.run_testsuite("service_discovery")
      result[:status].exit_code.should eq(1)
      (/(FAILED).*(1 workload resource\(s\) of the CNF are not exposed by a Service)/ =~ result[:output]).should_not be_nil
      (/> Deployment\/nginx-webapp in cnfspace: exposed by Service nginx-webapp/ =~ result[:output]).should_not be_nil
      (/impacted: Pod\/sidecar-container-demo in cnfspace: no Service of the CNF selects its pods/ =~ result[:output]).should_not be_nil
      verify_task_result("service_discovery", "failed")
    ensure
      result = ShellCmd.cnf_uninstall()
    end
  end

  it "'sig_term_handled' should pass if SIGTERM are handeled by child processes", tags: ["sig_term"]  do
    begin
      #todo 1. Watch for signals for the containers pid one process, and the tree of all child processes ity manages
      #todo 2. Kill PID one / Uninstall the CNF
      #todo 3. Collect all signals sent, if SIGKILL is captured, application fails test because it doesn't exit child processes cleanly
      #todo 3. Collect all signals sent, if SIGTERM is captured, application pass test because it  exits child processes cleanly
      #todo 4. Make sure that threads are not counted as new processes.  A thread does not get a signal (sigterm or sigkill)
      ShellCmd.cnf_install("--cnf-config ./sample-cnfs/sample_good_signal_handling/")
      result = ShellCmd.run_testsuite("sig_term_handled")
      result[:status].success?.should be_true
      (/(PASSED).*(Sig Term handled)/ =~ result[:output]).should_not be_nil
      (/> Checked .*: PID 1 \d+.*judged pid\(s\) \d+.*: \d+ stopped with SIGTERM/ =~ result[:output]).should_not be_nil
      verify_task_result("sig_term_handled", "passed")
    ensure
      result = ShellCmd.cnf_uninstall()
      result[:status].success?.should be_true
    end
  end

  it "'sig_term_handled' should fail if SIGTERM isn't handled by child processes", tags: ["sig_term"]  do
    begin
      #todo 1. Watch for signals for the containers pid one process, and the tree of all child processes it manages
      #todo 2. Kill PID one / Uninstall the CNF
      #todo 3. Collect all signals sent, if SIGKILL is captured, application fails test because it doesn't exit child processes cleanly
      #todo 3. Collect all signals sent, if SIGTERM is captured, application pass test because it  exits child processes cleanly
      #todo 4. Make sure that threads are not counted as new processes.  A thread does not get a signal (sigterm or sigkill)
      ShellCmd.cnf_install("--cnf-config ./sample-cnfs/sample_bad_signal_handling/")
      result = ShellCmd.run_testsuite("sig_term_handled")
      result[:status].exit_code.should eq(1)
      (/(FAILED).*(Sig Term not handled)/ =~ result[:output]).should_not be_nil
      verify_task_result("sig_term_handled", "failed")
    ensure
      result = ShellCmd.cnf_uninstall()
      result[:status].success?.should be_true
    end
  end

  it "'sig_term_handled' should fail if PID 1 ignores SIGTERM and keeps running", tags: ["sig_term"] do
    begin
      ShellCmd.cnf_install("--cnf-config ./sample-cnfs/sample-sigterm-ignored/")
      result = ShellCmd.run_testsuite("sig_term_handled")
      result[:status].exit_code.should eq(1)
      (/(FAILED).*(Sig Term not handled)/ =~ result[:output]).should_not be_nil
      # PID 1 ignored the stop signal, so the runtime killed the container at the end of the grace period.
      result[:output].should contain("killed instead of stopped")
      result[:output].should contain("was killed (exit code 137)")
      verify_task_result("sig_term_handled", "failed")
    ensure
      result = ShellCmd.cnf_uninstall()
      result[:status].success?.should be_true
    end
  end

  it "'sig_term_handled' should report every container that fails, not just the first", tags: ["sig_term"] do
    begin
      ShellCmd.cnf_install("--cnf-config ./sample-cnfs/sample-sigterm-ignored-twice/")
      result = ShellCmd.run_testsuite("sig_term_handled")
      result[:status].exit_code.should eq(1)
      (/(FAILED).*(Sig Term not handled)/ =~ result[:output]).should_not be_nil
      (/impacted: .*\(container first\)/ =~ result[:output]).should_not be_nil
      (/impacted: .*\(container second\)/ =~ result[:output]).should_not be_nil
      verify_task_result("sig_term_handled", "failed")
    ensure
      result = ShellCmd.cnf_uninstall()
      result[:status].success?.should be_true
    end
  end

  it "'sig_term_handled' should pass a container that a shell keeps alive with a sleep, judging PID 1 and not the keep-alive", tags: ["sig_term"] do
    begin
      ShellCmd.cnf_install("--cnf-config ./sample-cnfs/sample-sigterm-keepalive/")
      result = ShellCmd.run_testsuite("sig_term_handled")
      result[:status].success?.should be_true
      (/(PASSED).*(Sig Term handled)/ =~ result[:output]).should_not be_nil
      # The sleep is named as the keep-alive and not judged; PID 1, the shell, stops on SIGTERM.
      (/> Checked .*box: PID 1 (\d+) \(supervisor\), judged pid\(s\) \1, keep-alive pid\(s\) not judged \d+ \(sleep\), stop signal SIGTERM, grace 30s: \1 stopped with SIGTERM; container stopped in [\d.]+ s/ =~ result[:output]).should_not be_nil
      verify_task_result("sig_term_handled", "passed")
    ensure
      result = ShellCmd.cnf_uninstall()
      result[:status].success?.should be_true
    end
  end

  it "'sig_term_handled' should stop the container with its own stop signal, as the kubelet does", tags: ["sig_term"] do
    begin
      ShellCmd.cnf_install("--cnf-config ./sample-cnfs/sample-sigterm-stopsignal/")
      result = ShellCmd.run_testsuite("sig_term_handled")
      result[:status].success?.should be_true
      (/(PASSED).*(Sig Term handled)/ =~ result[:output]).should_not be_nil
      # PID 1 ignores SIGTERM and exits on SIGQUIT, the image's STOPSIGNAL.
      (/> Checked .*app: PID 1 \d+.*stop signal SIGQUIT, grace 10s: \d+ stopped with SIGQUIT; container stopped in [\d.]+ s/ =~ result[:output]).should_not be_nil
      verify_task_result("sig_term_handled", "passed")
    ensure
      result = ShellCmd.cnf_uninstall()
      result[:status].success?.should be_true
    end
  end

  it "'sig_term_handled' should pass a child that ends on SIGTERM's default action", tags: ["sig_term"] do
    begin
      ShellCmd.cnf_install("--cnf-config ./sample-cnfs/sample-sigterm-default-action/")
      result = ShellCmd.run_testsuite("sig_term_handled")
      result[:status].success?.should be_true
      (/(PASSED).*(Sig Term handled)/ =~ result[:output]).should_not be_nil
      # The child has no SIGTERM handler: it was stopped by the signal's default action, not killed.
      result[:output].should contain("stopped by SIGTERM (no handler: its default action)")
      result[:output].should_not contain("killed instead of stopped")
      verify_task_result("sig_term_handled", "passed")
    ensure
      result = ShellCmd.cnf_uninstall()
      result[:status].success?.should be_true
    end
  end

  it "'sig_term_handled' should fail a container whose PID 1 stops its child but not itself", tags: ["sig_term"] do
    begin
      ShellCmd.cnf_install("--cnf-config ./sample-cnfs/sample-sigterm-pid1-hangs/")
      result = ShellCmd.run_testsuite("sig_term_handled")
      result[:status].exit_code.should eq(1)
      (/(FAILED).*(Sig Term not handled)/ =~ result[:output]).should_not be_nil
      # The child stopped on the forwarded SIGTERM; PID 1 hung until the runtime killed it.
      result[:output].should_not contain("killed instead of stopped")
      result[:output].should contain("was killed (exit code 137)")
      verify_task_result("sig_term_handled", "failed")
    ensure
      result = ShellCmd.cnf_uninstall()
      result[:status].success?.should be_true
    end
  end

  it "'sig_term_handled' should pass a service under s6-overlay, whose own processes are the init", tags: ["sig_term"]  do
    begin
      ShellCmd.cnf_install("--cnf-config sample-cnfs/sample-s6-init")
      result = ShellCmd.run_testsuite("sig_term_handled")
      result[:status].success?.should be_true
      (/(PASSED).*(Sig Term handled)/ =~ result[:output]).should_not be_nil
      # nginx is judged; s6-supervise and the other s6-* helpers, which s6 ends
      # itself at the end of its shutdown, are not.
      (/s6-nginx.*\(supervisor\), judged pid\(s\) .*, init's own pid\(s\) not judged/ =~ result[:output]).should_not be_nil
      verify_task_result("sig_term_handled", "passed")
    ensure
      result = ShellCmd.cnf_uninstall()
      result[:status].success?.should be_true
    end
  end

  it "'sig_term_handled' should pass if SIGTERM is passed through to child processes by a supervisor (tini)", tags: ["sig_term"]  do
    begin
      #todo 1. Watch for signals for the containers pid one process, and the tree of all child processes ity manages
      #todo 2. Kill PID one / Uninstall the CNF
      #todo 3. Collect all signals sent, if SIGKILL is captured, application fails test because it doesn't exit child processes cleanly
      #todo 3. Collect all signals sent, if SIGTERM is captured, application pass test because it  exits child processes cleanly
      #todo 4. Make sure that threads are not counted as new processes.  A thread does not get a signal (sigterm or sigkill)
      ShellCmd.cnf_install("--cnf-config ./sample-cnfs/sample_good_signal_handling_tini/")

      # Workaround to wait using kubectl because Jenkins pod takes a LONG time to start.
      result = ShellCmd.run("kubectl wait --for=condition=ready=True pod/jenkins-0 -n cnfspace --timeout=500s", force_output: true)

      result = ShellCmd.run_testsuite("sig_term_handled")
      result[:status].success?.should be_true
      (/(PASSED).*(Sig Term handled)/ =~ result[:output]).should_not be_nil
      verify_task_result("sig_term_handled", "passed")
    ensure
      result = ShellCmd.cnf_uninstall()
      result[:status].success?.should be_true
    end
  end

  it "'zombie_handled' should pass if a zombie is succesfully reaped by PID 1", tags: ["zombie"]  do
    begin

      ShellCmd.cnf_install("--cnf-config ./sample-cnfs/sample_good_zombie_handling/")
      result = ShellCmd.run_testsuite("zombie_handled")
      result[:status].success?.should be_true
      (/(PASSED).*(Zombie handled)/ =~ result[:output]).should_not be_nil
      (/> Zombie probe started in \d+ container\(s\)/ =~ result[:output]).should_not be_nil
      verify_task_result("zombie_handled", "passed")
    ensure
      result = ShellCmd.cnf_uninstall()
      result[:status].success?.should be_true
    end
  end

  it "'zombie_handled' should failed if a zombie is not succesfully reaped by PID 1", tags: ["zombie"]  do
    begin

      ShellCmd.cnf_install("--cnf-config ./sample-cnfs/sample-bad-zombie/")
      result = ShellCmd.run_testsuite("zombie_handled")
      result[:status].exit_code.should eq(1)
      (/(FAILED).*(Zombie not handled)/ =~ result[:output]).should_not be_nil
      (/impacted: Pod\/.* in .* \(container .+\): process .* \(pid \d+, parent \d+\) is a zombie/ =~ result[:output]).should_not be_nil
      verify_task_result("zombie_handled", "failed")
    ensure
      result = ShellCmd.cnf_uninstall()
      result[:status].success?.should be_true
    end
  end

  it "'zombie_handled' still probes a CNF whose PID 1 sig_term_handled has just terminated", tags: ["zombie"] do
    begin
      ShellCmd.cnf_install("--cnf-config ./sample-cnfs/sample-bad-zombie/")
      # The two tests back to back, as a suite runs them: the second must find
      # the restarted container and judge it, never pass with nothing probed.
      result = ShellCmd.run_testsuite("sig_term_handled zombie_handled")
      (/(FAILED).*(Zombie not handled)/ =~ result[:output]).should_not be_nil
      (/> Zombie probe started in 0 container/ =~ result[:output]).should be_nil
      verify_task_result("zombie_handled", "failed")
    ensure
      result = ShellCmd.cnf_uninstall()
    end
  end

  it "'zombie_handled' should fail for a read-only root filesystem whose PID 1 does not reap", tags: ["zombie"] do
    begin
      ShellCmd.cnf_install("--cnf-config ./sample-cnfs/sample-zombie-readonly-rootfs/")
      result = ShellCmd.run_testsuite("zombie_handled")
      result[:status].exit_code.should eq(1)
      (/(FAILED).*(Zombie not handled)/ =~ result[:output]).should_not be_nil
      (/impacted: Pod\/.* in .* \(container .+\): process .* \(pid \d+, parent \d+\) is a zombie/ =~ result[:output]).should_not be_nil
      verify_task_result("zombie_handled", "failed")
    ensure
      result = ShellCmd.cnf_uninstall()
      result[:status].success?.should be_true
    end
  end

  after_all do
    result = ShellCmd.run_testsuite("uninstall_all")
  end
end

