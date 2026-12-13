#!/usr/bin/env python3
"""Checks the network settings of kubeha (inventory and vars.yaml) with the Python standard library.

Reads the settings as JSON from the KUBEHA_NETWORKS environment variable (set by cluster/validate.yml):
  {"hosts": {"<host>": "<ansible_host>", ...}, "vip_hosts": ["<host of the [api] group>"],
   "libvirt_network_xml": "<content of base/kubeha-network.xml>", "pod_network_cidr": "...", "service_cidr": "...",
   "node_cidr_mask_size": 24, "k8s_nodes": <number of masters and workers>,
   "lb_ip_pool_blocks": [{"start": "...", "stop": "..."} or {"cidr": "..."}, ...]}
Prints one line per problem and exits with 1 when there are problems.
"""
import ipaddress
import json
import os
import sys
import xml.etree.ElementTree as ElementTree

data = json.loads(os.environ["KUBEHA_NETWORKS"])
errors = []


def network(name):
    try:
        return ipaddress.ip_network(data[name], strict=True)
    except ValueError as error:
        errors.append(f"{name} {data[name]!r} is not a valid network: {error}")
        return None


pod_network = network("pod_network_cidr")
service_network = network("service_cidr")

# the libvirt network of the nodes (base/kubeha-network.xml): address, netmask and DHCP range
node_network = gateway = dhcp_start = dhcp_end = None
try:
    ip = ElementTree.fromstring(data["libvirt_network_xml"]).find("ip")
    gateway = ipaddress.ip_address(ip.get("address"))
    node_network = ipaddress.ip_network(f"{ip.get('address')}/{ip.get('netmask')}", strict=False)
    dhcp_range = ip.find("dhcp/range")
    if dhcp_range is not None:
        dhcp_start = ipaddress.ip_address(dhcp_range.get("start"))
        dhcp_end = ipaddress.ip_address(dhcp_range.get("end"))
except (ElementTree.ParseError, AttributeError, TypeError, ValueError) as error:
    errors.append(f"cannot read the libvirt network from base/kubeha-network.xml: {error}")

# host addresses: valid and unique
addresses = {}
for host, address in data["hosts"].items():
    try:
        addresses[host] = ipaddress.ip_address(address)
    except ValueError:
        errors.append(f"{host}: ansible_host {address!r} is not an IP address")
seen = {}
for host, address in addresses.items():
    if address in seen:
        errors.append(f"{host} and {seen[address]} have the same address {address}")
    seen.setdefault(address, host)

# the hosts are in the libvirt network, the API server VIP is outside of its DHCP range (libvirt could lease it to a VM)
if node_network:
    for host, address in addresses.items():
        if address not in node_network:
            errors.append(f"{host} ({address}) is not in the libvirt network {node_network}")
        elif address == gateway:
            errors.append(f"{host} ({address}) uses the address of the libvirt network gateway")
    for host in data["vip_hosts"]:
        address = addresses.get(host)
        if address and dhcp_start and dhcp_start <= address <= dhcp_end:
            errors.append(f"API server VIP {host} ({address}) is in the DHCP range {dhcp_start}-{dhcp_end} of the libvirt network")

# the pod and service networks must not overlap with each other, the libvirt network or the host addresses
if pod_network and service_network and pod_network.overlaps(service_network):
    errors.append(f"pod_network_cidr {pod_network} overlaps service_cidr {service_network}")
for name, net in (("pod_network_cidr", pod_network), ("service_cidr", service_network)):
    if net and node_network and net.overlaps(node_network):
        errors.append(f"{name} {net} overlaps the libvirt network {node_network}")
for host, address in addresses.items():
    for name, net in (("pod_network_cidr", pod_network), ("service_cidr", service_network)):
        if net and address in net:
            errors.append(f"{host} ({address}) is inside {name} {net}")

# addresses of LoadBalancer services (Cilium LB IPAM, announced with ARP): in the libvirt network, outside of its DHCP
# range, not the gateway and not an address of a host (e.g. the API server VIP)
for block in data.get("lb_ip_pool_blocks") or []:
    try:
        if "cidr" in block:
            net = ipaddress.ip_network(block["cidr"], strict=True)
            first, last, name = net[0], net[-1], f"LoadBalancer address block {net}"
        else:
            first, last = ipaddress.ip_address(block["start"]), ipaddress.ip_address(block.get("stop", block["start"]))
            name = f"LoadBalancer address block {first}-{last}"
    except (KeyError, TypeError, ValueError) as error:
        errors.append(f"LoadBalancer address block {block!r} is not valid: {error}")
        continue
    if first > last:
        errors.append(f"{name}: start is after stop")
        continue
    if node_network and (first not in node_network or last not in node_network):
        errors.append(f"{name} is not in the libvirt network {node_network}")
    if dhcp_start and first <= dhcp_end and last >= dhcp_start:
        errors.append(f"{name} overlaps the DHCP range {dhcp_start}-{dhcp_end} of the libvirt network")
    if gateway and first <= gateway <= last:
        errors.append(f"{name} contains the address of the libvirt network gateway {gateway}")
    for host, address in addresses.items():
        if first <= address <= last:
            errors.append(f"{name} contains the address of {host} ({address})")

# kube-apiserver accepts IPv4 service networks up to a /12
if service_network and service_network.version == 4 and service_network.prefixlen < 12:
    errors.append(f"service_cidr {service_network} is larger than a /12, which kube-apiserver does not accept")

# kube-controller-manager gives every node a subnet of the pod network (--node-cidr-mask-size)
mask = int(data["node_cidr_mask_size"])
if pod_network:
    if pod_network.prefixlen > mask:
        errors.append(f"pod_network_cidr {pod_network} is smaller than the per-node subnets (/{mask})")
    elif 2 ** (mask - pod_network.prefixlen) < int(data["k8s_nodes"]):
        errors.append(
            f"pod_network_cidr {pod_network} has only {2 ** (mask - pod_network.prefixlen)} /{mask} node subnets "
            f"for {data['k8s_nodes']} nodes"
        )

for error in errors:
    print(error)
sys.exit(1 if errors else 0)
