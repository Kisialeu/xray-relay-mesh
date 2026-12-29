import base64
import hashlib
import hmac
import json
import os

from config import INVENTORY


def load_inventory():
    inv = load_raw_inventory()
    stats_cfg = inv.get("stats", {})
    master_node = stats_cfg.get("master_node", "")
    local_port = int(stats_cfg.get("node_port", 9091))
    ssh_user = os.environ.get("STATS_SSH_USER") or stats_cfg.get("ssh_user", "stats-poller")
    ssh_port = int(os.environ.get("STATS_SSH_PORT", stats_cfg.get("ssh_port", 22)))
    nodes = []
    for node in inv.get("nodes", []):
        is_self = node["name"] == master_node
        host = "127.0.0.1" if is_self else node.get("stats_host") or node.get("host")
        if not host:
            continue
        nodes.append({
             "name": node["name"],
             "friendly_name": node.get("friendly_name") or node["name"],
             "host": host,
             "port": local_port,
             "ssh_user": ssh_user,
             "ssh_port": ssh_port,
             "protocols": node.get("protocols") or ["xray"],
         })
    return nodes


def load_raw_inventory():
    with INVENTORY.open() as f:
        return json.load(f)


def node_names():
    return {node["name"] for node in load_raw_inventory().get("nodes", [])}


def node_protocol_pairs():
    """Every valid (node, protocol) combination declared in the inventory -
    the unit of "one independently pollable stats source" now that a node
    can run more than one protocol (see stats/src/protocols.py)."""
    pairs = set()
    for node in load_raw_inventory().get("nodes", []):
        for protocol in node.get("protocols") or ["xray"]:
            pairs.add((node["name"], protocol))
    return pairs


def master_node():
    return load_raw_inventory().get("stats", {}).get("master_node", "")


# ---- circuit catalog (issue #19) ----

def circuit_node_defs():
    """Inventory nodes that participate in the circuit mesh (any circuit role
    or is_directory=true), with their roles for per-node metrics."""
    inv = load_raw_inventory()
    result = []
    for node in inv.get("nodes", []):
        roles = node.get("role") or []
        is_directory = bool(node.get("is_directory", False))
        if roles or is_directory:
            result.append({
                "name": node["name"],
                "roles": roles,
                "is_directory": is_directory,
            })
    return result


def circuit_params():
    """Return the global circuit parameters from the inventory, with defaults."""
    inv = load_raw_inventory()
    circuit = inv.get("circuit", {}) or {}
    return {
        "length": int(circuit.get("length", 3)),
        "rotation_seconds": int(circuit.get("rotation_seconds", 600)),
        "guard_selection": circuit.get("guard_selection", "random"),
        "middle_selection": circuit.get("middle_selection", "random"),
        "exit_selection": circuit.get("exit_selection", "random"),
        "min_uptime_hours": int(circuit.get("min_uptime_hours", 24)),
    }


def circuit_catalog_nodes(health_by_node_protocol=None):
    """Build the list of catalog node entries from the inventory.

    Each entry: id, name, host, direct_port, roles, circuit_key, is_directory,
    protocols, online (bool, from health data when available).
    """
    inv = load_raw_inventory()
    nodes = []
    for node in inv.get("nodes", []):
        name = node["name"]
        roles = node.get("role") or []
        circuit_key = node.get("circuit_key") or ""
        is_directory = bool(node.get("is_directory", False))
        protocols = node.get("protocols") or ["xray"]

        # Determine online status from health data if provided.
        online = False
        if health_by_node_protocol:
            for proto in protocols:
                key = (name, proto)
                if key in health_by_node_protocol and health_by_node_protocol[key]:
                    online = True
                    break

        nodes.append({
            "id": node["id"],
            "name": name,
            "friendly_name": node.get("friendly_name") or name,
            "host": node["host"],
            "direct_port": node["direct_port"],
            "roles": roles,
            "circuit_key": circuit_key,
            "is_directory": is_directory,
            "protocols": protocols,
            "online": online,
        })
    return nodes


def build_catalog(health_by_node_protocol=None, token=""):
    """Build the signed circuit catalog document.

    Returns a dict with "nodes", "circuit", and "signature" fields.
    The signature is HMAC-SHA256 over the canonical JSON of nodes+circuit,
    using the stats API token as the shared secret.
    """
    catalog = {
        "nodes": circuit_catalog_nodes(health_by_node_protocol),
        "circuit": circuit_params(),
    }
    # Canonical form: compact, recursively key-sorted, UTF-8 (no \uXXXX escaping).
    # Must match the bash verifier: jq -S -c 'del(.signature, .signature_algorithm)'.
    canonical = json.dumps(catalog, sort_keys=True, separators=(",", ":"), ensure_ascii=False)
    signature = base64.b64encode(
        hmac.new(token.encode("utf-8"), canonical.encode("utf-8"), hashlib.sha256).digest()
    ).decode("ascii")
    catalog["signature"] = signature
    catalog["signature_algorithm"] = "HMAC-SHA256"
    return catalog
