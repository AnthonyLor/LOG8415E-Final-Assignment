#!/usr/bin/env python3
"""
boto_up.py — Provision EC2 instances for LOG8415E Final Assignment (Proxy + Gatekeeper + MySQL cluster)

This version assumes you will deploy software later using:
- deploy_gatekeeper.sh, deploy_proxy.sh, deploy_mysql_manager.sh, deploy_mysql_workers.sh, etc.
So this script ONLY provisions infrastructure + writes an inventory file.

Creates:
- 1x t2.large  Gatekeeper  (public)
- 1x t2.large  Proxy       (private by default)
- 1x t2.micro  MySQL manager (private)
- 2x t2.micro  MySQL workers (private)

Security groups:
- Gatekeeper SG: inbound Gatekeeper port from 0.0.0.0/0 + SSH from SSH_CIDR
- Proxy SG: inbound Proxy port ONLY from Gatekeeper SG + SSH from SSH_CIDR (for debugging)
- MySQL SG: inbound 3306 ONLY from Proxy SG + 3306 from itself (replication) + SSH from SSH_CIDR (debug)

Outputs:
- scripts/inventory.json
- scripts/gatekeeper_ip.txt

Required env:
- KEY_NAME (existing EC2 key pair name)

Optional env:
- PROJECT_TAG (default "final_assignment")
- SSH_CIDR (default "0.0.0.0/0")  # better: yourIP/32
- GATEKEEPER_PORT (default 8080)
- PROXY_PORT (default 9000)
- PRIVATE_INSTANCES_PUBLIC_IP (default "false")
    If "true", Proxy/MySQL get public IPs too (easier deployment, less secure).
"""

import json
import os
import time
from pathlib import Path

import boto3

ec2 = boto3.client("ec2")
ssm = boto3.client("ssm")


def env_bool(name: str, default: bool = False) -> bool:
    v = os.environ.get(name)
    if v is None:
        return default
    return v.strip().lower() in {"1", "true", "yes", "y", "on"}


def get_default_vpc_id() -> str:
    vpcs = ec2.describe_vpcs(Filters=[{"Name": "isDefault", "Values": ["true"]}])["Vpcs"]
    if not vpcs:
        raise SystemExit("No default VPC found in this region.")
    return vpcs[0]["VpcId"]


def get_default_subnet_id(vpc_id: str) -> str:
    subnets = ec2.describe_subnets(Filters=[{"Name": "vpc-id", "Values": [vpc_id]}])["Subnets"]
    if not subnets:
        raise SystemExit("No subnet found in the default VPC.")
    # prefer subnet mapping public IPs on launch (but we still explicitly set AssociatePublicIpAddress)
    subs_sorted = sorted(subnets, key=lambda s: (not s.get("MapPublicIpOnLaunch", False), s["SubnetId"]))
    return subs_sorted[0]["SubnetId"]


def get_ubuntu_ami() -> str:
    """Ubuntu 22.04 LTS amd64 AMI from SSM public parameter (stable)."""
    param = ssm.get_parameter(
        Name="/aws/service/canonical/ubuntu/server/22.04/stable/current/amd64/hvm/ebs-gp2/ami-id"
    )
    return param["Parameter"]["Value"]


def tags(project: str, role: str) -> list[dict]:
    return [
        {"Key": "Project", "Value": project},
        {"Key": "Role", "Value": role},
    ]


def create_security_groups(vpc_id: str, project: str, ssh_cidr: str, gatekeeper_port: int, proxy_port: int) -> dict:
    """
    SGs created in default VPC.

    NOTE: We allow SSH to proxy/mysql from SSH_CIDR for easier debugging.
    If you want stricter security, remove SSH ingress from proxy/mysql.
    """
    ts = str(int(time.time()))

    sg_gatekeeper = ec2.create_security_group(
        VpcId=vpc_id,
        GroupName=f"{project}-gatekeeper-{ts}",
        Description=f"{project} Gatekeeper SG",
        TagSpecifications=[{"ResourceType": "security-group", "Tags": [{"Key": "Project", "Value": project}]}],
    )["GroupId"]

    sg_proxy = ec2.create_security_group(
        VpcId=vpc_id,
        GroupName=f"{project}-proxy-{ts}",
        Description=f"{project} Proxy SG",
        TagSpecifications=[{"ResourceType": "security-group", "Tags": [{"Key": "Project", "Value": project}]}],
    )["GroupId"]

    sg_mysql = ec2.create_security_group(
        VpcId=vpc_id,
        GroupName=f"{project}-mysql-{ts}",
        Description=f"{project} MySQL SG",
        TagSpecifications=[{"ResourceType": "security-group", "Tags": [{"Key": "Project", "Value": project}]}],
    )["GroupId"]

    # Gatekeeper inbound: public HTTP + SSH
    ec2.authorize_security_group_ingress(
        GroupId=sg_gatekeeper,
        IpPermissions=[
            {
                "IpProtocol": "tcp",
                "FromPort": gatekeeper_port,
                "ToPort": gatekeeper_port,
                "IpRanges": [{"CidrIp": "0.0.0.0/0", "Description": "Public Gatekeeper"}],
            },
            {
                "IpProtocol": "tcp",
                "FromPort": 22,
                "ToPort": 22,
                "IpRanges": [{"CidrIp": ssh_cidr, "Description": "SSH (restricted)"}],
            },
        ],
    )

    # Proxy inbound: only from Gatekeeper SG on proxy_port, plus SSH for debugging
    ec2.authorize_security_group_ingress(
        GroupId=sg_proxy,
        IpPermissions=[
            {
                "IpProtocol": "tcp",
                "FromPort": proxy_port,
                "ToPort": proxy_port,
                "UserIdGroupPairs": [{"GroupId": sg_gatekeeper, "Description": "Gatekeeper to Proxy"}],
            },
            {
                "IpProtocol": "tcp",
                "FromPort": 22,
                "ToPort": 22,
                "IpRanges": [{"CidrIp": ssh_cidr, "Description": "SSH (restricted)"}],
            },
        ],
    )

    # MySQL inbound: 3306 only from Proxy SG; 3306 from itself for replication; SSH for debugging
    ec2.authorize_security_group_ingress(
        GroupId=sg_mysql,
        IpPermissions=[
            {
                "IpProtocol": "tcp",
                "FromPort": 3306,
                "ToPort": 3306,
                "UserIdGroupPairs": [{"GroupId": sg_proxy, "Description": "Proxy to MySQL"}],
            },
            {
                "IpProtocol": "tcp",
                "FromPort": 3306,
                "ToPort": 3306,
                "UserIdGroupPairs": [{"GroupId": sg_mysql, "Description": "MySQL to MySQL (replication)"}],
            },
            {
                "IpProtocol": "tcp",
                "FromPort": 22,
                "ToPort": 22,
                "IpRanges": [{"CidrIp": ssh_cidr, "Description": "SSH (restricted)"}],
            },
        ],
    )

    return {"sg_gatekeeper": sg_gatekeeper, "sg_proxy": sg_proxy, "sg_mysql": sg_mysql}


def run_instance(
    *,
    ami: str,
    instance_type: str,
    key_name: str,
    subnet_id: str,
    sg_id: str,
    project: str,
    role: str,
    associate_public_ip: bool,
) -> str:
    # No UserData here: you said you'll deploy via scripts later.
    resp = ec2.run_instances(
        ImageId=ami,
        InstanceType=instance_type,
        MinCount=1,
        MaxCount=1,
        KeyName=key_name,
        TagSpecifications=[{"ResourceType": "instance", "Tags": tags(project, role)}],
        NetworkInterfaces=[
            {
                "DeviceIndex": 0,
                "SubnetId": subnet_id,
                "AssociatePublicIpAddress": associate_public_ip,
                "Groups": [sg_id],
            }
        ],
    )
    return resp["Instances"][0]["InstanceId"]


def describe_instances(instance_ids: list[str]) -> dict:
    reservations = ec2.describe_instances(InstanceIds=instance_ids)["Reservations"]
    out: dict[str, dict] = {}
    for r in reservations:
        for it in r["Instances"]:
            iid = it["InstanceId"]
            tmap = {t["Key"]: t["Value"] for t in it.get("Tags", [])}
            out[iid] = {
                "instance_id": iid,
                "role": tmap.get("Role"),
                "state": it["State"]["Name"],
                "private_ip": it.get("PrivateIpAddress"),
                "public_ip": it.get("PublicIpAddress"),
            }
    return out


def main() -> None:
    key_name = os.environ.get("KEY_NAME")
    if not key_name:
        raise SystemExit("Please export KEY_NAME to an existing EC2 key pair name.")

    project = os.environ.get("PROJECT_TAG", "final_assignment")
    ssh_cidr = os.environ.get("SSH_CIDR", "0.0.0.0/0")
    gatekeeper_port = int(os.environ.get("GATEKEEPER_PORT", "8080"))
    proxy_port = int(os.environ.get("PROXY_PORT", "9000"))
    public_all = env_bool("PRIVATE_INSTANCES_PUBLIC_IP", default=False)

    print("[1/6] Default VPC + subnet...")
    vpc_id = get_default_vpc_id()
    subnet_id = get_default_subnet_id(vpc_id)
    print(f"     VPC={vpc_id}, Subnet={subnet_id}")

    print("[2/6] Security groups...")
    sgs = create_security_groups(vpc_id, project, ssh_cidr, gatekeeper_port, proxy_port)
    print(f"     SGs={sgs}")

    print("[3/6] Ubuntu AMI (22.04) from SSM...")
    ami = get_ubuntu_ami()
    print(f"     AMI={ami}")

    print("[4/6] Launch instances...")
    gatekeeper_id = run_instance(
        ami=ami,
        instance_type="t2.large",
        key_name=key_name,
        subnet_id=subnet_id,
        sg_id=sgs["sg_gatekeeper"],
        project=project,
        role="gatekeeper",
        associate_public_ip=True,
    )

    proxy_id = run_instance(
        ami=ami,
        instance_type="t2.large",
        key_name=key_name,
        subnet_id=subnet_id,
        sg_id=sgs["sg_proxy"],
        project=project,
        role="proxy",
        associate_public_ip=public_all,  # default False
    )

    manager_id = run_instance(
        ami=ami,
        instance_type="t2.micro",
        key_name=key_name,
        subnet_id=subnet_id,
        sg_id=sgs["sg_mysql"],
        project=project,
        role="mysql-manager",
        associate_public_ip=public_all,  # default False
    )

    worker1_id = run_instance(
        ami=ami,
        instance_type="t2.micro",
        key_name=key_name,
        subnet_id=subnet_id,
        sg_id=sgs["sg_mysql"],
        project=project,
        role="mysql-worker-1",
        associate_public_ip=public_all,  # default False
    )

    worker2_id = run_instance(
        ami=ami,
        instance_type="t2.micro",
        key_name=key_name,
        subnet_id=subnet_id,
        sg_id=sgs["sg_mysql"],
        project=project,
        role="mysql-worker-2",
        associate_public_ip=public_all,  # default False
    )

    ids = [gatekeeper_id, proxy_id, manager_id, worker1_id, worker2_id]
    print(f"     Instance IDs: {ids}")

    print("[5/6] Wait for running...")
    ec2.get_waiter("instance_running").wait(InstanceIds=ids)

    print("[6/6] Describe + write inventory...")
    info = describe_instances(ids)

    inventory = {
        "project": project,
        "region": os.environ.get("AWS_DEFAULT_REGION") or os.environ.get("AWS_REGION"),
        "network": {
            "vpc_id": vpc_id,
            "subnet_id": subnet_id,
        },
        "ports": {
            "gatekeeper": gatekeeper_port,
            "proxy": proxy_port,
            "mysql": 3306,
        },
        "security_groups": {
            "gatekeeper": sgs["sg_gatekeeper"],
            "proxy": sgs["sg_proxy"],
            "mysql": sgs["sg_mysql"],
        },
        "nodes": {
            "gatekeeper": {
                "id": gatekeeper_id,
                "public_ip": info[gatekeeper_id]["public_ip"],
                "private_ip": info[gatekeeper_id]["private_ip"],
            },
            "proxy": {
                "id": proxy_id,
                "private_ip": info[proxy_id]["private_ip"],
            },
            "mysql_manager": {
                "id": manager_id,
                "private_ip": info[manager_id]["private_ip"],
            },
            "mysql_workers": [
                {"id": worker1_id, "private_ip": info[worker1_id]["private_ip"]},
                {"id": worker2_id, "private_ip": info[worker2_id]["private_ip"]},
            ],
        },
    }


    Path("scripts").mkdir(parents=True, exist_ok=True)
    Path("scripts/inventory.json").write_text(json.dumps(inventory, indent=2), encoding="utf-8")

    gk_ip = inventory["nodes"]["gatekeeper"]["public_ip"] or ""
    Path("scripts/gatekeeper_ip.txt").write_text(gk_ip, encoding="utf-8")

    print("✅ Wrote scripts/inventory.json")
    print(f"✅ Gatekeeper public IP: {gk_ip}")
    if public_all:
        print("⚠️ PRIVATE_INSTANCES_PUBLIC_IP=true (Proxy/MySQL have public IPs) — lock this down later!")


if __name__ == "__main__":
    main()
