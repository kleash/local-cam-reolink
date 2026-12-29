"""Keeps the camera off the internet. Stop the server first: the camera handles one client at a time.

uv run python offline_camera.py                     shows the camera's network settings
uv run python offline_camera.py off 192.168.1.253   cloud link off, address fixed, gateway = an address nothing uses
uv run python offline_camera.py undo                cloud link on, address from the router again
"""
import ipaddress
import json
import ssl
import subprocess
import sys
import urllib.request

from nursery import CFG

LAN_CERTIFICATE = ssl.create_default_context()
LAN_CERTIFICATE.check_hostname, LAN_CERTIFICATE.verify_mode = False, ssl.CERT_NONE  # the camera signs its own


def call(cmd, param=None, token=""):
    request = urllib.request.Request(
        f"https://{CFG['CAM_HOST']}/api.cgi?cmd={cmd}&token={token}",
        json.dumps([{"cmd": cmd, "action": 0, "param": param or {}}]).encode(),
        {"Content-Type": "application/json"},
    )
    reply = json.load(urllib.request.urlopen(request, timeout=20, context=LAN_CERTIFICATE))[0]
    if "value" not in reply:
        sys.exit(f"The camera refused {cmd}: {reply.get('error')}")
    return reply["value"]


def new_network(link, host, gateway):
    """The camera's LocalLink setting: a fixed address with a gateway that leads nowhere, or (no gateway) back to the router's choice."""
    if gateway is None:
        return {"activeLink": link["activeLink"], "type": "DHCP", "dns": {"auto": 1, "dns1": "", "dns2": ""}}
    # shortcut: assumes a normal home network (255.255.255.0); read link["static"]["mask"] if someone has another
    if gateway == host or ipaddress.ip_address(gateway) not in ipaddress.ip_network(host + "/24", strict=False):
        sys.exit(f"{gateway} must be another address on the camera's own network ({host}).")
    return {
        "activeLink": link["activeLink"],
        "type": "Static",
        "static": {"ip": host, "mask": "255.255.255.0", "gateway": gateway},
        "dns": {"auto": 0, "dns1": gateway, "dns2": ""},
    }


def main(action="show", gateway=None):
    if action not in ("show", "off", "undo") or (action == "off") != bool(gateway):
        sys.exit(__doc__)
    if gateway and subprocess.run(["ping", "-c", "2", "-t", "3", gateway], capture_output=True).returncode == 0:
        sys.exit(f"Something already uses {gateway}. Pick another address.")
    login = {"User": {"userName": CFG.get("CAM_USER") or "admin", "password": CFG["CAM_PASSWORD"]}}
    token = call("Login", login)["Token"]["name"]
    try:
        cloud = call("GetP2p", token=token)["P2p"]
        link = call("GetLocalLink", token=token)["LocalLink"]
        if action == "show":
            print("cloud link:", "on" if cloud["enable"] else "off")
            print("network:", json.dumps(link, indent=2))
            return
        network = new_network(link, CFG["CAM_HOST"], gateway)
        call("SetP2p", {"P2p": {**cloud, "enable": int(action == "undo")}}, token)
        try:
            call("SetLocalLink", {"LocalLink": network}, token)
        except OSError:
            pass  # it may drop the connection while it changes its address
        print("Sent. Wait 30 seconds, then run this again without arguments to check.")
    finally:
        try:
            call("Logout", token=token)
        except (OSError, SystemExit):
            pass


if __name__ == "__main__":
    main(*sys.argv[1:3])
