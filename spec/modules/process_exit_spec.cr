require "../spec_helper.cr"

# A kubectl or helm killed by a signal has no exit code, and
# Process::Status#exit_code raises for it. The failed command must still end
# as the module's command exception, naming the signal (#2941). In-process,
# no cluster.
def killed_by_signal_result
  status = Process.run("sh", ["-c", "kill -KILL $$"], output: Process::Redirect::Close, error: Process::Redirect::Close)
  {status: status, output: "", error: ""}
end

describe "ProcessExit" do
  it "reports a normal exit by its code", tags: ["points"] do
    status = Process.run("sh", ["-c", "exit 3"])
    ProcessExit.code(status).should eq(3)
    ProcessExit.describe(status).should eq("exit code: 3")
  end

  it "reports a command killed by a signal by the signal, as a shell does", tags: ["points"] do
    status = killed_by_signal_result[:status]
    ProcessExit.code(status).should eq(128 + Signal::KILL.value)
    ProcessExit.describe(status).should eq("killed by signal KILL")
  end

  it "makes a killed kubectl a K8sClientCMDException, not a RuntimeError", tags: ["points"] do
    ex = expect_raises(KubectlClient::ShellCMD::K8sClientCMDException) do
      KubectlClient::ShellCMD.raise_exc_on_error { killed_by_signal_result }
    end
    ex.message.to_s.should start_with("kubectl CMD failed, killed by signal KILL, error: ")
  end

  it "makes a killed helm a HelmCMDException, not a RuntimeError", tags: ["points"] do
    ex = expect_raises(Helm::ShellCMD::HelmCMDException) do
      Helm::ShellCMD.raise_exc_on_error { killed_by_signal_result }
    end
    ex.message.to_s.should start_with("helm CMD failed, killed by signal KILL, error: ")
  end

  it "keeps the message of a command that exited with a code", tags: ["points"] do
    ex = expect_raises(KubectlClient::ShellCMD::K8sClientCMDException) do
      KubectlClient::ShellCMD.raise_exc_on_error { {status: Process.run("sh", ["-c", "exit 1"]), output: "", error: "boom"} }
    end
    ex.message.should eq("kubectl CMD failed, exit code: 1, error: boom")
  end
end
