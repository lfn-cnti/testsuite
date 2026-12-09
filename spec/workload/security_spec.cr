require "../spec_helper"
require "colorize"
require "../../src/tasks/utils/utils.cr"

describe "Security" do

  it "'privileged_containers' should pass with a non-privileged cnf", tags: ["privileges"]  do
    begin
      ShellCmd.cnf_install("--cnf-config sample-cnfs/sample-statefulset-cnf/cnti-testsuite.yaml")
      result = ShellCmd.run_testsuite("privileged_containers")
      result[:status].success?.should be_true
      (/No privileged containers/ =~ result[:output]).should_not be_nil
    ensure
      result = ShellCmd.cnf_uninstall()
      Log.debug { result[:output] }
    end
  end
  it "'privileged_containers' should fail on a non-whitelisted, privileged cnf", tags: ["privileges"] do
    begin
      ShellCmd.cnf_install("--cnf-config ./sample-cnfs/sample_privileged_cnf/cnti-testsuite.yaml --skip-wait-for-install")
      result = ShellCmd.run_testsuite("privileged_containers")
      result[:status].exit_code.should eq(1)
      (/Found.*privileged containers.*/ =~ result[:output]).should_not be_nil
      (/impacted: .*\(container privileged-coredns\): privileged container/ =~ result[:output]).should_not be_nil
    ensure
      result = ShellCmd.cnf_uninstall()
    end
  end

  it "'privileged_containers' should fail on a privileged init container", tags: ["privileges"] do
    begin
      # Only the initContainer is privileged; the check must see it (#2486).
      ShellCmd.cnf_install("--cnf-config ./sample-cnfs/sample-privileged-initcontainer/cnti-testsuite.yaml")
      result = ShellCmd.run_testsuite("privileged_containers")
      result[:status].exit_code.should eq(1)
      (/Found 1 privileged containers/ =~ result[:output]).should_not be_nil
      (/impacted: .*\(container privileged-setup\): privileged init container/ =~ result[:output]).should_not be_nil
      verify_task_result("privileged_containers", "failed")
      # The failure is captured while the CNF is still installed (#2807).
      results_file = File.realpath(CNFManager::Points::Results.latest)
      item = YAML.parse(File.read(results_file))["items"].as_a.find! { |i| i["name"] == "privileged_containers" }
      diagnostics = JSON.parse(File.read(File.join(File.dirname(results_file), item["diagnostics"].as_s)))
      diagnostics["status"].should eq("failed")
      diagnostics["impacted_objects"].as_a.map { |o| o["kind"].as_s }.should contain("Deployment")
      diagnostics["impacted_objects"].to_json.should_not contain("managedFields")
      diagnostics["logs"].as_h.keys.any?(&.ends_with?("/app")).should be_true
      diagnostics["logs"].as_h.keys.any?(&.ends_with?("/privileged-setup")).should be_true
    ensure
      result = ShellCmd.cnf_uninstall()
      result[:status].success?.should be_true
    end
  end

  it "'privileged_containers' should pass on a whitelisted, privileged cnf", tags: ["privileges"] do
    begin
      ShellCmd.cnf_install("--cnf-config ./sample-cnfs/sample_whitelisted_privileged_cnf/cnti-testsuite.yaml --skip-wait-for-install")
      result = ShellCmd.run_testsuite("privileged_containers")
      result[:status].success?.should be_true
      (/No privileged containers/ =~ result[:output]).should_not be_nil
    ensure
      result = ShellCmd.cnf_uninstall()
    end
  end

  it "'privilege_escalation' should fail on a cnf that has escalated privileges", tags: ["privileges"] do
    begin
      ShellCmd.cnf_install("--cnf-config ./sample-cnfs/sample-privilege-escalation/cnti-testsuite.yaml")
      result = ShellCmd.run_testsuite("privilege_escalation")
      result[:status].exit_code.should eq(1)
      (/(PASSED).*(No containers that allow privilege escalation were found)/ =~ result[:output]).should be_nil
    ensure
      result = ShellCmd.cnf_uninstall()
    end
  end

  it "'privilege_escalation' should pass on a cnf that does not have escalated privileges", tags: ["privileges"] do
    begin
      ShellCmd.cnf_install("--cnf-config ./sample-cnfs/sample-nonroot-containers/cnti-testsuite.yaml")
      result = ShellCmd.run_testsuite("privilege_escalation")
      result[:status].success?.should be_true
      (/(PASSED).*(No containers that allow privilege escalation were found)/ =~ result[:output]).should_not be_nil
    ensure
      result = ShellCmd.cnf_uninstall()
    end
  end

  it "'symlink_file_system' should pass on a cnf that does not allow a symlink attack", tags: ["capabilities"] do
    begin
      ShellCmd.cnf_install("--cnf-config ./sample-cnfs/sample-privilege-escalation/cnti-testsuite.yaml")
      result = ShellCmd.run_testsuite("symlink_file_system")
      result[:status].success?.should be_true
      (/(PASSED).*(No containers allow a symlink attack)/ =~ result[:output]).should_not be_nil
    ensure
      result = ShellCmd.cnf_uninstall()
    end
  end

  it "'insecure_capabilities' should pass on a cnf that does not have containers with insecure capabilities", tags: ["capabilities"] do
    begin
      ShellCmd.cnf_install("--cnf-config ./sample-cnfs/sample-coredns-cnf/cnti-testsuite.yaml")
      result = ShellCmd.run_testsuite("insecure_capabilities")
      result[:status].success?.should be_true
      (/(PASSED).*(Containers with insecure capabilities were not found)/ =~ result[:output]).should_not be_nil
    ensure
      result = ShellCmd.cnf_uninstall()
    end
  end

  it "'insecure_capabilities' should fail on a cnf that has containers with insecure capabilities", tags: ["security"] do
    begin
      ShellCmd.cnf_install("--cnf-config ./sample-cnfs/sample-insecure-capabilities/cnti-testsuite.yaml")
      result = ShellCmd.run_testsuite("insecure_capabilities")
      result[:status].exit_code.should eq(1)
      (/(PASSED).*(Containers with insecure capabilities were not found)/ =~ result[:output]).should be_nil
    ensure
      result = ShellCmd.cnf_uninstall()
    end
  end

  it "'linux_hardening' should fail on a cnf that does not make use of security services", tags: ["capabilities"] do
    begin
      ShellCmd.cnf_install("--cnf-config ./sample-cnfs/sample-coredns-cnf")
      result = ShellCmd.run_testsuite("linux_hardening")
      result[:status].exit_code.should eq(1)
      (/(PASSED).*(Security services are being used to harden applications)/ =~ result[:output]).should be_nil
    ensure
      result = ShellCmd.cnf_uninstall()
    end
  end

  it "'application_credentials' should fail on a cnf that allows applications credentials in configuration files", tags: ["security"] do
    begin
      ShellCmd.cnf_install("--cnf-config ./sample-cnfs/sample-appliciation-credentials/cnti-testsuite.yaml")
      result = ShellCmd.run_testsuite("application_credentials")
      result[:status].exit_code.should eq(1)
      (/(FAILED).*(Found applications credentials in configuration files)/ =~ result[:output]).should_not be_nil
      (/environment variable aws_access_key_id holds a value/ =~ result[:output]).should_not be_nil
      # the value may be in the debug log of the manifests, never in the result
      (/impacted:.*ZivooGoob7pee2o/ =~ result[:output]).should be_nil
    ensure
      result = ShellCmd.cnf_uninstall()
    end
  end

  it "'host_network' should pass on a cnf that does not have a host network attached to pod", tags: ["security"] do
    begin
      ShellCmd.cnf_install("--cnf-config ./sample-cnfs/sample-privilege-escalation/cnti-testsuite.yaml")
      result = ShellCmd.run_testsuite("host_network")
      result[:status].success?.should be_true
      (/(PASSED).*(No host network attached to pod)/ =~ result[:output]).should_not be_nil
    ensure
      result = ShellCmd.cnf_uninstall()
    end
  end

  it "'service_account_mapping' should fail on a cnf that automatically maps the service account", tags: ["security"] do
    begin
      ShellCmd.cnf_install("--cnf-config ./sample-cnfs/sample-service-accounts/cnti-testsuite.yaml")
      result = ShellCmd.run_testsuite("service_account_mapping")
      result[:status].exit_code.should eq(1)
      (/(FAILED).*(Service accounts automatically mapped)/ =~ result[:output]).should_not be_nil
    ensure
      result = ShellCmd.cnf_uninstall()
    end
  end

  it "'dedicated_service_account' should pass when the workload runs as its own service account", tags: ["dedicated_service_account"] do
    begin
      ShellCmd.cnf_install("--cnf-config sample-cnfs/sample_dedicated_service_account/cnti-testsuite.yaml")
      result = ShellCmd.run_testsuite("dedicated_service_account")
      result[:status].success?.should be_true
      (/(PASSED).*(All 1 workload\(s\) run as a service account other than default)/ =~ result[:output]).should_not be_nil
      (/Deployment\/dedicated-sa-app in .*: service account dedicated-sa-app/ =~ result[:output]).should_not be_nil
      verify_task_result("dedicated_service_account", "passed")
    ensure
      result = ShellCmd.cnf_uninstall
      result[:status].success?.should be_true
    end
  end

  it "'dedicated_service_account' should fail when the pod template sets no service account", tags: ["dedicated_service_account"] do
    begin
      ShellCmd.cnf_install("--cnf-config sample-cnfs/sample_dedicated_service_account_unset/cnti-testsuite.yaml")
      result = ShellCmd.run_testsuite("dedicated_service_account")
      result[:status].exit_code.should eq(1)
      (/impacted: Deployment\/unset-sa-app in .*: sets no serviceAccountName, so its pods run as the namespace's default service account/ =~ result[:output]).should_not be_nil
      verify_task_result("dedicated_service_account", "failed")
    ensure
      result = ShellCmd.cnf_uninstall
      result[:status].success?.should be_true
    end
  end

  it "'dedicated_service_account' should fail when the pod template names the default service account", tags: ["dedicated_service_account"] do
    begin
      ShellCmd.cnf_install("--cnf-config sample-cnfs/sample_dedicated_service_account_default/cnti-testsuite.yaml")
      result = ShellCmd.run_testsuite("dedicated_service_account")
      result[:status].exit_code.should eq(1)
      (/impacted: Deployment\/default-sa-app in .*: runs as the namespace's default service account/ =~ result[:output]).should_not be_nil
      verify_task_result("dedicated_service_account", "failed")
    ensure
      result = ShellCmd.cnf_uninstall
      result[:status].success?.should be_true
    end
  end

  it "'pod_security_baseline' should pass when the CNF's pods meet the baseline level", tags: ["pod_security_baseline"] do
    begin
      ShellCmd.cnf_install("--cnf-config sample-cnfs/sample_pod_security_baseline/cnti-testsuite.yaml")
      result = ShellCmd.run_testsuite("pod_security_baseline")
      result[:status].success?.should be_true
      (/(PASSED).*(All 1 pod variant\(s\) of the CNF meet Pod Security "baseline")/ =~ result[:output]).should_not be_nil
      (/Judged at Pod Security "baseline:latest" of Kubernetes v/ =~ result[:output]).should_not be_nil
      verify_task_result("pod_security_baseline", "passed")
    ensure
      result = ShellCmd.cnf_uninstall
      result[:status].success?.should be_true
    end
  end

  it "'pod_security_baseline' should fail and name each pod and control that violates baseline", tags: ["pod_security_baseline"] do
    begin
      ShellCmd.cnf_install("--cnf-config sample-cnfs/sample_pod_security_baseline_fail/cnti-testsuite.yaml")
      result = ShellCmd.run_testsuite("pod_security_baseline")
      result[:status].exit_code.should eq(1)
      (/(FAILED).*(Found 2 of 2 pod variant\(s\) of the CNF violating Pod Security "baseline")/ =~ result[:output]).should_not be_nil
      (/impacted: Deployment\/pss-caps in pss-baseline-fail \(pod pss-caps-[^)]+\): .*non-default capabilities \(container "app" must not include "NET_ADMIN"/ =~ result[:output]).should_not be_nil
      (/impacted: Deployment\/pss-apparmor in pss-baseline-fail \(pod pss-apparmor-[^)]+\): .*forbidden AppArmor profiles/ =~ result[:output]).should_not be_nil
      verify_task_result("pod_security_baseline", "failed")
    ensure
      result = ShellCmd.cnf_uninstall
      result[:status].success?.should be_true
    end
  end

  it "'cpu_limits' should pass on a cnf that has containers with cpu limits set", tags: ["security"] do
    begin
      ShellCmd.cnf_install("--cnf-config ./sample-cnfs/sample-coredns-cnf")
      result = ShellCmd.run_testsuite("cpu_limits")
      result[:status].success?.should be_true
      (/(PASSED).*(Containers have CPU limits set)/ =~ result[:output]).should_not be_nil
    ensure
      result = ShellCmd.cnf_uninstall()
    end
  end

  it "'cpu_limits' should include label-selected resources", tags: ["labels"] do
    begin
      ShellCmd.cnf_install("--cnf-config ./sample-cnfs/sample-operator/cnti-testsuite.yaml")
      result = ShellCmd.run_testsuite("cpu_limits")
      result[:status].exit_code.should eq(1)
      # Kubescape findings name the field and the container (#2508). The
      # operator creates these Deployments, so on a miss show what was reported.
      ["demo-labeled", "demo-owned"].each do |name|
        expected = /impacted: Deployment\/#{name} in cnti-default \(container .+\): spec\.template\.spec\.containers\[\d+\]\.resources\.limits\.cpu is not set/
        unless expected =~ result[:output]
          fail "no per-field finding for Deployment/#{name}; impacted lines were:\n#{result[:output].lines.select(&.includes?("impacted:")).join}"
        end
      end
      (/remediation: Set the CPU limits or use exception mechanism to avoid unnecessary notifications\./ =~ result[:output]).should_not be_nil
    ensure
      result = ShellCmd.cnf_uninstall()
    end
  end

  it "'cpu_limits' should include resources owned by the CNF's custom resources, found without labels once the operator has created them", tags: ["labels"] do
    begin
      install = ShellCmd.cnf_install("--cnf-config ./sample-cnfs/sample-operator-owned/cnti-testsuite.yaml")
      (/Added 1 resources via ownerReferences to composite manifest/ =~ install[:output]).should_not be_nil
      result = ShellCmd.run_testsuite("cpu_limits")
      result[:status].exit_code.should eq(1)
      expected = /impacted: Deployment\/demo-owned in cnti-default \(container .+\): spec\.template\.spec\.containers\[\d+\]\.resources\.limits\.cpu is not set/
      unless expected =~ result[:output]
        fail "no finding for the owned Deployment/demo-owned; impacted lines were:\n#{result[:output].lines.select(&.includes?("impacted:")).join}"
      end
    ensure
      result = ShellCmd.cnf_uninstall()
    end
  end

  it "does not record a Job an operator creates for its custom resource and deletes when it is done; the tests judge the workloads that stay", tags: ["labels"] do
    begin
      install = ShellCmd.cnf_install("--cnf-config ./sample-cnfs/sample-operator-init-job/cnti-testsuite.yaml", cmd_prefix: "CNTI_TESTSUITE_LOG_LEVEL=info")
      # The owned Deployment is recorded, the owned init Job is not (#2808).
      (/Added 1 resources via ownerReferences to composite manifest/ =~ install[:output]).should_not be_nil
      (/Job\/demo-owned-init in cnti-default, owned by a custom resource of the CNF/ =~ install[:output]).should be_nil
      # The operator has deleted the Job by now, or will; either way nothing reads it.
      result = ShellCmd.run_testsuite("privileged_containers")
      (/Unexpected error occurred/ =~ result[:output]).should be_nil
      (/jobs\.batch "demo-owned-init" not found/ =~ result[:output]).should be_nil
      result[:status].exit_code.should eq(0)
      (/(PASSED).*(No privileged containers)/ =~ result[:output]).should_not be_nil
    ensure
      result = ShellCmd.cnf_uninstall()
    end
  end

  it "'memory_limits' should pass on a cnf that has containers with memory limits set", tags: ["security"] do
    begin
      ShellCmd.cnf_install("--cnf-config ./sample-cnfs/sample-coredns-cnf")
      result = ShellCmd.run_testsuite("memory_limits")
      result[:status].success?.should be_true
      (/(PASSED).*(Containers have memory limits set)/ =~ result[:output]).should_not be_nil
    ensure
      result = ShellCmd.cnf_uninstall()
    end
  end

  it "'seccomp_profile' should fail on a cnf whose containers set no seccomp profile", tags: ["security"] do
    begin
      ShellCmd.cnf_install("--cnf-config ./sample-cnfs/sample-coredns-cnf")
      result = ShellCmd.run_testsuite("seccomp_profile")
      result[:status].exit_code.should eq(1)
      (/(FAILED).*(Found 1 container\(s\) without a seccomp profile)/ =~ result[:output]).should_not be_nil
      (/impacted: Deployment\/coredns-coredns in cnti-default \(container coredns\): no seccompProfile on the container or its pod/ =~ result[:output]).should_not be_nil
      (/remediation: Set securityContext.seccompProfile.type: RuntimeDefault/ =~ result[:output]).should_not be_nil
      verify_task_result("seccomp_profile", "failed")
    ensure
      ShellCmd.cnf_uninstall()
    end
  end

  it "'seccomp_profile' judges a Job and a CronJob like any other workload", tags: ["security"] do
    begin
      # The Job's container sets no profile; the Deployment's and the
      # CronJob's job template's pods set RuntimeDefault (#2773).
      ShellCmd.cnf_install("--cnf-config ./sample-cnfs/sample-batch-workloads")
      result = ShellCmd.run_testsuite("seccomp_profile")
      result[:status].exit_code.should eq(1)
      (/(FAILED).*(Found 1 container\(s\) without a seccomp profile)/ =~ result[:output]).should_not be_nil
      (/impacted: Job\/batch-once in batch-workloads \(container once\): no seccompProfile on the container or its pod/ =~ result[:output]).should_not be_nil
      result[:output].should_not contain("impacted: CronJob/batch-nightly")
      result[:output].should_not contain("impacted: Deployment/batch-web")
      verify_task_result("seccomp_profile", "failed")
    ensure
      ShellCmd.cnf_uninstall()
    end
  end

  it "'seccomp_profile' should pass when the pod sets RuntimeDefault and a container overrides with Localhost", tags: ["security"] do
    begin
      ShellCmd.cnf_install("--cnf-config ./sample-cnfs/sample-seccomp --skip-wait-for-install")
      result = ShellCmd.run_testsuite("seccomp_profile")
      result[:status].success?.should be_true
      (/(PASSED).*(Every container runs under a seccomp profile)/ =~ result[:output]).should_not be_nil
      verify_task_result("seccomp_profile", "passed")
    ensure
      ShellCmd.cnf_uninstall()
    end
  end

  it "'seccomp_profile' should fail a container that opts out with Unconfined", tags: ["security"] do
    begin
      ShellCmd.cnf_install("--cnf-config ./sample-cnfs/sample-seccomp-unconfined --skip-wait-for-install")
      result = ShellCmd.run_testsuite("seccomp_profile")
      result[:status].exit_code.should eq(1)
      (/impacted: Deployment\/seccomp-unconfined in seccomp \(container opt-out\): seccompProfile.type is Unconfined/ =~ result[:output]).should_not be_nil
      verify_task_result("seccomp_profile", "failed")
    ensure
      ShellCmd.cnf_uninstall()
    end
  end

  it "'resource_requests' should pass when every container requests CPU and memory, naming requests inherited from limits", tags: ["security"] do
    begin
      ShellCmd.cnf_install("--cnf-config ./sample-cnfs/sample-resource-requests --skip-wait-for-install")
      result = ShellCmd.run_testsuite("resource_requests")
      result[:status].success?.should be_true
      (/(PASSED).*(Every container requests CPU and memory)/ =~ result[:output]).should_not be_nil
      (/Deployment\/requests in requests, container sidecar: no CPU request, Kubernetes sets it to the CPU limit/ =~ result[:output]).should_not be_nil
      verify_task_result("resource_requests", "passed")

      result = ShellCmd.run_testsuite("init_container_requests")
      result[:status].success?.should be_true
      (/(PASSED).*(Every init container requests CPU and memory)/ =~ result[:output]).should_not be_nil
      verify_task_result("init_container_requests", "passed")
    ensure
      ShellCmd.cnf_uninstall()
    end
  end

  it "'resource_requests' should fail a container without requests, and leave init containers to init_container_requests", tags: ["security"] do
    begin
      ShellCmd.cnf_install("--cnf-config ./sample-cnfs/sample-resource-requests-missing --skip-wait-for-install")
      result = ShellCmd.run_testsuite("resource_requests")
      result[:status].exit_code.should eq(1)
      (/(FAILED).*(Found 1 container\(s\) without CPU or memory requests)/ =~ result[:output]).should_not be_nil
      (/impacted: Deployment\/requests-missing in requests-missing \(container app\): container sets no CPU request/ =~ result[:output]).should_not be_nil
      (/container setup/ =~ result[:output]).should be_nil
      (/remediation: Set resources.requests.cpu and resources.requests.memory on every container/ =~ result[:output]).should_not be_nil
      verify_task_result("resource_requests", "failed")

      result = ShellCmd.run_testsuite("init_container_requests")
      result[:status].exit_code.should eq(1)
      (/(FAILED).*(Found 1 init container\(s\) without CPU or memory requests)/ =~ result[:output]).should_not be_nil
      (/impacted: Deployment\/requests-missing in requests-missing \(container setup\): init container sets no CPU or memory request/ =~ result[:output]).should_not be_nil
      verify_task_result("init_container_requests", "failed")
    ensure
      ShellCmd.cnf_uninstall()
    end
  end

  it "'resource_requests' should pass a container without requests when a LimitRange supplies default requests", tags: ["security"] do
    begin
      ShellCmd.cnf_install("--cnf-config ./sample-cnfs/sample-resource-requests-limitrange --skip-wait-for-install")
      result = ShellCmd.run_testsuite("resource_requests")
      result[:status].success?.should be_true
      (/(PASSED).*(Every container requests CPU and memory)/ =~ result[:output]).should_not be_nil
      (/container app: no memory request, LimitRange container-defaults supplies the default/ =~ result[:output]).should_not be_nil
      verify_task_result("resource_requests", "passed")

      result = ShellCmd.run_testsuite("init_container_requests")
      (/(N\/A).*(No workload of the CNF has init containers)/ =~ result[:output]).should_not be_nil
      verify_task_result("init_container_requests", "na")
    ensure
      ShellCmd.cnf_uninstall()
    end
  end

  it "'ingress_egress_blocked' should not pass on a cnf that has no ingress and egress traffic policy", tags: ["security"] do
    begin
      ShellCmd.cnf_install("--cnf-config ./sample-cnfs/sample-coredns-cnf")
      result = ShellCmd.run_testsuite("ingress_egress_blocked")
      result[:status].exit_code.should eq(1)
      (/(PASSED).*(Ingress and Egress traffic blocked on pods)/ =~ result[:output]).should be_nil
      # kind's kindnet enforces no NetworkPolicy, so the test is N/A there; on
      # an enforcing CNI the missing policy is a failure. Never a pass.
      ((/(N\/A).*(No CNI that enforces NetworkPolicy)/ =~ result[:output]) ||
       (/(FAILED).*(Ingress and Egress traffic not blocked on pods)/ =~ result[:output])).should_not be_nil
    ensure
      result = ShellCmd.cnf_uninstall()
    end
  end

  it "'host_pid_ipc_privileges' should pass on a cnf that does not have containers with host PID/IPC privileges", tags: ["capabilities"] do
    begin
      ShellCmd.cnf_install("--cnf-config ./sample-cnfs/sample-coredns-cnf")
      result = ShellCmd.run_testsuite("host_pid_ipc_privileges")
      result[:status].success?.should be_true
      (/(FAILED).*(Found containers with hostPID and hostIPC privileges)/ =~ result[:output]).should be_nil
    ensure
      result = ShellCmd.cnf_uninstall()
    end
  end

  it "'non_root_containers' should pass on a cnf that does not have containers running with root user or user with root group memberships", tags: ["security"] do
    begin
      ShellCmd.cnf_install("--cnf-config ./sample-cnfs/sample-nonroot")
      result = ShellCmd.run_testsuite("non_root_containers")
      result[:status].success?.should be_true
      (/(PASSED).*(Containers run as non-root user and group)/ =~ result[:output]).should_not be_nil
      verify_task_result("non_root_containers", "passed")
    ensure
      result = ShellCmd.cnf_uninstall()
    end
  end

  it "'non_root_containers' should pass on a cnf whose containers run as non-root without declaring it, and say what is missing", tags: ["security"] do
    begin
      ShellCmd.cnf_install("--cnf-config ./sample-cnfs/sample-nonroot-undeclared")
      result = ShellCmd.run_testsuite("non_root_containers")
      result[:status].success?.should be_true
      (/(PASSED).*(Containers run as non-root user and group)/ =~ result[:output]).should_not be_nil
      verify_task_result("non_root_containers", "passed")
      results = YAML.parse(File.read(CNFManager::Points::Results.latest))
      item = results["items"].as_a.find { |i| i["name"] == "non_root_containers" }.not_nil!
      (item["details"].as_a.map(&.as_s).join("\n") =~ /Deployment coredns-undeclared container coredns runs as uid 65532 gid 65532 but the manifest does not say so/).should_not be_nil
      (item["remediation"].as_a.map(&.as_s).join("\n") =~ /runAsNonRoot: true/).should_not be_nil
    ensure
      result = ShellCmd.cnf_uninstall()
    end
  end

  it "'non_root_containers' should judge containers it cannot observe from the manifest and the image", tags: ["security"] do
    begin
      # Suspended CronJobs: no process of theirs runs during the test (#2898).
      ShellCmd.cnf_install("--cnf-config ./sample-cnfs/sample-unobserved-containers")
      result = ShellCmd.run_testsuite("non_root_containers")
      result[:status].exit_code.should eq(1)
      verify_task_result("non_root_containers", "failed")
      results = YAML.parse(File.read(CNFManager::Points::Results.latest))
      item = results["items"].as_a.find { |i| i["name"] == "non_root_containers" }.not_nil!
      impacted = item["impacted_resources"].as_a
      # busybox has no USER: root, from the image.
      root = impacted.find { |r| r["name"] == "unobserved-root" }.not_nil!
      (root["reason"].as_s =~ /^not observed; would run as uid 0 gid 0, from the image \(no USER\)/).should_not be_nil
      # pause runs as 65535:65535: not a failure, noted as undeclared.
      impacted.any? { |r| r["name"] == "unobserved-nonroot" }.should be_false
      (item["details"].as_a.map(&.as_s).join("\n") =~ /CronJob unobserved-nonroot container task would run as uid 65535 gid 65535 \(not observed; from the image \(USER 65535:65535\)\)/).should_not be_nil
    ensure
      result = ShellCmd.cnf_uninstall()
    end
  end

  it "'non_root_containers' should fail on a cnf that has containers running with root user or user with root group memberships", tags: ["security"] do
    begin
      ShellCmd.cnf_install("--cnf-config ./sample-cnfs/sample-coredns-cnf")
      result = ShellCmd.run_testsuite("non_root_containers")
      result[:status].exit_code.should eq(1)
      (/(FAILED).*(Found containers running as root user or with root group membership)/ =~ result[:output]).should_not be_nil
      verify_task_result("non_root_containers", "failed")
      results = YAML.parse(File.read(CNFManager::Points::Results.latest))
      item = results["items"].as_a.find { |i| i["name"] == "non_root_containers" }.not_nil!
      (item["impacted_resources"].to_yaml =~ /runs as uid 0 gid 0/).should_not be_nil
    ensure
      result = ShellCmd.cnf_uninstall()
    end
  end

  it "'immutable_file_systems' should fail when the cnf containers with mutable file systems", tags: ["security"] do
    begin
      ShellCmd.cnf_install("--cnf-config ./sample-cnfs/sample-coredns-cnf")
      result = ShellCmd.run_testsuite("immutable_file_systems")
      result[:status].exit_code.should eq(1)
      (/(PASSED).*(Containers have immutable file systems)/ =~ result[:output]).should be_nil
    ensure
      result = ShellCmd.cnf_uninstall()
    end
  end

  it "'immutable_file_systems' should pass when the cnf containers with immutable file systems", tags: ["security"] do
    begin
      ShellCmd.cnf_install("--cnf-config ./sample-cnfs/sample-immutable-fs")
      result = ShellCmd.run_testsuite("immutable_file_systems")
      result[:status].success?.should be_true
      (/(PASSED).*(Containers have immutable file systems)/ =~ result[:output]).should_not be_nil
    ensure
      result = ShellCmd.cnf_uninstall()
    end
  end

  it "'hostpath_mounts' should pass when the cnf has no containers with hostPath mounts", tags: ["security"] do
    begin
      ShellCmd.cnf_install("--cnf-config ./sample-cnfs/sample-coredns-cnf")
      ClusterTools.uninstall
      result = ShellCmd.run_testsuite("hostpath_mounts")
      result[:status].success?.should be_true
      (/(FAILED).*(Found containers with hostPath mounts)/ =~ result[:output]).should be_nil
    ensure
      result = ShellCmd.cnf_uninstall()
      ClusterTools.install
    end
  end

  it "'hostpath_mounts' should fail when the cnf has containers with hostPath mounts", tags: ["security"] do
    begin
      ShellCmd.cnf_install("--cnf-config ./sample-cnfs/sample-hostpath")
      ClusterTools.uninstall
      result = ShellCmd.run_testsuite("hostpath_mounts")
      result[:status].exit_code.should eq(1)
      (/(FAILED).*(Found containers with hostPath mounts)/ =~ result[:output]).should_not be_nil
    ensure
      result = ShellCmd.cnf_uninstall()
      ClusterTools.install
    end
  end

  it "'container_sock_mounts' should pass if a cnf has no pods that mount container engine socket", tags: ["container_sock_mounts"] do
    begin
      ShellCmd.cnf_install("--cnf-config ./sample-cnfs/sample_coredns/cnti-testsuite.yaml")
      result = ShellCmd.run_testsuite("container_sock_mounts")
      result[:status].success?.should be_true
      (/(PASSED).*(Container engine daemon sockets are not mounted as volumes)/ =~ result[:output]).should_not be_nil
    ensure
      result = ShellCmd.cnf_uninstall()
    end
  end

  it "'container_sock_mounts' should fail if the CNF has pods with container engine sockets mounted", tags: ["container_sock_mounts"] do
    begin
      ShellCmd.cnf_install("--cnf-config ./sample-cnfs/sample_container_sock_mount/cnti-testsuite.yaml")
      result = ShellCmd.run_testsuite("container_sock_mounts")
      result[:status].exit_code.should eq(1)
      (/(FAILED).*(Container engine daemon sockets are mounted as volumes)/ =~ result[:output]).should_not be_nil
      (/impacted: .*: volume docker-engine-socket mounts host path \/var\/run\/docker\.sock/ =~ result[:output]).should_not be_nil
      (/impacted: .*: volume containerd-engine-socket mounts host path \/var\/run\/containerd\.sock/ =~ result[:output]).should_not be_nil
    ensure
      result = ShellCmd.cnf_uninstall()
    end
  end

  it "'container_sock_mounts' should ignore socket mounts that belong to other workloads in the cluster", tags: ["container_sock_mounts"] do
    bystander = "sock-bystander.yml"
    begin
      # A pod outside the CNF (and outside EXCLUDE_NAMESPACES) that mounts a
      # container runtime socket must not fail the CNF's test (#2483). Its
      # namespace opts out of the restricted Pod Security profile CI enforces,
      # so the hostPath mount is admitted.
      File.write(bystander, <<-YAML)
        apiVersion: v1
        kind: Namespace
        metadata:
          name: sock-bystander
          labels:
            pod-security.kubernetes.io/enforce: privileged
        ---
        apiVersion: v1
        kind: Pod
        metadata:
          name: sock-bystander
          namespace: sock-bystander
        spec:
          containers:
          - name: bystander
            image: busybox:1.33.1
            command: ["/bin/sleep", "2147483647"]
            volumeMounts:
            - name: sock
              mountPath: /var/run/docker.sock
          volumes:
          - name: sock
            hostPath:
              path: /var/run/docker.sock
              type: FileOrCreate
        YAML
      KubectlClient::Apply.file(bystander)

      ShellCmd.cnf_install("--cnf-config ./sample-cnfs/sample_coredns/cnti-testsuite.yaml")
      result = ShellCmd.run_testsuite("container_sock_mounts")
      result[:status].success?.should be_true
      (/(PASSED).*(Container engine daemon sockets are not mounted as volumes)/ =~ result[:output]).should_not be_nil
      verify_task_result("container_sock_mounts", "passed")
    ensure
      result = ShellCmd.cnf_uninstall()
      result[:status].success?.should be_true
      KubectlClient::Delete.file(bystander) rescue nil
      File.delete?(bystander)
    end
  end

  it "'external_ips' should pass if a cnf has no services with external IPs", tags: ["external_ips"] do
    begin
      ShellCmd.cnf_install("--cnf-config ./sample-cnfs/sample_coredns/cnti-testsuite.yaml")
      result = ShellCmd.run_testsuite("external_ips")
      result[:status].success?.should be_true
      (/(PASSED).*(Services are not using external IPs)/ =~ result[:output]).should_not be_nil
    ensure
      result = ShellCmd.cnf_uninstall()
    end
  end

  it "'external_ips' should fail if a cnf has services with external IPs", tags: ["external_ips"] do
    begin
      ShellCmd.cnf_install("--cnf-config ./sample-cnfs/sample_external_ips/cnti-testsuite.yaml")
      result = ShellCmd.run_testsuite("external_ips")
      result[:status].exit_code.should eq(1)
      (/(FAILED).*(Services are using external IPs)/ =~ result[:output]).should_not be_nil
    ensure
      result = ShellCmd.cnf_uninstall()
    end
  end

  it "'selinux_options' should fail if containers have custom selinux options that can be used for privilege escalations", tags: ["selinux_options"] do
    begin
      ShellCmd.cnf_install("--cnf-config ./sample-cnfs/sample_latest_tag")
      result = ShellCmd.run_testsuite("selinux_options")
      result[:status].exit_code.should eq(1)
      (/(FAILED).*(Pods are using custom SELinux options that can be used for privilege escalations)/ =~ result[:output]).should_not be_nil
      (/impacted: Pod\/nginx in .*: seLinuxOptions type=spc_t/ =~ result[:output]).should_not be_nil
    ensure
      result = ShellCmd.cnf_uninstall()
    end
  end

  it "'selinux_options' should pass if containers do not set selinux options at all", tags: ["selinux_options"] do
    begin
      ShellCmd.cnf_install("--cnf-config ./sample-cnfs/sample_nonroot")
      result = ShellCmd.run_testsuite("selinux_options")
      result[:status].success?.should be_true
      (/(PASSED).*(Pods do not set seLinuxOptions)/ =~ result[:output]).should_not be_nil
    ensure
      result = ShellCmd.cnf_uninstall()
    end
  end

  it "'selinux_options' should pass if containers do not have custom selinux options that can be used for privilege escalations", tags: ["selinux_options"] do
    begin
      ShellCmd.cnf_install("--cnf-config ./sample-cnfs/sample_valid_selinux_options")
      result = ShellCmd.run_testsuite("selinux_options")
      result[:status].success?.should be_true
      (/(PASSED).*(Pods are not using custom SELinux options that can be used for privilege escalations)/ =~ result[:output]).should_not be_nil
    ensure
      result = ShellCmd.cnf_uninstall()
    end
  end

  it "'sysctls' should fail if Pods have restricted sysctls values", tags: ["sysctls"] do
    begin
      ShellCmd.cnf_install("--cnf-config ./sample-cnfs/sample_sysctls")
      result = ShellCmd.run_testsuite("sysctls")
      result[:status].exit_code.should eq(1)
      (/(FAILED).*(Found resources that set sysctls outside the safe set)/ =~ result[:output]).should_not be_nil
    ensure
      result = ShellCmd.cnf_uninstall()
    end
  end

  it "'sysctls' should pass if Pods have allowed sysctls values", tags: ["sysctls"] do
    begin
      ShellCmd.cnf_install("--cnf-config ./sample-cnfs/sample_nonroot")
      result = ShellCmd.run_testsuite("sysctls")
      result[:status].success?.should be_true
      (/(PASSED).*(No restricted values found for sysctls)/ =~ result[:output]).should_not be_nil
    ensure
      result = ShellCmd.cnf_uninstall()
    end
  end

  it "'sbom_available' should fail when a container image has no discoverable SBOM", tags: ["sbom_available"] do
    begin
      ShellCmd.cnf_install("--cnf-config sample-cnfs/sample_sbom_missing/cnti-testsuite.yaml --skip-wait-for-install")
      result = ShellCmd.run_testsuite("sbom_available")
      result[:status].exit_code.should eq(1)
      (/(FAILED).*(without a discoverable SBOM)/ =~ result[:output]).should_not be_nil
      (/impacted: Deployment\/sbom-missing-app.*no SBOM found for image/ =~ result[:output]).should_not be_nil
      verify_task_result("sbom_available", "failed")
    ensure
      result = ShellCmd.cnf_uninstall
      result[:status].success?.should be_true
    end
  end

  it "'sbom_available' should pass when every container image ships an SBOM", tags: ["sbom_available"] do
    begin
      # Depends on the pass-fixture image carrying a discoverable SBOM attestation
      # in the registry (see PR open questions on image selection).
      ShellCmd.cnf_install("--cnf-config sample-cnfs/sample_sbom_available/cnti-testsuite.yaml --skip-wait-for-install")
      result = ShellCmd.run_testsuite("sbom_available")
      result[:status].success?.should be_true
      (/(PASSED).*(An SBOM is available for every container image)/ =~ result[:output]).should_not be_nil
      verify_task_result("sbom_available", "passed")
    ensure
      result = ShellCmd.cnf_uninstall
      result[:status].success?.should be_true
    end
  end

  after_all do
    result = ShellCmd.run_testsuite("uninstall_all")
  end
end
