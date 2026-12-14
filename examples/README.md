# Example output

Real summaries from the lab (3 nested Harvester v1.8.2 nodes, two guest RKE2 VMs), rebuilt with the current script from the raw captures. Lab names only; no customer data.

| File | Capture |
|---|---|
| [cluster-summary.txt](cluster-summary.txt) | Cluster capture, 8 min: a guest writing ~200 MiB/s, a live migration, then a Longhorn replica rebuild |
| [node-summary.txt](node-summary.txt) | One node (harv1) during a page-cache read storm in a guest |
| [guest-summary.txt](guest-summary.txt) | Inside the guest VM at the same time: the pod with a 128 MiB limit refaulting ~87 MiB/s |

These captures were taken with older versions of the script, so a few fields are missing. Examples: the `thr_%` column, network roles, and the names of pods created during the capture (shown as `pod:<uid>`).
