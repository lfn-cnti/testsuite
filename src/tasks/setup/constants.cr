module Setup
  TARGET_OS = begin
    {% if flag?(:darwin) %}
      "darwin"
    {% else %}
      "linux"
    {% end %}
  end

  TARGET_ARCH = begin
    {% if flag?(:aarch64) %}
      "arm64"
    {% else %}
      "amd64"
    {% end %}
  end

  # Versions of the tools
  # renovate: datasource=github-releases depName=kubescape/kubescape
  KUBESCAPE_VERSION           = "4.0.21"
  # renovate: datasource=github-releases depName=kubescape/regolibrary
  KUBESCAPE_FRAMEWORK_VERSION = "2.0.39"
  # renovate: datasource=github-releases depName=helm/helm
  HELM_VERSION                = "4.3.0"

  # Useful consts grouped by tools


  # Manifests and helm values the suite renders at runtime. Kept with the
  # tools rather than scattered into the user's working directory: a run must
  # only ever touch the cnti/ workspace in the CWD.
  RENDERED_MANIFESTS_DIR = "#{tools_path}/rendered-manifests"
  CLUSTER_TOOLS_MANIFEST = "#{RENDERED_MANIFESTS_DIR}/cluster_tools.yml"


  KUBESCAPE_DIR      = "#{tools_path}/kubescape"
  KUBESCAPE_URL      = "https://github.com/kubescape/kubescape/releases/download/" +
                       "v#{KUBESCAPE_VERSION}/kubescape_#{KUBESCAPE_VERSION}_#{TARGET_OS}_#{TARGET_ARCH}.tar.gz"
  KUBESCAPE_BINARY   = "#{KUBESCAPE_DIR}/kubescape"
  KUBESCAPE_FRAMEWORK_URL = "https://github.com/kubescape/regolibrary/releases/download/" +
                             "v#{KUBESCAPE_FRAMEWORK_VERSION}/nsa"
  # The "allcontrols" framework of the same regolibrary release: every control
  # with its rules embedded, for the tests that scan a single control outside
  # the NSA framework (hostpath_mounts, C-0048). The release's "controls"
  # bundle lists the controls without their rules and scans nothing.
  KUBESCAPE_CONTROLS_URL  = "https://github.com/kubescape/regolibrary/releases/download/" +
                             "v#{KUBESCAPE_FRAMEWORK_VERSION}/allcontrols"

  # The Grype vulnerability database Kubescape's image scan reads (#2692),
  # kept with the other tools. The listing names the newest build; Grype
  # publishes one a day.
  VULNERABILITY_DB_DIR         = "#{KUBESCAPE_DIR}/vulnerability-db"
  VULNERABILITY_DB_LISTING_URL = "https://grype.anchore.io/databases/v6/latest.json"
  # The build the specs scan against (CNTI_TESTSUITE_VULNERABILITY_DB=pinned),
  # so a CVE published tomorrow does not change their fixtures' verdicts.
  # Moving it is a deliberate change, like any other pin.
  VULNERABILITY_DB_PINNED_SCHEMA   = "v6.1.11"
  VULNERABILITY_DB_PINNED_BUILT    = "2026-12-28T06:27:11Z"
  VULNERABILITY_DB_PINNED_URL      = "https://grype.anchore.io/databases/v6/" +
                                     "vulnerability-db_v6.1.11_2026-12-23T00:18:54Z_1798439231.tar.zst"
  VULNERABILITY_DB_PINNED_CHECKSUM = "sha256:665f6193d355fce3dfcd9c3c11777fa38a7726f38a8d6b9c2524a9df8ca9455e"


  HELM_DIR           = "#{tools_path}/helm"
  HELM_URL           = "https://get.helm.sh/helm-v#{HELM_VERSION}-#{TARGET_OS}-#{TARGET_ARCH}.tar.gz"
  HELM_BINARY        = "#{HELM_DIR}/#{TARGET_OS}-#{TARGET_ARCH}/helm"
end
