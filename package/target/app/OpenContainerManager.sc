[ocm-swarm-management]
title="Docker Swarm management"
desc="Docker Swarm cluster management (managers)"
port_forward="no"
dst.ports="2377/tcp"

[ocm-swarm-gossip-tcp]
title="Docker Swarm node communication (TCP)"
desc="Docker Swarm container network discovery"
port_forward="no"
dst.ports="7946/tcp"

[ocm-swarm-gossip-udp]
title="Docker Swarm node communication (UDP)"
desc="Docker Swarm container network discovery"
port_forward="no"
dst.ports="7946/udp"

[ocm-swarm-overlay]
title="Docker Swarm overlay network (VXLAN)"
desc="Docker Swarm overlay network traffic"
port_forward="no"
dst.ports="4789/udp"
