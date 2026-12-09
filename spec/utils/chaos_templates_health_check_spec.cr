require "../spec_helper"
require "../../src/tasks/utils/litmus_manager.cr"
require "../../src/tasks/utils/chaos_templates.cr"

# In-process, no cluster: the Litmus fault definitions set DEFAULT_HEALTH_CHECK
# to false, so every engine except pod-delete, whose library always waits for
# the deleted pods to come back, turns it on (#2897).
describe "Chaos engines and Litmus's application health check" do
  it "turn on the pre- and post-chaos health check", tags: ["points"] do
    engines = {
      "pod-network-latency"     => ChaosTemplates::PodNetworkLatency.new("t", "pod-network-latency", "ns", "deployment", "app", "web").to_s,
      "pod-network-corruption"  => ChaosTemplates::PodNetworkCorruption.new("t", "pod-network-corruption", "ns", "deployment", "app", "web").to_s,
      "pod-network-duplication" => ChaosTemplates::PodNetworkDuplication.new("t", "pod-network-duplication", "ns", "deployment", "app", "web").to_s,
      "pod-memory-hog"          => ChaosTemplates::PodMemoryHog.new("t", "pod-memory-hog", "ns", "deployment", "app", "web", "").to_s,
      "pod-dns-error"           => ChaosTemplates::PodDnsError.new("t", "pod-dns-error", "ns", "deployment", "app", "web").to_s,
      "pod-io-stress"           => ChaosTemplates::PodIoStress.new("t", "pod-io-stress", "ns", "deployment", "app", "web", "").to_s,
      "disk-fill"               => ChaosTemplates::DiskFill.new("t", "disk-fill", "ns", "deployment", "app", "web").to_s,
    }
    engines.each do |name, engine|
      env = YAML.parse(engine).dig("spec", "experiments", 0, "spec", "components", "env").as_a
      values = env.to_h { |e| {e["name"].as_s, e["value"]?.to_s} }
      {name, values["DEFAULT_HEALTH_CHECK"]?}.should eq({name, "true"})
    end
  end
end
