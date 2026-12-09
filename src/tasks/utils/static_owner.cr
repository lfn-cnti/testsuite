require "json"

# The user and group a container would run as, from what can be read without
# observing it (#2898): its securityContext, then its pod's, then the image's
# configured User. non_root_containers uses it for a container Kubescape
# flags but no running process could be observed for: an init container, a
# CronJob's or a completed Job's container, one not ready yet.
module StaticOwner
  enum Verdict
    NonRoot
    Root
    Unknown
  end

  record Owner, uid : Int64?, gid : Int64?, source : String

  # An image's User as Kubernetes would apply it: "" (no USER) runs as uid 0
  # and gid 0; "uid" names only the user, whose group comes from the image's
  # /etc/passwd, which is not read here; "uid:gid" names both. A name instead
  # of a number cannot be resolved without the image's files.
  def self.parse_image_user(user : String) : {uid: Int64?, gid: Int64?}
    user = user.strip
    return {uid: 0_i64, gid: 0_i64} if user.empty?
    name, _, group = user.partition(":")
    {uid: name.to_i64?, gid: group.empty? ? nil : group.to_i64?}
  end

  # The container's securityContext wins over the pod's, either over the
  # image. image_user is nil when the image's configuration could not be read,
  # and image_error then says why.
  #
  # A runAsUser replaces the image's whole USER: the runtime then takes the
  # group of that uid from the image's /etc/passwd (gid 0 when it is not
  # there), not the group the image's USER names. Without a runAsGroup that
  # group is not known here.
  def self.owner(container : JSON::Any, pod_spec : JSON::Any?, image_user : String?, image_error : String? = nil) : Owner
    container_ctx = container["securityContext"]?
    pod_ctx = pod_spec.try(&.["securityContext"]?)
    uid = container_ctx.try(&.["runAsUser"]?).try(&.as_i64?) || pod_ctx.try(&.["runAsUser"]?).try(&.as_i64?)
    gid = container_ctx.try(&.["runAsGroup"]?).try(&.as_i64?) || pod_ctx.try(&.["runAsGroup"]?).try(&.as_i64?)
    sources = [] of String
    sources << "the manifest" if uid || gid
    if uid && gid.nil?
      sources << "the group of uid #{uid} in the image's /etc/passwd, which is not read"
    elsif uid.nil? && image_user
      from_image = parse_image_user(image_user)
      uid = from_image[:uid]
      gid ||= from_image[:gid]
      sources << (image_user.strip.empty? ? "the image (no USER)" : "the image (USER #{image_user.strip})")
    elsif uid.nil?
      sources << "the image's configuration, which could not be read#{image_error ? " (#{image_error})" : ""}"
    end
    Owner.new(uid, gid, sources.join(" and "))
  end

  # The owner of a container whose spec could not be read: unknown, so the
  # container is listed as not inspected rather than judged.
  def self.unreadable(reason : String) : Owner
    Owner.new(nil, nil, reason)
  end

  # Root as soon as the user or the group is 0, as for an observed container;
  # non-root only when both are known and not 0; otherwise unknown.
  def self.verdict(owner : Owner) : Verdict
    return Verdict::Root if owner.uid == 0 || owner.gid == 0
    return Verdict::NonRoot if owner.uid && owner.gid
    Verdict::Unknown
  end
end
