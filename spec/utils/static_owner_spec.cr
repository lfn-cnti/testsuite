require "../spec_helper"
require "../../src/tasks/utils/static_owner.cr"

# In-process, no cluster: the owner of a container that could not be observed (#2898).
private def container(ctx : String = "{}") : JSON::Any
  JSON.parse(%({"name": "init", "securityContext": #{ctx}}))
end

describe "StaticOwner" do
  it "reads an image's User as Kubernetes applies it", tags: ["points"] do
    StaticOwner.parse_image_user("").should eq({uid: 0_i64, gid: 0_i64})
    StaticOwner.parse_image_user("65535:65535").should eq({uid: 65535_i64, gid: 65535_i64})
    StaticOwner.parse_image_user("65532").should eq({uid: 65532_i64, gid: nil})
    StaticOwner.parse_image_user("nobody").should eq({uid: nil, gid: nil})
    StaticOwner.parse_image_user("1000:nogroup").should eq({uid: 1000_i64, gid: nil})
  end

  it "takes the container's securityContext over the pod's, either over the image", tags: ["points"] do
    pod = JSON.parse(%({"securityContext": {"runAsUser": 2000, "runAsGroup": 2000}}))
    owner = StaticOwner.owner(container(%({"runAsUser": 1000})), pod, "0:0")
    {owner.uid, owner.gid}.should eq({1000_i64, 2000_i64})
    owner.source.should eq("the manifest")
    StaticOwner.verdict(owner).should eq(StaticOwner::Verdict::NonRoot)
  end

  it "is root when the image has no USER and the manifest names none", tags: ["points"] do
    owner = StaticOwner.owner(container, nil, "")
    StaticOwner.verdict(owner).should eq(StaticOwner::Verdict::Root)
    owner.source.should eq("the image (no USER)")
  end

  it "is root when the group is 0, though the user is not", tags: ["points"] do
    owner = StaticOwner.owner(container(%({"runAsUser": 1000, "runAsGroup": 0})), nil, "1000:1000")
    StaticOwner.verdict(owner).should eq(StaticOwner::Verdict::Root)
    StaticOwner.verdict(StaticOwner.owner(container, nil, "1000:0")).should eq(StaticOwner::Verdict::Root)
  end

  it "does not take the image's group for a user the manifest overrides", tags: ["points"] do
    # The runtime takes uid 2000's group from /etc/passwd, or 0, not 1000.
    owner = StaticOwner.owner(container(%({"runAsUser": 2000})), nil, "1000:1000")
    {owner.uid, owner.gid}.should eq({2000_i64, nil})
    StaticOwner.verdict(owner).should eq(StaticOwner::Verdict::Unknown)
    owner.source.should contain("/etc/passwd")
  end

  it "says why the image's configuration could not be read", tags: ["points"] do
    owner = StaticOwner.owner(container, nil, nil, "unauthorized: authentication required")
    StaticOwner.verdict(owner).should eq(StaticOwner::Verdict::Unknown)
    owner.source.should contain("(unauthorized: authentication required)")
  end

  it "is non-root from an image's uid:gid", tags: ["points"] do
    owner = StaticOwner.owner(container, nil, "65535:65535")
    StaticOwner.verdict(owner).should eq(StaticOwner::Verdict::NonRoot)
    owner.source.should eq("the image (USER 65535:65535)")
  end

  it "is unknown when the group cannot be read, or the image's configuration", tags: ["points"] do
    StaticOwner.verdict(StaticOwner.owner(container, nil, "65532")).should eq(StaticOwner::Verdict::Unknown)
    StaticOwner.verdict(StaticOwner.owner(container, nil, "nobody")).should eq(StaticOwner::Verdict::Unknown)
    unread = StaticOwner.owner(container, nil, nil)
    StaticOwner.verdict(unread).should eq(StaticOwner::Verdict::Unknown)
    unread.source.should contain("could not be read")
    # A uid-only image with the group from the manifest is known.
    StaticOwner.verdict(StaticOwner.owner(container(%({"runAsGroup": 3000})), nil, "65532")).should eq(StaticOwner::Verdict::NonRoot)
  end
end
