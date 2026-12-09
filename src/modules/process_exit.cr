# How a finished command ended. Process::Status#exit_code raises
# ("Abnormal exit has no exit code") for a command killed by a signal, so code
# that builds an error from a failed command must not call it blindly: the
# error would escape as a RuntimeError, past the callers' rescues (#2941).
module ProcessExit
  # The exit code as a shell reports it: the code of a normal exit, or
  # 128 + the signal number for a command killed by a signal; -1 otherwise.
  def self.code(status : Process::Status) : Int32
    return status.exit_code if status.normal_exit?
    if signal = signal_of(status)
      return 128 + signal.value
    end
    -1
  end

  # "exit code: 1", or "killed by signal KILL".
  def self.describe(status : Process::Status) : String
    return "exit code: #{status.exit_code}" if status.normal_exit?
    if signal = signal_of(status)
      return "killed by signal #{signal}"
    end
    "ended abnormally (#{status.inspect})"
  end

  # The signal that ended the command, or nil. Newer Crystal has
  # #exit_signal? and deprecates #signal_exit?/#exit_signal; the older
  # Crystal the Debian package builds with has only the latter.
  def self.signal_of(status : Process::Status) : Signal?
    {% if Process::Status.has_method?(:exit_signal?) %}
      status.exit_signal?
    {% else %}
      status.signal_exit? ? status.exit_signal : nil
    {% end %}
  end
end
