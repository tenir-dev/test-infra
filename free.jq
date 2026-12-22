# Copyright The Tenir Authors
# SPDX-License-Identifier: Apache-2.0
# The CPU and memory left over, on each node and on all of them: allocatable
# less the requests of the pods that have not ended. An init container that
# goes on running counts with the others; one that ends does not. A pod that
# is on no node yet counts in the total alone.
#
# Prints one line for each node, then the total. The total ends in "(short)"
# below what Tenir's quickstart asks, 6 CPUs and 8 GiB. It ends in "(no node
# fits the database)" when no node has the 2010m CPU and 1056 MiB that Agent
# Substrate's database asks for alone: Tenir's preflight adds the nodes
# together, so it passes, and the database then stays Pending.
def cpu: (. // "0") | tostring | if endswith("m") then rtrimstr("m") | tonumber else tonumber * 1000 end;
def mem: (. // "0") | tostring
  | (capture("^(?<n>[0-9.]+)(?<u>[A-Za-z]*)$")) as $q
  | ($q.n | tonumber) * ({"": 1, "k": 1e3, "M": 1e6, "G": 1e9, "Ki": 1024, "Mi": 1048576, "Gi": 1073741824}[$q.u]);
def line: "\(.cpu | floor)m CPU and \(.memory / 1048576 | floor) MiB of memory";
[$pods[0].items[] | select(.status.phase != "Succeeded" and .status.phase != "Failed")
  | {node: (.spec.nodeName // ""),
     requests: [(.spec.containers[], ((.spec.initContainers // [])[] | select(.restartPolicy == "Always")))
       | .resources.requests // {}]}] as $pods
| def free($node): {
    cpu: (($node.status.allocatable.cpu | cpu) - ([$pods[] | select(.node == $node.metadata.name) | .requests[].cpu | cpu] | add // 0)),
    memory: (($node.status.allocatable.memory | mem) - ([$pods[] | select(.node == $node.metadata.name) | .requests[].memory | mem] | add // 0))};
  [$nodes[0].items[] | {name: .metadata.name} + free(.)] as $free
| {cpu: (([$nodes[0].items[].status.allocatable.cpu | cpu] | add) - ([$pods[].requests[].cpu | cpu] | add // 0)),
   memory: (([$nodes[0].items[].status.allocatable.memory | mem] | add) - ([$pods[].requests[].memory | mem] | add // 0))} as $total
| ($free[] | "  \(.name): \(line)"),
  "  In total, on \($free | length) node\(if ($free | length) == 1 then "" else "s" end): \($total | line)"
    + (if $total.cpu < 6000 or $total.memory < 8589934592 then " (short)" else "" end)
    + (if any($free[]; .cpu >= 2010 and .memory >= 1107296256) then "" else " (no node fits the database)" end)
