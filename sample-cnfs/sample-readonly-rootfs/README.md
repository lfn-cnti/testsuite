# sample-readonly-rootfs

One Deployment whose only container has a read-only root file system, in a namespace of
its own that allows it on a cluster enforcing Pod Security restricted. Used to verify that
`pod_dns_error` is not applicable, with nothing injected, when no container's
`/etc/resolv.conf` can be rewritten (issue #2910).
