# Copyright The Tenir Authors
# SPDX-License-Identifier: Apache-2.0
# The CPU and memory left over on the nodes: allocatable less the requests of
# the pods that have not ended. An init container that goes on running counts
# with the others; one that ends does not.
def cpu: (. // "0") | tostring | if endswith("m") then rtrimstr("m") | tonumber else tonumber * 1000 end;
def mem: (. // "0") | tostring
  | (capture("^(?<n>[0-9.]+)(?<u>[A-Za-z]*)$")) as $q
  | ($q.n | tonumber) * ({"": 1, "k": 1e3, "M": 1e6, "G": 1e9, "Ki": 1024, "Mi": 1048576, "Gi": 1073741824}[$q.u]);
[$pods[0].items[] | select(.status.phase != "Succeeded" and .status.phase != "Failed")
  | (.spec.containers[], ((.spec.initContainers // [])[] | select(.restartPolicy == "Always")))
  | .resources.requests // {}] as $requests
| (([$nodes[0].items[].status.allocatable.cpu | cpu] | add) - ([$requests[].cpu | cpu] | add // 0)) as $cpu
| (([$nodes[0].items[].status.allocatable.memory | mem] | add) - ([$requests[].memory | mem] | add // 0)) as $memory
| "\($cpu | floor)m CPU and \($memory / 1048576 | floor) MiB of memory"
  + (if $cpu < 6000 or $memory < 8589934592 then " (short)" else "" end)
