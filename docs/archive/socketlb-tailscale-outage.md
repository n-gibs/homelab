# Postmortem: socket LB broke remote access over Tailscale

Phones on Tailscale loaded a blank page for every service behind `192.168.30.200`, both at home and
away, while devices on the LAN worked. Cilium's socket load balancing never translated packets the
Tailscale subnet router forwards, and the failure showed only when the router and the VIP's L2
announcement landed on the same node.

The fix is one line in `bootstrap/values/cilium.yaml`: `socketLB.hostNamespaceOnly: true`. **Don't
flip it back.** It was `false` so hubble-relay could reach hubble-peer, and relay now runs on the
host network.

## Impact

Every app behind the Gateway was unreachable over Tailscale from about 11-18 until 11-27. LAN clients were
unaffected. Envoy logged nothing, because no request ever reached it.

## Timeline

| When (Pacific) | Event |
|---|---|
| 2026-06-21 | 3382512 enables socket LB with `hostNamespaceOnly: false`, so hubble-relay can reach hubble-peer. |
| 2026-11-18 | #403 runs the subnet router as two replicas. Anti-affinity keeps them apart, but the primary router and the L2 lease both end up on worker-02. |
| 2026-11-27 12:00 | #453 sets `hostNamespaceOnly: true`. Applied with `just bootstrap-cilium` and a cilium DaemonSet restart; confirmed from a phone. |
| 2026-11-27 | #454 sets `devices: "en+"`, fixing a pod MTU fault found during the same capture. |

## Cause

Socket LB translates a service address when a process calls `connect()`. With
`hostNamespaceOnly: false`, it runs in every pod's network namespace, and the capture showed that
nothing else on the pod's egress path translated the VIP either.

The subnet router never calls `connect()` for tailnet traffic. It forwards packets. So a SYN for
`192.168.30.200:443` left the router pod untranslated, still addressed to the VIP.

What happened next depended on placement:

- **Router and L2 lease on different nodes:** the SYN crossed to the announcing node, which
  translated it like any other incoming packet. Remote access worked.
- **Same node:** the node ARPed on `eno1` for `192.168.30.200`. It answers ARP for that address on
  behalf of other hosts but doesn't hold it, so `ip neigh` showed FAILED and the node returned
  `ICMP host 192.168.30.200 unreachable`.

#403 placed the primary router on worker-02, which also held the L2 lease.

## Why it took a while to find

- `wget https://...` from inside the router pod succeeded the whole time. `wget` calls
  `connect()`, so socket LB translated it. Only forwarded traffic failed.
- Envoy had no access log entries to read, because no TCP handshake completed.
- Deleting the primary router pod did not fail the route over. It came back with the same identity
  in seconds.

The capture that settled it ran on the primary router: `kubectl debug --profile=netadmin` with a
netshoot image, writing `tcpdump -w` to a file. Streaming the capture through `exec` lost buffered
output, and the router image has no `tcpdump`.

## The MTU finding

The same investigation found worker-01's pods at MTU 1230. Cilium had adopted the host's
`tailscale0` (MTU 1280) as a datapath device and sized pod MTU from it. #454 restricts
Cilium's devices to `en+`.

## If it happens again

- Check socket LB coverage on each agent:
  `kubectl exec -n kube-system ds/cilium -c cilium-agent -- cilium-dbg status --verbose | grep "Socket LB Coverage"`
  should read `Hostns-only`.
- A ConfigMap change alone doesn't reach the agents. After `just bootstrap-cilium`, run
  `kubectl rollout restart -n kube-system ds/cilium`.
- Capture on the primary router, not on the client. An untranslated SYN to `192.168.30.200` followed
  by `host unreachable` is this bug.
