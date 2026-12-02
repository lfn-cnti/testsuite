require "./spec_helper"

# Shared body of the example CNF validation specs (free5GC, OCUDU, ...): each
# spec file only names its CNF and carries the literal `<cnf>_<suite>` tags
# (`<cnf>_cert`, `<cnf>_workload`, ...) that CI selects and keeps out of the
# PR matrix.
module ExampleCNFValidation
  # The spec helper turns TEST mode on for the local specs; it relaxes the
  # production thresholds, so the validation runs go without it.
  PRODUCTION_ENV = "env -u CNTI_TESTSUITE_ENV"

  # Installs the CNF, runs the essential suite through its `cert` alias and
  # requires the CNF to pass the essential suite.
  # With `require_pass: false`, for an example kept to exercise the suite while
  # its upstream fixes are pending, a failing verdict is accepted too; an
  # errored test never is.
  def self.cert(config : String, require_pass : Bool = true)
    ShellCmd.cnf_install("--cnf-config #{config} --timeout 1800")
    result = ShellCmd.run_testsuite("cert", cmd_prefix: PRODUCTION_ENV)

    # `essential` exits 0 when the CNF validates and 1 when it does not. Exit 2
    # (an errored test) means the suite itself broke.
    result[:status].exit_code.should be < 2

    # The verdict line, not a hard-coded test count: the essential set can
    # change size without changing the validation verdict.
    verdict = require_pass ? "PASSED" : "(PASSED|FAILED)"
    result[:output].should match(/^Cert: #{verdict} \(\d+ of \d+ essential tests passed, threshold \d+\)/m)
  ensure
    ShellCmd.cnf_uninstall()
  end

  # Installs the CNF and runs the workload suite: it passes when enough tests
  # pass to meet the essential threshold's ratio, so failed tests are acceptable
  # up to that point; an errored test never is. `skip` leaves tests out of this
  # run, for a CNF whose whole suite does not fit one CI job; the spec runs them
  # with `tests` in a job of their own.
  def self.workload(config : String, skip : Array(String) = [] of String)
    ShellCmd.cnf_install("--cnf-config #{config} --timeout 1800")
    skips = skip.map { |test| " --skip #{test}" }.join
    result = ShellCmd.run_testsuite("workload#{skips}", cmd_prefix: PRODUCTION_ENV)

    # `workload` exits 0 when its threshold is met and 1 when it is not. Exit 2
    # (an errored test) means the suite itself broke.
    result[:status].exit_code.should be < 2

    result[:output].should match(/^Workload: (PASSED|FAILED)/m)
    result[:output].should match(/^Final workload score: \d+ of \d+ points/m)
  ensure
    ShellCmd.cnf_uninstall()
  end

  # Installs the CNF and runs the named tests: each has to reach a verdict,
  # failed tests are acceptable, an errored test is not.
  def self.tests(config : String, tests : Array(String))
    ShellCmd.cnf_install("--cnf-config #{config} --timeout 1800")
    result = ShellCmd.run_testsuite(tests.join(" "), cmd_prefix: PRODUCTION_ENV)

    result[:status].exit_code.should be < 2

    tests.each do |test|
      result[:output].should match(/(PASSED|FAILED|SKIPPED|N\/A): \[#{test}\]/)
    end
  ensure
    ShellCmd.cnf_uninstall()
  end
end
