# sample-readonly-and-unlabeled

Two Deployments: one whose only container has a read-only root file system, and one
whose selector has only `matchExpressions`, so the chaos tests find no label for Litmus
to target it by. Used to verify that `pod_dns_error` fails on the untargetable workload
rather than reporting the test as not applicable because the other one could not be
injected (issue #2910).
